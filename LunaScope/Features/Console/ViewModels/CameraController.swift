import CoreGraphics
import Foundation
import LunaTransportApple
import LunaTransportProtocol
import Observation
import OpenCineApple
import OpenCineCore

/// 持有共享相机连接，协调拍摄和相册操作。
@MainActor
@Observable
final class CameraController {
    let preview = MonitorLiveVideoDecoder()
    private(set) var previewSize: CGSize = .zero
    /// 8234 图传宽高；横竖拍切换时往往先于解码器 pictureSize 到达。
    private(set) var streamPreviewSize: CGSize = .zero
    /// 设备 option 93 `CAMERA_POSTURE`（与摄影 AF option 93 不同命名空间）。
    private(set) var cameraPosture: UInt64? {
        didSet { pictureInPicture.updateRotation(previewRotationDegrees) }
    }
    /// 预览旋转角：竖立横平，左右侧倾各 ±90° 竖平。
    var previewRotationDegrees: Int {
        LunaCameraPosture(wire: cameraPosture)?.rotationDegrees ?? 0
    }
    /// 左右侧倾竖平时 letterbox 对调宽高。
    var previewRotationSwapsAspect: Bool {
        LunaCameraPosture(wire: cameraPosture)?.swapsAspect ?? false
    }
    private(set) var previewRestoreRequest: UUID?
    private(set) var tracking = LunaSubjectTracking.Snapshot()
    @ObservationIgnored private var previewCommandID: UUID?
    @ObservationIgnored private lazy var subjectTracking = LunaSubjectTracking(
        session: { [weak self] in self?.session },
        changed: { [weak self] next in
            if let self, tracking != next { tracking = next }
        }
    )
    @ObservationIgnored private(set) lazy var pictureInPicture: ConsolePictureInPicture = {
        let pip = ConsolePictureInPicture()
        pip.onRestore = { [weak self] in self?.previewRestoreRequest = UUID() }
        pip.onResume = { [weak self] in self?.resumePictureInPictureFeed() }
        pip.onStartRequested = { [weak self, weak pip] in
            guard let self else { return }
            requestKeyframe(minimumInterval: 0)
            preview.onSourceFrame = { [weak pip] frame in
                if let buffer = frame.pixelBuffer { pip?.submit(buffer) }
            }
            preview.demand.decodedSource = true
        }
        pip.onFeedStopped = { [weak self] in
            guard let self else { return }
            preview.onSourceFrame = nil
            preview.demand.decodedSource = false
        }
        return pip
    }()
    private(set) var phase: CameraConnectionPhase = .idle
    private(set) var cameras: [MonitorCamera] = []
    private(set) var selectedCamera: MonitorCamera?
    private(set) var cameraProfile: ConsoleCameraProfile?
    private(set) var snapshot: CameraSnapshot?
    private(set) var recordingStartedAt: Date?
    private var recordingZoomAnchor: Double?
    private var reportedMode: LunaShootingMode?
    private var reportedBanks: [ConsoleCaptureMode: ConsoleParameters] = [:]
    private var professionalPresetBanks: [ConsoleCaptureMode: ConsoleParameters] = [:]
    private var reportedParameters: ConsoleParameters? {
        reportedMode.flatMap { reportedBanks[ConsoleCaptureMode($0)] }
    }
    private var selectedMode: LunaShootingMode?
    private var selectedParameters: [ConsoleCaptureMode: ConsoleParameters] = [:]
    var shootingMode: LunaShootingMode? { selectedMode ?? reportedMode }
    var exposureControlMode: LunaIQ3AMode? {
        guard let mode = shootingMode else { return nil }
        let bank = ConsoleCaptureMode(mode)
        let isApplyingMode = settingWrites.contains {
            $0.coalesceKey == "apply.\(bank)" || (mode == reportedMode && $0.coalesceKey == "exposureControlMode")
        }
        if isApplyingMode, let requested = selectedParameters[bank]?.exposureControlMode {
            return requested
        }
        return mode == reportedMode ? reportedParameters?.exposureControlMode : nil
    }
    var parameters: ConsoleParameters? {
        guard let mode = shootingMode else { return nil }
        var displayed = reportedBanks[ConsoleCaptureMode(mode)] ?? ConsoleParameters(mode: mode)
        if let selection = selectedParameters[displayed.mode] { displayed.merge(selection) }
        return displayed.hasValues ? displayed : nil
    }
    private(set) var readingPhotoFormat = false
    private(set) var timeShiftNormalSpeed = false
    private var changingTimeShiftSpeed = false
    @ObservationIgnored private var timeShiftSpeedTask: Task<Void, Never>?
    private(set) var verifyingConnection = false
    @ObservationIgnored private var foregroundProbe: Task<Void, Never>?
    @ObservationIgnored private var foregroundProbeID: UUID?
    private(set) var parameterSaveState: ParameterSaveState
    private(set) var capture: LunaCaptureStatus?
    private(set) var firmware: String?
    private(set) var screenBattery: Double?
    /// 可拆卸屏幕是否在充电（powerType ≠ 0）。
    private(set) var screenCharging = false
    private var streamFormat: LunaLiveStreamParameters?
    private var reportedGimbalMode: LunaGimbalMode?
    private var selectedGimbalMode: LunaGimbalMode?
    var gimbalMode: LunaGimbalMode? { selectedGimbalMode ?? reportedGimbalMode }
    private(set) var gimbalSleeping = false
    private(set) var pictureReady = false
    private(set) var pictureStalled = false
    private(set) var busy = false
    private(set) var syncingSettings = false
    private(set) var settingsError: String?
    /// 套用参数保存时，当前相机不支持、因此未改动的项。
    private(set) var parameterSaveSkippedMessage: String?
    private(set) var restartingPreview = false
    private(set) var reconnecting = false
    private(set) var connectionDropped = false
    private(set) var notice: Notice?
    private(set) var albumControlOwner: UUID?
    private(set) var localNetwork: CameraNetworkPermissionState = .unknown
    @ObservationIgnored private var noticeClearTask: Task<Void, Never>?
    @ObservationIgnored private var noticeClearID = UUID()
    /// 上一帧是否已在限位，用于上升沿提示、避免顶住时刷屏。
    @ObservationIgnored private var gimbalWasAtLimit = false
    /// 本会话确认过的云台朝向。未按过回中/翻转时为 nil，不能拿它和记忆里的翻转比。
    @ObservationIgnored private var gimbalIsFlipped: Bool?

    struct AlbumLink {
        let generation: UUID
        let host: String
        let session: LunaCameraSession
    }

    struct Notice: Equatable {
        let text: String
        let isError: Bool
    }

    /// 轻提示默认展示时长（秒）；nonisolated 以便作默认参数。
    nonisolated static let defaultNoticeSeconds: TimeInterval = 2

    /// 弹出覆盖式轻提示；默认两秒后关闭，可传入自定义秒数。
    func showNotice(_ text: String, isError: Bool = false, seconds: TimeInterval = CameraController.defaultNoticeSeconds) {
        settingsError = nil
        notice = Notice(text: text, isError: isError)
        scheduleNoticeDismiss(after: max(0.5, seconds))
    }

    /// 关掉「部分参数未套用」提示。
    func dismissParameterSaveSkippedMessage() {
        parameterSaveSkippedMessage = nil
    }

    /// 立刻清掉覆盖式轻提示与参数同步错误文案。
    func dismissTransientFeedback() {
        noticeClearTask?.cancel()
        noticeClearTask = nil
        notice = nil
        settingsError = nil
    }

