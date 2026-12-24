import Foundation

enum LocalMediaChecks {
    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() {
            fputs("FAIL: \(message)\n", stderr)
            exit(1)
        }
    }

    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("LocalMediaChecks-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // 1. Video extension coverage
        for ext in ["mkv", "MKV", "Mp4", "mov", "webm", "avi", "rmvb", "flv", "ts", "m2ts", "wmv"] {
            expect(MediaFileSupport.isVideo(URL(fileURLWithPath: "/tmp/番剧 第01集.\(ext)")), "should accept .\(ext)")
        }
        for ext in ["txt", "jpg", "ass", "srt", "nfo", "zip"] {
            expect(!MediaFileSupport.isVideo(URL(fileURLWithPath: "/tmp/a.\(ext)")), "should reject .\(ext) as video")
        }
        expect(MediaFileSupport.isVideo(URL(fileURLWithPath: "/tmp/a.MKV")), "uppercase MKV")
        expect(!MediaFileSupport.isVideo(URL(fileURLWithPath: "/tmp/.hidden.mkv")), "hidden file ignored")

        // 2. Engine routing
        expect(MediaFileSupport.resolvedEngine(for: URL(fileURLWithPath: "/tmp/a.mkv")) == .universal, "MKV must route universal")
        expect(MediaFileSupport.resolvedEngine(for: URL(fileURLWithPath: "/tmp/a.mp4")) == .interpolation, "MP4 default interpolation")
        expect(MediaFileSupport.resolvedEngine(for: URL(fileURLWithPath: "/tmp/a.mp4"), forceUniversal: true) == .universal, "forceUniversal wins")
        expect(MediaFileSupport.resolvedEngine(for: URL(fileURLWithPath: "/tmp/a.mp4"), preferred: .universal) == .universal, "pref universal")
        expect(MediaFileSupport.resolvedEngine(for: URL(fileURLWithPath: "/tmp/a.mkv"), preferred: .interpolation) == .universal, "MKV never AVPlayer")

        // 3. Sidecar subtitle matching
        let video = root.appendingPathComponent("[字幕组] 某番剧 - 01 [1080p].mkv")
        try Data("fake".utf8).write(to: video)
        let exactSRT = root.appendingPathComponent("[字幕组] 某番剧 - 01 [1080p].srt")
        let chsASS = root.appendingPathComponent("[字幕组] 某番剧 - 01 [1080p].chs.ass")
        let jpASS = root.appendingPathComponent("[字幕组] 某番剧 - 01 [1080p].jp.ass")
        let wrongEp = root.appendingPathComponent("[字幕组] 某番剧 - 02 [1080p].srt")
        let suffixSpace = root.appendingPathComponent("[字幕组] 某番剧 - 01 [1080p]【简日】.ass")
        for f in [exactSRT, chsASS, jpASS, wrongEp, suffixSpace] { try Data("1".utf8).write(to: f) }

        let matches = MediaFileSupport.externalSubtitles(for: video, preferredLanguage: "zh")
        let names = matches.map { $0.url.lastPathComponent }
        expect(matches.count == 4, "expected 4 matching sidecars, got \(names)")
        expect(!names.contains(wrongEp.lastPathComponent), "episode 02 subtitle must not match episode 01")
        expect(names.contains(chsASS.lastPathComponent), "chs.ass matched")
        expect(matches.first?.url.lastPathComponent == chsASS.lastPathComponent, "preferred zh sidecar should come first, got \(names)")

        // 4. Relative paths and sibling natural order
        let doc = root.appendingPathComponent("Documents", isDirectory: true)
        let season = doc.appendingPathComponent("番剧/第二季", isDirectory: true)
        try fm.createDirectory(at: season, withIntermediateDirectories: true)
        for name in ["第10集.mkv", "第2集.mkv", "第1集.mkv"] {
            try Data().write(to: season.appendingPathComponent(name))
        }
        let siblings = MediaFileSupport.siblingVideos(for: season.appendingPathComponent("第2集.mkv"))
        expect(siblings.map(\.lastPathComponent) == ["第1集.mkv", "第2集.mkv", "第10集.mkv"], "natural episode order: \(siblings.map(\.lastPathComponent))")
        expect(MediaFileSupport.relativePath(of: season.appendingPathComponent("第1集.mkv"), under: doc) == "番剧/第二季/第1集.mkv", "relative path")
        expect(MediaFileSupport.relativePath(of: root.appendingPathComponent("outside.mkv"), under: doc) == nil, "outside path nil")

        // 5. Progress persistence + resume policy + external subtitle ref
        expect(PlaybackHistoryStore.shouldResume(position: 120, duration: 600), "resume at 120/600")
        expect(!PlaybackHistoryStore.shouldResume(position: 3, duration: 600), "too early -> from 0")
        expect(!PlaybackHistoryStore.shouldResume(position: 590, duration: 600), "near end -> from 0")
        let storeURL = root.appendingPathComponent("history/store.json")
        let store = PlaybackHistoryStore(fileURL: storeURL)
        let videoRel = "番剧/第二季/第1集.mkv"
        let sidecar = season.appendingPathComponent("第1集.zh-CN.ass")
        try Data("1".utf8).write(to: sidecar)
        let ref = PlaybackProgressRecord.makeExternalSubtitleRef(url: sidecar, videoURL: season.appendingPathComponent("第1集.mkv"), documentsURL: doc)
        store.recordPlayback(relativePath: videoRel, position: 42, duration: 300, audioTrackID: 1, subtitleTrackID: -1, externalSubtitleRef: ref, playbackRate: 1.5)
        let reloaded = PlaybackHistoryStore(fileURL: storeURL)
        let rec = reloaded.progress(relativePath: videoRel)
        expect(rec?.position == 42 && rec?.audioTrackID == 1 && rec?.subtitleTrackID == -1 && rec?.playbackRate == 1.5, "progress persisted")
        expect(rec?.externalSubtitleURL(videoURL: season.appendingPathComponent("第1集.mkv"), documentsURL: doc, sidecars: [])?.standardizedFileURL.path == sidecar.standardizedFileURL.path, "subtitle ref resolves")

        // 6. Bookmarks and non-destructive merge
        let bm = reloaded.addBookmark(relativePath: videoRel, seconds: 65)
        expect(reloaded.bookmarks(relativePath: videoRel).contains(where: { $0.id == bm.id && $0.label == "01:05" }), "bookmark label mm:ss")
        reloaded.recordPlayback(relativePath: videoRel, position: 99, duration: 300)
        let data = try reloaded.exportData()!
        let fresh = PlaybackHistoryStore(fileURL: root.appendingPathComponent("other.json"))
        let n = try fresh.importData(data)
        expect(n == 1 && fresh.progress(relativePath: videoRel)?.position == 99, "merge/import preserves newer progress")
        // Older import must not overwrite newer local progress.
        store.recordPlayback(relativePath: videoRel, position: 150, duration: 300)
        _ = try store.importData(data)
        expect(store.progress(relativePath: videoRel)?.position == 150, "import must not overwrite newer local progress")
        expect(store.bookmarks(relativePath: videoRel).count == 1, "bookmark merged once without duplicates")

        print("LocalMediaChecks passed.")
    }

    static func runMain() {
        do { try main() } catch { fputs("FAIL error: \(error)\n", stderr); exit(1) }
    }
}

LocalMediaChecks.runMain()
