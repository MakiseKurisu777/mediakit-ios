import AVFoundation
import LocalPlayerEngine
import SwiftUI
import UIKit

/// Delegate bridge for AVPlayerItemLegibleOutput (embedded mov_text / WebVTT subtitles).
final class InterpolationLegibleOutputDelegate: NSObject, AVPlayerItemLegibleOutputPushDelegate {
    var onCues: (([NSAttributedString]) -> Void)?

    func legibleOutput(_ output: AVPlayerItemLegibleOutput,
                       didOutputAttributedStrings strings: [NSAttributedString],
                       nativeSampleBuffers nativeSamples: [Any],
                       forItemTime itemTime: CMTime) {
        let copy = strings
        DispatchQueue.main.async { [weak self] in
            self?.onCues?(copy)
        }
    }
}

@MainActor
final class InterpolationPlayerModel: ObservableObject {
    struct SubtitleOption: Identifiable, Equatable {
        enum Kind: Equatable {
            case external(URL)
            case embedded(index: Int)
        }
        let id: String
        let title: String
        let detail: String
        let kind: Kind
    }

    struct AudioOption: Identifiable, Equatable {
        let id: String
        let title: String
        let detail: String
        let optionIndex: Int
    }

    struct PlaylistEntry: Identifiable, Equatable {
        let id: String
        let title: String
        let url: URL
        let index: Int
        let isCurrent: Bool
    }

    @Published var sheetTitle: String = "更多"
    @Published var subtitleOptions: [SubtitleOption] = []
    @Published var activeSubtitleID: String?
    @Published var secondarySubtitleID: String?
    @Published var subtitleDelay: Double = 0
    @Published var subtitleFontScale: Double = 1
    @Published var audioOptions: [AudioOption] = []
    @Published var activeAudioID: String?
    @Published var playlist: [PlaylistEntry] = []
    @Published var aspectMode: LocalAspectMode = .fit
    @Published var zoomScale: Double = 1
    @Published var repeatMode: LocalRepeatMode = .off
    @Published var abSummary: String = "未设置"
    @Published var abStage: Int = 0
    @Published var sleepSummary: String?
    @Published var bookmarks: [PlaybackBookmark] = []
    @Published var statusBadge: String = ""
    @Published var statusDetail: String = ""
    @Published var isSubtitleEmpty: Bool = true

    var onSelectSubtitle: ((String?) -> Void)?
    var onSelectSecondarySubtitle: ((String?) -> Void)?
    var onSetSubtitleDelay: ((Double) -> Void)?
    var onSetSubtitleFontScale: ((Double) -> Void)?
    var onImportSubtitle: (() -> Void)?
    var onSelectAudio: ((String) -> Void)?
    var onSelectPlaylistIndex: ((Int) -> Void)?
    var onSetAspect: ((LocalAspectMode) -> Void)?
    var onSetZoom: ((Double) -> Void)?
    var onCycleRepeat: (() -> Void)?
    var onMarkAB: (() -> Void)?
    var onClearAB: (() -> Void)?
    var onSetSleep: ((Double?) -> Void)?
    var onScreenshot: (() -> Void)?
    var onAddBookmark: (() -> Void)?
    var onSelectBookmark: ((PlaybackBookmark) -> Void)?
    var onDeleteBookmark: ((PlaybackBookmark) -> Void)?
    var onSwitchUniversal: (() -> Void)?
    var onSwitchSystem: (() -> Void)?

    func cycleRepeatLabel() -> String {
        switch repeatMode {
        case .off: return "关闭"
        case .list: return "列表循环"
        case .single: return "单集循环"
        case .shuffle: return "随机播放"
        @unknown default: return "关闭"
        }
    }

    func aspectLabel(_ mode: LocalAspectMode) -> String {
        switch mode {
        case .fit: return "适应屏幕"
        case .fill: return "铺满裁剪"
        case .stretch: return "拉伸铺满"
        @unknown default: return "适应屏幕"
        }
    }
}

struct InterpolationSubtitleSheetView: View {
    @ObservedObject var model: InterpolationPlayerModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            InterpolationSubtitleContentView(model: model)
                .navigationTitle("字幕")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("完成") { dismiss() }
                            .accessibilityIdentifier("interp.sheetDone")
                    }
                }
        }
    }
}

