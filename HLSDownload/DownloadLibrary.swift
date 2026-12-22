import Foundation
import Combine
import AVFoundation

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
        let folder: Folder?
        let startedInBrowser: Bool
        var state: State = .queued
        var bytesPerSecond: Int64 = 0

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

    struct Folder: Identifiable, Hashable {
        let name: String
        var id: String { name }
    }

    struct Movie: Identifiable, Hashable {
        let url: URL
        let size: Int
        let date: Date
        var folder: Folder? = nil
        var title: String { url.deletingPathExtension().lastPathComponent }
        var id: URL { url }
    }

    struct MovieMetadata {
        var duration: Double?
        var width: Int?
        var height: Int?
        var frameRate: Double?
        var bitrate: Int?

        var dimensions: String? {
            guard let width, let height else { return nil }
            return "\(width) × \(height)"
        }

        static func read(_ movie: Movie) async -> Self {
            let asset = AVURLAsset(url: movie.url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            let seconds = (try? await asset.load(.duration))?.seconds ?? 0
            var metadata = Self()
            if seconds.isFinite, seconds > 0 {
                metadata.duration = seconds
                let bits = Double(movie.size) * 8 / seconds
                if bits.isFinite, bits > 0, bits < Double(Int.max) { metadata.bitrate = Int(bits) }
            }
            if let track = try? await asset.loadTracks(withMediaType: .video).first {
                if let (size, transform) = try? await track.load(.naturalSize, .preferredTransform) {
                    let bounds = CGRect(origin: .zero, size: size).applying(transform).size
                    if bounds.width.isFinite, bounds.height.isFinite, bounds.width >= 1, bounds.height >= 1,
                       bounds.width < 100_000, bounds.height < 100_000 {
                        metadata.width = Int(bounds.width.rounded())
                        metadata.height = Int(bounds.height.rounded())
                    }
                }
                metadata.frameRate = (try? await track.load(.nominalFrameRate)).map(Double.init)
            }
            return metadata
        }
    }

    @Published private(set) var entries: [Entry] = []
    @Published private(set) var latestBrowserDownload: String?
    @Published private(set) var movies: [Movie] = []
    @Published private(set) var folders: [Folder] = []
    @Published private(set) var metadata: [Movie: MovieMetadata] = [:]
    @Published private(set) var backupInProgress = false
    @Published var error: String?
    let downloader = HLSDownloader()
    private let staging = FileManager.default.temporaryDirectory.appendingPathComponent("HLS-Staging", isDirectory: true)
    private var active: (id: UUID, task: Task<Void, Never>)?
    private var activeDestination: URL?

    init() {
        try? FileManager.default.removeItem(at: staging)
        refresh()
    }

    func enqueue(_ choice: StreamChoice, context: RequestContext, title: String, folder: Folder? = nil,
                 startedInBrowser: Bool = false) throws {
        guard !backupInProgress else { throw FolderError.backupInProgress }
        if startedInBrowser { latestBrowserDownload = nil }
        entries.append(Entry(title: Self.cleanTitle(title), choice: choice, context: context,
                             folder: folder, startedInBrowser: startedInBrowser))
        startNext()
    }

    func dismissBrowserCompletion() { latestBrowserDownload = nil }

    func cancel(_ id: UUID) {
        if let active, active.id == id {
            update(id, to: .cancelling)
            active.task.cancel()
        } else {
            update(id, to: .cancelled)
        }
    }

    func retry(_ id: UUID) {
        if let index = entries.firstIndex(where: { $0.id == id }) { entries[index].bytesPerSecond = 0 }
        update(id, to: .queued)
        startNext()
    }

    func dismiss(_ id: UUID) { entries.removeAll { $0.id == id && $0.canRetry } }

    func delete(_ movie: Movie) {
        guard !backupInProgress else { error = FolderError.backupInProgress.localizedDescription; return }
        do {
            try FileManager.default.removeItem(at: movie.url)
            refresh()
        } catch {
            self.error = "无法删除文件。\(error.localizedDescription)"
        }
    }

    func createFolder(named value: String) throws -> Folder {
        guard !backupInProgress else { throw FolderError.backupInProgress }
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        guard !name.isEmpty, !name.hasPrefix("."), name.utf8.count <= 200,
              name.rangeOfCharacter(from: forbidden) == nil else {
            throw FolderError.invalidName
        }
        let folder = Folder(name: name)
        let location = try moviesFolder().appendingPathComponent(name, isDirectory: true)
        guard !FileManager.default.fileExists(atPath: location.path) else {
            throw FolderError.nameTaken
        }
        try FileManager.default.createDirectory(at: location, withIntermediateDirectories: false)
        refresh()
        return folder
    }

    struct MoveResult {
        let completed: Set<URL>
        let error: String?
    }

    func move(_ batch: [Movie], to folder: Folder?) -> MoveResult {
        guard !backupInProgress else { return MoveResult(completed: [], error: FolderError.backupInProgress.localizedDescription) }
        let requested = Set(batch.map(\.id))
        var completed = Set<URL>()
        var firstFailure: String?
        for movie in movies where requested.contains(movie.id) {
            do {
                if movie.folder != folder {
                    let destination = try nextDestination(for: movie.url.lastPathComponent, in: folder)
                    try FileManager.default.moveItem(at: movie.url, to: destination)
                }
                completed.insert(movie.id)
            } catch {
                if firstFailure == nil { firstFailure = error.localizedDescription }
            }
        }
        refresh()
        let omitted = requested.count - completed.count
        let message = omitted > 0
            ? "有 \(omitted) 项未能移动。\(firstFailure ?? "原文件已不在下载列表中。")"
            : nil
        return MoveResult(completed: completed, error: message)
    }

    private enum FolderError: LocalizedError {
        case invalidName, nameTaken, backupInProgress, downloadInProgress

        var errorDescription: String? {
            switch self {
            case .invalidName: "请输入有效的文件夹名称。"
            case .nameTaken: "已经有同名的文件或文件夹。"
            case .backupInProgress: "备份或恢复正在进行，请稍后再试。"
            case .downloadInProgress: "请先等待视频下载结束，或取消正在进行的下载。"
            }
        }
    }

    func refresh() {
        guard !backupInProgress else { return }
        do {
            let root = try children(of: moviesFolder())
            let subfolders: [(Folder, URL)] = root.compactMap { url in
                guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      values.isDirectory == true, values.isSymbolicLink != true else { return nil }
                return (Folder(name: url.lastPathComponent), url)
            }
            folders = subfolders.map { $0.0 }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            let nested = subfolders.flatMap { folder, url in
                (try? children(of: url))?.compactMap { movie(at: $0, in: folder) } ?? []
            }
            movies = (root.compactMap { movie(at: $0, in: nil) } + nested).sorted { $0.date > $1.date }
            let files = Set(movies)
            metadata = metadata.filter { files.contains($0.key) }
        } catch {
            self.error = "无法读取视频目录。\(error.localizedDescription)"
        }
    }

    private func children(of directory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey],
            options: .skipsHiddenFiles)
    }

    private func movie(at url: URL, in folder: Folder?) -> Movie? {
        guard url.pathExtension.lowercased() == "mp4",
              let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]),
              values.isRegularFile == true else { return nil }
        return Movie(url: url, size: values.fileSize ?? 0, date: values.contentModificationDate ?? .distantPast, folder: folder)
    }

    func loadMetadata(for movie: Movie) async {
        guard metadata[movie] == nil else { return }
        let result = await MovieMetadata.read(movie)
        if !Task.isCancelled, movies.contains(movie) { metadata[movie] = result }
    }

    private func startNext() {
        guard !backupInProgress, active == nil, let entry = entries.first(where: \.isQueued)
        else { return }
        update(entry.id, to: .preparing)
        let task = Task { await run(entry) }
        active = (entry.id, task)
    }

    private func run(_ entry: Entry) async {
        let rate = DownloadRate()
        let sampler = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(600))
                guard !Task.isCancelled else { break }
                let speed = rate.sample()
                self?.updateSpeed(entry.id, speed)
            }
        }
        defer { sampler.cancel() }
        do {
            let destination = try nextDestination(for: entry.title + ".mp4", in: entry.folder)
            activeDestination = destination
            try await downloader.download(entry.choice, context: entry.context,
                                          destination: destination,
                                          stagedAt: staging.appendingPathComponent(entry.id.uuidString, isDirectory: true),
                                          rate: rate,
                                          progress: { [weak self] complete, total in
                                              await self?.updateActive(entry.id, to: .downloading(complete, total))
                                          }, onReconnect: { [weak self] complete, total in
                                              await self?.updateActive(entry.id, to: .reconnecting(complete, total))
                                          }, onMerge: { [weak self] in
                                              await self?.updateActive(entry.id, to: .merging)
                                          })
            if entry.startedInBrowser { latestBrowserDownload = destination.deletingPathExtension().lastPathComponent }
            entries.removeAll { $0.id == entry.id }
            refresh()
        } catch {
            let cancelled = Task.isCancelled || error is CancellationError
            update(entry.id, to: cancelled ? .cancelled : .failed(error.localizedDescription))
            if !cancelled {
                let info = error as NSError
                DownloadLog.write("视频下载失败 · \(info.domain) \(info.code)", source: .download, issue: true)
            }
        }
        activeDestination = nil
        active = nil
        startNext()
    }

    private func updateSpeed(_ id: UUID, _ rate: Int64) {
        guard let index = entries.firstIndex(where: { $0.id == id }),
              entries[index].bytesPerSecond != rate else { return }
        entries[index].bytesPerSecond = rate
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

    func beginBackup() throws -> URL {
        guard !backupInProgress else { throw FolderError.backupInProgress }
        guard active == nil else { throw FolderError.downloadInProgress }
        let folder = try moviesFolder()
        backupInProgress = true
        return folder
    }

    func endBackup() {
        backupInProgress = false
        refresh()
        startNext()
    }

    private func moviesFolder() throws -> URL {
        let root = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        let folder = root.appendingPathComponent("MP4", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func nextDestination(for filename: String, in selection: Folder?) throws -> URL {
        let root = try moviesFolder()
        let folder: URL
        if let selection {
            let location = root.appendingPathComponent(selection.name, isDirectory: true)
            let values = try location.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else {
                throw CocoaError(.fileNoSuchFile)
            }
            folder = location
        } else {
            folder = root
        }
        let title = (filename as NSString).deletingPathExtension
        let ext = (filename as NSString).pathExtension
        var result = folder.appendingPathComponent(filename)
        var suffix = 2
        while FileManager.default.fileExists(atPath: result.path) ||
                activeDestination?.path.caseInsensitiveCompare(result.path) == .orderedSame {
            let ending = " (\(suffix)).\(ext)"
            var stem = title
            while stem.utf8.count + ending.utf8.count > 255, !stem.isEmpty { stem.removeLast() }
            result = folder.appendingPathComponent(stem + ending)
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
