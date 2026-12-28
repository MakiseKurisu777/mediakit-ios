import AVFoundation
import Combine
import CoreMedia
import CoreVideo
import LocalPlayerEngine
import Photos
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import VideoToolbox

enum FrameInterpolationPreference {
    static let key = "settings.frameInterpolation"

    static var isEnabled: Bool {
        if UserDefaults.standard.object(forKey: key) == nil { return true }
        return UserDefaults.standard.bool(forKey: key)
    }
}

func formatPlaybackRate(_ rate: Double) -> String {
    String(format: "%g×", rate)
}

func fourCCString(_ value: OSType) -> String {
    let bytes: [UInt8] = [
        UInt8((value >> 24) & 0xFF),
        UInt8((value >> 16) & 0xFF),
        UInt8((value >> 8) & 0xFF),
        UInt8(value & 0xFF),
    ]
    let text = String(bytes: bytes, encoding: .ascii) ?? "\(value)"
    return text.trimmingCharacters(in: .whitespacesAndNewlines)
}

enum FrameInterpolationFallbackReason: Error, Equatable {
    case disabled
    case systemUnavailable
    case deviceUnsupported
    case metadataTimeout
    case metadataFailed(String)
    case noVideoTrack
    case frameRateUnavailable
    case frameRateTooHigh(Double)
    case hdr(String)
    case resolutionTooLarge(width: Int, height: Int)
    case unsupportedPixelFormat
    case configurationUnavailable
    case sessionStartFailed(String)
    case runtimeFailed(String)
    case speedChanged(Double)
    case lowPowerMode
    case thermalPressure
    case playbackFailed(String)

    var shortLabel: String {
        switch self {
        case .disabled: return "已关闭"
        case .systemUnavailable: return "需 iOS 26"
        case .deviceUnsupported: return "设备不支持"
        case .metadataTimeout: return "读取超时"
        case .metadataFailed: return "读取失败"
        case .noVideoTrack: return "无视频轨"
        case .frameRateUnavailable: return "未知帧率"
        case .frameRateTooHigh(let fps): return "\(Int(fps.rounded()))fps"
        case .hdr: return "HDR"
        case .resolutionTooLarge: return "分辨率超限"
        case .unsupportedPixelFormat: return "格式不支持"
        case .configurationUnavailable: return "配置失败"
        case .sessionStartFailed: return "初始化失败"
        case .runtimeFailed: return "运行失败"
        case .speedChanged(let rate): return "\(formatPlaybackRate(rate))倍速"
        case .lowPowerMode: return "低电量模式"
        case .thermalPressure: return "设备过热"
        case .playbackFailed: return "无法播放"
        }
    }

    var detailText: String {
        switch self {
        case .disabled: return "设置中的「实时补帧」已关闭"
        case .systemUnavailable: return "实时补帧需要 iOS 26 及以上系统"
        case .deviceUnsupported: return "当前设备不支持 VTLowLatencyFrameInterpolation"
        case .metadataTimeout: return "读取视频信息超时（超过 8 秒）"
        case .metadataFailed(let message): return "读取视频信息失败：\(message)"
        case .noVideoTrack: return "未找到视频轨道"
        case .frameRateUnavailable: return "无法识别视频帧率"
        case .frameRateTooHigh(let fps): return String(format: "源帧率为 %.2f fps，超出补帧处理器可用范围", fps)
        case .hdr(let description): return "检测到 \(description)，补帧仅支持 SDR 视频"
        case .resolutionTooLarge(let width, let height): return "分辨率 \(width)×\(height) 不受当前补帧处理器支持，已使用原片播放"
        case .unsupportedPixelFormat: return "当前设备的补帧处理器不支持视频像素格式"
        case .configurationUnavailable: return "无法创建补帧配置或像素缓冲池"
        case .sessionStartFailed(let message): return "补帧会话启动失败：\(message)"
        case .runtimeFailed(let message): return "补帧运行失败：\(message)"
        case .speedChanged(let rate): return "当前为 \(formatPlaybackRate(rate)) 倍速，使用原片渲染；切回 1× 后自动恢复补帧"
        case .lowPowerMode: return "系统已开启低电量模式，为省电切回原片播放"
        case .thermalPressure: return "设备温度较高，为避免降频卡顿切回原片播放"
        case .playbackFailed(let message): return "视频播放失败：\(message)"
        }
    }
}

struct FrameInterpolationStats: Equatable {
    var sourceFrameCount = 0
    var interpolatedFrameCount = 0
    var droppedSourceFrameCount = 0
    var failedFrameCount = 0
    var rendererBackpressureCount = 0
    var consecutiveFailures = 0
    var averageLatencyMilliseconds: Double = 0
    var lastLatencyMilliseconds: Double = 0
}

enum FrameInterpolationPhase: Equatable {
    case checking
    case preparing
    case active
    case native(FrameInterpolationFallbackReason)
    case failed(FrameInterpolationFallbackReason)
}

struct FrameInterpolationStatus: Equatable {
    var phase: FrameInterpolationPhase = .checking
    var sourceFPS: Double?
    var resolution: CGSize?
    var stats = FrameInterpolationStats()
    var message: String?

    var badgeText: String {
        switch phase {
        case .checking:
            return "检查补帧条件…"
        case .preparing:
            return "补帧初始化中…"
        case .active:
            let pair: String? = sourceFPS.map {
                "\(Int($0.rounded()))→\(Int(($0 * 2).rounded()))"
            }
            if stats.interpolatedFrameCount > 0 {
                return pair.map { "补帧中 \($0)" } ?? "补帧运行中"
            }
            return pair.map { "补帧启动中 \($0)" } ?? "补帧已启动"
        case .native(let reason):
            return "未补帧 · \(reason.shortLabel)"
        case .failed(let reason):
            if case .playbackFailed = reason { return "播放失败 · 查看" }
            return "补帧失败 · 查看"
        }
    }

    func diagnosticText(videoName: String) -> String {
        var lines: [String] = []
        if !videoName.isEmpty { lines.append("视频：\(videoName)") }

        let stateText: String
        let reasonText: String
        switch phase {
        case .checking:
            stateText = "正在检查补帧条件"
            reasonText = "正在读取视频轨道与格式信息"
        case .preparing:
            stateText = "补帧引擎初始化中"
            reasonText = message ?? "正在加载模型并创建低延迟补帧会话"
        case .active:
            stateText = stats.interpolatedFrameCount > 0 ? "补帧运行中" : "补帧已启动，等待首帧"
            reasonText = "2× 时间插帧（每两帧源帧插入 1 帧中间帧）"
        case .native(let reason):
            stateText = "未补帧（原片播放）"
            reasonText = reason.detailText
        case .failed(let reason):
            stateText = "补帧失败（已切回原片播放）"
            reasonText = reason.detailText
        }
        lines.append("状态：\(stateText)")
        lines.append("原因：\(reasonText)")

        if let fps = sourceFPS, fps > 0 {
            lines.append(String(format: "源帧率：%.2f fps → %.2f fps（2×）", fps, fps * 2))
        } else {
            lines.append("源帧率：未识别")
        }
        if let size = resolution, size.width > 0, size.height > 0 {
            lines.append("分辨率：\(Int(size.width))×\(Int(size.height))")
        } else {
            lines.append("分辨率：未识别")
        }

        let sessionText: String
        switch phase {
        case .active: sessionText = "运行中"
        case .preparing: sessionText = "初始化中"
        default: sessionText = "未运行"
        }
        lines.append("引擎会话：\(sessionText)")
        lines.append("源帧：\(stats.sourceFrameCount) · 插帧：\(stats.interpolatedFrameCount)")
        lines.append("丢源帧：\(stats.droppedSourceFrameCount) · 失败帧：\(stats.failedFrameCount) · 渲染背压：\(stats.rendererBackpressureCount)")
        if stats.interpolatedFrameCount > 0 || stats.lastLatencyMilliseconds > 0 {
            lines.append(String(format: "推理耗时：平均 %.1f ms · 最近 %.1f ms",
                                stats.averageLatencyMilliseconds,
                                stats.lastLatencyMilliseconds))
        }
        if let message, !message.isEmpty, phase != .preparing {
            lines.append("信息：\(message)")
        }
        return lines.joined(separator: "\n")
    }
}

enum FrameInterpolationEngineEvent {
    case stats(FrameInterpolationStats)
    case runtimeFailure(String)
    case resolutionUnsupported(width: Int, height: Int)
    case rendererNeedsFlush
}

struct FrameInterpolationPreparation {
    let pixelFormat: OSType
    let pixelFormatName: String
    let summary: String
}

@MainActor
protocol FrameInterpolationEngineProtocol: AnyObject {
    var onEvent: ((FrameInterpolationEngineEvent) -> Void)? { get set }
    func prepare(width: Int, height: Int) async -> Result<FrameInterpolationPreparation, FrameInterpolationFallbackReason>
    func attach(videoOutput: AVPlayerItemVideoOutput, layer: AVSampleBufferDisplayLayer)
    func update(itemTime: CMTime)
    func reset()
    func stop() async
}

final class FrameInterpolationDiagnostics: ObservableObject {
    static let shared = FrameInterpolationDiagnostics()

    @Published private(set) var lastSummary: String

    private let key = "frameInterpolation.lastSummary"
    private let formatter: DateFormatter

    private init() {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        self.formatter = formatter
        self.lastSummary = UserDefaults.standard.string(forKey: key) ?? ""
    }

    var hasRecord: Bool { !lastSummary.isEmpty }

    func record(_ summary: String) {
        guard !summary.isEmpty else { return }
        let text = "\(formatter.string(from: Date()))\n\(summary)"
        lastSummary = text
        UserDefaults.standard.set(text, forKey: key)
    }

    func clear() {
        lastSummary = ""
        UserDefaults.standard.removeObject(forKey: key)
    }
}

struct FrameInterpolationMediaInfo {
    let width: Int
    let height: Int
    let nominalFrameRate: Double
    let preferredTransform: CGAffineTransform
    let hdrDescription: String?
}

enum FrameInterpolationSupport {
    static var isAvailable: Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        if #available(iOS 26.0, *) {
            return VTLowLatencyFrameInterpolationConfiguration.isSupported
        }
        return false
        #endif
    }

    static var deviceSupportLabel: String {
        #if targetEnvironment(simulator)
        return "模拟器不支持实时补帧"
        #else
        if #available(iOS 26.0, *) {
            return VTLowLatencyFrameInterpolationConfiguration.isSupported ? "支持实时补帧" : "当前设备不支持"
        }
        return "需要 iOS 26 及以上"
        #endif
    }

    static var systemLabel: String {
        "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
    }

    static func loadMediaInfo(url: URL) async -> Result<FrameInterpolationMediaInfo, FrameInterpolationFallbackReason> {
        if Task.isCancelled { return .failure(.metadataTimeout) }
        let asset = AVURLAsset(url: url)
        do {
            let tracks = try await asset.loadTracks(withMediaType: .video)
            if Task.isCancelled { return .failure(.metadataTimeout) }
            guard let track = tracks.first else { return .failure(.noVideoTrack) }

            async let fpsValue: Float = track.load(.nominalFrameRate)
            async let minFrameDurationValue: CMTime = track.load(.minFrameDuration)
            async let naturalSizeValue: CGSize = track.load(.naturalSize)
            async let transformValue: CGAffineTransform = track.load(.preferredTransform)
            async let descriptionsValue: [CMFormatDescription] = track.load(.formatDescriptions)
            let (fps, minFrameDuration, naturalSize, transform, descriptions) = try await (
                fpsValue, minFrameDurationValue, naturalSizeValue, transformValue, descriptionsValue
            )
            if Task.isCancelled { return .failure(.metadataTimeout) }

            var width = 0
            var height = 0
            var hdr: String?
            for description in descriptions {
                let dimensions = CMVideoFormatDescriptionGetDimensions(description)
                if dimensions.width > 0, dimensions.height > 0, width == 0, height == 0 {
                    width = Int(dimensions.width)
                    height = Int(dimensions.height)
                }
                if hdr == nil {
                    hdr = hdrDescription(for: description)
                }
            }
            if width == 0 || height == 0 {
                let rotated = abs(transform.b) > abs(transform.a) || abs(transform.c) > abs(transform.d)
                let naturalWidth = Int(abs(naturalSize.width).rounded())
                let naturalHeight = Int(abs(naturalSize.height).rounded())
                width = rotated ? naturalHeight : naturalWidth
                height = rotated ? naturalWidth : naturalHeight
            }
            guard width > 0, height > 0 else {
                return .failure(.metadataFailed("无法读取视频尺寸"))
            }
            // Variable-frame-rate files often report nominalFrameRate == 0. Derive a usable
            // rate from the minimum frame duration (or default to 30) instead of refusing them.
            var resolvedFPS = Double(fps)
            if !(resolvedFPS.isFinite && resolvedFPS > 0),
               minFrameDuration.isValid, minFrameDuration.seconds.isFinite, minFrameDuration.seconds > 0 {
                resolvedFPS = 1.0 / minFrameDuration.seconds
            }
            if !(resolvedFPS.isFinite && resolvedFPS > 0 && resolvedFPS < 1000) {
                resolvedFPS = 30.0
            }
            return .success(FrameInterpolationMediaInfo(
                width: width,
                height: height,
                nominalFrameRate: resolvedFPS,
                preferredTransform: transform,
                hdrDescription: hdr
            ))
        } catch is CancellationError {
            return .failure(.metadataTimeout)
        } catch {
            if Task.isCancelled { return .failure(.metadataTimeout) }
            return .failure(.metadataFailed(error.localizedDescription))
        }
    }

    private static func hdrDescription(for description: CMFormatDescription) -> String? {
        let extensions = CMFormatDescriptionGetExtensions(description) as? [String: Any] ?? [:]
        if let transfer = extensions[kCVImageBufferTransferFunctionKey as String] as? String {
            if transfer == kCVImageBufferTransferFunction_ITU_R_2100_HLG as String { return "HLG HDR" }
            if transfer == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String { return "PQ HDR" }
        }
        if let primaries = extensions[kCVImageBufferColorPrimariesKey as String] as? String,
           primaries == kCVImageBufferColorPrimaries_ITU_R_2020 as String {
            return "广色域 HDR（BT.2020）"
        }
        if extensions[kCVImageBufferMasteringDisplayColorVolumeKey as String] != nil
            || extensions[kCVImageBufferContentLightLevelInfoKey as String] != nil {
            return "HDR 元数据"
        }
        let subType = CMFormatDescriptionGetMediaSubType(description)
        let dolbyVisionSubTypes: [UInt32] = [0x64766831, 0x64766865, 0x64766131, 0x64766176]
        if dolbyVisionSubTypes.contains(subType) { return "Dolby Vision" }
        if let atoms = extensions["SampleDescriptionExtensionAtoms"] as? [String: Any],
           atoms.keys.contains(where: { $0 == "dvcC" || $0 == "dvvC" || $0 == "dvh1" || $0 == "dvhe" }) {
            return "Dolby Vision"
        }
        return nil
    }
}

#if !targetEnvironment(simulator)
@available(iOS 26.0, *)
private final class FrameInterpolationStartOperation: @unchecked Sendable {
    private let processor: VTFrameProcessor
    private let configuration: VTLowLatencyFrameInterpolationConfiguration

    init(processor: VTFrameProcessor, configuration: VTLowLatencyFrameInterpolationConfiguration) {
        self.processor = processor
        self.configuration = configuration
    }

    func start() throws {
        try processor.startSession(configuration: configuration)
    }
}
#endif

@available(iOS 26.0, *)
@MainActor
final class FrameInterpolator: FrameInterpolationEngineProtocol {
#if targetEnvironment(simulator)
    var onEvent: ((FrameInterpolationEngineEvent) -> Void)?

    func prepare(width: Int, height: Int) async -> Result<FrameInterpolationPreparation, FrameInterpolationFallbackReason> {
        .failure(.configurationUnavailable)
    }

    func attach(videoOutput: AVPlayerItemVideoOutput, layer: AVSampleBufferDisplayLayer) {}
    func update(itemTime: CMTime) {}
    func reset() {}
    func stop() async {}
#else
    private enum Fault: LocalizedError {
        case missingImageBuffer
        case missingPool
        case missingConfiguration
        case missingParameters
        case failedToCreatePixelBuffer
        case sizeMismatch

        var errorDescription: String? {
            switch self {
            case .missingImageBuffer: return "缺少图像帧"
            case .missingPool: return "缺少像素缓冲池"
            case .missingConfiguration: return "缺少补帧配置"
            case .missingParameters: return "无法创建补帧参数"
            case .failedToCreatePixelBuffer: return "无法创建目标像素缓冲"
            case .sizeMismatch: return "视频帧尺寸与补帧会话配置不一致"
            }
        }
    }

    var onEvent: ((FrameInterpolationEngineEvent) -> Void)?

    private let numberOfInterpolatedFrames = 1
    private var processor: VTFrameProcessor?
    private var pixelBufferPool: CVPixelBufferPool?
    private var configuredSize = CGSize.zero
    private var frameProcessorActive = false
    private var videoOutput: AVPlayerItemVideoOutput?
    private var layer: AVSampleBufferDisplayLayer?
    private var previousSampleBuffer: CMSampleBuffer?
    private var pendingSampleBuffer: CMSampleBuffer?
    private var pendingEnqueues: [CMSampleBuffer] = []
    private var waitingForRenderer = false
    private var processingTask: Task<Void, Never>?
    private var generation = 0
    private var stopped = false
    private var stats = FrameInterpolationStats()
    private var lastStatsNotifyTime: CFTimeInterval = 0
    private let enqueueQueue = DispatchQueue(label: "local.mediakit.frame-interpolation")

