import LunaTransportApple
import OpenCineMotion
import simd
import XCTest
@testable import LunaScope

@MainActor
final class EquatorialTests: XCTestCase {
    func testPolarTrackerAtNorthAndSouthPolesRotatesPurelyInPan() throws {
        let cameraID = UUID()
        let zenith = try XCTUnwrap(ConsoleGimbalPosition(cameraID: cameraID, yaw: 0, pitch: 90))
        let horizon = try XCTUnwrap(ConsoleGimbalPosition(cameraID: cameraID, yaw: 0, pitch: 0))

        // 北极点：北天极在天顶，地平线上天体向右（顺时针，+yaw）匀速移动。
        let northCal = try XCTUnwrap(EquatorialCalibration.directPole(position: zenith, hemisphere: .north))
        let northAfterHour = try XCTUnwrap(
            northCal.trackedPosition(from: horizon, elapsedSeconds: 3_600, rate: .solar)
        )
        XCTAssertEqual(northAfterHour.yaw, 15.0, accuracy: 0.01)
        XCTAssertEqual(northAfterHour.pitch, 0.0, accuracy: 0.01)

        // 南极点：南天极在天顶，地平线上天体向左（逆时针，-yaw）匀速移动。
        let southCal = try XCTUnwrap(EquatorialCalibration.directPole(position: zenith, hemisphere: .south))
        let southAfterHour = try XCTUnwrap(
            southCal.trackedPosition(from: horizon, elapsedSeconds: 3_600, rate: .solar)
        )
        XCTAssertEqual(southAfterHour.yaw, -15.0, accuracy: 0.01)
        XCTAssertEqual(southAfterHour.pitch, 0.0, accuracy: 0.01)
    }

    func testEquatorEastRisingStarClimbsVertically() throws {
        let cameraID = UUID()
        let northHorizon = try XCTUnwrap(ConsoleGimbalPosition(cameraID: cameraID, yaw: 0, pitch: 0))
        let eastHorizon = try XCTUnwrap(ConsoleGimbalPosition(cameraID: cameraID, yaw: 90, pitch: 0))

        let equatorCal = try XCTUnwrap(EquatorialCalibration.directPole(position: northHorizon, hemisphere: .north))
        let twoHours = try XCTUnwrap(
            equatorCal.trackedPosition(from: eastHorizon, elapsedSeconds: 7_200, rate: .solar)
        )
        XCTAssertEqual(twoHours.yaw, 90.0, accuracy: 0.01)
        XCTAssertEqual(twoHours.pitch, 30.0, accuracy: 0.01)
    }

    func testMidNorthernLatitudeCelestialDirections() throws {
        let cameraID = UUID()
        let polaris = try XCTUnwrap(ConsoleGimbalPosition(cameraID: cameraID, yaw: 0, pitch: 40))
        let cal = try XCTUnwrap(EquatorialCalibration.directPole(position: polaris, hemisphere: .north))

        // 对准北极星自身几乎不动。
        let atPole = try XCTUnwrap(cal.trackedPosition(from: polaris, elapsedSeconds: 3_600, rate: .sidereal))
        XCTAssertEqual(atPole.yaw, 0, accuracy: 0.01)
        XCTAssertEqual(atPole.pitch, 40, accuracy: 0.01)

        // 正东升起的天体：仰角升高（+pitch），同时向南偏移（yaw > 90°）。
        let east = try XCTUnwrap(ConsoleGimbalPosition(cameraID: cameraID, yaw: 90, pitch: 0))
        let eastTracked = try XCTUnwrap(cal.trackedPosition(from: east, elapsedSeconds: 1_800, rate: .sidereal))
        XCTAssertGreaterThan(eastTracked.pitch, 5.0)
        XCTAssertGreaterThan(eastTracked.yaw, 90.0)

        // 北极星正上方（上中天）：向西（左，yaw < 0）运动。
        let abovePole = try XCTUnwrap(ConsoleGimbalPosition(cameraID: cameraID, yaw: 0, pitch: 50))
        let aboveTracked = try XCTUnwrap(cal.trackedPosition(from: abovePole, elapsedSeconds: 1_800, rate: .sidereal))
        XCTAssertLessThan(aboveTracked.yaw, -1.0)

        // 北极星正下方（下中天）：向东（右，yaw > 0）运动。
        let belowPole = try XCTUnwrap(ConsoleGimbalPosition(cameraID: cameraID, yaw: 0, pitch: 30))
        let belowTracked = try XCTUnwrap(cal.trackedPosition(from: belowPole, elapsedSeconds: 1_800, rate: .sidereal))
        XCTAssertGreaterThan(belowTracked.yaw, 1.0)
    }

