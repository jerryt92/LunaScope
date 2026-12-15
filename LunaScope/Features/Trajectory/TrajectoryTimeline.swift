import LunaTransportApple
import LunaTransportProtocol
import OpenCineCore
import SwiftUI

private enum TrajectoryTint {
    /// 关键点沿用主题色，时间段使用暖橙色区分。
    static let keyframe = Palette.accent
    static let timing = Color.orange
}

struct TrajectoryTimeline<GimbalControls: View>: View {
    let camera: CameraController
    let isAdjustingZoom: Bool
    @ViewBuilder let gimbalControls: () -> GimbalControls

    @AppStorage("trajectory.plan") private var savedPlan = Data()
    @State private var plan = TrajectoryPlan()
    @State private var editingSegment: Int?
    @State private var draftHours = 0
    @State private var draftMinutes = 0
    @State private var draftSeconds = 30
    @State private var confirmsClear = false
    @State private var working = false
    @State private var recordingPoint = false
    @State private var stopRequested = false
    @State private var activity: Activity?
    @Environment(\.scenePhase) private var scenePhase

    private struct Activity {
        let preview: Bool
        var progress: TrajectoryProgress
        var lastRecordingSegment: (index: Int, progress: Double)?
    }

    private var canEditOnCamera: Bool { camera.canControlTrajectory && !working && !isAdjustingZoom }
    private var matchesCamera: Bool { plan.matches(cameraID: camera.selectedCamera?.id) }
    private var canRun: Bool { canEditOnCamera && matchesCamera && plan.points.count >= 2 && plan.totalSeconds > 0 }
    private var intervalMilliseconds: UInt64? {
        camera.shootingMode == .timelapse ? camera.parameters?.timelapseIntervalMilliseconds : nil
    }
    private var estimatedOutputSeconds: Double? {
        plan.estimatedOutputSeconds(intervalMilliseconds: intervalMilliseconds,
                                    framesPerSecond: camera.timelapseFramesPerSecond)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !plan.points.isEmpty {
                summaryRow
            }
            timeline
            if camera.equatorialTracking || camera.equatorialStarting {
                Text("equatorial.trajectoryConflict")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if camera.connected, !plan.points.isEmpty, !matchesCamera {
                Text("trajectory.otherCamera")
                    .font(.caption)
                    .foregroundStyle(Palette.secondary)
            }
            if camera.connected {
                Rectangle()
                    .fill(Palette.border)
                    .frame(height: 1)
                    .accessibilityHidden(true)
                HStack(alignment: .center, spacing: 10) {
                    gimbalControls()
                    actions
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .padding(12)
        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(Palette.border) }
        .onAppear { plan = TrajectoryPlan.load(savedPlan) }
        .onChange(of: plan) { _, updated in
            if let data = try? JSONEncoder().encode(updated) { savedPlan = data }
        }
        .onDisappear { stopRequested = true }
        .onChange(of: scenePhase) { _, phase in
            // 预演没有录像保活，切后台时主动停止；正式延时录制由录像音频保活继续运行。
            if phase == .background, activity?.preview == true {
                stopRequested = true
            }
        }
        .sheet(isPresented: Binding(
            get: { editingSegment != nil },
            set: { if !$0 { editingSegment = nil } }
        )) {
            if let segment = editingSegment, segment < plan.segmentCount {
                segmentEditor(for: segment)
            }
        }
        .alert("trajectory.clear.title", isPresented: $confirmsClear) {
            Button("trajectory.clear.confirm", role: .destructive) {
                plan.points.removeAll()
            }
            Button("common.cancel", role: .cancel) {}
        } message: {
            Text("trajectory.clear.message")
        }
    }

    private var summaryRow: some View {
        HStack(spacing: 8) {
            if plan.points.count >= 2 {
                HStack(spacing: 6) {
                    Label(String(localized: "trajectory.totalDuration \(TrajectoryPlan.formatDuration(plan.totalSeconds))"),
                          systemImage: "clock")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white)
                    if let output = estimatedOutputSeconds {
                        Text("trajectory.outputEstimate \(TrajectoryPlan.formatOutputDuration(output))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(Palette.secondary)
                    }
                }
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .accessibilityIdentifier("trajectory.summary")
            } else {
                Text("trajectory.guide.onePoint")
                    .font(.caption)
                    .foregroundStyle(Palette.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            Spacer(minLength: 4)
            if !working {
                Button {
                    confirmsClear = true
                } label: {
                    Image(systemName: "trash")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Palette.secondary)
                        .frame(width: 28, height: 28)
                        .adaptiveGlass(in: Circle(), interactive: true)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("trajectory.clear.title")
                .accessibilityIdentifier("trajectory.clear")
            }
        }
    }

    private var timeline: some View {
        HStack(spacing: 4) {
            ScrollViewReader { reader in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 0) {
                        if plan.points.isEmpty {
                            Text("trajectory.guide.empty")
                                .font(.caption)
                                .foregroundStyle(Palette.secondary)
                                .padding(.horizontal, 14)
                                .frame(height: 38)
                                .adaptiveGlass(in: Capsule())
                        } else {
                            ForEach(Array(plan.points.enumerated()), id: \.element.id) { index, point in
                                if index > 0 {
                                    segmentConnector(index: index - 1)
                                }
                                TrajectoryKeyframeMenu(
                                    index: index,
                                    point: point,
                                    active: isPointActive(index),
                                    reached: isPointReached(index),
                                    working: working,
                                    canControl: canEditOnCamera && matchesCamera,
                                    go: { perform { try await camera.goToTrajectoryPoint(point.position) } },
                                    update: { recordPoint(replacing: point.id) },
                                    delete: {
                                        plan.points.removeAll { $0.id == point.id }
                                    }
                                )
                                .equatable()
                                .id(point.id)
                            }
                        }
                    }
                    .padding(.vertical, 5)
                }
                .contentMargins(.horizontal, 10, for: .scrollContent)
                .scrollClipDisabled(false)
                .scrollBounceBehavior(.basedOnSize)
                .clipped()
                .overlay(alignment: .leading) {
                    LinearGradient(colors: [Palette.panel, Palette.panel.opacity(0)], startPoint: .leading, endPoint: .trailing)
                        .frame(width: 10)
                        .allowsHitTesting(false)
                }
                .overlay(alignment: .trailing) {
                    LinearGradient(colors: [Palette.panel.opacity(0), Palette.panel], startPoint: .leading, endPoint: .trailing)
                        .frame(width: 10)
                        .allowsHitTesting(false)
                }
                .padding(.leading, -10)
                .onChange(of: plan.points.last?.id) { _, lastID in
                    if let lastID {
                        withAnimation { reader.scrollTo(lastID, anchor: .trailing) }
                    }
                }
                .onChange(of: activePointIndex) { _, index in
                    if let index, plan.points.indices.contains(index) {
                        withAnimation { reader.scrollTo(plan.points[index].id, anchor: .center) }
                    }
                }
            }

            addKeyframeButton
        }
        .frame(height: 52)
    }

    private var activePointIndex: Int? {
        guard let progress = activity?.progress else { return nil }
        switch progress.phase {
        case .movingToStart: return 0
        case .previewing(let index): return index
        case .recording(let segment, let local, _, _):
            return local >= 0.99 ? min(segment + 1, plan.points.count - 1) : segment
        case .stopping: return plan.points.count - 1
        }
    }

    private func isPointReached(_ index: Int) -> Bool {
        guard let progress = activity?.progress else { return false }
        switch progress.phase {
        case .movingToStart: return false
        case .previewing(let current): return index < current
        case .recording(let segment, _, _, _): return index <= segment
        case .stopping: return true
        }
    }

    private func isPointActive(_ index: Int) -> Bool {
        guard let progress = activity?.progress else { return false }
        switch progress.phase {
        case .movingToStart: return index == 0
        case .previewing(let current): return index == current
        case .recording(let segment, let local, _, _):
            return index == segment || (local >= 0.99 && index == segment + 1)
        case .stopping: return index == plan.points.count - 1
        }
    }

    private func segmentFill(for segmentIndex: Int) -> Double {
        guard let activity else { return 0 }
        switch activity.progress.phase {
        case .movingToStart: return 0
        case .previewing(let current): return segmentIndex < current ? 1 : 0
        case .recording(let active, let local, _, _):
            if segmentIndex < active { return 1 }
            if segmentIndex == active { return min(1, max(0, local)) }
            return 0
        case .stopping:
            guard let last = activity.lastRecordingSegment else { return 0 }
            if segmentIndex < last.index { return 1 }
            if segmentIndex == last.index { return min(1, max(0, last.progress)) }
            return 0
        }
    }

    private func capsuleFill(for segmentIndex: Int) -> Double {
        guard activity?.preview == false else { return 0 }
        return segmentFill(for: segmentIndex)
    }

    private func segmentConnector(index segmentIndex: Int) -> some View {
        let seconds = plan.segmentSeconds(at: segmentIndex)
        let railFill = segmentFill(for: segmentIndex)
        let progressFill = capsuleFill(for: segmentIndex)
        return HStack(spacing: 0) {
            segmentRail(filled: railFill > 0)
            Button {
                openSegmentEditor(segmentIndex)
            } label: {
                HStack(spacing: 4) {
                    Text(TrajectoryPlan.formatDuration(seconds))
                        .font(.caption.weight(.semibold).monospacedDigit())
                    if !working {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.75))
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 11)
                .frame(minHeight: 32)
                .background {
                    if activity?.preview == false {
                        GeometryReader { proxy in
                            Rectangle()
                                .fill(TrajectoryTint.timing.opacity(0.76))
                                .frame(width: proxy.size.width * progressFill, height: proxy.size.height)
                                .animation(.linear(duration: 0.16), value: progressFill)
                        }
                        .clipShape(Capsule())
                        .allowsHitTesting(false)
                    }
                }
                .adaptiveGlass(in: Capsule(), tint: TrajectoryTint.timing.opacity(0.18), interactive: true)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(working)
            .accessibilityLabel(Text("trajectory.segment.label \(segmentIndex + 1) \(segmentIndex + 2)"))
            .accessibilityValue(Text(TrajectoryPlan.formatDuration(seconds)))
            .accessibilityIdentifier("trajectory.segment.\(segmentIndex)")
            segmentRail(filled: railFill >= 1)
        }
    }

    private func segmentRail(filled: Bool) -> some View {
        Rectangle()
            .fill(filled ? TrajectoryTint.keyframe : Palette.border)
            .frame(width: 10, height: 2)
            .accessibilityHidden(true)
    }

    private var addKeyframeButton: some View {
        let enabled = canEditOnCamera && (plan.points.isEmpty || matchesCamera)
        return Button {
            recordPoint()
        } label: {
            Group {
                if recordingPoint {
                    ProgressView()
                        .controlSize(.small)
                        .tint(Palette.accent)
                } else {
                    Image(systemName: "plus")
                        .font(.system(size: 18, weight: .semibold))
                }
            }
            .foregroundStyle(enabled ? Palette.accent : Palette.secondary)
            .frame(width: 42, height: 42)
            .adaptiveGlass(in: Circle(), interactive: true)
            .contentShape(Circle())
            .opacity(enabled ? 1 : 0.5)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel("trajectory.point.add")
        .accessibilityIdentifier("trajectory.point.add")
    }

    @ViewBuilder private var actions: some View {
        if let activity {
            VStack(alignment: .leading, spacing: 8) {
                activeStatusView(for: activity)
                if case .recording(_, _, let elapsed, let total) = activity.progress.phase, total > 0 {
                    ProgressView(value: min(1, max(0, elapsed / total)))
                        .tint(.red)
                }
                Button {
                    stopRequested = true
                } label: {
                    Label(stopRequested ? "trajectory.stopping" : "trajectory.stop", systemImage: "stop.fill")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity, minHeight: 40)
                }
                .adaptiveGlassButtonStyle(prominent: true)
                .tint(.red)
                .disabled(stopRequested)
                .accessibilityIdentifier("trajectory.stop")
            }
            .frame(minHeight: 120, alignment: .center)
        } else if camera.recording {
            Button {
                camera.toggleRecording()
            } label: {
                Label("console.capture.stop", systemImage: "stop.fill")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity, minHeight: 56)
            }
            .adaptiveGlassButtonStyle(prominent: true)
            .tint(.red)
            .disabled(!camera.canSet(.recording))
            .accessibilityIdentifier("trajectory.stopCameraRecording")
        } else {
            let canStart = canRun && camera.canPrepareTrajectory
            VStack(spacing: 8) {
                Button {
                    run(preview: true)
                } label: {
                    Label("trajectory.preview", systemImage: "play.fill")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity, minHeight: 42)
                }
                .adaptiveGlassButtonStyle()
                .disabled(!canRun)
                .accessibilityIdentifier("trajectory.preview")

                Button {
                    run(preview: false)
                } label: {
                    Label("trajectory.start", systemImage: "record.circle")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity, minHeight: 42)
                }
                .adaptiveGlassButtonStyle(prominent: true)
                .tint(Palette.accent)
                .disabled(!canStart)
                .accessibilityIdentifier("trajectory.start")
            }
            .frame(minHeight: 120, alignment: .center)
        }
    }

    @ViewBuilder
    private func activeStatusView(for activity: Activity) -> some View {
        switch activity.progress.phase {
        case .movingToStart:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini).tint(Palette.accent)
                Text("trajectory.status.movingToStart")
                    .font(.caption)
                    .lineLimit(1)
            }
        case .previewing(let index):
            Text("trajectory.preview.progress \(index + 1) \(plan.points.count)")
                .font(.caption.monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        case .recording(let segment, _, let elapsed, let total):
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 7, height: 7)
                    Text("\(TrajectoryPlan.formatClock(elapsed)) / \(TrajectoryPlan.formatClock(total))")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                Text("trajectory.recording.segment \(segment + 1) \(plan.segmentCount)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(Palette.secondary)
            }
        case .stopping:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini).tint(.red)
                Text("trajectory.stopping")
                    .font(.caption)
                    .lineLimit(1)
            }
        }
    }

    private func openSegmentEditor(_ segmentIndex: Int) {
        let total = plan.segmentSeconds(at: segmentIndex)
        draftHours = total / 3_600
        draftMinutes = (total % 3_600) / 60
        draftSeconds = total % 60
        editingSegment = segmentIndex
    }

    private var chosenDraftSeconds: Int {
        draftHours * 3_600 + draftMinutes * 60 + draftSeconds
    }

    private func applyPreset(_ seconds: Int) {
        draftHours = seconds / 3_600
        draftMinutes = (seconds % 3_600) / 60
        draftSeconds = seconds % 60
    }

    private func segmentEditor(for segmentIndex: Int) -> some View {
        let total = chosenDraftSeconds
        let valid = TrajectoryPlan.segmentRange.contains(total)
        let output = TrajectoryPlan.estimatedOutputSeconds(
            forDurationSeconds: total,
            intervalMilliseconds: intervalMilliseconds,
            framesPerSecond: camera.timelapseFramesPerSecond
        )
        let angular = plan.angularDistance(atSegment: segmentIndex)
        let fastWarning = valid && total > 0 && (angular / Double(total)) > 35

        return NavigationStack {
            Form {
                Section("trajectory.segment.presets") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 8) {
                        ForEach(TrajectoryPlan.segmentPresets, id: \.self) { preset in
                            let selected = total == preset
                            let presetShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
                            Button {
                                applyPreset(preset)
                            } label: {
                                Text(TrajectoryPlan.formatDuration(preset))
                                    .font(.caption.weight(.semibold).monospacedDigit())
                                    .frame(maxWidth: .infinity, minHeight: 34)
                                    .background(selected ? Palette.accent : Palette.field, in: presetShape)
                                    .overlay {
                                        if !selected { presetShape.strokeBorder(Palette.border) }
                                    }
                                    .foregroundStyle(selected ? Color.black : .primary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section("trajectory.segment.custom") {
                    HStack(spacing: 0) {
                        durationWheel(value: $draftHours, range: 0..<24, unit: "trajectory.wheel.hours")
                        durationWheel(value: $draftMinutes, range: 0..<60, unit: "trajectory.wheel.minutes")
                        durationWheel(value: $draftSeconds, range: 0..<60, unit: "trajectory.wheel.seconds")
                    }
                    .frame(height: 150)
                }

                Section {
                    if let output {
                        LabeledContent("trajectory.segment.outputTitle",
                                       value: TrajectoryPlan.formatOutputDuration(output))
                            .monospacedDigit()
                    }
                    if fastWarning {
                        Label("trajectory.segment.fastHint", systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                    if !valid {
                        Text("trajectory.segment.invalidHint")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                    if plan.segmentCount > 1 {
                        Button("trajectory.segment.applyAll") {
                            guard valid else { return }
                            plan.setAllSegmentSeconds(total)
                            editingSegment = nil
                        }
                        .disabled(!valid)
                    }
                }
            }
            .navigationTitle(String(localized: "trajectory.segment.title \(segmentIndex + 1) \(segmentIndex + 2)"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("common.cancel") { editingSegment = nil }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("common.done") {
                        guard valid else { return }
                        plan.setSegmentSeconds(total, at: segmentIndex)
                        editingSegment = nil
                    }
                    .disabled(!valid)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func durationWheel(value: Binding<Int>, range: Range<Int>, unit: LocalizedStringKey) -> some View {
        VStack(spacing: 2) {
            Picker("", selection: value) {
                ForEach(range, id: \.self) { number in
                    Text("\(number)")
                        .monospacedDigit()
                        .tag(number)
                }
            }
            .pickerStyle(.wheel)
            .labelsHidden()
            Text(unit)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private func recordPoint(replacing id: UUID? = nil) {
        recordingPoint = true
        perform {
            defer { recordingPoint = false }
            let position = try await camera.readTrajectoryPoint()
            if let id {
                guard let index = plan.points.firstIndex(where: { $0.id == id }) else { return }
                plan.points[index].position = position
            } else {
                plan.appendPoint(position)
            }
        }
    }

    private func run(preview: Bool) {
        let path = plan
        stopRequested = false
        activity = Activity(preview: preview, progress: .init(phase: .movingToStart))
        var recordedElapsed: TimeInterval = 0
        perform {
            defer { activity = nil }
            do {
                try await camera.runTrajectory(path, preview: preview, shouldStop: { stopRequested }) { progress in
                    activity?.progress = progress
                    if case .recording(let segment, let local, let elapsed, _) = progress.phase {
                        activity?.lastRecordingSegment = (segment, local)
                        recordedElapsed = elapsed
                    }
                }
                camera.showNotice(
                    preview ? String(localized: "trajectory.preview.complete")
                        : String(localized: "trajectory.capture.complete \(TrajectoryPlan.formatDuration(path.totalSeconds))")
                )
            } catch is CancellationError {
                camera.showNotice(
                    preview ? String(localized: "trajectory.preview.stopped")
                        : String(localized: "trajectory.capture.stopped \(TrajectoryPlan.formatClock(recordedElapsed))")
                )
            } catch {
                camera.showNotice(
                    preview ? error.localizedDescription
                        : String(localized: "trajectory.capture.interrupted \(TrajectoryPlan.formatClock(recordedElapsed)) \(error.localizedDescription)"),
                    isError: true
                )
            }
        }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard !working else { return }
        camera.dismissTransientFeedback()
        working = true
        Task { @MainActor in
            defer { working = false }
            do { try await action() }
            catch is CancellationError {}
            catch { camera.showNotice(error.localizedDescription, isError: true) }
        }
    }
}

/// 关键点菜单独立做 Equatable 隔离，避免相机状态轮询刷新父视图时导致展开中的菜单闪烁。
private struct TrajectoryKeyframeMenu: View, Equatable {
    let index: Int
    let point: TrajectoryPlan.Point
    let active: Bool
    let reached: Bool
    let working: Bool
    let canControl: Bool
    let go: () -> Void
    let update: () -> Void
    let delete: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.index == rhs.index
            && lhs.point == rhs.point
            && lhs.active == rhs.active
            && lhs.reached == rhs.reached
            && lhs.working == rhs.working
            && lhs.canControl == rhs.canControl
    }

    var body: some View {
        let tintOpacity = active ? 0.85 : (reached ? 0.36 : 0.22)
        let badge = Text("\(index + 1)")
            .font(.subheadline.weight(.bold).monospacedDigit())
            .foregroundStyle(active ? Color.black : .white)
            .frame(width: 42, height: 42)
            .adaptiveGlass(in: Circle(), tint: TrajectoryTint.keyframe.opacity(tintOpacity), interactive: true)
            .contentShape(Circle())

        if working {
            badge
                .accessibilityLabel(Text("trajectory.point.number \(index + 1)"))
                .accessibilityIdentifier("trajectory.point.\(index)")
        } else {
            Menu {
                Section(headerTitle) {
                    Button(action: go) {
                        Label("trajectory.point.go", systemImage: "scope")
                    }
                    .disabled(!canControl)

                    Button(action: update) {
                        Label("trajectory.point.update", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .disabled(!canControl)

                    Button(role: .destructive, action: delete) {
                        Label("trajectory.point.delete", systemImage: "trash")
                    }
                }
            } label: {
                badge
            }
            .consoleMenu(true, keepsOpen: false)
            .accessibilityLabel(Text("trajectory.point.number \(index + 1)"))
            .accessibilityIdentifier("trajectory.point.\(index)")
        }
    }

    private var headerTitle: String {
        let yaw = Int(point.position.yaw.rounded())
        let pitch = Int(point.position.pitch.rounded())
        return String(localized: "trajectory.point.header \(index + 1) \(yaw) \(pitch)")
    }
}