    func prepare(width: Int, height: Int) async -> Result<FrameInterpolationPreparation, FrameInterpolationFallbackReason> {
        guard width > 0, height > 0 else { return .failure(.configurationUnavailable) }
        guard let configuration = VTLowLatencyFrameInterpolationConfiguration(
            frameWidth: width,
            frameHeight: height,
            numberOfInterpolatedFrames: numberOfInterpolatedFrames
        ) else {
            return .failure(.configurationUnavailable)
        }

        let supported = configuration.supportedPixelFormats
        let preferredFormats: [OSType] = [
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        ]
        let pixelFormat: OSType
        if let match = preferredFormats.first(where: { supported.contains($0) }) {
            pixelFormat = match
        } else if let first = supported.first {
            pixelFormat = first
        } else {
            pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        }

        var destinationAttributes: [String: Any] = [:]
        for (key, value) in configuration.destinationPixelBufferAttributes {
            destinationAttributes[key] = value
        }
        let pool: CVPixelBufferPool
        do {
            pool = try createPixelBufferPool(for: destinationAttributes)
        } catch {
            return .failure(.configurationUnavailable)
        }

        let processor = VTFrameProcessor()
        let startOperation = FrameInterpolationStartOperation(processor: processor, configuration: configuration)
        let startError: String? = await Task.detached(priority: .userInitiated) { () -> String? in
            do {
                try startOperation.start()
                return nil
            } catch {
                return error.localizedDescription
            }
        }.value
        if let startError {
            return .failure(.sessionStartFailed(startError))
        }

        self.processor = processor
        self.pixelBufferPool = pool
        self.configuredSize = CGSize(width: width, height: height)
        self.frameProcessorActive = true
        self.stopped = false
        self.generation += 1

        let formatName = fourCCString(pixelFormat)
        let supportedNames = supported.map { fourCCString($0) }.joined(separator: "/")
        let summary = "源尺寸 \(width)×\(height)，像素格式 \(formatName)，支持格式 \(supportedNames.isEmpty ? "默认" : supportedNames)"
        return .success(FrameInterpolationPreparation(
            pixelFormat: pixelFormat,
            pixelFormatName: formatName,
            summary: summary
        ))
    }

    func attach(videoOutput: AVPlayerItemVideoOutput, layer: AVSampleBufferDisplayLayer) {
        self.videoOutput = videoOutput
        self.layer = layer
        self.stopped = false
        generation += 1
        pendingSampleBuffer = nil
        previousSampleBuffer = nil
        let renderer = layer.sampleBufferRenderer
        enqueueQueue.async { [weak self] in
            self?.pendingEnqueues.removeAll()
            self?.waitingForRenderer = false
            renderer.stopRequestingMediaData()
            renderer.flush(removingDisplayedImage: true, completionHandler: nil)
        }
    }

    func update(itemTime: CMTime) {
        guard !stopped, frameProcessorActive, let output = videoOutput else { return }
        var queryTime = itemTime
        if !queryTime.isValid || !queryTime.seconds.isFinite {
            queryTime = output.itemTime(forHostTime: CACurrentMediaTime())
        }
        guard queryTime.isValid, queryTime.seconds.isFinite else { return }
        guard output.hasNewPixelBuffer(forItemTime: queryTime) else { return }
        var displayTime = CMTime.invalid
        guard let pixelBuffer = output.copyPixelBuffer(forItemTime: queryTime, itemTimeForDisplay: &displayTime) else { return }
        let pts = (displayTime.isValid && displayTime.seconds.isFinite) ? displayTime : queryTime
        guard let sampleBuffer = try? CMSampleBuffer.makeVideoSampleBuffer(from: pixelBuffer, itemTime: pts) else { return }
        submit(sampleBuffer)
    }

    private func submit(_ sampleBuffer: CMSampleBuffer) {
        guard !stopped else { return }
        if processingTask != nil {
            if pendingSampleBuffer != nil {
                stats.droppedSourceFrameCount += 1
            }
            pendingSampleBuffer = sampleBuffer
            return
        }
        startProcessing(sampleBuffer)
    }

    private func startProcessing(_ sampleBuffer: CMSampleBuffer) {
        let token = generation
        processingTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.process(sampleBuffer, token: token)
            self.processingTask = nil
            guard let pending = self.pendingSampleBuffer else { return }
            self.pendingSampleBuffer = nil
            if !self.stopped {
                self.submit(pending)
            }
        }
    }

    private func process(_ sampleBuffer: CMSampleBuffer, token: Int) async {
        guard token == generation, !stopped, let processor else { return }
        stats.sourceFrameCount += 1
        guard let previous = previousSampleBuffer else {
            previousSampleBuffer = sampleBuffer
            enqueue(sampleBuffer)
            notifyStats(force: true)
            return
        }
        let delta = CMTimeSubtract(sampleBuffer.presentationTimeStamp, previous.presentationTimeStamp)
        let deltaSeconds = delta.seconds
        guard delta.isValid, deltaSeconds.isFinite, deltaSeconds > 0, deltaSeconds < 0.25 else {
            if delta.isValid, deltaSeconds.isFinite, deltaSeconds <= 0 {
                // Never send a backwards timestamp to AVSampleBufferDisplayLayer; that stalls playback.
                previousSampleBuffer = sampleBuffer
                stats.droppedSourceFrameCount += 1
                notifyStats()
                return
            }
            previousSampleBuffer = sampleBuffer
            enqueue(sampleBuffer)
            notifyStats()
            return
        }
        do {
            guard token == generation else { return }
            guard let previousImage = previous.imageBuffer else { throw Fault.missingImageBuffer }
            guard let nextImage = sampleBuffer.imageBuffer else { throw Fault.missingImageBuffer }
            let sourceWidth = CVPixelBufferGetWidth(nextImage)
            let sourceHeight = CVPixelBufferGetHeight(nextImage)
            guard Int(configuredSize.width) == sourceWidth, Int(configuredSize.height) == sourceHeight else {
                throw Fault.sizeMismatch
            }
            guard let pool = pixelBufferPool else { throw Fault.missingPool }

            let previousPTS = previous.presentationTimeStamp
            let nextPTS = sampleBuffer.presentationTimeStamp
            let midSeconds = (previousPTS.seconds + nextPTS.seconds) / 2
            let midPTS = CMTime(seconds: midSeconds, preferredTimescale: 120000)
            guard let previousFrame = VTFrameProcessorFrame(buffer: previousImage, presentationTimeStamp: previousPTS),
                  let nextFrame = VTFrameProcessorFrame(buffer: nextImage, presentationTimeStamp: nextPTS) else {
                throw Fault.missingImageBuffer
            }
            let destinationPixelBuffer = try makePixelBuffer(from: pool)
            CVBufferPropagateAttachments(nextImage, destinationPixelBuffer)
            guard let destinationFrame = VTFrameProcessorFrame(buffer: destinationPixelBuffer, presentationTimeStamp: midPTS) else {
                throw Fault.failedToCreatePixelBuffer
            }
            guard let parameters = VTLowLatencyFrameInterpolationParameters(
                sourceFrame: nextFrame,
                previousFrame: previousFrame,
                interpolationPhase: [0.5],
                destinationFrames: [destinationFrame]
            ) else { throw Fault.missingParameters }

            let startedAt = CACurrentMediaTime()
            for try await readOnlyFrame in processor.process(parameters: parameters) {
                guard token == generation, !stopped else { return }
                let outputTime = (readOnlyFrame.timeStamp.isValid && readOnlyFrame.timeStamp.seconds.isFinite)
                    ? readOnlyFrame.timeStamp : midPTS
                let output = try readOnlyFrame.frame.withUnsafeBuffer { pixelBuffer in
                    try CMSampleBuffer.makeVideoSampleBuffer(from: pixelBuffer, itemTime: outputTime)
                }
                stats.interpolatedFrameCount += 1
                enqueue(output)
            }
            guard token == generation, !stopped else { return }
            let elapsed = (CACurrentMediaTime() - startedAt) * 1000
            stats.lastLatencyMilliseconds = elapsed
            stats.averageLatencyMilliseconds = stats.averageLatencyMilliseconds == 0
                ? elapsed
                : stats.averageLatencyMilliseconds * 0.85 + elapsed * 0.15
            stats.consecutiveFailures = 0
            enqueue(sampleBuffer)
            previousSampleBuffer = sampleBuffer
            notifyStats()
        } catch {
            guard token == generation, !stopped else { return }
            stats.failedFrameCount += 1
            stats.consecutiveFailures += 1
            enqueue(sampleBuffer)
            previousSampleBuffer = sampleBuffer
            notifyStats(force: true)
            if stats.consecutiveFailures >= 3 {
                stats.consecutiveFailures = 0
                let w = Int(configuredSize.width)
                let h = Int(configuredSize.height)
                if w * h > 1920 * 1080 || Self.isUnsupportedResolutionError(error) {
                    onEvent?(.resolutionUnsupported(width: w, height: h))
                } else {
                    onEvent?(.runtimeFailure(error.localizedDescription))
                }
            }
        }
    }

    private static func isUnsupportedResolutionError(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == "VTFrameProcessorErrorDomain" && ns.code == -19730 { return true }
        return ns.localizedDescription.lowercased().contains("processor is not initialized")
    }

    private func notifyStats(force: Bool = false) {
        let now = CACurrentMediaTime()
        guard force || now - lastStatsNotifyTime >= 0.2 else { return }
        lastStatsNotifyTime = now
        onEvent?(.stats(stats))
    }

    func reset() {
        generation += 1
        pendingSampleBuffer = nil
        previousSampleBuffer = nil
        guard let renderer = layer?.sampleBufferRenderer else { return }
        enqueueQueue.async { [weak self] in
            self?.pendingEnqueues.removeAll()
            self?.waitingForRenderer = false
            renderer.stopRequestingMediaData()
            renderer.flush(removingDisplayedImage: true, completionHandler: nil)
        }
    }

    func stop() async {
        stopped = true
        generation += 1
        pendingSampleBuffer = nil
        previousSampleBuffer = nil
        let task = processingTask
        processingTask = nil
        task?.cancel()
        if let task { _ = await task.value }
        if let renderer = layer?.sampleBufferRenderer {
            enqueueQueue.sync {
                pendingEnqueues.removeAll()
                waitingForRenderer = false
                renderer.stopRequestingMediaData()
                renderer.flush(removingDisplayedImage: true, completionHandler: nil)
            }
        }
        if frameProcessorActive {
            processor?.endSession()
            frameProcessorActive = false
        }
        processor = nil
        pixelBufferPool = nil
        configuredSize = .zero
        videoOutput = nil
        layer = nil
        onEvent = nil
    }

    private func enqueue(_ sampleBuffer: CMSampleBuffer) {
        enqueueQueue.async { [weak self] in
            self?.enqueueOnQueue(sampleBuffer)
        }
    }

    /// All renderer.enqueue calls are serialized on enqueueQueue in strict FIFO PTS order.
    /// Previously multiple requestMediaDataWhenReady callbacks could enqueue old frames after newer
    /// ones, which made AVSampleBufferDisplayLayer freeze or stutter (looked like interpolation
    /// "sometimes not working").
    private func enqueueOnQueue(_ sampleBuffer: CMSampleBuffer) {
        guard !stopped, let renderer = layer?.sampleBufferRenderer else { return }
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            pendingEnqueues.removeAll()
            DispatchQueue.main.async { [weak self] in self?.onEvent?(.rendererNeedsFlush) }
            return
        }
        pendingEnqueues.append(sampleBuffer)
        if pendingEnqueues.count > 6 {
            pendingEnqueues.removeFirst()
        }
        drainEnqueuesOnQueue()
    }

    private func drainEnqueuesOnQueue() {
        guard let renderer = layer?.sampleBufferRenderer else { return }
        while !pendingEnqueues.isEmpty, renderer.isReadyForMoreMediaData {
            let next = pendingEnqueues.removeFirst()
            renderer.enqueue(next)
            if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
                pendingEnqueues.removeAll()
                waitingForRenderer = false
                renderer.stopRequestingMediaData()
                DispatchQueue.main.async { [weak self] in self?.onEvent?(.rendererNeedsFlush) }
                return
            }
        }
        if pendingEnqueues.isEmpty {
            if waitingForRenderer {
                waitingForRenderer = false
                renderer.stopRequestingMediaData()
            }
        } else if !waitingForRenderer {
            waitingForRenderer = true
            renderer.requestMediaDataWhenReady(on: enqueueQueue) { [weak self] in
                self?.drainEnqueuesOnQueue()
            }
        }
    }

    private func createPixelBufferPool(for attributes: [String: Any]) throws -> CVPixelBufferPool {
        let poolAttributes = [kCVPixelBufferPoolMinimumBufferCountKey as String: 4] as NSDictionary
        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttributes, attributes as NSDictionary, &pool)
        guard status == kCVReturnSuccess, let pool else { throw Fault.missingPool }
        return pool
    }

    private func makePixelBuffer(from pool: CVPixelBufferPool) throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer)
        guard status == kCVReturnSuccess, let pixelBuffer else { throw Fault.failedToCreatePixelBuffer }
        return pixelBuffer
    }
#endif
}

private extension CMSampleBuffer {
    static func makeVideoSampleBuffer(from pixelBuffer: CVPixelBuffer, itemTime: CMTime) throws -> CMSampleBuffer {
        var formatDescription: CMFormatDescription?
        let formatStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDescription
        )
        guard formatStatus == noErr, let formatDescription else {
            throw NSError(domain: "MediaKit.FrameInterpolation", code: Int(formatStatus), userInfo: nil)
        }
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: itemTime,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else {
            throw NSError(domain: "MediaKit.FrameInterpolation", code: Int(status), userInfo: nil)
        }
        return sampleBuffer
    }
}

private struct FrameInterpolationPlan {
    let width: Int
    let height: Int
    let pixelFormat: OSType
    let sourceFPS: Double
    let summary: String
}

private enum PanMode {
    case none
    case undecided
    case seek
    case brightness
    case volume
}

final class InterpolatedMoviePlayerController: UIViewController, UIGestureRecognizerDelegate, UIDocumentPickerDelegate {
    var onClose: (() -> Void)?
    var onSwitchToSystem: ((CMTime) -> Void)?
    var onSwitchToUniversal: ((LocalPlayerHandoffState) -> Void)?
    var onAutoFallbackToUniversal: ((LocalPlayerHandoffState, String) -> Void)?
    var onSelectMedia: ((URL, LocalPlayerHandoffState) -> Void)?
    var initialStartTime: CMTime?
    private var pendingStartTime: CMTime?

    private let url: URL
    private let startLandscape: Bool
    private let playlistURLs: [URL]
    private let autoFallbackToUniversalEnabled: Bool
    private var initialState: LocalPlayerHandoffState
    private let player = AVPlayer()
    private let playerLayer = AVPlayerLayer()
    private let displayLayer = AVSampleBufferDisplayLayer()
    private var interpolator: (any FrameInterpolationEngineProtocol)?
    private var interpolationPlan: FrameInterpolationPlan?
    private var interpolationStopTask: Task<Void, Never>?
    private var interpolationRecoveryTask: Task<Void, Never>?
    private var prepareTask: Task<Void, Never>?

    private var timebase: CMTimebase?
    private var videoOutput: AVPlayerItemVideoOutput?
    private var displayLink: CADisplayLink?
    private var healthTimer: Timer?
    private var controlsTimer: Timer?
    private var toastTimer: Timer?
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var jumpObserver: NSObjectProtocol?
    private var backgroundObserver: NSObjectProtocol?
    private var foregroundObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?

    private var started = false
    private var didStop = false
    private var didReachEnd = false
    private var hasStartedPlayer = false
    private var sliderDragging = false
    private var isPanSeeking = false
    private var isPreparingInterpolation = false
    private var didAttemptRendererRecovery = false
    private var isLocked = false
    private var controlsVisible = false
    private var isStatusPanelVisible = false
    private var isLongPressing = false
    private var lastTimeControlStatus: AVPlayer.TimeControlStatus = .paused
    private var playbackRate: Double = 1.0
    private var longPressPreviousRate: Double = 1.0
    private var videoTransform = CGAffineTransform.identity
    private var videoDelay = CMTime(seconds: 0.05, preferredTimescale: 600)
    private var status = FrameInterpolationStatus()
    private var lastDiagnosticsTime: CFTimeInterval = 0
    private var lastChipTitle = ""
    private var lastChipColor: UIColor?
    private var lastPressureCheckTime: CFTimeInterval = 0
    private var pipelineGeneration = 0
    private var panMode: PanMode = .none
    private var panStartLocation: CGPoint = .zero
    private var panStartTime: Double = 0
    private var panSeekTarget: Double = 0
    private var panStartVolume: Double = 1
    private var panStartBrightness: Double = 1
    private var originalBrightness: CGFloat?
    private var didChangeBrightness = false
    private var lastNonZeroVolume: Float = 1
    private var wasPlayingBeforeInterruption = false
    private var playerScene: UIWindowScene?
    private var originalOrientationMask: UIInterfaceOrientationMask?
    private var didApplyInitialOrientation = false
    private var isLandscapePresentation = false