    /// 到期后关掉当前轻提示；新提示会取消上一次计时。
    private func scheduleNoticeDismiss(after seconds: TimeInterval) {
        noticeClearTask?.cancel()
        let id = UUID()
        noticeClearID = id
        noticeClearTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, !Task.isCancelled, noticeClearID == id else { return }
            if notice != nil { notice = nil }
        }
    }

    private struct SettingWrite {
        let id: UUID
        let title: String
        let requiresIdle: Bool
        let zoomMode: LunaShootingMode?
        let isZoomPreview: Bool
        /// 相同 key 只保留最新意图；在飞项用 generation 判定是否已被覆盖。
        let coalesceKey: String?
        let generation: Int
        var attempts: Int
        let apply: @MainActor (CameraController, LunaCameraSession, _ isCurrent: @escaping () -> Bool) async throws -> Void
    }

    @ObservationIgnored private let parameterSaveStore: ParameterSaveStore
    @ObservationIgnored private let backend: LunaCameraBackend
    @ObservationIgnored private var session: LunaCameraSession?
    @ObservationIgnored private var connectionTask: Task<Void, Never>?
    @ObservationIgnored private var scanDeadline: Task<Void, Never>?
    @ObservationIgnored private var snapshotTask: Task<Void, Never>?
    @ObservationIgnored private var previewWatch: Task<Void, Never>?
    @ObservationIgnored private var attempt = UUID()
    @ObservationIgnored private var previewDeadline = Date.distantPast
    @ObservationIgnored private var previewStallBegan: Date?
    @ObservationIgnored private var previewStableSince: Date?
    @ObservationIgnored private var nextPreviewQualityTrial = Date.distantPast
    @ObservationIgnored private var reducedPreviewResolution: UInt64?
    @ObservationIgnored private var lastKeyframeRequest = Date.distantPast
    @ObservationIgnored private var lastCaptureReportAt = Date.distantPast
    @ObservationIgnored private var pendingPhoto: UUID?
    @ObservationIgnored private var photoCompletion: Bool?
    /// 单张拍照的命令还在执行。连拍的间隔等待不靠它转圈。
    @ObservationIgnored private var shutterCommand = false
    /// 上一张还在处理时又按下的快门次数，当前命令结束后继续拍。
    @ObservationIgnored private var queuedShutterPresses = 0
    private(set) var deletingMedia = false
    private(set) var photoAddDenied = false
    /// 正在把相机相册写入系统照片。每个文件单独计一项，name 是当前文件名。
    private(set) var transferringMedia = false
    private(set) var transferCompleted = 0
    private(set) var transferTotal = 0
    private(set) var transferName: String?
    /// 当前文件的下载比例。实时活动的进度条跟着它走。
    private(set) var transferFraction: Double?
    /// 传输结束后短暂显示的结果。
    private(set) var transferResult: CameraConnectionActivity.TransferResult?
    /// 部分失败时的失败项数。
    private(set) var transferFailed: Int?
    @ObservationIgnored private var transferResultTask: Task<Void, Never>?
    /// 进度变化时立刻刷新实时活动，不依赖 SwiftUI 在后台重绘。
    @ObservationIgnored var onActivityRelevantChange: (@MainActor () -> Void)?
    /// 上次真正推给实时活动的比例和时间，避免每个数据包都刷新。
    @ObservationIgnored private var activityPushedFraction: Double?
    @ObservationIgnored private var activityFractionPushedAt: ContinuousClock.Instant?
    /// App 侧连续拍摄：底层仍用单张照片模式。
    private(set) var continuousPhoto = false
    private(set) var continuousShooting = false
    /// 轨迹延时预演或录制进行中；锁定控制台操作但不常驻「正在处理」遮罩。
    private(set) var trajectoryActive = false
    /// 轨迹延时正式拍摄进行中（不含预演），用于实时活动与后台保活。
    private(set) var trajectoryRecording = false
    /// 当前是否正停留在轨迹延时页面，用于画中画恢复时保留所在页。
    @ObservationIgnored var isTrajectoryPresented = false
    /// 赤道仪持续追踪中；保留常规拍摄与调参可用，同时纳入实时活动与后台保活。
    private(set) var equatorialTracking = false
    private(set) var equatorialStarting = false
    private(set) var equatorialStatus: EquatorialTrackingStatus?
    @ObservationIgnored private var equatorialTask: Task<Void, Never>?
    @ObservationIgnored private var equatorialLatestTarget: ConsoleGimbalPosition?
    @ObservationIgnored private var equatorialPendingRate: EquatorialTrackingRate?
    /// 回中、翻转或恢复记忆位置等外部云台动作执行期间暂停发角，结束后自动按新角度续追。
    @ObservationIgnored private var equatorialExternalMoveInProgress = false
    var continuousInterval = ConsoleShootInterval()
    /// 连续拍摄时每张之前先回到开拍角度。默认打开，只记开关，不记角度。
    private(set) var continuousGimbalReturn = true
    /// 这次连拍按下时的云台角度。只活在这一轮里，不写入手动记忆的位置。
    @ObservationIgnored private var continuousReturnPosition: ConsoleGimbalPosition?
    @ObservationIgnored private var continuousGeneration = UUID()
    @ObservationIgnored private var gimbalNudge: Task<Void, Never>?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var autoWakeTask: Task<Void, Never>?
    @ObservationIgnored private var parameterReadID: UUID?
    @ObservationIgnored private var parameterReadTask: Task<Void, Never>?
    private var settingWrites: [SettingWrite] = []
    /// 每个 coalesceKey 的最新世代；入队时递增，用于取消在飞的过时确认。
    private var settingEpoch: [String: Int] = [:]
    @ObservationIgnored private var settingTask: Task<Void, Never>?
    @ObservationIgnored private var screenDisconnected = false
    @ObservationIgnored private lazy var motion = LunaMotionService(session: { [weak self] in self?.session })
    @ObservationIgnored private lazy var privacy = LocalNetworkPrivacy { [weak self] state, _ in
        self?.localNetwork = state
        // 连接过程中得到的结论同步给权限检查页。
        if state == .allowed || state == .denied { LocalNetworkPermissionRecord.state = state }
    }

    /// 参数记忆目录是否可读写；开启 iCloud 但容器不可用时为 false。
    var isParameterSaveStorageAvailable: Bool { parameterSaveStore.isStorageAvailable }

    init(parameterSaveStore: ParameterSaveStore? = nil) {
        let parameterSaveStore = parameterSaveStore ?? ParameterSaveStore()
        self.parameterSaveStore = parameterSaveStore
        let loaded = Self.loadParameterSaveState(from: parameterSaveStore)
        parameterSaveState = loaded
        if let interval = loaded.continuousInterval {
            continuousInterval = interval
        }
        continuousGimbalReturn = loaded.continuousGimbalReturn
        let profiles = ConsoleCameraProfile.bundled
        let advertisedModels = profiles.flatMap { profile in
            profile.bluetoothPrefixes.map { ($0, profile.deviceModels[0]) }
        }
        let config = LunaIntegrationConfiguration(
            keychainService: "io.github.jerryt92.LunaScope.camera",
            appName: "LunaScope", logPrefix: "LunaScope",
            supportedModels: Set(profiles.flatMap(\.deviceModels)),
            advertisedModels: Dictionary(advertisedModels, uniquingKeysWith: { first, _ in first })
        )
        backend = LunaCameraBackend(
            configuration: config,
            hotspot: CameraHotspotSystem(cancellation: .awaitNativeCompletion).host
        )
        backend.eventHandler = { [weak self] in self?.receive($0) }
        backend.onDeviceStatus = { [weak self] status in
            guard let self else { return }
            if let mode = status.shootingMode { adoptMode(mode) }
            if let posture = status.cameraPosture, cameraPosture != posture {
                cameraPosture = posture
            }
            guard selectedCamera != nil else { return }
            if let state = status.screenConnection { updateScreenConnection(state) }
            if let battery = status.screenBattery {
                updateScreenBattery(battery)
            } else if status.battery != nil {
                // 电量轮询同时请求机身和屏幕。单独读取拍摄模式时不清除屏幕电量。
                screenBattery = nil
                screenCharging = false
            }
        }
        backend.onSettings = { [weak self] settings in
            guard let self, self.selectedCamera != nil,
                  settings.functionMode == nil || settings.functionMode == self.backend.functionMode else { return }
            if let mode = settings.gimbal?.gimbalMode, self.reportedGimbalMode != mode { self.reportedGimbalMode = mode }
            if let status = settings.gimbalStatus {
                self.adoptGimbalSleep(status.sleep)
                self.presentGimbalLimitIfNeeded(status)
            }
            if let mode = reportedMode {
                if showsTimeShiftSpeedControl, !changingTimeShiftSpeed, let normalSpeed = settings.timeShiftNormalSpeed {
                    timeShiftNormalSpeed = normalSpeed
                }
                var next = ConsoleParameters(mode: mode)
                next.ingest(settings)
                if next.hasValues { acceptReported(next) }
            }
        }
        backend.onCapture = { [weak self] status in
            guard let self else { return }
            // 拍摄状态轮询很频繁，内容没变就不要通知界面，否则打开的菜单会跟着重绘闪烁。
            if capture != status { capture = status }
            if status.isRecording, status.captureSeconds > 0 {
                let expected = Date.now.addingTimeInterval(-Double(status.captureSeconds))
                if let current = recordingStartedAt {
                    if abs(current.timeIntervalSince(expected)) > 1.5 {
                        recordingStartedAt = expected
                    }
                } else {
                    recordingStartedAt = expected
                }
            } else if status.isIdle, recordingStartedAt != nil {
                recordingStartedAt = nil
            }
            lastCaptureReportAt = .now
            startSettingWrites()
        }
        backend.onNotification = { [weak self] in self?.receive($0) }
        backend.onTrackFrame = { [weak self] in self?.subjectTracking.ingest($0) }
        backend.onLocalNetworkEvidence = { [weak self] evidence in
            self?.privacy.note(evidence, source: "Insta360 Luna")
        }
        preview.onHandoffNeedsIDR = { [weak self] in self?.requestKeyframe() }
        preview.onParameterSetsChanged = { [weak self] in self?.requestKeyframe() }
        preview.onPictureSizeChanged = { [weak self] in
            if let self, previewSize != preview.pictureSize { previewSize = preview.pictureSize }
        }
    }

    var connected: Bool { phase == .streaming }
    private var canWriteSettings: Bool {
        connected && cameraProfile != nil && snapshot?.connection == .ready && !reconnecting && !busy
            && !trajectoryActive && !restartingPreview && !verifyingConnection && albumControlOwner == nil
    }
    var hasPendingSettings: Bool { !settingWrites.isEmpty }
    /// 命令进行时的统一提示。拍照不使用文案。
    enum CommandPrompt: Equatable {
        case processing
        case deletingMedia

        var title: LocalizedStringResource {
            switch self {
            case .processing: "console.capture.working"
            case .deletingMedia: "album.deleting.media"
            }
        }
    }

    /// perform 的提示方式。拍照只让快门转圈。
    private enum CommandPresentation {
        case processing
        case shutter
    }

    /// 仅变焦同步时不打「正在处理」，避免拖动刻度时右下角闪提示。
    var showsParameterWorkingIndicator: Bool {
        guard syncingSettings else { return false }
        return settingWrites.contains { $0.zoomMode == nil }
    }
    /// 命令进行中的统一文案。拍照不走这里，由快门按钮自己转圈。
    var commandPrompt: CommandPrompt? {
        if deletingMedia { return .deletingMedia }
        if showsShutterActivity { return nil }
        if busy || showsParameterWorkingIndicator || processingCapture { return .processing }
        return nil
    }
    /// 快门转圈只表示这张照片正在拍。连拍的间隔等待、以及拍完后的写卡状态，都不再转。
    var showsShutterActivity: Bool {
        if continuousShooting { return pendingPhoto != nil }
        if shutterCommand || pendingPhoto != nil { return true }
        guard shootingMode == .photo || shootingMode == .pano else { return false }
        guard !recording, snapshot?.recording.value != .transitioning else { return false }
        return capture?.isProcessingCapture == true
    }
    var canControl: Bool { canWriteSettings && !syncingSettings }
    var shootingControlsUnavailable: Bool {
        !canControl || processingCapture || (!recording && hasPendingSettings)
            || settingWrites.contains { $0.zoomMode != nil }
    }
    var recording: Bool { snapshot?.recording.value == .recording }
    var showsTimeShiftSpeedControl: Bool { recording && reportedMode == .timeShift }
    var canToggleTimeShiftSpeed: Bool {
        showsTimeShiftSpeedControl && canControl && !processingCapture && !changingTimeShiftSpeed
    }
    var processingCapture: Bool {
        pendingPhoto != nil || capture?.isProcessingCapture == true || snapshot?.recording.value == .transitioning
    }

    var canEditShootingSettings: Bool { canWriteSettings && capture?.isIdle == true && !processingCapture && !recording }
    var canChangeMode: Bool { canEditShootingSettings && !hasPendingSettings && !syncingSettings }
    private var supportsGimbal: Bool { cameraProfile?.gimbalChoices.isEmpty == false }
    var canEditGimbalMode: Bool { supportsGimbal && canWriteSettings && !gimbalSleeping && shootingMode != nil }
    var canRetrySettings: Bool { canEditShootingSettings && !syncingSettings }
    var canUseCameraSettings: Bool { canWriteSettings && !syncingSettings }

    var canAdjustExposure: Bool { canEditShootingSettings && shootingMode != .pano && parameters?.exposure != nil }
    var canSwitchExposureControlMode: Bool {
        canEditShootingSettings && shootingMode != nil && shootingMode == reportedMode && shootingMode != .pano
    }
    var canRememberGimbal: Bool { supportsGimbal && canChangeMode && !gimbalSleeping }
    var canTakePhoto: Bool {
        guard canChangeMode, let shootingMode, shootingMode.isPhoto else { return false }
        return cameraProfile?.captureModes.contains(ConsoleCaptureMode(shootingMode)) == true
    }

    var modeLabel: String {
        if continuousPhoto { return String(localized: "console.mode.continuousPhoto") }
        return shootingMode?.label ?? "—"
    }

    var canUsePreviewGestures: Bool {
        canControl && pictureReady && !pictureStalled && !restartingPreview && !processingCapture
            && !pictureInPicture.isActive && shootingMode == reportedMode && shootingMode != nil
    }

    var canFocusPreview: Bool {
        guard !tracking.active, canUsePreviewGestures, let shootingMode else { return false }
        return cameraProfile?.focusChoices(for: shootingMode).isEmpty == false
    }

    var canTrackSubject: Bool {
        guard !equatorialTracking, canUsePreviewGestures, !gimbalSleeping, let shootingMode else { return false }
        return cameraProfile?.supportsTracking(in: shootingMode) == true
    }

    var savedGimbalForCamera: ConsoleGimbalPosition? {
        guard let position = parameterSaveState.lastPosition, position.cameraID == selectedCamera?.id else { return nil }
        return position
    }

    var statusTitle: String {
        switch phase {
        case .idle: String(localized: "console.state.idle")
        case .scanning: String(localized: "console.state.scanning")
        case .connecting: String(localized: "console.state.connecting")
        case .negotiating: String(localized: "console.state.negotiating")
        case .awaitingApproval: String(localized: "console.state.awaitingApproval")
        case .readingWiFi: String(localized: "console.state.readingWiFi")
        case .joiningWiFi: String(localized: "console.state.joiningWiFi")
        case .openingVideo: String(localized: "console.state.openingVideo")
        case .streaming: String(localized: "console.state.streaming")
        }
    }

    func scan() {
        disconnect()
        #if targetEnvironment(simulator)
        showNotice(String(localized: "console.notice.simulator"))
        #else
        LocalNetworkPermissionRecord.noteRequested()
        privacy.requestBeforeCameraJoin(serviceType: "_lunascope._tcp")
        phase = .scanning
        let token = attempt
        connectionTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await backend.startScan()
            } catch {
                guard attempt == token, !Task.isCancelled else { return }
                disconnect()
                report(String(localized: "console.error.scan"), error: error)
            }
        }
        scanDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            guard let self, attempt == token, phase == .scanning else { return }
            backend.stopScan()
            phase = .idle
            if cameras.isEmpty {
                showNotice(String(localized: "console.notice.noCamera"))
            }
        }
        #endif
    }

    func connect(_ camera: MonitorCamera) {
        disconnect()
        LocalNetworkPermissionRecord.noteRequested()
        privacy.requestBeforeCameraJoin(serviceType: "_lunascope._tcp")
        selectedCamera = camera
        phase = .connecting
        let token = attempt
        let target = backend.openSession()
        target.configureLens(zoomDomain: nil)
        session = target
        let snapshots = target.snapshots()
        snapshotTask = Task { [weak self] in
            for await value in snapshots {
                guard let self, attempt == token else { return }
                adoptSnapshot(value)
                startSettingWrites()
            }
        }
        connectionTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await backend.connect(to: camera)
                guard attempt == token, !Task.isCancelled else { return }
                watchPreview(token)
                scheduleParameterRead()
            } catch {
                guard attempt == token, !Task.isCancelled else { return }
                disconnect()
                if localNetwork == .denied {
                    showNotice(String(localized: "console.notice.network"), isError: true)
                } else {
                    report(String(localized: "console.error.connection"), error: error)
                }
            }
        }
    }

    func disconnect() {
        pictureInPicture.stop()
        cancelReconnect()
        teardown()
        clearSettingSelections()
        reportedBanks.removeAll()
        professionalPresetBanks.removeAll()
        backend.leaveCameraNetwork()
        selectedCamera = nil
        cameraProfile = nil
        dismissTransientFeedback()
        photoAddDenied = false
    }

    /// 清理连接但保留已选相机与记忆，供断线重连复用。不离开相机网络。
    /// `preserveContinuous` 为真时保留连续拍摄，等重连后继续按间隔触发。
    private func teardown(preserveContinuous: Bool = false) {
        attempt = UUID()
        cancelForegroundProbe()
        connectionTask?.cancel()
        scanDeadline?.cancel()
        snapshotTask?.cancel()
        previewWatch?.cancel()
        previewCommandID = nil
        subjectTracking.clear()
        gimbalNudge?.cancel()
        gimbalNudge = nil
        autoWakeTask?.cancel()
        autoWakeTask = nil
        cancelParameterRead()
        motion.endHold()
        backend.stopScan()
        backend.disconnect()
        session?.close(.requested)
        session = nil
        privacy.stop()
        phase = .idle
        cameras = []
        snapshot = nil
        recordingStartedAt = nil
        refreshTimeShiftSpeed()
        recordingZoomAnchor = nil
        reportedMode = nil
        capture = nil
        firmware = nil
        screenBattery = nil
        screenCharging = false
        screenDisconnected = false
        streamFormat = nil
        streamPreviewSize = .zero
        cameraPosture = nil
        reducedPreviewResolution = nil
        previewStallBegan = nil
        previewStableSince = nil
        nextPreviewQualityTrial = .distantPast
        reportedGimbalMode = nil
        gimbalSleeping = false
        gimbalWasAtLimit = false
        gimbalIsFlipped = nil
        pictureReady = false
        pictureStalled = false
        lastKeyframeRequest = .distantPast
        lastCaptureReportAt = .distantPast
        busy = false
        trajectoryActive = false
        trajectoryRecording = false
        equatorialTask?.cancel()
        equatorialTask = nil
        equatorialTracking = false
        equatorialStarting = false
        equatorialStatus = nil
        equatorialLatestTarget = nil
        equatorialPendingRate = nil
        equatorialExternalMoveInProgress = false
        shutterCommand = false
        queuedShutterPresses = 0
        deletingMedia = false
        settingTask?.cancel()
        settingTask = nil
        syncingSettings = false
        restartingPreview = false
        pendingPhoto = nil
        photoCompletion = nil
        if !preserveContinuous {
            stopContinuousCapture()
            continuousPhoto = false
        }
        albumControlOwner = nil
        pictureInPicture.resetFrames()
        preview.reset()
    }

    private func cancelReconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnecting = false
        connectionDropped = false
    }

    // MARK: - 断线自动重连

    /// 手动重试或回到前台时恢复连接，沿用上次连接的路由（BLE 唤醒相机 Wi-Fi）。
    func retryConnection() {
        guard !reconnecting, let camera = selectedCamera else { return }
        startReconnect(to: camera, reason: nil)
    }

    func sceneEnteredBackground() {
        cancelForegroundProbe()
    }

    private func cancelForegroundProbe() {
        foregroundProbe?.cancel()
        foregroundProbe = nil
        foregroundProbeID = nil
        verifyingConnection = false
    }

    /// 回到前台时用只读命令检查空闲会话，拍摄和写卡期间由连接层监听实际断开。
    func sceneBecameActive(verifyConnection: Bool = false) {
        if connectionDropped, selectedCamera != nil {
            retryConnection()
        } else if verifyConnection, connected, !reconnecting, foregroundProbe == nil,
                  !busy, !trajectoryActive, !equatorialTracking, !equatorialStarting,
                  !syncingSettings, !processingCapture, !recording, !continuousShooting,
                  albumControlOwner == nil,
                  let target = session, let camera = selectedCamera {
            let id = UUID()
            foregroundProbeID = id
            verifyingConnection = true
            foregroundProbe = Task { [weak self] in
                guard let self else { return }
                defer {
                    if foregroundProbeID == id {
                        foregroundProbe = nil
                        foregroundProbeID = nil
                        verifyingConnection = false
                    }
                }
                let probeStartedAt = Date.now
                for retry in 0..<3 {
                    guard !Task.isCancelled, foregroundProbeID == id, session === target,
                          !busy, !syncingSettings, !processingCapture, !recording else { return }
                    do {
                        _ = try await target.control(LunaProtocol.captureStatusRequest, timeout: .seconds(3))
                        guard !Task.isCancelled, foregroundProbeID == id, session === target else { return }
                        if gimbalSleeping { scheduleAutoWake() }
                        return
                    } catch {
                        guard !Task.isCancelled, foregroundProbeID == id, session === target else { return }
                        if busy || syncingSettings || processingCapture || recording || lastCaptureReportAt >= probeStartedAt
                            || (preview.lastSourceFrameAt ?? .distantPast) >= probeStartedAt { return }
                        if retry == 2 {
                            AppLog.error(error, context: "connection.foregroundProbe")
                            teardown(preserveContinuous: true)
                            startReconnect(to: camera, reason: nil)
                            return
                        }
                        do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    }
                }
            }
        } else if gimbalSleeping {
            scheduleAutoWake()
        }
    }

    private func startReconnect(to camera: MonitorCamera, reason _: String?) {
        reconnectTask?.cancel()
        reconnecting = true
        connectionDropped = false
        // 重连过程态不弹轻提示，只在成功/失败终态提示。
        let token = attempt
        reconnectTask = Task { [weak self] in
            guard let self else { return }
            let outcome = await runConsoleReconnect(isCurrent: { [weak self] in
                self?.attempt == token
            }) { [weak self] in
                guard let self else { throw CancellationError() }
                try await self.attemptRejoin(token)
            }
            guard self.attempt == token, !Task.isCancelled else { return }
            self.reconnecting = false
            switch outcome {
            case .reconnected:
                self.showNotice(String(localized: "console.notice.reconnected"))
                self.resyncSelectedSettings()
            case .exhausted:
                self.pictureInPicture.stop()
                self.connectionDropped = true
                self.showNotice(String(localized: "console.notice.dropped"), isError: true)
            case .cancelled:
                break
            }
        }
    }

    private func attemptRejoin(_ token: UUID) async throws {
        guard attempt == token else { throw CancellationError() }
        let target = backend.openSession()
        target.configureLens(zoomDomain: cameraProfile?.zoomDomain)
        target.configureWhiteBalance(range: cameraProfile?.whiteBalance.range)
        session = target
        let snapshots = target.snapshots()
        snapshotTask?.cancel()
        snapshotTask = Task { [weak self] in
            for await value in snapshots {
                guard let self, attempt == token else { return }
                adoptSnapshot(value)
                startSettingWrites()
            }
        }
        try await backend.rejoinCameraNetwork()
        guard attempt == token, !Task.isCancelled else { throw CancellationError() }
        watchPreview(token)
    }

    func restartPreview() { restartPreview(resolution: nil, automatic: false) }

    private func restartPreview(resolution: UInt64?, automatic: Bool) {
        guard connected, !restartingPreview, !busy, !syncingSettings, !hasPendingSettings, !processingCapture,
              !recording, !pictureInPicture.isPaused, albumControlOwner == nil else { return }
        let token = attempt
        restartingPreview = true
        pictureReady = false
        pictureStalled = false
        previewStallBegan = nil
        previewStableSince = nil
        nextPreviewQualityTrial = .now.addingTimeInterval(45)
        preview.reset()
        previewDeadline = .now.addingTimeInterval(10)
        Task { [weak self] in
            guard let self, attempt == token else { return }
            defer { if attempt == token { restartingPreview = false } }
            do {
                let accepted = try await backend.restartLive(previewResolution: resolution)
                guard attempt == token else { return }
                reducedPreviewResolution = accepted
                requestKeyframe(minimumInterval: 0)
            } catch {
                guard attempt == token else { return }
                pictureStalled = true
                if automatic { AppLog.error(error, context: "console.preview.quality") }
                else { report(String(localized: "console.error.preview"), error: error) }
            }
        }
    }

    func descriptor(_ key: SettingKey) -> SettingDescriptor? { snapshot?.capabilities[key] }
    func value(_ key: SettingKey) -> SettingValue? {
        switch key {
        case .zoom: if let zoom = parameters?.zoom { return .zoom(zoom) }
        case .whiteBalance:
            if let kelvin = parameters?.whiteBalance {
                return .whiteBalance(kelvin == 0 ? .auto : .kelvin(Int(clamping: kelvin)))
            }
        default: break
        }
        guard shootingMode == reportedMode else { return nil }
        return snapshot?.settings[key]?.value
    }

    var zoomValue: Double? {
        guard case .zoom(let factor) = value(.zoom) else { return nil }
        return factor
    }

    private func adoptSnapshot(_ value: CameraSnapshot) {
        let hadTimeShiftSpeedControl = showsTimeShiftSpeedControl
        if value.recording.value == .recording {
            if recordingZoomAnchor == nil {
                recordingZoomAnchor = value.settings[.zoom]?.value?.numericValue ?? reportedParameters?.zoom
            }
            if recordingStartedAt == nil {
                let reported = capture?.isRecording == true ? Double(capture?.captureSeconds ?? 0) : 0
                recordingStartedAt = Date.now.addingTimeInterval(-reported)
            }
        } else if value.recording.value == .idle {
            recordingZoomAnchor = nil
            recordingStartedAt = nil
        }
        if snapshot != value { snapshot = value }
        if hadTimeShiftSpeedControl != showsTimeShiftSpeedControl { refreshTimeShiftSpeed() }
    }

    private func refreshTimeShiftSpeed() {
        timeShiftSpeedTask?.cancel()
        timeShiftSpeedTask = nil
        changingTimeShiftSpeed = false
        timeShiftNormalSpeed = false
        guard showsTimeShiftSpeedControl, let target = session else { return }
        timeShiftSpeedTask = Task { [weak self] in
            guard let self else { return }
            do {
                let normalSpeed = try await commands(through: target).readTimeShiftNormalSpeed()
                guard !Task.isCancelled, session === target, showsTimeShiftSpeedControl else { return }
                if let normalSpeed { timeShiftNormalSpeed = normalSpeed }
            } catch {
                if !Task.isCancelled { AppLog.error(error, context: "console.timeShiftSpeed.read") }
            }
        }
    }

    func toggleTimeShiftSpeed() {
        guard canToggleTimeShiftSpeed, let target = session else { return }
        timeShiftSpeedTask?.cancel()
        let normalSpeed = !timeShiftNormalSpeed
        changingTimeShiftSpeed = true
        timeShiftSpeedTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            defer {
                if !Task.isCancelled { changingTimeShiftSpeed = false }
            }
            do {
                guard showsTimeShiftSpeedControl, !processingCapture, !busy else { return }
                try await commands(through: target).writeTimeShiftNormalSpeed(normalSpeed)
                guard !Task.isCancelled, showsTimeShiftSpeedControl else { return }
                timeShiftNormalSpeed = normalSpeed
                showNotice(normalSpeed ? String(localized: "console.lapse.switchedToNormal")
                    : String(localized: "console.lapse.switchedToAuto"), seconds: 1.3)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, showsTimeShiftSpeedControl else { return }
                report(String(localized: "console.error.setting"), error: error)
            }
        }
    }

    var zoomLimits: ConsoleZoom? {
        guard let cameraProfile, let shootingMode, let domain = descriptor(.zoom)?.domain else { return nil }
        return ConsoleZoom(profile: cameraProfile, mode: shootingMode, format: parameters?.format, domain: domain,
                           recording: recording, reportedZoom: recordingZoomAnchor)
    }

    func setZoom(_ factor: Double, duringDrag: Bool = false) {
        guard canSet(.zoom), !processingCapture, let mode = shootingMode,
              zoomLimits?.allows(factor) == true else { return }
        var changes = ConsoleParameters(mode: mode)
        changes.zoom = factor
        select(changes)
        enqueueSetting(String(localized: "console.error.setting"), requiresIdle: false,
                       zoomMode: mode, isZoomPreview: duringDrag, coalesceKey: "zoom.\(mode)") { controller, target, isCurrent in
            try await controller.applyMode(mode, through: target)
            guard isCurrent() else { throw CancellationError() }
            guard controller.zoomLimits?.allows(factor) == true else { throw ControlError.settingUnavailable }
            try await controller.submit(.set(.zoom(factor)), through: target, waitForObservation: !duringDrag)
            guard isCurrent() else { throw CancellationError() }
        }
    }

    func canSet(_ key: SettingKey) -> Bool {
        let available = key == .recording ? (canControl && (!hasPendingSettings || recording)) : canWriteSettings
        guard available, let setting = descriptor(key) else { return false }
        return setting.access == .readWrite && setting.availability == .available
    }

    func set(_ setting: SettingValue) {
        guard canSet(setting.key), let mode = shootingMode, let cameraProfile else { return }
        var changes = ConsoleParameters(mode: mode)
        switch setting {
        case .whiteBalance(.auto): changes.whiteBalance = 0
        case .whiteBalance(.kelvin(let kelvin)):
            guard let value = UInt64(exactly: kelvin), value > 0, cameraProfile.whiteBalance.allows(value) else { return }
            changes.whiteBalance = value
        default: return
        }
        enqueueParameters(changes, title: String(localized: "console.error.setting"),
                          coalesceKey: "whiteBalance") { commands, isCurrent in
            let bank = mode.functionMode.rawValue
            let kelvin = changes.whiteBalance ?? 0
            let request = try kelvin == 0
                ? LunaProtocol.setWhiteBalanceAuto(functionMode: bank)
                : LunaProtocol.setWhiteBalanceKelvin(kelvin, functionMode: bank)
            return try await commands.write(request, in: mode, options: [39],
                                            isCurrent: isCurrent) { $0.whiteBalance == kelvin }
        }
    }

    func setMode(_ mode: LunaShootingMode) {
        if equatorialTracking, mode == .pano {
            showNotice(String(localized: "equatorial.error.panoNotSupported"), isError: true)
            return
        }
        guard canEditShootingSettings,
              cameraProfile?.captureModes.contains(ConsoleCaptureMode(mode)) == true else { return }
        let switchingContinuousOff = continuousPhoto && mode == .photo
        guard shootingMode != mode || continuousPhoto else { return }
        stopContinuousCapture()
        continuousPhoto = false
        // 只有明确选回单张照片才关掉连拍偏好；切到视频仍记住上次连拍。
        if mode == .photo { rememberContinuousPreference() }
        if shootingMode == mode, switchingContinuousOff { return }
        let settings = selectedParameters[ConsoleCaptureMode(mode)]
        selectedMode = mode
        enqueueSetting(String(localized: "console.error.mode"), coalesceKey: "mode") { controller, target, isCurrent in
            try await controller.applyMode(mode, through: target)
            guard isCurrent() else { throw CancellationError() }
            controller.scheduleParameterRead()
        }
        // 切模式后按手动同链路快速补回该模式记忆参数，不再走整组 restore。
        if let settings, settings.hasValues {
            enqueueManualParameterWrites(settings, title: String(localized: "console.error.setting"))
        }
    }

    /// 进入 App 侧连续拍摄；相机会切到单张照片模式。
    func setContinuousPhotoMode() {
        guard canEditShootingSettings,
              cameraProfile?.captureModes.contains(.photo) == true else { return }
        if continuousPhoto, shootingMode == .photo { return }
        stopContinuousCapture()
        continuousPhoto = true
        rememberContinuousPreference()
        if shootingMode == .photo { return }
        let settings = selectedParameters[.photo]
        selectedMode = .photo
        enqueueSetting(String(localized: "console.error.mode"), coalesceKey: "mode") { controller, target, isCurrent in
            try await controller.applyMode(.photo, through: target)
            guard isCurrent() else { throw CancellationError() }
            controller.scheduleParameterRead()
        }
        if let settings, settings.hasValues {
            enqueueManualParameterWrites(settings, title: String(localized: "console.error.setting"))
        }
    }

    func setContinuousInterval(_ interval: ConsoleShootInterval) {
        guard continuousPhoto else { return }
        continuousInterval = interval
        rememberContinuousPreference()
    }

    /// 打开或关闭连续拍摄时的自动归位。只改开关，不动手动记忆的角度。
    func setContinuousGimbalReturn(_ enabled: Bool) {
        guard continuousGimbalReturn != enabled else { return }
        continuousGimbalReturn = enabled
        if !enabled { continuousReturnPosition = nil }
        rememberContinuousPreference()
        guard enabled, continuousShooting, continuousReturnPosition == nil else { return }
        let generation = continuousGeneration
        Task { @MainActor [weak self] in
            await self?.rememberContinuousReturnPosition(generation: generation)
        }
    }

    func toggleContinuousCapture() {
        if continuousShooting {
            stopContinuousCapture()
            return
        }
        startContinuousCapture()
    }

    func stopContinuousCapture() {
        continuousGeneration = UUID()
        continuousShooting = false
        continuousReturnPosition = nil
    }

    /// 拍照按钮可以按：没有在转圈，也没有被禁用。连拍间隔从这一刻起算。
    private var continuousShutterReady: Bool {
        canTakePhoto && !showsShutterActivity
    }

    /// 开始按间隔拍照。第一张在按钮可用时立刻拍，之后每次都等按钮可用再计满间隔。单张失败不结束，只有彻底断联才停。
    private func startContinuousCapture() {
        guard !continuousShooting, continuousPhoto, shootingMode == .photo else { return }
        let generation = UUID()
        continuousGeneration = generation
        continuousShooting = true
        continuousReturnPosition = nil
        releaseGimbal()
        Task { @MainActor [weak self] in
            guard let self else { return }
            // 本段连拍再挂一份后台任务，与 Lifetime 的音频保活叠加，降低刷新时序空窗。
            let localBackground = ConnectionBackgroundWindow()
            localBackground.begin(keepAlive: true)
            defer {
                localBackground.end()
                if self.continuousGeneration == generation {
                    self.continuousShooting = false
                    self.continuousReturnPosition = nil
                }
            }
            if !self.equatorialTracking, self.continuousGimbalReturn {
                await self.rememberContinuousReturnPosition(generation: generation)
            }
            var afterShot = false
            while self.continuousGeneration == generation, self.continuousShooting {
                if self.continuousLinkLost { break }
                while self.continuousGeneration == generation, self.continuousShooting,
                      !self.continuousLinkLost, !self.continuousShutterReady {
                    try? await Task.sleep(for: .milliseconds(200))
                }
                guard self.continuousGeneration == generation, self.continuousShooting,
                      !self.continuousLinkLost else { break }
                if afterShot {
                    let readyAt = Date()
                    let next = ConsoleContinuousCapture.nextTrigger(
                        firedAt: readyAt, interval: self.continuousInterval.seconds)
                    var stayedReady = true
                    while Date() < next {
                        if self.continuousGeneration != generation || !self.continuousShooting || self.continuousLinkLost {
                            stayedReady = false
                            break
                        }
                        // 按钮中途又不可用时，这段作废，等它再次可用后重新计满间隔。
                        if !self.continuousShutterReady {
                            stayedReady = false
                            break
                        }
                        let slice = min(0.25, next.timeIntervalSinceNow)
                        if slice <= 0 { break }
                        try? await Task.sleep(for: .seconds(slice))
                    }
                    guard stayedReady, self.continuousGeneration == generation, self.continuousShooting,
                          !self.continuousLinkLost else { continue }
                }
                await self.fireContinuousStill()
                afterShot = true
            }
        }
    }

    /// 记下按下连拍时的云台角度。写到单独的字段，不覆盖手动记忆。
    private func rememberContinuousReturnPosition(generation: UUID) async {
        guard continuousGeneration == generation, continuousGimbalReturn, supportsGimbal,
              let cameraID = selectedCamera?.id, let target = session else { return }
        do {
            let angles = try await gimbalCommands(through: target).readPosition(cameraID: cameraID)
            guard continuousGeneration == generation, continuousGimbalReturn,
                  let position = ConsoleGimbalPosition(cameraID: cameraID, yaw: angles.yaw, pitch: angles.pitch,
                                                       isFlipped: gimbalIsFlipped) else { return }
            continuousReturnPosition = position
        } catch {
            AppLog.error(error, context: "console.continuous.gimbal")
        }
    }

    /// 先等归位结束，再拍这一张。归位失败就跳过这一张，避免转到一半就曝光。
    private func fireContinuousStill() async {
        guard canControl, let target = session else { return }
        releaseGimbal()
        busy = true
        defer {
            if session === target {
                busy = false
                shutterCommand = false
                if queuedShutterPresses > 0 {
                    queuedShutterPresses -= 1
                    takePhoto()
                }
                if !busy { startSettingWrites() }
            }
        }
        do {
            if equatorialTracking {
                await alignEquatorialBeforeStill(through: target)
            } else if continuousGimbalReturn, let position = continuousReturnPosition {
                try await returnContinuousGimbal(position, through: target)
            }
            try await captureStill(through: target)
        } catch is CancellationError {
            return
        } catch {
            guard session === target else { return }
            AppLog.error(error, context: "console.continuous")
        }
    }

    /// 转到这一轮连拍记下的角度，并等到转动结束。不弹手动定位的提示。
    /// 每一张都精确对回同一个角度；只在偏出 0.5° 才纠正的话，成片会先慢慢偏、再突然跳回。
    private func returnContinuousGimbal(
        _ position: ConsoleGimbalPosition, through target: LunaCameraSession
    ) async throws {
        try await stopSubjectTracking(through: target)
        var commands = gimbalCommands(through: target)
        commands.atAxisLimit = { self.gimbalWasAtLimit }
        _ = try await commands.restore(position, currentFlip: gimbalIsFlipped, travelLimit: .seconds(60), exact: true)
        if gimbalSleeping { try? await wakeGimbalSequence(target) }
    }

    /// 重连耗尽或用户断开才算彻底断联；重连过程中连拍继续等。
    private var continuousLinkLost: Bool {
        selectedCamera == nil || connectionDropped
    }

    func takePhoto() {
        guard let mode = shootingMode, mode.isPhoto else { return }
        guard cameraProfile?.captureModes.contains(ConsoleCaptureMode(mode)) == true else { return }
        guard connected, albumControlOwner == nil, !reconnecting, !restartingPreview else { return }
        // 处理中仍接受按下；命令通道忙就排队，空闲后马上拍下一张。
        if busy {
            queuedShutterPresses += 1
            return
        }
        guard canControl else { return }
        perform(String(localized: "console.error.photo"), presentation: .shutter) { target in
            if self.equatorialTracking {
                await self.alignEquatorialBeforeStill(through: target)
            }
            try await self.captureStill(through: target)
        }
    }

    /// 拍照各段等待的上限。先等满这次曝光，再留 65 秒给写卡和命令回读。自动快门没有选定值，按当前模式最长的一档算。
    private func photoCaptureTimeout() -> Duration {
        let selected = parameters?.exposure?.shutter
        let exposure: Double
        if let selected, selected.isFinite, selected > 0 {
            exposure = selected
        } else if let mode = shootingMode {
            let choices = cameraProfile?.shutterChoices(mode: mode, format: parameters?.format, firmware: firmware) ?? []
            exposure = choices.max() ?? 0
        } else {
            exposure = 0
        }
        return .seconds(exposure + 65)
    }

    /// 拍一张并等到完成。进度只反映在快门转圈上，不再弹出拍摄结果提示。
    private func captureStill(through target: LunaCameraSession) async throws {
        let photoMode = shootingMode ?? .photo
        try await applyMode(photoMode, through: target)
        try await ensureSelectedParameters(in: photoMode, through: target)
        try await capturePhotoFrame(in: photoMode, through: target)
    }

    private func capturePhotoFrame(
        in photoMode: LunaShootingMode, through target: LunaCameraSession, requireCompletion: Bool = false
    ) async throws {
        try validate(target)
        let timeout = photoCaptureTimeout()
        let clock = ContinuousClock()
        // 上一张仍在曝光或写卡时等它结束，不把这次快门当成失败。
        if capture?.isSettledIdle != true {
            let deadline = clock.now.advanced(by: timeout)
            while capture?.isSettledIdle != true, clock.now < deadline {
                try await Task.sleep(for: .milliseconds(250))
                try validate(target)
            }
        }
        guard capture?.isSettledIdle == true else { throw ControlError.cameraBusy }
        let photo = UUID()
        pendingPhoto = photo
        photoCompletion = nil
        defer {
            if pendingPhoto == photo {
                pendingPhoto = nil
                photoCompletion = nil
            }
        }
        let request = try LunaProtocol.takePicture(mode: photoMode == .pano ? .gimbalPano : .normal)
        _ = try await target.control(request, timeout: timeout)
        try validate(target)
        let deadline = clock.now.advanced(by: timeout)
        let idleAfter = clock.now.advanced(by: .seconds(3))
        var sawCapture = false
        var finished = false
        while clock.now < deadline {
            if capture?.isSettledIdle == false { sawCapture = true }
            let idle = capture?.isSettledIdle == true
            if (photoCompletion == true && (!requireCompletion || idle)) || (clock.now >= idleAfter && idle) {
                finished = true
                break
            }
            try await Task.sleep(for: .milliseconds(250))
            try validate(target)
        }
        // 8201 的非零码在长曝光结束时也会出现，但片子已经写上。只有相机根本没开拍才算失败。
        if photoCompletion == false, !sawCapture { throw ControlError.captureFailed }
        if requireCompletion, !finished || (photoCompletion != true && !sawCapture) {
            throw ControlError.captureFailed
        }
    }

    func toggleRecording() {
        guard canSet(.recording), let state = snapshot?.recording.value,
              state == .idle || state == .recording else { return }
        let mode = shootingMode
        perform(state == .idle ? String(localized: "console.error.recordStart") : String(localized: "console.error.recordStop")) { target in
            if state == .idle, let mode {
                try await self.applyMode(mode, through: target)
                try await self.ensureSelectedParameters(in: mode, through: target)
            }
            try await self.submit(state == .idle ? .startRecording : .stopRecording, through: target)
        }
    }

    func focusPreview(at point: CGPoint, aspect: Double) -> Bool {
        guard canFocusPreview else { return false }
        return sendPreviewCommand(title: "console.preview.focusFailed") { completion in
            try subjectTracking.focus(x: Double(point.x), y: Double(point.y), aspectRatio: aspect, finished: completion)
        }
    }

    func trackPreview(_ box: LunaSubjectTracking.Box) {
        guard canTrackSubject else { return }
        _ = sendPreviewCommand(title: "console.preview.trackingFailed") { completion in
            try subjectTracking.start(box, finished: completion)
        }
    }

    func cancelPreviewTracking() {
        guard canUsePreviewGestures, tracking.active else { return }
        _ = sendPreviewCommand(title: "console.preview.trackingFailed") { completion in
            subjectTracking.cancel(finished: completion)
        }
    }

    private func sendPreviewCommand(
        title: String.LocalizationValue,
        send: (@escaping @MainActor (Error?) -> Void) throws -> Void
    ) -> Bool {
        guard previewCommandID == nil, subjectTracking.admitsControl else { return false }
        let id = UUID()
        previewCommandID = id
        do {
            try send { [weak self] error in
                guard let self, previewCommandID == id else { return }
                previewCommandID = nil
                if let error, !(error is CancellationError) { report(String(localized: title), error: error) }
            }
            return true
        } catch {
            previewCommandID = nil
            report(String(localized: title), error: error)
            return false
        }
    }

    func setGimbalMode(_ mode: LunaGimbalMode) {
        guard canEditGimbalMode, gimbalMode != mode, cameraProfile?.gimbalChoices.contains(mode) == true else { return }
        selectedGimbalMode = mode
        enqueueSetting(String(localized: "console.error.gimbalMode"), requiresIdle: false,
                       coalesceKey: "gimbalMode") { controller, target, isCurrent in
            guard isCurrent() else { throw CancellationError() }
            try await controller.writeGimbalMode(mode, through: target)
            guard isCurrent() else { throw CancellationError() }
        }
    }

    private func writeGimbalMode(_ mode: LunaGimbalMode, through target: LunaCameraSession) async throws {
        guard !gimbalSleeping else { throw ControlError.gimbalAsleep }
        let request = try LunaProtocol.setGimbalMode(mode, functionMode: backend.functionMode)
        _ = try await target.control(request)
        try validate(target)
        await backend.refreshSettings()
        try validate(target)
        guard reportedGimbalMode == mode else { throw ControlError.readbackMismatch }
    }

    func moveGimbal(pan: Double, tilt: Double) {
        gimbalNudge?.cancel()
        gimbalNudge = nil
        // 连续拍摄期间拨杆不能再带动云台。
        guard supportsGimbal, canControl, !gimbalSleeping, !continuousShooting, pan != 0 || tilt != 0 else {
            releaseGimbal()
            return
        }
        motion.hold(pan: pan, tilt: tilt)
    }

    func nudgeGimbal(pan: Double, tilt: Double) {
        moveGimbal(pan: pan, tilt: tilt)
        guard motion.isHeld else { return }
        gimbalNudge = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(240)) } catch { return }
            self?.releaseGimbal()
        }
    }

    func releaseGimbal() {
        gimbalNudge?.cancel()
        gimbalNudge = nil
        guard motion.isHeld else { return }
        motion.endHold()
        guard let target = session, connected else { return }
        Task { [weak self] in
            guard let self, session === target, !motion.isHeld,
                  let request = try? LunaProtocol.gimbalReleaseRequest() else { return }
            _ = try? await target.control(request, timeout: .seconds(2))
        }
    }

    func aimGimbal(recenter: Bool) {
        guard supportsGimbal, canControl, session != nil, !gimbalSleeping, !continuousShooting else { return }
        let reanchorEquatorial = equatorialTracking
        if reanchorEquatorial { equatorialExternalMoveInProgress = true }
        perform(recenter ? String(localized: "console.error.recenter") : String(localized: "console.error.flip")) { target in
            defer {
                if reanchorEquatorial { self.equatorialExternalMoveInProgress = false }
            }
            let request = try recenter ? LunaProtocol.gimbalRecenterRequest() : LunaProtocol.gimbalFlipRequest()
            _ = try await target.control(request)
            // 连接后先当正向。回中回到正向；翻转相对这个正向切换。没按过这两键时不和记忆比。
            if recenter {
                self.gimbalIsFlipped = false
            } else {
                self.gimbalIsFlipped = !(self.gimbalIsFlipped ?? false)
            }
        }
    }

    // MARK: - 原生拍摄参数与记忆

    /// 在当前模式的相机格式菜单内选择组合规格。
    /// 照片下若当前开着实况且目标规格不支持，先关实况再写入规格。
    func setLapseSetting(_ control: ConsoleLapseControl, value: UInt64) {
        guard canEditShootingSettings, let mode = shootingMode, mode == reportedMode,
              ConsoleLapseControl.available(in: mode).contains(control), control.supports(value),
              parameters?[keyPath: control.field] != value else { return }

        var changes = ConsoleParameters(mode: mode)
        changes[keyPath: control.field] = value
        enqueueParameters(changes, title: String(localized: "console.error.setting"),
                          coalesceKey: "lapse.\(mode).\(control.rawValue)") { commands, isCurrent in
            try await commands.writeLapseSetting(control, value: value, in: mode, isCurrent: isCurrent)
        }
    }

    func setFormat(_ code: UInt64) {
        guard canEditShootingSettings, let mode = shootingMode, let cameraProfile, parameters?.format != code,
              cameraProfile.supports(code, in: mode) else { return }
        var changes = ConsoleParameters(mode: mode)
        changes.format = code
        let forcedColor = mode.isPhoto ? nil : cameraProfile.requiredColor(for: code)
        changes.color = forcedColor?.rawValue
        let disableLive = mode == .photo
            && parameters?.livePhoto == true
            && !cameraProfile.allowsLivePhoto(format: code)
        if disableLive {
            changes.livePhoto = false
            showNotice(String(localized: "console.livePhoto.turnedOffForFormat"))
        }
        if var pending = selectedParameters[changes.mode] {
            pending.format = code
            if disableLive { pending.livePhoto = false }
            selectedParameters[changes.mode] = pending.restorable(for: cameraProfile, firmware: firmware)
        }
        enqueueParameters(changes, title: String(localized: "console.error.format"),
                          coalesceKey: "format") { commands, isCurrent in
            var current = try await commands.read(mode)
            if disableLive {
                if current.livePhoto == nil { current.livePhoto = try? await commands.readLivePhoto() }
                if current.livePhoto == true {
                    current = try await commands.writeLivePhoto(false, isCurrent: isCurrent)
                }
            }
            let request = try commands.formatRequest(code, in: mode)
            let options: [UInt32] = mode.isPhoto ? [40] : [31, 35]
            current = try await commands.write(request, in: mode, options: options,
                                               isCurrent: isCurrent) {
                $0.format == code && (forcedColor == nil || $0.color == forcedColor?.rawValue)
            }
            // 规格回读不含实况选项，避免 lastReported 把刚关掉的实况又填回来。
            if disableLive { current.livePhoto = false }
            return current
        }
    }

    /// 照片格式在 JPG 与 JPG+RAW 间切换，以相机回读确认。
    /// RAW 与实况冲突：打开 RAW 时先关掉实况。
    func setPhotoRAW(_ enabled: Bool) {
        guard canEditShootingSettings, shootingMode == .photo, cameraProfile?.rawPhoto == true,
              let current = parameters?.rawCapture, current != enabled else { return }
        var changes = ConsoleParameters(mode: .photo)
        changes.rawCapture = enabled
        let disableLive = enabled && parameters?.livePhoto == true
        if disableLive {
            changes.livePhoto = false
            showNotice(String(localized: "console.livePhoto.turnedOffForRAW"))
        }
        enqueueParameters(changes, title: String(localized: "console.error.raw"),
                          coalesceKey: "raw") { commands, isCurrent in
            var current = try await commands.read(.photo)
            if disableLive {
                if current.livePhoto == nil { current.livePhoto = try? await commands.readLivePhoto() }
                if current.livePhoto == true {
                    let updated = try await commands.writeLivePhoto(false, isCurrent: isCurrent)
                    current.livePhoto = updated.livePhoto ?? false
                }
            }
            let updated = try await commands.write(ConsoleCaptureFormats.rawRequest(enabled), in: .photo, options: [25],
                                                   isCurrent: isCurrent) {
                ($0.rawCapture ?? false) == enabled
            }
            current.rawCapture = updated.rawCapture ?? enabled
            if disableLive { current.livePhoto = false }
            return current
        }
    }

    /// 实况照片使用标准清晰度，且不能与 RAW 同时开启。
    /// 超清下开启时先切到同比例标准规格；RAW 开启时先关 RAW。
    func setLivePhoto(_ enabled: Bool) {
        guard canEditShootingSettings, shootingMode == .photo, !continuousShooting, let cameraProfile,
              !cameraProfile.livePhotoFormatIDs.isEmpty, parameters?.livePhoto != enabled else { return }
        var changes = ConsoleParameters(mode: .photo)
        changes.livePhoto = enabled
        let switchFormat = enabled && !cameraProfile.allowsLivePhoto(format: parameters?.format)
        if switchFormat {
            guard let standard = standardPhotoFormat(matching: parameters?.format, in: cameraProfile) else { return }
            changes.format = standard.id
        }
        let disableRAW = enabled && parameters?.rawCapture == true
        if disableRAW { changes.rawCapture = false }
        if switchFormat && disableRAW {
            showNotice(String(localized: "console.livePhoto.switchToStandardAndTurnOffRAW"))
        } else if switchFormat {
            showNotice(String(localized: "console.livePhoto.switchToStandard"))
        } else if disableRAW {
            showNotice(String(localized: "console.raw.turnedOffForLivePhoto"))
        }
        enqueueParameters(changes, title: String(localized: "console.error.livePhoto"),
                          coalesceKey: "livePhoto") { commands, isCurrent in
            var current = try await commands.read(.photo)
            if enabled, let format = changes.format, current.format != format {
                let request = try commands.formatRequest(format, in: .photo)
                current = try await commands.write(request, in: .photo, options: [40],
                                                   isCurrent: isCurrent) { $0.format == format }
            }
            if disableRAW, current.rawCapture != false {
                let updated = try await commands.write(ConsoleCaptureFormats.rawRequest(false), in: .photo,
                                                       options: [25], isCurrent: isCurrent) {
                    ($0.rawCapture ?? false) == false
                }
                current.rawCapture = updated.rawCapture ?? false
            }
            if current.livePhoto != enabled {
                let updated = try await commands.writeLivePhoto(enabled, isCurrent: isCurrent)
                current.livePhoto = updated.livePhoto
            }
            if disableRAW { current.rawCapture = false }
            return current
        }
    }

    /// 为实况照片挑选同比例标准规格；没有同比例时取第一个标准规格。
    private func standardPhotoFormat(
        matching formatID: UInt64?, in profile: ConsoleCameraProfile
    ) -> ConsoleCaptureFormats.Photo? {
        let standards = profile.photoFormats.filter {
            $0.quality == .standard && profile.allowsLivePhoto(format: $0.id)
        }
        let ratio = formatID.flatMap { id in profile.photoFormats.first { $0.id == id }?.ratio }
        return standards.first { $0.ratio == ratio } ?? standards.first
    }

    func setExposureControlMode(_ exposureMode: LunaIQ3AMode) {
        guard canSwitchExposureControlMode, let mode = shootingMode,
              exposureMode != exposureControlMode else { return }
        let bank = ConsoleCaptureMode(mode)
        if exposureMode == .basic, reportedParameters?.exposureControlMode == .professional,
           self.exposureControlMode == .professional, let parameters {
            professionalPresetBanks[bank] = parameters
        }
        var selection = selectedParameters[bank] ?? ConsoleParameters(mode: mode)
        selection.exposureControlMode = exposureMode
        if exposureMode == .basic {
            selection.clearProfessionalOverrides()
            // 保留已在下发的指令，跳过队列里尚未发送的专业参数。
            let inFlightCount = settingTask == nil ? 0 : 1
            let pending = settingWrites.dropFirst(inFlightCount).filter {
                $0.coalesceKey != "exposure" && $0.coalesceKey != "whiteBalance" && $0.coalesceKey != "metering"
            }
            settingWrites = Array(settingWrites.prefix(inFlightCount)) + pending
        }
        selectedParameters[bank] = selection
        enqueueSetting(String(localized: "console.error.exposure"), coalesceKey: "exposureControlMode") {
            controller, target, isCurrent in
            let commands = try controller.commands(through: target)
            let result = try await commands.writeExposureControlMode(exposureMode, in: mode, isCurrent: isCurrent)
            try controller.validate(target)
            guard isCurrent() else { throw CancellationError() }
            controller.acceptReported(result)
        }
    }

    /// 固定感光度或完全自动；传入非空值时清除 ISO Max。
    func setExposureISO(_ iso: UInt64?) {
        guard let existing = parameters?.exposure,
              iso.map({ cameraProfile?.exposure.iso.contains($0) == true }) ?? true else { return }
        setExposure(ConsoleExposure(iso: iso, shutter: existing.shutter, isoTopLimit: nil))
    }

    /// Auto ISO 上限（如 800Max）；与固定感光度互斥。
    func setExposureISOMax(_ limit: UInt64) {
        guard let existing = parameters?.exposure,
              cameraProfile?.exposure.isoMax.contains(limit) == true else { return }
        setExposure(ConsoleExposure(iso: nil, shutter: existing.shutter, isoTopLimit: limit))
    }

    func setExposureShutter(_ shutter: Double?) {
        guard let existing = parameters?.exposure,
              shutter.map(shutterChoices.contains) ?? true else { return }
        setExposure(ConsoleExposure(iso: existing.iso, shutter: shutter, isoTopLimit: existing.isoTopLimit))
    }

    var shutterChoices: [Double] {
        guard let shootingMode, let cameraProfile else { return [] }
        return cameraProfile.shutterChoices(mode: shootingMode, format: parameters?.format, firmware: firmware)
    }

    private func setExposure(_ exposure: ConsoleExposure) {
        // 必须用 matchesIntent：matches 会把无上限 Auto 与残留/当前 Max 当成相同，Max→Auto 会被跳过不下发。
        guard canAdjustExposure, exposure.isComplete, let mode = shootingMode,
              !exposure.matchesIntent(parameters?.exposure) else { return }
        var changes = ConsoleParameters(mode: mode)
        changes.exposure = exposure
        enqueueParameters(changes, title: String(localized: "console.error.exposure"),
                          coalesceKey: "exposure") { commands, isCurrent in
            try await commands.writeExposure(exposure, in: mode, isCurrent: isCurrent)
        }
    }

    func setExposureBias(_ tenths: Int32) {
        guard canEditShootingSettings, let mode = shootingMode, mode != .pano,
              ConsoleParameters.exposureBiasChoices.contains(tenths),
              let current = parameters?.exposureBiasTenths, current != tenths else { return }
        var changes = ConsoleParameters(mode: mode)
        changes.exposureBiasTenths = tenths
        enqueueParameters(changes, title: String(localized: "console.error.exposure"),
                          coalesceKey: "exposureBias") { commands, isCurrent in
            try await commands.writeExposureBias(tenths, in: mode, isCurrent: isCurrent)
        }
    }

    func setMetering(_ facePriority: Bool) {
        guard canEditShootingSettings, let mode = shootingMode, mode != .pano,
              let current = parameters?.faceMetering, current != facePriority else { return }
        var changes = ConsoleParameters(mode: mode)
        changes.faceMetering = facePriority
        enqueueParameters(changes, title: String(localized: "console.error.setting"),
                          coalesceKey: "metering") { commands, isCurrent in
            try await commands.writeMetering(facePriority, in: mode, isCurrent: isCurrent)
        }
    }

    /// 当前拍摄模式在机型 JSON 里声明的对焦档。
    var focusChoices: [LunaAFMode] {
        guard let cameraProfile, let shootingMode else { return [] }
        return cameraProfile.focusChoices(for: shootingMode)
    }

    var currentFocusChoice: LunaAFMode? {
        focusChoices.first { $0.rawValue == parameters?.autofocus }
    }

    func setNativeFocus(_ focus: LunaAFMode) {
        guard canEditShootingSettings, let mode = shootingMode, focusChoices.contains(focus),
              parameters?.autofocus != focus.rawValue else { return }
        var changes = ConsoleParameters(mode: mode)
        changes.autofocus = focus.rawValue
        enqueueParameters(changes, title: String(localized: "console.error.setting"),
                          coalesceKey: "focus") { commands, isCurrent in
            let request = try LunaProtocol.setAFMode(focus, functionMode: mode.functionMode.rawValue)
            return try await commands.write(request, in: mode, options: [93],
                                            isCurrent: isCurrent) { $0.autofocus == focus.rawValue }
        }
    }

    func setNativeColor(_ color: LunaColorMode) {
        guard canEditShootingSettings, let mode = shootingMode,
              cameraProfile?.colorChoices(for: parameters?.format, mode: mode).contains(color) == true,
              parameters?.color != color.rawValue else { return }
        var changes = ConsoleParameters(mode: mode)
        changes.color = color.rawValue
        enqueueParameters(changes, title: String(localized: "console.error.setting"),
                          coalesceKey: "color") { commands, isCurrent in
            let request = try LunaProtocol.setColorMode(color, functionMode: mode.functionMode.rawValue)
            return try await commands.write(request, in: mode, options: [35, 18, 104],
                                            isCurrent: isCurrent) { $0.color == color.rawValue }
        }
    }

    /// 当前模式可见的画面项。隐藏条件来自 JSON 的 visibleWhen。
    func visibleImageControls() -> [ConsoleCameraProfile.ImageControl] {
        guard let cameraProfile, let shootingMode else { return [] }
        return cameraProfile.imageControls(for: shootingMode).filter { control in
            control.isVisible { parameters?.imageValue(id: $0) }
        }
    }

    /// 按标识取当前可见的画面项。
    func visibleImageControl(id: String) -> ConsoleCameraProfile.ImageControl? {
        visibleImageControls().first { $0.id == id }
    }

    /// 这项在当前格式下可选的线值。
    func imageChoiceValues(for control: ConsoleCameraProfile.ImageControl) -> [UInt64] {
        guard let cameraProfile, let shootingMode else { return control.choices }
        return cameraProfile.choiceValues(for: control, format: parameters?.format, mode: shootingMode)
    }

    /// 把画面项写成 JSON 里的默认值。格式收窄后默认值不在列表里时改写唯一可选项。
    func restoreImageControl(_ control: ConsoleCameraProfile.ImageControl) {
        let choices = imageChoiceValues(for: control)
        let value = choices.contains(control.defaultValue) ? control.defaultValue : (choices.count == 1 ? choices[0] : nil)
        guard let value else { return }
        setImageControl(control, value: value)
    }

    /// 写入一项画面调节。对焦和色彩走原有确认字段，其余按 option 号下发。
    func setImageControl(_ control: ConsoleCameraProfile.ImageControl, value: UInt64) {
        if control.id == "metering" {
            setMetering(value != 0)
            return
        }
        if control.id == "focus", let focus = LunaAFMode(rawValue: value) {
            setNativeFocus(focus)
            return
        }
        if control.id == "color", let color = LunaColorMode(rawValue: value) {
            setNativeColor(color)
            return
        }
        guard canEditShootingSettings, let mode = shootingMode,
              visibleImageControl(id: control.id) != nil,
              imageChoiceValues(for: control).contains(value),
              parameters?.imageValue(id: control.id) != value,
              let type = LunaPhotographyType(rawValue: control.option) else { return }
        var changes = ConsoleParameters(mode: mode)
        changes.setImageValue(id: control.id, value)
        enqueueParameters(changes, title: String(localized: "console.error.setting"),
                          coalesceKey: control.id) { commands, isCurrent in
            let request = try LunaProtocol.setPhotographyValue(type, value, functionMode: mode.functionMode.rawValue)
            let readOptions: [UInt32] = control.id == "filter" ? [18, 104] : [control.option]
            return try await commands.write(request, in: mode, options: readOptions,
                                            isCurrent: isCurrent) { $0.imageValue(id: control.id) == value }
        }
    }

    var canSaveParameterSave: Bool {
        canChangeMode && shootingMode != .pano && exposureControlMode != nil && parameters != nil
    }

    func saveParameterSave(name: String) {
        guard canSaveParameterSave, let cameraProfile, var settings = parameters, let exposureControlMode else { return }
        // 连拍是 App 调度态，不在机身回读里，保存时显式写入。
        if settings.mode == .photo {
            settings.continuousPhoto = continuousPhoto
            settings.continuousInterval = continuousPhoto ? continuousInterval : nil
        } else {
            settings.continuousPhoto = nil
            settings.continuousInterval = nil
        }
        // A 档界面只有曝光补偿，不把手动曝光、白平衡、测光和画面项写进参数保存。
        if exposureControlMode == .basic {
            settings.exposureControlMode = .basic
            settings.clearProfessionalOverrides()
            settings.autofocus = nil
            settings.color = nil
            settings.breathingCompensation = nil
            settings.contrast = nil
            settings.saturation = nil
            settings.sharpness = nil
        }
        Task {
            do {
                try await self.persistParameterSave(name: name, settings: settings, profile: cameraProfile)
            } catch {
                self.report(String(localized: "console.error.parameterSaveSave"), error: error)
            }
        }
    }

    /// 落盘通用拍摄字段，不记录机型。文件写入不占主线程，避免第一次建文件时卡住界面。
    private func persistParameterSave(name: String, settings: ConsoleParameters, profile: ConsoleCameraProfile) async throws {
        let saved = settings.restorable(for: profile, firmware: firmware)
        let save = ParameterSave(
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            savedAt: .now, parameters: saved)
        var next = parameterSaveState
        next.saves.insert(save, at: 0)
        try await saveParameterSaveState(next, notice: String(localized: "console.notice.parameterSaveSaved"))
    }

    /// 按名称删除一条参数保存。
    func deleteParameterSave(_ name: String) async {
        var next = parameterSaveState
        next.saves.removeAll { $0.name == name }
        parameterSaveState = next
        do { try await persistParameterSaveState(next) }
        catch { report(String(localized: "console.error.parameterSaveDelete"), error: error) }
    }

    /// 按原名称重命名（可留空；空名落盘为「拍摄参数-当前时间」）。
    func renameParameterSave(_ name: String, to newName: String) async {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        var next = parameterSaveState
        guard let index = next.saves.firstIndex(where: { $0.name == name }) else { return }
        let old = next.saves[index]
        guard old.name != trimmed else { return }
        next.saves[index] = ParameterSave(
            name: trimmed, savedAt: old.savedAt, parameters: old.parameters)
        parameterSaveState = next
        do { try await persistParameterSaveState(next) }
        catch { report(String(localized: "console.error.parameterSaveSave"), error: error) }
    }

    /// 拖动调整参数保存顺序并持久化。
    func moveParameterSaves(from source: IndexSet, to destination: Int) async {
        var next = parameterSaveState
        var saves = next.saves
        let moving = source.sorted().map { saves[$0] }
        for index in source.sorted(by: >) {
            saves.remove(at: index)
        }
        let insertAt = destination - source.filter { $0 < destination }.count
        saves.insert(contentsOf: moving, at: insertAt)
        next.saves = saves
        parameterSaveState = next
        do { try await persistParameterSaveState(next) }
        catch { report(String(localized: "console.error.parameterSaveSave"), error: error) }
    }

    /// 按当前相机套用通用字段；不支持的项不改，并记入提示。
    func applyParameterSave(_ save: ParameterSave) {
        guard canEditShootingSettings, let cameraProfile else { return }
        let bank = save.parameters.mode
        let currentFormat = selectedParameters[bank]?.format ?? reportedBanks[bank]?.format
        let plan = save.parameters.adapting(to: cameraProfile, currentFormat: currentFormat, firmware: firmware)
        if plan.settings.hasValues {
            applyRememberedParameters(
                plan.settings,
                title: String(localized: "console.error.parameterSaveApply"),
                success: plan.skipped.isEmpty ? String(localized: "console.notice.parameterSaveApplied") : nil
            )
        }
        guard !plan.skipped.isEmpty else { return }
        let list = plan.skipped.formatted(.list(type: .and, width: .narrow))
        parameterSaveSkippedMessage = String(
            format: String(localized: "console.parameterSaves.unsupported.message"),
            locale: .current,
            list
        )
    }

    /// 套用参数保存，沿用当前串行队列等待在飞指令退出。
    private func applyRememberedParameters(
        _ settings: ConsoleParameters,
        title: String,
        success: String?
    ) {
        stopContinuousCapture()
        continuousPhoto = settings.mode == .photo && settings.continuousPhoto == true
        if continuousPhoto, let interval = settings.continuousInterval {
            continuousInterval = interval
        }
        rememberContinuousPreference()
        settingWrites.removeAll()
        settingEpoch.removeAll()
        settingsError = nil

        selectedMode = settings.mode.native
        selectedParameters[settings.mode] = settings
        enqueueManualParameterWrites(settings, title: title, success: success)
    }

    /// 切模式、套用参数保存或重连时，先确认 A／M，再写入其余拍摄参数。
    private func enqueueManualParameterWrites(_ settings: ConsoleParameters, title: String, success: String? = nil) {
        guard let cameraProfile else { return }
        let saved = settings.restorable(for: cameraProfile, currentFormat: reportedBanks[settings.mode]?.format,
                                        firmware: firmware)
        guard saved.hasValues else { return }
        if let zoom = saved.zoom { setZoom(zoom, duringDrag: false) }
        let mode = settings.mode.native
        select(saved)
        enqueueSetting(title, coalesceKey: "apply.\(settings.mode)") { controller, target, isCurrent in
            try await controller.applyMode(mode, through: target)
            guard isCurrent() else { throw CancellationError() }
            let confirmed = try await controller.commands(through: target).apply(saved, isCurrent: isCurrent)
            try controller.validate(target)
            guard isCurrent() else { throw CancellationError() }
            if confirmed.hasValues { controller.acceptReported(confirmed) }
            if let success { controller.showNotice(success) }
        }
    }

    private func select(_ changes: ConsoleParameters) {
        selectedMode = changes.mode.native
        var current = selectedParameters[changes.mode] ?? ConsoleParameters(mode: changes.mode.native)
        current.merge(changes)
        selectedParameters[changes.mode] = current
    }

    private func acceptReported(_ changes: ConsoleParameters) {
        guard reportedMode == changes.mode.native else { return }
        // 相机侧主动改规格（如竖拍）时，丢掉冲突的本地覆盖，避免 UI 仍显示旧横幅。
        if let format = changes.format, !isWritingFormat,
           let selectedFormat = selectedParameters[changes.mode]?.format,
           selectedFormat != format {
            releaseSelectedFormatOverride(for: changes.mode)
        }
        // 机身侧切换过模式后，拍照前补参不能把旧专业曝光写回。
        if !hasPendingSettings, let mode = changes.exposureControlMode,
           var selection = selectedParameters[changes.mode] {
            if selection.exposureControlMode != mode { selection.exposureControlMode = nil }
            if mode == .basic { selection.clearProfessionalOverrides() }
            selectedParameters[changes.mode] = selection.hasValues ? selection : nil
        }
        var current = reportedParameters ?? ConsoleParameters(mode: changes.mode.native)
        current.merge(changes)
        if current.exposureControlMode == .professional,
           changes.exposureControlMode == .professional || exposureControlMode == .professional {
            var professional = professionalPresetBanks[changes.mode] ?? ConsoleParameters(mode: changes.mode.native)
            professional.merge(changes)
            professionalPresetBanks[changes.mode] = professional
        }
        if reportedBanks[changes.mode] != current { reportedBanks[changes.mode] = current }
    }

    /// 是否正在下发规格（含乐观覆盖窗口）。
    private var isWritingFormat: Bool {
        settingWrites.contains { $0.coalesceKey == "format" }
    }

    /// 清除本地规格覆盖，让显示跟随相机回读。
    private func releaseSelectedFormatOverride(for mode: ConsoleCaptureMode? = nil) {
        let bank = mode ?? shootingMode.map(ConsoleCaptureMode.init)
        guard let bank, var selection = selectedParameters[bank], selection.format != nil else { return }
        selection.format = nil
        if selection.hasValues {
            selectedParameters[bank] = selection
        } else {
            selectedParameters[bank] = nil
        }
    }

    private func ensureSelectedParameters(in mode: LunaShootingMode, through target: LunaCameraSession) async throws {
        guard let selection = selectedParameters[ConsoleCaptureMode(mode)], selection.hasValues else { return }
        if let reportedParameters, selection.isConfirmed(by: reportedParameters) { return }
        // 拍照前补参仍走逐项写入（与手动同确认逻辑），但在当前会话内 await，不另开 UI 队列。
        let result = try await commands(through: target).restore(selection)
        try validate(target)
        acceptReported(result)
    }

    private func enqueueParameters(
        _ changes: ConsoleParameters, title: String, coalesceKey: String? = nil, success: String? = nil,
        write: @escaping @MainActor (ConsoleCameraCommands, _ isCurrent: @escaping () -> Bool) async throws -> ConsoleParameters
    ) {
        select(changes)
        enqueueSetting(title, coalesceKey: coalesceKey) { controller, target, isCurrent in
            try await controller.applyMode(changes.mode.native, through: target)
            guard isCurrent() else { throw CancellationError() }
            let result = try await write(controller.commands(through: target), isCurrent)
            try controller.validate(target)
            guard isCurrent() else { throw CancellationError() }
            controller.acceptReported(result)
            if let success { controller.showNotice(success) }
        }
    }

    private func enqueueSetting(
        _ title: String, requiresIdle: Bool = true,
        zoomMode: LunaShootingMode? = nil, isZoomPreview: Bool = false,
        coalesceKey: String? = nil,
        write: @escaping @MainActor (CameraController, LunaCameraSession, _ isCurrent: @escaping () -> Bool) async throws -> Void
    ) {
        // 新意图清掉上次硬失败冻队状态，允许继续串行下发。
        settingsError = nil
        let generation: Int
        if let coalesceKey {
            let next = (settingEpoch[coalesceKey] ?? 0) + 1
            settingEpoch[coalesceKey] = next
            generation = next
            // 去掉待发中的同 key；在飞项靠 generation / isCurrent 静默取消。
            let keepInFlight = settingTask != nil ? 1 : 0
            let head = Array(settingWrites.prefix(keepInFlight))
            let tail = settingWrites.dropFirst(keepInFlight).filter { write in
                if let zoomMode { return write.zoomMode != zoomMode }
                return write.coalesceKey != coalesceKey
            }
            settingWrites = head + Array(tail)
        } else {
            generation = 0
        }
        settingWrites.append(SettingWrite(
            id: UUID(), title: title, requiresIdle: requiresIdle, zoomMode: zoomMode,
            isZoomPreview: isZoomPreview, coalesceKey: coalesceKey, generation: generation,
            attempts: 0, apply: write))
        startSettingWrites()
    }

    private func canSend(_ write: SettingWrite) -> Bool {
        canWriteSettings && !restartingPreview && !processingCapture && (!write.requiresIdle || canEditShootingSettings)
    }

    /// 瞬时错误（忙/回读未稳）自动重试；硬失败只丢掉当前项，其它 key 继续。
    private func isRetryableSettingError(_ error: Error) -> Bool {
        switch error {
        case ControlError.cameraBusy, ControlError.readbackMismatch: true
        default: false
        }
    }

    private func isSuperseded(_ write: SettingWrite) -> Bool {
        guard let key = write.coalesceKey else { return false }
        return settingEpoch[key] != write.generation
    }

    private func startSettingWrites() {
        guard settingTask == nil, let target = session,
              let first = settingWrites.first, canSend(first) else { return }
        releaseGimbal()
        syncingSettings = true
        settingTask = Task { [weak self] in
            guard let self, session === target else { return }
            defer {
                if session === target {
                    settingTask = nil
                    syncingSettings = false
                    scheduleParameterRead()
                }
            }
            while let write = settingWrites.first, canSend(write) {
                let writeID = write.id
                let isCurrent = { [weak self] in
                    guard let self, self.settingWrites.contains(where: { $0.id == writeID }) else { return false }
                    return !self.isSuperseded(write)
                }
                do {
                    if isSuperseded(write) { throw CancellationError() }
                    try await write.apply(self, target, isCurrent)
                    try Task.checkCancellation()
                    try validate(target)
                    if settingWrites.first?.id == writeID { settingWrites.removeFirst() }
                } catch is CancellationError {
                    if settingWrites.first?.id == writeID { settingWrites.removeFirst() }
                    continue
                } catch {
                    guard !Task.isCancelled, session === target else { return }
                    if settingWrites.first?.id != writeID { continue }
                    if write.isZoomPreview || isSuperseded(write) {
                        AppLog.error(error, context: "console.settings.stale")
                        settingWrites.removeFirst()
                        continue
                    }
                    if isRetryableSettingError(error), write.attempts < ConsoleCommandPreferences.retryLimit {
                        settingWrites[0].attempts += 1
                        let delay = 300 * settingWrites[0].attempts
                        AppLog.error(error, context: "console.settings.retry")
                        do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                        continue
                    }
                    AppLog.error(error, context: "console.settings.sync")
                    // 硬失败：提示后丢弃本地覆盖，改用机身当前配置。
                    abandonToCameraConfiguration(
                        message: "\(write.title) · \(error.localizedDescription)")
                }
            }
        }
    }

    func retrySettings() {
        guard canRetrySettings, settingsError != nil else { return }
        resyncSelectedSettings()
    }

    func useCameraSettings() {
        guard settingsError != nil, canUseCameraSettings else { return }
        abandonToCameraConfiguration(message: nil)
    }

    /// 丢掉本地改参意图，提示后以相机回读为准。
    private func abandonToCameraConfiguration(message: String?) {
        if let message {
            showNotice(message, isError: true)
        }
        clearSettingSelections()
        guard connected, let target = session else { return }
        let token = attempt
        Task { [weak self] in
            guard let self, attempt == token, session === target else { return }
            await backend.refreshShootingMode()
            guard attempt == token, session === target else { return }
            await backend.refreshSettings()
            guard attempt == token else { return }
            cancelParameterRead()
            invalidateLapseRead()
            scheduleParameterRead()
        }
    }

    private func clearSettingSelections() {
        settingWrites.removeAll()
        settingEpoch.removeAll()
        settingsError = nil
        selectedMode = nil
        selectedParameters.removeAll()
        selectedGimbalMode = nil
    }

    /// 重连或重试只重放最新意图，避免先回写已被用户替换的旧值。
    private func resyncSelectedSettings() {
        settingWrites.removeAll()
        settingEpoch.removeAll()
        settingsError = nil
        let mode = selectedMode
        let gimbal = selectedGimbalMode
        let activeBank = mode.map { ConsoleCaptureMode($0) }
        let banks = ConsoleCaptureMode.allCases.filter { bank in activeBank != bank } + (activeBank.map { [$0] } ?? [])
        let selections = banks.compactMap { selectedParameters[$0] }.filter(\.hasValues)
        guard mode != nil || gimbal != nil || !selections.isEmpty else { return }

        if let mode {
            enqueueSetting(String(localized: "console.error.mode"), coalesceKey: "mode") { controller, target, isCurrent in
                try await controller.applyMode(mode, through: target)
                guard isCurrent() else { throw CancellationError() }
            }
        }
        for selection in selections {
            enqueueManualParameterWrites(selection, title: String(localized: "console.error.setting"))
        }
        if let mode, reportedMode != mode {
            enqueueSetting(String(localized: "console.error.mode"), coalesceKey: "mode.return") { controller, target, isCurrent in
                try await controller.applyMode(mode, through: target)
                guard isCurrent() else { throw CancellationError() }
            }
        }
        if let gimbal {
            enqueueSetting(String(localized: "console.error.setting"), coalesceKey: "gimbalMode") { controller, target, isCurrent in
                try await controller.writeGimbalMode(gimbal, through: target)
                guard isCurrent() else { throw CancellationError() }
            }
        }
    }

    private func commands(through target: LunaCameraSession) throws -> ConsoleCameraCommands {
        guard let cameraProfile else { throw ControlError.settingUnavailable }
        // 确认期只校验会话/模式；写前空闲由 checkIdle / requireCameraIdle 负责。
        return ConsoleCameraCommands(session: target, profile: cameraProfile, firmware: firmware,
                              checkIdle: { try await self.requireCameraIdle(target) },
                              lastReportedLivePhoto: { self.reportedParameters?.livePhoto }) { mode in
            try self.validate(target)
            guard self.reportedMode == mode, self.backend.functionMode == mode.functionMode.rawValue else {
                throw ControlError.modeChanged
            }
        }
    }

    func saveGimbalPosition() {
        guard canRememberGimbal, let cameraID = selectedCamera?.id else { return }
        perform(String(localized: "console.error.gimbalSave")) { target in
            let angles = try await self.gimbalCommands(through: target).readPosition(cameraID: cameraID)
            // 角度来自机身回读。翻转只在本会话确认过朝向时写入，避免重连后的默认值盖掉真实方向。
            guard let position = ConsoleGimbalPosition(cameraID: cameraID, yaw: angles.yaw, pitch: angles.pitch,
                                                       isFlipped: self.gimbalIsFlipped) else {
                throw ControlError.gimbalPositionUnavailable
            }
            var next = self.parameterSaveState
            next.lastPosition = position
            try await self.saveParameterSaveState(next, notice: String(localized: "console.notice.gimbalSaved"))
        }
    }

    /// 转到这台相机记忆的角度。点击时先停掉正在进行的主体追踪，避免追踪把云台拉离记忆点。
    func restoreGimbalPosition() {
        guard !continuousShooting, canRememberGimbal, canControl, session != nil, let saved = savedGimbalForCamera,
              let position = ConsoleGimbalPosition(cameraID: saved.cameraID, yaw: saved.yaw, pitch: saved.pitch,
                                                   isFlipped: saved.isFlipped) else { return }
        let reanchorEquatorial = equatorialTracking
        if reanchorEquatorial { equatorialExternalMoveInProgress = true }
        perform(String(localized: "console.error.gimbalRestore")) { target in
            defer {
                if reanchorEquatorial { self.equatorialExternalMoveInProgress = false }
            }
            // 追踪还占着云台时直接转角会被拒绝；先等取消完成，再归位。
            try await self.stopSubjectTracking(through: target)
            var commands = self.gimbalCommands(through: target)
            commands.atAxisLimit = { self.gimbalWasAtLimit }
            let outcome: Result<ConsoleGimbalRestoreResult, Error>
            do {
                outcome = .success(try await commands.restore(position, currentFlip: self.gimbalIsFlipped))
            } catch {
                outcome = .failure(error)
            }
            // 命令进行中收到的休眠通知不会触发自动唤醒，定位结束时补上，否则摇杆会一直禁用。
            if self.gimbalSleeping { try? await self.wakeGimbalSequence(target) }
            switch try outcome.get() {
            case .flipMismatch:
                self.showNotice(String(localized: "console.notice.gimbalFlipMismatch"))
            case .arrived:
                self.showNotice(String(localized: "console.notice.gimbalRestored"))
            case .axisLimit:
                // 相机没发限位通知、靠停转判断出来时，这里是唯一的提示。
                self.showNotice(String(localized: "console.notice.gimbalLimit"))
            }
        }
    }

    // MARK: - 相机相册的独占入口

    /// 浏览相册期间保留相机会话，控制台操作让位。
    func acquireAlbumControl(_ owner: UUID) throws -> AlbumLink {
        guard connected, selectedCamera != nil, let session else { throw CameraAlbumError.disconnected }
        guard albumControlOwner == owner || (canControl && !restartingPreview && !motion.isHeld) else {
            throw CameraAlbumError.busy
        }
        albumControlOwner = owner
        return AlbumLink(generation: attempt, host: backend.cameraHost, session: session)
    }

    func albumLinkIsCurrent(_ link: AlbumLink, owner: UUID) -> Bool {
        connected && albumControlOwner == owner && attempt == link.generation && session === link.session
    }

    func releaseAlbumControl(_ owner: UUID) {
        if albumControlOwner == owner { albumControlOwner = nil }
    }

    func notePhotoAddDenied() { photoAddDenied = true }
    func clearPhotoAddDenied() { photoAddDenied = false }

    /// 有追踪时先发取消，并等到相机关掉追踪后再返回。本地提前清掉会和后续转角抢命令。
    private func stopSubjectTracking(through target: LunaCameraSession) async throws {
        guard tracking.active else { return }
        _ = try await target.control(LunaProtocol.cancelTrackingRequest, timeout: .seconds(3))
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while tracking.active {
            if clock.now >= deadline { throw ControlError.gimbalPosition }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private func gimbalCommands(through target: LunaCameraSession) -> ConsoleGimbalCommands {
        ConsoleGimbalCommands(session: target, checkIdle: { try await self.requireCameraIdle(target) }) {
            try self.validate(target)
            guard !self.gimbalSleeping, self.capture?.isSettledIdle == true, !self.recording else {
                throw ControlError.gimbalPosition
            }
        }
    }

    private func requireCameraIdle(_ target: LunaCameraSession) async throws {
        try validate(target)
        let reply = try await target.control(LunaProtocol.captureStatusRequest, timeout: .seconds(3))
        try validate(target)
        let status = try LunaCaptureStatus(captureStatusResponse: reply)
        guard !reply.isEmpty, status.isSettledIdle, !recording else { throw ControlError.cameraBusy }
    }

    /// 跟随设置切换参数保存的本地 / iCloud 目录并重新载入。
    func configureParameterSavesICloud(_ enabled: Bool) {
        parameterSaveStore.configureICloud(enabled)
        adoptParameterSaveState(Self.loadParameterSaveState(from: parameterSaveStore))
    }

    /// 从「文件」目录重扫参数保存（复制进来的 JSON 会追加到列表末尾）。
    func reloadParameterSaves() {
        adoptParameterSaveState(Self.loadParameterSaveState(from: parameterSaveStore))
    }

    private func saveParameterSaveState(_ next: ParameterSaveState, notice text: String) async throws {
        try await persistParameterSaveState(next)
        showNotice(text)
    }

    /// 落盘后重载，保证展示名与 JSON 文件名一致。协调文件不在主线程上等待。
    private func persistParameterSaveState(_ next: ParameterSaveState) async throws {
        let store = parameterSaveStore
        let loaded = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ParameterSaveState, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try store.save(next)
                    continuation.resume(returning: try store.load())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        parameterSaveState = loaded
    }

    /// 用磁盘上的记忆覆盖内存态，并同步连拍相关偏好。
    private func adoptParameterSaveState(_ loaded: ParameterSaveState) {
        parameterSaveState = loaded
        if let interval = loaded.continuousInterval {
            continuousInterval = interval
        }
        continuousGimbalReturn = loaded.continuousGimbalReturn
        if let reportedMode {
            restoreContinuousPreference(for: reportedMode)
        }
    }

    private static func loadParameterSaveState(from store: ParameterSaveStore) -> ParameterSaveState {
        do { return try store.load() }
        catch {
            AppLog.error(error, context: "console.parameterSaves.load")
            return ParameterSaveState()
        }
    }

    private func adoptGimbalSleep(_ sleeping: Bool) {
        gimbalSleeping = sleeping
        if sleeping {
            releaseGimbal()
            scheduleAutoWake()
        }
    }

    /// 云台轴限位：仅在刚顶到时弹一次轻提示。
    private func presentGimbalLimitIfNeeded(_ status: LunaGimbalStatus) {
        let atLimit = status.isAtAxisLimit
        defer { gimbalWasAtLimit = atLimit }
        guard atLimit, !gimbalWasAtLimit else { return }
        showNotice(String(localized: "console.notice.gimbalLimit"))
    }

    // MARK: - 云台睡眠唤醒

    /// 官方做法：进入拍摄视图发 cmd 118 {1:5} 唤醒云台。休眠时控制台提供手动唤醒。
    func wakeGimbal() {
        guard supportsGimbal, connected, gimbalSleeping else { return }
        perform(String(localized: "console.error.wake")) { target in
            try await self.wakeGimbalSequence(target)
            self.showNotice(String(localized: "console.notice.gimbalAwake"))
        }
    }

    /// 拍摄视图内收到休眠通知时自动唤醒，相册操作期间不打断。
    private func scheduleAutoWake() {
        guard supportsGimbal, connected, albumControlOwner == nil, !busy, !trajectoryActive,
              !equatorialTracking, !equatorialStarting, !processingCapture, autoWakeTask == nil else { return }
        let token = attempt
        autoWakeTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            guard let self, attempt == token else { return }
            autoWakeTask = nil
            guard connected, gimbalSleeping, albumControlOwner == nil, !busy, !processingCapture else { return }
            perform(String(localized: "console.error.wake")) { target in
                try await self.wakeGimbalSequence(target)
            }
        }
    }

    private func wakeGimbalSequence(_ target: LunaCameraSession) async throws {
        for _ in 0..<6 {
            _ = try await target.control(
                LunaProtocol.setAccessCameraFileState(LunaProtocol.shootingViewAccessState), timeout: .seconds(2))
            try validate(target)
            try await Task.sleep(for: .milliseconds(200))
            await backend.refreshSettings()
            try validate(target)
            if !gimbalSleeping { return }
        }
        throw ControlError.gimbalAsleep
    }

    /// 记下连续拍摄开关和间隔，不弹出保存提示。
    private func rememberContinuousPreference() {
        var next = parameterSaveState
        next.continuousPhoto = continuousPhoto
        next.continuousInterval = continuousInterval
        next.continuousGimbalReturn = continuousGimbalReturn
        guard next != parameterSaveState else { return }
        Task {
            do { try await self.persistParameterSaveState(next) }
            catch { AppLog.error(error, context: "console.parameterSaves.continuous") }
        }
    }

    private func adoptMode(_ mode: LunaShootingMode) {
        guard reportedMode != mode else { return }
        let hadTimeShiftSpeedControl = showsTimeShiftSpeedControl
        cancelParameterRead()
        subjectTracking.clear()
        reportedMode = mode
        if hadTimeShiftSpeedControl != showsTimeShiftSpeedControl { refreshTimeShiftSpeed() }
        invalidateLapseRead()
        restoreContinuousPreference(for: mode)
        if connected {
            pictureStalled = false
            previewDeadline = .now.addingTimeInterval(8)
            scheduleParameterRead()
        }
    }

    /// 相机读到照片模式，且上次开着连续拍摄时，回到 App 侧连续拍摄。已选其它模式时不改。
    private func restoreContinuousPreference(for mode: LunaShootingMode) {
        guard mode == .photo, parameterSaveState.continuousPhoto, selectedMode == nil || selectedMode == .photo else { return }
        continuousPhoto = true
        if let interval = parameterSaveState.continuousInterval {
            continuousInterval = interval
        }
    }

    func retryPhotoFormat() { scheduleParameterRead() }

    func retryLapseSettings() { scheduleParameterRead() }

    private func invalidateLapseRead() {
        guard let mode = reportedMode else { return }
        for control in ConsoleLapseControl.available(in: mode) {
            reportedBanks[ConsoleCaptureMode(mode)]?[keyPath: control.field] = nil
        }
    }

    private func cancelParameterRead() {
        parameterReadTask?.cancel()
        parameterReadTask = nil
        parameterReadID = nil
        readingPhotoFormat = false
    }

    /// 补读常规刷新未包含的照片与延时选项。
    private func scheduleParameterRead() {
        guard connected, let cameraProfile, let mode = reportedMode, parameterReadTask == nil else { return }
        let lapseControls = ConsoleLapseControl.available(in: mode)
        func needsLapseRead() -> Bool {
            lapseControls.contains { reportedParameters?[keyPath: $0.field] == nil }
        }
        let readsPhoto = mode == .photo && (
            (cameraProfile.rawPhoto && reportedParameters?.rawCapture == nil)
            || (!cameraProfile.livePhotoFormatIDs.isEmpty && reportedParameters?.livePhoto == nil)
        )
        guard readsPhoto || needsLapseRead() else { return }
        let id = UUID()
        parameterReadID = id
        readingPhotoFormat = readsPhoto
        parameterReadTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.parameterReadID == id {
                    self.parameterReadID = nil
                    self.parameterReadTask = nil
                    self.readingPhotoFormat = false
                }
            }
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(10))
            var lastError: Error?
            while clock.now < deadline {
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                guard parameterReadID == id, connected, reportedMode == mode else { return }
                let needsRAW = readsPhoto && cameraProfile.rawPhoto && reportedParameters?.rawCapture == nil
                let needsLive = readsPhoto && !cameraProfile.livePhotoFormatIDs.isEmpty && reportedParameters?.livePhoto == nil
                if !needsRAW && !needsLive && !needsLapseRead() { return }
                guard albumControlOwner == nil, !busy, !syncingSettings, !restartingPreview,
                      let target = session, target.admitsControl else { continue }
                let commands = ConsoleCameraCommands(session: target, profile: cameraProfile, checkIdle: {}) { mode in
                    try Task.checkCancellation()
                    try self.validate(target)
                    guard self.parameterReadID == id, self.reportedMode == mode,
                          self.backend.functionMode == mode.functionMode.rawValue else { throw CancellationError() }
                }
                do {
                    if !lapseControls.isEmpty {
                        let fresh = try await commands.readLapseSettings(in: mode)
                        guard parameterReadID == id, reportedMode == mode else { return }
                        if busy || syncingSettings || albumControlOwner != nil { continue }
                        acceptReported(fresh)
                        if needsLapseRead() { continue }
                        return
                    }
                    if needsRAW {
                        let fresh = try await commands.readPhotoFormat()
                        guard parameterReadID == id, reportedMode == .photo else { return }
                        if busy || syncingSettings || albumControlOwner != nil { continue }
                        acceptReported(fresh)
                    }
                    if needsLive, let enabled = try? await commands.readLivePhoto() {
                        guard parameterReadID == id, reportedMode == .photo else { return }
                        if !busy && !syncingSettings && albumControlOwner == nil && reportedParameters?.livePhoto == nil {
                            var changes = ConsoleParameters(mode: .photo)
                            changes.livePhoto = enabled
                            acceptReported(changes)
                        }
                    }
                    return
                } catch is CancellationError {
                    return
                } catch {
                    lastError = error
                }
            }
            if let lastError { AppLog.error(lastError, context: "console.parameters.read") }
        }
    }

    private func receive(_ event: CameraBackendEvent) {
        switch event {
        case .discovered(let camera):
            guard phase == .scanning else { return }
            if let index = cameras.firstIndex(where: { $0.id == camera.id }) {
                if cameras[index] != camera { cameras[index] = camera }
            } else {
                cameras.append(camera)
            }
        case .phase(let phase):
            // Backend 在断线前会发 idle；已直播时忽略回退到连接过程态，避免已连接/连接中反复跳。
            if phase == .idle {
                break
            } else if self.phase == .streaming, !reconnecting, phase != .streaming {
                break
            } else {
                self.phase = phase
            }
            if phase == .streaming {
                privacy.stop()
                previewDeadline = .now.addingTimeInterval(8)
                // 首连/重连时 adoptMode 可能早于 streaming，这里再确保补一次完整回读。
                scheduleParameterRead()
            }
        case .information(let info):
            guard let selectedCamera, let profile = ConsoleCameraProfile.matching(info.model) else { return }
            if let cameraProfile, cameraProfile.id != profile.id {
                clearSettingSelections()
                reportedBanks.removeAll()
                professionalPresetBanks.removeAll()
            }
            cameraProfile = profile
            session?.configureLens(zoomDomain: profile.zoomDomain)
            session?.configureWhiteBalance(range: profile.whiteBalance.range)
            self.selectedCamera = MonitorCamera(id: selectedCamera.id, name: selectedCamera.name, model: profile.displayName,
                                                capabilities: selectedCamera.capabilities)
            firmware = info.firmware
        case .videoAccessUnit(let data, _):
            guard selectedCamera != nil, !pictureInPicture.isPaused else { return }
            if preview.decode(accessUnit: [UInt8](data)), !pictureReady {
                pictureReady = true
                pictureStalled = false
            }
        case .disconnected(let reason):
            // 重连期间的再次断开由重试循环处理，避免互相打断。
            if reconnecting { return }
            let wasStreaming = phase == .streaming
            let camera = selectedCamera
            teardown(preserveContinuous: wasStreaming && camera != nil)
            if wasStreaming, let camera {
                startReconnect(to: camera, reason: reason)
            } else {
                pictureInPicture.stop()
                selectedCamera = nil
                cameraProfile = nil
                showNotice(String(localized: "console.notice.disconnected \(reason)"), isError: true)
            }
        case .joinedWiFi, .note:
            break
        }
    }

    private func receive(_ notification: LunaNotification) {
        switch notification {
        case .liveStream(let format):
            let previous = streamFormat
            streamFormat = format
            streamPreviewSize = CGSize(width: CGFloat(format.width), height: CGFloat(format.height))
            // 图传横竖变化：相机已进入/退出竖拍，释放本地规格覆盖并回读录像规格。
            let isPortrait = format.height > format.width
            if let previous, (previous.height > previous.width) != isPortrait {
                releaseSelectedFormatOverride()
                preview.noteCompressedDiscontinuity()
                let token = attempt
                Task { [weak self] in
                    guard let self, attempt == token else { return }
                    await backend.refreshSettings()
                }
            }
        case .tracking(let state, _, _):
            subjectTracking.ingest(trackingState: state)
        case .livePhoto(let errorCode, let state):
            guard reportedMode == .photo, errorCode == 0, let enabled = ConsoleLivePhoto.enabled(mode: state) else { return }
            var changes = ConsoleParameters(mode: .photo)
            changes.livePhoto = enabled
            acceptReported(changes)
        case .gimbalStatus(let status):
            adoptGimbalSleep(status.sleep)
            presentGimbalLimitIfNeeded(status)
        case .screenBattery(let battery):
            if selectedCamera != nil { updateScreenBattery(battery) }
        case .unknown(code: 8309, body: let body):
            if selectedCamera != nil, let state = try? ProtoMessage(body).unsigned(1) {
                updateScreenConnection(state)
            }
        case .captureStopped(let errorCode, let uri):
            guard pendingPhoto != nil else { break }
            if let uri, !uri.isEmpty {
                photoCompletion = true
            } else if errorCode != 0 {
                photoCompletion = false
            }
        default:
            break
        }
    }

    private func updateScreenBattery(_ battery: LunaBattery) {
        guard !screenDisconnected else { return }
        screenBattery = battery.percent <= 100 ? Double(battery.percent) / 100 : nil
        screenCharging = battery.isCharging
    }

    private func updateScreenConnection(_ state: UInt64) {
        // 1–3 包含装上、拆卸中和仍联网的拆卸状态。4 才是屏幕断开。
        guard (1...4).contains(state) else { return }
        screenDisconnected = state == 4
        if screenDisconnected {
            screenBattery = nil
            screenCharging = false
        }
    }

    private func watchPreview(_ token: UUID) {
        previewWatch = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, attempt == token, connected else { return }
                if busy || syncingSettings || processingCapture || previewCommandID != nil
                    || albumControlOwner != nil || pictureInPicture.isPaused {
                    previewDeadline = .now.addingTimeInterval(8)
                    previewStallBegan = nil
                    previewStableSince = nil
                    if pictureStalled { pictureStalled = false }
                    continue
                }
                guard !restartingPreview, Date.now >= previewDeadline else { continue }
                let now = Date.now
                let stalled = preview.lastSourceFrameAt.map { now.timeIntervalSince($0) > 4 } ?? true
                if stalled != pictureStalled { pictureStalled = stalled }
                if stalled { requestKeyframe(minimumInterval: 4) }
                updatePreviewQuality(stalled: stalled, at: now)
            }
        }
    }

    private func updatePreviewQuality(stalled: Bool, at now: Date) {
        if stalled {
            previewStableSince = nil
            if previewStallBegan == nil { previewStallBegan = now }
            guard let previewStallBegan, now.timeIntervalSince(previewStallBegan) >= 3 else { return }
            if reducedPreviewResolution != nil {
                // The alternate stream may be accepted without a picture on some firmware.
                restartPreview(resolution: nil, automatic: true)
            } else if now >= nextPreviewQualityTrial, let alternate = alternatePreviewResolution {
                restartPreview(resolution: alternate, automatic: true)
            }
        } else {
            previewStallBegan = nil
            if previewStableSince == nil { previewStableSince = now }
            if reducedPreviewResolution != nil && max(previewSize.width, previewSize.height) > 640 {
                // Some firmware acknowledges the preference but keeps its negotiated raster.
                reducedPreviewResolution = nil
            }
            if reducedPreviewResolution != nil, now >= nextPreviewQualityTrial,
               let previewStableSince, now.timeIntervalSince(previewStableSince) >= 30 {
                restartPreview(resolution: nil, automatic: true)
            }
        }
    }

    private var alternatePreviewResolution: UInt64? {
        let width = previewSize.width > 0 ? Double(previewSize.width) : Double(streamFormat?.width ?? 0)
        let height = previewSize.height > 0 ? Double(previewSize.height) : Double(streamFormat?.height ?? 0)
        guard min(width, height) > 0, max(width, height) > 640 else { return nil }
        let aspect = width / height
        let candidates: [UInt64] = [75, 76, 77, 78, 79]
        return candidates.compactMap { LunaVideoResolution(rawValue: $0) }.first {
            abs(aspect - Double($0.width) / Double($0.height)) < 0.03
        }?.rawValue
    }

    private func resumePictureInPictureFeed() {
        guard connected else { return }
        preview.noteCompressedDiscontinuity()
        previewDeadline = .now.addingTimeInterval(8)
        requestKeyframe(minimumInterval: 0)
    }

    private func requestKeyframe(minimumInterval: TimeInterval = 1) {
        guard connected, !busy, !syncingSettings, !processingCapture, albumControlOwner == nil,
              Date.now.timeIntervalSince(lastKeyframeRequest) >= minimumInterval else { return }
        lastKeyframeRequest = .now
        let token = attempt
        Task { [weak self] in
            guard let self, attempt == token else { return }
            await backend.requestKeyframe()
        }
    }

    private func applyMode(_ mode: LunaShootingMode, through target: LunaCameraSession) async throws {
        guard cameraProfile?.captureModes.contains(ConsoleCaptureMode(mode)) == true else {
            throw ControlError.settingUnavailable
        }
        if reportedMode == mode, backend.functionMode == mode.functionMode.rawValue { return }
        guard !recording else { throw ControlError.modeChanged }
        _ = try await target.control(mode.request())
        try validate(target)
        await backend.refreshShootingMode()
        try validate(target)
        for _ in 0..<10 {
            if reportedMode == mode, backend.functionMode == mode.functionMode.rawValue { break }
            try await Task.sleep(for: .milliseconds(200))
            try validate(target)
        }
        guard reportedMode == mode, backend.functionMode == mode.functionMode.rawValue else { throw ControlError.readbackMismatch }
        await backend.refreshSettings()
        try validate(target)
    }

    private func submit(_ intent: CameraCommandIntent, through target: LunaCameraSession,
                        waitForObservation: Bool = true) async throws {
        let command = CameraCommand(intent, preconditions: CommandPreconditions(target.current))
        let receipt = await target.submit(command)
        try validate(target)
        if !waitForObservation, receipt.stage == .awaitingObservation { return }
        let result: CommandReceipt
        if receipt.isFinished {
            result = receipt
        } else if let outcome = await target.outcome(of: command.operation) {
            result = outcome
        } else {
            throw ControlError.readbackMismatch
        }
        try validate(target)
        switch result.stage {
        case .confirmed, .accepted: return
        case .rejected(.outOfDomain), .rejected(.unsupported), .rejected(.unavailable):
            throw ControlError.settingUnavailable
        case .rejected(.cameraRefused): throw ControlError.cameraRefused
        default: throw ControlError.readbackMismatch
        }
    }

    private func validate(_ target: LunaCameraSession) throws {
        guard session === target, connected else { throw CancellationError() }
    }

    /// 相册删除占用命令提示，文案是「正在删除媒体」。
    func setDeletingMedia(_ active: Bool) {
        deletingMedia = active
    }

    /// 更新相册传输进度。total 为 0 表示本次传输结束。
    /// fraction 是当前文件的下载比例；计数变化立刻推送，比例变化做节流。
    func setTransferProgress(completed: Int, total: Int, name: String? = nil, fraction: Double? = nil) {
        let active = total > 0
        let nextName = active ? name : nil
        let nextFraction = active ? fraction.map { min(1, max(0, $0)) } : nil
        let structuralChange = transferringMedia != active
            || transferCompleted != completed
            || transferTotal != total
            || transferName != nextName
        if active, transferResult != nil {
            transferResultTask?.cancel()
            transferResult = nil
            transferFailed = nil
        }
        transferringMedia = active
        transferCompleted = completed
        transferTotal = total
        transferName = nextName
        transferFraction = nextFraction
        guard structuralChange || shouldPushFraction(nextFraction) else { return }
        activityPushedFraction = nextFraction
        activityFractionPushedAt = .now
        onActivityRelevantChange?()
    }

    /// 比例跨过约 2%，或距上次推送已过一会儿，才刷新实时活动。
    private func shouldPushFraction(_ fraction: Double?) -> Bool {
        if fraction == nil { return activityPushedFraction != nil }
        if fraction == 0 || fraction == 1 { return activityPushedFraction != fraction }
        guard let pushed = activityPushedFraction else { return true }
        let moved = abs((fraction ?? 0) - pushed) >= 0.02
        let due = activityFractionPushedAt.map { ContinuousClock.now - $0 >= .milliseconds(600) } ?? true
        return moved && due
    }

    /// 结束进行中的传输。已经在展示的完成提示保留，直到它自己超时。
    func clearTransferProgress() {
        guard transferringMedia else { return }
        transferResultTask?.cancel()
        transferResult = nil
        transferFailed = nil
        setTransferProgress(completed: 0, total: 0, name: nil, fraction: nil)
    }

    /// 传输结束后单独提示结果，几秒后收回，恢复成已连接。
    func finishTransfer(saved: Int, failed: Int, denied: Bool) {
        transferResultTask?.cancel()
        transferringMedia = false
        transferFraction = nil
        transferName = nil
        transferCompleted = saved
        transferTotal = saved + failed
        transferFailed = failed
        if denied {
            transferResult = .denied
        } else if failed > 0 {
            transferResult = .partial
        } else if saved > 0 {
            transferResult = .saved
        } else {
            transferResult = nil
        }
        activityPushedFraction = nil
        activityFractionPushedAt = nil
        onActivityRelevantChange?()
        guard transferResult != nil else { return }
        transferResultTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            self?.dismissTransferResult()
        }
    }

    /// 收起传输完成提示。
    private func dismissTransferResult() {
        guard transferResult != nil else { return }
        transferResult = nil
        transferFailed = nil
        transferCompleted = 0
        transferTotal = 0
        onActivityRelevantChange?()
    }

    /// `reportsError` 为假时只记日志，不弹失败提示，也不因此结束调用方的循环。
    private func perform(
        _ title: String, presentation: CommandPresentation = .processing, reportsError: Bool = true,
        action: @escaping @MainActor (LunaCameraSession) async throws -> Void
    ) {
        guard canControl, let target = session else { return }
        releaseGimbal()
        busy = true
        if presentation == .shutter { shutterCommand = true }
        dismissTransientFeedback()
        Task { [weak self] in
            guard let self, session === target else { return }
            defer {
                if session === target {
                    busy = false
                    shutterCommand = false
                    if queuedShutterPresses > 0 {
                        queuedShutterPresses -= 1
                        takePhoto()
                    }
                    if !busy { startSettingWrites() }
                }
            }
            do {
                try await action(target)
            } catch is CancellationError {
                return
            } catch {
                guard session === target else { return }
                if reportsError {
                    report(title, error: error)
                } else {
                    AppLog.error(error, context: "console.continuous")
                }
            }
        }
    }

    private func report(_ title: String, error: Error) {
        AppLog.error(error, context: "console.control")
        showNotice("\(title) · \(error.localizedDescription)", isError: true)
    }
}

