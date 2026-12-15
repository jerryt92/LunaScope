import SwiftUI

extension View {
    /// iOS 26+ 使用原生 Liquid Glass；iOS 17–25 回退为半透明材质加细描边。
    @ViewBuilder
    func adaptiveGlass<S: InsettableShape>(
        in shape: S,
        tint: Color? = nil,
        interactive: Bool = false
    ) -> some View {
        if #available(iOS 26.0, *) {
            glassEffect(Self.makeGlass(tint: tint, interactive: interactive), in: shape)
        } else {
            background {
                shape.fill(.ultraThinMaterial)
                if let tint {
                    shape.fill(tint)
                }
            }
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
            }
        }
    }

    /// iOS 26+ 使用原生玻璃按钮样式；iOS 17–25 回退为标准 bordered / borderedProminent 样式。
    @ViewBuilder
    func adaptiveGlassButtonStyle(prominent: Bool = false) -> some View {
        if #available(iOS 26.0, *) {
            if prominent {
                buttonStyle(.glassProminent)
            } else {
                buttonStyle(.glass)
            }
        } else {
            if prominent {
                buttonStyle(.borderedProminent)
            } else {
                buttonStyle(.bordered)
            }
        }
    }

    /// iOS 18+ 使用 `toolbarVisibility(_:for:)`，iOS 17 回退为 `toolbar(_:for:)`。
    @ViewBuilder
    func adaptiveToolbarVisibility(_ visibility: Visibility, for bar: ToolbarPlacement) -> some View {
        if #available(iOS 18.0, *) {
            toolbarVisibility(visibility, for: bar)
        } else {
            toolbar(visibility, for: bar)
        }
    }

    @available(iOS 26.0, *)
    private static func makeGlass(tint: Color?, interactive: Bool) -> Glass {
        var glass = Glass.regular
        if let tint {
            glass = glass.tint(tint)
        }
        if interactive {
            glass = glass.interactive()
        }
        return glass
    }
}
