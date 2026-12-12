import SwiftUI

/// 滤镜编码与缩略图资源的对应关系。
enum ConsoleFilterThumbnail {
    static func assetName(for value: UInt64, labelKey: String? = nil) -> String? {
        if let labelKey {
            switch labelKey {
            case "console.settings.filterStandard": return "FilterThumbStandard"
            case "console.settings.filterLeicaNatural": return "FilterThumbLeicaNatural"
            case "console.settings.filterLeicaVivid": return "FilterThumbLeicaVivid"
            case "console.settings.filterLeicaChrome": return "FilterThumbLeicaChrome"
            case "console.settings.filterPositiveFilm": return "FilterThumbPositiveFilm"
            case "console.settings.filterGRF", "console.settings.filterNegativeFilm":
                return "FilterThumbNegativeFilm"
            case "console.settings.filterCCFilm": return "FilterThumbCCFilm"
            case "console.settings.filterNCFilm": return "FilterThumbNCFilm"
            case "console.settings.filterFresh": return "FilterThumbFresh"
            case "console.settings.filterCinematic": return "FilterThumbCinematic"
            default: break
            }
        }
        switch value {
        case 0: return "FilterThumbStandard"
        case 15: return "FilterThumbLeicaNatural"
        case 16: return "FilterThumbLeicaVivid"
        case 36: return "FilterThumbLeicaChrome"
        case 34: return "FilterThumbPositiveFilm"
        case 26: return "FilterThumbNegativeFilm"
        case 24: return "FilterThumbNCFilm"
        case 38: return "FilterThumbFresh"
        case 37: return "FilterThumbCinematic"
        default: return nil
        }
    }
}

/// 顶部参数栏的「滤镜」入口：点击弹出紧凑的缩略图面板，选中即实时预览。
struct ConsoleFilterControl: View {
    let camera: CameraController
    @State private var showsSheet = false

    var body: some View {
        if let control = camera.visibleImageControl(id: "filter") {
            let current = camera.parameters?.filter
            Button {
                showsSheet = true
            } label: {
                ConsoleMenuLabel(title: "console.settings.filter", value: current.map(control.choiceLabel))
            }
            .buttonStyle(.plain)
            .disabled(!camera.canEditShootingSettings || current == nil)
            .accessibilityIdentifier("console.settings.filter")
            .sheet(isPresented: $showsSheet) {
                ConsoleFilterSheet(camera: camera)
            }
            .onChange(of: camera.connected) {
                if !camera.connected { showsSheet = false }
            }
            .onChange(of: camera.shootingMode) {
                if camera.visibleImageControl(id: "filter") == nil { showsSheet = false }
            }
        }
    }
}

/// 滤镜缩略图横滑条与强度选择，供顶部滤镜面板与曝光控制面板共用。
struct ConsoleFilterPickerView: View {
    let control: ConsoleCameraProfile.ImageControl
    let choices: [UInt64]
    let current: UInt64?
    let strengthControl: ConsoleCameraProfile.ImageControl?
    let strengthChoices: [UInt64]
    let currentStrength: UInt64?
    let enabled: Bool
    let selectFilter: (UInt64) -> Void
    let selectStrength: (UInt64) -> Void

    private static let thumbSize: CGFloat = 56
    private static let thumbCornerRadius: CGFloat = 9

    var body: some View {
        VStack(spacing: 12) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(choices, id: \.self) { choice in
                            filterCard(choice)
                                .id(choice)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 2)
                }
                .onChange(of: current, initial: true) { _, selected in
                    if let selected {
                        withAnimation(.snappy) { proxy.scrollTo(selected, anchor: .center) }
                    }
                }
            }

            if let strengthControl, !strengthChoices.isEmpty {
                HStack(spacing: 8) {
                    Text("console.settings.filterStrength")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Palette.secondary)
                    Spacer(minLength: 4)
                    ForEach(strengthChoices, id: \.self) { level in
                        let selected = currentStrength == level
                        Button { selectStrength(level) } label: {
                            Text(strengthControl.choiceLabel(level))
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 12)
                                .frame(minWidth: 44, minHeight: 32)
                                .background(selected ? Palette.accent.opacity(0.18) : Palette.field,
                                            in: RoundedRectangle(cornerRadius: 7))
                                .overlay {
                                    if selected {
                                        RoundedRectangle(cornerRadius: 7)
                                            .strokeBorder(Palette.accent.opacity(0.6), lineWidth: 1)
                                    }
                                }
                                .foregroundStyle(selected ? Palette.accent : .white)
                        }
                        .buttonStyle(.plain)
                        .disabled(!enabled)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 14)
            }
        }
    }

    private func filterCard(_ choice: UInt64) -> some View {
        let selected = current == choice
        let labelKey = control.labels?[String(choice)]
        let assetName = ConsoleFilterThumbnail.assetName(for: choice, labelKey: labelKey)
        let shape = RoundedRectangle(cornerRadius: Self.thumbCornerRadius, style: .continuous)
        return Button {
            selectFilter(choice)
        } label: {
            VStack(spacing: 5) {
                Group {
                    if let assetName {
                        Image(assetName)
                            .resizable()
                            .scaledToFill()
                    } else {
                        ZStack {
                            Palette.field
                            Image(systemName: "camera.filters")
                                .font(.body.weight(.medium))
                                .foregroundStyle(selected ? Palette.accent : Palette.secondary)
                        }
                    }
                }
                .frame(width: Self.thumbSize, height: Self.thumbSize)
                .clipShape(shape)
                .overlay {
                    shape.strokeBorder(selected ? Palette.accent : Palette.border,
                                       lineWidth: selected ? 2 : 0.75)
                }

                Text(control.choiceLabel(choice))
                    .font(.caption2.weight(selected ? .semibold : .medium))
                    .foregroundStyle(selected ? Palette.accent : Palette.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(width: Self.thumbSize + 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// 顶部参数栏打开的滤镜选择面板：保留取景区域以便实时查看滤镜效果。
private struct ConsoleFilterSheet: View {
    let camera: CameraController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let control = camera.visibleImageControl(id: "filter") {
                    let current = camera.parameters?.filter
                    let strengthControl = current != nil ? camera.visibleImageControl(id: "filterStrength") : nil
                    let strengthChoices = strengthControl.map { camera.imageChoiceValues(for: $0) } ?? []
                    ConsoleFilterPickerView(
                        control: control,
                        choices: camera.imageChoiceValues(for: control),
                        current: current,
                        strengthControl: strengthControl,
                        strengthChoices: strengthChoices,
                        currentStrength: camera.parameters?.filterStrength,
                        enabled: camera.canEditShootingSettings && current != nil,
                        selectFilter: { camera.setImageControl(control, value: $0) },
                        selectStrength: { value in
                            if let strengthControl { camera.setImageControl(strengthControl, value: value) }
                        }
                    )
                    .padding(.vertical, 12)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity)
            .background(Palette.panel)
            .navigationTitle("console.settings.filter")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("common.done") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
        .tint(Palette.accent)
        .presentationDetents([.height(240)])
        .presentationDragIndicator(.visible)
    }
}
