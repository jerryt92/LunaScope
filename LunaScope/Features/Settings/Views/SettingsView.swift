import SwiftUI

struct SettingsView: View {
    let openConnection: () -> Void
    let onShowAnnouncement: () -> Void
    @EnvironmentObject private var appSettings: AppSettings

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button(action: openConnection) {
                        Label {
                            Text("feature.connection.title")
                                .foregroundStyle(.primary)
                        } icon: {
                            Image(systemName: "antenna.radiowaves.left.and.right")
                                .foregroundStyle(.tint)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("settings.connection.open")
                }

                Section {
                    Toggle(isOn: $appSettings.parameterSavesUseICloud) {
                        Label("settings.parameterSaves.iCloudSync", systemImage: "icloud")
                    }
                    .accessibilityIdentifier("settings.parameterSaves.iCloudSync")
                } footer: {
                    Text("settings.parameterSaves.iCloudSync.footer")
                }

                Section {
                    NavigationLink {
                        PermissionCheckView()
                    } label: {
                        Label("permissions.check.title", systemImage: "checkmark.shield")
                    }
                    .accessibilityIdentifier("settings.permissions")

                    NavigationLink {
                        AdvancedSettingsView()
                    } label: {
                        Label("settings.advanced.title", systemImage: "slider.horizontal.3")
                    }
                    .accessibilityIdentifier("settings.advanced")
                }

                Section {
                    Button(action: onShowAnnouncement) {
                        Label {
                            Text("settings.news.title")
                                .foregroundStyle(.primary)
                        } icon: {
                            Image(systemName: "doc.text")
                                .foregroundStyle(.tint)
                        }
                        // 纯文本按钮默认只包住文字；拉满行宽后，点这一行的空白也会打开声明。
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("settings.news.button")

                    NavigationLink {
                        AboutView()
                    } label: {
                        Label("settings.about.title", systemImage: "info.circle.fill")
                    }
                    .accessibilityIdentifier("settings.about")
                }
            }
            .navigationTitle("settings.navTitle")
        }
    }
}

#Preview {
    SettingsView(openConnection: {}, onShowAnnouncement: {})
        .environmentObject(AppSettings())
}
