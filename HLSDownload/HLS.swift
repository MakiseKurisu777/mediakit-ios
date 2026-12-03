import Foundation

enum HLSError: LocalizedError {
    case address, playlist, encrypted, live, unsupported(String), http(Int), range, size
    case mux(String)

    var errorDescription: String? {
        switch self {
        case .address: "请输入有效的 HTTP 或 HTTPS 地址。"
        case .playlist: "无法读取有效的 HLS 播放列表。"
        case .encrypted: "检测到加密的 HLS 流，当前版本支持未加密点播。"
        case .live: "这条流没有结束标记。当前版本支持完整的点播视频。"
        case .unsupported(let feature): "当前版本无法处理此流（\(feature)）。"
        case .http(let code):
            code == 401 || code == 403
                ? "服务器返回 \(code)。请检查登录状态，或重新播放视频后嗅探。"
                : "服务器返回 HTTP \(code)。"
        case .range: "服务器未返回播放列表指定的分片范围。"
        case .size: "播放列表体积或分片数量超出首版限制。"
        case .mux(let reason): "无法生成 MP4：\(reason)"
        }
    }
}

func webURL(_ raw: String, relativeTo base: URL? = nil) -> URL? {
    let address = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !address.isEmpty, let url = URL(string: address, relativeTo: base)?.absoluteURL,
          let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
          let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
          var components = URLComponents(url: url, resolvingAgainstBaseURL: true)
    else { return nil }
    components.fragment = nil
    return components.url
}

struct StreamChoice: Identifiable, Sendable {
    let id = UUID()
    let video: URL
    var audio: URL?
    var width: Int?
    var height: Int?
    var bandwidth: Int?
    var averageBandwidth: Int?
    var frameRate: Double?
    var codecs: String?
    var audioName: String?

    var label: String {
        if let width, let height { return "\(min(width, height))p" }
        if let height { return "\(height)p" }
        if let bandwidth { return String(format: "%.2f Mbps", Double(bandwidth) / 1_000_000) }
        return "原始画质"
    }

    var detail: String {
        [dimensions, averageBandwidth.flatMap(Self.bitrateLabel) ?? bandwidth.flatMap(Self.bitrateLabel),
         frameRate.flatMap(Self.frameRateLabel)].compactMap { $0 }.joined(separator: " · ")
    }

    var dimensions: String? {
        guard let width, let height else { return nil }
        return "\(width) × \(height)"
    }

    static func bitrateLabel(_ value: Int) -> String? {
        guard value > 0 else { return nil }
        return value >= 1_000_000
            ? String(format: "%.2f Mbps", Double(value) / 1_000_000)
            : String(format: "%.0f kbps", Double(value) / 1_000)
    }

    static func frameRateLabel(_ value: Double) -> String? {
        guard value.isFinite, value > 0 else { return nil }
        return value == value.rounded() ? String(format: "%.0f fps", value) : String(format: "%.2f fps", value)
    }
}

struct HLSResource: Hashable, Sendable {
    struct ByteRange: Hashable, Sendable {
        let start: Int64
        let end: Int64
        var length: Int64 { end - start + 1 }
    }

    let url: URL
    var range: ByteRange?
}

struct MediaPlaylist: Sendable {
    struct Segment: Sendable {
        let duration: Double
        let resource: HLSResource
        let initialization: HLSResource?
        let discontinuity: Bool
        let gap: Bool
    }

    let sequence: Int64
    let targetDuration: Int
    let ended: Bool
    let encrypted: Bool
    let segments: [Segment]

    func validate() throws {
        guard !encrypted else { throw HLSError.encrypted }
        guard ended else { throw HLSError.live }
        guard !segments.contains(where: \.gap) else { throw HLSError.unsupported("缺失分片") }
    }

    var duration: Double { segments.reduce(0) { $0 + $1.duration } }

    func preview(upTo length: Double = 8) -> Self {
        var time = 0.0
        let prefix = segments.prefix { segment in
            guard time < length else { return false }
            time += segment.duration
            return true
        }
        return Self(sequence: sequence, targetDuration: targetDuration, ended: true, encrypted: encrypted,
                    segments: Array(prefix))
    }