    private let controlsContainer = UIView()
    private let subtitleOverlay = LocalSubtitleOverlayUIView()
    private let topGradient = CAGradientLayer()
    private let bottomGradient = CAGradientLayer()
    private let closeButton = UIButton(type: .system)
    private let moreButton = UIButton(type: .system)
    private let subtitleButton = UIButton(type: .system)
    private let audioButton = UIButton(type: .system)
    private let rotateButton = UIButton(type: .system)
    private let titleLabel = UILabel()
    private let playButton = UIButton(type: .system)
    private let skipBackButton = UIButton(type: .system)
    private let skipForwardButton = UIButton(type: .system)
    private let prevButton = UIButton(type: .system)
    private let nextButton = UIButton(type: .system)
    private let muteButton = UIButton(type: .system)
    private let lockButton = UIButton(type: .system)
    private let speedButton = UIButton(type: .system)
    private let statusChip = UIButton(type: .system)
    private let slider = UISlider()
    private let volumeSlider = UISlider()
    private let currentLabel = UILabel()
    private let durationLabel = UILabel()
    private let spinner = UIActivityIndicatorView(style: .large)
    private let toastLabel = UILabel()
    private let statusPanel = UIView()
    private let statusDetailView = UITextView()
    private let statusPanelCloseButton = UIButton(type: .system)

    // Full-featured player state (subtitles, audio, playlist, playback helpers).
    private let model = InterpolationPlayerModel()
    private let legibleOutput = AVPlayerItemLegibleOutput(mediaSubtypesForNativeRepresentation: [])
    private let legibleDelegate = InterpolationLegibleOutputDelegate()
    private var legibleGroup: AVMediaSelectionGroup?
    private var legibleOptions: [AVMediaSelectionOption] = []
    private var audioGroup: AVMediaSelectionGroup?
    private var audioOptions: [AVMediaSelectionOption] = []
    private var externalSubtitleMatches: [MediaFileSupport.SubtitleMatch] = []
    private var externalSubtitleDocs: [String: LocalParsedSubtitleDocument] = [:]
    private var activeExternalSubtitleURL: URL?
    private var activeExternalSubtitleDoc: LocalParsedSubtitleDocument?
    private var activeSecondaryExternalURL: URL?
    private var activeSecondaryExternalDoc: LocalParsedSubtitleDocument?
    private var selectedSubtitleID: String?
    private var selectedSecondarySubtitleID: String?
    private var legibleCues: [LocalOverlayCue] = []
    private var subtitleLoadGeneration = 0
    private var secondaryLoadGeneration = 0
    private var activeAudioOptionIndex: Int?
    private var pendingEmbeddedHandoff: (name: String?, language: String?)?
    private var awaitingEmbeddedResolution = false
    private var subtitleDelay: Double = 0
    private var subtitleFontScale: Double = 1
    private var isSubtitleOff = false
    private var didApplyInitialSubtitle = false
    private var selectionTask: Task<Void, Never>?
    private var aspectMode: LocalAspectMode = .fit
    private var zoomScale: CGFloat = 1
    private var repeatMode: LocalRepeatMode = .off
    private var abStart: Double?
    private var abEnd: Double?
    private var sleepTimer: Timer?
    private var sleepDeadline: Date?
    private var sleepDuration: TimeInterval?
    private var lastProgressSave: CFTimeInterval = 0
    private var savedRecord: PlaybackProgressRecord?
    private var didPrepareFallbackToUniversal = false
    private var isAutoNextTransition = false
    private var lastAspectApplied: (LocalAspectMode, CGFloat)?
    private var lastPlaylistAvailability = false

    convenience init(url: URL, startLandscape: Bool = false) {
        self.init(url: url, startLandscape: startLandscape, playlist: [], initialState: nil, autoFallbackToUniversal: false)
    }

    init(url: URL, startLandscape: Bool = false, playlist: [URL] = [],
         initialState: LocalPlayerHandoffState? = nil, autoFallbackToUniversal: Bool = true) {
        self.url = url
        self.startLandscape = startLandscape
        self.playlistURLs = playlist.isEmpty ? MediaFileSupport.siblingVideos(for: url) : playlist
        self.autoFallbackToUniversalEnabled = autoFallbackToUniversal
        self.initialState = initialState ?? LocalPlayerHandoffState()
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        UIDevice.current.userInterfaceIdiom == .pad ? .all : .allButUpsideDown
    }

    override var prefersStatusBarHidden: Bool { true }

    override var prefersHomeIndicatorAutoHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        modalPresentationCapturesStatusBarAppearance = true
        originalBrightness = UIScreen.main.brightness
        prepareInitialStateBeforeSetup()
        setupDisplayLayer()
        setupSubtitleOverlay()
        setupPlayer()
        setupControls()
        wireModelCallbacks()
        updateTimeUI(.zero)
        updateVolumeUI()
        updateSpeedButton()
        updateLockButton()
        updateRotateButton()
        refreshPlaylistButtons()
        updateStatusUI(forceRecord: false)
        refreshPanelModel()
        updateSubtitleOverlay(at: 0)
        controlsContainer.alpha = 0
        controlsContainer.isHidden = true
        controlsVisible = false
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        playerScene = view.window?.windowScene
        applyInitialOrientationIfNeeded()
        // Surface the controls as soon as the player is on screen: preparing the model can take a
        // moment, and the viewer still needs a working close / more button during that time.
        if !isLocked { showControls() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutVideoLayer()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        savePlaybackProgress(force: true)
        stopPlayback()
    }

    func startPlayback() {
        guard !started else { return }
        started = true
        activateAudioSession()
        status = FrameInterpolationStatus(phase: .checking, sourceFPS: nil, resolution: nil, stats: .init(), message: nil)
        updateStatusUI(forceRecord: false)
        updateSpinner()
        startHealthTimer()
        prepareTask = Task { @MainActor [weak self] in
            await self?.prepareAndPlay()
        }
        if let initialStartTime, initialStartTime.isValid, initialStartTime.seconds.isFinite, initialStartTime.seconds > 0 {
            pendingStartTime = initialStartTime
            self.initialStartTime = nil
        }
        applyPendingStartTimeIfReady()
    }

    private func prepareInitialStateBeforeSetup() {
        let defaults = UserDefaults.standard
        let handoff = initialState
        savedRecord = PlaybackHistoryStore.shared.progress(for: url)
        let freshOpen = !(handoff.time.isFinite && handoff.time > 0.05)
        if !freshOpen {
            pendingStartTime = CMTime(seconds: handoff.time, preferredTimescale: 600)
        } else if defaults.bool(forKey: PlayerPreferenceKey.resumePlayback),
                  let rec = savedRecord,
                  let resume = PlaybackHistoryStore.resumeTarget(for: rec), resume > 0 {
            pendingStartTime = CMTime(seconds: resume, preferredTimescale: 600)
        }
        subtitleDelay = handoff.subtitleDelay.isFinite ? handoff.subtitleDelay : 0
        let defaultScale = defaults.double(forKey: PlayerPreferenceKey.subtitleFontScale)
        let handoffScale = handoff.subtitleFontScale
        if handoffScale.isFinite && handoffScale > 0.2 && abs(handoffScale - 1.0) > 0.001 {
            subtitleFontScale = min(2.0, max(0.6, handoffScale))
        } else {
            subtitleFontScale = defaultScale > 0.2 ? min(2.0, max(0.6, defaultScale)) : 1.0
        }
        playbackRate = min(2.0, max(0.25, handoff.rate.isFinite && handoff.rate > 0 ? handoff.rate : 1.0))
        if freshOpen, abs(playbackRate - 1.0) < 0.001, let rec = savedRecord,
           rec.playbackRate.isFinite, rec.playbackRate > 0 {
            playbackRate = min(2.0, max(0.25, rec.playbackRate))
        }
        aspectMode = handoff.aspectMode
        let initialZoom = handoff.zoomScale > 0.2 ? min(3.0, handoff.zoomScale) : 1.0
        zoomScale = CGFloat(initialZoom)
        prepareExternalSubtitleOptions()
    }

    private func prepareExternalSubtitleOptions() {
        let raw = UserDefaults.standard.string(forKey: PlayerPreferenceKey.preferredSubtitleLanguage) ?? "zh"
        let lang = raw == "none" ? "" : raw
        var matches = MediaFileSupport.externalSubtitles(for: url, preferredLanguage: lang)
        func appendExtra(_ candidate: URL?) {
            guard let candidate, FileManager.default.fileExists(atPath: candidate.path) else { return }
            let path = candidate.standardizedFileURL.path
            guard !matches.contains(where: { $0.url.standardizedFileURL.path == path }) else { return }
            matches.append(MediaFileSupport.SubtitleMatch(
                url: candidate, suffix: "", label: "已导入字幕", languageCode: nil, isExactStem: false
            ))
        }
        appendExtra(initialState.externalSubtitleURL)
        appendExtra(initialState.secondaryExternalSubtitleURL)
        appendExtra(savedRecord?.externalSubtitleURL(
            videoURL: url, documentsURL: PlaybackHistoryStore.defaultDocumentsURL, sidecars: matches
        ))
        externalSubtitleMatches = matches
        applyInitialSubtitleSelection()
    }