extension LunaCaptureStatus {
    var isSettledIdle: Bool { isIdle && !isProcessingCapture }

    var isProcessingCapture: Bool {
        // 2 写卡、5 启动录制、13 全景合成。稳定录像仍应监测预览。
        submode == 2 || submode == 5 || submode == 13 || (!isIdle && !isRecording)
    }
}

enum ControlError: LocalizedError {
    case cameraBusy, captureFailed, readbackMismatch, settingUnavailable, cameraRefused, gimbalPosition,
         gimbalPositionUnavailable, gimbalFlipState, modeChanged, gimbalAsleep

    var errorDescription: String? {
        switch self {
        case .cameraBusy: String(localized: "console.error.busy")
        case .captureFailed: String(localized: "console.error.capture")
        case .readbackMismatch: String(localized: "console.error.readback")
        case .settingUnavailable: String(localized: "console.error.unsupported")
        case .cameraRefused: String(localized: "console.error.refused")
        case .gimbalPosition: String(localized: "console.error.gimbalPosition")
        case .gimbalPositionUnavailable: String(localized: "console.error.gimbalPositionUnavailable")
        case .gimbalFlipState: String(localized: "console.error.gimbalFlipState")
        case .modeChanged: String(localized: "console.error.modeChanged")
        case .gimbalAsleep: String(localized: "console.error.gimbalAsleep")
        }
    }
}

