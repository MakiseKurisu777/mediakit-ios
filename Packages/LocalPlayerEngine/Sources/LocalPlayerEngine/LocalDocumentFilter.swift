import Foundation

enum LocalSubtitleImportFilter {
    static let allowed: Set<String> = ["srt", "ass", "ssa", "vtt", "sup"]

    static func valid(_ urls: [URL]) -> [URL] {
        urls.filter { allowed.contains($0.pathExtension.lowercased()) }
    }

    static func seconds(from text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.contains(":") {
            let parts = trimmed.split(separator: ":").map(String.init)
            guard (2...3).contains(parts.count), let nums = Optional(parts.compactMap { Double($0) }), nums.count == parts.count else { return nil }
            return nums.reduce(0) { $0 * 60 + $1 }
        }
        return Double(trimmed)
    }
}