    private func setupSubtitleOverlay() {
        subtitleOverlay.translatesAutoresizingMaskIntoConstraints = false
        subtitleOverlay.isUserInteractionEnabled = false
        subtitleOverlay.backgroundColor = .clear
        subtitleOverlay.fontScale = subtitleFontScale
        subtitleOverlay.controlsVisible = false
        subtitleOverlay.bottomBarHeight = 46
        view.addSubview(subtitleOverlay)
        NSLayoutConstraint.activate([
            subtitleOverlay.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            subtitleOverlay.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            subtitleOverlay.topAnchor.constraint(equalTo: view.topAnchor),
            subtitleOverlay.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    /// 从全能/系统播放器切回、或带进度续播时，等 AVPlayerItem 就绪后再 seek，避免准备阶段 seek 被丢弃。
    private func applyPendingStartTimeIfReady() {
        guard let target = pendingStartTime, let item = player.currentItem, item.status == .readyToPlay else { return }
        pendingStartTime = nil
        let tolerance = CMTime(seconds: 0.5, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.syncTimebaseTime()
                self.updateTimeUI(self.player.currentTime())
            }
        }
    }

    // MARK: - Full-featured playback helpers (subtitles / audio / playlist / tools)

    private func wireModelCallbacks() {
        model.onSelectSubtitle = { [weak self] id in self?.selectSubtitle(id: id) }
        model.onSelectSecondarySubtitle = { [weak self] id in self?.selectSecondarySubtitle(id: id) }
        model.onSetSubtitleDelay = { [weak self] value in self?.setSubtitleDelay(value) }
        model.onSetSubtitleFontScale = { [weak self] value in self?.setSubtitleFontScale(value) }
        model.onImportSubtitle = { [weak self] in self?.presentSubtitleImporter() }
        model.onSelectAudio = { [weak self] id in
            guard let self, let idx = Int(id.replacingOccurrences(of: "audio-", with: "")) else { return }
            self.selectAudioOption(index: idx)
        }
        model.onSelectPlaylistIndex = { [weak self] idx in self?.playPlaylistItem(index: idx) }
        model.onSetAspect = { [weak self] mode in self?.setAspectMode(mode) }
        model.onSetZoom = { [weak self] value in self?.setZoom(CGFloat(value)) }
        model.onCycleRepeat = { [weak self] in self?.cycleRepeatMode() }
        model.onMarkAB = { [weak self] in self?.markABPoint() }
        model.onClearAB = { [weak self] in self?.clearABLoop() }
        model.onSetSleep = { [weak self] seconds in self?.setSleepTimer(seconds) }
        model.onScreenshot = { [weak self] in self?.captureScreenshot() }
        model.onAddBookmark = { [weak self] in self?.addBookmarkAtCurrentTime() }
        model.onSelectBookmark = { [weak self] bookmark in
            guard let self else { return }
            self.finishPanelAndRun { self.seek(to: bookmark.seconds) }
        }
        model.onDeleteBookmark = { [weak self] bookmark in self?.deleteBookmark(bookmark) }
        model.onSwitchUniversal = { [weak self] in self?.openUniversalPlayer() }
        model.onSwitchSystem = { [weak self] in self?.openSystemPlayer() }
    }

    private func playbackKey() -> String {
        let docs = PlaybackHistoryStore.defaultDocumentsURL
        return MediaFileSupport.relativePath(of: url, under: docs) ?? url.lastPathComponent
    }

    private func subtitleID(forExternalURL target: URL) -> String? {
        let path = target.standardizedFileURL.path
        guard let idx = externalSubtitleMatches.firstIndex(where: { $0.url.standardizedFileURL.path == path }) else { return nil }
        return "ext-\(idx)"
    }

    private func externalURL(forSubtitleID id: String) -> URL? {
        guard id.hasPrefix("ext-"), let idx = Int(id.dropFirst(4)), externalSubtitleMatches.indices.contains(idx) else { return nil }
        return externalSubtitleMatches[idx].url
    }

    private func applyInitialSubtitleSelection() {
        let defaults = UserDefaults.standard
        let handoff = initialState
        let freshOpen = !(handoff.time.isFinite && handoff.time > 0.05)

        if let ext = handoff.externalSubtitleURL, let sid = subtitleID(forExternalURL: ext) {
            selectSubtitle(id: sid, silent: true, skipSave: true)
            return
        }
        if handoff.subtitleIsOff && freshOpen {
            disableSubtitles(silent: true, skipSave: true)
            return
        }
        if freshOpen, let rec = savedRecord {
            if rec.subtitleTrackID == -1 {
                disableSubtitles(silent: true, skipSave: true)
                return
            }
            if let ext = rec.externalSubtitleURL(
                videoURL: url, documentsURL: PlaybackHistoryStore.defaultDocumentsURL, sidecars: externalSubtitleMatches
            ), let sid = subtitleID(forExternalURL: ext) {
                selectSubtitle(id: sid, silent: true, skipSave: true)
                return
            }
        }
        if handoff.embeddedSubtitleLanguage != nil || handoff.embeddedSubtitleName != nil {
            pendingEmbeddedHandoff = (handoff.embeddedSubtitleName, handoff.embeddedSubtitleLanguage)
            awaitingEmbeddedResolution = true
            return
        }
        let autoLoad = defaults.bool(forKey: PlayerPreferenceKey.autoLoadExternalSubtitles)
        let preferExternal = defaults.bool(forKey: PlayerPreferenceKey.preferExternalSubtitles)
        if autoLoad, !externalSubtitleMatches.isEmpty, preferExternal {
            selectSubtitle(id: "ext-0", silent: true, skipSave: true)
        } else if autoLoad {
            awaitingEmbeddedResolution = true
        }
    }

    private func loadPlaybackSelections(for item: AVPlayerItem) {
        selectionTask?.cancel()
        let asset = item.asset
        selectionTask = Task { @MainActor [weak self] in
            async let audioGroupValue = try? await asset.loadMediaSelectionGroup(for: .audible)
            async let legibleGroupValue = try? await asset.loadMediaSelectionGroup(for: .legible)
            let (loadedAudio, loadedLegible) = await (audioGroupValue, legibleGroupValue)
            guard let self, self.player.currentItem === item, !Task.isCancelled else { return }
            self.audioGroup = loadedAudio
            self.audioOptions = loadedAudio?.options ?? []
            self.legibleGroup = loadedLegible
            self.legibleOptions = loadedLegible?.options ?? []
            self.applyInitialAudioSelectionIfNeeded()
            self.applyPendingEmbeddedResolution()
            self.refreshPanelModel()
        }
    }

    private func optionLanguage(_ option: AVMediaSelectionOption) -> String? {
        if let tag = option.extendedLanguageTag, !tag.isEmpty { return tag }
        if let code = option.locale?.language.languageCode?.identifier, !code.isEmpty { return code }
        if let raw = option.locale?.identifier, !raw.isEmpty {
            return raw.split(separator: "_").first.map(String.init) ?? raw
        }
        return nil
    }

    private func languagesCompatible(_ a: String?, _ b: String?) -> Bool {
        guard let x = a?.lowercased(), let y = b?.lowercased(), !x.isEmpty, !y.isEmpty else { return false }
        if x == y { return true }
        func norm(_ code: String) -> String {
            switch code.prefix(2) {
            case "ja": return "jpn"
            case "zh": return "chi"
            case "en": return "eng"
            case "ko": return "kor"
            case "fr": return "fra"
            case "de": return "ger"
            case "es": return "spa"
            case "ru": return "rus"
            default: return code
            }
        }
        return norm(x) == norm(y)
    }

    private func audioTitle(_ option: AVMediaSelectionOption, index: Int) -> String {
        if !option.displayName.isEmpty { return option.displayName }
        return "音轨 \(index + 1)"
    }

    private func subtitleTitle(_ option: AVMediaSelectionOption, index: Int) -> String {
        if !option.displayName.isEmpty { return option.displayName }
        return "内封字幕 \(index + 1)"
    }

    private func applyInitialAudioSelectionIfNeeded() {
        guard let item = player.currentItem, !audioOptions.isEmpty else { return }
        let handoff = initialState
        if let lang = handoff.audioTrackLanguage, let hit = audioOptions.firstIndex(where: { languagesCompatible(optionLanguage($0), lang) }) {
            if let name = handoff.audioTrackName, let named = audioOptions.firstIndex(where: {
                languagesCompatible(optionLanguage($0), lang) && $0.displayName == name
            }) {
                selectAudioOption(index: named, silent: true)
            } else {
                selectAudioOption(index: hit, silent: true)
            }
            return
        }
        if let name = handoff.audioTrackName, let named = audioOptions.firstIndex(where: { $0.displayName == name }) {
            selectAudioOption(index: named, silent: true)
            return
        }
        if let group = audioGroup,
           let selected = item.currentMediaSelection.selectedMediaOption(in: group),
           let idx = audioOptions.firstIndex(of: selected) {
            activeAudioOptionIndex = idx
        } else if activeAudioOptionIndex == nil {
            activeAudioOptionIndex = 0
        }
    }

    private func applyPendingEmbeddedResolution() {
        guard !isSubtitleOff, activeExternalSubtitleURL == nil else { return }
        if selectedSubtitleID?.hasPrefix("emb-") == true {
            if let id = selectedSubtitleID, let idx = Int(id.dropFirst(4)), legibleOptions.indices.contains(idx),
               let group = legibleGroup {
                player.currentItem?.select(legibleOptions[idx], in: group)
            }
            return
        }
        if let pending = pendingEmbeddedHandoff, !legibleOptions.isEmpty {
            pendingEmbeddedHandoff = nil
            if let idx = legibleOptions.firstIndex(where: { option in
                if let name = pending.name, !name.isEmpty, option.displayName == name { return true }
                return languagesCompatible(optionLanguage(option), pending.language)
            }) {
                selectSubtitle(id: "emb-\(idx)", silent: true, skipSave: true)
                return
            }
        }
        if awaitingEmbeddedResolution {
            awaitingEmbeddedResolution = false
            let prefRaw = UserDefaults.standard.string(forKey: PlayerPreferenceKey.preferredSubtitleLanguage) ?? "zh"
            let pref = prefRaw == "none" ? "" : prefRaw
            if !pref.isEmpty, let idx = legibleOptions.firstIndex(where: { languagesCompatible(optionLanguage($0), pref) }) {
                selectSubtitle(id: "emb-\(idx)", silent: true, skipSave: true)
            } else if UserDefaults.standard.bool(forKey: PlayerPreferenceKey.autoLoadExternalSubtitles),
                      !externalSubtitleMatches.isEmpty {
                selectSubtitle(id: "ext-0", silent: true, skipSave: true)
            }
        }
    }

    private func selectSubtitle(id: String?, silent: Bool = false, skipSave: Bool = false) {
        guard let id else {
            disableSubtitles(silent: silent, skipSave: skipSave)
            return
        }
        if id.hasPrefix("ext-") {
            guard let idx = Int(id.dropFirst(4)), externalSubtitleMatches.indices.contains(idx) else { return }
            selectExternalSubtitle(index: idx, silent: silent, skipSave: skipSave)
        } else if id.hasPrefix("emb-") {
            guard let idx = Int(id.dropFirst(4)), legibleOptions.indices.contains(idx) else {
                // Embedded options may still be loading; remember the choice.
                selectedSubtitleID = id
                isSubtitleOff = false
                awaitingEmbeddedResolution = true
                refreshPanelModel()
                return
            }
            selectEmbeddedSubtitle(index: idx, silent: silent, skipSave: skipSave)
        }
    }

    private func selectExternalSubtitle(index: Int, silent: Bool, skipSave: Bool) {
        guard externalSubtitleMatches.indices.contains(index) else { return }
        let match = externalSubtitleMatches[index]
        let targetURL = match.url
        let path = targetURL.standardizedFileURL.path
        subtitleLoadGeneration += 1
        let generation = subtitleLoadGeneration
        selectedSubtitleID = "ext-\(index)"
        isSubtitleOff = false
        awaitingEmbeddedResolution = false
        activeExternalSubtitleURL = targetURL
        activeExternalSubtitleDoc = externalSubtitleDocs[path]
        legibleCues = []
        if let group = legibleGroup { player.currentItem?.select(nil, in: group) }
        if let doc = externalSubtitleDocs[path] {
            activeExternalSubtitleDoc = doc
            updateSubtitleOverlay(at: player.currentTime().seconds)
        } else {
            updateSubtitleOverlay(at: player.currentTime().seconds)
            Task { [weak self] in
                let parsed = await Task.detached(priority: .userInitiated) { LocalSubtitleParser.parse(url: targetURL) }.value
                await MainActor.run {
                    guard let self, generation == self.subtitleLoadGeneration,
                          self.activeExternalSubtitleURL?.standardizedFileURL.path == path else { return }
                    if let parsed {
                        self.externalSubtitleDocs[path] = parsed
                        self.activeExternalSubtitleDoc = parsed
                    } else {
                        self.showToast("字幕解析失败：\(targetURL.lastPathComponent)")
                    }
                    self.updateSubtitleOverlay(at: self.player.currentTime().seconds)
                    self.refreshPanelModel()
                }
            }
        }
        refreshPanelModel()
        updateSubtitleOverlay(at: player.currentTime().seconds)
        if !silent { showToast("已切换字幕：\(match.label)") }
        if !skipSave { savePlaybackProgress(force: true) }
    }

    private func selectEmbeddedSubtitle(index: Int, silent: Bool, skipSave: Bool) {
        guard legibleOptions.indices.contains(index) else { return }
        subtitleLoadGeneration += 1
        awaitingEmbeddedResolution = false
        pendingEmbeddedHandoff = nil
        activeExternalSubtitleURL = nil
        activeExternalSubtitleDoc = nil
        legibleCues = []
        isSubtitleOff = false
        selectedSubtitleID = "emb-\(index)"
        if let group = legibleGroup {
            player.currentItem?.select(legibleOptions[index], in: group)
        }
        refreshPanelModel()
        updateSubtitleOverlay(at: player.currentTime().seconds)
        if !silent { showToast("已切换字幕：\(subtitleTitle(legibleOptions[index], index: index))") }
        if !skipSave { savePlaybackProgress(force: true) }
    }

    private func disableSubtitles(silent: Bool, skipSave: Bool) {
        subtitleLoadGeneration += 1
        awaitingEmbeddedResolution = false
        pendingEmbeddedHandoff = nil
        activeExternalSubtitleURL = nil
        activeExternalSubtitleDoc = nil
        legibleCues = []
        selectedSubtitleID = nil
        isSubtitleOff = true
        if let group = legibleGroup {
            player.currentItem?.select(nil, in: group)
        }
        refreshPanelModel()
        updateSubtitleOverlay(at: player.currentTime().seconds)
        if !silent { showToast("已关闭字幕") }
        if !skipSave { savePlaybackProgress(force: true) }
    }

    private func selectSecondarySubtitle(id: String?) {
        guard let id, let url = externalURL(forSubtitleID: id) else {
            secondaryLoadGeneration += 1
            selectedSecondarySubtitleID = nil
            activeSecondaryExternalURL = nil
            activeSecondaryExternalDoc = nil
            updateSubtitleOverlay(at: player.currentTime().seconds)
            refreshPanelModel()
            savePlaybackProgress(force: true)
            return
        }
        if activeExternalSubtitleURL?.standardizedFileURL.path == url.standardizedFileURL.path {
            showToast("副字幕不能与主字幕相同")
            return
        }
        secondaryLoadGeneration += 1
        let generation = secondaryLoadGeneration
        selectedSecondarySubtitleID = id
        activeSecondaryExternalURL = url
        let path = url.standardizedFileURL.path
        if let doc = externalSubtitleDocs[path] {
            activeSecondaryExternalDoc = doc
            updateSubtitleOverlay(at: player.currentTime().seconds)
        } else {
            activeSecondaryExternalDoc = nil
            Task { [weak self] in
                let parsed = await Task.detached(priority: .userInitiated) { LocalSubtitleParser.parse(url: url) }.value
                await MainActor.run {
                    guard let self, generation == self.secondaryLoadGeneration,
                          self.activeSecondaryExternalURL?.standardizedFileURL.path == path else { return }
                    if let parsed {
                        self.externalSubtitleDocs[path] = parsed
                        self.activeSecondaryExternalDoc = parsed
                    } else {
                        self.showToast("副字幕解析失败：\(url.lastPathComponent)")
                    }
                    self.updateSubtitleOverlay(at: self.player.currentTime().seconds)
                    self.refreshPanelModel()
                }
            }
        }
        refreshPanelModel()
        updateSubtitleOverlay(at: player.currentTime().seconds)
        savePlaybackProgress(force: true)
    }

    private func setSubtitleDelay(_ delay: Double) {
        let clamped = max(-10.0, min(10.0, delay))
        subtitleDelay = (clamped * 10).rounded() / 10
        updateSubtitleOverlay(at: player.currentTime().seconds)
        refreshPanelModel()
    }

    private func setSubtitleFontScale(_ scale: Double) {
        subtitleFontScale = max(0.6, min(2.0, scale))
        UserDefaults.standard.set(subtitleFontScale, forKey: PlayerPreferenceKey.subtitleFontScale)
        subtitleOverlay.fontScale = subtitleFontScale
        updateSubtitleOverlay(at: player.currentTime().seconds)
        refreshPanelModel()
    }

    private func presentSubtitleImporter() {
        finishPanelAndRun { [weak self] in
            guard let self else { return }
            let types: [UTType] = ["srt", "ass", "ssa", "vtt"].compactMap { UTType(filenameExtension: $0) } + [.plainText]
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
            picker.delegate = self
            picker.allowsMultipleSelection = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) { [weak self] in
                guard let self, self.presentedViewController == nil else { return }
                self.present(picker, animated: true)
            }
        }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let source = urls.first else { return }
        guard let persisted = LocalMediaImporter.persistSubtitle(source) else {
            showToast("无法导入该字幕文件")
            return
        }
        let newMatch = MediaFileSupport.SubtitleMatch(
            url: persisted, suffix: "", label: "已导入字幕", languageCode: nil, isExactStem: false
        )
        if !externalSubtitleMatches.contains(where: { $0.url.standardizedFileURL.path == persisted.standardizedFileURL.path }) {
            externalSubtitleMatches.append(newMatch)
        }
        if let sid = subtitleID(forExternalURL: persisted) {
            selectSubtitle(id: sid, silent: false)
            showToast("已加载字幕：\(persisted.lastPathComponent)")
        }
    }

    private func handleLegibleStrings(_ strings: [NSAttributedString]) {
        let cues = strings.enumerated().map { idx, attr in
            Self.overlayCue(from: attr, id: "legible-\(idx)")
        }.filter { !$0.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        legibleCues = cues
        if !isSubtitleOff, selectedSubtitleID?.hasPrefix("emb-") == true {
            updateSubtitleOverlay(at: player.currentTime().seconds)
        }
    }

    nonisolated private static func overlayCue(from attributed: NSAttributedString, id: String) -> LocalOverlayCue {
        var runs: [LocalSubtitleRun] = []
        let full = attributed.string as NSString
        attributed.enumerateAttributes(in: NSRange(location: 0, length: attributed.length)) { attrs, range, _ in
            let text = full.substring(with: range)
            guard !text.isEmpty else { return }
            let font = attrs[.font] as? UIFont
            let traits = font?.fontDescriptor.symbolicTraits ?? []
            var red: UInt8?
            var green: UInt8?
            var blue: UInt8?
            if let color = attrs[.foregroundColor] as? UIColor {
                var r: CGFloat = 1, g: CGFloat = 1, b: CGFloat = 1, a: CGFloat = 1
                if color.getRed(&r, green: &g, blue: &b, alpha: &a) {
                    red = UInt8(max(0, min(255, r * 255)))
                    green = UInt8(max(0, min(255, g * 255)))
                    blue = UInt8(max(0, min(255, b * 255)))
                }
            }
            let underline = (attrs[.underlineStyle] as? NSNumber)?.intValue != nil
            let strike = (attrs[.strikethroughStyle] as? NSNumber)?.intValue != nil
            runs.append(LocalSubtitleRun(
                text: text, red: red, green: green, blue: blue,
                isBold: traits.contains(.traitBold), isItalic: traits.contains(.traitItalic),
                isUnderlined: underline, isStruckThrough: strike,
                fontName: nil, fontSize: nil
            ))
        }
        if runs.isEmpty, !attributed.string.isEmpty {
            runs.append(LocalSubtitleRun(text: attributed.string))
        }
        return LocalOverlayCue(
            id: id,
            plainText: attributed.string.replacingOccurrences(of: "\r", with: ""),
            runs: runs,
            alignment: 2,
            position: nil,
            image: nil,
            imagePosition: .zero,
            imageCanvas: .zero
        )
    }

    private func updateSubtitleOverlay(at seconds: Double) {
        let effective = seconds.isFinite ? seconds - subtitleDelay : 0
        var primary: [LocalOverlayCue] = []
        if !isSubtitleOff {
            if selectedSubtitleID?.hasPrefix("ext-") == true, let doc = activeExternalSubtitleDoc {
                primary = LocalSubtitleParser.activeOverlayCues(in: doc, at: effective)
            } else if selectedSubtitleID?.hasPrefix("emb-") == true {
                primary = legibleCues
            }
        }
        var secondary: [LocalOverlayCue] = []
        if let doc = activeSecondaryExternalDoc {
            secondary = LocalSubtitleParser.activeOverlayCues(in: doc, at: effective)
        }
        if let res = status.resolution, res.width > 0, res.height > 0 {
            let quarter = abs(videoTransform.b) > abs(videoTransform.a)
            subtitleOverlay.videoAspect = quarter ? res.height / res.width : res.width / res.height
        }
        let bottomInset: CGFloat = controlsVisible
            ? (view.bounds.height > 500 ? 176 : 188)
            : 46
        subtitleOverlay.update(
            primary: primary,
            secondary: secondary,
            fontScale: subtitleFontScale,
            controlsVisible: controlsVisible,
            aspectMode: aspectMode,
            playResY: CGFloat(activeExternalSubtitleDoc?.playResY ?? 288),
            bottomBarHeight: bottomInset
        )
    }

    private func selectAudioOption(index: Int, silent: Bool = false) {
        guard let group = audioGroup, audioOptions.indices.contains(index) else { return }
        let option = audioOptions[index]
        player.currentItem?.select(option, in: group)
        activeAudioOptionIndex = index
        refreshPanelModel()
        if !silent {
            showToast("已切换音轨：\(audioTitle(option, index: index))")
            savePlaybackProgress(force: true)
        }
    }

    private func setAspectMode(_ mode: LocalAspectMode) {
        aspectMode = mode
        applyAspectAndZoomToLayers()
        updateSubtitleOverlay(at: player.currentTime().seconds)
        refreshPanelModel()
    }

    private func setZoom(_ value: CGFloat) {
        zoomScale = max(1.0, min(3.0, value))
        applyAspectAndZoomToLayers()
        refreshPanelModel()
    }

    private func applyAspectAndZoomToLayers() {
        let gravity: AVLayerVideoGravity
        switch aspectMode {
        case .fit: gravity = .resizeAspect
        case .fill: gravity = .resizeAspectFill
        case .stretch: gravity = .resize
        }
        playerLayer.videoGravity = gravity
        displayLayer.videoGravity = gravity
        layoutVideoLayer()
    }

    @objc private func pinchRecognized(_ gesture: UIPinchGestureRecognizer) {
        guard !isLocked else { return }
        switch gesture.state {
        case .changed:
            let proposed = zoomScale * gesture.scale
            gesture.scale = 1
            setZoom(proposed)
        default:
            break
        }
    }

    private func cycleRepeatMode() {
        switch repeatMode {
        case .off: repeatMode = .list
        case .list: repeatMode = .single
        case .single, .shuffle: repeatMode = .off
        @unknown default: repeatMode = .off
        }
        refreshPanelModel()
        showToast("循环模式：\(repeatMode.title)")
    }

    private func markABPoint() {
        let t = max(0, player.currentTime().seconds)
        if abStart == nil {
            abStart = t
            abEnd = nil
            showToast("已标记 A 点：\(formatTime(t))")
        } else if abEnd == nil {
            guard let a = abStart, t > a + 0.3 else {
                showToast("B 点需要晚于 A 点至少 0.3 秒")
                return
            }
            abEnd = t
            showToast("已标记 B 点：\(formatTime(t))，A-B 循环已开启")
        } else {
            clearABLoop()
            return
        }
        refreshPanelModel()
    }

    private func clearABLoop() {
        abStart = nil
        abEnd = nil
        refreshPanelModel()
        showToast("已清除 A-B 循环")
    }

    private func setSleepTimer(_ duration: TimeInterval?) {
        sleepTimer?.invalidate()
        sleepTimer = nil
        sleepDeadline = nil
        sleepDuration = nil
        guard let duration, duration > 0 else {
            refreshSleepSummary()
            refreshPanelModel()
            return
        }
        sleepDeadline = Date().addingTimeInterval(duration)
        sleepDuration = duration
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshSleepSummary() }
        }
        RunLoop.main.add(timer, forMode: .common)
        sleepTimer = timer
        refreshSleepSummary()
        refreshPanelModel()
        showToast("将在 \(Int((duration / 60).rounded())) 分钟后停止播放")
    }

