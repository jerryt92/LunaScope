import Combine
import SwiftUI

/// 各窗口共用相机会话，让实时活动和后台任务跟随整个 App 的前后台与拍摄状态。
@MainActor
final class CameraConnectionLifetime: ObservableObject {
    let camera = CameraController(
        parameterSaveStore: ParameterSaveStore(useICloud: AppSettings().parameterSavesUseICloud)
    )
    private let activity = ConnectionActivityCoordinator()
    private let backgroundWindow = ConnectionBackgroundWindow()
    /// 连拍 / 录像 / 后台传输真正保活：激活已声明的 audio 后台模式；实时活动本身不能保活。
    private let captureKeepAlive = CaptureBackgroundKeepAlive()
    private var leftForeground = false
    private var scenePhase: ScenePhase = .active

    init() {
        // 传输进度不经过 SwiftUI，后台时也能刷新实时活动。
        camera.onActivityRelevantChange = { [weak self] in
            guard let self else { return }
            self.present(self.presentation(in: self.scenePhase))
        }
        // 画中画结束时会关掉音频会话，立刻按拍摄态抢回，避免连拍空窗。
        camera.pictureInPicture.onAudioSessionReleased = { [weak self] in
            self?.captureKeepAlive.reassertAfterAudioRelease()
        }
    }

    func sceneChanged(_ phase: ScenePhase) {
        scenePhase = phase
        switch phase {
        case .active:
            // 前台不再需要 UIBackgroundTask；音频保活仍由拍摄态单独维持。
            backgroundWindow.end()
            camera.sceneBecameActive(verifyConnection: leftForeground && !camera.pictureInPicture.isActive)
            leftForeground = false
        case .inactive:
            extendBackgroundConnection()
        case .background:
            leftForeground = true
            camera.sceneEnteredBackground()
            extendBackgroundConnection()
        @unknown default:
            break
        }
        syncCaptureKeepAlive()
        AppLog.scene(active: phase == .active)
    }

    func presentation(in phase: ScenePhase) -> ConnectionActivityCoordinator.Presentation? {
        guard camera.selectedCamera != nil else { return nil }
        let capturing = camera.recording || camera.continuousShooting || camera.trajectoryRecording || camera.equatorialTracking
        let transferring = camera.transferringMedia
        let status: CameraConnectionActivity.Status
        if camera.connectionDropped { status = .disconnected }
        else if camera.reconnecting { status = .reconnecting }
        // 轨迹延时 / 录像 / 连拍 / 赤道仪追踪优先。
        else if camera.connected, camera.trajectoryRecording { status = .trajectory }
        else if camera.connected, camera.recording { status = .recording }
        else if camera.connected, camera.continuousShooting { status = .continuous }
        else if camera.connected, camera.equatorialTracking { status = .equatorial }
        // 已连通时保持 connected：后台/前台探活不再切到 background、verifying，避免「连接中/已连接」反复跳。
        else if camera.connected { status = .connected }
        else { status = .connecting }
        let keepFresh = phase == .active || capturing || transferring
        let interval = status == .continuous ? camera.continuousInterval.seconds : nil
        let showingResult = camera.transferResult != nil
        let includeTransfer = transferring || showingResult
        let completed = includeTransfer ? camera.transferCompleted : nil
        let total = includeTransfer ? camera.transferTotal : nil
        let name = transferring ? camera.transferName : nil
        let fraction = transferring ? camera.transferFraction : nil
        let failed = showingResult ? camera.transferFailed : nil
        return .init(
            status: status, intervalSeconds: interval,
            transferCompleted: completed, transferTotal: total, transferName: name,
            transferFraction: fraction, transferResult: camera.transferResult, transferFailed: failed,
            canStart: keepFresh)
    }

    func present(_ presentation: ConnectionActivityCoordinator.Presentation?) {
        activity.submit(presentation)
        syncCaptureKeepAlive()
        let capturing = presentation?.status == .recording
            || presentation?.status == .continuous
            || presentation?.status == .trajectory
            || presentation?.status == .equatorial
        let transferring = camera.transferringMedia && leftForeground
        switch presentation?.status {
        case nil, .disconnected:
            backgroundWindow.end()
        case .recording, .continuous, .trajectory, .equatorial:
            // 辅助保活：音频会话才是主通道，后台任务作短时兜底。
            backgroundWindow.begin(keepAlive: true)
        case .connecting, .connected, .background, .verifying, .reconnecting:
            if transferring {
                backgroundWindow.begin(keepAlive: true)
            } else if leftForeground {
                backgroundWindow.stopRenewing()
                backgroundWindow.begin(keepAlive: false)
            } else if !capturing {
                backgroundWindow.end()
            }
        }
    }

    private func extendBackgroundConnection() {
        guard camera.selectedCamera != nil, !camera.connectionDropped else { return }
        let sustain = camera.recording || camera.continuousShooting || camera.trajectoryRecording
            || camera.equatorialTracking || camera.transferringMedia
        backgroundWindow.begin(keepAlive: sustain)
        syncCaptureKeepAlive()
    }

    private func syncCaptureKeepAlive() {
        // 前台传输不播静音；进入后台后才用音频会话把下载撑住。
        captureKeepAlive.sync(
            captureActive: camera.recording || camera.continuousShooting || camera.trajectoryRecording
                || camera.equatorialTracking
                || (camera.transferringMedia && leftForeground),
            pipActive: camera.pictureInPicture.isActive
        )
    }
}
