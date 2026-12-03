import Foundation

// MARK: - 节点池

/// 节点来自 https://github.akams.cn/ 的公开列表。寿命短，运行时先探测再使用。
enum MirrorPool {
    static let builtin: [String] = [
        "gh-proxy.com",
        "ghfile.geekertao.top",
        "github.tbap.top",
        "ghfast.top",
        "gh.dpik.top",
        "cdn.gh-proxy.com",
        "ghproxy.net",
        "ghproxy.cc",
        "ghproxy.icu",
        "ghproxy.cxkpro.top",
        "ghproxy.monkeyray.net",
        "ghproxy.1888866.xyz",
        "ghproxy.felicity.land",
        "ghpxy.hwinzniej.top",
        "ghp.arslantu.xyz",
        "ghp.keleyaa.com",
        "ghpr.cc",
        "gh.acmsz.top",
        "gh.beimengvv.xyz",
        "gh.bugdey.us.kg",
        "gh.catmak.name",
        "gh.chjina.com",
        "gh.ddlc.top",
        "gh.felicity.ac.cn",
        "gh.idayer.com",
        "gh.inkchills.cn",
        "gh.jasonzeng.dev",
        "gh.jjj.gv.uy",
        "gh.meali.top",
        "gh.monlor.com",
        "gh.my-website.ccwu.cc",
        "gh.noki.icu",
        "gh.qfmc0721.cc.cd",
        "gh.ruan.dpdns.org",
        "gh.sixyin.com",
        "gh.tryxd.cn",
        "gh.zhai.edu.pl",
        "gh.07150721.xyz",
        "gh.927223.xyz",
        "ghgo.de5.net",
        "ghm.078465.xyz",
        "github.dpik.top",
        "github.chenc.dev",
        "github.ednovas.xyz",
        "github.geekery.cn",
        "github.gohj99.site",
        "github.ikgy.top",
        "github.nswrz.cn",
        "github.starrlzy.cn",
        "github.tmby.shop",
        "github.xxlab.tech",
        "github-cf.947563.xyz",
        "github-proxy.memory-echoes.cn",
        "githubdog.com",
        "githubproxy.gohj99.site",
        "gitproxy.127731.xyz",
        "gitproxy.click",
        "gitproxy.mrhjx.cn",
        "git.yylx.win",
        "git.669966.xyz",
        "g.blfrp.cn",
        "g.z321.cc.cd",
        "gg.z321.cc.cd",
        "777.z321.cc.cd",
        "gap.andyjin.website",
        "gp.zkitefly.eu.org",
        "cfgh.ikgy.top",
        "cdn.akaere.online",
        "down.mxw.qzz.io",
        "down.mxw.xx.kg",
        "fastgit.cc",
        "free.cn.eu.org",
        "jiashu.1win.eu.org",
        "j.1lin.dpdns.org",
        "j.1win.ggff.net",
        "js.jiangss.shop",
        "mousegithubproxy.cc.cd",
        "proxy.yaoyaoling.net",
        "slink.ltd",
        "tvv.tw",
        "xsadwsd.kdns.fr",
        "eogh.719831.xyz",
    ]

    static func candidates(for url: URL) -> [URL] {
        let direct = url
        var list: [URL] = [direct]
        for node in builtin {
            if let candidate = URL(string: "https://\(node)/\(url.absoluteString)") {
                list.append(candidate)
            }
        }
        return list
    }
}

// MARK: - 健康记录

/// 会话内记录每个源的成功率，连续失败会被排到后面。
final class SourceHealth: @unchecked Sendable {
    static let shared = SourceHealth()

    private let lock = NSLock()
    private var failures: [String: Int] = [:]

    func penalty(_ url: URL) -> Int {
        lock.lock(); defer { lock.unlock() }
        return failures[url.absoluteString] ?? 0
    }

    func recordFailure(_ url: URL) {
        lock.lock(); defer { lock.unlock() }
        failures[url.absoluteString] = (failures[url.absoluteString] ?? 0) + 1
    }

