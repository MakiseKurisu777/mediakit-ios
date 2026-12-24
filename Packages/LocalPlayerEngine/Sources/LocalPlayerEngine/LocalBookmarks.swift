import Foundation

public struct LocalBookmark: Codable, Identifiable, Equatable {
    public var id: UUID
    public var filePath: String
    public var time: Double
    public var note: String
    public var createdAt: Date

    public init(id: UUID = UUID(), filePath: String, time: Double, note: String, createdAt: Date = Date()) {
        self.id = id
        self.filePath = filePath
        self.time = time
        self.note = note
        self.createdAt = createdAt
    }
}

final class LocalBookmarkStore {
    private let fileURL: URL
    private let lock = NSLock()

    init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            let dir = base.appendingPathComponent("MediaKitLocalPlayer", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.fileURL = dir.appendingPathComponent("bookmarks.json")
        }
    }

    func all(forFile filePath: String) -> [LocalBookmark] {
        lock.lock(); defer { lock.unlock() }
        return read().filter { $0.filePath == filePath }.sorted { $0.time < $1.time }
    }

    func add(filePath: String, time: Double, note: String) -> LocalBookmark {
        lock.lock(); defer { lock.unlock() }
        var items = read()
        items.removeAll { $0.filePath == filePath && abs($0.time - time) < 1.0 }
        let item = LocalBookmark(filePath: filePath, time: max(0, time), note: note)
        items.append(item)
        write(items)
        return item
    }

    func remove(id: UUID) {
        lock.lock(); defer { lock.unlock() }
        var items = read()
        items.removeAll { $0.id == id }
        write(items)
    }

    private func read() -> [LocalBookmark] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return (try? JSONDecoder().decode([LocalBookmark].self, from: data)) ?? []
    }

    private func write(_ items: [LocalBookmark]) {
        guard let data = try? JSONEncoder().encode(items) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
