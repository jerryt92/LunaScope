import ActivityKit
import Foundation

/// 一次相机会话对应一个实时活动。系统设置或用户手动关闭活动时，连接照常运行。
@MainActor
final class ConnectionActivityCoordinator {
    struct Presentation: Equatable {
        let status: CameraConnectionActivity.Status
        /// 连续拍摄间隔（秒），其它状态为空。
        let intervalSeconds: Double?
        /// 相册传输进度。未传输时为空。name 是当前文件名。
        let transferCompleted: Int?
        let transferTotal: Int?
        let transferName: String?
        /// 当前文件的下载比例。
        let transferFraction: Double?
        /// 传输结束提示。
        let transferResult: CameraConnectionActivity.TransferResult?
        let transferFailed: Int?
        let canStart: Bool
    }

    private typealias ConnectionActivity = Activity<CameraConnectionActivity>
    private var activity: ConnectionActivity?
    private var presentation: Presentation?
    private var lastPresented: Presentation?
    private var worker: Task<Void, Never>?
    private var didCleanUp = false
    private var isTransientPrompt = false

    func submit(_ presentation: Presentation?) {
        self.presentation = presentation
        guard worker == nil else { return }
        worker = Task { [weak self] in
            guard let self else { return }
            defer { worker = nil }
            if !didCleanUp {
                didCleanUp = true
                for existing in ConnectionActivity.activities {
                    await existing.end(nil, dismissalPolicy: .immediate)
                }
            }
            repeat {
                let requested = self.presentation
                await synchronize(requested)
                if requested == self.presentation { return }
            } while !Task.isCancelled
        }
    }

    private func synchronize(_ requested: Presentation?) async {
        guard let requested else {
            let previous = activity
            activity = nil
            lastPresented = nil
            isTransientPrompt = false
            await previous?.end(nil, dismissalPolicy: .immediate)
            return
        }
        guard requested != lastPresented else { return }
        let prompting = requested.transferResult != nil && requested.transferResult != lastPresented?.transferResult
        // 完成提示结束时先关掉那条短暂活动，再恢复普通连接活动。
        if !prompting, isTransientPrompt, let activity {
            self.activity = nil
            isTransientPrompt = false
            await activity.end(nil, dismissalPolicy: .immediate)
        }
        let state = CameraConnectionActivity.ContentState(
            status: requested.status, intervalSeconds: requested.intervalSeconds,
            transferCompleted: requested.transferCompleted, transferTotal: requested.transferTotal,
            transferName: requested.transferName, transferFraction: requested.transferFraction,
            transferResult: requested.transferResult, transferFailed: requested.transferFailed)
        // 不设过期时间，避免系统把活动标成需要打开 App 确认。完成提示提高权重，方便系统把它展开。
        let content = ActivityContent(state: state, staleDate: nil, relevanceScore: prompting ? 100 : 0)
        var delivered = false
        if prompting {
            delivered = await presentTransferPrompt(content, alert: transferAlert(requested))
        } else if let activity {
            switch activity.activityState {
            case .active, .stale, .pending:
                await activity.update(content)
                delivered = true
            case .dismissed, .ended:
                self.activity = nil
            @unknown default:
                await activity.update(content)
                delivered = true
            }
        }
        if self.activity == nil, requested.canStart, ActivityAuthorizationInfo().areActivitiesEnabled {
            do {
                activity = try ConnectionActivity.request(attributes: .init(), content: content, pushType: nil)
                delivered = true
            } catch { AppLog.error(error, context: "connection.activity.start") }
        }
        // 没送出去就不要记成已展示，下次进度变化还会再推。
        if delivered { lastPresented = requested }
    }

    /// 用一条短暂活动把灵动岛和锁屏横幅展开，提示传输结果。
    private func presentTransferPrompt(
        _ content: ActivityContent<CameraConnectionActivity.ContentState>,
        alert: AlertConfiguration
    ) async -> Bool {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return false }
        let previous = activity
        if #available(iOS 26.0, *) {
            do {
                let prompted = try ConnectionActivity.request(
                    attributes: .init(), content: content, pushType: nil,
                    style: .transient, alertConfiguration: alert, start: .now)
                activity = prompted
                isTransientPrompt = true
                if let previous, previous.id != prompted.id {
                    await previous.end(nil, dismissalPolicy: .immediate)
                }
                return true
            } catch {
                AppLog.error(error, context: "connection.activity.prompt")
            }
        }
        isTransientPrompt = false
        if let previous {
            await previous.update(content, alertConfiguration: alert)
            activity = previous
            return true
        }
        do {
            let started = try ConnectionActivity.request(attributes: .init(), content: content, pushType: nil)
            activity = started
            await started.update(content, alertConfiguration: alert)
            return true
        } catch {
            AppLog.error(error, context: "connection.activity.prompt")
            return false
        }
    }

    /// 传输结束的系统横幅。正文和活动里的状态说明一致。
    private func transferAlert(_ requested: Presentation) -> AlertConfiguration {
        let saved = requested.transferCompleted ?? 0
        let failed = requested.transferFailed ?? 0
        let body: LocalizedStringResource
        switch requested.transferResult {
        case .partial:
            body = "album.savePartial \(saved) \(failed)"
        case .denied:
            body = "activity.camera.savedDenied"
        case .saved, nil:
            body = "album.save.done \(saved)"
        }
        return AlertConfiguration(title: "activity.camera.savedTitle", body: body, sound: .default)
    }
}
