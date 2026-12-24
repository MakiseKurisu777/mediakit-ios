import Foundation
import Darwin
import AetherEngine

public enum LocalEngineDiagnostics {
    private static let lock = NSLock()
    private static var lines: [String] = []
    private static var installed = false
    private static let maxLines = 1500

    public static func install() {
        lock.lock()
        if installed { lock.unlock(); return }
        installed = true
        lock.unlock()
        EngineLog.handler = { line in
            LocalEngineDiagnostics.append(line)
        }
    }

    private static func append(_ line: String) {
        lock.lock()
        lines.append(line)
        if lines.count > maxLines { lines.removeFirst(lines.count - maxLines) }
        lock.unlock()
    }

    public static func allLines() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return lines
    }

    public static func clear() {
        lock.lock()
        lines.removeAll()
        lock.unlock()
    }

    /// The exact `[FFmpeg] libavcodec X.Y.Z, ...` verdict emitted by AetherEngine's FFmpegRuntimeCheck.
    public static func ffmpegVerdictLine() -> String {
        lock.lock(); defer { lock.unlock() }
        return lines.last(where: { $0.hasPrefix("[FFmpeg] libavcodec ") || $0.hasPrefix("[FFmpeg] ERROR") }) ?? ""
    }

    public static func isFFmpegVerdictHealthy() -> Bool {
        let verdict = ffmpegVerdictLine()
        let pattern = #"^\[FFmpeg\] libavcodec \d+\.\d+\.\d+, libavformat \d+\.\d+\.\d+, libavutil \d+\.\d+\.\d+, libswresample \d+\.\d+\.\d+$"#
        return verdict.range(of: pattern, options: .regularExpression) != nil
    }

    /// Direct `dladdr` witness on global symbol resolution, proving main executable's static FFmpeg
    /// does not hijack symbols away from `AetherLib*` images.
    public static func symbolImageReport() -> (healthy: Bool, detail: String) {
        let symbols = [
            ("avformat_open_input", "AetherLib"),
            ("avcodec_open2", "AetherLib"),
            ("avutil_version", "AetherLib"),
            ("swresample_version", "AetherLib")
        ]
        var parts: [String] = []
        var allOK = true
        for (name, expectedPrefix) in symbols {
            guard let ptr = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else {
                parts.append("\(name):missing")
                allOK = false
                continue
            }
            var info = Dl_info()
            if dladdr(ptr, &info) != 0, let cname = info.dli_fname {
                let image = URL(fileURLWithPath: String(cString: cname)).lastPathComponent
                let ok = image.hasPrefix(expectedPrefix)
                if !ok { allOK = false }
                parts.append("\(name)->\(image)")
            } else {
                parts.append("\(name):dladdr-failed")
                allOK = false
            }
        }
        return (allOK, parts.joined(separator: ", "))
    }
}
