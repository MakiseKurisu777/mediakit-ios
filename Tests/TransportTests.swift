import Foundation

@main
enum TransportTests {
    static func main() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FragmentProtocol.self]
        let downloader = HLSDownloader(configuration: configuration)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }

        let progress = ProgressLog()
        let rate = DownloadRate()
        try await downloader.downloadPieces([piece("first"), piece("flaky")], context: RequestContext(),
                                            folder: folder, rate: rate, progress: { complete, total in
            await progress.update(complete, total)
            if complete == 1 { FragmentProtocol.state.firstFragmentSaved() }
        }, onReconnect: { complete, total in
            await progress.reconnected(complete, total)
        })
        let snapshot = await progress.snapshot()
        precondition(snapshot.finished == 2 && snapshot.resumedAt == 1)
        precondition(rate.sample() > 0)
        precondition(FragmentProtocol.state.attempts(for: "first") == 1)
        precondition(FragmentProtocol.state.attempts(for: "flaky") == 2)
        for name in ["first", "flaky"] {
            let body = try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
            precondition(body == name)
        }

        do {
            try await downloader.downloadPieces([piece("certificate")], context: RequestContext(), folder: folder,
                                                progress: { _, _ in }, onReconnect: { _, _ in
                preconditionFailure("Certificate failures cannot start the recovery path")
            })
            preconditionFailure("An invalid certificate was accepted")
        } catch let error as HLSNetworkFailure {
            precondition(error.cause.code == .serverCertificateUntrusted)
            precondition(error.localizedDescription.contains("media.example.test"))
            precondition(!error.localizedDescription.contains("private-token"))
            precondition(FragmentProtocol.state.attempts(for: "certificate") == 1)
        }
        print("TLS reconnect retained completed fragments and rejected certificate errors")
    }

    private static func piece(_ name: String) -> LocalPiece {
        let url = URL(string: "https://media.example.test/\(name)?token=private-token")!
        return LocalPiece(resource: HLSResource(url: url), name: name)
    }
}

private actor ProgressLog {
    private var finished = 0
    private var resumedAt: Int?

    func update(_ count: Int, _ total: Int) {
        precondition(total == 2)
        precondition(count >= finished)
        finished = count
    }

    func reconnected(_ complete: Int, _ total: Int) {
        precondition(total == 2 && resumedAt == nil)
        resumedAt = complete
    }

    func snapshot() -> (finished: Int, resumedAt: Int?) { (finished, resumedAt) }
}

private final class FragmentProtocol: URLProtocol, @unchecked Sendable {
    static let state = State()

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "media.example.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let address = request.url else { return }
        let fragment = address.lastPathComponent
        let attempt = Self.state.register(fragment)
        if fragment == "flaky" && attempt == 1 {
            Self.state.afterFirstFragmentSaved { [weak self] in
                guard let self else { return }
                self.client?.urlProtocol(self, didFailWithError: URLError(.secureConnectionFailed))
            }
        } else if fragment == "certificate" {
            client?.urlProtocol(self, didFailWithError: URLError(.serverCertificateUntrusted))
        } else {
            let bytes = Data(fragment.utf8)
            let response = HTTPURLResponse(url: address, statusCode: 200, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Length": String(bytes.count)])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: bytes)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}

    final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [String: Int] = [:]
        private var saved = false
        private var pending: (@Sendable () -> Void)?

        func register(_ name: String) -> Int {
            lock.withLock {
                counts[name, default: 0] += 1
                return counts[name, default: 0]
            }
        }

        func attempts(for name: String) -> Int { lock.withLock { counts[name, default: 0] } }

        func afterFirstFragmentSaved(_ callback: @escaping @Sendable () -> Void) {
            let runNow = lock.withLock {
                if saved { return true }
                pending = callback
                return false
            }
            if runNow { callback() }
        }

        func firstFragmentSaved() {
            let callback = lock.withLock {
                saved = true
                let callback = pending
                pending = nil
                return callback
            }
            callback?()
        }
    }
}
