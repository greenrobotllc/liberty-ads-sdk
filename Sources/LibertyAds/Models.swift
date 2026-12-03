import Foundation

/// What the player earns, as configured on the ad unit.
public struct Reward: Sendable, Equatable {
    public let type: String
    public let amount: Int
    /// Server transaction id; use it to de-duplicate grants on your own backend.
    public let transactionID: String
    /// Signed receipt (`payload.signature`) a backend can verify with the unit secret.
    public let receipt: String?
}

/// The result of showing a rewarded ad.
public enum RewardOutcome: Sendable, Equatable {
    /// The ad was watched long enough and the server confirmed the reward.
    case rewarded(Reward)
    /// The player closed the ad before earning the reward.
    case dismissedEarly
    /// Watched, but the server refused the reward (e.g. daily cap). `reason` is for logs.
    case notRewarded(reason: String)
}

public enum RewardedAdError: Error, Sendable, Equatable {
    /// `LibertyAds.configure` was not called.
    case notConfigured
    /// The server had no ad for this unit right now. Hide the "watch an ad" offer and retry later.
    case noFill
    /// `present()` was called before a successful `load()`, or the ad was already shown.
    case notReady
    /// The loaded ad expired before it was shown; call `load()` again.
    case expired
    /// The unit id is unknown or disabled on the server.
    case unknownUnit
    /// Too many requests; try again after the given number of seconds.
    case rateLimited(retryAfter: TimeInterval?)
    /// No window or view controller to present in.
    case noPresentationContext
    case invalidResponse(String)
    case network(String)
}

/// The rewarded creative as sent by the server (PROTOCOL.md §1).
public struct RewardedCreative: Sendable, Decodable, Equatable {
    public enum Format: String, Sendable, Decodable { case video, image }

    public let id: String
    public let format: Format
    public let mediaURL: URL
    public let mediaType: String?
    public let width: Int?
    public let height: Int?
    public let durationSeconds: Double
    public let minViewSeconds: Double
    public let headline: String?
    public let body: String?
    public let cta: String?
    public let iconURL: URL?
    public let advertiser: String?
    public let rewardType: String
    public let rewardAmount: Int
    public let expiresAt: Date
    let clickURL: URL
    let startURL: URL
    let completeURL: URL

    enum CodingKeys: String, CodingKey {
        case id, format, width, height, headline, body, cta, advertiser, reward
        case mediaURL = "media_url"
        case mediaType = "media_type"
        case durationSeconds = "duration_seconds"
        case minViewSeconds = "min_view_seconds"
        case iconURL = "icon_url"
        case clickURL = "click_url"
        case startURL = "start_url"
        case completeURL = "complete_url"
        case expiresAt = "expires_at"
    }

    struct RewardInfo: Decodable { let type: String; let amount: Int }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        format = try c.decode(Format.self, forKey: .format)
        mediaURL = try c.decode(URL.self, forKey: .mediaURL)
        mediaType = try c.decodeIfPresent(String.self, forKey: .mediaType)
        width = try c.decodeIfPresent(Int.self, forKey: .width)
        height = try c.decodeIfPresent(Int.self, forKey: .height)
        durationSeconds = max(1, try c.decode(Double.self, forKey: .durationSeconds))
        // Never ask for more viewing than the ad lasts.
        minViewSeconds = min(max(0, try c.decode(Double.self, forKey: .minViewSeconds)), durationSeconds)
        headline = try c.decodeIfPresent(String.self, forKey: .headline)
        body = try c.decodeIfPresent(String.self, forKey: .body)
        cta = try c.decodeIfPresent(String.self, forKey: .cta)
        iconURL = try c.decodeIfPresent(URL.self, forKey: .iconURL)
        advertiser = try c.decodeIfPresent(String.self, forKey: .advertiser)
        let reward = try c.decode(RewardInfo.self, forKey: .reward)
        rewardType = reward.type
        rewardAmount = reward.amount
        expiresAt = try c.decode(Date.self, forKey: .expiresAt)
        clickURL = try c.decode(URL.self, forKey: .clickURL)
        startURL = try c.decode(URL.self, forKey: .startURL)
        completeURL = try c.decode(URL.self, forKey: .completeURL)

        for url in [mediaURL, clickURL, startURL, completeURL] + [iconURL].compactMap({ $0 })
        where !LibertyAds.isAllowed(url) {
            throw DecodingError.dataCorruptedError(
                forKey: .mediaURL, in: c, debugDescription: "Refusing non-HTTPS URL \(url)")
        }
    }
}

/// Top-level ad response: a server-resolved ad, or (adserver, iOS/Android) a client SDK instruction.
struct AdEnvelope: Decodable {
    let source: String
    let ad: RewardedCreative?
    let network: String?
}

struct CompleteResponse: Decodable {
    struct RewardInfo: Decodable { let type: String; let amount: Int }
    let rewarded: Bool
    let reward: RewardInfo?
    let transactionID: String?
    let receipt: String?
    let reason: String?

    enum CodingKeys: String, CodingKey {
        case rewarded, reward, receipt, reason
        case transactionID = "transaction_id"
    }
}
