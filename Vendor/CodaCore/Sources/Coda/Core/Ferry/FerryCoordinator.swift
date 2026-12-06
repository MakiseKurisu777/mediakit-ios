import AVFoundation
import Foundation
#if canImport(UserNotifications)
import UserNotifications
#endif

// MARK: - Task model

enum FerryPhase: Equatable {
    case queued
    case resolving
    case downloading
    case verifying
    case tagging
    case uploading
    case done
    case failed

    var title: String {
        switch self {
        case .queued: return "排队中"
        case .resolving: return "解析音源"
        case .downloading: return "下载音频"
        case .verifying: return "校验文件"
        case .tagging: return "写入封面歌词"
        case .uploading: return "上传云盘"
        case .done: return "已完成"
        case .failed: return "失败"
        }
    }

    var icon: String {
        switch self {
        case .queued: return "clock"
        case .resolving: return "antenna.radiowaves.left.and.right"
        case .downloading: return "arrow.down.circle"
        case .verifying: return "checkmark.shield"
        case .tagging: return "photo.badge.plus"
        case .uploading: return "icloud.and.arrow.up"
        case .done: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }

    var isTerminal: Bool { self == .done || self == .failed }
    var isActive: Bool { !isTerminal && self != .queued }
}

struct FerryLogEntry: Identifiable, Hashable {
    let id = UUID()
    let at: Date
    let text: String
}

struct FerryTask: Identifiable {
    let id: UUID
    let song: FerrySong
    let quality: AudioQuality
    var phase: FerryPhase = .queued
    var received: Int64 = 0
    var expected: Int64 = 0
    var speed: Double = 0
    var sourceName: String?
    var servedQuality: String?
    /// 用户在确认单里指定的音源；nil 表示按启用顺序自动尝试。
    var preferredSourceID: String?
    var preferredSourceName: String?
    var tagged: String?
    var log: [FerryLogEntry] = []
    var error: String?
    var startedAt = Date()
    var finishedAt: Date?

    var progress: Double? {
        guard expected > 0 else { return nil }
        return min(1, max(0, Double(received) / Double(expected)))
    }
}

struct FerryHistoryRecord: Codable, Identifiable {
    let id: UUID
    let songID: Int
    let name: String
    let artists: String
    let album: String
    let success: Bool
    let source: String?
    let servedQuality: String?
    let date: Date
    let error: String?
}

enum FerryFailure: LocalizedError {
    case needLogin
    case noSource
    case noStream
    case noStreamReason(String)
    case previewOnly
    case http(Int)
    case emptyFile
    case durationMismatch(got: Double, expected: Double)
    case lowBitrate(Int)
    case network(step: String, reason: String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .needLogin: return "请先在设置里登录网易云"
        case .noSource: return "没有启用的音源，请到「音源」页导入"
        case .noStream: return "音源没有返回可播放地址"
        case .noStreamReason(let reason): return "音源没有返回可播放地址（\(reason)）"
        case .previewOnly: return "只拿到试听片段，已丢弃"
        case .http(let code): return "下载失败（HTTP \(code)）"
        case .emptyFile: return "下载到的文件为空"
        case .durationMismatch(let got, let expected):
            return String(format: "时长不符（%.0f 秒 / 应为 %.0f 秒）", got, expected)
        case .lowBitrate(let rate): return "码率过低（\(rate / 1000) kbps）"
        case .network(let step, let reason): return "\(step)失败：\(reason)"
        case .cancelled: return "已取消"
        }
    }
}

// MARK: - Coordinator

/// 串行转存队列。每个任务：解析 → 下载 → 校验 → 上传，全程记录阶段与速度。
@MainActor
final class FerryCoordinator: ObservableObject {
    static let shared = FerryCoordinator()

    @Published private(set) var tasks: [FerryTask] = []
    @Published private(set) var history: [FerryHistoryRecord] = []
    @Published private(set) var isRunning = false
    @Published private(set) var cloudUsage: (used: Int64, total: Int64)?

