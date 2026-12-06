import SwiftUI

/// QQ search results → third-party source stream → NetEase cloud drive.
///
/// This is a transfer tool, not a player: every row either sits in the search
/// results or in the queue below, and nothing here touches the playback engine.
struct TransferView: View {
    @EnvironmentObject private var settings: SettingsManager
    @ObservedObject private var coordinator = TransferCoordinator.shared

    @State private var query = ""
    @State private var results: [TransferSong] = []
    @State private var isSearching = false
    @State private var errorMessage: String?
    @State private var quality: AudioQuality = .exhigh
    @FocusState private var searchFocused: Bool

    private static let qualityChoices: [AudioQuality] = [.standard, .higher, .exhigh, .lossless]

    var body: some View {
        List {
            searchSection
            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
            if !results.isEmpty { resultsSection }
            queueSection
            notesSection
        }
        .navigationTitle("QQ 转存云盘")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("清空已完成") { coordinator.clearFinished() }
                    .disabled(!coordinator.tasks.contains { $0.stage.isTerminal })
            }
        }
        .onAppear { quality = Self.qualityChoices.contains(settings.audioQuality) ? settings.audioQuality : .exhigh }
    }

    private var searchSection: some View {
        Section {
            HStack(spacing: 8) {
                TextField("歌名或歌手，例如 周杰伦 晴天", text: $query)
                    .submitLabel(.search)
                    .focused($searchFocused)
                    .onSubmit(search)
                    .accessibilityIdentifier("transferSearchField")
                if isSearching {
                    ProgressView().controlSize(.small)
                } else {
                    Button("搜索", action: search)
                        .buttonStyle(.borderless)
                        .disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("transferSearchButton")
                }
            }
            Picker("音质", selection: $quality) {
                ForEach(Self.qualityChoices) { item in
                    Text(item.displayName).tag(item)
                }
            }
            .pickerStyle(.menu)
            if !NeteaseClient.shared.isLoggedIn {
                Label("还没有登录网易云，上传会失败", systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
            if !CustomSourceStore.shared.hasEnabledSources {
                Label("还没有启用的第三方音源", systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
        } header: {
            Text("搜索 QQ 音乐")
        }
    }

    private var resultsSection: some View {
        Section {
            ForEach(results) { song in
                HStack(spacing: 12) {
                    artwork(song.coverURL)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(song.name).font(.subheadline.weight(.medium)).lineLimit(1)
                        Text(song.artists).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Text(song.album).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    Button("转存") {
                        coordinator.enqueue([song], quality: quality)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .accessibilityIdentifier("transferSong-\(song.id)")
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text("搜索结果 · \(results.count)")
        }
    }

    private var queueSection: some View {
        Section {
            if coordinator.tasks.isEmpty {
                Text("还没有任务。搜索后点「转存」，下载完成后会自动上传到网易云云盘。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(coordinator.tasks) { task in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(task.song.name).font(.subheadline).lineLimit(1)
                            Spacer()
                            Text(stageText(task.stage))
                                .font(.caption)
                                .foregroundStyle(color(for: task.stage))
                        }
                        Text(task.song.artists).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        if case let .downloading(received, expected) = task.stage, expected > 0 {
                            ProgressView(value: Double(received), total: Double(expected))
                                .progressViewStyle(.linear)
                        }
                        if let detail = task.detail {
                            Text(detail).font(.caption2).foregroundStyle(.tertiary)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        } header: {
            HStack {
                Text("任务")
                Spacer()
                if coordinator.pendingCount > 0 {
                    Button("停止") { coordinator.cancelAll() }
                        .font(.caption)
                        .buttonStyle(.borderless)
                }
            }
        }
    }

    private var notesSection: some View {
        Section {
            Text("走第三方音源解析，不依赖 QQ 会员。网易云曲库里有的歌，上传后会自动匹配封面歌词；真独占的歌能播，但歌手显示为灰色。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } header: {
            Text("说明")
        }
    }

    @ViewBuilder
    private func artwork(_ url: URL?) -> some View {
        AsyncImage(url: url) { phase in
            if let image = phase.image {
                image.resizable().scaledToFill()
            } else {
                Color.secondary.opacity(0.15)
            }
        }
        .frame(width: 40, height: 40)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private func search() {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty, !isSearching else { return }
        searchFocused = false
        isSearching = true
        errorMessage = nil
        Task {
            do {
                let songs = try await QQMusicAPI.shared.searchSongs(keyword: keyword, limit: 30)
                let mapped = songs.compactMap { TransferSong(song: $0) }
                await MainActor.run {
                    results = mapped
                    isSearching = false
                    if mapped.isEmpty { errorMessage = "没有找到 QQ 音乐的结果" }
                }
            } catch {
                await MainActor.run {
                    isSearching = false
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func stageText(_ stage: TransferStage) -> String {
        switch stage {
        case .waiting: return "等待中"
        case .resolving: return "解析中"
        case .downloading(let received, let expected):
            guard expected > 0 else { return "下载中" }
            return String(format: "下载 %.0f%%", Double(received) / Double(expected) * 100)
        case .uploading: return "上传中"
        case .finished: return "已上传"
        case .failed(let reason): return reason
        }
    }

    private func color(for stage: TransferStage) -> Color {
        switch stage {
        case .finished: return .green
        case .failed: return .red
        case .uploading, .downloading, .resolving: return .accentColor
        case .waiting: return .secondary
        }
    }
}
