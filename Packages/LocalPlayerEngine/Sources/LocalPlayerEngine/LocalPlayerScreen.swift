import SwiftUI
import AVFoundation

struct LocalPlayerScreen: View {
    @ObservedObject var session: LocalPlaybackSession
    let onToggleOrientation: () -> Void
    let onCaptureScreenshot: () -> Void

    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        GeometryReader { geo in
            let isLandscape = geo.size.width > geo.size.height
            // The root GeometryReader ignores the safe area so video/subtitles/gestures are full-bleed,
            // which zeroes `geo.safeAreaInsets`; read the real insets from the window instead and keep
            // HUD controls clear of the Dynamic Island, status bar and home indicator.
            let safe = windowSafeAreaInsets
            let horizontalInset = max(12, max(safe.left, safe.right))

            ZStack {
                Color.black.ignoresSafeArea()

                if let engine = session.engine {
                    LocalVideoSurfaceRepresentable(
                        engine: engine,
                        zoomScale: session.zoomScale,
                        zoomOffset: session.zoomOffset
                    )
                    .ignoresSafeArea()
                }

                LocalSubtitleOverlayRepresentable(session: session)
                    .ignoresSafeArea()

                LocalTouchCaptureRepresentable(session: session)
                    .ignoresSafeArea()

                accessibilityProbes

                if session.isLocked {
                    unlockOverlay(in: geo)
                } else {
                    if session.controlsVisible {
                        VStack(spacing: 0) {
                            topBar(horizontalInset: horizontalInset, topInset: safe.top)
                            Spacer(minLength: 0)
                            bottomBar(geo: geo, isLandscape: isLandscape, horizontalInset: horizontalInset, bottomInset: safe.bottom)
                        }
                        .transition(.opacity)
                    }
                    if session.statsVisible {
                        statsOverlay(horizontalInset: horizontalInset, topInset: session.controlsVisible ? safe.top + 72 : max(20, safe.top + 8))
                    }
                }

                hudLayer(in: geo, safe: safe)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea()
        .background(Color.black)
        .preferredColorScheme(.dark)
        .onAppear { UIApplication.shared.isIdleTimerDisabled = session.isPlaying }
        .onChange(of: session.isPlaying) { _ in
            UIApplication.shared.isIdleTimerDisabled = session.isPlaying
        }
        .sheet(item: sheetBinding) { sheet in
            sheetContent(for: sheet)
        }
    }

    private var sheetBinding: Binding<LocalPlaybackSession.PlayerSheet?> {
        Binding(
            get: { session.presentedSheet },
            set: { newValue in
                if let newValue { session.openSheet(newValue) }
                else { session.openSheet(nil) }
            }
        )
    }

    @ViewBuilder
    private func sheetContent(for sheet: LocalPlaybackSession.PlayerSheet) -> some View {
        switch sheet {
        case .audio: AudioTracksSheetView(session: session)
        case .subtitle: SubtitleTracksSheetView(session: session)
        case .dualSubtitle: DualSubtitleSheetView(session: session)
        case .chapters: ChaptersBookmarksSheetView(session: session)
        case .playlist: PlaylistSheetView(session: session)
        case .sleep: SleepTimerSheetView(session: session)
        case .more: MoreToolsSheetView(session: session, canUseInterpolation: session.canUseInterpolationPlayer, onScreenshot: onCaptureScreenshot)
        case .aspect: AspectSheetView(session: session)
        case .speed: SpeedSheetView(session: session)
        case .delay: DelaySheetView(session: session)
        case .bookmarks: ChaptersBookmarksSheetView(session: session)
        case .details: MediaDetailsSheetView(session: session)
        }
    }

    private var accessibilityProbes: some View {
        ZStack(alignment: .topLeading) {
            Rectangle()
                .fill(Color.black.opacity(0.01))
                .frame(width: 2, height: 2)
                .accessibilityElement(children: .ignore)
                .accessibilityIdentifier("universal.statusProbe")
                .accessibilityLabel(session.statusProbeSummary)
            Rectangle()
                .fill(Color.black.opacity(0.01))
                .frame(width: 2, height: 2)
                .offset(y: 3)
                .accessibilityElement(children: .ignore)
                .accessibilityIdentifier("universal.cueProbe")
                .accessibilityLabel(session.cueProbeSummary)
            Rectangle()
                .fill(Color.black.opacity(0.01))
                .frame(width: 2, height: 2)
                .offset(y: 6)
                .accessibilityElement(children: .ignore)
                .accessibilityIdentifier("universal.ffmpegProbe")
                .accessibilityLabel(session.ffmpegBindingSummary)
        }
        .frame(width: 2, height: 10, alignment: .topLeading)
        .allowsHitTesting(false)
    }

    private var windowSafeAreaInsets: UIEdgeInsets {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        let window = scene?.windows.first(where: { $0.isKeyWindow }) ?? scene?.windows.first
        return window?.safeAreaInsets ?? .zero
    }

    private func topBar(horizontalInset: CGFloat, topInset: CGFloat) -> some View {
        HStack(spacing: 10) {
            Button {
                session.close()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(Color.black.opacity(0.45), in: Circle())
            }
            .accessibilityIdentifier("universal.close")
            .accessibilityLabel("关闭播放器")

            VStack(alignment: .leading, spacing: 1) {
                Text(session.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if session.playlist.count > 1 {
                    Text("\(session.currentIndex + 1) / \(session.playlist.count) 集 · 全能播放器")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.75))
                }
            }
            .layoutPriority(1)
            .accessibilityIdentifier("universal.titleLabel")

            Spacer(minLength: 4)

            Button {
                session.openSheet(.subtitle)
            } label: {
                topIcon("captions.bubble", active: session.activeSubtitleTrackID != nil)
            }
            .accessibilityIdentifier("universal.subtitleButton")
            .accessibilityLabel("字幕")

            Button {
                session.openSheet(.audio)
            } label: {
                topIcon("speaker.wave.2", active: false)
            }
            .accessibilityIdentifier("universal.audioButton")
            .accessibilityLabel("音轨")

            Button {
                session.togglePictureInPicture()
            } label: {
                topIcon(session.pipIsActive ? "pip.exit" : "pip.enter", active: session.pipIsActive)
            }
            .accessibilityIdentifier("universal.pip")
            .accessibilityLabel("画中画")
            .accessibilityValue(LocalPlaybackSession.supportsPiP ? "supported" : "unsupported")

            AirPlayRoutePickerRepresentable()
                .frame(width: 32, height: 32)

            Button {
                onToggleOrientation()
            } label: {
                topIcon("rectangle.portrait.rotate", active: false)
            }
            .accessibilityIdentifier("universal.rotate")
            .accessibilityLabel("旋转屏幕")
        }
        .padding(.horizontal, horizontalInset + 4)
        .padding(.top, topInset + 8)
        .padding(.bottom, 8)
        .background(
            LinearGradient(colors: [Color.black.opacity(0.78), Color.black.opacity(0)], startPoint: .top, endPoint: .bottom)
                .frame(height: topInset + 96)
                .allowsHitTesting(false),
            alignment: .top
        )
    }

