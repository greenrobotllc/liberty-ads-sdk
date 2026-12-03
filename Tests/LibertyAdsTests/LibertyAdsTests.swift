import Foundation
import Testing
@testable import LibertyAds

/// Serves canned responses keyed by URL path; records requests.
final class StubProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var routes: [String: (Int, Data)] = [:]
    nonisolated(unsafe) static var requests: [URLRequest] = []
    static let lock = NSLock()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        var recorded = request
        if recorded.httpBody == nil, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var data = Data(); var buf = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let n = stream.read(&buf, maxLength: 4096); if n <= 0 { break }; data.append(buf, count: n) }
            recorded.httpBody = data
        }
        Self.requests.append(recorded)
        let route = Self.routes[request.url!.path] ?? (500, Data())
        Self.lock.unlock()
        let response = HTTPURLResponse(url: request.url!, statusCode: route.0, httpVersion: nil, headerFields: ["Retry-After": "30"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: route.1)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}

    static func reset(_ routes: [String: (Int, Data)]) {
        lock.lock(); defer { lock.unlock() }
        self.routes = routes
        requests = []
    }
}

func makeSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubProtocol.self]
    return URLSession(configuration: config)
}

let base = URL(string: "https://ads.example.test")!

func adJSON(media: String = "https://cdn.example.test/v.mp4", expires: String = "2099-01-01T00:00:00Z") -> Data {
    """
    {"source":"server","ad":{"id":"imp_1","format":"video","media_url":"\(media)","media_type":"video/mp4",
    "width":1920,"height":1080,"duration_seconds":30,"min_view_seconds":45,"headline":"Pirates!",
    "body":"Sail","cta":"Play","icon_url":null,"advertiser":"GreenRobot",
    "click_url":"https://net.example.test/api/v1/rewarded/i/tok/click",
    "start_url":"https://net.example.test/api/v1/rewarded/i/tok/start",
    "complete_url":"https://net.example.test/api/v1/rewarded/i/tok/complete",
    "reward":{"type":"coins","amount":50},"expires_at":"\(expires)"}}
    """.data(using: .utf8)!
}

@Suite(.serialized)
struct LibertyAdsTests {
    let defaults = UserDefaults(suiteName: "LibertyAdsTests-\(UUID())")!
    var config: LibertyAds.Configuration { .init(serverURL: base, defaults: defaults) }

    @Test func allowsOnlyHttpsOrLocalHosts() {
        #expect(LibertyAds.isAllowed(URL(string: "https://a.com/x")!))
        #expect(LibertyAds.isAllowed(URL(string: "http://localhost:8000/x")!))
        #expect(LibertyAds.isAllowed(URL(string: "http://adnetwork.test/x")!))
        #expect(!LibertyAds.isAllowed(URL(string: "http://a.com/x")!))
        #expect(!LibertyAds.isAllowed(URL(string: "file:///etc/passwd")!))
        #expect(!LibertyAds.isAllowed(URL(string: "javascript:alert(1)")!))
    }

    @Test func deviceIDIsStableRandomUUID() {
        let a = LibertyAds.deviceID(in: defaults)
        #expect(UUID(uuidString: a) != nil)
        #expect(LibertyAds.deviceID(in: defaults) == a)
    }

    @Test func decodesCreativeAndClampsMinView() throws {
        let env = try APIClient.decoder.decode(AdEnvelope.self, from: adJSON())
        let ad = try #require(env.ad)
        #expect(ad.format == .video)
        #expect(ad.rewardAmount == 50)
        #expect(ad.minViewSeconds == 30) // clamped to duration
    }

