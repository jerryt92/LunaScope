import Foundation
import LunaTransportApple
import OpenCineMotion

struct TrajectoryPlan: Codable, Equatable {
    static let defaultSegmentSeconds = 30
    static let segmentRange = 1...86_400
    static let segmentPresets = [10, 30, 60, 120, 300, 600, 1_800, 3_600]

    struct Point: Codable, Equatable, Identifiable {
        var id = UUID()
        var position: ConsoleGimbalPosition
        /// 从上一个关键点移动到此关键点的时长（秒）；首点不使用此值。
        var travelSeconds = TrajectoryPlan.defaultSegmentSeconds

        init(id: UUID = UUID(), position: ConsoleGimbalPosition, travelSeconds: Int = TrajectoryPlan.defaultSegmentSeconds) {
            self.id = id
            self.position = position
            self.travelSeconds = Self.clampedSeconds(travelSeconds)
        }

        private enum CodingKeys: String, CodingKey {
            case id, position, travelSeconds
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(UUID.self, forKey: .id)
            position = try container.decode(ConsoleGimbalPosition.self, forKey: .position)
            let seconds = try container.decodeIfPresent(Int.self, forKey: .travelSeconds) ?? TrajectoryPlan.defaultSegmentSeconds
            travelSeconds = Self.clampedSeconds(seconds)
        }

        private static func clampedSeconds(_ value: Int) -> Int {
            min(max(value, TrajectoryPlan.segmentRange.lowerBound), TrajectoryPlan.segmentRange.upperBound)
        }
    }

    struct Sample: Equatable {
        let position: ConsoleGimbalPosition
        let segmentIndex: Int
        let segmentProgress: Double
        let overallProgress: Double
    }

    var points: [Point] = []

    var segmentCount: Int { max(0, points.count - 1) }

    var totalSeconds: Int {
        guard points.count >= 2 else { return 0 }
        return points.dropFirst().reduce(0) { $0 + $1.travelSeconds }
    }

    func segmentSeconds(at index: Int) -> Int {
        guard index >= 0, index + 1 < points.count else { return Self.defaultSegmentSeconds }
        return points[index + 1].travelSeconds
    }

    mutating func setSegmentSeconds(_ seconds: Int, at index: Int) {
        guard index >= 0, index + 1 < points.count else { return }
        points[index + 1].travelSeconds = min(max(seconds, Self.segmentRange.lowerBound), Self.segmentRange.upperBound)
    }

    mutating func setAllSegmentSeconds(_ seconds: Int) {
        let clamped = min(max(seconds, Self.segmentRange.lowerBound), Self.segmentRange.upperBound)
        for index in points.indices.dropFirst() {
            points[index].travelSeconds = clamped
        }
    }

    mutating func appendPoint(_ position: ConsoleGimbalPosition) {
        let inherited = points.count >= 2 ? points.last?.travelSeconds ?? Self.defaultSegmentSeconds : Self.defaultSegmentSeconds
        points.append(Point(position: position, travelSeconds: inherited))
    }

    func angularDistance(atSegment index: Int) -> Double {
        guard index >= 0, index + 1 < points.count else { return 0 }
        return GimbalPath.angularDistance(Self.waypoint(points[index].position), Self.waypoint(points[index + 1].position))
    }

    /// 根据相机定点延迟间隔与视频帧率估算最终成片时长（秒）。
    func estimatedOutputSeconds(intervalMilliseconds: UInt64?, framesPerSecond: Double) -> Double? {
        guard totalSeconds > 0, let intervalMilliseconds, intervalMilliseconds > 0, framesPerSecond > 0 else { return nil }
        let frames = floor(Double(totalSeconds) * 1_000 / Double(intervalMilliseconds)) + 1
        return frames / framesPerSecond
    }

    /// 单段根据间隔与帧率估算的成片时长（秒）。
    static func estimatedOutputSeconds(
        forDurationSeconds seconds: Int, intervalMilliseconds: UInt64?, framesPerSecond: Double
    ) -> Double? {
        guard seconds > 0, let intervalMilliseconds, intervalMilliseconds > 0, framesPerSecond > 0 else { return nil }
        let frames = floor(Double(seconds) * 1_000 / Double(intervalMilliseconds))
        return frames / framesPerSecond
    }

