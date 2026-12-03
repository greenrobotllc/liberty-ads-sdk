import Foundation

/// Entry point: configure once at launch, then create `RewardedAd`s.
///
/// ```swift
/// LibertyAds.configure(serverURL: URL(string: "https://ads.example.com")!)
/// let ad = RewardedAd(unitID: "rz_abc123")
/// try await ad.load()
/// if case .rewarded(let reward) = try await ad.present() { coins += reward.amount }
/// ```
public enum LibertyAds {
    public static let sdkVersion = "1.0.0"

    // UserDefaults is documented thread-safe.
    public struct Configuration: @unchecked Sendable {
        /// The adserver (mediation) or the Liberty Ad Network base URL. HTTPS required
        /// except for local development hosts (localhost, 127.0.0.1, *.test, *.localhost).
        public var serverURL: URL
        /// Request timeout for ad requests and tracking calls.
        public var timeout: TimeInterval
        /// Where the random install id is kept.
        public var defaults: UserDefaults

        public init(serverURL: URL, timeout: TimeInterval = 10, defaults: UserDefaults = .standard) {
            self.serverURL = serverURL
            self.timeout = timeout
            self.defaults = defaults
        }
    }

    nonisolated(unsafe) private static var _configuration: Configuration?
    private static let lock = NSLock()

    /// Call once, early (e.g. in `App.init` or `applicationDidFinishLaunching`).
    public static func configure(serverURL: URL, timeout: TimeInterval = 10) {
        configure(Configuration(serverURL: serverURL, timeout: timeout))
    }

    public static func configure(_ configuration: Configuration) {
        lock.lock(); defer { lock.unlock() }
        _configuration = configuration
    }

    static var configuration: Configuration? {
        lock.lock(); defer { lock.unlock() }
        return _configuration
    }

    private static let deviceIDKey = "com.greenrobot.libertyads.device-id"

    /// A random id made on first use and kept in UserDefaults. Not a hardware or advertising id:
    /// it resets when the app's data is removed, and it is never shared across apps.
    static func deviceID(in defaults: UserDefaults) -> String {
        lock.lock(); defer { lock.unlock() }
        if let existing = defaults.string(forKey: deviceIDKey), UUID(uuidString: existing) != nil {
            return existing
        }
        let id = UUID().uuidString.lowercased()
        defaults.set(id, forKey: deviceIDKey)
        return id
    }

    static var platform: String {
        #if targetEnvironment(macCatalyst)
        return "catalyst"
        #elseif os(macOS)
        return "macos"
        #elseif os(visionOS)
        return "visionos"
        #elseif os(iOS)
        return "ios"
        #else
        return "other"
        #endif
    }

    /// True for URLs the SDK will load or call: https, or http on a local development host.
    static func isAllowed(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return false }
        if scheme == "https" { return true }
        guard scheme == "http" else { return false }
        return host == "localhost" || host == "127.0.0.1" || host == "::1"
            || host.hasSuffix(".localhost") || host.hasSuffix(".test")
    }
}
