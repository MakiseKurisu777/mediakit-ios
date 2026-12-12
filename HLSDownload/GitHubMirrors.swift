import Foundation

// MARK: - 节点池

/// 来源 github.akams.cn 和 XIU2/UserScript 的 GithubEnhanced-High-Speed-Download.user.js。寿命短，运行时先探测再使用。
enum MirrorPool {
    static let builtin: [String] = [
        "gh-proxy.com",
        "edgeone.gh-proxy.org",
        "gh-proxy.org",
        "cdn.gh-proxy.org",
        "cdn.crashmc.com",
        "ghproxy.felicity.land",
        "ghfile.geekertao.top",
        "github.tbap.top",
        "gh.acmsz.top",
        "gh.dpik.top",
        "cdn.gh-proxy.com",
        "ghproxy.net",
        "gh.beimengvv.xyz",
        "ghproxy.icu",
        "ghp.keleyaa.com",
        "ghproxy.monkeyray.net",
        "ghproxy.1888866.xyz",
        "ghpxy.hwinzniej.top",
        "ghp.arslantu.xyz",
        "ghproxy.cxkpro.top",
        "ghpr.cc",
        "ghfast.top",
        "ghproxy.cc",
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
    private var recent: [String: (rate: Int64, time: ContinuousClock.Instant)] = [:]

    // 只影响下个文件的入围顺序。网络变化时仍需实测，不直接沿用旧速率。
    func preferredHosts() -> [String] {
        lock.withLock {
            let now = ContinuousClock.now
            return recent.filter { failures[$0.key, default: 0] == 0 && $0.value.time.duration(to: now) < .seconds(180) }
                .sorted { $0.value.rate > $1.value.rate }.prefix(4).map(\.key)
        }
    }

    func penalty(_ url: URL) -> Int {
        lock.lock(); defer { lock.unlock() }
        return failures[url.host ?? url.absoluteString] ?? 0
    }

    func recordFailure(_ url: URL) {
        lock.lock(); defer { lock.unlock() }
        failures[url.host ?? url.absoluteString] = min((failures[url.host ?? url.absoluteString] ?? 0) + 1, 4)
    }

    func recordSuccess(_ url: URL, rate: Int64? = nil) {
        lock.lock(); defer { lock.unlock() }
        if let host = url.host, let rate, rate > 0, MirrorPool.builtin.contains(host) {
            recent[host] = (rate, .now)
        }
        if let value = failures[url.host ?? url.absoluteString], value > 0 {
            failures[url.host ?? url.absoluteString] = value - 1
        }
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        failures.removeAll()
        recent.removeAll()
    }
}

// MARK: - 测速

final class SpeedCache: @unchecked Sendable {
    static let shared = SpeedCache()

    private let lock = NSLock()
    private var entries: [String: (Date, [AssetSource])] = [:]
    private let lifetime: TimeInterval = 180

    func read(_ key: String) -> [AssetSource]? {
        lock.lock(); defer { lock.unlock() }
        guard let entry = entries[key], Date().timeIntervalSince(entry.0) < lifetime else { return nil }
        return entry.1
    }

    func write(_ key: String, _ urls: [AssetSource]) {
        lock.lock(); defer { lock.unlock() }
        entries[key] = (Date(), urls)
    }
}

enum MirrorProbe {
    private static let initialMirrors = 15

    private struct Measurement: Sendable {
        let source: AssetSource
        let speed: Double
    }

    static func rank(for item: DownloadItem, force: Bool = false) async -> [AssetSource] {
        let key = item.url.absoluteString
        if !force, let cached = SpeedCache.shared.read(key) { return ordered(cached) }

        let started = ContinuousClock.now
        let wantsRanges = item.size >= Accelerator.chunkThreshold
        let pool = MirrorPool.candidates(for: item.url).filter { wantsRanges || $0 != item.url }
        let preferred = SourceHealth.shared.preferredHosts().compactMap { host in pool.first { $0.host == host } }
        let candidates = preferred + pool.filter { !preferred.contains($0) }
        let batchSize = wantsRanges ? initialMirrors + 1 : 6
        var measured: [Measurement] = []
        for start in stride(from: 0, to: candidates.count, by: batchSize) {
            if Task.isCancelled { return [] }
            let batch = Array(candidates.dropFirst(start).prefix(batchSize))
            measured += await stage(batch, item: item, wantsRanges: wantsRanges)
            let ranges = measured.filter { $0.source.supportsRanges && $0.source.url != item.url }
            if !wantsRanges && !measured.isEmpty || !ranges.isEmpty { break }
            if start >= batchSize && !measured.isEmpty { break }
        }

        let ranked = measured.sorted { $0.speed > $1.speed }.map(\.source)
        if !ranked.isEmpty, !Task.isCancelled { SpeedCache.shared.write(key, ranked) }
        let elapsed = started.duration(to: .now)
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        DownloadLog.write("节点检测 \(String(format: "%.1f", seconds)) 秒 · \(ranked.count) 个可用 · \(ranked.filter(\.supportsRanges).count) 个支持分片")
        let leaders = ranked.filter { $0.supportsRanges && $0.url != item.url }.prefix(4)
            .map { "\($0.url.host ?? "") \($0.probeRate / 1024) KiB/s" }
        if !leaders.isEmpty { DownloadLog.write("分片预估 " + leaders.joined(separator: "、")) }
        return ordered(ranked)
    }

