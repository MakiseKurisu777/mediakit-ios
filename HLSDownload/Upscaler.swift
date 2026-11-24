import CoreGraphics
import CoreImage
import CoreML
import CoreVideo
import Foundation

actor Upscaler {
    private static let tileSize = 256
    private static let halo = 32
    private static let modelScale = 4

    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private let renderer = CIContext(options: [.cacheIntermediates: false])
    private let modelDirectory: URL
    private let computeUnits: MLComputeUnits
    private var loaded: (variant: UpscaleModel, model: MLModel)?

    init(modelDirectory: URL, computeUnits: MLComputeUnits = .cpuAndGPU) {
        self.modelDirectory = modelDirectory
        self.computeUnits = computeUnits
    }

    func run(
        photo: ImportedPhoto,
        variant: UpscaleModel,
        scale: Magnification,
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
        let tile = Self.tileSize
        let step = tile - 2 * Self.halo
        let tileCount = ((input.width + step - 1) / step) * ((input.height + step - 1) / step)
        var completed = 0
        progress(0)

        for y in stride(from: 0, to: input.height, by: step) {
            for x in stride(from: 0, to: input.width, by: step) {
                try Task.checkCancellation()
                let core = CGRect(x: x, y: y, width: min(step, input.width - x), height: min(step, input.height - y))
                let originX = min(max(0, x - Self.halo), max(0, input.width - tile))
                let originY = min(max(0, y - Self.halo), max(0, input.height - tile))
                let rendered = try autoreleasepool {
                    try renderTile(
                        model, features: features, buffer: buffer, image: solidImage, core: core,
                        origin: CGPoint(x: originX, y: originY), scale: scale.rawValue
                    )
                }
                canvas.draw(rendered, in: core.applying(CGAffineTransform(scaleX: CGFloat(scale.rawValue), y: CGFloat(scale.rawValue))))
                completed += 1
                progress(0.98 * Double(completed) / Double(tileCount))
            }
        }

        try Task.checkCancellation()
        guard let fullImage = canvas.makeImage() else { throw StillupError.insufficientMemory }
        let file = try TemporaryImage(filename: "MediaKit-\(output.width)x\(output.height).png")
        try ImageFiles.writePNG(fullImage, to: file.url)
        try Task.checkCancellation()
        let preview = try ImageFiles.thumbnail(ImageFiles.source(file.url), maxEdge: min(output.longEdge, ImageFiles.previewLimit))
        return UpscaleResult(file: file, size: output, preview: preview, model: variant)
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
        scale: Int
    ) throws -> CGImage {
        let tile = image.transformed(by: CGAffineTransform(translationX: -origin.x, y: -origin.y))
        let bounds = CGRect(x: 0, y: 0, width: Self.tileSize, height: Self.tileSize)
        renderer.render(tile, to: buffer, bounds: bounds, colorSpace: colorSpace)

        let prediction = try model.prediction(from: features)
        guard let pixels = prediction.featureValue(for: "upscaled")?.imageBufferValue else {
            throw StillupError.predictionFailed
        }
        let factor = CGFloat(scale)
        let ratio = factor / CGFloat(Self.modelScale)
        let result = CIImage(cvPixelBuffer: pixels, options: [.colorSpace: colorSpace])
        let scaled = result.transformed(by: CGAffineTransform(scaleX: ratio, y: ratio), highQualityDownsample: true)
        let region = core.offsetBy(dx: -origin.x, dy: -origin.y)
            .applying(CGAffineTransform(scaleX: factor, y: factor))
        guard let image = renderer.createCGImage(scaled, from: region, format: .RGBA8, colorSpace: colorSpace) else {
            throw StillupError.predictionFailed
        }
        return image
    }
}
