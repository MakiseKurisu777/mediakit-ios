import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct AppSettingsButton: View {
    let action: () -> Void

    var body: some View {
        Button("设置", systemImage: "gearshape", action: action)
            .accessibilityIdentifier("app.settings")
    }
}

struct AppSettings: View {
    @ObservedObject var library: DownloadLibrary
    @Environment(\.dismiss) private var dismiss
    @AppStorage(ResolverConnection.preferenceKey) private var resolverAddress = ""
    @AppStorage(FrameInterpolationPreference.key) private var frameInterpolation = true
    @AppStorage(PlayerPreferenceKey.defaultEngine) private var defaultPlayerEngine = PlaybackEngineKind.automatic.rawValue
    @AppStorage(PlayerPreferenceKey.autoLoadExternalSubtitles) private var autoLoadExternalSubtitles = true
    @AppStorage(PlayerPreferenceKey.preferExternalSubtitles) private var preferExternalSubtitles = true
    @AppStorage(PlayerPreferenceKey.preferredSubtitleLanguage) private var preferredSubtitleLanguage = "zh"
    @AppStorage(PlayerPreferenceKey.resumePlayback) private var resumePlayback = true
    @AppStorage(PlayerPreferenceKey.backgroundPlayback) private var backgroundPlayback = true
    @AppStorage(PlayerPreferenceKey.autoPlayNextEpisode) private var autoPlayNextEpisode = true
    @AppStorage(PlayerPreferenceKey.doubleTapSeekSeconds) private var doubleTapSeekSeconds = 10.0
    @StateObject private var interpolationDiagnostics = FrameInterpolationDiagnostics.shared

    var body: some View {
        NavigationStack {
            Form {
                Section("数据") {
                    NavigationLink {
                        BackupSettings(library: library)
                    } label: {
                        Label("备份与恢复", systemImage: "externaldrive")
                    }
                    .accessibilityIdentifier("settings.backups")
                }
                Section {
                    Toggle("实时补帧", isOn: $frameInterpolation)
                        .accessibilityIdentifier("settings.frameInterpolation")
                    LabeledContent("设备支持", value: FrameInterpolationSupport.deviceSupportLabel)
                    NavigationLink {
                        FrameInterpolationDiagnosticView()
                    } label: {
                        LabeledContent("补帧诊断", value: interpolationDiagnostics.hasRecord ? "查看上次结果" : "暂无记录")
                    }
                    .accessibilityIdentifier("settings.frameInterpolationDiagnostics")
                } header: {
                    Text("播放")
                } footer: {
                    Text("播放时优先实时补帧（约 2 倍帧率），顶部状态胶囊会一直显示实际状态：补帧运行中、未补帧原因或补帧失败。需要 iOS 26 及以上和支持 VTLowLatencyFrameInterpolation 的设备；检测到 HDR 时使用原片播放。补帧播放器已内置外挂/内嵌字幕、双字幕、音轨切换、播放列表、比例缩放、书签、A-B 循环、定时关闭、截屏和续播；遇到无法补帧时会带着进度、字幕和倍速自动切到全能播放器继续播放。")
                }
                Section("提取") {
                    NavigationLink {
                        ConnectionView()
                    } label: {
                        LabeledContent {
                            Text(ResolverConnection.address(resolverAddress)?.host ?? "未设置")
                        } label: {
                            Label("备用解析服务", systemImage: "link")
                        }
                    }
                    .accessibilityIdentifier("settings.resolver")
                }

                Section("诊断") {
                    NavigationLink {
                        DiagnosticLogView()
                    } label: {
                        Label("运行日志", systemImage: "doc.text.magnifyingglass")
                    }
                    .accessibilityIdentifier("settings.logs")
                }

                Section("关于") {
                    LabeledContent("版本", value: versionLabel)
                }
                Section {
                    Picker("默认引擎", selection: $defaultPlayerEngine) {
                        Text("自动（MKV 走全能 / MP4 补帧）").tag(PlaybackEngineKind.automatic.rawValue)
                        Text("优先全能播放器").tag(PlaybackEngineKind.universal.rawValue)
                        Text("仅 MP4/MOV 补帧（其他全格式仍用全能）").tag(PlaybackEngineKind.interpolation.rawValue)
                    }
                    .accessibilityIdentifier("settings.defaultEngine")
                    Toggle("自动加载同目录外挂字幕", isOn: $autoLoadExternalSubtitles)
                        .accessibilityIdentifier("settings.autoLoadSubtitles")
                    Toggle("优先使用外挂字幕", isOn: $preferExternalSubtitles)
                    Picker("首选字幕语言", selection: $preferredSubtitleLanguage) {
                        Text("简体中文 / 中文").tag("zh")
                        Text("日语").tag("ja")
                        Text("英语").tag("en")
                        Text("不指定").tag("none")
                    }
                    Toggle("记住并续播上次进度", isOn: $resumePlayback)
                    Toggle("后台继续播放声音", isOn: $backgroundPlayback)
                    Toggle("自动连播下一集", isOn: $autoPlayNextEpisode)
                    Stepper("双击快进 / 快退 \(Int(doubleTapSeekSeconds)) 秒", value: $doubleTapSeekSeconds, in: 5...60, step: 5)
                } header: {
                    Text("本地播放器")
                } footer: {
                    Text("支持 MKV、WebM、AVI、TS、RMVB、FLV、WMV 等全格式与 SRT、ASS、SSA、VTT、PGS 字幕；支持内封与外挂双字幕、多音轨、章节、倍速、手势、画中画、定时关闭和进度记忆。把番剧放进「文件」App 的 MediaKit 文件夹（根目录或任意层级子目录）即可自动识别。")
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.accessibilityIdentifier("settings.done")
                }
            }
        }
        .interactiveDismissDisabled(library.backupInProgress)
    }
    private var versionLabel: String {
        let bundle = Bundle.main
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        return "\(version) (\(build))"
    }

}

