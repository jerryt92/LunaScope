import AVFoundation
import LunaTransportApple
import LunaTransportProtocol
import OpenCineApple
import OpenCineCore
import SwiftUI

/// 取景画面正中的留空天文十字准星：中心留出空隙，避免遮挡暗弱的北极星或远景星点。
struct EquatorialReticleOverlay: View {
    let tracking: Bool

    var body: some View {
        let strokeColor = tracking ? Palette.accent.opacity(0.85) : Color.white.opacity(0.78)
        Canvas { context, size in
            let center = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
            let gap: CGFloat = 9
            let arm: CGFloat = 28
            let ringRadius: CGFloat = 19

            var path = Path()
            path.move(to: CGPoint(x: center.x - arm, y: center.y))
            path.addLine(to: CGPoint(x: center.x - gap, y: center.y))
            path.move(to: CGPoint(x: center.x + gap, y: center.y))
            path.addLine(to: CGPoint(x: center.x + arm, y: center.y))
            path.move(to: CGPoint(x: center.x, y: center.y - arm))
            path.addLine(to: CGPoint(x: center.x, y: center.y - gap))
            path.move(to: CGPoint(x: center.x, y: center.y + gap))
            path.addLine(to: CGPoint(x: center.x, y: center.y + arm))

            let ringRect = CGRect(
                x: center.x - ringRadius,
                y: center.y - ringRadius,
                width: ringRadius * 2,
                height: ringRadius * 2
            )
            let ring = Path(ellipseIn: ringRect)

            context.stroke(path, with: .color(.black.opacity(0.55)), lineWidth: 2.6)
            context.stroke(ring, with: .color(.black.opacity(0.45)), lineWidth: 2.2)
            context.stroke(path, with: .color(strokeColor), lineWidth: 1.2)
            context.stroke(ring, with: .color(strokeColor.opacity(0.72)), lineWidth: 1.0)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// 赤道仪开启后的全局悬浮球：可拖动并自动贴边，点击任意时刻弹出赤道仪抽屉。
struct EquatorialFloatingBall: View {
    let status: EquatorialTrackingStatus?
    let starting: Bool
    let action: () -> Void

    @AppStorage("equatorial.ball.leading") private var snapsLeading = false
    @AppStorage("equatorial.ball.yRatio") private var verticalRatio = 0.36
    @State private var dragTranslation: CGSize = .zero
    @State private var isDragging = false

    private static let diameter: CGFloat = 58
    private static let edgeMargin: CGFloat = 12
    /// 避开顶部导航栏与底部 TabBar 的安全余量。
    private static let topClearance: CGFloat = 58
    private static let bottomClearance: CGFloat = 68

    private var highlightTint: Color {
        if let status {
            if status.isNudging { return .orange }
            if let remaining = status.remainingSeconds, remaining < 900 { return .orange }
        }
        return Palette.accent
    }

    var body: some View {
        GeometryReader { geometry in
            let bounds = safeAnchorBounds(in: geometry.size, safeArea: geometry.safeAreaInsets)
            let resting = restingPoint(in: bounds)
            let currentX = min(
                max(bounds.minX, resting.x + dragTranslation.width),
                bounds.maxX
            )
            let currentY = min(
                max(bounds.minY, resting.y + dragTranslation.height),
                bounds.maxY
            )

            ballButton
                .position(x: currentX, y: currentY)
                .highPriorityGesture(
                    DragGesture(minimumDistance: 10)
                        .onChanged { value in
                            isDragging = true
                            dragTranslation = value.translation
                        }
                        .onEnded { value in
                            let endX = resting.x + value.translation.width
                            let endY = min(max(bounds.minY, resting.y + value.translation.height), bounds.maxY)
                            let midX = (bounds.minX + bounds.maxX) * 0.5
                            let spanY = max(1, bounds.maxY - bounds.minY)
                            withAnimation(.snappy(duration: 0.26)) {
                                snapsLeading = endX < midX
                                verticalRatio = Double((endY - bounds.minY) / spanY)
                                dragTranslation = .zero
                                isDragging = false
                            }
                        }
                )
        }
        .ignoresSafeArea()
    }

    private var ballButton: some View {
        let tint = highlightTint
        return Button(action: action) {
            ZStack {
                Circle()
                    .fill(Palette.panel.opacity(0.92))
                    .shadow(color: .black.opacity(0.42), radius: 10, y: 4)
                    .overlay {
                        Circle()
                            .strokeBorder(tint.opacity(isDragging ? 0.95 : 0.72), lineWidth: 1.8)
                    }

                if starting || status == nil {
                    VStack(spacing: 3) {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(tint)
                        Text("equatorial.status.trackingBadge")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    .padding(.horizontal, 5)
                } else if let status {
                    TimelineView(.periodic(from: status.startedAt, by: 1)) { context in
                        let elapsed = max(0, context.date.timeIntervalSince(status.startedAt))
                        VStack(spacing: 2) {
                            HStack(spacing: 3) {
                                Circle()
                                    .fill(tint)
                                    .frame(width: 5, height: 5)
                                Image(systemName: "moon.stars.fill")
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundStyle(tint)
                            }
                            Text(Self.compactClock(elapsed))
                                .font(.system(size: 10, weight: .bold, design: .rounded).monospacedDigit())
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .minimumScaleFactor(0.72)
                        }
                        .padding(.horizontal, 5)
                    }
                }
            }
            .frame(width: Self.diameter, height: Self.diameter)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .scaleEffect(isDragging ? 1.06 : 1.0)
        .accessibilityLabel(Text("equatorial.floatingBall.label"))
        .accessibilityValue(Text(status?.rate.shortTitle ?? String(localized: "equatorial.status.trackingBadge")))
        .accessibilityIdentifier("equatorial.floatingBall")
    }

    private func safeAnchorBounds(in size: CGSize, safeArea: EdgeInsets) -> CGRect {
        let radius = Self.diameter * 0.5
        let minX = safeArea.leading + Self.edgeMargin + radius
        let maxX = max(minX, size.width - safeArea.trailing - Self.edgeMargin - radius)
        let minY = safeArea.top + Self.topClearance + radius
        let maxY = max(minY, size.height - safeArea.bottom - Self.bottomClearance - radius)
        return CGRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
    }

    private func restingPoint(in bounds: CGRect) -> CGPoint {
        let clampedRatio = min(1, max(0, CGFloat(verticalRatio)))
        let x = snapsLeading ? bounds.minX : bounds.maxX
        let y = bounds.minY + bounds.height * clampedRatio
        return CGPoint(x: x, y: y)
    }

    private static func compactClock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let hours = total / 3_600
        let minutes = (total % 3_600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }
}

/// 全局赤道仪抽屉：校准极轴并开启/调节赤道仪追踪，拍摄由其他功能页面负责。
struct EquatorialMountDrawer: View {
    let camera: CameraController
    let openConnection: () -> Void

    @AppStorage("equatorial.reticle") private var showsEquatorialReticle = true
    @GestureState private var isAdjustingZoom = false
    @State private var displaysPreview = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    private enum DrawerLayout {
        static let spacing: CGFloat = 10
        static let padding: CGFloat = 12
        static let joystick: CGFloat = 116
        static let controlSize: CGFloat = 32
        static let previewStageAspect = CGSize(width: 4, height: 3)
        static let maximumSidebarWidth: CGFloat = 430
        static let minimumSidebarWidth: CGFloat = 330
    }

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                let landscape = verticalSizeClass == .compact || geometry.size.width > geometry.size.height * 1.15
                if landscape {
                    landscapeContent(in: geometry.size)
                } else {
                    portraitContent(in: geometry.size)
                }
            }
            .foregroundStyle(.white)
            .background(Palette.background.ignoresSafeArea())
            .navigationTitle("features.equatorial.title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("common.close", systemImage: "xmark") {
                        camera.releaseGimbal()
                        dismiss()
                    }
                    .labelStyle(.iconOnly)
                    .accessibilityIdentifier("equatorial.drawer.close")
                }
            }
            .overlay {
                ConsoleNoticeOverlay(camera: camera)
            }
        }
        .tint(Palette.accent)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationCompactAdaptation(.sheet)
        .onAppear {
            displaysPreview = true
        }
        .onDisappear {
            displaysPreview = false
            camera.releaseGimbal()
        }
        .onChange(of: scenePhase) { _, next in
            if next != .active { camera.releaseGimbal() }
        }
    }

