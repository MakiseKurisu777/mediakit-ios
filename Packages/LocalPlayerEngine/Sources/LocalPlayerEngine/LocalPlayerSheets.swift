import SwiftUI

struct SheetCloseHeader: View {
    let title: String
    let onClose: () -> Void
    var body: some View {
        HStack {
            Text(title).font(.headline)
            Spacer()
            Button("完成", action: onClose)
                .accessibilityIdentifier("universal.sheetDone")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Color(.secondarySystemBackground))
    }
}

struct AudioTracksSheetView: View {
    @ObservedObject var session: LocalPlaybackSession

    var body: some View {
        NavigationStack {
            List {
                Section("音轨（共 \(session.audioTracks.count) 条）") {
                    ForEach(session.audioTracks) { track in
                        Button {
                            session.selectAudioTrack(id: track.id)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: track.id == session.activeAudioTrackID ? "speaker.wave.3.fill" : "speaker")
                                    .foregroundStyle(.yellow)
                                    .frame(width: 24)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(track.displayTitle).foregroundStyle(.primary)
                                    Text("Stream #\(track.id)\(track.isDefault ? " · 默认" : "")").font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if track.id == session.activeAudioTrackID {
                                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                                }
                            }
                        }
                        .accessibilityIdentifier("universal.audioTrack.\(track.id)")
                    }
                }
                Section {
                    Button("音轨延迟同步（当前 \(String(format: "%+.2f", session.audioDelay)) 秒）") {
                        session.transitionSheet(to: .delay)
                    }
                    .accessibilityIdentifier("universal.audioGoDelay")
                }
            }
            .navigationTitle("选择音轨")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { session.openSheet(nil) }.accessibilityIdentifier("universal.audioDone")
                }
            }
        }
    }
}

struct SubtitleTracksSheetView: View {
    @ObservedObject var session: LocalPlaybackSession
    @State private var showImporter = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        session.selectSubtitleTrack(id: nil)
                    } label: {
                        HStack {
                            Text("关闭字幕").foregroundStyle(.primary)
                            Spacer()
                            if session.activeSubtitleTrackID == nil {
                                Image(systemName: "checkmark").foregroundStyle(.blue)
                            }
                        }
                    }
                    .accessibilityIdentifier("universal.subtitle.off")
                }
                Section("字幕轨道（\(session.subtitleTracks.count) 条）") {
                    ForEach(session.subtitleTracks) { track in
                        HStack(spacing: 8) {
                            Button {
                                session.selectSubtitleTrack(id: track.id)
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: track.id == session.activeSubtitleTrackID ? "captions.bubble.fill" : "captions.bubble")
                                        .foregroundStyle(track.id == session.activeSubtitleTrackID ? .yellow : .secondary)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(track.displayTitle).foregroundStyle(.primary).lineLimit(2)
                                        Text(track.isExternal ? "外挂字幕" : "内封字幕").font(.caption2).foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 4)
                                    if track.id == session.activeSubtitleTrackID {
                                        Image(systemName: "checkmark").foregroundStyle(.blue)
                                    }
                                }
                            }
                            .accessibilityIdentifier("universal.subtitleTrack.\(track.id)")
                            if track.isExternal {
                                Button {
                                    Task { await session.removeExternalTrackByID(track.id) }
                                } label: {
                                    Image(systemName: "trash").foregroundStyle(.red)
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("移除 \(track.displayTitle)")
                                .accessibilityIdentifier("universal.removeExternal.\(track.id)")
                            }
                        }
                    }
                }
                Section {
                    Button {
                        showImporter = true
                    } label: {
                        Label("加载外挂字幕文件（SRT / ASS / SSA / VTT / SUP）…", systemImage: "doc.badge.plus")
                    }
                    .accessibilityIdentifier("universal.importSubtitle")
                } footer: {
                    Text("也可把字幕放到视频同目录并使用同名或带语言后缀的文件名，打开视频会自动匹配。")
                }
                Section("字幕外观与快速同步") {
                    HStack {
                        Text("字号")
                        Slider(value: $session.subtitleFontScale, in: 0.7...1.8, step: 0.05)
                            .accessibilityIdentifier("universal.fontScaleSlider")
                        Text(String(format: "%.2fx", session.subtitleFontScale)).monospacedDigit()
                    }
                    HStack {
                        Text("偏移 \(String(format: "%+.1f", session.subtitleDelay))s").monospacedDigit()
                        Spacer()
                        Button("-0.5s") { session.setSubtitleDelay(session.subtitleDelay - 0.5) }
                        Button("重置") { session.setSubtitleDelay(0) }
                        Button("+0.5s") { session.setSubtitleDelay(session.subtitleDelay + 0.5) }
                    }
                    .buttonStyle(.borderless)
                }
            }
            .navigationTitle("字幕")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { session.openSheet(nil) }.accessibilityIdentifier("universal.subtitleDone")
                }
            }
            .sheet(isPresented: $showImporter) {
                LocalDocumentPicker { urls in
                    showImporter = false
                    let valid = LocalSubtitleImportFilter.valid(urls)
                    if valid.isEmpty {
                        session.showToast("请选择 SRT / ASS / SSA / VTT / SUP 字幕文件")
                        return
                    }
                    Task {
                        await session.addExternalSubtitleBatch(urls: valid)
                        session.openSheet(nil)
                    }
                }
            }
        }
    }
}

