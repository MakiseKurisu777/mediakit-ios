import CoreGraphics
import CoreImage
import CoreML
import CoreVideo
import Foundation

actor Upscaler {
    private static let tileSize = TileSpan.size
    private static let modelScale = 4

    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private let renderer = CIContext(options: [.cacheIntermediates: false])
    private let modelDirectory: URL
    private let computeUnits: MLComputeUnits
    private var loaded: (variant: UpscaleModel, model: MLModel)?

    init(modelDirectory: URL, computeUnits: MLComputeUnits = .all) {
        self.modelDirectory = modelDirectory
        self.computeUnits = computeUnits
    }

    func run(
        photo: ImportedPhoto,
        variant: UpscaleModel,
        scale: Magnification,
        refine: Bool = false,
        progress: @Sendable (Double) -> Void
    ) throws -> UpscaleResult {
        try Task.checkCancellation()
        let model = try model(for: variant)
        let plan = OutputPlan(original: photo.size, scale: scale)
        let source = try ImageFiles.source(photo.file.url)
        let decoded = try ImageFiles.thumbnail(source, maxEdge: plan.inputLimit)
        let input = Pixels(width: decoded.width, height: decoded.height)
        let output = input.scaled(by: scale.rawValue)
        let bitmap = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let canvas = CGContext(
            data: nil, width: output.width, height: output.height,
            bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace, bitmapInfo: bitmap
        ) else { throw StillupError.insufficientMemory }

        let image = CIImage(cgImage: decoded)
        let solidImage = image.composited(over: CIImage(color: .white))
            .cropped(to: image.extent).clampedToExtent()
        let buffer = try makeInputBuffer()
        let features = try MLDictionaryFeatureProvider(dictionary: ["image": MLFeatureValue(pixelBuffer: buffer)])
        let columns = TileSpan.axis(input.width, model: variant)
        let rows = TileSpan.axis(input.height, model: variant)
        let tileCount = rows.count * columns.count
        var completed = 0
        progress(0)

        for y in rows {
            for x in columns {
                try Task.checkCancellation()
                let core = CGRect(x: x.start, y: y.start, width: x.end - x.start, height: y.end - y.start)
                try autoreleasepool {
                    let rendered = try renderTile(
                        model, features: features, buffer: buffer, image: solidImage, core: core,
                        origin: CGPoint(x: x.origin, y: y.origin), scale: scale.rawValue,
                        refine: refine && variant == .animeDetail
                    )
                    let factor = CGFloat(scale.rawValue)
                    let rect = core.applying(CGAffineTransform(scaleX: factor, y: factor))
                    try Self.draw(rendered, on: canvas, in: rect,
                                  fadeX: x.fade * scale.rawValue, fadeY: y.fade * scale.rawValue)
                }
                completed += 1
                progress(0.98 * Double(completed) / Double(tileCount))
            }
        }

        try Task.checkCancellation()
        guard let fullImage = canvas.makeImage() else { throw StillupError.insufficientMemory }
        let file = try TemporaryImage(filename: "MediaKit-\(output.width)x\(output.height).png")
        try ImageFiles.writePNG(fullImage, to: file.url)
        try Task.checkCancellation()
        // 小图直接复用输出，大图在内存缩略，避免立即重读并解压刚写入的 PNG。
        let preview: CGImage
        if output.longEdge <= ImageFiles.previewLimit {
            preview = fullImage
        } else {
            let ratio = CGFloat(ImageFiles.previewLimit) / CGFloat(output.longEdge)
            let scaled = CIImage(cgImage: fullImage).transformed(by: CGAffineTransform(scaleX: ratio, y: ratio), highQualityDownsample: true)
            guard let image = renderer.createCGImage(scaled, from: scaled.extent.integral, format: .RGBA8, colorSpace: colorSpace)
            else { throw StillupError.insufficientMemory }
            preview = image
        }
        return UpscaleResult(file: file, size: output, preview: preview, model: variant, refined: refine && variant == .animeDetail)
    }

    private func model(for variant: UpscaleModel) throws -> MLModel {
        if let loaded, loaded.variant == variant { return loaded.model }
        loaded = nil
        let url = modelDirectory.appendingPathComponent(variant.rawValue + ".mlmodelc", isDirectory: true)
        guard FileManager.default.fileExists(atPath: url.path) else { throw StillupError.missingModel }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = computeUnits
        let model = try MLModel(contentsOf: url, configuration: configuration)
        loaded = (variant, model)
        return model
    }

    private func makeInputBuffer() throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let options = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, Self.tileSize, Self.tileSize,
            kCVPixelFormatType_32BGRA, options, &buffer
        )
        guard status == kCVReturnSuccess, let buffer else { throw StillupError.insufficientMemory }
        return buffer
    }

    private func renderTile(
        _ model: MLModel,
        features: MLFeatureProvider,
        buffer: CVPixelBuffer,
        image: CIImage,
        core: CGRect,
        origin: CGPoint,
        scale: Int,
        refine: Bool
    ) throws -> CGImage {
        let tile = image.transformed(by: CGAffineTransform(translationX: -origin.x, y: -origin.y))
        let bounds = CGRect(x: 0, y: 0, width: Self.tileSize, height: Self.tileSize)
        func predict(_ input: CIImage) throws -> CIImage {
            try Task.checkCancellation()
            renderer.render(input, to: buffer, bounds: bounds, colorSpace: colorSpace)
            let prediction = try model.prediction(from: features)
            guard let pixels = prediction.featureValue(for: "upscaled")?.imageBufferValue else {
                throw StillupError.predictionFailed
            }
            return CIImage(cvPixelBuffer: pixels, options: [.colorSpace: colorSpace])
        }
        let factor = CGFloat(scale)
        let ratio = factor / CGFloat(Self.modelScale)
        var result = try predict(tile)
        if refine {
            // 对齐镜像预测后等权融合，缓和模型对线条方向的敏感性。
            func flip(_ width: CGFloat) -> CGAffineTransform {
                CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: width, ty: 0)
            }
            let mirrored = try predict(tile.transformed(by: flip(bounds.width)))
                .transformed(by: flip(result.extent.width))
            result = result.applyingFilter("CIDissolveTransition", parameters: [
                kCIInputTargetImageKey: mirrored, kCIInputTimeKey: 0.5
            ])
        }
        let scaled = result.transformed(by: CGAffineTransform(scaleX: ratio, y: ratio), highQualityDownsample: true)
        let region = core.offsetBy(dx: -origin.x, dy: -origin.y)
            .applying(CGAffineTransform(scaleX: factor, y: factor))
        guard let image = renderer.createCGImage(scaled, from: region, format: .RGBA8, colorSpace: colorSpace) else {
            throw StillupError.predictionFailed
        }
        return image
    }

    // 只对接缝建立灰度遮罩。纵向遮罩的第一个扫描行对应图片顶部。
    static func draw(_ tile: CGImage, on canvas: CGContext, in rect: CGRect, fadeX: Int, fadeY: Int) throws {
        canvas.saveGState()
        defer { canvas.restoreGState() }
        if fadeX > 0 || fadeY > 0 {
            let width = fadeX > 0 ? tile.width : 1
            let height = fadeY > 0 ? tile.height : 1
            var values = [UInt8](repeating: 255, count: width * height)
            for y in 0..<height {
                let row = y * width
                let opacity = fadeY == 0 ? 255 : min(255, (height - 1 - y) * 255 / (fadeY - 1))
                if opacity < 255 {
                    _ = values.withUnsafeMutableBytes { bytes in
                        memset(bytes.baseAddress!.advanced(by: row), Int32(opacity), width)
                    }
                }
                for x in 0..<fadeX { values[row + x] = UInt8(opacity * x / (fadeX - 1)) }
            }
            guard let provider = CGDataProvider(data: Data(values) as CFData),
                  let mask = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
                                     bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                     bitmapInfo: CGBitmapInfo(rawValue: 0), provider: provider,
                                     decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
                throw StillupError.insufficientMemory
            }
            canvas.clip(to: rect, mask: mask)
        }
        canvas.draw(tile, in: rect)
    }
}
