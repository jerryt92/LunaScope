import Combine
import Foundation

/// 应用级跨页面偏好。
@MainActor
final class AppSettings: ObservableObject {
    private enum Key {
        static let parameterSavesUseICloud = "settings.parameterSaves.useICloud"
    }

    private enum Default {
        static let parameterSavesUseICloud = false
    }

    private let userDefaults: UserDefaults

    /// 参数保存是否存到 iCloud Drive；关闭则用本机「文件」App。
    @Published var parameterSavesUseICloud: Bool {
        didSet {
            userDefaults.set(parameterSavesUseICloud, forKey: Key.parameterSavesUseICloud)
            if parameterSavesUseICloud != oldValue {
                AppLog.event("settings.parameterSavesICloudChanged enabled=\(parameterSavesUseICloud ? "1" : "0")")
            }
        }
    }

    /// 恢复设置页相关默认值（不含已保存的参数）。
    func restoreDefaults() {
        parameterSavesUseICloud = Default.parameterSavesUseICloud
    }

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        parameterSavesUseICloud = userDefaults.object(forKey: Key.parameterSavesUseICloud) == nil
            ? Default.parameterSavesUseICloud
            : userDefaults.bool(forKey: Key.parameterSavesUseICloud)
    }
}