struct DualSubtitleSheetView: View {
    @ObservedObject var session: LocalPlaybackSession
    @State private var showImporter = false

    var body: some View {
        NavigationStack {
            List {
                Section("副字幕（显示在主字幕上方，双字幕对照）") {
                    Button {
                        session.selectSecondarySubtitleTrack(id: nil)
                    } label: {
                        HStack {
                            Text("关闭副字幕").foregroundStyle(.primary)
                            Spacer()
                            if session.activeSecondarySubtitleTrackID == nil && session.secondaryExternalName == nil {
                                Image(systemName: "checkmark").foregroundStyle(.blue)
                            }
                        }
                    }
                    .accessibilityIdentifier("universal.dual.off")
                }
                Section("选择第二条字幕轨道") {
                    ForEach(session.subtitleTracks.filter { $0.id != session.activeSubtitleTrackID }) { track in
                        Button {
                            session.selectSecondarySubtitleTrack(id: track.id)
                        } label: {
                            HStack {
                                Text(track.displayTitle).foregroundStyle(.primary)
                                Spacer()
                                if session.activeSecondarySubtitleTrackID == track.id {
                                    Image(systemName: "checkmark").foregroundStyle(.blue)
                                }
                            }
                        }
                        .accessibilityIdentifier("universal.dualTrack.\(track.id)")
                    }
                }
                Section {
                    Button("导入外挂文件作为副字幕…") { showImporter = true }
                        .accessibilityIdentifier("universal.dualImport")
                    if let name = session.secondaryExternalName {
                        Text("当前外挂副字幕：\(name)").font(.caption).foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("外挂副字幕直接挂载解码，不重载视频、不中断当前播放位置。")
                }
            }
            .navigationTitle("双字幕")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { session.openSheet(nil) }.accessibilityIdentifier("universal.dualDone")
                }
            }
            .sheet(isPresented: $showImporter) {
                LocalDocumentPicker { urls in
                    showImporter = false
                    guard let first = LocalSubtitleImportFilter.valid(urls).first else {
                        session.showToast("请选择有效的字幕文件")
                        return
                    }
                    Task {
                        await session.loadSecondaryExternalSubtitle(from: first)
                        session.openSheet(nil)
                    }
                }
            }
        }
    }
}

struct ChaptersBookmarksSheetView: View {
    @ObservedObject var session: LocalPlaybackSession
    @State private var seekText = ""
    @FocusState private var seekFocused: Bool

