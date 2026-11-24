import SwiftUI

@main
struct MediaKitApp: App {
    @UIApplicationDelegateAdaptor(PlayerOrientationDelegate.self) private var orientation
    @StateObject private var library = DownloadLibrary()
    var body: some Scene {
        WindowGroup {
            ToolBoxView(library: library)
                .tint(appTint)
                .preferredColorScheme(.light)
        }
    }
}

let appTint = Color(red: 0.11, green: 0.36, blue: 0.89)
let fieldFill = Color(red: 0.949, green: 0.954, blue: 0.967)

private struct ToolBoxView: View {
    let library: DownloadLibrary

    private enum Tool: CaseIterable, Hashable {
        case downloads, extract, upscale

        var title: LocalizedStringKey {
            switch self {
            case .downloads: "下载"
            case .extract: "提取"
            case .upscale: "超分"
            }
        }

        var symbol: String {
            switch self {
            case .downloads: "arrow.down.to.line"
            case .extract: "photo.on.rectangle"
            case .upscale: "viewfinder"
            }
        }
    }

    @State private var selected = Tool.downloads
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            DownloadHome(library: library).modifier(Visibility(isSelected: selected == .downloads))
            NavigationStack { ExtractHome() }.modifier(Visibility(isSelected: selected == .extract))
            NavigationStack { WorkspaceView() }.modifier(Visibility(isSelected: selected == .upscale))
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            tabBar
                .padding(.horizontal, 18)
                .padding(.top, 6)
                .padding(.bottom, 3)
        }
    }

    private var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(Tool.allCases, id: \.self) { tool in
                let isSelected = selected == tool
                Button {
                    guard !isSelected else { return }
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                                    to: nil, from: nil, for: nil)
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { selected = tool }
                } label: {
                    Label {
                        Text(tool.title).font(.caption2.weight(.semibold))
                    } icon: {
                        Image(systemName: tool.symbol).font(.system(size: 18, weight: .semibold))
                    }
                    .labelStyle(ToolLabelStyle())
                    .foregroundStyle(isSelected ? appTint : Color.primary)
                    .frame(maxWidth: .infinity, minHeight: 47)
                    .padding(.horizontal, 8)
                    .background(isSelected ? appTint.opacity(0.10) : .clear, in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(PressFeedback())
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(4)
        .frame(maxWidth: 360)
        .modifier(ToolBarMaterial())
        .frame(maxWidth: .infinity)
    }

    private struct Visibility: ViewModifier {
        let isSelected: Bool

        func body(content: Content) -> some View {
            content
                .opacity(isSelected ? 1 : 0)
                .allowsHitTesting(isSelected)
                .accessibilityHidden(!isSelected)
        }
    }

    private struct ToolLabelStyle: LabelStyle {
        func makeBody(configuration: Configuration) -> some View {
            VStack(spacing: 3) {
                configuration.icon
                configuration.title
            }
        }
    }

    private struct ToolBarMaterial: ViewModifier {
        func body(content: Content) -> some View {
            if #available(iOS 26.0, *) {
                content.glassEffect(.regular, in: .capsule)
            } else {
                content
                    .background(.regularMaterial, in: Capsule())
                    .overlay { Capsule().strokeBorder(.white.opacity(0.75), lineWidth: 1) }
                    .shadow(color: .black.opacity(0.10), radius: 14, y: 4)
            }
        }
    }
}

struct StreamRequest: Identifiable {
    let id = UUID()
    let url: URL
    let title: String
    let context: RequestContext
    var choices: [StreamChoice]?
    var folder: DownloadLibrary.Folder?
}

struct DownloadHome: View {
    @ObservedObject var library: DownloadLibrary
    @StateObject private var tabs = BrowserTabs()
    @Environment(\.scenePhase) private var scenePhase
    @State private var showBrowser = false
    @State private var showPaste = false
    @State private var pasteText = ""
    @State private var request: StreamRequest?
    @State private var preview: DownloadLibrary.Movie?
    @State private var details: DownloadLibrary.Movie?
    @State private var deleteTarget: DownloadLibrary.Movie?
    @State private var moveTarget: DownloadLibrary.Movie?
    @State private var folder: DownloadLibrary.Folder?
    @State private var showCreateFolder = false
    @State private var folderName = ""
    @State private var filter = ""

    private var downloads: [DownloadLibrary.Entry] {
        library.entries.filter {
            (folder == nil || $0.folder == folder) && (filter.isEmpty || $0.title.localizedStandardContains(filter))
        }
    }

    private var completed: [DownloadLibrary.Movie] {
        library.movies.filter {
            (filter.isEmpty ? $0.folder == folder : folder == nil || $0.folder == folder) &&
                (filter.isEmpty || $0.title.localizedStandardContains(filter))
        }
    }

    private var folders: [DownloadLibrary.Folder] {
        guard folder == nil else { return [] }
        return library.folders.filter { filter.isEmpty || $0.name.localizedStandardContains(filter) }
    }