struct InterpolationSubtitleContentView: View {
    @ObservedObject var model: InterpolationPlayerModel

    var body: some View {
        List {
            Section {
                Button {
                    model.onSelectSubtitle?(nil)
                } label: {
                    HStack {
                        Text("关闭字幕")
                        Spacer()
                        if model.activeSubtitleID == nil { Image(systemName: "checkmark").foregroundStyle(.tint) }
                    }
                }
                .accessibilityIdentifier("interp.subtitleOff")

                ForEach(model.subtitleOptions) { option in
                    Button {
                        model.onSelectSubtitle?(option.id)
                    } label: {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(option.title).foregroundStyle(.primary)
                                if !option.detail.isEmpty {
                                    Text(option.detail).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if model.activeSubtitleID == option.id {
                                Image(systemName: "checkmark").foregroundStyle(.tint)
                            }
                        }
                    }
                    .accessibilityIdentifier("interp.subtitleOption.\(option.id)")
                    .accessibilityValue(model.activeSubtitleID == option.id ? "已选中" : "")
                }
                if model.subtitleOptions.isEmpty {
                    Text("没有找到内封或同目录外挂字幕")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Button {
                    model.onImportSubtitle?()
                } label: {
                    Label("导入字幕文件…", systemImage: "doc.badge.plus")
                }
                .accessibilityIdentifier("interp.importSubtitle")
            } header: {
                Text("主字幕")
            } footer: {
                Text("自动匹配同目录 SRT / ASS / SSA / VTT，也支持 MP4 内封字幕与手动导入。")
            }

            Section("双字幕（副字幕）") {
                Button {
                    model.onSelectSecondarySubtitle?(nil)
                } label: {
                    HStack {
                        Text("关闭副字幕")
                        Spacer()
                        if model.secondarySubtitleID == nil { Image(systemName: "checkmark").foregroundStyle(.tint) }
                    }
                }
                .accessibilityIdentifier("interp.secondaryOff")
                ForEach(model.subtitleOptions.filter { option in
                    if case .external = option.kind { return true }
                    return false
                }) { option in
                    Button {
                        model.onSelectSecondarySubtitle?(option.id)
                    } label: {
                        HStack {
                            Text(option.title).foregroundStyle(.primary)
                            Spacer()
                            if model.secondarySubtitleID == option.id {
                                Image(systemName: "checkmark").foregroundStyle(.tint)
                            }
                        }
                    }
                    .accessibilityIdentifier("interp.secondaryOption.\(option.id)")
                }
            }

            Section("字幕样式") {
                HStack {
                    Text("字号")
                    Slider(value: Binding(get: { model.subtitleFontScale },
                                          set: { model.onSetSubtitleFontScale?($0) }), in: 0.6...2.0, step: 0.05)
                        .accessibilityIdentifier("interp.subtitleFontSlider")
                    Text(String(format: "%.2g×", model.subtitleFontScale))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .frame(width: 44, alignment: .trailing)
                }
                HStack {
                    Text("偏移")
                    Spacer()
                    Button("-0.5s") { model.onSetSubtitleDelay?(model.subtitleDelay - 0.5) }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("interp.subtitleDelayMinus")
                    Text(String(format: "%+.1fs", model.subtitleDelay))
                        .font(.caption.monospacedDigit())
                        .frame(width: 54)
                        .accessibilityIdentifier("interp.subtitleDelayValue")
                    Button("+0.5s") { model.onSetSubtitleDelay?(model.subtitleDelay + 0.5) }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("interp.subtitleDelayPlus")
                }
                Button("重置偏移") { model.onSetSubtitleDelay?(0) }
                    .accessibilityIdentifier("interp.subtitleDelayReset")
            }
        }
        .listStyle(.insetGrouped)
    }
}

struct InterpolationAudioSheetView: View {
    @ObservedObject var model: InterpolationPlayerModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if model.audioOptions.isEmpty {
                        Text("没有可切换的音轨").foregroundStyle(.secondary)
                    }
                    ForEach(model.audioOptions) { option in
                        Button {
                            model.onSelectAudio?(option.id)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(option.title).foregroundStyle(.primary)
                                    if !option.detail.isEmpty {
                                        Text(option.detail).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                if model.activeAudioID == option.id {
                                    Image(systemName: "checkmark").foregroundStyle(.tint)
                                }
                            }
                        }
                        .accessibilityIdentifier("interp.audioOption.\(option.id)")
                    }
                } header: {
                    Text("音轨")
                }
            }
            .navigationTitle("音轨")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                        .accessibilityIdentifier("interp.sheetDone")
                }
            }
        }
    }
}

