import Foundation
import Observation
import UIKit

// MARK: - 链接解析

struct GitHubLink: Equatable, Sendable {
    let owner: String
    let repo: String
    let tag: String?

    var title: String { "\(owner)/\(repo)" }
    var webURL: URL? { URL(string: "https://github.com/\(owner)/\(repo)") }

    static func parse(_ text: String) -> GitHubLink? {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        if let start = value.range(of: "http://", options: .caseInsensitive)?.lowerBound
            ?? value.range(of: "https://", options: .caseInsensitive)?.lowerBound {
            value = String(value[start...])
            if let end = value.firstIndex(where: { $0.isWhitespace }) {
                value = String(value[..<end])
            }
        } else if value.contains(" ") || value.contains("\n") {
            return nil
        } else {
            value = "https://" + value
        }
        guard let url = URL(string: value),
              let host = url.host?.lowercased(),
              host == "github.com" || host == "www.github.com" else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count >= 2 else { return nil }
        let owner = parts[0]
        var repo = parts[1]
        if repo.hasSuffix(".git") { repo.removeLast(4) }
        var tag: String?
        if parts.count >= 5, parts[2] == "releases", parts[3] == "tag" {
            tag = parts[4].removingPercentEncoding ?? parts[4]
        } else if parts.count >= 6, parts[2] == "releases", parts[3] == "download" {
            tag = parts[4].removingPercentEncoding ?? parts[4]
        }
        guard !owner.isEmpty, !repo.isEmpty else { return nil }
        return GitHubLink(owner: owner, repo: repo, tag: tag)
    }
}

// MARK: - 模型

struct GHAsset: Decodable, Hashable, Sendable {
    let name: String
    let size: Int64
    let browserDownloadURL: URL
    let digest: String?

    enum CodingKeys: String, CodingKey {
        case name, size, digest
        case browserDownloadURL = "browser_download_url"
    }
}

struct GHRelease: Decodable, Identifiable, Hashable, Sendable {
    let id: Int
    let tagName: String
    let name: String?
    let publishedAt: String?
    let prerelease: Bool?
    let assets: [GHAsset]

    var dateText: String? {
        guard let publishedAt, publishedAt.count >= 10 else { return nil }
        return String(publishedAt.prefix(10))
    }

    enum CodingKeys: String, CodingKey {
        case id, name, prerelease, assets
        case tagName = "tag_name"
        case publishedAt = "published_at"
    }
}

struct GHRepo: Decodable, Sendable {
    let fullName: String
    let description: String?
    let stargazersCount: Int
    let language: String?
    let pushedAt: String?
    let defaultBranch: String
    let htmlURL: URL

    var dateText: String? {
        guard let pushedAt, pushedAt.count >= 10 else { return nil }
        return String(pushedAt.prefix(10))
    }

    var starText: String {
        if stargazersCount >= 1000 {
            return String(format: "%.1fk", Double(stargazersCount) / 1000)
        }
        return "\(stargazersCount)"
    }

    enum CodingKeys: String, CodingKey {
        case description, language
        case fullName = "full_name"
        case stargazersCount = "stargazers_count"
        case pushedAt = "pushed_at"
        case defaultBranch = "default_branch"
        case htmlURL = "html_url"
    }
}

struct GHTag: Decodable, Sendable {
    let name: String
}

/// 可下载项，统一 Release 资产和源码包。
struct DownloadItem: Identifiable, Hashable, Sendable {
    let name: String
    let size: Int64
    let url: URL
    let digest: String?
    let isSource: Bool

    var id: String { name }
    var sizeText: String { ByteCountFormatter.string(fromByteCount: size, countStyle: .file) }

    var symbol: String {
        if isSource { return "chevron.left.forwardslash.chevron.right" }
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "ipa", "tipa", "apk", "dmg", "pkg", "zip", "tar", "gz", "7z", "rar", "xz", "bz2": return "shippingbox"
        case "dylib", "deb", "framework": return "puzzlepiece.extension"
        case "json", "txt", "md", "yml", "yaml", "plist": return "doc.text"
        case "png", "jpg", "jpeg", "heic", "webp": return "photo"
        case "mp4", "mov", "mkv": return "film"
        default: return "doc"
        }
    }

    var isIPA: Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return ext == "ipa" || ext == "tipa"
    }

    init(asset: GHAsset) {
        name = asset.name
        size = asset.size
        url = asset.browserDownloadURL
        digest = asset.digest
        isSource = false
    }

    init(source name: String, url: URL) {
        self.name = name
        self.size = 0
        self.url = url
        self.digest = nil
        self.isSource = true
    }
}

