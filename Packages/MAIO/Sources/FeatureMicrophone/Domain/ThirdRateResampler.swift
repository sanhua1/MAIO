import Accelerate
import Foundation

/// 48 kHz ↔ 16 kHz（整数 3 倍）流式重采样用的线性相位 FIR 低通（ADR-0033）。
/// 截止 7.5 kHz、Kaiser 窗（β = 8，阻带约 −80 dB），97 抽头 → 48 kHz 下群延迟正好 48 样本（1 ms）。
/// 降采样与升采样用同一组系数：回声消除级靠「同一条链路处理 LocalVQE 输入」得到严格互补的高频带。
public enum ThirdRateFilter {
    public static let factor = 3
    public static let taps = 97
    /// 单次滤波（降或升）在 48 kHz 下的群延迟。
    public static let groupDelay48k = (taps - 1) / 2

    public static let coefficients: [Float] = design(cutoffHz: 7500, sampleRate: 48000, taps: taps, beta: 8)

    static func design(cutoffHz: Double, sampleRate: Double, taps: Int, beta: Double) -> [Float] {
        let center = Double(taps - 1) / 2
        let fc = cutoffHz / sampleRate
        let denominator = besselI0(beta)
        var h = (0 ..< taps).map { i -> Double in
            let x = Double(i) - center
            let sinc = x == 0 ? 2 * fc : sin(2 * .pi * fc * x) / (.pi * x)
            let ratio = x / center
            return sinc * besselI0(beta * (1 - ratio * ratio).squareRoot()) / denominator
        }
        let sum = h.reduce(0, +)
        h = h.map { $0 / sum } // 直流增益 1
        return h.map { Float($0) }
    }

    /// 第一类修正贝塞尔函数 I0（级数展开）。
    static func besselI0(_ x: Double) -> Double {
        var sum = 1.0
        var term = 1.0
        let half = x / 2
        for k in 1 ..< 40 {
            term *= (half / Double(k)) * (half / Double(k))
            sum += term
            if term < sum * 1e-12 {
                break
            }
        }
        return sum
    }
}

/// 48 kHz → 16 kHz 流式降采样（抗混叠 FIR + 3:1 抽取）。每次输入 3 的整数倍个样本；全部缓冲预分配，可在实时线程调用。
public final class ThirdRateDecimator: @unchecked Sendable {
    private let blockInput: Int
    private let history = ThirdRateFilter.taps - 1
    private var buffer: [Float]

    /// - Parameter blockInput: 每次 `process` 输入的 48 kHz 样本数（3 的倍数）。
    public init(blockInput: Int) {
        precondition(blockInput % ThirdRateFilter.factor == 0, "降采样块长必须是 3 的倍数")
        self.blockInput = blockInput
        buffer = [Float](repeating: 0, count: blockInput + ThirdRateFilter.taps - 1)
    }

    public func reset() {
        buffer.withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
    }

    /// 输入 `blockInput` 个 48 kHz 样本，输出 `blockInput / 3` 个 16 kHz 样本。
    /// 输出第 j 个样本对应输入（本块首样本起）第 `3j − 48` 个样本的时刻。
    public func process(_ input: UnsafePointer<Float>, into output: UnsafeMutablePointer<Float>) {
        let outCount = blockInput / ThirdRateFilter.factor
        buffer.withUnsafeMutableBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            (base + history).update(from: input, count: blockInput)
            ThirdRateFilter.coefficients.withUnsafeBufferPointer { filter in
                guard let f = filter.baseAddress else { return }
                vDSP_desamp(
                    base, vDSP_Stride(ThirdRateFilter.factor), f, output,
                    vDSP_Length(outCount), vDSP_Length(ThirdRateFilter.taps),
                )
            }
            base.update(from: base + blockInput, count: history) // 保留最后 96 个样本作历史
        }
    }
}

/// 16 kHz → 48 kHz 流式升采样（1:3 补零 + 同一组 FIR，增益 ×3）。全部缓冲预分配，可在实时线程调用。
public final class ThirdRateInterpolator: @unchecked Sendable {
    private let blockOutput: Int
    private let history = ThirdRateFilter.taps - 1
    private var stuffed: [Float]
    private let scaledFilter: [Float]

    /// - Parameter blockOutput: 每次 `process` 输出的 48 kHz 样本数（3 的倍数）。
    public init(blockOutput: Int) {
        precondition(blockOutput % ThirdRateFilter.factor == 0, "升采样块长必须是 3 的倍数")
        self.blockOutput = blockOutput
        stuffed = [Float](repeating: 0, count: blockOutput + ThirdRateFilter.taps - 1)
        // 补零后能量摊到 3 个样本上，滤波器整体乘 3 恢复幅度；系数对称，vDSP_conv 的相关运算等同卷积。
        scaledFilter = ThirdRateFilter.coefficients.map { $0 * Float(ThirdRateFilter.factor) }
    }

    public func reset() {
        stuffed.withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
    }

    /// 输入 `blockOutput / 3` 个 16 kHz 样本，输出 `blockOutput` 个 48 kHz 样本（群延迟 48 样本）。
    public func process(_ input: UnsafePointer<Float>, into output: UnsafeMutablePointer<Float>) {
        let inCount = blockOutput / ThirdRateFilter.factor
        stuffed.withUnsafeMutableBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            let fresh = base + history
            fresh.initialize(repeating: 0, count: blockOutput)
            for j in 0 ..< inCount {
                fresh[j * ThirdRateFilter.factor] = input[j]
            }
            scaledFilter.withUnsafeBufferPointer { filter in
                guard let f = filter.baseAddress else { return }
                vDSP_conv(base, 1, f, 1, output, 1, vDSP_Length(blockOutput), vDSP_Length(ThirdRateFilter.taps))
            }
            base.update(from: base + blockOutput, count: history)
        }
    }
}
