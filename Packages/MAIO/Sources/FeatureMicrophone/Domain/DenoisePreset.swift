import Foundation

/// 降噪强度滑块 [0, 1] → DeepFilterNet3 的「最多压多少 dB」（官方 atten_lim 的做法，ADR-0034）。
public enum DenoisePreset {
    public static let gentleStrength: Double = 0.25
    public static let balancedStrength: Double = 0.55
    public static let strongStrength: Double = 0.85

    /// 原始信号混入比例：轻柔 0.25 ≈ 最多压 18 dB，均衡 0.55 ≈ 25 dB，强力 0.85 ≈ 32 dB，拉满（≥ 0.97）不限。
    public static func dryMix(forStrength rawStrength: Double) -> Float {
        let s = min(max(rawStrength, 0), 1)
        guard s < 0.97 else { return 0 }
        let limitDB = 12 + 24 * s
        return Float(pow(10, -limitDB / 20))
    }

    public static func label(forStrength strength: Double) -> String {
        switch strength {
        case ..<0.38: "轻柔"
        case ..<0.72: "均衡"
        case ..<0.97: "强力"
        default: "不限"
        }
    }
}
