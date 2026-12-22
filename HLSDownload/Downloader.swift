import Foundation

struct RequestContext: Sendable {
    var page: URL?
    var userAgent: String?
    var cookies: [HTTPCookie] = []

    func request(for url: URL, range: HLSResource.ByteRange? = nil) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 40)
        if let userAgent { request.setValue(userAgent, forHTTPHeaderField: "User-Agent") }
        if let page, !(page.scheme == "https" && url.scheme == "http"),
           var referrer = URLComponents(url: page, resolvingAgainstBaseURL: true) {
            if page.scheme != url.scheme || page.host?.lowercased() != url.host?.lowercased() ||
                Self.effectivePort(page) != Self.effectivePort(url) {
                referrer.path = "/"
                referrer.query = nil
            }
            request.setValue(referrer.string, forHTTPHeaderField: "Referer")
        }
        let eligibleCookies = cookies.filter { Self.matches($0, url: url) }.sorted { $0.path.count > $1.path.count }
        for (key, value) in HTTPCookie.requestHeaderFields(with: eligibleCookies) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if let range { request.setValue("bytes=\(range.start)-\(range.end)", forHTTPHeaderField: "Range") }
        return request
    }

    private static func effectivePort(_ url: URL) -> Int { url.port ?? (url.scheme == "https" ? 443 : 80) }

    private static func matches(_ cookie: HTTPCookie, url: URL) -> Bool {
        guard let host = url.host?.lowercased(),
              cookie.expiresDate.map({ $0 > Date() }) ?? true,
              !cookie.isSecure || url.scheme == "https" else { return false }
        let domain = cookie.domain.lowercased()
        let belongsToDomain = domain.hasPrefix(".")
            ? host == String(domain.dropFirst()) || host.hasSuffix(domain)
            : host == domain
        let path = URLComponents(url: url, resolvingAgainstBaseURL: true)?.percentEncodedPath ?? "/"
        let actualPath = path.isEmpty ? "/" : path
        return belongsToDomain && (actualPath == cookie.path ||
            actualPath.hasPrefix(cookie.path.hasSuffix("/") ? cookie.path : cookie.path + "/"))
    }
}

final class DownloadRate: @unchecked Sendable {
    private let lock = NSLock()
    private let clock = ContinuousClock()
    private var bytes: Int64 = 0
    private var lastBytes: Int64 = 0
    private var lastSample = ContinuousClock.now
    private var speed = 0.0

    func record(_ increment: Int64) {
        guard increment > 0 else { return }
        lock.withLock { bytes += increment }
    }

    func sample() -> Int64 {
        lock.withLock {
            let now = clock.now
            let elapsed = lastSample.duration(to: now).components
            let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            guard seconds > 0 else { return Int64(speed) }
            let instant = Double(bytes - lastBytes) / seconds
            speed = instant == 0 || speed == 0 ? instant : 0.65 * instant + 0.35 * speed
            lastSample = now
            lastBytes = bytes
            return Int64(speed)
        }
    }
}

private final class ScopedRedirects: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let context: RequestContext
    let range: HLSResource.ByteRange?
    private let rate: DownloadRate?
    private let lock = NSLock()
    private var reported: Int64 = 0

    init(context: RequestContext, range: HLSResource.ByteRange?, rate: DownloadRate?) {
        self.context = context
        self.range = range
        self.rate = rate
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        record(totalBytesWritten)
    }

    func record(_ total: Int64) {
        guard let rate else { return }
        lock.withLock {
            guard total > reported else { return }
            rate.record(total - reported)
            reported = total
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let target = request.url.flatMap({ webURL($0.absoluteString) }),
              !(response.url?.scheme == "https" && target.scheme == "http") else {
            completionHandler(nil)
            return
        }
        completionHandler(context.request(for: target, range: range))
    }
}

struct HLSNetworkFailure: LocalizedError {
    enum Stage: String {
        case playlist = "读取播放列表"
        case fragment = "下载分片"
    }

