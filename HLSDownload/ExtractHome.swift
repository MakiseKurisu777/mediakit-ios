import AVKit
import UIKit
import Observation
import SwiftUI

@MainActor @Observable
final class ClipnestModel {
    enum Work: Equatable {
        case parsing, video, album(total: Int), savingAlbum, savingVideo
    }

    struct Notice: Equatable {
        let text: String
        var error = false
    }

    var input = "" {
        didSet { if notice?.error == true { notice = nil } }
    }
    private(set) var post: Post?
    private(set) var selection: Set<Int> = []
    private(set) var savedImages: Set<Int> = []
    private(set) var work: Work?
    private(set) var notice: Notice?
    private(set) var progress: TransferProgress?
    private(set) var itemsReady = 0
    private(set) var video: VideoFile?
    private(set) var videoSavedAt: Date?
    private(set) var videoStage = VideoTransferStage.video
    private(set) var videoQualityID: Int?

    var selectedVideoVariant: VideoVariant? {
        post?.videoVariants.first { $0.id == videoQualityID } ?? post?.videoVariants.first
    }
    var sheet: Preview?
    var playback: MoviePlaybackRequest?
    private var workTask: Task<Void, Never>?
    private var workID: UUID?
    private var lastURL: URL?
    private var postURL: URL?

    enum Preview: Identifiable {
        case album([AlbumItem], Int)
        case info(VideoFile, Date)

        var id: String {
            switch self {
            case .album(_, let index): "album-\(index)"
            case .info: "info"
            }
        }
    }

    var busy: Bool { work != nil }

    func report(_ text: String, error: Bool = true) {
        notice = Notice(text: text, error: error)
    }

    func paste(_ values: [String]) {
        guard !busy, let value = values.first, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        input = value
        parse()
    }

    func parse() {
        guard !busy, !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard let link = PlatformShareLink.extract(from: input) else {
            notice = Notice(text: ClipnestError.invalidLink.localizedDescription, error: true)
            return
        }
        let connection = resolverConnection
        let refresh = link.url == lastURL
        lastURL = link.url
        start(.parsing) { _ in
            let result: Post
            switch link.platform {
            case .douyin:
                do {
                    result = try await DouyinPublicResolver().resolve(url: link.url)
                } catch {
                    try Task.checkCancellation()
                    guard let connection else { throw error }
                    result = try await DouyinResolver(connection: connection).resolve(url: link.url, refresh: refresh)
                }
            case .xiaohongshu:
                result = try await XiaohongshuResolver().resolve(link)
            case .bilibili:
                result = try await BilibiliResolver().resolve(link)
            }
            try Task.checkCancellation()
            self.replacePost(result)
            self.postURL = link.url
            DownloadLog.write("已解析 \(link.url.host ?? "分享链接")", source: .extraction)
        }
    }

    private var resolverConnection: ResolverConnection? {
        let preferences = UserDefaults.standard
        let server = preferences.string(forKey: ResolverConnection.preferenceKey) ?? ""
        let requiresKey = preferences.bool(forKey: ResolverConnection.needsKeyConfirmation)
        return server.isEmpty || requiresKey ? nil : try? ResolverConnection(address: server, apiKey: KeyStore.read())
    }

    func copyCaption() {
        guard let caption = post?.caption, !caption.isEmpty else { return }
        UIPasteboard.general.string = caption
        if !busy { notice = Notice(text: "已复制文案") }
    }

    func toggle(_ index: Int) {
        guard !busy else { return }
        if selection.contains(index) { selection.remove(index) }
        else { selection.insert(index) }
    }

    func selectAll(_ count: Int) {
        guard !busy else { return }
        selection = selection.count == count ? [] : Set(0..<count)
    }

