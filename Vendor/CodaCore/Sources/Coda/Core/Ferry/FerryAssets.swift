import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// 封面与歌词素材。
///
/// 网易云云盘不接收封面和歌词，只读文件内嵌标签；所以转存时把 QQ 侧的封面和
/// 歌词取下来，交给 `FerryTagger` 写进音频文件，未匹配曲库的歌曲也有封面歌词。
@MainActor
enum FerryAssets {
    /// 依次尝试 QQ 封面与网易云曲库封面，返回 JPEG 数据。
    static func cover(for song: FerrySong, fallback: URL? = nil) async -> Data? {
        for url in [song.coverURL, fallback].compactMap({ $0 }) {
            guard let raw = await download(url), let normalized = normalized(raw) else { continue }
            return normalized
        }
        return nil
    }

    /// QQ 歌词（LRC 原文），直接作为未同步歌词写入标签。
    static func lyrics(for song: FerrySong) async -> String? {
        guard let lyric = try? await QQMusicAPI.shared.lyric(songmid: song.mid),
              let text = lyric.original?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }

    private static func download(_ url: URL) async -> Data? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              data.count > 1024, data.count < 6_000_000 else { return nil }
        return data
    }

    /// 统一转成不超过 800px 的 JPEG：云盘对超大图和 webp 兼容差。
    private static func normalized(_ data: Data) -> Data? {
        #if canImport(UIKit)
        guard let image = UIImage(data: data) else { return nil }
        let maxSide: CGFloat = 800
        let longest = max(image.size.width, image.size.height)
        let scale = longest > maxSide ? maxSide / longest : 1
        let size = CGSize(width: max(1, image.size.width * scale), height: max(1, image.size.height * scale))
        let renderer = UIGraphicsImageRenderer(size: size)
        let resized = renderer.image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        return resized.jpegData(compressionQuality: 0.85)
        #else
        return data
        #endif
    }
}
