import Foundation
import UIKit
import AVFoundation
import MediaPlayer
import CoreText
import AetherEngine

@MainActor
public final class LocalPlaybackSession: ObservableObject {
    public private(set) var engine: AetherEngine?
    private var pipSession: PictureInPictureSession?
    public var config: LocalPlaybackConfiguration
    public var callbacks: LocalPlayerCallbacks

    @Published public private(set) var phase: LocalPlaybackPhase = .idle
    @Published public private(set) var currentTime: Double = 0
    @Published public private(set) var duration: Double = 0
    @Published public private(set) var isPlaying: Bool = false
    @Published public private(set) var rate: Double = 1.0
    @Published public private(set) var volume: Double = 1.0
    @Published public private(set) var isMuted: Bool = false
    @Published public private(set) var aspect: LocalAspectMode
    @Published public var zoomScale: CGFloat = 1.0
    @Published public var zoomOffset: CGSize = .zero

    @Published public private(set) var currentURL: URL
    @Published public private(set) var title: String
    @Published public private(set) var playlist: [LocalPlaylistItem]
    @Published public private(set) var currentIndex: Int = 0
    @Published public private(set) var hasNextItem: Bool = false
    @Published public private(set) var hasPreviousItem: Bool = false

    @Published public private(set) var audioTracks: [LocalTrack] = []
    @Published public private(set) var subtitleTracks: [LocalTrack] = []
    @Published public private(set) var activeAudioTrackID: Int?
    @Published public private(set) var activeSubtitleTrackID: Int?
    @Published public private(set) var activeSecondarySubtitleTrackID: Int?
    @Published public private(set) var secondaryExternalName: String?
    @Published public private(set) var secondaryExternalURL: URL?
    @Published public private(set) var externalSubtitles: [LocalExternalSubtitle] = []
    @Published public private(set) var chapters: [LocalChapter] = []

    @Published public private(set) var subtitleDelay: Double = 0
    @Published public private(set) var audioDelay: Double = 0
    @Published public var subtitleFontScale: Double {
        didSet { UserDefaults.standard.set(subtitleFontScale, forKey: "player.subtitleFontScale") }
    }
    @Published public private(set) var primaryOverlay: [LocalOverlayCue] = []
    @Published public private(set) var secondaryOverlay: [LocalOverlayCue] = []
    @Published public private(set) var fontFamilyMap: [String: String] = [:]

    @Published public var repeatMode: LocalRepeatMode
    @Published public var autoPlayNext: Bool
    @Published public var backgroundPlayback: Bool
    @Published public private(set) var sleepDeadline: Date?
    @Published public private(set) var sleepAfterCurrentEpisode: Bool = false
    @Published public private(set) var sleepRemainingText: String?
    @Published public private(set) var abStart: Double?
    @Published public private(set) var abEnd: Double?

    @Published public var controlsVisible: Bool = true
    @Published public var isLocked: Bool = false
    @Published public var statsVisible: Bool = false
    @Published public private(set) var pipIsPossible: Bool = false
    @Published public private(set) var pipIsActive: Bool = false
    @Published public var toastMessage: String?
    @Published public var gestureHUDText: String?
    @Published public private(set) var isScrubbing: Bool = false
    @Published public private(set) var scrubPreviewTime: Double = 0
    @Published public private(set) var scrubPreviewImage: UIImage?
    @Published public private(set) var presentedSheet: PlayerSheet?

    @Published public private(set) var mediaDetails = LocalMediaDetails()
    @Published public private(set) var videoSizeText: String = ""
    @Published public private(set) var bookmarks: [LocalBookmark] = []
    @Published public private(set) var ffmpegBindingSummary: String = ""
    @Published public private(set) var ffmpegBindingHealthy: Bool = false
    @Published public private(set) var loadErrorMessage: String?

    public enum PlayerSheet: String, Identifiable {
        case audio, subtitle, dualSubtitle, chapters, playlist, sleep, more, aspect, speed, delay, bookmarks, details
        public var id: String { rawValue }
    }

    private var timer: Timer?
    private var controlsHideTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var hudTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    private var loadGeneration: Int = 0
    private var hasHandledEnd: Bool = false
    private var lastPeriodicSave: Date = .distantPast
    private var lastVolumeBeforeMute: Double = 1.0
    private var wasPlayingBeforeScrub = false
    private var scrubStartBaseTime: Double = 0
    private var rateBeforeBoost: Double = 1.0
    private var isBoosting = false
    private var manualExternalByItem: [String: [LocalExternalSubtitle]] = [:]
    private var dismissedExternalByItem: [String: Set<String>] = [:]
    private var selectedExternalPathsByItem: [String: String] = [:]
    private var explicitOffSubtitleByItem: Set<String> = []
    private var isABSeeking = false
    private var isStarted = false
    private var handoff: LocalPlayerHandoffState?
    private var didShowLaunchNotice = false
    private var resumeAfterBackground = false
    private var previewRequestSerial = 0
    private var frameExtractor: FrameExtractor?
    private var frameExtractorURL: URL?
    private let bookmarkStore = LocalBookmarkStore()

    private var externalBase: Int { AetherEngine.externalSubtitleTrackIDBase }

    @MainActor private(set) static var activeSessionCount = 0
    public static var hasActiveSession: Bool { activeSessionCount > 0 }

    public init(configuration: LocalPlaybackConfiguration, callbacks: LocalPlayerCallbacks) {
        self.config = configuration
        LocalPlaybackSession.activeSessionCount += 1
        self.callbacks = callbacks
        self.currentURL = configuration.url
        self.title = configuration.title
        self.playlist = configuration.playlist
        self.repeatMode = configuration.repeatMode
        self.autoPlayNext = configuration.autoPlayNext
        self.backgroundPlayback = configuration.backgroundPlayback
        self.aspect = configuration.aspectMode
        let storedScale = UserDefaults.standard.object(forKey: "player.subtitleFontScale") as? Double ?? 0
        self.subtitleFontScale = storedScale > 0.2 && storedScale < 3.0 ? storedScale : configuration.subtitleFontScale

        LocalEngineDiagnostics.install()
        let binding = LocalEngineDiagnostics.symbolImageReport()
        let verdictOK = LocalEngineDiagnostics.isFFmpegVerdictHealthy()
        self.ffmpegBindingHealthy = verdictOK
        self.ffmpegBindingSummary = (verdictOK ? "FFMPEG_OK " : "FFMPEG_PENDING ") + LocalEngineDiagnostics.ffmpegVerdictLine() + " | " + binding.detail
        do {
            let e = try AetherEngine()
            self.engine = e
            bindEngine(e)
        } catch {
            self.phase = .error(error.localizedDescription)
            self.loadErrorMessage = "引擎初始化失败：\(error.localizedDescription)"
        }
    }

    private func bindEngine(_ e: AetherEngine) {
        e.nativeAudioSessionActivationEnabled = true
        e.ownsVideoNowPlayingSession = true
        e.ownsVideoNowPlayingCommands = true
        e.ownsSoftwareNowPlaying = true
        e.ownsAudioNowPlaying = true
        e.backgroundPlaybackEnabled = config.backgroundPlayback
    }

    public func start() {
        guard !isStarted, let e = engine else { return }
        isStarted = true
        if let h = config.initialHandoff {
            handoff = h
            rate = min(2.0, max(0.25, h.rate.isFinite ? h.rate : 1.0))
            volume = min(1.0, max(0.0, h.volume.isFinite ? h.volume : 1.0))
            isMuted = h.isMuted
            aspect = h.aspectMode
            zoomScale = h.zoomScale > 0.2 ? min(4, h.zoomScale) : 1
            zoomOffset = h.zoomOffset
            subtitleDelay = h.subtitleDelay.isFinite ? h.subtitleDelay : 0
            if h.subtitleFontScale > 0.2 && h.subtitleFontScale < 3 { subtitleFontScale = h.subtitleFontScale }
        }
        let pip = PictureInPictureSession(engine: e)
        pip.canStartAutomaticallyFromInline = false
        pip.onRestoreUserInterface = { completion in completion(true) }
        self.pipSession = pip

        if let idx = playlist.firstIndex(where: { $0.url.standardizedFileURL.path == currentURL.standardizedFileURL.path }) {
            currentIndex = idx
        } else if let first = playlist.first {
            currentURL = first.url
            title = first.title
            currentIndex = 0
        }
        refreshPlaylistFlags()

        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        startObservingLifecycle()
        var startPos = config.forceRestart ? 0 : (config.initialStartPosition ?? handoff?.time ?? 0)
        if let h = handoff, h.duration > 0, startPos > 0, startPos >= h.duration - 0.5 {
            startPos = 0
        }
        Task { await loadCurrentItem(startPosition: startPos, autoplay: true) }
    }

