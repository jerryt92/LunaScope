import LunaTransportApple
import SwiftUI

struct TrajectoryTimeline: View {
    let camera: CameraController
    let isAdjustingZoom: Bool

    @AppStorage("trajectory.plan") private var savedPlan = Data()
    @State private var plan = TrajectoryPlan()
    @State private var editingPoint: UUID?
    @State private var showsTiming = false
    @State private var durationDraft = ""
    @State private var intervalDraft = 5
    @State private var working = false
    @State private var stopRequested = false
    @State private var activity: Activity?
    @State private var message: String?
    @Environment(\.scenePhase) private var scenePhase

    private struct Activity {
        let preview: Bool
        var point = 0
        var frames = 0
    }

    private var canEditOnCamera: Bool { camera.canControlTrajectory && !working && !isAdjustingZoom }
    private var matchesCamera: Bool { plan.matches(cameraID: camera.selectedCamera?.id) }
    private var canRun: Bool { canEditOnCamera && matchesCamera && plan.points.count >= 2 }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            timingRow
            timeline
            actions
            if camera.connected, !plan.points.isEmpty, !matchesCamera {
                Text("trajectory.otherCamera")
                    .font(.caption)
                    .foregroundStyle(Palette.secondary)
            }
            if let message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(Palette.secondary)
                    .accessibilityIdentifier("trajectory.status")
            }
        }
        .padding(12)
        .background(Palette.field)
        .onAppear { plan = TrajectoryPlan.load(savedPlan) }
        .onChange(of: plan) { _, updated in
            if let data = try? JSONEncoder().encode(updated) { savedPlan = data }
        }
        .onDisappear { stopRequested = true }
        .onChange(of: scenePhase) { _, phase in
            // iOS can suspend the app between two frames, so end the run after the in-flight command.
            if phase == .background { stopRequested = true }
        }
        .confirmationDialog("trajectory.point.actions", isPresented: Binding(
            get: { editingPoint != nil },
            set: { if !$0 { editingPoint = nil } }
        ), titleVisibility: .visible, presenting: editingPoint) { id in
            Button("trajectory.point.go") {
                guard let point = plan.points.first(where: { $0.id == id }) else { return }
                perform { try await camera.goToTrajectoryPoint(point.position) }
            }
            .disabled(!canEditOnCamera || !matchesCamera)
            Button("trajectory.point.update") { recordPoint(replacing: id) }
                .disabled(!canEditOnCamera || !matchesCamera)
            Button("trajectory.point.delete", role: .destructive) {
                plan.points.removeAll { $0.id == id }
                message = nil
            }
            Button("common.cancel", role: .cancel) {}
        }
        .sheet(isPresented: $showsTiming) { timingEditor }
    }

    private var timingRow: some View {
        HStack {
            Button {
                durationDraft = String(plan.durationMinutes)
                intervalDraft = plan.interval
                showsTiming = true
            } label: {
                Label(String(localized: "trajectory.interval \(plan.interval)"), systemImage: "timer")
            }
            .buttonStyle(.bordered)
            .disabled(working)
            .accessibilityIdentifier("trajectory.timing")
            Spacer(minLength: 4)
            if plan.points.count >= 2 {
                let time = Duration.seconds(plan.scheduledSeconds).formatted(.units(allowed: [.hours, .minutes, .seconds],
                                                                                   width: .abbreviated))
                Text("trajectory.estimate \(time) \(plan.frameCount)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Palette.secondary)
                    .multilineTextAlignment(.trailing)
            }
        }
    }

    private var timeline: some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal) {
                HStack(spacing: 0) {
                    ForEach(Array(plan.points.enumerated()), id: \.element.id) { index, point in
                        if index > 0 {
                            Rectangle()
                                .fill(Palette.border)
                                .frame(width: 24, height: 2)
                                .accessibilityHidden(true)
                        }
                        Button {
                            editingPoint = point.id
                        } label: {
                            Text("\(index + 1)")
                                .font(.subheadline.weight(.semibold).monospacedDigit())
                                .frame(width: 44, height: 44)
                                .background(activity?.point == index ? Palette.accent : Palette.background, in: Circle())
                                .foregroundStyle(activity?.point == index ? .black : .white)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("trajectory.point.number \(index + 1)"))
                        .accessibilityIdentifier("trajectory.point.\(index)")
                        .id(point.id)
                        .disabled(working)
                    }

                    Button {
                        recordPoint()
                    } label: {
                        Label("trajectory.point.add", systemImage: "plus")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 12)
                            .frame(minHeight: 44)
                            .background(Palette.background, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(.leading, plan.points.isEmpty ? 0 : 12)
                    .disabled(!canEditOnCamera || (!plan.points.isEmpty && !matchesCamera))
                    .accessibilityIdentifier("trajectory.point.add")
                    .id("trajectory.add")
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .onChange(of: plan.points.last?.id) { _, _ in
                withAnimation { reader.scrollTo("trajectory.add", anchor: .trailing) }
            }
            .onChange(of: activity?.point) { _, index in
                if let index, plan.points.indices.contains(index) {
                    withAnimation { reader.scrollTo(plan.points[index].id, anchor: .center) }
                }
            }
        }
    }

    @ViewBuilder private var actions: some View {
        if let activity {
            HStack {
                if activity.preview {
                    Text("trajectory.preview.progress \(activity.point + 1) \(plan.points.count)")
                } else {
                    Text("trajectory.capture.progress \(activity.frames) \(plan.frameCount)")
                }
                Spacer()
                Button {
                    stopRequested = true
                } label: {
                    Label(stopRequested ? "trajectory.stopping" : "trajectory.stop", systemImage: "stop.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(stopRequested)
            }
            .font(.subheadline)
        } else {
            HStack {
                Button {
                    run(preview: true)
                } label: {
                    Label("trajectory.preview", systemImage: "play")
                }
                .buttonStyle(.bordered)
                .disabled(!canRun)
                .accessibilityIdentifier("trajectory.preview")
                Spacer()
                Button {
                    run(preview: false)
                } label: {
                    Label("trajectory.start", systemImage: "record.circle")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canRun || !camera.canPrepareTrajectory)
                .accessibilityIdentifier("trajectory.start")
            }
        }
    }

    private var chosenDuration: Int? {
        guard let value = Int(durationDraft), TrajectoryPlan.durationRange.contains(value) else { return nil }
        return value
    }

    private var timingEditor: some View {
        NavigationStack {
            Form {
                Picker("trajectory.interval.title", selection: $intervalDraft) {
                    ForEach(TrajectoryPlan.intervalChoices, id: \.self) {
                        Text("trajectory.seconds \($0)").tag($0)
                    }
                }
                LabeledContent("trajectory.duration") {
                    TextField("trajectory.duration", text: $durationDraft)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                }
                Text("trajectory.timing.hint")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .navigationTitle("trajectory.timing.title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("common.cancel") { showsTiming = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("common.done") {
                        guard let chosenDuration else { return }
                        plan.durationMinutes = chosenDuration
                        plan.interval = intervalDraft
                        showsTiming = false
                    }
                    .disabled(chosenDuration == nil)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .modifier(KeyboardDoneBar())
    }

    private func recordPoint(replacing id: UUID? = nil) {
        perform {
            let position = try await camera.readTrajectoryPoint()
            if let id {
                guard let index = plan.points.firstIndex(where: { $0.id == id }) else { return }
                plan.points[index].position = position
            } else {
                plan.points.append(.init(position: position))
            }
        }
    }

    private func run(preview: Bool) {
        let path = plan
        stopRequested = false
        activity = Activity(preview: preview)
        perform {
            defer { activity = nil }
            do {
                try await camera.runTrajectory(path, preview: preview, shouldStop: { stopRequested }) { index, frames in
                    activity?.point = index
                    activity?.frames = frames
                }
                message = preview ? String(localized: "trajectory.preview.complete")
                    : String(localized: "trajectory.capture.complete \(activity?.frames ?? 0)")
            } catch is CancellationError {
                message = preview ? String(localized: "trajectory.preview.stopped")
                    : String(localized: "trajectory.capture.stopped \(activity?.frames ?? 0)")
            } catch {
                message = String(localized: "trajectory.capture.interrupted \(activity?.frames ?? 0) \(error.localizedDescription)")
            }
        }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard !working else { return }
        message = nil
        working = true
        Task { @MainActor in
            defer { working = false }
            do { try await action() }
            catch is CancellationError {}
            catch { message = error.localizedDescription }
        }
    }
}
