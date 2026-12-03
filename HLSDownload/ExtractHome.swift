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

    var input = ""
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
    private var workTask: Task<Void, Never>?
    private var workID: UUID?
    private var lastURL: URL?

    enum Preview: Identifiable {
        case album([AlbumItem], Int)
        case video(URL)
        case info(VideoFile, Date)

        var id: String {
            switch self {
            case .album(_, let index): "album-\(index)"
            case .video(let url): url.absoluteString
            case .info: "info"
            }
        }
    }

    var busy: Bool { work != nil }

    func report(_ text: String, error: Bool = true) {
        notice = Notice(text: text, error: error)
    }

    func paste(_ values: [String]) {
        guard !busy, let value = values.first else { return }
        input = value
        parse()
    }

    func parse() {
        guard !busy else { return }
        guard let link = PlatformShareLink.extract(from: input) else {
            notice = Notice(text: ClipnestError.invalidLink.localizedDescription, error: true)
            return
        }
        let preferences = UserDefaults.standard
        let server = preferences.string(forKey: ResolverConnection.preferenceKey) ?? ""
        let requiresKey = preferences.bool(forKey: ResolverConnection.needsKeyConfirmation)
        let connection = server.isEmpty || requiresKey ? nil : try? ResolverConnection(address: server, apiKey: KeyStore.read())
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
        }
    }

    func demo(album: Bool) {
        guard !busy, let demo = MediaLibrary.demo(album: album) else { return }
        notice = nil
        replacePost(demo)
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
            sheet = .video(video.url)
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
                let downloaded = try await MediaLibrary.video(source, audio: audio) { stage in
                    guard self.workID == id else { return }
                    self.videoStage = stage
                    self.progress = nil
                } onProgress: { stage, progress in
                    Task { @MainActor in
                        guard self.workID == id, self.work == .video, self.videoStage == stage else { return }
                        self.progress = progress
                    }
                }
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
                self.sheet = .video(file.url)
            }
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
    static let ink = Color(red: 0.10, green: 0.10, blue: 0.15)
    static let muted = Color(red: 0.34, green: 0.34, blue: 0.42)
    static let accent = appTint
    static let soft = appTint.opacity(0.08)
    static let field = fieldFill
    static let line = Color(red: 0.90, green: 0.92, blue: 0.95)
    static let canvas = Color.white
    static let success = Color(red: 0.09, green: 0.38, blue: 0.24)
    static let failure = Color(red: 0.62, green: 0.19, blue: 0.23)
}

struct PrimaryButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .frame(maxWidth: .infinity, minHeight: 48)
            .padding(.horizontal, 12)
            .background(Palette.accent.opacity(configuration.isPressed ? 0.82 : 1), in: RoundedRectangle(cornerRadius: 13))
            .foregroundStyle(.white)
    }
}

struct SecondaryButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .frame(maxWidth: .infinity, minHeight: 48)
            .padding(.horizontal, 8)
            .background(Palette.soft.opacity(configuration.isPressed ? 0.65 : 1), in: RoundedRectangle(cornerRadius: 13))
            .foregroundStyle(Palette.accent)
    }
}

struct QuietButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background(Palette.soft.opacity(configuration.isPressed ? 0.6 : 1), in: RoundedRectangle(cornerRadius: 11))
            .foregroundStyle(Palette.accent)
    }
}

struct Card: ViewModifier {
    func body(content: Content) -> some View {
        content.padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.white, in: RoundedRectangle(cornerRadius: 23))
            .overlay { RoundedRectangle(cornerRadius: 23).strokeBorder(Palette.line, lineWidth: 1) }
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
                    if model.post == nil || model.post?.isDemo == true { samples }
                }
                .frame(maxWidth: split ? 1090 : 580)
                .padding(.horizontal, geometry.size.width >= 760 ? 36 : 20)
                .padding(.top, 24)
                .padding(.bottom, 34)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: model.post?.id)
        }
        .background(Palette.canvas.ignoresSafeArea())
        .foregroundStyle(Palette.ink)
        .tint(Palette.accent)
        .navigationTitle("提取")
        .toolbar {
            if let openSettings {
                ToolbarItem(placement: .topBarLeading) { AppSettingsButton(action: openSettings) }
            }
        }
        .sheet(item: $model.sheet) { preview in
            switch preview {
            case .album(let items, let startingIndex):
                AlbumPreview(items: items, startingIndex: startingIndex)
            case .video(let url):
                PlayerSheet(url: url)
            case .info(let file, let date):
                VideoInfo(file: file, date: date)
                    .presentationDetents([.medium, .large])
            }
        }
    }

    private var editor: some View {
        @Bindable var model = model
        return VStack(alignment: .leading, spacing: 15) {
            TextField("粘贴抖音、小红书或 B 站分享链接", text: $model.input, axis: .vertical)
                .font(.body)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .lineLimit(2...4)
                .focused($linkFocused)
                .disabled(model.busy)
                .padding(14)
                .frame(minHeight: 68, alignment: .topLeading)
                .background(Palette.field, in: RoundedRectangle(cornerRadius: 13))
                .accessibilityLabel("平台分享链接或文字")

            HStack(spacing: 9) {
                if model.work == .parsing {
                    ProgressView()
                    Text("正在解析…").font(.subheadline.weight(.medium))
                    Spacer()
                    Button("取消", action: model.cancel).buttonStyle(QuietButton())
                } else {
                    Button {
                        linkFocused = false
                        if let text = UIPasteboard.general.string, !text.isEmpty {
                            model.paste([text])
                        } else {
                            model.report("剪贴板里没有文字。")
                        }
                    } label: {
                        Label("粘贴", systemImage: "doc.on.clipboard")
                            .labelStyle(.titleAndIcon)
                    }
                    .buttonStyle(SecondaryButton())
                    .disabled(model.busy)
                    Button {
                        linkFocused = false
                        model.parse()
                    } label: {
                        Label("解析", systemImage: "arrow.right")
                            .labelStyle(.titleAndIcon)
                    }
                    .buttonStyle(PrimaryButton())
                    .disabled(model.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.busy)
                    .opacity(model.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.busy ? 0.55 : 1)
                }
            }
        }
        .modifier(Card())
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
            .padding(14)
            .background(notice.error ? Palette.failure.opacity(0.07) : Palette.success.opacity(0.07), in: RoundedRectangle(cornerRadius: 13))
            .accessibilityAddTraits(.updatesFrequently)
    }

    private var samples: some View {
        HStack(spacing: 10) {
            Button("体验图文示例") { model.demo(album: true) }
            Button("体验视频示例") { model.demo(album: false) }
        }
        .buttonStyle(QuietButton())
        .frame(maxWidth: .infinity)
        .disabled(model.busy)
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