    var body: some View {
        NavigationStack {
            List {
                Section("精确跳转到时间（支持 秒 / mm:ss / hh:mm:ss）") {
                    HStack {
                        TextField("例如 00:03 或 3", text: $seekText)
                            .keyboardType(.numbersAndPunctuation)
                            .textFieldStyle(.roundedBorder)
                            .focused($seekFocused)
                            .submitLabel(.go)
                            .onSubmit { jumpToTypedTime() }
                            .simultaneousGesture(TapGesture().onEnded { seekFocused = true })
                            .accessibilityIdentifier("universal.seekField")
                        Button("跳转") { jumpToTypedTime() }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("universal.seekConfirm")
                    }
                    HStack(spacing: 14) {
                        Button("片头") { jumpFraction(0) }
                        Button("1/4") { jumpFraction(0.25) }
                        Button("1/2") { jumpFraction(0.5) }
                        Button("3/4") { jumpFraction(0.75) }
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("universal.jumpFractions")
                }
                Section("章节（\(session.chapters.count)）") {
                    if session.chapters.isEmpty {
                        Text("此视频没有内封章节").foregroundStyle(.secondary)
                    } else {
                        ForEach(session.chapters) { ch in
                            Button {
                                session.seekToChapter(ch)
                            } label: {
                                HStack {
                                    Text(ch.name.isEmpty ? "章节 \(ch.id)" : ch.name).foregroundStyle(.primary)
                                    Spacer()
                                    Text(LocalPlaybackSession.formatClockPublic(ch.startSeconds))
                                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                                }
                            }
                            .accessibilityIdentifier("universal.chapter.\(ch.id)")
                        }
                    }
                }
                Section("书签（\(session.bookmarks.count)）") {
                    Button {
                        session.addBookmark()
                    } label: {
                        Label("收藏当前时间点", systemImage: "bookmark.badge.plus")
                    }
                    .accessibilityIdentifier("universal.addBookmark")
                    ForEach(session.bookmarks) { bm in
                        Button {
                            session.jumpToBookmark(bm)
                        } label: {
                            HStack {
                                Image(systemName: "bookmark.fill").foregroundStyle(.yellow)
                                Text(bm.note).foregroundStyle(.primary)
                                Spacer()
                                Text(LocalPlaybackSession.formatClockPublic(bm.time)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityIdentifier("universal.bookmark.\(bm.id.uuidString)")
                        .swipeActions {
                            Button("删除", role: .destructive) { session.removeBookmark(id: bm.id) }
                        }
                    }
                }
            }
            .navigationTitle("章节 · 书签 · 跳转")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { session.openSheet(nil) }.accessibilityIdentifier("universal.chaptersDone")
                }
            }
        }
    }

    private func jumpToTypedTime() {
        guard let sec = LocalSubtitleImportFilter.seconds(from: seekText) else {
            session.showToast("时间格式不正确")
            return
        }
        seekFocused = false
        session.seekExact(seconds: sec)
        session.openSheet(nil)
    }

    private func jumpFraction(_ f: Double) {
        session.seekExact(seconds: session.duration * f)
        session.openSheet(nil)
    }
}

struct PlaylistSheetView: View {
    @ObservedObject var session: LocalPlaybackSession

    var body: some View {
        NavigationStack {
            List {
                Section("连播设置") {
                    Picker("循环模式", selection: $session.repeatMode) {
                        ForEach(LocalRepeatMode.allCases, id: \.rawValue) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("universal.repeatPicker")
                    Toggle("自动连播下一集", isOn: $session.autoPlayNext)
                        .accessibilityIdentifier("universal.autoPlayNext")
                }
                Section("播放列表（\(session.playlist.count) 集）") {
                    ForEach(Array(session.playlist.enumerated()), id: \.element.id) { pair in
                        Button {
                            session.playItem(at: pair.offset)
                            session.openSheet(nil)
                        } label: {
                            HStack {
                                Text("\(pair.offset + 1).").foregroundStyle(.secondary).frame(width: 28, alignment: .leading)
                                Text(pair.element.title).foregroundStyle(pair.offset == session.currentIndex ? .yellow : .primary).lineLimit(2)
                                Spacer()
                                if pair.offset == session.currentIndex {
                                    Image(systemName: session.isPlaying ? "speaker.wave.2.fill" : "pause.fill").foregroundStyle(.yellow)
                                }
                            }
                        }
                        .accessibilityIdentifier("universal.playlistItem.\(pair.offset)")
                    }
                }
            }
            .navigationTitle("剧集列表")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { session.openSheet(nil) }.accessibilityIdentifier("universal.playlistDone")
                }
            }
        }
    }
}

struct SleepTimerSheetView: View {
    @ObservedObject var session: LocalPlaybackSession

