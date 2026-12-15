import ActivityKit

/// 主应用和小组件共享相机会话状态。锁屏不显示配对信息；
/// 录像 / 连拍 / 相册传输也会反映在此，便于后台时保持可见。
nonisolated struct CameraConnectionActivity: ActivityAttributes {
    enum Status: String, Codable, Hashable, Sendable {
        case connecting, connected, recording, continuous, trajectory, equatorial
        case background, verifying, reconnecting, disconnected
    }

    /// 相册传输结束后的单独结果。只在提示显示期间有值。
    enum TransferResult: String, Codable, Hashable, Sendable {
        case saved, partial, denied
    }

    struct ContentState: Codable, Hashable, Sendable {
        let status: Status
        /// 连续拍摄间隔（秒）。仅连拍进行中有值。
        let intervalSeconds: Double?
        /// 已写入系统相册的项数。JPG 和 DNG 各算一项。
        let transferCompleted: Int?
        /// 本次要写入的项数。
        let transferTotal: Int?
        /// 当前正在保存的文件名。
        let transferName: String?
        /// 当前这一份文件已下载的比例，0...1。进度条用它跟着字节走。
        let transferFraction: Double?
        /// 传输结束后的结果。有值时不再显示「正在保存」。
        let transferResult: TransferResult?
        /// 失败项数。仅部分失败时有值。
        let transferFailed: Int?

        private enum CodingKeys: String, CodingKey {
            case status, intervalSeconds, transferCompleted, transferTotal, transferName, transferFraction
            case transferResult, transferFailed
        }

        init(
            status: Status, intervalSeconds: Double? = nil,
            transferCompleted: Int? = nil, transferTotal: Int? = nil, transferName: String? = nil,
            transferFraction: Double? = nil, transferResult: TransferResult? = nil, transferFailed: Int? = nil
        ) {
            self.status = status
            self.intervalSeconds = intervalSeconds
            self.transferCompleted = transferCompleted
            self.transferTotal = transferTotal
            self.transferName = transferName
            self.transferFraction = transferFraction
            self.transferResult = transferResult
            self.transferFailed = transferFailed
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            status = try container.decode(Status.self, forKey: .status)
            intervalSeconds = try container.decodeIfPresent(Double.self, forKey: .intervalSeconds)
            transferCompleted = try container.decodeIfPresent(Int.self, forKey: .transferCompleted)
            transferTotal = try container.decodeIfPresent(Int.self, forKey: .transferTotal)
            transferName = try container.decodeIfPresent(String.self, forKey: .transferName)
            transferFraction = try container.decodeIfPresent(Double.self, forKey: .transferFraction)
            transferResult = try container.decodeIfPresent(TransferResult.self, forKey: .transferResult)
            transferFailed = try container.decodeIfPresent(Int.self, forKey: .transferFailed)
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(status, forKey: .status)
            try container.encodeIfPresent(intervalSeconds, forKey: .intervalSeconds)
            try container.encodeIfPresent(transferCompleted, forKey: .transferCompleted)
            try container.encodeIfPresent(transferTotal, forKey: .transferTotal)
            try container.encodeIfPresent(transferName, forKey: .transferName)
            try container.encodeIfPresent(transferFraction, forKey: .transferFraction)
            try container.encodeIfPresent(transferResult, forKey: .transferResult)
            try container.encodeIfPresent(transferFailed, forKey: .transferFailed)
        }
    }
}
