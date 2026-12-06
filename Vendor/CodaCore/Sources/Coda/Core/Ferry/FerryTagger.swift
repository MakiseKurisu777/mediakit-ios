import AVFoundation
import Foundation

/// 音频文件内嵌标签写入器。
///
/// 网易云云盘对未匹配曲库的歌曲只读文件内嵌标签：封面取 ID3 `APIC` / FLAC
/// `PICTURE` / MP4 `covr`，歌词取 `USLT` / `UNSYNCEDLYRICS` / `©lyr`。
/// 只靠上传接口传歌名歌手专辑不会带来封面和歌词，所以上传前必须写进文件。
enum FerryTagger {
    struct Metadata {
        var title: String
        var artist: String
        var album: String
        var lyrics: String?
        var cover: Data?
    }

    enum Format {
        case mp3, flac, m4a, unsupported
    }

    enum TagError: LocalizedError {
        case unreadable
        case writeFailed(String)

        var errorDescription: String? {
            switch self {
            case .unreadable: return "音频文件无法读取"
            case .writeFailed(let reason): return "写入标签失败（\(reason)）"
            }
        }
    }

    /// 探测容器类型，只看魔数，不信扩展名。
    static func format(of data: Data) -> Format {
        guard data.count > 12 else { return .unsupported }
        if data[0] == 0x49, data[1] == 0x44, data[2] == 0x33 { return .mp3 }          // "ID3"
        if data[0] == 0xFF, data[1] & 0xE0 == 0xE0 { return .mp3 }                    // MPEG frame sync
        if data[0] == 0x66, data[1] == 0x4C, data[2] == 0x61, data[3] == 0x43 { return .flac } // "fLaC"
        if data[4] == 0x66, data[5] == 0x74, data[6] == 0x79, data[7] == 0x70 { return .m4a }  // "ftyp"
        return .unsupported
    }

    /// 就地改写标签，返回写入结果说明；失败时抛出，调用方决定是否继续上传。
    @discardableResult
    static func write(_ metadata: Metadata, to url: URL) async throws -> String {
        guard let data = try? Data(contentsOf: url) else { throw TagError.unreadable }
        switch format(of: data) {
        case .mp3:
            let tag = try mp3Tag(metadata)
            var audio = stripID3v2(data)
            audio = stripID3v1(audio)
            var out = Data()
            out.append(tag)
            out.append(audio)
            try write(out, to: url)
            return "MP3 · ID3v2.3\(metadata.cover == nil ? "" : " · 含封面")\(metadata.lyrics == nil ? "" : " · 含歌词")"
        case .flac:
            let out = try flacTagged(data, metadata: metadata)
            try write(out, to: url)
            return "FLAC · Vorbis\(metadata.cover == nil ? "" : " · 含封面")\(metadata.lyrics == nil ? "" : " · 含歌词")"
        case .m4a:
            let ok = await writeM4A(metadata, to: url)
            guard ok else { throw TagError.writeFailed("MP4 重封装失败") }
            return "M4A · iTunes 标签\(metadata.cover == nil ? "" : " · 含封面")\(metadata.lyrics == nil ? "" : " · 含歌词")"
        case .unsupported:
            throw TagError.writeFailed("不认识的音频格式")
        }
    }