    @Test func refusesInsecureMediaURL() {
        #expect(throws: (any Error).self) {
            try APIClient.decoder.decode(AdEnvelope.self, from: adJSON(media: "http://evil.com/v.mp4"))
        }
    }

    @Test func requestSendsProtocolParameters() async throws {
        StubProtocol.reset(["/api/v1/rewarded/rz_abc/ad": (200, adJSON())])
        let api = APIClient(configuration: config, session: makeSession())
        _ = try await api.requestAd(unitID: "rz_abc", userID: "player-7", customData: "level=3")
        let url = try #require(StubProtocol.requests.first?.url)
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
        let dict = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        #expect(dict["platform"] == LibertyAds.platform)
        #expect(dict["user_id"] == "player-7")
        #expect(dict["custom_data"] == "level=3")
        #expect(UUID(uuidString: dict["device_id"] ?? "") != nil)
        #expect(dict["networks"] == nil) // Mac SDK never asks for client-side mediation
    }

    @Test func mapsStatusCodes() async {
        let api = APIClient(configuration: config, session: makeSession())
        for (status, expected) in [(204, RewardedAdError.noFill), (404, .unknownUnit), (429, .rateLimited(retryAfter: 30))] {
            StubProtocol.reset(["/api/v1/rewarded/u/ad": (status, Data())])
            await #expect(throws: expected) { try await api.requestAd(unitID: "u", userID: nil, customData: nil) }
        }
    }

    @Test func clientInstructionIsTreatedAsNoFill() async {
        StubProtocol.reset(["/api/v1/rewarded/u/ad": (200, #"{"source":"client","network":"admob"}"#.data(using: .utf8)!)])
        let api = APIClient(configuration: config, session: makeSession())
        await #expect(throws: RewardedAdError.noFill) { try await api.requestAd(unitID: "u", userID: nil, customData: nil) }
    }

    @Test func completeGrantsOrRefuses() async throws {
        let api = APIClient(configuration: config, session: makeSession())
        let ad = try #require(try APIClient.decoder.decode(AdEnvelope.self, from: adJSON()).ad)

        StubProtocol.reset(["/api/v1/rewarded/i/tok/complete": (200, #"{"rewarded":true,"reward":{"type":"coins","amount":50},"transaction_id":"txn_9","receipt":"a.b"}"#.data(using: .utf8)!)])
        let granted = try await api.complete(ad, watchedSeconds: 30.04)
        #expect(granted == .rewarded(Reward(type: "coins", amount: 50, transactionID: "txn_9", receipt: "a.b")))
        let body = try #require(StubProtocol.requests.first?.httpBody)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["device_id"] as? String == LibertyAds.deviceID(in: defaults))
        #expect(StubProtocol.requests.first?.httpMethod == "POST")

        StubProtocol.reset(["/api/v1/rewarded/i/tok/complete": (409, #"{"rewarded":false,"reason":"too_soon"}"#.data(using: .utf8)!)])
        #expect(try await api.complete(ad, watchedSeconds: 3) == .notRewarded(reason: "too_soon"))
    }

    @Test @MainActor func loadPrefetchesMediaAndBecomesReady() async throws {
        let unique = "https://cdn.example.test/\(UUID().uuidString).mp4"
        StubProtocol.reset([
            "/api/v1/rewarded/rz_x/ad": (200, adJSON(media: unique)),
            URL(string: unique)!.path: (200, Data(repeating: 1, count: 1024)),
        ])
        let ad = RewardedAd(unitID: "rz_x", configuration: config, session: makeSession())
        #expect(!ad.isReady)
        try await ad.load()
        #expect(ad.isReady)
        #expect(ad.creative?.headline == "Pirates!")
    }

    @Test @MainActor func expiredAdIsNotReady() async throws {
        let unique = "https://cdn.example.test/\(UUID().uuidString).mp4"
        StubProtocol.reset([
            "/api/v1/rewarded/rz_y/ad": (200, adJSON(media: unique, expires: "2001-01-01T00:00:00Z")),
            URL(string: unique)!.path: (200, Data([1])),
        ])
        let ad = RewardedAd(unitID: "rz_y", configuration: config, session: makeSession())
        try await ad.load()
        #expect(!ad.isReady)
        await #expect(throws: RewardedAdError.expired) { try await ad.present() }
    }

    @Test @MainActor func presentBeforeLoadThrows() async {
        let ad = RewardedAd(unitID: "u", configuration: config, session: makeSession())
        await #expect(throws: RewardedAdError.notReady) { try await ad.present() }
    }
}

/// Live check against running servers (skipped unless LIBERTY_E2E_SERVER and LIBERTY_E2E_UNIT are set):
///   LIBERTY_E2E_SERVER=http://127.0.0.1:8002 LIBERTY_E2E_UNIT=rz_… swift test --filter LiveServerTests
@Suite struct LiveServerTests {
    static let env = ProcessInfo.processInfo.environment

    @Test(.enabled(if: env["LIBERTY_E2E_SERVER"] != nil && env["LIBERTY_E2E_UNIT"] != nil))
    @MainActor func loadStartCompleteAgainstALiveServer() async throws {
        let server = try #require(URL(string: Self.env["LIBERTY_E2E_SERVER"]!))
        let defaults = UserDefaults(suiteName: "LibertyAdsLive-\(UUID())")!
        let config = LibertyAds.Configuration(serverURL: server, defaults: defaults)
        let ad = RewardedAd(unitID: Self.env["LIBERTY_E2E_UNIT"]!, userID: "swift-player", configuration: config)

        try await ad.load()                       // real request + media download
        let creative = try #require(ad.creative)
        #expect(ad.isReady)

        let api = APIClient(configuration: config)
        #expect(try await api.complete(creative, watchedSeconds: 0) == .notRewarded(reason: "not_started"))
        try await api.start(creative)
        try await Task.sleep(for: .seconds(creative.minViewSeconds + 0.3))
        guard case .rewarded(let reward) = try await api.complete(creative, watchedSeconds: creative.minViewSeconds + 0.3) else {
            Issue.record("expected a reward"); return
        }
        #expect(reward.amount == creative.rewardAmount)
        #expect(reward.receipt?.contains(".") == true)
        print("live reward:", reward.amount, reward.type, reward.transactionID, "via", creative.completeURL.host() ?? "", creative.completeURL.port ?? 0)
    }
}

#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
import SwiftUI

/// Renders the ad UI to PNGs for a visual check (skipped unless LIBERTY_SNAPSHOT_DIR is set).
@Suite struct SnapshotTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LIBERTY_SNAPSHOT_DIR"] != nil))
    @MainActor func renderImageAd() throws {
        let dir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["LIBERTY_SNAPSHOT_DIR"]!)
        // A simple creative image.
        let size = NSSize(width: 1280, height: 720)
        let art = NSImage(size: size, flipped: false) { rect in
            NSGradient(colors: [.systemTeal, .systemIndigo])!.draw(in: rect, angle: 30)
            ("Pirates!" as NSString).draw(at: NSPoint(x: 420, y: 320), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 120), .foregroundColor: NSColor.white])
            return true
        }
        let media = dir.appendingPathComponent("creative.png")
        try NSBitmapImageRep(data: art.tiffRepresentation!)!.representation(using: .png, properties: [:])!.write(to: media)

        let json = """
        {"source":"server","ad":{"id":"imp_1","format":"image","media_url":"https://cdn.example.test/a.png","duration_seconds":15,
        "min_view_seconds":10,"headline":"Pirates!","body":"Sail the high seas. Free on the Mac App Store.","cta":"Play free",
        "advertiser":"GreenRobot","click_url":"https://n.test/c","start_url":"https://n.test/s","complete_url":"https://n.test/x",
        "reward":{"type":"gold","amount":50},"expires_at":"2099-01-01T00:00:00Z"}}
        """.data(using: .utf8)!
        let creative = try #require(try APIClient.decoder.decode(AdEnvelope.self, from: json).ad)
        let defaults = UserDefaults(suiteName: "snap-\(UUID())")!
        let session = ViewingSession(creative: creative, mediaFile: media,
                                     api: APIClient(configuration: .init(serverURL: URL(string: "https://n.test")!, defaults: defaults)))

        let renderer = ImageRenderer(content: RewardedAdView(session: session).frame(width: 1024, height: 640).environment(\.colorScheme, .dark))
        renderer.scale = 1
        let image = try #require(renderer.nsImage)
        let out = dir.appendingPathComponent("rewarded-image-ad.png")
        try NSBitmapImageRep(data: image.tiffRepresentation!)!.representation(using: .png, properties: [:])!.write(to: out)
        print("snapshot:", out.path)
    }
}
#endif
