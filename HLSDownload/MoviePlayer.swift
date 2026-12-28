import AVKit
import CoreMedia
import SwiftUI
import UIKit
import LocalPlayerEngine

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
    var url: URL
    var landscape = false
    var forceUniversal = false
    var playlist: [URL] = []
    var startPosition: Double? = nil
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
    private var pendingPresentationRetries = 0
    private var isSwitchingEngines = false

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        finishIfDismissed()
        presentIfNeeded()
    }

    func presentIfNeeded() {
        guard !isSwitchingEngines else { return }
        guard let request = desired, activeID == nil, let scene = viewIfLoaded?.window?.windowScene else { return }
        var host: UIViewController = self
        while let parent = host.parent { host = parent }
        guard host.presentedViewController == nil else {
            if pendingPresentationRetries < 25 {
                pendingPresentationRetries += 1
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    self?.presentIfNeeded()
                }
            }
            return
        }
        pendingPresentationRetries = 0
        activeID = request.id
        presentPlayer(request, host: host, scene: scene)
    }

    private func presentPlayer(_ request: MoviePlaybackRequest, host: UIViewController, scene: UIWindowScene) {
        let engine = MediaFileSupport.resolvedEngine(for: request.url, forceUniversal: request.forceUniversal)
        if engine == .universal {
            let notice: String? = nil
            presentUniversal(request, host: host, scene: scene, startTime: request.startPosition, launchNotice: notice)
        } else {
            var state = LocalPlayerHandoffState()
            if let st = request.startPosition, st.isFinite, st > 0 { state.time = st }
            presentInterpolation(request, host: host, scene: scene, handoff: state, autoFallback: true)
        }
    }

    private func presentInterpolation(_ request: MoviePlaybackRequest, host: UIViewController, scene: UIWindowScene,
                                      handoff: LocalPlayerHandoffState? = nil, autoFallback: Bool = true) {
        let playlistURLs = request.playlist.isEmpty ? MediaFileSupport.siblingVideos(for: request.url) : request.playlist
        let controller = InterpolatedMoviePlayerController(
            url: request.url,
            startLandscape: request.landscape,
            playlist: playlistURLs,
            initialState: handoff,
            autoFallbackToUniversal: autoFallback
        )
        controller.onClose = { [weak self] in self?.dismissPlayer(animated: true) }
        controller.onSwitchToSystem = { [weak self, weak host] time in
            guard let self, let host else { return }
            self.switchToSystem(request: request, host: host, scene: scene, startTime: time)
        }
        controller.onSwitchToUniversal = { [weak self, weak host] state in
            guard let self, let host else { return }
            self.switchToUniversal(request: request, host: host, scene: scene, handoff: state)
        }
        controller.onAutoFallbackToUniversal = { [weak self, weak host] state, reason in
            guard let self, let host else { return }
            self.switchToUniversal(request: request, host: host, scene: scene, handoff: state, notice: reason)
        }
        controller.onSelectMedia = { [weak self, weak host] url, state in
            guard let self, let host else { return }
            self.switchInterpolationItem(to: url, request: request, host: host, scene: scene, state: state)
        }
        controller.modalPresentationStyle = .fullScreen
        playback = controller
        host.present(controller, animated: true) { [weak self, weak controller] in
            guard let self, let controller, self.playback === controller else { return }
            controller.startPlayback()
        }
        controller.presentationController?.delegate = self
    }

    private func presentUniversal(_ request: MoviePlaybackRequest, host: UIViewController, scene: UIWindowScene,
                                  startTime: Double? = nil, handoff: LocalPlayerHandoffState? = nil,
                                  launchNotice: String? = nil) {
        let defaults = UserDefaults.standard
        var prefLang = defaults.string(forKey: PlayerPreferenceKey.preferredSubtitleLanguage) ?? "zh"
        if prefLang == "none" { prefLang = "" }
        let fontScale = defaults.double(forKey: PlayerPreferenceKey.subtitleFontScale)
        let doubleTap = defaults.double(forKey: PlayerPreferenceKey.doubleTapSeekSeconds)
        let playlistURLs = request.playlist.isEmpty ? MediaFileSupport.siblingVideos(for: request.url) : request.playlist
        let config = LocalPlaybackConfiguration(
            url: request.url,
            title: request.url.deletingPathExtension().lastPathComponent,
            startLandscape: request.landscape,
            playlist: playlistURLs.map { LocalPlaylistItem(url: $0) },
            autoLoadExternalSubtitles: defaults.bool(forKey: PlayerPreferenceKey.autoLoadExternalSubtitles),
            preferExternalSubtitles: defaults.bool(forKey: PlayerPreferenceKey.preferExternalSubtitles),
            preferredSubtitleLanguage: prefLang,
            resumePlayback: defaults.bool(forKey: PlayerPreferenceKey.resumePlayback),
            backgroundPlayback: defaults.bool(forKey: PlayerPreferenceKey.backgroundPlayback),
            autoPlayNext: defaults.bool(forKey: PlayerPreferenceKey.autoPlayNextEpisode),
            subtitleFontScale: fontScale > 0.2 ? fontScale : 1.0,
            doubleTapSeekSeconds: doubleTap > 0 ? doubleTap : 10,
            initialStartPosition: handoff?.time ?? startTime,
            initialHandoff: handoff,
            launchNotice: launchNotice
        )
        var callbacks = LocalPlayerCallbacks()
        callbacks.onClose = { [weak self] in self?.dismissPlayer(animated: true) }
        callbacks.provideExternalSubtitles = { videoURL in
            let langRaw = UserDefaults.standard.string(forKey: PlayerPreferenceKey.preferredSubtitleLanguage) ?? "zh"
            let lang = langRaw == "none" ? "" : langRaw
            return MediaFileSupport.externalSubtitles(for: videoURL, preferredLanguage: lang).map { m in
                LocalExternalSubtitle(
                    url: m.url,
                    label: m.suffix.isEmpty ? "同名外挂字幕" : "\(m.label)字幕",
                    languageCode: m.languageCode
                )
            }
        }
        callbacks.loadSavedProgress = { videoURL in
            guard let rec = PlaybackHistoryStore.shared.progress(for: videoURL) else { return nil }
            let sidecars = MediaFileSupport.externalSubtitles(for: videoURL)
            let extURL = rec.externalSubtitleURL(videoURL: videoURL, documentsURL: PlaybackHistoryStore.defaultDocumentsURL, sidecars: sidecars)
            return LocalSavedProgress(
                position: rec.position,
                duration: rec.duration,
                audioTrackID: rec.audioTrackID,
                subtitleTrackID: rec.subtitleTrackID,
                externalSubtitleURL: extURL,
                playbackRate: rec.playbackRate
            )
        }
        callbacks.onProgress = { snap in
            let docs = PlaybackHistoryStore.defaultDocumentsURL
            let key = MediaFileSupport.relativePath(of: snap.url, under: docs) ?? snap.url.lastPathComponent
            let ref = snap.externalSubtitleURL.map { PlaybackProgressRecord.makeExternalSubtitleRef(url: $0, videoURL: snap.url, documentsURL: docs) }
            PlaybackHistoryStore.shared.recordPlayback(
                relativePath: key,
                position: snap.position,
                duration: snap.duration,
                audioTrackID: snap.audioTrackID,
                subtitleTrackID: snap.subtitleTrackID,
                externalSubtitleRef: ref,
                clearExternalSubtitle: snap.externalSubtitleURL == nil,
                playbackRate: snap.playbackRate
            )
        }
        callbacks.onImportExternalSubtitle = { sourceURL in
            LocalMediaImporter.persistSubtitle(sourceURL)
        }
        if MediaFileSupport.isAVPlayerNativeContainer(request.url) && FrameInterpolationPreference.isEnabled {
            callbacks.onSwitchToInterpolation = { [weak self, weak host] state in
                guard let self, let host else { return }
                self.switchToInterpolation(request: request, host: host, scene: scene, handoff: state)
            }
        }
        let controller = LocalPlayerHostingController(configuration: config, callbacks: callbacks)
        controller.modalPresentationStyle = .fullScreen
        playback = controller
        host.present(controller, animated: true)
        controller.presentationController?.delegate = self
    }

    /// 切换引擎时播放器上可能还挂着 UIAlertController（补帧页“更多”菜单）或 SwiftUI sheet（全能页“更多”面板）。
    /// 等这层弹出层收起后再 dismiss 播放器并呈现新引擎，避免 “dismiss/present while a presentation is in progress”。
    private func runAfterPendingPresentationDismissal(_ controller: UIViewController, _ work: @escaping () -> Void) {
        let dismissWork = { controller.dismiss(animated: false, completion: work) }
        if controller.presentedViewController != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: dismissWork)
        } else {
            DispatchQueue.main.async(execute: dismissWork)
        }
    }

    private func switchToUniversal(request: MoviePlaybackRequest, host: UIViewController, scene: UIWindowScene,
                                   handoff: LocalPlayerHandoffState, notice: String? = nil) {
        guard let controller = playback else { return }
        isSwitchingEngines = true
        runAfterPendingPresentationDismissal(controller) { [weak self, weak host] in
            guard let self, let host else { self?.isSwitchingEngines = false; return }
            self.playback = nil
            self.activeID = request.id
            var next = request
            next.forceUniversal = true
            self.presentUniversal(next, host: host, scene: scene, startTime: handoff.time, handoff: handoff, launchNotice: notice)
            self.isSwitchingEngines = false
        }
    }

    private func switchToInterpolation(request: MoviePlaybackRequest, host: UIViewController, scene: UIWindowScene,
                                       handoff: LocalPlayerHandoffState) {
        guard let controller = playback else { return }
        isSwitchingEngines = true
        runAfterPendingPresentationDismissal(controller) { [weak self, weak host] in
            guard let self, let host else { self?.isSwitchingEngines = false; return }
            self.playback = nil
            self.activeID = request.id
            var next = request
            next.forceUniversal = false
            self.presentInterpolation(next, host: host, scene: scene, handoff: handoff, autoFallback: false)
            self.isSwitchingEngines = false
        }
    }

    private func switchInterpolationItem(to url: URL, request: MoviePlaybackRequest, host: UIViewController,
                                         scene: UIWindowScene, state: LocalPlayerHandoffState) {
        guard let controller = playback else { return }
        isSwitchingEngines = true
        runAfterPendingPresentationDismissal(controller) { [weak self, weak host] in
            guard let self, let host else { self?.isSwitchingEngines = false; return }
            self.playback = nil
            self.activeID = request.id
            var next = request
            next.url = url
            self.presentInterpolation(next, host: host, scene: scene, handoff: state, autoFallback: true)
            self.isSwitchingEngines = false
        }
    }

    private func switchToSystem(
        request: MoviePlaybackRequest,
        host: UIViewController,
        scene: UIWindowScene,
        startTime: CMTime
    ) {
        guard let controller = playback else { return }
        isSwitchingEngines = true
        runAfterPendingPresentationDismissal(controller) { [weak self, weak host] in
            guard let self, let host else { self?.isSwitchingEngines = false; return }
            self.playback = nil
            self.activeID = request.id
            self.presentSystem(request, host: host, scene: scene, startTime: startTime)
            self.isSwitchingEngines = false
        }
    }

    private func presentSystem(
        _ request: MoviePlaybackRequest,
        host: UIViewController,
        scene: UIWindowScene,
        startTime: CMTime? = nil
    ) {
        let player = AVPlayer(url: request.url)
        if let startTime, startTime.isValid, startTime.seconds.isFinite, startTime.seconds > 0 {
            player.seek(to: startTime, toleranceBefore: .zero, toleranceAfter: .zero)
        }
        let controller = AVPlayerViewController()
        controller.player = player
        controller.delegate = self
        controller.modalPresentationStyle = .fullScreen
        playback = controller
        host.present(controller, animated: true) { [weak self, weak controller] in
            guard let self, let controller, self.playback === controller else { return }
            if request.landscape { rotation.enter(scene) }
            player.play()
        }
        controller.presentationController?.delegate = self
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
        guard !isSwitchingEngines else { return }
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