    func recordSuccess(_ url: URL) {
        lock.lock(); defer { lock.unlock() }
        if let value = failures[url.absoluteString], value > 0 {
            failures[url.absoluteString] = value - 1
        }
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        failures.removeAll()
    }
}

// MARK: - 测速

final class SpeedCache: @unchecked Sendable {
    static let shared = SpeedCache()

    private let lock = NSLock()
    private var entries: [String: (Date, [URL])] = [:]
    private let lifetime: TimeInterval = 1800

    func read(_ key: String) -> [URL]? {
        lock.lock(); defer { lock.unlock() }
        guard let entry = entries[key], Date().timeIntervalSince(entry.0) < lifetime else { return nil }
        return entry.1
    }

    func write(_ key: String, _ urls: [URL]) {
        lock.lock(); defer { lock.unlock() }
        entries[key] = (Date(), urls)
    }
}

enum MirrorProbe {
    /// 第一阶段只读 8 KB，判断能否连通；第二阶段读 512 KB 测真实吞吐。
    static let latencyBytes = 8 * 1024
    static let speedBytes = 512 * 1024
    static let maxConcurrent = 28

    static func rank(for item: DownloadItem, force: Bool = false) async -> [URL] {
        let key = item.url.absoluteString
        if !force, let cached = SpeedCache.shared.read(key) {
            return cached
        }

        let candidates = MirrorPool.candidates(for: item.url)
        let alive = await stage(candidates, bytes: latencyBytes, timeout: 2.5, label: "连通")
        guard !alive.isEmpty else { return [item.url] }

        var ranked: [(URL, Double)]
        if item.size > 0, item.size < 5 * 1024 * 1024 {
            // 小文件没必要测大吞吐，按连通速度排即可
            ranked = alive
        } else {
            let top = alive.sorted { $0.1 > $1.1 }.prefix(8).map(\.0)
            let measured = await stage(top, bytes: speedBytes, timeout: 6, label: "吞吐")
            ranked = measured.sorted { $0.1 > $1.1 }
        }

        var urls = ranked.map(\.0)
        // 直连放到最后，作为最终兜底
        if let directIndex = urls.firstIndex(of: item.url) {
            urls.remove(at: directIndex)
            urls.append(item.url)
        }
        urls = urls.enumerated().sorted { left, right in
            let a = SourceHealth.shared.penalty(left.element)
            let b = SourceHealth.shared.penalty(right.element)
            if a != b { return a < b }
            return left.offset < right.offset
        }.map(\.element)

        let result = urls.isEmpty ? [item.url] : urls
        SpeedCache.shared.write(key, result)
        return result
    }

    private static func stage(_ urls: [URL], bytes: Int, timeout: TimeInterval,
                              label: String) async -> [(URL, Double)] {
        var results: [(URL, Double)] = []
        var index = 0
        while index < urls.count {
            let slice = Array(urls[index..<min(index + maxConcurrent, urls.count)])
            index += maxConcurrent
            await withTaskGroup(of: (URL, Double)?.self) { group in
                for url in slice {
                    group.addTask { await measure(url, bytes: bytes, timeout: timeout) }
                }
                for await value in group {
                    if let value { results.append(value) }
                }
            }
        }
        DownloadLog.write("探测\(label)：\(results.count)/\(urls.count) 个源可用")
        return results
    }

    private static func measure(_ url: URL, bytes limit: Int, timeout: TimeInterval) async -> (URL, Double)? {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue("bytes=0-\(limit - 1)", forHTTPHeaderField: "Range")

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout + 2
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config)

        let started = Date()
        defer { session.invalidateAndCancel() }

        do {
            let (stream, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            var received = 0
            var buffer = [UInt8]()
            buffer.reserveCapacity(16 * 1024)
            for try await byte in stream {
                buffer.append(byte)
                received += 1
                if received >= limit { break }
            }
            guard received > 0 else { return nil }
            let elapsed = max(Date().timeIntervalSince(started), 0.05)
            return (url, Double(received) / elapsed)
        } catch {
            return nil
        }
    }
}
