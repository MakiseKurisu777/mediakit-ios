import UIKit
import SwiftUI

public final class LocalSubtitleOverlayUIView: UIView {
    public var primaryCues: [LocalOverlayCue] = []
    public var secondaryCues: [LocalOverlayCue] = []
    public var fontScale: Double = 1.0
    public var controlsVisible: Bool = true
    public var bottomBarHeight: CGFloat = 120
    public var videoAspect: CGFloat = 16.0 / 9.0
    public var aspectMode: LocalAspectMode = .fit
    public var fontFamilyMap: [String: String] = [:]
    public var playResY: CGFloat = 288

    private var renderedSignature: String = ""

    public override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityIdentifier = "universal.subtitleOverlay"
    }

    public required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public override func layoutSubviews() {
        super.layoutSubviews()
        renderIfNeeded()
    }

    public func refresh() {
        renderIfNeeded()
    }

    public func update(primary: [LocalOverlayCue], secondary: [LocalOverlayCue] = [],
                       fontScale: Double, controlsVisible: Bool, aspectMode: LocalAspectMode = .fit,
                       playResY: CGFloat = 288, bottomBarHeight: CGFloat = 120) {
        self.primaryCues = primary
        self.secondaryCues = secondary
        self.fontScale = fontScale
        self.controlsVisible = controlsVisible
        self.aspectMode = aspectMode
        self.playResY = playResY
        self.bottomBarHeight = bottomBarHeight
        refresh()
    }

    private func renderIfNeeded() {
        guard bounds.width > 10, bounds.height > 10 else { return }
        let primarySig = primaryCues.map { "\($0.id)|\($0.plainText)" }.joined(separator: ",")
        let secondarySig = secondaryCues.map { "\($0.id)|\($0.plainText)" }.joined(separator: ",")
        let sig = "\(Int(bounds.width))x\(Int(bounds.height))-\(fontScale)-\(controlsVisible)-\(videoAspect)-\(aspectMode.rawValue)-\(fontFamilyMap.count)-\(playResY)-P[\(primarySig)]-S[\(secondarySig)]-SA\(Int(safeAreaInsets.top)),\(Int(safeAreaInsets.bottom))"
        if sig == renderedSignature { return }
        renderedSignature = sig

        subviews.forEach { $0.removeFromSuperview() }

        let videoRect = displayedVideoRect()
        let safeBottom = safeAreaInsets.bottom

        // Pass 1: explicit-positioned and top/middle anchored cues per track.
        layoutSpecialCues(secondaryCues, in: videoRect)
        layoutSpecialCues(primaryCues, in: videoRect)

        // Pass 1.5: bitmap (PGS) subtitles positioned on canvas without entering text stacks.
        for cue in (secondaryCues + primaryCues) where cue.image != nil {
            let view = makeCueView(cue)
            view.frame = bitmapFrame(position: cue.imagePosition, canvas: cue.imageCanvas, videoRect: videoRect)
            addSubview(view)
        }

        // Pass 2: bottom stacks — secondary above primary so dual subtitles never overlap.
        let bottomReserve = safeBottom + (controlsVisible ? bottomBarHeight : 18)
        let primaryBottomItems = primaryCues.filter { $0.image == nil && !$0.isExplicitlyPositioned && Self.verticalZone($0.alignment) == .bottom }
        let secondaryBottomItems = secondaryCues.filter { $0.image == nil && !$0.isExplicitlyPositioned && Self.verticalZone($0.alignment) == .bottom }
        let primaryTopY = layoutBottomStack(primaryBottomItems, in: videoRect, startingBottomY: bounds.height - bottomReserve)
        _ = layoutBottomStack(secondaryBottomItems, in: videoRect, startingBottomY: primaryTopY - 10)
    }

    private enum VerticalZone { case top, middle, bottom }

    private static func verticalZone(_ alignment: Int?) -> VerticalZone {
        guard let a = alignment, (1...9).contains(a) else { return .bottom }
        switch a {
        case 7, 8, 9: return .top
        case 4, 5, 6: return .middle
        default: return .bottom
        }
    }

    private static func horizontalAnchor(_ alignment: Int?) -> CGFloat {
        guard let a = alignment, (1...9).contains(a) else { return 0.5 }
        switch a {
        case 1, 4, 7: return 0.0
        case 3, 6, 9: return 1.0
        default: return 0.5
        }
    }

    private func displayedVideoRect() -> CGRect {
        let w = bounds.width, h = bounds.height
        guard videoAspect > 0.01 else { return bounds }
        switch aspectMode {
        case .stretch:
            return bounds
        case .fit:
            let r = min(w / videoAspect, h)
            let rw = r * videoAspect
            return CGRect(x: (w - rw) / 2, y: (h - r) / 2, width: rw, height: r)
        case .fill:
            let rh = max(h, w / videoAspect)
            let rw = max(w, rh * videoAspect)
            let raw = CGRect(x: (w - rw) / 2, y: (h - rh) / 2, width: rw, height: rh)
            let vis = raw.intersection(bounds)
            return vis.width > 10 ? vis : bounds
        }
    }

    private func layoutSpecialCues(_ cues: [LocalOverlayCue], in videoRect: CGRect) {
        var topCursor = safeAreaInsets.top + (controlsVisible ? 78 : 18)
        let middleItems = cues.filter { !$0.isExplicitlyPositioned && Self.verticalZone($0.alignment) == .middle }
        var middleViews: [(LocalOverlayCue, UIView, CGSize)] = []
        for cue in middleItems {
            let view = makeCueView(cue)
            let size = fittingSize(for: view, maxWidth: min(videoRect.width - 24, bounds.width - 24))
            middleViews.append((cue, view, size))
        }
        let totalMiddleHeight = middleViews.reduce(0) { $0 + $1.2.height + 4 }
        var midY = (videoRect.midY - totalMiddleHeight / 2) - bounds.height * 0.05
        for (_, view, size) in middleViews {
            let x = videoRect.midX - size.width / 2
            view.frame = CGRect(x: x, y: midY, width: size.width, height: size.height)
            addSubview(view)
            midY += size.height + 4
        }

        for cue in cues {
            if let pos = cue.position {
                let view = makeCueView(cue)
                let maxW = max(80, min(videoRect.width - 16, bounds.width - 16))
                let size = fittingSize(for: view, maxWidth: maxW)
                let nx = min(0.98, max(0.02, Double(pos.x)))
                let ny = min(0.98, max(0.02, Double(pos.y)))
                let px = videoRect.minX + CGFloat(nx) * videoRect.width
                let py = videoRect.minY + CGFloat(ny) * videoRect.height
                let hAlign = Self.horizontalAnchor(cue.alignment)
                let x: CGFloat
                if hAlign == 0 { x = px }
                else if hAlign == 1 { x = px - size.width }
                else { x = px - size.width / 2 }
                let a = cue.alignment ?? 2
                let y: CGFloat
                if (7...9).contains(a) { y = py }
                else if (4...6).contains(a) { y = py - size.height / 2 }
                else { y = py - size.height }
                let clampedX = min(bounds.width - size.width - 6, max(6, x))
                let clampedY = min(bounds.height - size.height - 8, max(8, y))
                view.frame = CGRect(x: clampedX, y: clampedY, width: size.width, height: size.height)
                addSubview(view)
            } else if Self.verticalZone(cue.alignment) == .top {
                let view = makeCueView(cue)
                let size = fittingSize(for: view, maxWidth: min(videoRect.width - 24, bounds.width - 24))
                let hAlign = Self.horizontalAnchor(cue.alignment)
                let x: CGFloat
                if hAlign == 0 { x = max(8, videoRect.minX + 12) }
                else if hAlign == 1 { x = min(bounds.width - size.width - 8, videoRect.maxX - size.width - 12) }
                else { x = videoRect.midX - size.width / 2 }
                view.frame = CGRect(x: min(bounds.width - size.width - 6, max(6, x)), y: topCursor, width: size.width, height: size.height)
                addSubview(view)
                topCursor += size.height + 4
            }
        }
    }

    /// Returns the top Y of the lowest item in the stack (free space below for another track).
    private func layoutBottomStack(_ cues: [LocalOverlayCue], in videoRect: CGRect, startingBottomY: CGFloat) -> CGFloat {
        var cursorY = min(startingBottomY, bounds.height - 16)
        for cue in cues.reversed() {
            let view = makeCueView(cue)
            let maxW = min(max(videoRect.width - 24, 120), bounds.width - 24)
            let size = fittingSize(for: view, maxWidth: maxW)
            cursorY -= size.height
            let hAlign = Self.horizontalAnchor(cue.alignment)
            let x: CGFloat
            if hAlign == 0 { x = max(8, videoRect.minX + 12) }
            else if hAlign == 1 { x = min(bounds.width - size.width - 8, videoRect.maxX - size.width - 12) }
            else { x = videoRect.midX - size.width / 2 }
            view.frame = CGRect(x: min(bounds.width - size.width - 6, max(6, x)), y: max(safeAreaInsets.top + 40, cursorY), width: size.width, height: size.height)
            addSubview(view)
            cursorY -= 5
        }
        return cursorY + 5
    }

    private func fittingSize(for view: UIView, maxWidth: CGFloat) -> CGSize {
        if let label = view as? UILabel {
            let target = label.sizeThatFits(CGSize(width: max(40, maxWidth), height: CGFloat.greatestFiniteMagnitude))
            return CGSize(width: min(maxWidth, max(20, ceil(target.width) + 2)), height: ceil(target.height))
        }
        let target = view.sizeThatFits(CGSize(width: maxWidth, height: maxWidth))
        return CGSize(width: min(maxWidth, max(20, target.width)), height: min(target.height, bounds.height * 0.45))
    }

    private func makeCueView(_ cue: LocalOverlayCue) -> UIView {
        if let image = cue.image {
            let container = UIView()
            container.isUserInteractionEnabled = false
            let iv = UIImageView(image: image)
            iv.contentMode = .scaleToFill
            iv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            iv.tag = 991
            container.addSubview(iv)
            container.accessibilityIdentifier = "universal.subtitle.bitmap"
            container.isAccessibilityElement = true
            container.accessibilityLabel = cue.plainText
            // Position handled in layout via frame; store normalized rect in layer values.
            container.layer.setValue(NSValue(cgRect: cue.imagePosition), forKey: "normPos")
            container.layer.setValue(NSValue(cgSize: cue.imageCanvas), forKey: "canvasSize")
            container.frame = bitmapFrame(position: cue.imagePosition, canvas: cue.imageCanvas, videoRect: displayedVideoRect())
            iv.frame = container.bounds
            return container
        }

        let label = UILabel()
        label.numberOfLines = 0
        label.backgroundColor = .clear
        label.attributedText = attributedString(for: cue)
        label.isUserInteractionEnabled = false
        label.isAccessibilityElement = true
        label.accessibilityIdentifier = "universal.subtitle.cue"
        label.accessibilityLabel = cue.plainText
        label.textAlignment = .center
        return label
    }

    private func bitmapFrame(position: CGRect, canvas: CGSize, videoRect: CGRect) -> CGRect {
        if canvas.width > 1, canvas.height > 1 {
            let scale = videoRect.width / canvas.width
            let scaledCanvasH = canvas.height * scale
            let originY = videoRect.minY + (videoRect.height - scaledCanvasH) / 2
            return CGRect(
                x: videoRect.minX + position.minX * scale,
                y: originY + position.minY * scale,
                width: max(8, position.width * scale),
                height: max(8, position.height * scale)
            )
        }
        return CGRect(
            x: videoRect.minX + position.minX * videoRect.width,
            y: videoRect.minY + position.minY * videoRect.height,
            width: max(8, position.width * videoRect.width),
            height: max(8, position.height * videoRect.height)
        )
    }

    private func attributedString(for cue: LocalOverlayCue) -> NSAttributedString {
        let baseSize = min(34, max(18, sqrt(bounds.width * bounds.height) * 0.032)) * CGFloat(fontScale)
        let result = NSMutableAttributedString()
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byWordWrapping

        for run in cue.runs {
            var size = baseSize
            if let fs = run.fontSize, fs > 0 {
                let reference = playResY > 50 ? playResY * (18.0 / 288.0) : 18
                size = min(baseSize * 2.8, max(baseSize * 0.55, baseSize * CGFloat(fs) / reference))
            }
            let font = resolveFont(run: run, size: size)
            var attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .paragraphStyle: paragraph,
                .foregroundColor: color(for: run),
                .strokeColor: UIColor(white: 0, alpha: 0.92),
                .strokeWidth: NSNumber(value: -3.0)
            ]
            let shadow = NSShadow()
            shadow.shadowColor = UIColor(white: 0, alpha: 0.65)
            shadow.shadowBlurRadius = 3
            shadow.shadowOffset = CGSize(width: 0, height: 1.5)
            attrs[.shadow] = shadow
            if run.isUnderlined { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            if run.isStruckThrough { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            result.append(NSAttributedString(string: run.text, attributes: attrs))
        }
        return result
    }


    private func color(for run: LocalSubtitleRun) -> UIColor {
        guard let r = run.red, let g = run.green, let b = run.blue else { return .white }
        return UIColor(red: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
    }

    private func resolveFont(run: LocalSubtitleRun, size: CGFloat) -> UIFont {
        var base: UIFont?
        if let name = run.fontName, !name.isEmpty {
            base = UIFont(name: name, size: size)
            if base == nil {
                let key = name.lowercased().replacingOccurrences(of: " ", with: "")
                if let ps = fontFamilyMap[key] { base = UIFont(name: ps, size: size) }
                if base == nil {
                    let alt = key.replacingOccurrences(of: "-", with: "")
                    for (k, ps) in fontFamilyMap where k.contains(alt) || alt.contains(k) {
                        if let f = UIFont(name: ps, size: size) { base = f; break }
                    }
                }
            }
        }
        var font = base ?? UIFont.systemFont(ofSize: size, weight: .medium)
        var traits: UIFontDescriptor.SymbolicTraits = []
        if run.isBold { traits.insert(.traitBold) }
        if run.isItalic { traits.insert(.traitItalic) }
        if !traits.isEmpty, let descriptor = font.fontDescriptor.withSymbolicTraits(traits) {
            font = UIFont(descriptor: descriptor, size: size)
        }
        return font
    }
}

private extension LocalOverlayCue {
    var isExplicitlyPositioned: Bool { position != nil }
}

struct LocalSubtitleOverlayRepresentable: UIViewRepresentable {
    @ObservedObject var session: LocalPlaybackSession

    func makeUIView(context: Context) -> LocalSubtitleOverlayUIView {
        let view = LocalSubtitleOverlayUIView()
        apply(to: view)
        return view
    }

    func updateUIView(_ uiView: LocalSubtitleOverlayUIView, context: Context) {
        apply(to: uiView)
    }

    private func apply(to view: LocalSubtitleOverlayUIView) {
        view.primaryCues = session.primaryOverlay
        view.secondaryCues = session.secondaryOverlay
        view.fontScale = session.subtitleFontScale
        view.controlsVisible = session.controlsVisible
        view.aspectMode = session.aspect
        view.videoAspect = session.currentVideoAspect
        view.fontFamilyMap = session.fontFamilyMap
        view.playResY = session.assPlayResY
        view.refresh()
    }
}

extension LocalPlaybackSession {
    public var currentVideoAspect: CGFloat {
        let parts = videoSizeText.split(separator: "x")
        if parts.count == 2, let w = Double(parts[0]), let h = Double(parts[1]), w > 0, h > 0 {
            return CGFloat(w / h)
        }
        if mediaDetails.width > 0 && mediaDetails.height > 0 {
            return CGFloat(mediaDetails.width) / CGFloat(mediaDetails.height)
        }
        return 16.0 / 9.0
    }

    public var assPlayResY: CGFloat {
        guard let engine = engine, let active = activeSubtitleTrackID,
              let track = engine.subtitleTracks.first(where: { $0.id == active }),
              let header = track.assHeader else { return 288 }
        for line in header.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix("playresy") {
                let parts = trimmed.split(separator: ":")
                if let last = parts.last, let val = Double(last.trimmingCharacters(in: .whitespaces)), val > 0 {
                    return CGFloat(val)
                }
            }
        }
        return 288
    }
}
