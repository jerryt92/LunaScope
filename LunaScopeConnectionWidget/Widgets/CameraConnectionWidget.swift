import ActivityKit
import SwiftUI
import WidgetKit

/// 展示实时连接与拍摄状态，点按由系统打开 App。
@main
struct CameraConnectionWidget: Widget {
    private let accent = Color("AccentColor")

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: CameraConnectionActivity.self) { context in
            lockScreen(context)
        } dynamicIsland: { context in
            DynamicIsland {
                // 平时左右各一个图标。保存时右边留空，状态说明放在底部。
                DynamicIslandExpandedRegion(.leading) {
                    logoMark(size: 26)
                        .frame(width: 28, height: 28)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    // 保存时右边是进度圆环。下移一点，避开灵动岛上沿裁切。
                    if context.state.transferResult != nil {
                        finishedGlyph(context, size: 18)
                            .frame(width: 28, height: 28)
                    } else if let progress = savingProgress(context) {
                        savingRing(progress, diameter: 34)
                            .padding(.top, 10)
                    } else {
                        statusGlyph(context, size: 18)
                            .frame(width: 28, height: 28)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        if let finished = finishedText(context) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("activity.camera.savedTitle")
                                    .font(.headline.weight(.bold))
                                    .lineLimit(1)
                                finished
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(2)
                            }
                            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                        } else if savingProgress(context) != nil {
                            savingStatus()
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            transferBar(context)
                        } else {
                            VStack(spacing: 3) {
                                Text("activity.camera.title")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(accent)
                                title(context)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity)
                        }
                    }
                    .padding(.horizontal, 2)
                    .padding(.bottom, 8)
                }
            } compactLeading: {
                logoMark(size: 18)
            } compactTrailing: {
                statusGlyph(context, size: 14)
                    .accessibilityLabel(title(context))
            } minimal: {
                statusGlyph(context, size: 14)
                    .accessibilityLabel(title(context))
            }
        }
    }

    /// 锁屏横幅：加高版，品牌与状态纵向排开，视觉更稳。传输结束时再加高，作为单独提示。
    private func lockScreen(_ context: ActivityViewContext<CameraConnectionActivity>) -> some View {
        let finished = context.state.transferResult != nil
        return VStack(alignment: .leading, spacing: finished ? 14 : 10) {
            HStack(alignment: .center, spacing: 12) {
                logoMark(size: 40)
                VStack(alignment: .leading, spacing: 4) {
                    Text("activity.camera.title")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(accent)
                    if let finished = finishedText(context) {
                        Text("activity.camera.savedTitle")
                            .font(.title2.weight(.bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        finished
                            .font(.headline)
                            .foregroundStyle(.white.opacity(0.92))
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if savingProgress(context) != nil {
                        savingStatus()
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.92))
                            .lineLimit(1)
                        transferBar(context)
                    } else {
                        title(context)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.82))
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                if context.state.transferResult != nil {
                    finishedGlyph(context, size: 34)
                        .frame(width: 48, height: 48)
                } else if let progress = savingProgress(context) {
                    savingRing(progress, diameter: 46)
                } else {
                    statusGlyph(context, size: 22)
                        .frame(width: 36, height: 36)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 20)
        .frame(maxWidth: .infinity, minHeight: finished ? 148 : 96, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.06, green: 0.12, blue: 0.14),
                            Color(red: 0.04, green: 0.07, blue: 0.08),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(accent.opacity(0.35), lineWidth: 1)
                }
        }
        .padding(4)
        .activityBackgroundTint(Color(red: 0.04, green: 0.07, blue: 0.08))
        .activitySystemActionForegroundColor(accent)
    }

    private func logoMark(size: CGFloat) -> some View {
        Image("ActivityLogo")
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }

    private func statusGlyph(
        _ context: ActivityViewContext<CameraConnectionActivity>, size: CGFloat
    ) -> some View {
        Image(systemName: symbol(context))
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(glyphColor(context))
            .symbolEffect(.pulse, isActive: pulses(context))
    }

    /// 链路仍在时（含后台 / 探活）显示已连接；传输中改为保存进度。
    private func title(_ context: ActivityViewContext<CameraConnectionActivity>) -> Text {
        if let progress = savingProgress(context) {
            return Text("activity.camera.saving \(String(progress.completed)) \(String(progress.total))")
        }
        switch context.state.status {
        case .connecting, .reconnecting: return Text("activity.camera.connecting")
        case .connected, .background, .verifying: return Text("activity.camera.connected")
        case .recording: return Text("activity.camera.recording")
        case .trajectory: return Text("activity.camera.trajectory")
        case .equatorial: return Text("activity.camera.equatorial")
        case .continuous:
            if let seconds = context.state.intervalSeconds {
                return Text("activity.camera.continuousInterval \(intervalText(seconds))")
            }
            return Text("activity.camera.continuous")
        case .disconnected: return Text("activity.camera.disconnected")
        }
    }

    /// 传输结束后的结果说明。
    private func finishedText(_ context: ActivityViewContext<CameraConnectionActivity>) -> Text? {
        guard let result = context.state.transferResult else { return nil }
        let saved = context.state.transferCompleted ?? 0
        let failed = context.state.transferFailed ?? 0
        switch result {
        case .saved: return Text("album.save.done \(String(saved))")
        case .partial: return Text("album.savePartial \(String(saved)) \(String(failed))")
        case .denied: return Text("activity.camera.savedDenied")
        }
    }

    /// 完成提示用的勾或叹号，不再沿用下载图标。
    private func finishedGlyph(
        _ context: ActivityViewContext<CameraConnectionActivity>, size: CGFloat
    ) -> some View {
        let saved = context.state.transferResult == .saved
        return Image(systemName: saved ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(saved ? accent : Color(red: 1, green: 0.59, blue: 0.52))
            .accessibilityLabel(finishedText(context) ?? Text("activity.camera.savedTitle"))
    }

    /// 保存到相册的状态说明。
    private func savingStatus() -> Text {
        Text("activity.camera.savingStatus")
    }

    /// x/x 放在圆环里。圆环只走当前这一份，数字是已经完成的项数。
    private func savingRing(
        _ progress: (completed: Int, total: Int, name: String?, fileFraction: Double?),
        diameter: CGFloat
    ) -> some View {
        let file = min(1, max(0, progress.fileFraction ?? 0))
        return ZStack {
            Circle()
                .stroke(accent.opacity(0.28), lineWidth: 3)
            Circle()
                .trim(from: 0, to: file)
                .stroke(accent, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text("\(progress.completed)/\(progress.total)")
                .font(.system(size: diameter * 0.28, weight: .bold).monospacedDigit())
                .foregroundStyle(accent)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
        }
        .frame(width: diameter, height: diameter)
        .accessibilityLabel(Text("activity.camera.saving \(String(progress.completed)) \(String(progress.total))"))
    }

    /// 总进度条，右侧是整批任务的百分比。
    @ViewBuilder
    private func transferBar(_ context: ActivityViewContext<CameraConnectionActivity>) -> some View {
        if let progress = savingProgress(context), progress.total > 0 {
            let fraction = overallFraction(progress)
            HStack(spacing: 8) {
                Capsule()
                    .fill(accent.opacity(0.28))
                    .frame(height: 5)
                    .overlay(alignment: .leading) {
                        Capsule()
                            .fill(accent)
                            .scaleEffect(x: fraction, y: 1, anchor: .leading)
                    }
                    .clipShape(Capsule())
                Text(percentText(fraction))
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(accent)
                    .lineLimit(1)
            }
        }
    }

    private func savingProgress(
        _ context: ActivityViewContext<CameraConnectionActivity>
    ) -> (completed: Int, total: Int, name: String?, fileFraction: Double?)? {
        switch context.state.status {
        case .disconnected, .recording, .continuous, .trajectory, .equatorial: return nil
        default: break
        }
        guard let completed = context.state.transferCompleted,
              let total = context.state.transferTotal, total > 0 else { return nil }
        return (completed, total, context.state.transferName, context.state.transferFraction)
    }

    /// 已完成的项加上当前文件的下载比例，得到整批任务的进度。
    private func overallFraction(
        _ progress: (completed: Int, total: Int, name: String?, fileFraction: Double?)
    ) -> Double {
        let file = min(1, max(0, progress.fileFraction ?? 0))
        return min(1, max(0, (Double(progress.completed) + file) / Double(progress.total)))
    }

    /// 总进度百分比，四舍五入到整数。
    private func percentText(_ fraction: Double) -> String {
        "\(Int((fraction * 100).rounded()))%"
    }

    /// 与控制台间隔文案一致：整分钟、整秒，或带小数的秒。
    private func intervalText(_ seconds: Double) -> String {
        if seconds >= 60, seconds.truncatingRemainder(dividingBy: 60) == 0 {
            return String(localized: "console.interval.minutes \(Int(seconds / 60))")
        }
        if seconds == seconds.rounded() {
            return String(localized: "console.interval.seconds \(Int(seconds))")
        }
        let text = seconds.formatted(.number.precision(.fractionLength(0...2)))
        return String(localized: "console.interval.secondsText \(text)")
    }

    private func symbol(_ context: ActivityViewContext<CameraConnectionActivity>) -> String {
        if context.state.transferResult == .saved { return "checkmark.circle.fill" }
        if context.state.transferResult != nil { return "exclamationmark.circle.fill" }
        return switch context.state.status {
        case .recording: "record.circle"
        case .trajectory: "point.topleft.down.to.point.bottomright.curvepath"
        case .equatorial: "moon.stars.fill"
        case .continuous: "timer"
        case .connected, .background, .verifying:
            savingProgress(context) == nil ? "link" : "square.and.arrow.down"
        case .disconnected: "exclamationmark.circle"
        default: "arrow.clockwise"
        }
    }

    private func glyphColor(_ context: ActivityViewContext<CameraConnectionActivity>) -> Color {
        if context.state.transferResult == .saved { return accent }
        if context.state.transferResult != nil { return Color(red: 1, green: 0.59, blue: 0.52) }
        return switch context.state.status {
        case .recording, .continuous, .trajectory: .red
        case .equatorial: accent
        case .disconnected: Color(red: 1, green: 0.59, blue: 0.52)
        case .connected, .background, .verifying: accent
        default: accent.opacity(0.9)
        }
    }

    private func pulses(_ context: ActivityViewContext<CameraConnectionActivity>) -> Bool {
        if context.state.transferResult != nil { return false }
        return switch context.state.status {
        case .recording, .continuous, .trajectory, .equatorial, .connecting, .reconnecting: true
        case .connected, .background, .verifying: savingProgress(context) != nil
        default: false
        }
    }
}
