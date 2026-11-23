import Foundation
import Combine

@MainActor
final class DownloadLibrary: ObservableObject {
    struct Entry: Identifiable {
        enum State {
            case queued, preparing, downloading(Int, Int), reconnecting(Int, Int), merging, cancelling, cancelled, failed(String)
        }

        let id = UUID()
        let title: String
        let choice: StreamChoice
        let context: RequestContext
        var state: State = .queued

        var canRetry: Bool {
            switch state {
            case .cancelled, .failed: true
            default: false
            }
        }

        var isQueued: Bool {
            if case .queued = state { return true }
            return false
        }
    }

    struct Movie: Identifiable {
        let url: URL
        let size: Int
        let date: Date
        var title: String { url.deletingPathExtension().lastPathComponent }
        var id: URL { url }
    }

    @Published private(set) var entries: [Entry] = []
    @Published private(set) var movies: [Movie] = []
    @Published var error: String?
    let downloader = HLSDownloader()
    private let staging = FileManager.default.temporaryDirectory.appendingPathComponent("HLS-Staging", isDirectory: true)
    private var active: (id: UUID, task: Task<Void, Never>)?

    init() {
        try? FileManager.default.removeItem(at: staging)
        refresh()
    }

    func enqueue(_ choice: StreamChoice, context: RequestContext, title: String) {
        entries.append(Entry(title: Self.cleanTitle(title), choice: choice, context: context))
        startNext()
    }

    func cancel(_ id: UUID) {
        if let active, active.id == id {
            update(id, to: .cancelling)
            active.task.cancel()
        } else {
            update(id, to: .cancelled)
        }
    }

    func retry(_ id: UUID) {
        update(id, to: .queued)
        startNext()
    }

    func dismiss(_ id: UUID) { entries.removeAll { $0.id == id && $0.canRetry } }

    func delete(_ movie: Movie) {
        do {
            try FileManager.default.removeItem(at: movie.url)
            refresh()
        } catch {
            self.error = "无法删除文件。\(error.localizedDescription)"
        }
    }

    func refresh() {
        do {
            let urls = try FileManager.default.contentsOfDirectory(at: moviesFolder(),
                        includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey],
                        options: [.skipsHiddenFiles])
            movies = urls.compactMap { url in
                guard url.pathExtension.lowercased() == "mp4",
                      let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]),
                      values.isRegularFile == true else { return nil }
                return Movie(url: url, size: values.fileSize ?? 0, date: values.contentModificationDate ?? .distantPast)
            }.sorted { $0.date > $1.date }
        } catch {
            self.error = "无法读取视频目录。\(error.localizedDescription)"
        }
    }

    private func startNext() {
        guard active == nil, let entry = entries.first(where: \.isQueued)
        else { return }
        update(entry.id, to: .preparing)
        let task = Task { await run(entry) }
        active = (entry.id, task)
    }

    private func run(_ entry: Entry) async {
        do {
            try await downloader.download(entry.choice, context: entry.context,
                                          destination: nextDestination(for: entry.title),
                                          stagedAt: staging.appendingPathComponent(entry.id.uuidString, isDirectory: true),
                                          progress: { [weak self] complete, total in
                                              await self?.updateActive(entry.id, to: .downloading(complete, total))
                                          }, onReconnect: { [weak self] complete, total in
                                              await self?.updateActive(entry.id, to: .reconnecting(complete, total))
                                          }, onMerge: { [weak self] in
                                              await self?.updateActive(entry.id, to: .merging)
                                          })
            entries.removeAll { $0.id == entry.id }
            refresh()
        } catch {
            let cancelled = Task.isCancelled || error is CancellationError
            update(entry.id, to: cancelled ? .cancelled : .failed(error.localizedDescription))
        }
        active = nil
        startNext()
    }

    private func updateActive(_ id: UUID, to state: Entry.State) {
        guard let current = entries.first(where: { $0.id == id }) else { return }
        if case .cancelling = current.state { return }
        update(id, to: state)
    }

    private func update(_ id: UUID, to state: Entry.State) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].state = state
    }

    private func moviesFolder() throws -> URL {
        let root = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        let folder = root.appendingPathComponent("MP4", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func nextDestination(for title: String) throws -> URL {
        let folder = try moviesFolder()
        var result = folder.appendingPathComponent(title + ".mp4")
        var suffix = 2
        while FileManager.default.fileExists(atPath: result.path) {
            result = folder.appendingPathComponent("\(title) (\(suffix)).mp4")
            suffix += 1
        }
        return result
    }

    private static func cleanTitle(_ title: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        let text = title.components(separatedBy: forbidden).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        var result = ""
        for character in text.prefix(48) {
            guard result.utf8.count + String(character).utf8.count <= 140 else { break }
            result.append(character)
        }
        return result.isEmpty ? "HLS 视频" : result
    }
}
