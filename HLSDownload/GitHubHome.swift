import SwiftUI
import UIKit

struct GitHubHome: View {
    let openSettings: (() -> Void)?
    @State private var model = GitHubModel()
    @State private var install: GitHubModel.Job?
    @State private var share: ShareItem?
    @FocusState private var linkFocused: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= 760 && !typeSize.isAccessibilitySize
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    editor
                    if let notice = model.notice { status(notice) }
                    if let repo = model.repo, let link = model.link {
                        repoCard(repo, link: link)
                        if !model.versions.isEmpty {
                            versionPicker
                            if !model.items.isEmpty { filesCard }
                        }
                    }
                    if !model.jobs.isEmpty { downloadsCard }
                    if model.repo == nil, !model.resolving, model.notice == nil { hint }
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
        .sheet(item: $share) { item in
            ShareSheet(url: item.url)
        }
        .confirmationDialog("安装 \(install?.item.name ?? "")", isPresented: installBinding, titleVisibility: .visible) {
            if let job = install {
                Button("用全能签打开") { openSigner(job.item.url) }
                Button("用其它 App 打开") {
                    if let local = localURL(job) { share = ShareItem(url: local) }
                }
                Button("复制下载链接") { UIPasteboard.general.url = job.item.url }
            }
            Button("取消", role: .cancel) { install = nil }
        } message: {
            Text("全能签会重新接一次下载；用其它 App 打开会直接使用已下载的文件。")
        }
    }

    private var installBinding: Binding<Bool> {
        Binding(get: { install != nil }, set: { if !$0 { install = nil } })
    }

    private func localURL(_ job: GitHubModel.Job) -> URL? {
        if case .done(let url) = job.state { return url }
        return nil
    }

    private func openSigner(_ url: URL) {
        install = nil
        let query = url.absoluteString.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? url.absoluteString
        guard let scheme = URL(string: "nsk-sign://web?url=\(query)") else { return }
        UIApplication.shared.open(scheme) { opened in
            if !opened {
                Task { @MainActor in
                    model.report("没有检测到全能签，可以先用「用其它 App 打开」把文件交给签名工具。")
                }
            }
        }
    }

    // MARK: 输入

    private var editor: some View {
        @Bindable var model = model
        return VStack(alignment: .leading, spacing: 14) {
            TextField("粘贴仓库、Releases 或标签链接", text: $model.input, axis: .vertical)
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
                    Text("正在解析…").font(.subheadline.weight(.medium))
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

    // MARK: 仓库

    private func repoCard(_ repo: GHRepo, link: GitHubLink) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "shippingbox.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(Palette.accent)
                    .frame(width: 30, height: 30)
                VStack(alignment: .leading, spacing: 3) {
                    Text(link.title)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let description = repo.description, !description.isEmpty {
                        Text(description)
                            .font(.subheadline)
                            .foregroundStyle(Palette.muted)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
            }

            HStack(spacing: 14) {
                meta("star.fill", repo.starText)
                if let language = repo.language { meta("circle.fill", language) }
                if let date = repo.dateText { meta("clock", date) }
                Spacer(minLength: 0)
                Button {
                    model.copySummary()
                } label: {
                    Label(model.copied ? "已复制" : "复制简介",
                          systemImage: model.copied ? "checkmark" : "doc.on.doc")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Palette.accent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Palette.soft, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .modifier(Card())
    }

    private func meta(_ symbol: String, _ text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).font(.system(size: 10, weight: .semibold))
            Text(text).font(.caption)
        }
        .foregroundStyle(Palette.muted)
    }

    // MARK: 版本

    private var versionPicker: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("版本")
                    .font(.subheadline.weight(.semibold))
                Text("\(model.versions.count) 个")
                    .font(.caption)
                    .foregroundStyle(Palette.muted)
                Spacer()
                if let selected = model.selectedVersion, let date = selected.date {
                    Text(date).font(.caption).foregroundStyle(Palette.muted)
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(model.versions) { version in
                        let active = version.tag == model.selectedTag
                        Button {
                            model.select(version.tag)
                        } label: {
                            VStack(spacing: 2) {
                                Text(version.tag)
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                if version.prerelease {
                                    Text("预发布").font(.system(size: 9))
                                }
                            }
                            .foregroundStyle(active ? Color.white : Palette.ink)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(active ? Palette.accent : Palette.field, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 1)
            }
        }
        .modifier(Card())
    }

    // MARK: 文件

    private var filesCard: some View {
        VStack(spacing: 0) {
            ForEach(Array(model.items.enumerated()), id: \.element.id) { index, item in
                fileRow(item)
                if index < model.items.count - 1 {
                    Divider().overlay(Palette.line).padding(.leading, 38)
                }
            }
        }
        .modifier(Card())
    }

    private func fileRow(_ item: DownloadItem) -> some View {
        let job = model.job(for: item)
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                linkFocused = false
                model.download(item)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: item.symbol)
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(Palette.muted)
                        .frame(width: 26)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.name)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Palette.ink)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(subtitle(item, job: job))
                            .font(.caption)
                            .foregroundStyle(Palette.muted)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    trailing(item: item, job: job)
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
            }
        }
    }

    @ViewBuilder
    private func trailing(item: DownloadItem, job: GitHubModel.Job?) -> some View {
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
                Circle().stroke(Palette.line, lineWidth: 3)
                Circle()
                    .trim(from: 0, to: min(max(fraction, 0), 1))
                    .stroke(Palette.accent, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 26, height: 26)
        case .done(let url):
            HStack(spacing: 8) {
                Button {
                    share = ShareItem(url: url)
                } label: {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Palette.muted)
                        .frame(width: 34, height: 34)
                        .background(Palette.field, in: Circle())
                }
                .buttonStyle(.plain)
                if item.isIPA {
                    Button("安装") { install = job }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 34)
                        .background(Palette.accent, in: Capsule())
                        .buttonStyle(.plain)
                } else {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(Palette.success)
                }
            }
        case .failed:
            Button("重试") { model.download(item) }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Palette.accent)
                .padding(.horizontal, 14)
                .frame(minHeight: 36)
                .background(Palette.soft, in: Capsule())
        }
    }

    private func subtitle(_ item: DownloadItem, job: GitHubModel.Job?) -> String {
        switch job?.state {
        case .running(_, _, _, _):
            return [item.sizeText, job?.mode, job?.source].compactMap { $0 }.joined(separator: " · ")
        case .done:
            return "已保存到 文件 → \(appDisplayName) → GitHub"
        case .failed(let message):
            return message
        default:
            var parts = [item.isSource ? "源码包" : item.sizeText]
            if item.size > 0 { parts.append(GitHubModel.modeName(size: item.size)) }
            return parts.joined(separator: " · ")
        }
    }

    // MARK: 下载记录

    private var downloadsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("本机文件")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if !model.jobs.contains(where: { $0.active }) {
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
                        Text(job.item.name)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(detail(job))
                            .font(.caption2)
                            .foregroundStyle(Palette.muted)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 6)
                    if case .done = job.state {
                        Button {
                            install = job
                        } label: {
                            Text(job.item.isIPA ? "安装" : "打开")
                                .font(.caption.weight(.semibold))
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
        case .waiting: return "等待中"
        case .running(_, _, _, let speed):
            let rate = speed > 0 ? " · \(ByteCountFormatter.string(fromByteCount: speed, countStyle: .file))/s" : ""
            return "\(job.mode ?? "下载中")\(rate)"
        case .done: return "已完成" + (job.source.map { " · \($0)" } ?? "")
        case .failed(let message): return message
        }
    }

    // MARK: 其它

    private var appDisplayName: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "MediaKit 2"
    }

    private func status(_ notice: GitHubModel.Notice) -> some View {
        Label(notice.text, systemImage: notice.error ? "exclamationmark.circle" : "checkmark.circle.fill")
            .font(.subheadline)
            .foregroundStyle(notice.error ? Palette.failure : Palette.success)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(notice.error ? Palette.failure.opacity(0.07) : Palette.success.opacity(0.07),
                        in: RoundedRectangle(cornerRadius: 13))
    }

    private var hint: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("支持的链接")
                .font(.subheadline.weight(.semibold))
            row("仓库地址", "列出所有 Release 与标签")
            row("releases/tag/…", "直接定位到该版本")
            row("下载方式", "自动测速，多源竞速")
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

struct ShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

struct ShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