    private var queue: [UUID] = []
    private var worker: Task<Void, Never>?
    private var samples: [UUID: (date: Date, bytes: Int64)] = [:]
    private var batchIDs: Set<UUID> = []
    private var cloudKeys: Set<String> = []
    private var cloudIndexLoaded = false
    private let historyURL: URL
    private let historyLimit = 300

    private init() {
        historyURL = CodaPaths.applicationSupport.appendingPathComponent("ferry-history.json")
        loadHistory()
    }

    // MARK: Queue

    /// Returns how many were queued and how many were skipped as duplicates.
    @discardableResult
    func enqueue(_ songs: [FerrySong], quality: AudioQuality,
                 sourceID: String? = nil, sourceName: String? = nil) async -> (queued: Int, skipped: Int) {
        guard !songs.isEmpty else { return (0, 0) }
        if FerryPreferences.shared.skipDuplicates {
            await loadCloudIndexIfNeeded()
        }
        var queued = 0
        var skipped = 0
        for song in songs {
            if FerryPreferences.shared.skipDuplicates, cloudKeys.contains(Self.cloudKey(name: song.name, artist: song.artists)) {
                skipped += 1
                continue
            }
            var task = FerryTask(id: UUID(), song: song, quality: quality)
            task.preferredSourceID = sourceID
            task.preferredSourceName = sourceName
            tasks.insert(task, at: 0)
            queue.append(task.id)
            batchIDs.insert(task.id)
            queued += 1
        }
        if queued > 0 { startIfNeeded() }
        return (queued, skipped)
    }

    func retry(_ id: UUID) {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        guard tasks[index].phase == .failed else { return }
        tasks[index].phase = .queued
        tasks[index].error = nil
        tasks[index].received = 0
        tasks[index].expected = 0
        tasks[index].speed = 0
        tasks[index].finishedAt = nil
        tasks[index].log.append(.init(at: Date(), text: "重新排队"))
        queue.append(id)
        startIfNeeded()
    }

    func cancelAll() {
        queue.removeAll()
        worker?.cancel()
        worker = nil
        isRunning = false
        for index in tasks.indices where !tasks[index].phase.isTerminal {
            tasks[index].phase = .failed
            tasks[index].error = FerryFailure.cancelled.localizedDescription
            tasks[index].finishedAt = Date()
        }
    }

    func clearFinished() {
        tasks.removeAll { $0.phase.isTerminal }
    }

