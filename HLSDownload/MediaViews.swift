import SwiftUI
import AVKit

func mediaTime(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0, seconds < Double(Int.max) else { return "—" }
    let whole = Int(seconds.rounded(.down))
    if whole >= 3600 {
        return String(format: "%d:%02d:%02d", whole / 3600, whole / 60 % 60, whole % 60)
    }
    return String(format: "%d:%02d", whole / 60, whole % 60)
}

struct MovieDetails: View {
    let movie: DownloadLibrary.Movie
    @ObservedObject var library: DownloadLibrary
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let metadata = library.metadata[movie]
        NavigationStack {
            List {
                Section { Text(movie.title).font(.headline).textSelection(.enabled) }
                Section("文件") {
                    LabeledContent("格式", value: "MP4")
                    LabeledContent("大小", value: ByteCountFormatter.string(fromByteCount: Int64(movie.size), countStyle: .file))
                    LabeledContent("下载完成", value: movie.date.formatted(date: .abbreviated, time: .shortened))
                }
                Section("视频") {
                    if metadata == nil { ProgressView("正在读取…") }
                    LabeledContent("时长", value: metadata?.duration.map(mediaTime) ?? "—")
                    LabeledContent("分辨率", value: metadata?.dimensions ?? "—")
                    LabeledContent("帧率", value: metadata?.frameRate.flatMap(StreamChoice.frameRateLabel) ?? "—")
                    LabeledContent("文件平均码率", value: metadata?.bitrate.flatMap(StreamChoice.bitrateLabel) ?? "—")
                }
            }
            .navigationTitle("视频详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
        .tint(appTint)
        .task(id: movie) { await library.loadMetadata(for: movie) }
    }
}

@MainActor
final class PlayerOrientationDelegate: NSObject, UIApplicationDelegate {
    static var mask: UIInterfaceOrientationMask = .allButUpsideDown

    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.mask
    }

    static var scene: UIWindowScene? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
    }

    static func rotate(_ mask: UIInterfaceOrientationMask, onError: @escaping @Sendable (Error) -> Void) {
        guard let scene else { return }
        Self.mask = mask
        var controller = scene.keyWindow?.rootViewController
        while let front = controller?.presentedViewController { controller = front }
        scene.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        controller?.setNeedsUpdateOfSupportedInterfaceOrientations()
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask), errorHandler: onError)
    }

    static func release() {
        mask = .allButUpsideDown
        scene?.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
    }
}

struct MoviePlayerScreen: View {
    let movie: DownloadLibrary.Movie
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var fullScreen = false
    @State private var landscape = false
    @State private var rotationError = false

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            VideoPlayer(player: player)
                .clipShape(RoundedRectangle(cornerRadius: fullScreen ? 0 : 14))
                .padding(.horizontal, fullScreen ? 0 : 18)
                .padding(.top, fullScreen ? 0 : 64)
                .padding(.bottom, fullScreen ? 0 : 20)
                .ignoresSafeArea(edges: fullScreen ? [.top, .bottom, .leading, .trailing] : [])
            controls
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
        }
        .foregroundStyle(.white)
        .tint(.white)
        .preferredColorScheme(.dark)
        .statusBarHidden(fullScreen)
        .onAppear {
            let moviePlayer = AVPlayer(url: movie.url)
            player = moviePlayer
            moviePlayer.play()
        }
        .onDisappear {
            player?.pause()
            player = nil
            if landscape { PlayerOrientationDelegate.rotate(.portrait) { _ in } }
            PlayerOrientationDelegate.release()
        }
        .alert("系统未能旋转屏幕", isPresented: $rotationError) {
            Button("好", role: .cancel) {}
        }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            control(symbol: "xmark", title: "关闭播放") { dismiss() }
            if !fullScreen {
                Text(movie.title).font(.subheadline.weight(.semibold)).lineLimit(1)
            }
            Spacer(minLength: 0)
            if !fullScreen {
                ShareLink(item: movie.url) { controlIcon("square.and.arrow.up") }
                    .accessibilityLabel("分享视频")
            }
            control(symbol: landscape ? "iphone" : "iphone.landscape",
                    title: landscape ? "切换为竖屏" : "切换为横屏") {
                let next = !landscape
                landscape = next
                if next { fullScreen = true }
                PlayerOrientationDelegate.rotate(next ? .landscapeRight : .portrait) { _ in
                    Task { @MainActor in
                        landscape = !next
                        PlayerOrientationDelegate.release()
                        rotationError = true
                    }
                }
            }
            control(symbol: fullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                    title: fullScreen ? "退出全屏" : "全屏") { fullScreen.toggle() }
        }
        .buttonStyle(.plain)
    }

    private func control(symbol: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { controlIcon(symbol) }.accessibilityLabel(title)
    }

    private func controlIcon(_ name: String) -> some View {
        Image(systemName: name).font(.system(size: 16, weight: .semibold))
            .frame(width: 44, height: 44).background(.black.opacity(0.63), in: Circle())
    }
}

struct StreamPicker: View {
    let request: StreamRequest
    let library: DownloadLibrary
    let queued: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var choices: [StreamChoice] = []
    @State private var error: String?
    @State private var revision = 0