struct TrajectoryProgress: Equatable {
    enum Phase: Equatable {
        case movingToStart
        case previewing(pointIndex: Int)
        case recording(segmentIndex: Int, segmentProgress: Double, elapsed: TimeInterval, total: TimeInterval)
        case stopping
    }

    let phase: Phase
}

extension CameraController {
    var canPrepareTrajectory: Bool {
        canChangeMode && !continuousShooting && !trajectoryActive && !equatorialTracking && !equatorialStarting
            && cameraProfile?.captureModes.contains(.timelapse) == true
    }

    var canControlTrajectory: Bool {
        canRememberGimbal && !continuousShooting && !trajectoryActive && !equatorialTracking && !equatorialStarting
    }

    var timelapseFramesPerSecond: Double {
        guard let code = parameters?.format,
              let video = cameraProfile?.videoFormat(code) ?? LunaVideoResolution(rawValue: code),
              video.framesPerSecond > 0 else { return 30 }
        return video.framesPerSecond
    }

    func readTrajectoryPoint() async throws -> ConsoleGimbalPosition {
        guard canControlTrajectory, let cameraID = selectedCamera?.id else { throw ControlError.gimbalPosition }
        return try await withTrajectoryControl { target in
            try await stopSubjectTracking(through: target)
            let angles = try await gimbalCommands(through: target).readPosition(cameraID: cameraID)
            guard let position = ConsoleGimbalPosition(cameraID: cameraID, yaw: angles.yaw, pitch: angles.pitch) else {
                throw ControlError.gimbalPositionUnavailable
            }
            return position
        }
    }

