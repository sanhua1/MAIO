import Foundation

/// 参考流 ↔ 麦克风时钟漂移补偿（ADR-0031，ADR-0033 沿用）。
///
/// 背景：回声消除级把参考与采集按累计样本序号一一配对（`EchoReferenceFIFO`），能吸收回调块造成的短时抖动，
/// 但「已送参考帧数 − 已处理采集帧数」长期偏离就等于回声延迟在慢慢漂移（参考积压越来越多或越来越晚）。
/// 系统外放设备与物理麦克风是两颗独立晶振（典型偏差 ±20～200 ppm），不补偿的话几分钟就会偏出几十毫秒。
///
/// 两层控制：
/// 1. **主环（开环、精确）**：用两路回调硬件时间戳测得的真实采样率之比（`StreamRateEstimator`）直接给出重采样步长修正；
/// 2. **兜底（死区）**：帧数差平滑值偏离基线超过死区时才缓慢修正，防止残余误差长期累积。
///    帧数差按回调块跳变，存在最多一个回调块的锯齿，所以只能当兜底，不能当主环（实测会追着锯齿振荡）。
public struct ReferenceDriftController: Sendable {
    /// 步长修正上限（±2000 ppm，远大于真实晶振偏差，防止异常发散）。
    public static let maxCorrection = 0.002
    /// 帧数差死区（样本，12.5 ms）：大于回调块锯齿的平滑残余，又足够小，回声延迟不会明显漂移。
    public static let deadband = 600.0
    /// 兜底环时间常数（秒）。
    public static let guardLoopSeconds = 20.0
    /// 平滑稳定期（帧，约 3 s），之后记录基线。
    public static let settleFrames = 190

    private let smoothing: Double
    private var smoothedOffset: Double?
    private var baseline: Double?
    private var settled = 0
    public private(set) var rateCorrection = 0.0
    public private(set) var guardCorrection = 0.0

    public init(smoothingSeconds: Double = 5) {
        let framesPerSecond = AudioConstants.sampleRate / Double(AudioConstants.echoFrameSize)
        smoothing = 1.0 / (smoothingSeconds * framesPerSecond)
    }

    /// 总步长修正（相对名义采样率比）。
    public var correction: Double {
        min(max(rateCorrection + guardCorrection, -Self.maxCorrection), Self.maxCorrection)
    }

    /// 参考时钟相对采集时钟的估计偏差（ppm）。
    public var estimatedDriftPPM: Double {
        correction * 1e6
    }

    public mutating func reset() {
        restartOffsetTracking()
        rateCorrection = 0
    }

    /// 帧数关系被打断（停流补静音后恢复）时调用：重新测基线，保留已测得的采样率比。
    public mutating func restartOffsetTracking() {
        smoothedOffset = nil
        baseline = nil
        settled = 0
        guardCorrection = 0
    }

    /// 更新主环：两路实测采样率（帧 / 主机秒）与名义比值（参考原生采样率 / 48 kHz）。
    public mutating func updateRates(referenceRate: Double?, captureRate: Double?, nominalRatio: Double) {
        guard let referenceRate, let captureRate, captureRate > 0, nominalRatio > 0 else { return }
        let measured = referenceRate / captureRate / nominalRatio - 1
        rateCorrection = min(max(measured, -Self.maxCorrection), Self.maxCorrection)
    }

    /// 每处理一帧采集调用一次，`offset` = 已送参考帧数 − 已处理采集帧数（48 kHz 域）。
    public mutating func updateOffset(_ offset: Double) {
        let smoothed = smoothedOffset.map { $0 + smoothing * (offset - $0) } ?? offset
        smoothedOffset = smoothed
        settled += 1
        guard settled >= Self.settleFrames else { return }
        guard let baseline else {
            baseline = smoothed
            return
        }
        let deviation = smoothed - baseline
        let excess = deviation > Self.deadband ? deviation - Self.deadband
            : deviation < -Self.deadband ? deviation + Self.deadband : 0
        guardCorrection = excess / (Self.guardLoopSeconds * AudioConstants.sampleRate)
    }
}
