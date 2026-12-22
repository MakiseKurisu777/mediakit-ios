import CryptoKit
import Foundation

struct AssetSource: Equatable, Sendable {
    let url: URL
    let supportsRanges: Bool
    var probeRate: Int64 = 0

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.url == rhs.url && lhs.supportsRanges == rhs.supportsRanges
    }
}

enum AssetTransferError: LocalizedError {
    case response(Int?)
    case invalidRange
    case unexpectedHTML
    case length(expected: Int64, actual: Int64)
    case checksum

    var errorDescription: String? {
        switch self {
        case .response(let status): status.map { "服务器返回 HTTP \($0)" } ?? "服务器响应无效"
        case .invalidRange: "镜像返回的分片范围与请求不符"
        case .unexpectedHTML: "镜像返回了网页"
        case .length(let expected, let actual): "文件长度不符（应为 \(expected) 字节，实际 \(actual) 字节）"
        case .checksum: "文件的 SHA-256 校验失败"
        }
    }
}

struct AssetResponse: Sendable {
    let item: DownloadItem
    var range: ClosedRange<Int64>? = nil

    var size: Int64 {
        range.map { $0.upperBound - $0.lowerBound + 1 } ?? item.size
    }

    func validate(_ response: URLResponse?) throws {
        guard let http = response as? HTTPURLResponse else { throw AssetTransferError.response(nil) }
        if let range {
            guard http.statusCode == 206 else {
                if http.statusCode == 200 { throw AssetTransferError.invalidRange }
                throw AssetTransferError.response(http.statusCode)
            }
            let expected = "bytes \(range.lowerBound)-\(range.upperBound)/\(item.size)"
            guard http.value(forHTTPHeaderField: "Content-Range")?.lowercased() == expected else {
                throw AssetTransferError.invalidRange
            }
        } else if http.statusCode != 200 {
            throw AssetTransferError.response(http.statusCode)
        }

        let suffix = (item.name as NSString).pathExtension.lowercased()
        if http.mimeType == "text/html", suffix != "html", suffix != "htm" {
            throw AssetTransferError.unexpectedHTML
        }
        if size > 0, http.expectedContentLength > 0, http.expectedContentLength != size {
            throw AssetTransferError.length(expected: size, actual: http.expectedContentLength)
        }
    }

    func validateFile(_ url: URL) throws {
        if size > 0 {
            let actual = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard Int64(actual) == size else {
                throw AssetTransferError.length(expected: size, actual: Int64(actual))
            }
        }
    }
}

enum AssetTransferUpdate: Equatable, Sendable {
    case downloading(received: Int64, expected: Int64, speed: Int64, source: String)
    case waitingForData(received: Int64, expected: Int64)
    case retrying(source: String)
    case verifying
}

fileprivate enum TransferDelay: LocalizedError {
    case headers, body, idle, slow(Int64)

    var errorDescription: String? {
        switch self {
        case .headers: "等待响应头超时（含排队与建连）"
        case .body: "收到响应头后未收到首批数据"
        case .idle: "传输中断，连续 5 秒未收到新数据"
        case .slow(let speed): "持续低速 \(speed / 1024) KB/s"
        }
    }
}

private func seconds(_ elapsed: Duration) -> Double {
    Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
}

