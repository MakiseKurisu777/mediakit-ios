import AVFoundation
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

    static func rotate(to target: UIInterfaceOrientationMask, onError: @escaping @MainActor () -> Void) {
        guard let scene else { onError(); return }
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
                onError()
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

@MainActor
private final class MoviePlayback: ObservableObject {
    let player: AVPlayer
    @Published private(set) var current = 0.0
    @Published private(set) var duration = 0.0
    @Published private(set) var playing = false
    @Published private(set) var failed = false
    private var clockObserver: Any?
    private var stateObserver: NSKeyValueObservation?
    private var itemObserver: NSKeyValueObservation?

    init(url: URL) { player = AVPlayer(url: url) }

    func start() {
        guard clockObserver == nil else { return }
        clockObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main
        ) { [weak self] time in
            Task { @MainActor in self?.refresh(time.seconds) }
        }
        stateObserver = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor in self?.refresh() }
        }
        itemObserver = player.currentItem?.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor in self?.refresh() }
        }
        player.play()
        refresh()
    }

    func stop() {
        player.pause()
        if let clockObserver { player.removeTimeObserver(clockObserver) }
        clockObserver = nil
        stateObserver = nil
        itemObserver = nil
    }

    func toggle() {
        if playing { player.pause() }
        else {
            if duration > 0, duration - current < 0.5 { seek(to: 0) }
            player.play()
        }
        refresh()
    }

    func seek(to seconds: Double) {
        guard duration > 0, seconds.isFinite else { return }
        let destination = min(duration, max(0, seconds))
        current = destination
        player.seek(to: CMTime(seconds: destination, preferredTimescale: 600))
    }

    private func refresh(_ seconds: Double? = nil) {
        let time = seconds ?? player.currentTime().seconds
        let length = player.currentItem?.duration.seconds ?? 0
        if time.isFinite, time >= 0, current != time { current = time }
        if length.isFinite, length > 0, duration != length { duration = length }
        let running = player.timeControlStatus != .paused
        if playing != running { playing = running }
        if player.currentItem?.status == .failed, !failed { failed = true }
    }
}

private struct MovieSurface: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.videoLayer.videoGravity = .resizeAspect
        view.videoLayer.player = player
        return view
    }

    func updateUIView(_ view: Surface, context: Context) {
        if view.videoLayer.player !== player { view.videoLayer.player = player }
    }

    final class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var videoLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}

struct MoviePlayerScreen: View {
    let movie: DownloadLibrary.Movie
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @StateObject private var playback: MoviePlayback
    @State private var fullScreen = false
    @State private var controlsVisible = true
    @State private var rotationError = false
    @State private var scrubbing = false
    @State private var scrubTime = 0.0
    @State private var lastInteraction = UUID()

    init(movie: DownloadLibrary.Movie) {
        self.movie = movie
        _playback = StateObject(wrappedValue: MoviePlayback(url: movie.url))
    }

    private var animation: Animation? { reduceMotion ? nil : .easeInOut(duration: 0.22) }
    private var displayedTime: Double { scrubbing ? scrubTime : playback.current }

    var body: some View {
        GeometryReader { geometry in
            let landscape = geometry.size.width > geometry.size.height
            ZStack {
                Color.black.ignoresSafeArea()
                MovieSurface(player: playback.player)
                    .padding(.horizontal, fullScreen ? 0 : (geometry.size.width >= 720 ? 48 : 18))
                    .padding(.vertical, fullScreen ? 0 : (landscape ? 32 : 62))
                    .ignoresSafeArea(edges: fullScreen ? .all : [])
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { setControls(!controlsVisible) }
                    .accessibilityLabel("显示播放控件")
                    .accessibilityAction { setControls(true) }
                    .accessibilityHidden(controlsVisible)
                if playback.failed {
                    Text("无法播放此视频").font(.headline)
                        .padding(16).background(.black.opacity(0.7), in: Capsule())
                }
                if controlsVisible {
                    controls(landscape: landscape)
                        .transition(.opacity)
                }
            }
        }
        .background(.black)
        .foregroundStyle(.white)
        .tint(.white)
        .preferredColorScheme(.dark)
        .statusBarHidden(fullScreen)
        .onAppear { playback.start() }
        .onDisappear {
            playback.stop()
            PlayerOrientationDelegate.keepOrientationOnDismiss()
        }
        .onChange(of: playback.playing) { _, playing in
            if !playing { setControls(true) } else { lastInteraction = UUID() }
        }
        .task(id: lastInteraction) {
            guard controlsVisible, playback.playing, !scrubbing, !voiceOver else { return }
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled, !scrubbing { setControls(false) }
        }
        .alert("暂时无法切换屏幕方向", isPresented: $rotationError) {
            Button("好", role: .cancel) {}
        } message: { Text("横竖屏由设备或当前窗口的方向设置控制。") }
    }

