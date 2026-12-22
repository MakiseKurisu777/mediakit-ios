import AVKit
import SwiftUI
import UIKit

@MainActor
final class PlayerOrientationDelegate: NSObject, UIApplicationDelegate {
    private static var playerMask: UIInterfaceOrientationMask?
    private static var requestID = UUID()

    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        let idiom = window?.traitCollection.userInterfaceIdiom ?? UIDevice.current.userInterfaceIdiom
        return idiom == .pad ? .all : Self.playerMask ?? .allButUpsideDown
    }

    static func enterLandscape(in scene: UIWindowScene) -> UIInterfaceOrientationMask? {
        guard scene.traitCollection.userInterfaceIdiom == .phone else { return nil }
        let before = currentOrientation(in: scene)
        let origin: UIInterfaceOrientationMask
        switch before {
        case .landscapeLeft: origin = .landscapeLeft
        case .landscapeRight: origin = .landscapeRight
        default: origin = .portrait
        }
        apply(before.isLandscape ? origin : .landscapeRight, in: scene, restoring: false)
        return origin
    }

    static func restore(_ target: UIInterfaceOrientationMask, in scene: UIWindowScene) {
        apply(target, in: scene, restoring: true)
    }

    private static func apply(_ target: UIInterfaceOrientationMask, in scene: UIWindowScene, restoring: Bool) {
        let id = UUID()
        requestID = id
        playerMask = target
        refreshControllers(in: scene)
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: target)) { error in
            Task { @MainActor in
                guard requestID == id else { return }
                DownloadLog.write("更新播放方向失败：\(error.localizedDescription)", source: .playback, issue: true)
                playerMask = nil
                refreshControllers(in: scene)
            }
        }
        guard restoring else { return }
        Task { @MainActor in
            for _ in 0..<12 {
                try? await Task.sleep(for: .milliseconds(100))
                guard requestID == id, playerMask != nil else { return }
                let current = currentOrientation(in: scene)
                if (target == .portrait && current == .portrait)
                    || (target == .landscapeLeft && current == .landscapeLeft)
                    || (target == .landscapeRight && current == .landscapeRight) { break }
            }
            guard requestID == id else { return }
            playerMask = nil
            refreshControllers(in: scene)
        }
    }

    private static func currentOrientation(in scene: UIWindowScene) -> UIInterfaceOrientation {
        if #available(iOS 26, *) { return scene.effectiveGeometry.interfaceOrientation }
        return scene.interfaceOrientation
    }

    private static func refreshControllers(in scene: UIWindowScene) {
        var controller = scene.keyWindow?.rootViewController
        while let current = controller {
            current.setNeedsUpdateOfSupportedInterfaceOrientations()
            controller = current.presentedViewController
        }
    }
}

struct MoviePlaybackRequest: Identifiable {
    let id = UUID()
    let url: URL
    var landscape = false
}

struct MoviePlayerPresenter: ViewModifier {
    @Binding var request: MoviePlaybackRequest?