struct InterpolationMoreSheetView: View {
    @ObservedObject var model: InterpolationPlayerModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("字幕与音轨") {
                    NavigationLink {
                        InterpolationSubtitleContentView(model: model)
                            .navigationTitle("字幕")
                            .navigationBarTitleDisplayMode(.inline)
                    } label: {
                        Label("字幕与样式", systemImage: "captions.bubble")
                    }
                    NavigationLink {
                        InterpolationAudioList(model: model)
                    } label: {
                        Label("音轨（\(model.audioOptions.count)）", systemImage: "waveform")
                    }
                }

                Section("画面") {
                    Picker("画面比例", selection: Binding(get: { model.aspectMode },
                                                           set: { model.onSetAspect?($0) })) {
                        Text("适应").tag(LocalAspectMode.fit)
                        Text("铺满").tag(LocalAspectMode.fill)
                        Text("拉伸").tag(LocalAspectMode.stretch)
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("interp.aspectPicker")
                    HStack {
                        Text("缩放")
                        Slider(value: Binding(get: { model.zoomScale },
                                              set: { model.onSetZoom?($0) }), in: 1.0...3.0, step: 0.05)
                            .accessibilityIdentifier("interp.zoomSlider")
                        Text(String(format: "%.2g×", model.zoomScale))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            .frame(width: 44, alignment: .trailing)
                    }
                    Button("重置缩放") { model.onSetZoom?(1.0) }
                        .accessibilityIdentifier("interp.zoomReset")
                    Text("也可以双指捏合缩放，双指再捏合恢复。")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                Section("播放") {
                    if model.playlist.count > 1 {
                        NavigationLink {
                            InterpolationPlaylistList(model: model)
                        } label: {
                            Label("播放列表（\(model.playlist.count) 集）", systemImage: "list.bullet.rectangle")
                        }
                        .accessibilityIdentifier("interp.playlistLink")
                    }
                    Button {
                        model.onCycleRepeat?()
                    } label: {
                        HStack {
                            Label("循环模式", systemImage: "repeat")
                            Spacer()
                            Text(model.cycleRepeatLabel()).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("interp.repeatRow")
                    Button {
                        model.onMarkAB?()
                    } label: {
                        HStack {
                            Label(model.abStage == 0 ? "标记 A 点" : (model.abStage == 1 ? "标记 B 点" : "清除 A-B 循环"), systemImage: "repeat.1")
                            Spacer()
                            Text(model.abSummary).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("interp.abButton")
                    if model.abStage > 0 {
                        Button("清除 A-B 循环") { model.onClearAB?() }
                            .accessibilityIdentifier("interp.abClear")
                    }
                    NavigationLink {
                        InterpolationSleepView(model: model)
                    } label: {
                        HStack {
                            Label("定时关闭", systemImage: "timer")
                            Spacer()
                            if let s = model.sleepSummary { Text(s).foregroundStyle(.secondary) }
                        }
                    }
                    .accessibilityIdentifier("interp.sleepLink")
                }

                Section("书签") {
                    NavigationLink {
                        InterpolationBookmarksView(model: model)
                    } label: {
                        Label("时间点书签（\(model.bookmarks.count)）", systemImage: "bookmark")
                    }
                    .accessibilityIdentifier("interp.bookmarksLink")
                    Button {
                        model.onAddBookmark?()
                    } label: {
                        Label("添加当前时间书签", systemImage: "bookmark.fill")
                    }
                    .accessibilityIdentifier("interp.addBookmark")
                }

                Section("工具") {
                    Button {
                        model.onScreenshot?()
                    } label: {
                        Label("截取当前画面", systemImage: "camera")
                    }
                    .accessibilityIdentifier("interp.screenshot")
                    NavigationLink {
                        InterpolationStatusView(model: model)
                    } label: {
                        Label("补帧状态与诊断", systemImage: "gauge.with.dots.needle.33percent")
                    }
                    .accessibilityIdentifier("interp.statusLink")
                }

                Section("播放器") {
                    Button {
                        model.onSwitchUniversal?()
                    } label: {
                        Label("切换到全能播放器（保留进度 / 字幕 / 倍速）", systemImage: "rectangle.2.swap")
                    }
                    .accessibilityIdentifier("interp.switchUniversal")
                    Button {
                        model.onSwitchSystem?()
                    } label: {
                        Label("用系统播放器打开（画中画 / 投屏）", systemImage: "play.rectangle")
                    }
                    .accessibilityIdentifier("interp.switchSystem")
                }
            }
            .navigationTitle("更多")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                        .accessibilityIdentifier("interp.sheetDone")
                }
            }
        }
    }
}

struct InterpolationAudioList: View {
    @ObservedObject var model: InterpolationPlayerModel

