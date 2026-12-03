import SwiftUI
import WebKit

struct BrowserScreen: View {
    @ObservedObject var tabs: BrowserTabs
    let library: DownloadLibrary
    let folder: DownloadLibrary.Folder?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            if let active = tabs.active {
                BrowserTabScreen(browser: active, tabs: tabs, library: library, folder: folder,
                                 close: { dismiss() }).id(active.id)
            }
        }
    }
}

struct BrowserTabScreen: View {
    @ObservedObject var browser: BrowserModel
    @ObservedObject var tabs: BrowserTabs
    let library: DownloadLibrary
    let folder: DownloadLibrary.Folder?
    let close: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var editingAddress: Bool
    @State private var address = ""
    @State private var showCandidates = false
    @State private var showTabs = false
    @State private var showAddress = false
    @State private var selected: StreamRequest?
    @State private var pending = false
    @State private var returnToDownloads = false
    @State private var reports: [URL: CandidateReport] = [:]
    @State private var comparing = false
    @State private var probed: Set<URL> = []

    var body: some View {
        GeometryReader { geometry in
            let wide = UIDevice.current.userInterfaceIdiom == .pad && geometry.size.width >= 740
            VStack(spacing: 0) {
                if wide { wideToolbar }
                webpage.frame(maxWidth: .infinity, maxHeight: .infinity)
                if !wide {
                    if browser.toolbarCollapsed {
                        collapsedToolbar
                    } else {
                        compactToolbar
                    }
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: browser.toolbarCollapsed)
            .navigationTitle("浏览器")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(wide ? .hidden : .visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { closeButton }
            }
        }
        .background(Color.white)
        .tint(appTint)
        .alert("浏览器", isPresented: Binding(get: { browser.error != nil }, set: { if !$0 { browser.error = nil } })) {
            Button("好", role: .cancel) { browser.error = nil }
        } message: { Text(browser.error ?? "") }
        .sheet(isPresented: $showAddress) { addressEditor }
        .onChange(of: browser.candidates) { _, values in
            let current = Set(values.map(\.url))
            reports = reports.filter { current.contains($0.key) }
            probed.formIntersection(current)
        }
        .sheet(isPresented: $showCandidates, onDismiss: {
            pending = false
            comparing = false
            if returnToDownloads {
                returnToDownloads = false
                close()
            }
        }) { candidates }
        .sheet(isPresented: $showTabs) { BrowserTabList(tabs: tabs) }
    }

    private var webpage: some View {
        WebSurface(browser: browser)
            .overlay {
                if browser.displayedAddress.isEmpty {
                    Color.white.overlay {
                        VStack(spacing: 13) {
                            Image(systemName: "safari")
                                .font(.system(size: 39, weight: .light))
                                .foregroundStyle(.tertiary)
                            Text("打开视频网页").font(.title3.bold())
                            Button("输入网址", action: editAddress).buttonStyle(.borderedProminent)
                        }
                        .padding(24)
                        .multilineTextAlignment(.center)
                    }
                }
            }
            .overlay(alignment: .top) {
                if browser.loading {
                    ProgressView().progressViewStyle(.linear).allowsHitTesting(false)
                }
            }
    }

    private var compactToolbar: some View {
        HStack(spacing: 4) {
            browserButton("chevron.left", title: "网页后退") { browser.view.goBack() }
                .disabled(!browser.canGoBack)
            addressButton
            downloadButton
            actionsMenu
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.white)
        .overlay(alignment: .top) { Divider().allowsHitTesting(false) }
        .transition(.opacity)
    }

    private var collapsedToolbar: some View {
        Button { browser.setToolbarCollapsed(false) } label: {
            HStack(spacing: 6) {
                Text(browser.view.url?.host ?? "浏览器").lineLimit(1)
                Image(systemName: "chevron.up").font(.caption2.weight(.semibold))
            }
            .font(.footnote.weight(.medium))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressFeedback())
        .accessibilityLabel("显示浏览器工具栏")
        .background(Color.white)
        .overlay(alignment: .top) { Divider().allowsHitTesting(false) }
        .transition(.opacity)
    }

    private var wideToolbar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                closeButton
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 6)
                    .frame(minHeight: 44)
                browserButton("chevron.left", title: "后退") { browser.view.goBack() }.disabled(!browser.canGoBack)
                browserButton("chevron.right", title: "前进") { browser.view.goForward() }.disabled(!browser.canGoForward)
                addressButton
                browserButton(browser.loading ? "xmark" : "arrow.clockwise",
                              title: browser.loading ? "停止加载" : "刷新", action: reload)
                downloadButton
                browserButton("square.on.square", title: "所有标签页") { showTabs = true }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            HStack(spacing: 5) {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        HStack(spacing: 6) {
                            ForEach(tabs.tabs, id: \.id) { tab in
                                Button { tabs.select(tab.id) } label: {
                                    BrowserTabChip(tab: tab, selected: tab.id == browser.id)
                                }.buttonStyle(PressFeedback())
                                    .id(tab.id)
                            }
                        }
                    }.scrollIndicators(.hidden)
                        .onAppear { proxy.scrollTo(browser.id, anchor: .center) }
                }
                browserButton("plus", title: "新建标签页") { tabs.open() }
            }
            .padding(.horizontal, 17)
            .padding(.bottom, 2)
            Divider()
        }.background(Color.white)
    }

    private var closeButton: some View {
        Button("完成", action: close)
            .accessibilityLabel("关闭浏览器")
            .accessibilityIdentifier("browser.close")
    }

    private var addressButton: some View {
        Button(action: editAddress) {
            HStack(spacing: 7) {
                Image(systemName: "globe").foregroundStyle(.secondary)
                Text(browser.view.url?.host ?? "输入网址").foregroundStyle(.primary).lineLimit(1)
                Spacer(minLength: 0)
            }
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background(fieldFill, in: Capsule())
        }
        .buttonStyle(PressFeedback())
        .accessibilityLabel("编辑网页地址")
        .accessibilityValue(browser.view.url?.host ?? "")
        .accessibilityIdentifier("browser.address")
    }

    private var downloadButton: some View {
        Button { showCandidates = true } label: {
            ZStack(alignment: .topTrailing) {
                browserGlyph("arrow.down.to.line")
                if !browser.candidates.isEmpty {
                    Text(browser.candidates.count.formatted())
                        .font(.system(size: 9, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4).frame(minWidth: 15, minHeight: 15)
                        .background(appTint, in: Capsule()).offset(x: -1, y: 1)
                }
            }
        }
        .buttonStyle(PressFeedback())
        .accessibilityLabel("发现的 HLS 资源")
        .accessibilityValue("\(browser.candidates.count) 条")
    }

    private var actionsMenu: some View {
        Menu {
            Button { showTabs = true } label: {
                Label("标签页（\(tabs.tabs.count)）", systemImage: "square.on.square")
            }
            Button { tabs.open() } label: { Label("新建标签页", systemImage: "plus") }
            Divider()
            Button { browser.view.goForward() } label: { Label("前进", systemImage: "chevron.right") }
                .disabled(!browser.canGoForward)
            Button(action: reload) {
                Label(browser.loading ? "停止加载" : "刷新", systemImage: browser.loading ? "xmark" : "arrow.clockwise")
            }
            Button { browser.setToolbarCollapsed(true) } label: {
                Label("收起工具栏", systemImage: "chevron.down")
            }
            Divider()
            if let url = browser.view.url {
                Button {
                    LinkBookmarkStore.shared.add(name: url.host ?? "网页", url: url.absoluteString)
                } label: {
                    Label("收藏当前页", systemImage: "bookmark")
                }
            }
        } label: { browserGlyph("ellipsis") }
            .accessibilityLabel("浏览器更多操作")
    }

    private var addressEditor: some View {
        NavigationStack {
            HStack(spacing: 8) {
                Image(systemName: "globe").foregroundStyle(.secondary)
                TextField("输入视频网页地址", text: $address)
                    .keyboardType(.URL).submitLabel(.go)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .focused($editingAddress)
                    .onSubmit { openAddress() }
                    .accessibilityLabel("网页地址")
                if !address.isEmpty {
                    Button { address = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }.buttonStyle(PressFeedback()).accessibilityLabel("清除网址")
                }
            }
            .padding(.horizontal, 13).frame(minHeight: 48)
            .background(fieldFill, in: Capsule())
            .padding(16)
            .frame(maxWidth: 680, maxHeight: .infinity, alignment: .top)
            .navigationTitle("网页地址")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { showAddress = false } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("前往", action: openAddress)
                        .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .task { editingAddress = true }
        .tint(appTint)
    }

    private func browserGlyph(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 17, weight: .semibold))
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }

    private func browserButton(_ name: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { browserGlyph(name) }
            .buttonStyle(PressFeedback()).accessibilityLabel(title)
    }

    private func editAddress() {
        address = browser.displayedAddress
        showAddress = true
    }

    private func reload() {
        if browser.loading { browser.view.stopLoading() } else { browser.view.reload() }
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
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .background(Color.white)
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
        showAddress = false
        browser.open(address)
    }

    private func pick(_ candidate: Candidate) {
        pending = true
        Task {
            let context = await browser.context(for: candidate)
            guard showCandidates, pending else { return }
            let pageTitle = browser.pageTitle
            selected = StreamRequest(url: candidate.url, title: pageTitle.isEmpty ? candidate.displayName : pageTitle,
                                     context: context, choices: reports[candidate.url]?.entry?.choices, folder: folder)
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

private struct BrowserTabChip: View {
    @ObservedObject var tab: BrowserModel
    let selected: Bool

    var body: some View {
        Text(tab.pageTitle.isEmpty ? "新标签页" : tab.pageTitle)
            .font(.subheadline.weight(selected ? .semibold : .regular))
            .lineLimit(1)
            .padding(.horizontal, 12)
            .frame(minWidth: 108, maxWidth: 210, minHeight: 37, alignment: .leading)
            .foregroundStyle(selected ? appTint : .secondary)
            .background(selected ? appTint.opacity(0.095) : fieldFill, in: Capsule())
            .accessibilityAddTraits(selected ? .isSelected : [])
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
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(Color.white)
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