    func goToTrajectoryPoint(_ position: ConsoleGimbalPosition) async throws {
        guard canControlTrajectory else { throw ControlError.gimbalPosition }
        try await withTrajectoryControl { target in
            try await stopSubjectTracking(through: target)
            try await moveToTrajectoryPosition(position, through: target, precise: false)
        }
    }

    func runTrajectory(
        _ plan: TrajectoryPlan, preview: Bool, shouldStop: () -> Bool,
        progress: (TrajectoryProgress) -> Void
    ) async throws {
        guard canControlTrajectory, preview || canPrepareTrajectory, plan.points.count >= 2,
              plan.totalSeconds > 0, plan.matches(cameraID: selectedCamera?.id),
              let target = session else {
            throw ControlError.settingUnavailable
        }

        releaseGimbal()
        trajectoryActive = true
        trajectoryRecording = !preview
        if !preview { onActivityRelevantChange?() }
        defer {
            if session === target {
                trajectoryActive = false
                if trajectoryRecording {
                    trajectoryRecording = false
                    onActivityRelevantChange?()
                }
                startSettingWrites()
            }
        }

        @MainActor func checkRunning() throws {
            if shouldStop() { throw CancellationError() }
            try validate(target)
            guard !reconnecting, !restartingPreview else { throw TrajectoryError.connectionLost }
        }

        do {
            try await stopSubjectTracking(through: target)
            try checkRunning()

            if preview {
                try await runTrajectoryPreview(plan, through: target, checkRunning: checkRunning, progress: progress)
            } else {
                try await runTrajectoryTimelapse(plan, through: target, checkRunning: checkRunning, progress: progress)
            }
        } catch is CancellationError where session !== target || !connected || reconnecting {
            throw TrajectoryError.connectionLost
        }
    }

