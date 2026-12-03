import Foundation

/// 单文件下载任务：支持自定义 URLRequest（Range 分块），进度回调按实际字节计算。
final class AssetTask: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private var session: URLSession!
    private let request: URLRequest
    private let destination: URL
    private let onProgress: @Sendable (Int64, Int64, Double) -> Void
    private var continuation: CheckedContinuation<URL, Error>?
    private var task: URLSessionDownloadTask?
    private var lastBytes: Int64 = 0
    private var lastStamp = Date()
    private var finished = false

    init(request: URLRequest, destination: URL,
         onProgress: @escaping @Sendable (Int64, Int64, Double) -> Void) {
        self.request = request
        self.destination = destination
        self.onProgress = onProgress
        super.init()
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 7200
        config.waitsForConnectivity = true
        config.httpMaximumConnectionsPerHost = 16
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    func start() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            let task = session.downloadTask(with: request)
            self.task = task
            task.resume()
        }
    }

    func cancel() {
        task?.cancel()
        finish(.failure(CancellationError()))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        let now = Date()
        let elapsed = now.timeIntervalSince(lastStamp)
        guard elapsed >= 0.3 else { return }
        let speed = Double(totalBytesWritten - lastBytes) / elapsed
        lastBytes = totalBytesWritten
        lastStamp = now
        onProgress(totalBytesWritten, totalBytesExpectedToWrite, speed)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        do {
            let folder = destination.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: location, to: destination)
            finish(.success(destination))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { finish(.failure(error)) }
    }

    private func finish(_ result: Result<URL, Error>) {
        guard !finished else { return }
        finished = true
        session.invalidateAndCancel()
        switch result {
        case .success(let url): continuation?.resume(returning: url)
        case .failure(let error): continuation?.resume(throwing: error)
        }
        continuation = nil
    }
}

// MARK: - 竞速 / 分块

enum Accelerator {
    /// 小于 150 MB 多源全量竞速，大于等于则分块多源。
    static let chunkThreshold: Int64 = 150 * 1024 * 1024
    static let maxRacers = 2
    static let raceLead: Double = 0.5

    static func run(item: DownloadItem, sources: [URL], destination: URL,
                    report: @escaping @Sendable (Int64, Int64, Double, String) -> Void,
                    register: @escaping ([AssetTask]) -> Void) async throws -> URL {
        let usable = Array(sources.prefix(12))
        let batches = stride(from: 0, to: usable.count, by: maxRacers).map { index in
            Array(usable[index..<min(index + maxRacers, usable.count)])
        }
        var lastError: Error?

        for (index, batch) in batches.enumerated() {
            do {
                let url = try await attempt(item: item, sources: batch, destination: destination,
                                            report: report, register: register)
                batch.forEach { SourceHealth.shared.recordSuccess($0) }
                return url
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                batch.forEach { SourceHealth.shared.recordFailure($0) }
                DownloadLog.write("第\(index + 1)批失败 \(item.name)：\(error.localizedDescription)")
            }
        }

        for source in usable.prefix(6) {
            do {
                let url = try await attempt(item: item, sources: [source], destination: destination,
                                            report: report, register: register)
                SourceHealth.shared.recordSuccess(source)
                return url
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                SourceHealth.shared.recordFailure(source)
                DownloadLog.write("单源失败 \(source.host ?? "?"): \(error.localizedDescription)")
            }
        }

        throw lastError ?? GitHubError.network("试过 \(usable.count) 个节点都失败了，稍后重试会自动重新测速")
    }

    private static func attempt(item: DownloadItem, sources: [URL], destination: URL,
                                report: @escaping @Sendable (Int64, Int64, Double, String) -> Void,
                                register: @escaping ([AssetTask]) -> Void) async throws -> URL {
        let total = item.size
        guard total > 0 else {
            return try await single(item: item, sources: sources, destination: destination,
                                    report: report, register: register)
        }
        if total >= chunkThreshold {
            return try await chunked(item: item, sources: sources, destination: destination,
                                     report: report, register: register)
        }
        return try await race(item: item, sources: sources, destination: destination,
                              report: report, register: register)
    }

    // MARK: 单源兜底

    private static func single(item: DownloadItem, sources: [URL], destination: URL,
                               report: @escaping @Sendable (Int64, Int64, Double, String) -> Void,
                               register: @escaping ([AssetTask]) -> Void) async throws -> URL {
        let source = sources.first ?? item.url
        var request = URLRequest(url: source)
        request.timeoutInterval = 30
        let task = AssetTask(request: request, destination: destination) { received, expected, speed in
            report(received, expected > 0 ? expected : max(item.size, 1), speed, source.host ?? "")
        }
        register([task])
        DownloadLog.write("单源下载 \(item.name) ← \(source.host ?? "?")")
        return try await task.start()
    }

    // MARK: 多源竞速