    let stage: Stage
    let address: URL
    let cause: URLError

    var errorDescription: String? {
        let host = (cause.failingURL ?? address).host ?? "未知服务器"
        let reason: String
        switch cause.code {
        case .secureConnectionFailed:
            reason = "TLS 安全连接失败"
        case .serverCertificateHasBadDate, .serverCertificateUntrusted,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
            reason = "服务器证书校验失败"
        default:
            reason = cause.localizedDescription
        }
        let underlying = (cause as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
        let code = "NSURLError \(cause.code.rawValue)"
        let details = underlying.map { "\(code)，\($0.domain) \($0.code)" } ?? code
        return "\(stage.rawValue)失败。\(reason)（\(host)，\(details)）。"
    }
}

struct StreamCatalogEntry: Sendable {
    let choices: [StreamChoice]
    let isMaster: Bool
    var duration: Double?
}

struct HLSDownloader: Sendable {
    private static let playlistLimit = 2 * 1024 * 1024
    private static let concurrentFragments = 5
    private let session: URLSession

    init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 600
        configuration.httpMaximumConnectionsPerHost = Self.concurrentFragments
        session = URLSession(configuration: configuration)
    }

    func choices(for url: URL, context: RequestContext) async throws -> [StreamChoice] {
        try await inspect(url, context: context).choices
    }

    func inspect(_ url: URL, context: RequestContext) async throws -> StreamCatalogEntry {
        let (playlist, finalURL) = try await readPlaylist(url, context: context)
        switch playlist {
        case .master(let choices): return StreamCatalogEntry(choices: choices, isMaster: true)
        case .media(let media):
            try media.validate()
            return StreamCatalogEntry(choices: [StreamChoice(video: finalURL)], isMaster: false,
                                      duration: media.duration)
        }
    }

    func duration(for choice: StreamChoice, context: RequestContext) async throws -> Double {
        try await media(choice.video, context: context).duration
    }

    func preview(_ choice: StreamChoice, context: RequestContext, folder: URL, seconds: Double = 8) async throws -> URL {
        let destination = folder.appendingPathComponent("preview.mp4")
        try await download(choice, context: context, destination: destination,
                           stagedAt: folder.appendingPathComponent("fragments"), sampleLength: seconds,
                           progress: { _, _ in }, onReconnect: { _, _ in }, onMerge: {})
        return destination
    }

    func download(_ choice: StreamChoice, context: RequestContext, destination: URL,
                  stagedAt folder: URL, rate: DownloadRate? = nil, sampleLength: Double? = nil,
                  progress: @escaping @Sendable (Int, Int) async -> Void,
                  onReconnect: @escaping @Sendable (Int, Int) async -> Void,
                  onMerge: @escaping @Sendable () async -> Void) async throws {
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }

        let sourceVideo = try await media(choice.video, context: context)
        let video = sampleLength.map { sourceVideo.preview(upTo: $0) } ?? sourceVideo
        let videoLocal = video.localFiles(prefix: "video")
        let videoPlaylist = folder.appendingPathComponent("video.m3u8")
        try videoLocal.text.write(to: videoPlaylist, atomically: true, encoding: .utf8)
        var pieces = videoLocal.files
        var input = videoPlaylist
        let externalAudio = choice.audio != nil
        if let audioURL = choice.audio {
            let sourceAudio = try await media(audioURL, context: context)
            let audio = sampleLength == nil ? sourceAudio : sourceAudio.preview(upTo: video.duration)
            let audioLocal = audio.localFiles(prefix: "audio")
            try audioLocal.text.write(to: folder.appendingPathComponent("audio.m3u8"), atomically: true, encoding: .utf8)
            pieces += audioLocal.files
            input = folder.appendingPathComponent("streams.m3u8")
            let master = """
            #EXTM3U
            #EXT-X-VERSION:7
            #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio",NAME="Default",DEFAULT=YES,AUTOSELECT=YES,URI="audio.m3u8"
            #EXT-X-STREAM-INF:BANDWIDTH=\(max(1, choice.bandwidth ?? 1_000_000)),AUDIO="audio"
            video.m3u8

            """
            try master.write(to: input, atomically: true, encoding: .utf8)
        }

