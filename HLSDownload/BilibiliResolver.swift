import Foundation

struct BilibiliResolver {
    private static let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
    private let session: URLSession
    private let platform = SharePlatform.bilibili

    init(session: URLSession? = nil) { self.session = session ?? Self.session }

    func resolve(_ link: PlatformShareLink) async throws -> Post {
        guard link.platform == platform else { throw ClipnestError.unsupportedPost }
        let reference = try await reference(for: link)
        let video: ResolvedVideo
        if let mobile = try? await mobileVideo(reference) {
            video = mobile
        } else {
            try Task.checkCancellation()
            let detail = try await fetch("/x/web-interface/view", items: [reference.id], as: Detail.self)
            video = ResolvedVideo(detail: detail, page: try detail.page(reference.part))
        }

        async let bestMP4 = playback(video, quality: 127, progressive: true)
        async let smallMP4 = playback(video, quality: 16, progressive: true)
        async let dash = playback(video, quality: 127, progressive: false)
        let (best, small, adaptive) = await (bestMP4, smallMP4, dash)
        try Task.checkCancellation()

        var variants = adaptive?.dashVariants() ?? []
        let progressive = [video.variant, best?.progressiveVariant(), small?.progressiveVariant()].compactMap { $0 }
        for variant in progressive {
            let previous = variants.first { $0.id == variant.id && $0.audio == nil }
            variants.removeAll { $0.id == variant.id }
            var seen = Set<URL>()
            let urls = (variant.video.urls + (previous?.video.urls ?? [])).filter { seen.insert($0).inserted }
            let sources = MediaSource(urls: urls, referer: variant.video.referer)
            variants.append(VideoVariant(id: variant.id, label: variant.label, video: sources, audio: nil))
        }

        // The playback API is occasionally unavailable while the mobile player still offers another quality.
        if let missing = video.advertisedQualities.first(where: { quality in
            !variants.contains(where: { $0.id == quality })
        }), let alternate = try? await mobileVideo(reference, quality: missing),
           let variant = alternate.variant, !variants.contains(where: { $0.id == variant.id }) {
            variants.append(variant)
        }
        try Task.checkCancellation()
        return Self.post(video, variants: variants.sorted { $0.id > $1.id })
    }

    private func playback(_ video: ResolvedVideo, quality: Int, progressive: Bool) async -> Playback? {
        var items = [
            URLQueryItem(name: "bvid", value: video.detail.bvid),
            URLQueryItem(name: "cid", value: String(video.cid)),
            URLQueryItem(name: "fnval", value: progressive ? "1" : "16"),
            URLQueryItem(name: "qn", value: String(quality)),
            URLQueryItem(name: "high_quality", value: "1"),
            URLQueryItem(name: "fourk", value: "1")
        ]
        if progressive { items.append(URLQueryItem(name: "platform", value: "html5")) }
        return try? await fetch("/x/player/playurl", items: items, as: Playback.self)
    }

    private func mobileVideo(_ reference: Reference, quality: Int? = nil) async throws -> ResolvedVideo {
        guard let id = reference.id.value else { throw ClipnestError.unsupportedPost }
        let key = reference.id.name == "aid" ? "av" + id : id
        guard var current = URL(string: "https://m.bilibili.com/video/\(key)?p=\(reference.part)"),
              let link = PlatformShareLink(current) else { throw ClipnestError.unsupportedPost }
        for _ in 0..<3 {
            var mobileRequest = request(current)
            if let quality, current.host == "m.bilibili.com" {
                mobileRequest.httpShouldHandleCookies = false
                mobileRequest.setValue("CURRENT_QUALITY=\(quality)", forHTTPHeaderField: "Cookie")
            }
            let (data, response) = try await session.data(for: mobileRequest)
            guard let http = response as? HTTPURLResponse else { throw ClipnestError.publicShareUnavailable }
            if let next = link.redirect(http, from: current) {
                current = next
                continue
            }
            guard http.statusCode == 200, let html = String(data: data, encoding: .utf8) else {
                throw ClipnestError.publicShareUnavailable
            }
            return try Self.parseMobileVideo(html, reference: reference)
        }
        throw ClipnestError.publicShareUnavailable
    }

    static func parseMobilePage(_ html: String, reference: Reference) throws -> Post {
        let video = try parseMobileVideo(html, reference: reference)
        return post(video, variants: [video.variant].compactMap { $0 })
    }

