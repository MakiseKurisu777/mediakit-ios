import AVFoundation
import Foundation
import ImageIO
import Photos
import Security
import UIKit
import UniformTypeIdentifiers

enum KeyStore {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "app.clipnest.ios.resolver",
        kSecAttrAccount as String: "api-key"
    ]

    static func read() -> String {
        var request = query
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    static func save(_ key: String) throws {
        let value = Data(key.utf8)
        let updated = SecItemUpdate(query as CFDictionary, [kSecValueData as String: value] as CFDictionary)
        guard updated == errSecItemNotFound else {
            guard updated == errSecSuccess else { throw StorageError.keychain }
            return
        }
        var item = query
        item[kSecValueData as String] = value
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw StorageError.keychain }
    }

    static func clear() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw StorageError.keychain }
    }

    private enum StorageError: LocalizedError {
        case keychain
        var errorDescription: String? { "无法更新钥匙串中的 API Key，请解锁设备后重试。" }
    }
}

struct TransferProgress: Sendable {
    let received: Int64
    let expected: Int64
    let bytesPerSecond: Double

    var fraction: Double? {
        expected > 0 ? min(1, Double(received) / Double(expected)) : nil
    }

    var summary: String {
        let written = ByteCountFormatter.string(fromByteCount: received, countStyle: .file)
        let total = expected > 0 ? " / " + ByteCountFormatter.string(fromByteCount: expected, countStyle: .file) : ""
        let speed = bytesPerSecond > 0
            ? " · " + ByteCountFormatter.string(fromByteCount: Int64(bytesPerSecond), countStyle: .file) + "/s"
            : ""
        return written + total + speed
    }
}

private final class MediaRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard request.url?.scheme == "https", request.url?.user == nil, request.url?.password == nil else {
            completionHandler(nil)
            return
        }
        var redirect = request
        redirect.setValue(task.originalRequest?.value(forHTTPHeaderField: "Referer"), forHTTPHeaderField: "Referer")
        redirect.setValue(task.originalRequest?.value(forHTTPHeaderField: "Range"), forHTTPHeaderField: "Range")
        if let agent = task.originalRequest?.value(forHTTPHeaderField: "User-Agent") {
            redirect.setValue(agent, forHTTPHeaderField: "User-Agent")
        }
        completionHandler(redirect)
    }
}

private final class DownloadProgress: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let started = ProcessInfo.processInfo.systemUptime
    private let lock = NSLock()
    private var lastUpdate = 0.0
    private let onProgress: @Sendable (TransferProgress) -> Void

    init(onProgress: @escaping @Sendable (TransferProgress) -> Void) { self.onProgress = onProgress }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        let shouldReport = now - lastUpdate >= 0.2 || totalBytesWritten == totalBytesExpectedToWrite
        if shouldReport { lastUpdate = now }
        lock.unlock()
        guard shouldReport else { return }
        onProgress(TransferProgress(
            received: totalBytesWritten,
            expected: totalBytesExpectedToWrite,
            bytesPerSecond: Double(totalBytesWritten) / max(0.2, now - started)
        ))
    }
}

enum VideoTransferStage: Equatable, Sendable { case video, audio, merging }

struct VideoFile: Sendable {
    let url: URL
    let bytes: Int64
    let duration: Double?
    let width: Int?
    let height: Int?
    let framesPerSecond: Double?
    let bitRate: Double?

    var summary: String {
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        return [size, duration.map(Self.time)].compactMap { $0 }.joined(separator: " · ")
    }

    static func time(_ seconds: Double) -> String {
        let whole = Int(max(0, min(seconds, 8_640_000)))
        if whole >= 3600 {
            return String(format: "%d:%02d:%02d", whole / 3600, whole / 60 % 60, whole % 60)
        }
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }
}

enum MediaLibrary {
    private static let session = URLSession(configuration: .ephemeral, delegate: MediaRedirects(), delegateQueue: nil)

