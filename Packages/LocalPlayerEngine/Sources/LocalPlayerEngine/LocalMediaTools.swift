import Foundation
import UIKit
import AVFoundation
import CryptoKit
import AetherEngine

final class AsyncSemaphore {
    private let lock = NSLock()
    private var permits: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(value: Int) { self.permits = max(1, value) }

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if permits > 0 {
                permits -= 1
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func signal() {
        lock.lock()
        if waiters.isEmpty {
            permits += 1
            lock.unlock()
        } else {
            let next = waiters.removeFirst()
            lock.unlock()
            next.resume()
        }
    }
}

public enum LocalMediaProbe {
    private static let gate = AsyncSemaphore(value: 2)

    public static func probe(url: URL) async -> LocalMediaDetails {
        await gate.wait()
        defer { Task { await gate.signal() } }
        let raw = await Task.detached(priority: .utility) { () -> LocalMediaDetails? in
            guard let probe = try? AetherEngine.probe(url: url) else { return nil }
            var out = LocalMediaDetails()
            out.duration = probe.durationSeconds.isFinite ? probe.durationSeconds : 0
            out.width = Int(probe.videoWidth)
            out.height = Int(probe.videoHeight)
            out.frameRate = probe.videoFrameRate
            out.videoCodec = probe.videoCodecName?.uppercased()
            out.containerFormat = probe.containerFormat
            return out
        }.value
        if var result = raw {
            result.audioTracks = []
            return result
        }
        // Fallback to AVURLAsset for formats probe could not open.
        let asset = AVURLAsset(url: url)
        var fallback = LocalMediaDetails()
        if let cm = try? await asset.load(.duration), cm.seconds.isFinite {
            fallback.duration = cm.seconds
        }
        if let track = try? await asset.loadTracks(withMediaType: .video).first {
            if let (size, transform) = try? await track.load(.naturalSize, .preferredTransform) {
                let bounds = CGRect(origin: .zero, size: size).applying(transform).size
                fallback.width = Int(abs(bounds.width).rounded())
                fallback.height = Int(abs(bounds.height).rounded())
            }
            if let fps = try? await track.load(.nominalFrameRate) { fallback.frameRate = Double(fps) }
        }
        return fallback
    }
}

public final class LocalThumbnailProvider {
    public static let shared = LocalThumbnailProvider()
    private let cacheDirectory: URL
    private let gate = AsyncSemaphore(value: 2)
    private let lock = NSLock()
    private var memory: [String: UIImage] = [:]
    private var inFlight: [String: Task<UIImage?, Never>] = [:]

    private init() {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        cacheDirectory = base.appendingPathComponent("LocalVideoThumbnails", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
    }

    private func key(for url: URL, maxWidth: Int) -> String {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let seed = "\(url.standardizedFileURL.path)|\(values?.fileSize ?? 0)|\(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)|\(maxWidth)"
        let digest = SHA256.hash(data: Data(seed.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public func cachedImage(for url: URL, maxWidth: Int = 480) -> UIImage? {
        let k = key(for: url, maxWidth: maxWidth)
        lock.lock()
        if let cached = memory[k] { lock.unlock(); return cached }
        lock.unlock()
        let file = cacheDirectory.appendingPathComponent(k + ".jpg")
        if let data = try? Data(contentsOf: file), let image = UIImage(data: data) {
            lock.lock()
            if memory.count > 120 { memory.removeAll(keepingCapacity: true) }
            memory[k] = image
            lock.unlock()
            return image
        }
        return nil
    }

    public func thumbnail(for url: URL, maxWidth: Int = 480) async -> UIImage? {
        if let cached = cachedImage(for: url, maxWidth: maxWidth) { return cached }
        let k = key(for: url, maxWidth: maxWidth)
        lock.lock()
        if let existing = inFlight[k] { lock.unlock(); return await existing.value }
        let task = Task<UIImage?, Never> { [cacheDirectory] in
            await self.gate.wait()
            defer { Task { await self.gate.signal() } }
            let extractor = FrameExtractor(url: url)
            var cg = await extractor.thumbnail(at: 1.5, maxWidth: maxWidth)
            if cg == nil { cg = await extractor.preview(at: 0.5, maxWidth: maxWidth) }
            await extractor.shutdown()
            guard let cg else { return nil }
            let image = UIImage(cgImage: cg)
            if let data = image.jpegData(compressionQuality: 0.78) {
                try? data.write(to: cacheDirectory.appendingPathComponent(k + ".jpg"), options: .atomic)
            }
            self.lock.lock()
            if self.memory.count > 120 { self.memory.removeAll(keepingCapacity: true) }
            self.memory[k] = image
            self.lock.unlock()
            return image
        }
        inFlight[k] = task
        lock.unlock()
        let result = await task.value
        lock.lock()
        inFlight.removeValue(forKey: k)
        lock.unlock()
        return result
    }
}
