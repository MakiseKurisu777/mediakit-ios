import SwiftUI

@main
struct HLSDownloadApp: App {
    @UIApplicationDelegateAdaptor(PlayerOrientationDelegate.self) private var orientation
    var body: some Scene { WindowGroup { DownloadHome() } }
}

let appTint = Color(uiColor: UIColor { traits in
    traits.userInterfaceStyle == .dark
        ? UIColor(red: 0.55, green: 0.78, blue: 0.78, alpha: 1)
        : UIColor(red: 0.12, green: 0.34, blue: 0.39, alpha: 1)
})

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

    var body: some View {
        NavigationStack {
            Group {
                if library.entries.isEmpty && library.movies.isEmpty {
                    emptyState
                } else {
                    libraryList
                }
            }
            .background(Color(uiColor: .systemGroupedBackground))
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
        ScrollView {
            VStack(spacing: 24) {
                ZStack {
                    RoundedRectangle(cornerRadius: 30).fill(appTint.opacity(0.12)).frame(width: 100, height: 100)
                    Image(systemName: "arrow.down.to.line.compact")
                        .font(.system(size: 40, weight: .semibold))
                        .foregroundStyle(appTint)
                }
                VStack(spacing: 8) {
                    Text("还没有下载").font(.title2.bold())
                    Text("在内置浏览器播放视频，即可查看发现的 HLS 资源。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                VStack(spacing: 8) {
                    Button { showBrowser = true } label: {
                        Label("打开浏览器", systemImage: "safari").frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent).controlSize(.large)
                    Button("粘贴 M3U8 链接") { showPaste = true }.controlSize(.large)
                }.frame(maxWidth: 300)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 28)
            .padding(.top, 75)
        }
    }

    private var libraryList: some View {
        List {
            if !library.entries.isEmpty {
                Section("下载任务") {
                    ForEach(library.entries) { entry in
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
            if !library.movies.isEmpty {
                Section("已完成") {
                    ForEach(library.movies) { movie in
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