    private static func race(item: DownloadItem, sources: [URL], destination: URL,
                             report: @escaping @Sendable (Int64, Int64, Double, String) -> Void,
                             register: @escaping ([AssetTask]) -> Void) async throws -> URL {
        let total = item.size
        let candidates = Array(sources.prefix(maxRacers))
        guard candidates.count > 1 else {
            return try await single(item: item, sources: sources, destination: destination,
                                    report: report, register: register)
        }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("MK-Race-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let box = RaceBox(threshold: Int64(Double(total) * raceLead))
        var tasks: [AssetTask] = []

        for (index, source) in candidates.enumerated() {
            var request = URLRequest(url: source)
            request.timeoutInterval = 30
            let temp = folder.appendingPathComponent("racer-\(index)")
            let task = AssetTask(request: request, destination: temp) { received, _, speed in
                let leading = box.report(index: index, received: received, speed: speed)
                report(box.best, total, leading ? speed : box.bestSpeed, source.host ?? "")
            }
            tasks.append(task)
        }
        register(tasks)
        DownloadLog.write("竞速 \(item.name) \(total) 字节，源: \(candidates.compactMap { $0.host }.joined(separator: ","))")

        return try await withThrowingTaskGroup(of: (Int, URL).self) { group in
            for (index, task) in tasks.enumerated() {
                group.addTask {
                    if index > 0 {
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        if Task.isCancelled { throw CancellationError() }
                    }
                    return (index, try await task.start())
                }
            }
            let watcher = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    if let winner = box.winner {
                        for (index, task) in tasks.enumerated() where index != winner {
                            task.cancel()
                        }
                        return
                    }
                }
            }
            defer { watcher.cancel() }

            while true {
                do {
                    guard let result = try await group.next() else { break }
                    group.cancelAll()
                    try? FileManager.default.removeItem(at: destination)
                    try FileManager.default.moveItem(at: result.1, to: destination)
                    return destination
                } catch {
                    continue
                }
            }
            throw GitHubError.network("所有下载源都中断了")
        }
    }

    // MARK: 分块多源

    private static func chunked(item: DownloadItem, sources: [URL], destination: URL,
                                report: @escaping @Sendable (Int64, Int64, Double, String) -> Void,
                                register: @escaping ([AssetTask]) -> Void) async throws -> URL {
        let total = item.size
        let count = total >= 400 * 1024 * 1024 ? 16 : 8
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("MK-Chunk-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let base = total / Int64(count)
        let box = ChunkBox(total: total)
        var segments: [URL] = []
        var plan: [(index: Int, start: Int64, end: Int64, temp: URL)] = []

        for index in 0..<count {
            let start = Int64(index) * base
            let end = index == count - 1 ? total - 1 : (Int64(index + 1) * base - 1)
            let temp = folder.appendingPathComponent(String(format: "seg-%02d", index))
            segments.append(temp)
            plan.append((index, start, end, temp))
        }

        DownloadLog.write("分块 \(item.name) \(total) 字节 / \(count) 段，源: \(sources.compactMap { $0.host }.joined(separator: ","))")
        let started = Date()

        try await withThrowingTaskGroup(of: Void.self) { group in
            for entry in plan {
                group.addTask {
                    var lastError: Error?
                    for attempt in 0..<3 {
                        let source = sources[(entry.index + attempt) % max(sources.count, 1)]
                        var request = URLRequest(url: source)
                        request.timeoutInterval = 30
                        request.setValue("bytes=\(entry.start)-\(entry.end)", forHTTPHeaderField: "Range")
                        let task = AssetTask(request: request, destination: entry.temp) { received, _, _ in
                            let sum = box.update(index: entry.index, received: received)
                            let elapsed = max(Date().timeIntervalSince(started), 0.5)
                            report(sum, total, Double(sum) / elapsed, "分块 \(entry.index + 1)/\(count)")
                        }
                        register([task])
                        do {
                            _ = try await task.start()
                            return
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            lastError = error
                            DownloadLog.write("第\(entry.index + 1)段第\(attempt + 1)次失败 ← \(source.host ?? "?"): \(error.localizedDescription)")
                        }
                    }
                    throw lastError ?? GitHubError.network("第 \(entry.index + 1) 段下载失败")
                }
            }
            try await group.waitForAll()
        }

        for (index, segment) in segments.enumerated() {
            let expected = index == count - 1 ? total - Int64(index) * base : base
            let attributes = try? FileManager.default.attributesOfItem(atPath: segment.path)
            let actual = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
            if actual != expected {
                DownloadLog.write("分段\(index + 1)长度不符：期望 \(expected) 实际 \(actual)")
                throw GitHubError.network("第 \(index + 1) 段不完整，已中断")
            }
        }

        try merge(segments: segments, into: destination)
        DownloadLog.write("合并完成 \(item.name)")
        return destination
    }

    private static func merge(segments: [URL], into destination: URL) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: destination)
        guard fm.createFile(atPath: destination.path, contents: nil) else {
            throw GitHubError.network("无法写入目标文件")
        }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        for segment in segments {
            let input = try FileHandle(forReadingFrom: segment)
            while true {
                let data = try input.read(upToCount: 8 * 1024 * 1024) ?? Data()
                if data.isEmpty { break }
                try output.write(contentsOf: data)
            }
            try? input.close()
            try? fm.removeItem(at: segment)
        }
    }
}

// MARK: - 状态容器

private final class RaceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var received: [Int: Int64] = [:]
    private var speeds: [Int: Double] = [:]
    private var leader: Int?
    private var claimed = false
    private let threshold: Int64

    init(threshold: Int64) { self.threshold = threshold }

    func report(index: Int, received bytes: Int64, speed: Double) -> Bool {
        lock.lock(); defer { lock.unlock() }
        received[index] = bytes
        speeds[index] = speed
        if !claimed, bytes >= threshold {
            claimed = true
            leader = index
        }
        return leader == index
    }

    var winner: Int? {
        lock.lock(); defer { lock.unlock() }
        return leader
    }

    var best: Int64 {
        lock.lock(); defer { lock.unlock() }
        return received.values.max() ?? 0
    }

    var bestSpeed: Double {
        lock.lock(); defer { lock.unlock() }
        return speeds.values.max() ?? 0
    }
}

private final class ChunkBox: @unchecked Sendable {
    private let lock = NSLock()
    private var done: [Int: Int64] = [:]
    private let total: Int64

    init(total: Int64) { self.total = total }

    func update(index: Int, received: Int64) -> Int64 {
        lock.lock(); defer { lock.unlock() }
        done[index] = received
        return min(done.values.reduce(0, +), total)
    }
}