    var body: some View {
        NavigationStack {
            Group {
                if let error {
                    ContentUnavailableView {
                        Label("无法解析视频", systemImage: "exclamationmark.circle")
                    } description: { Text(error) } actions: {
                        Button("重新解析") { self.error = nil; revision += 1 }.buttonStyle(.bordered)
                    }
                } else if choices.isEmpty {
                    ProgressView("正在解析 HLS…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if choices.count == 1, let choice = choices.first {
                    details(for: choice)
                } else {
                    List {
                        Section {
                            ForEach(choices) { choice in
                                NavigationLink {
                                    details(for: choice)
                                } label: {
                                    VStack(alignment: .leading, spacing: 5) {
                                        HStack {
                                            Text(choice.label).font(.headline)
                                            if choices.count > 1, choice.id == choices.first?.id {
                                                Text(choice.dimensions == nil ? "最高带宽" : "最高清")
                                                    .font(.caption).foregroundStyle(appTint)
                                            }
                                        }
                                        if !choice.detail.isEmpty {
                                            Text(choice.detail).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }.padding(.vertical, 4)
                                }
                            }
                        } header: { Text(request.title) } footer: { Text("点开画质可查看详情、预览开头片段或下载。") }
                    }
                }
            }
            .navigationTitle(choices.count == 1 ? "视频检查" : "选择画质")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
        .tint(appTint)
        .task(id: revision) {
            do {
                if revision == 0, let known = request.choices { choices = known }
                else { choices = try await library.downloader.choices(for: request.url, context: request.context) }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private func details(for choice: StreamChoice) -> some View {
        StreamDetails(choice: choice, request: request, downloader: library.downloader) {
            library.enqueue(choice, context: request.context, title: request.title)
            dismiss()
            queued()
        }
    }
}

struct StreamDetails: View {
    let choice: StreamChoice
    let request: StreamRequest
    let downloader: HLSDownloader
    let download: () -> Void
    @State private var duration: Double?
    @State private var previewID: UUID?
    @State private var previewFolder: URL?
    @State private var previewPlayer: AVPlayer?
    @State private var sample: DownloadLibrary.MovieMetadata?
    @State private var previewError: String?

    var body: some View {
        List {
            Section("画面预览") {
                if let previewPlayer {
                    VideoPlayer(player: previewPlayer)
                        .frame(minHeight: 180)
                        .background(.black)
                        .clipShape(RoundedRectangle(cornerRadius: 9))
                } else if previewID != nil {
                    ProgressView("正在下载开头片段…")
                } else {
                    Button { previewError = nil; previewID = UUID() } label: {
                        Label("播放开头片段", systemImage: "play.circle")
                    }
                }
                if let previewError { Text(previewError).font(.footnote).foregroundStyle(.red) }
            }
            Section("视频详情") {
                LabeledContent("来源", value: choice.video.host ?? "—")
                LabeledContent("画质", value: choice.label)
                LabeledContent("时长", value: duration.map(mediaTime) ?? "—")
                LabeledContent("分辨率", value: choice.dimensions ?? sample?.dimensions ?? "—")
                LabeledContent("帧率", value: (choice.frameRate ?? sample?.frameRate).flatMap(StreamChoice.frameRateLabel) ?? "—")
                LabeledContent("清单平均带宽", value: choice.averageBandwidth.flatMap(StreamChoice.bitrateLabel) ?? "—")
                LabeledContent("清单峰值带宽", value: choice.bandwidth.flatMap(StreamChoice.bitrateLabel) ?? "—")
                if let rate = sample?.bitrate.flatMap(StreamChoice.bitrateLabel) {
                    LabeledContent("预览片段平均码率", value: rate)
                }
                if let codecs = choice.codecs { LabeledContent("编码", value: codecs) }
                if let audio = choice.audioName { LabeledContent("音轨", value: audio) }
            }
        }
        .navigationTitle("视频检查")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            Button(action: download) {
                Label("下载为 MP4", systemImage: "arrow.down.to.line").frame(maxWidth: .infinity)
            }.buttonStyle(.borderedProminent).controlSize(.large)
                .padding(.horizontal, 20).padding(.vertical, 12).background(.regularMaterial)
        }
        .task { duration = try? await downloader.duration(for: choice, context: request.context) }
        .task(id: previewID) {
            if let previewID { await makePreview(id: previewID) }
        }
        .onDisappear {
            previewPlayer?.pause()
            previewPlayer = nil
            previewID = nil
            if let previewFolder { try? FileManager.default.removeItem(at: previewFolder) }
            previewFolder = nil
        }
    }

    private func makePreview(id: UUID) async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("HLS-Preview-\(id.uuidString)")
        defer { if previewFolder != folder { try? FileManager.default.removeItem(at: folder) } }
        do {
            let url = try await downloader.preview(choice, context: request.context, folder: folder)
            try Task.checkCancellation()
            guard previewID == id else { return }
            previewFolder = folder
            let player = AVPlayer(url: url)
            previewPlayer = player
            player.play()
            let values = try? url.resourceValues(forKeys: [.fileSizeKey])
            let clip = DownloadLibrary.Movie(url: url, size: values?.fileSize ?? 0, date: Date())
            sample = await DownloadLibrary.MovieMetadata.read(clip)
        } catch {
            if !Task.isCancelled, previewID == id { previewError = error.localizedDescription; previewID = nil }
        }
    }
}
