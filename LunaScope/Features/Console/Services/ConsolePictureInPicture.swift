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
    @ObservationIgnored private let synchronizer = AVSampleBufferRenderSynchronizer()
    @ObservationIgnored private var receiver: AVSampleBufferVideoRenderer.Receiver?
    @ObservationIgnored private lazy var frameRotation = PictureInPictureFrameRotation()
    @ObservationIgnored private var format: CMVideoFormatDescription?
    @ObservationIgnored private var rotationDegrees = 0
    @ObservationIgnored private var frameTask: Task<Void, Never>?
    @ObservationIgnored private var flushTask: Task<Void, Never>?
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
        synchronizer.delaysRateChangeUntilHasSufficientMediaData = false
        receiver = synchronizer.sampleBufferReceiver(adding: layer.sampleBufferRenderer)
        synchronizer.setRate(1, time: .zero)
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
        frameTask?.cancel()
        hasFrame = false
    }

    func resetFrames() {
        frameTask?.cancel()
        hasFrame = false
        guard format != nil, let receiver, flushTask == nil else { return }
        format = nil
        flushTask = Task { [weak self] in
            await receiver.flush(removingDisplayedImage: true)
            self?.flushTask = nil
        }
    }

    func submit(_ buffer: CVPixelBuffer) {
        guard (isActive || isTransitioning), !isPaused, frameTask == nil, flushTask == nil,
              let receiver else { return }

        // 旋转和等待接收器共用一个在途帧，避免实时取景帧在画中画里积压。
        let frame = PictureInPictureFrame(buffer: buffer)
        let degrees = rotationDegrees
        frameTask = Task { [weak self, frameRotation] in
            defer { self?.frameTask = nil }
            let prepared = degrees == 0 ? frame : await frameRotation.rotate(frame, degrees: degrees)
            guard !Task.isCancelled, let prepared, let self,
                  let sample = makeSample(prepared.buffer, receiver: receiver) else { return }
            do {
                let result = try await receiver.enqueue(sample)
                guard !Task.isCancelled else { return }
                switch result {
                case .enqueued, .enqueuedWithDecodeFailures:
                    hasFrame = true
                    startWhenPossible()
                case .cancelledDueToFlushRequiredToResume, .cancelledDueToError:
                    receiver.flush()
                    hasFrame = false
                case .cancelledDueToFlush:
                    break
                @unknown default:
                    break
                }
            } catch is CancellationError {
                return
            } catch {
                AppLog.error(error, context: "console.preview.pip.enqueue")
            }
        }
    }

    private func makeSample(_ buffer: CVPixelBuffer, receiver: AVSampleBufferVideoRenderer.Receiver)
        -> CMReadySampleBuffer<CMSampleBuffer.DynamicContent>? {
        if format.map({ CMVideoFormatDescriptionMatchesImageBuffer($0, imageBuffer: buffer) }) != true {
            var next: CMVideoFormatDescription?
            guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer,
                                                               formatDescriptionOut: &next) == noErr,
                  let next else { return nil }
            if let format {
                let previous = CMVideoFormatDescriptionGetDimensions(format)
                let current = CMVideoFormatDescriptionGetDimensions(next)
                if previous.width != current.width || previous.height != current.height { receiver.flush() }
            }
            format = next
        }
        guard let format else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: synchronizer.currentTime(),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer, formatDescription: format,
                                                       sampleTiming: &timing, sampleBufferOut: &sample) == noErr,
              let sample else { return nil }
        return CMReadySampleBuffer(unsafeBuffer: sample)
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
        synchronizer.rate = 1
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
        if playing {
            synchronizer.rate = 1
            onResume?()
        } else {
            frameTask?.cancel()
        }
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
