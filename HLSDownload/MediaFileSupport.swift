import Foundation

enum PlaybackEngineKind: String, CaseIterable {
    case automatic = "auto"
    case universal = "universal"
    case interpolation = "interpolation"
}

enum PlayerPreferenceKey {
    static let defaultEngine = "player.defaultEngine"
    static let autoLoadExternalSubtitles = "player.autoLoadExternalSubtitles"
    static let preferExternalSubtitles = "player.preferExternalSubtitles"
    static let preferredSubtitleLanguage = "player.preferredSubtitleLanguage"
    static let resumePlayback = "player.resumePlayback"
    static let backgroundPlayback = "player.backgroundPlayback"
    static let autoPlayNextEpisode = "player.autoPlayNextEpisode"
    static let subtitleFontScale = "player.subtitleFontScale"
    static let doubleTapSeekSeconds = "player.doubleTapSeekSeconds"
}

/// Pure Foundation helpers for local video containers and sidecar subtitles.
enum MediaFileSupport {
    static let videoExtensions: Set<String> = [
        "mp4", "m4v", "mov", "mkv", "webm", "avi", "flv", "ts", "m2ts", "mts",
        "rmvb", "rm", "wmv", "asf", "mpg", "mpeg", "vob", "ogv", "3gp", "3g2",
        "divx", "f4v", "m2v", "mxf", "nsv"
    ]

    static let avPlayerContainers: Set<String> = ["mp4", "m4v", "mov"]
    static let subtitleExtensions: Set<String> = ["srt", "ass", "ssa", "vtt", "sup"]

    /// Declared UTIs for Files / Share sheet / document picker integration.
    struct VideoUTI {
        let identifier: String
        let ext: String
        let mime: String
        let conforms: String
    }

    static let importedVideoUTIs: [VideoUTI] = [
        VideoUTI(identifier: "org.matroska.mkv", ext: "mkv", mime: "video/x-matroska", conforms: "public.movie"),
        VideoUTI(identifier: "org.webmproject.webm", ext: "webm", mime: "video/webm", conforms: "public.movie"),
        VideoUTI(identifier: "public.avi", ext: "avi", mime: "video/x-msvideo", conforms: "public.movie"),
        VideoUTI(identifier: "com.microsoft.wmv", ext: "wmv", mime: "video/x-ms-wmv", conforms: "public.movie"),
        VideoUTI(identifier: "org.realvideo.rmvb", ext: "rmvb", mime: "application/vnd.rn-realmedia-vbr", conforms: "public.movie"),
        VideoUTI(identifier: "org.realvideo.rm", ext: "rm", mime: "application/vnd.rn-realmedia", conforms: "public.movie"),
        VideoUTI(identifier: "local.mediakit.flv", ext: "flv", mime: "video/x-flv", conforms: "public.movie"),
        VideoUTI(identifier: "public.mpeg-2-transport-stream", ext: "ts", mime: "video/mp2t", conforms: "public.movie"),
        VideoUTI(identifier: "public.m2ts", ext: "m2ts", mime: "video/mp2t", conforms: "public.movie"),
        VideoUTI(identifier: "public.3gpp", ext: "3gp", mime: "video/3gpp", conforms: "public.movie"),
        VideoUTI(identifier: "public.mpeg", ext: "mpg", mime: "video/mpeg", conforms: "public.movie"),
        VideoUTI(identifier: "public.mpeg-2-video", ext: "vob", mime: "video/dvd", conforms: "public.movie")
    ]

    static func isVideoExtension(_ ext: String) -> Bool {
        videoExtensions.contains(ext.lowercased())
    }

    static func isVideo(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        return !name.hasPrefix(".") && isVideoExtension(url.pathExtension)
    }

    static func isSubtitle(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        return !name.hasPrefix(".") && subtitleExtensions.contains(url.pathExtension.lowercased())
    }

    static func isAVPlayerNativeContainer(_ url: URL) -> Bool {
        avPlayerContainers.contains(url.pathExtension.lowercased())
    }

    /// Non-AVPlayer containers (MKV, WebM, TS, AVI, RMVB...) always use the universal engine.
    /// MP4/MOV/M4V keep the frame-interpolation player by default unless user prefers universal.
    static func resolvedEngine(for url: URL, forceUniversal: Bool = false,
                               preferred: PlaybackEngineKind? = nil) -> PlaybackEngineKind {
        if forceUniversal { return .universal }
        if !isAVPlayerNativeContainer(url) { return .universal }
        // 实时补帧总开关关闭时必须落到功能完整、支持外挂字幕的全能播放器，
        // 不能让旧补帧外壳静默播原片。
        guard FrameInterpolationPreference.isEnabled else { return .universal }
        let pref: PlaybackEngineKind = preferred ?? {
            let raw = UserDefaults.standard.string(forKey: PlayerPreferenceKey.defaultEngine) ?? PlaybackEngineKind.automatic.rawValue
            return PlaybackEngineKind(rawValue: raw) ?? .automatic
        }()
        switch pref {
        case .universal: return .universal
        case .interpolation: return .interpolation
        case .automatic:
            #if targetEnvironment(simulator)
            return .interpolation
            #else
            // On devices without VTLowLatencyFrameInterpolation support route straight to the
            // full-featured universal player instead of opening the interpolation shell first.
            return FrameInterpolationSupport.isAvailable ? .interpolation : .universal
            #endif
        }
    }

    struct SubtitleMatch: Identifiable, Hashable {
        let url: URL
        let suffix: String
        let label: String
        let languageCode: String?
        let isExactStem: Bool
        var id: String { url.standardizedFileURL.path }
    }

