import ActivityKit

/// 主应用和小组件共享相机会话状态。锁屏不显示配对信息；
/// 录像 / 连拍 / 相册传输也会反映在此，便于后台时保持可见。
nonisolated struct CameraConnectionActivity: ActivityAttributes {
    enum Status: String, Codable, Hashable, Sendable {
        case connecting, connected, recording, continuous
        case background, verifying, reconnecting, disconnected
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

        private enum CodingKeys: String, CodingKey {
            case status, intervalSeconds, transferCompleted, transferTotal, transferName
        }

        init(
            status: Status, intervalSeconds: Double? = nil,
            transferCompleted: Int? = nil, transferTotal: Int? = nil, transferName: String? = nil
        ) {
            self.status = status
            self.intervalSeconds = intervalSeconds
            self.transferCompleted = transferCompleted
            self.transferTotal = transferTotal
            self.transferName = transferName
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            status = try container.decode(Status.self, forKey: .status)
            intervalSeconds = try container.decodeIfPresent(Double.self, forKey: .intervalSeconds)
            transferCompleted = try container.decodeIfPresent(Int.self, forKey: .transferCompleted)
            transferTotal = try container.decodeIfPresent(Int.self, forKey: .transferTotal)
            transferName = try container.decodeIfPresent(String.self, forKey: .transferName)
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(status, forKey: .status)
            try container.encodeIfPresent(intervalSeconds, forKey: .intervalSeconds)
            try container.encodeIfPresent(transferCompleted, forKey: .transferCompleted)
            try container.encodeIfPresent(transferTotal, forKey: .transferTotal)
            try container.encodeIfPresent(transferName, forKey: .transferName)
        }
    }
}
