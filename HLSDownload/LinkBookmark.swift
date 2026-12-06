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
    static var file: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("日志", isDirectory: true)
            .appendingPathComponent("download.log")
    }

    static func write(_ text: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let line = "[\(stamp)] \(text)\n"
        let target = file
        DispatchQueue.global(qos: .utility).async {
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

    static func read() -> String {
        (try? String(contentsOf: file, encoding: .utf8)) ?? "暂无日志"
    }

    static func clear() {
        try? FileManager.default.removeItem(at: file)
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
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(Color.white)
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