    var body: some View {
        NavigationStack {
            List {
                if let remaining = session.sleepRemainingText {
                    Section {
                        Label("当前状态：\(remaining)", systemImage: "moon.zzz.fill")
                        Button("取消定时", role: .destructive) { session.cancelSleepTimer() }
                            .accessibilityIdentifier("universal.sleepCancel")
                    }
                }
                Section("定时暂停") {
                    ForEach([15, 30, 45, 60, 90], id: \.self) { mins in
                        Button {
                            session.setSleepTimer(minutes: Double(mins))
                        } label: {
                            HStack {
                                Text("\(mins) 分钟后").foregroundStyle(.primary)
                                Spacer()
                                if let d = session.sleepDeadline, abs(d.timeIntervalSinceNow - Double(mins * 60)) < 30 {
                                    Image(systemName: "checkmark").foregroundStyle(.blue)
                                }
                            }
                        }
                        .accessibilityIdentifier("universal.sleep\(mins)")
                    }
                }
                Section("按剧集") {
                    Toggle("播完本集后暂停", isOn: Binding(
                        get: { session.sleepAfterCurrentEpisode },
                        set: { session.setSleepAfterEpisode($0) }
                    ))
                    .accessibilityIdentifier("universal.sleepAfterEpisode")
                }
            }
            .navigationTitle("定时关闭")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { session.openSheet(nil) }.accessibilityIdentifier("universal.sleepDone")
                }
            }
        }
    }
}

struct SpeedSheetView: View {
    @ObservedObject var session: LocalPlaybackSession
    private let presets: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]

    var body: some View {
        NavigationStack {
            List {
                Section("常用倍速") {
                    ForEach(Array(presets.enumerated()), id: \.offset) { pair in
                        Button {
                            session.setSpeed(pair.element)
                        } label: {
                            HStack {
                                Text(String(format: "%.2fx", pair.element)).foregroundStyle(.primary)
                                Spacer()
                                if abs(session.rate - pair.element) < 0.01 {
                                    Image(systemName: "checkmark").foregroundStyle(.blue)
                                }
                            }
                        }
                        .accessibilityIdentifier("universal.speedPreset.\(pair.offset)")
                    }
                }
                Section("精细调节（当前 \(String(format: "%.2f", session.rate))x）") {
                    HStack {
                        Text("0.25x").font(.caption)
                        Slider(value: Binding(
                            get: { session.rate },
                            set: { session.setSpeed($0) }
                        ), in: 0.25...2.0, step: 0.05)
                        .accessibilityIdentifier("universal.speedSlider")
                        Text("2.0x").font(.caption)
                    }
                    Text("长按画面可临时 2 倍速快进，松手恢复原倍速；音频支持 3 倍速以内、视频硬件路径上限 2 倍速。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("播放速度")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { session.openSheet(nil) }.accessibilityIdentifier("universal.speedDone")
                }
            }
        }
    }
}

struct DelaySheetView: View {
    @ObservedObject var session: LocalPlaybackSession

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(String(format: "%+.1f 秒", session.subtitleDelay)).font(.title2.monospacedDigit()).bold()
                        .accessibilityIdentifier("universal.subDelayValue")
                    HStack {
                        Button("-0.5") { session.setSubtitleDelay(session.subtitleDelay - 0.5) }.accessibilityIdentifier("universal.subDelayMinus05")
                        Button("-0.1") { session.setSubtitleDelay(session.subtitleDelay - 0.1) }.accessibilityIdentifier("universal.subDelayMinus01")
                        Button("归零") { session.setSubtitleDelay(0) }.accessibilityIdentifier("universal.subDelayReset")
                        Button("+0.1") { session.setSubtitleDelay(session.subtitleDelay + 0.1) }.accessibilityIdentifier("universal.subDelayPlus01")
                        Button("+0.5") { session.setSubtitleDelay(session.subtitleDelay + 0.5) }.accessibilityIdentifier("universal.subDelayPlus05")
                    }
                    .font(.callout)
                    .buttonStyle(.borderless)
                } header: {
                    Text("字幕延迟（正值 = 字幕延后显示，负值 = 字幕提前显示）")
                }
                Section {
                    Text(String(format: "%+.2f 秒", session.audioDelay)).font(.title2.monospacedDigit()).bold()
                        .accessibilityIdentifier("universal.audDelayValue")
                    HStack {
                        Button("-0.1") { session.setAudioDelay(session.audioDelay - 0.1) }.accessibilityIdentifier("universal.audDelayMinus01")
                        Button("归零") { session.setAudioDelay(0) }.accessibilityIdentifier("universal.audDelayReset")
                        Button("+0.1") { session.setAudioDelay(session.audioDelay + 0.1) }.accessibilityIdentifier("universal.audDelayPlus01")
                    }
                    .buttonStyle(.borderless)
                } header: {
                    Text("音轨延迟（正值 = 声音延后，用于蓝牙耳机延迟补偿）")
                }
            }
            .navigationTitle("音画 / 字幕同步")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { session.openSheet(nil) }.accessibilityIdentifier("universal.delayDone")
                }
            }
        }
    }
}