    /// Matches `Video.ext` with `Video.srt`, `Video.zh-CN.ass`, `Video 简日[...].ass`, etc.
    /// Sorted by preferred language first, then exact stem, then natural filename order.
    static func externalSubtitles(for videoURL: URL, preferredLanguage: String = "zh",
                                  directory: URL? = nil) -> [SubtitleMatch] {
        let folder = directory ?? videoURL.deletingLastPathComponent()
        let videoStem = videoURL.deletingPathExtension().lastPathComponent
        guard !videoStem.isEmpty else { return [] }
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
        ) else { return [] }

        var matches: [SubtitleMatch] = []
        for item in items where isSubtitle(item) {
            guard let values = try? item.resourceValues(forKeys: [.isRegularFileKey]), values.isRegularFile == true else { continue }
            let stem = item.deletingPathExtension().lastPathComponent
            let suffix: String
            let exact: Bool
            if stem.compare(videoStem, options: .caseInsensitive) == .orderedSame {
                suffix = ""
                exact = true
            } else {
                var found: String? = nil
                for separator in [".", " ", "[", "【"] where stem.count > videoStem.count + separator.count - 1 {
                    let prefix = videoStem + separator
                    if stem.lowercased().hasPrefix(prefix.lowercased()) {
                        found = String(stem.dropFirst(prefix.count))
                        break
                    }
                }
                guard let rest = found else { continue }
                suffix = rest.trimmingCharacters(in: CharacterSet(charactersIn: ". _-[]【】"))
                exact = false
            }
            let (code, label) = describeSubtitleTag(suffix: suffix, isExact: exact)
            matches.append(SubtitleMatch(url: item, suffix: suffix, label: label, languageCode: code, isExactStem: exact))
        }

        let pref = preferredLanguage.lowercased()
        func languageRank(_ match: SubtitleMatch) -> Int {
            guard pref != "none", !pref.isEmpty else { return 1 }
            guard let code = match.languageCode?.lowercased() else { return 2 }
            if code == pref || code.hasPrefix(pref + "-") { return 0 }
            if pref == "zh" && (code == "zh" || code.hasPrefix("zh-")) { return 0 }
            return 2
        }
        return matches.sorted { a, b in
            let ra = languageRank(a), rb = languageRank(b)
            if ra != rb { return ra < rb }
            if a.isExactStem != b.isExactStem { return a.isExactStem }
            return a.url.lastPathComponent.localizedStandardCompare(b.url.lastPathComponent) == .orderedAscending
        }
    }

    static func describeSubtitleTag(suffix: String, isExact: Bool) -> (String?, String) {
        if suffix.isEmpty { return (nil, isExact ? "外挂字幕（同名）" : "外挂字幕") }
        let clean = suffix.replacingOccurrences(of: "_", with: "-").lowercased()
        switch clean {
        case "chs", "sc", "zh-cn", "zh-hans", "简", "简体", "简中", "zh-chs":
            return ("zh-CN", "简中")
        case "cht", "tc", "zh-tw", "zh-hant", "繁", "繁体", "繁中", "zh-cht":
            return ("zh-TW", "繁中")
        case "zh", "chi", "zho", "中", "中文", "中字":
            return ("zh", "中文")
        case "简日", "简日双语", "chs&jp", "zh-ja":
            return ("zh-CN", "简日双语")
        case "繁日", "繁日双语", "cht&jp":
            return ("zh-TW", "繁日双语")
        case "ja", "jp", "jpn", "日", "日语", "日文":
            return ("ja", "日语")
        case "en", "eng", "英语", "英文":
            return ("en", "英语")
        case "ko", "kr", "kor", "韩语", "韩文":
            return ("ko", "韩语")
        case "ass", "srt", "ssa", "vtt":
            return (nil, "外挂字幕")
        default:
            return (nil, suffix)
        }
    }

    static func siblingVideos(for url: URL) -> [URL] {
        let folder = url.deletingLastPathComponent()
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
        ) else { return [url] }
        let others = items.filter { isVideo($0) && $0.standardizedFileURL.path != url.standardizedFileURL.path }
        let allVideos = (others + [url]).sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        return allVideos.isEmpty ? [url] : allVideos
    }

    static func relativePath(of url: URL, under base: URL) -> String? {
        let root = base.standardizedFileURL.resolvingSymlinksInPath().path
        let target = url.standardizedFileURL.resolvingSymlinksInPath().path
        if target == root { return "" }
        guard target.hasPrefix(root + "/") else { return nil }
        return String(target.dropFirst(root.count + 1))
    }

    static func isValidNameComponent(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("."), trimmed != "..", value.utf8.count <= 220 else { return false }
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        return trimmed.rangeOfCharacter(from: bad) == nil
    }

    static func uniqueDestination(for filename: String, in folder: URL,
                                  fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> URL {
        let title = (filename as NSString).deletingPathExtension
        let ext = (filename as NSString).pathExtension
        var candidate = folder.appendingPathComponent(filename, isDirectory: false)
        var counter = 2
        while fileExists(candidate.path) {
            let ending = " (\(counter))" + (ext.isEmpty ? "" : ".\(ext)")
            var stem = title
            while stem.utf8.count + ending.utf8.count > 240, !stem.isEmpty { stem.removeLast() }
            candidate = folder.appendingPathComponent(stem + ending, isDirectory: false)
            counter += 1
        }
        return candidate
    }

    static func formatSeconds(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        let total = Int(seconds.rounded(.down))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%02d:%02d", m, s)
    }
}
