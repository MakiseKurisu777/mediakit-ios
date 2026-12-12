import SwiftUI
import UIKit

struct ComparisonView: View {
    let photo: ImportedPhoto
    let result: UpscaleResult?
    @Binding var split: CGFloat
    var body: some View {
        GeometryReader { proxy in
            let aspect = CGFloat(photo.size.width) / CGFloat(photo.size.height)
            let width = min(proxy.size.width, proxy.size.height * aspect)
            let size = CGSize(width: width, height: width / aspect)

            ZStack {
                if let result {
                    layer(result.preview, size: size)
                    layer(photo.preview, size: size)
                        .mask(alignment: .leading) {
                            Rectangle().frame(width: size.width * split)
                        }
                } else {
                    layer(photo.preview, size: size)
                }
            }
            .clipped()
            .contentShape(Rectangle())
            .overlay {
                if result != nil {
                    SplitHandle(split: $split, size: size)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func layer(_ image: CGImage, size: CGSize) -> some View {
        Image(decorative: image, scale: 1)
            .resizable()
            .frame(width: size.width, height: size.height)
    }

}

private struct SplitHandle: View {
    @Binding var split: CGFloat
    let size: CGSize

    var body: some View {
        let line = size.width * split
        let grip = size.width < 44 ? size.width / 2 : min(max(line, 22), size.width - 22)
        return ZStack(alignment: .topLeading) {
            Rectangle()
                .fill(.white)
                .frame(width: 2, height: size.height)
                .shadow(color: .black.opacity(0.45), radius: 2)
                .position(x: line, y: size.height / 2)
                .allowsHitTesting(false)
            Image(systemName: "arrow.left.and.right")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.black.opacity(0.82))
                .frame(width: 36, height: 36)
                .background(.white, in: Circle())
                .shadow(color: .black.opacity(0.22), radius: 6, y: 2)
                .frame(width: 44, height: 54)
                .contentShape(Rectangle())
                .position(x: grip, y: size.height / 2)
                .gesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .named("comparison"))
                        .onChanged { value in
                            guard size.width > 0 else { return }
                            split = min(1, max(0, value.location.x / size.width))
                        }
                )
                .accessibilityLabel("原图与超分结果对比")
                .accessibilityValue("原图占百分之\(Int(split * 100))")
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: split = min(1, split + 0.1)
                    case .decrement: split = max(0, split - 0.1)
                    @unknown default: break
                    }
                }
        }
        .frame(width: size.width, height: size.height)
        .coordinateSpace(name: "comparison")
    }

}

struct ComparisonLabels: View {
    let photo: ImportedPhoto
    let result: UpscaleResult?

    var body: some View {
        HStack(alignment: .top) {
            label("原图", pixels: photo.size, alignment: .leading)
            Spacer(minLength: 12)
            if let result {
                label("超分结果 · \(result.model.title)\(result.refined ? " · 双向" : "")", pixels: result.size, alignment: .trailing)
            }
        }
    }

