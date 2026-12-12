import SwiftUI

struct ComparisonView: View {
    let photo: ImportedPhoto
    let result: UpscaleResult?
    @Binding var split: CGFloat
    var zoom: CGFloat = 1

    @State private var pan: CGSize = .zero
    @GestureState private var drag: CGSize = .zero

    var body: some View {
        GeometryReader { proxy in
            let aspect = CGFloat(photo.size.width) / CGFloat(photo.size.height)
            let width = min(proxy.size.width, proxy.size.height * aspect)
            let size = CGSize(width: width, height: width / aspect)
            let offset = bounded(CGSize(width: pan.width + drag.width, height: pan.height + drag.height), in: size)

            ZStack {
                if let result {
                    layer(result.preview, size: size, offset: offset)
                    layer(photo.preview, size: size, offset: offset)
                        .mask(alignment: .leading) {
                            Rectangle().frame(width: size.width * split)
                        }
                } else {
                    layer(photo.preview, size: size, offset: offset)
                }
            }
            .clipped()
            .contentShape(Rectangle())
            .gesture(
                DragGesture()
                    .updating($drag) { value, drag, _ in drag = value.translation }
                    .onEnded { value in
                        pan = bounded(CGSize(width: pan.width + value.translation.width, height: pan.height + value.translation.height), in: size)
                    },
                isEnabled: zoom > 1
            )
            .overlay {
                if result != nil {
                    divider(size: size)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onChange(of: zoom) { _, _ in pan = .zero }
    }

    private func layer(_ image: CGImage, size: CGSize, offset: CGSize) -> some View {
        Image(decorative: image, scale: 1)
            .resizable()
            .frame(width: size.width * zoom, height: size.height * zoom)
            .offset(x: offset.width, y: offset.height)
            .frame(width: size.width, height: size.height)
    }

    private func divider(size: CGSize) -> some View {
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

    private func bounded(_ offset: CGSize, in size: CGSize) -> CGSize {
        let horizontal = size.width * (zoom - 1) / 2
        let vertical = size.height * (zoom - 1) / 2
        return CGSize(
            width: min(horizontal, max(-horizontal, offset.width)),
            height: min(vertical, max(-vertical, offset.height))
        )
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
                label("超分结果 · \(result.model.title)", pixels: result.size, alignment: .trailing)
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
    @State private var zoom: CGFloat = 1

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                Button {
                    dismiss()
                } label: {
                    Text("完成").fontWeight(.semibold).frame(minWidth: 44, minHeight: 44)
                }
                Spacer()
                Picker("预览放大", selection: $zoom) {
                    Text("适合").tag(CGFloat(1))
                    Text("2×").tag(CGFloat(2))
                    Text("3×").tag(CGFloat(3))
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 200)
            }
            ComparisonView(photo: photo, result: result, split: $split, zoom: zoom)
                .background(StillupStyle.canvas, in: RoundedRectangle(cornerRadius: 16))
            ComparisonLabels(photo: photo, result: result)
        }
        .padding(20)
        .background(StillupStyle.background.ignoresSafeArea())
    }
}
