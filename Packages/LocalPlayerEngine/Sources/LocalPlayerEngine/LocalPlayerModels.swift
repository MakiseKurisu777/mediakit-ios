import Foundation
import UIKit

public enum LocalPlaybackPhase: Equatable {
    case idle, loading, playing, paused, seeking, ended, error(String)
}

public enum LocalAspectMode: String, CaseIterable, Identifiable {
    case fit, fill, stretch
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .fit: return "适应"
        case .fill: return "铺满"
        case .stretch: return "拉伸"
        }
    }
}

public enum LocalRepeatMode: String, CaseIterable {
    case off, list, single, shuffle
    public var title: String {
        switch self {
        case .off: return "播完停止"
        case .list: return "列表循环"
        case .single: return "单集循环"
        case .shuffle: return "随机播放"
        }
    }
    public var symbol: String {
        switch self {
        case .off: return "arrow.right.to.line"
        case .list: return "repeat"
        case .single: return "repeat.1"
        case .shuffle: return "shuffle"
        }
    }
}

public struct LocalPlaylistItem: Identifiable, Equatable {
    public let url: URL
    public let title: String
    public var id: String { url.standardizedFileURL.path }

    public init(url: URL, title: String? = nil) {
        self.url = url
        self.title = title ?? url.deletingPathExtension().lastPathComponent
    }
}

public struct LocalExternalSubtitle: Identifiable, Equatable {
    public var url: URL
    public var label: String
    public var languageCode: String?
    public var id: String { url.standardizedFileURL.path }

    public init(url: URL, label: String? = nil, languageCode: String? = nil) {
        self.url = url
        self.label = label ?? url.deletingPathExtension().lastPathComponent
        self.languageCode = languageCode
    }
}

public struct LocalTrack: Identifiable, Equatable {
    public let id: Int
    public let name: String
    public let codec: String
    public let language: String?
    public let channels: Int
    public let isDefault: Bool
    public let isForced: Bool
    public let isExternal: Bool
    public let isBitmap: Bool
    public let isAtmos: Bool

    public init(id: Int, name: String, codec: String, language: String?, channels: Int,
                isDefault: Bool, isForced: Bool, isExternal: Bool, isBitmap: Bool, isAtmos: Bool = false) {
        self.id = id
        self.name = name
        self.codec = codec
        self.language = language
        self.channels = channels
        self.isDefault = isDefault
        self.isForced = isForced
        self.isExternal = isExternal
        self.isBitmap = isBitmap
        self.isAtmos = isAtmos
    }

    public var displayTitle: String {
        let codecText = codec.uppercased()
        if isExternal {
            let cleanName = name.hasPrefix("外挂") ? String(name.dropFirst(2)) : name
            let trimmed = cleanName.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty ? "外挂 · \(codecText)" : "\(trimmed) · \(codecText)"
        }
        if codecText == "ASS" || codecText == "SSA" || codecText == "SUBRIP" || codecText == "SRT" || codecText == "WEBVTT" || codecText == "MOV_TEXT" {
            let lang = Self.languageName(language)
            let title = name.trimmingCharacters(in: .whitespaces)
            let head: String
            if !title.isEmpty, title != lang, !Self.isGenericTrackName(title, codec: codec) { head = title }
            else { head = lang ?? (codecText == "SUBRIP" ? "SRT" : codecText) }
            return "\(head) · \(codecText == "SUBRIP" ? "SRT" : codecText)"
        }
        let lang = Self.languageName(language)
        let title = name.trimmingCharacters(in: .whitespaces)
        var head: String
        if !title.isEmpty, title != lang, !Self.isGenericTrackName(title, codec: codec) { head = title }
        else if let lang { head = lang }
        else { head = "音轨 \(id)" }
        var parts = [head]
        if isAtmos { parts[0] += " (Atmos)" }
        parts.append(codecText)
        if channels >= 8 { parts.append("7.1") }
        else if channels == 6 { parts.append("5.1") }
        else if channels == 2 { parts.append("立体声") }
        else if channels == 1 { parts.append("单声道") }
        else if channels > 0 { parts.append("\(channels)声道") }
        return parts.joined(separator: " · ")
    }

    private var isAtmosLabel: Bool {
        let low = name.lowercased() + " " + codec.lowercased()
        return low.contains("atmos")
    }

    private static func isGenericTrackName(_ name: String, codec: String) -> Bool {
        let low = name.lowercased()
        return low == codec.lowercased() || low.hasPrefix("track ") || low.hasPrefix("stream ") || low.hasPrefix("音轨") || low.hasPrefix("字幕")
    }

