import SwiftUI

@main
struct HLSDownloadApp: App {
    @UIApplicationDelegateAdaptor(PlayerOrientationDelegate.self) private var orientation
    var body: some Scene { WindowGroup { DownloadHome().preferredColorScheme(.light) } }
}

let appTint = Color(red: 0.11, green: 0.36, blue: 0.89)
let fieldFill = Color(red: 0.949, green: 0.954, blue: 0.967)

struct StreamRequest: Identifiable {
    let id = UUID()
    let url: URL
    let title: String
    let context: RequestContext
    var choices: [StreamChoice]?
}

struct DownloadHome: View {
    @StateObject private var library = DownloadLibrary()
    @StateObject private var tabs = BrowserTabs()
    @Environment(\.scenePhase) private var scenePhase
    @State private var showBrowser = false
    @State private var showPaste = false
    @State private var pasteText = ""
    @State private var request: StreamRequest?
    @State private var preview: DownloadLibrary.Movie?
    @State private var details: DownloadLibrary.Movie?
    @State private var deleteTarget: DownloadLibrary.Movie?
    @State private var filter = ""

    private var downloads: [DownloadLibrary.Entry] {
        library.entries.filter { filter.isEmpty || $0.title.localizedStandardContains(filter) }
    }

    private var completed: [DownloadLibrary.Movie] {
        library.movies.filter { filter.isEmpty || $0.title.localizedStandardContains(filter) }
    }

    var body: some View {
        NavigationStack {
            Group {
                if library.entries.isEmpty && library.movies.isEmpty {
                    emptyState
                } else {
                    VStack(spacing: 4) {
                        searchField
                        if downloads.isEmpty && completed.isEmpty {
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
            .navigationTitle("下载")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showPaste = true } label: { Image(systemName: "link.badge.plus") }
                        .accessibilityLabel("添加 M3U8 链接")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showBrowser = true } label: { Image(systemName: "safari") }
                        .accessibilityLabel("打开内置浏览器")
                }
            }
        }
        .tint(appTint)
        .fullScreenCover(isPresented: $showBrowser) {
            BrowserScreen(tabs: tabs, library: library)
        }
        .sheet(item: $request) { StreamPicker(request: $0, library: library, queued: {}) }
        .fullScreenCover(item: $preview) { MoviePlayerScreen(movie: $0) }
        .sheet(item: $details) { MovieDetails(movie: $0, library: library) }
        .alert("添加 M3U8 链接", isPresented: $showPaste) {
            TextField("https://…", text: $pasteText).keyboardType(.URL).textInputAutocapitalization(.never)
            Button("解析") { openPastedURL() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("粘贴视频的 HLS 播放列表地址。")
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
    }

    private var emptyState: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 16) {
                    Image(systemName: "arrow.down.to.line")
                        .font(.system(size: 39, weight: .light))
                        .foregroundStyle(.tertiary)
                    VStack(spacing: 6) {
                        Text("还没有下载").font(.title3.bold())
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
            if !downloads.isEmpty {
                Section("下载任务") {
                    ForEach(downloads) { entry in
                        HStack(alignment: .top, spacing: 13) {
                            Image(systemName: "arrow.down.circle").font(.title2).foregroundStyle(appTint)
                            VStack(alignment: .leading, spacing: 6) {
                                Text(entry.title).font(.headline).lineLimit(2)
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
                                .contextMenu {
                                    Button { details = movie } label: { Label("视频详情", systemImage: "info.circle") }
                                    ShareLink(item: movie.url) { Label("分享或存到文件", systemImage: "square.and.arrow.up") }
                                    Button(role: .destructive) { deleteTarget = movie } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                }
                            Spacer()
                            Menu {
                                Button { details = movie } label: { Label("视频详情", systemImage: "info.circle") }
                                ShareLink(item: movie.url) { Label("分享或存到文件", systemImage: "square.and.arrow.up") }
                                Button(role: .destructive) { deleteTarget = movie } label: {
                                    Label("删除", systemImage: "trash")
                                }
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
        return ["MP4", size, duration].compactMap { $0 }.joined(separator: " · ")
    }

    private func openPastedURL() {
        guard let url = webURL(pasteText) else { library.error = HLSError.address.localizedDescription; return }
        let filename = url.deletingPathExtension().lastPathComponent
        let title = filename.isEmpty ? (url.host ?? "HLS 视频") : filename
        request = StreamRequest(url: url, title: title, context: RequestContext())
        pasteText = ""
    }
}
