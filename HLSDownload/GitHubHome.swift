import SwiftUI
import ZIPFoundation
import UIKit
import WebKit

struct GitHubHome: View {
    let openSettings: (() -> Void)?
    @State private var model = GitHubModel()
    @State private var favorites = FavoritesStore.shared
    @State private var share: ShareItem?
    @State private var install: IPAInstallRequest?
    @State private var showFavorites = false
    @State private var showReadme = false
    @State private var naming = false
    @State private var newName = ""
    @State private var showDownloads = false
    @FocusState private var linkFocused: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        List {
            Section {
                editor
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
            if let notice = model.notice {
                Section {
                    Label(notice.text, systemImage: notice.error ? "exclamationmark.circle" : "checkmark.circle")
                        .foregroundStyle(notice.error ? Palette.failure : Palette.success)
                }
            }
            if let repo = model.repo {
                Section("仓库") {
                    repoSummary(repo)
                    Button("查看项目简介", systemImage: "doc.text") {
                        model.loadReadme()
                        showReadme = true
                    }
                }
                if !model.versions.isEmpty {
                    Section("发布版本") {
                        versionPicker
                        if let date = model.selectedVersion?.date { LabeledContent("发布日期", value: date) }
                    }
                }
                if !model.items.isEmpty {
                    Section("文件") {
                        ForEach(model.items) { item in
                            fileRow(item, job: model.job(for: item))
                        }
                    }
                }
            } else if !model.resolving, model.notice == nil, !favorites.items.isEmpty {
                Section("收藏的项目") {
                    ForEach(favorites.items.prefix(4)) { item in
                        Button { open(item) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "bookmark.fill").foregroundStyle(Palette.accent)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.name).font(.body.weight(.medium)).lineLimit(1)
                                    Text(item.slug).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                if item.hasUpdate { Text("新版本").font(.caption).foregroundStyle(Palette.accent) }
                                Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.tertiary)
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .contentMargins(.top, 8, for: .scrollContent)
        .listSectionSpacing(18)
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("GitHub")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            if let openSettings {
                ToolbarItem(placement: .topBarLeading) { AppSettingsButton(action: openSettings) }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button("下载记录", systemImage: "arrow.down.circle") { showDownloads = true }
                Button("收藏的项目", systemImage: "bookmark") { showFavorites = true }
                    .accessibilityIdentifier("github.favorites")
                if model.repo != nil {
                    Menu("更多", systemImage: "ellipsis") { repositoryActions }
                }
            }
        }
        .sheet(item: $share) { ShareSheet(url: $0.url) }
        .sheet(item: $install) { IPAInstallSheet(request: $0) }
        .navigationDestination(isPresented: $showDownloads) { downloadsView }
        .sheet(isPresented: $showFavorites) {
            FavoritesSheet(store: favorites) { item in
                showFavorites = false
                open(item)
            }
        }
        .sheet(isPresented: $showReadme) {
            ReadmeSheet(model: model, title: model.link?.title ?? "", summary: model.repo?.description,
                        baseURL: model.link.flatMap {
                            URL(string: "https://github.com/\($0.owner)/\($0.repo)/raw/HEAD/")
                        })
        }
        .alert("收藏项目", isPresented: $naming) {
            TextField("名称", text: $newName)
            Button("收藏") { commitFavorite() }
            Button("取消", role: .cancel) {}
        }
        .task { await favorites.refresh() }
    }

    private var editor: some View {
        @Bindable var model = model
        return HomePanel(title: "查找发布文件", icon: "shippingbox", detail: "支持 GitHub 仓库、版本和 Releases 链接") {
            TextField("输入仓库或版本链接", text: $model.input)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .submitLabel(.go)
                .focused($linkFocused)
                .onSubmit(resolve)
                .disabled(model.resolving)
                .accessibilityLabel("GitHub 仓库或 Releases 链接")
                .modifier(LinkFieldStyle())
            if model.resolving {
                HStack {
                    ProgressView("正在读取仓库…")
                    Spacer()
                    Button("取消") { model.cancelResolve() }
                        .buttonStyle(.borderless)
                }
            } else {
                LinkActions(title: "打开仓库", icon: "arrow.right", hint: "粘贴后打开仓库") { text in
                    linkFocused = false
                    model.paste([text])
                } submit: { resolve() }
            }
        }
    }

    private func resolve() {
        guard !model.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            linkFocused = true
            return
        }
        linkFocused = false
        model.resolve()
    }

