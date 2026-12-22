import Foundation
import Observation
import SwiftUI

// MARK: - 网址收藏

struct LinkBookmark: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    var name: String
    var url: String
    var addedAt: Date

    init(id: UUID = UUID(), name: String, url: String, addedAt: Date = Date()) {
        self.id = id
        self.name = name
        self.url = url
        self.addedAt = addedAt
    }

    var host: String {
        URL(string: url)?.host ?? url
    }
}

@MainActor
@Observable
final class LinkBookmarkStore {
    static let shared = LinkBookmarkStore()

    private(set) var items: [LinkBookmark] = []
    nonisolated static let storageKey = "MediaKit.Link.Bookmarks"

    init() { load() }

    func contains(_ url: String) -> Bool {
        items.contains { $0.url == url }
    }

    func add(name: String, url: String) {
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else { return }
        guard !items.contains(where: { $0.url == trimmedURL }) else { return }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let display = trimmedName.isEmpty ? (URL(string: trimmedURL)?.host ?? trimmedURL) : trimmedName
        items.insert(LinkBookmark(name: display, url: trimmedURL), at: 0)
        save()
    }

    func remove(_ item: LinkBookmark) {
        items.removeAll { $0.id == item.id }
        save()
    }

    func rename(_ item: LinkBookmark, to name: String) {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        items[index].name = trimmed.isEmpty ? item.host : trimmed
        save()
    }

    func remove(url: String) {
        items.removeAll { $0.url == url }
        save()
    }

    /// 导入备份里的收藏，按链接去重，已存在的不覆盖。返回新增条数。
    @discardableResult
    func merge(imported: [LinkBookmark]) -> Int {
        guard !imported.isEmpty else { return 0 }
        var added = 0
        for item in imported.reversed() {
            let trimmedURL = item.url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedURL.isEmpty, !items.contains(where: { $0.url == trimmedURL }) else { continue }
            items.insert(LinkBookmark(name: item.name, url: trimmedURL, addedAt: item.addedAt), at: 0)
            added += 1
        }
        if added > 0 { save() }
        return added
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: Self.storageKey),
              let decoded = try? JSONDecoder().decode([LinkBookmark].self, from: data) else { return }
        items = decoded
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(items) else { return }
        UserDefaults.standard.set(data, forKey: Self.storageKey)
    }
}

// MARK: - 下载日志

enum DownloadLog {
    private static let queue = DispatchQueue(label: "MediaKit.DownloadLog", qos: .utility)

