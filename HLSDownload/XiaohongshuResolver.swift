import Foundation

struct XiaohongshuResolver {
    private static let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
    private static let mobileUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 Mobile/15E148 Safari/604.1"
    private let session: URLSession

    init(session: URLSession? = nil) { self.session = session ?? Self.session }

    func resolve(_ link: PlatformShareLink) async throws -> Post {
        guard link.platform == .xiaohongshu else { throw ClipnestError.unsupportedPost }
        var current = link.url
        var expectedID = Self.noteID(in: current)
        for _ in 0..<5 {
            try Task.checkCancellation()
            var request = URLRequest(url: current, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
            request.setValue(Self.mobileUA, forHTTPHeaderField: "User-Agent")
            request.setValue("zh-CN,zh;q=0.9", forHTTPHeaderField: "Accept-Language")
            request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,image/webp,*/*;q=0.8",
                             forHTTPHeaderField: "Accept")
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw ClipnestError.publicShareUnavailable }
            if let next = link.redirect(http, from: current) {
                if let nextID = Self.noteID(in: next) {
                    guard expectedID == nil || expectedID == nextID else { throw ClipnestError.unavailablePost }
                    expectedID = nextID
                }
                if next.path.hasPrefix("/login") || next.path.hasPrefix("/404") {
                    throw ClipnestError.xiaohongshuUnavailable
                }
                current = next
                continue
            }
            guard http.statusCode == 200, let id = expectedID, Self.noteID(in: current) == id,
                  let html = String(data: data, encoding: .utf8) else { throw ClipnestError.xiaohongshuUnavailable }
            return try Self.parse(html: html, id: id)
        }
        throw ClipnestError.unavailablePost
    }

    private static func noteID(in url: URL) -> String? {
        guard let host = url.host, ["xiaohongshu.com", "rednote.com"].contains(where: { host == $0 || host.hasSuffix("." + $0) }) else {
            return nil
        }
        let parts = url.pathComponents.filter { $0 != "/" }
        let id: String
        switch parts.count {
        case 2 where parts[0] == "explore":
            id = parts[1]
        case 3 where parts[0] == "discovery" && parts[1] == "item":
            id = parts[2]
        case 4 where parts[0] == "user" && parts[1] == "profile":
            id = parts[3]
        default:
            return nil
        }
        return id.utf8.count == 24 && id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) ? id : nil
    }

    static func parse(html: String, id: String) throws -> Post {
        let pattern = #"(?is)window\.__INITIAL_STATE__\s*=\s*(\{.*?\})\s*;?\s*</script\s*>"#
        let range = NSRange(html.startIndex..., in: html)
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: html, range: range),
              let objectRange = Range(match.range(at: 1), in: html),
              let state = decodeState(String(html[objectRange])) else { throw ClipnestError.xiaohongshuUnavailable }

        let mobile = state.noteData?.data?.noteData
        let desktop = state.note?.noteDetailMap?[id]?.note
        guard let note = [mobile, desktop].compactMap({ $0 }).first(where: { ($0.noteId ?? $0.id) == id }) else {
            throw ClipnestError.xiaohongshuUnavailable
        }
        let platform = SharePlatform.xiaohongshu
        let images = (note.imageList ?? []).compactMap(\.source)
        let media: Post.Media
        if note.type == "video" || note.video != nil && images.isEmpty {
            guard let video = note.video else { throw ClipnestError.xiaohongshuUnavailable }
            let cover = note.cover?.source ?? images.first
            let source = MediaSource.remote(video.candidates, referer: platform.referer)
            media = .video(source: source, cover: cover, duration: video.capa?.duration)
        } else {
            guard !images.isEmpty else { throw ClipnestError.xiaohongshuUnavailable }
            media = .album(images.map { AlbumItem(image: $0) })
        }
        let caption = [note.title, note.desc].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")
        return Post(id: id, author: note.user?.nickname ?? note.user?.nickName ?? "",
                    caption: caption, media: media, isDemo: false, platform: platform)
    }

    private static func decodeState(_ value: String) -> State? {
        let decoder = JSONDecoder()
        if let parsed = try? decoder.decode(State.self, from: Data(value.utf8)) { return parsed }
        let pattern = #""(?:\\.|[^"\\])*"|(?<![A-Za-z0-9_$])undefined(?![A-Za-z0-9_$])|new\s+(?:Map|Set)\(\[\]\)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let text = NSMutableString(string: value)
        for match in regex.matches(in: value, range: NSRange(value.startIndex..., in: value)).reversed() {
            let token = text.substring(with: match.range)
            if token.hasPrefix("\"") { continue }
            text.replaceCharacters(in: match.range, with: token == "undefined" ? "null" : "[]")
        }
        return try? decoder.decode(State.self, from: Data((text as String).utf8))
    }

    private struct State: Decodable {
        struct Mobile: Decodable {
            struct Payload: Decodable { let noteData: Note? }
            let data: Payload?
        }
        struct Desktop: Decodable {
            struct Entry: Decodable { let note: Note? }
            let noteDetailMap: [String: Entry]?
        }
        let noteData: Mobile?
        let note: Desktop?
    }

    private struct Note: Decodable {
        struct User: Decodable {
            let nickname: String?
            let nickName: String?
        }
        let id: String?
        let noteId: String?
        let type: String?
        let title: String?
        let desc: String?
        let user: User?
        let imageList: [Image]?
        let cover: Image?
        let video: Video?
    }

    private struct Image: Decodable {
        struct Variant: Decodable {
            let url: String?
            let imageScene: String?
        }
        let fileId: String?
        let url: String?
        let urlDefault: String?
        let urlPre: String?
        let infoList: [Variant]?

        var source: MediaSource? {
            let original = Self.cdn(path: fileId, host: "sns-img-bd.xhscdn.com")
            let variants = infoList ?? []
            let detail = variants.filter { $0.imageScene == "H5_DTL" }.compactMap(\.url)
            let candidates = [original, urlDefault, url].compactMap { $0 } + detail
                + variants.compactMap(\.url) + [urlPre].compactMap { $0 }
            return MediaSource.remote(candidates, referer: SharePlatform.xiaohongshu.referer)
        }

        static func cdn(path: String?, host: String) -> String? {
            guard let path, !path.isEmpty else { return nil }
            let segments = path.split(separator: "/")
            guard !segments.isEmpty, segments.allSatisfy({ $0 != "." && $0 != ".." && !$0.contains(":") }) else {
                return nil
            }
            return URL(string: "https://\(host)")?.appending(path: segments.joined(separator: "/")).absoluteString
        }
    }

    private struct Video: Decodable {
        struct Consumer: Decodable { let originVideoKey: String? }
        struct Capabilities: Decodable { let duration: Double? }
        struct Media: Decodable { let stream: [String: [Stream]]? }
        struct Stream: Decodable {
            let masterUrl: String?
            let backupUrls: [String]?
            let width: Int?
            let height: Int?
            let streamType: Int?
            var resolution: Int { max(width ?? 0, height ?? 0) }
        }

        struct EmbeddedMedia: Decodable {
            let value: Media?

            init(from decoder: Decoder) throws {
                let container = try decoder.singleValueContainer()
                if let json = try? container.decode(String.self) {
                    let parser = JSONDecoder()
                    parser.keyDecodingStrategy = .convertFromSnakeCase
                    value = try? parser.decode(Media.self, from: Data(json.utf8))
                } else {
                    value = try? container.decode(Media.self)
                }
            }
        }

        let consumer: Consumer?
        let capa: Capabilities?
        let media: Media?
        let mediaV2: EmbeddedMedia?

        var candidates: [String] {
            let original = Image.cdn(path: consumer?.originVideoKey, host: "sns-video-bd.xhscdn.com")
            let groups = [mediaV2?.value?.stream, media?.stream].compactMap { $0 }
            let streams = groups.flatMap { group in
                group.keys.sorted(by: { left, right in
                    if left == "h264" { return right != "h264" }
                    if right == "h264" { return false }
                    return left < right
                }).flatMap { key in
                    (group[key] ?? []).filter { $0.streamType != 259 && $0.streamType != 309 }
                        .sorted { $0.resolution > $1.resolution }
                }
            }
            return [original].compactMap { $0 } + streams.flatMap { stream in
                [stream.masterUrl].compactMap { $0 } + (stream.backupUrls ?? [])
            }
        }
    }
}