/// 一个版本（Release 或 Tag）。
struct GHVersion: Identifiable, Hashable, Sendable {
    let tag: String
    let title: String?
    let date: String?
    let prerelease: Bool
    let assets: [DownloadItem]

    var id: String { tag }

    var displayName: String {
        let trimmed = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? tag : trimmed
    }
}

enum GitHubError: LocalizedError {
    case invalidLink
    case notFound
    case rateLimited
    case empty
    case badResponse(Int)
    case network(String)

    var errorDescription: String? {
        switch self {
        case .invalidLink: "只支持 github.com 的仓库或 Releases 链接。"
        case .notFound: "找不到这个仓库，检查一下用户名和项目名。"
        case .rateLimited: "GitHub 接口请求太频繁，等几分钟再试。"
        case .empty: "这个仓库没有 Release，也没有可下载的标签。"
        case .badResponse(let code): "GitHub 返回 \(code)。"
        case .network(let message): "网络连接失败：\(message)"
        }
    }
}

// MARK: - 接口

enum GitHubService {
    // 前缀代理：https://<节点>/<原始 GitHub 地址>。节点会失效，探测不通过就跳过。
    static let apiMirrors = ["https://gh-proxy.com", "https://ghfile.geekertao.top"]
    static let downloadMirrors = [
        "https://ghfile.geekertao.top",
        "https://gh-proxy.com",
        "https://github.tbap.top",
        "https://ghfast.top",
    ]

    static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpMaximumConnectionsPerHost = 12
        return URLSession(configuration: config)
    }()

    static func repo(_ link: GitHubLink) async throws -> GHRepo {
        let path = "/repos/\(link.owner)/\(link.repo)"
        return try await first(urls: bases(path)) { try JSONDecoder().decode(GHRepo.self, from: $0) }
    }

    static func releases(_ link: GitHubLink) async throws -> [GHRelease] {
        let path = "/repos/\(link.owner)/\(link.repo)/releases?per_page=30"
        return try await first(urls: bases(path)) { try JSONDecoder().decode([GHRelease].self, from: $0) }
    }

    static func tags(_ link: GitHubLink) async throws -> [GHTag] {
        let path = "/repos/\(link.owner)/\(link.repo)/tags?per_page=50"
        return try await first(urls: bases(path)) { try JSONDecoder().decode([GHTag].self, from: $0) }
    }

    static func latestTag(owner: String, repo: String) async throws -> String {
        struct Latest: Decodable { let tagName: String
            enum CodingKeys: String, CodingKey { case tagName = "tag_name" }
        }
        let path = "/repos/\(owner)/\(repo)/releases/latest"
        let latest: Latest = try await first(urls: bases(path)) {
            try JSONDecoder().decode(Latest.self, from: $0)
        }
        return latest.tagName
    }

    static func readmeHTML(_ link: GitHubLink) async throws -> String {
        let path = "/repos/\(link.owner)/\(link.repo)/readme"
        var lastError: Error?
        return try await withThrowingTaskGroup(of: String.self) { group in
            for string in bases(path) {
                guard let url = URL(string: string) else { continue }
                group.addTask { try await fetchText(url) }
            }
            while true {
                do {
                    guard let value = try await group.next() else { break }
                    group.cancelAll()
                    return value
                } catch {
                    lastError = error
                }
            }
            throw lastError ?? GitHubError.network("没有可用的接口节点")
        }
    }

    private static func fetchText(_ url: URL) async throws -> String {
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github.html", forHTTPHeaderField: "Accept")
        request.setValue("MediaKit", forHTTPHeaderField: "User-Agent")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw GitHubError.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw GitHubError.network("无效响应") }
        guard http.statusCode == 200 else {
            if http.statusCode == 404 { throw GitHubError.notFound }
            throw GitHubError.badResponse(http.statusCode)
        }
        return String(data: data, encoding: .utf8) ?? ""
    }

    private static func bases(_ path: String) -> [String] {
        ["https://api.github.com" + path]
            + apiMirrors.map { $0 + "https://api.github.com" + path }
    }

    private static func first<T>(urls: [String], decode: @escaping (Data) throws -> T) async throws -> T {
        var lastError: Error?
        return try await withThrowingTaskGroup(of: T.self) { group in
            for string in urls {
                guard let url = URL(string: string) else { continue }
                group.addTask { try await fetch(url, decode: decode) }
            }
            while true {
                do {
                    guard let value = try await group.next() else { break }
                    group.cancelAll()
                    return value
                } catch {
                    lastError = error
                }
            }
            group.cancelAll()
            throw lastError ?? GitHubError.network("没有可用的接口节点")
        }
    }

    private static func fetch<T>(_ url: URL, decode: (Data) throws -> T) async throws -> T {
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("MediaKit", forHTTPHeaderField: "User-Agent")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw GitHubError.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw GitHubError.network("无效响应") }
        switch http.statusCode {
        case 200:
            return try decode(data)
        case 403, 429:
            throw GitHubError.rateLimited
        case 404:
            throw GitHubError.notFound
        default:
            throw GitHubError.badResponse(http.statusCode)
        }
    }

    /// 探测可用节点并按吞吐与近期失败情况排序。
    static func rankedSources(for item: DownloadItem, force: Bool = false) async -> [AssetSource] {
        await MirrorProbe.rank(for: item, force: force)
    }
}

