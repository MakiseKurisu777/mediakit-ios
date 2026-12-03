import Foundation
import Observation

// MARK: - 链接解析

struct GitHubLink: Equatable, Sendable {
    let owner: String
    let repo: String
    let tag: String?

    var title: String { "\(owner)/\(repo)" }

    static func parse(_ text: String) -> GitHubLink? {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        if let start = value.range(of: "http://", options: .caseInsensitive)?.lowerBound
            ?? value.range(of: "https://", options: .caseInsensitive)?.lowerBound {
            value = String(value[start...])
            if let end = value.firstIndex(where: { $0.isWhitespace }) {
                value = String(value[..<end])
            }
        } else if !value.contains(" ") {
            value = "https://" + value
        } else {
            return nil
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

struct GHAsset: Identifiable, Decodable, Hashable, Sendable {
    let name: String
    let size: Int64
    let browserDownloadURL: URL
    let digest: String?

    var id: String { name }
    var sizeText: String { ByteCountFormatter.string(fromByteCount: size, countStyle: .file) }

    var symbol: String {
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "ipa", "apk", "dmg", "pkg", "zip", "tar", "gz", "7z", "rar", "xz", "bz2": return "shippingbox"
        case "dylib", "deb", "framework": return "puzzlepiece.extension"
        case "json", "txt", "md", "yml", "yaml", "plist": return "doc.text"
        case "png", "jpg", "jpeg", "heic", "webp": return "photo"
        case "mp4", "mov", "mkv": return "film"
        default: return "doc"
        }
    }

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

    var displayName: String {
        let trimmed = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? tagName : trimmed
    }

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

enum GitHubError: LocalizedError {
    case invalidLink
    case notFound
    case rateLimited
    case noAssets
    case badResponse(Int)
    case network(String)

    var errorDescription: String? {
        switch self {
        case .invalidLink: "只支持 github.com 的仓库或 Releases 链接。"
        case .notFound: "没有找到这个 Release。可以确认标签名，或改成仓库地址取最新版本。"
        case .rateLimited: "GitHub 接口请求太频繁，等几分钟再试。"
        case .noAssets: "这个 Release 没有可下载的文件。"
        case .badResponse(let code): "GitHub 返回 \(code)。"
        case .network(let message): "网络连接失败：\(message)"
        }
    }
}

// MARK: - 接口与镜像

enum GitHubService {
    // 前缀代理：https://<节点>/<原始 GitHub 地址>。节点寿命短，探测失败自动跳过。
    static let apiMirrors = ["https://gh-proxy.com"]
    static let downloadMirrors = [
        "https://gh-proxy.com",
        "https://github.tbap.top",
        "https://ghfile.geekertao.top",
        "https://ghfast.top",
    ]

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 12
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    static func release(for link: GitHubLink) async throws -> GHRelease {
        let suffix = link.tag.map { "/releases/tags/\($0)" } ?? "/releases/latest"
        let path = "/repos/\(link.owner)/\(link.repo)\(suffix)"
        let urls = ["https://api.github.com" + path]
            + apiMirrors.map { $0 + "https://api.github.com" + path }
        return try await firstSuccess(urls: urls)
    }

    private static func firstSuccess(urls: [String]) async throws -> GHRelease {
        var lastError: Error?
        return try await withThrowingTaskGroup(of: GHRelease.self) { group in
            for string in urls {
                guard let url = URL(string: string) else { continue }
                group.addTask { try await fetch(url) }
            }
            while true {
                do {
                    guard let release = try await group.next() else { break }
                    group.cancelAll()
                    return release
                } catch {
                    lastError = error
                }
            }
            group.cancelAll()
            throw lastError ?? GitHubError.network("没有可用的接口节点")
        }
    }

    private static func fetch(_ url: URL) async throws -> GHRelease {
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
            let release = try JSONDecoder().decode(GHRelease.self, from: data)
            guard !release.assets.isEmpty else { throw GitHubError.noAssets }
            return release
        case 403, 429:
            throw GitHubError.rateLimited
        case 404:
            throw GitHubError.notFound
        default:
            throw GitHubError.badResponse(http.statusCode)
        }
    }

    /// 同时探测所有镜像，用最先响应且支持分段的那一个。
    static func fastestSource(for asset: GHAsset) async -> URL {
        let direct = asset.browserDownloadURL
        var candidates = [direct]
        for mirror in downloadMirrors {
            if let url = URL(string: mirror + "/" + direct.absoluteString) {
                candidates.append(url)
            }
        }
        return await withTaskGroup(of: URL?.self) { group in
            for candidate in candidates {
                group.addTask { await probe(candidate) }
            }
            for await result in group {
                if let result {
                    group.cancelAll()
                    return result
                }
            }
            group.cancelAll()
            return direct
        }
    }

    private static func probe(_ url: URL) async -> URL? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 6
        request.setValue("bytes=0-32767", forHTTPHeaderField: "Range")
        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode) else { return nil }
            return url
        } catch {
            return nil
        }
    }
}

// MARK: - 下载

