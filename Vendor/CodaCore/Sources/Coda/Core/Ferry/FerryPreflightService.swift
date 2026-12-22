import Foundation

/// 上传前预检：封面、歌词、网易云曲库匹配、可用音质与体积估算。
///
/// 这些结果只用于告知用户上传后的实际表现：网易云云盘不接收封面和歌词，
/// 云盘歌曲的封面/歌词完全取决于是否匹配到曲库。
@MainActor
enum FerryPreflightService {
    static func check(_ song: FerrySong) async -> FerryPreflight {
        var result = FerryPreflight()
        result.coverAvailable = song.coverURL != nil
        result.maxQuality = declaredMaxQuality()
        result.estimatedBytes = estimateBytes(duration: song.duration, quality: result.maxQuality)

        async let lyrics = lyricsState(song)
        async let match = catalogMatch(song)
        let (lyricsState, catalog) = await (lyrics, match)

        result.lyricsAvailable = lyricsState.available
        result.lyricsPreview = lyricsState.preview
        result.catalogMatch = catalog
        if lyricsState.failed && catalog == nil {
            result.failure = "预检部分失败，可能是网络或登录态问题"
        }
        return result
    }

    // MARK: - Lyrics

    private static func lyricsState(_ song: FerrySong) async -> (available: Bool, preview: String?, failed: Bool) {
        do {
            let lyric = try await QQMusicAPI.shared.lyric(songmid: song.mid)
            let text = lyric.original?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !text.isEmpty else { return (false, nil, false) }
            let firstLine = text
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .first { line in
                    !line.isEmpty && !line.hasPrefix("[") && !line.contains("作词") && !line.contains("作曲")
                }
            return (true, firstLine.map { String($0.prefix(40)) }, false)
        } catch {
            return (false, nil, true)
        }
    }

    // MARK: - NetEase catalogue

    private static func catalogMatch(_ song: FerrySong) async -> FerryCatalogMatch? {
        guard NeteaseClient.shared.isLoggedIn else { return nil }
        let keyword = "\(song.name) \(song.artistList.first ?? song.artists)"
        guard let result = try? await NeteaseAPI.searchNeteaseCatalog(keyword, limit: 12),
              let candidates = result.songs else { return nil }

        let wantedName = normalize(song.name)
        let wantedArtists = song.artistList.map(normalize)
        let chosen = candidates.first { candidate in
            let candidateName = normalize(candidate.name)
            let nameOK = candidateName == wantedName
                || candidateName.contains(wantedName)
                || wantedName.contains(candidateName)
            guard nameOK else { return false }
            let artistText = normalize(candidate.artistNames)
            let artistOK = wantedArtists.contains { !$0.isEmpty && artistText.contains($0) }
            guard artistOK else { return false }
            return abs(candidate.duration - song.duration) <= 10
        }
        guard let chosen else { return nil }
        return FerryCatalogMatch(
            songID: chosen.id,
            name: chosen.name,
            artist: chosen.artistNames,
            album: chosen.album.name,
            coverURL: chosen.album.picUrl.flatMap(URL.init(string:)),
            duration: chosen.duration
        )
    }

    private static func normalize(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    // MARK: - Declared capabilities

    static func declaredQualities() -> [AudioQuality] {
        var qualities = Set<AudioQuality>()
        for source in CustomSourceStore.shared.enabledSources {
            let tokens = source.capabilities?["tx"] ?? []
            for token in tokens {
                switch token {
                case "128k": qualities.insert(.standard)
                case "320k", "192k": qualities.insert(.exhigh)
                case "flac": qualities.insert(.lossless)
                case "flac24bit", "hires": qualities.insert(.hires)
                default: break
                }
            }
        }
        return AudioQuality.allCases.filter { qualities.contains($0) }
            .filter { [.standard, .higher, .exhigh, .lossless, .hires].contains($0) }
    }

    static func declaredMaxQuality() -> AudioQuality? {
        let order: [AudioQuality] = [.standard, .higher, .exhigh, .lossless, .hires]
        return order.last { declaredQualities().contains($0) }
    }

    private static func estimateBytes(duration: TimeInterval, quality: AudioQuality?) -> Int64? {
        guard duration > 0, let quality else { return nil }
        let kbps: Double
        switch quality {
        case .standard: kbps = 128
        case .higher: kbps = 192
        case .exhigh: kbps = 320
        case .lossless: kbps = 900
        case .hires, .jyeffect, .sky, .jymaster: kbps = 1500
        }
        return Int64(duration * kbps * 1000 / 8)
    }

    /// 只在用户点「测试解析」时调用：真正跑一次音源解析，报告应答的脚本与音质。
    static func probeSource(_ song: FerrySong, quality: AudioQuality,
                            only scriptID: String? = nil) async -> (source: String, quality: String)? {
        let source = CustomUnblockSource()
        guard await source.isAvailable() else { return nil }
        var query = UnblockQuery(origin: .qq, title: song.name, artists: song.artistList,
                                 album: song.album, durationMS: Int(song.duration * 1000))
        query.qqMid = song.mid
        query.qqMediaMid = song.mediaMid
        query.platformSongID = song.id
        guard let result = try? await source.resolveWithSource(query, quality: quality, only: scriptID) else { return nil }
        let qualityText = result.stream.title ?? result.stream.quality?.displayName ?? "未知音质"
        return (result.source, qualityText)
    }
}
