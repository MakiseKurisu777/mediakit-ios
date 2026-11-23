import SwiftUI
import WebKit

struct BrowserScreen: View {
    @ObservedObject var tabs: BrowserTabs
    let library: DownloadLibrary

    var body: some View {
        if let active = tabs.active {
            BrowserTabScreen(browser: active, tabs: tabs, library: library).id(active.id)
        }
    }
}

struct BrowserTabScreen: View {
    @ObservedObject var browser: BrowserModel
    @ObservedObject var tabs: BrowserTabs
    let library: DownloadLibrary
    @Environment(\.dismiss) private var dismiss
    @FocusState private var editingAddress: Bool
    @State private var address = ""
    @State private var showCandidates = false
    @State private var showTabs = false
    @State private var selected: StreamRequest?
    @State private var pending = false
    @State private var returnToDownloads = false
    @State private var reports: [URL: CandidateReport] = [:]
    @State private var comparing = false
    @State private var probed: Set<URL> = []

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
                    Spacer()
                    Button {
                        editingAddress = false
                        showTabs = true
                    } label: {
                        Label(tabs.tabs.count.formatted(), systemImage: "square.on.square")
                            .labelStyle(.titleAndIcon)
                    }
                    .accessibilityLabel("标签页")
                    .accessibilityValue("\(tabs.tabs.count) 个")
                }
            }
        }
        .tint(appTint)
        .onAppear { address = browser.displayedAddress }
        .onChange(of: browser.displayedAddress) { _, value in if !editingAddress { address = value } }
        .onChange(of: browser.candidates) { _, values in
            let current = Set(values.map(\.url))
            reports = reports.filter { current.contains($0.key) }
            probed.formIntersection(current)
        }
        .alert("浏览器", isPresented: Binding(get: { browser.error != nil }, set: { if !$0 { browser.error = nil } })) {
            Button("好", role: .cancel) { browser.error = nil }
        } message: { Text(browser.error ?? "") }
        .sheet(isPresented: $showCandidates, onDismiss: {
            pending = false
            comparing = false
            if returnToDownloads {
                returnToDownloads = false
                dismiss()
            }
        }) { candidates }
        .sheet(isPresented: $showTabs) { BrowserTabList(tabs: tabs) }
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
                    List(visibleCandidates) { candidate in
                        Button { pick(candidate) } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(candidate.displayName).font(.headline).foregroundStyle(.primary)
                                if let result = reports[candidate.url]?.entry {
                                    let quality = result.choices.first?.dimensions
                                        ?? (result.choices.first?.bandwidth).flatMap(StreamChoice.bitrateLabel)
                                    let count = result.isMaster ? "\(result.choices.count) 档画质" : nil
                                    let summary = [quality, count, result.duration.map(mediaTime)]
                                        .compactMap { $0 }.joined(separator: " · ")
                                    if !summary.isEmpty { Text(summary).font(.subheadline).foregroundStyle(.primary) }
                                } else if let message = reports[candidate.url]?.problem {
                                    Text(message).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                                if probed.contains(candidate.url), reports[candidate.url]?.entry?.choices.first?.dimensions == nil {
                                    Text("分片未能读取分辨率").font(.caption).foregroundStyle(.secondary)
                                }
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
                ToolbarItem(placement: .topBarTrailing) {
                    if comparing || pending {
                        ProgressView()
                    } else if !unknownQuality.isEmpty {
                        Button("比较画质") { comparing = true }
                            .accessibilityHint("读取未标注画质的视频的首个分片")
                    }
                }
            }
        }
        .tint(appTint)
        .task(id: browser.candidates.map(\.url)) { await scanCandidates() }
        .task(id: comparing) { if comparing { await compareQuality() } }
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
            let pageTitle = browser.pageTitle
            selected = StreamRequest(url: candidate.url, title: pageTitle.isEmpty ? candidate.displayName : pageTitle,
                                     context: context, choices: reports[candidate.url]?.entry?.choices)
            pending = false
        }
    }

    private var visibleCandidates: [Candidate] {
        let variants = Set(reports.values.compactMap(\.entry).filter(\.isMaster).flatMap {
            $0.choices.flatMap { [$0.video, $0.audio].compactMap { $0 } }
        })
        return browser.candidates.filter { !variants.contains($0.url) || reports[$0.url]?.entry?.isMaster == true }
            .enumerated().sorted { left, right in
                rank(left.element, position: left.offset) > rank(right.element, position: right.offset)
            }.map(\.element)
    }

    private var unknownQuality: [Candidate] {
        visibleCandidates.filter { candidate in
            guard !probed.contains(candidate.url), let entry = reports[candidate.url]?.entry else { return false }
            return !entry.isMaster && entry.choices.first?.dimensions == nil
        }
    }

    private func compareQuality() async {
        let queue = unknownQuality
        let base = await browser.context()
        defer { comparing = false }
        for candidate in queue {
            guard !Task.isCancelled else { return }
            var context = base
            context.page = candidate.page ?? base.page
            guard var entry = reports[candidate.url]?.entry, var choice = entry.choices.first else { continue }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("HLS-Probe-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: folder) }
            if let clip = try? await library.downloader.preview(choice, context: context, folder: folder, seconds: 0.1) {
                let values = try? clip.resourceValues(forKeys: [.fileSizeKey])
                let movie = DownloadLibrary.Movie(url: clip, size: values?.fileSize ?? 0, date: Date())
                let details = await DownloadLibrary.MovieMetadata.read(movie)
                choice.width = details.width
                choice.height = details.height
                choice.frameRate = details.frameRate
                entry = StreamCatalogEntry(choices: [choice], isMaster: false, duration: entry.duration)
            }
            guard !Task.isCancelled, browser.candidates.contains(where: { $0.url == candidate.url }) else { return }
            reports[candidate.url]?.entry = entry
            probed.insert(candidate.url)
        }
    }

    private func rank(_ candidate: Candidate, position: Int) -> (Int, Double, Int, Int) {
        let result = reports[candidate.url]?.entry
        let best = result?.choices.first
        let pixels = Double(best?.width ?? 1) * Double(best?.height ?? 0)
        return (result?.isMaster == true ? 2 : (result == nil ? 0 : 1), pixels, best?.bandwidth ?? 0, -position)
    }

    private func scanCandidates() async {
        let queue = browser.candidates.filter { reports[$0.url] == nil }
        guard !queue.isEmpty else { return }
        let base = await browser.context()
        let downloader = library.downloader
        await withTaskGroup(of: CandidateReport.self) { group in
            var next = queue.makeIterator()
            for _ in 0..<min(3, queue.count) {
                if let candidate = next.next() {
                    group.addTask { await CandidateReport.load(candidate, base: base, downloader: downloader) }
                }
            }
            for await report in group {
                guard !Task.isCancelled else { group.cancelAll(); return }
                if browser.candidates.contains(where: { $0.url == report.url }) { reports[report.url] = report }
                if let candidate = next.next() {
                    group.addTask { await CandidateReport.load(candidate, base: base, downloader: downloader) }
                }
            }
        }
    }
}

