import Foundation
import MAIOKit

/// 麦克风模块设置（存储在 config/features/microphone.json）。
/// 自定义 decodeIfPresent 保证老配置文件无缝升级；删掉的旧字段（如 `echoCancellationStrength`、`useEchoCalibration`、
/// 经典降噪的 `denoiseEngine` / `denoiseMode` / `custom*`）解码时直接忽略。
public struct MicrophoneSettings: FeatureSettings {
    public static let schemaVersion = 1

    /// 选中的上游真实物理麦克风 UID；空字符串表示自动选择当前默认真实麦克风
    public var inputDeviceUID: String
    /// 记录所选设备名称，拔掉设备时界面仍可展示原名
    public var inputDeviceName: String
    /// 是否开启音响外放回声消除（LocalVQE v1.4-AEC + 系统外放参考流，ADR-0033）
    public var echoCancellationEnabled: Bool
    /// 是否开启降噪（关闭时直通，便于 A/B 对比）
    public var denoiseEnabled: Bool
    /// 降噪强度 [0, 1]：DeepFilterNet3 最多压 18 / 25 / 32 dB（轻柔 0.25 / 均衡 0.55 / 强力 0.85），≥ 0.97 不限
    public var strength: Double
    /// 是否启用低切高通滤波（消除桌面低频轰鸣与喷麦）
    public var highPassEnabled: Bool
    /// 高通截止频率（Hz）
    public var highPassFrequency: Double
    /// 全局虚拟麦克风静音开关
    public var isMuted: Bool

    public static let defaultValue = MicrophoneSettings(
        inputDeviceUID: "",
        inputDeviceName: "",
        echoCancellationEnabled: false,
        denoiseEnabled: true,
        strength: DenoisePreset.balancedStrength,
        highPassEnabled: true,
        highPassFrequency: 80,
        isMuted: false,
    )

    public init(
        inputDeviceUID: String,
        inputDeviceName: String,
        echoCancellationEnabled: Bool,
        denoiseEnabled: Bool,
        strength: Double,
        highPassEnabled: Bool,
        highPassFrequency: Double,
        isMuted: Bool,
    ) {
        self.inputDeviceUID = inputDeviceUID
        self.inputDeviceName = inputDeviceName
        self.echoCancellationEnabled = echoCancellationEnabled
        self.denoiseEnabled = denoiseEnabled
        self.strength = strength
        self.highPassEnabled = highPassEnabled
        self.highPassFrequency = highPassFrequency
        self.isMuted = isMuted
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self.defaultValue
        inputDeviceUID = try c.decodeIfPresent(String.self, forKey: .inputDeviceUID) ?? d.inputDeviceUID
        inputDeviceName = try c.decodeIfPresent(String.self, forKey: .inputDeviceName) ?? d.inputDeviceName
        echoCancellationEnabled = try c.decodeIfPresent(Bool.self, forKey: .echoCancellationEnabled) ?? d.echoCancellationEnabled
        denoiseEnabled = try c.decodeIfPresent(Bool.self, forKey: .denoiseEnabled) ?? d.denoiseEnabled
        strength = try c.decodeIfPresent(Double.self, forKey: .strength) ?? d.strength
        highPassEnabled = try c.decodeIfPresent(Bool.self, forKey: .highPassEnabled) ?? d.highPassEnabled
        highPassFrequency = try c.decodeIfPresent(Double.self, forKey: .highPassFrequency) ?? d.highPassFrequency
        isMuted = try c.decodeIfPresent(Bool.self, forKey: .isMuted) ?? d.isMuted
    }
}
