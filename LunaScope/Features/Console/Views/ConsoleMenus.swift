import SwiftUI

/// 拍摄参数栏的单选菜单。用可见状态和实际命令值比较，跳过与菜单无关的拍摄页刷新。
struct ConsoleChoiceMenu<Value: Hashable>: View, Equatable {
    struct Option: Equatable {
        let id: String
        let value: Value
        let title: String
        let selected: Bool
        let enabled: Bool

        init(id: String? = nil, value: Value, title: String, selected: Bool, enabled: Bool = true) {
            self.id = id ?? String(describing: value)
            self.value = value
            self.title = title
            self.selected = selected
            self.enabled = enabled
        }
    }

    struct ExtraAction: Equatable {
        let title: String
        var selected = false
        let perform: () -> Void

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.title == rhs.title && lhs.selected == rhs.selected
        }
    }

    let title: LocalizedStringKey
    let value: String?
    let identifier: String
    let enabled: Bool
    let camera: CameraController
    let options: [Option]
    var extraAction: ExtraAction? = nil
    let select: (Value) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.identifier == rhs.identifier && lhs.title == rhs.title && lhs.value == rhs.value
            && lhs.enabled == rhs.enabled && lhs.camera === rhs.camera
            && lhs.options == rhs.options && lhs.extraAction == rhs.extraAction
    }

    var body: some View {
        Menu {
            ForEach(options, id: \.id) { option in
                Button {
                    select(option.value)
                } label: {
                    menuChoice(option.title, selected: option.selected)
                }
                .disabled(!option.enabled)
            }
            if let extraAction {
                Button(action: extraAction.perform) {
                    menuChoice(extraAction.title, selected: extraAction.selected)
                }
            }
        } label: {
            ConsoleMenuLabel(title: title, value: value)
        }
        .consoleMenu(enabled)
        .accessibilityIdentifier(identifier)
    }
}

/// 只有当前项带勾，避免系统将其他行画成已选。
@ViewBuilder
func menuChoice(_ title: String, selected: Bool) -> some View {
    if selected {
        Label(title, systemImage: "checkmark")
    } else {
        Text(title)
    }
}

/// 菜单显示相机回读值，缺少回读时保持待确认状态。
struct ConsoleMenuLabel: View {
    static let spacing: CGFloat = 5
    static let minHeight: CGFloat = 32
    /// 每个配置项的最小宽度。放不下就换行，避免把标题挤到不可读。
    static let minItemWidth: CGFloat = 132
    let title: LocalizedStringKey
    let value: String?
    var isMenu = true

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.caption2.weight(.medium))
                .foregroundStyle(Palette.secondary)
            HStack(spacing: 3) {
                Text(value ?? "—")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(isMenu && value != nil ? Palette.accent : Palette.secondary)
                Spacer(minLength: 0)
                if isMenu {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(Palette.secondary)
                        .accessibilityHidden(true)
                }
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, minHeight: Self.minHeight, alignment: .leading)
        .background(isMenu ? Palette.field : Palette.background, in: RoundedRectangle(cornerRadius: 7))
        .contentShape(Rectangle())
    }
}

extension View {
    func consoleMenu(_ enabled: Bool, keepsOpen: Bool = true) -> some View {
        menuOrder(.fixed)
            .menuActionDismissBehavior(keepsOpen ? .disabled : .automatic)
            .disabled(!enabled)
    }
}
