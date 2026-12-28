import LocalPlayerEngine
import SwiftUI

struct DownloadHome: View {
    @ObservedObject var library: DownloadLibrary
    let openSettings: (() -> Void)?
    @StateObject private var tabs = BrowserTabs()
    @Environment(\.scenePhase) private var scenePhase
    @State private var path: [DownloadLibrary.Folder] = []
    @State private var browser: BrowserPresentation?

    var body: some View {
        NavigationStack(path: $path) {
            page(in: nil)
                .navigationDestination(for: DownloadLibrary.Folder.self) { folder in
                    page(in: folder)
                }
        }
        .sheet(item: $browser) { presentation in
            BrowserScreen(tabs: tabs, library: library, folder: presentation.folder)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
                .presentationContentInteraction(.scrolls)
                .presentationSizing(.page)
        }
        .alert("下载", isPresented: Binding(get: { library.error != nil }, set: { if !$0 { library.error = nil } })) {
            Button("好", role: .cancel) { library.error = nil }
        } message: { Text(library.error ?? "") }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { library.refresh() }
        }
        .onChange(of: library.folders) { _, _ in
            let kept = path.filter { library.containsFolder($0) }
            if kept.count != path.count { path = kept }
        }
    }

    private func page(in folder: DownloadLibrary.Folder?) -> some View {
        DownloadList(library: library, folder: folder, openSettings: openSettings,
                     openBrowser: { browser = BrowserPresentation(folder: folder) },
                     openLink: { address in openInBrowser(address, in: folder) })
    }

    private func openInBrowser(_ address: String, in folder: DownloadLibrary.Folder?) {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        tabs.open()
        tabs.active?.open(text)
        browser = BrowserPresentation(folder: folder)
    }

    private struct BrowserPresentation: Identifiable {
        let id = UUID()
        let folder: DownloadLibrary.Folder?
    }
}

private struct DownloadList: View {
    @ObservedObject var library: DownloadLibrary
    let folder: DownloadLibrary.Folder?
    let openSettings: (() -> Void)?
    let openBrowser: () -> Void
    let openLink: (String) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var editingLink: Bool
    @FocusState private var searching: Bool
    @State private var filter = ""
    @State private var isEditing = false
    @State private var selection: Set<URL> = []
    @State private var showBookmarks = false
    @State private var bookmarkAction: BookmarkAction?
    @State private var pasteText = ""
    @State private var showCreateFolder = false
    @State private var folderName = ""
    @State private var request: StreamRequest?
    @State private var preview: MoviePlaybackRequest?
    @State private var details: DownloadLibrary.Movie?
    @State private var deleteTarget: DownloadLibrary.Movie?
    @State private var moveRequest: MoveRequest?
    @State private var subtitleTarget: DownloadLibrary.Movie?

