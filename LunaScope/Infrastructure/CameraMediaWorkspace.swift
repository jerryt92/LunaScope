import Foundation

nonisolated enum CameraMediaWorkspace {
    private static let folder = "LunaScope-MediaWork"
    private static let prepared: Void = removeAbandonedFiles(in: FileManager.default.temporaryDirectory)

    static func prepareAtLaunch() { _ = prepared }

    static func newURL(extension ext: String? = nil) throws -> URL {
        prepareAtLaunch()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(folder, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent(UUID().uuidString, isDirectory: ext == nil)
        return ext.map { url.appendingPathExtension($0) } ?? url
    }

    static func removeAbandonedFiles(in temporary: URL) {
        let manager = FileManager.default
        try? manager.removeItem(at: temporary.appendingPathComponent(folder, isDirectory: true))
        try? manager.removeItem(at: temporary.appendingPathComponent("LunaScope-Diagnostics", isDirectory: true))
        guard let entries = try? manager.contentsOfDirectory(at: temporary, includingPropertiesForKeys: nil) else { return }
        for entry in entries {
            let name = entry.lastPathComponent
            let stem = entry.deletingPathExtension().lastPathComponent
            let download = name.hasPrefix("CFNetworkDownload") && entry.pathExtension == "tmp"
            let legacyMedia = ["LunaScope-Download-", "LunaScope-Live-", "LunaScope-Still-", "LunaScope-"].contains {
                stem.hasPrefix($0) && UUID(uuidString: String(stem.dropFirst($0.count))) != nil
            }
            if download || legacyMedia {
                try? manager.removeItem(at: entry)
            }
        }
    }
}
