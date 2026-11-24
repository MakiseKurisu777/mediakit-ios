import AVKit
import SwiftUI

struct AssetImage: View {
    let source: MediaSource
    var maxDimension = 620
    var fit = false
    @State private var image: UIImage?
    @State private var failed = false
    @State private var attempt = 0

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Palette.field
                if let image {
                    let content = Image(uiImage: image).resizable()
                    if fit {
                        content.scaledToFit()
                    } else {
                        content.scaledToFill()
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .clipped()
                    }
                } else if failed {
                    if fit {
                        Button("重新加载", systemImage: "arrow.clockwise") { attempt += 1 }
                            .buttonStyle(QuietButton())
                    } else {
                        Image(systemName: "photo").foregroundStyle(Palette.muted)
                    }
                } else {
                    ProgressView()
                }
            }
        }
        .task(id: LoadID(source: source, attempt: attempt)) {
            image = nil
            failed = false
            do {
                let result = try await MediaLibrary.image(source, maxDimension: maxDimension)
                if !Task.isCancelled { image = result }
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
        .accessibilityHidden(!fit)
    }

    private struct LoadID: Equatable {
        let source: MediaSource
        let attempt: Int
    }
}

struct AlbumCard: View {
    let model: ClipnestModel
    let items: [AlbumItem]
    private let columns = [GridItem(.adaptive(minimum: 94, maximum: 205), spacing: 9)]