    public static func languageName(_ code: String?) -> String? {
        guard let c = code?.lowercased(), !c.isEmpty, c != "und" else { return nil }
        switch c {
        case "jpn", "ja": return "日语"
        case "chi", "zho", "zh", "cmn": return "中文"
        case "eng", "en": return "英语"
        case "kor", "ko": return "韩语"
        case "fra", "fre", "fr": return "法语"
        case "ger", "deu", "de": return "德语"
        case "spa", "es": return "西班牙语"
        case "rus", "ru": return "俄语"
        default: return c.uppercased()
        }
    }
}

public struct LocalChapter: Identifiable, Equatable {
    public let id: Int
    public let name: String
    public let startSeconds: Double
}

public struct LocalSubtitleRun: Equatable {
    public let text: String
    public let red: UInt8?
    public let green: UInt8?
    public let blue: UInt8?
    public let isBold: Bool
    public let isItalic: Bool
    public let isUnderlined: Bool
    public let isStruckThrough: Bool
    public let fontName: String?
    public let fontSize: Int?

    public init(text: String, red: UInt8? = nil, green: UInt8? = nil, blue: UInt8? = nil,
                isBold: Bool = false, isItalic: Bool = false, isUnderlined: Bool = false,
                isStruckThrough: Bool = false, fontName: String? = nil, fontSize: Int? = nil) {
        self.text = text
        self.red = red
        self.green = green
        self.blue = blue
        self.isBold = isBold
        self.isItalic = isItalic
        self.isUnderlined = isUnderlined
        self.isStruckThrough = isStruckThrough
        self.fontName = fontName
        self.fontSize = fontSize
    }
}

public struct LocalOverlayCue: Identifiable {
    public let id: String
    public let plainText: String
    public let runs: [LocalSubtitleRun]
    public let alignment: Int?
    public let position: CGPoint?
    public let image: UIImage?
    public let imagePosition: CGRect
    public let imageCanvas: CGSize

    public init(id: String, plainText: String, runs: [LocalSubtitleRun], alignment: Int? = nil,
                position: CGPoint? = nil, image: UIImage? = nil,
                imagePosition: CGRect = .zero, imageCanvas: CGSize = .zero) {
        self.id = id
        self.plainText = plainText
        self.runs = runs
        self.alignment = alignment
        self.position = position
        self.image = image
        self.imagePosition = imagePosition
        self.imageCanvas = imageCanvas
    }
}

public struct LocalSavedProgress {
    public var position: Double
    public var duration: Double
    public var audioTrackID: Int?
    /// nil = auto; -1 = off; otherwise TrackInfo.id (100000+index for external).
    public var subtitleTrackID: Int?
    public var externalSubtitleURL: URL?
    public var playbackRate: Double

    public init(position: Double, duration: Double, audioTrackID: Int?, subtitleTrackID: Int?,
                externalSubtitleURL: URL?, playbackRate: Double) {
        self.position = position
        self.duration = duration
        self.audioTrackID = audioTrackID
        self.subtitleTrackID = subtitleTrackID
        self.externalSubtitleURL = externalSubtitleURL
        self.playbackRate = playbackRate
    }
}

public struct LocalProgressSnapshot {
    public let url: URL
    public let position: Double
    public let duration: Double
    public let audioTrackID: Int?
    public let subtitleTrackID: Int?
    public let externalSubtitleURL: URL?
    public let playbackRate: Double
}

public struct LocalMediaDetails {
    public var duration: Double = 0
    public var width: Int = 0
    public var height: Int = 0
    public var frameRate: Double?
    public var videoCodec: String?
    public var containerFormat: String?
    public var audioTracks: [LocalTrack] = []
    public var subtitleTracks: [LocalTrack] = []
    public var chapterCount: Int = 0
}

/// Playback state carried between the universal player and the frame-interpolation player so
/// switching engines never drops position, speed, volume, subtitles or audio selection.
public struct LocalPlayerHandoffState {
    public var time: Double
    public var duration: Double
    public var rate: Double
    public var volume: Double
    public var isMuted: Bool
    public var aspectMode: LocalAspectMode
    public var zoomScale: CGFloat
    public var zoomOffset: CGSize
    public var subtitleIsOff: Bool
    public var externalSubtitleURL: URL?
    public var secondaryExternalSubtitleURL: URL?
    public var embeddedSubtitleLanguage: String?
    public var embeddedSubtitleName: String?
    public var subtitleDelay: Double
    public var subtitleFontScale: Double
    public var audioTrackName: String?
    public var audioTrackLanguage: String?