    private static func request(_ url: URL, referer: String?, useRange: Bool) -> URLRequest {
        let douyin = referer == SharePlatform.douyin.referer
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: douyin ? 12 : 35)
        request.setValue(referer, forHTTPHeaderField: "Referer")
        if douyin && useRange { request.setValue(DouyinPublicResolver.userAgent, forHTTPHeaderField: "User-Agent") }
        if useRange { request.setValue("bytes=0-", forHTTPHeaderField: "Range") }
        return request
    }

    private static func localFile(
        _ url: URL, referer: String?, useRange: Bool = false, onProgress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws -> URL {
        if url.isFileURL {
            let copy = temporary(extension: url.pathExtension)
            try FileManager.default.copyItem(at: url, to: copy)
            return copy
        }
        let observer = DownloadProgress(onProgress: onProgress)
        let (file, response) = try await session.download(for: request(url, referer: referer, useRange: useRange), delegate: observer)
        let bytes = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let http = response as? HTTPURLResponse
        guard let http, CompleteMediaResponse.received(http, bytes: bytes) else {
            try? FileManager.default.removeItem(at: file)
            let status = http.map { "HTTP \($0.statusCode)" } ?? "无 HTTP 响应"
            DownloadLog.write("媒体响应不可用 \(url.host ?? "未知节点") · \(status) · \(bytes) 字节",
                              source: .extraction, issue: true)
            throw ClipnestError.mediaUnavailable
        }
        return file
    }

    static func image(_ source: MediaSource, maxDimension: Int) async throws -> UIImage {
        for url in source.urls {
            try Task.checkCancellation()
            do {
                let file = try await localFile(url, referer: source.referer, onProgress: { _ in })
                defer { try? FileManager.default.removeItem(at: file) }
                guard let input = CGImageSourceCreateWithURL(file as CFURL, nil),
                      let picture = CGImageSourceCreateThumbnailAtIndex(input, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: maxDimension
                      ] as CFDictionary) else { continue }
                try Task.checkCancellation()
                return UIImage(cgImage: picture)
            } catch {
                try Task.checkCancellation()
            }
        }
        throw ClipnestError.mediaUnavailable
    }

    static func video(
        _ source: MediaSource, audio: MediaSource? = nil,
        onStage: @MainActor @Sendable (VideoTransferStage) -> Void,
        onProgress: @escaping @Sendable (VideoTransferStage, TransferProgress) -> Void
    ) async throws -> VideoFile {
        await onStage(.video)
        let picture = try await downloadedTrack(source, extension: "mp4", type: .video) {
            onProgress(.video, $0)
        }
        var destination = picture
        var keepOutput = false
        defer {
            if !keepOutput || destination != picture { try? FileManager.default.removeItem(at: picture) }
            if !keepOutput && destination != picture { try? FileManager.default.removeItem(at: destination) }
        }

        if let audio {
            await onStage(.audio)
            let sound = try await downloadedTrack(audio, extension: "m4a", type: .audio) {
                onProgress(.audio, $0)
            }
            defer { try? FileManager.default.removeItem(at: sound) }
            await onStage(.merging)
            destination = temporary(extension: "mp4")
            try await VideoMuxer.merge(video: picture, audio: sound, to: destination)
        }

        let asset = AVURLAsset(url: destination)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw ClipnestError.mediaUnavailable
        }
        let duration = (try? await asset.load(.duration))?.seconds
        let dimensions = try? await track.load(.naturalSize)
        let fps = try? await track.load(.nominalFrameRate)
        let rate = try? await track.load(.estimatedDataRate)
        let bytes = try destination.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        try Task.checkCancellation()
        keepOutput = true
        return VideoFile(
            url: destination, bytes: Int64(bytes),
            duration: duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil },
            width: dimensions.map { Int($0.width.rounded()) },
            height: dimensions.map { Int($0.height.rounded()) },
            framesPerSecond: fps.flatMap { $0.isFinite && $0 > 0 ? Double($0) : nil },
            bitRate: rate.flatMap { $0.isFinite && $0 > 0 ? Double($0) : nil }
        )
    }

    private static func downloadedTrack(
        _ source: MediaSource, extension fileExtension: String, type: AVMediaType,
        onProgress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws -> URL {
        var unresolved = Set<String>()
        for url in source.urls {
            try Task.checkCancellation()
            if let host = url.host, unresolved.contains(host) { continue }
            let destination = temporary(extension: fileExtension)
            do {
                let douyin = source.referer == SharePlatform.douyin.referer && type == .video
                let file: URL
                do {
                    file = try await localFile(url, referer: source.referer,
                                               useRange: douyin || source.referer == SharePlatform.bilibili.referer,
                                               onProgress: onProgress)
                } catch let error as URLError where douyin && [.cannotFindHost, .dnsLookupFailed].contains(error.code) {
                    // 改 Range 无法修复域名解析。若失败的是重定向后的 CDN，仍允许原站返回其他地址。
                    if let host = url.host, (error.failingURL ?? url).host == host { unresolved.insert(host) }
                    throw error
                } catch where douyin {
                    try Task.checkCancellation()
                    file = try await localFile(url, referer: source.referer, onProgress: onProgress)
                }
                defer { try? FileManager.default.removeItem(at: file) }
                try FileManager.default.moveItem(at: file, to: destination)
                let asset = AVURLAsset(url: destination)
                let tracks = try await asset.loadTracks(withMediaType: type)
                guard !tracks.isEmpty else {
                    DownloadLog.write("媒体缺少可播放轨道 \(url.host ?? "本地文件")", source: .extraction, issue: true)
                    throw ClipnestError.mediaUnavailable
                }
                try Task.checkCancellation()
                return destination
            } catch {
                try? FileManager.default.removeItem(at: destination)
                try Task.checkCancellation()
                let errorInfo = error as NSError
                DownloadLog.write("媒体候选失败 \(url.host ?? "本地文件") · \(errorInfo.domain) \(errorInfo.code)",
                                  source: .extraction, issue: true)
            }
        }
        throw ClipnestError.mediaUnavailable
    }

    static func requestPhotoAccess() async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw ClipnestError.photosDenied }
    }

    static func saveVideo(_ file: VideoFile) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            let asset = PHAssetCreationRequest.forAsset()
            asset.addResource(with: .video, fileURL: file.url, options: nil)
        }
    }

    static func slideVideo(_ source: MediaSource) async throws -> URL {
        try await downloadedTrack(source, extension: "mp4", type: .video, onProgress: { _ in })
    }

    static func saveAlbum(_ items: [AlbumItem], onProgress: @escaping @Sendable (Int) -> Void) async throws {
        var files: [(url: URL, isVideo: Bool)] = []
        defer { for file in files { try? FileManager.default.removeItem(at: file.url) } }
        for item in items {
            try Task.checkCancellation()
            if let video = item.video {
                files.append((try await slideVideo(video), true))
            } else if let image = item.image {
                files.append((try await preparedImage(image), false))
            }
            onProgress(files.count)
        }
        try Task.checkCancellation()
        let resources = files
        try await PHPhotoLibrary.shared().performChanges {
            for file in resources {
                let asset = PHAssetCreationRequest.forAsset()
                asset.addResource(with: file.isVideo ? .video : .photo, fileURL: file.url, options: nil)
            }
        }
    }

    private static func preparedImage(_ source: MediaSource) async throws -> URL {
        for url in source.urls {
            try Task.checkCancellation()
            do {
                let file = try await localFile(url, referer: source.referer, onProgress: { _ in })
                defer { try? FileManager.default.removeItem(at: file) }
                guard let input = CGImageSourceCreateWithURL(file as CFURL, nil),
                      CGImageSourceGetCount(input) > 0,
                      let identifier = CGImageSourceGetType(input),
                      let type = UTType(identifier as String) else { continue }
                if [UTType.jpeg, .png, .heic, .heif, .gif, .tiff].contains(type),
                   let pathExtension = type.preferredFilenameExtension {
                    let output = temporary(extension: pathExtension)
                    try FileManager.default.moveItem(at: file, to: output)
                    return output
                }

                // Photos does not reliably import WebP directly.
                guard let properties = CGImageSourceCopyPropertiesAtIndex(input, 0, nil) as? [CFString: Any],
                      let width = properties[kCGImagePropertyPixelWidth] as? Int,
                      let height = properties[kCGImagePropertyPixelHeight] as? Int,
                      width > 0, height > 0, width <= 75_000_000 / height,
                      let picture = CGImageSourceCreateThumbnailAtIndex(input, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: max(width, height)
                      ] as CFDictionary) else { continue }
                let output = temporary(extension: "png")
                guard let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                    continue
                }
                CGImageDestinationAddImage(destination, picture, nil)
                if CGImageDestinationFinalize(destination) { return output }
                try? FileManager.default.removeItem(at: output)
            } catch {
                try Task.checkCancellation()
            }
        }
        throw ClipnestError.mediaUnavailable
    }

    private static func temporary(extension pathExtension: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("clipnest-" + UUID().uuidString)
            .appendingPathExtension(pathExtension)
    }

    static func demo(album: Bool) -> Post? {
        let images = (1...4).compactMap { index in
            Bundle.main.url(forResource: "sample-\(index)", withExtension: "jpg", subdirectory: "Demo")
        }.map { MediaSource(urls: [$0]) }
        let clip = Bundle.main.url(forResource: "sample", withExtension: "mp4", subdirectory: "Demo")
            .map { MediaSource(urls: [$0]) }
        if album, images.count == 4 {
            let items = images.enumerated().map { index, image in
                AlbumItem(image: image, video: index == 3 ? clip : nil)
            }
            return Post(id: "demo-album", author: "MediaKit", caption: "把山间的光收进相册。\n#山野 #周末记录", media: .album(items), isDemo: true)
        }
        guard let clip, let cover = images.first else { return nil }
        return Post(id: "demo-video", author: "MediaKit", caption: "日落以后，山的轮廓还留在窗外。\n#日落 #山野", media: .video(source: clip, cover: cover, duration: 4), isDemo: true)
    }
}