private struct FrameInterpolationDiagnosticView: View {
    @StateObject private var diagnostics = FrameInterpolationDiagnostics.shared
    @AppStorage(FrameInterpolationPreference.key) private var frameInterpolation = true

    var body: some View {
        List {
            Section("本机支持") {
                LabeledContent("系统", value: FrameInterpolationSupport.systemLabel)
                LabeledContent("补帧能力", value: FrameInterpolationSupport.deviceSupportLabel)
                LabeledContent("补帧开关", value: frameInterpolation ? "已开启" : "已关闭")
            }
            Section("上次播放状态") {
                if diagnostics.lastSummary.isEmpty {
                    Text("还没有播放记录。播放一次视频后，这里会显示补帧引擎状态、源帧率、分辨率、插帧数和丢帧统计。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    Text(diagnostics.lastSummary)
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
            if !diagnostics.lastSummary.isEmpty {
                Section {
                    Button("清除记录", role: .destructive) {
                        diagnostics.clear()
                    }
                }
            }
        }
        .navigationTitle("补帧诊断")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct BackupSettings: View {
    @ObservedObject var library: DownloadLibrary
    @AppStorage("backupFolderBookmark") private var bookmark: Data?
    @AppStorage(ResolverConnection.preferenceKey) private var resolverAddress = ""
    @AppStorage(ResolverConnection.needsKeyConfirmation) private var requiresKey = false
    @State private var folder: URL?
    @State private var items: [BackupArchive.Item] = []
    @State private var picker: Picker = .folder
    @State private var showPicker = false
    @State private var activity: Activity?
    @State private var message: String?
    @State private var deleteTarget: BackupArchive.Item?

    private enum Picker {
        case folder, create, restore
        var types: [UTType] { self == .restore ? [.zip] : [.folder] }
    }

    private struct Activity {
        var title: String
        var progress = Progress(totalUnitCount: 0)
    }

    var body: some View {
        Form {
            Section {
                Button("创建 ZIP 备份", systemImage: "archivebox") {
                    if let folder { create(in: folder) } else { pick(.create) }
                }
                .accessibilityIdentifier("backup.create")
                Button("从 ZIP 恢复", systemImage: "arrow.clockwise") { pick(.restore) }
                    .accessibilityIdentifier("backup.restore")
            } footer: {
                Text("备份 MP4 目录内的视频、同名外挂字幕、文件夹、播放进度、收藏的链接、GitHub 收藏，以及备用解析服务地址。API Key保存在系统钥匙串中。")
            }
            .disabled(activity != nil)

            Section {
                Button {
                    pick(.folder)
                } label: {
                    LabeledContent("备份位置", value: folder?.lastPathComponent ?? "选择文件夹")
                }
                .accessibilityIdentifier("backup.location")
            } footer: {
                Text("可在「我的 iPhone」或「我的 iPad」下新建独立文件夹，也可选择 iCloud 云盘。重装后可从同一位置选取 ZIP 恢复。")
            }
            .disabled(activity != nil)

            if let activity {
                Section {
                    TimelineView(.periodic(from: .now, by: 0.3)) { _ in
                        if activity.progress.totalUnitCount > 0 {
                            ProgressView(activity.title, value: min(1, activity.progress.fractionCompleted))
                        } else {
                            ProgressView(activity.title)
                        }
                    }
                    .accessibilityIdentifier("backup.progress")
                }
            }

            if let folder {
                Section("此位置的备份") {
                    if items.isEmpty {
                        Text("暂无备份").foregroundStyle(.secondary)
                    }
                    ForEach(items) { item in
                        backupRow(item, in: folder)
                    }
                }
                .disabled(activity != nil)
            }
        }
        .navigationTitle("备份与恢复")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(activity != nil)
        .fileImporter(isPresented: $showPicker, allowedContentTypes: picker.types, allowsMultipleSelection: false) { result in
            do {
                guard let url = try result.get().first else { return }
                if picker == .restore {
                    restore(from: url)
                } else {
                    try choose(folder: url)
                    if picker == .create { create(in: url) }
                    else { loadBackups(in: url) }
                }
            } catch {
                message = error.localizedDescription
            }
        }
        .task {
            guard let bookmark, folder == nil else { return }
            var stale = false
            if let url = try? URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &stale),
               (try? choose(folder: url)) != nil {
                loadBackups(in: url)
            }
        }
        .alert("备份与恢复", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("好", role: .cancel) { message = nil }
        } message: {
            Text(message ?? "")
        }
        .confirmationDialog("删除此备份？", isPresented: Binding(get: { deleteTarget != nil }, set: {
            if !$0 { deleteTarget = nil }
        }), titleVisibility: .visible, presenting: deleteTarget) { item in
            if let folder {
                Button("删除 ZIP", role: .destructive) { delete(item, in: folder) }
            }
        } message: { item in
            Text(item.name)
        }
    }

    private func backupRow(_ item: BackupArchive.Item, in folder: URL) -> some View {
        HStack {
            Button {
                restore(from: folder.appendingPathComponent(item.name), in: folder)
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.date?.formatted(date: .abbreviated, time: .shortened) ?? item.name)
                        .foregroundStyle(.primary)
                    Text(item.bytes.formatted(.byteCount(style: .file)))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityHint("从此备份恢复")
            Menu("备份操作", systemImage: "ellipsis.circle") {
                Button("恢复此备份", systemImage: "arrow.clockwise") {
                    restore(from: folder.appendingPathComponent(item.name), in: folder)
                }
                Button("删除 ZIP", systemImage: "trash", role: .destructive) { deleteTarget = item }
            }
        }
        .swipeActions(allowsFullSwipe: false) {
            Button("删除", systemImage: "trash", role: .destructive) { deleteTarget = item }
        }
    }

    private func pick(_ mode: Picker) {
        picker = mode
        showPicker = true
    }

    private func choose(folder url: URL) throws {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        try BackupArchive.requireExternal(url)
        if folder != url { items = [] }
        folder = url
        bookmark = try? url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    private func loadBackups(in folder: URL) {
        Task {
            do {
                let list = try await Task.detached(priority: .utility) { try BackupArchive.list(in: folder) }.value
                if self.folder == folder { items = list }
            } catch {
                if self.folder == folder, activity == nil { message = error.localizedDescription }
            }
        }
    }

    private func create(in folder: URL) {
        let address = ResolverConnection.address(resolverAddress)?.absoluteString
        let preferences = UserDefaults.standard
        let links = preferences.data(forKey: LinkBookmarkStore.storageKey)
        let favorites = preferences.data(forKey: FavoritesStore.storageKey)
        withLibrary("正在创建备份…", operation: { library, progress in
            try BackupArchive.create(in: folder, library: library, resolverAddress: address,
                                    linkBookmarks: links, gitHubFavorites: favorites,
                                    playbackHistory: PlaybackHistoryStore.shared.exportData(),
                                    progress: progress)
        }) { item in
            items.insert(item, at: 0)
            message = "备份已保存到「\(folder.lastPathComponent)」。"
        }
    }

    private func restore(from file: URL, in folder: URL? = nil) {
        withLibrary("正在恢复备份…", operation: { library, progress in
            let accessed = folder?.startAccessingSecurityScopedResource() ?? false
            defer { if accessed { folder?.stopAccessingSecurityScopedResource() } }
            return try BackupArchive.restore(from: file, library: library, progress: progress)
        }) { result in
            var summary = "已恢复 \(result.copied) 个视频。"
            if result.alreadyPresent > 0 {
                summary = "已恢复 \(result.copied) 个视频，跳过 \(result.alreadyPresent) 个相同文件。"
            }
            if resolverAddress.isEmpty, let address = result.resolverAddress.flatMap(ResolverConnection.address) {
                // A previous installation's key can outlive its preference file.
                requiresKey = true
                resolverAddress = address.absoluteString
                summary += "如需使用备用解析服务，请重新填写 API Key。"
            }
            let text = summary
            let links = result.linkBookmarks
            let favorites = result.gitHubFavorites
            if let historyData = result.playbackHistory {
                Task.detached(priority: .utility) { _ = try? PlaybackHistoryStore.shared.importData(historyData) }
            }
            Task { @MainActor in
                let linkCount = Self.mergeLinks(links)
                let favoriteCount = Self.mergeFavorites(favorites)
                var detail = text
                if linkCount > 0 || favoriteCount > 0 {
                    detail += "导入 \(linkCount) 条链接收藏、\(favoriteCount) 个 GitHub 收藏。"
                }
                message = detail
            }
        }
    }

    @MainActor private static func mergeLinks(_ data: Data?) -> Int {
        guard let data, let items = try? JSONDecoder().decode([LinkBookmark].self, from: data) else { return 0 }
        return LinkBookmarkStore.shared.merge(imported: items)
    }

    @MainActor private static func mergeFavorites(_ data: Data?) -> Int {
        guard let data, let items = try? JSONDecoder().decode([FavoriteRepo].self, from: data) else { return 0 }
        return FavoritesStore.shared.merge(imported: items)
    }

    private func delete(_ item: BackupArchive.Item, in folder: URL) {
        process("正在删除备份…", operation: { _ in try BackupArchive.delete(item, in: folder) }) { _ in
            items.removeAll { $0.id == item.id }
        }
    }

    private func withLibrary<T: Sendable>(_ title: String, operation: @escaping @Sendable (URL, Progress) throws -> T,
                                         success: @escaping (T) -> Void) {
        do {
            let source = try library.beginBackup()
            process(title, operation: { try operation(source, $0) }, finish: library.endBackup, success: success)
        } catch {
            message = error.localizedDescription
        }
    }

    private func process<T: Sendable>(_ title: String, operation: @escaping @Sendable (Progress) throws -> T,
                                     finish: @escaping () -> Void = {}, success: @escaping (T) -> Void) {
        let task = Activity(title: title)
        activity = task
        Task {
            defer { finish(); activity = nil }
            do {
                let result = try await Task.detached(priority: .utility) { try operation(task.progress) }.value
                success(result)
            } catch {
                message = error.localizedDescription
            }
        }
    }
}

private struct DiagnosticLogView: View {
    @State private var snapshot = DownloadLog.Snapshot()
    @State private var limit = 128 * 1024
    @State private var rowLimit = 150
    @State private var onlyIssues = false
    @State private var source: DownloadLog.Source?
    @State private var confirmsClear = false
    @State private var reloadID = UUID()

    private var filtered: [DownloadLog.Entry] {
        snapshot.entries.filter { (!onlyIssues || $0.isIssue) && (source == nil || $0.source == source) }
    }

    private var visible: [DownloadLog.Entry] { Array(filtered.suffix(rowLimit).reversed()) }

    var body: some View {
        List {
            Section {
                Picker("来源", selection: $source) {
                    Text("全部模块").tag(nil as DownloadLog.Source?)
                    ForEach(DownloadLog.Source.allCases, id: \.self) { module in
                        Text(module.rawValue).tag(Optional(module))
                    }
                }
                Toggle("仅显示异常", isOn: $onlyIssues)
            } footer: {
                Text(verbatim: summary)
            }
            Section {
                if visible.isEmpty {
                    ContentUnavailableView(
                        onlyIssues ? "当前范围没有异常日志" : "暂无运行日志",
                        systemImage: "doc.text"
                    )
                }
                ForEach(visible) { entry in logRow(entry) }
                if snapshot.hasEarlierBytes || visible.count < filtered.count {
                    Button("加载更早的日志", systemImage: "clock.arrow.circlepath") {
                        rowLimit += 150
                        if snapshot.hasEarlierBytes { limit += 128 * 1024 }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("运行日志")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu("日志操作", systemImage: "ellipsis") {
                    ShareLink(item: DownloadLog.file) {
                        Label("分享日志文件", systemImage: "square.and.arrow.up")
                    }
                    .disabled(snapshot.fileSize == 0)
                    Button("复制当前列表", systemImage: "doc.on.doc") {
                        UIPasteboard.general.string = visible.reversed().map(\.original).joined(separator: "\n")
                    }
                    .disabled(visible.isEmpty)
                    Button("清空日志", systemImage: "trash", role: .destructive) { confirmsClear = true }
                        .disabled(snapshot.fileSize == 0)
                }
            }
        }
        .confirmationDialog("清空运行日志？", isPresented: $confirmsClear, titleVisibility: .visible) {
            Button("清空日志", role: .destructive) {
                DownloadLog.clear()
                reloadID = UUID()
                snapshot = DownloadLog.Snapshot()
            }
        }
        .task(id: limit) { await followLogs() }
    }

    private var summary: String {
        let size = ByteCountFormatter.string(fromByteCount: Int64(clamping: snapshot.fileSize), countStyle: .file)
        return "\(visible.count) 条 · \(size)"
    }

    private func logRow(_ entry: DownloadLog.Entry) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if let timestamp = entry.timestamp {
                (Text(entry.source.rawValue) + Text(" · ") + Text(timestamp, format: .dateTime.month().day().hour().minute().second()))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Label {
                Text(entry.message).font(.subheadline).lineLimit(5)
            } icon: {
                Image(systemName: entry.isIssue ? "exclamationmark.circle" : "info.circle")
                    .foregroundStyle(entry.isIssue ? Palette.failure : .secondary)
            }
            .accessibilityHint(entry.isIssue ? "异常" : "")
        }
        .padding(.vertical, 3)
        .contextMenu {
            Button("复制整条日志", systemImage: "doc.on.doc") { UIPasteboard.general.string = entry.original }
        }
    }

    private func followLogs() async {
        while !Task.isCancelled {
            await load()
            try? await Task.sleep(for: .seconds(3))
        }
    }

    private func load() async {
        let bytes = limit
        let token = reloadID
        let current = await Task.detached(priority: .utility) { DownloadLog.tail(bytes: bytes) }.value
        guard !Task.isCancelled, bytes == limit, token == reloadID else { return }
        if current != snapshot { snapshot = current }
    }
}
