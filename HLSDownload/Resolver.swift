import Foundation

struct MediaSource: Equatable, Sendable {
    let urls: [URL]
    let referer: String?

    init(urls: [URL], referer: String? = nil) {
        self.urls = urls
        self.referer = referer
    }

    static func remote(_ candidates: [String], referer: String = SharePlatform.douyin.referer) -> Self? {
        let urls = candidates.compactMap { value -> URL? in
            guard var components = URLComponents(string: value),
                  components.host?.isEmpty == false,
                  components.user == nil, components.password == nil else { return nil }
            if components.scheme == "http" { components.scheme = "https" }
            guard components.scheme == "https" else { return nil }
            return components.url
        }
        var seen = Set<URL>()
        let unique = urls.filter { seen.insert($0).inserted }
        return unique.isEmpty ? nil : Self(urls: unique, referer: referer)
    }
}

enum CompleteMediaResponse {
    static func received(_ response: HTTPURLResponse, bytes: Int) -> Bool {
        guard bytes > 0, response.mimeType?.lowercased() != "text/html" else { return false }
        if response.statusCode == 200 { return true }
        guard response.statusCode == 206,
              let range = response.value(forHTTPHeaderField: "Content-Range"), range.hasPrefix("bytes 0-") else {
            return false
        }
        let limits = range.dropFirst("bytes 0-".count).split(separator: "/")
        guard limits.count == 2, let end = Int(limits[0]), let total = Int(limits[1]) else { return false }
        return total == bytes && end == total - 1
    }
}

struct VideoVariant: Equatable, Identifiable, Sendable {
    let id: Int
    let label: String
    let video: MediaSource
    let audio: MediaSource?
}

struct AlbumItem: Equatable, Sendable {
    let image: MediaSource?
    let video: MediaSource?
    let expectsMotion: Bool

    init(image: MediaSource?, video: MediaSource? = nil, expectsMotion: Bool = false) {
        self.image = image
        self.video = video
        self.expectsMotion = expectsMotion || video != nil
    }
}

struct Post: Equatable, Sendable {
    enum Media: Equatable, Sendable {
        case video(source: MediaSource?, cover: MediaSource?, duration: Double?)
        case album([AlbumItem])
    }

    let id: String
    let author: String
    let caption: String
    let media: Media
    let isDemo: Bool
    let platform: SharePlatform
    let videoVariants: [VideoVariant]

    init(
        id: String, author: String, caption: String, media: Media, isDemo: Bool,
        platform: SharePlatform = .douyin, videoVariants: [VideoVariant] = []
    ) {
        self.id = id
        self.author = author
        self.caption = caption
        self.media = media
        self.isDemo = isDemo
        self.platform = platform
        self.videoVariants = videoVariants
    }
}

enum ClipnestError: LocalizedError, Equatable {
    case invalidLink, invalidServer, missingServer, missingKey, unauthorized
    case unavailablePost, unsupportedPost, invalidResponse, serverBusy, identityUnavailable
    case upstreamChanged, timeout, mediaUnavailable, photosDenied, publicShareUnavailable, xiaohongshuUnavailable, bilibiliPartUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidLink: "请粘贴抖音、小红书或 B 站的作品链接或分享文字。"
        case .invalidServer: "请输入以 https:// 开头的解析服务地址。"
        case .missingServer: "先在设置里连接你的解析服务，再解析抖音链接。"
        case .missingKey: "请输入解析服务的 API Key。"
        case .unauthorized: "解析服务拒绝了请求。请检查 API Key 和抖音读取权限。"
        case .unavailablePost: "作品无法访问，可能已删除、设为私密或分享链接已失效。"
        case .unsupportedPost: "这个链接没有指向支持的视频或图文作品。"
        case .invalidResponse: "解析服务返回了无法识别的数据。请检查服务地址和版本。"
        case .serverBusy: "解析服务暂时繁忙，请稍后重试。"
        case .identityUnavailable: "解析服务暂时无法访问抖音，请检查服务的抖音账号连接。"
        case .upstreamChanged: "解析服务未能读取抖音数据，请检查服务是否有更新。"
        case .timeout: "解析等待超时，请稍后重试。"
        case .mediaUnavailable: "暂时无法取得媒体文件。请重新解析链接后重试。"
        case .photosDenied: "请在系统设置中允许 MediaKit 添加照片和视频。"
        case .publicShareUnavailable: "平台暂时没有返回可下载的内容，请稍后重试。"
        case .xiaohongshuUnavailable: "小红书暂时无法读取这篇笔记。请在 App 内重新复制分享链接后重试。"
        case .bilibiliPartUnavailable: "链接所指的分 P 不存在或已移除。"
        }
    }
}