    private static func parseMobileVideo(_ html: String, reference: Reference) throws -> ResolvedVideo {
        let pattern = #"(?is)window\.__INITIAL_STATE__\s*=\s*(\{.*?\})\s*(?:;\s*\(function\s*\(|;?\s*</script\s*>)"#
        let range = NSRange(html.startIndex..., in: html)
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: html, range: range),
              let valueRange = Range(match.range(at: 1), in: html),
              let video = try? JSONDecoder().decode(MobilePage.self, from: Data(html[valueRange].utf8)).video,
              let detail = video.viewInfo, video.p == reference.part else {
            throw ClipnestError.publicShareUnavailable
        }
        let resolvedID = reference.id.name == "bvid" ? detail.bvid : detail.aid.map { String($0) }
        guard resolvedID == reference.id.value else { throw ClipnestError.publicShareUnavailable }
        let page = try detail.page(reference.part)
        let source: MediaSource?
        if let links = video.playUrlInfo, links.count == 1, let segment = links.first,
           URLComponents(string: segment.url)?.path.lowercased().hasSuffix(".mp4") == true {
            source = MediaSource.remote([segment.url] + (segment.backup_url ?? []), referer: SharePlatform.bilibili.referer)
        } else {
            source = nil
        }
        let quality = video.streamQuality
        let variant = quality.flatMap { id in
            Self.qualityLabel(id).flatMap { label in
                source.map { VideoVariant(id: id, label: label, video: $0, audio: nil) }
            }
        }
        let advertised = (video.supportFormats ?? []).map(\.quality).filter { qualityLabel($0) != nil }
        return ResolvedVideo(detail: detail, page: page, source: source, variant: variant,
                             advertisedQualities: advertised.sorted(by: >))
    }

    private static func post(_ resolved: ResolvedVideo, variants: [VideoVariant]) -> Post {
        let detail = resolved.detail
        let page = resolved.page
        let source = variants.first?.video ?? resolved.source
        let platform = SharePlatform.bilibili
        let cover = MediaSource.remote([detail.pic], referer: platform.referer)
        let title = (detail.pages?.count ?? 0) > 1 && page?.part?.isEmpty == false
            ? "\(detail.title) · \(page?.part ?? "")" : detail.title
        let caption = [title, detail.desc ?? ""].filter { !$0.isEmpty }.joined(separator: "\n\n")
        return Post(id: "\(detail.bvid)-\(page?.cid ?? detail.cid)", author: detail.owner?.name ?? "", caption: caption,
                    media: .video(source: source, cover: cover, duration: page?.duration ?? detail.duration),
                    isDemo: false, platform: platform, videoVariants: variants)
    }

    private func reference(for link: PlatformShareLink) async throws -> Reference {
        var current = link.url
        for _ in 0..<4 {
            if let reference = Self.parseReference(url: current) { return reference }
            guard let host = current.host, host == "b23.tv" || host == "www.b23.tv" else {
                throw ClipnestError.unsupportedPost
            }
            let (_, response) = try await session.data(for: request(current))
            guard let http = response as? HTTPURLResponse, let next = link.redirect(http, from: current) else {
                throw ClipnestError.unavailablePost
            }
            current = next
        }
        throw ClipnestError.unavailablePost
    }

    static func parseReference(url: URL) -> Reference? {
        guard PlatformShareLink(url)?.platform == .bilibili, url.host?.hasSuffix("bilibili.com") == true else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        let key: String
        if parts.count == 2, parts[0] == "video" {
            key = parts[1]
        } else if parts.count == 3, parts[1] == "video" {
            key = parts[2]
        } else {
            return nil
        }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let part = query.first(where: { $0.name == "p" })?.value.flatMap { Int($0) } ?? 1
        guard part > 0 else { return nil }
        if key.hasPrefix("BV"), key.count == 12,
           key.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }) {
            return Reference(id: URLQueryItem(name: "bvid", value: key), part: part)
        }
        if key.lowercased().hasPrefix("av"), let aid = Int64(key.dropFirst(2)), aid > 0 {
            return Reference(id: URLQueryItem(name: "aid", value: String(aid)), part: part)
        }
        return nil
    }

    private func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.setValue(platform.referer, forHTTPHeaderField: "Referer")
        request.setValue("zh-CN,zh;q=0.9", forHTTPHeaderField: "Accept-Language")
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_5 like Mac OS X) AppleWebKit/605.1.15 Version/18.5 Mobile/15E148 Safari/604.1",
                         forHTTPHeaderField: "User-Agent")
        return request
    }

    private func fetch<Value: Decodable>(_ path: String, items: [URLQueryItem], as type: Value.Type) async throws -> Value {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.bilibili.com"
        components.path = path
        components.queryItems = items
        guard let url = components.url else { throw ClipnestError.publicShareUnavailable }
        let (data, response) = try await session.data(for: request(url))
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let result = try? JSONDecoder().decode(Envelope<Value>.self, from: data) else {
            throw ClipnestError.publicShareUnavailable
        }
        switch result.code {
        case 0:
            guard let value = result.data else { throw ClipnestError.publicShareUnavailable }
            return value
        case -404, 62002, 62004: throw ClipnestError.unavailablePost
        default: throw ClipnestError.publicShareUnavailable
        }
    }

    struct Reference {
        let id: URLQueryItem
        let part: Int
    }

    private struct Envelope<Value: Decodable>: Decodable {
        let code: Int
        let data: Value?
    }

    private struct Detail: Decodable {
        struct Owner: Decodable { let name: String? }
        struct Page: Decodable {
            let cid: Int64
            let page: Int
            let part: String?
            let duration: Double?
        }

        let bvid: String
        let aid: Int64?
        let cid: Int64
        let title: String
        let desc: String?
        let duration: Double?
        let pic: String
        let pages: [Page]?
        let owner: Owner?

        func page(_ part: Int) throws -> Page? {
            if let pages, !pages.isEmpty {
                guard let page = pages.first(where: { $0.page == part }) else {
                    throw ClipnestError.bilibiliPartUnavailable
                }
                return page
            }
            guard part == 1 else { throw ClipnestError.bilibiliPartUnavailable }
            return nil
        }
    }

    private struct ResolvedVideo {
        let detail: Detail
        let page: Detail.Page?
        var source: MediaSource?
        var variant: VideoVariant?
        var advertisedQualities: [Int] = []
        var cid: Int64 { page?.cid ?? detail.cid }
    }

    private static func qualityLabel(_ id: Int) -> String? {
        switch id {
        case 6: "240P"
        case 16: "360P"
        case 32: "480P"
        case 64: "720P"
        case 74: "720P 60 帧"
        case 80: "1080P"
        case 112: "1080P 高码率"
        case 116: "1080P 60 帧"
        case 120: "4K"
        case 127: "8K"
        default: nil
        }
    }

    private struct MobilePage: Decodable {
        struct Video: Decodable {
            let viewInfo: Detail?
            let playUrlInfo: [Playback.Segment]?
            struct Format: Decodable { let quality: Int }
            let p: Int?
            let streamQuality: Int?
            let supportFormats: [Format]?
        }
        let video: Video
    }

    private struct Playback: Decodable {
        struct Segment: Decodable {
            let url: String
            let backup_url: [String]?
        }

        struct Stream: Decodable {
            let id: Int
            let codecs: String?
            let bandwidth: Int?
            let baseUrl: String?
            let base_url: String?
            let backupUrl: [String]?
            let backup_url: [String]?

            var urls: [String] {
                [baseUrl, base_url].compactMap { $0 } + (backupUrl ?? []) + (backup_url ?? [])
            }

            var videoCodecOrder: Int {
                guard let codecs else { return 0 }
                if codecs.hasPrefix("avc1") { return 2 }
                if codecs.hasPrefix("hev1") || codecs.hasPrefix("hvc1") { return 1 }
                return 0
            }
        }

        struct DASH: Decodable {
            let audio: [Stream]?
            let video: [Stream]?
        }

        let quality: Int?
        let format: String?
        let durl: [Segment]?
        let dash: DASH?

        func progressiveVariant() -> VideoVariant? {
            guard let quality, let label = BilibiliResolver.qualityLabel(quality),
                  format?.lowercased().hasPrefix("mp4") == true, let durl, durl.count == 1,
                  let video = durl.first,
                  let source = MediaSource.remote([video.url] + (video.backup_url ?? []),
                                                  referer: SharePlatform.bilibili.referer) else { return nil }
            return VideoVariant(id: quality, label: label, video: source, audio: nil)
        }

        func dashVariants() -> [VideoVariant] {
            let referer = SharePlatform.bilibili.referer
            let audioStreams = (dash?.audio ?? []).filter { $0.codecs?.hasPrefix("mp4a") == true }
                .sorted { ($0.bandwidth ?? 0) > ($1.bandwidth ?? 0) }
            guard let audio = MediaSource.remote(audioStreams.flatMap(\.urls), referer: referer) else { return [] }
            let supported = (dash?.video ?? []).filter { $0.videoCodecOrder > 0 }
            return Dictionary(grouping: supported, by: \.id).compactMap { id, group in
                let sorted = group.sorted { left, right in
                    if left.videoCodecOrder != right.videoCodecOrder {
                        return left.videoCodecOrder > right.videoCodecOrder
                    }
                    return (left.bandwidth ?? 0) > (right.bandwidth ?? 0)
                }
                guard let label = BilibiliResolver.qualityLabel(id),
                      let video = MediaSource.remote(sorted.flatMap(\.urls), referer: referer) else { return nil }
                return VideoVariant(id: id, label: label, video: video, audio: audio)
            }
        }
    }
}