    private func portraitContent(in size: CGSize) -> some View {
        let contentWidth = max(1, size.width - 2 * DrawerLayout.padding)
        let showsZoom = camera.connected && camera.zoomLimits?.offersChoice == true
        let zoomReserve = showsZoom ? ConsoleZoomControls.barHeight + DrawerLayout.spacing : 0
        // 给底部校准/追踪卡片留出完整空间，使常规机型无需滚动即可同时看到准星取景与摇杆控制。
        let naturalPreviewHeight = contentWidth * 3 / 4
        let availableForPreview = max(168, size.height - 270 - zoomReserve - 2 * DrawerLayout.padding)
        let previewHeight = min(naturalPreviewHeight, availableForPreview)

        return ScrollView(.vertical) {
            VStack(spacing: DrawerLayout.spacing) {
                drawerViewfinder(maxWidth: contentWidth)
                    .frame(maxWidth: .infinity)
                    .frame(height: previewHeight)

                if showsZoom, let limits = camera.zoomLimits {
                    ConsoleZoomControls(camera: camera, limits: limits, gestureActive: $isAdjustingZoom)
                }

                EquatorialMountPanel(camera: camera, isAdjustingZoom: isAdjustingZoom) {
                    joystick
                }
            }
            .padding(DrawerLayout.padding)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func landscapeContent(in size: CGSize) -> some View {
        let contentWidth = max(1, size.width - 2 * DrawerLayout.padding)
        let contentHeight = max(1, size.height - 2 * DrawerLayout.padding)
        let availableWidth = max(1, contentWidth - DrawerLayout.spacing)
        let preferredPanelWidth = min(
            DrawerLayout.maximumSidebarWidth,
            max(DrawerLayout.minimumSidebarWidth, availableWidth * 0.46)
        )
        let panelWidth = min(availableWidth * 0.54, preferredPanelWidth)
        let previewWidth = max(1, availableWidth - panelWidth)
        let showsZoom = camera.connected && camera.zoomLimits?.offersChoice == true
        let zoomBand = showsZoom ? ConsoleZoomControls.barHeight + DrawerLayout.spacing : 0
        let previewMaxHeight = max(1, contentHeight - zoomBand)
        let stage = AVMakeRect(
            aspectRatio: DrawerLayout.previewStageAspect,
            insideRect: CGRect(x: 0, y: 0, width: previewWidth, height: previewMaxHeight)
        )

        return HStack(alignment: .top, spacing: DrawerLayout.spacing) {
            VStack(spacing: DrawerLayout.spacing) {
                drawerViewfinder(maxWidth: previewWidth)
                    .frame(maxWidth: .infinity)
                    .frame(height: stage.height)
                if showsZoom, let limits = camera.zoomLimits {
                    ConsoleZoomControls(camera: camera, limits: limits, gestureActive: $isAdjustingZoom)
                }
            }
            .frame(width: previewWidth, height: contentHeight, alignment: .top)

            ScrollView(.vertical) {
                EquatorialMountPanel(camera: camera, isAdjustingZoom: isAdjustingZoom) {
                    joystick
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(width: panelWidth, height: contentHeight, alignment: .top)
        }
        .padding(DrawerLayout.padding)
    }

    private var joystick: some View {
        let unavailable = camera.gimbalSleeping || camera.continuousShooting
        let disabled = isAdjustingZoom || camera.shootingControlsUnavailable
        return GimbalPad(move: camera.moveGimbal, release: camera.releaseGimbal, nudge: camera.nudgeGimbal)
            .frame(width: DrawerLayout.joystick, height: DrawerLayout.joystick)
            .disabled(unavailable || disabled)
            .opacity(disabled || unavailable ? 0.5 : 1)
            .accessibilityIdentifier("equatorial.gimbal.pad")
    }

    private func drawerViewfinder(maxWidth: CGFloat) -> some View {
        GeometryReader { proxy in
            let slot = CGRect(
                x: 0,
                y: 0,
                width: min(maxWidth, proxy.size.width),
                height: max(1, proxy.size.height)
            )
            let stage = AVMakeRect(aspectRatio: DrawerLayout.previewStageAspect, insideRect: slot)
            viewfinderStage(size: CGSize(width: stage.width, height: stage.height))
                .frame(width: stage.width, height: stage.height)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transaction { $0.animation = nil }
        }
    }

    private func viewfinderStage(size: CGSize) -> some View {
        let stage = CGRect(origin: .zero, size: size)
        let picture = AVMakeRect(aspectRatio: displayPreviewAspect, insideRect: stage)
        return ZStack(alignment: .topLeading) {
            Color.black
            viewfinderPicture(in: CGSize(width: picture.width, height: picture.height))
                .frame(width: picture.width, height: picture.height)
                .position(x: picture.midX, y: picture.midY)
        }
        .frame(width: size.width, height: size.height)
        .overlay(alignment: .topTrailing) {
            reticleButton
                .padding(DrawerLayout.padding)
        }
        .overlay {
            if !camera.connected {
                VStack(spacing: 10) {
                    Button(action: openConnection) {
                        Label("feature.connection.title", systemImage: "antenna.radiowaves.left.and.right")
                            .font(.headline)
                            .foregroundStyle(Color(uiColor: .systemBackground))
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("equatorial.connection.open")

                    Text(camera.statusTitle)
                        .font(.footnote)
                        .foregroundStyle(Palette.secondary)
                }
                .multilineTextAlignment(.center)
                .padding(DrawerLayout.padding)
            }
        }
        .clipped()
    }

    private func viewfinderPicture(in size: CGSize) -> some View {
        let previewWorking = camera.connected && (camera.busy || camera.showsParameterWorkingIndicator || camera.processingCapture)
        let previewInterrupted = camera.pictureStalled && !previewWorking
        return ZStack {
            Palette.preview
            if displaysPreview || camera.pictureInPicture.isActive {
                rotatedPreviewContent(in: size) {
                    PreviewSurface(layer: camera.preview.displayLayer, pictureInPicture: camera.pictureInPicture)
                        .accessibilityHidden(true)
                }
            }

            if camera.pictureInPicture.isActive {
                Color.black
                Image(systemName: "pip.fill")
                    .font(.system(size: 32, weight: .light))
                    .foregroundStyle(.white)
                    .accessibilityLabel("console.preview.pipActive")
            } else if !camera.pictureReady || previewInterrupted {
                Color.black.opacity(camera.pictureReady ? 0.6 : 0)
                if camera.connected && !previewWorking {
                    VStack(spacing: 8) {
                        Image(systemName: previewInterrupted ? "video.slash" : "viewfinder")
                            .font(.system(size: 24, weight: .light))
                            .foregroundStyle(Palette.secondary)
                            .accessibilityHidden(true)
                        Text(previewInterrupted ? LocalizedStringKey("console.preview.interrupted") : LocalizedStringKey("console.preview.waiting"))
                            .font(.subheadline.weight(.medium))
                        if previewInterrupted || camera.restartingPreview {
                            Button("console.preview.restart", action: camera.restartPreview)
                                .buttonStyle(.bordered)
                                .disabled(camera.restartingPreview || camera.recording)
                        }
                    }
                    .multilineTextAlignment(.center)
                    .padding(DrawerLayout.padding)
                }
            } else {
                rotatedPreviewContent(in: size) {
                    ConsolePreviewGestures(camera: camera)
                }
                if showsEquatorialReticle {
                    EquatorialReticleOverlay(tracking: camera.equatorialTracking)
                }
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
    }

    private func rotatedPreviewContent<Content: View>(
        in displaySize: CGSize,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let degrees = camera.previewRotationDegrees
        let bufferSize = camera.previewRotationSwapsAspect
            ? CGSize(width: displaySize.height, height: displaySize.width)
            : displaySize
        return content()
            .frame(width: bufferSize.width, height: bufferSize.height)
            .rotationEffect(.degrees(Double(degrees)))
            .frame(width: displaySize.width, height: displaySize.height)
    }

    private var sourcePreviewAspect: CGSize {
        let stream = camera.streamPreviewSize
        if stream.width > 1, stream.height > 1 { return stream }
        let raster = camera.previewSize
        if raster.width > 1, raster.height > 1 { return raster }
        return CGSize(width: 4, height: 3)
    }

    private var displayPreviewAspect: CGSize {
        let source = sourcePreviewAspect
        if camera.previewRotationSwapsAspect {
            return CGSize(width: source.height, height: source.width)
        }
        return source
    }

    private var reticleButton: some View {
        let title: LocalizedStringKey = showsEquatorialReticle
            ? "equatorial.reticle.hide" : "equatorial.reticle.show"
        return Button {
            showsEquatorialReticle.toggle()
        } label: {
            Label(title, systemImage: "plus.viewfinder")
                .labelStyle(.iconOnly)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(showsEquatorialReticle ? Palette.accent : .white)
                .frame(width: DrawerLayout.controlSize, height: DrawerLayout.controlSize)
                .background(.black.opacity(0.7), in: Circle())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
        .accessibilityIdentifier("equatorial.reticle.toggle")
    }
}

struct EquatorialMountPanel<JoystickView: View>: View {
    let camera: CameraController
    let isAdjustingZoom: Bool
    @ViewBuilder let joystick: () -> JoystickView

    @AppStorage("equatorial.calibration") private var savedCalibrationData = Data()
    @AppStorage("equatorial.rate") private var savedRateRaw = EquatorialTrackingRate.sidereal.rawValue
    @AppStorage("equatorial.method") private var savedMethodRaw = EquatorialCalibrationMethod.directPole.rawValue
    @AppStorage("equatorial.hemisphere") private var savedHemisphereRaw = EquatorialHemisphere.north.rawValue
    @AppStorage("equatorial.facing") private var savedFacingRaw = EquatorialCardinalDirection.north.rawValue
    @AppStorage("equatorial.latitude") private var savedLatitude = EquatorialCalibration.defaultLatitudeDegrees

    @State private var storedCalibration: EquatorialCalibration?
    @State private var isRecalibrating = false
    @State private var working = false
    @State private var showsLatitudeSheet = false
    @State private var confirmsClear = false

    private var selectedRate: EquatorialTrackingRate {
        EquatorialTrackingRate(rawValue: savedRateRaw) ?? .sidereal
    }

    private var selectedMethod: EquatorialCalibrationMethod {
        EquatorialCalibrationMethod(rawValue: savedMethodRaw) ?? .directPole
    }

    private var selectedHemisphere: EquatorialHemisphere {
        EquatorialHemisphere(rawValue: savedHemisphereRaw) ?? .north
    }

    private var selectedFacing: EquatorialCardinalDirection {
        EquatorialCardinalDirection(rawValue: savedFacingRaw) ?? .north
    }

    /// 绑定当前已选相机的有效校准；未连接但已有存档时仅用于识别「换了另一台相机」。
    private var activeCalibration: EquatorialCalibration? {
        guard let storedCalibration,
              storedCalibration.matches(cameraID: camera.selectedCamera?.id) else {
            return nil
        }
        return storedCalibration
    }

    private var hasOtherCameraCalibration: Bool {
        guard camera.connected, let storedCalibration else { return false }
        return !storedCalibration.matches(cameraID: camera.selectedCamera?.id)
    }

    private var showingCalibrationSetup: Bool {
        !camera.equatorialTracking && !camera.equatorialStarting && (activeCalibration == nil || isRecalibrating)
    }

    private var canOperateGimbal: Bool {
        camera.canCalibrateEquatorial && !working && !isAdjustingZoom
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if showingCalibrationSetup {
                calibrationSection
            } else if let calibration = activeCalibration {
                trackingSection(calibration: calibration)
            }
        }
        .padding(12)
        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(Palette.border) }
        .onAppear {
            storedCalibration = EquatorialCalibration.load(savedCalibrationData)
        }
        .sheet(isPresented: $showsLatitudeSheet) {
            latitudeEditorSheet
        }
        .alert("equatorial.clear.title", isPresented: $confirmsClear) {
            Button("equatorial.clear.confirm", role: .destructive) {
                clearCalibration()
            }
            Button("common.cancel", role: .cancel) {}
        } message: {
            Text("equatorial.clear.message")
        }
    }

    // MARK: - 第一步：手动校准极轴

    private var calibrationSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Label("equatorial.calibrate.stepTitle", systemImage: "scope")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Spacer(minLength: 4)
                methodPicker
            }

            if hasOtherCameraCalibration {
                Text("equatorial.otherCamera")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            if selectedMethod == .directPole {
                directPoleControls
            } else {
                cardinalAzimuthControls
            }

            Rectangle()
                .fill(Palette.border)
                .frame(height: 1)
                .accessibilityHidden(true)

            if camera.connected {
                HStack(alignment: .center, spacing: 10) {
                    joystick()
                    calibrationActions
                        .frame(maxWidth: .infinity)
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    rateBar
                    Button {} label: {
                        Label("equatorial.calibrate.connectFirst", systemImage: "scope")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 42)
                    }
                    .buttonStyle(.glass)
                    .disabled(true)
                    .accessibilityIdentifier("equatorial.calibrate.confirm")
                }
            }
        }
    }

    private var methodPicker: some View {
        HStack(spacing: 4) {
            methodPill(.directPole, title: "equatorial.method.directPole", identifier: "equatorial.method.directPole")
            methodPill(.cardinalAzimuth, title: "equatorial.method.cardinal", identifier: "equatorial.method.cardinal")
        }
        .padding(3)
        .background(Palette.field, in: Capsule())
    }

    private func methodPill(
        _ method: EquatorialCalibrationMethod, title: LocalizedStringKey, identifier: String
    ) -> some View {
        let selected = selectedMethod == method
        return Button {
            savedMethodRaw = method.rawValue
        } label: {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(selected ? Color.black : Palette.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(selected ? Palette.accent : .clear, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(working)
        .accessibilityIdentifier(identifier)
    }

    private var directPoleControls: some View {
        HStack(alignment: .center, spacing: 10) {
            Text(selectedHemisphere == .north
                 ? LocalizedStringKey("equatorial.guide.directNorth")
                 : LocalizedStringKey("equatorial.guide.directSouth"))
                .font(.caption)
                .foregroundStyle(Palette.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            Menu {
                ForEach(EquatorialHemisphere.allCases, id: \.self) { hemisphere in
                    Button {
                        savedHemisphereRaw = hemisphere.rawValue
                    } label: {
                        menuChoice(hemisphere.poleTitle, selected: selectedHemisphere == hemisphere)
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(selectedHemisphere.poleTitle)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Palette.accent)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(Palette.secondary)
                }
                .padding(.horizontal, 10)
                .frame(minHeight: 32)
                .background(Palette.field, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .consoleMenu(!working, keepsOpen: false)
            .accessibilityIdentifier("equatorial.pole.menu")
        }
    }

    private var cardinalAzimuthControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("equatorial.guide.cardinal")
                .font(.caption)
                .foregroundStyle(Palette.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 6) {
                Menu {
                    ForEach(EquatorialCardinalDirection.allCases, id: \.self) { direction in
                        Button {
                            savedFacingRaw = direction.rawValue
                        } label: {
                            menuChoice(direction.title, selected: selectedFacing == direction)
                        }
                    }
                } label: {
                    ConsoleMenuLabel(title: "equatorial.facing.label", value: selectedFacing.title)
                }
                .consoleMenu(!working, keepsOpen: false)
                .accessibilityIdentifier("equatorial.facing.menu")

                Button {
                    showsLatitudeSheet = true
                } label: {
                    ConsoleMenuLabel(title: "equatorial.latitude.label", value: latitudeSummary)
                }
                .buttonStyle(.plain)
                .disabled(working)
                .accessibilityIdentifier("equatorial.latitude.open")
            }
        }
    }

    private var latitudeSummary: String {
        let deg = savedLatitude.formatted(.number.precision(.fractionLength(0...1)))
        return "\(selectedHemisphere.hemisphereTitle) \(deg)°"
    }

    private var calibrationActions: some View {
        VStack(spacing: 8) {
            Button {
                calibrateNow()
            } label: {
                HStack(spacing: 6) {
                    if working {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.black)
                    } else {
                        Image(systemName: "checkmark.circle.fill")
                    }
                    Text("equatorial.calibrate.confirm")
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 48)
            }
            .buttonStyle(.glassProminent)
            .tint(Palette.accent)
            .disabled(!canOperateGimbal)
            .accessibilityIdentifier("equatorial.calibrate.confirm")

            if camera.gimbalSleeping {
                Button("console.gimbal.wake", systemImage: "sun.max", action: camera.wakeGimbal)
                    .font(.caption.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .buttonStyle(.glass)
                    .accessibilityIdentifier("equatorial.gimbal.wake")
            } else {
                HStack(spacing: 8) {
                    Button {
                        camera.aimGimbal(recenter: true)
                    } label: {
                        Label("console.gimbal.center", systemImage: "scope")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .frame(maxWidth: .infinity, minHeight: 40)
                    }
                    .buttonStyle(.glass)
                    .disabled(!canOperateGimbal)
                    .accessibilityIdentifier("equatorial.gimbal.center")

                    if isRecalibrating, activeCalibration != nil {
                        Button {
                            isRecalibrating = false
                        } label: {
                            Text("common.cancel")
                                .font(.caption.weight(.semibold))
                                .frame(minWidth: 60, minHeight: 40)
                        }
                        .buttonStyle(.glass)
                        .disabled(working)
                        .accessibilityIdentifier("equatorial.calibrate.cancel")
                    }
                }
            }
        }
        .frame(minHeight: 112, alignment: .center)
    }

    // MARK: - 第二步：开启全局赤道追踪（拍摄由其他页面负责）

    private func trackingSection(calibration: EquatorialCalibration) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            trackingHeader(calibration: calibration)
            rateBar

            if camera.connected {
                Rectangle()
                    .fill(Palette.border)
                    .frame(height: 1)
                    .accessibilityHidden(true)

                HStack(alignment: .center, spacing: 10) {
                    joystick()
                    trackingActions(calibration: calibration)
                        .frame(maxWidth: .infinity)
                }
            }
        }
    }

    @ViewBuilder
    private func trackingHeader(calibration: EquatorialCalibration) -> some View {
        if let status = camera.equatorialStatus, camera.equatorialTracking {
            HStack(spacing: 8) {
                if status.isNudging {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(Color.orange)
                            .frame(width: 7, height: 7)
                        Text("equatorial.status.nudging")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                } else {
                    TimelineView(.periodic(from: status.startedAt, by: 1)) { context in
                        let elapsed = max(0, context.date.timeIntervalSince(status.startedAt))
                        HStack(spacing: 6) {
                            Circle()
                                .fill(Palette.accent)
                                .frame(width: 7, height: 7)
                            Text("equatorial.status.trackingTime \(TrajectoryPlan.formatClock(elapsed))")
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                    }
                }

                Spacer(minLength: 4)
                remainingTravelBadge(seconds: status.remainingSeconds)
            }
            .accessibilityIdentifier("equatorial.status.active")
        } else {
            let elevation = Int(calibration.poleElevationDegrees.rounded())
            let polePosition = calibration.visiblePolePosition()
            HStack(spacing: 8) {
                Menu {
                    if polePosition != nil {
                        Button {
                            goToPole(calibration)
                        } label: {
                            Label("equatorial.calibration.goToPole", systemImage: "scope")
                        }
                        .disabled(!canOperateGimbal)
                    }

                    Button {
                        isRecalibrating = true
                    } label: {
                        Label("equatorial.calibration.recalibrate", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .disabled(working)

                    Button(role: .destructive) {
                        confirmsClear = true
                    } label: {
                        Label("equatorial.calibration.clear", systemImage: "trash")
                    }
                    .disabled(working)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.caption)
                            .foregroundStyle(Palette.accent)
                        Text("equatorial.calibration.ready \(calibration.hemisphere.poleTitle) \(elevation)")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(Palette.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .contentShape(Capsule())
                }
                .consoleMenu(!working, keepsOpen: false)
                .accessibilityIdentifier("equatorial.calibration.menu")

                Spacer(minLength: 4)

                Text("equatorial.guide.readyToTrack")
                    .font(.caption2)
                    .foregroundStyle(Palette.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.trailing)
                    .minimumScaleFactor(0.8)
            }
        }
    }

    @ViewBuilder
    private func remainingTravelBadge(seconds: TimeInterval?) -> some View {
        if let seconds {
            let clamped = max(0, Int(seconds.rounded()))
            let low = clamped < 900
            Text("equatorial.remaining \(TrajectoryPlan.formatDuration(clamped))")
                .font(.caption2.weight(.medium).monospacedDigit())
                .foregroundStyle(low ? Color.orange : Palette.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .accessibilityIdentifier("equatorial.remaining")
        } else {
            Text("equatorial.remaining.unlimited")
                .font(.caption2.weight(.medium))
                .foregroundStyle(Palette.secondary)
                .lineLimit(1)
                .accessibilityIdentifier("equatorial.remaining")
        }
    }

    private var rateBar: some View {
        let activeRate = camera.equatorialStatus?.rate ?? selectedRate
        return HStack(spacing: 6) {
            ForEach(EquatorialTrackingRate.allCases, id: \.self) { rate in
                let selected = activeRate == rate
                let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
                Button {
                    savedRateRaw = rate.rawValue
                    camera.setEquatorialTrackingRate(rate)
                } label: {
                    Text(rate.shortTitle)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .frame(maxWidth: .infinity, minHeight: 32)
                        .background(selected ? Palette.accent : Palette.field, in: shape)
                        .overlay {
                            if !selected { shape.strokeBorder(Palette.border) }
                        }
                        .foregroundStyle(selected ? Color.black : .white)
                        .contentShape(shape)
                }
                .buttonStyle(.plain)
                .disabled(working || camera.equatorialStarting)
                .accessibilityLabel(rate.title)
                .accessibilityIdentifier("equatorial.rate.\(rate.rawValue)")
            }
        }
    }

    private func trackingActions(calibration: EquatorialCalibration) -> some View {
        let trackingOrStarting = camera.equatorialTracking || camera.equatorialStarting
        return VStack(spacing: 8) {
            if trackingOrStarting {
                Button {
                    camera.stopEquatorialTracking()
                } label: {
                    HStack(spacing: 6) {
                        if camera.equatorialStarting {
                            ProgressView().controlSize(.small).tint(.white)
                        } else {
                            Image(systemName: "stop.fill")
                        }
                        Text("equatorial.action.stop")
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 48)
                }
                .buttonStyle(.glassProminent)
                .tint(.red)
                .accessibilityIdentifier("equatorial.stop")

                Text("equatorial.guide.globalShooting")
                    .font(.caption2)
                    .foregroundStyle(Palette.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
            } else {
                Button {
                    camera.startEquatorialTracking(using: calibration, rate: selectedRate)
                } label: {
                    Label("equatorial.action.start", systemImage: "moon.stars.fill")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity, minHeight: 48)
                }
                .buttonStyle(.glassProminent)
                .tint(Palette.accent)
                .disabled(working || isAdjustingZoom || !camera.canStartEquatorialTracking)
                .accessibilityIdentifier("equatorial.start")

                if camera.gimbalSleeping {
                    Button("console.gimbal.wake", systemImage: "sun.max", action: camera.wakeGimbal)
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .buttonStyle(.glass)
                        .accessibilityIdentifier("equatorial.gimbal.wake")
                } else {
                    Button {
                        camera.aimGimbal(recenter: true)
                    } label: {
                        Label("console.gimbal.center", systemImage: "scope")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .frame(maxWidth: .infinity, minHeight: 40)
                    }
                    .buttonStyle(.glass)
                    .disabled(!canOperateGimbal)
                    .accessibilityIdentifier("equatorial.gimbal.center")
                }
            }
        }
        .frame(minHeight: 112, alignment: .center)
    }

    // MARK: - 纬度编辑面板

    private var latitudeEditorSheet: some View {
        NavigationStack {
            Form {
                Section("equatorial.latitude.hemisphereSection") {
                    Picker("equatorial.latitude.hemisphereSection", selection: $savedHemisphereRaw) {
                        ForEach(EquatorialHemisphere.allCases, id: \.rawValue) { hemisphere in
                            Text(hemisphere.hemisphereTitle).tag(hemisphere.rawValue)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Section {
                    VStack(spacing: 14) {
                        Text(latitudeSummary)
                            .font(.title2.weight(.bold).monospacedDigit())
                            .foregroundStyle(Palette.accent)
                            .frame(maxWidth: .infinity, alignment: .center)

                        Slider(value: $savedLatitude, in: 0...90, step: 0.5)
                            .tint(Palette.accent)

                        HStack(spacing: 12) {
                            Button {
                                savedLatitude = max(0, (savedLatitude * 2 - 1).rounded() / 2)
                            } label: {
                                Label("-0.5°", systemImage: "minus")
                                    .labelStyle(.titleOnly)
                                    .font(.subheadline.weight(.semibold).monospacedDigit())
                                    .frame(maxWidth: .infinity, minHeight: 36)
                            }
                            .buttonStyle(.bordered)
                            .disabled(savedLatitude <= 0)

                            Button {
                                savedLatitude = min(90, (savedLatitude * 2 + 1).rounded() / 2)
                            } label: {
                                Label("+0.5°", systemImage: "plus")
                                    .labelStyle(.titleOnly)
                                    .font(.subheadline.weight(.semibold).monospacedDigit())
                                    .frame(maxWidth: .infinity, minHeight: 36)
                            }
                            .buttonStyle(.bordered)
                            .disabled(savedLatitude >= 90)
                        }
                    }
                    .padding(.vertical, 6)
                } header: {
                    Text("equatorial.latitude.degreeSection")
                } footer: {
                    Text("equatorial.latitude.footer")
                }
            }
            .navigationTitle("equatorial.latitude.sheetTitle")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("common.done") { showsLatitudeSheet = false }
                }
            }
        }
        .presentationDetents([.medium])
        .tint(Palette.accent)
    }

    // MARK: - 校准动作

    private func calibrateNow() {
        perform {
            let position = try await camera.readEquatorialGimbalPosition()
            let next: EquatorialCalibration?
            switch selectedMethod {
            case .directPole:
                next = EquatorialCalibration.directPole(position: position, hemisphere: selectedHemisphere)
            case .cardinalAzimuth:
                next = EquatorialCalibration.cardinalAzimuth(
                    position: position,
                    facing: selectedFacing,
                    hemisphere: selectedHemisphere,
                    latitudeDegrees: savedLatitude
                )
            }
            guard let calibrated = next,
                  let encoded = try? JSONEncoder().encode(calibrated) else {
                throw ControlError.gimbalPositionUnavailable
            }
            savedCalibrationData = encoded
            storedCalibration = calibrated
            isRecalibrating = false
            camera.showNotice(String(localized: "equatorial.notice.calibrated"))
        }
    }

    private func goToPole(_ calibration: EquatorialCalibration) {
        perform {
            try await camera.goToEquatorialPole(calibration)
            camera.showNotice(String(localized: "equatorial.notice.atPole"))
        }
    }

    private func clearCalibration() {
        savedCalibrationData = Data()
        storedCalibration = nil
        isRecalibrating = false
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
