import AVFoundation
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

enum FrameInterpolationSupport {
    static var isAvailable: Bool {
        if #available(iOS 26.0, *) {
            return VTLowLatencyFrameInterpolationConfiguration.isSupported
        }
        return false
    }

    static func isEligible(url: URL) async -> Bool {
        let asset = AVURLAsset(url: url)
        guard let tracks = try? await asset.loadTracks(withMediaType: .video),
              let track = tracks.first else { return false }
        if let fps = try? await track.load(.nominalFrameRate), fps >= 50 { return false }
        let descriptions = (try? await track.load(.formatDescriptions)) ?? []
        for description in descriptions {
            guard let extensions = CMFormatDescriptionGetExtensions(description) as? [String: Any] else { continue }
            if let transfer = extensions[kCVImageBufferTransferFunctionKey as String] as? String {
                let hlg = kCVImageBufferTransferFunction_ITU_R_2100_HLG as String
                let pq = kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String
                if transfer == hlg || transfer == pq { return false }
            }
            if let primaries = extensions[kCVImageBufferColorPrimariesKey as String] as? String,
               primaries == kCVImageBufferColorPrimaries_ITU_R_2020 as String {
                return false
            }
        }
        return true
    }
}

@available(iOS 26.0, *)
@MainActor
final class FrameInterpolator {
    private enum Fault: Error {
        case missingImageBuffer
        case missingPool
        case missingConfiguration
        case missingParameters
        case failedToCreatePixelBuffer
    }

    private let numberOfInterpolatedFrames = 1
    private var processor = VTFrameProcessor()
    private var pixelBufferPool: CVPixelBufferPool?
    private var configuredSize = CGSize.zero
    private var failedSize = CGSize.zero
    private var frameProcessorActive = false
    private var videoOutput: AVPlayerItemVideoOutput?
    private var layer: AVSampleBufferDisplayLayer?
    private var previousSampleBuffer: CMSampleBuffer?
    private var pendingSampleBuffer: CMSampleBuffer?
    private var isProcessing = false
    private var generation = 0
    private let enqueueQueue = DispatchQueue(label: "local.mediakit.frame-interpolation")

    func configure(videoOutput: AVPlayerItemVideoOutput, layer: AVSampleBufferDisplayLayer) {
        self.videoOutput = videoOutput
        self.layer = layer
        generation += 1
        pendingSampleBuffer = nil
        previousSampleBuffer = nil
        layer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }

    func resetState() {
        generation += 1
        pendingSampleBuffer = nil
        previousSampleBuffer = nil
        layer?.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }

    func stop() {
        generation += 1
        pendingSampleBuffer = nil
        previousSampleBuffer = nil
        isProcessing = false
        videoOutput = nil
        layer?.sampleBufferRenderer.stopRequestingMediaData()
        if frameProcessorActive {
            processor.endSession()
            frameProcessorActive = false
        }
        processor = VTFrameProcessor()
        pixelBufferPool = nil
        configuredSize = .zero
        layer = nil
    }