// MARK: - 状态

@MainActor
@Observable
final class GitHubModel {
    struct Notice: Equatable {
        let text: String
        var error = false
    }

    struct Job: Identifiable {
        enum State: Equatable {
            case waiting
            case transferring(AssetTransferUpdate)
            case cancelling
            case cancelled
            case done(URL)
            case failed(String)
        }

        let id = UUID()
        let item: DownloadItem
        let destination: URL
        var state: State = .waiting

        var active: Bool {
            switch state {
            case .waiting, .transferring, .cancelling: true
            default: false
            }
        }
    }

    var input = ""
    private(set) var link: GitHubLink?
    private(set) var repo: GHRepo?
    private(set) var versions: [GHVersion] = []
    private(set) var selectedTag: String?
    private(set) var items: [DownloadItem] = []
    private(set) var resolving = false
    private(set) var jobs: [Job] = []
    private(set) var notice: Notice?
    private(set) var copied = false
    private(set) var readmeHTML: String?
    private(set) var readmeLoading = false
    private var resolveTask: Task<Void, Never>?
    @ObservationIgnored private var runners: [UUID: Task<Void, Never>] = [:]

    static var root: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("GitHub", isDirectory: true)
    }

    var selectedVersion: GHVersion? {
        guard let selectedTag else { return nil }
        return versions.first { $0.tag == selectedTag }
    }

    func job(for item: DownloadItem) -> Job? {
        guard let link, let tag = selectedTag else { return nil }
        let destination = Self.destination(for: item, link: link, tag: tag)
        return jobs.first { $0.destination == destination }
    }

    func report(_ text: String, error: Bool = true) {
        notice = Notice(text: text, error: error)
    }

    func paste(_ values: [String]) {
        guard !resolving, let value = values.first else { return }
        input = value
        resolve()
    }

    func resolve() {
        guard !resolving else { return }
        guard let parsed = GitHubLink.parse(input) else {
            notice = Notice(text: GitHubError.invalidLink.localizedDescription, error: true)
            return
        }
        link = parsed
        repo = nil
        versions = []
        items = []
        selectedTag = nil
        notice = nil
        readmeHTML = nil
        readmeLoading = false
        resolving = true
        resolveTask = Task { [weak self] in
            defer { self?.resolving = false }
            do {
                async let info = GitHubService.repo(parsed)
                async let list = GitHubService.releases(parsed)
                let (repository, releases) = try await (info, list)
                try Task.checkCancellation()
                self?.repo = repository
                if releases.isEmpty {
                    let tags = try await GitHubService.tags(parsed)
                    try Task.checkCancellation()
                    self?.applyTags(tags, link: parsed, repo: repository)
                } else {
                    self?.applyReleases(releases, link: parsed)
                }
            } catch is CancellationError {
                return
            } catch {
                self?.notice = Notice(text: error.localizedDescription, error: true)
            }
        }
    }

    func cancelResolve() {
        resolveTask?.cancel()
        resolving = false
    }

    private func applyReleases(_ releases: [GHRelease], link: GitHubLink) {
        versions = releases.map { release in
            GHVersion(
                tag: release.tagName,
                title: release.name,
                date: release.dateText,
                prerelease: release.prerelease == true,
                assets: release.assets.map(DownloadItem.init(asset:))
            )
        }
        let wanted = link.tag.flatMap { tag in versions.first { $0.tag == tag }?.tag }
        select(wanted ?? versions.first?.tag)
    }

    private func applyTags(_ tags: [GHTag], link: GitHubLink, repo: GHRepo) {
        guard !tags.isEmpty else {
            let name = "\(link.repo)-\(repo.defaultBranch).zip"
            let url = URL(string: "https://github.com/\(link.owner)/\(link.repo)/archive/refs/heads/\(repo.defaultBranch).zip")!
            versions = [GHVersion(tag: repo.defaultBranch, title: "默认分支源码", date: nil,
                                  prerelease: false, assets: [DownloadItem(source: name, url: url)])]
            selectedTag = repo.defaultBranch
            items = versions[0].assets
            notice = Notice(text: "这个仓库没有 Release，已回退到默认分支源码包。")
            return
        }
        versions = tags.map { tag in
            let encoded = tag.name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? tag.name
            let url = URL(string: "https://github.com/\(link.owner)/\(link.repo)/archive/refs/tags/\(encoded).zip")!
            return GHVersion(tag: tag.name, title: nil, date: nil, prerelease: false,
                             assets: [DownloadItem(source: "\(link.repo)-\(tag.name).zip", url: url)])
        }
        selectedTag = versions.first?.tag
        items = versions.first?.assets ?? []
        notice = Notice(text: "这个仓库没有 Release，下面是可以下载的标签源码包。")
    }

    func select(_ tag: String?) {
        selectedTag = tag
        items = selectedVersion?.assets ?? []
    }

    func loadReadme() {
        guard let link, !readmeLoading else { return }
        if let html = readmeHTML, !html.isEmpty { return }
        readmeHTML = nil
        readmeLoading = true
        Task { [weak self] in
            defer { self?.readmeLoading = false }
            do {
                let html = try await GitHubService.readmeHTML(link)
                self?.readmeHTML = html
            } catch {
                self?.readmeHTML = ""
                self?.report("读取简介失败：\(error.localizedDescription)")
            }
        }
    }

    var readmeCacheKey: String { link?.title ?? "" }

    func copySummary() {
        guard let link, let repo else { return }
        var lines = [link.title]
        if let description = repo.description, !description.isEmpty { lines.append(description) }
        lines.append("Star \(repo.starText)")
        if let language = repo.language { lines.append("语言：\(language)") }
        lines.append(link.webURL?.absoluteString ?? "")
        UIPasteboard.general.string = lines.joined(separator: "\n")
        copied = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            self?.copied = false
        }
    }

    // MARK: 下载

    func download(_ item: DownloadItem) {
        guard let link, let tag = selectedTag else { return }
        start(item, destination: Self.destination(for: item, link: link, tag: tag), force: false)
    }

    func retry(_ job: Job) {
        start(job.item, destination: job.destination, force: true)
    }

    private func start(_ item: DownloadItem, destination: URL, force: Bool) {
        guard !jobs.contains(where: { $0.destination == destination && $0.active }) else { return }
        jobs.removeAll { $0.destination == destination }
        let job = Job(item: item, destination: destination)
        jobs.append(job)
        let id = job.id

        runners[id] = Task { [weak self] in
            guard let self else { return }
            defer { runners[id] = nil }
            do {
                let small = item.size > 0 && item.size < Accelerator.chunkThreshold
                let sources = small ? [] : await GitHubService.rankedSources(for: item, force: force)
                try Task.checkCancellation()
                let (updates, feed) = AsyncStream<AssetTransferUpdate>.makeStream(bufferingPolicy: .bufferingNewest(1))
                async let result = Self.transfer(item, sources: sources, destination: destination, feed: feed,
                                                 probeAfterFailure: small, force: force)
                for await progress in updates {
                    self.update(id) {
                        if $0.state != .cancelling { $0.state = .transferring(progress) }
                    }
                }

                let url = try await result
                self.update(id) { $0.state = .done(url) }
            } catch {
                let cancelled = Task.isCancelled || error is CancellationError
                self.update(id) { $0.state = cancelled ? .cancelled : .failed(error.localizedDescription) }
                if !cancelled {
                    DownloadLog.write("下载失败 \(item.name)：\(error.localizedDescription)", issue: true)
                }
            }
        }
    }

    private nonisolated static func transfer(_ item: DownloadItem, sources: [AssetSource], destination: URL,
                                             feed: AsyncStream<AssetTransferUpdate>.Continuation,
                                             probeAfterFailure: Bool, force: Bool) async throws -> URL {
        defer { feed.finish() }
        let discover: AssetDiscovery = { known, round in
            if probeAfterFailure && round == 0 {
                return await GitHubService.rankedSources(for: item, force: force)
            }
            return await MirrorProbe.supplement(for: item, excluding: known, round: round)
        }
        return try await Accelerator.run(item: item, sources: sources, destination: destination,
                                         discover: discover) { feed.yield($0) }
    }

    func cancel(_ id: UUID) {
        guard let runner = runners[id] else { return }
        update(id) { $0.state = .cancelling }
        runner.cancel()
    }

    func remove(_ id: UUID) {
        jobs.removeAll { $0.id == id && !$0.active }
    }

    private func update(_ id: UUID, _ change: (inout Job) -> Void) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        change(&jobs[index])
    }

    private static func destination(for item: DownloadItem, link: GitHubLink, tag: String) -> URL {
        root
            .appendingPathComponent("\(link.owner)-\(link.repo)", isDirectory: true)
            .appendingPathComponent(tag, isDirectory: true)
            .appendingPathComponent(item.name)
    }
}