    func body(content: Content) -> some View {
        content.background {
            MoviePresentationAnchor(request: $request)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

@MainActor
private final class MoviePlaybackRotation {
    private weak var scene: UIWindowScene?
    private var original: UIInterfaceOrientationMask?

    func enter(_ scene: UIWindowScene) {
        guard original == nil else { return }
        self.scene = scene
        original = PlayerOrientationDelegate.enterLandscape(in: scene)
    }

    func restore() {
        if let original, let scene { PlayerOrientationDelegate.restore(original, in: scene) }
        original = nil
        scene = nil
    }
}

private struct MoviePresentationAnchor: UIViewControllerRepresentable {
    @Binding var request: MoviePlaybackRequest?

    func makeUIViewController(context: Context) -> MoviePresenterController { MoviePresenterController() }

    func updateUIViewController(_ controller: MoviePresenterController, context: Context) {
        controller.onDismiss = { id in
            if request?.id == id { request = nil }
        }
        controller.desired = request
        Task { @MainActor in controller.presentIfNeeded() }
    }

    static func dismantleUIViewController(_ controller: MoviePresenterController, coordinator: ()) {
        controller.desired = nil
        controller.dismissPlayer()
    }
}

private final class MoviePresenterController: UIViewController, AVPlayerViewControllerDelegate, UIAdaptivePresentationControllerDelegate {
    var desired: MoviePlaybackRequest?
    var onDismiss: ((UUID) -> Void)?

    private let rotation = MoviePlaybackRotation()
    private var activeID: UUID?
    private var playback: UIViewController?

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        finishIfDismissed()
        presentIfNeeded()
    }

    func presentIfNeeded() {
        guard let request = desired, activeID == nil, let scene = viewIfLoaded?.window?.windowScene else { return }
        var host: UIViewController = self
        while let parent = host.parent { host = parent }
        guard host.presentedViewController == nil else { return }
        activeID = request.id

        guard FrameInterpolationPreference.isEnabled else {
            presentSystem(request, host: host, scene: scene)
            return
        }
        if #available(iOS 26.0, *) {
            guard FrameInterpolationSupport.isAvailable else {
                presentSystem(request, host: host, scene: scene)
                return
            }
            Task { @MainActor [weak self, weak host] in
                let eligible = await FrameInterpolationSupport.isEligible(url: request.url)
                guard let self, let host else { return }
                guard self.activeID == request.id, self.desired?.id == request.id, host.presentedViewController == nil else {
                    if self.activeID == request.id {
                        self.activeID = nil
                        self.presentIfNeeded()
                    }
                    return
                }
                if eligible {
                    if #available(iOS 26.0, *) {
                        self.presentInterpolated(request, host: host, scene: scene)
                    } else {
                        self.presentSystem(request, host: host, scene: scene)
                    }
                } else {
                    self.presentSystem(request, host: host, scene: scene)
                }
            }
        } else {
            presentSystem(request, host: host, scene: scene)
        }
    }

    private func presentSystem(_ request: MoviePlaybackRequest, host: UIViewController, scene: UIWindowScene) {
        let controller = AVPlayerViewController()
        controller.player = AVPlayer(url: request.url)
        controller.delegate = self
        controller.modalPresentationStyle = .fullScreen
        playback = controller
        host.present(controller, animated: true) { [weak self, weak controller] in
            guard let self, let controller, playback === controller else { return }
            if request.landscape { rotation.enter(scene) }
            controller.player?.play()
        }
        controller.presentationController?.delegate = self
    }

    @available(iOS 26.0, *)
    private func presentInterpolated(_ request: MoviePlaybackRequest, host: UIViewController, scene: UIWindowScene) {
        let controller = InterpolatedMoviePlayerController(url: request.url)
        controller.onClose = { [weak self] in self?.dismissPlayer(animated: true) }
        controller.modalPresentationStyle = .fullScreen
        playback = controller
        host.present(controller, animated: true) { [weak self, weak controller] in
            guard let self, let controller, playback === controller else { return }
            if request.landscape { rotation.enter(scene) }
            controller.startPlayback()
        }
    }

    func dismissPlayer(animated: Bool = false) {
        guard let playback else { return }
        playback.dismiss(animated: animated) { [weak self] in self?.finish() }
    }

    func playerViewController(
        _ playerViewController: AVPlayerViewController,
        willEndFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator
    ) {
        coordinator.animate(alongsideTransition: nil) { [weak self] context in
            if !context.isCancelled { self?.finishIfDismissed() }
        }
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        finishIfDismissed()
    }

    private func finishIfDismissed() {
        guard let playback,
              playback.presentingViewController == nil || playback.isBeingDismissed else { return }
        finish()
    }

    private func finish() {
        guard let id = activeID else { return }
        if let system = playback as? AVPlayerViewController {
            system.player?.pause()
            system.player = nil
        }
        activeID = nil
        playback = nil
        if desired?.id == id { desired = nil }
        rotation.restore()
        onDismiss?(id)
    }
}

struct PressFeedback: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(!enabled ? 0.32 : (configuration.isPressed ? 0.62 : 1))
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.89 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: configuration.isPressed)
    }
}