    private func sleepRemainingText() -> String? {
        guard let deadline = sleepDeadline else { return nil }
        let remaining = max(0, deadline.timeIntervalSinceNow)
        let total = Int(remaining.rounded(.up))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    private func refreshSleepSummary() {
        guard let deadline = sleepDeadline else {
            model.sleepSummary = nil
            return
        }
        if deadline.timeIntervalSinceNow <= 0 {
            sleepTimer?.invalidate()
            sleepTimer = nil
            sleepDeadline = nil
            sleepDuration = nil
            model.sleepSummary = nil
            if isPlaying {
                player.pause()
                updatePlayButton()
                updateSpinner()
                showControls()
            }
            showToast("已按定时关闭播放")
            refreshPanelModel()
            return
        }
        model.sleepSummary = sleepRemainingText()
    }

    private func addBookmarkAtCurrentTime() {
        let t = max(0, player.currentTime().seconds)
        guard t.isFinite else { return }
        PlaybackHistoryStore.shared.addBookmark(relativePath: playbackKey(), seconds: t, label: formatTime(t))
        refreshPanelModel()
        showToast("已添加书签：\(formatTime(t))")
    }

    private func deleteBookmark(_ bookmark: PlaybackBookmark) {
        PlaybackHistoryStore.shared.removeBookmark(id: bookmark.id)
        refreshPanelModel()
    }

    private func savePlaybackProgress(force: Bool = false) {
        guard let item = player.currentItem else { return }
        let duration = item.duration.seconds
        let t = player.currentTime().seconds
        guard duration.isFinite, duration > 0, t.isFinite, t >= 0 else { return }
        let now = CACurrentMediaTime()
        if !force, now - lastProgressSave < 2.0 { return }
        lastProgressSave = now
        let docs = PlaybackHistoryStore.defaultDocumentsURL
        let key = playbackKey()
        let extRef: String? = {
            guard !isSubtitleOff, let ext = activeExternalSubtitleURL else { return nil }
            return PlaybackProgressRecord.makeExternalSubtitleRef(url: ext, videoURL: url, documentsURL: docs)
        }()
        let subtitleMarker: Int? = (isSubtitleOff || selectedSubtitleID == nil) ? -1 : nil
        PlaybackHistoryStore.shared.recordPlayback(
            relativePath: key,
            position: t,
            duration: duration,
            audioTrackID: nil,
            subtitleTrackID: subtitleMarker,
            externalSubtitleRef: extRef,
            clearExternalSubtitle: extRef == nil,
            playbackRate: playbackRate
        )
    }

    private func currentHandoffState() -> LocalPlayerHandoffState {
        var state = LocalPlayerHandoffState()
        let rawTime = player.currentTime().seconds
        state.time = rawTime.isFinite ? max(0, rawTime) : 0
        let rawDuration = player.currentItem?.duration.seconds ?? 0
        state.duration = rawDuration.isFinite && rawDuration > 0 ? rawDuration : 0
        state.rate = playbackRate
        state.volume = Double(player.volume)
        state.isMuted = player.isMuted
        state.aspectMode = aspectMode
        state.zoomScale = Double(zoomScale)
        state.zoomOffset = .zero
        state.externalSubtitleURL = isSubtitleOff ? nil : activeExternalSubtitleURL
        state.secondaryExternalSubtitleURL = activeSecondaryExternalURL
        if let sid = selectedSubtitleID, sid.hasPrefix("emb-"),
           let idx = Int(sid.dropFirst(4)), legibleOptions.indices.contains(idx) {
            let option = legibleOptions[idx]
            state.embeddedSubtitleLanguage = optionLanguage(option)
            state.embeddedSubtitleName = option.displayName
        }
        let hasExternal = state.externalSubtitleURL != nil
        let hasEmbedded = state.embeddedSubtitleLanguage != nil || state.embeddedSubtitleName != nil
        state.subtitleIsOff = isSubtitleOff || (!hasExternal && !hasEmbedded)
        state.subtitleDelay = subtitleDelay
        state.subtitleFontScale = subtitleFontScale
        if let idx = activeAudioOptionIndex, audioOptions.indices.contains(idx) {
            state.audioTrackName = audioOptions[idx].displayName
            state.audioTrackLanguage = optionLanguage(audioOptions[idx])
        }
        return state
    }

    private func handoffForNextItem() -> LocalPlayerHandoffState {
        var state = currentHandoffState()
        state.time = 0
        state.duration = 0
        state.subtitleIsOff = false
        state.externalSubtitleURL = nil
        state.secondaryExternalSubtitleURL = nil
        state.embeddedSubtitleLanguage = nil
        state.embeddedSubtitleName = nil
        state.subtitleDelay = 0
        return state
    }

    private func refreshPlaylistButtons() {
        let hasPlaylist = playlistURLs.count > 1
        prevButton.isHidden = !hasPlaylist
        nextButton.isHidden = !hasPlaylist
        if hasPlaylist, let idx = playlistURLs.firstIndex(of: url) {
            prevButton.isEnabled = idx > 0 || repeatMode == .list
            nextButton.isEnabled = idx + 1 < playlistURLs.count || repeatMode == .list
        }
    }

    private func playPlaylistItem(index: Int) {
        guard playlistURLs.indices.contains(index) else { return }
        let target = playlistURLs[index]
        if target.standardizedFileURL == url.standardizedFileURL {
            showToast("正在播放本集")
            return
        }
        savePlaybackProgress(force: true)
        let state = handoffForNextItem()
        finishPanelAndRun { [weak self] in
            self?.onSelectMedia?(target, state)
        }
    }

    private func stepPlaylist(delta: Int) {
        guard playlistURLs.count > 1, let idx = playlistURLs.firstIndex(of: url) else { return }
        var target = idx + delta
        if target < 0 { target = playlistURLs.count - 1 }
        if target >= playlistURLs.count { target = 0 }
        if target == idx { return }
        playPlaylistItem(index: target)
    }

    @objc private func prevTapped() { stepPlaylist(delta: -1) }
    @objc private func nextTapped() { stepPlaylist(delta: 1) }

    @objc private func subtitleTapped() {
        if isLocked { return }
        presentPanel(.subtitles)
    }

    @objc private func audioTapped() {
        if isLocked { return }
        presentPanel(.audio)
    }

    private enum PanelKind { case subtitles, audio, more }

    private func presentPanel(_ kind: PanelKind) {
        guard presentedViewController == nil else { return }
        refreshPanelModel()
        let root: AnyView
        switch kind {
        case .subtitles:
            root = AnyView(InterpolationSubtitleSheetView(model: model))
        case .audio:
            root = AnyView(InterpolationAudioSheetView(model: model))
        case .more:
            root = AnyView(InterpolationMoreSheetView(model: model))
        }
        let host = UIHostingController(rootView: root)
        host.modalPresentationStyle = .pageSheet
        if let sheet = host.sheetPresentationController {
            sheet.detents = kind == .audio ? [.medium(), .large()] : [.large()]
            sheet.prefersGrabberVisible = true
            sheet.preferredCornerRadius = 20
        }
        present(host, animated: true)
    }

    private func finishPanelAndRun(_ action: @escaping () -> Void) {
        if presentedViewController != nil {
            dismiss(animated: true) { action() }
        } else {
            action()
        }
    }

    private func refreshPanelModel() {
        let subs: [InterpolationPlayerModel.SubtitleOption] = {
            var result: [InterpolationPlayerModel.SubtitleOption] = []
            for (idx, match) in externalSubtitleMatches.enumerated() {
                let id = "ext-\(idx)"
                result.append(.init(id: id, title: match.label, detail: match.url.lastPathComponent, kind: .external(match.url)))
            }
            for (idx, option) in legibleOptions.enumerated() {
                let id = "emb-\(idx)"
                let detail = [optionLanguage(option), "内封字幕"].compactMap { $0 }.joined(separator: " · ")
                result.append(.init(id: id, title: subtitleTitle(option, index: idx), detail: detail, kind: .embedded(index: idx)))
            }
            return result
        }()
        model.subtitleOptions = subs
        model.activeSubtitleID = isSubtitleOff ? nil : selectedSubtitleID
        model.secondarySubtitleID = selectedSecondarySubtitleID
        model.subtitleDelay = subtitleDelay
        model.subtitleFontScale = subtitleFontScale
        model.audioOptions = audioOptions.enumerated().map { idx, option in
            let detail = [optionLanguage(option), "内封音轨"].compactMap { $0 }.joined(separator: " · ")
            return .init(id: "audio-\(idx)", title: audioTitle(option, index: idx), detail: detail, optionIndex: idx)
        }
        if let idx = activeAudioOptionIndex, audioOptions.indices.contains(idx) {
            model.activeAudioID = "audio-\(idx)"
        } else {
            model.activeAudioID = audioOptions.isEmpty ? nil : "audio-0"
        }
        model.playlist = playlistURLs.enumerated().map { idx, itemURL in
            .init(
                id: "\(idx)-\(itemURL.lastPathComponent)",
                title: itemURL.deletingPathExtension().lastPathComponent,
                url: itemURL,
                index: idx,
                isCurrent: itemURL.standardizedFileURL.path == url.standardizedFileURL.path
            )
        }
        model.aspectMode = aspectMode
        model.zoomScale = Double(zoomScale)
        model.repeatMode = repeatMode
        if let a = abStart, let b = abEnd {
            model.abStage = 2
            model.abSummary = "\(formatTime(a)) → \(formatTime(b))"
        } else if let a = abStart {
            model.abStage = 1
            model.abSummary = "A \(formatTime(a))"
        } else {
            model.abStage = 0
            model.abSummary = "未设置"
        }
        model.sleepSummary = sleepRemainingText()
        model.bookmarks = PlaybackHistoryStore.shared.bookmarks(relativePath: playbackKey())
        model.statusBadge = status.badgeText
        model.statusDetail = status.diagnosticText(videoName: url.lastPathComponent)
    }

    private func setupDisplayLayer() {
        playerLayer.player = player
        playerLayer.videoGravity = .resizeAspect
        playerLayer.backgroundColor = UIColor.black.cgColor
        playerLayer.isHidden = true
        view.layer.addSublayer(playerLayer)

        var tb: CMTimebase?
        CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &tb
        )
        timebase = tb
        displayLayer.controlTimebase = tb
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
        displayLayer.isHidden = true
        view.layer.addSublayer(displayLayer)
    }

    private func setupPlayer() {
        let item = AVPlayerItem(url: url)
        player.actionAtItemEnd = .pause
        player.defaultRate = Float(playbackRate)
        player.volume = Float(min(1.0, max(0.0, initialState.volume.isFinite ? initialState.volume : 1.0)))
        player.isMuted = initialState.isMuted
        legibleOutput.suppressesPlayerRendering = true
        legibleDelegate.onCues = { [weak self] strings in
            self?.handleLegibleStrings(strings)
        }
        legibleOutput.setDelegate(legibleDelegate, queue: .main)
        item.add(legibleOutput)
        player.replaceCurrentItem(with: item)
        observe(item)
    }