    private func runTrajectoryPreview(
        _ plan: TrajectoryPlan, through target: LunaCameraSession,
        checkRunning: () throws -> Void,
        progress: (TrajectoryProgress) -> Void
    ) async throws {
        progress(.init(phase: .movingToStart))
        for (index, point) in plan.points.enumerated() {
            try checkRunning()
            progress(.init(phase: .previewing(pointIndex: index)))
            try await moveToTrajectoryPosition(point.position, through: target, precise: false)
            try checkRunning()
            if index + 1 < plan.points.count {
                let clock = ContinuousClock()
                let holdUntil = clock.now.advanced(by: .milliseconds(350))
                while clock.now < holdUntil {
                    try checkRunning()
                    try await clock.sleep(until: min(holdUntil, clock.now.advanced(by: .milliseconds(100))))
                }
            }
        }
    }

    private func runTrajectoryTimelapse(
        _ plan: TrajectoryPlan, through target: LunaCameraSession,
        checkRunning: () throws -> Void,
        progress: (TrajectoryProgress) -> Void
    ) async throws {
        guard let first = plan.points.first, let last = plan.points.last else {
            throw ControlError.settingUnavailable
        }

        try await prepareTrajectoryTimelapse(through: target, resetDuration: true)
        try checkRunning()

        progress(.init(phase: .movingToStart))
        try await moveToTrajectoryPosition(first.position, through: target, precise: true)
        try checkRunning()

        let localBackground = ConnectionBackgroundWindow()
        localBackground.begin(keepAlive: true)
        var recordingStarted = false

        defer { localBackground.end() }

        @MainActor func stopRecordingIfNeeded() async throws {
            guard recordingStarted, session === target, connected else { return }
            recordingStarted = false
            progress(.init(phase: .stopping))
            try await stopTrajectoryTimelapse(through: target)
        }

        do {
            // 在发出开录指令前即标记，避免开录在途点停止或超时后漏发停录。
            recordingStarted = true
            try await submit(.startRecording, through: target)
            adoptSnapshot(target.current)
            try checkRunning()

            let total = Double(plan.totalSeconds)
            let clock = ContinuousClock()
            let startedAt = clock.now
            var lastSentPosition: ConsoleGimbalPosition? = first.position
            var lastSentAt = startedAt
            var consecutiveFailures = 0
            var sawConfirmedRecording = target.current.recording.value == .recording
            var idleSince: ContinuousClock.Instant?

            @MainActor func verifyStillRecording(at now: ContinuousClock.Instant) throws {
                switch target.current.recording.value {
                case .recording:
                    sawConfirmedRecording = true
                    idleSince = nil
                case .idle:
                    guard sawConfirmedRecording else { return }
                    let began = idleSince ?? now
                    idleSince = began
                    if Self.seconds(since: began, to: now) >= 0.6 {
                        recordingStarted = false
                        throw TrajectoryError.recordingStopped
                    }
                case .transitioning, nil:
                    idleSince = nil
                case .error:
                    recordingStarted = false
                    throw ControlError.captureFailed
                }
            }

            progress(.init(phase: .recording(segmentIndex: 0, segmentProgress: 0, elapsed: 0, total: total)))

            while true {
                try checkRunning()
                guard !gimbalSleeping else { throw ControlError.gimbalAsleep }
                guard !gimbalWasAtLimit else { throw TrajectoryError.axisLimit }

                let now = clock.now
                try verifyStillRecording(at: now)

                let elapsed = Self.seconds(since: startedAt, to: now)
                let sample = try plan.sample(at: elapsed)
                progress(.init(phase: .recording(
                    segmentIndex: sample.segmentIndex,
                    segmentProgress: sample.segmentProgress,
                    elapsed: min(elapsed, total),
                    total: total
                )))

                let finished = elapsed >= total
                let targetPosition = finished ? last.position : sample.position
                let angleMoved = lastSentPosition.map { TrajectoryPlan.angularSeparation($0, targetPosition) } ?? .infinity
                let sinceLastSend = Self.seconds(since: lastSentAt, to: now)

                if finished || angleMoved >= 0.02 || sinceLastSend >= 1.0 {
                    let sent = await sendTrajectoryAngle(targetPosition, through: target, retries: finished ? 2 : 0)
                    if sent {
                        lastSentPosition = targetPosition
                        lastSentAt = clock.now
                        consecutiveFailures = 0
                    } else {
                        try checkRunning()
                        try verifyStillRecording(at: clock.now)
                        consecutiveFailures += 1
                        if finished || consecutiveFailures >= 5 {
                            throw ControlError.gimbalPosition
                        }
                    }
                }

                if finished {
                    // 留出收尾余量，让云台落稳到终点后再停止机内延时录制。
                    let settleUntil = clock.now.advanced(by: .milliseconds(350))
                    while clock.now < settleUntil {
                        try checkRunning()
                        try await clock.sleep(until: min(settleUntil, clock.now.advanced(by: .milliseconds(100))))
                    }
                    break
                }

                let remaining = max(0, total - Self.seconds(since: startedAt, to: clock.now))
                let slice = min(0.15, remaining)
                if slice > 0 {
                    try await clock.sleep(until: clock.now.advanced(by: .seconds(slice)))
                }
            }

            progress(.init(phase: .stopping))
            recordingStarted = false
            try await stopTrajectoryTimelapse(through: target)
        } catch {
            do {
                try await stopRecordingIfNeeded()
            } catch {
                // 用户点停止但相机仍未停录时，明确报错而非伪装已停止。
                if error is CancellationError { throw ControlError.captureFailed }
                throw error
            }
            throw error
        }
    }

