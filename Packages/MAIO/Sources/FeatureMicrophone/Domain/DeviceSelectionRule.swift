import Foundation

/// 上游物理音频输入设备描述（领域值类型，不依赖 CoreAudio）。
public struct AudioInputDevice: Identifiable, Equatable, Hashable, Sendable {
    public let uid: String
    public let name: String
    public let channelCount: Int
    public let sampleRate: Double
    public let isDefaultInput: Bool
    public let isVirtualLoopback: Bool

    public var id: String {
        uid
    }

    public init(
        uid: String,
        name: String,
        channelCount: Int,
        sampleRate: Double,
        isDefaultInput: Bool = false,
        isVirtualLoopback: Bool = false,
    ) {
        self.uid = uid
        self.name = name
        self.channelCount = channelCount
        self.sampleRate = sampleRate
        self.isDefaultInput = isDefaultInput
        self.isVirtualLoopback = isVirtualLoopback
    }
}

/// 上游设备过滤与防自回环选择规则。
public enum DeviceSelectionRule {
    /// 永远排除 MAIO 自己的虚拟设备，防止自回环啸叫。
    public static func eligibleInputs(from devices: [AudioInputDevice]) -> [AudioInputDevice] {
        devices.filter { device in
            device.channelCount > 0
                && device.uid != AudioConstants.micDeviceUID
                && device.uid != AudioConstants.bridgeDeviceUID
        }
    }

    /// 解析当前应当采集的上游设备：
    /// 1. 若用户指定了非空 UID，仅在该设备在线时返回（拔掉时返回 nil，避免悄悄切错麦并允许插回自动恢复）；
    /// 2. 若未指定 UID（自动模式），优先系统默认真实麦（排除虚拟环回设备），否则选第一台非虚拟真实麦。
    public static func resolveTarget(
        preferredUID: String,
        available: [AudioInputDevice],
    ) -> AudioInputDevice? {
        let candidates = eligibleInputs(from: available)
        if !preferredUID.isEmpty {
            return candidates.first { $0.uid == preferredUID }
        }
        if let defaultPhysical = candidates.first(where: { $0.isDefaultInput && !$0.isVirtualLoopback }) {
            return defaultPhysical
        }
        if let firstPhysical = candidates.first(where: { !$0.isVirtualLoopback }) {
            return firstPhysical
        }
        return candidates.first
    }
}
