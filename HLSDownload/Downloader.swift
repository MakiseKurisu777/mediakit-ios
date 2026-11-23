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

struct HLSDownloader: Sendable {
    private static let playlistLimit = 2 * 1024 * 1024
    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 600
        configuration.httpMaximumConnectionsPerHost = 5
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

        try await downloadPieces(pieces, context: context, folder: folder, progress: progress)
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
        let delegate = ScopedRedirects(context: context, range: nil)
        let (location, response) = try await session.download(for: context.request(for: url), delegate: delegate)
        defer { try? FileManager.default.removeItem(at: location) }
        try validate(response, location: location, range: nil)
        guard let finalURL = response.url,
              let size = try location.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= Self.playlistLimit else { throw HLSError.size }
        guard let text = try? String(contentsOf: location, encoding: .utf8) else { throw HLSError.playlist }
        return (try HLSPlaylist.parse(text, base: finalURL), finalURL)
    }

    private func downloadPieces(_ pieces: [LocalPiece], context: RequestContext, folder: URL,
                                progress: @escaping @Sendable (Int, Int) async -> Void) async throws {
        await progress(0, pieces.count)
        try await withThrowingTaskGroup(of: Void.self) { group in
            var next = 0
            for _ in 0..<min(5, pieces.count) {
                let piece = pieces[next]
                group.addTask { try await save(piece, context: context, folder: folder) }
                next += 1
            }
            var complete = 0
            while try await group.next() != nil {
                try Task.checkCancellation()
                complete += 1
                await progress(complete, pieces.count)
                if next < pieces.count {
                    let piece = pieces[next]
                    group.addTask { try await save(piece, context: context, folder: folder) }
                    next += 1
                }
            }
        }
    }

    private func save(_ piece: LocalPiece, context: RequestContext, folder: URL) async throws {
        let request = context.request(for: piece.resource.url, range: piece.resource.range)
        let delegate = ScopedRedirects(context: context, range: piece.resource.range)
        for attempt in 0...2 {
            try Task.checkCancellation()
            do {
                let (location, response) = try await session.download(for: request, delegate: delegate)
                defer { try? FileManager.default.removeItem(at: location) }
                try Task.checkCancellation()
                try validate(response, location: location, range: piece.resource.range)
                try FileManager.default.moveItem(at: location, to: folder.appendingPathComponent(piece.name))
                return
            } catch {
                if attempt == 2 || !isTransient(error) { throw error }
                try await Task.sleep(for: .seconds(attempt + 1))
            }
        }
    }

    private func isTransient(_ error: Error) -> Bool {
        if case HLSError.http(let code) = error { return [408, 429, 500, 502, 503, 504].contains(code) }
        return [.timedOut, .networkConnectionLost, .cannotConnectToHost, .notConnectedToInternet]
            .contains((error as? URLError)?.code)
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
