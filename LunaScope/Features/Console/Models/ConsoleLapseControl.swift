import Foundation
import LunaTransportProtocol

enum ConsoleLapseControl: String, CaseIterable {
    case interval, duration

    static func available(in mode: LunaShootingMode) -> [Self] {
        switch mode {
        case .timelapse: [.interval, .duration]
        case .timeShift: [.duration]
        default: []
        }
    }

    var choices: [UInt64] {
        switch self {
        case .interval: [500, 1_000, 2_000, 5_000, 10_000, 30_000, 60_000, 120_000]
        case .duration: [0, 30, 60, 120, 300, 600, 900, 1_200, 1_800, 3_600, 7_200]
        }
    }

    var title: LocalizedStringResource {
        switch self {
        case .interval: "console.interval.title"
        case .duration: "console.lapse.duration"
        }
    }

    var field: WritableKeyPath<ConsoleParameters, UInt64?> {
        switch self {
        case .interval: \.timelapseIntervalMilliseconds
        case .duration: \.lapseDurationSeconds
        }
    }

    var photographyType: LunaPhotographyType? {
        switch self {
        case .interval: nil
        case .duration: .maxRecordTime
        }
    }

    func label(_ value: UInt64) -> String {
        switch self {
        case .interval:
            if value.isMultiple(of: 60_000) { return String(localized: "console.interval.minutes \(Int64(value / 60_000))") }
            let seconds = (Double(value) / 1_000).formatted(.number.precision(.fractionLength(0...3)))
            return String(localized: "console.interval.secondsText \(seconds)")
        case .duration:
            if value == 0 { return String(localized: "console.lapse.untilStopped") }
            if value.isMultiple(of: 60) { return String(localized: "console.interval.minutes \(Int64(value / 60))") }
            return String(localized: "console.interval.seconds \(Int64(clamping: value))")
        }
    }

    func supports(_ value: UInt64) -> Bool {
        // Allow a device-reported recording duration that isn't one of the menu presets.
        self == .duration ? value < UInt64(UInt32.max) : choices.contains(value)
    }
}
