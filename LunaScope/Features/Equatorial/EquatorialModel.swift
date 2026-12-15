import Foundation
import LunaTransportApple
import OpenCineMotion
import simd

enum EquatorialHemisphere: String, Codable, CaseIterable, Sendable {
    case north
    case south

    var poleTitle: String {
        switch self {
        case .north: String(localized: "equatorial.pole.north")
        case .south: String(localized: "equatorial.pole.south")
        }
    }

    var hemisphereTitle: String {
        switch self {
        case .north: String(localized: "equatorial.hemisphere.north")
        case .south: String(localized: "equatorial.hemisphere.south")
        }
    }
}

enum EquatorialCalibrationMethod: String, Codable, CaseIterable, Sendable {
    /// 直接用画面中心准星对准北极星（或南天极），不要求三脚架水平。
    case directPole
    /// 三脚架平放，镜头朝向正北或正南并输入所在地纬度（北极星被遮挡或白天时使用）。
    case cardinalAzimuth
}

enum EquatorialCardinalDirection: String, Codable, CaseIterable, Sendable {
    case north
    case south

    var title: String {
        switch self {
        case .north: String(localized: "equatorial.facing.north")
        case .south: String(localized: "equatorial.facing.south")
        }
    }
}

enum EquatorialTrackingRate: String, Codable, CaseIterable, Sendable {
    /// 恒星速 1×（86164.0905 秒一周）：深空/星空长曝光与堆栈。
    case sidereal
    /// 星景半速 0.5×：兼顾星空与地面前景。
    case halfSidereal
    /// 月球平均视运动速率（14.685°/h）：长焦追月。
    case lunar
    /// 太阳平均视运动速率（15.000°/h）：日食/日落追踪。
    case solar

    static let siderealDaySeconds = 86_164.0905

    var degreesPerSecond: Double {
        switch self {
        case .sidereal: 360.0 / Self.siderealDaySeconds
        case .halfSidereal: 180.0 / Self.siderealDaySeconds
        case .lunar: 14.685 / 3_600.0
        case .solar: 360.0 / 86_400.0
        }
    }

    var radiansPerSecond: Double {
        degreesPerSecond * .pi / 180.0
    }

    var degreesPerHour: Double {
        degreesPerSecond * 3_600.0
    }

    var title: String {
        switch self {
        case .sidereal: String(localized: "equatorial.rate.sidereal")
        case .halfSidereal: String(localized: "equatorial.rate.halfSidereal")
        case .lunar: String(localized: "equatorial.rate.lunar")
        case .solar: String(localized: "equatorial.rate.solar")
        }
    }

    var shortTitle: String {
        switch self {
        case .sidereal: String(localized: "equatorial.rate.sidereal.short")
        case .halfSidereal: String(localized: "equatorial.rate.halfSidereal.short")
        case .lunar: String(localized: "equatorial.rate.lunar.short")
        case .solar: String(localized: "equatorial.rate.solar.short")
        }
    }
}

/// 绑定到具体相机的极轴校准结果。
/// 机柄右手坐标系定义为：(X = 右 +yaw, Y = 前 yaw 0° pitch 0°, Z = 上 +pitch)。
/// 无论直瞄天极还是水平朝向加纬度，统一存为北天极单位向量 `northPoleVector`。
struct EquatorialCalibration: Codable, Equatable, Sendable {
    static let maxHorizonSeconds: TimeInterval = 12 * 3_600
    static let defaultLatitudeDegrees: Double = 35

    let cameraID: UUID
    let northPoleX: Double
    let northPoleY: Double
    let northPoleZ: Double
    let hemisphere: EquatorialHemisphere
    let method: EquatorialCalibrationMethod
    let calibratedAt: Date

    init?(
        cameraID: UUID,
        northPoleVector: SIMD3<Double>,
        hemisphere: EquatorialHemisphere,
        method: EquatorialCalibrationMethod,
        calibratedAt: Date = .now
    ) {
        guard northPoleVector.x.isFinite, northPoleVector.y.isFinite, northPoleVector.z.isFinite else {
            return nil
        }
        let length = simd_length(northPoleVector)
        guard length > 1e-6 else { return nil }
        let unit = northPoleVector / length
        self.cameraID = cameraID
        self.northPoleX = unit.x
        self.northPoleY = unit.y
        self.northPoleZ = unit.z
        self.hemisphere = hemisphere
        self.method = method
        self.calibratedAt = calibratedAt
    }

