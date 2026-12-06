import Foundation

/// One QQ catalogue entry, reduced to what search, preflight and transfer need.
struct FerrySong: Identifiable, Hashable, Sendable {
    let id: Int
    let mid: String
    let mediaMid: String?
    let name: String
    let artists: String
    let album: String
    let duration: TimeInterval
    let coverURL: URL?
    let fee: Int

    init?(song: ProviderSong) {
        guard song.source == .qq, let mid = song.qqMid, !mid.isEmpty else { return nil }
        self.init(id: song.id, mid: mid, mediaMid: song.qqMediaMid, name: song.name,
                  artists: song.artists, album: song.album, duration: song.duration,
                  coverURL: song.coverURL, fee: song.fee)
    }

    init(id: Int, mid: String, mediaMid: String?, name: String, artists: String,
         album: String, duration: TimeInterval, coverURL: URL?, fee: Int) {
        self.id = id
        self.mid = mid
        self.mediaMid = mediaMid
        self.name = name
        self.artists = artists
        self.album = album
        self.duration = duration
        self.coverURL = coverURL
        self.fee = fee
    }

    var artistList: [String] {
        artists.split(whereSeparator: { $0 == "/" || $0 == "、" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    var displayName: String { artists.isEmpty ? name : "\(name) - \(artists)" }
    var isPaid: Bool { fee != 0 }
}

/// The NetEase catalogue entry a cloud upload would match against.
struct FerryCatalogMatch: Sendable, Equatable {
    let songID: Int
    let name: String
    let artist: String
    let album: String
    let coverURL: URL?
    let duration: TimeInterval
}

/// Everything the confirmation sheet shows before a byte is uploaded.
struct FerryPreflight: Sendable, Equatable {
    var coverAvailable = false
    var lyricsAvailable = false
    var lyricsPreview: String?
    var catalogMatch: FerryCatalogMatch?
    var maxQuality: AudioQuality?
    var estimatedBytes: Int64?
    var failure: String?
    var checkedAt = Date()

    /// True when the cloud copy will show a cover, lyrics and can be collected.
    var willMatchCatalog: Bool { catalogMatch != nil }
}