struct AspectSheetView: View {
    @ObservedObject var session: LocalPlaybackSession

    var body: some View {
        NavigationStack {
            List {
                Section("画面填充方式") {
                    ForEach(LocalAspectMode.allCases) { mode in
                        Button {
                            session.setAspect(mode)
                            session.openSheet(nil)
                        } label: {
                            HStack {
                                Text(mode.title).foregroundStyle(.primary)
                                Spacer()
                                if session.aspect == mode {
                                    Image(systemName: "checkmark").foregroundStyle(.blue)
                                }
                            }
                        }
                        .accessibilityIdentifier("universal.aspect.\(mode.rawValue)")
                    }
                }
                Section("画面缩放（也可在画面上双指捏合 / 双指双击切换 / 双指拖动平移）") {
                    HStack {
                        ForEach([1.0, 1.5, 2.0, 3.0], id: \.self) { z in
                            Button(String(format: "%.1fx", z)) {
                                session.setZoom(scale: CGFloat(z), offset: .zero)
                            }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("universal.zoomPreset.\(String(format: "%.1f", z))")
                        }
                    }
                    Button("复位缩放与偏移") { session.setZoom(scale: 1, offset: .zero) }
                        .accessibilityIdentifier("universal.zoomReset")
                }
            }
            .navigationTitle("画面比例与缩放")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { session.openSheet(nil) }.accessibilityIdentifier("universal.aspectDone")
                }
            }
        }
    }
}

struct MoreToolsSheetView: View {
    @ObservedObject var session: LocalPlaybackSession
    let canUseInterpolation: Bool
    let onScreenshot: () -> Void