    /// 方式一：镜头已直接对准可见天极（北半球对准北极星，南半球对准南天极）。
    static func directPole(
        position: ConsoleGimbalPosition,
        hemisphere: EquatorialHemisphere,
        calibratedAt: Date = .now
    ) -> Self? {
        let aimed = Self.unitVector(yawDegrees: position.yaw, pitchDegrees: position.pitch)
        let northPole = hemisphere == .north ? aimed : -aimed
        return Self(
            cameraID: position.cameraID,
            northPoleVector: northPole,
            hemisphere: hemisphere,
            method: .directPole,
            calibratedAt: calibratedAt
        )
    }

    /// 方式二：三脚架平放，镜头朝向正北或正南，结合所在地纬度解算极轴。
    static func cardinalAzimuth(
        position: ConsoleGimbalPosition,
        facing: EquatorialCardinalDirection,
        hemisphere: EquatorialHemisphere,
        latitudeDegrees: Double,
        calibratedAt: Date = .now
    ) -> Self? {
        guard latitudeDegrees.isFinite, (0...90).contains(latitudeDegrees) else { return nil }
        let northYaw = facing == .north ? position.yaw : position.yaw + 180
        let signedLatitude = hemisphere == .north ? latitudeDegrees : -latitudeDegrees
        let northPole = Self.unitVector(yawDegrees: northYaw, pitchDegrees: signedLatitude)
        return Self(
            cameraID: position.cameraID,
            northPoleVector: northPole,
            hemisphere: hemisphere,
            method: .cardinalAzimuth,
            calibratedAt: calibratedAt
        )
    }

    var northPoleVector: SIMD3<Double> {
        let raw = SIMD3(northPoleX, northPoleY, northPoleZ)
        let len = simd_length(raw)
        return len > 1e-6 ? raw / len : SIMD3(0, 1, 0)
    }

    /// 当前半球对应的可见天极方向（北半球为北天极，南半球为南天极）。
    var visiblePoleVector: SIMD3<Double> {
        hemisphere == .north ? northPoleVector : -northPoleVector
    }

    /// 可见天极在机柄坐标系中的仰角（度）。
    var poleElevationDegrees: Double {
        let clampedZ = min(1, max(-1, visiblePoleVector.z))
        return asin(clampedZ) * 180 / .pi
    }

    /// 若可见天极落在云台物理行程内，返回可转回核对的目标姿态。
    func visiblePolePosition() -> ConsoleGimbalPosition? {
        let angles = Self.angles(from: visiblePoleVector, fallbackYawDegrees: 0)
        return ConsoleGimbalPosition(cameraID: cameraID, yaw: angles.unwrappedYaw, pitch: angles.pitch)
    }

    func matches(cameraID: UUID?) -> Bool {
        guard let cameraID else { return false }
        return self.cameraID == cameraID
    }

    /// 计算从起点 `anchor` 经过 `elapsedSeconds` 后的赤道仪追踪目标姿态；超出云台物理行程时返回 nil。
    /// 天球相对地面绕北天极 `p_N` 以右手定则旋转 `-ω·t`（即东升西落）。
    func trackedPosition(
        from anchor: ConsoleGimbalPosition,
        elapsedSeconds: TimeInterval,
        rate: EquatorialTrackingRate
    ) -> ConsoleGimbalPosition? {
        guard anchor.cameraID == cameraID, elapsedSeconds.isFinite else { return nil }
        if abs(elapsedSeconds) < 1e-9 { return anchor }

        let v0 = Self.unitVector(yawDegrees: anchor.yaw, pitchDegrees: anchor.pitch)
        let pole = northPoleVector
        let angle = rate.radiansPerSecond * elapsedSeconds
        let cosA = cos(angle)
        let sinA = sin(angle)
        let rotated = v0 * cosA - simd_cross(pole, v0) * sinA + pole * simd_dot(pole, v0) * (1 - cosA)

        let fallbackYaw = GimbalWaypoint.unwrapYaw(anchor.yaw, in: LunaCameraSession.motion.bounds)
        let angles = Self.angles(from: rotated, fallbackYawDegrees: fallbackYaw)
        return ConsoleGimbalPosition(cameraID: cameraID, yaw: angles.unwrappedYaw, pitch: angles.pitch)
    }

