import Foundation

enum SharePlatform: String, Sendable {
    case douyin, xiaohongshu, bilibili

    var name: String {
        switch self {
        case .douyin: "抖音"
        case .xiaohongshu: "小红书"
        case .bilibili: "B 站"
        }
    }

    var referer: String {
        switch self {
        case .douyin: "https://www.douyin.com/"
        case .xiaohongshu: "https://www.xiaohongshu.com/"
        case .bilibili: "https://www.bilibili.com/"
        }
    }

    init?(host: String) {
        switch host.lowercased() {
        case "douyin.com", "www.douyin.com", "m.douyin.com", "v.douyin.com",
             "iesdouyin.com", "www.iesdouyin.com":
            self = .douyin
        case "xiaohongshu.com", "www.xiaohongshu.com", "m.xiaohongshu.com",
             "rednote.com", "www.rednote.com", "m.rednote.com",
             "xhslink.com", "www.xhslink.com", "xhslink.cn", "www.xhslink.cn":
            self = .xiaohongshu
        case "bilibili.com", "www.bilibili.com", "m.bilibili.com", "b23.tv", "www.b23.tv":
            self = .bilibili
        default: return nil
        }
    }
}

struct PlatformShareLink: Equatable, Sendable {
    let url: URL
    let platform: SharePlatform

    init?(_ url: URL) {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil, url.port == nil,
              let host = url.host, let platform = SharePlatform(host: host) else { return nil }
        self.url = url
        self.platform = platform
    }

    static func extract(from value: String) -> Self? {
        let input = String(value.prefix(8192)).replacingOccurrences(of: #"\://"#, with: "://")
        let pattern = #"(?i)(?<![a-z0-9_.@/-])(?:https?://)?(?:[a-z0-9-]+\.)*(?:(?:douyin|iesdouyin|xiaohongshu|rednote|bilibili)\.com|xhslink\.(?:com|cn)|b23\.tv)(?::[0-9]+)?/[^\s\p{Han}，。！？、；：“”‘’（）<>《》【】「」\[\]{}"]+"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(input.startIndex..., in: input)
        for match in regex.matches(in: input, range: range) {
            guard let range = Range(match.range, in: input) else { continue }
            let raw = String(input[range]).trimmingCharacters(in: CharacterSet(charactersIn: ".,;!?')"))
            let candidate = raw.contains("://") ? raw : "https://" + raw
            guard var parts = URLComponents(string: candidate) else { continue }
            parts.scheme = "https"
            parts.host = parts.host?.lowercased()
            parts.fragment = nil
            if let url = parts.url, let link = Self(url) { return link }
        }
        return nil
    }

    func redirect(_ response: HTTPURLResponse, from current: URL) -> URL? {
        guard (300...399).contains(response.statusCode),
              let location = response.value(forHTTPHeaderField: "Location"),
              let url = URL(string: location, relativeTo: current)?.absoluteURL,
              PlatformShareLink(url)?.platform == platform else { return nil }
        return url
    }
}
