import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

final class TemporaryImage: @unchecked Sendable {
    let url: URL
    private let directory: URL

    init(filename: String) throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaKit-\(UUID().uuidString)", isDirectory: true)
        url = directory.appendingPathComponent(filename)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }
}

struct ImportedPhoto: Sendable {
    let file: TemporaryImage
    let size: Pixels
    let preview: CGImage

    static func read(_ file: TemporaryImage) throws -> Self {
        let source = try ImageFiles.source(file.url)
        guard
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int,
            width > 0, height > 0
        else { throw StillupError.unreadableImage }

        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        let rotated = (5...8).contains(orientation)
        let size = Pixels(width: rotated ? height : width, height: rotated ? width : height)
        let preview = try ImageFiles.thumbnail(source, maxEdge: min(size.longEdge, ImageFiles.previewLimit))
        return Self(file: file, size: size, preview: preview)
    }
}

struct UpscaleResult: Sendable {
    let file: TemporaryImage
    let size: Pixels
    let preview: CGImage
    let model: UpscaleModel
    var refined = false
}

enum ImageFiles {
    static let previewLimit = 2_400

    static func source(_ url: URL) throws -> CGImageSource {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options) else {
            throw StillupError.unreadableImage
        }
        return source
    }

    static func thumbnail(_ source: CGImageSource, maxEdge: Int) throws -> CGImage {
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else {
            throw StillupError.unreadableImage
        }
        return image
    }

    static func writePNG(_ image: CGImage, to url: URL) throws {
        guard let writer = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw StillupError.exportFailed
        }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer) else { throw StillupError.exportFailed }
    }
}

enum StillupError: LocalizedError {
    case unreadableImage
    case missingModel
    case predictionFailed
    case insufficientMemory
    case exportFailed
    case photosAccess

    var errorDescription: String? {
        switch self {
        case .unreadableImage: "无法读取这张图片。请重新选择一张照片。"
        case .missingModel: "找不到所选模型，请重新安装完整的 MediaKit。"
        case .predictionFailed: "所选模型未能处理这张图。可以试试快速模型。"
        case .insufficientMemory: "设备暂时无法处理这么大的图片。请试试 2× 或更小的图片。"
        case .exportFailed: "写入结果失败，请检查设备的可用空间。"
        case .photosAccess: "请在设置中允许 MediaKit 添加照片，或使用分享按钮导出。"
        }
    }
}