    private func startObservingLifecycle() {
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(onEnteredBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(onWillEnterForeground), name: UIApplication.willEnterForegroundNotification, object: nil)
        center.addObserver(self, selector: #selector(onAudioInterrupted), name: AVAudioSession.interruptionNotification, object: nil)
        center.addObserver(self, selector: #selector(onExternalSubtitleOpenedNotification(_:)), name: .mediaKitExternalSubtitleOpened, object: nil)
    }

    @objc private nonisolated func onExternalSubtitleOpenedNotification(_ note: Notification) {
        guard let url = note.userInfo?["url"] as? URL else { return }
        Task { @MainActor [weak self] in
            await self?.addExternalSubtitle(from: url)
        }
    }


    @objc private nonisolated func onEnteredBackground() {
        Task { @MainActor in self.handleEnteredBackground() }
    }

    @objc private nonisolated func onWillEnterForeground() {
        Task { @MainActor in
            if self.resumeAfterBackground, !self.pipIsActive {
                self.resumeAfterBackground = false
                self.engine?.play()
            }
        }
    }

    @objc private nonisolated func onAudioInterrupted(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let typeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }
        Task { @MainActor in
            if type == .began {
                self.resumeAfterBackground = self.isPlaying
            } else if type == .ended {
                if let optValue = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt,
                   AVAudioSession.InterruptionOptions(rawValue: optValue).contains(.shouldResume) {
                    self.engine?.play()
                }
            }
        }
    }

    private func handleEnteredBackground() {
        saveProgressNow()
        if !pipIsActive {
            if !backgroundPlayback {
                resumeAfterBackground = isPlaying
                engine?.pause()
            }
        }
    }

    deinit {
        MainActor.assumeIsolated { LocalPlaybackSession.activeSessionCount = max(0, LocalPlaybackSession.activeSessionCount - 1) }
        NotificationCenter.default.removeObserver(self)
        timer?.invalidate()
        controlsHideTask?.cancel()
        toastTask?.cancel()
        hudTask?.cancel()
    }

    public func attachSurfaceIfNeeded() {
        guard let e = engine else { return }
        if pipSession == nil {
            let pip = PictureInPictureSession(engine: e)
            pip.canStartAutomaticallyFromInline = false
            pip.onRestoreUserInterface = { completion in completion(true) }
            pipSession = pip
        }
    }

    // MARK: - Loading and item selection

    nonisolated static func resumeStartPosition(saved: LocalSavedProgress?, override: Double?, resumeEnabled: Bool, forceRestart: Bool) -> Double {
        if forceRestart { return 0 }
        if let override, override.isFinite { return max(0, override) }
        guard resumeEnabled, let saved else { return 0 }
        let pos = max(0, saved.position)
        guard pos >= 5 else { return 0 }
        if saved.duration > 0 && saved.duration - pos <= 15 { return 0 }
        return pos
    }

    private func rebuildExternalSubtitles(for itemURL: URL) -> [LocalExternalSubtitle] {
        let key = itemURL.standardizedFileURL.path
        let dismissed = dismissedExternalByItem[key] ?? []
        var list: [LocalExternalSubtitle] = []
        var seen = Set<String>()
        let hostList = callbacks.provideExternalSubtitles?(itemURL) ?? []
        for ext in hostList + (manualExternalByItem[key] ?? []) {
            let p = ext.url.standardizedFileURL.path
            if dismissed.contains(p) || seen.contains(p) { continue }
            seen.insert(p)
            list.append(ext)
        }
        return list
    }

    private func loadCurrentItem(
        startPosition: Double? = nil,
        autoplay: Bool = true,
        specificExternalURL: URL? = nil,
        keepAudio: Bool = false
    ) async {
        guard let e = engine else { return }
        loadGeneration &+= 1
        let myGen = loadGeneration
        hasHandledEnd = false
        loadErrorMessage = nil

        let itemURL = currentURL
        let itemKey = itemURL.standardizedFileURL.path
        title = playlist.first(where: { $0.url.standardizedFileURL.path == itemKey })?.title
            ?? itemURL.deletingPathExtension().lastPathComponent
        phase = .loading
        controlsVisible = true

        let previousAudioID = activeAudioTrackID
        let saved = callbacks.loadSavedProgress?(itemURL)
        var start = Self.resumeStartPosition(saved: saved, override: startPosition, resumeEnabled: config.resumePlayback, forceRestart: config.forceRestart)
        let activeHandoff: LocalPlayerHandoffState? = {
            guard let h = handoff,
                  itemURL.standardizedFileURL.path == config.url.standardizedFileURL.path else { return nil }
            return h
        }()
        if let h = activeHandoff, h.duration > 0, start > 0, start >= h.duration - 0.5 {
            // 交接时原片已播到片尾：直接从头开始，避免把接近终点的位置交给引擎后停在 loading。
            start = 0
        }

        externalSubtitles = rebuildExternalSubtitles(for: itemURL)
        var extList = externalSubtitles
        let preDesiredPath = specificExternalURL.map { $0.standardizedFileURL.path }
            ?? activeHandoff?.externalSubtitleURL?.standardizedFileURL.path
            ?? saved?.externalSubtitleURL.map { $0.standardizedFileURL.path }
        if let dp = preDesiredPath,
           !extList.contains(where: { $0.url.standardizedFileURL.path == dp }),
           FileManager.default.fileExists(atPath: dp) {
            extList.append(LocalExternalSubtitle(url: URL(fileURLWithPath: dp)))
            externalSubtitles = extList
        }

        var initialSubtitleID: Int? = nil
        var preferredSubtitleLangs: [String] = []
        var postLoadSelect: Int? = nil
        var postLoadClear = false
        var chosenExternalIndex: Int? = nil

        let desiredExternalPath = specificExternalURL.map { $0.standardizedFileURL.path }
            ?? (activeHandoff?.externalSubtitleURL?.standardizedFileURL.path)
            ?? (saved?.externalSubtitleURL.map { $0.standardizedFileURL.path })
            ?? (selectedExternalPathsByItem[itemKey])
        let handoffWantsOff = activeHandoff?.subtitleIsOff == true
        let handoffEmbedded = activeHandoff?.embeddedSubtitleLanguage != nil
            || activeHandoff?.embeddedSubtitleName != nil

        if desiredExternalPath == nil && (explicitOffSubtitleByItem.contains(itemKey) || handoffWantsOff || (saved?.subtitleTrackID == -1 && specificExternalURL == nil)) {
            postLoadClear = true
            preferredSubtitleLangs = []
        } else if let desiredPath = desiredExternalPath,
                  let idx = extList.firstIndex(where: { $0.url.standardizedFileURL.path == desiredPath }) {
            let targetID = externalBase + idx
            initialSubtitleID = targetID
            postLoadSelect = targetID
            chosenExternalIndex = idx
            preferredSubtitleLangs = []
        } else if activeHandoff != nil && (handoffWantsOff || handoffEmbedded) {
            // Explicit handoff state wins over "prefer external" auto rules; embedded track is resolved after load.
            preferredSubtitleLangs = []
        } else if let savedSub = saved?.subtitleTrackID, savedSub >= 0, savedSub < externalBase, specificExternalURL == nil, selectedExternalPathsByItem[itemKey] == nil {
            initialSubtitleID = savedSub
            postLoadSelect = savedSub
            preferredSubtitleLangs = []
        } else if config.autoLoadExternalSubtitles, config.preferExternalSubtitles, let firstIdx = extList.indices.first, saved?.subtitleTrackID == nil || config.preferExternalSubtitles {
            initialSubtitleID = externalBase + firstIdx
            postLoadSelect = externalBase + firstIdx
            chosenExternalIndex = firstIdx
            preferredSubtitleLangs = []
        } else {
            preferredSubtitleLangs = config.preferredSubtitleLanguage.isEmpty ? [] : [config.preferredSubtitleLanguage]
        }

        let audioIndex: Int32?
        if keepAudio, let pid = previousAudioID { audioIndex = Int32(pid) }
        else if let savedAudio = saved?.audioTrackID { audioIndex = Int32(savedAudio) }
        else { audioIndex = nil }

        e.nativeAudioSessionActivationEnabled = true
        e.ownsVideoNowPlayingSession = true
        e.ownsVideoNowPlayingCommands = true
        e.ownsSoftwareNowPlaying = true
        e.ownsAudioNowPlaying = true
        e.backgroundPlaybackEnabled = backgroundPlayback

        var opts = LoadOptions()
        opts.autoplay = autoplay
        opts.prepareNativeSubtitles = true
        opts.generatesBackgroundScrubPreviews = false
        opts.externalSubtitles = extList.enumerated().map { offset, item in
            ExternalSubtitleTrack(
                url: item.url,
                name: item.label,
                language: item.languageCode,
                isDefault: offset == chosenExternalIndex
            )
        }
        opts.initialSubtitleTrackID = initialSubtitleID
        opts.preferredSubtitleLanguages = preferredSubtitleLangs
        opts.audioDelaySeconds = audioDelay

        do {
            let probe = try await e.load(
                url: itemURL,
                startPosition: start > 0.05 ? start : nil,
                options: opts,
                audioSourceStreamIndex: audioIndex
            )
            guard myGen == loadGeneration else { return }

            rate = Double(rate).clamped(to: 0.25...2.0)
            e.setRate(Float(rate))
            e.volume = Float(isMuted ? 0 : volume)
            applyAspect()
            e.setSoftwareSubtitleDelay(subtitleDelay)
            e.setAudioDelay(audioDelay)

            let loadedDuration = e.duration > 0 ? e.duration : (probe?.durationSeconds ?? 0)
            if start > 0.05, loadedDuration > 0, start >= loadedDuration - 0.1 {
                // AetherEngine treats end-of-media as terminal and parks in `.loading` when asked to start
                // at/after the end. Restart cleanly from the beginning on a fresh turn of the run loop so the
                // failed load has completely unwound before the engine is asked to load again.
                loadGeneration &+= 1
                Task { [weak self] in
                    await Task.yield()
                    await self?.loadCurrentItem(startPosition: 0, autoplay: autoplay, keepAudio: keepAudio)
                }
                return
            }
            duration = loadedDuration
            currentTime = e.currentTime
            let w = Int(probe?.videoWidth ?? 0)
            let h = Int(probe?.videoHeight ?? 0)
            if w > 0 && h > 0 {
                videoSizeText = "\(w)x\(h)"
            }

            syncTracksAndChapters(from: e)

            if postLoadClear {
                e.clearSubtitle()
                activeSubtitleTrackID = nil
            } else if let target = postLoadSelect {
                if e.activeSubtitleTrackIndex != target {
                    e.selectSubtitleTrack(index: target)
                }
                activeSubtitleTrackID = e.activeSubtitleTrackIndex ?? target
            } else if let h = activeHandoff, !handoffWantsOff, desiredExternalPath == nil,
                      let matched = Self.matchTrack(in: e.subtitleTracks.filter { !$0.isExternal },
                                                    name: h.embeddedSubtitleName,
                                                    language: h.embeddedSubtitleLanguage) {
                if e.activeSubtitleTrackIndex != matched.id { e.selectSubtitleTrack(index: matched.id) }
                activeSubtitleTrackID = matched.id
            } else {
                // Choose a sensible embedded subtitle when no explicit selection was provided.
                if let best = bestEmbeddedSubtitleID(from: e.subtitleTracks, preferredLanguage: config.preferredSubtitleLanguage) {
                    if e.activeSubtitleTrackIndex != best { e.selectSubtitleTrack(index: best) }
                    activeSubtitleTrackID = best
                } else {
                    activeSubtitleTrackID = e.activeSubtitleTrackIndex
                }
            }

            if let h = activeHandoff,
               let matched = Self.matchTrack(in: e.audioTracks, name: h.audioTrackName, language: h.audioTrackLanguage),
               e.activeAudioTrackIndex != matched.id {
                e.selectAudioTrack(index: matched.id)
                activeAudioTrackID = matched.id
            }
            if let savedAudio = saved?.audioTrackID, activeHandoff == nil,
               e.audioTracks.contains(where: { $0.id == savedAudio }), e.activeAudioTrackIndex != savedAudio {
                e.selectAudioTrack(index: savedAudio)
                activeAudioTrackID = savedAudio
            }
            if let sec = activeHandoff?.secondaryExternalSubtitleURL,
               FileManager.default.fileExists(atPath: sec.path) {
                e.selectSecondarySidecarSubtitle(url: sec)
                secondaryExternalURL = sec
                secondaryExternalName = sec.deletingPathExtension().lastPathComponent
            } else if let sec = secondaryExternalURL, FileManager.default.fileExists(atPath: sec.path),
                      activeHandoff == nil {
                // keep per-item state untouched when switching episodes
            }

            refreshOverlayNow(from: e)
            updateNowPlaying()
            refreshBookmarks()
            startFrameExtractorIfNeeded(for: itemURL)
            Task { [weak self] in await self?.refreshDetails(url: itemURL, fallbackProbe: probe) }
            registerFontsIfNeeded(e.fontAttachments)
            if let pendingPath = UserDefaults.standard.string(forKey: "player.pendingOpenedSubtitlePath"), !pendingPath.isEmpty {
                UserDefaults.standard.removeObject(forKey: "player.pendingOpenedSubtitlePath")
                if FileManager.default.fileExists(atPath: pendingPath) {
                    Task { [weak self] in await self?.addExternalSubtitle(from: URL(fileURLWithPath: pendingPath)) }
                }
            }
            if !didShowLaunchNotice, let notice = config.launchNotice, !notice.isEmpty {
                didShowLaunchNotice = true
                toast(notice, duration: 4.5)
            }
            pokeControls()
            saveProgressNow()
        } catch is CancellationError {
            guard myGen == loadGeneration else { return }
        } catch {
            guard myGen == loadGeneration else { return }
            loadErrorMessage = error.localizedDescription
            phase = .error(error.localizedDescription)
            isPlaying = false
        }
    }

    private func refreshDetails(url: URL, fallbackProbe: SourceProbe?) async {
        var details = await LocalMediaProbe.probe(url: url)
        if let p = fallbackProbe {
            details.duration = details.duration > 0 ? details.duration : p.durationSeconds
            if details.width == 0 { details.width = Int(p.videoWidth) }
            if details.height == 0 { details.height = Int(p.videoHeight) }
            if details.videoCodec == nil { details.videoCodec = p.videoCodecName?.uppercased() }
            if details.containerFormat == nil { details.containerFormat = p.containerFormat }
        }
        guard url.standardizedFileURL.path == currentURL.standardizedFileURL.path else { return }
        mediaDetails = details
        if details.width > 0 && details.height > 0 {
            videoSizeText = "\(details.width)x\(details.height)"
        }
        if duration <= 0, details.duration > 0 { duration = details.duration }
    }

    private func registerFontsIfNeeded(_ attachments: [FontAttachment]) {
        guard !attachments.isEmpty else { return }
        let payloads: [(String, Data)] = attachments.map { ($0.filename, $0.data) }
        Task.detached(priority: .utility) {
            let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
                .appendingPathComponent("LocalPlayerFonts", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var map: [String: String] = [:]
            for (filename, data) in payloads {
                let url = dir.appendingPathComponent("\(abs(filename.hashValue))-\(filename)")
                if !FileManager.default.fileExists(atPath: url.path) {
                    try? data.write(to: url, options: .atomic)
                }
                var err: Unmanaged<CFError>?
                CTFontManagerRegisterFontsForURL(url as CFURL, .process, &err)
                if let descs = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor] {
                    for desc in descs {
                        if let ps = CTFontDescriptorCopyAttribute(desc, kCTFontNameAttribute) as? String {
                            let stem = (filename as NSString).deletingPathExtension.lowercased()
                            map[stem.replacingOccurrences(of: " ", with: "")] = ps
                            map[ps.lowercased().replacingOccurrences(of: " ", with: "")] = ps
                            if let family = CTFontDescriptorCopyAttribute(desc, kCTFontFamilyNameAttribute) as? String {
                                map[family.lowercased().replacingOccurrences(of: " ", with: "")] = ps
                            }
                        }
                    }
                }
            }
            await MainActor.run { [map] in self.fontFamilyMap.merge(map) { _, new in new } }
        }
    }

    private func startFrameExtractorIfNeeded(for url: URL) {
        frameExtractor = FrameExtractor(url: url)
        frameExtractorURL = url
    }

    // MARK: - Periodic tick

    private func tick() {
        guard let e = engine else { return }
        if e.duration > 0, abs(e.duration - duration) > 0.0005 { duration = e.duration }
        if !isScrubbing {
            let t = max(0, e.currentTime)
            if abs(t - currentTime) > 0.0005 {
                // While playing, publish the playhead at 4 Hz: every @Published tick invalidates
                // the whole SwiftUI player screen, and 10 Hz starved the simulator UI and taps.
                let now = Date().timeIntervalSinceReferenceDate
                if phase != .playing || now - lastTimePublish >= 0.25 {
                    currentTime = t
                    lastTimePublish = now
                }
            }
        }
        switch e.state {
        case .idle:
            if phase != .loading && phase != .idle { phase = .idle }
        case .loading:
            if phase != .loading { phase = .loading }
        case .playing:
            if phase != .playing { phase = .playing }
            if !isPlaying { isPlaying = true }
            if hasHandledEnd { hasHandledEnd = false }
        case .paused:
            if phase != .paused { phase = .paused }
            if isPlaying { isPlaying = false }
        case .seeking:
            if phase != .loading && phase != .seeking { phase = .seeking }
        case .ended:
            // A reload/replay is in flight (e.g. repeat-single restart); the old session stays
            // `.ended` until e.load() swaps it, so don't re-enter end handling.
            if phase == .loading { break }
            if phase != .ended { phase = .ended }
            if isPlaying { isPlaying = false }
            if !hasHandledEnd {
                hasHandledEnd = true
                handleReachedEnd()
            }
        case .error(let message):
            let newPhase = LocalPlaybackPhase.error(message)
            if phase != newPhase { phase = newPhase }
            if isPlaying { isPlaying = false }
            if loadErrorMessage == nil { loadErrorMessage = message }
        @unknown default:
            break
        }

        let newAudioID = e.activeAudioTrackIndex
        if activeAudioTrackID != newAudioID { activeAudioTrackID = newAudioID }
        let newSubID = e.activeSubtitleTrackIndex
        if activeSubtitleTrackID != newSubID { activeSubtitleTrackID = newSubID }
        let newSub2ID = e.activeSecondarySubtitleTrackIndex
        if activeSecondarySubtitleTrackID != newSub2ID { activeSecondarySubtitleTrackID = newSub2ID }
        let newPipPossible = pipSession?.isPossible ?? false
        if pipIsPossible != newPipPossible { pipIsPossible = newPipPossible }
        let newPipActive = pipSession?.isActive ?? false
        if pipIsActive != newPipActive { pipIsActive = newPipActive }

        if Int(currentTime * 2) != Int(Date().timeIntervalSince1970 * 2) || phase == .playing {
            syncTracksAndChapters(from: e)
        }
        refreshOverlayNow(from: e)
        updateSleepTimer()
        enforceABLoop()

        if isPlaying, Date().timeIntervalSince(lastPeriodicSave) >= 3 {
            lastPeriodicSave = Date()
            saveProgressNow()
        }
        tickCounter &+= 1
        if tickCounter % 20 == 1 || ffmpegBindingSummary.contains("PENDING") {
            let b = LocalEngineDiagnostics.symbolImageReport()
            let verdictOK = LocalEngineDiagnostics.isFFmpegVerdictHealthy()
            if ffmpegBindingHealthy != verdictOK { ffmpegBindingHealthy = verdictOK }
            let verdict = LocalEngineDiagnostics.ffmpegVerdictLine()
            let summary = (verdictOK ? "FFMPEG_OK " : "FFMPEG_BAD ") + (verdict.isEmpty ? "等待引擎自检…" : verdict) + " | " + b.detail
            if ffmpegBindingSummary != summary { ffmpegBindingSummary = summary }
        }
    }

    private var tickCounter = 0
    private var lastTimePublish: TimeInterval = 0

    private func syncTracksAndChapters(from e: AetherEngine) {
        let newAudio = e.audioTracks.map(Self.makeTrack)
        if newAudio != audioTracks { audioTracks = newAudio }
        let newSubs = e.subtitleTracks.map(Self.makeTrack)
        if newSubs != subtitleTracks { subtitleTracks = newSubs }
        let newChapters = e.mediaChapters.map { LocalChapter(id: $0.id, name: $0.name, startSeconds: $0.startSeconds) }
        if newChapters != chapters { chapters = newChapters }
        refreshPlaylistFlags()
    }

    nonisolated private static func languageMatches(_ a: String?, _ b: String?) -> Bool {
        guard let x = a?.lowercased(), let y = b?.lowercased(), !x.isEmpty, !y.isEmpty else { return false }
        if x == y { return true }
        let norm: (String) -> String = { code in
            switch code.prefix(2) {
            case "ja": return "jpn"
            case "zh": return "chi"
            case "en": return "eng"
            case "ko": return "kor"
            case "fr": return "fra"
            case "de": return "ger"
            case "es": return "spa"
            case "ru": return "rus"
            default: return code
            }
        }
        return norm(x) == norm(y)
    }

    nonisolated private static func matchTrack<T>(in tracks: [T], name: String?, language: String?,
                                                  id: (T) -> Int, trackName: (T) -> String,
                                                  trackLanguage: (T) -> String?) -> T? {
        if let language, let hit = tracks.first(where: { languageMatches(trackLanguage($0), language) }) {
            if let name, let named = tracks.first(where: { languageMatches(trackLanguage($0), language) && trackName($0) == name }) {
                return named
            }
            return hit
        }
        return nil
    }

    nonisolated private static func matchTrack(in tracks: [TrackInfo], name: String?, language: String?) -> TrackInfo? {
        Self.matchTrack(in: tracks, name: name, language: language, id: { $0.id }, trackName: { $0.name }, trackLanguage: { $0.language })
    }

    nonisolated private static func makeTrack(_ t: TrackInfo) -> LocalTrack {
        let lowCodec = t.codec.lowercased()
        let bitmap = lowCodec.contains("pg") && lowCodec.contains("sub") || lowCodec.contains("dvd") || lowCodec.contains("dvb") || lowCodec.contains("xsub") || lowCodec.contains("hdmv")
        return LocalTrack(
            id: t.id,
            name: t.name,
            codec: t.codec,
            language: t.language,
            channels: t.channels,
            isDefault: t.isDefault,
            isForced: t.isForced,
            isExternal: t.isExternal,
            isBitmap: bitmap,
            isAtmos: t.isAtmos
        )
    }

    private func bestEmbeddedSubtitleID(from tracks: [TrackInfo], preferredLanguage: String) -> Int? {
        let embedded = tracks.filter { !$0.isExternal }
        guard !embedded.isEmpty else { return nil }
        let pref = preferredLanguage.lowercased()
        let zhAliases = ["zh", "chi", "zho", "cmn"]
        if !pref.isEmpty {
            if let hit = embedded.first(where: {
                let lang = ($0.language ?? "").lowercased()
                if pref == "zh" { return zhAliases.contains(lang) || $0.name.contains("中文") || $0.name.lowercased().contains("chs") }
                return lang == pref || lang.hasPrefix(pref)
            }) { return hit.id }
        }
        if let def = embedded.first(where: { $0.isDefault }) { return def.id }
        return embedded.first?.id
    }

    // MARK: - Subtitle overlay model

    private func refreshOverlayNow(from e: AetherEngine) {
        let tRef = e.sourceTime - subtitleDelay
        let newPrimary = makeOverlayCues(e.subtitleCues, tRef: tRef, prefix: "p")
        if !Self.sameOverlay(newPrimary, primaryOverlay) { primaryOverlay = newPrimary }
        let newSecondary = makeOverlayCues(e.secondarySubtitleCues, tRef: tRef, prefix: "s")
        if !Self.sameOverlay(newSecondary, secondaryOverlay) { secondaryOverlay = newSecondary }
    }

    private static func sameOverlay(_ a: [LocalOverlayCue], _ b: [LocalOverlayCue]) -> Bool {
        guard a.count == b.count else { return false }
        for (x, y) in zip(a, b) where x.id != y.id || x.plainText != y.plainText {
            return false
        }
        return true
    }

    private func makeOverlayCues(_ cues: [SubtitleCue], tRef: Double, prefix: String) -> [LocalOverlayCue] {
        var out: [LocalOverlayCue] = []
        for cue in cues {
            guard cue.endTime > cue.startTime else { continue }
            guard tRef >= cue.startTime - 0.015, tRef < cue.endTime + 0.015 else { continue }
            let align = cue.placement?.alignment
            let pos = cue.placement?.position
            switch cue.body {
            case .text(let text):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let clean = Self.stripASSOverrideTags(trimmed)
                guard !clean.isEmpty else { continue }
                let run = LocalSubtitleRun(text: clean, red: nil, green: nil, blue: nil, isBold: false, isItalic: false, isUnderlined: false, isStruckThrough: false, fontName: nil, fontSize: nil)
                out.append(LocalOverlayCue(id: "\(prefix)-\(cue.id)-\(cue.startTime)", plainText: clean, runs: [run], alignment: align, position: pos, image: nil, imagePosition: .zero, imageCanvas: .zero))
            case .richText(let runs):
                let mapped: [LocalSubtitleRun] = runs.map { r in
                    LocalSubtitleRun(
                        text: r.text,
                        red: r.color?.r, green: r.color?.g, blue: r.color?.b,
                        isBold: r.isBold, isItalic: r.isItalic, isUnderlined: r.isUnderlined, isStruckThrough: r.isStruckThrough,
                        fontName: r.fontName, fontSize: r.fontSize
                    )
                }
                let plain = Self.stripASSOverrideTags(mapped.map { $0.text }.joined()).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !plain.isEmpty else { continue }
                out.append(LocalOverlayCue(id: "\(prefix)-\(cue.id)-\(cue.startTime)", plainText: plain, runs: mapped, alignment: align, position: pos, image: nil, imagePosition: .zero, imageCanvas: .zero))
            case .image(let img):
                out.append(LocalOverlayCue(id: "\(prefix)-\(cue.id)-\(cue.startTime)", plainText: "[图形字幕]", runs: [], alignment: align, position: nil, image: UIImage(cgImage: img.cgImage), imagePosition: img.position, imageCanvas: img.canvasSize))
            @unknown default:
                continue
            }
        }
        if out.count > 8 { out = Array(out.prefix(8)) }
        return out
    }

    private static func stripASSOverrideTags(_ s: String) -> String {
        s.replacingOccurrences(of: #"\{[^}]*\}"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\\N"#, with: "\n", options: .regularExpression)
            .replacingOccurrences(of: #"\\n"#, with: "\n", options: .regularExpression)
            .replacingOccurrences(of: #"\\h"#, with: " ", options: .regularExpression)
    }

    // MARK: - Transport

    public func togglePlayPause() {
        guard let e = engine else { return }
        hasHandledEnd = false
        if phase == .ended || e.state == .ended {
            // AetherEngine treats `.ended` as terminal: seek/play are ignored on a parked session,
            // so replay must reload the current item from the start.
            Task { await self.loadCurrentItem(startPosition: 0, autoplay: true, keepAudio: true) }
        } else if isPlaying {
            e.pause()
            saveProgressNow()
        } else {
            e.play()
        }
        pokeControls()
    }

    public func play() {
        hasHandledEnd = false
        engine?.play()
        pokeControls()
    }

    public func pause() {
        engine?.pause()
        controlsVisible = true
        controlsHideTask?.cancel()
        saveProgressNow()
    }

    public func seek(to seconds: Double, exact: Bool = true, resumeIfPaused: Bool = false) async {
        guard let e = engine else { return }
        let upper = duration > 0.2 ? duration - 0.05 : max(seconds, 0)
        let target = max(0, min(seconds, upper))
        if phase == .ended || e.state == .ended {
            // Engine ignores seeks on an ended session; reload the item at the requested position.
            await loadCurrentItem(startPosition: target, autoplay: resumeIfPaused, keepAudio: true)
            return
        }
        hasHandledEnd = false
        await e.seek(to: target, exact: exact)
        currentTime = target
        lastTimePublish = Date().timeIntervalSinceReferenceDate
        refreshOverlayNow(from: e)
        if resumeIfPaused && !isPlaying { e.play() }
        pokeControls()
        saveProgressNow()
    }

    public func skip(by delta: Double) {
        let target = currentTime + delta
        Task { await seek(to: target, exact: false) }
        let label = delta >= 0 ? "+\(Int(delta)) 秒" : "\(Int(delta)) 秒"
        showHUD(label)
    }

    public func seekExact(seconds: Double) {
        Task { await seek(to: seconds, exact: true) }
    }

    public func setSpeed(_ value: Double) {
        let clamped = min(2.0, max(0.25, value))
        rate = clamped
        engine?.setRate(Float(clamped))
        if phase == .paused && clamped > 0 { engine?.play() }
        toast(String(format: "倍速 %.2gx", clamped))
        saveProgressNow()
    }

    public func beginLongPressBoost() {
        guard !isBoosting, isPlaying, let e = engine else { return }
        isBoosting = true
        rateBeforeBoost = rate
        let boost = min(2.0, max(rate, Double(e.maxSupportedRate > 0 ? min(e.maxSupportedRate, 2.0) : 2.0)))
        e.setRate(Float(boost))
        showHUD(String(format: "%.1fx 快进中", boost))
    }

    public func endLongPressBoost() {
        guard isBoosting else { return }
        isBoosting = false
        rate = rateBeforeBoost
        engine?.setRate(Float(rateBeforeBoost))
        clearHUD()
    }

    public func setVolume(_ value: Double) {
        let v = min(1, max(0, value))
        volume = v
        isMuted = v == 0
        if v > 0 { lastVolumeBeforeMute = v }
        engine?.volume = Float(v)
    }

    public func toggleMute() {
        if isMuted {
            isMuted = false
            volume = lastVolumeBeforeMute > 0 ? lastVolumeBeforeMute : 0.5
            engine?.volume = Float(volume)
        } else {
            lastVolumeBeforeMute = volume
            isMuted = true
            engine?.volume = 0
        }
    }

    public func adjustBrightness(by delta: Double) {
        UIScreen.main.brightness = CGFloat(min(1, max(0.05, Double(UIScreen.main.brightness) + delta)))
        showHUD(String(format: "亮度 %d%%", Int(UIScreen.main.brightness * 100)))
    }

    public func adjustVolume(by delta: Double) {
        setVolume(volume + delta)
        showHUD(String(format: "音量 %d%%", Int((isMuted ? 0 : volume) * 100)))
    }

    public func setAspect(_ mode: LocalAspectMode) {
        aspect = mode
        applyAspect()
    }

    private func applyAspect() {
        guard let e = engine else { return }
        switch aspect {
        case .fit: e.videoGravity = .resizeAspect
        case .fill: e.videoGravity = .resizeAspectFill
        case .stretch: e.videoGravity = .resize
        }
    }

    public func setZoom(scale: CGFloat, offset: CGSize) {
        let s = min(4, max(1, scale))
        zoomScale = s
        if s <= 1.001 {
            zoomScale = 1
            zoomOffset = .zero
        } else {
            zoomOffset = offset
        }
    }

    public func cycleZoomPreset() {
        if zoomScale < 1.4 { setZoom(scale: 1.5, offset: .zero) }
        else if zoomScale < 2.4 { setZoom(scale: 2.0, offset: .zero) }
        else { setZoom(scale: 1.0, offset: .zero) }
        toast(String(format: "缩放 %.1fx", Double(zoomScale)))
    }

    // MARK: - Tracks, subtitles and delays

    public func selectAudioTrack(id: Int) {
        guard let e = engine, id != e.activeAudioTrackIndex else { return }
        e.selectAudioTrack(index: id)
        activeAudioTrackID = id
        toast("已切换音轨")
        pokeControls()
        Task { try? await Task.sleep(nanoseconds: 1_500_000_000); saveProgressNow() }
    }

    public func selectSubtitleTrack(id: Int?) {
        guard let e = engine else { return }
        let key = currentURL.standardizedFileURL.path
        if let id {
            explicitOffSubtitleByItem.remove(key)
            if id >= externalBase {
                let idx = id - externalBase
                if externalSubtitles.indices.contains(idx) {
                    selectedExternalPathsByItem[key] = externalSubtitles[idx].url.standardizedFileURL.path
                    callbacks.onProgress?(currentSnapshot(subtitleIDOverride: id))
                }
            } else {
                selectedExternalPathsByItem.removeValue(forKey: key)
            }
            if e.activeSubtitleTrackIndex != id {
                e.selectSubtitleTrack(index: id)
            }
            activeSubtitleTrackID = id
        } else {
            explicitOffSubtitleByItem.insert(key)
            selectedExternalPathsByItem.removeValue(forKey: key)
            e.clearSubtitle()
            activeSubtitleTrackID = nil
            primaryOverlay = []
        }
        refreshOverlayNow(from: e)
        saveProgressNow()
        pokeControls()
    }

    public func selectSecondarySubtitleTrack(id: Int?) {
        guard let e = engine else { return }
        if let id {
            e.selectSecondarySubtitleTrack(index: id)
            activeSecondarySubtitleTrackID = id
            secondaryExternalName = nil
            secondaryExternalURL = nil
        } else {
            e.clearSecondarySubtitle()
            activeSecondarySubtitleTrackID = nil
            secondaryExternalName = nil
            secondaryExternalURL = nil
            secondaryOverlay = []
        }
        refreshOverlayNow(from: e)
        pokeControls()
    }

    public func loadSecondaryExternalSubtitle(from sourceURL: URL) async {
        let persistent = importSubtitleURL(sourceURL)
        guard let persistent else { return }
        engine?.selectSecondarySidecarSubtitle(url: persistent)
        secondaryExternalName = sourceURL.deletingPathExtension().lastPathComponent
        secondaryExternalURL = persistent
        activeSecondarySubtitleTrackID = nil
        toast("已加载第二外挂字幕")
        pokeControls()
    }

    public func addExternalSubtitle(from sourceURL: URL) async {
        let key = currentURL.standardizedFileURL.path
        let originalPath = sourceURL.standardizedFileURL.path
        guard originalPath != currentURL.standardizedFileURL.path else { return }
        let persistent = importSubtitleURL(sourceURL)
        guard let persistent else {
            toast("字幕文件读取失败")
            return
        }
        let p = persistent.standardizedFileURL.path
        if let existingIdx = externalSubtitles.firstIndex(where: { $0.url.standardizedFileURL.path == p }) {
            selectSubtitleTrack(id: externalBase + existingIdx)
            toast("已启用该外挂字幕")
            return
        }
        dismissedExternalByItem[key]?.remove(originalPath)
        dismissedExternalByItem[key]?.remove(p)
        var list = manualExternalByItem[key] ?? []
        if !list.contains(where: { $0.url.standardizedFileURL.path == p }) {
            let label = subtitleLabel(for: sourceURL)
            list.append(LocalExternalSubtitle(url: persistent, label: label))
            manualExternalByItem[key] = list
        }
        toast("正在加载外挂字幕…")
        let resumeAt = max(0, currentTime)
        let wasPlaying = isPlaying
        await loadCurrentItem(
            startPosition: resumeAt,
            autoplay: wasPlaying,
            specificExternalURL: persistent,
            keepAudio: true
        )
    }

    public func addExternalSubtitleBatch(urls: [URL]) async {
        guard !urls.isEmpty else { return }
        let key = currentURL.standardizedFileURL.path
        var list = manualExternalByItem[key] ?? []
        let firstImportedPath = urls[0].standardizedFileURL.path
        var targetPersistent: URL? = nil
        for sourceURL in urls {
            guard sourceURL.standardizedFileURL.path != currentURL.standardizedFileURL.path else { continue }
            guard let persistent = importSubtitleURL(sourceURL) else { continue }
            let p = persistent.standardizedFileURL.path
            var dis = dismissedExternalByItem[key] ?? []
            dis.remove(p)
            dismissedExternalByItem[key] = dis
            if !list.contains(where: { $0.url.standardizedFileURL.path == p }) {
                list.append(LocalExternalSubtitle(url: persistent, label: subtitleLabel(for: sourceURL)))
            }
            if sourceURL.standardizedFileURL.path == firstImportedPath || targetPersistent == nil {
                targetPersistent = persistent
            }
        }
        guard let targetPersistent else {
            toast("未找到可读取的字幕文件")
            return
        }
        manualExternalByItem[key] = list
        toast("正在加载外挂字幕…")
        let resumeAt = max(0, currentTime)
        let wasPlaying = isPlaying
        await loadCurrentItem(
            startPosition: resumeAt,
            autoplay: wasPlaying,
            specificExternalURL: targetPersistent,
            keepAudio: true
        )
    }

    public func removeExternalSubtitle(url: URL) async {
        let key = currentURL.standardizedFileURL.path
        let p = url.standardizedFileURL.path
        if manualExternalByItem[key] != nil {
            manualExternalByItem[key]?.removeAll { $0.url.standardizedFileURL.path == p }
        }
        var dis = dismissedExternalByItem[key] ?? []
        dis.insert(p)
        dismissedExternalByItem[key] = dis
        if selectedExternalPathsByItem[key] == p { selectedExternalPathsByItem.removeValue(forKey: key) }
        let wasActive = subtitleTracks.first(where: { $0.isExternal && $0.id == activeSubtitleTrackID }).map { track in
            externalSubtitles.indices.contains(track.id - externalBase) && externalSubtitles[track.id - externalBase].url.standardizedFileURL.path == p
        } ?? false
        if wasActive {
            explicitOffSubtitleByItem.insert(key)
        }
        let resumeAt = max(0, currentTime)
        let wasPlaying = isPlaying
        await loadCurrentItem(startPosition: resumeAt, autoplay: wasPlaying, keepAudio: true)
    }

    private func importSubtitleURL(_ sourceURL: URL) -> URL? {
        if let imported = callbacks.onImportExternalSubtitle?(sourceURL) {
            return imported
        }
        let scoped = sourceURL.startAccessingSecurityScopedResource()
        defer { if scoped { sourceURL.stopAccessingSecurityScopedResource() } }
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
            .appendingPathComponent("ImportedSubtitles", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("\(Int(Date().timeIntervalSince1970))-\(sourceURL.lastPathComponent)")
        do {
            if FileManager.default.fileExists(atPath: sourceURL.path) {
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.copyItem(at: sourceURL, to: dest)
                return dest
            }
        } catch { return nil }
        return nil
    }

    private func subtitleLabel(for url: URL) -> String {
        let base = url.deletingPathExtension().lastPathComponent
        let videoBase = currentURL.deletingPathExtension().lastPathComponent
        if base == videoBase { return "外挂字幕 · \(url.pathExtension.uppercased())" }
        if base.hasPrefix(videoBase) {
            let rest = String(base.dropFirst(videoBase.count)).trimmingCharacters(in: CharacterSet(charactersIn: " ._-[]"))
            if !rest.isEmpty { return "外挂(\(rest))" }
        }
        return base
    }

    public func setSubtitleDelay(_ value: Double) {
        let v = min(60, max(-60, value))
        subtitleDelay = v
        engine?.setSoftwareSubtitleDelay(v)
        engine?.maximumSubtitleDelaySeconds = max(15, v + 15)
        engine?.maximumSubtitleAdvanceSeconds = max(15, -v + 15)
        if let e = engine { refreshOverlayNow(from: e) }
        toast(String(format: "字幕偏移 %+.1f 秒", v))
        pokeControls()
    }

    public func setAudioDelay(_ value: Double) {
        let v = min(60, max(-60, value))
        audioDelay = v
        engine?.setAudioDelay(v)
        toast(String(format: "音轨偏移 %+.1f 秒", v))
        pokeControls()
    }

    // MARK: - Chapters, bookmarks, AB, sleep, playlist

    public func seekToChapter(_ chapter: LocalChapter) {
        Task { await seek(to: chapter.startSeconds + 0.05, exact: true, resumeIfPaused: false) }
        toast("章节：\(chapter.name)")
        presentedSheet = nil
    }

    public func addBookmark(note: String? = nil) {
        let text = note?.isEmpty == false ? note! : Self.formatClock(currentTime)
        _ = bookmarkStore.add(filePath: currentURL.standardizedFileURL.path, time: currentTime, note: text)
        refreshBookmarks()
        toast("已添加书签 \(text)")
    }

    public func removeBookmark(id: UUID) {
        bookmarkStore.remove(id: id)
        refreshBookmarks()
    }

    public func jumpToBookmark(_ bookmark: LocalBookmark) {
        presentedSheet = nil
        Task { await seek(to: bookmark.time, exact: true) }
    }

    private func refreshBookmarks() {
        bookmarks = bookmarkStore.all(forFile: currentURL.standardizedFileURL.path)
    }

    public func markABPoint() {
        if abStart == nil {
            abStart = currentTime
            toast(String(format: "已标记 A 点 %@", Self.formatClock(currentTime)))
        } else if abEnd == nil {
            if currentTime > (abStart ?? 0) + 0.5 {
                abEnd = currentTime
                toast("A-B 循环已开启")
            } else {
                toast("B 点需要晚于 A 点至少 0.5 秒")
            }
        } else {
            clearABLoop()
            abStart = currentTime
            toast("已重新标记 A 点")
        }
        pokeControls()
    }

    public func clearABLoop() {
        abStart = nil
        abEnd = nil
        toast("已清除 A-B 循环")
        pokeControls()
    }

    private func enforceABLoop() {
        guard let a = abStart, let b = abEnd, b > a else { isABSeeking = false; return }
        if isABSeeking {
            if currentTime < b - 0.3 { isABSeeking = false }
            return
        }
        if currentTime >= b - 0.08 {
            isABSeeking = true
            Task { await seek(to: a, exact: true, resumeIfPaused: true) }
        }
    }

    public func setSleepTimer(minutes: Double) {
        sleepAfterCurrentEpisode = false
        sleepDeadline = Date().addingTimeInterval(minutes * 60)
        updateSleepTimer()
        toast("将在 \(Int(minutes)) 分钟后暂停")
        presentedSheet = nil
    }

    public func setSleepAfterEpisode(_ enabled: Bool) {
        sleepAfterCurrentEpisode = enabled
        if enabled { sleepDeadline = nil }
        updateSleepTimer()
        toast(enabled ? "播完本集后暂停" : "已取消播完暂停")
    }

    public func cancelSleepTimer() {
        sleepDeadline = nil
        sleepAfterCurrentEpisode = false
        updateSleepTimer()
        toast("已取消定时关闭")
        presentedSheet = nil
    }

    private func updateSleepTimer() {
        if let deadline = sleepDeadline {
            let remaining = Int(ceil(deadline.timeIntervalSinceNow))
            if remaining <= 0 {
                sleepDeadline = nil
                if sleepRemainingText != nil { sleepRemainingText = nil }
                pause()
                toast("定时关闭：已暂停播放")
            } else {
                let text = remaining >= 60 ? String(format: "%d分%02d秒", remaining / 60, remaining % 60) : "\(remaining)秒"
                if sleepRemainingText != text { sleepRemainingText = text }
            }
        } else if sleepAfterCurrentEpisode {
            if sleepRemainingText != "本集结束" { sleepRemainingText = "本集结束" }
        } else {
            if sleepRemainingText != nil { sleepRemainingText = nil }
        }
    }

    private func handleReachedEnd() {
        saveProgressNow()
        if sleepAfterCurrentEpisode {
            sleepAfterCurrentEpisode = false
            updateSleepTimer()
            toast("已播完本集并暂停")
            return
        }
        if ProcessInfo.processInfo.environment["MEDIAKIT_UI_TEST_HOLD_ITEM"] == "1" {
            // UI 自动化在慢速模拟器上单次查询可能耗时数十秒；冻结在当前条目循环，避免列表自动切集干扰断言。
            Task { await loadCurrentItem(startPosition: 0, autoplay: true, keepAudio: true) }
            return
        }
        switch repeatMode {
        case .single:
            // Reload instead of seek(0)+play: AetherEngine keeps `.ended` terminal and ignores both.
            Task { await loadCurrentItem(startPosition: 0, autoplay: true, keepAudio: true) }
        case .list:
            if autoPlayNext, !playlist.isEmpty {
                playNextInternal(wrap: true)
            }
        case .shuffle:
            guard playlist.count > 1 else {
                Task { await loadCurrentItem(startPosition: 0, autoplay: true, keepAudio: true) }
                return
            }
            var next = Int.random(in: 0..<playlist.count)
            if next == currentIndex { next = (next + 1) % playlist.count }
            playItem(at: next)
        case .off:
            if autoPlayNext && currentIndex + 1 < playlist.count {
                playItem(at: currentIndex + 1)
            } else {
                toast("播放结束")
            }
        }
    }

    public func playNext() {
        if playlist.count <= 1 { toast("没有下一集"); return }
        if currentIndex + 1 < playlist.count {
            playItem(at: currentIndex + 1)
        } else if repeatMode == .list {
            playItem(at: 0)
        } else {
            toast("已经是最后一集")
        }
    }

    public func playPrevious() {
        if playlist.count <= 1 { toast("没有上一集"); return }
        if currentIndex > 0 {
            playItem(at: currentIndex - 1)
        } else if repeatMode == .list {
            playItem(at: playlist.count - 1)
        } else {
            toast("已经是第一集")
        }
    }

    private func playNextInternal(wrap: Bool) {
        if currentIndex + 1 < playlist.count {
            playItem(at: currentIndex + 1)
        } else if wrap {
            playItem(at: 0)
        } else {
            toast("全部播放完毕")
        }
    }

    public func playItem(at index: Int) {
        guard playlist.indices.contains(index) else { return }
        saveProgressNow()
        if index != currentIndex {
            secondaryExternalURL = nil
            secondaryExternalName = nil
            activeSecondarySubtitleTrackID = nil
        }
        currentIndex = index
        currentURL = playlist[index].url
        title = playlist[index].title
        phase = .loading
        isPlaying = false
        hasHandledEnd = false
        primaryOverlay = []
        secondaryOverlay = []
        scrubPreviewImage = nil
        refreshBookmarks()
        Task { await loadCurrentItem(startPosition: nil, autoplay: true) }
    }

    private func refreshPlaylistFlags() {
        let next = playlist.count > 1 && (currentIndex + 1 < playlist.count || repeatMode == .list)
        let prev = playlist.count > 1 && (currentIndex > 0 || repeatMode == .list)
        if hasNextItem != next { hasNextItem = next }
        if hasPreviousItem != prev { hasPreviousItem = prev }
    }

    // MARK: - Scrubbing and preview

    public func beginScrub() {
        guard !isScrubbing else { return }
        isScrubbing = true
        scrubStartBaseTime = currentTime
        scrubPreviewTime = currentTime
        wasPlayingBeforeScrub = isPlaying
        engine?.pause()
        pokeControls()
    }

    public func updateScrub(to seconds: Double) {
        guard isScrubbing else { return }
        let upper = duration > 0.1 ? duration - 0.05 : max(seconds, 0)
        let t = max(0, min(seconds, upper))
        scrubPreviewTime = t
        currentTime = t
        scheduleScrubPreview(at: t)
    }

    public func endScrub() {
        guard isScrubbing else { return }
        let target = scrubPreviewTime
        isScrubbing = false
        Task {
            await seek(to: target, exact: true)
            if self.wasPlayingBeforeScrub { self.engine?.play() }
            self.pokeControls()
        }
    }

    private func scheduleScrubPreview(at seconds: Double) {
        previewRequestSerial &+= 1
        let serial = previewRequestSerial
        if frameExtractor == nil || frameExtractorURL?.standardizedFileURL.path != currentURL.standardizedFileURL.path {
            startFrameExtractorIfNeeded(for: currentURL)
        }
        guard let extractor = frameExtractor else { return }
        Task { [weak self] in
            guard let cg = await extractor.preview(at: seconds, maxWidth: 240) else { return }
            await MainActor.run {
                guard let self, self.previewRequestSerial == serial, self.isScrubbing else { return }
                self.scrubPreviewImage = UIImage(cgImage: cg)
            }
        }
    }

    public func handleHorizontalPan(translationX: CGFloat, width: CGFloat, ended: Bool) {
        guard let e = engine, width > 20 else { return }
        if !isScrubbing && !ended {
            isScrubbing = true
            panBaseTime = currentTime
            wasPlayingBeforeScrub = isPlaying
            e.pause()
            scrubPreviewTime = currentTime
        }
        guard isScrubbing else { return }
        let origin = panBaseTime ?? currentTime
        let fullSpan: Double
        if duration > 0 { fullSpan = min(duration, 600) } else { fullSpan = 120 }
        let delta = Double(translationX / width) * fullSpan
        let upper = duration > 0.1 ? duration - 0.05 : max(0, origin + delta)
        let t = max(0, min(origin + delta, upper))
        scrubPreviewTime = t
        currentTime = t
        let deltaText = delta >= 0 ? "+" + String(format: "%.1fs", delta) : String(format: "%.1fs", delta)
        showHUD("\(Self.formatClock(t)) (\(deltaText))")
        scheduleScrubPreview(at: t)
        if ended {
            panBaseTime = nil
            let target = t
            let resume = wasPlayingBeforeScrub
            isScrubbing = false
            Task {
                await seek(to: target, exact: true)
                if resume { e.play() }
            }
        }
    }

    private var panBaseTime: Double?

    // MARK: - PiP, Now Playing and controls

    public func togglePictureInPicture() {
        guard Self.supportsPiP else {
            toast("当前设备或模拟器不支持系统画中画（真机可用）")
            return
        }
        guard let pip = pipSession else { return }
        if pip.isActive {
            pip.stop()
        } else {
            pip.start()
        }
        pokeControls()
    }

    public func setLock(_ locked: Bool) {
        isLocked = locked
        if locked { controlsVisible = false }
        else { pokeControls() }
    }

    public func toggleControls() {
        if controlsVisible {
            controlsVisible = false
            controlsHideTask?.cancel()
        } else {
            pokeControls()
        }
    }

    public func pokeControls() {
        guard !isLocked else { return }
        controlsVisible = true
        controlsHideTask?.cancel()
        guard isPlaying, presentedSheet == nil else { return }
        controlsHideTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_800_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.isPlaying, !self.isScrubbing, !self.isLocked, self.presentedSheet == nil, self.toastMessage == nil else { return }
                if ProcessInfo.processInfo.environment["MEDIAKIT_UI_TEST_KEEP_HUD"] == "1" { return }
                self.controlsVisible = false
            }
        }
    }

    public func openSheet(_ sheet: PlayerSheet?) {
        presentedSheet = sheet
        if sheet != nil {
            controlsVisible = true
            controlsHideTask?.cancel()
        } else {
            pokeControls()
        }
    }

    public func showToast(_ message: String) {
        toast(message)
    }

    public func clearLoadError() {
        loadErrorMessage = nil
    }

    public func restartCurrentItem() {
        let pos = currentTime
        Task { [weak self] in
            guard let self else { return }
            await self.loadCurrentItem(startPosition: pos, autoplay: true, keepAudio: true)
        }
    }

    private func toast(_ message: String, duration: TimeInterval = 2.0) {
        toastMessage = message
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0.5, duration) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self?.toastMessage = nil
                self?.pokeControls()
            }
        }
    }