    /// 预估从 `start` 开始到首次触碰云台轴限位前的可追踪秒数；超过 `horizonSeconds`（如拱极星）返回 nil。
    func remainingTrackingSeconds(
        from start: ConsoleGimbalPosition,
        rate: EquatorialTrackingRate,
        horizonSeconds: TimeInterval = EquatorialCalibration.maxHorizonSeconds
    ) -> TimeInterval? {
        guard start.cameraID == cameraID, horizonSeconds > 0 else { return 0 }
        guard trackedPosition(from: start, elapsedSeconds: 0, rate: rate) != nil else { return 0 }

        let coarseStep: TimeInterval = 60
        var lastValid: TimeInterval = 0
        var cursor = coarseStep
        while cursor <= horizonSeconds {
            if trackedPosition(from: start, elapsedSeconds: cursor, rate: rate) == nil {
                return refineLimitSeconds(from: start, rate: rate, low: lastValid, high: cursor)
            }
            lastValid = cursor
            cursor += coarseStep
        }
        if lastValid < horizonSeconds,
           trackedPosition(from: start, elapsedSeconds: horizonSeconds, rate: rate) == nil {
            return refineLimitSeconds(from: start, rate: rate, low: lastValid, high: horizonSeconds)
        }
        return nil
    }

    private func refineLimitSeconds(
        from start: ConsoleGimbalPosition,
        rate: EquatorialTrackingRate,
        low: TimeInterval,
        high: TimeInterval
    ) -> TimeInterval {
        var lo = low
        var hi = high
        for _ in 0..<10 {
            let mid = (lo + hi) * 0.5
            if trackedPosition(from: start, elapsedSeconds: mid, rate: rate) != nil {
                lo = mid
            } else {
                hi = mid
            }
        }
        return lo
    }

    static func load(_ data: Data) -> Self? {
        guard !data.isEmpty,
              let decoded = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
        return Self(
            cameraID: decoded.cameraID,
            northPoleVector: SIMD3(decoded.northPoleX, decoded.northPoleY, decoded.northPoleZ),
            hemisphere: decoded.hemisphere,
            method: decoded.method,
            calibratedAt: decoded.calibratedAt
        )
    }

    static func unitVector(yawDegrees: Double, pitchDegrees: Double) -> SIMD3<Double> {
        let yaw = yawDegrees * .pi / 180.0
        let pitch = pitchDegrees * .pi / 180.0
        let cosPitch = cos(pitch)
        return SIMD3(
            cosPitch * sin(yaw),
            cosPitch * cos(yaw),
            sin(pitch)
        )
    }

    static func angles(from vector: SIMD3<Double>, fallbackYawDegrees: Double) -> (unwrappedYaw: Double, pitch: Double) {
        let length = simd_length(vector)
        guard length > 1e-9 else {
            return (GimbalWaypoint.unwrapYaw(fallbackYawDegrees, in: LunaCameraSession.motion.bounds), 0)
        }
        let unit = vector / length
        let pitch = asin(min(1, max(-1, unit.z))) * 180.0 / .pi
        let horizontal = hypot(unit.x, unit.y)
        let rawYaw: Double
        if horizontal < 1e-7 {
            rawYaw = fallbackYawDegrees.remainder(dividingBy: 360)
        } else {
            rawYaw = atan2(unit.x, unit.y) * 180.0 / .pi
        }
        let unwrappedYaw = GimbalWaypoint.unwrapYaw(rawYaw, in: LunaCameraSession.motion.bounds)
        return (unwrappedYaw, pitch)
    }
}

struct EquatorialTrackingStatus: Equatable {
    let startedAt: Date
    var rate: EquatorialTrackingRate
    var currentPosition: ConsoleGimbalPosition
    /// 距离触达云台限位的预计秒数；nil 表示超过 12 小时。
    var remainingSeconds: TimeInterval?
    /// 用户正在拨动摇杆微调构图；松手后自动按新位置继续追踪。
    var isNudging: Bool
}