    func localFiles(prefix: String) -> (text: String, files: [LocalPiece]) {
        var lines = ["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-TARGETDURATION:\(targetDuration)",
                     "#EXT-X-MEDIA-SEQUENCE:\(sequence)", "#EXT-X-PLAYLIST-TYPE:VOD"]
        var files: [LocalPiece] = []
        var maps: [HLSResource: String] = [:]
        var previousMap: HLSResource?
        for (index, segment) in segments.enumerated() {
            if segment.discontinuity { lines.append("#EXT-X-DISCONTINUITY") }
            if let initialization = segment.initialization,
               initialization != previousMap || segment.discontinuity {
                let name = maps[initialization] ?? "\(prefix)-init-\(maps.count).mp4"
                if maps[initialization] == nil {
                    maps[initialization] = name
                    files.append(LocalPiece(resource: initialization, name: name))
                }
                lines.append("#EXT-X-MAP:URI=\"\(name)\"")
            }
            previousMap = segment.initialization
            let knownSuffixes = ["ts", "aac", "mp3", "ac3", "ec3"]
            let sourceSuffix = segment.resource.url.pathExtension.lowercased()
            let suffix = segment.initialization != nil ? "m4s" : (knownSuffixes.contains(sourceSuffix) ? sourceSuffix : "ts")
            let name = "\(prefix)-\(index).\(suffix)"
            lines.append("#EXTINF:\(segment.duration),")
            lines.append(name)
            files.append(LocalPiece(resource: segment.resource, name: name))
        }
        lines.append("#EXT-X-ENDLIST")
        return (lines.joined(separator: "\n") + "\n", files)
    }
}

struct LocalPiece: Sendable {
    let resource: HLSResource
    let name: String
}

enum HLSPlaylist {
    case master([StreamChoice])
    case media(MediaPlaylist)