    func saveAlbum(_ items: [AlbumItem]) {
        let indices = selection.sorted().filter { items.indices.contains($0) }
        guard !busy, !indices.isEmpty else { return }
        itemsReady = 0
        start(.album(total: indices.count)) { id in
            try await MediaLibrary.requestPhotoAccess()
            try Task.checkCancellation()
            try await MediaLibrary.saveAlbum(indices.map { items[$0] }) { count in
                Task { @MainActor in
                    guard self.workID == id else { return }
                    self.itemsReady = count
                    if count == indices.count { self.work = .savingAlbum }
                }
            }
            self.savedImages.formUnion(indices)
            self.selection.subtract(indices)
            self.notice = Notice(text: "已保存 \(indices.count) 项到相册")
        }
    }

    func selectVideoQuality(_ id: Int) {
        guard !busy, selectedVideoVariant?.id != id,
              post?.videoVariants.contains(where: { $0.id == id }) == true else { return }
        videoQualityID = id
        clearVideo()
        notice = nil
    }

    func handleVideo(_ source: MediaSource, audio: MediaSource? = nil, save: Bool) {
        guard !busy else { return }
        if !save, let video {
            playback = MoviePlaybackRequest(url: video.url)
            return
        }
        start(video == nil ? .video : .savingVideo) { id in
            if save {
                try await MediaLibrary.requestPhotoAccess()
                try Task.checkCancellation()
            }
            let file: VideoFile
            if let cached = self.video {
                file = cached
            } else {
                let downloaded = try await self.downloadVideo(source, audio: audio, id: id)
                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: downloaded.url)
                    throw CancellationError()
                }
                self.video = downloaded
                file = downloaded
            }
            if save {
                self.work = .savingVideo
                try await MediaLibrary.saveVideo(file)
                self.videoSavedAt = Date()
                self.notice = Notice(text: "已保存视频到相册")
            } else {
                self.playback = MoviePlaybackRequest(url: file.url)
            }
        }
    }

    private func downloadVideo(_ source: MediaSource, audio: MediaSource?, id: UUID) async throws -> VideoFile {
        func fetch(_ source: MediaSource, audio: MediaSource?) async throws -> VideoFile {
            try await MediaLibrary.video(source, audio: audio) { stage in
                guard self.workID == id else { return }
                self.videoStage = stage
                self.progress = nil
            } onProgress: { stage, progress in
                Task { @MainActor in
                    guard self.workID == id, self.work == .video, self.videoStage == stage else { return }
                    self.progress = progress
                }
            }
        }

        do {
            return try await fetch(source, audio: audio)
        } catch {
            try Task.checkCancellation()
            guard let post, !post.isDemo, post.platform == .douyin, let postURL,
                  error as? ClipnestError == .mediaUnavailable else { throw error }

            let connection = resolverConnection
            DownloadLog.write("抖音媒体候选均失败，重新获取播放地址", source: .extraction)
            if let updated = try? await DouyinPublicResolver().resolve(url: postURL),
               updated.id == post.id, case .video(let refreshed?, _, _) = updated.media, refreshed != source {
                do { return try await fetch(refreshed, audio: nil) }
                catch { try Task.checkCancellation() }
            }
            try Task.checkCancellation()
            guard let connection else { throw ClipnestError.mediaUnavailable }
            let alternate = try await DouyinResolver(connection: connection).resolve(url: postURL, refresh: true)
            guard case .video(let alternateSource?, _, _) = alternate.media,
                  alternateSource != source else { throw ClipnestError.mediaUnavailable }
            return try await fetch(alternateSource, audio: nil)
        }
    }

    func cancel() {
        guard work != .savingVideo, work != .savingAlbum, work != nil else { return }
        workTask?.cancel()
    }

    private func clearVideo() {
        if let video { try? FileManager.default.removeItem(at: video.url) }
        video = nil
        videoSavedAt = nil
    }

    private func replacePost(_ post: Post) {
        clearVideo()
        videoQualityID = post.videoVariants.first?.id
        selection = []
        savedImages = []
        self.post = post
    }

    private func start(_ work: Work, operation: @escaping @MainActor (UUID) async throws -> Void) {
        let id = UUID()
        workID = id
        self.work = work
        notice = nil
        progress = nil
        videoStage = .video
        workTask = Task {
            defer {
                self.work = nil
                workID = nil
                progress = nil
                workTask = nil
            }
            do {
                try await operation(id)
            } catch {
                if !Task.isCancelled {
                    let errorInfo = error as NSError
                    DownloadLog.write("提取操作失败 · \(errorInfo.domain) \(errorInfo.code)", source: .extraction, issue: true)
                    if let urlError = error as? URLError {
                        notice = Notice(text: urlError.code == .timedOut ? "连接超时，请重试。" : "网络连接失败，请检查网络和解析服务地址。", error: true)
                    } else {
                        notice = Notice(text: error.localizedDescription, error: true)
                    }
                }
            }
        }
    }
}