private struct CandidateReport: Sendable {
    let url: URL
    var entry: StreamCatalogEntry?
    var problem: String?

    static func load(_ candidate: Candidate, base: RequestContext, downloader: HLSDownloader) async -> Self {
        var context = base
        context.page = candidate.page ?? base.page
        do {
            var entry = try await downloader.inspect(candidate.url, context: context)
            if entry.isMaster, let best = entry.choices.first {
                entry.duration = try? await downloader.duration(for: best, context: context)
            }
            return Self(url: candidate.url, entry: entry)
        } catch {
            return Self(url: candidate.url, problem: error.localizedDescription)
        }
    }
}

private struct BrowserTabList: View {
    @ObservedObject var tabs: BrowserTabs
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(tabs.tabs, id: \.id) { tab in
                    HStack {
                        Button { dismiss(); tabs.select(tab.id) } label: {
                            BrowserTabLabel(tab: tab, active: tab.id == tabs.selectedID)
                        }.buttonStyle(.borderless)
                        Spacer()
                        Button { tabs.close(tab) } label: { Image(systemName: "xmark.circle").foregroundStyle(.secondary) }
                            .buttonStyle(.borderless).accessibilityLabel("关闭标签页")
                    }
                }
            }
            .navigationTitle("标签页")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss(); tabs.open() } label: { Image(systemName: "plus") }
                        .accessibilityLabel("新建标签页")
                }
            }
        }
        .tint(appTint)
    }
}

private struct BrowserTabLabel: View {
    @ObservedObject var tab: BrowserModel
    let active: Bool

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 4) {
                Text(tab.pageTitle.isEmpty ? "新标签页" : tab.pageTitle).font(.headline)
                    .foregroundStyle(.primary).lineLimit(1)
                if let host = tab.view.url?.host {
                    Text(host).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        } icon: {
            Image(systemName: active ? "largecircle.fill.circle" : "circle").foregroundStyle(appTint)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
