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

private final class ScopedRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    let context: RequestContext
    let range: HLSResource.ByteRange?

    init(context: RequestContext, range: HLSResource.ByteRange?) {
        self.context = context
        self.range = range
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
        let (playlist, finalURL) = try await readPlaylist(url, context: context)
        switch playlist {
        case .master(let choices): return choices
        case .media(let media):
            try media.validate()
            return [StreamChoice(video: finalURL)]
        }
    }

    func download(_ choice: StreamChoice, context: RequestContext, destination: URL,
                  stagedAt folder: URL, progress: @escaping @Sendable (Int, Int) async -> Void,
                  onReconnect: @escaping @Sendable (Int, Int) async -> Void,
                  onMerge: @escaping @Sendable () async -> Void) async throws {
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }

        let video = try await media(choice.video, context: context)
        let videoLocal = video.localFiles(prefix: "video")
        let videoPlaylist = folder.appendingPathComponent("video.m3u8")
        try videoLocal.text.write(to: videoPlaylist, atomically: true, encoding: .utf8)
        var pieces = videoLocal.files
        var input = videoPlaylist
        let externalAudio = choice.audio != nil
        if let audioURL = choice.audio {
            let audio = try await media(audioURL, context: context)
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

        try await downloadPieces(pieces, context: context, folder: folder, progress: progress, onReconnect: onReconnect)
        try Task.checkCancellation()
        let temporaryResult = folder.appendingPathComponent("export.mp4")
        await onMerge()
        try await remux(input: input, output: temporaryResult, externalAudio: externalAudio, duration: video.duration)
        try Task.checkCancellation()
        try files.moveItem(at: temporaryResult, to: destination)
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
                        progress: @escaping @Sendable (Int, Int) async -> Void,
                        onReconnect: @escaping @Sendable (Int, Int) async -> Void) async throws {
        await progress(0, pieces.count)
        do {
            try await transfer(pieces, total: pieces.count, context: context, folder: folder,
                               session: session, concurrency: Self.concurrentFragments, retryTLS: false, progress: progress)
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
                               session: reconnect, concurrency: 1, retryTLS: true, progress: progress)
        }
    }

    private func transfer(_ pieces: [LocalPiece], total: Int, context: RequestContext, folder: URL,
                          session: URLSession, concurrency: Int, retryTLS: Bool,
                          progress: @escaping @Sendable (Int, Int) async -> Void) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            var next = pieces.makeIterator()
            for _ in 0..<min(concurrency, pieces.count) {
                guard let piece = next.next() else { break }
                group.addTask { try await save(piece, context: context, folder: folder, session: session, retryTLS: retryTLS) }
            }
            var complete = total - pieces.count
            while try await group.next() != nil {
                try Task.checkCancellation()
                complete += 1
                await progress(complete, total)
                if let piece = next.next() {
                    group.addTask { try await save(piece, context: context, folder: folder, session: session, retryTLS: retryTLS) }
                }
            }
        }
    }

    private func save(_ piece: LocalPiece, context: RequestContext, folder: URL,
                      session: URLSession, retryTLS: Bool) async throws {
        for attempt in 0...2 {
            try Task.checkCancellation()
            do {
                let (location, response) = try await fetch(piece.resource, context: context, session: session, stage: .fragment)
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
                       stage: HLSNetworkFailure.Stage) async throws -> (URL, URLResponse) {
        let request = context.request(for: resource.url, range: resource.range)
        let delegate = ScopedRedirects(context: context, range: resource.range)
        do {
            return try await session.download(for: request, delegate: delegate)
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