    var body: some View {
        let hasMotion = items.contains(where: \.expectsMotion)
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Label(hasMotion ? "动图图集" : "图文", systemImage: "photo.on.rectangle.angled")
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    Text(hasMotion ? "\(items.count) 项" : "\(items.count) 张图片")
                        .font(.footnote)
                        .foregroundStyle(Palette.muted)
                }
                Spacer()
                if !items.isEmpty {
                    Button(model.selection.count == items.count ? "取消全选" : "全选") {
                        model.selectAll(items.count)
                    }
                    .buttonStyle(QuietButton())
                    .disabled(model.busy)
                }
            }

            if items.isEmpty {
                Text("暂时没有可保存的内容。")
                    .foregroundStyle(Palette.muted)
                    .font(.subheadline)
            } else {
                LazyVGrid(columns: columns, spacing: 9) {
                    ForEach(items.indices, id: \.self) { index in
                        tile(index)
                    }
                }
                if items.contains(where: { $0.expectsMotion && $0.video == nil }) {
                    Text("平台只提供了部分动图的静态封面。")
                        .font(.footnote)
                        .foregroundStyle(Palette.muted)
                }
                controls
            }
        }
        .modifier(Card())
    }

    private func tile(_ index: Int) -> some View {
        let selected = model.selection.contains(index)
        let shape = RoundedRectangle(cornerRadius: 12)
        let item = items[index]
        return Button {
            model.sheet = .album(items, index)
        } label: {
            AlbumPoster(item: item)
                .aspectRatio(1, contentMode: .fit)
                .clipShape(shape)
                .overlay { shape.strokeBorder(selected ? Palette.accent : Palette.line, lineWidth: selected ? 2.5 : 1) }
                .overlay(alignment: .bottomLeading) {
                    if item.expectsMotion {
                        Label(item.video != nil ? "动图" : "封面",
                              systemImage: item.video != nil ? "play.fill" : "photo")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .foregroundStyle(.white)
                            .background(.black.opacity(0.73), in: Capsule())
                            .padding(6)
                    }
                }
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("预览第 \(index + 1) 项")
        .overlay(alignment: .topTrailing) {
            Button {
                model.toggle(index)
            } label: {
                Image(systemName: selected ? "checkmark.circle.fill" : model.savedImages.contains(index) ? "checkmark.circle" : "circle")
                    .font(.system(size: 25, weight: .semibold))
                    .foregroundStyle(selected ? Palette.accent : Palette.ink)
                    .frame(width: 35, height: 35)
                    .background(.white, in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(model.busy)
            .accessibilityLabel(selected ? "取消选择第 \(index + 1) 项" : "选择第 \(index + 1) 项")
            .accessibilityValue(model.savedImages.contains(index) ? "已保存" : "")
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
    }

    @ViewBuilder private var controls: some View {
        if case .album(let total) = model.work {
            VStack(alignment: .leading, spacing: 8) {
                ProgressView(value: Double(model.itemsReady), total: Double(total))
                HStack {
                    Text("正在获取 \(model.itemsReady)/\(total) 项")
                        .font(.footnote)
                    Spacer()
                    Button("取消", action: model.cancel).buttonStyle(QuietButton())
                }
            }
        } else if model.work == .savingAlbum {
            ProgressView("正在写入相册…")
        } else if model.selection.isEmpty {
            Text("勾选要保存的内容")
                .font(.footnote)
                .foregroundStyle(Palette.muted)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 6)
        } else {
            Button {
                model.saveAlbum(items)
            } label: {
                Label("保存 \(model.selection.count) 项到相册", systemImage: "arrow.down.to.line")
            }
            .buttonStyle(PrimaryButton())
            .disabled(model.busy)
        }
    }
}

private struct AlbumPoster: View {
    let item: AlbumItem
    var fit = false

    var body: some View {
        if let image = item.image {
            AssetImage(source: image, maxDimension: fit ? 2600 : 720, fit: fit)
        } else {
            Rectangle().fill(Palette.field)
                .overlay { Image(systemName: "video").font(.title2).foregroundStyle(Palette.accent) }
        }
    }
}

struct AlbumPreview: View {
    @Environment(\.dismiss) private var dismiss
    let items: [AlbumItem]
    @State private var index: Int

    init(items: [AlbumItem], startingIndex: Int) {
        self.items = items
        _index = State(initialValue: startingIndex)
    }

    var body: some View {
        NavigationStack {
            TabView(selection: $index) {
                ForEach(items.indices, id: \.self) { position in
                    Group {
                        let item = items[position]
                        if let source = item.video, position == index {
                            MotionSlidePreview(item: item, source: source)
                        } else {
                            AlbumPoster(item: item, fit: true)
                        }
                    }
                    .padding(.horizontal, 10)
                    .tag(position)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .background(Palette.canvas)
            .navigationTitle("\(index + 1) / \(items.count)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}

private struct MotionSlidePreview: View {
    let item: AlbumItem
    let source: MediaSource
    @State private var player: AVPlayer?
    @State private var localURL: URL?
    @State private var failed = false
    @State private var attempt = 0

    var body: some View {
        Group {
            if let player {
                VideoPlayer(player: player)
            } else {
                AlbumPoster(item: item, fit: true)
                    .overlay(alignment: .bottom) {
                        Group {
                            if failed {
                                Button("动图加载失败，重试") { attempt += 1 }
                            } else {
                                ProgressView("正在加载动图…")
                            }
                        }
                        .padding(12)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.bottom, 16)
                    }
            }
        }
        .task(id: attempt) {
            failed = false
            do {
                let file = try await MediaLibrary.slideVideo(source)
                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: file)
                    return
                }
                localURL = file
                let video = AVPlayer(url: file)
                player = video
                video.play()
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
        .onDisappear {
            player?.pause()
            player = nil
            if let localURL { try? FileManager.default.removeItem(at: localURL) }
            localURL = nil
        }
    }
}

struct VideoCard: View {
    let model: ClipnestModel
    let defaultSource: MediaSource?
    let cover: MediaSource?
    let duration: Double?
    let variants: [VideoVariant]

    private var variant: VideoVariant? { model.selectedVideoVariant }
    private var source: MediaSource? { variant?.video ?? defaultSource }

    private var progressLabel: String {
        if model.work == .savingVideo { return "正在写入相册…" }
        switch model.videoStage {
        case .video: return model.progress?.summary ?? "正在连接视频源…"
        case .audio: return model.progress.map { "音频 · \($0.summary)" } ?? "正在下载音频…"
        case .merging: return "正在合成视频和音频…"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("视频", systemImage: "play.rectangle")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if let duration {
                    Text(VideoFile.time(duration))
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(Palette.muted)
                }
            }
            coverView
            qualityPicker

            if model.work == .video || model.work == .savingVideo {
                VStack(alignment: .leading, spacing: 8) {
                    if let fraction = model.progress?.fraction, model.work == .video {
                        ProgressView(value: fraction)
                    } else {
                        ProgressView().frame(maxWidth: .infinity, alignment: .leading)
                    }
                    HStack {
                        Text(progressLabel)
                            .font(.footnote.monospacedDigit())
                        Spacer()
                        if model.work == .video {
                            Button("取消", action: model.cancel).buttonStyle(QuietButton())
                        }
                    }
                }
            } else if let source {
                if let file = model.video, let date = model.videoSavedAt {
                    Button {
                        model.sheet = .info(file, date)
                    } label: {
                        Label("已保存 · \(file.summary)", systemImage: "checkmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(Palette.success)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("查看视频详情")
                    .contextMenu {
                        Button("视频详情", systemImage: "info.circle") { model.sheet = .info(file, date) }
                    }
                } else {
                    Button {
                        model.handleVideo(source, audio: variant?.audio, save: true)
                    } label: {
                        Label("下载到相册", systemImage: "arrow.down.to.line")
                    }
                    .buttonStyle(PrimaryButton())
                    .disabled(model.busy)
                }
            } else {
                Text("暂时没有可下载的视频地址。")
                    .font(.subheadline)
                    .foregroundStyle(Palette.muted)
            }
        }
        .modifier(Card())
    }

    @ViewBuilder private var qualityPicker: some View {
        if let variant {
            HStack {
                Text("画质")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Palette.muted)
                Spacer()
                if variants.count > 1 {
                    Menu {
                        ForEach(variants) { option in
                            Button {
                                model.selectVideoQuality(option.id)
                            } label: {
                                if option.id == variant.id {
                                    Label(option.label, systemImage: "checkmark")
                                } else {
                                    Text(option.label)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Text(variant.label).font(.subheadline.weight(.semibold))
                            Image(systemName: "chevron.up.chevron.down").font(.caption.weight(.semibold))
                        }
                        .padding(.horizontal, 12)
                        .frame(minHeight: 44)
                        .background(Palette.soft, in: RoundedRectangle(cornerRadius: 11))
                    }
                    .accessibilityLabel("选择下载画质")
                    .accessibilityValue(variant.label)
                    .disabled(model.busy)
                } else {
                    Text(variant.label).font(.subheadline.weight(.semibold))
                }
            }
        }
    }

    private var coverView: some View {
        ZStack {
            if let cover {
                AssetImage(source: cover, maxDimension: 1000)
            } else {
                Palette.field
            }
            if let source {
                Button { model.handleVideo(source, audio: variant?.audio, save: false) } label: {
                    Image(systemName: "play.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .padding(.leading, 2)
                        .foregroundStyle(Palette.accent)
                        .frame(width: 53, height: 53)
                        .background(.white, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("播放视频")
                .disabled(model.busy)
                .opacity(model.busy ? 0.72 : 1)
            } else {
                Image(systemName: "video")
                    .font(.title2)
                    .foregroundStyle(Palette.muted)
                    .accessibilityHidden(true)
            }
        }
        .aspectRatio(16 / 10, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }
}

struct PlayerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let url: URL

    var body: some View {
        NavigationStack {
            NativePlayer(url: url)
                .background(.black)
                .navigationTitle("视频预览")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("关闭") { dismiss() } }
                }
        }
    }
}

private struct NativePlayer: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let viewController = AVPlayerViewController()
        viewController.player = AVPlayer(url: url)
        viewController.player?.play()
        return viewController
    }

    func updateUIViewController(_ viewController: AVPlayerViewController, context: Context) {}

    static func dismantleUIViewController(_ viewController: AVPlayerViewController, coordinator: ()) {
        viewController.player?.pause()
        viewController.player = nil
    }
}

struct VideoInfo: View {
    @Environment(\.dismiss) private var dismiss
    let file: VideoFile
    let date: Date

    var body: some View {
        NavigationStack {
            List {
                LabeledContent("大小", value: ByteCountFormatter.string(fromByteCount: file.bytes, countStyle: .file))
                if let duration = file.duration { LabeledContent("时长", value: VideoFile.time(duration)) }
                if let width = file.width, let height = file.height {
                    LabeledContent("分辨率", value: "\(width) × \(height)")
                }
                if let fps = file.framesPerSecond {
                    LabeledContent("帧率", value: fps.formatted(.number.precision(.fractionLength(0...2))) + " fps")
                }
                if let rate = file.bitRate {
                    LabeledContent("码率", value: (rate / 1_000_000).formatted(.number.precision(.fractionLength(0...2))) + " Mbps")
                }
                LabeledContent("保存时间", value: date.formatted(date: .abbreviated, time: .shortened))
            }
            .navigationTitle("视频详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("关闭") { dismiss() } }
            }
        }
    }
}