        try await downloadPieces(pieces, context: context, folder: folder, rate: rate,
                                 progress: progress, onReconnect: onReconnect)
        try Task.checkCancellation()
        let temporaryResult = folder.appendingPathComponent("export.mp4")
        await onMerge()
        try await remux(input: input, output: temporaryResult, externalAudio: externalAudio,
                        duration: sampleLength == nil ? video.duration : 0)
        try Task.checkCancellation()
        try files.moveItem(at: temporaryResult, to: destination)
        try? files.setAttributes([.modificationDate: Date()], ofItemAtPath: destination.path)
    }

    private func media(_ url: URL, context: RequestContext) async throws -> MediaPlaylist {
        let (playlist, _) = try await readPlaylist(url, context: context)
        guard case .media(let media) = playlist else { throw HLSError.unsupported("嵌套主播放列表") }
        try media.validate()
        return media
    }

    private func readPlaylist(_ url: URL, context: RequestContext) async throws -> (HLSPlaylist, URL) {
        let (location, response) = try await fetch(HLSResource(url: url), context: context,
                                                    session: session, stage: .playlist)
        defer { try? FileManager.default.removeItem(at: location) }
        try validate(response, location: location, range: nil)
        guard let finalURL = response.url,
              let size = try location.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= Self.playlistLimit else { throw HLSError.size }
        guard let text = try? String(contentsOf: location, encoding: .utf8) else { throw HLSError.playlist }
        return (try HLSPlaylist.parse(text, base: finalURL), finalURL)
    }

    func downloadPieces(_ pieces: [LocalPiece], context: RequestContext, folder: URL,
                        rate: DownloadRate? = nil, progress: @escaping @Sendable (Int, Int) async -> Void,
                        onReconnect: @escaping @Sendable (Int, Int) async -> Void) async throws {
        await progress(0, pieces.count)
        do {
            try await transfer(pieces, total: pieces.count, context: context, folder: folder,
                               session: session, concurrency: Self.concurrentFragments, retryTLS: false, rate: rate, progress: progress)
        } catch let failure as HLSNetworkFailure where failure.cause.code == .secureConnectionFailed {
            try Task.checkCancellation()
            // The previous task group has closed, so its completed files can be reused safely.
            let remaining = pieces.filter { !FileManager.default.fileExists(atPath: folder.appendingPathComponent($0.name).path) }
            await onReconnect(pieces.count - remaining.count, pieces.count)
            let settings = session.configuration
            settings.httpMaximumConnectionsPerHost = 1
            let reconnect = URLSession(configuration: settings)
            defer { reconnect.finishTasksAndInvalidate() }
            try await transfer(remaining, total: pieces.count, context: context, folder: folder,
                               session: reconnect, concurrency: 1, retryTLS: true, rate: rate, progress: progress)
        }
    }

    private func transfer(_ pieces: [LocalPiece], total: Int, context: RequestContext, folder: URL,
                          session: URLSession, concurrency: Int, retryTLS: Bool, rate: DownloadRate?,
                          progress: @escaping @Sendable (Int, Int) async -> Void) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            var next = pieces.makeIterator()
            for _ in 0..<min(concurrency, pieces.count) {
                guard let piece = next.next() else { break }
                group.addTask { try await save(piece, context: context, folder: folder, session: session, retryTLS: retryTLS, rate: rate) }
            }
            var complete = total - pieces.count
            while try await group.next() != nil {
                try Task.checkCancellation()
                complete += 1
                await progress(complete, total)
                if let piece = next.next() {
                    group.addTask { try await save(piece, context: context, folder: folder, session: session, retryTLS: retryTLS, rate: rate) }
                }
            }
        }
    }

    private func save(_ piece: LocalPiece, context: RequestContext, folder: URL,
                      session: URLSession, retryTLS: Bool, rate: DownloadRate?) async throws {
        for attempt in 0...2 {
            try Task.checkCancellation()
            do {
                let (location, response) = try await fetch(piece.resource, context: context, session: session,
                                                            stage: .fragment, rate: rate)
                defer { try? FileManager.default.removeItem(at: location) }
                try Task.checkCancellation()
                try validate(response, location: location, range: piece.resource.range)
                try FileManager.default.moveItem(at: location, to: folder.appendingPathComponent(piece.name))
                return
            } catch {
                if attempt == 2 || !isTransient(error, retryTLS: retryTLS) { throw error }
                try await Task.sleep(for: .seconds(attempt + 1))
            }
        }
    }

    private func fetch(_ resource: HLSResource, context: RequestContext, session: URLSession,
                       stage: HLSNetworkFailure.Stage, rate: DownloadRate? = nil) async throws -> (URL, URLResponse) {
        let request = context.request(for: resource.url, range: resource.range)
        let delegate = ScopedRedirects(context: context, range: resource.range, rate: rate)
        do {
            let (location, response) = try await session.download(for: request, delegate: delegate)
            if rate != nil, let bytes = try? location.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                delegate.record(Int64(bytes))
            }
            return (location, response)
        } catch let cause as URLError where cause.code != .cancelled {
            throw HLSNetworkFailure(stage: stage, address: resource.url, cause: cause)
        }
    }

    private func isTransient(_ error: Error, retryTLS: Bool) -> Bool {
        if case HLSError.http(let code) = error { return [408, 429, 500, 502, 503, 504].contains(code) }
        guard let code = (error as? HLSNetworkFailure)?.cause.code else { return false }
        if retryTLS && code == .secureConnectionFailed { return true }
        return [.timedOut, .networkConnectionLost, .cannotConnectToHost, .notConnectedToInternet]
            .contains(code)
    }

    private func validate(_ response: URLResponse, location: URL, range: HLSResource.ByteRange?) throws {
        guard let http = response as? HTTPURLResponse else { throw HLSError.playlist }
        guard (200..<300).contains(http.statusCode) else { throw HLSError.http(http.statusCode) }
        let size = try location.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        if let range {
            let expected = "bytes \(range.start)-\(range.end)/"
            guard http.statusCode == 206,
                  http.value(forHTTPHeaderField: "Content-Range")?.lowercased().hasPrefix(expected) == true,
                  Int64(size) == range.length else { throw HLSError.range }
        } else {
            guard http.statusCode != 206, size > 0 else { throw HLSError.range }
        }
    }
}

private final class MuxCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() { lock.withLock { cancelled = true } }
    var isCancelled: Bool { lock.withLock { cancelled } }
}

private func remux(input: URL, output: URL, externalAudio: Bool, duration: Double) async throws {
    let cancellation = MuxCancellation()
    let job = Task.detached(priority: .utility) {
        var message = [CChar](repeating: 0, count: 256)
        let context = Unmanaged.passUnretained(cancellation).toOpaque()
        let result = hls_make_mp4(input.path, output.path, externalAudio ? 1 : 0, duration, { raw in
            guard let raw else { return 0 }
            return Unmanaged<MuxCancellation>.fromOpaque(raw).takeUnretainedValue().isCancelled ? 1 : 0
        }, context, &message, message.count)
        if cancellation.isCancelled { throw CancellationError() }
        guard result == 0 else {
            throw HLSError.mux(message.withUnsafeBufferPointer { String(cString: $0.baseAddress!) })
        }
    }
    try await withTaskCancellationHandler {
        try await job.value
    } onCancel: {
        cancellation.cancel()
    }
}