    public init(time: Double = 0, duration: Double = 0, rate: Double = 1, volume: Double = 1, isMuted: Bool = false,
                aspectMode: LocalAspectMode = .fit, zoomScale: CGFloat = 1, zoomOffset: CGSize = .zero,
                subtitleIsOff: Bool = false, externalSubtitleURL: URL? = nil,
                secondaryExternalSubtitleURL: URL? = nil,
                embeddedSubtitleLanguage: String? = nil, embeddedSubtitleName: String? = nil,
                subtitleDelay: Double = 0, subtitleFontScale: Double = 1,
                audioTrackName: String? = nil, audioTrackLanguage: String? = nil) {
        self.time = time
        self.duration = duration
        self.rate = rate
        self.volume = volume
        self.isMuted = isMuted
        self.aspectMode = aspectMode
        self.zoomScale = zoomScale
        self.zoomOffset = zoomOffset
        self.subtitleIsOff = subtitleIsOff
        self.externalSubtitleURL = externalSubtitleURL
        self.secondaryExternalSubtitleURL = secondaryExternalSubtitleURL
        self.embeddedSubtitleLanguage = embeddedSubtitleLanguage
        self.embeddedSubtitleName = embeddedSubtitleName
        self.subtitleDelay = subtitleDelay
        self.subtitleFontScale = subtitleFontScale
        self.audioTrackName = audioTrackName
        self.audioTrackLanguage = audioTrackLanguage
    }
}

public struct LocalPlaybackConfiguration {
    public var url: URL
    public var title: String
    public var startLandscape: Bool
    public var playlist: [LocalPlaylistItem]
    public var autoLoadExternalSubtitles: Bool
    public var preferExternalSubtitles: Bool
    public var preferredSubtitleLanguage: String
    public var resumePlayback: Bool
    public var backgroundPlayback: Bool
    public var autoPlayNext: Bool
    public var repeatMode: LocalRepeatMode
    public var aspectMode: LocalAspectMode
    public var subtitleFontScale: Double
    public var doubleTapSeekSeconds: Double
    public var forceRestart: Bool
    public var initialStartPosition: Double? = nil
    public var initialHandoff: LocalPlayerHandoffState? = nil
    public var launchNotice: String? = nil

    public init(
        url: URL,
        title: String? = nil,
        startLandscape: Bool = false,
        playlist: [LocalPlaylistItem] = [],
        autoLoadExternalSubtitles: Bool = true,
        preferExternalSubtitles: Bool = true,
        preferredSubtitleLanguage: String = "zh",
        resumePlayback: Bool = true,
        backgroundPlayback: Bool = true,
        autoPlayNext: Bool = true,
        repeatMode: LocalRepeatMode = .list,
        aspectMode: LocalAspectMode = .fit,
        subtitleFontScale: Double = 1.0,
        doubleTapSeekSeconds: Double = 10,
        forceRestart: Bool = false,
        initialStartPosition: Double? = nil,
        initialHandoff: LocalPlayerHandoffState? = nil,
        launchNotice: String? = nil
    ) {
        self.url = url
        self.title = title ?? url.deletingPathExtension().lastPathComponent
        self.startLandscape = startLandscape
        self.playlist = playlist.isEmpty ? [LocalPlaylistItem(url: url)] : playlist
        self.autoLoadExternalSubtitles = autoLoadExternalSubtitles
        self.preferExternalSubtitles = preferExternalSubtitles
        self.preferredSubtitleLanguage = preferredSubtitleLanguage
        self.resumePlayback = resumePlayback
        self.backgroundPlayback = backgroundPlayback
        self.autoPlayNext = autoPlayNext
        self.repeatMode = repeatMode
        self.aspectMode = aspectMode
        self.subtitleFontScale = subtitleFontScale
        self.doubleTapSeekSeconds = doubleTapSeekSeconds
        self.forceRestart = forceRestart
        self.initialStartPosition = initialStartPosition
        self.initialHandoff = initialHandoff
        self.launchNotice = launchNotice
    }
}

public struct LocalPlayerCallbacks {
    public var onClose: (() -> Void)?
    /// Host supplies sidecar subtitles for any item URL in playlist (called per item load).
    public var provideExternalSubtitles: ((URL) -> [LocalExternalSubtitle])?
    public var loadSavedProgress: ((URL) -> LocalSavedProgress?)?
    public var onProgress: ((LocalProgressSnapshot) -> Void)?
    /// Host imports a user-picked external subtitle into its library and returns a persistent local URL.
    public var onImportExternalSubtitle: ((URL) -> URL?)?
    /// Switch to frame-interpolation player (MP4/MOV only), carrying current playback state.
    public var onSwitchToInterpolation: ((LocalPlayerHandoffState) -> Void)?
    public var onBookmarksChanged: (() -> Void)?

    public init() {}
}
