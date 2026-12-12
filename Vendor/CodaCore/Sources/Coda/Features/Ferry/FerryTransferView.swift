import SwiftUI

/// 转存页：搜索 QQ 曲库 → 预检 → 加入待转存 → 确认后入队。
struct FerryTransferView: View {
    @ObservedObject private var prefs = FerryPreferences.shared
    @ObservedObject private var coordinator = FerryCoordinator.shared
    @ObservedObject private var sources = CustomSourceStore.shared

    @State private var query = ""
    @State private var results: [FerrySong] = []
    @State private var isSearching = false
    @State private var errorMessage: String?
    @State private var expandedID: Int?
    @State private var preflights: [Int: FerryPreflight] = [:]
    @State private var basket: [FerrySong] = []
    @State private var showConfirm = false
    @State private var confirmSongs: [FerrySong] = []
    @State private var probing: Set<Int> = []
    @State private var probes: [Int: (source: String, quality: String)] = [:]
    @State private var quality: AudioQuality = .exhigh
    @State private var sourceID: String?
    @State private var sourceName: String?

    @FocusState private var searchFocused: Bool
    let isActive: Bool

    var body: some View {
        List {
            Section {
                HStack(spacing: 12) {
                    Image(systemName: "music.note").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField("歌名或歌手", text: $query)
                        .focused($searchFocused)
                        .submitLabel(.search)
                        .onSubmit(search)
                    if isSearching {
                        ProgressView().accessibilityLabel("正在搜索")
                    } else {
                        Button("搜索", systemImage: "magnifyingglass") {
                            if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                searchFocused = true
                            } else { search() }
                        }
                        .labelStyle(.iconOnly)
                        .frame(width: 44, height: 44)
                        .buttonStyle(.borderless)
                    }
                }
                .frame(minHeight: 44)
                .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 8))
            }
            if !sources.hasEnabledSources {
                Section {
                    FerryEmptyState(icon: "antenna.radiowaves.left.and.right",
                                    title: "还没有音源",
                                    message: "到「音源」标签导入一个，才能解析音频。")
                }
            }
            if let errorMessage {
                Section {
                    Text(errorMessage).font(.footnote).foregroundStyle(.red)
                }
            }
            if results.isEmpty && !isSearching && sources.hasEnabledSources {
                Section {
                    FerryEmptyState(icon: "magnifyingglass",
                                    title: "搜索 QQ 曲库",
                                    message: "输入歌名或歌手。QQ 独占的歌也能搜到，不需要 QQ 账号。")
                }
            }
            if !results.isEmpty {
                Section {
                    ForEach(results) { song in
                        row(song)
                    }
                } header: {
                    Text("结果 · \(results.count)")
                }
            }
        }
        .toolbar {
            if isActive {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        ForEach(qualityOptions, id: \.self) { item in
                            Button {
                                quality = item
                            } label: {
                                if item == quality {
                                    Label(item.displayName, systemImage: "checkmark")
                                } else {
                                    Text(item.displayName)
                                }
                            }
                        }
                    } label: {
                        Text(quality.displayName)
                    }
                    .accessibilityIdentifier("ferryQuality")
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if !basket.isEmpty {
                basketBar
            }
        }
        .sheet(isPresented: $showConfirm) {
            FerryConfirmSheet(songs: confirmSongs, quality: quality, preflights: preflights,
                              sourceID: $sourceID, sourceName: $sourceName) {
                let songs = basket
                basket.removeAll()
                Task { await coordinator.enqueue(songs, quality: quality, sourceID: sourceID, sourceName: sourceName) }
            }
        }
        .onAppear { quality = prefs.defaultQuality }
    }

    private var qualityOptions: [AudioQuality] {
        let declared = FerryPreflightService.declaredQualities()
        return declared.isEmpty ? [.standard, .higher, .exhigh, .lossless] : declared
    }

    private func row(_ song: FerrySong) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                FerryCover(url: song.coverURL)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(song.name).font(.subheadline.weight(.medium)).lineLimit(1)
                        Text("QQ")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 3))
                        if song.isPaid {
                            Text("VIP")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 3))
                        }
                    }
                    Text(song.artists).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Text("\(song.album) · \(FerryFormat.duration(song.duration))")
                        .font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                }
                Spacer(minLength: 6)
                Button {
                    toggleBasket(song)
                } label: {
                    Image(systemName: isInBasket(song) ? "checkmark.circle.fill" : "plus.circle")
                        .font(.title3)
                        .foregroundStyle(isInBasket(song) ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(isInBasket(song) ? "移出待转存" : "加入待转存")
            }

            if let preflight = preflights[song.id] {
                HStack(spacing: 6) {
                    FerryStatusChip(title: "封面", state: preflight.coverAvailable ? .yes : .no)
                    FerryStatusChip(title: "歌词", state: preflight.lyricsAvailable ? .yes : .no)
                    FerryStatusChip(title: "云库匹配", state: preflight.willMatchCatalog ? .yes : .no)
                    Spacer()
                    if let size = preflight.estimatedBytes {
                        Text("约 \(FerryFormat.bytes(size))")
                            .font(.caption2).foregroundStyle(.tertiary)
                    }
                }
            }

            if expandedID == song.id {
                expanded(song)
            } else {
                Button("查看预检") { expand(song) }
                    .font(.caption)
                    .buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private func expanded(_ song: FerrySong) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let preflight = preflights[song.id] {
                detailLine("封面", preflight.coverAvailable ? "有，转存时写进文件，云盘可见" : "没有，云盘会是默认封面")
                detailLine("歌词", preflight.lyricsAvailable
                           ? (preflight.lyricsPreview.map { "有，转存时写入，示例：\($0)" } ?? "有，转存时写入")
                           : "没有")
                if let match = preflight.catalogMatch {
                    detailLine("云库", "匹配到「\(match.name)」- \(match.artist)，上传后会有封面歌词、可收藏")
                } else {
                    detailLine("云库", "未匹配：封面歌词靠文件内嵌标签，歌手仍是灰色，不能加入歌单")
                }
                if let maxQuality = preflight.maxQuality {
                    detailLine("音质", "当前音源最高 \(maxQuality.displayName)")
                }
            } else {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("预检中…").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let probe = probes[song.id] {
                detailLine("音源", "\(probe.source) · \(probe.quality)")
            }
            if probing.contains(song.id) {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("正在测试解析…").font(.caption2).foregroundStyle(.secondary)
                }
            } else {
                Button(probes[song.id] == nil ? "测试解析（不下载）" : "重新测试") {
                    probeSource(song)
                }
                .font(.caption2)
                .buttonStyle(.borderless)
            }
            Button {
                toggleBasket(song)
            } label: {
                Label(isInBasket(song) ? "移出待转存" : "加入待转存", systemImage: isInBasket(song) ? "minus.circle" : "plus.circle")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
        }
        .padding(10)
        .background(FerryTheme.cardFill, in: RoundedRectangle(cornerRadius: FerryTheme.fieldRadius, style: .continuous))
    }

    private func detailLine(_ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 34, alignment: .leading)
            Text(text)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private var basketBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text("待转存 \(basket.count) 首").font(.subheadline.weight(.medium))
                Text("确认后开始下载并上传").font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            Button("清空") { basket.removeAll() }
                .buttonStyle(.borderless)
                .font(.footnote)
            Button {
                if prefs.confirmBeforeUpload {
                    confirmSongs = basket
                    loadMissingPreflights()
                    showConfirm = true
                } else {
                    let songs = basket
                    basket.removeAll()
                    Task { await coordinator.enqueue(songs, quality: quality, sourceID: sourceID, sourceName: sourceName) }
                }
            } label: {
                Text("转存").fontWeight(.semibold)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func isInBasket(_ song: FerrySong) -> Bool {
        basket.contains { $0.id == song.id }
    }

    private func toggleBasket(_ song: FerrySong) {
        if let index = basket.firstIndex(where: { $0.id == song.id }) {
            basket.remove(at: index)
        } else {
            basket.append(song)
            expand(song)
        }
    }

    private func expand(_ song: FerrySong) {
        withAnimation(.easeInOut(duration: 0.18)) {
            expandedID = expandedID == song.id ? nil : song.id
        }
        guard preflights[song.id] == nil else { return }
        Task {
            let result = await FerryPreflightService.check(song)
            await MainActor.run { preflights[song.id] = result }
        }
    }

    private func loadMissingPreflights() {
        for song in basket where preflights[song.id] == nil {
            Task {
                let result = await FerryPreflightService.check(song)
                await MainActor.run { preflights[song.id] = result }
            }
        }
    }

    private func probeSource(_ song: FerrySong) {
        guard !probing.contains(song.id) else { return }
        probing.insert(song.id)
        Task {
            let result = await FerryPreflightService.probeSource(song, quality: quality, only: sourceID)
            await MainActor.run {
                probing.remove(song.id)
                if let result {
                    probes[song.id] = result
                } else {
                    errorMessage = sourceName == nil
                        ? "「\(song.name)」解析失败：所有启用音源都没返回地址"
                        : "「\(song.name)」用指定音源「\(sourceName ?? "")」解析失败"
                }
            }
        }
    }

    private func search() {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty, !isSearching else { return }
        isSearching = true
        errorMessage = nil
        Task {
            do {
                let songs = try await QQMusicAPI.shared.searchSongs(keyword: keyword, limit: 30)
                let mapped = songs.compactMap { FerrySong(song: $0) }
                await MainActor.run {
                    results = mapped
                    isSearching = false
                    expandedID = nil
                    if mapped.isEmpty { errorMessage = "没有找到结果" }
                }
            } catch {
                await MainActor.run {
                    isSearching = false
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}

// MARK: - 上传确认单

struct FerryConfirmSheet: View {
    let songs: [FerrySong]
    let quality: AudioQuality
    let preflights: [Int: FerryPreflight]
    @Binding var sourceID: String?
    @Binding var sourceName: String?
    let onConfirm: () -> Void

    @ObservedObject private var prefs = FerryPreferences.shared
    @ObservedObject private var sources = CustomSourceStore.shared
    @Environment(\.dismiss) private var dismiss

    private var unmatched: Int {
        songs.filter { preflights[$0.id]?.willMatchCatalog != true }.count
    }

    private var estimatedTotal: Int64 {
        songs.compactMap { preflights[$0.id]?.estimatedBytes }.reduce(0, +)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(songs) { song in
                        HStack(spacing: 10) {
                            FerryCover(url: song.coverURL, size: 38)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(song.name).font(.subheadline).lineLimit(1)
                                Text(song.artists).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            if let preflight = preflights[song.id] {
                                FerryStatusChip(title: "匹配", state: preflight.willMatchCatalog ? .yes : .no)
                            }
                        }
                    }
                } header: {
                    Text("将上传 \(songs.count) 首")
                } footer: {
                    Text("音质 \(quality.displayName) · 预计 \(FerryFormat.bytes(estimatedTotal))")
                }

                Section {
                    Picker("音源", selection: Binding(
                        get: { sourceID ?? "" },
                        set: { newValue in
                            sourceID = newValue.isEmpty ? nil : newValue
                            sourceName = sources.sources.first { $0.id == newValue }?.name
                        }
                    )) {
                        Text("自动（按启用顺序逐个尝试）").tag("")
                        ForEach(sources.enabledSources) { source in
                            Text(source.name).tag(source.id)
                        }
                    }
                } footer: {
                    Text("指定音源后只由它解析，失败不会自动换源；想批量稳妥就选自动。")
                }

                if unmatched > 0 {
                    Section {
                        Label("其中 \(unmatched) 首在网易云曲库没有匹配：封面和歌词会写进文件，但歌手显示为灰色，也不能收藏进歌单。",
                              systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                }

                Section {
                    Toggle("以后不再询问", isOn: Binding(
                        get: { !prefs.confirmBeforeUpload },
                        set: { prefs.confirmBeforeUpload = !$0 }
                    ))
                } footer: {
                    Text("关闭询问后，点转存会直接开始；预检结果仍会在任务里显示。")
                }
            }
            .navigationTitle("确认转存")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("开始") {
                        onConfirm()
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }
}