    static var file: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("日志", isDirectory: true)
            .appendingPathComponent("download.log")
    }

    enum Source: String, CaseIterable, Sendable {
        case github = "GitHub"
        case extraction = "提取"
        case playback = "播放"
        case download = "下载"
    }

    static func write(_ text: String, source: Source = .github, issue: Bool = false) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let message = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        let line = "[\(stamp)] [\(source.rawValue)] [\(issue ? "!" : "i")] \(message)\n"
        let target = file
        queue.async {
            let fm = FileManager.default
            try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let attributes = try? fm.attributesOfItem(atPath: target.path),
               let size = (attributes[.size] as? NSNumber)?.intValue, size > 2_000_000 {
                try? fm.removeItem(at: target)
            }
            if let handle = try? FileHandle(forWritingTo: target) {
                handle.seekToEndOfFile()
                try? handle.write(contentsOf: Data(line.utf8))
                try? handle.close()
            } else {
                try? Data(line.utf8).write(to: target)
            }
        }
    }

    struct Snapshot: Equatable, Sendable {
        var entries: [Entry] = []
        var fileSize: UInt64 = 0
        var hasEarlierBytes = false
    }

    struct Entry: Identifiable, Equatable, Sendable {
        let id: UInt64
        let original: String
        let timestamp: Date?
        let message: String
        let source: Source
        let isIssue: Bool
    }

    static func tail(bytes: Int) -> Snapshot {
        queue.sync {
            guard let handle = try? FileHandle(forReadingFrom: file) else { return Snapshot() }
            defer { try? handle.close() }
            do {
                let size = try handle.seekToEnd()
                let limit = UInt64(max(0, bytes))
                let start = size > limit ? size - limit : 0
                let from = start > 0 ? start - 1 : 0
                try handle.seek(toOffset: from)
                let data = try handle.readToEnd() ?? Data()
                let newline: UInt8 = 10
                var lines = data.split(separator: newline, omittingEmptySubsequences: false)[...]
                var offset = from
                if start > 0, let first = lines.first {
                    offset += UInt64(first.count) + 1
                    lines = lines.dropFirst()
                }
                let dateFormat = ISO8601DateFormatter()
                let issueTerms = ["失败", "不符", "错误", "超时", "中断", "未发送数据", "无法",
                                  "timed out", "error", "failed", "HTTP 4", "HTTP 5"]
                let entries: [Entry] = lines.compactMap { line in
                    let id = offset
                    offset += UInt64(line.count) + 1
                    guard !line.isEmpty else { return nil }
                    let raw = String(decoding: line, as: UTF8.self)
                    let timestamp: Date?
                    var message: String
                    if raw.first == "[", let end = raw.firstIndex(of: "]") {
                        timestamp = dateFormat.date(from: String(raw[raw.index(after: raw.startIndex)..<end]))
                        message = String(raw[raw.index(after: end)...]).trimmingCharacters(in: .whitespaces)
                    } else {
                        timestamp = nil
                        message = raw
                    }
                    var source: Source = .github
                    var isIssue = issueTerms.contains { message.localizedCaseInsensitiveContains($0) }
                    if let entrySource = Source.allCases.first(where: { message.hasPrefix("[\($0.rawValue)] ") }) {
                        source = entrySource
                        message.removeFirst(entrySource.rawValue.count + 3)
                        isIssue = message.hasPrefix("[!] ")
                        if isIssue || message.hasPrefix("[i] ") { message.removeFirst(4) }
                    }
                    return Entry(id: id, original: raw, timestamp: timestamp, message: message,
                                 source: source, isIssue: isIssue)
                }
                return Snapshot(entries: entries, fileSize: size, hasEarlierBytes: start > 0)
            } catch {
                return Snapshot()
            }
        }
    }

    static func clear() {
        queue.sync { try? FileManager.default.removeItem(at: file) }
    }
}

struct BookmarkSheet: View {
    let store: LinkBookmarkStore
    let onPick: (String) -> Void
    let onParse: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var adding = false
    @State private var draftName = ""
    @State private var draftURL = ""
    @State private var renaming: LinkBookmark?
    @State private var renameText = ""

    var body: some View {
        NavigationStack {
            List {
                if store.items.isEmpty {
                    ContentUnavailableView("还没有收藏的链接",
                                           systemImage: "bookmark",
                                           description: Text("可以手动添加，或在浏览器里收藏当前页面。"))
                        .listRowSeparator(.hidden)
                }
                ForEach(store.items) { item in
                    Button {
                        onPick(item.url)
                        dismiss()
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.name)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Palette.ink)
                                .lineLimit(1)
                            Text(item.url)
                                .font(.caption)
                                .foregroundStyle(Palette.muted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            store.remove(item)
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                    .contextMenu {
                        Button {
                            onParse(item.url)
                            dismiss()
                        } label: {
                            Label("解析 M3U8", systemImage: "arrow.down.to.line")
                        }
                        Button {
                            renameText = item.name
                            renaming = item
                        } label: {
                            Label("重命名", systemImage: "pencil")
                        }
                        Button(role: .destructive) {
                            store.remove(item)
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("收藏的链接")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("添加", systemImage: "plus") {
                        draftName = ""
                        draftURL = ""
                        adding = true
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .alert("添加链接", isPresented: $adding) {
                TextField("名称（可留空）", text: $draftName)
                TextField("https://…", text: $draftURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("保存") { store.add(name: draftName, url: draftURL) }
                Button("取消", role: .cancel) {}
            }
            .alert("重命名", isPresented: Binding(get: { renaming != nil },
                                                set: { if !$0 { renaming = nil } })) {
                TextField("名称", text: $renameText)
                Button("保存") {
                    if let item = renaming { store.rename(item, to: renameText) }
                    renaming = nil
                }
                Button("取消", role: .cancel) { renaming = nil }
            }
        }
    }
}