    /// 先停稳并松开云台，再可靠停止相机定点延迟录制并轮询确认真正回到空闲。
    private func stopTrajectoryTimelapse(through target: LunaCameraSession) async throws {
        await haltTrajectoryGimbal(through: target)

        var lastError: Error = ControlError.captureFailed
        for attempt in 0..<4 {
            guard session === target, connected else { throw TrajectoryError.connectionLost }
            await backend.refreshCapture()
            adoptSnapshot(target.current)
            if target.current.recording.value == .idle, capture?.isRecording != true {
                return
            }

            // submode == 2 表示相机已接受停止、正在写卡保存，不再重复发停录。
            if capture?.submode != 2 {
                do {
                    try await submit(.stopRecording, through: target)
                    adoptSnapshot(target.current)
                    if target.current.recording.value == .idle, capture?.isRecording != true {
                        return
                    }
                } catch {
                    lastError = error
                    AppLog.error(error, context: "trajectory.stop.submit.\(attempt)")
                    if let request = try? LunaProtocol.stopCaptureRequest(for: .timelapse) {
                        do {
                            _ = try await target.control(request, timeout: .seconds(5))
                        } catch {
                            lastError = error
                            AppLog.error(error, context: "trajectory.stop.direct.\(attempt)")
                        }
                    }
                }
            }

            let clock = ContinuousClock()
            let waitUntil = clock.now.advanced(by: .seconds(4))
            while clock.now < waitUntil {
                guard session === target, connected else { throw TrajectoryError.connectionLost }
                await backend.refreshCapture()
                adoptSnapshot(target.current)
                if target.current.recording.value == .idle, capture?.isRecording != true {
                    return
                }
                try? await Task.sleep(for: .milliseconds(350))
            }
        }
        throw lastError
    }

