import AVFoundation
import Combine
import CoreMedia
import CoreVideo
import UIKit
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
        case .metadataTimeout: return "读取视频信息超时（超过 4 秒）"
        case .metadataFailed(let message): return "读取视频信息失败：\(message)"
        case .noVideoTrack: return "未找到视频轨道"
        case .frameRateUnavailable: return "无法识别视频帧率"
        case .frameRateTooHigh(let fps): return String(format: "源帧率为 %.2f fps，补帧仅支持 50 fps 以下", fps)
        case .hdr(let description): return "检测到 \(description)，补帧仅支持 SDR 视频"
        case .resolutionTooLarge(let width, let height): return "分辨率 \(width)×\(height) 超过低延迟补帧的 1080p 上限，已使用原片播放"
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
            async let naturalSizeValue: CGSize = track.load(.naturalSize)
            async let transformValue: CGAffineTransform = track.load(.preferredTransform)
            async let descriptionsValue: [CMFormatDescription] = track.load(.formatDescriptions)
            let (fps, naturalSize, transform, descriptions) = try await (
                fpsValue, naturalSizeValue, transformValue, descriptionsValue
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
            return .success(FrameInterpolationMediaInfo(
                width: width,
                height: height,
                nominalFrameRate: Double(fps),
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
        layer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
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
            let midPTS = CMTime(seconds: midSeconds, preferredTimescale: 600)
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
        renderer.stopRequestingMediaData()
        renderer.flush(removingDisplayedImage: true, completionHandler: nil)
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
            renderer.stopRequestingMediaData()
            renderer.flush(removingDisplayedImage: true, completionHandler: nil)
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
        guard let renderer = layer?.sampleBufferRenderer else { return }
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            onEvent?(.rendererNeedsFlush)
            return
        }
        if renderer.isReadyForMoreMediaData {
            renderer.enqueue(sampleBuffer)
            if renderer.status == .failed {
                onEvent?(.rendererNeedsFlush)
            }
            return
        }
        stats.rendererBackpressureCount += 1
        renderer.requestMediaDataWhenReady(on: enqueueQueue) { [weak renderer] in
            guard let renderer else { return }
            renderer.stopRequestingMediaData()
            if renderer.isReadyForMoreMediaData {
                renderer.enqueue(sampleBuffer)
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

final class InterpolatedMoviePlayerController: UIViewController, UIGestureRecognizerDelegate {
    var onClose: (() -> Void)?
    var onSwitchToSystem: ((CMTime) -> Void)?
    var onSwitchToUniversal: ((CMTime) -> Void)?
    var initialStartTime: CMTime?
    private var pendingStartTime: CMTime?

    private let url: URL
    private let startLandscape: Bool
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
    private let topGradient = CAGradientLayer()
    private let bottomGradient = CAGradientLayer()
    private let closeButton = UIButton(type: .system)
    private let moreButton = UIButton(type: .system)
    private let rotateButton = UIButton(type: .system)
    private let playButton = UIButton(type: .system)
    private let skipBackButton = UIButton(type: .system)
    private let skipForwardButton = UIButton(type: .system)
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

    init(url: URL, startLandscape: Bool = false) {
        self.url = url
        self.startLandscape = startLandscape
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
        setupDisplayLayer()
        setupPlayer()
        setupControls()
        updateTimeUI(.zero)
        updateVolumeUI()
        updateSpeedButton()
        updateLockButton()
        updateRotateButton()
        updateStatusUI(forceRecord: false)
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
            applyPendingStartTimeIfReady()
        }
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
        player.defaultRate = 1
        player.volume = 1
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

        configureCircleButton(playButton, radius: 30, image: "play.fill", label: "播放")
        playButton.addTarget(self, action: #selector(playTapped), for: .touchUpInside)

        configureCircleButton(skipBackButton, radius: 22, image: "gobackward.10", label: "后退 10 秒")
        skipBackButton.addTarget(self, action: #selector(skipBackTapped), for: .touchUpInside)

        configureCircleButton(skipForwardButton, radius: 22, image: "goforward.10", label: "前进 10 秒")
        skipForwardButton.addTarget(self, action: #selector(skipForwardTapped), for: .touchUpInside)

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

            statusChip.topAnchor.constraint(equalTo: safe.topAnchor, constant: 15),
            statusChip.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            statusChip.heightAnchor.constraint(equalToConstant: 30),
            statusChip.leadingAnchor.constraint(greaterThanOrEqualTo: closeButton.trailingAnchor, constant: 8),
            statusChip.trailingAnchor.constraint(lessThanOrEqualTo: rotateButton.leadingAnchor, constant: -8),
            statusChip.widthAnchor.constraint(lessThanOrEqualToConstant: 230),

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

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped))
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

        view.addGestureRecognizer(singleTap)
        view.addGestureRecognizer(doubleTap)
        view.addGestureRecognizer(pan)
        view.addGestureRecognizer(longPress)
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
        let interval = CMTime(value: 1, timescale: 4)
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
            try? await Task.sleep(for: .seconds(4))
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
            startNativePlayback(reason: reason)
            return
        }

        videoTransform = info.preferredTransform
        status.sourceFPS = info.nominalFrameRate
        status.resolution = CGSize(width: info.width, height: info.height)
        let fps = info.nominalFrameRate > 0 ? info.nominalFrameRate : 30
        let delay = min(max(1.5 / fps, 0.05), 0.10)
        videoDelay = CMTime(seconds: delay, preferredTimescale: 600)
        view.setNeedsLayout()

        if let reason = eligibilityReason(for: info) {
            startNativePlayback(reason: reason)
            return
        }

        guard #available(iOS 26.0, *) else {
            startNativePlayback(reason: .systemUnavailable)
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
            startNativePlayback(reason: reason)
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
                sourceFPS: info.nominalFrameRate,
                summary: preparation.summary
            )
            engine.attach(videoOutput: output, layer: displayLayer)
            configureInterpolatedRendering()
            status = FrameInterpolationStatus(
                phase: .active,
                sourceFPS: info.nominalFrameRate,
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
        if !(info.nominalFrameRate > 0) { return .frameRateUnavailable }
        if info.nominalFrameRate >= 50 { return .frameRateTooHigh(info.nominalFrameRate) }
        if max(info.width, info.height) > 1920 || info.width * info.height > 1920 * 1080 {
            return .resolutionTooLarge(width: info.width, height: info.height)
        }
        if let hdr = info.hdrDescription { return .hdr(hdr) }
        return nil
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
        stopInterpolation(keepPlan: false)
        displayLayer.isHidden = true
        playerLayer.isHidden = false
        layoutVideoLayer()
        status.phase = .native(reason)
        status.message = nil
        updateStatusUI(forceRecord: true)
        if wasPlaying { startPlayerPlayback() }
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
                self.status.phase = .native(reason)
                self.status.message = nil
                self.updateStatusUI(forceRecord: true)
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
        guard interpolator != nil || isPreparingInterpolation || status.phase == .active else { return }
        if ProcessInfo.processInfo.isLowPowerModeEnabled {
            enterNativePolicyFallback(.lowPowerMode)
            return
        }
        let thermal = ProcessInfo.processInfo.thermalState
        if thermal == .serious || thermal == .critical {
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
        playerLayer.frame = bounds
        let transform = videoTransform
        let quarterTurn = abs(transform.b) > abs(transform.a)
        let size = quarterTurn ? CGSize(width: bounds.height, height: bounds.width) : bounds.size
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.bounds = CGRect(origin: .zero, size: size)
        displayLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        displayLayer.setAffineTransform(CGAffineTransform(
            a: transform.a, b: transform.b, c: transform.c, d: transform.d, tx: 0, ty: 0
        ))
        let topHeight = min(180, bounds.height * 0.35)
        topGradient.frame = CGRect(x: 0, y: 0, width: bounds.width, height: topHeight)
        let bottomHeight = min(230, bounds.height * 0.5)
        bottomGradient.frame = CGRect(
            x: 0, y: bounds.height - bottomHeight, width: bounds.width, height: bottomHeight
        )
        CATransaction.commit()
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
        syncTimebaseTime()
        updatePlayButton()
        updateTimeUI(player.currentTime())
        updateSpinner()
        showControls()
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
        UIView.animate(withDuration: 0.2, animations: {
            self.controlsContainer.alpha = 0
        }, completion: { _ in
            if !self.controlsVisible { self.controlsContainer.isHidden = true }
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
        showToast(seconds >= 0 ? "快进 10 秒" : "后退 10 秒")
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
    }

    private func openUniversalPlayer() {
        guard let onSwitchToUniversal else {
            showToast("当前无法切换全能播放器")
            return
        }
        let time = player.currentTime()
        player.pause()
        syncTimebaseTime()
        updatePlayButton()
        onSwitchToUniversal(time)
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
        onSwitchToSystem(time)
    }

    @objc private func closeTapped() {
        player.pause()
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
        let sheet = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: "用系统播放器打开（画中画 / 投屏 / 字幕）", style: .default) { [weak self] _ in
            self?.openSystemPlayer()
        })
        sheet.addAction(UIAlertAction(title: "用全能播放器打开（外挂字幕 / 倍速 / 手势）", style: .default) { [weak self] _ in
            self?.openUniversalPlayer()
        })
        sheet.addAction(UIAlertAction(title: "查看补帧状态", style: .default) { [weak self] _ in
            self?.showStatusPanel()
        })
        sheet.addAction(UIAlertAction(title: "取消", style: .cancel))
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = moreButton
            popover.sourceRect = moreButton.bounds
        }
        present(sheet, animated: true)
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

    @objc private func doubleTapped() {
        if isLocked {
            isLocked = false
            statusChip.isHidden = false
            updateLockButton()
            showControls()
            showToast("已解锁")
            return
        }
        playTapped()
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
        displayLink?.invalidate()
        displayLink = nil
        healthTimer?.invalidate()
        healthTimer = nil
        controlsTimer?.invalidate()
        controlsTimer = nil
        toastTimer?.invalidate()
        toastTimer = nil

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