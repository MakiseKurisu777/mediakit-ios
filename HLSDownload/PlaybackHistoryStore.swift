import Foundation

struct PlaybackProgressRecord: Codable, Equatable {
    var relativePath: String
    var position: Double
    var duration: Double
    var updatedAt: Date
    var playCount: Int
    var audioTrackID: Int?
    /// nil = follow default/auto rule; -1 = user explicitly turned subtitles off; otherwise TrackInfo.id.
    var subtitleTrackID: Int?
    /// Either "documents:<relativePath>" or "name:<lastPathComponent>".
    var externalSubtitleRef: String?
    var playbackRate: Double

    var fraction: Double {
        guard duration > 0, position.isFinite else { return 0 }
        return min(1, max(0, position / duration))
    }

    var shouldResume: Bool {
        PlaybackHistoryStore.shouldResume(position: position, duration: duration)
    }

    func externalSubtitleURL(videoURL: URL, documentsURL: URL, sidecars: [MediaFileSupport.SubtitleMatch]) -> URL? {
        guard let ref = externalSubtitleRef else { return nil }
        if ref.hasPrefix("documents:") {
            let rel = String(ref.dropFirst("documents:".count))
            let candidate = documentsURL.appendingPathComponent(rel)
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        } else if ref.hasPrefix("name:") {
            let name = String(ref.dropFirst("name:".count))
            if let match = sidecars.first(where: { $0.url.lastPathComponent == name }) { return match.url }
        }
        return nil
    }

    static func makeExternalSubtitleRef(url: URL, videoURL: URL, documentsURL: URL) -> String {
        if let rel = MediaFileSupport.relativePath(of: url, under: documentsURL) {
            return "documents:" + rel
        }
        return "name:" + url.lastPathComponent
    }
}

struct PlaybackBookmark: Codable, Equatable, Identifiable {
    var id: UUID
    var relativePath: String
    var seconds: Double
    var label: String
    var createdAt: Date
}

/// Thread-safe JSON store for playback progress and time-point bookmarks.
final class PlaybackHistoryStore {
    static let shared = PlaybackHistoryStore()

    private struct StoreFile: Codable {
        var version = 1
        var progress: [String: PlaybackProgressRecord] = [:]
        var bookmarks: [PlaybackBookmark] = []
    }

    private let fileURL: URL
    private let lock = NSLock()
    private var state: StoreFile

    init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.fileURL = base.appendingPathComponent("MediaKitPlayback/playback-history.json")
        }
        if let data = try? Data(contentsOf: self.fileURL),
           let decoded = try? JSONDecoder().decode(StoreFile.self, from: data) {
            self.state = decoded
        } else {
            self.state = StoreFile()
        }
    }

    static var defaultDocumentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
    }

    static func shouldResume(position: Double, duration: Double) -> Bool {
        guard position.isFinite, position >= 5, position >= 0 else { return false }
        if duration.isFinite, duration > 0, duration - position <= 15 { return false }
        return true
    }

    static func resumeTarget(for record: PlaybackProgressRecord?) -> Double? {
        guard let record, record.shouldResume else { return nil }
        return record.position
    }

    func progress(relativePath: String) -> PlaybackProgressRecord? {
        lock.lock(); defer { lock.unlock() }
        return state.progress[relativePath]
    }

    func progress(for url: URL, documentsURL: URL = defaultDocumentsURL) -> PlaybackProgressRecord? {
        let key = MediaFileSupport.relativePath(of: url, under: documentsURL) ?? url.lastPathComponent
        return progress(relativePath: key)
    }

    @discardableResult
    func recordPlayback(relativePath: String, position: Double, duration: Double,
                        audioTrackID: Int? = nil, subtitleTrackID: Int? = nil,
                        externalSubtitleRef: String? = nil, clearExternalSubtitle: Bool = false,
                        playbackRate: Double = 1.0,
                        bumpPlayCount: Bool = false) -> PlaybackProgressRecord {
        lock.lock(); defer { lock.unlock() }
        var record = state.progress[relativePath] ?? PlaybackProgressRecord(
            relativePath: relativePath, position: 0, duration: 0, updatedAt: Date(),
            playCount: 0, audioTrackID: nil, subtitleTrackID: nil, externalSubtitleRef: nil, playbackRate: 1.0
        )
        if position.isFinite, position >= 0 { record.position = position }
        if duration.isFinite, duration > 0 { record.duration = duration }
        record.updatedAt = Date()
        if bumpPlayCount || record.playCount == 0 { record.playCount += 1 }
        if let audioTrackID { record.audioTrackID = audioTrackID }
        if let subtitleTrackID { record.subtitleTrackID = subtitleTrackID }
        if clearExternalSubtitle { record.externalSubtitleRef = nil }
        else if let externalSubtitleRef { record.externalSubtitleRef = externalSubtitleRef }
        if playbackRate.isFinite, playbackRate > 0 { record.playbackRate = playbackRate }
        state.progress[relativePath] = record
        persistLocked()
        return record
    }

    func clearProgress(relativePath: String) {
        lock.lock(); defer { lock.unlock() }
        state.progress.removeValue(forKey: relativePath)
        persistLocked()
    }

    func recent(limit: Int = 50) -> [PlaybackProgressRecord] {
        lock.lock(); defer { lock.unlock() }
        return state.progress.values.sorted { $0.updatedAt > $1.updatedAt }.prefix(max(0, limit)).map { $0 }
    }

    func bookmarks(relativePath: String) -> [PlaybackBookmark] {
        lock.lock(); defer { lock.unlock() }
        return state.bookmarks.filter { $0.relativePath == relativePath }.sorted { $0.seconds < $1.seconds }
    }

    @discardableResult
    func addBookmark(relativePath: String, seconds: Double, label: String? = nil) -> PlaybackBookmark {
        let item = PlaybackBookmark(
            id: UUID(), relativePath: relativePath, seconds: max(0, seconds),
            label: label ?? MediaFileSupport.formatSeconds(seconds), createdAt: Date()
        )
        lock.lock(); defer { lock.unlock() }
        state.bookmarks.removeAll { $0.relativePath == relativePath && abs($0.seconds - item.seconds) < 1.0 }
        state.bookmarks.append(item)
        persistLocked()
        return item
    }

    func removeBookmark(id: UUID) {
        lock.lock(); defer { lock.unlock() }
        state.bookmarks.removeAll { $0.id == id }
        persistLocked()
    }

    func exportData() -> Data? {
        lock.lock(); defer { lock.unlock() }
        return try? JSONEncoder().encode(state)
    }

    @discardableResult
    func importData(_ data: Data) throws -> Int {
        let incoming = try JSONDecoder().decode(StoreFile.self, from: data)
        lock.lock(); defer { lock.unlock() }
        for (key, record) in incoming.progress {
            if let existing = state.progress[key], existing.updatedAt >= record.updatedAt { continue }
            state.progress[key] = record
        }
        var bookmarkIDs = Set(state.bookmarks.map(\.id))
        for item in incoming.bookmarks where !bookmarkIDs.contains(item.id) {
            state.bookmarks.append(item)
            bookmarkIDs.insert(item.id)
        }
        persistLocked()
        return incoming.progress.count
    }

    private func persistLocked() {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(state)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // Playback must never be interrupted by history persistence failures.
        }
    }
}