    var body: some View {
        NavigationStack {
            Group {
                if filter.isEmpty && downloads.isEmpty && completed.isEmpty && folders.isEmpty {
                    emptyState
                } else {
                    VStack(spacing: 4) {
                        searchField
                        if downloads.isEmpty && completed.isEmpty && folders.isEmpty {
                            ContentUnavailableView.search(text: filter)
                        } else {
                            libraryList
                        }
                    }
                    .frame(maxWidth: 860)
                    .frame(maxWidth: .infinity)
                }
            }
            .background(Color.white)
            .navigationTitle(folder?.name ?? "下载")
            .toolbar {
                if folder != nil {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("下载", systemImage: "chevron.left") { openFolder(nil) }
                    }
                } else {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("新建文件夹", systemImage: "folder.badge.plus") {
                            folderName = ""
                            showCreateFolder = true
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showPaste = true } label: { Image(systemName: "link.badge.plus") }
                        .accessibilityLabel("添加 M3U8 链接")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showBrowser = true } label: { Image(systemName: "safari") }
                        .accessibilityLabel("打开内置浏览器")
                }
            }
            .navigationDestination(isPresented: $showBrowser) {
                BrowserScreen(tabs: tabs, library: library, folder: folder)
                    .toolbar(.hidden, for: .navigationBar)
            }
        }
        .tint(appTint)
        .sheet(item: $request) { StreamPicker(request: $0, library: library, queued: {}) }
        .sheet(item: $moveTarget) { movie in
            NavigationStack {
                List {
                    if movie.folder != nil {
                        Button("下载", systemImage: "tray") { move(movie, to: nil) }
                    }
                    ForEach(library.folders.filter { $0 != movie.folder }) { destination in
                        Button(destination.name, systemImage: "folder") { move(movie, to: destination) }
                    }
                }
                .listStyle(.plain)
                .navigationTitle("移到文件夹")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { moveTarget = nil }
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
        .fullScreenCover(item: $preview) { MoviePlayerScreen(movie: $0) }
        .sheet(item: $details) { MovieDetails(movie: $0, library: library) }
        .alert("添加 M3U8 链接", isPresented: $showPaste) {
            TextField("https://…", text: $pasteText).keyboardType(.URL).textInputAutocapitalization(.never)
            Button("解析") { openPastedURL() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("粘贴视频的 HLS 播放列表地址。")
        }
        .alert("新建文件夹", isPresented: $showCreateFolder) {
            TextField("文件夹名称", text: $folderName)
            Button("新建") {
                if let created = library.createFolder(named: folderName) { openFolder(created) }
            }
            .disabled(folderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("取消", role: .cancel) {}
        }
        .alert("下载", isPresented: Binding(get: { library.error != nil }, set: { if !$0 { library.error = nil } })) {
            Button("好", role: .cancel) { library.error = nil }
        } message: { Text(library.error ?? "") }
        .confirmationDialog("删除 MP4？", isPresented: Binding(get: { deleteTarget != nil },
                                                               set: { if !$0 { deleteTarget = nil } })) {
            if let movie = deleteTarget {
                Button("删除视频", role: .destructive) { library.delete(movie); deleteTarget = nil }
            }
        }
        .onChange(of: scenePhase) { _, phase in if phase == .active { library.refresh() } }
        .onChange(of: library.folders) { _, current in
            if let folder, !current.contains(folder) { openFolder(nil) }
        }
    }

    private func openFolder(_ destination: DownloadLibrary.Folder?) {
        filter = ""
        folder = destination
    }

    private func move(_ movie: DownloadLibrary.Movie, to destination: DownloadLibrary.Folder?) {
        library.move(movie, to: destination)
        moveTarget = nil
    }

    private var emptyState: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 16) {
                    Image(systemName: "arrow.down.to.line")
                        .font(.system(size: 39, weight: .light))
                        .foregroundStyle(.tertiary)
                    VStack(spacing: 6) {
                        Text(folder == nil ? "还没有下载" : "文件夹是空的").font(.title3.bold())
                        Text("在浏览器播放视频，或粘贴 M3U8 链接。")
                            .font(.subheadline).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    Button { showBrowser = true } label: {
                        Label("打开浏览器", systemImage: "safari")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 16).frame(minHeight: 44)
                            .foregroundStyle(appTint)
                            .background(appTint.opacity(0.08), in: Capsule())
                    }.buttonStyle(PressFeedback())
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 24)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height * 0.88)
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            TextField("搜索下载", text: $filter).accessibilityLabel("搜索下载")
            if !filter.isEmpty {
                Button { filter = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(PressFeedback()).accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, 13)
        .frame(minHeight: 42)
        .background(fieldFill, in: Capsule())
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    private var libraryList: some View {
        List {
            if !folders.isEmpty {
                Section("文件夹") {
                    ForEach(folders) { destination in
                        Button { openFolder(destination) } label: {
                            HStack(spacing: 13) {
                                Image(systemName: "folder.fill").font(.title2).foregroundStyle(appTint)
                                Text(destination.name).font(.headline).foregroundStyle(.primary)
                                Spacer()
                                Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            if !downloads.isEmpty {
                Section("下载任务") {
                    ForEach(downloads) { entry in
                        HStack(alignment: .top, spacing: 13) {
                            Image(systemName: "arrow.down.circle").font(.title2).foregroundStyle(appTint)
                            VStack(alignment: .leading, spacing: 6) {
                                Text(entry.title).font(.headline).lineLimit(2)
                                if folder == nil, let destination = entry.folder {
                                    Label(destination.name, systemImage: "folder")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                taskStatus(entry)
                                if entry.canRetry {
                                    HStack {
                                        Button("重试") { library.retry(entry.id) }
                                        Button("移除") { library.dismiss(entry.id) }.foregroundStyle(.secondary)
                                    }.buttonStyle(.borderless).font(.subheadline)
                                }
                            }
                            Spacer(minLength: 4)
                            if !entry.canRetry, case .cancelling = entry.state {
                                ProgressView()
                            } else if !entry.canRetry {
                                Button { library.cancel(entry.id) } label: {
                                    Image(systemName: "xmark.circle").foregroundStyle(.secondary)
                                }.buttonStyle(.borderless).accessibilityLabel("取消下载")
                            }
                        }.padding(.vertical, 6)
                    }
                }
            }
            if !completed.isEmpty {
                Section("已完成") {
                    ForEach(completed) { movie in
                        HStack {
                            Button { preview = movie } label: {
                                Label {
                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(movie.title).font(.headline).lineLimit(2).foregroundStyle(.primary)
                                        Text(movieSubtitle(movie))
                                            .font(.subheadline).foregroundStyle(.secondary)
                                    }
                                } icon: {
                                    Image(systemName: "play.rectangle.fill").font(.title2).foregroundStyle(appTint)
                                }
                            }.buttonStyle(.borderless)
                                .contextMenu { movieActions(movie) }
                            Spacer()
                            Menu {
                                movieActions(movie)
                            } label: {
                                Image(systemName: "ellipsis.circle").padding(6)
                            }.accessibilityLabel("视频选项")
                        }.padding(.vertical, 6)
                            .task(id: movie) { await library.loadMetadata(for: movie) }
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
    }

    @ViewBuilder
    private func movieActions(_ movie: DownloadLibrary.Movie) -> some View {
        Button { details = movie } label: { Label("视频详情", systemImage: "info.circle") }
        if !library.folders.isEmpty {
            Button { moveTarget = movie } label: { Label("移到文件夹", systemImage: "folder") }
        }
        ShareLink(item: movie.url) { Label("分享或存到文件", systemImage: "square.and.arrow.up") }
        Button(role: .destructive) { deleteTarget = movie } label: { Label("删除", systemImage: "trash") }
    }

    @ViewBuilder
    private func taskStatus(_ entry: DownloadLibrary.Entry) -> some View {
        Group {
            switch entry.state {
            case .queued: Text("等待下载")
            case .preparing: Text("读取播放列表…")
            case .downloading(let complete, let total):
                ProgressView(value: Double(complete), total: Double(max(total, 1)))
                HStack {
                    Text("\(complete) / \(total) 个分片")
                    Spacer(minLength: 5)
                    Text(entry.bytesPerSecond > 0
                         ? ByteCountFormatter.string(fromByteCount: entry.bytesPerSecond, countStyle: .decimal) + "/s"
                         : "0 KB/s")
                }.monospacedDigit()
            case .reconnecting(let complete, let total):
                ProgressView(value: Double(complete), total: Double(max(total, 1)))
                Text("正在重新连接 · 已保留 \(complete) / \(total) 个分片").monospacedDigit()
            case .merging: Text("正在合并 MP4…")
            case .cancelling: Text("正在取消…")
            case .cancelled: Text("已取消")
            case .failed(let message): Text(message).foregroundStyle(.red)
            }
        }.font(.subheadline).foregroundStyle(.secondary)
    }

    private func movieSubtitle(_ movie: DownloadLibrary.Movie) -> String {
        let size = ByteCountFormatter.string(fromByteCount: Int64(movie.size), countStyle: .file)
        let duration = library.metadata[movie]?.duration.map(mediaTime)
        return ["MP4", size, duration, folder == nil ? movie.folder?.name : nil]
            .compactMap { $0 }.joined(separator: " · ")
    }

    private func openPastedURL() {
        guard let url = webURL(pasteText) else { library.error = HLSError.address.localizedDescription; return }
        let filename = url.deletingPathExtension().lastPathComponent
        let title = filename.isEmpty ? (url.host ?? "HLS 视频") : filename
        request = StreamRequest(url: url, title: title, context: RequestContext(), folder: folder)
        pasteText = ""
    }
}