    private func topIcon(_ name: String, active: Bool) -> some View {
        Image(systemName: name)
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(active ? Color.yellow : Color.white)
            .frame(width: 32, height: 32)
            .contentShape(Rectangle())
    }

    private func bottomBar(geo: GeometryProxy, isLandscape: Bool, horizontalInset: CGFloat, bottomInset: CGFloat) -> some View {
        let displayTime = session.isScrubbing ? session.scrubPreviewTime : session.currentTime
        return VStack(spacing: isLandscape ? 4 : 8) {
            if session.isScrubbing {
                scrubPreviewBubble(geoWidth: geo.size.width - horizontalInset * 2)
            }

            HStack(spacing: 8) {
                Button {
                    session.openSheet(.chapters)
                } label: {
                    chipLabel(session.currentChapterName != nil ? "章节：\(session.currentChapterName!)" : "章节/跳转", icon: "bookmark")
                }
                .accessibilityIdentifier("universal.chapterChip")

                Button {
                    session.openSheet(.aspect)
                } label: {
                    chipLabel("比例：\(session.aspect.title)", icon: "aspectratio")
                }
                .accessibilityIdentifier("universal.aspectChip")

                Button {
                    cycleRepeatQuick()
                } label: {
                    chipLabel(session.repeatMode.title, icon: session.repeatMode.symbol)
                }
                .accessibilityIdentifier("universal.repeatQuick")

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 2)

            HStack(spacing: 10) {
                Text(LocalPlaybackSession.formatClockPublic(displayTime))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white)
                    .frame(width: 50, alignment: .trailing)
                    .accessibilityIdentifier("universal.currentTime")
                    .accessibilityValue(String(format: "%.2f", session.currentTime))

                Slider(
                    value: Binding(
                        get: { session.isScrubbing ? session.scrubPreviewTime : session.currentTime },
                        set: { session.updateScrub(to: $0) }
                    ),
                    in: 0...max(session.duration, 1),
                    onEditingChanged: { editing in
                        if editing { session.beginScrub() } else { session.endScrub() }
                    }
                )
                .tint(.yellow)
                .accessibilityIdentifier("universal.seekSlider")

                Text(LocalPlaybackSession.formatClockPublic(session.duration))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 50, alignment: .leading)
                    .accessibilityIdentifier("universal.durationLabel")
            }