    /// 按已过时间采样当前云台目标位置及进度。
    func sample(at elapsed: TimeInterval) throws -> Sample {
        guard points.count >= 2, totalSeconds > 0 else { throw ControlError.settingUnavailable }
        let total = Double(totalSeconds)
        let clampedElapsed = min(max(elapsed, 0), total)
        let overall = clampedElapsed / total

        var cursor = 0.0
        for index in 0..<segmentCount {
            let duration = Double(segmentSeconds(at: index))
            let end = cursor + duration
            let isLast = index == segmentCount - 1
            if clampedElapsed <= end || isLast {
                let local = duration > 0 ? min(max((clampedElapsed - cursor) / duration, 0), 1) : 1
                let position = try Self.position(from: points[index].position, to: points[index + 1].position, fraction: local)
                return Sample(position: position, segmentIndex: index, segmentProgress: local, overallProgress: overall)
            }
            cursor = end
        }
        return Sample(position: points[points.count - 1].position, segmentIndex: segmentCount - 1,
                      segmentProgress: 1, overallProgress: 1)
    }

    func matches(cameraID: UUID?) -> Bool {
        guard !points.isEmpty, let cameraID else { return false }
        return points.allSatisfy { $0.position.cameraID == cameraID }
    }

    static func load(_ data: Data) -> Self {
        guard let plan = try? JSONDecoder().decode(Self.self, from: data),
              Set(plan.points.map(\.id)).count == plan.points.count,
              plan.points.allSatisfy({ point in
                  let p = point.position
                  return ConsoleGimbalPosition(cameraID: p.cameraID, yaw: p.yaw, pitch: p.pitch) != nil
                      && segmentRange.contains(point.travelSeconds)
              }) else { return Self() }
        return plan
    }

    static func position(
        from start: ConsoleGimbalPosition, to end: ConsoleGimbalPosition, fraction: Double
    ) throws -> ConsoleGimbalPosition {
        if fraction <= 0 { return start }
        if fraction >= 1 { return end }
        let pose = GimbalPath.lerp(waypoint(start), waypoint(end), u: fraction)
        guard let result = ConsoleGimbalPosition(cameraID: end.cameraID, yaw: pose.yawDeg,
                                                 pitch: pose.pitchDeg, isFlipped: end.isFlipped) else {
            throw ControlError.gimbalPosition
        }
        return result
    }

    static func angularSeparation(_ first: ConsoleGimbalPosition, _ second: ConsoleGimbalPosition) -> Double {
        GimbalPath.angularDistance(waypoint(first), waypoint(second))
    }

    static func formatDuration(_ seconds: Int) -> String {
        let clamped = max(0, seconds)
        let hours = clamped / 3_600
        let minutes = (clamped % 3_600) / 60
        let remainder = clamped % 60
        var parts: [String] = []
        if hours > 0 { parts.append(String(localized: "trajectory.unit.hours \(hours)")) }
        if minutes > 0 { parts.append(String(localized: "trajectory.unit.minutes \(minutes)")) }
        if remainder > 0 || parts.isEmpty { parts.append(String(localized: "trajectory.unit.seconds \(remainder)")) }
        return parts.joined(separator: " ")
    }

    static func formatClock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let hours = total / 3_600
        let minutes = (total % 3_600) / 60
        let remainder = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, remainder)
        }
        return String(format: "%02d:%02d", minutes, remainder)
    }

    static func formatOutputDuration(_ seconds: Double) -> String {
        if seconds < 1 {
            return String(localized: "trajectory.unit.secondsText \(seconds.formatted(.number.precision(.fractionLength(1))))")
        }
        if seconds < 60 {
            let rounded = (seconds * 10).rounded() / 10
            let isWhole = abs(rounded - rounded.rounded()) < 0.05
            if isWhole {
                return String(localized: "trajectory.unit.seconds \(Int(rounded.rounded()))")
            }
            return String(localized: "trajectory.unit.secondsText \(rounded.formatted(.number.precision(.fractionLength(1))))")
        }
        return formatDuration(Int(seconds.rounded()))
    }

    /// Interpolate within the reachable pan arc, avoiding the gap behind the handle.
    private static func waypoint(_ position: ConsoleGimbalPosition) -> GimbalWaypoint {
        let bounds = LunaCameraSession.motion.bounds
        return GimbalWaypoint(yawDeg: GimbalWaypoint.unwrapYaw(position.yaw, in: bounds),
                              pitchDeg: position.pitch, zoom: 1)
    }
}