    /// 在原始节点池上滑动窗口，已入选的节点不重复测速。
    static func supplement(for item: DownloadItem, excluding known: Set<URL>, round: Int) async -> [AssetSource] {
        let urls = Array(MirrorPool.candidates(for: item.url).dropFirst())
        guard !urls.isEmpty else { return [] }
        let offset = (initialMirrors + round * 10) % urls.count
        let window = Array((urls.dropFirst(offset) + urls.prefix(offset)).lazy.filter { !known.contains($0) }.prefix(10))
        guard !window.isEmpty else { return [] }
        let results = await stage(window, item: item, wantsRanges: item.size >= Accelerator.chunkThreshold)
        return ordered(results.sorted { $0.speed > $1.speed }.map(\.source))
    }

    private static func ordered(_ sources: [AssetSource]) -> [AssetSource] {
        sources.enumerated().map {
            (order: $0.offset, source: $0.element, penalty: SourceHealth.shared.penalty($0.element.url))
        }.sorted { ($0.penalty, $0.order) < ($1.penalty, $1.order) }.map(\.source)
    }

    private enum ProbeEvent: Sendable {
        case result(Measurement?)
        case selectionWindowElapsed
        case extendedWindowElapsed
        case deadline
    }

    private static func stage(_ urls: [URL], item: DownloadItem, wantsRanges: Bool) async -> [Measurement] {
        let session = AssetSession.shared.session!
        return await withTaskGroup(of: ProbeEvent.self) { group in
            for url in urls {
                group.addTask { .result(await measure(url, item: item, session: session)) }
            }
            group.addTask {
                try? await Task.sleep(for: .milliseconds(wantsRanges ? 1300 : 450))
                return .selectionWindowElapsed
            }
            group.addTask {
                try? await Task.sleep(for: .milliseconds(2500))
                return .extendedWindowElapsed
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(4))
                return .deadline
            }
            var measurements: [Measurement] = []
            var completed = 0
            var rangeCount = 0
            var windowElapsed = false
            var extended = false
            var fastest = 0.0
            for await value in group {
                switch value {
                case .result(let measurement):
                    completed += 1
                    if let measurement {
                        measurements.append(measurement)
                        if measurement.source.supportsRanges && measurement.source.url != item.url {
                            rangeCount += 1
                            fastest = max(fastest, measurement.speed)
                        }
                    }
                case .extendedWindowElapsed:
                    extended = true
                case .deadline:
                    group.cancelAll()
                    return measurements
                case .selectionWindowElapsed:
                    windowElapsed = true
                }
                // 两个仅能连通的慢节点不应挤掉稍晚返回的快节点。
                let ready = rangeCount >= 4 || (rangeCount >= 2 && (extended || fastest >= 1_500_000))
                let enough = wantsRanges ? ready : !measurements.isEmpty
                if completed == urls.count || rangeCount >= 5 || (enough && windowElapsed) {
                    group.cancelAll()
                    break
                }
            }
            return measurements
        }
    }

    private static func measure(_ url: URL, item: DownloadItem, session: URLSession) async -> Measurement? {
        let limit = min(item.size > 0 ? item.size : .max,
                        item.size >= Accelerator.chunkThreshold ? min(256 * 1024, max(64 * 1024, item.size / 96)) : 8 * 1024)
        let startOffset = item.size >= Accelerator.chunkThreshold ? item.size / 3 : 0
        let range: ClosedRange<Int64>? = item.size > 0 ? startOffset...(startOffset + limit - 1) : nil
        var request = URLRequest(url: url, timeoutInterval: 3)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let range {
            request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
        }

        let probe = Sample(item: item, range: range, limit: limit)
        let task = session.dataTask(with: request)
        task.delegate = probe
        defer { task.cancel() }
        task.resume()
        for await result in probe.events.stream { return result }
        return nil
    }

    // URLSession 的串行回调只统计块长度。整包响应也在样本上限处停止。
    private final class Sample: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let events = AsyncStream<Measurement>.makeStream()
        let item: DownloadItem
        let range: ClosedRange<Int64>?
        let limit: Int64
        let start = ProcessInfo.processInfo.systemUptime
        var firstByte: TimeInterval?
        var received: Int64 = 0
        var partial = false

        init(item: DownloadItem, range: ClosedRange<Int64>?, limit: Int64) {
            self.item = item
            self.range = range
            self.limit = limit
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            partial = (response as? HTTPURLResponse)?.statusCode == 206
            do {
                if partial && range == nil { throw AssetTransferError.invalidRange }
                try AssetResponse(item: item, range: partial ? range : nil).validate(response)
                completionHandler(.allow)
            } catch {
                completionHandler(.cancel)
                events.continuation.finish()
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            if firstByte == nil { firstByte = ProcessInfo.processInfo.systemUptime }
            received += Int64(data.count)
            if received >= limit {
                finish(dataTask)
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if error == nil && item.size <= 0 { finish(task) }
            events.continuation.finish()
        }

        private func finish(_ task: URLSessionTask) {
            defer { events.continuation.finish() }
            guard let firstByte, received > 0, let url = task.originalRequest?.url else { return }
            let body = max(0.015, ProcessInfo.processInfo.systemUptime - firstByte)
            let bytes = Double(min(received, limit))
            // 把首字节延迟摊到一段约 2 MiB 的实际请求上。
            let cost = body + (firstByte - start) * bytes / (2 * 1024 * 1024)
            let rate = bytes / cost
            let source = AssetSource(url: url, supportsRanges: partial, probeRate: Int64(rate))
            events.continuation.yield(Measurement(source: source, speed: rate))
        }
    }
}