    func updatePixelBufferImage() {
        guard let output = videoOutput else { return }
        let itemTime = output.itemTime(forHostTime: CACurrentMediaTime())
        guard output.hasNewPixelBuffer(forItemTime: itemTime),
              let pixelBuffer = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil),
              let sampleBuffer = try? CMSampleBuffer.makeVideoSampleBuffer(from: pixelBuffer, itemTime: itemTime) else { return }
        submit(sampleBuffer)
    }

    private func submit(_ sampleBuffer: CMSampleBuffer) {
        guard !isProcessing else {
            pendingSampleBuffer = sampleBuffer
            return
        }
        isProcessing = true
        let token = generation
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.process(sampleBuffer, token: token)
            self.isProcessing = false
            if let pending = self.pendingSampleBuffer {
                self.pendingSampleBuffer = nil
                self.submit(pending)
            }
        }
    }

    private func process(_ sampleBuffer: CMSampleBuffer, token: Int) async {
        guard token == generation else { return }
        guard let previous = previousSampleBuffer else {
            previousSampleBuffer = sampleBuffer
            enqueue(sampleBuffer)
            return
        }
        let delta = CMTimeSubtract(sampleBuffer.presentationTimeStamp, previous.presentationTimeStamp)
        let deltaSeconds = delta.seconds
        guard deltaSeconds > 0, deltaSeconds < 0.25 else {
            previousSampleBuffer = sampleBuffer
            enqueue(sampleBuffer)
            return
        }
        do {
            try configureIfNeeded(for: sampleBuffer.imageBuffer)
            let sourcePTS = previous.presentationTimeStamp
            let nextPTS = sampleBuffer.presentationTimeStamp
            guard let previousImage = previous.imageBuffer,
                  let nextImage = sampleBuffer.imageBuffer,
                  let previousFrame = VTFrameProcessorFrame(buffer: previousImage, presentationTimeStamp: sourcePTS),
                  let nextFrame = VTFrameProcessorFrame(buffer: nextImage, presentationTimeStamp: nextPTS) else {
                throw Fault.missingImageBuffer
            }
            guard let pool = pixelBufferPool else { throw Fault.missingPool }
            let midSeconds = (sourcePTS.seconds + nextPTS.seconds) / 2
            let midPTS = CMTime(seconds: midSeconds, preferredTimescale: max(max(sourcePTS.timescale, nextPTS.timescale), 600))
            let destinationPixelBuffer = try makePixelBuffer(from: pool)
            guard let destinationFrame = VTFrameProcessorFrame(buffer: destinationPixelBuffer, presentationTimeStamp: midPTS) else {
                throw Fault.failedToCreatePixelBuffer
            }
            guard let parameters = VTLowLatencyFrameInterpolationParameters(
                sourceFrame: nextFrame,
                previousFrame: previousFrame,
                interpolationPhase: [0.5],
                destinationFrames: [destinationFrame]
            ) else { throw Fault.missingParameters }

            for try await readOnlyFrame in processor.process(parameters: parameters) {
                guard token == generation else { return }
                let output = try readOnlyFrame.frame.withUnsafeBuffer { pixelBuffer in
                    try CMSampleBuffer.makeVideoSampleBuffer(from: pixelBuffer, itemTime: readOnlyFrame.timeStamp)
                }
                enqueue(output)
            }
            guard token == generation else { return }
            enqueue(sampleBuffer)
            previousSampleBuffer = sampleBuffer
        } catch {
            guard token == generation else { return }
            enqueue(sampleBuffer)
            previousSampleBuffer = sampleBuffer
        }
    }

    private func configureIfNeeded(for imageBuffer: CVImageBuffer?) throws {
        guard let imageBuffer else { throw Fault.missingImageBuffer }
        let width = CVPixelBufferGetWidth(imageBuffer)
        let height = CVPixelBufferGetHeight(imageBuffer)
        guard width > 0, height > 0 else { throw Fault.missingImageBuffer }
        let size = CGSize(width: width, height: height)
        if frameProcessorActive && size == configuredSize { return }
        if size == failedSize { throw Fault.missingConfiguration }
        if frameProcessorActive {
            processor.endSession()
            frameProcessorActive = false
        }
        processor = VTFrameProcessor()
        do {
            guard let configuration = VTLowLatencyFrameInterpolationConfiguration(
                frameWidth: width,
                frameHeight: height,
                numberOfInterpolatedFrames: numberOfInterpolatedFrames
            ) else { throw Fault.missingConfiguration }
            let pool = try createPixelBufferPool(for: configuration.destinationPixelBufferAttributes)
            try processor.startSession(configuration: configuration)
            pixelBufferPool = pool
            configuredSize = size
            frameProcessorActive = true
        } catch {
            failedSize = size
            throw error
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

    private func enqueue(_ sampleBuffer: CMSampleBuffer) {
        guard let renderer = layer?.sampleBufferRenderer else { return }
        if renderer.isReadyForMoreMediaData {
            renderer.enqueue(sampleBuffer)
            return
        }
        renderer.requestMediaDataWhenReady(on: enqueueQueue) { [weak renderer] in
            guard let renderer else { return }
            renderer.stopRequestingMediaData()
            if renderer.isReadyForMoreMediaData {
                renderer.enqueue(sampleBuffer)
            }
        }
    }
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

@available(iOS 26.0, *)
@MainActor
final class InterpolatedMoviePlayerController: UIViewController, UIGestureRecognizerDelegate {
    var onClose: (() -> Void)?

    private let url: URL
    private let player = AVPlayer()
    private let displayLayer = AVSampleBufferDisplayLayer()
    private let interpolator = FrameInterpolator()
    private var timebase: CMTimebase?
    private var videoOutput: AVPlayerItemVideoOutput?
    private var displayLink: CADisplayLink?
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var jumpObserver: NSObjectProtocol?
    private var backgroundObserver: NSObjectProtocol?
    private var controlsTimer: Timer?
    private var started = false
    private var didReachEnd = false
    private var sliderDragging = false
    private var lastTimeControlStatus: AVPlayer.TimeControlStatus = .paused
    private var videoTransform = CGAffineTransform.identity
    private var videoDelay = CMTime(seconds: 1.0 / 30.0, preferredTimescale: 600)

    private let controlsContainer = UIView()
    private let closeButton = UIButton(type: .system)
    private let playButton = UIButton(type: .system)
    private let badgeLabel = UILabel()
    private let slider = UISlider()
    private let currentLabel = UILabel()
    private let durationLabel = UILabel()
    private let spinner = UIActivityIndicatorView(style: .large)

    init(url: URL) {
        self.url = url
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
        setupDisplayLayer()
        setupControls()
        setupPlayer()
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
        let item = player.currentItem
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.loadVideoTransform(for: item)
            guard self.started, self.viewIfLoaded?.window != nil, self.player.currentItem === item else { return }
            self.player.play()
            self.startDisplayLink()
            self.updatePlayButton()
            self.updateTimebaseRate()
            self.showControls()
        }
    }

    private func setupDisplayLayer() {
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
        view.layer.addSublayer(displayLayer)
    }

    private func setupPlayer() {
        let item = AVPlayerItem(url: url)
        let outputSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        ]
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: outputSettings)
        item.add(output)
        videoOutput = output
        interpolator.configure(videoOutput: output, layer: displayLayer)
        player.actionAtItemEnd = .pause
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

        for button in [closeButton, playButton] {
            button.translatesAutoresizingMaskIntoConstraints = false
            button.tintColor = .white
            button.backgroundColor = UIColor.black.withAlphaComponent(0.45)
            controlsContainer.addSubview(button)
        }
        closeButton.setImage(UIImage(systemName: "xmark"), for: .normal)
        closeButton.layer.cornerRadius = 20
        closeButton.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        closeButton.accessibilityLabel = "关闭"

        playButton.setImage(UIImage(systemName: "play.fill"), for: .normal)
        playButton.layer.cornerRadius = 26
        playButton.addTarget(self, action: #selector(playTapped), for: .touchUpInside)

        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        badgeLabel.text = "实时补帧 2×"
        badgeLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        badgeLabel.textColor = .white
        badgeLabel.textAlignment = .center
        badgeLabel.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        badgeLabel.layer.cornerRadius = 12
        badgeLabel.clipsToBounds = true
        controlsContainer.addSubview(badgeLabel)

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
        slider.addTarget(self, action: #selector(sliderTouchDown), for: .touchDown)
        slider.addTarget(self, action: #selector(sliderChanged), for: .valueChanged)
        slider.addTarget(self, action: #selector(sliderTouchEnded), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        controlsContainer.addSubview(slider)

        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.color = .white
        spinner.hidesWhenStopped = true
        view.addSubview(spinner)

        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            closeButton.topAnchor.constraint(equalTo: safe.topAnchor, constant: 12),
            closeButton.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 16),
            closeButton.widthAnchor.constraint(equalToConstant: 40),
            closeButton.heightAnchor.constraint(equalToConstant: 40),

            badgeLabel.topAnchor.constraint(equalTo: safe.topAnchor, constant: 20),
            badgeLabel.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            badgeLabel.widthAnchor.constraint(equalToConstant: 96),
            badgeLabel.heightAnchor.constraint(equalToConstant: 24),

            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor),

            playButton.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            playButton.bottomAnchor.constraint(equalTo: slider.topAnchor, constant: -18),
            playButton.widthAnchor.constraint(equalToConstant: 52),
            playButton.heightAnchor.constraint(equalToConstant: 52),

            slider.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 16),
            slider.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -16),
            slider.bottomAnchor.constraint(equalTo: currentLabel.topAnchor, constant: -8),

            currentLabel.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 16),
            currentLabel.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -16),
            durationLabel.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -16),
            durationLabel.bottomAnchor.constraint(equalTo: currentLabel.bottomAnchor),
        ])

        let tap = UITapGestureRecognizer(target: self, action: #selector(viewTapped))
        tap.delegate = self
        tap.cancelsTouchesInView = false
        view.addGestureRecognizer(tap)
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
                    self.spinner.stopAnimating()
                    self.updateTimeUI(self.player.currentTime())
                    self.syncTimebaseTime()
                case .failed:
                    self.spinner.stopAnimating()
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
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.handlePlaybackEnded() }
        }
        jumpObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemTimeJumped, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.handleTimeJumped() }
        }
        backgroundObserver = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.player.pause()
                self.updateTimebaseRate()
                self.updatePlayButton()
                self.showControls()
            }
        }
    }

    private func loadVideoTransform(for item: AVPlayerItem?) async {
        guard let item else { return }
        let asset = AVURLAsset(url: url)
        guard let tracks = try? await asset.loadTracks(withMediaType: .video),
              let track = tracks.first else { return }
        guard player.currentItem === item else { return }
        if let fps = try? await track.load(.nominalFrameRate), fps > 0 {
            let delay = min(max(1.0 / Double(fps), 0.02), 0.05)
            videoDelay = CMTime(seconds: delay, preferredTimescale: 600)
        }
        if let transform = try? await track.load(.preferredTransform) {
            guard player.currentItem === item else { return }
            videoTransform = transform
            view.setNeedsLayout()
        }
    }

    private func layoutVideoLayer() {
        let bounds = view.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }
        let transform = videoTransform
        let quarterTurn = abs(transform.b) > abs(transform.a)
        let size = quarterTurn ? CGSize(width: bounds.height, height: bounds.width) : bounds.size
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.bounds = CGRect(origin: .zero, size: size)
        displayLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        displayLayer.setAffineTransform(CGAffineTransform(a: transform.a, b: transform.b, c: transform.c, d: transform.d, tx: 0, ty: 0))
        CATransaction.commit()
    }

    private func startDisplayLink() {
        displayLink?.invalidate()
        let link = CADisplayLink(target: self, selector: #selector(displayLinkDidFire))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 60)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func displayLinkDidFire() {
        interpolator.updatePixelBufferImage()
    }

    private var delayedTimebaseTime: CMTime {
        CMTimeSubtract(player.currentTime(), videoDelay)
    }

    private func syncTimebaseTime() {
        guard let timebase else { return }
        if !didReachEnd && player.timeControlStatus == .playing {
            CMTimebaseSetTime(timebase, time: delayedTimebaseTime)
            CMTimebaseSetRate(timebase, rate: 1)
        } else {
            CMTimebaseSetTime(timebase, time: player.currentTime())
            CMTimebaseSetRate(timebase, rate: 0)
        }
    }

    private func updateTimebaseRate() {
        guard let timebase else { return }
        let playing = !didReachEnd && player.timeControlStatus == .playing
        if playing {
            CMTimebaseSetTime(timebase, time: delayedTimebaseTime)
            CMTimebaseSetRate(timebase, rate: 1)
        } else {
            CMTimebaseSetTime(timebase, time: player.currentTime())
            CMTimebaseSetRate(timebase, rate: 0)
        }
    }

    private func handleTimeUpdate(_ time: CMTime) {
        updateTimeUI(time)
    }

    private func handleTimeControlStatusChange() {
        let status = player.timeControlStatus
        guard status != lastTimeControlStatus else { return }
        lastTimeControlStatus = status
        updateTimebaseRate()
        updatePlayButton()
        if status == .waitingToPlayAtSpecifiedRate {
            spinner.startAnimating()
        } else {
            spinner.stopAnimating()
        }
        if status == .playing {
            scheduleControlsHide()
        } else {
            controlsTimer?.invalidate()
            controlsTimer = nil
        }
    }

    private func handleTimeJumped() {
        interpolator.resetState()
        syncTimebaseTime()
    }

    private func handlePlaybackEnded() {
        didReachEnd = true
        updateTimebaseRate()
        updatePlayButton()
        updateTimeUI(player.currentTime())
        showControls()
    }

    private func updateTimeUI(_ time: CMTime) {
        let seconds = time.seconds.isFinite ? max(0, time.seconds) : 0
        let duration = player.currentItem?.duration.seconds ?? 0
        let safeDuration = duration.isFinite && duration > 0 ? duration : 0
        if !sliderDragging {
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
        } else if player.timeControlStatus == .playing {
            symbol = "pause.fill"
        } else {
            symbol = "play.fill"
        }
        playButton.setImage(UIImage(systemName: symbol), for: .normal)
        playButton.accessibilityLabel = player.timeControlStatus == .playing ? "暂停" : "播放"
    }

    private func showControls() {
        controlsTimer?.invalidate()
        controlsTimer = nil
        controlsContainer.alpha = 1
        if player.timeControlStatus == .playing && !sliderDragging {
            scheduleControlsHide()
        }
    }

    private func scheduleControlsHide() {
        controlsTimer?.invalidate()
        controlsTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.player.timeControlStatus == .playing, !self.sliderDragging else { return }
                UIView.animate(withDuration: 0.25) { self.controlsContainer.alpha = 0 }
            }
        }
    }

    private func hideControls() {
        controlsTimer?.invalidate()
        controlsTimer = nil
        UIView.animate(withDuration: 0.2) { self.controlsContainer.alpha = 0 }
    }

    private func seek(to seconds: Double) {
        guard let item = player.currentItem else { return }
        let duration = item.duration.seconds
        guard duration.isFinite, duration > 0 else { return }
        let target = max(0, min(seconds, duration))
        let time = CMTime(seconds: target, preferredTimescale: 600)
        didReachEnd = false
        interpolator.resetState()
        if let timebase {
            CMTimebaseSetTime(timebase, time: time)
            CMTimebaseSetRate(timebase, rate: 0)
        }
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.syncTimebaseTime()
                self.updateTimeUI(time)
                self.updatePlayButton()
            }
        }
    }

    @objc private func closeTapped() {
        player.pause()
        if let onClose { onClose() } else { dismiss(animated: true) }
    }

    @objc private func playTapped() {
        if didReachEnd {
            didReachEnd = false
            seek(to: 0)
            player.play()
        } else if player.timeControlStatus == .playing {
            player.pause()
        } else {
            player.play()
        }
        updateTimebaseRate()
        updatePlayButton()
        showControls()
    }

    @objc private func viewTapped() {
        if controlsContainer.alpha > 0.5 {
            hideControls()
        } else {
            showControls()
        }
    }

    @objc private func sliderTouchDown() {
        sliderDragging = true
        controlsTimer?.invalidate()
        controlsTimer = nil
        controlsContainer.alpha = 1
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
            current = view.superview
        }
        return true
    }

    private func presentFailure(_ error: Error?) {
        guard presentedViewController == nil else { return }
        let alert = UIAlertController(title: "无法播放", message: error?.localizedDescription ?? "实时补帧播放器无法播放此视频", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default) { [weak self] _ in self?.closeTapped() })
        present(alert, animated: true)
    }

    private func stopPlayback() {
        displayLink?.invalidate()
        displayLink = nil
        controlsTimer?.invalidate()
        controlsTimer = nil
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        statusObservation?.invalidate()
        statusObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        for observer in [endObserver, jumpObserver, backgroundObserver] {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }
        endObserver = nil
        jumpObserver = nil
        backgroundObserver = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        interpolator.stop()
        videoOutput = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}