    private func setupControls() {
        controlsContainer.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(controlsContainer)
        NSLayoutConstraint.activate([
            controlsContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            controlsContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            controlsContainer.topAnchor.constraint(equalTo: view.topAnchor),
            controlsContainer.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        topGradient.colors = [
            UIColor.black.withAlphaComponent(0.75).cgColor,
            UIColor.black.withAlphaComponent(0).cgColor,
        ]
        topGradient.startPoint = CGPoint(x: 0.5, y: 0)
        topGradient.endPoint = CGPoint(x: 0.5, y: 1)
        controlsContainer.layer.addSublayer(topGradient)
        bottomGradient.colors = [
            UIColor.black.withAlphaComponent(0).cgColor,
            UIColor.black.withAlphaComponent(0.85).cgColor,
        ]
        bottomGradient.startPoint = CGPoint(x: 0.5, y: 0)
        bottomGradient.endPoint = CGPoint(x: 0.5, y: 1)
        controlsContainer.layer.addSublayer(bottomGradient)

        configureCircleButton(closeButton, radius: 20, image: "xmark", label: "关闭")
        closeButton.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)

        configureCircleButton(moreButton, radius: 20, image: "ellipsis", label: "更多")
        moreButton.addTarget(self, action: #selector(moreTapped), for: .touchUpInside)

        configureCircleButton(rotateButton, radius: 20, image: "arrow.clockwise", label: "切换横竖屏")
        rotateButton.addTarget(self, action: #selector(rotateTapped), for: .touchUpInside)
        rotateButton.isHidden = UIDevice.current.userInterfaceIdiom == .pad

        configureCircleButton(subtitleButton, radius: 20, image: "captions.bubble", label: "字幕")
        subtitleButton.addTarget(self, action: #selector(subtitleTapped), for: .touchUpInside)
        subtitleButton.accessibilityIdentifier = "interp.subtitleButton"

        configureCircleButton(audioButton, radius: 20, image: "waveform", label: "音轨")
        audioButton.addTarget(self, action: #selector(audioTapped), for: .touchUpInside)
        audioButton.accessibilityIdentifier = "interp.audioButton"

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.text = url.deletingPathExtension().lastPathComponent
        titleLabel.textColor = .white
        titleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.numberOfLines = 1
        titleLabel.layer.shadowColor = UIColor.black.cgColor
        titleLabel.layer.shadowRadius = 2
        titleLabel.layer.shadowOpacity = 0.6
        titleLabel.layer.shadowOffset = .zero
        controlsContainer.addSubview(titleLabel)

        configureCircleButton(playButton, radius: 30, image: "play.fill", label: "播放")
        playButton.addTarget(self, action: #selector(playTapped), for: .touchUpInside)

        configureCircleButton(skipBackButton, radius: 22, image: "gobackward.10", label: "后退 10 秒")
        skipBackButton.addTarget(self, action: #selector(skipBackTapped), for: .touchUpInside)

        configureCircleButton(skipForwardButton, radius: 22, image: "goforward.10", label: "前进 10 秒")
        skipForwardButton.addTarget(self, action: #selector(skipForwardTapped), for: .touchUpInside)

        configureCircleButton(prevButton, radius: 18, image: "backward.end.fill", label: "上一集")
        prevButton.addTarget(self, action: #selector(prevTapped), for: .touchUpInside)
        prevButton.accessibilityIdentifier = "interp.previousEpisode"

        configureCircleButton(nextButton, radius: 18, image: "forward.end.fill", label: "下一集")
        nextButton.addTarget(self, action: #selector(nextTapped), for: .touchUpInside)
        nextButton.accessibilityIdentifier = "interp.nextEpisode"

        configureCircleButton(muteButton, radius: 20, image: "speaker.wave.2.fill", label: "静音")
        muteButton.addTarget(self, action: #selector(muteTapped), for: .touchUpInside)

        configureCircleButton(lockButton, radius: 20, image: "lock.open.fill", label: "锁定屏幕")
        lockButton.addTarget(self, action: #selector(lockTapped), for: .touchUpInside)

        configureCircleButton(speedButton, radius: 20, image: nil, label: "播放速度")
        speedButton.setTitle("1×", for: .normal)
        speedButton.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
        speedButton.addTarget(self, action: #selector(speedTapped), for: .touchUpInside)

        for label in [currentLabel, durationLabel] {
            label.translatesAutoresizingMaskIntoConstraints = false
            label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            label.textColor = .white
            label.text = "00:00"
            controlsContainer.addSubview(label)
        }
        durationLabel.textAlignment = .right

        slider.translatesAutoresizingMaskIntoConstraints = false
        slider.minimumValue = 0
        slider.maximumValue = 1
        slider.minimumTrackTintColor = .white
        slider.maximumTrackTintColor = UIColor.white.withAlphaComponent(0.35)
        slider.isContinuous = true
        slider.addTarget(self, action: #selector(sliderTouchDown), for: .touchDown)
        slider.addTarget(self, action: #selector(sliderChanged), for: .valueChanged)
        slider.addTarget(self, action: #selector(sliderTouchEnded), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        controlsContainer.addSubview(slider)

        volumeSlider.translatesAutoresizingMaskIntoConstraints = false
        volumeSlider.minimumValue = 0
        volumeSlider.maximumValue = 1
        volumeSlider.minimumTrackTintColor = .white
        volumeSlider.maximumTrackTintColor = UIColor.white.withAlphaComponent(0.35)
        volumeSlider.addTarget(self, action: #selector(volumeChanged), for: .valueChanged)
        controlsContainer.addSubview(volumeSlider)

        statusChip.translatesAutoresizingMaskIntoConstraints = false
        statusChip.setTitleColor(.white, for: .normal)
        statusChip.titleLabel?.font = .systemFont(ofSize: 12, weight: .semibold)
        statusChip.backgroundColor = UIColor.systemOrange.withAlphaComponent(0.88)
        statusChip.layer.cornerRadius = 15
        statusChip.clipsToBounds = true
        statusChip.contentEdgeInsets = UIEdgeInsets(top: 5, left: 12, bottom: 5, right: 12)
        statusChip.addTarget(self, action: #selector(statusChipTapped), for: .touchUpInside)
        statusChip.accessibilityLabel = "补帧状态"
        view.addSubview(statusChip)

        toastLabel.translatesAutoresizingMaskIntoConstraints = false
        toastLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        toastLabel.textColor = .white
        toastLabel.textAlignment = .center
        toastLabel.backgroundColor = UIColor.black.withAlphaComponent(0.68)
        toastLabel.layer.cornerRadius = 10
        toastLabel.clipsToBounds = true
        toastLabel.numberOfLines = 1
        toastLabel.isHidden = true
        toastLabel.alpha = 0
        view.addSubview(toastLabel)

        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.color = .white
        spinner.hidesWhenStopped = true
        view.addSubview(spinner)

        statusPanel.translatesAutoresizingMaskIntoConstraints = false
        statusPanel.backgroundColor = UIColor.black.withAlphaComponent(0.9)
        statusPanel.layer.cornerRadius = 16
        statusPanel.clipsToBounds = true
        statusPanel.isHidden = true
        view.addSubview(statusPanel)

        statusDetailView.translatesAutoresizingMaskIntoConstraints = false
        statusDetailView.backgroundColor = .clear
        statusDetailView.textColor = .white
        statusDetailView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        statusDetailView.isEditable = false
        statusDetailView.isSelectable = false
        statusDetailView.isScrollEnabled = true
        statusDetailView.textContainerInset = .zero
        statusDetailView.text = ""
        statusPanel.addSubview(statusDetailView)

        statusPanelCloseButton.translatesAutoresizingMaskIntoConstraints = false
        statusPanelCloseButton.setTitle("收起", for: .normal)
        statusPanelCloseButton.setTitleColor(.white, for: .normal)
        statusPanelCloseButton.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
        statusPanelCloseButton.backgroundColor = UIColor.white.withAlphaComponent(0.16)
        statusPanelCloseButton.layer.cornerRadius = 15
        statusPanelCloseButton.addTarget(self, action: #selector(statusPanelCloseTapped), for: .touchUpInside)
        statusPanel.addSubview(statusPanelCloseButton)

        let safe = view.safeAreaLayoutGuide
        let panelPreferredHeight = statusPanel.heightAnchor.constraint(equalToConstant: 300)
        panelPreferredHeight.priority = .defaultLow
        NSLayoutConstraint.activate([
            closeButton.topAnchor.constraint(equalTo: safe.topAnchor, constant: 12),
            closeButton.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 16),
            closeButton.widthAnchor.constraint(equalToConstant: 40),
            closeButton.heightAnchor.constraint(equalToConstant: 40),

            moreButton.topAnchor.constraint(equalTo: safe.topAnchor, constant: 12),
            moreButton.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -16),
            moreButton.widthAnchor.constraint(equalToConstant: 40),
            moreButton.heightAnchor.constraint(equalToConstant: 40),

            rotateButton.topAnchor.constraint(equalTo: safe.topAnchor, constant: 12),
            rotateButton.trailingAnchor.constraint(equalTo: moreButton.leadingAnchor, constant: -8),
            rotateButton.widthAnchor.constraint(equalToConstant: 40),
            rotateButton.heightAnchor.constraint(equalToConstant: 40),

            audioButton.topAnchor.constraint(equalTo: safe.topAnchor, constant: 12),
            audioButton.trailingAnchor.constraint(equalTo: rotateButton.leadingAnchor, constant: -8),
            audioButton.widthAnchor.constraint(equalToConstant: 40),
            audioButton.heightAnchor.constraint(equalToConstant: 40),

            subtitleButton.topAnchor.constraint(equalTo: safe.topAnchor, constant: 12),
            subtitleButton.trailingAnchor.constraint(equalTo: audioButton.leadingAnchor, constant: -8),
            subtitleButton.widthAnchor.constraint(equalToConstant: 40),
            subtitleButton.heightAnchor.constraint(equalToConstant: 40),

            titleLabel.leadingAnchor.constraint(equalTo: closeButton.trailingAnchor, constant: 10),
            titleLabel.trailingAnchor.constraint(equalTo: subtitleButton.leadingAnchor, constant: -10),
            titleLabel.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
            titleLabel.heightAnchor.constraint(equalToConstant: 24),

            statusChip.topAnchor.constraint(equalTo: closeButton.bottomAnchor, constant: 6),
            statusChip.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            statusChip.heightAnchor.constraint(equalToConstant: 28),
            statusChip.leadingAnchor.constraint(greaterThanOrEqualTo: safe.leadingAnchor, constant: 16),
            statusChip.trailingAnchor.constraint(lessThanOrEqualTo: safe.trailingAnchor, constant: -16),
            statusChip.widthAnchor.constraint(lessThanOrEqualToConstant: 240),

            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor),

            toastLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            toastLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: -80),
            toastLabel.heightAnchor.constraint(equalToConstant: 34),
            toastLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 120),
            toastLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 330),

            playButton.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            playButton.bottomAnchor.constraint(equalTo: slider.topAnchor, constant: -14),
            playButton.widthAnchor.constraint(equalToConstant: 60),
            playButton.heightAnchor.constraint(equalToConstant: 60),

            skipBackButton.centerYAnchor.constraint(equalTo: playButton.centerYAnchor),
            skipBackButton.trailingAnchor.constraint(equalTo: playButton.leadingAnchor, constant: -20),
            skipBackButton.widthAnchor.constraint(equalToConstant: 44),
            skipBackButton.heightAnchor.constraint(equalToConstant: 44),

            skipForwardButton.centerYAnchor.constraint(equalTo: playButton.centerYAnchor),
            skipForwardButton.leadingAnchor.constraint(equalTo: playButton.trailingAnchor, constant: 20),
            skipForwardButton.widthAnchor.constraint(equalToConstant: 44),
            skipForwardButton.heightAnchor.constraint(equalToConstant: 44),

            prevButton.centerYAnchor.constraint(equalTo: playButton.centerYAnchor),
            prevButton.trailingAnchor.constraint(equalTo: skipBackButton.leadingAnchor, constant: -10),
            prevButton.widthAnchor.constraint(equalToConstant: 36),
            prevButton.heightAnchor.constraint(equalToConstant: 44),

            nextButton.centerYAnchor.constraint(equalTo: playButton.centerYAnchor),
            nextButton.leadingAnchor.constraint(equalTo: skipForwardButton.trailingAnchor, constant: 10),
            nextButton.widthAnchor.constraint(equalToConstant: 36),
            nextButton.heightAnchor.constraint(equalToConstant: 44),

            slider.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 16),
            slider.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -16),
            slider.bottomAnchor.constraint(equalTo: currentLabel.topAnchor, constant: -6),
            slider.heightAnchor.constraint(equalToConstant: 28),

            currentLabel.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 16),
            currentLabel.bottomAnchor.constraint(equalTo: muteButton.topAnchor, constant: -8),
            durationLabel.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -16),
            durationLabel.bottomAnchor.constraint(equalTo: currentLabel.bottomAnchor),

            muteButton.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 16),
            muteButton.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -10),
            muteButton.widthAnchor.constraint(equalToConstant: 40),
            muteButton.heightAnchor.constraint(equalToConstant: 40),

            volumeSlider.leadingAnchor.constraint(equalTo: muteButton.trailingAnchor, constant: 4),
            volumeSlider.centerYAnchor.constraint(equalTo: muteButton.centerYAnchor),
            volumeSlider.widthAnchor.constraint(equalToConstant: 88),

            lockButton.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -16),
            lockButton.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -10),
            lockButton.widthAnchor.constraint(equalToConstant: 40),
            lockButton.heightAnchor.constraint(equalToConstant: 40),

            speedButton.trailingAnchor.constraint(equalTo: lockButton.leadingAnchor, constant: -8),
            speedButton.centerYAnchor.constraint(equalTo: lockButton.centerYAnchor),
            speedButton.widthAnchor.constraint(equalToConstant: 54),
            speedButton.heightAnchor.constraint(equalToConstant: 40),

            volumeSlider.trailingAnchor.constraint(lessThanOrEqualTo: speedButton.leadingAnchor, constant: -12),

            statusPanel.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 20),
            statusPanel.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -20),
            statusPanel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            statusPanel.topAnchor.constraint(greaterThanOrEqualTo: safe.topAnchor, constant: 56),
            statusPanel.bottomAnchor.constraint(lessThanOrEqualTo: safe.bottomAnchor, constant: -12),
            panelPreferredHeight,

            statusDetailView.topAnchor.constraint(equalTo: statusPanel.topAnchor, constant: 16),
            statusDetailView.leadingAnchor.constraint(equalTo: statusPanel.leadingAnchor, constant: 16),
            statusDetailView.trailingAnchor.constraint(equalTo: statusPanel.trailingAnchor, constant: -16),

            statusPanelCloseButton.topAnchor.constraint(equalTo: statusDetailView.bottomAnchor, constant: 10),
            statusPanelCloseButton.trailingAnchor.constraint(equalTo: statusPanel.trailingAnchor, constant: -16),
            statusPanelCloseButton.bottomAnchor.constraint(equalTo: statusPanel.bottomAnchor, constant: -12),
            statusPanelCloseButton.heightAnchor.constraint(equalToConstant: 30),
            statusPanelCloseButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 64),
        ])

        let singleTap = UITapGestureRecognizer(target: self, action: #selector(viewTapped))
        singleTap.delegate = self
        singleTap.cancelsTouchesInView = false

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.delegate = self
        doubleTap.cancelsTouchesInView = false
        singleTap.require(toFail: doubleTap)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(panRecognized(_:)))
        pan.delegate = self
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = false

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(longPressRecognized(_:)))
        longPress.minimumPressDuration = 0.45
        longPress.delegate = self
        longPress.cancelsTouchesInView = false

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinchRecognized(_:)))
        pinch.delegate = self
        pinch.cancelsTouchesInView = false

