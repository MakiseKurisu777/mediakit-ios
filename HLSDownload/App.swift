import SwiftUI
import AVKit

@main
struct HLSDownloadApp: App {
    var body: some Scene { WindowGroup { DownloadHome() } }
}

private let appTint = Color(red: 0.31, green: 0.37, blue: 0.86)

struct StreamRequest: Identifiable {
    let id = UUID()
    let url: URL
    let title: String
    let context: RequestContext
}

struct DownloadHome: View {
    @StateObject private var library = DownloadLibrary()
    @StateObject private var browser = BrowserModel()
    @Environment(\.scenePhase) private var scenePhase
    @State private var showBrowser = false
    @State private var showPaste = false
    @State private var pasteText = ""
    @State private var request: StreamRequest?
    @State private var preview: DownloadLibrary.Movie?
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
            BrowserScreen(browser: browser, library: library)
        }
        .sheet(item: $request) { StreamPicker(request: $0, library: library, queued: {}) }
        .sheet(item: $preview) { MoviePreview(movie: $0) }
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
                                        Text("MP4 · " + ByteCountFormatter.string(fromByteCount: Int64(movie.size), countStyle: .file))
                                            .font(.subheadline).foregroundStyle(.secondary)
                                    }
                                } icon: {
                                    Image(systemName: "play.rectangle.fill").font(.title2).foregroundStyle(appTint)
                                }
                            }.buttonStyle(.borderless)
                            Spacer()
                            Menu {
                                ShareLink(item: movie.url) { Label("分享或存到文件", systemImage: "square.and.arrow.up") }
                                Button(role: .destructive) { deleteTarget = movie } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            } label: {
                                Image(systemName: "ellipsis.circle").padding(6)
                            }.accessibilityLabel("视频选项")
                        }.padding(.vertical, 6)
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
                Text("已下载 \(complete) / \(total) 个分片").monospacedDigit()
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

    private func openPastedURL() {
        guard let url = webURL(pasteText) else { library.error = HLSError.address.localizedDescription; return }
        let filename = url.deletingPathExtension().lastPathComponent
        let title = filename.isEmpty ? (url.host ?? "HLS 视频") : filename
        request = StreamRequest(url: url, title: title, context: RequestContext())
        pasteText = ""
    }
}

struct StreamPicker: View {
    let request: StreamRequest
    let library: DownloadLibrary
    let queued: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var choices: [StreamChoice] = []
    @State private var error: String?
    @State private var inspection = 0