    private func label(_ title: String, pixels: Pixels, alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 3) {
            Text(title).font(.caption.weight(.semibold))
            Text(pixels.label).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

struct FullComparison: View {
    let photo: ImportedPhoto
    let result: UpscaleResult?
    @Binding var split: CGFloat
    @Environment(\.dismiss) private var dismiss
    @State private var mode = 1
    @State private var original: CGImage?
    @State private var enhanced: CGImage?
    @State private var loading = false
    @State private var reduced = false

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Button("完成") { dismiss() }
                    .fontWeight(.semibold).frame(minWidth: 44, minHeight: 44)
                Spacer()
                if result != nil {
                    Picker("显示", selection: $mode) {
                        Text("原图").tag(0)
                        Text("对比").tag(1)
                        Text("超分").tag(2)
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 230)
                }
            }.padding(.horizontal, 16)

            GeometryReader { proxy in
                ZoomCanvas(original: original ?? photo.preview, enhanced: enhanced ?? result?.preview,
                           split: mode == 1 ? split : (mode == 0 ? 1 : 0))
                    .overlay {
                        if mode == 1, result != nil {
                            SplitHandle(split: $split, size: proxy.size)
                        }
                    }
                    .clipped()
            }
            HStack(spacing: 8) {
                if loading { ProgressView().controlSize(.small) }
                Text(loading ? "正在加载高清预览…" : (reduced ? "预览已缩小，导出保留完整尺寸" : "双指缩放，双击放大或还原"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            .frame(minHeight: 24)
            ComparisonLabels(photo: photo, result: result)
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .tint(.white)
        .task(id: result?.file.url) {
            enhanced = nil
            reduced = false
            loading = true
            defer { loading = false }
            // 先展示已有预览。大图在后台加载，限制两层合计解码开销。
            let memory = ProcessInfo.processInfo.physicalMemory
            let budget = memory >= 6_000_000_000 ? 32_000_000 : 16_000_000
            if let result, result.size.longEdge > ImageFiles.previewLimit {
                let image = await load(result.file, size: result.size, budget: budget)
                guard !Task.isCancelled else { return }
                enhanced = image
                reduced = (image.map { max($0.width, $0.height) } ?? 0) < result.size.longEdge
            }
            if photo.size.longEdge > ImageFiles.previewLimit, original == nil {
                let image = await load(photo.file, size: photo.size, budget: budget / 2)
                guard !Task.isCancelled else { return }
                original = image
                reduced = reduced || (image.map { max($0.width, $0.height) } ?? 0) < photo.size.longEdge
            }
        }
    }

    private func load(_ file: TemporaryImage, size: Pixels, budget: Int) async -> CGImage? {
        await Task.detached(priority: .userInitiated) {
            let ratio = min(1, sqrt(Double(budget) / (Double(size.width) * Double(size.height))))
            let edge = min(8192, Int(Double(size.longEdge) * ratio))
            return try? ImageFiles.thumbnail(ImageFiles.source(file.url), maxEdge: edge)
        }.value
    }
}

// 两张图共用同一个缩放容器。分隔线固定在屏幕上，裁切位置转换回图片坐标。
private struct ZoomCanvas: UIViewRepresentable {
    let original: CGImage
    let enhanced: CGImage?
    let split: CGFloat

    func makeUIView(context: Context) -> PhotoScrollView { PhotoScrollView() }
    func updateUIView(_ view: PhotoScrollView, context: Context) {
        view.update(original: original, enhanced: enhanced, split: split)
    }
}

private final class PhotoScrollView: UIScrollView, UIScrollViewDelegate {
    private let canvas = UIView()
    private let before = CALayer()
    private let after = CALayer()
    private let crop = CALayer()
    private var split: CGFloat = 0.5
    private var aspect: CGFloat = 0
    private var fittedSize = CGSize.zero

    init() {
        super.init(frame: .zero)
        delegate = self
        minimumZoomScale = 1
        maximumZoomScale = 12
        contentInsetAdjustmentBehavior = .never
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        decelerationRate = .fast
        addSubview(canvas)
        canvas.layer.addSublayer(after)
        canvas.layer.addSublayer(before)
        crop.backgroundColor = UIColor.black.cgColor
        before.mask = crop
        let tap = UITapGestureRecognizer(target: self, action: #selector(toggleZoom(_:)))
        tap.numberOfTapsRequired = 2
        addGestureRecognizer(tap)
        accessibilityIdentifier = "upscale.zoom"
    }

    required init?(coder: NSCoder) { nil }

    func update(original: CGImage, enhanced: CGImage?, split: CGFloat) {
        self.split = enhanced == nil ? 1 : split
        if aspect == 0 { aspect = CGFloat(original.width) / CGFloat(original.height) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        before.contents = original
        after.contents = enhanced
        CATransaction.commit()
        setNeedsLayout()
        updateMask()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard aspect > 0, bounds.width > 0, bounds.height > 0, fittedSize != bounds.size else { return }
        fittedSize = bounds.size
        setZoomScale(1, animated: false)
        let width = min(bounds.width, bounds.height * aspect)
        canvas.frame = CGRect(x: 0, y: 0, width: width, height: width / aspect)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        before.frame = canvas.bounds
        after.frame = canvas.bounds
        CATransaction.commit()
        contentSize = canvas.bounds.size
        centerImage()
        updateMask()
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { canvas }
    func scrollViewDidZoom(_ scrollView: UIScrollView) { centerImage(); updateMask() }
    func scrollViewDidScroll(_ scrollView: UIScrollView) { updateMask() }

    private func centerImage() {
        canvas.center = CGPoint(x: max(bounds.width, contentSize.width) / 2,
                                y: max(bounds.height, contentSize.height) / 2)
    }

    private func updateMask() {
        let point = convert(CGPoint(x: bounds.minX + split * bounds.width, y: bounds.midY), to: canvas)
        let width = split <= 0 ? 0 : (split >= 1 ? canvas.bounds.width : min(canvas.bounds.width, max(0, point.x)))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        crop.frame = CGRect(x: 0, y: 0, width: width, height: canvas.bounds.height)
        CATransaction.commit()
    }

    @objc private func toggleZoom(_ gesture: UITapGestureRecognizer) {
        if zoomScale > 1.01 { setZoomScale(1, animated: true); return }
        let center = gesture.location(in: canvas)
        let size = CGSize(width: bounds.width / 3, height: bounds.height / 3)
        zoom(to: CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2,
                        width: size.width, height: size.height), animated: true)
    }
}