    private var query: String { filter.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var downloads: [DownloadLibrary.Entry] {
        library.entries.filter { (folder == nil || $0.folder == folder) && matches($0.title) }
    }

    private var completed: [DownloadLibrary.Movie] {
        library.movies.filter { movie in
            guard matches(movie.title) else { return false }
            if !query.isEmpty {
                guard let f = folder else { return true }
                if let mp = movie.folder?.path { return mp == f.path || mp.hasPrefix(f.path + "/") }
                return false
            }
            return movie.folder == folder
        }
    }

    private var folders: [DownloadLibrary.Folder] {
        (folder == nil ? library.folders : library.childFolders(of: folder)).filter { matches($0.name) }
    }

    private var empty: Bool { downloads.isEmpty && completed.isEmpty && folders.isEmpty }

    var body: some View {
        List {
            if query.isEmpty && !isEditing { downloadActions }
            if empty {
                Section {
                    emptyState
                }
                .listRowBackground(Color.clear)
            }
            if !downloads.isEmpty {
                Section("下载任务") {
                    ForEach(downloads) { entry in
                        taskRow(entry)
                    }
                }
            }
            if !folders.isEmpty {
                Section("文件夹") {
                    ForEach(folders) { destination in
                        NavigationLink(value: destination) { folderRow(destination) }
                            .disabled(isEditing)
                            .accessibilityIdentifier("folder.\(destination.name)")
                    }
                }
            }
            if !completed.isEmpty {
                Section(folder == nil ? "已完成" : "视频") {
                    ForEach(completed) { movie in
                        movieRow(movie)
                            .listRowBackground(selection.contains(movie.id) ? appTint.opacity(0.09) : Palette.surface)
                            .accessibilityIdentifier("movie.\(movie.title)")
                            .task(id: movie) { await library.loadMetadata(for: movie) }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollDismissesKeyboard(.interactively)
        .listSectionSpacing(18)
        .contentMargins(.top, 6, for: .scrollContent)
        .safeAreaInset(edge: .top, spacing: 0) {
            searchBar
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
        }
        .navigationTitle(folder?.name ?? "下载")
        .navigationBarTitleDisplayMode(folder == nil ? .large : .inline)
        .toolbar { toolbar }
        .sheet(isPresented: $showBookmarks, onDismiss: openBookmark) {
            BookmarkSheet(store: LinkBookmarkStore.shared,
                          onPick: { bookmarkAction = .browse($0) },
                          onParse: { bookmarkAction = .parse($0) })
        }
        .sheet(item: $request) { StreamPicker(request: $0, library: library, queued: {}) }
        .sheet(item: $moveRequest) { request in
            MoveMoviesSheet(library: library, movies: request.movies) { moved in
                selection.subtract(moved)
                if selection.isEmpty, isEditing { setEditing(false) }
            }
        }
        .modifier(MoviePlayerPresenter(request: $preview))
        .sheet(item: $details) { MovieDetails(movie: $0, library: library) }
        .sheet(item: $subtitleTarget) { target in
            LocalFilePicker(contentTypes: [.data], allowsMultipleSelection: false) { urls in
                subtitleTarget = nil
                if let url = urls.first { importSidecar(url, for: target) }
            }
        }
        .alert("新建文件夹", isPresented: $showCreateFolder) {
            TextField("文件夹名称", text: $folderName).accessibilityIdentifier("folder.name")
            Button("新建") {
                do { _ = try library.createFolder(named: folderName, in: folder) }
                catch { library.error = error.localizedDescription }
            }
            .disabled(folderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("删除视频？", isPresented: Binding(get: { deleteTarget != nil },
                                                               set: { if !$0 { deleteTarget = nil } })) {
            if let movie = deleteTarget {
                Button("删除视频", role: .destructive) { library.delete(movie); deleteTarget = nil }
            }
        }
        .onChange(of: completed.map(\.id)) { _, visible in
            selection.formIntersection(visible)
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if isEditing {
            ToolbarItem(placement: .topBarTrailing) {
                Button(selection.isEmpty ? "移动" : "移动 \(selection.count) 项") {
                    moveRequest = MoveRequest(movies: completed.filter { selection.contains($0.id) })
                }
                .disabled(selection.isEmpty)
                .accessibilityIdentifier("downloads.move")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("完成") { setEditing(false) }
                    .accessibilityIdentifier("downloads.done")
            }
        } else {
            if folder == nil, let openSettings {
                ToolbarItem(placement: .topBarLeading) { AppSettingsButton(action: openSettings) }
            }
            if !completed.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("选择") { setEditing(true) }
                        .accessibilityIdentifier("downloads.select")
                }
            }
            if folder == nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("新建文件夹", systemImage: "folder.badge.plus") {
                        folderName = ""
                        showCreateFolder = true
                    }
                    .accessibilityIdentifier("downloads.add")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("收藏的链接", systemImage: "bookmark") { showBookmarks = true }
                    .accessibilityIdentifier("downloads.bookmarks")
            }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if !query.isEmpty {
            ContentUnavailableView.search(text: query)
        } else {
            ContentUnavailableView(folder == nil ? "还没有下载" : "文件夹是空的",
                                   systemImage: folder == nil ? "arrow.down.to.line" : "folder")
        }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            if #available(iOS 26.0, *) {
                searchField.glassEffect(.regular, in: .capsule)
            } else {
                searchField.background(.regularMaterial, in: Capsule())
            }
            if searching {
                Button("取消") {
                    filter = ""
                    searching = false
                }
                .frame(minHeight: 44)
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(folder == nil ? "搜索下载" : "搜索文件夹", text: $filter)
                .textFieldStyle(.plain)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($searching)
                .submitLabel(.search)
                .onSubmit { searching = false }
                .accessibilityIdentifier("downloads.search")
            if !filter.isEmpty {
                Button("清除搜索", systemImage: "xmark.circle.fill") { filter = "" }
                    .labelStyle(.iconOnly)
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, filter.isEmpty ? 16 : 2)
        .frame(minHeight: 46)
        .contentShape(Capsule())
        .onTapGesture { searching = true }
    }

    private var downloadActions: some View {
        Section {
            VStack(spacing: 12) {
                Button(action: openBrowser) {
                    HStack(spacing: 12) {
                        Image(systemName: "safari")
                            .font(.title3.weight(.semibold))
                            .frame(width: 42, height: 42)
                            .background(Palette.soft, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                        Text("打开浏览器").font(.headline)
                        Spacer()
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                    }
                    .foregroundStyle(Palette.accent)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("downloads.browser")
                HStack(spacing: 10) {
                    Image(systemName: "link").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField("输入 M3U8 链接", text: $pasteText)
                        .textFieldStyle(.plain)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($editingLink)
                        .submitLabel(.go)
                        .onSubmit(openPastedURL)
                    Button("解析链接", systemImage: "arrow.right.circle.fill") {
                        if pasteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            editingLink = true
                        } else { openPastedURL() }
                    }
                    .labelStyle(.iconOnly)
                    .font(.title2)
                    .frame(minWidth: 44, minHeight: 44)
                    .buttonStyle(.borderless)
                }
                .padding(.leading, 14)
                .padding(.trailing, 4)
                .frame(minHeight: 50)
                .background(Palette.field, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                Divider().padding(.vertical, 2)
                Button(action: openUniversalLibrary) {
                    HStack(spacing: 12) {
                        Image(systemName: "play.tv.fill")
                            .font(.title3.weight(.semibold))
                            .frame(width: 42, height: 42)
                            .background(Palette.soft, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("本地播放器").font(.headline)
                            Text("MKV 等全格式 · 外挂字幕 · 倍速 · 续播").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                    }
                    .foregroundStyle(Palette.accent)
                    .frame(minHeight: 50)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("library.openPlayer")
            }
            .padding(16)
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
        }
    }

    private enum BookmarkAction {
        case browse(String)
        case parse(String)
    }

    private func openBookmark() {
        guard let action = bookmarkAction else { return }
        bookmarkAction = nil
        switch action {
        case .browse(let address):
            openLink(address)
        case .parse(let address):
            pasteText = address
            openPastedURL()
        }
    }

    private func folderRow(_ destination: DownloadLibrary.Folder) -> some View {
        let count = library.movies.count { movie in
            if let mp = movie.folder?.path { return mp == destination.path || mp.hasPrefix(destination.path + "/") }
            return false
        }
        return HStack(spacing: 12) {
            rowIcon("folder.fill", isFolder: true)
            VStack(alignment: .leading, spacing: 3) {
                Text(destination.name).font(.body.weight(.medium)).foregroundStyle(Color.primary).lineLimit(1)
                Text("\(count) 个视频").font(.footnote).foregroundStyle(Color.secondary)
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 3)
        .frame(minHeight: 48)
    }

    private func movieRow(_ movie: DownloadLibrary.Movie) -> some View {
        HStack(spacing: 4) {
            if isEditing {
                let selected = selection.contains(movie.id)
                Button {
                    if selected { selection.remove(movie.id) }
                    else { selection.insert(movie.id) }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .font(.body.weight(.medium))
                            .foregroundStyle(selected ? appTint : Color.secondary)
                            .frame(width: 30)
                            .accessibilityHidden(true)
                        movieLabel(movie)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            } else {
                Button { preview = MoviePlaybackRequest(url: movie.url, playlist: siblingPlaylist(for: movie)) } label: { movieLabel(movie) }
                    .buttonStyle(.plain)
                    .contextMenu { movieActions(movie) }
                Menu {
                    movieActions(movie)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Color.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("视频选项")
            }
        }
        .padding(.vertical, 3)
        .frame(minHeight: 48)
        .contentShape(Rectangle())
    }

    private func movieLabel(_ movie: DownloadLibrary.Movie) -> some View {
        let size = ByteCountFormatter.string(fromByteCount: Int64(movie.size), countStyle: .file)
        let duration = library.metadata[movie]?.duration.map(mediaTime)
        let ext = movie.url.pathExtension.uppercased()
        let sidecarCount = MediaFileSupport.externalSubtitles(for: movie.url).count
        let detail = [ext, size, duration, folder == nil ? movie.folder?.name : nil, sidecarCount > 0 ? "\(sidecarCount) 个字幕" : nil]
            .compactMap { $0 }.joined(separator: " · ")
        return HStack(spacing: 12) {
            MovieThumbnailView(url: movie.url)
            VStack(alignment: .leading, spacing: 3) {
                Text(movie.title).font(.body.weight(.medium)).foregroundStyle(Color.primary).lineLimit(2)
                Text(detail).font(.footnote).foregroundStyle(Color.secondary).lineLimit(1)
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
    }

    private func rowIcon(_ symbol: String, isFolder: Bool = false) -> some View {
        Image(systemName: symbol)
            .font(.system(size: isFolder ? 18 : 13, weight: .semibold))
            .foregroundStyle(isFolder ? appTint : Color.secondary)
            .frame(width: 36, height: 36)
            .background(isFolder ? appTint.opacity(0.08) : fieldFill, in: RoundedRectangle(cornerRadius: 9))
            .accessibilityHidden(true)
    }

    private func taskRow(_ entry: DownloadLibrary.Entry) -> some View {
        HStack(alignment: .top, spacing: 12) {
            rowIcon("arrow.down")
            VStack(alignment: .leading, spacing: 5) {
                Text(entry.title).font(.body.weight(.medium)).lineLimit(2)
                if folder == nil, let destination = entry.folder {
                    Label(destination.name, systemImage: "folder")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                }
                VideoDownloadStatus(entry: entry)
                if entry.canRetry {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) { endedTaskActions(entry) }
                        VStack(alignment: .leading, spacing: 0) { endedTaskActions(entry) }
                    }
                    .buttonStyle(.borderless)
                    .font(.subheadline)
                }
            }
            Spacer(minLength: 0)
            if case .cancelling = entry.state {
                ProgressView()
            } else if !entry.canRetry {
                Button { library.cancel(entry.id) } label: {
                    Image(systemName: "xmark.circle")
                        .foregroundStyle(Color.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("取消下载")
            }
        }
        .padding(.vertical, 4)
        .disabled(isEditing)
    }

    @ViewBuilder
    private func endedTaskActions(_ entry: DownloadLibrary.Entry) -> some View {
        Button {
            library.retry(entry.id)
        } label: {
            Text("重试").frame(minWidth: 44, minHeight: 44)
        }
        Button {
            library.dismiss(entry.id)
        } label: {
            Text("移除").foregroundStyle(.secondary).frame(minWidth: 44, minHeight: 44)
        }
    }

    @ViewBuilder
    private func movieActions(_ movie: DownloadLibrary.Movie) -> some View {
        Button { details = movie } label: { Label("视频详情", systemImage: "info.circle") }
        if UIDevice.current.userInterfaceIdiom == .phone {
            Button { preview = MoviePlaybackRequest(url: movie.url, landscape: true) } label: {
                Label("横屏播放", systemImage: "iphone.landscape")
            }
        }
        Button { preview = MoviePlaybackRequest(url: movie.url, forceUniversal: true, playlist: siblingPlaylist(for: movie)) } label: {
            Label("全能播放器打开", systemImage: "play.rectangle.on.rectangle")
        }
        .accessibilityIdentifier("movie.openUniversal")
        Button { subtitleTarget = movie } label: { Label("加载外挂字幕", systemImage: "captions.bubble") }
            .accessibilityIdentifier("movie.importSubtitle")
        Button { moveRequest = MoveRequest(movies: [movie]) } label: { Label("移到文件夹", systemImage: "folder") }
        ShareLink(item: movie.url) { Label("分享或存到文件", systemImage: "square.and.arrow.up") }
        Button(role: .destructive) { deleteTarget = movie } label: { Label("删除", systemImage: "trash") }
    }

    private func siblingPlaylist(for movie: DownloadLibrary.Movie) -> [URL] {
        library.movies
            .filter { $0.directoryPath == movie.directoryPath }
            .map(\.url)
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    private func importSidecar(_ url: URL, for movie: DownloadLibrary.Movie) {
        guard let saved = LocalMediaImporter.attachSidecarNextToVideo(url, for: movie.url) else {
            library.error = "无法复制该字幕文件到视频目录。"
            return
        }
        library.refresh()
        UserDefaults.standard.set(saved.path, forKey: "player.pendingOpenedSubtitlePath")
        preview = MoviePlaybackRequest(url: movie.url, forceUniversal: true, playlist: siblingPlaylist(for: movie))
    }

    private func openUniversalLibrary() {
        let all = library.movies
        let playlist = all.map(\.url).sorted {
            let a = (MediaFileSupport.relativePath(of: $0, under: PlaybackHistoryStore.defaultDocumentsURL) ?? $0.lastPathComponent) as NSString
            let b = (MediaFileSupport.relativePath(of: $1, under: PlaybackHistoryStore.defaultDocumentsURL) ?? $1.lastPathComponent) as NSString
            return a.localizedStandardCompare(b as String) == .orderedAscending
        }
        let recent = PlaybackHistoryStore.shared.recent(limit: 20)
        var start = all.first?.url
        for rec in recent {
            if let match = all.first(where: { rec.relativePath == $0.directoryPath + "/" + $0.url.lastPathComponent || $0.url.lastPathComponent == rec.relativePath }) {
                start = match.url
                break
            }
        }
        guard let startURL = start else {
            library.error = "还没有可播放的视频。可在「文件」App 中把视频或番剧文件夹拷入 MediaKit 文件夹（支持 MKV 等全格式）。"
            return
        }
        preview = MoviePlaybackRequest(url: startURL, forceUniversal: true, playlist: playlist)
    }

    private func matches(_ value: String) -> Bool {
        query.isEmpty || value.localizedStandardContains(query)
    }

    private func setEditing(_ enabled: Bool) {
        editingLink = false
        withAnimation(reduceMotion ? nil : .default) {
            isEditing = enabled
            if !enabled { selection.removeAll() }
        }
    }

    private func openPastedURL() {
        guard let url = webURL(pasteText.trimmingCharacters(in: .whitespacesAndNewlines)) else { library.error = HLSError.address.localizedDescription; return }
        let filename = url.deletingPathExtension().lastPathComponent
        let title = filename.isEmpty ? (url.host ?? "HLS 视频") : filename
        editingLink = false
        request = StreamRequest(url: url, title: title, context: RequestContext(), folder: folder)
        pasteText = ""
    }

    private struct MoveRequest: Identifiable {
        let id = UUID()
        let movies: [DownloadLibrary.Movie]
    }

}

struct VideoDownloadStatus: View {
    let entry: DownloadLibrary.Entry

    var body: some View {
        Group {
            switch entry.state {
            case .queued: Text("等待下载")
            case .preparing: Text("正在读取播放列表…")
            case .downloading(let complete, let total):
                ProgressView(value: Double(complete), total: Double(max(total, 1))) {
                    Text("正在下载")
                } currentValueLabel: {
                    if entry.bytesPerSecond > 0 {
                        Text(ByteCountFormatter.string(fromByteCount: entry.bytesPerSecond, countStyle: .decimal) + "/s")
                    } else {
                        Text("\(complete) / \(total) 个分片")
                    }
                }
                .accessibilityValue("\(complete) / \(total) 个分片")
            case .reconnecting(let complete, let total):
                ProgressView(value: Double(complete), total: Double(max(total, 1))) {
                    Text("正在重新连接")
                } currentValueLabel: {
                    Text("已保留 \(complete) / \(total) 个分片")
                }
            case .merging: Text("正在合并 MP4…")
            case .cancelling: Text("正在取消…")
            case .cancelled: Text("已取消")
            case .failed(let message): Label(message, systemImage: "exclamationmark.circle").foregroundStyle(.red)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}

private struct MoveMoviesSheet: View {
    @ObservedObject var library: DownloadLibrary
    let onMove: (Set<URL>) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var pending: [DownloadLibrary.Movie]
    @State private var showCreate = false
    @State private var folderName = ""
    @State private var error: String?

    init(library: DownloadLibrary, movies: [DownloadLibrary.Movie], onMove: @escaping (Set<URL>) -> Void) {
        self.library = library
        self.onMove = onMove
        _pending = State(initialValue: movies)
    }

    var body: some View {
        NavigationStack {
            List {
                Section("选择位置") {
                    if pending.contains(where: { $0.folder != nil }) {
                        Button { move(to: nil) } label: { Label("下载", systemImage: "tray") }
                            .accessibilityIdentifier("move.root")
                    }
                    ForEach(library.allFolders.filter { folder in pending.contains { $0.folder != folder } }) { destination in
                        Button { move(to: destination) } label: { Label(destination.name, systemImage: "folder") }
                            .accessibilityIdentifier("move.folder.\(destination.name)")
                    }
                    Button("新建文件夹", systemImage: "folder.badge.plus") {
                        folderName = ""
                        showCreate = true
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("移动 \(pending.count) 项")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            }
            .alert("新建文件夹", isPresented: $showCreate) {
                TextField("文件夹名称", text: $folderName)
                Button("新建并移动") {
                    do { move(to: try library.createFolder(named: folderName)) }
                    catch { self.error = error.localizedDescription }
                }
                .disabled(folderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("取消", role: .cancel) {}
            }
            .alert("移动视频", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("好", role: .cancel) { error = nil }
            } message: { Text(error ?? "") }
        }
        .presentationDetents([.medium, .large])
    }

    private func move(to folder: DownloadLibrary.Folder?) {
        let result = library.move(pending, to: folder)
        onMove(result.completed)
        pending.removeAll { result.completed.contains($0.id) }
        if let failure = result.error { error = failure }
        else { dismiss() }
    }
}


struct MovieThumbnailView: View {
    let url: URL
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                ZStack {
                    fieldFill
                    Image(systemName: "play.fill").font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.secondary)
                }
            }
        }
        .frame(width: 64, height: 40)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityHidden(true)
        .task(id: url) {
            if image == nil {
                image = await LocalThumbnailProvider.shared.thumbnail(for: url, maxWidth: 200)
            }
        }
    }
}