// 同一任务只写一个不重叠的区间。串行 delegate 队列保证完成回调晚于最后一次写入。
final class AssetSession: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    // 测速和下载共享连接池，避免刚选中的节点再次建连。
    static let shared = AssetSession()
    private(set) var session: URLSession!
    private let lock = NSLock()
    private var running: [Int: AssetTask] = [:]

    override init() {
        super.init()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 7200
        config.httpMaximumConnectionsPerHost = 6
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    fileprivate func download(from url: URL, to destination: URL, expected: AssetResponse,
                  routes: AssetRoutes, tried: Set<URL>,
                  onProgress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> Int64 {
        try Task.checkCancellation()
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let range = expected.range {
            request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
        }
        let state = try AssetTask(expected: expected, destination: destination, onProgress: onProgress)
        let task = session.dataTask(with: request)
        lock.withLock { running[task.taskIdentifier] = state }
        let watchdog = Task {
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(250))
                guard let signal = state.check() else { continue }
                let replace = await routes.shouldReplace(url, signal: signal, tried: tried,
                                                         range: expected.range != nil)
                if replace && state.stop(signal) {
                    task.cancel()
                    return
                }
            }
        }
        defer { watchdog.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                state.start(continuation)
                if Task.isCancelled { task.cancel() } else { task.resume() }
            }
        } onCancel: {
            if state.stop(CancellationError()) { task.cancel() }
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let state = lock.withLock { running[dataTask.taskIdentifier] }
        completionHandler(state?.accept(response) == true ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let state = lock.withLock { running[dataTask.taskIdentifier] }
        if state?.write(data) != true { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let state = lock.withLock { running.removeValue(forKey: task.taskIdentifier) }
        state?.complete(error)
    }
}

private final class AssetTask: @unchecked Sendable {
    private let expected: AssetResponse
    private let file: FileHandle
    private let onProgress: @Sendable (Int64, Int64) -> Void
    private let lock = NSLock()
    private var lastData = ContinuousClock.now
    private var sampleStart: ContinuousClock.Instant?
    private var warmedUp = false
    private var sampleBytes: Int64 = 0
    private var lastReport = ContinuousClock.now
    private var validated = false
    private var length: Int64
    private var received: Int64 = 0
    private var stopError: Error?
    private var continuation: CheckedContinuation<Int64, Error>?

    init(expected: AssetResponse, destination: URL, onProgress: @escaping @Sendable (Int64, Int64) -> Void) throws {
        self.expected = expected
        self.onProgress = onProgress
        length = expected.size
        file = try FileHandle(forWritingTo: destination)
        try file.seek(toOffset: UInt64(expected.range?.lowerBound ?? 0))
    }

    func start(_ continuation: CheckedContinuation<Int64, Error>) {
        lock.withLock { self.continuation = continuation }
    }

    func stop(_ error: Error) -> Bool {
        lock.withLock {
            guard stopError == nil else { return false }
            if let signal = error as? TransferDelay {
                guard continuation != nil, length <= 0 || received < length else { return false }
                // 询问调度器时可能已经收到数据，取消前必须复查。
                switch signal {
                case .headers: guard !validated else { return false }
                case .body: guard received == 0 else { return false }
                case .idle: guard lastData.duration(to: .now) >= .seconds(5) else { return false }
                case .slow(let rate):
                    if let sampleStart {
                        let interval = seconds(sampleStart.duration(to: .now))
                        let delta = received - sampleBytes
                        if interval > 0.25 && Double(delta) / interval > Double(max(128 * 1024, rate * 2)) {
                            return false
                        }
                    }
                    guard length <= 0 || length - received > max(32 * 1024, rate * 2) else { return false }
                }
            }
            stopError = error
            return continuation != nil
        }
    }

    func accept(_ response: URLResponse) -> Bool {
        do {
            try expected.validate(response)
            return lock.withLock {
                guard stopError == nil else { return false }
                validated = true
                if length <= 0 { length = response.expectedContentLength }
                lastData = .now
                return true
            }
        } catch {
            _ = stop(error)
            return false
        }
    }

    func write(_ data: Data) -> Bool {
        lock.withLock {
            guard validated, stopError == nil else { return false }
            let next = received + Int64(data.count)
            if length > 0 && next > length {
                stopError = AssetTransferError.length(expected: length, actual: next)
                return false
            }
            do { try file.write(contentsOf: data) }
            catch { stopError = error; return false }
            lastData = .now
            if sampleStart == nil { sampleStart = lastData; sampleBytes = next }
            received = next
            if lastReport.duration(to: lastData) >= .milliseconds(160) {
                lastReport = lastData
                onProgress(received, length)
            }
            return true
        }
    }

    func check() -> TransferDelay? {
        lock.withLock {
            guard stopError == nil, continuation != nil, length <= 0 || received < length else { return nil }
            let now = ContinuousClock.now
            let quiet = lastData.duration(to: now)
            if !validated { return quiet >= .seconds(10) ? .headers : nil }
            guard let start = sampleStart else { return quiet >= .seconds(8) ? .body : nil }
            if quiet >= .seconds(5) { return .idle }
            if !warmedUp {
                // 排除刚建连时缓存集中交付的一批数据，单独测后续传输。
                warmedUp = true
                sampleStart = now
                sampleBytes = received
                return nil
            }
            let elapsed = seconds(start.duration(to: now))
            guard elapsed >= 2.5, quiet < .milliseconds(1500) else { return nil }
            let pace = Int64(Double(received - sampleBytes) / elapsed)
            sampleStart = now
            sampleBytes = received
            guard length <= 0 || length - received > max(32 * 1024, pace * 2) else { return nil }
            return .slow(pace)
        }
    }

    func complete(_ error: Error?) {
        let (pending, result) = lock.withLock { () -> (CheckedContinuation<Int64, Error>?, Result<Int64, Error>) in
            defer { continuation = nil }
            do { try file.close() } catch { return (continuation, .failure(error)) }
            onProgress(received, length)
            if let error = stopError ?? error { return (continuation, .failure(error)) }
            guard validated && received > 0 && (length <= 0 || received == length) else {
                return (continuation, .failure(AssetTransferError.length(expected: length, actual: received)))
            }
            return (continuation, .success(received))
        }
        pending?.resume(with: result)
    }
}

typealias AssetDiscovery = @Sendable (Set<URL>, Int) async -> [AssetSource]

/// 每个文件共享实测速度、忙碌槽位和一次在途补测。直连不参与正常的镜像轮转。
fileprivate actor AssetRoutes {
    private let direct: URL
    private var sources: [AssetSource]
    private let discover: AssetDiscovery?
    private var scanning: Task<[AssetSource], Never>?
    private var round = 0
    private var nextScan = ContinuousClock.now
    private var used: Set<URL> = []
    private var estimates: [URL: Int64] = [:]
    private var rates: [URL: Int64] = [:]
    private var cooling: [URL: ContinuousClock.Instant] = [:]
    private var active: [URL: Int] = [:]

    init(item: DownloadItem, sources: [AssetSource], discover: AssetDiscovery?) {
        self.direct = item.url
        self.sources = sources
        self.discover = discover
        for source in sources where source.probeRate > 0 { estimates[source.url] = source.probeRate }
    }

    func stop() { scanning?.cancel() }

    private func usable(_ url: URL) -> Bool {
        guard let until = cooling[url] else { return true }
        return until <= .now
    }

    @discardableResult
    func more() async -> Bool {
        guard let discover else { return false }
        if scanning == nil {
            // 连续三批无果后仍保留周期复查，避免长任务一直卡在直连。
            guard round < 3 || ContinuousClock.now >= nextScan else { return false }
            nextScan = .now.advanced(by: .seconds(30))
            let known = Set(sources.map(\.url))
            let index = round
            round += 1
            scanning = Task { await discover(known, index) }
        }
        guard let scan = scanning else { return false }
        let current = round
        let found = await scan.value
        guard !Task.isCancelled else { return false }
        if current == round && scanning != nil {
            scanning = nil
            let fresh = found.filter { !sources.contains($0) }
            sources += fresh
            for source in fresh where source.probeRate > 0 { estimates[source.url] = source.probeRate }
            DownloadLog.write("补测第 \(current) 批 · 新增 \(fresh.count) 个节点 · 支持分片 \(fresh.filter(\.supportsRanges).count) 个")
        }
        return !found.isEmpty
    }

    func shouldReplace(_ url: URL, signal: TransferDelay, tried: Set<URL>, range: Bool) async -> Bool {
        guard case .slow(let speed) = signal else { return true }
        let fastest = rates.values.max() ?? 0
        let cutoff = min(2 * 1024 * 1024, max(256 * 1024, fastest / 3))
        guard speed < cutoff else { return false }
        func alternative() -> Bool {
            sources.contains {
                $0.url != url && $0.url != direct && (!range || $0.supportsRanges)
                && !tried.contains($0.url) && usable($0.url)
                && (rates[$0.url] ?? estimates[$0.url] ?? 512 * 1024) > speed * 2
            }
        }
        if alternative() { return true }
        guard discover != nil else { return false }
        // 补测时先让慢连接继续传输，避免全网都慢时不断自我取消。
        _ = await more()
        return alternative()
    }

    func expandIfNeeded() async {
        guard discover != nil, round < 2, scanning == nil else { return }
        DownloadLog.write("当前总速偏低，保留现有连接并补测镜像")
        await more()
    }

    var summary: String {
        used.compactMap { url -> String? in
            guard let host = url.host else { return nil }
            guard let speed = rates[url] else { return host }
            return "\(host) \(speed / 1024) KB/s"
        }.sorted().joined(separator: "、")
    }

    var hasRanges: Bool { sources.contains(where: \.supportsRanges) }

    func reserve(excluding tried: Set<URL>, allowCooling: Bool) -> URL? {
        var best: URL?
        var score = -Double.infinity
        let eligible = sources.filter { $0.supportsRanges && !tried.contains($0.url) }
        let healthy = eligible.filter { usable($0.url) }
        let choices = healthy.isEmpty && allowCooling ? eligible : healthy
        let hasMirror = choices.contains { $0.url != direct }
        if !hasMirror && !allowCooling && discover != nil && round < 3 &&
            sources.contains(where: { $0.supportsRanges && $0.url != direct }) { return nil }
        let fastest = choices.filter { !hasMirror || $0.url != direct }
            .map { rates[$0.url] ?? estimates[$0.url] ?? 0 }.max() ?? 0
        for source in choices {
            let url = source.url
            if hasMirror && url == direct { continue }
            let busy = active[url, default: 0]
            let rate = rates[url] ?? estimates[url] ?? 512 * 1024
            // 未测速的节点保守起步。实测领先者可承担更多分片，避免慢节点拖尾。
            let limit = fastest > 0 && rate * 2 >= fastest ? 6 : 2
            guard busy < (usable(url) ? limit : 1) else { continue }
            let weight = Double(rate) / Double(busy + 1)
            if weight > score { score = weight; best = url }
        }
        if let best {
            used.insert(best)
            active[best, default: 0] += 1
        }
        return best
    }

    func release(_ url: URL, rate: Int64?) {
        active[url, default: 0] -= 1
        if let rate {
            rates[url] = ((rates[url] ?? rate) + rate) / 2
            SourceHealth.shared.recordSuccess(url, rate: rates[url])
        } else {
            cooling[url] = .now.advanced(by: .seconds(12))
            SourceHealth.shared.recordFailure(url)
        }
    }

    func whole(excluding tried: Set<URL>) -> URL? {
        let mirrors = sources.sorted { !$0.supportsRanges && $1.supportsRanges }.map(\.url).filter { $0 != direct && !tried.contains($0) }
        if let url = mirrors.first(where: { usable($0) }) ?? mirrors.first { return url }
        return tried.contains(direct) ? nil : direct
    }
}

enum Accelerator {
    static let chunkThreshold: Int64 = 2 * 1024 * 1024

    private struct Segment: Sendable {
        let index: Int
        let start: Int64
        let end: Int64
        var offset: Int64
        var tried: Set<URL> = []
        var retries = 0
    }

    private struct Attempt: Sendable {
        var segment: Segment
        let source: URL
        let rate: Int64?
        let error: Error?
    }

    static func run(item: DownloadItem, sources: [AssetSource], destination: URL,
                    discover: AssetDiscovery? = nil,
                    report: @escaping @Sendable (AssetTransferUpdate) -> Void) async throws -> URL {
        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = parent.appendingPathComponent(".download-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        let session = AssetSession.shared
        let started = ContinuousClock.now
        let routes = AssetRoutes(item: item, sources: sources, discover: discover)
        defer { Task { await routes.stop() } }
        let candidate = staging.appendingPathComponent("payload")
        func createOutput() throws {
            guard fm.createFile(atPath: candidate.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        }
        func finish(_ source: String) throws -> URL {
            try verify(candidate, item: item, report: report)
            let url = try publish(candidate, to: destination)
            let elapsed = seconds(started.duration(to: .now))
            let size = ((try? fm.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? item.size
            let pace = ByteCountFormatter.string(fromByteCount: Int64(Double(max(0, size)) / max(elapsed, 0.01)), countStyle: .file)
            DownloadLog.write("下载完成 \(item.name) · \(source) · \(String(format: "%.1f", elapsed)) 秒 · 平均 \(pace)/s")
            return url
        }

        var lastError: Error?
        var tried: Set<URL> = []
        var attemptedRanges = false
        var prefix: Int64 = 0
        while tried.count < 8 {
            try Task.checkCancellation()
            if !attemptedRanges, item.size >= chunkThreshold, await routes.hasRanges {
                attemptedRanges = true
                if prefix == 0 { try createOutput() }
                do {
                    try await chunked(item: item, prefix: prefix, routes: routes, output: candidate, session: session, report: report)
                    return try finish("分块")
                } catch where isRecoverable(error) {
                    // 有可用字节的网络中断由调度器内部续传，禁止悄悄退回从零下载。
                    lastError = error
                    DownloadLog.write("分片无有效结果：\(error.localizedDescription)，改用单源校验下载", issue: true)
                }
            }
            guard let source = await routes.whole(excluding: tried) else { break }
            tried.insert(source)
            let host = source.host ?? ""
            if lastError != nil {
                report(.retrying(source: host))
            } else {
                report(.downloading(received: 0, expected: item.size, speed: 0, source: host))
            }
            try createOutput()
            let progress = AssetProgress(pieceCount: 1, expected: item.size, report: report)
            let heartbeat = progress.watch()
            defer { heartbeat.cancel(); progress.finish() }
            DownloadLog.write("整文件下载 \(item.name) ← \(host)")
            do {
                _ = try await session.download(from: source, to: candidate, expected: AssetResponse(item: item),
                                               routes: routes, tried: tried) {
                    progress.record(index: 0, received: $0, expected: $1, source: host)
                }
                progress.finish()
                let url = try finish(host)
                SourceHealth.shared.recordSuccess(source)
                return url
            } catch where isRecoverable(error) {
                lastError = error
                SourceHealth.shared.recordFailure(source)
                DownloadLog.write("整文件下载失败 \(host)：\(error.localizedDescription)", issue: true)
                let written = progress.bytes(at: 0)
                if !attemptedRanges, written > 0, written < item.size,
                   error is TransferDelay || error is URLError {
                    prefix = written
                } else {
                    prefix = 0
                }
                if !isSlow(error) {
                    report(.retrying(source: ""))
                    _ = await routes.more()
                }
            }
        }
        try Task.checkCancellation()
        throw lastError ?? GitHubError.network("没有可用的下载节点")
    }

    private static func isSlow(_ error: Error) -> Bool {
        if case TransferDelay.slow = error { return true }
        return false
    }

    private static func chunked(item: DownloadItem, prefix: Int64, routes: AssetRoutes, output: URL,
                                session: AssetSession,
                                report: @escaping @Sendable (AssetTransferUpdate) -> Void) async throws {
        let remaining = item.size - prefix
        let count = Int(min(remaining, 512, max(8, 1 + (remaining - 1) / (2 * 1024 * 1024))))
        let base = remaining / Int64(count)
        var pending = (0..<count).map { index in
            let start = prefix + Int64(index) * base
            let end = index == count - 1 ? item.size - 1 : start + base - 1
            return Segment(index: index, start: start, end: end, offset: start)
        }
        let progress = AssetProgress(pieceCount: count + 1, expected: item.size, prefix: prefix, report: report)
        let heartbeat = progress.watch()
        defer { heartbeat.cancel(); progress.finish() }
        report(.downloading(received: prefix, expected: item.size, speed: 0, source: "分块下载"))
        DownloadLog.write("分块下载 \(item.name) · \(count) 段 · 动态分配，单节点最多 6 路")
        let fetch: @Sendable (Segment, URL) async throws -> Attempt = { part, source in
            var segment = part
            segment.tried.insert(source)
            let start = ContinuousClock.now
            let expected = AssetResponse(item: item, range: part.offset...part.end)
            let prior = part.offset - part.start
            do {
                let bytes = try await session.download(from: source, to: output, expected: expected,
                                                       routes: routes, tried: segment.tried) { written, _ in
                    progress.record(index: part.index, received: prior + written, expected: item.size, source: "分块下载")
                }
                let duration = max(0.01, seconds(start.duration(to: .now)))
                return Attempt(segment: segment, source: source, rate: Int64(Double(bytes) / duration), error: nil)
            } catch where isRecoverable(error) {
                // complete 回调在关闭文件之后报告精确写入量，下一请求从第一个未写入字节开始。
                let written = progress.bytes(at: part.index)
                if written < part.end - part.start + 1 {
                    segment.offset = part.start + written
                }
                segment.retries += 1
                return Attempt(segment: segment, source: source, rate: nil, error: error)
            }
        }

        try await withThrowingTaskGroup(of: Attempt?.self) { group in
            defer { group.cancelAll() }
            // 整体不够快时，主动扩容。补测结果作为事件唤醒分派器，无需等慢片完成。
            if remaining >= 8 * 1024 * 1024 {
                group.addTask {
                    var previous = prefix
                    for _ in 0..<3 {
                        try await Task.sleep(for: .seconds(2))
                        let bytes = progress.transferred
                        guard item.size - bytes >= 4 * 1024 * 1024 else { break }
                        if bytes - previous < 16 * 1024 * 1024 {
                            await routes.expandIfNeeded()
                            break
                        }
                        previous = bytes
                    }
                    return nil
                }
            }
            var running = 0
            var lastError: Error?
            var refreshed = false
            var consecutiveFailures = 0
            var completed = 0
            var recovered = 0
            while !pending.isEmpty || running > 0 {
                try Task.checkCancellation()
                let exhausted = consecutiveFailures >= 12 || (pending.first?.retries ?? 0) >= 8
                while !exhausted, running < 8, let part = pending.first, part.retries < 8 {
                    guard let source = await routes.reserve(excluding: part.tried, allowCooling: refreshed && running == 0) else { break }
                    pending.removeFirst()
                    running += 1
                    group.addTask { try await fetch(part, source) }
                }
                if running == 0 {
                    if !refreshed && !exhausted {
                        refreshed = true
                        _ = await routes.more()
                        continue
                    }
                    if !exhausted && !pending[0].tried.isEmpty {
                        pending[0].tried.removeAll()
                        refreshed = false
                        continue
                    }
                    if prefix > 0 || completed > 0 || pending.contains(where: { $0.offset > $0.start }) {
                        throw GitHubError.network("剩余分片多次续传失败，未自动重下整包。\(lastError?.localizedDescription ?? "")")
                    }
                    throw lastError ?? AssetTransferError.invalidRange
                }
                guard let event = try await group.next() else { break }
                guard let result = event else { continue }
                running -= 1
                await routes.release(result.source, rate: result.rate)
                let part = result.segment
                if let error = result.error {
                    consecutiveFailures += 1
                    lastError = error
                    progress.retry()
                    DownloadLog.write("分片 \(part.index + 1)/\(count) ← \(result.source.host ?? "") · \(error.localizedDescription) · 续传偏移 \(part.offset)", issue: true)
                    pending.append(part)
                    refreshed = false
                } else {
                    consecutiveFailures = 0
                    completed += 1
                    if part.retries > 0 { recovered += 1 }
                }
            }
            try Task.checkCancellation()
            guard completed == count else { throw GitHubError.network("分片数量不完整") }
            await routes.stop() // 文件完成后无需等待补测超时。
            let summary = await routes.summary
            DownloadLog.write("分片完成 \(completed)/\(count) · \(recovered) 段换源恢复 · 已按偏移写入 · \(summary)")
        }
        progress.finish()
    }

    private static func verify(_ file: URL, item: DownloadItem,
                               report: @escaping @Sendable (AssetTransferUpdate) -> Void) throws {
        report(.verifying)
        try Task.checkCancellation()
        try AssetResponse(item: item).validateFile(file)
        if let digest = item.digest, digest.lowercased().hasPrefix("sha256:") {
            let input = try FileHandle(forReadingFrom: file)
            defer { try? input.close() }
            var hash = SHA256()
            while let data = try input.read(upToCount: 1024 * 1024), !data.isEmpty {
                try Task.checkCancellation()
                hash.update(data: data)
            }
            let actual = hash.finalize().map { String(format: "%02x", $0) }.joined()
            guard "sha256:\(actual)" == digest.lowercased() else { throw AssetTransferError.checksum }
        }
    }

    private static func publish(_ file: URL, to destination: URL) throws -> URL {
        try Task.checkCancellation()
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: file)
        } else {
            try fm.moveItem(at: file, to: destination)
        }
        return destination
    }

    private static func isRecoverable(_ error: Error) -> Bool {
        !Task.isCancelled && (error is AssetTransferError || error is URLError || error is TransferDelay)
    }
}

private final class AssetProgress: @unchecked Sendable {
    private let lock = NSLock()
    private let report: @Sendable (AssetTransferUpdate) -> Void
    private var pieces: [Int64]
    private var expected: Int64
    private var lastData = ContinuousClock.now
    private var lastSample = ContinuousClock.now
    private var sampleBytes: Int64 = 0
    private var speed: Int64 = 0
    private var waiting = false
    private var finished = false

    init(pieceCount: Int, expected: Int64, prefix: Int64 = 0, report: @escaping @Sendable (AssetTransferUpdate) -> Void) {
        pieces = Array(repeating: 0, count: pieceCount)
        pieces[pieceCount - 1] = prefix
        self.expected = expected
        self.report = report
    }

    func watch() -> Task<Void, Error> {
        Task {
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(500))
                lock.withLock {
                    guard !finished, !waiting, lastData.duration(to: .now) >= .seconds(2) else { return }
                    waiting = true
                    report(.waitingForData(received: received, expected: expected))
                }
            }
        }
    }

    func finish() { lock.withLock { finished = true } }

    var transferred: Int64 { lock.withLock { received } }

    func bytes(at index: Int) -> Int64 { lock.withLock { pieces[index] } }

    func record(index: Int, received: Int64, expected: Int64, source: String) {
        lock.withLock {
            guard !finished else { return }
            let increment = max(0, received - pieces[index])
            let now = ContinuousClock.now
            if increment > 0 {
                lastData = now
                waiting = false
            }
            sampleBytes += increment
            pieces[index] = received
            self.expected = expected
            let elapsed = lastSample.duration(to: now)
            if elapsed >= .milliseconds(500) {
                let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                speed = Int64(Double(sampleBytes) / seconds)
                sampleBytes = 0
                lastSample = now
            }
            report(.downloading(received: self.received, expected: expected, speed: speed, source: source))
        }
    }

    func retry() {
        lock.withLock {
            guard !finished else { return }
            report(.downloading(received: received, expected: expected, speed: speed, source: "正在重试分片"))
        }
    }

    private var received: Int64 {
        let total = pieces.reduce(0, +)
        return expected > 0 ? min(total, expected - 1) : total
    }
}
