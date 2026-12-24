import SwiftUI
import UIKit
import AVKit
import AetherEngine

struct LocalVideoSurfaceRepresentable: UIViewRepresentable {
    let engine: AetherEngine
    let zoomScale: CGFloat
    let zoomOffset: CGSize

    final class Coordinator {
        var boundEngine: AetherEngine?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let container = UIView(frame: .zero)
        container.backgroundColor = .black
        container.clipsToBounds = true
        container.accessibilityIdentifier = "universal.videoSurface"
        container.isAccessibilityElement = false

        let surface = AetherPlayerView(frame: .zero)
        surface.backgroundColor = .black
        surface.frame = container.bounds
        surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(surface)
        engine.bind(view: surface)
        context.coordinator.boundEngine = engine
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        guard let surface = uiView.subviews.first as? AetherPlayerView else { return }
        if context.coordinator.boundEngine !== engine {
            engine.bind(view: surface)
            context.coordinator.boundEngine = engine
        }
        surface.transform = CGAffineTransform(translationX: zoomOffset.width, y: zoomOffset.height)
            .scaledBy(x: zoomScale, y: zoomScale)
    }
}

final class TouchCaptureUIView: UIView, UIGestureRecognizerDelegate {
    weak var session: LocalPlaybackSession?
    private var direction: Direction?
    private var lastTranslation: CGPoint = .zero
    private var pinchStartScale: CGFloat = 1.0
    private var twoFingerPanStartOffset: CGSize = .zero

