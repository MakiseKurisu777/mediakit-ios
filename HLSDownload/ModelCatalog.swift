import Foundation

enum ImageKind: String, CaseIterable, Identifiable {
    case anime = "动漫插画"
    case photo = "现实照片"

    var id: Self { self }
    var models: [UpscaleModel] { UpscaleModel.allCases.filter { $0.kind == self } }
}

enum UpscaleModel: String, CaseIterable, Identifiable, Sendable {
    case photoDetail = "PhotoDetail"
    case photoFast = "PhotoFast"
    case animeDetail = "AnimeDetail"
    case animeFast = "AnimeFast"

    var id: Self { self }
    var kind: ImageKind {
        switch self {
        case .photoDetail, .photoFast: .photo
        case .animeDetail, .animeFast: .anime
        }
    }

    var title: String {
        switch self {
        case .photoDetail: "照片细节"
        case .photoFast: "照片快速"
        case .animeDetail: "插画精细"
        case .animeFast: "动画快速"
        }
    }

    var recommendation: String {
        switch self {
        case .photoDetail, .animeDetail: "首选"
        case .photoFast, .animeFast: "速度优先"
        }
    }

    var description: String {
        switch self {
        case .photoDetail: "适合风景、建筑与日常照片"
        case .photoFast: "适合快速处理大图或先看效果"
        case .animeDetail: "细线、发丝、漫画网点和复杂纹理"
        case .animeFast: "动画截图、平涂和大面积色块"
        }
    }

    var isPreferred: Bool { self == .photoDetail || self == .animeDetail }
}

enum Magnification: Int, CaseIterable, Identifiable, Sendable {
    case two = 2
    case four = 4

    var id: Self { self }
    var label: String { "\(rawValue)×" }
}

struct Pixels: Equatable, Sendable {
    let width: Int
    let height: Int

    var longEdge: Int { max(width, height) }
    var label: String { "\(width) × \(height)" }

    func scaled(by scale: Int) -> Self {
        Self(width: width * scale, height: height * scale)
    }
}

struct OutputPlan {
    let original: Pixels
    let scale: Magnification

    var inputLimit: Int {
        let factor = Double(scale.rawValue)
        let longest = Double(original.longEdge)
        let requestedPixels = Double(original.width) * Double(original.height) * factor * factor
        let fraction = min(1, 8_192 / (longest * factor), sqrt(32_000_000 / requestedPixels))
        return max(1, Int((longest * fraction).rounded(.down)))
    }

    var reducesInput: Bool { inputLimit < original.longEdge }
    var canEnlarge: Bool { estimatedOutput.longEdge > original.longEdge }

    var estimatedOutput: Pixels {
        let ratio = Double(inputLimit) / Double(original.longEdge)
        let effective = Pixels(
            width: max(1, Int((Double(original.width) * ratio).rounded())),
            height: max(1, Int((Double(original.height) * ratio).rounded()))
        )
        return effective.scaled(by: scale.rawValue)
    }
}

// 相邻窗口均分重叠区。首尾窗口利用完整外沿，避免裁出相同的 256 像素窗口。
struct TileSpan {
    static let size = 256
    let origin: Int
    let start: Int
    let end: Int
    let fade: Int

    static func axis(_ length: Int, model: UpscaleModel) -> [Self] {
        let margin = model == .animeFast ? 24 : 32
        let stride = size - 2 * margin
        let distance = max(0, length - size)
        let intervals = (distance + stride - 1) / stride
        guard intervals > 0 else { return [Self(origin: 0, start: 0, end: length, fade: 0)] }
        let radius = model.kind == .anime ? 4 : 0
        func position(_ i: Int) -> Int { i * distance / intervals }
        return (0...intervals).map { i in
            let origin = position(i)
            let left = i == 0 ? 0 : (position(i - 1) + size + origin) / 2 - radius
            let right = i == intervals ? length : (origin + size + position(i + 1)) / 2 + radius
            return Self(origin: origin, start: left, end: right, fade: i == 0 ? 0 : 2 * radius)
        }
    }
}