            HStack(spacing: 0) {
                Spacer(minLength: 0)
                transportButton(icon: "backward.end.fill", id: "universal.prevEpisode", label: "上一集", enabled: session.hasPreviousItem) {
                    session.playPrevious()
                }
                Spacer(minLength: 2)
                transportButton(icon: "gobackward.10", id: "universal.rewind", label: "快退 10 秒", enabled: true) {
                    session.skip(by: -session.config.doubleTapSeekSeconds)
                }
                Spacer(minLength: 2)
                Button {
                    session.togglePlayPause()
                } label: {
                    Image(systemName: session.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 28, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 50, height: 42)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("universal.playPause")
                .accessibilityLabel(session.isPlaying ? "暂停" : "播放")
                Spacer(minLength: 2)
                transportButton(icon: "goforward.10", id: "universal.forward", label: "快进 10 秒", enabled: true) {
                    session.skip(by: session.config.doubleTapSeekSeconds)
                }
                Spacer(minLength: 2)
                transportButton(icon: "forward.end.fill", id: "universal.nextEpisode", label: "下一集", enabled: session.hasNextItem) {
                    session.playNext()
                }
                Spacer(minLength: 4)

                Button {
                    session.openSheet(.speed)
                } label: {
                    Text(String(format: "%.1fx", session.rate))
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 42, height: 38)
                        .background(Color.white.opacity(0.16), in: Capsule())
                }
                .accessibilityIdentifier("universal.speedButton")
                .accessibilityLabel("播放速度")
                Spacer(minLength: 4)

                transportButton(icon: "lock.open", id: "universal.lock", label: "锁定屏幕", enabled: true) {
                    session.setLock(true)
                }
                Spacer(minLength: 4)
                transportButton(icon: "ellipsis.circle", id: "universal.more", label: "更多功能", enabled: true) {
                    session.openSheet(.more)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: 820)
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, horizontalInset)
        .padding(.bottom, max(8, bottomInset + (isLandscape ? 2 : 6)))
        .padding(.top, 8)
        .background(
            LinearGradient(colors: [Color.black.opacity(0), Color.black.opacity(0.85)], startPoint: .top, endPoint: .bottom)
                .allowsHitTesting(false)
        )
    }

    private func chipLabel(_ text: String, icon: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: 11))
            Text(text).font(.caption2).lineLimit(1)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.white.opacity(0.16), in: Capsule())
    }

    private func transportButton(icon: String, id: String, label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 38, height: 40)
                .contentShape(Rectangle())
        }
        .disabled(!enabled)
        .opacity(enabled ? 1.0 : 0.35)
        .accessibilityIdentifier(id)
        .accessibilityLabel(label)
    }

    private func cycleRepeatQuick() {
        let all = LocalRepeatMode.allCases
        if let idx = all.firstIndex(of: session.repeatMode) {
            let next = all[(idx + 1) % all.count]
            session.repeatMode = next
            session.pokeControls()
            session.showToast("循环模式：\(next.title)")
        }
    }

    private func scrubPreviewBubble(geoWidth: CGFloat) -> some View {
        let frac = session.duration > 0 ? session.scrubPreviewTime / session.duration : 0.5
        let maxOffset = max(0, geoWidth / 2 - 90)
        let offsetX = CGFloat(min(max(frac, 0), 1)) * maxOffset * 2 - maxOffset
        return HStack(spacing: 10) {
            Group {
                if let img = session.scrubPreviewImage {
                    Image(uiImage: img).resizable().scaledToFill()
                } else {
                    Color(white: 0.15)
                        .overlay(Image(systemName: "photo").foregroundStyle(.gray))
                }
            }
            .frame(width: 124, height: 70)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 4) {
                Text(LocalPlaybackSession.formatClockPublic(session.scrubPreviewTime))
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(.white)
                let diff = session.scrubPreviewTime - session.currentTime
                Text("拖动定位画面").font(.caption2).foregroundStyle(.gray)
                Text(diff >= 0 ? String(format: "+%.1fs", diff) : String(format: "%.1fs", diff))
                    .font(.caption.monospacedDigit()).foregroundStyle(.yellow)
            }
        }
        .padding(8)
        .background(Color.black.opacity(0.9), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.2)))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("universal.scrubPreview")
        .offset(x: max(-maxOffset, min(maxOffset, offsetX)))
        .allowsHitTesting(false)
    }

    private func unlockOverlay(in geo: GeometryProxy) -> some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                Button {
                    session.setLock(false)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "lock.fill")
                        Text("解锁").font(.headline)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)
                    .background(Color.black.opacity(0.72), in: Capsule())
                    .overlay(Capsule().stroke(Color.yellow.opacity(0.8), lineWidth: 1.5))
                }
                .accessibilityIdentifier("universal.unlock")
                .accessibilityLabel("解锁屏幕")
                .padding(.trailing, 28 + windowSafeAreaInsets.right)
                .padding(.bottom, 32 + windowSafeAreaInsets.bottom)
            }
        }
    }

    private func statsOverlay(horizontalInset: CGFloat, topInset: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("\(session.mediaDetails.videoCodec ?? "VIDEO") · \(session.videoSizeText.isEmpty ? "—" : session.videoSizeText)\(session.mediaDetails.frameRate.map { String(format: " · %.0ffps", $0) } ?? "")")
            Text(String(format: "进度 %.1f / %.1f 秒 · %.2fx", session.currentTime, session.duration, session.rate))
            Text("音轨 \(session.audioTracks.count) · 字幕 \(session.subtitleTracks.count) · 章节 \(session.chapters.count)")
            Text(session.ffmpegBindingHealthy ? "FFmpeg 隔离自检：通过" : "FFmpeg 自检：检测中")
                .foregroundStyle(session.ffmpegBindingHealthy ? .green : .yellow)
        }
        .font(.system(size: 11, weight: .medium, design: .monospaced))
        .foregroundStyle(.white)
        .padding(10)
        .background(Color.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 10))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, horizontalInset)
        .padding(.top, topInset)
        .allowsHitTesting(false)
        .accessibilityIdentifier("universal.statsOverlay")
    }

    private func hudLayer(in geo: GeometryProxy, safe: UIEdgeInsets) -> some View {
        ZStack {
            if let toast = session.toastMessage {
                Text(toast)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color.black.opacity(0.85), in: Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.15)))
                    .position(x: geo.size.width / 2, y: max(54, safe.top + 58))
                    .accessibilityIdentifier("universal.toast")
            }
            if let hud = session.gestureHUDText {
                Text(hud)
                    .font(.title2.weight(.bold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 14)
                    .background(Color.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 14))
                    .position(x: geo.size.width / 2, y: geo.size.height * 0.4)
                    .accessibilityIdentifier("universal.gestureHUD")
            }
            if !session.controlsVisible, let sleep = session.sleepRemainingText, !session.isLocked {
                VStack {
                    HStack {
                        Label(sleep, systemImage: "moon.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.black.opacity(0.65), in: Capsule())
                            .padding(.leading, 16)
                            .padding(.top, max(16, safe.top + 8))
                        Spacer()
                    }
                    Spacer()
                }
                .allowsHitTesting(false)
            }
            if let err = session.loadErrorMessage, case .error = session.phase {
                VStack(spacing: 14) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.largeTitle).foregroundStyle(.yellow)
                    Text("无法播放此视频").font(.headline).foregroundStyle(.white)
                    Text(err).font(.caption).foregroundStyle(.white.opacity(0.8)).multilineTextAlignment(.center)
                    HStack(spacing: 16) {
                        Button("重试") {
                            Task { await sessionRetry(session) }
                        }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("universal.retry")
                        Button("关闭") { session.close() }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("universal.errorClose")
                    }
                }
                .padding(24)
                .background(Color.black.opacity(0.88), in: RoundedRectangle(cornerRadius: 18))
                .padding(24)
            }
        }
        .allowsHitTesting(session.loadErrorMessage != nil && session.phase.isError)
    }

    private func sessionRetry(_ s: LocalPlaybackSession) async {
        s.clearLoadError()
        s.restartCurrentItem()
    }
}

private extension LocalPlaybackPhase {
    var isError: Bool {
        if case .error = self { return true }
        return false
    }
}

extension LocalPlaybackSession {
    public var canUseInterpolationPlayer: Bool {
        let ext = currentURL.pathExtension.lowercased()
        return ["mp4", "m4v", "mov"].contains(ext) && callbacks.onSwitchToInterpolation != nil
    }
}
