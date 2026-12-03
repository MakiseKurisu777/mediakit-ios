import SwiftUI
import UIKit
import WebKit

struct GitHubHome: View {
    let openSettings: (() -> Void)?
    @State private var model = GitHubModel()
    @State private var favorites = FavoritesStore.shared
    @State private var install: GitHubModel.Job?
    @State private var share: ShareItem?
    @State private var showFavorites = false
    @State private var showReadme = false
    @State private var naming = false
    @State private var newName = ""
    @State private var showLog = false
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
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showFavorites = true
                } label: {
                    Label("收藏", systemImage: favorites.items.isEmpty ? "bookmark" : "bookmark.fill")
                }
                .accessibilityLabel("收藏的项目")
            }
        }
        .sheet(item: $share) { item in
            ShareSheet(url: item.url)
        }
        .sheet(isPresented: $showFavorites) {
            FavoritesSheet(store: favorites) { item in
                showFavorites = false
                open(item)
            }
        }
        .sheet(isPresented: $showLog) {
            LogSheet()
        }
        .sheet(isPresented: $showReadme) {
            ReadmeSheet(model: model,
                        title: model.link?.title ?? "",
                        summary: model.repo?.description,
                        baseURL: model.link.flatMap {
                            URL(string: "https://github.com/\($0.owner)/\($0.repo)/raw/HEAD/")
                        })
        }
        .alert("收藏项目", isPresented: $naming) {
            TextField("名称", text: $newName)
            Button("收藏") { commitFavorite() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("默认用项目名，可以改成你熟悉的名字。")
        }
        .confirmationDialog("安装 \(install?.item.name ?? "")", isPresented: installBinding, titleVisibility: .visible) {
            if let job = install {
                Button("用全能签打开") { openSigner(job.item.url) }
                Button("用其它 App 打开") {
                    if let local = localURL(job) {
                        if !OpenInPresenter.shared.present(local) {
                            share = ShareItem(url: local)
                        }
                    }
                }
                Button("复制下载链接") { UIPasteboard.general.url = job.item.url }
            }
            Button("取消", role: .cancel) { install = nil }
        } message: {
            Text("全能签会重新接一次下载。用其它 App 打开走系统的「用其他应用打开」列表，直接使用已下载的文件。")
        }
        .task { await favorites.refresh() }
    }

    // MARK: 动作

    private func open(_ item: FavoriteRepo) {
        favorites.markSeen(item)
        model.input = "https://github.com/\(item.owner)/\(item.repo)"
        linkFocused = false
        model.resolve()
    }

    private func commitFavorite() {
        guard let link = model.link else { return }
        favorites.add(owner: link.owner, repo: link.repo, name: newName, tag: model.selectedTag)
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
        guard let probe = URL(string: "nsk-sign://"), UIApplication.shared.canOpenURL(probe) else {
            model.report("没有检测到全能签（nsk-sign:// 打不开），可以先用「用其它 App 打开」把文件交给签名工具。")
            return
        }
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "?&=#")
        let query = url.absoluteString.addingPercentEncoding(withAllowedCharacters: allowed) ?? url.absoluteString
        guard let scheme = URL(string: "nsk-sign://web?url=\(query)") else { return }
        DownloadLog.write("唤起全能签：\(scheme.absoluteString)")
        UIApplication.shared.open(scheme, options: [:]) { opened in
            if !opened {
                Task { @MainActor in
                    model.report("全能签没有响应，可以先用「用其它 App 打开」。")
                }
            }
        }
    }

    private func paste(from text: String?) {
        guard let text, !text.isEmpty else {
            model.report("剪贴板里没有文字。")
            return
        }
        model.paste([text])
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

            if model.resolving {
                HStack(spacing: 9) {
                    ProgressView()
                    Text("正在解析…").font(.subheadline.weight(.medium))
                    Spacer()
                    Button("取消") { model.cancelResolve() }
                        .buttonStyle(QuietButton())
                        .frame(width: 96)
                }
            } else {
                HStack(spacing: 10) {
                    Button {
                        linkFocused = false
                        paste(from: UIPasteboard.general.string)
                    } label: {
                        Label("粘贴", systemImage: "doc.on.clipboard")
                            .labelStyle(.titleAndIcon)
                    }
                    .buttonStyle(SecondaryButton())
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
        let saved = favorites.contains(owner: link.owner, repo: link.repo)
        return VStack(alignment: .leading, spacing: 12) {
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
            }

            HStack(spacing: 8) {
                pill(model.copied ? "已复制" : "复制简介",
                     symbol: model.copied ? "checkmark" : "doc.on.doc") {
                    model.copySummary()
                }
                pill("打开简介", symbol: "text.alignleft") {
                    model.loadReadme()
                    showReadme = true
                }
                pill(saved ? "已收藏" : "收藏",
                     symbol: saved ? "star.fill" : "star") {
                    if saved, let item = favorites.items.first(where: {
                        $0.owner == link.owner && $0.repo == link.repo
                    }) {
                        favorites.remove(item)
                    } else {
                        newName = repo.fullName
                        naming = true
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .modifier(Card())
    }

    private func pill(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.caption.weight(.semibold))
                .foregroundStyle(Palette.accent)
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(Palette.soft, in: Capsule())
        }
        .buttonStyle(.plain)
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
            Button("重试") { model.download(item, force: true) }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Palette.accent)
                .padding(.horizontal, 14)
                .frame(minHeight: 36)
                .background(Palette.soft, in: Capsule())
        }
    }

    private func subtitle(_ item: DownloadItem, job: GitHubModel.Job?) -> String {
        if case .waiting = job?.state { return "正在测速全部节点…" }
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
                Button("日志") { showLog = true }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Palette.muted)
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

struct LogSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(text)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            }
            .background(Color.white)
            .navigationTitle("下载日志")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("清空") {
                        DownloadLog.clear()
                        text = DownloadLog.read()
                    }
                    .foregroundStyle(Palette.failure)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .task { text = DownloadLog.read() }
        }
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

/// 和「文件」App 的「用其他应用打开」同一套 UTI 匹配规则。
final class OpenInPresenter: NSObject, UIDocumentInteractionControllerDelegate {
    static let shared = OpenInPresenter()
    private var controller: UIDocumentInteractionController?

    @discardableResult
    func present(_ url: URL) -> Bool {
        if show(url, uti: "com.apple.itunes.ipa") { return true }
        if show(url, uti: "public.data") { return true }
        return false
    }

    private func show(_ url: URL, uti: String) -> Bool {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let window = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first,
              let root = window.rootViewController else { return false }
        let controller = UIDocumentInteractionController(url: url)
        controller.uti = uti
        controller.name = url.lastPathComponent
        controller.delegate = self
        self.controller = controller
        return controller.presentOpenInMenu(from: root.view.bounds, in: root.view, animated: true)
    }

    func documentInteractionControllerDidDismissOpenInMenu(_ controller: UIDocumentInteractionController) {
        self.controller = nil
    }
}
