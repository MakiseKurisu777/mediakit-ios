import Foundation
import Observation

struct FavoriteRepo: Codable, Identifiable, Hashable, Sendable {
    let owner: String
    let repo: String
    var name: String
    var latestTag: String?
    var lastSeenTag: String?
    var checkedAt: Date?

    var id: String { "\(owner)/\(repo)" }
    var slug: String { "\(owner)/\(repo)" }
    var url: URL? { URL(string: "https://github.com/\(owner)/\(repo)") }

    var hasUpdate: Bool {
        guard let latestTag, let lastSeenTag else { return false }
        return latestTag != lastSeenTag
    }
}

@MainActor
@Observable
final class FavoritesStore {
    static let shared = FavoritesStore()

    private(set) var items: [FavoriteRepo] = []
    private(set) var checking = false
    nonisolated static let storageKey = "MediaKit.GitHub.Favorites"
    private let cacheWindow: TimeInterval = 600

    init() {
        load()
    }

    func contains(owner: String, repo: String) -> Bool {
        items.contains { $0.owner == owner && $0.repo == repo }
    }

    func add(owner: String, repo: String, name: String, tag: String?) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let display = trimmed.isEmpty ? repo : trimmed
        if let index = items.firstIndex(where: { $0.owner == owner && $0.repo == repo }) {
            items[index].name = display
            items[index].latestTag = tag ?? items[index].latestTag
            items[index].lastSeenTag = tag ?? items[index].lastSeenTag
            items[index].checkedAt = Date()
        } else {
            items.insert(FavoriteRepo(owner: owner, repo: repo, name: display,
                                      latestTag: tag, lastSeenTag: tag, checkedAt: Date()), at: 0)
        }
        save()
    }

    func remove(_ item: FavoriteRepo) {
        items.removeAll { $0.id == item.id }
        save()
    }

    func rename(_ item: FavoriteRepo, to name: String) {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        items[index].name = trimmed.isEmpty ? item.repo : trimmed
        save()
    }

    func markSeen(_ item: FavoriteRepo) {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[index].lastSeenTag = items[index].latestTag
        save()
    }

    /// 导入备份里的收藏，按 owner/repo 去重，已存在的不覆盖。返回新增条数。
    @discardableResult
    func merge(imported: [FavoriteRepo]) -> Int {
        guard !imported.isEmpty else { return 0 }
        var added = 0
        for item in imported.reversed() {
            guard !items.contains(where: { $0.owner == item.owner && $0.repo == item.repo }) else { continue }
            items.insert(item, at: 0)
            added += 1
        }
        if added > 0 { save() }
        return added
    }

    /// 并发检测每个收藏的最新 Release，10 分钟内不重复请求。
    func refresh(force: Bool = false) async {
        guard !checking, !items.isEmpty else { return }
        checking = true
        defer { checking = false }

        var pending: [(String, String)] = []
        for item in items {
            if !force, let checked = item.checkedAt, Date().timeIntervalSince(checked) < cacheWindow { continue }
            pending.append((item.owner, item.repo))
        }
        guard !pending.isEmpty else { return }

        var found: [String: String] = [:]
        await withTaskGroup(of: (String, String?).self) { group in
            for pair in pending {
                group.addTask {
                    let tag = try? await GitHubService.latestTag(owner: pair.0, repo: pair.1)
                    return ("\(pair.0)/\(pair.1)", tag)
                }
            }
            for await (slug, tag) in group {
                if let tag { found[slug] = tag }
            }
        }

        for index in items.indices {
            let key = items[index].slug
            if let tag = found[key] {
                items[index].latestTag = tag
                if items[index].lastSeenTag == nil { items[index].lastSeenTag = tag }
            }
            if pending.contains(where: { "\($0.0)/\($0.1)" == key }) {
                items[index].checkedAt = Date()
            }
        }
        save()
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: Self.storageKey),
              let decoded = try? JSONDecoder().decode([FavoriteRepo].self, from: data) else { return }
        items = decoded
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(items) else { return }
        UserDefaults.standard.set(data, forKey: Self.storageKey)
    }
}
