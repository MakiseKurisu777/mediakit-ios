import Foundation

struct DouyinPublicResolver {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }()
    private static let visitor = VisitorCookie()
    static let userAgent = "Mozilla/5.0 (Linux; Android 11; SAMSUNG SM-G973U) AppleWebKit/537.36 (KHTML, like Gecko) SamsungBrowser/14.2 Chrome/87.0.4280.141 Mobile Safari/537.36"
    private static let documentAccept = "text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,*/*;q=0.8"
    private static let shareHosts: Set<String> = ["iesdouyin.com", "www.iesdouyin.com"]
    private static let longHosts: Set<String> = ["douyin.com", "www.douyin.com", "m.douyin.com"]

    private let session: URLSession
    private let visitor: VisitorCookie

    init(session: URLSession? = nil) {
        self.session = session ?? Self.session
        self.visitor = session == nil ? Self.visitor : VisitorCookie()
    }

    func resolve(url: URL) async throws -> Post {
        let reference = try await reference(from: url)
        if reference.kind == "slides" {
            do {
                return try await slides(reference)
            } catch {
                try Task.checkCancellation()
                // Some older albums still include their media in the HTML.
            }
        }
        let cookie = try await visitor.value(session: session)
        var request = Self.request(reference.url)
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else {
            throw ClipnestError.publicShareUnavailable
        }
        if response.statusCode == 401 || response.statusCode == 403 {
            await visitor.invalidate(cookie)
        }
        if response.statusCode == 404 || response.statusCode == 410 {
            throw ClipnestError.unavailablePost
        }
        guard response.statusCode == 200, let html = String(data: data, encoding: .utf8) else {
            throw ClipnestError.publicShareUnavailable
        }
        do {
            return try Self.parsePage(html, id: reference.id, expectsImages: reference.kind != "video")
        } catch ClipnestError.publicShareUnavailable where reference.kind == "note" {
            return try await slides(reference)
        }
    }

    private func slides(_ reference: Reference) async throws -> Post {
        var endpoint = URLComponents()
        endpoint.scheme = "https"
        endpoint.host = "www.iesdouyin.com"
        endpoint.path = "/web/api/v2/aweme/slidesinfo/"
        endpoint.queryItems = [
            URLQueryItem(name: "aweme_ids", value: "[\(reference.id)]"),
            URLQueryItem(name: "request_source", value: "200")
        ]
        guard let url = endpoint.url else { throw ClipnestError.publicShareUnavailable }
        var request = Self.request(url)
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        request.setValue("https://www.iesdouyin.com/share/slides/\(reference.id)/", forHTTPHeaderField: "Referer")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw ClipnestError.publicShareUnavailable }
        return try Self.parseSlides(data, id: reference.id)
    }

    private func reference(from url: URL) async throws -> Reference {
        if let reference = Self.reference(for: url) { return reference }
        guard url.host == "v.douyin.com" else { throw ClipnestError.unsupportedPost }

        var current = url
        for _ in 0..<4 {
            let (_, response) = try await session.data(for: Self.request(current))
            guard let response = response as? HTTPURLResponse,
                  (300...399).contains(response.statusCode),
                  let location = response.value(forHTTPHeaderField: "Location"),
                  let next = URL(string: location, relativeTo: current)?.absoluteURL,
                  Self.safeHTTPS(next) else {
                throw ClipnestError.unavailablePost
            }

            if let reference = Self.reference(for: next) { return reference }
            guard next.host == "v.douyin.com" else { throw ClipnestError.unsupportedPost }
            current = next
        }
        throw ClipnestError.unavailablePost
    }

    private static func reference(for url: URL) -> Reference? {
        guard safeHTTPS(url), let host = url.host?.lowercased(),
              shareHosts.contains(host) || longHosts.contains(host) else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        let kind: String
        let id: String
        if parts.count == 3, parts[0] == "share", ["video", "note", "slides"].contains(parts[1]) {
            kind = parts[1]
            id = parts[2]
        } else if parts.count == 2, ["video", "note", "slides"].contains(parts[0]) {
            kind = parts[0]
            id = parts[1]
        } else if let modalID = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "modal_id" })?.value {
            kind = "video"
            id = modalID
        } else {
            return nil
        }
        guard (15...21).contains(id.utf8.count), id.utf8.allSatisfy({ (48...57).contains($0) }) else {
            return nil
        }
        if shareHosts.contains(host), parts.first == "share" {
            return Reference(url: url, id: id, kind: kind)
        }
        guard let canonical = URL(string: "https://www.iesdouyin.com/share/\(kind)/\(id)/") else { return nil }
        return Reference(url: canonical, id: id, kind: kind)
    }

    private static func safeHTTPS(_ url: URL) -> Bool {
        url.scheme == "https" && url.user == nil && url.password == nil && url.port == nil
    }

    static func parsePage(_ html: String, id: String, expectsImages: Bool) throws -> Post {
        let pattern = #"(?is)window\._ROUTER_DATA\s*=\s*(\{.*?\})\s*;?\s*</script\s*>"#
        let range = NSRange(html.startIndex..., in: html)
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: html, range: range),
              let dataRange = Range(match.range(at: 1), in: html),
              let payload = try? JSONDecoder().decode(SharePage.self, from: Data(html[dataRange].utf8)) else {
            throw ClipnestError.publicShareUnavailable
        }
        let items = payload.loaderData.values.flatMap { route in
            (route?.slidesInfoRes?.aweme_details ?? []) + (route?.videoInfoRes?.item_list ?? [])
        }
        guard let item = items.first(where: { $0.aweme_id == id }) else {
            throw ClipnestError.publicShareUnavailable
        }

        return try item.post(expectsImages: expectsImages)
    }

    static func parseSlides(_ data: Data, id: String) throws -> Post {
        guard let payload = try? JSONDecoder().decode(SlideResponse.self, from: data),
              payload.status_code == 0,
              let item = payload.aweme_details?.first(where: { $0.aweme_id == id }) else {
            throw ClipnestError.publicShareUnavailable
        }
        return try item.post(expectsImages: true)
    }

    private struct SlideResponse: Decodable {
        let status_code: Int?
        let aweme_details: [SharePage.Item]?
    }

    private static func post(_ item: SharePage.Item, expectsImages: Bool) throws -> Post {
        let images = [item.images, item.image_post_info?.images, item.image_list, item.original_images]
            .compactMap { $0 }.first { !$0.isEmpty } ?? []
        let media: Post.Media
        if !images.isEmpty {
            let sources = images.compactMap(\.item)
            guard !sources.isEmpty else { throw ClipnestError.publicShareUnavailable }
            media = .album(sources)
        } else {
            guard !expectsImages, let video = item.video,
                  let source = Self.cleanVideo(video.play_addr?.url_list ?? []) else { throw ClipnestError.publicShareUnavailable }
            let duration = video.duration.flatMap { $0 > 0 ? Double($0) / 1000 : nil }
            media = .video(source: source, cover: video.cover?.source, duration: duration)
        }
        return Post(id: item.aweme_id, author: item.author?.nickname ?? "", caption: item.desc ?? "", media: media, isDemo: false)
    }

    static func cleanVideo(_ candidates: [String]) -> MediaSource? {
        var preferred: [String] = []
        var alternateHosts: [String] = []
        var originalFallbacks: [String] = []
        let playbackHosts: Set<String> = ["aweme.snssdk.com", "www.douyin.com", "www.iesdouyin.com"]
        for address in candidates {
            guard var url = URLComponents(string: address) else { continue }
            if url.host?.lowercased() == "aweme.snssdk.com",
               ["http", "https"].contains(url.scheme), url.port == nil, url.user == nil, url.password == nil,
               ["/aweme/v1/playwm/", "/aweme/v1/playwm", "/aweme/v1/play/", "/aweme/v1/play"].contains(url.path),
               url.queryItems?.contains(where: { $0.name == "video_id" && $0.value?.isEmpty == false }) == true {
                // 分享页可能只给一个域名。保留原始编码，避免重新序列化查询参数。
                var alternate = url
                alternate.scheme = "https"
                alternate.path = "/aweme/v1/play/"
                for host in ["www.douyin.com", "www.iesdouyin.com"] {
                    alternate.host = host
                    if let address = alternate.string { alternateHosts.append(address) }
                }
            }
            if url.path.split(separator: "/").contains("playwm") {
                guard let host = url.host, playbackHosts.contains(host.lowercased()),
                      url.path == "/aweme/v1/playwm/" || url.path == "/aweme/v1/playwm" else { continue }
                url.path = "/aweme/v1/play/"
                if let playback = url.string { preferred.append(playback) }
                originalFallbacks.append(address)
            } else {
                preferred.append(address)
            }
        }
        // Keep the share page's original address available when the alternate endpoint fails.
        return MediaSource.remote(preferred + alternateHosts + originalFallbacks)
    }

    private static func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.httpShouldHandleCookies = false
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(documentAccept, forHTTPHeaderField: "Accept")
        request.setValue("zh-CN,zh;q=0.9", forHTTPHeaderField: "Accept-Language")
        return request
    }

    private struct Reference {
        let url: URL
        let id: String
        let kind: String
    }

    private struct SharePage: Decodable {
        let loaderData: [String: Route?]

        struct Route: Decodable {
            let videoInfoRes: Result?
            let slidesInfoRes: SlideResponse?

            struct Result: Decodable {
                let item_list: [Item]?
            }
        }

        struct Item: Decodable {
            struct Author: Decodable { let nickname: String? }
            struct ImagePost: Decodable { let images: [Slide]? }
            struct Video: Decodable {
                let play_addr: Asset?
                let cover: Asset?
                let duration: Int?
            }
            struct Asset: Decodable {
                let url_list: [String]?
                var source: MediaSource? { MediaSource.remote(url_list ?? []) }
            }
            struct Slide: Decodable {
                let url_list: [String]?
                let download_url_list: [String]?
                let clip_type: Int?
                let live_photo_type: Int?
                let video: Video?

                var item: AlbumItem? {
                    let image = MediaSource.remote((url_list ?? []) + (download_url_list ?? [])) ?? video?.cover?.source
                    let motion = DouyinPublicResolver.cleanVideo(video?.play_addr?.url_list ?? [])
                    guard image != nil || motion != nil else { return nil }
                    return AlbumItem(image: image, video: motion,
                                     expectsMotion: clip_type == 1 || clip_type == 3 || (live_photo_type ?? 0) > 0)
                }
            }

            let aweme_id: String
            let desc: String?
            let author: Author?
            let video: Video?
            let images: [Slide]?
            let image_list: [Slide]?
            let original_images: [Slide]?
            let image_post_info: ImagePost?

            func post(expectsImages: Bool) throws -> Post {
                try DouyinPublicResolver.post(self, expectsImages: expectsImages)
            }
        }
    }

    private actor VisitorCookie {
        private var cached: (value: String, expiration: Date)?

        func value(session: URLSession) async throws -> String {
            if let cached, cached.expiration > Date() { return cached.value }
            let url = URL(string: "https://ttwid.bytedance.com/ttwid/union/register/")!
            var request = DouyinPublicResolver.request(url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("*/*", forHTTPHeaderField: "Accept")
            request.httpBody = Data(#"{"region":"cn","aid":1768,"needFid":false,"service":"www.ixigua.com","migrate_info":{"ticket":"","source":"node"},"cbUrlProtocol":"https","union":true}"#.utf8)
            let (_, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse, (200...299).contains(response.statusCode),
                  let header = response.value(forHTTPHeaderField: "Set-Cookie"),
                  let cookie = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": header], for: url)
                    .first(where: { $0.name == "ttwid" }),
                  !cookie.value.isEmpty else {
                throw ClipnestError.publicShareUnavailable
            }
            let value = "\(cookie.name)=\(cookie.value)"
            cached = (value, min(cookie.expiresDate ?? .distantFuture, Date().addingTimeInterval(3_600)))
            return value
        }

        func invalidate(_ value: String) {
            if cached?.value == value { cached = nil }
        }
    }
}
