import SwiftUI

#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
/// The window whose content the ad covers.
public typealias PresentationContext = NSWindow
#elseif canImport(UIKit)
import UIKit
/// The view controller the ad is presented from.
public typealias PresentationContext = UIViewController
#endif

@MainActor
enum Presenter {
    static func present(_ session: ViewingSession, in context: PresentationContext?) async throws -> RewardOutcome {
        #if canImport(AppKit) && !targetEnvironment(macCatalyst)
        guard let window = context ?? NSApp.keyWindow ?? NSApp.mainWindow
                ?? NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }),
              let content = window.contentView else {
            throw RewardedAdError.noPresentationContext
        }
        // An overlay inside the game's own window: works in full screen and above SpriteKit,
        // SceneKit, Metal and web views alike.
        let host = NSHostingView(rootView: RewardedAdView(session: session))
        host.frame = content.bounds
        host.autoresizingMask = [.width, .height]
        content.addSubview(host, positioned: .above, relativeTo: nil)
        let previousResponder = window.firstResponder
        window.makeFirstResponder(host)
        NSCursor.unhide()

        return await withCheckedContinuation { continuation in
            session.begin { outcome in
                host.removeFromSuperview()
                window.makeFirstResponder(previousResponder)
                continuation.resume(returning: outcome)
            }
        }
        #elseif canImport(UIKit)
        guard let presenter = context ?? topViewController() else { throw RewardedAdError.noPresentationContext }
        let controller = UIHostingController(rootView: RewardedAdView(session: session))
        controller.modalPresentationStyle = .overFullScreen
        controller.modalTransitionStyle = .crossDissolve
        controller.view.backgroundColor = .black

        return await withCheckedContinuation { continuation in
            presenter.present(controller, animated: true) {
                session.begin { outcome in
                    controller.dismiss(animated: true) { continuation.resume(returning: outcome) }
                }
            }
        }
        #endif
    }

    #if canImport(UIKit) && !(canImport(AppKit) && !targetEnvironment(macCatalyst))
    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow)
            ?? scenes.first(where: { $0.activationState == .foregroundActive })?.windows.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }
    #endif
}

// MARK: - SwiftUI convenience

public extension View {
    /// Shows `ad` over this view's window when `isPresented` becomes true.
    ///
    /// ```swift
    /// .rewardedAd(ad, isPresented: $showAd) { outcome in
    ///     if case .rewarded(let r) = outcome { coins += r.amount }
    /// }
    /// ```
    func rewardedAd(_ ad: RewardedAd, isPresented: Binding<Bool>,
                    onFinish: @escaping @MainActor (Result<RewardOutcome, RewardedAdError>) -> Void) -> some View {
        modifier(RewardedAdModifier(ad: ad, isPresented: isPresented, onFinish: onFinish))
    }
}

private struct RewardedAdModifier: ViewModifier {
    let ad: RewardedAd
    @Binding var isPresented: Bool
    let onFinish: @MainActor (Result<RewardOutcome, RewardedAdError>) -> Void

    func body(content: Content) -> some View {
        content.onChange(of: isPresented) { _, show in
            guard show else { return }
            Task { @MainActor in
                do { onFinish(.success(try await ad.present())) }
                catch let error as RewardedAdError { onFinish(.failure(error)) }
                catch { onFinish(.failure(.network(error.localizedDescription))) }
                isPresented = false
            }
        }
    }
}