    private func showHUD(_ text: String) {
        gestureHUDText = text
        hudTask?.cancel()
        hudTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                if self?.gestureHUDText == text { self?.gestureHUDText = nil }
            }
        }
    }

    public func showHUDMessage(_ text: String) {
        showHUD(text)
    }

    public func clearGestureHUD() {
        clearHUD()
    }

    private func clearHUD() {
        hudTask?.cancel()
        gestureHUDText = nil
    }

    public func makeHandoffState() -> LocalPlayerHandoffState {
        let extBase = externalBase
        var externalURL: URL?
        var embeddedLang: String?
        var embeddedName: String?
        var isOff = false
        if let id = activeSubtitleTrackID {
            if id >= extBase {
                let idx = id - extBase
                if externalSubtitles.indices.contains(idx) { externalURL = externalSubtitles[idx].url }
            } else if let track = subtitleTracks.first(where: { $0.id == id }) {
                embeddedLang = track.language
                embeddedName = track.name
            }
        } else {
            isOff = true
        }
        let audio = audioTracks.first(where: { $0.id == activeAudioTrackID })
            ?? audioTracks.first(where: { $0.isDefault })
            ?? audioTracks.first
        return LocalPlayerHandoffState(
            time: currentTime,
            duration: duration,
            rate: rate,
            volume: volume,
            isMuted: isMuted,
            aspectMode: aspect,
            zoomScale: zoomScale,
            zoomOffset: zoomOffset,
            subtitleIsOff: isOff,
            externalSubtitleURL: externalURL,
            secondaryExternalSubtitleURL: secondaryExternalURL,
            embeddedSubtitleLanguage: embeddedLang,
            embeddedSubtitleName: embeddedName,
            subtitleDelay: subtitleDelay,
            subtitleFontScale: subtitleFontScale,
            audioTrackName: audio?.name,
            audioTrackLanguage: audio?.language
        )
    }

    public func switchToInterpolationPlayer() {
        pause()
        saveProgressNow()
        callbacks.onSwitchToInterpolation?(makeHandoffState())
    }

    public func close() {
        saveProgressNow()
        isPlaying = false
        timer?.invalidate()
        timer = nil
        controlsHideTask?.cancel()
        pipSession?.stop()
        callbacks.onClose?()
    }

    public func saveProgressNow() {
        guard duration > 0 || currentTime > 0 else { return }
        callbacks.onProgress?(currentSnapshot())
    }

    private func currentSnapshot(subtitleIDOverride: Int? = nil) -> LocalProgressSnapshot {
        let extBase = externalBase
        let chosenSubID: Int?
        if let override = subtitleIDOverride { chosenSubID = override }
        else if let active = activeSubtitleTrackID { chosenSubID = active }
        else { chosenSubID = -1 }

        var extURL: URL? = nil
        var subIDOut = chosenSubID
        if let id = chosenSubID, id >= extBase {
            let idx = id - extBase
            if externalSubtitles.indices.contains(idx) {
                extURL = externalSubtitles[idx].url
                subIDOut = id
            } else {
                subIDOut = -1
            }
        }
        return LocalProgressSnapshot(
            url: currentURL,
            position: currentTime,
            duration: duration,
            audioTrackID: activeAudioTrackID,
            subtitleTrackID: subIDOut,
            externalSubtitleURL: extURL,
            playbackRate: rate
        )
    }

    private func updateNowPlaying() {
        guard let e = engine else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: "MediaKit 全能播放器",
            MPMediaItemPropertyAlbumTitle: currentURL.deletingLastPathComponent().lastPathComponent,
            MPMediaItemPropertyPlaybackDuration: NSNumber(value: duration)
        ]
        if let cached = LocalThumbnailProvider.shared.cachedImage(for: currentURL, maxWidth: 512) {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: cached.size) { _ in cached }
        }
        e.setNowPlayingInfo(info)
        e.setNowPlayingTrackCommands(
            next: { [weak self] in self?.playNext() },
            previous: { [weak self] in self?.playPrevious() }
        )
    }

    nonisolated static func formatClock(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded(.down)))
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%02d:%02d", m, sec)
    }

    public static func formatClockPublic(_ seconds: Double) -> String { formatClock(seconds) }
}

extension Double {
    fileprivate func clamped(to range: ClosedRange<Double>) -> Double {
        min(range.upperBound, max(range.lowerBound, self))
    }
}

