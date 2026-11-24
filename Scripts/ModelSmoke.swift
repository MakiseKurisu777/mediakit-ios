import CoreGraphics
import Foundation
import ImageIO

@main
struct ModelSmoke {
    static let space = CGColorSpace(name: CGColorSpace.sRGB)!

    static func main() async throws {
        let models = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let upscaler = Upscaler(modelDirectory: models, computeUnits: .cpuOnly)
        for model in UpscaleModel.allCases {
            // Cross the 192 px tile step in both directions and keep incomplete edge tiles.
            let size = model == .photoFast ? Pixels(width: 275, height: 201) : Pixels(width: 117, height: 79)
            let input = try makePhoto(size)
            let scale: Magnification = model == .animeFast ? .four : .two
            let result = try await upscaler.run(photo: input, variant: model, scale: scale) { _ in }
            let expected = size.scaled(by: scale.rawValue)
            precondition(result.size == expected)
            let source = try ImageFiles.source(result.file.url)
            guard let png = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw StillupError.exportFailed
            }
            precondition(png.width == expected.width && png.height == expected.height)

            // A vertical flip, a swapped channel, or a missing edge tile changes these samples.
            let top = rgb(png, x: expected.width - 22, y: 24)
            let bottom = rgb(png, x: expected.width - 22, y: expected.height - 22)
            precondition(Int(top[0]) > Int(top[2]) + 110, "The top of \(model.rawValue) must remain red: \(top)")
            precondition(Int(bottom[2]) > Int(bottom[0]) + 110, "The bottom of \(model.rawValue) must remain blue: \(bottom)")
            print("\(model.rawValue): \(size.label) → \(expected.label), PNG and orientation verified")
        }
    }

    static func makePhoto(_ size: Pixels) throws -> ImportedPhoto {
        let canvas = CGContext(
            data: nil, width: size.width, height: size.height,
            bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        canvas.setFillColor(red: 0.12, green: 0.20, blue: 0.85, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: size.width, height: size.height))
        canvas.setFillColor(red: 0.86, green: 0.17, blue: 0.13, alpha: 1)
        canvas.fill(CGRect(x: 0, y: size.height / 2, width: size.width, height: size.height / 2 + 1))
        let file = try TemporaryImage(filename: "fixture.png")
        try ImageFiles.writePNG(canvas.makeImage()!, to: file.url)
        return try ImportedPhoto.read(file)
    }

    static func rgb(_ image: CGImage, x: Int, y: Int) -> [UInt8] {
        let sample = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1))!
        var values = [UInt8](repeating: 0, count: 4)
        values.withUnsafeMutableBytes { bytes in
            let canvas = CGContext(
                data: bytes.baseAddress, width: 1, height: 1,
                bitsPerComponent: 8, bytesPerRow: 4, space: space,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            )!
            canvas.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return Array(values.prefix(3))
    }
}
