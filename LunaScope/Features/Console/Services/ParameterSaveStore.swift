import Foundation
import LunaTransportApple
import LunaTransportProtocol
import OpenCineMotion

/// 一条参数保存：文件名即身份和展示名，内容不含名字，也不绑定相机型号。
struct ParameterSave: Codable, Identifiable, Equatable {
    var id: String { name }
    let name: String
    let savedAt: Date
    let parameters: ConsoleParameters

    private static let fileStamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyyMMddHHmmss"
        return formatter
    }()

    /// 未命名时的文件名：当前语言的「拍摄参数」加本地时间，如 `拍摄参数-20261123133454`。
    static func defaultFileName(at date: Date = .now) -> String {
        let title = String(localized: "console.parameterSaves.defaultName")
        return "\(title)-\(fileStamp.string(from: date))"
    }
}

/// 参数保存的会话聚合：列表 + 云台位置 + 连拍偏好。
struct ParameterSaveState: Codable, Equatable {
    var lastPosition: ConsoleGimbalPosition?
    var saves: [ParameterSave] = []
    var continuousPhoto = false
    var continuousInterval: ConsoleShootInterval?
    var continuousGimbalReturn = true

    init(
        lastPosition: ConsoleGimbalPosition? = nil, saves: [ParameterSave] = [],
        continuousPhoto: Bool = false, continuousInterval: ConsoleShootInterval? = nil,
        continuousGimbalReturn: Bool = true
    ) {
        self.lastPosition = lastPosition
        self.saves = saves
        self.continuousPhoto = continuousPhoto
        self.continuousInterval = continuousInterval
        self.continuousGimbalReturn = continuousGimbalReturn
    }
}

/// 只保存一处云台姿态，绑定到实际回读它的相机。角度相对于机柄。
struct ConsoleGimbalPosition: Codable, Equatable {
    let cameraID: UUID
    let yaw: Double
    let pitch: Double
    let isFlipped: Bool?

    init?(cameraID: UUID, yaw: Double, pitch: Double, isFlipped: Bool? = nil) {
        guard yaw.isFinite, pitch.isFinite else { return nil }
        let limits = LunaCameraSession.motion.bounds
        let unwrapped = GimbalWaypoint.unwrapYaw(yaw, in: limits)
        guard limits.pan.contains(unwrapped), limits.tilt.contains(pitch) else { return nil }
        self.cameraID = cameraID
        self.yaw = yaw.remainder(dividingBy: 360)
        self.pitch = pitch
        self.isFlipped = isFlipped
    }

    /// 回读角度相对记忆点偏了多少度。偏航跨 ±180 时取近的一边。
    func deviation(of angle: LunaGimbalAngle) -> (yaw: Double, pitch: Double) {
        ((Double(angle.yaw) - yaw).remainder(dividingBy: 360), Double(angle.pitch) - pitch)
    }

    /// 回读角度是否就在记忆点上。只比角度：记忆点贴着行程尽头时，相机即使到了也可能一直回 grf = 1。
    func matchesAngles(
        _ angle: LunaGimbalAngle, tolerance: Double = LunaCameraSession.motion.arrivalToleranceDeg
    ) -> Bool {
        let offset = deviation(of: angle)
        return abs(offset.yaw) <= tolerance && abs(offset.pitch) <= tolerance
    }
}

/// 参数保存仓库：每条一个 JSON；云台/连拍/排序只存在 App 内偏好。
///
/// 文件：`Documents/ParameterSaves/*.json`（名=文件名）。开启 iCloud 后只认容器同名目录，
/// 不可用时不回落本地。打开列表时重扫目录，外来 JSON 自动追加。
final class ParameterSaveStore {
    enum StoreError: Error {
        /// 设置开启了 iCloud，但容器不可用（未登录 / 未配置）。
        case iCloudUnavailable
    }

    private enum Key {
        static let state = "feature.console.parameterSaves.state"
    }

    private static let folderName = "ParameterSaves"

    private let injectedDirectory: URL?
    private let defaults: UserDefaults
    private(set) var isUsingICloud: Bool
    private(set) var isStorageAvailable = true