    func testCardinalAzimuthMatchesDirectPoleAndSupportsSouthFacingBalcony() throws {
        let cameraID = UUID()
        let aimNorth = try XCTUnwrap(ConsoleGimbalPosition(cameraID: cameraID, yaw: 18, pitch: 0))
        let directNorthPole = try XCTUnwrap(ConsoleGimbalPosition(cameraID: cameraID, yaw: 18, pitch: 31.2))

        let fromCardinalNorth = try XCTUnwrap(
            EquatorialCalibration.cardinalAzimuth(
                position: aimNorth, facing: .north, hemisphere: .north, latitudeDegrees: 31.2
            )
        )
        let fromDirect = try XCTUnwrap(
            EquatorialCalibration.directPole(position: directNorthPole, hemisphere: .north)
        )
        XCTAssertLessThan(simd_length(fromCardinalNorth.northPoleVector - fromDirect.northPoleVector), 1e-9)
        XCTAssertEqual(fromCardinalNorth.poleElevationDegrees, 31.2, accuracy: 0.01)

        // 朝南阳台遮挡北极星：镜头朝正南（yaw = 10°）校准北纬 31.2°，拍南天目标时向西（右，yaw 增大）追踪。
        let aimSouth = try XCTUnwrap(ConsoleGimbalPosition(cameraID: cameraID, yaw: 10, pitch: 0))
        let southFacingCal = try XCTUnwrap(
            EquatorialCalibration.cardinalAzimuth(
                position: aimSouth, facing: .south, hemisphere: .north, latitudeDegrees: 31.2
            )
        )
        let orion = try XCTUnwrap(ConsoleGimbalPosition(cameraID: cameraID, yaw: 10, pitch: 45))
        let orionTracked = try XCTUnwrap(
            southFacingCal.trackedPosition(from: orion, elapsedSeconds: 1_800, rate: .sidereal)
        )
        let unwrappedStart = GimbalWaypoint.unwrapYaw(orion.yaw, in: LunaCameraSession.motion.bounds)
        let unwrappedNext = GimbalWaypoint.unwrapYaw(orionTracked.yaw, in: LunaCameraSession.motion.bounds)
        XCTAssertGreaterThan(unwrappedNext, unwrappedStart + 5.0)
    }

    func testTrackingRatesAndRemainingLimitEstimation() throws {
        let cameraID = UUID()
        let zenith = try XCTUnwrap(ConsoleGimbalPosition(cameraID: cameraID, yaw: 0, pitch: 90))
        let cal = try XCTUnwrap(EquatorialCalibration.directPole(position: zenith, hemisphere: .north))

        let origin = try XCTUnwrap(ConsoleGimbalPosition(cameraID: cameraID, yaw: 0, pitch: 0))
        let siderealHour = try XCTUnwrap(cal.trackedPosition(from: origin, elapsedSeconds: 3_600, rate: .sidereal))
        let halfHour = try XCTUnwrap(cal.trackedPosition(from: origin, elapsedSeconds: 3_600, rate: .halfSidereal))
        let lunarHour = try XCTUnwrap(cal.trackedPosition(from: origin, elapsedSeconds: 3_600, rate: .lunar))
        XCTAssertEqual(siderealHour.yaw, 15.0411, accuracy: 0.002)
        XCTAssertEqual(halfHour.yaw, siderealHour.yaw * 0.5, accuracy: 0.002)
        XCTAssertEqual(lunarHour.yaw, 14.685, accuracy: 0.002)

        // 接近偏航右限位（235°）：从 220° 以太阳速（15°/h）追踪，预计约 3600 秒到达限位。
        let nearRightStop = try XCTUnwrap(ConsoleGimbalPosition(cameraID: cameraID, yaw: -140, pitch: 0)) // unwrapped = 220°
        let remaining = try XCTUnwrap(cal.remainingTrackingSeconds(from: nearRightStop, rate: .solar))
        XCTAssertEqual(remaining, 3_600, accuracy: 5)
        XCTAssertNil(cal.trackedPosition(from: nearRightStop, elapsedSeconds: 3_700, rate: .solar))

        // 拱极星小圆完全落在云台行程内：可追踪超过 12 小时（返回 nil）。
        let safePole = try XCTUnwrap(ConsoleGimbalPosition(cameraID: cameraID, yaw: 80, pitch: 45))
        let circumpolarCal = try XCTUnwrap(EquatorialCalibration.directPole(position: safePole, hemisphere: .north))
        let circumpolarStar = try XCTUnwrap(ConsoleGimbalPosition(cameraID: cameraID, yaw: 80, pitch: 50))
        XCTAssertNil(circumpolarCal.remainingTrackingSeconds(from: circumpolarStar, rate: .sidereal))
    }

    func testCalibrationPersistenceAndCameraIsolation() throws {
        let cameraA = UUID()
        let cameraB = UUID()
        let pole = try XCTUnwrap(ConsoleGimbalPosition(cameraID: cameraA, yaw: -12, pitch: 39.9))
        let saved = try XCTUnwrap(EquatorialCalibration.directPole(position: pole, hemisphere: .north))

        let encoded = try JSONEncoder().encode(saved)
        let loaded = try XCTUnwrap(EquatorialCalibration.load(encoded))
        XCTAssertTrue(loaded.matches(cameraID: cameraA))
        XCTAssertFalse(loaded.matches(cameraID: cameraB))
        XCTAssertFalse(loaded.matches(cameraID: nil))
        XCTAssertEqual(loaded.poleElevationDegrees, 39.9, accuracy: 0.01)

        let polePosition = try XCTUnwrap(loaded.visiblePolePosition())
        XCTAssertEqual(polePosition.yaw, -12, accuracy: 0.01)
        XCTAssertEqual(polePosition.pitch, 39.9, accuracy: 0.01)
        XCTAssertNil(EquatorialCalibration.load(Data("invalid".utf8)))
    }
}
