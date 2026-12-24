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
                    LabeledContent("格式", value: movie.url.pathExtension.uppercased())
                    LabeledContent("播放引擎", value: MediaFileSupport.resolvedEngine(for: movie.url) == .universal ? "全能播放器" : "补帧播放器")
                    LabeledContent("匹配外挂字幕", value: "\(MediaFileSupport.externalSubtitles(for: movie.url).count) 个")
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
            .listStyle(.insetGrouped)
            .navigationTitle("视频详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
        .tint(appTint)
        .task(id: movie) { await library.loadMetadata(for: movie) }
    }
}

struct StreamPicker: View {
    let request: StreamRequest
    let library: DownloadLibrary
    var startedInBrowser = false
    var inExistingNavigation = false
    let queued: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var choices: [StreamChoice] = []
    @State private var error: String?
    @State private var revision = 0
    @State private var queueError: String?

    var body: some View {
        Group {
            if inExistingNavigation {
                content
            } else {
                NavigationStack { content }
            }
        }
        .tint(appTint)
        .alert("无法开始下载", isPresented: Binding(get: { queueError != nil }, set: { if !$0 { queueError = nil } })) {
            Button("好", role: .cancel) { queueError = nil }
        } message: { Text(queueError ?? "") }
        .task(id: revision) {
            do {
                if revision == 0, let known = request.choices { choices = known }
                else { choices = try await library.downloader.choices(for: request.url, context: request.context) }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private var content: some View {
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
                .listStyle(.insetGrouped)
            }
        }
        .navigationTitle(choices.count == 1 ? "视频检查" : "选择画质")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !inExistingNavigation {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            }
        }
    }

    private func details(for choice: StreamChoice) -> some View {
        StreamDetails(choice: choice, request: request, downloader: library.downloader) {
            do {
                try library.enqueue(choice, context: request.context, title: request.title,
                                    folder: request.folder, startedInBrowser: startedInBrowser)
                queued()
                if !inExistingNavigation { dismiss() }
            } catch {
                queueError = error.localizedDescription
            }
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
        .listStyle(.insetGrouped)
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
