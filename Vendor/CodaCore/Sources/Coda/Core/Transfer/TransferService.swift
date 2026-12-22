import AVFoundation
import Foundation

/// A QQ track reduced to what the transfer pipeline needs.
///
/// Search results are `ProviderSong`s; this type is the stable, UI-facing
/// snapshot so a queued transfer does not hold on to a whole provider model.
struct TransferSong: Identifiable, Hashable, Sendable {
    let id: Int
    let mid: String
    let mediaMid: String?
    let name: String
    let artists: String
    let album: String
    let duration: TimeInterval
    let coverURL: URL?

    init?(song: ProviderSong) {
        guard song.source == .qq, let mid = song.qqMid, !mid.isEmpty else { return nil }
        id = song.id
        self.mid = mid
        mediaMid = song.qqMediaMid
        name = song.name
        artists = song.artists
        album = song.album
        duration = song.duration
        coverURL = song.coverURL
    }

    init(id: Int, mid: String, mediaMid: String?, name: String, artists: String,
         album: String, duration: TimeInterval, coverURL: URL?) {
        self.id = id
        self.mid = mid
        self.mediaMid = mediaMid
        self.name = name
        self.artists = artists
        self.album = album
        self.duration = duration
        self.coverURL = coverURL
    }

    /// QQ returns several singers joined by a slash.
    var artistList: [String] {
        artists.split(whereSeparator: { $0 == "/" || $0 == "、" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    var displayName: String {
        artists.isEmpty ? name : "\(name) - \(artists)"
    }
}

enum TransferStage: Equatable {
    case waiting
    case resolving
    case downloading(received: Int64, expected: Int64)
    case uploading
    case finished
    case failed(String)

    var isTerminal: Bool {
        switch self {
        case .finished, .failed: return true
        default: return false
        }
    }
}

struct TransferTask: Identifiable {
    let id = UUID()
    let song: TransferSong
    var stage: TransferStage = .waiting
    /// What the source actually served, e.g. "320k · 9.8 MB".
    var detail: String?
    var startedAt = Date()
}

enum TransferFailure: LocalizedError {
    case noSource
    case noStream
    case previewOnly
    case http(Int)
    case emptyFile
    case durationMismatch(got: Double, expected: Double)
    case lowBitrate(Int)
    case needLogin

    var errorDescription: String? {
        switch self {
        case .noSource: return "还没有启用的第三方音源，请先到设置里导入"
        case .noStream: return "音源没有返回可播放地址"
        case .previewOnly: return "音源只返回了试听片段，已丢弃"
        case .http(let code): return "下载失败（HTTP \(code)）"
        case .emptyFile: return "下载到的文件为空"
        case .durationMismatch(let got, let expected):
            return String(format: "时长不符（拿到 %.0f 秒，应为 %.0f 秒），可能是片段或错歌", got, expected)
        case .lowBitrate(let rate): return "码率过低（\(rate / 1000)kbps，疑似试听片段）"
        case .needLogin: return "请先登录网易云音乐"
        }
    }
}

/// Serial transfer queue: QQ track → custom source stream → file → NetEase cloud.
///
/// Deliberately independent of `DownloadManager`: that path verifies a NetEase
/// supplied MD5 before the bytes arrive, while a third-party stream only has a
/// checksum after the download finishes.
@MainActor
final class TransferCoordinator: ObservableObject {
    static let shared = TransferCoordinator()

    @Published private(set) var tasks: [TransferTask] = []
    @Published private(set) var isRunning = false
    /// Set when the queue stops because NetEase is not signed in.
    @Published private(set) var stalledReason: String?

    private var queue: [(song: TransferSong, taskID: UUID)] = []
    private var quality: AudioQuality = .exhigh
    private var worker: Task<Void, Never>?

    private init() {}

    var pendingCount: Int { queue.count + (isRunning ? 1 : 0) }

    func enqueue(_ songs: [TransferSong], quality: AudioQuality) {
        guard !songs.isEmpty else { return }
        stalledReason = nil
        self.quality = quality
        for song in songs {
            let task = TransferTask(song: song)
            tasks.insert(task, at: 0)
            queue.append((song, task.id))
        }
        startIfNeeded()
    }

    func clearFinished() {
        tasks.removeAll { $0.stage.isTerminal }
    }

    func cancelAll() {
        queue.removeAll()
        worker?.cancel()
        worker = nil
        isRunning = false
        for index in tasks.indices where !tasks[index].stage.isTerminal {
            tasks[index].stage = .failed("已取消")
        }
    }

    private func startIfNeeded() {
        guard worker == nil else { return }
        worker = Task { [weak self] in
            await self?.drain()
        }
    }

    private func drain() async {
        isRunning = true
        defer {
            isRunning = false
            worker = nil
            // An enqueue that landed between the loop check and here would
            // otherwise sit in the queue with no worker to pick it up.
            if !queue.isEmpty { startIfNeeded() }
        }
        while !Task.isCancelled, !queue.isEmpty {
            let item = queue.removeFirst()
            do {
                try await process(item.song, taskID: item.taskID)
            } catch is CancellationError {
                update(item.taskID) { $0.stage = .failed("已取消") }
                return
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                update(item.taskID) { $0.stage = .failed(message) }
                if let failure = error as? TransferFailure, case .needLogin = failure {
                    stalledReason = message
                    queue.removeAll()
                    return
                }
            }
        }
    }

    private func process(_ song: TransferSong, taskID: UUID) async throws {
        guard NeteaseClient.shared.isLoggedIn else { throw TransferFailure.needLogin }

        update(taskID) { $0.stage = .resolving }
        let stream = try await resolve(song, quality: quality)
        try Task.checkCancellation()

        if let bitrate = stream.bitrate, bitrate < 96_000 {
            throw TransferFailure.lowBitrate(bitrate)
        }

        update(taskID) {
            $0.stage = .downloading(received: 0, expected: 0)
            $0.detail = [stream.title, stream.quality?.displayName].compactMap { $0 }.first
        }
        let file = try await download(stream.url, song: song, taskID: taskID)
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

        try await validate(file: file, song: song)
        try Task.checkCancellation()

        update(taskID) { $0.stage = .uploading }
        try await NeteaseAPI.cloudUploadToNetease(
            fileAt: file,
            metadata: CloudUploadMetadata(title: song.name, artist: song.artists, album: song.album)
        )
        update(taskID) { $0.stage = .finished }
    }

    private func resolve(_ song: TransferSong, quality: AudioQuality) async throws -> UnblockStream {
        let source = CustomUnblockSource()
        guard await source.isAvailable() else { throw TransferFailure.noSource }
        var query = UnblockQuery(origin: .qq, title: song.name, artists: song.artistList,
                                 album: song.album, durationMS: Int(song.duration * 1000))
        query.qqMid = song.mid
        query.qqMediaMid = song.mediaMid
        query.platformSongID = song.id
        guard let stream = try await source.resolve(query, quality: quality) else {
            throw TransferFailure.noStream
        }
        return stream
    }

    private func download(_ url: URL, song: TransferSong, taskID: UUID) async throws -> URL {
        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )

        let delegate = TransferDownloadProgress { [weak self] received, expected in
            Task { @MainActor in
                self?.update(taskID) { $0.stage = .downloading(received: received, expected: expected) }
            }
        }
        var (temporary, response) = try await URLSession.shared.download(for: request, delegate: delegate)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            // Some sources reject unknown user agents; retry once with the
            // session default before giving up.
            var retry = request
            retry.setValue(nil, forHTTPHeaderField: "User-Agent")
            (temporary, response) = try await URLSession.shared.download(for: retry, delegate: delegate)
        }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw TransferFailure.http(http.statusCode)
        }

        let values = try? temporary.resourceValues(forKeys: [.fileSizeKey])
        let size = Int64(values?.fileSize ?? 0)
        guard size > 0 else { throw TransferFailure.emptyFile }
        guard size > 300_000 else { throw TransferFailure.previewOnly }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("coda-transfer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let ext = Self.fileExtension(response: response, url: url)
        let name = Self.safeFileName(song.displayName) + "." + ext
        let destination = directory.appendingPathComponent(name)
        try FileManager.default.moveItem(at: temporary, to: destination)
        return destination
    }

    private func validate(file: URL, song: TransferSong) async throws {
        let asset = AVURLAsset(url: file)
        let duration = (try? await asset.load(.duration)).map { CMTimeGetSeconds($0) } ?? 0
        if duration.isFinite, duration > 0 {
            guard duration > 45 else { throw TransferFailure.previewOnly }
            if song.duration > 90, duration < song.duration * 0.5 {
                throw TransferFailure.durationMismatch(got: duration, expected: song.duration)
            }
        } else {
            // No readable duration: fall back to a size floor so an obvious
            // preview clip is still rejected.
            let values = try? file.resourceValues(forKeys: [.fileSizeKey])
            guard (values?.fileSize ?? 0) > 800_000 else { throw TransferFailure.previewOnly }
        }
        if let track = try? await asset.loadTracks(withMediaType: .audio).first,
           let rate = try? await track.load(.estimatedDataRate), rate > 0, rate < 64_000 {
            throw TransferFailure.lowBitrate(Int(rate))
        }
    }

    private func update(_ id: UUID, _ change: (inout TransferTask) -> Void) {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        change(&tasks[index])
    }

    private static func fileExtension(response: URLResponse, url: URL) -> String {
        let known: Set<String> = ["mp3", "flac", "m4a", "aac", "wav", "ogg"]
        if let suggested = response.suggestedFilename {
            let ext = (suggested as NSString).pathExtension.lowercased()
            if known.contains(ext) { return ext }
        }
        let ext = url.pathExtension.lowercased()
        if known.contains(ext) { return ext }
        switch response.mimeType?.lowercased() {
        case "audio/mpeg", "audio/mp3": return "mp3"
        case "audio/flac", "audio/x-flac": return "flac"
        case "audio/mp4", "audio/x-m4a", "audio/aac": return "m4a"
        default: return "mp3"
        }
    }

    private static func safeFileName(_ raw: String) -> String {
        let illegal = CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t")
        let cleaned = raw.components(separatedBy: illegal).joined(separator: " ")
            .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        return cleaned.isEmpty ? "music" : String(cleaned.prefix(120))
    }
}

/// Bridges `URLSession` byte progress into a closure; the download itself stays
/// on the shared session so it can be cancelled by the surrounding task.
private final class TransferDownloadProgress: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let onProgress: @Sendable (Int64, Int64) -> Void

    init(onProgress: @escaping @Sendable (Int64, Int64) -> Void) {
        self.onProgress = onProgress
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        onProgress(totalBytesWritten, totalBytesExpectedToWrite)
    }
}