/// 单个文件下载，回调进度，支持取消。
final class AssetTask: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private var session: URLSession!
    private var continuation: CheckedContinuation<URL, Error>?
    private var downloadTask: URLSessionDownloadTask?
    private let destination: URL
    private let onProgress: @Sendable (Int64, Int64, Double) -> Void
    private var lastBytes: Int64 = 0
    private var lastStamp = Date()
    private var finished = false

    init(destination: URL, onProgress: @escaping @Sendable (Int64, Int64, Double) -> Void) {
        self.destination = destination
        self.onProgress = onProgress
        super.init()
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 3600
        config.waitsForConnectivity = true
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    func start(_ url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            let task = session.downloadTask(with: url)
            downloadTask = task
            task.resume()
        }
    }

    func cancel() {
        downloadTask?.cancel()
        finish(.failure(CancellationError()))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        let now = Date()
        let elapsed = now.timeIntervalSince(lastStamp)
        guard elapsed >= 0.35 else { return }
        let speed = Double(totalBytesWritten - lastBytes) / elapsed
        lastBytes = totalBytesWritten
        lastStamp = now
        onProgress(totalBytesWritten, totalBytesExpectedToWrite, speed)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        do {
            let folder = destination.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: location, to: destination)
            finish(.success(destination))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { finish(.failure(error)) }
    }

    private func finish(_ result: Result<URL, Error>) {
        guard !finished else { return }
        finished = true
        session.invalidateAndCancel()
        switch result {
        case .success(let url): continuation?.resume(returning: url)
        case .failure(let error): continuation?.resume(throwing: error)
        }
        continuation = nil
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
            case running(Double, Int64, Int64, Int64)
            case done(URL)
            case failed(String)
        }

        let id = UUID()
        let asset: GHAsset
        var state: State = .waiting
        var source: String?

        var active: Bool {
            switch state {
            case .waiting, .running: true
            default: false
            }
        }
    }

    var input = ""
    private(set) var link: GitHubLink?
    private(set) var release: GHRelease?
    private(set) var resolving = false
    private(set) var jobs: [Job] = []
    private(set) var notice: Notice?
    private var resolvingTask: Task<Void, Never>?
    @ObservationIgnored private var runners: [UUID: AssetTask] = [:]

    static var root: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("GitHub", isDirectory: true)
    }

    func job(for asset: GHAsset) -> Job? {
        jobs.first { $0.asset == asset }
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
        release = nil
        notice = nil
        resolving = true
        resolvingTask = Task { [weak self] in
            defer { self?.resolving = false }
            do {
                let release = try await GitHubService.release(for: parsed)
                try Task.checkCancellation()
                self?.release = release
            } catch is CancellationError {
                return
            } catch {
                self?.notice = Notice(text: error.localizedDescription, error: true)
            }
        }
    }

    func cancelResolve() {
        resolvingTask?.cancel()
        resolving = false
    }

    func download(_ asset: GHAsset) {
        guard let link, let release else { return }
        if let existing = job(for: asset), existing.active { return }
        jobs.removeAll { $0.asset == asset }
        let job = Job(asset: asset)
        jobs.append(job)
        let id = job.id
        let destination = Self.destination(for: asset, link: link, tag: release.tagName)
        Task { [weak self] in
            guard let self else { return }
            let source = await GitHubService.fastestSource(for: asset)
            guard self.jobs.contains(where: { $0.id == id }) else { return }
            self.update(id) {
                $0.source = source.host
                $0.state = .running(0, 0, asset.size, 0)
            }
            let task = AssetTask(destination: destination) { received, total, speed in
                Task { @MainActor [weak self] in
                    self?.update(id) { job in
                        guard case .running = job.state else { return }
                        let size = total > 0 ? total : asset.size
                        job.state = .running(Double(received) / Double(max(size, 1)), received, size, Int64(speed))
                    }
                }
            }
            self.runners[id] = task
            do {
                let url = try await task.start(source)
                self.update(id) { $0.state = .done(url) }
            } catch is CancellationError {
                self.update(id) { $0.state = .failed("已取消") }
            } catch {
                // 首选节点中断时换直连再试一次
                if source != asset.browserDownloadURL {
                    self.update(id) { $0.source = asset.browserDownloadURL.host }
                    do {
                        let retry = AssetTask(destination: destination) { received, total, speed in
                            Task { @MainActor [weak self] in
                                self?.update(id) { job in
                                    guard case .running = job.state else { return }
                                    let size = total > 0 ? total : asset.size
                                    job.state = .running(Double(received) / Double(max(size, 1)), received, size, Int64(speed))
                                }
                            }
                        }
                        self.runners[id] = retry
                        let url = try await retry.start(asset.browserDownloadURL)
                        self.update(id) { $0.state = .done(url) }
                        self.runners[id] = nil
                        return
                    } catch {
                        self.runners[id] = nil
                        self.update(id) { $0.state = .failed(error.localizedDescription) }
                        return
                    }
                }
                self.update(id) { $0.state = .failed(error.localizedDescription) }
            }
            self.runners[id] = nil
        }
    }

    func cancel(_ id: UUID) {
        runners[id]?.cancel()
        runners[id] = nil
        update(id) { $0.state = .failed("已取消") }
    }

    func remove(_ id: UUID) {
        jobs.removeAll { $0.id == id }
    }

    private func update(_ id: UUID, _ change: (inout Job) -> Void) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        change(&jobs[index])
    }

    private static func destination(for asset: GHAsset, link: GitHubLink, tag: String) -> URL {
        root
            .appendingPathComponent("\(link.owner)-\(link.repo)", isDirectory: true)
            .appendingPathComponent(tag, isDirectory: true)
            .appendingPathComponent(asset.name)
    }
}