enum Palette {
    static let ink = Color.primary
    static let muted = Color.secondary
    static let accent = appTint
    static let pasteFill = Color(red: 0.91, green: 0.94, blue: 1)
    static let soft = appTint.opacity(0.08)
    static let field = fieldFill
    static let line = Color(uiColor: .separator)
    static let canvas = Color(uiColor: .systemGroupedBackground)
    static let surface = Color(uiColor: .secondarySystemGroupedBackground)
    static let success = Color(red: 0.09, green: 0.38, blue: 0.24)
    static let failure = Color(red: 0.62, green: 0.19, blue: 0.23)
}

struct PrimaryButton: ButtonStyle {
    var minHeight: CGFloat = 44
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .frame(maxWidth: .infinity, minHeight: minHeight)
            .padding(.horizontal, 12)
            .foregroundStyle(enabled ? Color.white : Palette.muted)
            .background(enabled ? Palette.accent : Palette.field, in: Capsule())
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

struct QuietButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 13)
            .frame(minHeight: 44)
            .foregroundStyle(enabled ? Palette.accent : Palette.muted)
            .background(Palette.soft, in: Capsule())
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

/// Uses the system paste authorization while matching the adjacent action's dimensions.
struct NativeTextPasteButton: UIViewRepresentable {
    let onPaste: (String) -> Void
    @Environment(\.isEnabled) private var enabled

    func makeUIView(context: Context) -> PasteTarget { PasteTarget() }

    func updateUIView(_ view: PasteTarget, context: Context) {
        view.onPaste = onPaste
        view.isUserInteractionEnabled = enabled
        view.alpha = enabled ? 1 : 0.5
    }

    final class PasteTarget: UIView {
        var onPaste: ((String) -> Void)?

        init() {
            super.init(frame: .zero)
            let accepted = UIPasteConfiguration(forAccepting: NSString.self)
            accepted.addAcceptableTypeIdentifiers(NSURL.readableTypeIdentifiersForItemProvider)
            pasteConfiguration = accepted
            let configuration = UIPasteControl.Configuration()
            configuration.cornerStyle = .capsule
            configuration.displayMode = .iconAndLabel
            configuration.baseBackgroundColor = UIColor(Palette.pasteFill)
            configuration.baseForegroundColor = UIColor(appTint)
            let button = UIPasteControl(configuration: configuration)
            button.target = self
            button.translatesAutoresizingMaskIntoConstraints = false
            addSubview(button)
            NSLayoutConstraint.activate([
                button.topAnchor.constraint(equalTo: topAnchor),
                button.bottomAnchor.constraint(equalTo: bottomAnchor),
                button.leadingAnchor.constraint(equalTo: leadingAnchor),
                button.trailingAnchor.constraint(equalTo: trailingAnchor)
            ])
        }

        required init?(coder: NSCoder) { return nil }

        override func paste(itemProviders: [NSItemProvider]) {
            guard let provider = itemProviders.first(where: { $0.canLoadObject(ofClass: NSString.self) }) else {
                guard let link = itemProviders.first(where: { $0.canLoadObject(ofClass: NSURL.self) }) else { return }
                _ = link.loadObject(ofClass: NSURL.self) { [weak self] value, _ in
                    guard let url = value as? URL else { return }
                    Task { @MainActor [weak self] in self?.onPaste?(url.absoluteString) }
                }
                return
            }
            _ = provider.loadObject(ofClass: NSString.self) { [weak self] text, _ in
                guard let text = text as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                Task { @MainActor [weak self] in self?.onPaste?(text) }
            }
        }
    }
}

