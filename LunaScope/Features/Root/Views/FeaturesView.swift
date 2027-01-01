import SwiftUI

/// 功能页承载独立工具，沿用拍摄页的相机会话。
struct FeaturesView: View {
    let camera: CameraController
    let openConnection: () -> Void

    var body: some View {
        NavigationStack {
            List {
                NavigationLink {
                    ConsoleView(camera: camera, openConnection: openConnection, trajectory: true)
                        .navigationTitle("features.trajectoryDelay.title")
                        .navigationBarTitleDisplayMode(.inline)
                } label: {
                    Label {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("features.trajectoryDelay.title").font(.headline)
                            Text("features.trajectoryDelay.detail").font(.footnote).foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "point.topleft.down.to.point.bottomright.curvepath").foregroundStyle(.tint)
                    }
                }
                .accessibilityIdentifier("features.trajectoryDelay")

            }
            .navigationTitle("tab.features")
        }
    }
}

#Preview { FeaturesView(camera: CameraController(), openConnection: {}) }