    private func controls(landscape: Bool) -> some View {
        ZStack {
            LinearGradient(colors: [.black.opacity(0.68), .clear, .clear, .black.opacity(0.72)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
                .allowsHitTesting(false)
            VStack {
                header(landscape: landscape)
                Spacer()
                timeline
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            HStack(spacing: landscape ? 34 : 23) {
                button("gobackward.10", title: "后退十秒") { playback.seek(to: playback.current - 10) }
                    .disabled(playback.duration == 0)
                button(playback.playing ? "pause.fill" : "play.fill", title: playback.playing ? "暂停" : "播放",
                       size: 66, iconSize: 23) { playback.toggle() }
                button("goforward.10", title: "快进十秒") { playback.seek(to: playback.current + 10) }
                    .disabled(playback.duration == 0)
            }
        }
    }

    private func header(landscape: Bool) -> some View {
        HStack(spacing: 5) {
            button("xmark", title: "关闭播放") { dismiss() }
            if !fullScreen {
                Text(movie.title).font(.subheadline.weight(.medium)).lineLimit(1)
            }
            Spacer(minLength: 3)
            if !fullScreen {
                ShareLink(item: movie.url) { controlLabel("square.and.arrow.up", size: 44, iconSize: 15) }
                    .buttonStyle(PressFeedback())
                    .accessibilityLabel("分享视频")
            }
            button(landscape ? "iphone" : "iphone.landscape", title: landscape ? "切换为竖屏" : "切换为横屏") {
                PlayerOrientationDelegate.rotate(to: landscape ? .portrait : .landscapeRight) { rotationError = true }
                if !landscape { withAnimation(animation) { fullScreen = true } }
            }
            button(fullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                   title: fullScreen ? "退出全屏" : "全屏") {
                withAnimation(animation) { fullScreen.toggle() }
            }
        }
        .frame(maxWidth: 980)
        .frame(maxWidth: .infinity)
    }

    private var timeline: some View {
        let position = min(max(0, displayedTime), max(1, playback.duration))
        return HStack(spacing: 12) {
            Text(mediaTime(position)).monospacedDigit()
            Slider(value: Binding(get: { position }, set: {
                scrubTime = $0
                if !scrubbing { playback.seek(to: $0) }
            }), in: 0...max(1, playback.duration), onEditingChanged: { editing in
                if editing {
                    scrubTime = playback.current
                    scrubbing = true
                } else {
                    playback.seek(to: scrubTime)
                    scrubbing = false
                }
                lastInteraction = UUID()
            })
            .disabled(playback.duration == 0)
            .accessibilityLabel("播放进度")
            Text(playback.duration > 0 ? mediaTime(playback.duration) : "—").monospacedDigit()
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, 13)
        .frame(minHeight: 48)
        .background(.black.opacity(0.55), in: Capsule())
        .frame(maxWidth: 840)
        .frame(maxWidth: .infinity)
    }

    private func button(_ symbol: String, title: String, size: CGFloat = 44, iconSize: CGFloat = 16,
                        action: @escaping () -> Void) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .soft).impactOccurred()
            lastInteraction = UUID()
            action()
        } label: { controlLabel(symbol, size: size, iconSize: iconSize) }
            .buttonStyle(PressFeedback())
            .accessibilityLabel(title)
    }

    private func controlLabel(_ symbol: String, size: CGFloat, iconSize: CGFloat) -> some View {
        Image(systemName: symbol).font(.system(size: iconSize, weight: .semibold))
            .frame(width: size, height: size)
            .background(.white.opacity(0.17), in: Circle())
            .contentShape(Circle())
    }

    private func setControls(_ visible: Bool) {
        withAnimation(animation) { controlsVisible = visible }
        lastInteraction = UUID()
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