struct HomePanel<Content: View>: View {
    let title: String
    let icon: String
    let detail: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Palette.accent)
                    .frame(width: 42, height: 42)
                    .background(Palette.soft, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
    }
}

struct LinkFieldStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
            .background(Palette.field, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

struct LinkActions: View {
    let title: String
    let icon: String
    let hint: String
    let paste: (String) -> Void
    let submit: () -> Void
    @ScaledMetric(relativeTo: .body) private var height: CGFloat = 46
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var phase
    @State private var hasText = false
    @State private var showEmpty = false

    var body: some View {
        let layout = typeSize >= .xxLarge ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
        layout {
            Group {
                if hasText {
                    NativeTextPasteButton(onPaste: paste)
                        .accessibilityHint(Text(hint))
                } else {
                    Button {
                        refresh()
                        if !hasText { showEmpty = true }
                    } label: {
                        Label("粘贴", systemImage: "doc.on.clipboard")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(Palette.accent)
                            .frame(maxWidth: .infinity, minHeight: max(44, height))
                            .background(Palette.pasteFill, in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: max(44, height))
            Button(action: submit) {
                Label(title, systemImage: icon)
                    .labelStyle(.titleAndIcon)
                    .minimumScaleFactor(0.85)
            }
            .buttonStyle(PrimaryButton(minHeight: max(44, height)))
        }
        .onAppear { refresh() }
        .onChange(of: phase) { _, value in if value == .active { refresh() } }
        .onReceive(NotificationCenter.default.publisher(for: UIPasteboard.changedNotification)) { _ in refresh() }
        .alert("剪贴板里没有文字", isPresented: $showEmpty) {
            Button("好", role: .cancel) {}
        } message: { Text("请先复制链接或分享文字。") }
    }

    // 只查询可用类型，实际内容仍由用户点击系统粘贴控件后交付。
    private func refresh() {
        let board = UIPasteboard.general
        hasText = board.hasStrings || board.hasURLs
    }
}

struct Card: ViewModifier {
    func body(content: Content) -> some View {
        content.padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: 16))
    }
}

struct ExtractHome: View {
    let openSettings: (() -> Void)?
    @State private var model = ClipnestModel()
    @FocusState private var linkFocused: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        @Bindable var model = model
        GeometryReader { geometry in
            let split = geometry.size.width >= 760 && !typeSize.isAccessibilitySize && model.post != nil
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if split, let post = model.post {
                        HStack(alignment: .top, spacing: 20) {
                            VStack(spacing: 18) {
                                editor
                                CaptionCard(post: post, copy: model.copyCaption)
                                if let notice = model.notice { status(notice) }
                            }
                            .frame(width: min(380, geometry.size.width * 0.39))
                            media(post)
                        }
                    } else {
                        editor
                        if let post = model.post {
                            CaptionCard(post: post, copy: model.copyCaption)
                            media(post)
                        }
                        if let notice = model.notice { status(notice) }
                    }
                }
                .frame(maxWidth: split ? 1090 : 580)
                .padding(.horizontal, geometry.size.width >= 760 ? 36 : 20)
                .padding(.top, 8)
                .padding(.bottom, 20)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: model.post?.id)
        }
        .background(Palette.canvas.ignoresSafeArea())
        .foregroundStyle(Palette.ink)
        .tint(Palette.accent)
        .navigationTitle("提取")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            if let openSettings {
                ToolbarItem(placement: .topBarLeading) { AppSettingsButton(action: openSettings) }
            }
        }
        .modifier(MoviePlayerPresenter(request: $model.playback))
        .sheet(item: $model.sheet) { preview in
            switch preview {
            case .album(let items, let startingIndex):
                AlbumPreview(items: items, startingIndex: startingIndex)
            case .info(let file, let date):
                VideoInfo(file: file, date: date)
                    .presentationDetents([.medium, .large])
            }
        }
    }

    private var editor: some View {
        @Bindable var model = model
        return HomePanel(title: "分享链接", icon: "link", detail: "抖音、小红书和 B 站") {
            TextField("输入链接或分享文字", text: $model.input, axis: .vertical)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .lineLimit(1...4)
                .focused($linkFocused)
                .disabled(model.busy)
                .accessibilityLabel("平台分享链接或文字")
                .modifier(LinkFieldStyle())

            if model.work == .parsing {
                HStack {
                    ProgressView("正在解析链接…")
                    Spacer()
                    Button("取消", action: model.cancel).buttonStyle(QuietButton())
                }
            } else {
                LinkActions(title: "解析", icon: "arrow.right", hint: "粘贴后解析链接") { text in
                    linkFocused = false
                    model.paste([text])
                } submit: {
                    guard !model.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        linkFocused = true
                        return
                    }
                    linkFocused = false
                    model.parse()
                }
                .disabled(model.busy)
            }
        }
    }

    @ViewBuilder private func media(_ post: Post) -> some View {
        switch post.media {
        case .album(let items):
            AlbumCard(model: model, items: items)
        case .video(let source, let cover, let duration):
            VideoCard(model: model, defaultSource: source, cover: cover, duration: duration, variants: post.videoVariants)
        }
    }

    private func status(_ notice: ClipnestModel.Notice) -> some View {
        Label(notice.text, systemImage: notice.error ? "exclamationmark.circle" : "checkmark.circle.fill")
            .font(.subheadline)
            .foregroundStyle(notice.error ? Palette.failure : Palette.success)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
            .accessibilityAddTraits(.updatesFrequently)
    }
}