    func clearHistory() {
        history.removeAll()
        saveHistory()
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
            if !queue.isEmpty { startIfNeeded() }
        }
        while !Task.isCancelled, !queue.isEmpty {
            let id = queue.removeFirst()
            guard tasks.contains(where: { $0.id == id && !$0.phase.isTerminal }) else { continue }
            do {
                try await process(id)
            } catch is CancellationError {
                finish(id, error: FerryFailure.cancelled.localizedDescription)
                return
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                finish(id, error: message)
            }
        }
        await notifyBatchFinishedIfNeeded()
    }

    // MARK: Pipeline

    private func process(_ id: UUID) async throws {
        guard let song = song(for: id) else { return }
        guard NeteaseClient.shared.isLoggedIn else { throw FerryFailure.needLogin }

        update(id) { $0.phase = .resolving }
        log(id, "开始解析「\(song.name)」")
        let resolved = try await resolve(song, quality: quality(for: id), only: preferredSourceID(for: id))
        try Task.checkCancellation()

        if let bitrate = resolved.stream.bitrate, bitrate < 96_000 {
            throw FerryFailure.lowBitrate(bitrate)
        }
        update(id) {
            $0.sourceName = resolved.source
            $0.servedQuality = resolved.stream.title ?? resolved.stream.quality?.displayName
        }
        log(id, "音源「\(resolved.source)」返回 \(resolved.stream.title ?? resolved.stream.quality?.displayName ?? "未知音质")")

        update(id) { $0.phase = .downloading }
        let file = try await downloadWithRetry(url: resolved.stream.url, taskID: id, song: song)
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

        update(id) { $0.phase = .verifying }
        try await verify(file: file, song: song)
        log(id, "校验通过（\(Self.sizeText(fileSize(file)))）")
        try Task.checkCancellation()

        update(id) { $0.phase = .tagging }
        await embedTags(file: file, song: song, taskID: id)
        try Task.checkCancellation()

        update(id) { $0.phase = .uploading }
        log(id, "提交到网易云云盘")
        try await upload(file: file, song: song, taskID: id)
        update(id) {
            $0.phase = .done
            $0.finishedAt = Date()
        }
        log(id, "已进入云盘")
        recordHistory(id, success: true, error: nil)
        invalidateCloudIndex()
    }

    private func resolve(_ song: FerrySong, quality: AudioQuality,
                         only scriptID: String?) async throws -> (stream: UnblockStream, source: String) {
        let source = CustomUnblockSource()
        guard await source.isAvailable() else { throw FerryFailure.noSource }
        var query = UnblockQuery(origin: .qq, title: song.name, artists: song.artistList,
                                 album: song.album, durationMS: Int(song.duration * 1000))
        query.qqMid = song.mid
        query.qqMediaMid = song.mediaMid
        query.platformSongID = song.id
        do {
            return try await source.resolveWithSource(query, quality: quality, only: scriptID)
        } catch {
            if let miss = error as? UnblockMiss {
                switch miss {
                case .noMatch: throw FerryFailure.noStream
                case .noStream(let reason): throw FerryFailure.noStreamReason(reason)
                }
            }
            throw error
        }
    }

    /// 下载同样对瞬时网络错误重试三次。
    private func downloadWithRetry(url: URL, taskID: UUID, song: FerrySong) async throws -> URL {
        var attempt = 0
        while true {
            do {
                return try await download(url, taskID: taskID, song: song)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                attempt += 1
                let diagnosis = Self.diagnose(error)
                if attempt >= 3 || !diagnosis.transient {
                    if diagnosis.transient || (error as NSError).domain == NSURLErrorDomain {
                        throw FerryFailure.network(step: "下载", reason: diagnosis.text)
                    }
                    throw error
                }
                let wait = attempt * 3
                log(taskID, "下载第 \(attempt) 次失败（\(diagnosis.text)），\(wait) 秒后重试")
                try await Task.sleep(nanoseconds: UInt64(wait) * 1_000_000_000)
            }
        }
    }

    private func download(_ url: URL, taskID: UUID, song: FerrySong) async throws -> URL {
        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )
        let delegate = FerryDownloadProgress { [weak self] received, expected in
            Task { @MainActor in self?.noteProgress(taskID, received: received, expected: expected) }
        }
        var (temporary, response) = try await URLSession.shared.download(for: request, delegate: delegate)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            var retry = request
            retry.setValue(nil, forHTTPHeaderField: "User-Agent")
            (temporary, response) = try await URLSession.shared.download(for: retry, delegate: delegate)
        }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw FerryFailure.http(http.statusCode)
        }
        let values = try? temporary.resourceValues(forKeys: [.fileSizeKey])
        let size = Int64(values?.fileSize ?? 0)
        guard size > 0 else { throw FerryFailure.emptyFile }
        guard size > 300_000 else { throw FerryFailure.previewOnly }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ferry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let ext = Self.fileExtension(response: response, url: url)
        let destination = directory.appendingPathComponent(Self.safeFileName(song.displayName) + "." + ext)
        try FileManager.default.moveItem(at: temporary, to: destination)
        return destination
    }

    /// 把封面与歌词写进音频文件：云盘对未匹配曲库的歌曲只认文件内嵌标签。
    private func embedTags(file: URL, song: FerrySong, taskID: UUID) async {
        let cover = await FerryAssets.cover(for: song)
        let lyrics = await FerryAssets.lyrics(for: song)
        let metadata = FerryTagger.Metadata(title: song.name, artist: song.artists,
                                            album: song.album, lyrics: lyrics, cover: cover)
        do {
            let result = try await FerryTagger.write(metadata, to: file)
            update(taskID) { $0.tagged = result }
            log(taskID, "已写入标签：\(result)")
        } catch {
            let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            log(taskID, "标签写入失败，仍继续上传：\(reason)")
        }
    }

    /// 云盘上传：域名解析/超时/连接中断这类瞬时网络错误自动重试三次。
    private func upload(file: URL, song: FerrySong, taskID: UUID) async throws {
        let metadata = CloudUploadMetadata(title: song.name, artist: song.artists, album: song.album)
        var attempt = 0
        while true {
            do {
                try await NeteaseAPI.cloudUploadToNetease(fileAt: file, metadata: metadata)
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                attempt += 1
                let diagnosis = Self.diagnose(error)
                if attempt >= 3 || !diagnosis.transient {
                    throw FerryFailure.network(step: "上传", reason: diagnosis.text)
                }
                let wait = attempt * 3
                log(taskID, "上传第 \(attempt) 次失败（\(diagnosis.text)），\(wait) 秒后重试")
                try await Task.sleep(nanoseconds: UInt64(wait) * 1_000_000_000)
            }
        }
    }

    /// 把 URLError 翻成中文并判断是否值得重试。
    static func diagnose(_ error: Error) -> (text: String, transient: Bool) {
        let ns = error as NSError
        guard ns.domain == NSURLErrorDomain else {
            return ((error as? LocalizedError)?.errorDescription ?? error.localizedDescription, false)
        }
        let host = (ns.userInfo[NSURLErrorFailingURLStringErrorKey] as? String)
            .flatMap { URL(string: $0)?.host }
        let suffix = host.map { "（\($0)）" } ?? ""
        switch URLError.Code(rawValue: ns.code) {
        case .cannotFindHost, .dnsLookupFailed:
            return ("域名解析失败，DNS 查不到该主机\(suffix)", true)
        case .timedOut:
            return ("请求超时\(suffix)", true)
        case .networkConnectionLost:
            return ("连接被中断\(suffix)", true)
        case .cannotConnectToHost:
            return ("无法连接到服务器\(suffix)", true)
        case .notConnectedToInternet:
            return ("设备没有联网", false)
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate:
            return ("HTTPS 握手失败\(suffix)", false)
        case .badServerResponse:
            return ("服务器返回异常\(suffix)", true)
        default:
            return ("网络错误 \(ns.code)\(suffix)", false)
        }
    }

    private func verify(file: URL, song: FerrySong) async throws {
        let asset = AVURLAsset(url: file)
        let duration = (try? await asset.load(.duration)).map { CMTimeGetSeconds($0) } ?? 0
        if duration.isFinite, duration > 0 {
            guard duration > 45 else { throw FerryFailure.previewOnly }
            if song.duration > 90, duration < song.duration * 0.5 {
                throw FerryFailure.durationMismatch(got: duration, expected: song.duration)
            }
        } else {
            let values = try? file.resourceValues(forKeys: [.fileSizeKey])
            guard (values?.fileSize ?? 0) > 800_000 else { throw FerryFailure.previewOnly }
        }
        if let track = try? await asset.loadTracks(withMediaType: .audio).first,
           let rate = try? await track.load(.estimatedDataRate), rate > 0, rate < 64_000 {
            throw FerryFailure.lowBitrate(Int(rate))
        }
    }

    // MARK: Cloud index / history

    private func loadCloudIndexIfNeeded() async {
        guard !cloudIndexLoaded else { return }
        cloudIndexLoaded = true
        guard NeteaseClient.shared.isLoggedIn else { return }
        guard let response = try? await NeteaseAPI.cloudSongs(limit: 1000) else { return }
        cloudKeys = Set((response.data ?? []).map {
            Self.cloudKey(name: $0.songName ?? $0.simpleSong?.name ?? "",
                          artist: $0.artist ?? $0.simpleSong?.artistNames ?? "")
        })
        cloudUsage = (used: response.size ?? 0, total: response.maxSize ?? 0)
    }

    func refreshCloudUsage() async {
        cloudIndexLoaded = false
        cloudKeys.removeAll()
        await loadCloudIndexIfNeeded()
    }

    private func invalidateCloudIndex() {
        cloudIndexLoaded = false
    }

    private static func cloudKey(name: String, artist: String) -> String {
        let clean = { (text: String) in
            text.lowercased().filter { $0.isLetter || $0.isNumber || $0 == " " }
                .replacingOccurrences(of: " ", with: "")
        }
        return clean(name) + "|" + clean(artist.components(separatedBy: "/").first ?? artist)
    }

    private func loadHistory() {
        guard let data = try? Data(contentsOf: historyURL),
              let decoded = try? JSONDecoder().decode([FerryHistoryRecord].self, from: data) else { return }
        history = decoded
    }

    private func saveHistory() {
        guard let data = try? JSONEncoder().encode(history) else { return }
        try? data.write(to: historyURL, options: .atomic)
    }

    private func recordHistory(_ id: UUID, success: Bool, error: String?) {
        guard let task = tasks.first(where: { $0.id == id }) else { return }
        let record = FerryHistoryRecord(id: id, songID: task.song.id, name: task.song.name,
                                        artists: task.song.artists, album: task.song.album,
                                        success: success, source: task.sourceName,
                                        servedQuality: task.servedQuality,
                                        date: Date(), error: error)
        history.insert(record, at: 0)
        if history.count > historyLimit { history.removeLast(history.count - historyLimit) }
        saveHistory()
    }

    // MARK: Task mutation

    private func song(for id: UUID) -> FerrySong? {
        tasks.first(where: { $0.id == id })?.song
    }

    private func preferredSourceID(for id: UUID) -> String? {
        tasks.first(where: { $0.id == id })?.preferredSourceID
    }

    private func quality(for id: UUID) -> AudioQuality {
        tasks.first(where: { $0.id == id })?.quality ?? .exhigh
    }

    private func update(_ id: UUID, _ change: (inout FerryTask) -> Void) {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        change(&tasks[index])
    }

    private func log(_ id: UUID, _ text: String) {
        update(id) { $0.log.append(.init(at: Date(), text: text)) }
    }

    private func finish(_ id: UUID, error: String) {
        update(id) {
            $0.phase = .failed
            $0.error = error
            $0.finishedAt = Date()
        }
        log(id, "失败：\(error)")
        recordHistory(id, success: false, error: error)
    }

    private func noteProgress(_ id: UUID, received: Int64, expected: Int64) {
        let now = Date()
        var speed: Double = 0
        if let last = samples[id], now.timeIntervalSince(last.date) >= 0.4 {
            speed = Double(max(0, received - last.bytes)) / now.timeIntervalSince(last.date)
            samples[id] = (now, received)
        } else if samples[id] == nil {
            samples[id] = (now, received)
        }
        update(id) {
            $0.received = received
            $0.expected = expected > 0 ? expected : $0.expected
            if speed > 0 { $0.speed = speed }
        }
    }

    // MARK: Notifications

    private func notifyBatchFinishedIfNeeded() async {
        guard FerryPreferences.shared.notifyOnFinish else { return }
        let finished = tasks.filter { batchIDs.contains($0.id) && $0.phase.isTerminal }
        guard !finished.isEmpty else { return }
        defer { batchIDs.removeAll() }
        let ok = finished.filter { $0.phase == .done }.count
        let failed = finished.count - ok
        #if canImport(UserNotifications)
        let center = UNUserNotificationCenter.current()
        _ = try? await center.requestAuthorization(options: [.alert, .sound])
        let content = UNMutableNotificationContent()
        content.title = "Ferry 转存结束"
        content.body = failed == 0 ? "成功 \(ok) 首，已进入云盘" : "成功 \(ok) 首，失败 \(failed) 首"
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        try? await center.add(request)
        #endif
    }

    // MARK: Helpers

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

    private func fileSize(_ url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }

    static func sizeText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func speedText(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond > 0 else { return "—" }
        return ByteCountFormatter.string(fromByteCount: Int64(bytesPerSecond), countStyle: .file) + "/s"
    }
}

// MARK: - Download progress

private final class FerryDownloadProgress: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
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
