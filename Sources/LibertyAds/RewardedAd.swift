import Foundation

/// One rewarded ad: `load()` it ahead of time, then `present()` when the player opts in.
///
/// Each instance shows one ad. After `present()` returns, call `load()` again for the next one.
@MainActor
public final class RewardedAd {
    public enum State: Sendable, Equatable { case idle, loading, ready, showing, finished }

    public let unitID: String
    /// Your player id, passed to the server-side reward callback.
    public var userID: String?
    /// Opaque string passed to the server-side reward callback (≤ 1024 chars).
    public var customData: String?

    public private(set) var state: State = .idle
    public private(set) var creative: RewardedCreative?

    /// True when an ad is loaded, its media is cached, and it has not expired.
    public var isReady: Bool {
        state == .ready && creative.map { $0.expiresAt > Date() } == true
    }

    private var mediaFile: URL?
    private let explicitConfiguration: LibertyAds.Configuration?
    private let sessionOverride: URLSession?

    public init(unitID: String, userID: String? = nil, customData: String? = nil,
                configuration: LibertyAds.Configuration? = nil) {
        self.unitID = unitID
        self.userID = userID
        self.customData = customData
        self.explicitConfiguration = configuration
        self.sessionOverride = nil
    }

    init(unitID: String, configuration: LibertyAds.Configuration, session: URLSession) {
        self.unitID = unitID
        self.explicitConfiguration = configuration
        self.sessionOverride = session
    }

    private func client() throws -> APIClient {
        guard let configuration = explicitConfiguration ?? LibertyAds.configuration else {
            throw RewardedAdError.notConfigured
        }
        return APIClient(configuration: configuration, session: sessionOverride)
    }

    /// Fetches an ad and caches its media. Throws `RewardedAdError.noFill` when there is none.
    public func load() async throws {
        guard state != .loading, state != .showing else { return }
        state = .loading
        do {
            let api = try client()
            let ad = try await api.requestAd(unitID: unitID, userID: userID, customData: customData)
            let file = try await api.prefetch(ad.mediaURL)
            creative = ad
            mediaFile = file
            state = .ready
        } catch {
            state = .idle
            throw error
        }
    }

    /// Shows the ad full-window over your game and returns when the player closes it.
    ///
    /// Pause your game and its audio before calling, and release any captured mouse pointer.
    /// - Parameter context: the window (macOS) or view controller (iOS/Catalyst) to cover;
    ///   defaults to the key window / top view controller.
    @discardableResult
    public func present(in context: PresentationContext? = nil) async throws -> RewardOutcome {
        guard state == .ready, let creative, let mediaFile else { throw RewardedAdError.notReady }
        guard creative.expiresAt > Date() else {
            state = .idle
            throw RewardedAdError.expired
        }
        let api = try client()
        state = .showing
        defer { state = .finished }

        let session = ViewingSession(creative: creative, mediaFile: mediaFile, api: api)
        return try await Presenter.present(session, in: context)
    }
}
