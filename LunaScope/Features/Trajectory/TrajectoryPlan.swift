import Foundation
import LunaTransportApple
import OpenCineMotion

struct TrajectoryPlan: Codable, Equatable {
    static let intervalChoices = [2, 3, 5, 10, 15, 20, 30, 60, 120, 300]
    static let durationRange = 1...1_440

    struct Point: Codable, Equatable, Identifiable {
        var id = UUID()
        var position: ConsoleGimbalPosition
    }

    var interval = 5
    var durationMinutes = 5
    var points: [Point] = []

    var frameCount: Int {
        guard points.count >= 2 else { return points.count }
        return max(points.count, Int((Double(durationMinutes * 60) / Double(interval)).rounded()) + 1)
    }

    var scheduledSeconds: Int { max(0, frameCount - 1) * interval }

    /// Reserve one arrival frame for each leg, then spend the rest in proportion to angular travel.
    var segmentSteps: [Int] {
        let distances = zip(points, points.dropFirst()).map {
            GimbalPath.angularDistance(Self.waypoint($0.position), Self.waypoint($1.position))
        }
        let total = distances.reduce(0, +)
        let extra = frameCount - points.count
        var distanceSoFar = 0.0
        var assigned = 0
        return distances.enumerated().map { index, distance in
            distanceSoFar += distance
            let fraction = total > 0 ? distanceSoFar / total : Double(index + 1) / Double(distances.count)
            let target = Int((fraction * Double(extra)).rounded())
            defer { assigned = target }
            return 1 + target - assigned
        }
    }

    func matches(cameraID: UUID?) -> Bool {
        guard !points.isEmpty, let cameraID else { return false }
        return points.allSatisfy { $0.position.cameraID == cameraID }
    }

    static func load(_ data: Data) -> Self {
        guard let plan = try? JSONDecoder().decode(Self.self, from: data),
              intervalChoices.contains(plan.interval), durationRange.contains(plan.durationMinutes),
              Set(plan.points.map(\.id)).count == plan.points.count,
              plan.points.allSatisfy({ point in
                  let p = point.position
                  return ConsoleGimbalPosition(cameraID: p.cameraID, yaw: p.yaw, pitch: p.pitch) != nil
              }) else { return Self() }
        return plan
    }

    static func position(
        from start: ConsoleGimbalPosition, to end: ConsoleGimbalPosition, fraction: Double
    ) throws -> ConsoleGimbalPosition {
        if fraction == 1 { return end }
        let pose = GimbalPath.lerp(waypoint(start), waypoint(end), u: fraction)
        guard let result = ConsoleGimbalPosition(cameraID: end.cameraID, yaw: pose.yawDeg,
                                                 pitch: pose.pitchDeg, isFlipped: end.isFlipped) else {
            throw ControlError.gimbalPosition
        }
        return result
    }

    /// Interpolate within the reachable pan arc, avoiding the gap behind the handle.
    private static func waypoint(_ position: ConsoleGimbalPosition) -> GimbalWaypoint {
        let bounds = LunaCameraSession.motion.bounds
        return GimbalWaypoint(yawDeg: GimbalWaypoint.unwrapYaw(position.yaw, in: bounds),
                              pitchDeg: position.pitch, zoom: 1)
    }
}
