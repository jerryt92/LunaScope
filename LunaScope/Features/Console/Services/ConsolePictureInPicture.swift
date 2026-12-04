import AVFoundation
import AVKit
import Observation

/// 系统浮窗播放已按相机姿态校正的帧，应用内取景仍由自己的视图旋转。
@MainActor
@Observable
final class ConsolePictureInPicture: NSObject, @preconcurrency AVPictureInPictureControllerDelegate,
    @preconcurrency AVPictureInPictureSampleBufferPlaybackDelegate {
    private(set) var isActive = false
    private(set) var isTransitioning = false
    private(set) var isPaused = false
    private(set) var startError: String?
    @ObservationIgnored var onResume: (() -> Void)?
    @ObservationIgnored var onRestore: (() -> Void)?
    @ObservationIgnored var onStartRequested: (() -> Void)?
    @ObservationIgnored var onFeedStopped: (() -> Void)?
    /// 画中画释放 AVAudioSession 后回调，供连拍/录像保活立刻抢回。
    @ObservationIgnored var onAudioSessionReleased: (() -> Void)?
    @ObservationIgnored private let layer = AVSampleBufferDisplayLayer()
    @ObservationIgnored private lazy var frameRotation = PictureInPictureFrameRotation()
    @ObservationIgnored private var format: CMVideoFormatDescription?
    @ObservationIgnored private var rotationDegrees = 0
    @ObservationIgnored private var frameGeneration = 0
    @ObservationIgnored private var rotatingFrame = false
    @ObservationIgnored private var hasFrame = false
    @ObservationIgnored private var controller: AVPictureInPictureController?
    @ObservationIgnored private var possibleObservation: NSKeyValueObservation?
    @ObservationIgnored private var startupTimeout: Task<Void, Never>?
    @ObservationIgnored private var waitingForAvailability = false
    @ObservationIgnored private var audioActive = false
    @ObservationIgnored private var stopWhenStarted = false

    var isSupported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }

    func attachSource(below previewLayer: AVSampleBufferDisplayLayer) {
        guard isSupported, let host = previewLayer.superlayer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if layer.superlayer !== host {
            host.insertSublayer(layer, below: previewLayer)
        }
        layer.frame = previewLayer.frame
        CATransaction.commit()

        guard controller == nil else { return }
        layer.videoGravity = .resizeAspect
        if layer.controlTimebase == nil {
            var timebase: CMTimebase?
            if CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault, sourceClock: CMClockGetHostTimeClock(),
                                               timebaseOut: &timebase) == noErr, let timebase {
                CMTimebaseSetTime(timebase, time: .zero)
                CMTimebaseSetRate(timebase, rate: 1)
                layer.controlTimebase = timebase
            }
        }
        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: layer, playbackDelegate: self)
        let controller = AVPictureInPictureController(contentSource: source)
        self.controller = controller
        controller.delegate = self
        controller.requiresLinearPlayback = true
        possibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.startWhenPossible()
            }
        }
    }

    func updateRotation(_ degrees: Int) {
        guard rotationDegrees != degrees else { return }
        rotationDegrees = degrees
        frameGeneration += 1
        hasFrame = false
    }

    func resetFrames() {
        frameGeneration += 1
        hasFrame = false
        guard format != nil else { return }
        format = nil
        layer.flushAndRemoveImage()
    }

    func submit(_ buffer: CVPixelBuffer) {
        guard (isActive || isTransitioning), !isPaused else { return }
        let renderer = layer.sampleBufferRenderer
        if renderer.requiresFlushToResumeDecoding || renderer.status == .failed {
            renderer.flush()
            hasFrame = false
        }
        guard renderer.isReadyForMoreMediaData else { return }
        guard rotationDegrees != 0 else {
            enqueue(buffer)
            return
        }

        // 至多旋转一帧，渲染来不及时丢掉新帧，保持浮窗低延迟。
        guard !rotatingFrame else { return }
        rotatingFrame = true
        let frame = PictureInPictureFrame(buffer: buffer)
        let degrees = rotationDegrees
        let generation = frameGeneration
        Task { [weak self, frameRotation] in
            let rotated = await frameRotation.rotate(frame, degrees: degrees)
            guard let self else { return }
            rotatingFrame = false
            guard frameGeneration == generation, !isPaused, let rotated else { return }
            enqueue(rotated.buffer)
        }
    }

    private func enqueue(_ buffer: CVPixelBuffer) {
        let renderer = layer.sampleBufferRenderer
        guard renderer.isReadyForMoreMediaData, let timebase = layer.controlTimebase else { return }
        if format.map({ CMVideoFormatDescriptionMatchesImageBuffer($0, imageBuffer: buffer) }) != true {
            var next: CMVideoFormatDescription?
            guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer,
                                                               formatDescriptionOut: &next) == noErr,
                  let next else { return }
            if let format {
                let previous = CMVideoFormatDescriptionGetDimensions(format)
                let current = CMVideoFormatDescriptionGetDimensions(next)
                if previous.width != current.width || previous.height != current.height { renderer.flush() }
            }
            format = next
        }
        guard let format else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTimebaseGetTime(timebase),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer, formatDescription: format,
                                                      sampleTiming: &timing, sampleBufferOut: &sample) == noErr,
              let sample else { return }
        renderer.enqueue(sample)
        guard renderer.status != .failed else { return }
        hasFrame = true
        startWhenPossible()
    }

    func toggle() {
        guard isSupported, !isTransitioning else { return }
        if isActive {
            stop()
            return
        }
        startError = nil
        do {
            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            try audio.setActive(true)
            audioActive = true
        } catch {
            reportFailure(error)
            return
        }
        isTransitioning = true
        waitingForAvailability = true
        controller?.invalidatePlaybackState()
        onStartRequested?()
        startupTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            guard let self, waitingForAvailability else { return }
            finish()
            startError = String(localized: "console.preview.pipUnavailable")
        }
        startWhenPossible()
    }

    private func startWhenPossible() {
        guard waitingForAvailability, hasFrame, let controller, controller.isPictureInPicturePossible else { return }
        waitingForAvailability = false
        startupTimeout?.cancel()
        startupTimeout = nil
        controller.startPictureInPicture()
    }

    func cancelPendingStart() {
        if !isActive && isTransitioning {
            stop()
        }
    }

    func dismissError() { startError = nil }

    func stop() {
        if waitingForAvailability {
            finish()
        } else if isActive {
            if !isTransitioning {
                isTransitioning = true
                controller?.stopPictureInPicture()
            }
        } else if isTransitioning {
            stopWhenStarted = true
        }
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        isActive = true
        isTransitioning = false
        if stopWhenStarted { stop() }
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        finish()
    }

    func pictureInPictureControllerWillStopPictureInPicture(_ controller: AVPictureInPictureController) {
        isTransitioning = true
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        finish()
        reportFailure(error)
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        onRestore?()
        completionHandler(true)
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {
        let paused = !playing
        guard isPaused != paused else { return }
        isPaused = paused
        if playing { onResume?() }
        controller.invalidatePlaybackState()
    }

    func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool {
        isPaused
    }

    func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController, didTransitionToRenderSize size: CMVideoDimensions) {}

    func pictureInPictureController(_ controller: AVPictureInPictureController, skipByInterval interval: CMTime,
                                    completion: @escaping () -> Void) {
        completion()
    }

    private func finish() {
        startupTimeout?.cancel()
        startupTimeout = nil
        waitingForAvailability = false
        isActive = false
        isTransitioning = false
        stopWhenStarted = false
        resetFrames()
        onFeedStopped?()
        if isPaused {
            isPaused = false
            onResume?()
        }
        if audioActive {
            audioActive = false
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
            onAudioSessionReleased?()
        }
    }

    private func reportFailure(_ error: Error) {
        AppLog.error(error, context: "console.preview.pip")
        startError = error.localizedDescription
    }
}