    private func open(_ item: FavoriteRepo) {
        favorites.markSeen(item)
        model.input = "https://github.com/\(item.owner)/\(item.repo)"
        resolve()
    }

    private func openFile(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            model.report("本机文件已移动或移除。")
            return
        }
        share = ShareItem(url: url)
    }

    private func repoSummary(_ repo: GHRepo) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(repo.fullName).font(.headline)
                .textSelection(.enabled)
            if let description = repo.description, !description.isEmpty {
                Text(description).font(.subheadline).foregroundStyle(.secondary)
            }
            Label([repo.starText, repo.language].compactMap { $0 }.joined(separator: " · "), systemImage: "star")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
        .contextMenu { repositoryActions }
    }

    @ViewBuilder
    private var repositoryActions: some View {
        if let link = model.link {
            Button("复制项目简介", systemImage: "doc.on.doc") { model.copySummary() }
            if let item = favorites.items.first(where: { $0.owner == link.owner && $0.repo == link.repo }) {
                Button("移除收藏", systemImage: "bookmark.slash") { favorites.remove(item) }
            } else {
                Button("收藏此项目", systemImage: "bookmark") {
                    newName = model.repo?.fullName ?? link.title
                    naming = true
                }
            }
        }
    }

    private func commitFavorite() {
        guard let link = model.link else { return }
        favorites.add(owner: link.owner, repo: link.repo, name: newName, tag: model.selectedTag)
    }

    private var versionPicker: some View {
        Picker("版本", selection: Binding(get: { model.selectedTag }, set: { model.select($0) })) {
            ForEach(model.versions) { version in
                Text(version.prerelease ? "\(version.tag)（预发布）" : version.tag)
                    .tag(Optional(version.tag))
            }
        }
        .pickerStyle(.menu)
    }

    private func openDownload(_ item: DownloadItem, at url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            model.report("本机文件已移动或移除。")
            return
        }
        if item.isIPA {
            install = IPAInstallRequest(file: url, source: item.url)
        } else {
            openFile(url)
        }
    }

    private func fileRow(_ item: DownloadItem, job: GitHubModel.Job?) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 0) {
                    fileDescription(item, job: job)
                    fileActions(item, job: job)
                }
            } else {
                HStack(alignment: .center, spacing: 12) {
                    fileDescription(item, job: job)
                    Spacer(minLength: 4)
                    fileActions(item, job: job)
                }
            }
        }
        .padding(.vertical, 3)
        .contextMenu {
            if let job, case .done(let url) = job.state {
                if item.isIPA {
                    Button("安装选项", systemImage: "square.and.arrow.down") { openDownload(item, at: url) }
                } else {
                    Button("分享文件", systemImage: "square.and.arrow.up") { openFile(url) }
                }
                Button("复制下载链接", systemImage: "link") { UIPasteboard.general.url = item.url }
            }
        }
    }

    private func fileDescription(_ item: DownloadItem, job: GitHubModel.Job?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Image(systemName: item.symbol)
                .foregroundStyle(appTint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.name).font(.subheadline.weight(.medium))
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    .truncationMode(.middle)
                if item.size > 0 || item.isSource {
                    Text(item.isSource ? "源码包" : item.sizeText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let job {
                    jobStatus(job)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func jobStatus(_ job: GitHubModel.Job) -> some View {
        switch job.state {
        case .waiting:
            statusProgress("正在检测下载节点")
        case .transferring(.downloading(let received, let expected, let speed, let source)):
            if expected > 0 {
                let percent = Int((Double(received) / Double(expected) * 100).rounded(.down))
                ProgressView(value: Double(received), total: Double(expected)) {
                    Text(source.isEmpty ? "正在下载" : source)
                } currentValueLabel: {
                    if speed > 0 {
                        Text("\(percent)% · \(rate(speed))")
                    } else {
                        Text("\(percent)%")
                    }
                }
                .accessibilityValue("\(percent)%")
            } else {
                statusProgress("已下载 \(ByteCountFormatter.string(fromByteCount: received, countStyle: .file))")
            }
        case .transferring(.waitingForData(let received, let expected)):
            if expected > 0 {
                ProgressView("等待节点响应", value: Double(received), total: Double(expected))
            } else {
                statusProgress("等待节点响应")
            }
        case .transferring(.retrying(let source)):
            statusProgress(source.isEmpty ? "正在切换节点" : "切换到 \(source)")
        case .transferring(.verifying):
            statusProgress("正在校验文件")
        case .cancelling:
            statusProgress("正在取消")
        case .cancelled:
            Text("已取消").font(.caption).foregroundStyle(.secondary)
        case .done:
            Label("已下载", systemImage: "checkmark")
                .foregroundStyle(.secondary)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.circle")
                .font(.caption)
                .foregroundStyle(.red)
        }
    }

    private func statusProgress(_ title: String) -> some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small).accessibilityHidden(true)
            Text(title)
        }
    }

    @ViewBuilder
    private func fileActions(_ item: DownloadItem, job: GitHubModel.Job?) -> some View {
        switch job?.state {
        case .none:
            Button {
                linkFocused = false
                model.download(item)
            } label: {
                Text("下载").frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("下载 \(item.name)")
        case .waiting, .transferring:
            if let job {
                Button {
                    model.cancel(job.id)
                } label: {
                    Text("取消").frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("取消下载 \(item.name)")
            }
        case .cancelling:
            EmptyView()

        case .done(let url):
            if item.isIPA {
                Button {
                    openDownload(item, at: url)
                } label: {
                    Text("安装选项").frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("\(item.name) 安装选项")
            } else {
                Button {
                    openFile(url)
                } label: {
                    Label("分享文件", systemImage: "square.and.arrow.up")
                        .labelStyle(.iconOnly)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("分享 \(item.name)")
            }
        case .cancelled, .failed:
            if let job {
                Button {
                    model.retry(job)
                } label: {
                    Text("重试").frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("重试下载 \(item.name)")
            }
        }
    }

    private func rate(_ speed: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: speed, countStyle: .file) + "/s"
    }

    private var downloadsView: some View {
        List {
            let active = model.jobs.filter(\.active)
            let finished = model.jobs.filter { !$0.active }
            if !active.isEmpty {
                Section("进行中") {
                    ForEach(active) { job in fileRow(job.item, job: job) }
                }
            }
            if !finished.isEmpty {
                Section("已结束") {
                    ForEach(finished.reversed()) { job in fileRow(job.item, job: job) }
                }
            }
        }
        .listStyle(.insetGrouped)
        .overlay {
            if model.jobs.isEmpty {
                ContentUnavailableView("暂无下载记录", systemImage: "arrow.down.circle")
            }
        }
        .navigationTitle("下载记录")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if model.jobs.contains(where: { !$0.active }) {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("清除已结束的记录", systemImage: "trash", role: .destructive) {
                        for job in model.jobs where !job.active { model.remove(job.id) }
                    }
                }
            }
        }
    }

}

// MARK: - 收藏

struct FavoritesSheet: View {
    let store: FavoritesStore
    let onOpen: (FavoriteRepo) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var renaming: FavoriteRepo?
    @State private var draftName = ""

    var body: some View {
        NavigationStack {
            List {
                if store.items.isEmpty {
                    ContentUnavailableView("还没有收藏",
                                           systemImage: "bookmark",
                                           description: Text("解析一个项目后，点「收藏」就能存到这里。"))
                        .listRowSeparator(.hidden)
                }
                ForEach(store.items) { item in
                    row(item)
                        .listRowBackground(Color.white)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                store.remove(item)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                        .contextMenu {
                            Button {
                                draftName = item.name
                                renaming = item
                            } label: {
                                Label("重命名", systemImage: "pencil")
                            }
                            Button(role: .destructive) {
                                store.remove(item)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(Color.white)
            .navigationTitle("收藏")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        Task { await store.refresh(force: true) }
                    } label: {
                        if store.checking { ProgressView() } else { Image(systemName: "arrow.clockwise") }
                    }
                    .accessibilityLabel("检查最新版本")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .task { await store.refresh() }
            .alert("重命名", isPresented: Binding(get: { renaming != nil },
                                                set: { if !$0 { renaming = nil } })) {
                TextField("名称", text: $draftName)
                Button("保存") {
                    if let item = renaming { store.rename(item, to: draftName) }
                    renaming = nil
                }
                Button("取消", role: .cancel) { renaming = nil }
            }
        }
    }

    private func row(_ item: FavoriteRepo) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Palette.ink)
                        .lineLimit(1)
                    if item.hasUpdate {
                        Text("新版本")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Palette.accent, in: Capsule())
                    }
                }
                Text(item.slug)
                    .font(.caption)
                    .foregroundStyle(Palette.muted)
                    .lineLimit(1)
                Text(item.latestTag.map { "最新 \($0)" } ?? "未检测")
                    .font(.caption2)
                    .foregroundStyle(Palette.muted)
            }
            Spacer(minLength: 6)
            Button {
                onOpen(item)
            } label: {
                Text("解析")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 32)
                    .background(Palette.accent, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - 简介

struct ReadmeSheet: View {
    let model: GitHubModel
    let title: String
    let summary: String?
    let baseURL: URL?

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if model.readmeLoading {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("正在读取简介…")
                            .font(.subheadline)
                            .foregroundStyle(Palette.muted)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let html = model.readmeHTML, !html.isEmpty {
                    ReadmeWebView(html: page(html), baseURL: baseURL)
                } else {
                    VStack(spacing: 12) {
                        if let summary, !summary.isEmpty {
                            Text(summary)
                                .font(.body)
                                .multilineTextAlignment(.center)
                        }
                        Text("这个项目没有简介，或者暂时读取不到。")
                            .font(.subheadline)
                            .foregroundStyle(Palette.muted)
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(Color.white)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .task { model.loadReadme() }
    }

    private func page(_ fragment: String) -> String {
        """
        <!doctype html><html><head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1">
        <style>
        body{font-family:-apple-system,"PingFang SC",sans-serif;font-size:15px;line-height:1.65;color:#1a1a26;margin:16px;}
        img{max-width:100%;height:auto;}
        pre,code{font-family:ui-monospace,Menlo,monospace;background:#f5f6f8;border-radius:6px;}
        code{padding:2px 4px;font-size:13px;}
        pre{padding:12px;overflow-x:auto;}
        pre code{background:transparent;padding:0;}
        h1,h2,h3{line-height:1.3;margin:22px 0 10px;}
        h1{font-size:22px;}h2{font-size:19px;}h3{font-size:17px;}
        a{color:#1c5ce0;text-decoration:none;}
        table{border-collapse:collapse;width:100%;}
        td,th{border:1px solid #e3e5ea;padding:6px 8px;text-align:left;}
        blockquote{margin:0;padding-left:12px;border-left:3px solid #e3e5ea;color:#5a5a68;}
        hr{border:none;border-top:1px solid #e3e5ea;margin:20px 0;}
        </style></head><body>\(fragment)</body></html>
        """
    }
}

struct ReadmeWebView: UIViewRepresentable {
    let html: String
    let baseURL: URL?

    func makeUIView(context: Context) -> WKWebView {
        let web = WKWebView()
        web.isOpaque = false
        web.backgroundColor = .white
        web.scrollView.backgroundColor = .white
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        web.loadHTMLString(html, baseURL: baseURL)
    }
}

// MARK: - 系统分享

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

private struct IPAInstallRequest: Identifiable {
    let id = UUID()
    let file: URL
    let source: URL
}

struct IPAApplicationMetadata: Sendable {
    let name: String?
    let version: String?
    let bundleID: String?

    static func read(from url: URL) -> Self? {
        let limit = 512 * 1024
        guard let archive = try? Archive(url: url, accessMode: .read, pathEncoding: nil),
              let entry = archive.first(where: { entry in
                  let parts = entry.path.split(separator: "/")
                  return parts.count == 3 && parts[0] == "Payload"
                      && parts[1].hasSuffix(".app") && parts[2] == "Info.plist" && entry.type == .file
              }),
              entry.uncompressedSize <= limit else { return nil }

        var plist = Data()
        let crc = try? archive.extract(entry) { part in
            guard part.count <= limit - plist.count else { throw CocoaError(.fileReadCorruptFile) }
            plist.append(part)
        }
        guard crc == entry.checksum,
              let info = (try? PropertyListSerialization.propertyList(from: plist, format: nil)) as? [String: Any] else {
            return nil
        }
        let display = (info["CFBundleDisplayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = (info["CFBundleName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return Self(name: display.flatMap { $0.isEmpty ? nil : $0 } ?? name.flatMap { $0.isEmpty ? nil : $0 },
                    version: info["CFBundleShortVersionString"] as? String,
                    bundleID: info["CFBundleIdentifier"] as? String)
    }
}

private struct IPAInstallSheet: View {
    let request: IPAInstallRequest
    @Environment(\.dismiss) private var dismiss
    @State private var metadata: IPAApplicationMetadata?
    @State private var handoff = DocumentHandoff()
    @State private var showShare = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(metadata?.name ?? request.file.deletingPathExtension().lastPathComponent)
                            .font(.headline)
                        Text(request.file.lastPathComponent)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 4)
                    if let version = metadata?.version { LabeledContent("版本", value: version) }
                    if let id = metadata?.bundleID { LabeledContent("App 标识", value: id) }
                }
                Section {
                    Button("用其他 App 打开", systemImage: "square.and.arrow.up") {
                        guard PackageImport.readable(request.file) else {
                            error = "文件已移动或无法读取，请重新下载。"
                            return
                        }
                        if !handoff.present(request.file) { showShare = true }
                    }
                    .background(DocumentAnchor(handoff: handoff))
                    .accessibilityIdentifier("ipa.shareLocalFile")
                    Button("系统分享或保存到文件", systemImage: "folder") {
                        if PackageImport.readable(request.file) { showShare = true }
                        else { error = "文件已移动或无法读取，请重新下载。" }
                    }
                } header: {
                    Text("本机文件")
                } footer: {
                    Text("选择全能签，直接传送已下载的安装包。")
                }
                Section {
                    Button("在全能签中选取本机文件", systemImage: "doc.badge.plus") {
                        openSigner(PackageImport.picker)
                    }
                    .accessibilityIdentifier("ipa.signerPicker")
                } footer: {
                    Text("如果列表里没有全能签，在选择器中前往「我的 \(UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone") → MediaKit → GitHub → \(request.file.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent) → \(request.file.deletingLastPathComponent().lastPathComponent)」。")
                }
                Section {
                    Button("让全能签重新下载并导入", systemImage: "arrow.down.circle") {
                        openSigner(PackageImport.remote(request.source))
                    }
                } footer: {
                    Text("仅在需要重新下载时使用。全能签会访问原始 GitHub 链接。")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("IPA 安装选项")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
            .sheet(isPresented: $showShare) { ShareSheet(url: request.file) }
            .alert("无法打开", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("好", role: .cancel) { error = nil }
            } message: { Text(error ?? "") }
            .task(id: request.file) {
                let file = request.file
                let info = await Task.detached(priority: .userInitiated) { IPAApplicationMetadata.read(from: file) }.value
                if !Task.isCancelled { metadata = info }
            }
        }
    }

    private func openSigner(_ link: URL?) {
        guard let link else { error = "下载链接无效。"; return }
        UIApplication.shared.open(link) { opened in
            DownloadLog.write("全能签导入入口" + (opened ? "已唤起" : "未响应"), issue: !opened)
            if !opened { error = "无法唤起全能签，请检查安装状态或使用「用其他 App 打开」。" }
        }
    }
}

// 全能签官方 API 仅接受 HTTP(S) 下载地址。本机文档交给 iOS 授予读取权限。
enum PackageImport {
    static let picker = URL(string: "nsk-sign://import")

    static func readable(_ file: URL) -> Bool {
        guard file.isFileURL, ["ipa", "tipa"].contains(file.pathExtension.lowercased()),
              let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, (values.fileSize ?? 0) > 0 else { return false }
        return FileManager.default.isReadableFile(atPath: file.path)
    }

    static func remote(_ source: URL) -> URL? {
        guard ["http", "https"].contains(source.scheme?.lowercased()),
              source.host?.isEmpty == false, source.user == nil, source.password == nil,
              let encoded = source.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) else { return nil }
        return URL(string: "nsk-sign://import?url=" + encoded)
    }
}

@MainActor
private final class DocumentHandoff: NSObject, UIDocumentInteractionControllerDelegate {
    weak var anchor: UIView?
    private var controller: UIDocumentInteractionController?

    func present(_ file: URL) -> Bool {
        guard let anchor, anchor.window != nil else {
            DownloadLog.write("IPA 打开方式无法显示，转系统分享", issue: true)
            return false
        }
        let document = UIDocumentInteractionController(url: file)
        document.delegate = self
        controller = document
        // 保留真实文件 URL，由系统推断文档类型，不添加签名工具的私有类型。
        let opened = document.presentOpenInMenu(from: anchor.bounds, in: anchor, animated: true)
        DownloadLog.write("IPA 打开方式 · 类型 \(document.uti ?? "未知") · " + (opened ? "已显示" : "转系统分享"), issue: !opened)
        if !opened { controller = nil }
        return opened
    }

    nonisolated func documentInteractionController(_ controller: UIDocumentInteractionController,
                                       willBeginSendingToApplication application: String?) {
        DownloadLog.write("IPA 开始交给 " + (application ?? "外部 App"))
    }

    nonisolated func documentInteractionController(_ controller: UIDocumentInteractionController,
                                       didEndSendingToApplication application: String?) {
        DownloadLog.write("IPA 系统交接结束 · " + (application ?? "外部 App"))
    }
}

private struct DocumentAnchor: UIViewRepresentable {
    let handoff: DocumentHandoff

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        handoff.anchor = view
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { handoff.anchor = view }
}