    private enum Direction { case horizontal, vertical }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isAccessibilityElement = false
        accessibilityIdentifier = "universal.touchLayer"
        setupRecognizers()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func setupRecognizers() {
        let singleTap = UITapGestureRecognizer(target: self, action: #selector(onSingleTap(_:)))
        singleTap.numberOfTapsRequired = 1

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(onDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2

        let twoFingerDouble = UITapGestureRecognizer(target: self, action: #selector(onTwoFingerDoubleTap(_:)))
        twoFingerDouble.numberOfTapsRequired = 2
        twoFingerDouble.numberOfTouchesRequired = 2

        singleTap.require(toFail: doubleTap)
        singleTap.require(toFail: twoFingerDouble)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(onPan(_:)))
        pan.minimumNumberOfTouches = 1
        pan.maximumNumberOfTouches = 1

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(onPinch(_:)))

        let twoFingerPan = UIPanGestureRecognizer(target: self, action: #selector(onTwoFingerPan(_:)))
        twoFingerPan.minimumNumberOfTouches = 2
        twoFingerPan.maximumNumberOfTouches = 2

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(onLongPress(_:)))
        longPress.minimumPressDuration = 0.35
        longPress.numberOfTouchesRequired = 1

        for g in [singleTap, doubleTap, twoFingerDouble, pan, pinch, twoFingerPan, longPress] as [UIGestureRecognizer] {
            g.delegate = self
            g.cancelsTouchesInView = false
            addGestureRecognizer(g)
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        let bothPinchPan = (gestureRecognizer is UIPinchGestureRecognizer && otherGestureRecognizer is UIPanGestureRecognizer && (otherGestureRecognizer as? UIPanGestureRecognizer)?.minimumNumberOfTouches == 2)
            || (otherGestureRecognizer is UIPinchGestureRecognizer && gestureRecognizer is UIPanGestureRecognizer && (gestureRecognizer as? UIPanGestureRecognizer)?.minimumNumberOfTouches == 2)
        return bothPinchPan
    }

    @objc private func onSingleTap(_ g: UITapGestureRecognizer) {
        guard session?.isLocked != true else { return }
        session?.toggleControls()
    }

    @objc private func onDoubleTap(_ g: UITapGestureRecognizer) {
        guard let session, !session.isLocked else { return }
        let x = g.location(in: self).x
        let w = max(bounds.width, 1)
        let step = session.config.doubleTapSeekSeconds
        if x < w * 0.3 {
            session.skip(by: -step)
        } else if x > w * 0.7 {
            session.skip(by: step)
        } else {
            session.togglePlayPause()
        }
    }

    @objc private func onTwoFingerDoubleTap(_ g: UITapGestureRecognizer) {
        guard let session, !session.isLocked else { return }
        session.cycleZoomPreset()
    }

    @objc private func onPan(_ g: UIPanGestureRecognizer) {
        guard let session, !session.isLocked else { return }
        let t = g.translation(in: self)
        switch g.state {
        case .began:
            direction = nil
            lastTranslation = .zero
        case .changed:
            if direction == nil, hypot(t.x, t.y) > 12 {
                direction = abs(t.x) >= abs(t.y) ? .horizontal : .vertical
            }
            if direction == .horizontal {
                session.handleHorizontalPan(translationX: t.x, width: bounds.width, ended: false)
            } else if direction == .vertical {
                let dy = t.y - lastTranslation.y
                lastTranslation = t
                if g.location(in: self).x < bounds.width / 2 {
                    UIScreen.main.brightness = CGFloat(min(1, max(0.05, Double(UIScreen.main.brightness) - Double(dy / bounds.height) * 0.85)))
                    session.showHUDMessage(String(format: "亮度 %d%%", Int(UIScreen.main.brightness * 100)))
                } else {
                    session.adjustVolume(by: Double(-dy / bounds.height) * 1.4)
                }
            }
        case .ended, .cancelled, .failed:
            if direction == .horizontal {
                session.handleHorizontalPan(translationX: t.x, width: bounds.width, ended: true)
            } else {
                session.clearGestureHUD()
            }
            direction = nil
        default:
            break
        }
    }

    @objc private func onPinch(_ g: UIPinchGestureRecognizer) {
        guard let session, !session.isLocked else { return }
        switch g.state {
        case .began:
            pinchStartScale = session.zoomScale
        case .changed:
            session.setZoom(scale: pinchStartScale * g.scale, offset: session.zoomOffset)
        case .ended, .cancelled:
            session.setZoom(scale: session.zoomScale, offset: session.zoomOffset)
        default:
            break
        }
    }

    @objc private func onTwoFingerPan(_ g: UIPanGestureRecognizer) {
        guard let session, !session.isLocked, session.zoomScale > 1.02 else { return }
        let t = g.translation(in: self)
        switch g.state {
        case .began:
            twoFingerPanStartOffset = session.zoomOffset
        case .changed:
            let s = session.zoomScale
            let maxX = bounds.width * (s - 1) / 2
            let maxY = bounds.height * (s - 1) / 2
            let nx = min(maxX, max(-maxX, twoFingerPanStartOffset.width + t.x))
            let ny = min(maxY, max(-maxY, twoFingerPanStartOffset.height + t.y))
            session.setZoom(scale: s, offset: CGSize(width: nx, height: ny))
        default:
            break
        }
    }

    @objc private func onLongPress(_ g: UILongPressGestureRecognizer) {
        guard let session, !session.isLocked else { return }
        switch g.state {
        case .began: session.beginLongPressBoost()
        case .ended, .cancelled, .failed: session.endLongPressBoost()
        default: break
        }
    }
}

struct LocalTouchCaptureRepresentable: UIViewRepresentable {
    @ObservedObject var session: LocalPlaybackSession

    func makeUIView(context: Context) -> TouchCaptureUIView {
        let view = TouchCaptureUIView()
        view.session = session
        return view
    }

    func updateUIView(_ uiView: TouchCaptureUIView, context: Context) {
        uiView.session = session
    }
}

struct AirPlayRoutePickerRepresentable: UIViewRepresentable {
    var tint: UIColor = .white

    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = tint
        picker.activeTintColor = .systemYellow
        picker.prioritizesVideoDevices = true
        picker.accessibilityLabel = "投屏与 AirPlay"
        picker.accessibilityIdentifier = "universal.airplay"
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        uiView.tintColor = tint
    }
}
