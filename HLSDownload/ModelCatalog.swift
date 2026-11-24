import Foundation

enum ImageKind: String, CaseIterable, Identifiable {
    case photo = "现实照片"
    case anime = "动漫插画"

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
        case .animeDetail: "动漫线条"
        case .animeFast: "动漫快速"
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
        case .animeDetail: "适合动漫壁纸、漫画和插画"
        case .animeFast: "适合色块分明的动画截图"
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
