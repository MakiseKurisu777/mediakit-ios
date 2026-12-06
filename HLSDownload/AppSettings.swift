import SwiftUI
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
                Text("备份已下载的视频、文件夹、收藏的链接、GitHub 收藏、Ferry 的设置、转存历史和自定义音源，以及备用解析服务地址。API Key 和网易云账号保存在系统钥匙串中。")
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
        let ferryDefaults = FerryData.defaults()
        let ferryHistory = FerryData.history()
        let ferrySources = FerryData.sources()
        withLibrary("正在创建备份…", operation: { library, progress in
            try BackupArchive.create(in: folder, library: library, resolverAddress: address,
                                    linkBookmarks: links, gitHubFavorites: favorites,
                                    ferryDefaults: ferryDefaults, ferryHistory: ferryHistory,
                                    ferrySources: ferrySources, progress: progress)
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
            let ferryDefaults = result.ferryDefaults
            let ferryHistory = result.ferryHistory
            let ferrySources = result.ferrySources
            Task { @MainActor in
                let linkCount = Self.mergeLinks(links)
                let favoriteCount = Self.mergeFavorites(favorites)
                let ferryCount = FerryData.apply(defaults: ferryDefaults, history: ferryHistory, sources: ferrySources)
                var detail = text
                if linkCount > 0 || favoriteCount > 0 {
                    detail += "导入 \(linkCount) 条链接收藏、\(favoriteCount) 个 GitHub 收藏。"
                }
                if ferryCount > 0 {
                    detail += "已恢复 Ferry 的设置、转存历史和自定义音源，重启 App 后生效。"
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

/// Ferry（CodaCore）的数据落点。备份不依赖 CodaCore 的类型，直接按路径和键前缀读写。
private enum FerryData {
    /// CodaCore 用发布版命名空间存放 Ferry 数据，与 App 的 bundle id 无关。
    static let namespace = "wow.caicai.coda"
    /// Ferry 自己的偏好与 Coda 的播放设置。
    static let keyPrefixes = ["ferry.", "settings."]

    private static var support: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(namespace, isDirectory: true)
    }

    static func defaults() -> Data? {
        var payload: [String: Any] = [:]
        for (key, value) in UserDefaults.standard.dictionaryRepresentation()
        where keyPrefixes.contains(where: key.hasPrefix) {
            payload[key] = value
        }
        guard !payload.isEmpty else { return nil }
        return try? PropertyListSerialization.data(fromPropertyList: payload, format: .xml, options: 0)
    }

    static func history() -> Data? {
        try? Data(contentsOf: support.appendingPathComponent("ferry-history.json"))
    }

    static func sources() -> Data? {
        try? Data(contentsOf: support.appendingPathComponent("CustomSources/sources.json"))
    }

    @discardableResult
    static func apply(defaults: Data?, history: Data?, sources: Data?) -> Int {
        var restored = 0
        if let defaults,
           let object = try? PropertyListSerialization.propertyList(from: defaults, options: [], format: nil),
           let payload = object as? [String: Any] {
            for (key, value) in payload where keyPrefixes.contains(where: key.hasPrefix) {
                UserDefaults.standard.set(value, forKey: key)
                restored += 1
            }
        }
        if let history { restored += write(history, to: support.appendingPathComponent("ferry-history.json")) }
        if let sources { restored += write(sources, to: support.appendingPathComponent("CustomSources/sources.json")) }
        return restored
    }

    private static func write(_ data: Data, to url: URL) -> Int {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return 1
        } catch {
            return 0
        }
    }
}
