import SwiftUI

/// 功能页承载独立工具与全局能力入口，沿用拍摄页的相机会话。
struct FeaturesView: View {
    let camera: CameraController
    let openConnection: () -> Void
    let openEquatorial: () -> Void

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

                Button(action: openEquatorial) {
                    HStack(spacing: 12) {
                        Label {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text("features.equatorial.title")
                                        .font(.headline)
                                        .foregroundStyle(.primary)
                                    if camera.equatorialTracking || camera.equatorialStarting {
                                        Text("equatorial.status.trackingBadge")
                                            .font(.caption2.weight(.bold))
                                            .foregroundStyle(Color.black)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .background(Color("AccentColor"), in: Capsule())
                                    }
                                }
                                Text("features.equatorial.detail")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "moon.stars.fill").foregroundStyle(.tint)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("features.equatorial")
            }
            .navigationTitle("tab.features")
        }
    }
}

#Preview { FeaturesView(camera: CameraController(), openConnection: {}, openEquatorial: {}) }