    var body: some View {
        NavigationStack {
            Group {
                if let error {
                    ContentUnavailableView {
                        Label("无法解析视频", systemImage: "exclamationmark.circle")
                    } description: { Text(error) } actions: {
                        Button("重新解析") { self.error = nil; inspection += 1 }.buttonStyle(.bordered)
                    }
                } else if choices.isEmpty {
                    ProgressView("正在解析 HLS…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        Section {
                            ForEach(choices) { choice in
                                Button {
                                    library.enqueue(choice, context: request.context, title: request.title)
                                    dismiss()
                                    queued()
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(choice.label).font(.headline).foregroundStyle(.primary)
                                            if !choice.detail.isEmpty {
                                                Text(choice.detail).font(.caption).foregroundStyle(.secondary)
                                            }
                                        }
                                        Spacer()
                                        Image(systemName: "arrow.down.circle.fill").font(.title3)
                                    }
                                }
                                .accessibilityHint("下载并合并为 MP4")
                            }
                        } header: { Text(request.title) } footer: { Text("选中画质后开始下载并生成 MP4。") }
                    }
                }
            }
            .navigationTitle("下载为 MP4")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
        .tint(appTint)
        .task(id: inspection) {
            do {
                choices = try await library.downloader.choices(for: request.url, context: request.context)
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}

struct MoviePreview: View {
    let movie: DownloadLibrary.Movie
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?

    var body: some View {
        NavigationStack {
            VideoPlayer(player: player)
                .background(.black)
                .navigationTitle(movie.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                    ToolbarItem(placement: .topBarTrailing) {
                        ShareLink(item: movie.url).accessibilityLabel("分享或存到文件")
                    }
                }
        }
        .tint(appTint)
        .onAppear { player = AVPlayer(url: movie.url) }
        .onDisappear { player?.pause(); player = nil }
    }
}

struct BrowserScreen: View {
    @ObservedObject var browser: BrowserModel
    let library: DownloadLibrary
    @Environment(\.dismiss) private var dismiss
    @FocusState private var editingAddress: Bool
    @State private var address = ""
    @State private var showCandidates = false
    @State private var selected: StreamRequest?
    @State private var pending = false
    @State private var returnToDownloads = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                addressBar
                if browser.loading { ProgressView().progressViewStyle(.linear) }
                WebSurface(browser: browser)
                    .overlay {
                        if browser.displayedAddress.isEmpty {
                            ContentUnavailableView("打开视频网页", systemImage: "safari",
                                                   description: Text("在上方输入网址。播放视频后，轻点右上角下载按钮。"))
                                .background(Color(uiColor: .systemBackground))
                        }
                    }
            }
            .navigationTitle("浏览器")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("下载列表") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        editingAddress = false
                        showCandidates = true
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.down.circle").font(.title3)
                            if !browser.candidates.isEmpty {
                                Text(browser.candidates.count.formatted())
                                    .font(.caption.bold().monospacedDigit())
                            }
                        }
                    }
                    .accessibilityLabel("发现的 HLS 资源")
                    .accessibilityValue("\(browser.candidates.count) 条")
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    Button { browser.view.goBack() } label: { Image(systemName: "chevron.left") }
                        .disabled(!browser.canGoBack).accessibilityLabel("后退")
                    Spacer()
                    Button { browser.view.goForward() } label: { Image(systemName: "chevron.right") }
                        .disabled(!browser.canGoForward).accessibilityLabel("前进")
                    Spacer()
                    Button {
                        if browser.loading { browser.view.stopLoading() } else { browser.view.reload() }
                    } label: { Image(systemName: browser.loading ? "xmark" : "arrow.clockwise") }
                        .accessibilityLabel(browser.loading ? "停止加载" : "刷新")
                }
            }
        }
        .tint(appTint)
        .onAppear { address = browser.displayedAddress }
        .onChange(of: browser.displayedAddress) { _, value in if !editingAddress { address = value } }
        .alert("浏览器", isPresented: Binding(get: { browser.error != nil }, set: { if !$0 { browser.error = nil } })) {
            Button("好", role: .cancel) { browser.error = nil }
        } message: { Text(browser.error ?? "") }
        .sheet(isPresented: $showCandidates, onDismiss: {
            pending = false
            if returnToDownloads {
                returnToDownloads = false
                dismiss()
            }
        }) { candidates }
    }

    private var addressBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "globe").foregroundStyle(.secondary)
            TextField("输入视频网页地址", text: $address)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .keyboardType(.URL).submitLabel(.go).focused($editingAddress)
                .onSubmit { openAddress() }
                .accessibilityLabel("网页地址")
            if !address.isEmpty {
                Button("前往", action: openAddress).font(.subheadline.weight(.semibold))
            }
        }
        .padding(12)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 13))
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var candidates: some View {
        NavigationStack {
            Group {
                if browser.candidates.isEmpty {
                    ContentUnavailableView("暂未发现 HLS 资源", systemImage: "waveform.badge.magnifyingglass",
                                           description: Text("请先在网页上播放视频。如果你已有 M3U8 地址，可以从下载首页直接添加。"))
                } else {
                    List(browser.candidates) { candidate in
                        Button { pick(candidate) } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(candidate.displayName).font(.headline).foregroundStyle(.primary)
                                Text(candidate.url.host ?? "").font(.caption).foregroundStyle(.secondary)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.disabled(pending)
                    }
                }
            }
            .navigationTitle("发现的视频")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { showCandidates = false } }
                if pending { ToolbarItem(placement: .topBarTrailing) { ProgressView() } }
            }
        }
        .tint(appTint)
        .sheet(item: $selected) { request in
            StreamPicker(request: request, library: library) {
                returnToDownloads = true
                showCandidates = false
            }
        }
    }

    private func openAddress() {
        editingAddress = false
        browser.open(address)
    }

    private func pick(_ candidate: Candidate) {
        pending = true
        Task {
            let context = await browser.context(for: candidate)
            guard showCandidates, pending else { return }
            let pageTitle = browser.view.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            selected = StreamRequest(url: candidate.url, title: pageTitle.isEmpty ? candidate.displayName : pageTitle,
                                     context: context)
            pending = false
        }
    }
}