    static func parse(_ text: String, base: URL) throws -> Self {
        let lines = text.trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}"))
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard lines.first == "#EXTM3U" else { throw HLSError.playlist }
        if lines.contains(where: { $0.hasPrefix("#EXT-X-DEFINE:") }) {
            throw HLSError.unsupported("HLS 变量")
        }
        if lines.contains(where: { $0.hasPrefix("#EXT-X-STREAM-INF:") }) {
            return try .master(parseMaster(lines, base: base))
        }
        return try .media(parseMedia(lines, base: base))
    }

    private static func attributes(_ line: String) -> [String: String] {
        guard let colon = line.firstIndex(of: ":") else { return [:] }
        let fields = line[line.index(after: colon)...]
        var result: [String: String] = [:]
        var start = fields.startIndex
        var quoted = false
        func add(_ field: Substring) {
            guard let equal = field.firstIndex(of: "=") else { return }
            let key = field[..<equal].trimmingCharacters(in: .whitespaces)
            let value = field[field.index(after: equal)...].trimmingCharacters(in: .whitespaces)
            result[key] = value.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        }
        for index in fields.indices {
            if fields[index] == "\"" { quoted.toggle() }
            if fields[index] == ",", !quoted {
                add(fields[start..<index])
                start = fields.index(after: index)
            }
        }
        add(fields[start...])
        return result
    }

    private static func parseMaster(_ lines: [String], base: URL) throws -> [StreamChoice] {
        if lines.contains(where: { $0.hasPrefix("#EXT-X-SESSION-KEY:") && attributes($0)["METHOD"] != "NONE" }) {
            throw HLSError.encrypted
        }
        let audioGroups = Dictionary(grouping: lines
            .filter { $0.hasPrefix("#EXT-X-MEDIA:") }
            .map(attributes)
            .filter { $0["TYPE"] == "AUDIO" && $0["GROUP-ID"] != nil },
            by: { $0["GROUP-ID"] ?? "" })
        var options: [StreamChoice] = []
        var pending: [String: String]?
        for line in lines {
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                pending = attributes(line)
            } else if !line.hasPrefix("#"), let info = pending {
                defer { pending = nil }
                guard let video = webURL(line, relativeTo: base) else { throw HLSError.address }
                if let codecs = info["CODECS"]?.lowercased(), info["RESOLUTION"] == nil,
                   codecs.split(separator: ",").allSatisfy({ $0.hasPrefix("mp4a") || $0.hasPrefix("ac-3") || $0.hasPrefix("ec-3") }) {
                    continue
                }
                let dimensions = info["RESOLUTION"]?.split(separator: "x", omittingEmptySubsequences: false)
                let width = dimensions?.count == 2 ? dimensions?.first.flatMap { positiveInt($0) } : nil
                let height = dimensions?.count == 2 ? dimensions?.last.flatMap { positiveInt($0) } : nil
                let bandwidth = info["BANDWIDTH"].flatMap(Int.init)
                let group = info["AUDIO"].flatMap { audioGroups[$0] }
                let audio = group?.first { $0["DEFAULT"] == "YES" }
                    ?? group?.first { $0["AUTOSELECT"] == "YES" }
                    ?? group?.first
                let audioURL = audio?["URI"].flatMap { webURL($0, relativeTo: base) }
                if audio?["URI"] != nil, audioURL == nil { throw HLSError.address }
                let fps = info["FRAME-RATE"].flatMap(Double.init).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
                options.append(StreamChoice(video: video, audio: audioURL, width: width, height: height,
                                            bandwidth: bandwidth, averageBandwidth: info["AVERAGE-BANDWIDTH"].flatMap(Int.init),
                                            frameRate: fps, codecs: info["CODECS"], audioName: audio?["NAME"]))
            }
        }
        guard !options.isEmpty else { throw HLSError.playlist }
        return options.sorted { left, right in
            let leftArea = Double(left.width ?? 1) * Double(left.height ?? 0)
            let rightArea = Double(right.width ?? 1) * Double(right.height ?? 0)
            if leftArea != rightArea { return leftArea > rightArea }
            return (left.bandwidth ?? 0) > (right.bandwidth ?? 0)
        }
    }

    private static func positiveInt(_ value: Substring) -> Int? { Int(value).flatMap { $0 > 0 ? $0 : nil } }

    private static func parseMedia(_ lines: [String], base: URL) throws -> MediaPlaylist {
        var ended = false
        var encrypted = false
        var sequence: Int64 = 0
        var target = 0
        var duration: Double?
        var byteRange: Substring?
        var initialization: HLSResource?
        var discontinuity = false
        var gap = false
        var segments: [MediaPlaylist.Segment] = []

        for line in lines.dropFirst() {
            let index = line.firstIndex(of: ":")
            let tag = index.map { line[..<$0] } ?? Substring(line)
            let value = index.map { line[line.index(after: $0)...] } ?? ""
            switch tag {
            case "#EXT-X-KEY", "#EXT-X-SESSION-KEY":
                encrypted = encrypted || attributes(line)["METHOD"] != "NONE"
            case "#EXT-X-ENDLIST": ended = true
            case "#EXT-X-MEDIA-SEQUENCE": sequence = Int64(value) ?? -1
            case "#EXT-X-TARGETDURATION": target = Int(value) ?? 0
            case "#EXTINF":
                duration = value.split(separator: ",", maxSplits: 1).first.flatMap { Double($0) }
            case "#EXT-X-BYTERANGE": byteRange = value
            case "#EXT-X-DISCONTINUITY": discontinuity = true
            case "#EXT-X-GAP": gap = true
            case "#EXT-X-I-FRAMES-ONLY", "#EXT-X-SKIP":
                throw HLSError.unsupported(String(tag))
            case "#EXT-X-MAP":
                let info = attributes(line)
                guard let uri = info["URI"], let url = webURL(uri, relativeTo: base) else { throw HLSError.playlist }
                let range = try makeRange(info["BYTERANGE"].map { Substring($0) }, url: url, previous: initialization)
                initialization = HLSResource(url: url, range: range)
            default:
                if line.hasPrefix("#") { continue }
                guard let durationValue = duration, durationValue.isFinite,
                      durationValue > 0, durationValue <= 86_400,
                      let url = webURL(line, relativeTo: base) else { throw HLSError.playlist }
                let range = try makeRange(byteRange, url: url, previous: segments.last?.resource)
                segments.append(.init(duration: durationValue, resource: .init(url: url, range: range),
                                      initialization: initialization, discontinuity: discontinuity, gap: gap))
                if segments.count > 12_000 { throw HLSError.size }
                duration = nil
                byteRange = nil
                discontinuity = false
                gap = false
            }
        }
        if segments.isEmpty, !ended, lines.contains(where: { $0.hasPrefix("#EXT-X-PART:") }) {
            throw HLSError.live
        }
        guard !segments.isEmpty, target > 0, sequence >= 0, duration == nil else { throw HLSError.playlist }
        return MediaPlaylist(sequence: sequence, targetDuration: target,
                             ended: ended, encrypted: encrypted, segments: segments)
    }

    private static func makeRange(_ raw: Substring?, url: URL, previous: HLSResource?) throws -> HLSResource.ByteRange? {
        guard let raw else { return nil }
        let fields = raw.split(separator: "@", omittingEmptySubsequences: false)
        guard (1...2).contains(fields.count), let length = Int64(fields[0]), length > 0 else { throw HLSError.range }
        let start: Int64
        if fields.count == 2, let explicit = Int64(fields[1]), explicit >= 0 {
            start = explicit
        } else if fields.count == 1, previous?.url == url,
                  let end = previous?.range?.end, end < Int64.max {
            start = end + 1
        } else {
            throw HLSError.range
        }
        let (end, overflow) = start.addingReportingOverflow(length - 1)
        guard !overflow else { throw HLSError.range }
        return HLSResource.ByteRange(start: start, end: end)
    }
}
