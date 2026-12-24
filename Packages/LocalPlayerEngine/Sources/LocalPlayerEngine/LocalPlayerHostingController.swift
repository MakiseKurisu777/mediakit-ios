import UIKit
import SwiftUI

public final class LocalPlayerHostingController: UIViewController {
    public let session: LocalPlaybackSession
    private var hostingController: UIHostingController<LocalPlayerScreen>?
    private var didStartSession = false

    public init(configuration: LocalPlaybackConfiguration, callbacks: LocalPlayerCallbacks) {
        self.session = LocalPlaybackSession(configuration: configuration, callbacks: callbacks)
        super.init(nibName: nil, bundle: nil)
        self.modalPresentationStyle = .fullScreen
        self.modalTransitionStyle = .crossDissolve
    }

    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        let root = LocalPlayerScreen(
            session: session,
            onToggleOrientation: { [weak self] in self?.toggleOrientation() },
            onCaptureScreenshot: { [weak self] in self?.captureScreenshot() }
        )
        let hc = UIHostingController(rootView: root)
        addChild(hc)
        hc.view.backgroundColor = .black
        hc.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hc.view)
        NSLayoutConstraint.activate([
            hc.view.topAnchor.constraint(equalTo: view.topAnchor),
            hc.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            hc.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hc.view.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
        hc.didMove(toParent: self)
        hostingController = hc
    }

    public override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !didStartSession {
            didStartSession = true
            session.start()
            if session.config.startLandscape {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    self?.requestOrientation(landscape: true)
                }
            }
        }
    }

    public override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        UIApplication.shared.isIdleTimerDisabled = false
        if isBeingDismissed || parent?.isBeingDismissed == true {
            session.teardownPlayback()
        }
    }

    public override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        UIDevice.current.userInterfaceIdiom == .pad ? .all : .allButUpsideDown
    }

    public override var shouldAutorotate: Bool { true }

    public override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation {
        session.config.startLandscape ? .landscapeRight : .portrait
    }

    public override var prefersStatusBarHidden: Bool { true }
    public override var prefersHomeIndicatorAutoHidden: Bool { true }


    public func toggleOrientation() {
        let current = view.window?.windowScene?.interfaceOrientation ?? .portrait
        requestOrientation(landscape: !current.isLandscape)
    }

    public func requestOrientation(landscape: Bool) {
        let mask: UIInterfaceOrientationMask = landscape ? .landscapeRight : .portrait
        if let scene = view.window?.windowScene {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
        }
        setNeedsUpdateOfSupportedInterfaceOrientations()
        UIViewController.attemptRotationToDeviceOrientation()
    }

    private func captureScreenshot() {
        let bounds = view.bounds
        let renderer = UIGraphicsImageRenderer(bounds: bounds)
        let image = renderer.image { _ in
            self.view.drawHierarchy(in: bounds, afterScreenUpdates: true)
        }
        session.pokeControls()
        UIImageWriteToSavedPhotosAlbum(image, self, #selector(onScreenshotSaved(_:didFinishSavingWithError:contextInfo:)), nil)
    }

    @objc private func onScreenshotSaved(_ image: UIImage, didFinishSavingWithError error: Error?, contextInfo: UnsafeMutableRawPointer?) {
        Task { @MainActor in
            if error == nil {
                self.session.showToast("截图已保存到相册")
            } else {
                self.session.showToast("截图保存失败：请在系统设置中允许 MediaKit 添加照片")
            }
        }
    }

    deinit {
        DispatchQueue.main.async {
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }
}
