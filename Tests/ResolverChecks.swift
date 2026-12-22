import AVFoundation
import Foundation

private final class MockService: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let status: Int
        let body: String
        if request.value(forHTTPHeaderField: "X-API-Key") != "test-key" {
            status = 403
            body = #"{"success":false,"error":{"code":"FORBIDDEN_SCOPE"}}"#
        } else if url.path == "/prefix/api/v1/parse", request.httpMethod == "POST" {
            if url.query == "refresh=true" {
                status = 202
                body = #"{"success":true,"data":{"task_id":"03951cb8-0f21-4ad5-9c49-842904f50c50"}}"#
            } else {
                status = 200
                body = #"""
                {"success":true,"data":{"platform":"douyin","content_id":"7644225797263309433","kind":"video","author":{"nickname":"Clipnest"},"description":"第一行\n第二行 #抖音","duration_ms":4200,"media":{"covers":[{"url":"https://media.example/cover.jpg"}],"video":{"url":"http://media.example/video.mp4","urls":["https://media.example/video.mp4","https://mirror.example/video.mp4"]}}}}
                """#
            }
        } else if url.path == "/prefix/api/v1/tasks/03951cb8-0f21-4ad5-9c49-842904f50c50" {
            status = 200
            body = #"""
            {"success":true,"data":{"state":"done","data":{"platform":"douyin","content_id":"7644225797263309434","kind":"image_album","description":"图文","media":{"images":[{"url":"https://media.example/1.webp"},{"url":"https://media.example/2.jpg","urls":["https://mirror.example/2.jpg"],"video":{"url":"https://media.example/live.mp4"}}]}}}}
            """#
        } else {
            status = 404
            body = #"{"success":false,"error":{"code":"NOT_FOUND"}}"#
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@main
struct ResolverChecks {
    static func main() async throws {
        if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--mux-test" {
            try await verifyMux(
                video: URL(fileURLWithPath: CommandLine.arguments[2]),
                audio: URL(fileURLWithPath: CommandLine.arguments[3])
            )
            return
        }
        let link = shareURL(in: "8.2 复制打开抖音，https://v.douyin.com/aBc9/，看看")!
        precondition(link.absoluteString == "https://v.douyin.com/aBc9/")
        precondition(shareURL(in: #"复制打开抖音 https\://v.douyin.com/img42/ 复制此链接"#)?.absoluteString == "https://v.douyin.com/img42/")
        precondition(shareURL(in: "www.douyin.com/note/42")?.path == "/note/42")
        precondition(shareURL(in: "https://evil.example/www.douyin.com/video/42") == nil)
        precondition(shareURL(in: "https://v.douyin.com.evil.example/a") == nil)
        precondition(shareURL(in: "https://v.douyin.com:8123/a") == nil)
        precondition(ResolverConnection.address("http://service.example") == nil)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockService.self]
        let session = URLSession(configuration: config)
        let connection = try ResolverConnection(address: "https://service.example/prefix", apiKey: "test-key")
        let resolver = DouyinResolver(connection: connection, session: session)
        let video = try await resolver.resolve(url: link)
        precondition(video.id == "7644225797263309433")
        precondition(video.caption == "第一行\n第二行 #抖音")
        guard case .video(let source, let cover, let duration) = video.media else { preconditionFailure() }
        precondition(source?.urls.map(\.host) == ["media.example", "mirror.example"])
        precondition(cover?.urls.first?.path == "/cover.jpg" && duration == 4.2)

        let album = try await resolver.resolve(url: link, refresh: true)
        guard case .album(let images) = album.media else { preconditionFailure() }
        precondition(images.map { $0.image?.urls.first?.path } == ["/1.webp", "/2.jpg"])
        precondition(images.last?.image?.urls.count == 2)
        precondition(images.last?.video?.urls.first?.path == "/live.mp4")

        let bad = try ResolverConnection(address: "https://service.example/prefix", apiKey: "wrong-key")
        do {
            _ = try await DouyinResolver(connection: bad, session: session).resolve(url: link)
            preconditionFailure("An unauthorized response must fail")
        } catch ClipnestError.unauthorized {}
        let directVideo = #"""
        <script>window._ROUTER_DATA = {"loaderData":{"video_layout":null,"video_(id)/page":{"videoInfoRes":{"item_list":[{"aweme_id":"7644225797263309433","desc":"专用文案","video":{"play_addr":{"url_list":["https://media.example/clip"]},"cover":{"url_list":["https://media.example/cover.webp"]},"duration":1500}}]}}}}</script>
        """#
        let directAlbum = #"""
        <script>window._ROUTER_DATA = {"loaderData":{"note_(id)/page":{"videoInfoRes":{"item_list":[{"aweme_id":"7644225797263309434","images":[{"url_list":["https://media.example/a.webp"]},{"url_list":["https://media.example/b.webp"]}],"video":{"play_addr":{"url_list":["https://media.example/sound.mp3"]}}}]}}}};</script>
        """#
        let fromPage = try DouyinPublicResolver.parsePage(directVideo, id: "7644225797263309433", expectsImages: false)
        guard case .video(let directSource, _, let seconds) = fromPage.media else { preconditionFailure() }
        precondition(directSource?.urls.first?.path == "/clip" && seconds == 1.5 && fromPage.caption == "专用文案")
        let albumFromPage = try DouyinPublicResolver.parsePage(directAlbum, id: "7644225797263309434", expectsImages: true)
        guard case .album(let sources) = albumFromPage.media else { preconditionFailure() }
        precondition(sources.map { $0.image?.urls.first?.path } == ["/a.webp", "/b.webp"])
        let slides = #"""
        {"status_code":0,"aweme_details":[{"aweme_id":"7644225797263309435","desc":"多动图","images":[{"clip_type":2,"url_list":["https://media.example/static.webp"]},{"clip_type":3,"video":{"cover":{"url_list":["https://media.example/poster.webp"]},"play_addr":{"url_list":["https://media.example/motion.mp4"]}}},{"clip_type":3,"url_list":["https://media.example/cover-only.webp"]}],"video":{"play_addr":{"url_list":["https://media.example/soundtrack.mp3"]}}}]}
        """#
        let slidePost = try DouyinPublicResolver.parseSlides(Data(slides.utf8), id: "7644225797263309435")
        guard case .album(let items) = slidePost.media else { preconditionFailure() }
        precondition(items.count == 3 && slidePost.caption == "多动图")
        precondition(items.map(\.expectsMotion) == [false, true, true])
        precondition(items[0].image?.urls.first?.path == "/static.webp")
        precondition(items[1].image?.urls.first?.path == "/poster.webp")
        precondition(items[1].video?.urls.first?.path == "/motion.mp4")
        precondition(items[2].video == nil)
        do {
            _ = try DouyinPublicResolver.parsePage(directVideo, id: "7644225797263309434", expectsImages: false)
            preconditionFailure("The result must match the requested work")
        } catch ClipnestError.publicShareUnavailable {}
        let original = DouyinPublicResolver.cleanVideo(["https://aweme.snssdk.com/aweme/v1/playwm/?video_id=sample&ratio=720p"])
        precondition(original?.urls.first?.pathComponents.last == "play")
        precondition(original?.urls.map(\.host) == ["aweme.snssdk.com", "www.douyin.com", "www.iesdouyin.com", "aweme.snssdk.com"])
        precondition(original?.urls.allSatisfy { $0.query == "video_id=sample&ratio=720p" } == true)
        let play = "https://aweme.snssdk.com/aweme/v1/play/?video_id=a%2Fb&line=0"
        let backups = DouyinPublicResolver.cleanVideo([play, play, "https://cdn.example/clip"])
        precondition(backups?.urls.map(\.host) == ["aweme.snssdk.com", "cdn.example", "www.douyin.com", "www.iesdouyin.com"])
        precondition(backups?.urls.last?.query == "video_id=a%2Fb&line=0")
        precondition(original?.urls.last?.pathComponents.last == "playwm")
        precondition(DouyinPublicResolver.cleanVideo(["https://unknown.example/aweme/v1/playwm/"]) == nil)
        let mediaURL = URL(string: "https://media.example/clip.mp4")!
        let fullRange = HTTPURLResponse(url: mediaURL, statusCode: 206, httpVersion: nil,
                                        headerFields: ["Content-Range": "bytes 0-8191/8192", "Content-Type": "video/mp4"])!
        let html = HTTPURLResponse(url: mediaURL, statusCode: 200, httpVersion: nil,
                                   headerFields: ["Content-Type": "text/html; charset=utf-8"])!
        precondition(CompleteMediaResponse.received(fullRange, bytes: 8192))
        precondition(!CompleteMediaResponse.received(fullRange, bytes: 4096))
        precondition(!CompleteMediaResponse.received(html, bytes: 8192))
        let redNote = PlatformShareLink.extract(from: "生活记录 https://xhslink.cn/o/example 好内容")!
        precondition(redNote.platform == .xiaohongshu && redNote.url.path == "/o/example")
        precondition(PlatformShareLink.extract(from: "https://www.rednote.com/discovery/item/1234567890abcdef12345678")?.platform == .xiaohongshu)
        let bili = PlatformShareLink.extract(from: "【哔哩哔哩】 https://b23.tv/example正文")!
        precondition(bili.platform == .bilibili && bili.url.path == "/example")
        let reference = BilibiliResolver.parseReference(url: URL(string: "https://www.bilibili.com/zh-Hans/video/BV1xx411c7mD?p=3")!)
        precondition(reference?.part == 3 && reference?.id.value == "BV1xx411c7mD")
        let biliHTML = #"""
        <script>window.__INITIAL_STATE__={"video":{"p":3,"streamQuality":64,"supportFormats":[{"quality":64}],"viewInfo":{"bvid":"BV1xx411c7mD","cid":111,"title":"选集","desc":"简介","pic":"https://image.example/cover.jpg","pages":[{"page":1,"cid":111},{"page":3,"cid":333,"part":"第三集","duration":12}]},"playUrlInfo":[{"url":"https://media.example/p3.mp4"}]}};(function(){})()</script>
        """#
        let part3 = try BilibiliResolver.parseMobilePage(biliHTML, reference: reference!)
        guard case .video(let part3Source?, _, let part3Duration) = part3.media else { preconditionFailure() }
        precondition(part3.id == "BV1xx411c7mD-333" && part3Source.urls.first?.path == "/p3.mp4" && part3Duration == 12)
        precondition(part3.videoVariants.map(\.label) == ["720P"])
        let xhs = #"""
        <script>window.__INITIAL_STATE__={"noteData":{"data":{"noteData":{"noteId":"1234567890abcdef12345678","title":"样本","desc":"保留 :undefined 字样","type":"normal","user":{"nickName":"作者"},"imageList":[{"fileId":"note/sample.webp"},{"url":"https://image.example/image.jpg"}]}}},"other":new Map([]),"last":undefined};</script>
        """#
        let xhsPost = try XiaohongshuResolver.parse(html: xhs, id: "1234567890abcdef12345678")
        guard case .album(let xhsImages) = xhsPost.media else { preconditionFailure() }
        precondition(xhsImages.count == 2 && xhsImages[0].image?.urls.first?.path == "/note/sample.webp")
        precondition(xhsPost.caption == "样本\n\n保留 :undefined 字样" && xhsPost.author == "作者")

        let xhsVideo = #"""
        <script>window.__INITIAL_STATE__={"note":{"noteDetailMap":{"1234567890abcdef12345678":{"note":{"noteId":"1234567890abcdef12345678","type":"video","video":{"capa":{"duration":5},"mediaV2":"{\"stream\":{\"h264\":[{\"master_url\":\"https://media.example/original.mp4\"}]}}","media":{"stream":{"h264":[{"masterUrl":"https://media.example/watermarked.mp4","streamType":259}]}}}}}}}}</script>
        """#
        let xhsVideoPost = try XiaohongshuResolver.parse(html: xhsVideo, id: "1234567890abcdef12345678")
        guard case .video(let xhsSource?, _, let xhsDuration) = xhsVideoPost.media else { preconditionFailure() }
        precondition(xhsSource.urls.map(\.path) == ["/original.mp4"] && xhsDuration == 5)
        print("Verified three-platform link recognition, Douyin original stream, XHS page formats, Bilibili parts and optional Douyin service.")

        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--slides" {
            guard let url = shareURL(in: CommandLine.arguments[2]) else { throw ClipnestError.invalidLink }
            let post = try await DouyinPublicResolver().resolve(url: url)
            guard case .album(let items) = post.media, !items.isEmpty, !post.caption.isEmpty else {
                throw ClipnestError.invalidResponse
            }
            try await checkAlbum(items)
            print("Verified live Douyin album with \(items.count) items and \(items.filter { $0.video != nil }.count) motion tracks.")
        } else if CommandLine.arguments.count == 3, !CommandLine.arguments[1].isEmpty, !CommandLine.arguments[2].isEmpty {
            try await checkLive(videoText: CommandLine.arguments[1], albumText: CommandLine.arguments[2])
        }
        let env = ProcessInfo.processInfo.environment
        for key in ["CLIPNEST_XHS_SAMPLE", "CLIPNEST_XHS_VIDEO_SAMPLE", "CLIPNEST_BILI_SAMPLE"] {
            guard let input = env[key], !input.isEmpty else { continue }
            do {
                try await checkExtraPlatform(input)
            } catch {
                FileHandle.standardError.write(Data("Live verification failed for \(key): \(error.localizedDescription)\n".utf8))
                throw error
            }
        }
    }

    private static func shareURL(in input: String) -> URL? {
        PlatformShareLink.extract(from: input)?.url
    }

    private static func checkExtraPlatform(_ input: String) async throws {
        guard let link = PlatformShareLink.extract(from: input) else { throw ClipnestError.invalidLink }
        let post: Post
        switch link.platform {
        case .xiaohongshu: post = try await XiaohongshuResolver().resolve(link)
        case .bilibili: post = try await BilibiliResolver().resolve(link)
        case .douyin: throw ClipnestError.unsupportedPost
        }
        guard !post.caption.isEmpty, post.platform == link.platform else { throw ClipnestError.invalidResponse }
        if link.platform == .bilibili {
            let variants = post.videoVariants
            report("Bilibili qualities returned: \(variants.map(\.label).joined(separator: ", "))")
            for variant in variants {
                report("Checking \(variant.label) video and \(variant.audio == nil ? "embedded" : "separate") audio.")
                try await checkMedia(variant.video, type: "video/")
                if let audio = variant.audio { try await checkMedia(audio, type: "audio/") }
            }
            print("Bilibili downloadable qualities: \(variants.map(\.label).joined(separator: ", "))")
            if let paired = variants.first(where: { $0.audio != nil }), let audio = paired.audio {
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                defer { try? FileManager.default.removeItem(at: directory) }
                let picture = directory.appendingPathComponent("picture.mp4")
                let sound = directory.appendingPathComponent("sound.m4a")
                report("Checking full DASH download and MP4 merge for \(paired.label).")
                try await downloadForTest(paired.video, to: picture)
                try await downloadForTest(audio, to: sound)
                try await verifyMux(video: picture, audio: sound)
            }
        }
        switch post.media {
        case .video(let source?, _, _):
            try await checkMedia(source, type: "video/")
            print("Live \(link.platform.rawValue) video and caption passed.")
        case .album(let images):
            try await checkAlbum(images)
            print("Live \(link.platform.rawValue) album and caption passed for \(images.count) images.")
        case .video(nil, _, _):
            throw ClipnestError.mediaUnavailable
        }
    }

    private static func checkLive(videoText: String, albumText: String) async throws {
        guard let videoURL = shareURL(in: videoText),
              let albumURL = shareURL(in: albumText) else { throw ClipnestError.invalidLink }
        let resolver = DouyinPublicResolver()
        let video = try await resolver.resolve(url: videoURL)
        let album = try await resolver.resolve(url: albumURL)
        guard case .video(let source?, _, _) = video.media,
              case .album(let images) = album.media, images.count > 1,
              !video.caption.isEmpty, !album.caption.isEmpty else { throw ClipnestError.invalidResponse }

        try await checkMedia(source, type: "video/")
        try await checkAlbum(images)
        print("Live Douyin checks passed for one video and a \(images.count)-image album. Both included captions.")
    }

    private static func checkAlbum(_ items: [AlbumItem]) async throws {
        for item in items {
            if let video = item.video { try await checkMedia(video, type: "video/") }
            if let image = item.image { try await checkMedia(image, type: "image/") }
        }
    }

    private static func downloadForTest(_ source: MediaSource, to path: URL) async throws {
        let transfer = URLSession(configuration: .ephemeral)
        defer { transfer.finishTasksAndInvalidate() }
        for url in source.urls {
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
            request.setValue("bytes=0-", forHTTPHeaderField: "Range")
            request.setValue(source.referer, forHTTPHeaderField: "Referer")
            do {
                let (file, response) = try await transfer.download(for: request)
                defer { try? FileManager.default.removeItem(at: file) }
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                let bytes = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                report("Full download \(path.pathExtension) from \(url.host ?? "?"): \(status), \(bytes) bytes.")
                guard let http = response as? HTTPURLResponse, CompleteMediaResponse.received(http, bytes: bytes) else { continue }
                try FileManager.default.moveItem(at: file, to: path)
                return
            } catch {
                report("Full download to \(path.pathExtension) from \(url.host ?? "?") failed with \((error as NSError).code).")
            }
        }
        throw ClipnestError.mediaUnavailable
    }

    private static func verifyMux(video: URL, audio: URL) async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: path) }
        do {
            try await VideoMuxer.merge(video: video, audio: audio, to: path)
        } catch {
            for (url, type) in [(video, AVMediaType.video), (audio, .audio)] {
                let asset = AVURLAsset(url: url)
                let tracks = try? await asset.loadTracks(withMediaType: type)
                let range = try? await tracks?.first?.load(.timeRange)
                report("Merge input \(type.rawValue) has \(tracks?.count ?? 0) tracks, duration \(range?.duration.seconds ?? -1)s.")
            }
            throw error
        }

        let output = AVURLAsset(url: path)
        let input = AVURLAsset(url: video)
        guard let videoTrack = try await output.loadTracks(withMediaType: .video).first,
              let audioTrack = try await output.loadTracks(withMediaType: .audio).first,
              let inputTrack = try await input.loadTracks(withMediaType: .video).first else {
            throw ClipnestError.mediaUnavailable
        }
        let originalSize = try await inputTrack.load(.naturalSize)
        let size = try await videoTrack.load(.naturalSize)
        let audioRange = try await audioTrack.load(.timeRange)
        guard size == originalSize, audioRange.duration.seconds > 0 else { throw ClipnestError.invalidResponse }
        print("AVFoundation exported \(Int(size.width))×\(Int(size.height)) MP4 with a non-empty audio track.")
    }

    private static func report(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }

    private static func checkMedia(_ source: MediaSource, type: String) async throws {
        var attempts: [String] = []
        for url in source.urls {
            var request = URLRequest(url: url, timeoutInterval: 12)
            request.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
            request.setValue(source.referer, forHTTPHeaderField: "Referer")
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  let response = response as? HTTPURLResponse else {
                attempts.append("\(url.host ?? "?"): connection failed")
                continue
            }
            let hasMP4Header = data.count >= 12 && data[4..<8] == Data("ftyp".utf8)
            if (200...299).contains(response.statusCode), !data.isEmpty,
               response.mimeType?.hasPrefix(type) == true ||
               ((type == "video/" || type == "audio/") && hasMP4Header) { return }
            attempts.append("\(url.host ?? "?"): \(response.statusCode) \(response.mimeType ?? "-") \(data.count) bytes")
        }
        report("Unavailable \(type) source: \(attempts.joined(separator: ", "))")
        throw ClipnestError.mediaUnavailable
    }
}
