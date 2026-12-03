import Foundation

/// Talks the rewarded protocol (docs/PROTOCOL.md) to an adserver or the Liberty network.
struct APIClient: Sendable {
    let configuration: LibertyAds.Configuration
    let session: URLSession

    init(configuration: LibertyAds.Configuration, session: URLSession? = nil) {
        self.configuration = configuration
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = configuration.timeout
            config.httpCookieStorage = nil
            config.urlCache = nil
            self.session = URLSession(configuration: config)
        }
    }

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let s = try decoder.singleValueContainer().decode(String.self)
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = f.date(from: s) { return date }
            f.formatOptions = [.withInternetDateTime]
            if let date = f.date(from: s) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Bad date \(s)"))
        }
        return d
    }()

    var deviceID: String { LibertyAds.deviceID(in: configuration.defaults) }

    func requestAd(unitID: String, userID: String?, customData: String?) async throws -> RewardedCreative {
        guard LibertyAds.isAllowed(configuration.serverURL) else {
            throw RewardedAdError.invalidResponse("serverURL must be https")
        }
        let path = "api/v1/rewarded/\(unitID.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(["_", "-"])) ?? "")/ad"
        var components = URLComponents(url: configuration.serverURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        var items = [
            URLQueryItem(name: "device_id", value: deviceID),
            URLQueryItem(name: "platform", value: LibertyAds.platform),
            URLQueryItem(name: "os_version", value: ProcessInfo.processInfo.operatingSystemVersionString),
            URLQueryItem(name: "sdk_version", value: LibertyAds.sdkVersion),
        ]
        if let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
            items.append(URLQueryItem(name: "app_version", value: v))
        }
        if let userID { items.append(URLQueryItem(name: "user_id", value: String(userID.prefix(128)))) }
        if let customData { items.append(URLQueryItem(name: "custom_data", value: String(customData.prefix(1024)))) }
        components.queryItems = items

        var request = URLRequest(url: components.url!)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await perform(request)

        switch response.statusCode {
        case 200:
            let envelope: AdEnvelope
            do { envelope = try Self.decoder.decode(AdEnvelope.self, from: data) }
            catch { throw RewardedAdError.invalidResponse(String(describing: error)) }
            // Client-side mediation instructions are never requested by this SDK; treat as no fill.
            guard envelope.source == "server", let ad = envelope.ad else { throw RewardedAdError.noFill }
            return ad
        case 204: throw RewardedAdError.noFill
        case 404: throw RewardedAdError.unknownUnit
        case 429: throw RewardedAdError.rateLimited(retryAfter: response.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init))
        default: throw RewardedAdError.invalidResponse("HTTP \(response.statusCode)")
        }
    }

    func start(_ ad: RewardedCreative) async throws {
        let (_, response) = try await post(ad.startURL, body: ["device_id": deviceID])
        guard (200..<300).contains(response.statusCode) else {
            throw RewardedAdError.invalidResponse("start HTTP \(response.statusCode)")
        }
    }

    func complete(_ ad: RewardedCreative, watchedSeconds: Double) async throws -> RewardOutcome {
        let body: [String: any Sendable] = ["device_id": deviceID, "watched_seconds": (watchedSeconds * 10).rounded() / 10]
        let (data, response) = try await post(ad.completeURL, body: body)
        let decoded = try? Self.decoder.decode(CompleteResponse.self, from: data)
        if response.statusCode == 200, let decoded, decoded.rewarded {
            return .rewarded(Reward(
                type: decoded.reward?.type ?? ad.rewardType,
                amount: decoded.reward?.amount ?? ad.rewardAmount,
                transactionID: decoded.transactionID ?? ad.id,
                receipt: decoded.receipt))
        }
        if response.statusCode == 409 || response.statusCode == 422 || decoded?.rewarded == false {
            return .notRewarded(reason: decoded?.reason ?? "HTTP \(response.statusCode)")
        }
        throw RewardedAdError.invalidResponse("complete HTTP \(response.statusCode)")
    }

    func click(_ ad: RewardedCreative) -> URL { ad.clickURL }

    private func post(_ url: URL, body: [String: any Sendable]) async throws -> (Data, HTTPURLResponse) {
        guard LibertyAds.isAllowed(url) else { throw RewardedAdError.invalidResponse("insecure URL") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return try await perform(request)
    }

    private func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw RewardedAdError.invalidResponse("not HTTP") }
            return (data, http)
        } catch let error as RewardedAdError {
            throw error
        } catch {
            throw RewardedAdError.network(error.localizedDescription)
        }
    }

    /// Downloads the creative's media into the caches directory so playback starts instantly.
    func prefetch(_ url: URL) async throws -> URL {
        let cacheDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LibertyAds", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let name = url.absoluteString.data(using: .utf8)!.base64EncodedString()
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-").suffix(80)
        let destination = cacheDir.appendingPathComponent(String(name) + "." + (url.pathExtension.isEmpty ? "bin" : url.pathExtension))
        if FileManager.default.fileExists(atPath: destination.path) { return destination }

        let (temp, response) = try await session.download(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw RewardedAdError.invalidResponse("media download failed")
        }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: temp, to: destination)
        Self.trimCache(cacheDir, keeping: destination)
        return destination
    }

    /// Keeps the media cache under ~200 MB by deleting the oldest files.
    static func trimCache(_ dir: URL, keeping: URL, limit: Int = 200_000_000) {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys) else { return }
        var entries = files.compactMap { url -> (URL, Date, Int)? in
            guard let v = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
            return (url, v.contentModificationDate ?? .distantPast, v.fileSize ?? 0)
        }.sorted { $0.1 < $1.1 }
        var total = entries.reduce(0) { $0 + $1.2 }
        while total > limit, let first = entries.first {
            entries.removeFirst()
            if first.0 == keeping { continue }
            try? FileManager.default.removeItem(at: first.0)
            total -= first.2
        }
    }
}
