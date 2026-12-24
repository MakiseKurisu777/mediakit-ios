import Foundation
import UIKit
import AetherEngine

extension Notification.Name {
    public static let mediaKitExternalSubtitleOpened = Notification.Name("local.mediakit.externalSubtitleOpened")
}

extension LocalPlaybackSession {
    public static var supportsPiP: Bool { PictureInPictureSession.isSupported }

    public func transitionSheet(to next: PlayerSheet) {
        openSheet(nil)
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 280_000_000)
            guard !Task.isCancelled else { return }
            self?.openSheet(next)
        }
    }

    public func removeExternalTrackByID(_ trackID: Int) async {
        let base = AetherEngine.externalSubtitleTrackIDBase
        guard trackID >= base else { return }
        let idx = trackID - base
        guard externalSubtitles.indices.contains(idx) else { return }
        await removeExternalSubtitle(url: externalSubtitles[idx].url)
    }

    public func externalURLForTrackID(_ trackID: Int) -> URL? {
        let base = AetherEngine.externalSubtitleTrackIDBase
        let idx = trackID - base
        guard trackID >= base, externalSubtitles.indices.contains(idx) else { return nil }
        return externalSubtitles[idx].url
    }

    public var isCurrentExternalSubtitleSelected: Bool {
        guard let id = activeSubtitleTrackID, id >= externalBaseValue else { return false }
        return externalSubtitles.indices.contains(id - externalBaseValue)
    }

    private var externalBaseValue: Int { AetherEngine.externalSubtitleTrackIDBase }

    public var fileSizeText: String {
        let values = try? currentURL.resourceValues(forKeys: [.fileSizeKey])
        let bytes = values?.fileSize ?? 0
        guard bytes > 0 else { return "未知" }
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    public var currentChapterName: String? {
        guard !chapters.isEmpty else { return nil }
        let current = chapters.last(where: { $0.startSeconds <= currentTime + 0.5 }) ?? chapters.first
        return current?.name
    }

    public var abStatusText: String {
        if abStart != nil && abEnd != nil { return "A-B 循环中" }
        if abStart != nil { return "已标 A 点（待标 B）" }
        return "未开启"
    }

    public var statusProbeSummary: String {
        let phaseText: String
        switch phase {
        case .idle: phaseText = "idle"
        case .loading: phaseText = "loading"
        case .playing: phaseText = "playing"
        case .paused: phaseText = "paused"
        case .seeking: phaseText = "seeking"
        case .ended: phaseText = "ended"
        case .error(let m): phaseText = "error:\(m.prefix(40))"
        }
        return [
            "phase=\(phaseText)",
            "playing=\(isPlaying ? 1 : 0)",
            String(format: "t=%.2f", currentTime),
            String(format: "dur=%.1f", duration),
            "size=\(videoSizeText)",
            "sub=\(activeSubtitleTrackID.map(String.init) ?? "-1")",
            "sub2=\(activeSecondarySubtitleTrackID.map(String.init) ?? "-1")",
            "sub2Ext=\(secondaryExternalName ?? "")",
            "audio=\(activeAudioTrackID.map(String.init) ?? "-1")",
            "trackCountA=\(audioTracks.count)",
            "trackCountS=\(subtitleTracks.count)",
            String(format: "rate=%.2f", rate),
            String(format: "vol=%.2f", isMuted ? 0 : volume),
            "aspect=\(aspect.rawValue)",
            String(format: "zoom=%.2f", Double(zoomScale)),
            "repeat=\(repeatMode.rawValue)",
            "ab=\(abStart != nil ? (abEnd != nil ? "AB" : "A") : "off")",
            "lock=\(isLocked ? 1 : 0)",
            "stats=\(statsVisible ? 1 : 0)",
            "pip=\(pipIsActive ? 1 : 0)",
            String(format: "subDelay=%.2f", subtitleDelay),
            String(format: "audDelay=%.2f", audioDelay),
            "index=\(currentIndex)",
            "count=\(playlist.count)",
            "bookmarks=\(bookmarks.count)",
            "chapters=\(chapters.count)",
            "err=\(loadErrorMessage ?? "")"
        ].joined(separator: "|")
    }

    public var cueProbeSummary: String {
        let p = primaryOverlay.map { $0.plainText }.joined(separator: "\n")
        let s = secondaryOverlay.map { $0.plainText }.joined(separator: "\n")
        return "P[\(p)]S[\(s)]"
    }

    public func teardownPlayback() {
        saveProgressNow()
        UIApplication.shared.isIdleTimerDisabled = false
        engine?.stop()
    }

    @MainActor
    public static func renderScreenshot(of view: UIView, extraOverlay: UIView? = nil) -> UIImage {
        let renderer = UIGraphicsImageRenderer(bounds: view.bounds)
        return renderer.image { context in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
    }
}