    var body: some View {
        List {
            if model.audioOptions.isEmpty {
                Text("没有可切换的音轨").foregroundStyle(.secondary)
            }
            ForEach(model.audioOptions) { option in
                Button {
                    model.onSelectAudio?(option.id)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(option.title).foregroundStyle(.primary)
                            if !option.detail.isEmpty {
                                Text(option.detail).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if model.activeAudioID == option.id {
                            Image(systemName: "checkmark").foregroundStyle(.tint)
                        }
                    }
                }
                .accessibilityIdentifier("interp.audioOption.\(option.id)")
            }
        }
        .navigationTitle("音轨")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct InterpolationPlaylistList: View {
    @ObservedObject var model: InterpolationPlayerModel

    var body: some View {
        List {
            ForEach(model.playlist) { entry in
                Button {
                    model.onSelectPlaylistIndex?(entry.index)
                } label: {
                    HStack {
                        Text(entry.title).foregroundStyle(.primary)
                        Spacer()
                        if entry.isCurrent {
                            Image(systemName: "speaker.wave.2.fill").foregroundStyle(.tint)
                        }
                    }
                }
                .accessibilityIdentifier("interp.playlistItem.\(entry.index)")
            }
        }
        .navigationTitle("播放列表")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct InterpolationSleepView: View {
    @ObservedObject var model: InterpolationPlayerModel
    @Environment(\.dismiss) private var dismiss

    private let presets: [(String, Double?)] = [
        ("关闭定时", nil),
        ("15 分钟后停止", 15 * 60),
        ("30 分钟后停止", 30 * 60),
        ("60 分钟后停止", 60 * 60),
    ]

    var body: some View {
        List {
            if let remaining = model.sleepSummary {
                Section {
                    HStack {
                        Label("剩余时间", systemImage: "timer")
                        Spacer()
                        Text(remaining).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
            }
            Section {
                ForEach(Array(presets.enumerated()), id: \.offset) { idx, item in
                    Button(item.0) {
                        model.onSetSleep?(item.1)
                        dismiss()
                    }
                    .accessibilityIdentifier(idx == 0 ? "interp.sleepOff" : "interp.sleep\(idx)")
                }
            }
        }
        .navigationTitle("定时关闭")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct InterpolationBookmarksView: View {
    @ObservedObject var model: InterpolationPlayerModel

    var body: some View {
        List {
            Section {
                Button {
                    model.onAddBookmark?()
                } label: {
                    Label("添加当前时间书签", systemImage: "bookmark.fill")
                }
                .accessibilityIdentifier("interp.addBookmark")
            }
            Section("书签") {
                if model.bookmarks.isEmpty {
                    Text("还没有书签").foregroundStyle(.secondary)
                }
                ForEach(model.bookmarks) { bookmark in
                    Button {
                        model.onSelectBookmark?(bookmark)
                    } label: {
                        HStack {
                            Text(bookmark.label).foregroundStyle(.primary)
                            Spacer()
                            Text(MediaFileSupport.formatSeconds(bookmark.seconds))
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("interp.bookmarkRow.\(Int(bookmark.seconds * 10))")
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            model.onDeleteBookmark?(bookmark)
                        } label: { Label("删除", systemImage: "trash") }
                    }
                }
            }
        }
        .navigationTitle("时间点书签")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct InterpolationStatusView: View {
    @ObservedObject var model: InterpolationPlayerModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(model.statusBadge)
                    .font(.headline)
                Text(model.statusDetail)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("interp.statusDetail")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
        .navigationTitle("补帧状态")
        .navigationBarTitleDisplayMode(.inline)
    }
}