struct CaptionCard: View {
    let post: Post
    let copy: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "text.alignleft")
                    .foregroundStyle(Palette.accent)
                    .accessibilityHidden(true)
                Text("作品文案")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                if !post.caption.isEmpty {
                    Button(action: copy) {
                        Label("复制", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(QuietButton())
                    .accessibilityLabel("复制作品文案")
                }
            }
            Text(post.isDemo ? "示例 · \(post.author)" : [post.platform.name, post.author].filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.footnote.weight(.medium))
                .foregroundStyle(Palette.muted)
            Text(post.caption.isEmpty ? "这条作品没有文案。" : post.caption)
                .font(.body)
                .fixedSize(horizontal: false, vertical: true)
        }
        .modifier(Card())
    }
}

struct ConnectionView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(ResolverConnection.preferenceKey) private var server = ""
    @AppStorage(ResolverConnection.needsKeyConfirmation) private var requiresKey = false
    @State private var address = ""
    @State private var apiKey = ""
    @State private var errorMessage: String?

    var body: some View {
        Form {
            Section {
                TextField("https://你的服务地址", text: $address)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityLabel("解析服务地址")
                SecureField("API Key", text: $apiKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("Douyin TikTok Download API")
            } footer: {
                Text("MediaKit 默认直接读取抖音公开分享页。若你有自己的 HTTPS 解析服务，可以配置为备用。")
            }
            if let errorMessage {
                Text(errorMessage).foregroundStyle(Palette.failure)
            }
            if !server.isEmpty {
                Button("移除连接", role: .destructive) {
                    do {
                        try KeyStore.clear()
                        server = ""
                        requiresKey = false
                        dismiss()
                    } catch { errorMessage = error.localizedDescription }
                }
            }
        }
        .navigationTitle("备用解析服务")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") {
                    do {
                        let connection = try ResolverConnection(address: address, apiKey: apiKey)
                        try KeyStore.save(connection.apiKey)
                        server = connection.baseURL.absoluteString
                        requiresKey = false
                        dismiss()
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }.fontWeight(.semibold)
            }
        }
        .onAppear {
            address = server
            apiKey = requiresKey ? "" : KeyStore.read()
        }
    }
}
