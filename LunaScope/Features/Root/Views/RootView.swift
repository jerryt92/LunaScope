import SwiftUI

struct RootView: View {
    private enum RootTab: Hashable { case features, shooting, album, settings }
    private enum RootSheet: Identifiable {
        case connection, equatorial, announcement

        var id: Self { self }
    }

    let camera: CameraController
    @StateObject private var appSettings = AppSettings()
    @State private var tab: RootTab = .shooting
    @State private var sheet: RootSheet?
    @State private var shouldShowConnectionOnShootingEntry = true
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        TabView(selection: $tab) {
            FeaturesView(camera: camera, openConnection: openConnection, openEquatorial: openEquatorial)
                .environment(\.horizontalSizeClass, sizeClass)
                .tabItem { Label("tab.features", systemImage: "square.grid.2x2") }
                .tag(RootTab.features)

            NavigationStack {
                ConsoleView(camera: camera, openConnection: openConnection)
            }
            .environment(\.horizontalSizeClass, sizeClass)
            .tabItem { Label("feature.console.title", systemImage: "camera.fill") }
            .tag(RootTab.shooting)

            NavigationStack {
                CameraAlbumView(camera: camera, isActive: tab == .album, openConnection: openConnection)
                .navigationTitle("album.title")
                .navigationBarTitleDisplayMode(.inline)
            }
            .environment(\.horizontalSizeClass, sizeClass)
            .tabItem { Label("tab.album", systemImage: "photo.on.rectangle") }
            .tag(RootTab.album)

            SettingsView(openConnection: openConnection) { sheet = .announcement }
                .environmentObject(appSettings)
                .environment(\.horizontalSizeClass, sizeClass)
                .tabItem { Label("tab.settings", systemImage: "gearshape") }
                .tag(RootTab.settings)
        }
        .tabBarOnlyIfAvailable()
        // iPad 也使用底部页签，每页仍按窗口的实际宽度布局。
        .environment(\.horizontalSizeClass, .compact)
        .sheet(item: $sheet, onDismiss: showConnectionForShootingEntryIfNeeded) { presentation in
            switch presentation {
            case .connection:
                CameraConnectionDrawer(camera: camera)
            case .equatorial:
                EquatorialMountDrawer(camera: camera, openConnection: openConnection)
            case .announcement:
                AppAnnouncementView()
                    .presentationDragIndicator(.hidden)
                    .interactiveDismissDisabled()
            }
        }
        .overlay {
            if (camera.equatorialTracking || camera.equatorialStarting), sheet != .equatorial {
                EquatorialFloatingBall(
                    status: camera.equatorialStatus,
                    starting: camera.equatorialStarting,
                    action: openEquatorial
                )
                .transition(.scale(scale: 0.7).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.24), value: camera.equatorialTracking || camera.equatorialStarting)
        .onChange(of: scenePhase, initial: true) { previous, phase in
            if previous == .active && phase != .active { camera.releaseGimbal() }
            if phase == .active {
                showAnnouncementIfNeeded()
                showConnectionForShootingEntryIfNeeded()
            }
        }
        .onChange(of: tab) { _, selected in
            shouldShowConnectionOnShootingEntry = selected == .shooting
            showConnectionForShootingEntryIfNeeded()
        }
        .onChange(of: camera.connected) { _, connected in
            if connected, sheet == .connection { sheet = nil }
        }
        .onChange(of: camera.previewRestoreRequest) { _, request in
            if request != nil, !camera.isTrajectoryPresented { tab = .shooting }
        }
        .onChange(of: appSettings.parameterSavesUseICloud) { _, enabled in
            camera.configureParameterSavesICloud(enabled)
        }
    }

    private func openConnection() {
        sheet = .connection
    }

    private func openEquatorial() {
        sheet = .equatorial
    }

    private func showConnectionForShootingEntryIfNeeded() {
        // 启动声明关闭后，再处理首次进入拍摄页的连接提示。
        guard shouldShowConnectionOnShootingEntry, tab == .shooting,
              scenePhase == .active, sheet != .announcement else { return }
        shouldShowConnectionOnShootingEntry = false
        if !camera.connected, sheet == nil { openConnection() }
    }

    /// 标识与上次展示的不同时自动弹出，并记下本次标识。
    private func showAnnouncementIfNeeded() {
        let defaults = UserDefaults.standard
        let announcementID = AppAnnouncementView.announcementID
        guard defaults.string(forKey: AppAnnouncementView.lastShownDefaultsKey) != announcementID else { return }
        defaults.set(announcementID, forKey: AppAnnouncementView.lastShownDefaultsKey)
        sheet = .announcement
    }
}

#Preview { RootView(camera: CameraController()) }

private extension View {
    @ViewBuilder
    func tabBarOnlyIfAvailable() -> some View {
        if #available(iOS 18.0, *) {
            tabViewStyle(.tabBarOnly)
        } else {
            self
        }
    }
}
