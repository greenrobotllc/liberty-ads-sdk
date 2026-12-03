import AVFoundation
import SwiftUI

/// Full-window rewarded ad UI. Shown by `Presenter`; not public API.
struct RewardedAdView: View {
    @ObservedObject var session: ViewingSession

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            media
            if session.mediaEnded { endCard.transition(.opacity) }
            VStack(spacing: 0) {
                topBar
                Spacer()
                if !session.mediaEnded { bottomBar }
            }
            .padding(16)
        }
        .animation(.easeInOut(duration: 0.25), value: session.mediaEnded)
        .alert("Close this ad?", isPresented: $session.confirmingClose) {
            Button("Keep watching", role: .cancel) { session.resume() }
            Button("Close", role: .destructive) { session.finish() }
        } message: {
            Text("You won't get the reward if you close it now.")
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Advertisement")
    }

    @ViewBuilder private var media: some View {
        switch session.creative.format {
        case .video:
            if let player = session.player { PlayerLayerView(player: player).ignoresSafeArea() }
        case .image:
            if let image = PlatformImage(contentsOfFile: session.mediaFile.path) {
                Image(platformImage: image).resizable().aspectRatio(contentMode: .fit)
            }
        }
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            Text("Ad")
                .font(.caption.bold())
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Color.yellow, in: RoundedRectangle(cornerRadius: 4))
                .foregroundStyle(.black)
            rewardPill
            Spacer()
            if session.player != nil {
                circleButton(session.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                             label: session.isMuted ? "Unmute" : "Mute") { session.isMuted.toggle() }
            }
            circleButton("xmark", label: "Close ad") { session.requestClose() }
                .keyboardShortcut(.cancelAction)
        }
    }

    @ViewBuilder private var rewardPill: some View {
        let text: String = switch session.rewardState {
        case .pending: "Reward in \(session.secondsUntilReward)s"
        case .granting: "Granting reward…"
        case .granted(let r): "Reward earned: \(r.amount) \(r.type)"
        case .refused: "No reward this time"
        }
        Label(text, systemImage: session.rewardEarned ? "checkmark.circle.fill" : "gift.fill")
            .font(.callout.weight(.semibold))
            .monospacedDigit()
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(.black.opacity(0.6), in: Capsule())
            .foregroundStyle(.white)
            .accessibilityAddTraits(.updatesFrequently)
    }

    private var bottomBar: some View {
        HStack(spacing: 12) {
            icon(size: 44)
            VStack(alignment: .leading, spacing: 2) {
                if let headline = session.creative.headline { Text(headline).font(.headline) }
                if let body = session.creative.body { Text(body).font(.subheadline).lineLimit(2) }
            }
            .foregroundStyle(.white)
            Spacer()
            ctaButton
        }
        .padding(12)
        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 12))
    }

    private var endCard: some View {
        ZStack {
            Color.black.opacity(0.85).ignoresSafeArea()
            VStack(spacing: 14) {
                icon(size: 96)
                if let headline = session.creative.headline { Text(headline).font(.largeTitle.bold()) }
                if let body = session.creative.body {
                    Text(body).font(.title3).multilineTextAlignment(.center).frame(maxWidth: 520)
                }
                ctaButton.controlSize(.large)
                HStack(spacing: 16) {
                    if session.player != nil { Button("Replay") { session.replay() } }
                    Button(session.rewardEarned ? "Collect reward" : "Close") { session.requestClose() }
                        .keyboardShortcut(.defaultAction)
                }
            }
            .foregroundStyle(.white)
            .padding(32)
        }
    }

    private var ctaButton: some View {
        Button(session.creative.cta ?? "Learn more") { session.clickThrough() }
            .buttonStyle(.borderedProminent)
    }

    @ViewBuilder private func icon(size: CGFloat) -> some View {
        if let url = session.creative.iconURL {
            AsyncImage(url: url) { $0.resizable() } placeholder: { Color.gray.opacity(0.3) }
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.22))
                .accessibilityHidden(true)
        }
    }

    private func circleButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .bold))
                .frame(width: 32, height: 32)
                .background(.black.opacity(0.6), in: Circle())
                .foregroundStyle(.white)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

// MARK: - Platform shims

#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
typealias PlatformImage = NSImage
extension Image { init(platformImage: NSImage) { self.init(nsImage: platformImage) } }

struct PlayerLayerView: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> PlayerNSView { PlayerNSView(player: player) }
    func updateNSView(_ view: PlayerNSView, context: Context) {}
}

final class PlayerNSView: NSView {
    private let playerLayer = AVPlayerLayer()
    init(player: AVPlayer) {
        super.init(frame: .zero)
        wantsLayer = true
        playerLayer.player = player
        playerLayer.videoGravity = .resizeAspect
        layer?.addSublayer(playerLayer)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    override func layout() { super.layout(); playerLayer.frame = bounds }
}
#elseif canImport(UIKit)
import UIKit
typealias PlatformImage = UIImage
extension Image { init(platformImage: UIImage) { self.init(uiImage: platformImage) } }

struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    func makeUIView(context: Context) -> PlayerUIView { PlayerUIView(player: player) }
    func updateUIView(_ view: PlayerUIView, context: Context) {}
}

final class PlayerUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    init(player: AVPlayer) {
        super.init(frame: .zero)
        let layer = self.layer as! AVPlayerLayer
        layer.player = player
        layer.videoGravity = .resizeAspect
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}
#endif
