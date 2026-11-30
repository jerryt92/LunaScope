import LunaTransportProtocol
import SwiftUI

/// 参数保存列表：点击套用、拖动排序、重命名、左侧删除。保存与套用仍走控制台的相机操作队列。
struct ParameterSaveView: View {
    let camera: CameraController
    @State private var naming = false
    @State private var renaming: ParameterSave?
    @State private var name = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if !camera.isParameterSaveStorageAvailable {
                    Section {
                        ContentUnavailableView(
                            "console.parameterSaves.iCloudUnavailable.title",
                            systemImage: "icloud.slash",
                            description: Text("console.parameterSaves.iCloudUnavailable.detail")
                        )
                    }
                } else {
                    Section {
                        Button("console.parameterSaves.save", systemImage: "plus") {
                            name = ParameterSave.defaultFileName()
                            naming = true
                        }
                        .disabled(!camera.canSaveParameterSave)
                        .accessibilityIdentifier("console.parameterSaves.save")
                    } footer: {
                        Text("console.parameterSaves.detail")
                    }
                    Section {
                        if camera.parameterSaveState.saves.isEmpty {
                            ContentUnavailableView("console.parameterSaves.empty", systemImage: "slider.horizontal.3")
                        } else {
                            ForEach(camera.parameterSaveState.saves) { save in
                                saveRow(save)
                            }
                            .onMove { source, destination in
                                Task { await camera.moveParameterSaves(from: source, to: destination) }
                            }
                            .onDelete(perform: deleteSaves)
                        }
                    }
                    .environment(\.editMode, .constant(camera.parameterSaveState.saves.isEmpty ? .inactive : .active))
                }
            }
            .navigationTitle("console.parameterSaves.title")
            .navigationBarTitleDisplayMode(.inline)
            // 打开时重扫目录，文件 App 里复制进来的 JSON 会自动追加。
            .task { camera.reloadParameterSaves() }
            .refreshable { camera.reloadParameterSaves() }
            .overlay {
                ConsoleNoticeOverlay(camera: camera)
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "xmark").frame(minWidth: 44, minHeight: 44) }
                        .accessibilityLabel("common.close")
                        .accessibilityIdentifier("drawer.close")
                }
            }
            .alert("console.parameterSaves.nameTitle", isPresented: $naming) {
                TextField("console.parameterSaves.name", text: $name)
                Button("common.cancel", role: .cancel) {}
                Button("console.parameterSaves.save") { camera.saveParameterSave(name: name) }
            }
            .alert("console.parameterSaves.renameTitle", isPresented: Binding(
                get: { renaming != nil },
                set: { if !$0 { renaming = nil } }
            )) {
                TextField("console.parameterSaves.name", text: $name)
                Button("common.cancel", role: .cancel) { renaming = nil }
                Button("console.parameterSaves.rename") {
                    if let current = renaming?.name {
                        let renamed = name
                        Task { await camera.renameParameterSave(current, to: renamed) }
                    }
                    renaming = nil
                }
            }
        }
        .presentationDetents([.large])
    }

    private func saveRow(_ save: ParameterSave) -> some View {
        let canApply = camera.canEditShootingSettings
        // 重命名只走长按菜单，不再放右侧铅笔按钮。
        return row(save)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture {
                guard canApply else { return }
                // 先关界面，再让控制台按 restore 顺序下发，避免 sheet 内操作抢总线。
                dismiss()
                camera.applyParameterSave(save)
            }
            .opacity(canApply ? 1 : 0.45)
            .accessibilityIdentifier("console.parameterSaves.row")
            .accessibilityAddTraits(canApply ? .isButton : [])
            .contextMenu {
                Button("console.parameterSaves.rename", systemImage: "pencil") {
                    name = save.name
                    renaming = save
                }
            }
    }

    /// 批量删除选中的参数保存。
    private func deleteSaves(at offsets: IndexSet) {
        let names = offsets.map { camera.parameterSaveState.saves[$0].name }
        Task {
            for name in names {
                await camera.deleteParameterSave(name)
            }
        }
    }

    private func row(_ save: ParameterSave) -> some View {
        VStack(alignment: .leading, spacing: ConsoleMenuLabel.spacing) {
            if save.name.isEmpty {
                Text(save.savedAt, format: .dateTime.year().month().day().hour().minute())
            } else {
                Text(save.name)
            }
            Text(summary(save))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private func summary(_ save: ParameterSave) -> String {
        save.parameters.detailSummary(profile: camera.cameraProfile)
    }
}

#Preview { ParameterSaveView(camera: CameraController()) }