    private func haltTrajectoryGimbal(through target: LunaCameraSession) async {
        if let getAngle = try? LunaProtocol.gimbalGetAngleRequest(),
           let reply = try? await target.control(getAngle, timeout: .seconds(2)),
           let angle = try? LunaGimbalAngle(response: reply),
           angle.grf != 0,
           let hold = try? LunaProtocol.gimbalSetAngle(pitch: angle.pitch, yaw: angle.yaw) {
            _ = try? await target.control(hold, timeout: .seconds(2))
        }
        if let release = try? LunaProtocol.gimbalReleaseRequest() {
            _ = try? await target.control(release, timeout: .seconds(2))
        }
    }

    private func sendTrajectoryAngle(
        _ position: ConsoleGimbalPosition, through target: LunaCameraSession, retries: Int
    ) async -> Bool {
        guard let request = try? LunaProtocol.gimbalSetAngle(pitch: Float(position.pitch), yaw: Float(position.yaw)) else {
            return false
        }
        for attempt in 0...retries {
            if session !== target || !connected { return false }
            if let reply = try? await target.control(request, timeout: .seconds(2)), !reply.isEmpty {
                return true
            }
            if attempt < retries {
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
        return false
    }

    private static func seconds(since start: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> TimeInterval {
        let duration = start.duration(to: end)
        let components = duration.components
        return Double(components.seconds) + Double(components.attoseconds) / 1e18
    }

    private func withTrajectoryControl<Value>(_ work: (LunaCameraSession) async throws -> Value) async throws -> Value {
        guard canChangeMode, !trajectoryActive, let target = session else { throw ControlError.cameraBusy }
        releaseGimbal()
        busy = true
        defer {
            if session === target {
                busy = false
                startSettingWrites()
            }
        }
        do {
            return try await work(target)
        } catch is CancellationError where session !== target || !connected || reconnecting {
            throw TrajectoryError.connectionLost
        }
    }

    private func prepareTrajectoryTimelapse(through target: LunaCameraSession, resetDuration: Bool) async throws {
        try await applyMode(.timelapse, through: target)
        selectedMode = .timelapse
        try await ensureSelectedParameters(in: .timelapse, through: target)
        if resetDuration, reportedParameters?.lapseDurationSeconds != 0 {
            selectedParameters[.timelapse]?.lapseDurationSeconds = nil
            let confirmed = try await commands(through: target).writeLapseSetting(
                .duration, value: 0, in: .timelapse, isCurrent: { true })
            try validate(target)
            acceptReported(confirmed)
        }
    }

    private func moveToTrajectoryPosition(
        _ position: ConsoleGimbalPosition, through target: LunaCameraSession, precise: Bool
    ) async throws {
        try validate(target)
        guard position.cameraID == selectedCamera?.id else { throw ControlError.gimbalPosition }
        var commands = gimbalCommands(through: target)
        commands.atAxisLimit = { self.gimbalWasAtLimit }
        // 轨迹延时按机柄连续绝对角度（pan -58.5°…235°）直接插值定位，不依赖本地猜测的翻转标记。
        let result = try await commands.restore(position, currentFlip: nil, travelLimit: .seconds(30),
                                                exact: precise, requiredTolerance: precise ? 0.15 : nil)
        switch result {
        case .arrived: break
        case .flipMismatch: break
        case .axisLimit: throw TrajectoryError.axisLimit
        }
    }
}

private enum TrajectoryError: LocalizedError {
    case connectionLost, axisLimit, recordingStopped

    var errorDescription: String? {
        switch self {
        case .connectionLost: String(localized: "trajectory.connectionLost")
        case .axisLimit: String(localized: "console.notice.gimbalLimit")
        case .recordingStopped: String(localized: "trajectory.recordingStopped")
        }
    }
}

// MARK: - 赤道仪

private enum EquatorialError: LocalizedError {
    case axisLimit, panoNotSupported

    var errorDescription: String? {
        switch self {
        case .axisLimit: String(localized: "equatorial.error.axisLimit")
        case .panoNotSupported: String(localized: "equatorial.error.panoNotSupported")
        }
    }
}

extension CameraController {
    var canCalibrateEquatorial: Bool {
        canRememberGimbal && !continuousShooting && !trajectoryActive && !equatorialTracking && !equatorialStarting
    }

    var canStartEquatorialTracking: Bool {
        supportsGimbal && connected && snapshot?.connection == .ready && !reconnecting && !busy
            && !trajectoryActive && !equatorialTracking && !equatorialStarting
            && !restartingPreview && !verifyingConnection && albumControlOwner == nil
            && !gimbalSleeping && shootingMode != nil && shootingMode != .pano
    }

    func readEquatorialGimbalPosition() async throws -> ConsoleGimbalPosition {
        guard canCalibrateEquatorial, let cameraID = selectedCamera?.id else { throw ControlError.gimbalPosition }
        return try await withTrajectoryControl { target in
            try await stopSubjectTracking(through: target)
            return try await readSettledEquatorialAngle(through: target, cameraID: cameraID)
        }
    }

    func goToEquatorialPole(_ calibration: EquatorialCalibration) async throws {
        guard canCalibrateEquatorial, calibration.matches(cameraID: selectedCamera?.id),
              let pole = calibration.visiblePolePosition() else {
            throw ControlError.gimbalPosition
        }
        try await withTrajectoryControl { target in
            try await stopSubjectTracking(through: target)
            try await moveToTrajectoryPosition(pole, through: target, precise: true)
        }
    }

    func setEquatorialTrackingRate(_ rate: EquatorialTrackingRate) {
        guard equatorialTracking else { return }
        equatorialPendingRate = rate
    }

    func startEquatorialTracking(using calibration: EquatorialCalibration, rate: EquatorialTrackingRate) {
        if shootingMode == .pano {
            showNotice(String(localized: "equatorial.error.panoNotSupported"), isError: true)
            return
        }
        guard canStartEquatorialTracking, calibration.matches(cameraID: selectedCamera?.id),
              let cameraID = selectedCamera?.id, let target = session else { return }

        dismissTransientFeedback()
        releaseGimbal()
        equatorialTask?.cancel()
        equatorialStarting = true

        equatorialTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let localBackground = ConnectionBackgroundWindow()
            localBackground.begin(keepAlive: true)
            var didStart = false

            defer {
                localBackground.end()
                if self.session === target {
                    self.equatorialStarting = false
                    if didStart || self.equatorialTracking {
                        self.equatorialTracking = false
                        self.equatorialStatus = nil
                        self.equatorialLatestTarget = nil
                        self.equatorialPendingRate = nil
                        self.equatorialExternalMoveInProgress = false
                        self.onActivityRelevantChange?()
                    }
                }
            }

            do {
                try await self.stopSubjectTracking(through: target)
                try self.validate(target)
                guard !self.gimbalSleeping else { throw ControlError.gimbalAsleep }

                let startPosition = try await self.readSettledEquatorialAngle(through: target, cameraID: cameraID)
                try self.validate(target)

                // 启动即贴在运动方向的限位边缘时直接提示，避免刚开启就立刻报错停机。
                guard calibration.trackedPosition(from: startPosition, elapsedSeconds: 2, rate: rate) != nil else {
                    throw EquatorialError.axisLimit
                }

                let initialRemaining = calibration.remainingTrackingSeconds(from: startPosition, rate: rate)
                let clock = ContinuousClock()
                var anchorPosition = startPosition
                var anchorInstant = clock.now
                var activeRate = rate
                var lastSentPosition: ConsoleGimbalPosition? = startPosition
                var lastSentAt = anchorInstant
                var lastStatusPublishedAt = anchorInstant
                var consecutiveFailures = 0
                var wasNudging = false

                didStart = true
                self.equatorialStarting = false
                self.equatorialTracking = true
                self.equatorialLatestTarget = startPosition
                self.equatorialPendingRate = nil
                self.equatorialStatus = EquatorialTrackingStatus(
                    startedAt: .now,
                    rate: activeRate,
                    currentPosition: startPosition,
                    remainingSeconds: initialRemaining,
                    isNudging: false
                )
                self.onActivityRelevantChange?()

                while !Task.isCancelled {
                    try self.validate(target)
                    guard !self.reconnecting else { throw TrajectoryError.connectionLost }
                    guard !self.gimbalSleeping else { throw ControlError.gimbalAsleep }
                    guard self.shootingMode != .pano else { throw EquatorialError.panoNotSupported }

                    // 用户拨动摇杆或执行回中/翻转/恢复位置期间暂停自动发角，停稳后以新方向作为追踪锚点。
                    if self.motion.isHeld || self.gimbalNudge != nil || self.equatorialExternalMoveInProgress {
                        wasNudging = true
                        if self.equatorialStatus?.isNudging != true {
                            self.equatorialStatus?.isNudging = true
                        }
                        try await Task.sleep(for: .milliseconds(150))
                        continue
                    }

                    if wasNudging {
                        try await Task.sleep(for: .milliseconds(350))
                        try self.validate(target)
                        if self.motion.isHeld || self.gimbalNudge != nil || self.equatorialExternalMoveInProgress { continue }
                        let reanchored = try await self.readSettledEquatorialAngle(through: target, cameraID: cameraID)
                        let now = clock.now
                        anchorPosition = reanchored
                        anchorInstant = now
                        lastSentPosition = reanchored
                        lastSentAt = now
                        lastStatusPublishedAt = now
                        consecutiveFailures = 0
                        wasNudging = false
                        self.equatorialLatestTarget = reanchored
                        let remaining = calibration.remainingTrackingSeconds(from: reanchored, rate: activeRate)
                        if var status = self.equatorialStatus {
                            status.isNudging = false
                            status.currentPosition = reanchored
                            status.remainingSeconds = remaining
                            self.equatorialStatus = status
                        }
                        continue
                    }

                    let now = clock.now
                    let elapsed = Self.seconds(since: anchorInstant, to: now)

                    if let pendingRate = self.equatorialPendingRate {
                        self.equatorialPendingRate = nil
                        if pendingRate != activeRate,
                           let current = calibration.trackedPosition(from: anchorPosition, elapsedSeconds: elapsed, rate: activeRate) {
                            anchorPosition = current
                            anchorInstant = now
                            activeRate = pendingRate
                            let remaining = calibration.remainingTrackingSeconds(from: current, rate: activeRate)
                            if var status = self.equatorialStatus {
                                status.rate = activeRate
                                status.currentPosition = current
                                status.remainingSeconds = remaining
                                self.equatorialStatus = status
                            }
                            continue
                        }
                    }

                    guard !self.gimbalWasAtLimit,
                          let targetPosition = calibration.trackedPosition(
                              from: anchorPosition, elapsedSeconds: elapsed, rate: activeRate
                          ) else {
                        await self.haltTrajectoryGimbal(through: target)
                        throw EquatorialError.axisLimit
                    }

                    self.equatorialLatestTarget = targetPosition

                    if self.albumControlOwner == nil, !self.restartingPreview {
                        let angleMoved = lastSentPosition.map { TrajectoryPlan.angularSeparation($0, targetPosition) } ?? .infinity
                        let sinceLastSend = Self.seconds(since: lastSentAt, to: now)
                        let wireChanged = lastSentPosition.map {
                            Float($0.pitch) != Float(targetPosition.pitch) || Float($0.yaw) != Float(targetPosition.yaw)
                        } ?? true

                        if wireChanged, (angleMoved >= 0.004 && sinceLastSend >= 0.45) || (angleMoved >= 0.0005 && sinceLastSend >= 1.0) {
                            let sent = await self.sendTrajectoryAngle(targetPosition, through: target, retries: 0)
                            if sent {
                                let sentInstant = clock.now
                                lastSentPosition = targetPosition
                                lastSentAt = sentInstant
                                consecutiveFailures = 0

                                if var status = self.equatorialStatus {
                                    let displayMoved = TrajectoryPlan.angularSeparation(status.currentPosition, targetPosition)
                                    let statusAge = Self.seconds(since: lastStatusPublishedAt, to: sentInstant)
                                    if displayMoved >= 0.08 || statusAge >= 15 {
                                        status.currentPosition = targetPosition
                                        status.remainingSeconds = calibration.remainingTrackingSeconds(
                                            from: targetPosition, rate: activeRate
                                        )
                                        self.equatorialStatus = status
                                        lastStatusPublishedAt = sentInstant
                                    }
                                }
                            } else if !self.busy, !self.processingCapture, !self.syncingSettings {
                                consecutiveFailures += 1
                                if consecutiveFailures >= 8 {
                                    await self.haltTrajectoryGimbal(through: target)
                                    throw ControlError.gimbalPosition
                                }
                            }
                        }
                    }

                    try await Task.sleep(for: .milliseconds(250))
                }
            } catch is CancellationError {
                if self.session === target, self.connected {
                    await self.haltTrajectoryGimbal(through: target)
                }
            } catch {
                if self.session === target, self.connected {
                    await self.haltTrajectoryGimbal(through: target)
                }
                guard self.session === target else { return }
                AppLog.error(error, context: "equatorial.track")
                self.showNotice(error.localizedDescription, isError: true, seconds: 3.5)
            }
        }
    }

    func stopEquatorialTracking(showNoticeOnStop: Bool = true) {
        let wasRunning = equatorialTracking || equatorialStarting
        let activeSession = session
        equatorialTask?.cancel()
        equatorialTask = nil
        equatorialStarting = false
        if equatorialTracking {
            equatorialTracking = false
            equatorialStatus = nil
            equatorialLatestTarget = nil
            equatorialPendingRate = nil
            equatorialExternalMoveInProgress = false
            onActivityRelevantChange?()
        }
        if let activeSession, connected {
            Task { @MainActor [weak self] in
                await self?.haltTrajectoryGimbal(through: activeSession)
            }
        }
        if wasRunning, showNoticeOnStop {
            showNotice(String(localized: "equatorial.notice.stopped"))
        }
    }

    /// 连续拍摄（星空堆栈）每帧开拍前把最新赤道仪目标角度立刻发给云台。
    private func alignEquatorialBeforeStill(through target: LunaCameraSession) async {
        guard equatorialTracking, !motion.isHeld, let position = equatorialLatestTarget else { return }
        _ = await sendTrajectoryAngle(position, through: target, retries: 1)
    }

    /// 回读连续两次几乎不变的云台角度；录像或空闲时均可读取，不要求停录。
    private func readSettledEquatorialAngle(through target: LunaCameraSession, cameraID: UUID) async throws -> ConsoleGimbalPosition {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        var last = try await LunaGimbalAngle(
            response: target.control(LunaProtocol.gimbalGetAngleRequest(), timeout: .seconds(2))
        )
        repeat {
            try await Task.sleep(for: .milliseconds(140))
            try validate(target)
            let current = try await LunaGimbalAngle(
                response: target.control(LunaProtocol.gimbalGetAngleRequest(), timeout: .seconds(2))
            )
            let yawDiff = abs((Double(current.yaw) - Double(last.yaw)).remainder(dividingBy: 360))
            let pitchDiff = abs(Double(current.pitch) - Double(last.pitch))
            if yawDiff <= 0.2, pitchDiff <= 0.2 {
                guard let position = ConsoleGimbalPosition(
                    cameraID: cameraID, yaw: Double(current.yaw), pitch: Double(current.pitch)
                ) else {
                    throw ControlError.gimbalPositionUnavailable
                }
                return position
            }
            last = current
        } while clock.now < deadline
        throw ControlError.gimbalPosition
    }
}
