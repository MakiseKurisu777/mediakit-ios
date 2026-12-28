import Foundation
import CoreGraphics
import UIKit

public struct LocalParsedSubtitleCue: Identifiable {
    public let id: Int
    public let start: Double
    public let end: Double
    public let overlay: LocalOverlayCue

    public init(id: Int, start: Double, end: Double, overlay: LocalOverlayCue) {
        self.id = id
        self.start = start
        self.end = end
        self.overlay = overlay
    }
}

public struct LocalParsedSubtitleDocument {
    public let cues: [LocalParsedSubtitleCue]
    public let playResX: Double
    public let playResY: Double

    public init(cues: [LocalParsedSubtitleCue], playResX: Double = 384, playResY: Double = 288) {
        self.cues = cues
        self.playResX = playResX
        self.playResY = playResY
    }
}

/// Lightweight sidecar subtitle parser shared by players that cannot rely on the software engine
/// (AVPlayer frame-interpolation player). Supports SRT, WebVTT and ASS/SSA with basic styling.
public enum LocalSubtitleParser {
    public static func parse(url: URL) -> LocalParsedSubtitleDocument? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty,
              let text = decodeText(data) else { return nil }
        let ext = url.pathExtension.lowercased()
        return parseText(text, format: ext)
    }

    public static func parseText(_ text: String, format: String) -> LocalParsedSubtitleDocument {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        switch format.lowercased() {
        case "ass", "ssa":
            if normalized.contains("[Events]") || normalized.contains("[Script Info]") {
                return parseASS(normalized)
            }
            return parseSRT(normalized, playResX: 384, playResY: 288)
        case "vtt":
            return parseVTT(normalized)
        default:
            return parseSRT(normalized, playResX: 384, playResY: 288)
        }
    }

    public static func activeOverlayCues(in document: LocalParsedSubtitleDocument, at time: Double) -> [LocalOverlayCue] {
        guard time.isFinite else { return [] }
        return document.cues.compactMap { cue in
            guard time >= cue.start - 0.001, time <= cue.end + 0.001 else { return nil }
            return cue.overlay
        }
    }

    public static func subtitleLabel(url: URL) -> String {
        let sidecar = MediaFileSupportSubtitleTag.describe(url: url)
        return sidecar
    }

    // MARK: - Text decoding

    static func decodeText(_ data: Data) -> String? {
        if data.count >= 2 {
            let b0 = data[data.startIndex], b1 = data[data.startIndex + 1]
            if b0 == 0xFF && b1 == 0xFE {
                return String(data: data, encoding: .utf16LittleEndian)
            }
            if b0 == 0xFE && b1 == 0xFF {
                return String(data: data, encoding: .utf16BigEndian)
            }
        }
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8.hasPrefix("\u{FEFF}") ? String(utf8.dropFirst()) : utf8
        }
        let gbRaw = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        if let gb = String(data: data, encoding: String.Encoding(rawValue: gbRaw)) { return gb }
        let big5Raw = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.big5_HKSCS_1999.rawValue))
        if let big5 = String(data: data, encoding: String.Encoding(rawValue: big5Raw)) { return big5 }
        if let latin = String(data: data, encoding: .isoLatin1) { return latin }
        return nil
    }

    // MARK: - SRT

    private static func parseSRT(_ text: String, playResX: Double, playResY: Double) -> LocalParsedSubtitleDocument {
        var cues: [LocalParsedSubtitleCue] = []
        let blocks = text.components(separatedBy: "\n\n").flatMap { block -> [String] in
            let trimmed = block.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return [] }
            // Some files use single newlines between cues with index lines; split on timing lines if needed.
            return [block]
        }
        var index = 0
        for block in blocks {
            let lines = block.components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard lines.count >= 2 else { continue }
            var timingIndex = 0
            if parseTimestampLine(lines[0]) == nil { timingIndex = 1 }
            guard timingIndex < lines.count, let (start, end) = parseTimestampLine(lines[timingIndex]) else { continue }
            let body = lines[(timingIndex + 1)...].joined(separator: "\n")
            guard !body.isEmpty else { continue }
            let attrs = parseHTMLMarkup(body, base: StyledText())
            guard !attrs.runs.isEmpty else { continue }
            let overlay = LocalOverlayCue(
                id: "srt-\(index)",
                plainText: attrs.plainText,
                runs: attrs.runs,
                alignment: 2,
                position: nil,
                image: nil,
                imagePosition: .zero,
                imageCanvas: .zero
            )
            cues.append(LocalParsedSubtitleCue(id: index, start: start, end: end, overlay: overlay))
            index += 1
        }
        cues.sort { $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start }
        return LocalParsedSubtitleDocument(cues: cues, playResX: playResX, playResY: playResY)
    }

    // MARK: - WebVTT

    private static func parseVTT(_ text: String) -> LocalParsedSubtitleDocument {
        var cues: [LocalParsedSubtitleCue] = []
        let blocks = text.components(separatedBy: "\n\n")
        var index = 0
        for raw in blocks {
            let lines = raw.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let timingLineIdx = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            guard let (start, end) = parseTimestampLine(lines[timingLineIdx]) else { continue }
            let timingLine = lines[timingLineIdx].lowercased()
            var alignment = 2
            if timingLine.contains("align:left") { alignment = 1 }
            else if timingLine.contains("align:right") { alignment = 3 }
            let body = lines[(timingLineIdx + 1)...].filter { !$0.isEmpty }.joined(separator: "\n")
            guard !body.isEmpty else { continue }
            let attrs = parseHTMLMarkup(body, base: StyledText())
            guard !attrs.runs.isEmpty else { continue }
            let overlay = LocalOverlayCue(
                id: "vtt-\(index)", plainText: attrs.plainText, runs: attrs.runs,
                alignment: alignment, position: nil, image: nil,
                imagePosition: .zero, imageCanvas: .zero
            )
            cues.append(LocalParsedSubtitleCue(id: index, start: start, end: end, overlay: overlay))
            index += 1
        }
        cues.sort { $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start }
        return LocalParsedSubtitleDocument(cues: cues, playResX: 384, playResY: 288)
    }

    // MARK: - ASS / SSA

    private struct ASSStyle {
        var fontName: String?
        var fontSize: Int?
        var primaryColor: (UInt8, UInt8, UInt8)?
        var bold = false
        var italic = false
        var underline = false
        var strikeOut = false
        var alignment = 2
    }

    private struct ASSFormat {
        var fields: [String]
        var index: [String: Int]
        init(fields: [String]) {
            self.fields = fields
            var map: [String: Int] = [:]
            for (i, f) in fields.enumerated() { map[f.lowercased()] = i }
            index = map
        }
        func idx(_ name: String) -> Int? { index[name.lowercased()] }
    }

    private static func parseASS(_ text: String) -> LocalParsedSubtitleDocument {
        var playResX: Double = 384
        var playResY: Double = 288
        var styles: [String: ASSStyle] = [:]
        var cues: [LocalParsedSubtitleCue] = []
        var section = ""
        var styleFormat: ASSFormat?
        var eventFormat: ASSFormat?

        for rawLine in text.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix(";") { continue }
            if line.hasPrefix("[") && line.hasSuffix("]") {
                section = line.lowercased()
                continue
            }
            if section.contains("script info") {
                let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                guard parts.count == 2 else { continue }
                if parts[0].lowercased() == "playresx", let v = Double(parts[1]), v > 0 { playResX = v }
                if parts[0].lowercased() == "playresy", let v = Double(parts[1]), v > 0 { playResY = v }
                continue
            }
            if section.contains("[v4") || section.contains("[v4+ styles]") || section.contains("stylesheet") {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let kind = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let rest = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if kind == "format" {
                    styleFormat = ASSFormat(fields: rest.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) })
                } else if kind == "style" {
                    let fields = rest.split(separator: ",", maxSplits: 64, omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
                    let fmt = styleFormat ?? ASSFormat(fields: ["name", "fontname", "fontsize", "primarycolour", "secondarycolour", "outlinecolour", "backcolour", "bold", "italic", "underline", "strikeout", "scalex", "scaley", "spacing", "angle", "borderstyle", "outline", "shadow", "alignment", "marginl", "marginr", "marginv", "encoding"])
                    func val(_ key: String) -> String? {
                        guard let i = fmt.idx(key), fields.indices.contains(i) else { return nil }
                        return fields[i]
                    }
                    var st = ASSStyle()
                    if let fn = val("fontname"), !fn.isEmpty { st.fontName = fn }
                    if let fs = val("fontsize"), let v = Double(fs), v > 0 { st.fontSize = Int(v.rounded()) }
                    if let c = val("primarycolour") { st.primaryColor = parseASSColor(c) }
                    if let b = val("bold"), let v = Int(b) { st.bold = v != 0 }
                    if let it = val("italic"), let v = Int(it) { st.italic = v != 0 }
                    if let u = val("underline"), let v = Int(u) { st.underline = v != 0 }
                    if let s = val("strikeout"), let v = Int(s) { st.strikeOut = v != 0 }
                    if let a = val("alignment"), let v = Int(a) { st.alignment = v }
                    styles[(val("name") ?? "Default").lowercased()] = st
                    if styles["default"] == nil { styles["default"] = st }
                }
                continue
            }
            if section.contains("[events]") {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let kind = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let rest = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if kind == "format" {
                    eventFormat = ASSFormat(fields: rest.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) })
                    continue
                }
                guard kind == "dialogue" else { continue }
                let fmt = eventFormat ?? ASSFormat(fields: ["layer", "start", "end", "style", "name", "marginl", "marginr", "marginv", "effect", "text"])
                let parts = rest.split(separator: ",", maxSplits: max(0, (fmt.fields.count - 1)), omittingEmptySubsequences: false).map { String($0) }
                func field(_ name: String) -> String? {
                    guard let i = fmt.idx(name), parts.indices.contains(i) else { return nil }
                    return parts[i].trimmingCharacters(in: .whitespaces)
                }
                guard let startStr = field("start"), let endStr = field("end"),
                      let start = parseASSTime(startStr), let end = parseASSTime(endStr),
                      end > start, let rawText = field("text") ?? (parts.last.map { String($0) }) else { continue }
                let style = styles[(field("style") ?? "Default").lowercased()] ?? styles["default"] ?? ASSStyle()
                let parsed = parseASSText(rawText, style: style, playResX: playResX, playResY: playResY)
                guard !parsed.text.isEmpty else { continue }
                let overlay = LocalOverlayCue(
                    id: "ass-\(cues.count)",
                    plainText: parsed.text,
                    runs: parsed.runs,
                    alignment: parsed.alignment,
                    position: parsed.position,
                    image: nil,
                    imagePosition: .zero,
                    imageCanvas: .zero
                )
                cues.append(LocalParsedSubtitleCue(id: cues.count, start: start, end: end, overlay: overlay))
            }
        }
        cues.sort { $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start }
        return LocalParsedSubtitleDocument(cues: cues, playResX: playResX, playResY: playResY)
    }

    private static func parseASSTime(_ value: String) -> Double? {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        let parts = trimmed.split(separator: ":")
        guard parts.count == 3, let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2]) else { return nil }
        return h * 3600 + m * 60 + s
    }

    private static func parseASSColor(_ raw: String) -> (UInt8, UInt8, UInt8)? {
        var hex = raw.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "&H", with: "")
            .replacingOccurrences(of: "&h", with: "")
            .replacingOccurrences(of: "&", with: "")
            .replacingOccurrences(of: "H", with: "")
            .replacingOccurrences(of: "h", with: "")
            .trimmingCharacters(in: .whitespaces)
        if hex.count > 6 { hex = String(hex.suffix(6)) }
        if hex.count < 6 { hex = String(repeating: "0", count: 6 - hex.count) + hex }
        guard let value = UInt32(hex, radix: 16) else { return nil }
        let b = UInt8((value >> 16) & 0xFF)
        let g = UInt8((value >> 8) & 0xFF)
        let r = UInt8(value & 0xFF)
        return (r, g, b)
    }

    private struct ASSParseResult {
        var text: String
        var runs: [LocalSubtitleRun]
        var alignment: Int
        var position: CGPoint?
    }

    private static func parseASSText(_ raw: String, style: ASSStyle, playResX: Double, playResY: Double) -> ASSParseResult {
        var state = StyledText(
            bold: style.bold, italic: style.italic, underline: style.underline,
            strike: style.strikeOut, color: style.primaryColor,
            fontName: style.fontName, fontSize: style.fontSize
        )
        let baseState = state
        var alignment = style.alignment
        var position: CGPoint?
        var runs: [LocalSubtitleRun] = []
        var currentText = ""
        var buffer = ""
        var plain = ""

        func flushBuffer() {
            guard !buffer.isEmpty else { return }
            currentText += buffer
            plain += buffer
            runs.append(LocalSubtitleRun(
                text: buffer,
                red: state.color?.0, green: state.color?.1, blue: state.color?.2,
                isBold: state.bold, isItalic: state.italic,
                isUnderlined: state.underline, isStruckThrough: state.strike,
                fontName: state.fontName, fontSize: state.fontSize
            ))
            buffer = ""
        }

        func applyTag(_ tag: String) {
            let t = tag.trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty else { return }
            if t.hasPrefix("an"), let v = Int(t.dropFirst(2)), (1...9).contains(v) {
                alignment = v
                return
            }
            if t.hasPrefix("pos("), t.hasSuffix(")") {
                let inner = t.dropFirst(4).dropLast()
                let parts = inner.split(separator: ",")
                if parts.count == 2, let x = Double(parts[0].trimmingCharacters(in: .whitespaces)),
                   let y = Double(parts[1].trimmingCharacters(in: .whitespaces)),
                   playResX > 1, playResY > 1 {
                    position = CGPoint(x: min(1, max(0, x / playResX)), y: min(1, max(0, y / playResY)))
                }
                return
            }
            if t.hasPrefix("move(") { return }
            if t == "r" {
                state = baseState
                alignment = style.alignment
                return
            }
            if t.hasPrefix("r") && t.count > 1, styles_containsStyle(t) {
                // Style reference not available inside helper; reset only.
                state = baseState
                return
            }
            var name = ""
            var value = ""
            var i = t.startIndex
            if i < t.endIndex {
                name.append(t[i])
                i = t.index(after: i)
            }
            while i < t.endIndex, t[i].isLetter {
                name.append(t[i])
                i = t.index(after: i)
            }
            value = String(t[i...]).trimmingCharacters(in: .whitespaces)
            switch name {
            case "b": state.bold = value != "0"
            case "i": state.italic = value != "0"
            case "u": state.underline = value != "0"
            case "s": state.strike = value != "0"
            case "fs": if let v = Int(value), v > 0 { state.fontSize = v }
            case "fn": if !value.isEmpty { state.fontName = value }
            case "c", "1c": state.color = parseASSColor(value)
            default: break
            }
        }
        // Style reference reset helper uses external `styles` not captured; simplify by returning false.
        func styles_containsStyle(_ value: String) -> Bool { false }

        let chars = Array(raw)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "{" {
                flushBuffer()
                var j = i + 1
                var tagBuf = ""
                while j < chars.count, chars[j] != "}" {
                    if chars[j] == "\\" {
                        if !tagBuf.isEmpty { applyTag(tagBuf); tagBuf = "" }
                    } else {
                        tagBuf.append(chars[j])
                    }
                    j += 1
                }
                if !tagBuf.isEmpty { applyTag(tagBuf) }
                i = (j < chars.count) ? j + 1 : j
                continue
            }
            if c == "\\" && i + 1 < chars.count {
                let next = chars[i + 1]
                if next == "N" || next == "n" {
                    flushBuffer()
                    currentText += "\n"
                    plain += "\n"
                    i += 2
                    continue
                } else if next == "h" {
                    buffer.append(" ")
                    i += 2
                    continue
                }
            }
            buffer.append(c)
            i += 1
        }
        flushBuffer()
        let trimmed = plain.trimmingCharacters(in: .whitespacesAndNewlines)
        return ASSParseResult(text: trimmed, runs: runs, alignment: alignment, position: position)
    }

    // MARK: - HTML-ish inline tags (SRT / VTT)

    private struct StyledText {
        var bold = false
        var italic = false
        var underline = false
        var strike = false
        var color: (UInt8, UInt8, UInt8)?
        var fontName: String?
        var fontSize: Int?
        var runs: [LocalSubtitleRun] = []
        var plainText = ""
        var plainBuffer = ""
    }

    private static func parseHTMLMarkup(_ input: String, base: StyledText) -> (runs: [LocalSubtitleRun], plainText: String) {
        var state = base
        state.runs = []
        state.plainText = ""
        var runs: [LocalSubtitleRun] = []
        var plain = ""
        var buffer = ""
        var tagStack: [String] = []

        func flush() {
            guard !buffer.isEmpty else { return }
            runs.append(LocalSubtitleRun(
                text: buffer,
                red: state.color?.0, green: state.color?.1, blue: state.color?.2,
                isBold: state.bold, isItalic: state.italic,
                isUnderlined: state.underline, isStruckThrough: state.strike,
                fontName: state.fontName, fontSize: state.fontSize
            ))
            plain += buffer
            buffer = ""
        }

        let chars = Array(input)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "<" {
                if let close = chars[i...].firstIndex(of: ">") {
                    let rawTag = String(chars[(i + 1)..<close]).trimmingCharacters(in: .whitespaces)
                    let lower = rawTag.lowercased()
                    if lower.hasPrefix("br") {
                        flush()
                        plain += "\n"
                    } else if lower.hasPrefix("/") {
                        let name = String(lower.dropFirst()).trimmingCharacters(in: .whitespaces)
                        if name == "b" { state.bold = false }
                        else if name == "i" { state.italic = false }
                        else if name == "u" { state.underline = false }
                        else if name == "s" { state.strike = false }
                        else if name == "font" { state.color = nil }
                        if let idx = tagStack.lastIndex(of: name) { tagStack.remove(at: idx) }
                    } else {
                        let parts = lower.split(separator: " ", maxSplits: 1).map(String.init)
                        let name = parts.first ?? ""
                        if name == "b" { flush(); state.bold = true }
                        else if name == "i" { flush(); state.italic = true }
                        else if name == "u" { flush(); state.underline = true }
                        else if name == "s" { flush(); state.strike = true }
                        else if name == "font" {
                            flush()
                            if let attr = parts.dropFirst().first, let color = parseHTMLColor(attr) { state.color = color }
                        }
                        tagStack.append(name)
                    }
                    i = close + 1
                    continue
                }
            }
            if c == "&" {
                if let semi = chars[i...].firstIndex(of: ";"), semi - i <= 8 {
                    let entity = String(chars[(i + 1)..<semi])
                    switch entity {
                    case "nbsp": buffer.append(" ")
                    case "amp": buffer.append("&")
                    case "lt": buffer.append("<")
                    case "gt": buffer.append(">")
                    case "quot": buffer.append("\"")
                    default: buffer.append("&" + entity + ";")
                    }
                    i = semi + 1
                    continue
                }
            }
            buffer.append(c)
            i += 1
        }
        flush()
        return (runs, plain.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func parseHTMLColor(_ attr: String) -> (UInt8, UInt8, UInt8)? {
        let lower = attr.lowercased()
        guard let colorIdx = lower.range(of: "color") else { return nil }
        let rest = lower[colorIdx.upperBound...]
        guard let eq = rest.firstIndex(of: "=") else { return nil }
        var value = rest[rest.index(after: eq)...].trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
        value = value.trimmingCharacters(in: CharacterSet(charactersIn: ">\"' "))
        if value.hasPrefix("#") { value.removeFirst() }
        if value.count == 3 { value = value.map { "\($0)\($0)" }.joined() }
        if value.count == 6, let v = UInt32(value, radix: 16) {
            return (UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF))
        }
        switch value {
        case "white": return (255, 255, 255)
        case "yellow": return (255, 255, 0)
        case "red": return (255, 0, 0)
        case "green": return (0, 255, 0)
        case "blue": return (0, 0, 255)
        case "cyan": return (0, 255, 255)
        case "magenta": return (255, 0, 255)
        case "black": return (0, 0, 0)
        default: return nil
        }
    }

    // MARK: - Timestamp

    private static func parseTimestampLine(_ line: String) -> (Double, Double)? {
        let parts = line.components(separatedBy: "-->")
        guard parts.count >= 2 else { return nil }
        let left = parts[0].trimmingCharacters(in: .whitespaces)
        let rightRaw = parts[1].trimmingCharacters(in: .whitespaces)
        let right = rightRaw.split(separator: " ").first.map(String.init) ?? rightRaw
        guard let start = parseTimestamp(left), let end = parseTimestamp(right), end > start else { return nil }
        return (start, end)
    }

    private static func parseTimestamp(_ text: String) -> Double? {
        let cleaned = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        let parts = cleaned.split(separator: ":")
        var seconds = 0.0
        if parts.count == 3 {
            guard let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2]) else { return nil }
            seconds = h * 3600 + m * 60 + s
        } else if parts.count == 2 {
            guard let m = Double(parts[0]), let s = Double(parts[1]) else { return nil }
            seconds = m * 60 + s
        } else {
            return nil
        }
        return seconds.isFinite ? seconds : nil
    }
}

private enum MediaFileSupportSubtitleTag {
    static func describe(url: URL) -> String {
        // Keep label logic independent from the host app's MediaFileSupport.
        let stem = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension.uppercased()
        return ext.isEmpty ? stem : "\(stem) · \(ext)"
    }
}