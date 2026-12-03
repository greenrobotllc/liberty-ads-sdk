import AVFoundation
import Foundation
#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Drives one showing of an ad: playback, the viewing clock, start/complete calls, close.
@MainActor
final class ViewingSession: ObservableObject {
    enum RewardState: Equatable {
        case pending
        case granting
        case granted(Reward)
        case refused(String)
    }

    let creative: RewardedCreative
    let mediaFile: URL
    let player: AVPlayer?
    private let api: APIClient

    /// Seconds the ad has actually been on screen and playing, with the app in front.
    @Published private(set) var watched: Double = 0
    @Published private(set) var rewardState: RewardState = .pending
    @Published private(set) var mediaEnded = false
    @Published var isMuted = false { didSet { player?.isMuted = isMuted } }
    @Published var confirmingClose = false

    private var appActive = true
    private var started = false
    private var clicked = false
    private var ticker: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private var onFinish: ((RewardOutcome) -> Void)?

    init(creative: RewardedCreative, mediaFile: URL, api: APIClient) {
        self.creative = creative
        self.mediaFile = mediaFile
        self.api = api
        self.player = creative.format == .video ? AVPlayer(url: mediaFile) : nil
        player?.actionAtItemEnd = .pause
    }

    var secondsUntilReward: Int { max(0, Int((creative.minViewSeconds - watched).rounded(.up))) }
    var rewardEarned: Bool { if case .granted = rewardState { return true } else { return false } }

    /// Called by the presenter once the view is on screen.
    func begin(onFinish: @escaping (RewardOutcome) -> Void) {
        self.onFinish = onFinish
        observeAppState()
        if let item = player?.currentItem {
            observers.append(NotificationCenter.default.addObserver(
                forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
            ) { [weak self] _ in MainActor.assumeIsolated { self?.videoEnded() } })
        }
        player?.play()
        Task { await sendStart() }

        ticker = Task { [weak self] in
            let clock = ContinuousClock()
            var last = clock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                let now = clock.now
                let dt = (now - last) / .seconds(1)
                last = now
                self?.tick(dt)
            }
        }
    }

    private func tick(_ dt: Double) {
        // dt < 2: a stall (debugger, sleep) never counts as viewing.
        guard appActive, !mediaEnded, !confirmingClose, dt < 2 else { return }
        let playing = player.map { $0.timeControlStatus == .playing } ?? true
        guard playing else { return }
        watched += dt
        if creative.format == .image, watched >= creative.durationSeconds { mediaEnded = true }
        if rewardState == .pending, watched >= creative.minViewSeconds { grant() }
    }

    private func videoEnded() {
        mediaEnded = true
        // The clock samples every 200 ms; a video as long as min_view_seconds may end just short.
        if rewardState == .pending, watched + 1 >= creative.minViewSeconds { grant() }
    }

    private func sendStart() async {
        for attempt in 0..<3 {
            do {
                try await api.start(creative)
                started = true
                return
            } catch {
                try? await Task.sleep(for: .seconds(Double(attempt + 1)))
            }
        }
    }

    private func grant() {
        rewardState = .granting
        Task {
            // The server needs `start` before `complete`.
            if !started { await sendStart() }
            for attempt in 0..<3 {
                do {
                    switch try await api.complete(creative, watchedSeconds: watched) {
                    case .rewarded(let reward): rewardState = .granted(reward)
                    case .notRewarded(let reason): rewardState = .refused(reason)
                    case .dismissedEarly: rewardState = .refused("dismissed")
                    }
                    return
                } catch {
                    if attempt == 2 { rewardState = .refused("network: \(error)") }
                    try? await Task.sleep(for: .seconds(Double(attempt + 1)))
                }
            }
        }
    }

    func clickThrough() {
        player?.pause()
        let url = api.click(creative)
        #if canImport(AppKit) && !targetEnvironment(macCatalyst)
        NSWorkspace.shared.open(url)
        #elseif canImport(UIKit)
        UIApplication.shared.open(url)
        #endif
        clicked = true
    }

    func resume() { if !mediaEnded { player?.play() } }

    func replay() {
        mediaEnded = false
        player?.seek(to: .zero)
        player?.play()
    }

    /// Close button / Escape. Asks first if the reward has not been earned yet.
    func requestClose() {
        switch rewardState {
        case .pending:
            player?.pause()
            confirmingClose = true
        case .granting:
            // Reward is on its way: wait for it rather than dropping it.
            Task {
                while rewardState == .granting { try? await Task.sleep(for: .milliseconds(100)) }
                finish()
            }
        case .granted, .refused:
            finish()
        }
    }

    func finish() {
        guard let onFinish else { return }
        self.onFinish = nil
        ticker?.cancel()
        player?.pause()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        switch rewardState {
        case .granted(let reward): onFinish(.rewarded(reward))
        case .refused(let reason): onFinish(.notRewarded(reason: reason))
        case .pending, .granting: onFinish(.dismissedEarly)
        }
    }

    private func observeAppState() {
        let center = NotificationCenter.default
        #if canImport(AppKit) && !targetEnvironment(macCatalyst)
        let resign = NSApplication.didResignActiveNotification
        let become = NSApplication.didBecomeActiveNotification
        #elseif canImport(UIKit)
        let resign = UIApplication.willResignActiveNotification
        let become = UIApplication.didBecomeActiveNotification
        #endif
        observers.append(center.addObserver(forName: resign, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.appActive = false
                self?.player?.pause()
            }
        })
        observers.append(center.addObserver(forName: become, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.appActive = true
                if !self.confirmingClose { self.resume() }
            }
        })
    }
}
