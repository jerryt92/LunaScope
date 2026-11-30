import Foundation

/// 本机 Documents / iCloud Drive Documents 根路径，供预设等文件落盘。
enum ProjectFileStorage {
    static var localRoot: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    static var iCloudRoot: URL? {
        guard let identifier = Bundle.main.bundleIdentifier else { return nil }
        return FileManager.default.url(forUbiquityContainerIdentifier: "iCloud.\(identifier)")?
            .appendingPathComponent("Documents", isDirectory: true)
    }
}
