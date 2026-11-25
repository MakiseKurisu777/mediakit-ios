import AVKit
import SwiftUI
import UIKit

@MainActor
final class PlayerOrientationDelegate: NSObject, UIApplicationDelegate {
    private static var requested: UIInterfaceOrientationMask?
    private static var requestID = UUID()
    private static var motionObserver: NSObjectProtocol?
    private static var startingOrientation: UIDeviceOrientation?

    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        let idiom = window?.traitCollection.userInterfaceIdiom ?? UIDevice.current.userInterfaceIdiom
        return idiom == .pad ? .all : Self.requested ?? .allButUpsideDown
    }

    private static var scene: UIWindowScene? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive && $0.keyWindow != nil }
    }

    static func rotate(to target: UIInterfaceOrientationMask, in scene: UIWindowScene) {
        stopMotionObservation()
        let generation = UUID()
        requestID = generation
        let previous = requested
        if scene.traitCollection.userInterfaceIdiom == .phone { requested = target }
        refreshControllers(in: scene)
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: target)) { _ in
            Task { @MainActor in
                guard requestID == generation else { return }
                requested = previous
                refreshControllers(in: scene)
            }
        }
    }

    static func keepOrientationOnDismiss() {
        guard requested != nil, motionObserver == nil else { return }
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        let physical = UIDevice.current.orientation
        startingOrientation = physical.isValidInterfaceOrientation ? physical : nil
        motionObserver = NotificationCenter.default.addObserver(
            forName: UIDevice.orientationDidChangeNotification, object: UIDevice.current, queue: .main
        ) { _ in
            Task { @MainActor in
                guard motionObserver != nil else { return }
                let physical = UIDevice.current.orientation
                guard physical.isValidInterfaceOrientation else { return }
                guard let startingOrientation else { Self.startingOrientation = physical; return }
                guard physical != startingOrientation else { return }
                requested = nil
                stopMotionObservation()
                if let scene { refreshControllers(in: scene) }
            }
        }
    }

    private static func stopMotionObservation() {
        guard let motionObserver else { return }
        NotificationCenter.default.removeObserver(motionObserver)
        Self.motionObserver = nil
        startingOrientation = nil
        UIDevice.current.endGeneratingDeviceOrientationNotifications()
    }

    private static func refreshControllers(in scene: UIWindowScene) {
        guard let root = scene.keyWindow?.rootViewController else { return }
        root.setNeedsUpdateOfSupportedInterfaceOrientations()
        var controller = root
        while let next = controller.presentedViewController { controller = next }
        if controller !== root { controller.setNeedsUpdateOfSupportedInterfaceOrientations() }
    }
}

struct MoviePlaybackRequest: Identifiable {
    let id = UUID()
    let url: URL
    var landscape = false
}

struct MoviePlayerPresenter: UIViewControllerRepresentable {
    @Binding var request: MoviePlaybackRequest?

    func makeUIViewController(context: Context) -> UIViewController { UIViewController() }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func updateUIViewController(_ anchor: UIViewController, context: Context) {
        guard let request, context.coordinator.pending != request.id else { return }
        let coordinator = context.coordinator
        coordinator.pending = request.id
        Task { @MainActor in
            guard self.request?.id == request.id else { return }
            self.request = nil
            guard let window = anchor.view.window, let scene = window.windowScene,
                  var presenter = window.rootViewController else { return }
            while let presented = presenter.presentedViewController { presenter = presented }
            guard !presenter.isBeingDismissed, !(presenter is AVPlayerViewController) else { return }

            let controller = AVPlayerViewController()
            let player = AVPlayer(url: request.url)
            controller.player = player
            controller.delegate = coordinator
            controller.modalPresentationStyle = .fullScreen
            presenter.present(controller, animated: true) {
                if request.landscape {
                    PlayerOrientationDelegate.rotate(to: .landscapeRight, in: scene)
                }
                player.play()
            }
        }
    }

    final class Coordinator: NSObject, AVPlayerViewControllerDelegate {
        var pending: UUID?

        func playerViewController(
            _ playerViewController: AVPlayerViewController,
            willEndFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator
        ) {
            coordinator.animate(alongsideTransition: nil) { context in
                guard !context.isCancelled else { return }
                Task { @MainActor in PlayerOrientationDelegate.keepOrientationOnDismiss() }
            }
        }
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
