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
                    if workspace.photo != nil {
                        if wide {
                            HStack(alignment: .top, spacing: 20) {
                                preview(height: canvasHeight)
                                controls.frame(width: 330)
                            }
                        } else {
                            preview(height: canvasHeight)
                            controls
                        }
                    } else {
                        emptyWorkspace
                        controls
                    }
                }
                .frame(maxWidth: wide ? 1_240 : 620)
                .padding(.horizontal, wide ? 32 : 20)
                .padding(.top, workspace.photo == nil ? 8 : 16)
                .padding(.bottom, 20)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(StillupStyle.background.ignoresSafeArea())
        .navigationTitle("超分")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            if let openSettings {
                ToolbarItem(placement: .topBarLeading) { AppSettingsButton(action: openSettings) }
            }
            if workspace.photo != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    PhotosPicker(selection: $pickerItem, matching: .images, preferredItemEncoding: .current) {
                        Label("更换照片", systemImage: "photo").labelStyle(.iconOnly)
                    }
                    .disabled(workspace.busy)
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

    private var emptyWorkspace: some View {
        HomePanel(title: "选取照片", icon: "photo.on.rectangle", detail: "放大照片或插画，对比原图与增强效果") {
            if workspace.loading {
                ProgressView("正在读取照片…")
            } else {
                photoPicker
            }
        }
    }

    private func preview(height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let photo = workspace.photo {
                HStack {
                    Text("预览").font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button("全屏预览", systemImage: "arrow.up.left.and.arrow.down.right") {
                        showFullPreview = true
                    }
                    .labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
                }
                ComparisonView(photo: photo, result: workspace.result, split: $split)
                    .frame(height: height)
                    .onTapGesture(count: 2) { showFullPreview = true }
                    .background(StillupStyle.canvas, in: RoundedRectangle(cornerRadius: 12))
                ComparisonLabels(photo: photo, result: workspace.result)
                if let result = workspace.result { exportRow(result) }
            }
        }
        .modifier(Card())
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("超分模型").font(.headline).accessibilityAddTraits(.isHeader)
            Picker("图片类别", selection: Binding(get: { workspace.kind }, set: { workspace.select($0) })) {
                ForEach(ImageKind.allCases) { kind in Text(kind.rawValue).tag(kind) }
            }
            .pickerStyle(.segmented)
            .disabled(workspace.busy)

            VStack(spacing: 8) {
                ForEach(workspace.kind.models) { model in modelRow(model) }
            }
            .disabled(workspace.busy)
            if workspace.model == .animeDetail {
                Toggle(isOn: $workspace.refine) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("双向增强").font(.subheadline.weight(.semibold))
                        Text("融合原图和镜像的预测，减轻线条方向差异。推理次数翻倍。")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .tint(appTint)
                .disabled(workspace.busy)
            }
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
            } else if workspace.photo != nil {
                Button { workspace.start() } label: {
                    Label("开始超分", systemImage: "sparkles")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(PrimaryButton())
                .disabled(workspace.plan?.canEnlarge != true || workspace.busy)
            }
        }
        .modifier(Card())
    }

    private func modelRow(_ model: UpscaleModel) -> some View {
        let selected = workspace.model == model
        return Button {
            workspace.model = model
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.title)
                        .font(.subheadline.weight(.semibold))
                    Text(model.description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? appTint : Color.secondary)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(selected ? Palette.soft : Palette.field, in: RoundedRectangle(cornerRadius: 14))
            .overlay {
                if selected { RoundedRectangle(cornerRadius: 14).stroke(appTint.opacity(0.6), lineWidth: 1) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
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
                .frame(minWidth: 44, minHeight: 44)
                .disabled(workspace.cancelling)
        }
    }

    private var photoPicker: some View {
        PhotosPicker(selection: $pickerItem, matching: .images, preferredItemEncoding: .current) {
            Label("打开照片图库", systemImage: "photo")
        }
        .buttonStyle(PrimaryButton(minHeight: 46))
        .disabled(workspace.busy)
    }

    private func exportRow(_ result: UpscaleResult) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { exportActions(result) }
            VStack(alignment: .leading, spacing: 8) { exportActions(result) }
        }
        .buttonStyle(QuietButton())
    }

    @ViewBuilder
    private func exportActions(_ result: UpscaleResult) -> some View {
        Button(workspace.saved ? "已存入照片" : "存入照片",
               systemImage: workspace.saved ? "checkmark" : "arrow.down.to.line") {
            Task { await workspace.save() }
        }
        .disabled(workspace.busy || workspace.saved)
        .frame(minHeight: 44)
        ShareLink(item: result.file.url, preview: SharePreview("MediaKit · \(result.size.label)")) {
            Label("分享 PNG", systemImage: "square.and.arrow.up")
        }
        .disabled(workspace.busy)
        .frame(minHeight: 44)
    }
}