struct ResolverConnection: Equatable, Sendable {
    static let preferenceKey = "resolverURL"
    static let needsKeyConfirmation = "resolverNeedsKeyConfirmation"

    let baseURL: URL
    let apiKey: String

    static func address(_ value: String) -> URL? {
        guard let parts = URLComponents(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme?.lowercased() == "https", parts.host?.isEmpty == false,
              parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil else { return nil }
        return parts.url
    }

    init(address: String, apiKey: String) throws {
        guard !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ClipnestError.missingServer
        }
        guard let baseURL = Self.address(address) else { throw ClipnestError.invalidServer }
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw ClipnestError.missingKey
        }
        self.baseURL = baseURL
        self.apiKey = key
    }
}

final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

struct DouyinResolver {
    private static let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
    private let connection: ResolverConnection
    private let session: URLSession

    init(connection: ResolverConnection, session: URLSession? = nil) {
        self.connection = connection
        self.session = session ?? Self.session
    }

    func resolve(url: URL, refresh: Bool = false) async throws -> Post {
        let endpoint = connection.baseURL.appendingPathComponent("api/v1/parse")
        guard var parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw ClipnestError.invalidServer
        }
        parts.queryItems = refresh ? [URLQueryItem(name: "refresh", value: "true")] : nil
        guard let endpoint = parts.url else { throw ClipnestError.invalidServer }
        let body = try JSONEncoder().encode(ParseBody(url: url.absoluteString))
        let (status, data) = try await send(endpoint, body: body)
        if status == 200 {
            return try decode(data, as: Content.self).asPost()
        }
        guard status == 202, let id = UUID(uuidString: try decode(data, as: Pending.self).task_id) else {
            throw ClipnestError.invalidResponse
        }
        let taskURL = connection.baseURL.appendingPathComponent("api/v1/tasks/\(id.uuidString.lowercased())")
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(70)
        while clock.now < deadline {
            try await Task.sleep(for: .milliseconds(1600))
            let (status, data) = try await send(taskURL)
            guard status == 200 else { throw ClipnestError.invalidResponse }
            let value = try decode(data, as: TaskResult.self)
            switch value.state {
            case "done":
                guard let content = value.data else { throw ClipnestError.invalidResponse }
                return try content.asPost()
            case "failed", "cancelled":
                throw failure(code: value.error?.code, status: nil)
            case "queued", "running":
                continue
            default:
                throw ClipnestError.invalidResponse
            }
        }
        throw ClipnestError.timeout
    }

    private func send(_ url: URL, body: Data? = nil) async throws -> (Int, Data) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(connection.apiKey, forHTTPHeaderField: "X-API-Key")
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw ClipnestError.invalidResponse }
        let status = response.statusCode
        guard (200...299).contains(status) else {
            let error = try? JSONDecoder().decode(Envelope<Pending>.self, from: data).error
            throw failure(code: error?.code, status: status)
        }
        return (status, data)
    }

    private func decode<Value: Decodable>(_ data: Data, as type: Value.Type) throws -> Value {
        guard let envelope = try? JSONDecoder().decode(Envelope<Value>.self, from: data) else {
            throw ClipnestError.invalidResponse
        }
        guard envelope.success, let value = envelope.data else {
            throw failure(code: envelope.error?.code, status: nil)
        }
        return value
    }

    private func failure(code: String?, status: Int?) -> ClipnestError {
        switch code {
        case "INVALID_URL": return .unavailablePost
        case "UNSUPPORTED_CONTENT": return .unsupportedPost
        case "CONTENT_PRIVATE", "NOT_FOUND": return .unavailablePost
        case "MEDIA_WITHHELD": return .mediaUnavailable
        case "UNAUTHENTICATED", "FORBIDDEN_SCOPE": return .unauthorized
        case "IDENTITY_POOL_EXHAUSTED", "IDENTITY_LOGIN_REQUIRED", "UPSTREAM_RISK_CONTROL", "UPSTREAM_UNREACHABLE":
            return .identityUnavailable
        case "SIGNING_FAILED", "UPSTREAM_CHANGED": return .upstreamChanged
        case "RATE_LIMITED", "QUEUE_FULL", "ENDPOINT_CIRCUIT_OPEN": return .serverBusy
        case "TASK_NOT_FOUND": return .timeout
        default:
            if status == 401 || status == 403 { return .unauthorized }
            if [429, 502, 503, 504].contains(status ?? 0) { return .serverBusy }
            return .invalidResponse
        }
    }

    private struct ParseBody: Encodable { let url: String }
    private struct Pending: Decodable { let task_id: String }
    private struct ServiceError: Decodable { let code: String }
    private struct TaskResult: Decodable {
        let state: String
        let data: Content?
        let error: ServiceError?
    }

    private struct Envelope<Value: Decodable>: Decodable {
        let success: Bool
        let data: Value?
        let error: ServiceError?
    }

    private struct Content: Decodable {
        struct Author: Decodable { let nickname: String }
        struct Asset: Decodable {
            let url: String
            let urls: [String]?
            let watermark: Bool?
            var candidates: [String] { [url] + (urls ?? []) }
            var source: MediaSource? { MediaSource.remote(candidates) }
        }
        struct Slide: Decodable {
            let url: String?
            let urls: [String]?
            let video: Asset?

            var item: AlbumItem? {
                let image = MediaSource.remote([url].compactMap { $0 } + (urls ?? []))
                let motion = DouyinPublicResolver.cleanVideo(video?.candidates ?? [])
                guard image != nil || motion != nil else { return nil }
                return AlbumItem(image: image, video: motion)
            }
        }
        struct Media: Decodable {
            let images: [Slide]?
            let covers: [Asset]?
            let video: Asset?
            let streams: [Asset]?
        }

        let platform: String?
        let content_id: String?
        let kind: String?
        let description: String?
        let author: Author?
        let duration_ms: Int?
        let is_deleted: Bool?
        let is_private: Bool?
        let media: Media?

        func asPost() throws -> Post {
            guard platform == "douyin", let kind, let id = content_id else {
                throw ClipnestError.unsupportedPost
            }
            guard is_deleted != true, is_private != true else { throw ClipnestError.unavailablePost }
            let assets: Post.Media
            switch kind {
            case "image_album":
                assets = .album((media?.images ?? []).compactMap(\.item))
            case "video":
                let streams = ([media?.video].compactMap { $0 } + (media?.streams ?? []))
                    .filter { $0.watermark != true }
                let candidates = streams.flatMap(\.candidates)
                let cover = MediaSource.remote((media?.covers ?? []).flatMap(\.candidates))
                let duration = duration_ms.flatMap { $0 > 0 ? Double($0) / 1000 : nil }
                assets = .video(source: DouyinPublicResolver.cleanVideo(candidates), cover: cover, duration: duration)
            default:
                throw ClipnestError.unsupportedPost
            }
            return Post(id: id, author: author?.nickname ?? "", caption: description ?? "", media: assets, isDemo: false)
        }
    }
}
