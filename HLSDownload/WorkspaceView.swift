import PhotosUI
import SwiftUI

struct WorkspaceView: View {
    let openSettings: (() -> Void)?
    @State private var workspace = Workspace()
    @State private var pickerItem: PhotosPickerItem?
    @State private var split: CGFloat = 0.5
    @State private var showFullPreview = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= 850 && !dynamicTypeSize.isAccessibilitySize
            let canvasHeight = wide ? min(620, max(300, geometry.size.height - 235))
                : min(430, max(215, geometry.size.height * 0.37))

            ScrollView {
                VStack(alignment: .leading, spacing: wide ? 26 : 16) {
                    if wide {
                        HStack(alignment: .top, spacing: 22) {
                            preview(height: canvasHeight)
                            controls.frame(width: 330)
                        }
                    } else {
                        preview(height: canvasHeight)
                        controls
                    }
                }
                .frame(maxWidth: wide ? 1_240 : 620)
                .padding(.horizontal, wide ? 32 : 18)
                .padding(.top, wide ? 30 : 12)
                .padding(.bottom, 26)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(StillupStyle.background.ignoresSafeArea())
        .navigationTitle("超分")
        .toolbar {
            if let openSettings {
                ToolbarItem(placement: .topBarLeading) { AppSettingsButton(action: openSettings) }
            }
            if workspace.photo != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    photoPicker("换一张", systemImage: "photo.on.rectangle", prominent: false)
                }
            }
        }
        .task(id: pickerItem) {
            guard let pickerItem else { return }
            await workspace.open(pickerItem)
            self.pickerItem = nil
        }
        .onChange(of: workspace.result?.file.url) { _, _ in split = 0.5 }
        .fullScreenCover(isPresented: $showFullPreview) {
            if let photo = workspace.photo {
                FullComparison(photo: photo, result: workspace.result, split: $split)
                    .tint(StillupStyle.accent)
            }
        }
        .alert("操作失败", isPresented: errorIsPresented) {
            Button("好", role: .cancel) { workspace.error = nil }
        } message: {
            Text(workspace.error ?? "")
        }
    }

    private var errorIsPresented: Binding<Bool> {
        Binding(get: { workspace.error != nil }, set: { if !$0 { workspace.error = nil } })
    }

    private func preview(height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let photo = workspace.photo {
                HStack {
                    Text("预览").font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button {
                        showFullPreview = true
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .frame(width: 44, height: 38)
                    }
                    .accessibilityLabel("全屏预览")
                }
                ComparisonView(photo: photo, result: workspace.result, split: $split)
                    .padding(8)
                    .frame(height: height)
                    .background(StillupStyle.canvas, in: RoundedRectangle(cornerRadius: 16))
                ComparisonLabels(photo: photo, result: workspace.result)
                if let result = workspace.result {
                    exportRow(result)
                }
            } else {
                VStack(spacing: 13) {
                    Image(systemName: "photo")
                        .font(.system(size: 32, weight: .light))
                        .foregroundStyle(StillupStyle.accent)
                        .frame(width: 66, height: 66)
                        .background(.white.opacity(0.84), in: RoundedRectangle(cornerRadius: 20))
                        .accessibilityHidden(true)
                    Text("选一张图开始").font(.title3.weight(.semibold))
                    if workspace.loading {
                        ProgressView("正在读取照片")
                            .padding(.vertical, 8)
                    } else {
                        photoPicker("选取照片", systemImage: "plus", prominent: true)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: height)
                .background(StillupStyle.canvas, in: RoundedRectangle(cornerRadius: 16))
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(Panel())
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("超分模型").font(.headline).accessibilityAddTraits(.isHeader)
            Picker("图片类别", selection: Binding(get: { workspace.kind }, set: { workspace.select($0) })) {
                ForEach(ImageKind.allCases) { kind in Text(kind.rawValue).tag(kind) }
            }
            .pickerStyle(.segmented)
            .disabled(workspace.busy)

            VStack(spacing: 7) {
                ForEach(workspace.kind.models) { model in modelRow(model) }
            }
            .disabled(workspace.busy)

            Divider()

            HStack {
                Text("输出倍率").font(.subheadline.weight(.semibold))
                Spacer()
                Picker("输出倍率", selection: $workspace.scale) {
                    ForEach(Magnification.allCases) { scale in Text(scale.label).tag(scale) }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 142)
                .disabled(workspace.busy)
            }

            if let plan = workspace.plan {
                VStack(alignment: .leading, spacing: 5) {
                    if plan.canEnlarge {
                        Text("预计输出 \(plan.estimatedOutput.label)")
                            .font(.caption.monospacedDigit())
                        if plan.reducesInput {
                            Text("为控制内存，大图会先等比缩小。")
                                .font(.caption)
                        }
                    } else {
                        Text("图片已达到当前输出上限，请换一张较小的图。")
                            .font(.caption)
                    }
                }
                .foregroundStyle(.secondary)
            }

            if let fraction = workspace.fraction {
                progressRow(fraction)
            } else {
                Button { workspace.start() } label: {
                    Label("开始超分", systemImage: "sparkles")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 36)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.roundedRectangle(radius: 13))
                .disabled(workspace.plan?.canEnlarge != true || workspace.busy)
            }
        }
        .padding(16)
        .modifier(Panel())
    }

    private func modelRow(_ model: UpscaleModel) -> some View {
        let selected = workspace.model == model
        return Button {
            workspace.model = model
        } label: {
            HStack(spacing: 10) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .font(.body)
                    .foregroundStyle(selected ? StillupStyle.accent : .secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 7) {
                            Text(model.title).font(.subheadline.weight(.semibold))
                            recommendation(model)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(model.title).font(.subheadline.weight(.semibold))
                            recommendation(model)
                        }
                    }
                    Text(model.description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(ModelRowStyle(selected: selected))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func recommendation(_ model: UpscaleModel) -> some View {
        Text(model.recommendation)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(model.isPreferred ? StillupStyle.accent : .secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(model.isPreferred ? StillupStyle.accent.opacity(0.09) : Color.gray.opacity(0.10), in: Capsule())
    }

    private func progressRow(_ progress: Double) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(workspace.cancelling ? "正在取消" : progress >= 0.98 ? "正在生成图片" : "正在超分")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(progress, format: .percent.precision(.fractionLength(0)))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: progress)
                .accessibilityLabel("超分进度")
            Button("取消") { workspace.cancel() }
                .font(.subheadline)
                .frame(minHeight: 40)
                .disabled(workspace.cancelling)
        }
    }

    @ViewBuilder
    private func photoPicker(_ title: String, systemImage: String, prominent: Bool) -> some View {
        if prominent {
            picker(title, systemImage: systemImage)
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.roundedRectangle(radius: 12))
                .controlSize(.large)
        } else {
            picker(workspace.loading ? "读取中" : title, systemImage: systemImage)
                .buttonStyle(.bordered)
                .buttonBorderShape(.roundedRectangle(radius: 12))
        }
    }

    private func picker(_ title: String, systemImage: String) -> some View {
        PhotosPicker(selection: $pickerItem, matching: .images, preferredItemEncoding: .current) {
            Label(title, systemImage: systemImage).font(.subheadline.weight(.semibold))
        }
        .disabled(workspace.busy)
    }

    private func exportRow(_ result: UpscaleResult) -> some View {
        HStack(spacing: 10) {
            Button {
                Task { await workspace.save() }
            } label: {
                Label(workspace.saved ? "已存入照片" : "存入照片", systemImage: workspace.saved ? "checkmark" : "arrow.down.to.line")
                    .frame(maxWidth: .infinity, minHeight: 26)
            }
            .disabled(workspace.busy || workspace.saved)
            ShareLink(item: result.file.url, preview: SharePreview("MediaKit · \(result.size.label)")) {
                Label("分享 PNG", systemImage: "square.and.arrow.up")
                    .frame(maxWidth: .infinity, minHeight: 26)
            }
            .disabled(workspace.busy)
        }
        .font(.subheadline.weight(.semibold))
        .buttonStyle(.bordered)
        .buttonBorderShape(.roundedRectangle(radius: 11))
    }
}

private struct Panel: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(.white, in: RoundedRectangle(cornerRadius: 22))
            .overlay {
                RoundedRectangle(cornerRadius: 22)
                    .strokeBorder(StillupStyle.border, lineWidth: 1)
                    .allowsHitTesting(false)
            }
    }
}

private struct ModelRowStyle: ButtonStyle {
    let selected: Bool

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12)
        configuration.label
            .foregroundStyle(StillupStyle.ink)
            .background(selected ? StillupStyle.accent.opacity(0.065) : StillupStyle.background, in: shape)
            .overlay {
                shape.strokeBorder(selected ? StillupStyle.accent.opacity(0.43) : StillupStyle.border, lineWidth: 1)
            }
            .contentShape(shape)
            .opacity(configuration.isPressed ? 0.68 : 1)
    }
}