    private static func write(_ data: Data, to url: URL) throws {
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            throw TagError.writeFailed(error.localizedDescription)
        }
    }

    // MARK: - MP3 / ID3v2.3

    private static func stripID3v2(_ data: Data) -> Data {
        guard data.count > 10, data[0] == 0x49, data[1] == 0x44, data[2] == 0x33 else { return data }
        let size = Int(data[6] & 0x7F) << 21 | Int(data[7] & 0x7F) << 14
            | Int(data[8] & 0x7F) << 7 | Int(data[9] & 0x7F)
        let footer = (data[5] & 0x10) != 0 ? 10 : 0
        let total = 10 + size + footer
        guard total < data.count else { return data }
        return data.subdata(in: total..<data.count)
    }

    private static func stripID3v1(_ data: Data) -> Data {
        guard data.count > 128 else { return data }
        let tail = data.subdata(in: data.count - 128..<data.count)
        guard tail[0] == 0x54, tail[1] == 0x41, tail[2] == 0x47 else { return data } // "TAG"
        return data.subdata(in: 0..<(data.count - 128))
    }

    private static func utf16(_ text: String) -> Data {
        var out = Data([0xFF, 0xFE])
        out.append(text.data(using: .utf16LittleEndian) ?? Data())
        return out
    }

    private static func frame(_ id: String, _ payload: Data) -> Data {
        var out = Data(id.utf8)
        let size = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: size) { out.append(contentsOf: $0) }
        out.append(contentsOf: [0x00, 0x00])
        out.append(payload)
        return out
    }

    private static func textFrame(_ id: String, _ value: String) -> Data {
        var payload = Data([0x01]) // UTF-16 with BOM
        payload.append(utf16(value))
        return frame(id, payload)
    }

    private static func mp3Tag(_ metadata: Metadata) throws -> Data {
        var frames = Data()
        frames.append(textFrame("TIT2", metadata.title))
        frames.append(textFrame("TPE1", metadata.artist))
        frames.append(textFrame("TALB", metadata.album))
        if let lyrics = metadata.lyrics, !lyrics.isEmpty {
            var payload = Data([0x01])
            payload.append(contentsOf: Array("chi".utf8))
            payload.append(utf16(""))            // content descriptor
            payload.append(contentsOf: [0x00, 0x00])
            payload.append(utf16(lyrics))
            frames.append(frame("USLT", payload))
        }
        if let cover = metadata.cover, cover.count > 512 {
            var payload = Data([0x01])
            payload.append(contentsOf: Array(imageMIME(cover).utf8))
            payload.append(0x00)
            payload.append(0x03)                 // front cover
            payload.append(utf16(""))
            payload.append(contentsOf: [0x00, 0x00])
            payload.append(cover)
            frames.append(frame("APIC", payload))
        }

        var tag = Data([0x49, 0x44, 0x33, 0x03, 0x00, 0x00])
        let size = frames.count
        tag.append(contentsOf: [
            UInt8((size >> 21) & 0x7F), UInt8((size >> 14) & 0x7F),
            UInt8((size >> 7) & 0x7F), UInt8(size & 0x7F)
        ])
        tag.append(frames)
        return tag
    }

    // MARK: - FLAC

    private static func flacTagged(_ data: Data, metadata: Metadata) throws -> Data {
        guard data.count > 8, data[0] == 0x66, data[1] == 0x4C, data[2] == 0x61, data[3] == 0x43 else {
            throw TagError.writeFailed("不是 FLAC")
        }
        var blocks: [(UInt8, Data)] = []
        var offset = 4
        var sawLast = false
        while offset + 4 <= data.count {
            let header = data[offset]
            let isLast = (header & 0x80) != 0
            let type = header & 0x7F
            let length = Int(data[offset + 1]) << 16 | Int(data[offset + 2]) << 8 | Int(data[offset + 3])
            let start = offset + 4
            // Only defined block types, and only when the payload really fits:
            // a truncated or malformed header must not eat the audio frames.
            guard type <= 6, length > 0, start + length <= data.count else { break }
            if type != 4, type != 6 { blocks.append((type, data.subdata(in: start..<(start + length)))) }
            offset = start + length
            if isLast { sawLast = true; break }
        }
        guard sawLast, offset < data.count else { throw TagError.writeFailed("FLAC 元数据块不完整") }
        let audio = data.subdata(in: min(offset, data.count)..<data.count)

        let insertAt = min(1, blocks.count)
        blocks.insert((UInt8(4), vorbisComment(metadata)), at: insertAt)
        if let cover = metadata.cover, cover.count > 512 {
            blocks.insert((UInt8(6), pictureBlock(cover)), at: insertAt + 1)
        }

        var out = Data([0x66, 0x4C, 0x61, 0x43])
        for (index, block) in blocks.enumerated() {
            let isLast = index == blocks.count - 1
            out.append(block.0 | (isLast ? 0x80 : 0))
            let length = block.1.count
            out.append(contentsOf: [UInt8((length >> 16) & 0xFF), UInt8((length >> 8) & 0xFF), UInt8(length & 0xFF)])
            out.append(block.1)
        }
        out.append(audio)
        return out
    }

    private static func appendLE32(_ value: Int, to data: inout Data) {
        data.append(contentsOf: [
            UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF),
            UInt8((value >> 16) & 0xFF), UInt8((value >> 24) & 0xFF)
        ])
    }

    private static func appendBE32(_ value: Int, to data: inout Data) {
        data.append(contentsOf: [
            UInt8((value >> 24) & 0xFF), UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)
        ])
    }

    private static func vorbisComment(_ metadata: Metadata) -> Data {
        var out = Data()
        let vendor = Array("Ferry".utf8)
        appendLE32(vendor.count, to: &out)
        out.append(contentsOf: vendor)
        var entries = ["TITLE=\(metadata.title)", "ARTIST=\(metadata.artist)", "ALBUM=\(metadata.album)"]
        if let lyrics = metadata.lyrics, !lyrics.isEmpty {
            entries.append("UNSYNCEDLYRICS=\(lyrics)")
            entries.append("LYRICS=\(lyrics)")
        }
        appendLE32(entries.count, to: &out)
        for entry in entries {
            let bytes = Array(entry.utf8)
            appendLE32(bytes.count, to: &out)
            out.append(contentsOf: bytes)
        }
        return out
    }

    private static func pictureBlock(_ cover: Data) -> Data {
        var out = Data()
        appendBE32(3, to: &out)                       // front cover
        let mime = Array(imageMIME(cover).utf8)
        appendBE32(mime.count, to: &out)
        out.append(contentsOf: mime)
        appendBE32(0, to: &out)                       // empty description
        let size = imageSize(cover)
        appendBE32(size.width, to: &out)
        appendBE32(size.height, to: &out)
        appendBE32(24, to: &out)                      // colour depth
        appendBE32(0, to: &out)                       // indexed colours
        appendBE32(cover.count, to: &out)
        out.append(cover)
        return out
    }

    // MARK: - M4A

    /// MP4 容器用 AVAssetExportSession 直通重封装，只换元数据，不重编码。
    private static func writeM4A(_ metadata: Metadata, to url: URL) async -> Bool {
        let asset = AVURLAsset(url: url)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            return false
        }
        let output = url.deletingLastPathComponent()
            .appendingPathComponent("tagged-" + url.lastPathComponent)
        try? FileManager.default.removeItem(at: output)
        session.outputURL = output
        session.outputFileType = .m4a

        var items: [AVMutableMetadataItem] = []
        func add(_ identifier: String, _ value: (any NSCopying & NSObjectProtocol)?) {
            let item = AVMutableMetadataItem()
            item.identifier = AVMetadataIdentifier(rawValue: identifier)
            item.value = value
            items.append(item)
        }
        add("©nam", metadata.title as NSString)
        add("©ART", metadata.artist as NSString)
        add("©alb", metadata.album as NSString)
        if let lyrics = metadata.lyrics, !lyrics.isEmpty { add("©lyr", lyrics as NSString) }
        if let cover = metadata.cover, cover.count > 512 { add("covr", cover as NSData) }
        session.metadata = items

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously { continuation.resume() }
        }
        guard session.status == .completed, FileManager.default.fileExists(atPath: output.path) else {
            try? FileManager.default.removeItem(at: output)
            return false
        }
        do {
            try FileManager.default.removeItem(at: url)
            try FileManager.default.moveItem(at: output, to: url)
            return true
        } catch {
            try? FileManager.default.removeItem(at: output)
            return false
        }
    }

    // MARK: - Image helpers

    static func imageMIME(_ data: Data) -> String {
        if data.count > 8, data[0] == 0x89, data[1] == 0x50, data[2] == 0x4E, data[3] == 0x47 {
            return "image/png"
        }
        return "image/jpeg"
    }

    static func imageSize(_ data: Data) -> (width: Int, height: Int) {
        // PNG: IHDR width/height at byte 16.
        if data.count > 24, data[0] == 0x89, data[1] == 0x50 {
            let width = Int(data[16]) << 24 | Int(data[17]) << 16 | Int(data[18]) << 8 | Int(data[19])
            let height = Int(data[20]) << 24 | Int(data[21]) << 16 | Int(data[22]) << 8 | Int(data[23])
            return (width, height)
        }
        // JPEG: walk segments until a SOF marker.
        var index = 2
        while index + 9 < data.count {
            guard data[index] == 0xFF else { index += 1; continue }
            let marker = data[index + 1]
            if marker >= 0xC0, marker <= 0xCF, marker != 0xC4, marker != 0xC8, marker != 0xCC {
                let height = Int(data[index + 5]) << 8 | Int(data[index + 6])
                let width = Int(data[index + 7]) << 8 | Int(data[index + 8])
                return (width, height)
            }
            let length = Int(data[index + 2]) << 8 | Int(data[index + 3])
            guard length > 2 else { break }
            index += 2 + length
        }
        return (0, 0)
    }
}