    private static let iso8601: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(iso8601.string(from: date))
        }
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            guard let date = iso8601.date(from: raw) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid date \(raw)")
            }
            return date
        }
        return decoder
    }()

    /// 文件内容只含参数；身份就是文件名。
    private struct SaveDocument: Codable {
        let savedAt: Date
        let parameters: ConsoleParameters
    }

    /// App 内会话态：不进「文件」App。
    private struct SessionState: Codable, Equatable {
        var lastPosition: ConsoleGimbalPosition?
        var continuousPhoto = false
        var continuousInterval: ConsoleShootInterval?
        var continuousGimbalReturn = true
        var saveOrder: [String] = []
    }

    private var directory: URL? {
        if let injectedDirectory { return injectedDirectory }
        if isUsingICloud {
            return ProjectFileStorage.iCloudRoot?
                .appendingPathComponent(Self.folderName, isDirectory: true)
        }
        return ProjectFileStorage.localRoot.appendingPathComponent(Self.folderName, isDirectory: true)
    }

    init(directory: URL? = nil, useICloud: Bool = false, defaults: UserDefaults = .standard) {
        injectedDirectory = directory
        self.defaults = defaults
        isUsingICloud = useICloud
        refreshAvailability()
    }

    /// 根据设置切换存储位置；切换后调用方应重新 load。
    func configureICloud(_ enabled: Bool) {
        if enabled != isUsingICloud {
            isUsingICloud = enabled
            AppLog.event("console.parameterSaves.locationChanged icloud=\(enabled ? "1" : "0")")
        }
        refreshAvailability()
    }

    func load() throws -> ParameterSaveState {
        refreshAvailability()
        var state = readSessionState()
        guard let folder = directory else {
            if !state.saveOrder.isEmpty {
                state.saveOrder = []
                writeSessionState(state)
            }
            return ParameterSaveState(
                lastPosition: state.lastPosition,
                saves: [],
                continuousPhoto: state.continuousPhoto,
                continuousInterval: state.continuousInterval,
                continuousGimbalReturn: state.continuousGimbalReturn
            )
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let saves = readSaves(in: folder, order: state.saveOrder)
        let compactOrder = saves.map(\.name)
        if compactOrder != state.saveOrder {
            state.saveOrder = compactOrder
            writeSessionState(state)
            AppLog.event("console.parameterSaves.orderHealed count=\(compactOrder.count)")
        }
        return ParameterSaveState(
            lastPosition: state.lastPosition,
            saves: saves,
            continuousPhoto: state.continuousPhoto,
            continuousInterval: state.continuousInterval,
            continuousGimbalReturn: state.continuousGimbalReturn
        )
    }

    func save(_ state: ParameterSaveState) throws {
        refreshAvailability()
        writeSessionState(
            SessionState(
                lastPosition: state.lastPosition,
                continuousPhoto: state.continuousPhoto,
                continuousInterval: state.continuousInterval,
                continuousGimbalReturn: state.continuousGimbalReturn,
                saveOrder: state.saves.map(\.name)
            )
        )

        guard let folder = directory else {
            if state.saves.isEmpty { return }
            throw StoreError.iCloudUnavailable
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let names = state.saves.map { fileName(for: $0) }
        var keptURLs = Set<URL>()
        for (item, name) in zip(state.saves, names) {
            let url = try fileURL(named: name, in: folder)
            let document = SaveDocument(savedAt: item.savedAt, parameters: item.parameters)
            try write(document, to: url)
            keptURLs.insert(url.resolvingSymlinksInPath())
        }

        for file in saveFiles(in: folder) where !keptURLs.contains(file.resolvingSymlinksInPath()) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    // MARK: - 会话态（UserDefaults）

    private func readSessionState() -> SessionState {
        guard let data = defaults.data(forKey: Key.state) else { return SessionState() }
        do { return try Self.decoder.decode(SessionState.self, from: data) }
        catch {
            AppLog.error(error, context: "console.parameterSaves.state.decode")
            defaults.removeObject(forKey: Key.state)
            return SessionState()
        }
    }

    private func writeSessionState(_ state: SessionState) {
        do {
            defaults.set(try Self.encoder.encode(state), forKey: Key.state)
        } catch {
            AppLog.error(error, context: "console.parameterSaves.state.encode")
        }
    }

    // MARK: - 参数保存文件

    private func refreshAvailability() {
        isStorageAvailable = directory != nil
    }

    private func readSaves(in folder: URL, order: [String]) -> [ParameterSave] {
        var byName: [String: ParameterSave] = [:]
        for url in saveFiles(in: folder) {
            do {
                let document: SaveDocument = try coordinateRead(url) {
                    try Self.decoder.decode(SaveDocument.self, from: Data(contentsOf: $0))
                }
                let name = url.deletingPathExtension().lastPathComponent
                byName[name] = ParameterSave(
                    name: name, savedAt: document.savedAt, parameters: document.parameters
                )
            } catch {
                AppLog.error(error, context: "console.parameterSaves.read")
            }
        }
        var ordered: [ParameterSave] = []
        var seen = Set<String>()
        for name in order where seen.insert(name).inserted {
            if let item = byName.removeValue(forKey: name) {
                ordered.append(item)
            }
        }
        let remaining = byName.values.sorted {
            if $0.savedAt != $1.savedAt { return $0.savedAt > $1.savedAt }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        return ordered + remaining
    }

    private func saveFiles(in folder: URL) -> [URL] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey]
        let urls = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))
        return (urls ?? []).compactMap { url in
            guard url.pathExtension.lowercased() == "json",
                  let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true else { return nil }
            return url
        }
    }

    /// 文件名用条目自己的名字；空名补成「拍摄参数-当前时间」。
    private func fileName(for item: ParameterSave) -> String {
        let trimmed = sanitizedFileName(item.name)
        return trimmed.isEmpty ? ParameterSave.defaultFileName() : trimmed
    }

    private func sanitizedFileName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: "\0", with: "")
    }

    private func fileURL(named name: String, in directory: URL) throws -> URL {
        guard !name.isEmpty, !name.utf8.contains(0), !name.utf8.contains(47) else {
            throw CocoaError(.fileWriteInvalidFileName, userInfo: [NSFilePathErrorKey: name])
        }
        return directory.appending(component: name + ".json", directoryHint: .notDirectory)
    }

    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        let data = try Self.encoder.encode(value)
        try coordinateWrite(url) { try data.write(to: $0, options: .atomic) }
    }

    private func coordinateRead<T>(_ url: URL, _ body: (URL) throws -> T) throws -> T {
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var result: Result<T, Error>?
        coordinator.coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { coordinated in
            result = Result { try body(coordinated) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw CocoaError(.fileReadUnknown) }
        return try result.get()
    }

    private func coordinateWrite(_ url: URL, _ body: (URL) throws -> Void) throws {
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var result: Result<Void, Error>?
        coordinator.coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { coordinated in
            result = Result { try body(coordinated) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw CocoaError(.fileWriteUnknown) }
        try result.get()
    }
}