        view.addGestureRecognizer(singleTap)
        view.addGestureRecognizer(doubleTap)
        view.addGestureRecognizer(pan)
        view.addGestureRecognizer(longPress)
        view.addGestureRecognizer(pinch)
    }

    private func configureCircleButton(_ button: UIButton, radius: CGFloat, image: String?, label: String) {
        button.translatesAutoresizingMaskIntoConstraints = false
        button.tintColor = .white
        button.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        button.layer.cornerRadius = radius
        if let image {
            button.setImage(UIImage(systemName: image), for: .normal)
        }
        button.accessibilityLabel = label
        controlsContainer.addSubview(button)
    }

    private func activateAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback)
        try? session.setActive(true)
    }

    private func observe(_ item: AVPlayerItem) {
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch item.status {
                case .readyToPlay:
                    self.applyPendingStartTimeIfReady()
                    self.updateTimeUI(self.player.currentTime())
                    self.syncTimebaseTime()
                    self.updateSpinner()
                    self.loadPlaybackSelections(for: item)
                case .failed:
                    self.spinner.stopAnimating()
                    let message = item.error?.localizedDescription ?? "未知错误"
                    if self.interpolator != nil || self.isPreparingInterpolation {
                        self.enterFailedNative(reason: .playbackFailed(message))
                    } else {
                        self.status.phase = .failed(.playbackFailed(message))
                        self.status.message = nil
                        self.updateStatusUI(forceRecord: true)
                    }
                    self.presentFailure(item.error)
                default:
                    break
                }
            }
        }
        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.handleTimeControlStatusChange() }
        }
        let interval = CMTime(value: 1, timescale: 20)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in self?.handleTimeUpdate(time) }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.handlePlaybackEnded() }
        }
        jumpObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemTimeJumped, object: item, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.handleTimeJumped() }
        }
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.player.pause()
                self.savePlaybackProgress(force: true)
                self.displayLink?.isPaused = true
                self.syncTimebaseTime()
                self.updatePlayButton()
                self.updateSpinner()
                self.showControls()
            }
        }
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.displayLink?.isPaused = false
                self.syncTimebaseTime()
                self.checkPlaybackHealth()
            }
        }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            Task { @MainActor [weak self] in self?.handleAudioInterruption(note) }
        }
    }

    private func handleAudioInterruption(_ note: Notification) {
        guard let info = note.userInfo,
              let typeNumber = info[AVAudioSessionInterruptionTypeKey] as? NSNumber,
              let type = AVAudioSession.InterruptionType(rawValue: typeNumber.uintValue) else { return }
        switch type {
        case .began:
            wasPlayingBeforeInterruption = isPlaying
            if isPlaying {
                player.pause()
                syncTimebaseTime()
                updatePlayButton()
                updateSpinner()
            }
        case .ended:
            let optionsRaw = (info[AVAudioSessionInterruptionOptionKey] as? NSNumber)?.uintValue ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
            if options.contains(.shouldResume), wasPlayingBeforeInterruption {
                startPlayerPlayback()
            }
            wasPlayingBeforeInterruption = false
        @unknown default:
            break
        }
    }

    private func prepareAndPlay() async {
        guard started, !didStop, let item = player.currentItem else { return }

        let loader = Task { await FrameInterpolationSupport.loadMediaInfo(url: url) }
        let timeout = Task {
            try? await Task.sleep(for: .seconds(8))
            loader.cancel()
        }
        let result = await loader.value
        timeout.cancel()
        if Task.isCancelled || didStop { return }
        guard player.currentItem === item else { return }

        let info: FrameInterpolationMediaInfo
        switch result {
        case .success(let value):
            info = value
        case .failure(let reason):
            handleInterpolationUnavailable(reason)
            return
        }

        videoTransform = info.preferredTransform
        let fps = info.nominalFrameRate > 0 && info.nominalFrameRate.isFinite ? info.nominalFrameRate : 30
        status.sourceFPS = fps
        status.resolution = CGSize(width: info.width, height: info.height)
        let delay = min(max(1.5 / fps, 0.05), 0.12)
        videoDelay = CMTime(seconds: delay, preferredTimescale: 600)
        view.setNeedsLayout()

        if let reason = eligibilityReason(for: info) {
            handleInterpolationUnavailable(reason)
            return
        }

        guard #available(iOS 26.0, *) else {
            handleInterpolationUnavailable(.systemUnavailable)
            return
        }
        let engine = FrameInterpolator()
        engine.onEvent = { [weak self] event in
            self?.handleEngineEvent(event)
        }
        status.phase = .preparing
        status.message = "正在加载低延迟补帧模型并创建会话…"
        updateStatusUI(forceRecord: true)
        updateSpinner()

        let prepResult = await engine.prepare(width: info.width, height: info.height)
        if Task.isCancelled || didStop {
            await engine.stop()
            return
        }
        switch prepResult {
        case .failure(let reason):
            await engine.stop()
            handleInterpolationUnavailable(reason)
        case .success(let preparation):
            if abs(playbackRate - 1.0) > 0.001 {
                await engine.stop()
                startNativePlayback(reason: .speedChanged(playbackRate))
                return
            }
            let outputSettings: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: preparation.pixelFormat,
            ]
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: outputSettings)
            item.add(output)
            videoOutput = output
            interpolator = engine
            interpolationPlan = FrameInterpolationPlan(
                width: info.width,
                height: info.height,
                pixelFormat: preparation.pixelFormat,
                sourceFPS: fps,
                summary: preparation.summary
            )
            engine.attach(videoOutput: output, layer: displayLayer)
            configureInterpolatedRendering()
            status = FrameInterpolationStatus(
                phase: .active,
                sourceFPS: fps,
                resolution: CGSize(width: info.width, height: info.height),
                stats: .init(),
                message: preparation.summary
            )
            updateStatusUI(forceRecord: true)
            startDisplayLink()
            startPlayerPlayback()
            showControls()
            updatePlayButton()
            updateTimebaseRate()
        }
    }

    private func eligibilityReason(for info: FrameInterpolationMediaInfo) -> FrameInterpolationFallbackReason? {
        if !FrameInterpolationPreference.isEnabled { return .disabled }
        if #unavailable(iOS 26.0) { return .systemUnavailable }
        if !FrameInterpolationSupport.isAvailable { return .deviceUnsupported }
        // 2026-12: dropped the arbitrary 1080p / 50fps pre-filters. VTLowLatencyFrameInterpolationConfiguration
        // itself reports unsupported sizes/pixel formats; letting the processor decide fixes files that
        // were previously rejected even though the hardware could interpolate them.
        if let hdr = info.hdrDescription { return .hdr(hdr) }
        return nil
    }

    /// Called when interpolation cannot start or stops working. On a real device, hand over to the
    /// full-featured universal player (with a clear notice) instead of silently playing the original
    /// frames in this controller. Simulator keeps native playback so UI tests can still drive this UI.
    private func handleInterpolationUnavailable(_ reason: FrameInterpolationFallbackReason) {
        #if targetEnvironment(simulator)
        startNativePlayback(reason: reason)
        #else
        if autoFallbackToUniversalEnabled, !didPrepareFallbackToUniversal, onAutoFallbackToUniversal != nil {
            didPrepareFallbackToUniversal = true
            savePlaybackProgress(force: true)
            let state = currentHandoffState()
            let message = "补帧未生效：\(reason.detailText)。已切换到全能播放器继续播放（进度、字幕和倍速已保留）"
            onAutoFallbackToUniversal?(state, message)
            return
        }
        startNativePlayback(reason: reason)
        #endif
    }

    private func configureInterpolatedRendering() {
        displayLayer.controlTimebase = timebase
        displayLayer.isHidden = false
        playerLayer.isHidden = true
        layoutVideoLayer()
    }

    private func startNativePlayback(reason: FrameInterpolationFallbackReason) {
        stopInterpolation(keepPlan: false)
        displayLayer.isHidden = true
        playerLayer.isHidden = false
        layoutVideoLayer()
        status.phase = .native(reason)
        status.message = nil
        updateStatusUI(forceRecord: true)
        spinner.startAnimating()
        startPlayerPlayback()
        updatePlayButton()
        updateSpinner()
        showControls()
    }

    private func startPlayerPlayback() {
        guard !didReachEnd else { return }
        hasStartedPlayer = true
        player.defaultRate = Float(playbackRate)
        if abs(playbackRate - 1.0) > 0.001 {
            player.playImmediately(atRate: Float(playbackRate))
        } else {
            player.play()
        }
        updateSpinner()
    }

    private func enterFailedNative(reason: FrameInterpolationFallbackReason) {
        #if !targetEnvironment(simulator)
        if autoFallbackToUniversalEnabled, !didPrepareFallbackToUniversal,
           case .runtimeFailed = reason, onAutoFallbackToUniversal != nil {
            didPrepareFallbackToUniversal = true
            savePlaybackProgress(force: true)
            let state = currentHandoffState()
            let message = "补帧运行失败：\(reason.detailText)。已切换到全能播放器继续播放（进度、字幕和倍速已保留）"
            onAutoFallbackToUniversal?(state, message)
            return
        }
        #endif
        let wasPlaying = isPlaying
        stopInterpolation(keepPlan: false)
        displayLayer.isHidden = true
        playerLayer.isHidden = false
        layoutVideoLayer()
        status.phase = .failed(reason)
        status.message = nil
        updateStatusUI(forceRecord: true)
        updateSpinner()
        if wasPlaying { startPlayerPlayback() }
        showControls()
    }

    private func enterNativePolicyFallback(_ reason: FrameInterpolationFallbackReason) {
        let wasPlaying = isPlaying
        stopInterpolation(keepPlan: true)
        displayLayer.isHidden = true
        playerLayer.isHidden = false
        layoutVideoLayer()
        status.phase = .native(reason)
        status.message = reason == .lowPowerMode || reason == .thermalPressure
            ? "已暂停补帧，条件恢复后会自动重启补帧"
            : nil
        updateStatusUI(forceRecord: true)
        if wasPlaying { startPlayerPlayback() }
        showToast("已暂停补帧：\(reason.shortLabel)，恢复后会自动继续", duration: 2.4)
        refreshPanelModel()
        showControls()
    }

    private func stopInterpolation(keepPlan: Bool) {
        pipelineGeneration += 1
        displayLink?.invalidate()
        displayLink = nil
        displayLayer.isHidden = true
        playerLayer.isHidden = false
        let renderer = displayLayer.sampleBufferRenderer
        renderer.stopRequestingMediaData()
        renderer.flush(removingDisplayedImage: true, completionHandler: nil)

        let engine = interpolator
        interpolator = nil
        if let engine {
            let previous = interpolationStopTask
            interpolationStopTask = Task { @MainActor in
                if let previous { await previous.value }
                await engine.stop()
            }
        }
        if !keepPlan {
            if let output = videoOutput {
                player.currentItem?.remove(output)
            }
            videoOutput = nil
            interpolationPlan = nil
        }
        isPreparingInterpolation = false
    }

    private func restartInterpolation(message: String) {
        guard started, !didStop, !isPreparingInterpolation,
              let plan = interpolationPlan, let output = videoOutput else { return }
        stopInterpolation(keepPlan: true)
        let token = pipelineGeneration
        isPreparingInterpolation = true
        status.phase = .preparing
        status.message = message
        updateStatusUI(forceRecord: true)
        updateSpinner()
        let previousStop = interpolationStopTask

        interpolationRecoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if let previousStop { await previousStop.value }
            guard token == self.pipelineGeneration, self.started, !self.didStop else { return }
            guard #available(iOS 26.0, *) else {
                self.finishStaleInterpolationRestart(token: token)
                return
            }
            let engine = FrameInterpolator()
            engine.onEvent = { [weak self] event in
                self?.handleEngineEvent(event)
            }
            let result = await engine.prepare(width: plan.width, height: plan.height)
            guard token == self.pipelineGeneration, self.started, !self.didStop,
                  abs(self.playbackRate - 1.0) < 0.001, self.interpolationPlan != nil else {
                await engine.stop()
                return
            }
            switch result {
            case .failure(let reason):
                await engine.stop()
                self.isPreparingInterpolation = false
                self.handleInterpolationUnavailable(reason)
                self.updateSpinner()
            case .success:
                self.interpolator = engine
                engine.attach(videoOutput: output, layer: self.displayLayer)
                self.displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
                self.displayLayer.isHidden = false
                self.playerLayer.isHidden = true
                self.layoutVideoLayer()
                self.isPreparingInterpolation = false
                self.status = FrameInterpolationStatus(
                    phase: .active,
                    sourceFPS: plan.sourceFPS,
                    resolution: CGSize(width: plan.width, height: plan.height),
                    stats: .init(),
                    message: plan.summary
                )
                self.updateStatusUI(forceRecord: true)
                self.startDisplayLink()
                self.syncTimebaseTime()
                if self.isPlaying { self.updateTimebaseRate() }
                self.updateSpinner()
                self.refreshPanelModel()
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(5))
                    await MainActor.run {
                        guard let self, token == self.pipelineGeneration, self.interpolator != nil else { return }
                        self.didAttemptRendererRecovery = false
                    }
                }
            }
        }
    }

    private func finishStaleInterpolationRestart(token: Int) {
        guard token == pipelineGeneration else { return }
        isPreparingInterpolation = false
        status.phase = .native(.systemUnavailable)
        status.message = nil
        updateStatusUI(forceRecord: true)
    }

    private func handleEngineEvent(_ event: FrameInterpolationEngineEvent) {
        switch event {
        case .stats(let stats):
            guard interpolator != nil, case .active = status.phase else { return }
            status.stats = stats
            updateStatusUI(forceRecord: false)
        case .runtimeFailure(let message):
            guard interpolator != nil else { return }
            enterFailedNative(reason: .runtimeFailed(message))
        case .resolutionUnsupported(let width, let height):
            guard interpolator != nil else { return }
            enterNativePolicyFallback(.resolutionTooLarge(width: width, height: height))
        case .rendererNeedsFlush:
            guard interpolator != nil else { return }
            handleRendererNeedsReset()
        }
    }

    private func handleRendererNeedsReset() {
        guard interpolationPlan != nil, videoOutput != nil, !isPreparingInterpolation else { return }
        if didAttemptRendererRecovery {
            enterFailedNative(reason: .runtimeFailed("显示层需要重置解码器且自动恢复失败"))
            return
        }
        didAttemptRendererRecovery = true
        restartInterpolation(message: "显示层需要重置，正在恢复补帧…")
    }

    private func checkPlaybackHealth() {
        if interpolator != nil, !isPreparingInterpolation {
            let renderer = displayLayer.sampleBufferRenderer
            if renderer.requiresFlushToResumeDecoding || renderer.status == .failed {
                handleRendererNeedsReset()
                return
            }
        }
        let now = CACurrentMediaTime()
        guard now - lastPressureCheckTime >= 2.0 else { return }
        lastPressureCheckTime = now
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let thermal = ProcessInfo.processInfo.thermalState
        let thermalHot = thermal == .serious || thermal == .critical
        // Auto-recover after a temporary low-power / thermal pause (previously these fallbacks
        // permanently disabled interpolation until the video was reopened).
        if interpolator == nil, !isPreparingInterpolation, interpolationPlan != nil, started, !didStop,
           case .native(let reason) = status.phase {
            switch reason {
            case .lowPowerMode where !lowPower && !thermalHot:
                restartInterpolation(message: "低电量模式已关闭，正在恢复补帧…")
                return
            case .thermalPressure where !thermalHot && !lowPower:
                restartInterpolation(message: "设备温度恢复，正在恢复补帧…")
                return
            default:
                break
            }
        }
        guard interpolator != nil || isPreparingInterpolation || status.phase == .active else { return }
        if lowPower {
            enterNativePolicyFallback(.lowPowerMode)
            return
        }
        if thermalHot {
            enterNativePolicyFallback(.thermalPressure)
        }
    }

    private func startDisplayLink() {
        displayLink?.invalidate()
        let link = CADisplayLink(target: self, selector: #selector(displayLinkDidFire))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func startHealthTimer() {
        healthTimer?.invalidate()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.checkPlaybackHealth() }
        }
        RunLoop.main.add(timer, forMode: .common)
        healthTimer = timer
    }

    @objc private func displayLinkDidFire() {
        guard let interpolator else { return }
        let current = player.currentTime()
        interpolator.update(itemTime: current)
    }

    private func layoutVideoLayer() {
        let bounds = view.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }
        let gravity: AVLayerVideoGravity
        switch aspectMode {
        case .fit: gravity = .resizeAspect
        case .fill: gravity = .resizeAspectFill
        case .stretch: gravity = .resize
        }
        playerLayer.videoGravity = gravity
        displayLayer.videoGravity = gravity
        let transform = videoTransform
        let quarterTurn = abs(transform.b) > abs(transform.a)
        let size = quarterTurn ? CGSize(width: bounds.height, height: bounds.width) : bounds.size
        let zoom = max(1.0, zoomScale)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        playerLayer.setAffineTransform(CGAffineTransform(scaleX: zoom, y: zoom))
        displayLayer.bounds = CGRect(origin: .zero, size: size)
        displayLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        let rotation = CGAffineTransform(
            a: transform.a, b: transform.b, c: transform.c, d: transform.d, tx: 0, ty: 0
        )
        let scale = CGAffineTransform(scaleX: zoom, y: zoom)
        displayLayer.setAffineTransform(scale.concatenating(rotation))
        let topHeight = min(180, bounds.height * 0.35)
        topGradient.frame = CGRect(x: 0, y: 0, width: bounds.width, height: topHeight)
        let bottomHeight = min(230, bounds.height * 0.5)
        bottomGradient.frame = CGRect(
            x: 0, y: bounds.height - bottomHeight, width: bounds.width, height: bottomHeight
        )
        CATransaction.commit()
        if !controlsVisible { updateSubtitleOverlay(at: player.currentTime().seconds) }
    }

    private var isInterpolatedRendering: Bool {
        interpolator != nil && !displayLayer.isHidden
    }

    private var isPlaying: Bool {
        if didReachEnd { return false }
        return player.timeControlStatus == .playing || player.timeControlStatus == .waitingToPlayAtSpecifiedRate
    }

    private func nonNegative(_ time: CMTime) -> CMTime {
        CMTimeCompare(time, .zero) < 0 ? .zero : time
    }

    private func syncTimebaseTime() {
        guard let timebase else { return }
        if isInterpolatedRendering && isPlaying && !didReachEnd {
            let base = player.currentTime()
            let delayed = nonNegative(CMTimeSubtract(base, videoDelay))
            CMTimebaseSetTime(timebase, time: delayed)
            CMTimebaseSetRate(timebase, rate: 1)
        } else {
            CMTimebaseSetTime(timebase, time: nonNegative(player.currentTime()))
            CMTimebaseSetRate(timebase, rate: 0)
        }
    }

    private func updateTimebaseRate() {
        syncTimebaseTime()
    }

    private func handleTimeUpdate(_ time: CMTime) {
        updateTimeUI(time)
        let seconds = time.seconds.isFinite ? time.seconds : 0
        if let a = abStart, let b = abEnd, !isPanSeeking, isPlaying, seconds >= b - 0.03 {
            seek(to: a)
            return
        }
        updateSubtitleOverlay(at: seconds)
        if isPlaying { savePlaybackProgress(force: false) }
    }

    private func handleTimeControlStatusChange() {
        let status = player.timeControlStatus
        guard status != lastTimeControlStatus else { return }
        lastTimeControlStatus = status
        syncTimebaseTime()
        updatePlayButton()
        updateSpinner()
        if status == .playing {
            scheduleControlsHide()
        } else {
            controlsTimer?.invalidate()
            controlsTimer = nil
            if status == .paused {
                savePlaybackProgress(force: true)
            }
            updateSubtitleOverlay(at: player.currentTime().seconds)
        }
    }

    private func handleTimeJumped() {
        interpolator?.reset()
        syncTimebaseTime()
        if !isPlaying {
            interpolator?.update(itemTime: player.currentTime())
        }
    }

    private func handlePlaybackEnded() {
        didReachEnd = true
        savePlaybackProgress(force: true)
        syncTimebaseTime()
        updatePlayButton()
        updateTimeUI(player.currentTime())
        updateSpinner()
        showControls()
        if repeatMode == .single {
            didReachEnd = false
            seek(to: 0)
            startPlayerPlayback()
            return
        }
        if ProcessInfo.processInfo.environment["MEDIAKIT_UI_TEST_HOLD_ITEM"] == "1" { return }
        let autoNext = UserDefaults.standard.bool(forKey: PlayerPreferenceKey.autoPlayNextEpisode)
        guard playlistURLs.count > 1, let idx = playlistURLs.firstIndex(of: url) else { return }
        if idx + 1 < playlistURLs.count, autoNext || repeatMode == .list {
            playPlaylistItem(index: idx + 1)
        } else if idx == playlistURLs.count - 1, repeatMode == .list {
            playPlaylistItem(index: 0)
        }
    }

    private func updateTimeUI(_ time: CMTime) {
        let seconds = time.seconds.isFinite ? max(0, time.seconds) : 0
        let duration = player.currentItem?.duration.seconds ?? 0
        let safeDuration = duration.isFinite && duration > 0 ? duration : 0
        if !sliderDragging && !isPanSeeking {
            currentLabel.text = formatTime(seconds)
            slider.value = safeDuration > 0 ? Float(max(0, min(seconds / safeDuration, 1))) : 0
        }
        durationLabel.text = formatTime(safeDuration)
    }

    private func formatTime(_ value: Double) -> String {
        guard value.isFinite, value > 0 else { return "00:00" }
        let total = Int(value.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, seconds) }
        return String(format: "%02d:%02d", minutes, seconds)
    }

    private func updatePlayButton() {
        let symbol: String
        if didReachEnd {
            symbol = "arrow.counterclockwise"
        } else if isPlaying {
            symbol = "pause.fill"
        } else {
            symbol = "play.fill"
        }
        playButton.setImage(UIImage(systemName: symbol), for: .normal)
        if didReachEnd {
            playButton.accessibilityLabel = "重播"
        } else if isPlaying {
            playButton.accessibilityLabel = "暂停"
        } else {
            playButton.accessibilityLabel = "播放"
        }
    }

    private func updateSpinner() {
        let initialPreparing = !hasStartedPlayer && (status.phase == .checking || status.phase == .preparing)
        let waiting = hasStartedPlayer && (
            player.timeControlStatus == .waitingToPlayAtSpecifiedRate
            || player.currentItem?.status == .unknown
        )
        if initialPreparing || waiting {
            spinner.startAnimating()
        } else {
            spinner.stopAnimating()
        }
    }

    private func updateVolumeUI() {
        volumeSlider.value = player.volume
        let imageName = player.volume <= 0.001 ? "speaker.slash.fill" : "speaker.wave.2.fill"
        muteButton.setImage(UIImage(systemName: imageName), for: .normal)
        muteButton.accessibilityLabel = player.volume <= 0.001 ? "取消静音" : "静音"
    }

    private func updateSpeedButton() {
        speedButton.setTitle(formatPlaybackRate(playbackRate), for: .normal)
    }

    private func updateLockButton() {
        let imageName = isLocked ? "lock.fill" : "lock.open.fill"
        lockButton.setImage(UIImage(systemName: imageName), for: .normal)
        lockButton.accessibilityLabel = isLocked ? "解锁屏幕" : "锁定屏幕"
    }

    private func updateRotateButton() {
        rotateButton.setImage(UIImage(systemName: isLandscapePresentation ? "arrow.clockwise" : "arrow.clockwise"), for: .normal)
        rotateButton.accessibilityLabel = isLandscapePresentation ? "切换为竖屏" : "切换为横屏"
    }

    private func updateStatusUI(forceRecord: Bool = false) {
        let color: UIColor
        switch status.phase {
        case .checking, .preparing:
            color = UIColor.systemOrange.withAlphaComponent(0.88)
        case .active:
            color = status.stats.interpolatedFrameCount > 0
                ? UIColor.systemGreen.withAlphaComponent(0.88)
                : UIColor.systemTeal.withAlphaComponent(0.88)
        case .native:
            color = UIColor.systemOrange.withAlphaComponent(0.88)
        case .failed:
            color = UIColor.systemRed.withAlphaComponent(0.9)
        }
        let title = status.badgeText
        if title != lastChipTitle || color != lastChipColor {
            lastChipTitle = title
            lastChipColor = color
            UIView.performWithoutAnimation {
                self.statusChip.setTitle(title, for: .normal)
                self.statusChip.backgroundColor = color
                self.statusChip.layoutIfNeeded()
            }
        }

        let detailText = status.diagnosticText(videoName: url.lastPathComponent)
        if isStatusPanelVisible {
            statusDetailView.text = detailText
        }
        if model.statusBadge != title { model.statusBadge = title }
        if presentedViewController != nil, model.statusDetail != detailText {
            model.statusDetail = detailText
        }

        let now = CACurrentMediaTime()
        guard forceRecord || now - lastDiagnosticsTime >= 2.0 else { return }
        lastDiagnosticsTime = now
        switch status.phase {
        case .checking:
            break
        default:
            FrameInterpolationDiagnostics.shared.record(detailText)
        }
    }

    private func showControls() {
        guard !isLocked else { return }
        controlsTimer?.invalidate()
        controlsTimer = nil
        controlsContainer.isHidden = false
        controlsContainer.alpha = 1
        controlsVisible = true
        updateSubtitleOverlay(at: player.currentTime().seconds)
        if isPlaying && !sliderDragging && !isPanSeeking && !isLongPressing && !isStatusPanelVisible {
            scheduleControlsHide()
        }
    }

    private func scheduleControlsHide() {
        guard !isLocked, !isStatusPanelVisible, !sliderDragging, !isPanSeeking, !isLongPressing, isPlaying else { return }
        if ProcessInfo.processInfo.environment["MEDIAKIT_UI_TEST_KEEP_HUD"] == "1" { return }
        controlsTimer?.invalidate()
        let timer = Timer(timeInterval: 3.0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in self?.hideControlsIfAllowed() }
        }
        RunLoop.main.add(timer, forMode: .common)
        controlsTimer = timer
    }

    private func hideControlsIfAllowed() {
        guard !isLocked, !isStatusPanelVisible, !sliderDragging, !isPanSeeking, !isLongPressing, isPlaying else { return }
        hideControls()
    }

    private func hideControls() {
        controlsTimer?.invalidate()
        controlsTimer = nil
        controlsVisible = false
        updateSubtitleOverlay(at: player.currentTime().seconds)
        UIView.animate(withDuration: 0.2, animations: {
            self.controlsContainer.alpha = 0
        }, completion: { _ in
            if !self.controlsVisible {
                self.controlsContainer.isHidden = true
                self.updateSubtitleOverlay(at: self.player.currentTime().seconds)
            }
        })
    }

    private func showStatusPanel() {
        controlsTimer?.invalidate()
        controlsTimer = nil
        isStatusPanelVisible = true
        statusDetailView.text = status.diagnosticText(videoName: url.lastPathComponent)
        statusPanel.isHidden = false
        statusPanel.alpha = 0
        UIView.animate(withDuration: 0.18) { self.statusPanel.alpha = 1 }
    }

    private func hideStatusPanel() {
        isStatusPanelVisible = false
        statusPanel.isHidden = true
        if isPlaying && !isLocked { scheduleControlsHide() }
    }

    private func showToast(_ text: String, duration: TimeInterval = 1.2) {
        toastTimer?.invalidate()
        toastLabel.text = text
        toastLabel.isHidden = false
        toastLabel.alpha = 1
        let timer = Timer(timeInterval: duration, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                UIView.animate(withDuration: 0.2, animations: {
                    self.toastLabel.alpha = 0
                }, completion: { _ in
                    if self.toastLabel.alpha < 0.05 { self.toastLabel.isHidden = true }
                })
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        toastTimer = timer
    }

    private func seek(to seconds: Double) {
        guard let item = player.currentItem else { return }
        let duration = item.duration.seconds
        guard duration.isFinite, duration > 0 else { return }
        let target = max(0, min(seconds, duration))
        let time = CMTime(seconds: target, preferredTimescale: 600)
        didReachEnd = false
        interpolator?.reset()
        if let timebase {
            CMTimebaseSetTime(timebase, time: time)
            CMTimebaseSetRate(timebase, rate: 0)
        }
        let wasPlaying = isPlaying
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.interpolator?.reset()
                self.syncTimebaseTime()
                self.updateTimeUI(time)
                self.updatePlayButton()
                self.updateSubtitleOverlay(at: target)
                if !wasPlaying {
                    self.interpolator?.update(itemTime: time)
                }
            }
        }
    }

    private func skip(by seconds: Double) {
        let current = player.currentTime().seconds
        let duration = player.currentItem?.duration.seconds ?? 0
        guard duration.isFinite, duration > 0 else { return }
        let target = max(0, min(max(0, current) + seconds, duration))
        seek(to: target)
        let amount = Int(abs(seconds).rounded())
        showToast(seconds >= 0 ? "快进 \(amount) 秒" : "后退 \(amount) 秒")
        showControls()
    }

    private func setPlaybackRate(_ rate: Double, userInitiated: Bool) {
        let wasPlaying = isPlaying
        let previous = playbackRate
        playbackRate = rate
        player.defaultRate = Float(rate)
        updateSpeedButton()

        if abs(rate - 1.0) > 0.001 {
            if interpolator != nil || isPreparingInterpolation || status.phase == .active {
                suspendInterpolationForSpeed(rate: rate)
            } else if case .native(.speedChanged) = status.phase {
                status.phase = .native(.speedChanged(rate))
                updateStatusUI(forceRecord: true)
            }
            if wasPlaying {
                player.playImmediately(atRate: Float(rate))
            }
        } else {
            if wasPlaying {
                player.playImmediately(atRate: 1.0)
            }
            if case .native(.speedChanged) = status.phase, interpolationPlan != nil {
                restartInterpolation(message: "正在恢复补帧…")
            }
        }
        updatePlayButton()
        updateTimebaseRate()
        if userInitiated, abs(previous - rate) > 0.001 {
            showToast("播放速度 \(formatPlaybackRate(rate))")
        }
    }

    private func suspendInterpolationForSpeed(rate: Double) {
        stopInterpolation(keepPlan: true)
        displayLayer.isHidden = true
        playerLayer.isHidden = false
        layoutVideoLayer()
        status.phase = .native(.speedChanged(rate))
        status.message = "非 1× 倍速使用原片渲染，补帧已暂停；切回 1× 后自动恢复"
        updateStatusUI(forceRecord: true)
        updateSpinner()
        refreshPanelModel()
        showToast("非 1× 倍速已暂停补帧，切回 1× 自动恢复", duration: 2.0)
    }

    private func captureScreenshot() {
        let time = player.currentTime()
        finishPanelAndRun { [weak self] in
            self?.performScreenshot(at: time)
        }
    }

    private func performScreenshot(at time: CMTime) {
        let videoURL = url
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var captured: UIImage?
            let asset = AVURLAsset(url: videoURL)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
            generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
            if let cgImage = try? generator.copyCGImage(at: time, actualTime: nil) {
                captured = UIImage(cgImage: cgImage)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                if captured == nil {
                    let renderer = UIGraphicsImageRenderer(bounds: self.view.bounds)
                    captured = renderer.image { _ in
                        self.view.drawHierarchy(in: self.view.bounds, afterScreenUpdates: true)
                    }
                }
                guard let image = captured else {
                    self.showToast("截图失败")
                    return
                }
                self.saveScreenshotToPhotos(image)
            }
        }
    }

    private func saveScreenshotToPhotos(_ image: UIImage) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { [weak self] auth in
            guard auth == .authorized || auth == .limited else {
                DispatchQueue.main.async { self?.showToast("未获得相册写入权限，无法保存截图") }
                return
            }
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAsset(from: image)
            } completionHandler: { success, error in
                DispatchQueue.main.async {
                    if success {
                        self?.showToast("截图已保存到相册")
                    } else {
                        self?.showToast("保存截图失败：\(error?.localizedDescription ?? "未知错误")")
                    }
                }
            }
        }
    }

    private func openUniversalPlayer() {
        guard let onSwitchToUniversal else {
            showToast("当前无法切换全能播放器")
            return
        }
        player.pause()
        syncTimebaseTime()
        updatePlayButton()
        savePlaybackProgress(force: true)
        let state = currentHandoffState()
        finishPanelAndRun { [weak self] in
            self?.onSwitchToUniversal?(state)
        }
    }

    private func openSystemPlayer() {
        guard let onSwitchToSystem else {
            showToast("当前无法切换系统播放器")
            return
        }
        let time = player.currentTime()
        player.pause()
        syncTimebaseTime()
        updatePlayButton()
        savePlaybackProgress(force: true)
        finishPanelAndRun { [weak self] in
            self?.onSwitchToSystem?(time)
        }
    }

    @objc private func closeTapped() {
        player.pause()
        savePlaybackProgress(force: true)
        if let onClose { onClose() } else { dismiss(animated: true) }
    }

    @objc private func playTapped() {
        if isLocked { return }
        if !hasStartedPlayer && (status.phase == .checking || status.phase == .preparing) {
            showToast("正在准备播放…")
            return
        }
        if didReachEnd {
            didReachEnd = false
            seek(to: 0)
            startPlayerPlayback()
        } else if isPlaying {
            player.pause()
        } else {
            startPlayerPlayback()
        }
        syncTimebaseTime()
        updatePlayButton()
        updateSpinner()
        showControls()
    }

    @objc private func skipBackTapped() { skip(by: -10) }

    @objc private func skipForwardTapped() { skip(by: 10) }

    @objc private func muteTapped() {
        if player.volume > 0.001 {
            lastNonZeroVolume = player.volume
            player.volume = 0
        } else {
            player.volume = max(lastNonZeroVolume, 0.5)
        }
        updateVolumeUI()
    }

    @objc private func volumeChanged() {
        player.volume = volumeSlider.value
        if player.volume > 0.001 { lastNonZeroVolume = player.volume }
        updateVolumeUI()
    }

    @objc private func speedTapped() {
        if isLocked { return }
        let options: [(String, Double)] = [
            ("0.5×", 0.5),
            ("0.75×", 0.75),
            ("1×", 1.0),
            ("1.25×", 1.25),
            ("1.5×", 1.5),
            ("2×", 2.0),
        ]
        let sheet = UIAlertController(title: "播放速度", message: nil, preferredStyle: .actionSheet)
        for (title, rate) in options {
            let isCurrent = abs(rate - playbackRate) < 0.001
            let actionTitle = (isCurrent ? "✓ " : "") + title + (isCurrent ? "（当前）" : "")
            sheet.addAction(UIAlertAction(title: actionTitle, style: .default) { [weak self] _ in
                self?.setPlaybackRate(rate, userInitiated: true)
            })
        }
        sheet.addAction(UIAlertAction(title: "取消", style: .cancel))
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = speedButton
            popover.sourceRect = speedButton.bounds
        }
        present(sheet, animated: true)
    }

    @objc private func moreTapped() {
        if isLocked { return }
        presentPanel(.more)
    }

    @objc private func rotateTapped() {
        guard let scene = view.window?.windowScene ?? playerScene else { return }
        if isLandscapePresentation {
            if let original = originalOrientationMask {
                PlayerOrientationDelegate.restore(original, in: scene)
            }
            originalOrientationMask = nil
            isLandscapePresentation = false
        } else if let original = PlayerOrientationDelegate.enterLandscape(in: scene) {
            originalOrientationMask = original
            isLandscapePresentation = true
        }
        updateRotateButton()
        showControls()
    }

    @objc private func lockTapped() {
        isLocked = true
        hideStatusPanel()
        statusChip.isHidden = true
        updateLockButton()
        hideControls()
        showToast("屏幕已锁定 · 双击解锁", duration: 2.0)
    }

    @objc private func statusChipTapped() {
        if isStatusPanelVisible {
            hideStatusPanel()
        } else {
            showStatusPanel()
        }
    }

    @objc private func statusPanelCloseTapped() {
        hideStatusPanel()
    }

    @objc private func viewTapped() {
        if isLocked { return }
        if controlsVisible {
            hideControls()
        } else {
            showControls()
        }
    }

    @objc private func doubleTapped(_ gesture: UITapGestureRecognizer) {
        if isLocked {
            isLocked = false
            statusChip.isHidden = false
            updateLockButton()
            showControls()
            showToast("已解锁")
            return
        }
        guard isPlaying else {
            playTapped()
            return
        }
        let x = gesture.location(in: view).x
        let width = max(view.bounds.width, 1)
        if x < width * 0.3 {
            let step = UserDefaults.standard.double(forKey: PlayerPreferenceKey.doubleTapSeekSeconds)
            skip(by: -(step > 0 ? step : 10))
        } else if x > width * 0.7 {
            let step = UserDefaults.standard.double(forKey: PlayerPreferenceKey.doubleTapSeekSeconds)
            skip(by: (step > 0 ? step : 10))
        } else {
            playTapped()
        }
    }

    @objc private func panRecognized(_ gesture: UIPanGestureRecognizer) {
        guard !isLocked else { return }
        let translation = gesture.translation(in: view)
        switch gesture.state {
        case .began:
            controlsTimer?.invalidate()
            controlsTimer = nil
            panMode = .undecided
            panStartLocation = gesture.location(in: view)
            panStartTime = max(0, player.currentTime().seconds)
            panSeekTarget = panStartTime
            panStartVolume = Double(player.volume)
            panStartBrightness = Double(UIScreen.main.brightness)
        case .changed:
            if panMode == .undecided {
                if abs(translation.x) > 12 || abs(translation.y) > 12 {
                    if abs(translation.x) > abs(translation.y) {
                        panMode = .seek
                        isPanSeeking = true
                    } else if panStartLocation.x < view.bounds.midX {
                        panMode = .brightness
                    } else {
                        panMode = .volume
                    }
                }
            }
            switch panMode {
            case .seek:
                let duration = player.currentItem?.duration.seconds ?? 0
                guard duration.isFinite, duration > 0 else { break }
                let span = min(max(duration, 15), 90)
                let delta = Double(translation.x / max(view.bounds.width, 1)) * span
                let target = max(0, min(panStartTime + delta, duration))
                panSeekTarget = target
                currentLabel.text = formatTime(target)
                slider.value = Float(target / duration)
                showToast("\(formatTime(panStartTime)) → \(formatTime(target))", duration: 0.8)
            case .brightness:
                let value = max(0, min(1, panStartBrightness - Double(translation.y / max(view.bounds.height, 1)) * 1.2))
                if abs(value - panStartBrightness) > 0.002 { didChangeBrightness = true }
                UIScreen.main.brightness = CGFloat(value)
                showToast("亮度 \(Int((value * 100).rounded()))%", duration: 0.8)
            case .volume:
                let value = max(0, min(1, panStartVolume - Double(translation.y / max(view.bounds.height, 1)) * 1.2))
                player.volume = Float(value)
                if player.volume > 0.001 { lastNonZeroVolume = player.volume }
                updateVolumeUI()
                showToast("音量 \(Int((value * 100).rounded()))%", duration: 0.8)
            default:
                break
            }
        case .ended, .cancelled, .failed:
            if panMode == .seek {
                let target = panSeekTarget
                isPanSeeking = false
                seek(to: target)
            }
            panMode = .none
            showControls()
        default:
            break
        }
    }

    @objc private func longPressRecognized(_ gesture: UILongPressGestureRecognizer) {
        guard !isLocked else { return }
        switch gesture.state {
        case .began:
            guard isPlaying else { return }
            isLongPressing = true
            longPressPreviousRate = playbackRate
            if abs(playbackRate - 2.0) > 0.001 {
                setPlaybackRate(2.0, userInitiated: false)
                showToast("2× 快进中")
            }
        case .ended, .cancelled, .failed:
            guard isLongPressing else { return }
            isLongPressing = false
            let restore = abs(longPressPreviousRate - 1.0) < 0.001 ? 1.0 : longPressPreviousRate
            if abs(playbackRate - 2.0) < 0.001 {
                setPlaybackRate(restore, userInitiated: false)
                showToast("已恢复 \(formatPlaybackRate(restore))")
            }
            showControls()
        default:
            break
        }
    }

    @objc private func sliderTouchDown() {
        sliderDragging = true
        controlsTimer?.invalidate()
        controlsTimer = nil
        controlsContainer.alpha = 1
        controlsVisible = true
    }

    @objc private func sliderChanged() {
        let duration = player.currentItem?.duration.seconds ?? 0
        let safeDuration = duration.isFinite && duration > 0 ? duration : 0
        currentLabel.text = formatTime(Double(slider.value) * safeDuration)
    }

    @objc private func sliderTouchEnded() {
        sliderDragging = false
        let duration = player.currentItem?.duration.seconds ?? 0
        let safeDuration = duration.isFinite && duration > 0 ? duration : 0
        seek(to: Double(slider.value) * safeDuration)
        showControls()
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        gestureRecognizer is UIPinchGestureRecognizer || otherGestureRecognizer is UIPinchGestureRecognizer
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var current = touch.view
        while let view = current {
            if view is UIControl { return false }
            if view === statusPanel || view.isDescendant(of: statusPanel) { return false }
            current = view.superview
        }
        if isLocked {
            if let tap = gestureRecognizer as? UITapGestureRecognizer, tap.numberOfTapsRequired == 2 {
                return true
            }
            return false
        }
        return true
    }

    private func presentFailure(_ error: Error?) {
        guard presentedViewController == nil else { return }
        let message = error?.localizedDescription ?? "播放器无法播放此视频"
        let alert = UIAlertController(title: "播放失败", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default) { [weak self] _ in
            self?.closeTapped()
        })
        present(alert, animated: true)
    }

    private func applyInitialOrientationIfNeeded() {
        guard startLandscape, !didApplyInitialOrientation else { return }
        didApplyInitialOrientation = true
        guard let scene = playerScene ?? view.window?.windowScene else { return }
        if let original = PlayerOrientationDelegate.enterLandscape(in: scene) {
            originalOrientationMask = original
            isLandscapePresentation = true
            updateRotateButton()
        }
    }

    private func restoreOrientationIfNeeded() {
        guard let original = originalOrientationMask else { return }
        if let scene = playerScene ?? view.window?.windowScene {
            PlayerOrientationDelegate.restore(original, in: scene)
        }
        originalOrientationMask = nil
        isLandscapePresentation = false
    }

    private func stopPlayback() {
        guard !didStop else { return }
        didStop = true
        pendingStartTime = nil
        prepareTask?.cancel()
        prepareTask = nil
        interpolationRecoveryTask?.cancel()
        interpolationRecoveryTask = nil
        selectionTask?.cancel()
        selectionTask = nil
        subtitleLoadGeneration += 1
        secondaryLoadGeneration += 1
        sleepTimer?.invalidate()
        sleepTimer = nil
        sleepDeadline = nil
        displayLink?.invalidate()
        displayLink = nil
        healthTimer?.invalidate()
        healthTimer = nil
        controlsTimer?.invalidate()
        controlsTimer = nil
        toastTimer?.invalidate()
        toastTimer = nil
        legibleOutput.setDelegate(nil, queue: nil)

        if let timeObserver {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        statusObservation?.invalidate()
        statusObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        for observer in [endObserver, jumpObserver, backgroundObserver, foregroundObserver, interruptionObserver] {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }
        endObserver = nil
        jumpObserver = nil
        backgroundObserver = nil
        foregroundObserver = nil
        interruptionObserver = nil

        player.pause()
        displayLayer.sampleBufferRenderer.stopRequestingMediaData()
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        let engine = interpolator
        interpolator = nil
        if let engine {
            Task { await engine.stop() }
        }
        player.replaceCurrentItem(with: nil)
        videoOutput = nil

        if didChangeBrightness, let originalBrightness {
            UIScreen.main.brightness = originalBrightness
            didChangeBrightness = false
        }
        restoreOrientationIfNeeded()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}