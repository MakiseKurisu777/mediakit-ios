import SwiftUI

struct GitHubHome: View {
    let openSettings: (() -> Void)?
    @State private var model = GitHubModel()
    @FocusState private var linkFocused: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= 760 && !typeSize.isAccessibilitySize
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    editor
                    if let notice = model.notice { status(notice) }
                    if let release = model.release, let link = model.link {
                        releaseCard(release, link: link)
                    }
                    if !model.jobs.isEmpty { downloadsCard }
                    if model.release == nil, !model.resolving, model.notice == nil { hint }
                }
                .frame(maxWidth: wide ? 720 : 580)
                .padding(.horizontal, wide ? 32 : 20)
                .padding(.top, 20)
                .padding(.bottom, 34)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .background(Palette.canvas.ignoresSafeArea())
        .foregroundStyle(Palette.ink)
        .tint(Palette.accent)
        .navigationTitle("GitHub")
        .toolbar {
            if let openSettings {
                ToolbarItem(placement: .topBarLeading) { AppSettingsButton(action: openSettings) }
            }
        }
    }

    // MARK: 输入

    private var editor: some View {
        @Bindable var model = model
        return VStack(alignment: .leading, spacing: 14) {
            TextField("粘贴 github.com 仓库或 Releases 链接", text: $model.input, axis: .vertical)
                .font(.body)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .lineLimit(1...3)
                .focused($linkFocused)
                .disabled(model.resolving)
                .padding(14)
                .background(Palette.field, in: RoundedRectangle(cornerRadius: 13))
                .accessibilityLabel("GitHub 仓库或 Releases 链接")

            HStack(spacing: 9) {
                if model.resolving {
                    ProgressView()
                    Text("正在获取 Release…").font(.subheadline.weight(.medium))
                    Spacer()
                    Button("取消") { model.cancelResolve() }
                        .buttonStyle(QuietButton())
                } else {
                    PasteButton(payloadType: String.self) {
                        linkFocused = false
                        model.paste($0)
                    }
                    .font(.subheadline.weight(.semibold))
                    .buttonBorderShape(.roundedRectangle(radius: 11))
                    .controlSize(.large)
                    .tint(Palette.accent)
                    Button {
                        linkFocused = false
                        model.resolve()
                    } label: {
                        Label("解析", systemImage: "arrow.right")
                            .labelStyle(.titleAndIcon)
                    }
                    .buttonStyle(PrimaryButton())
                    .disabled(model.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .opacity(model.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.55 : 1)
                }
            }
        }
        .modifier(Card())
    }

    // MARK: Release

    private func releaseCard(_ release: GHRelease, link: GitHubLink) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "shippingbox.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(Palette.accent)
                    .frame(width: 30, height: 30)
                VStack(alignment: .leading, spacing: 4) {
                    Text(link.title)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    HStack(spacing: 6) {
                        Text(release.tagName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Palette.accent)
                        if let date = release.dateText {
                            Text("· \(date)")
                                .font(.caption)
                                .foregroundStyle(Palette.muted)
                        }
                        if release.prerelease == true {
                            Text("预发布")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Palette.soft, in: Capsule())
                                .foregroundStyle(Palette.accent)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.bottom, 14)

            Divider().overlay(Palette.line)

            assetRows(release.assets)
        }
        .modifier(Card())
    }

    private func assetRows(_ assets: [GHAsset]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(assets.enumerated()), id: \.element.id) { index, asset in
                assetRow(asset)
                if index < assets.count - 1 {
                    Divider().overlay(Palette.line).padding(.leading, 38)
                }
            }
        }
    }

    private func assetRow(_ asset: GHAsset) -> some View {
        let job = model.job(for: asset)
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                linkFocused = false
                model.download(asset)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: asset.symbol)
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(Palette.muted)
                        .frame(width: 26)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(asset.name)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Palette.ink)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(subtitle(asset, job: job))
                            .font(.caption)
                            .foregroundStyle(Palette.muted)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    trailing(asset: asset, job: job)
                }
                .contentShape(Rectangle())
                .padding(.vertical, 10)
            }
            .buttonStyle(.plain)
            .disabled(job?.active == true)

            if let job, case .running(let fraction, let received, let total, let speed) = job.state {
                VStack(spacing: 5) {
                    ProgressView(value: min(max(fraction, 0), 1))
                        .tint(Palette.accent)
                    HStack {
                        Text("\(ByteCountFormatter.string(fromByteCount: received, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))")
                        Spacer()
                        if speed > 0 {
                            Text("\(ByteCountFormatter.string(fromByteCount: speed, countStyle: .file))/s")
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(Palette.muted)
                }
                .padding(.bottom, 10)
                .transition(.opacity)
            }
        }
    }

    @ViewBuilder
    private func trailing(asset: GHAsset, job: GitHubModel.Job?) -> some View {
        switch job?.state {
        case .none:
            Text("下载")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Palette.accent)
                .padding(.horizontal, 14)
                .frame(minHeight: 36)
                .background(Palette.soft, in: Capsule())
        case .waiting:
            ProgressView().frame(width: 36, height: 36)
        case .running(let fraction, _, _, _):
            ZStack {
                Circle()
                    .stroke(Palette.line, lineWidth: 3)
                Circle()
                    .trim(from: 0, to: min(max(fraction, 0), 1))
                    .stroke(Palette.accent, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 26, height: 26)
        case .done(let url):
            HStack(spacing: 10) {
                ShareLink(item: url) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Palette.accent)
                        .frame(width: 36, height: 36)
                        .background(Palette.soft, in: Circle())
                }
                .buttonStyle(.plain)
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(Palette.success)
            }
        case .failed:
            Button("重试") { model.download(asset) }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Palette.accent)
                .padding(.horizontal, 14)
                .frame(minHeight: 36)
                .background(Palette.soft, in: Capsule())
        }
    }

    private func subtitle(_ asset: GHAsset, job: GitHubModel.Job?) -> String {
        switch job?.state {
        case .running(_, _, _, _):
            return asset.sizeText
        case .done:
            return "已保存到 文件 → \(appDisplayName) → GitHub"
        case .failed(let message):
            return message
        default:
            return asset.sizeText
        }
    }

    // MARK: 下载记录

    private var downloadsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("本机文件")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if model.jobs.contains(where: { $0.active }) == false {
                    Button("清除记录") {
                        for job in model.jobs where !job.active { model.remove(job.id) }
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Palette.muted)
                }
            }
            ForEach(model.jobs) { job in
                HStack(spacing: 10) {
                    Image(systemName: "folder")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Palette.muted)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(job.asset.name)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(detail(job))
                            .font(.caption2)
                            .foregroundStyle(Palette.muted)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 6)
                    if case .done(let url) = job.state {
                        ShareLink(item: url) {
                            Image(systemName: "square.and.arrow.up")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(Palette.accent)
                        }
                        .buttonStyle(.plain)
                    } else if job.active {
                        Button("取消") { model.cancel(job.id) }
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Palette.failure)
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .modifier(Card())
    }

    private func detail(_ job: GitHubModel.Job) -> String {
        switch job.state {
        case .waiting: "等待中"
        case .running(_, _, _, let speed):
            speed > 0 ? "下载中 · \(ByteCountFormatter.string(fromByteCount: speed, countStyle: .file))/s" : "下载中"
        case .done: "已完成" + (job.source.map { " · \($0)" } ?? "")
        case .failed(let message): message
        }
    }

    // MARK: 其它

    private func status(_ notice: GitHubModel.Notice) -> some View {
        Label(notice.text, systemImage: notice.error ? "exclamationmark.circle" : "checkmark.circle.fill")
            .font(.subheadline)
            .foregroundStyle(notice.error ? Palette.failure : Palette.success)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(notice.error ? Palette.failure.opacity(0.07) : Palette.success.opacity(0.07),
                        in: RoundedRectangle(cornerRadius: 13))
            .accessibilityAddTraits(.updatesFrequently)
    }

    private var appDisplayName: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "MediaKit 2"
    }

    private var hint: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("怎么用")
                .font(.subheadline.weight(.semibold))
            row("仓库地址", "自动取最新 Release")
            row("releases/tag/…", "取指定版本")
            row("选择文件", "下载时自动选最快的节点")
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.field, in: RoundedRectangle(cornerRadius: 16))
    }

    private func row(_ title: String, _ detail: String) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(Palette.ink)
                .frame(width: 110, alignment: .leading)
            Text(detail)
                .font(.caption)
                .foregroundStyle(Palette.muted)
            Spacer(minLength: 0)
        }
    }
}