    private func cycleRepeat() {
        let all = LocalRepeatMode.allCases
        if let idx = all.firstIndex(of: session.repeatMode) {
            let next = all[(idx + 1) % all.count]
            session.repeatMode = next
            session.pokeControls()
            session.showToast("循环模式：\(next.title)")
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("字幕与画面") {
                    toolRow("画面比例与缩放", value: session.aspect.title, icon: "aspectratio", id: "universal.moreAspect") {
                        session.transitionSheet(to: .aspect)
                    }
                    toolRow("双字幕（主副字幕对照）", value: session.activeSecondarySubtitleTrackID != nil || session.secondaryExternalName != nil ? "已开启" : "关", icon: "captions.bubble", id: "universal.moreDual") {
                        session.transitionSheet(to: .dualSubtitle)
                    }
                    toolRow("字幕与音轨延迟", value: String(format: "%+.1fs", session.subtitleDelay), icon: "clock.arrow.circlepath", id: "universal.moreDelay") {
                        session.transitionSheet(to: .delay)
                    }
                    Toggle(isOn: $session.statsVisible) {
                        Label("显示播放统计浮层", systemImage: "chart.bar")
                    }
                    .accessibilityIdentifier("universal.statsToggle")
                    Button {
                        onScreenshot()
                    } label: {
                        Label("截取当前画面保存到相册", systemImage: "camera")
                    }
                    .accessibilityIdentifier("universal.moreScreenshot")
                }
                Section("播放控制") {
                    toolRow("章节 · 书签 · 精确跳转", value: session.chapters.isEmpty ? "\(session.bookmarks.count) 书签" : "\(session.chapters.count) 章", icon: "bookmark", id: "universal.moreChapters") {
                        session.transitionSheet(to: .chapters)
                    }
                    toolRow("剧集列表", value: "\(session.playlist.count) 个", icon: "list.bullet.rectangle", id: "universal.morePlaylist") {
                        session.transitionSheet(to: .playlist)
                    }
                    Button(action: cycleRepeat) {
                        HStack {
                            Label("循环模式", systemImage: "repeat").foregroundStyle(.primary)
                            Spacer()
                            Text(session.repeatMode.title).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("universal.moreRepeat")
                    toolRow("播放速度", value: String(format: "%.2fx", session.rate), icon: "speedometer", id: "universal.moreSpeed") {
                        session.transitionSheet(to: .speed)
                    }
                    toolRow("定时关闭", value: session.sleepRemainingText ?? "关", icon: "moon", id: "universal.moreSleep") {
                        session.transitionSheet(to: .sleep)
                    }
                    Button {
                        session.markABPoint()
                    } label: {
                        HStack {
                            Label("A-B 片段循环", systemImage: "a.square.b.square").foregroundStyle(.primary)
                            Spacer()
                            Text(session.abStatusText).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("universal.moreAB")
                    if session.abStart != nil {
                        Button("清除 A-B 循环", role: .destructive) { session.clearABLoop() }
                            .accessibilityIdentifier("universal.clearAB")
                    }
                }
                Section("媒体信息与引擎") {
                    toolRow("媒体详情与解码自检", value: session.videoSizeText, icon: "info.circle", id: "universal.moreDetails") {
                        session.transitionSheet(to: .details)
                    }
                    if canUseInterpolation {
                        Button {
                            session.openSheet(nil)
                            session.switchToInterpolationPlayer()
                        } label: {
                            Label("切换到补帧播放器（保留进度 / 字幕 / 音轨）", systemImage: "sparkles.tv")
                        }
                        .accessibilityIdentifier("universal.switchInterpolation")
                    }
                }
            }
            .navigationTitle("更多功能")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { session.openSheet(nil) }.accessibilityIdentifier("universal.moreDone")
                }
            }
        }
    }

    private func toolRow(_ title: String, value: String, icon: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Label(title, systemImage: icon).foregroundStyle(.primary)
                Spacer()
                Text(value).foregroundStyle(.secondary)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }
        }
        .accessibilityIdentifier(id)
    }
}

struct MediaDetailsSheetView: View {
    @ObservedObject var session: LocalPlaybackSession

    var body: some View {
        NavigationStack {
            List {
                Section("文件") {
                    LabeledContent("文件名", value: session.currentURL.lastPathComponent)
                    LabeledContent("所在目录", value: session.currentURL.deletingLastPathComponent().lastPathComponent)
                    LabeledContent("大小", value: session.fileSizeText)
                }
                Section("编码与封装") {
                    LabeledContent("容器", value: session.mediaDetails.containerFormat ?? session.currentURL.pathExtension.uppercased())
                    LabeledContent("视频编码", value: session.mediaDetails.videoCodec ?? "—")
                    LabeledContent("分辨率", value: session.videoSizeText.isEmpty ? "—" : session.videoSizeText)
                    LabeledContent("帧率", value: session.mediaDetails.frameRate.map { String(format: "%.2f fps", $0) } ?? "—")
                    LabeledContent("时长", value: LocalPlaybackSession.formatClockPublic(session.duration))
                    LabeledContent("内封音轨", value: "\(session.audioTracks.count)")
                    LabeledContent("内封/外挂字幕", value: "\(session.subtitleTracks.count)")
                    LabeledContent("章节", value: "\(session.chapters.count)")
                }
                Section("FFmpeg 隔离自检（与主程序静态 FFmpeg 共存验证）") {
                    Text(session.ffmpegBindingHealthy ? "状态：正常 — 引擎符号绑定到独立 AetherLib 框架" : "状态：检测中或异常")
                        .font(.callout).foregroundStyle(session.ffmpegBindingHealthy ? .green : .orange)
                    Text(session.ffmpegBindingSummary)
                        .font(.caption2.monospaced())
                        .textSelection(.enabled)
                        .accessibilityIdentifier("universal.ffmpegDetailText")
                }
            }
            .navigationTitle("媒体详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { session.openSheet(nil) }.accessibilityIdentifier("universal.detailsDone")
                }
            }
        }
    }
}
