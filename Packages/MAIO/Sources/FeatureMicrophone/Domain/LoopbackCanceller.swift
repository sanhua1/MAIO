import Accelerate
import Foundation

/// 自身回环保护（ADR-0031 补充）：把「MAIO 自己的输出又被实时放回音箱」的成分从 AEC 参考流里减掉。
///
/// 场景：Audition / OBS 输入监听、Discord 回环测试等会把「MAIO 麦克风」的声音实时从音箱播出，
/// 于是用户自己的人声进入系统外放参考流，AEC 会把它当成回声，连同麦克风里的直达人声一起消掉
/// （实机数据 + 20 ms 监听延迟：人声被压 21 dB）。
///
/// 做法：两路都在 48 kHz 采集时钟域、按样本计数对齐（参考已做漂移补偿）。
/// 1. 每秒在 6 kHz 抽取域做一次归一化互相关，搜索参考相对自身输出的延迟（−25～600 ms）；
/// 2. 相关峰 > 阈值即判定为回环，在该延迟附近用 64 抽头 NLMS 从参考的每个声道中减去自身输出的成分；
/// 3. 连续 3 次检测不到则停用。没有回环时完全不改动参考。
public final class LoopbackCanceller: @unchecked Sendable {
    public struct Status: Equatable, Sendable {
        public var isActive = false
        public var delayMs: Double = 0
        public var correlation: Float = 0
    }

    static let decimation = 8
    static let historyCapacity = 65536 // 48 kHz，≈ 1.36 s
    static let decimatedCapacity = 16384
    static let windowDecimated = 6000 // 1 s @ 6 kHz
    static let minLagDecimated = -150 // −25 ms
    static let maxLagDecimated = 3600 // 600 ms
    static let taps = 64
    static let detectThreshold: Float = 0.35
    static let channels = 2

    private let own = UnsafeMutablePointer<Float>.allocate(capacity: historyCapacity)
    private var ownTotal = 0
    private var ownDecimated = [Float](repeating: 0, count: decimatedCapacity)
    private var refDecimated = [Float](repeating: 0, count: decimatedCapacity)
    private var ownDecTotal = 0
    private var refDecTotal = 0
    private var ownAccumulator: Float = 0
    private var ownAccCount = 0
    private var refAccumulator: Float = 0
    private var refAccCount = 0

    private var refTotal = 0
    /// 参考样本 r 对应的自身输出样本 = r − offset − lag。
    private var offset: Int?
    private var lag = 0
    private var weights = [Float](repeating: 0, count: taps * channels)
    private var framesSinceDetect = 0
    private var misses = 0
    private var correlationScratch = [Float](repeating: 0, count: maxLagDecimated - minLagDecimated + 1)
    // 预分配，避免实时线程分配内存
    private var refWindow = [Float](repeating: 0, count: windowDecimated)
    private var ownWindow = [Float](repeating: 0, count: windowDecimated + maxLagDecimated - minLagDecimated)
    private var tapInput = [Float](repeating: 0, count: taps)
    public private(set) var status = Status()

    public init() {
        own.initialize(repeating: 0, count: Self.historyCapacity)
    }

    deinit {
        own.deallocate()
    }

    public func reset() {
        own.update(repeating: 0, count: Self.historyCapacity)
        ownTotal = 0
        ownDecTotal = 0
        refDecTotal = 0
        refTotal = 0
        ownAccumulator = 0
        ownAccCount = 0
        refAccumulator = 0
        refAccCount = 0
        offset = nil
        framesSinceDetect = 0
        misses = 0
        weights.withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
        status = Status()
    }

    /// 记录 MAIO 写往虚拟麦克风的最终输出（48 kHz 单声道）。
    public func recordOwnOutput(_ samples: UnsafePointer<Float>, count: Int) {
        for i in 0 ..< count {
            own[(ownTotal + i) & (Self.historyCapacity - 1)] = samples[i]
            ownAccumulator += samples[i]
            ownAccCount += 1
            if ownAccCount == Self.decimation {
                ownDecimated[ownDecTotal & (Self.decimatedCapacity - 1)] = ownAccumulator / Float(Self.decimation)
                ownDecTotal += 1
                ownAccumulator = 0
                ownAccCount = 0
            }
        }
        ownTotal += count
    }

    /// 原地清理一帧交错立体声参考（768 帧），在送入 AEC 之前调用。
    public func process(reference: UnsafeMutablePointer<Float>, frames: Int) {
        if offset == nil, ownTotal > 0 {
            offset = refTotal - ownTotal
        }
        appendReferenceDecimated(reference, frames: frames)
        framesSinceDetect += 1
        if framesSinceDetect >= 62 { // 约 1 秒（每帧 16 ms）
            framesSinceDetect = 0
            detect()
        }
        if status.isActive, let offset {
            cancel(reference, frames: frames, offset: offset)
        }
        refTotal += frames
    }

    private func appendReferenceDecimated(_ reference: UnsafePointer<Float>, frames: Int) {
        for i in 0 ..< frames {
            refAccumulator += 0.5 * (reference[2 * i] + reference[2 * i + 1])
            refAccCount += 1
            if refAccCount == Self.decimation {
                refDecimated[refDecTotal & (Self.decimatedCapacity - 1)] = refAccumulator / Float(Self.decimation)
                refDecTotal += 1
                refAccumulator = 0
                refAccCount = 0
            }
        }
    }

    /// 归一化互相关找回环延迟。
    private func detect() {
        guard let offset, refDecTotal >= Self.windowDecimated else { return }
        let w = Self.windowDecimated
        let refEnd = refDecTotal
        let decOffset = offset / Self.decimation
        // 自身输出窗口末端（lag 最小时）对应的抽取索引
        let ownEndAtMinLag = refEnd - decOffset - Self.minLagDecimated
        let span = w + Self.maxLagDecimated - Self.minLagDecimated
        let ownStart = ownEndAtMinLag - span
        guard ownStart >= 0, ownEndAtMinLag <= ownDecTotal,
              ownDecTotal - ownStart <= Self.decimatedCapacity else { return miss() }

        for j in 0 ..< w {
            refWindow[j] = refDecimated[(refEnd - w + j) & (Self.decimatedCapacity - 1)]
        }
        for j in 0 ..< span {
            ownWindow[j] = ownDecimated[(ownStart + j) & (Self.decimatedCapacity - 1)]
        }
        guard let (bestIndex, bestValue) = bestCorrelation(window: w) else { return miss() }
        let lagDecimated = Self.maxLagDecimated - bestIndex
        guard bestValue > Self.detectThreshold else { return miss() }
        misses = 0
        let newLag = lagDecimated * Self.decimation - Self.taps / 2
        if !status.isActive || abs(newLag - lag) > Self.decimation * 2 {
            lag = newLag
            weights.withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
        }
        status = Status(isActive: true, delayMs: Double(lagDecimated * Self.decimation) / 48.0, correlation: bestValue)
    }

    /// 返回归一化互相关最大值的位置与数值；参考几乎无声时返回 nil。
    /// correlationScratch[m]：自身输出窗口起点 m 与参考窗口对齐；m 越大 lag 越小。
    private func bestCorrelation(window w: Int) -> (Int, Float)? {
        var refEnergy: Float = 0
        vDSP_svesq(refWindow, 1, &refEnergy, vDSP_Length(w))
        guard refEnergy > 1e-6 * Float(w) else { return nil }
        let lags = correlationScratch.count
        vDSP_conv(ownWindow, 1, refWindow, 1, &correlationScratch, 1, vDSP_Length(lags), vDSP_Length(w))
        var bestIndex = 0
        var bestValue: Float = 0
        var ownEnergy: Float = 0
        vDSP_svesq(ownWindow, 1, &ownEnergy, vDSP_Length(w))
        for m in 0 ..< lags {
            if m > 0 {
                ownEnergy += ownWindow[m + w - 1] * ownWindow[m + w - 1] - ownWindow[m - 1] * ownWindow[m - 1]
            }
            let norm = correlationScratch[m] / sqrt(max(refEnergy * ownEnergy, 1e-12))
            if norm > bestValue {
                bestValue = norm
                bestIndex = m
            }
        }
        return (bestIndex, bestValue)
    }

    private func miss() {
        misses += 1
        if misses >= 3, status.isActive {
            status = Status()
        }
        if !status.isActive {
            status.correlation = 0
        }
    }

    /// 64 抽头 NLMS：e = ref − w·own，逐声道。
    private func cancel(_ reference: UnsafeMutablePointer<Float>, frames: Int, offset: Int) {
        tapInput.withUnsafeMutableBufferPointer { x in
            weights.withUnsafeMutableBufferPointer { w in
                guard let xb = x.baseAddress, let wb = w.baseAddress else { return }
                nlms(reference, frames: frames, offset: offset, x: xb, w: wb)
            }
        }
    }

    private func nlms(
        _ reference: UnsafeMutablePointer<Float>, frames: Int, offset: Int,
        x: UnsafeMutablePointer<Float>, w: UnsafeMutablePointer<Float>,
    ) {
        let mask = Self.historyCapacity - 1
        for i in 0 ..< frames {
            // x[j] = own[r − offset − lag − j]
            let newest = refTotal + i - offset - lag
            guard newest < ownTotal, newest - Self.taps > ownTotal - Self.historyCapacity else { continue }
            var energy: Float = 1e-6
            for j in 0 ..< Self.taps {
                let v = own[(newest - j) & mask]
                x[j] = v
                energy += v * v
            }
            for ch in 0 ..< Self.channels {
                let wc = w + ch * Self.taps
                var estimate: Float = 0
                vDSP_dotpr(wc, 1, x, 1, &estimate, vDSP_Length(Self.taps))
                let error = reference[2 * i + ch] - estimate
                reference[2 * i + ch] = error
                var scale = 0.5 * error / energy
                vDSP_vsma(x, 1, &scale, wc, 1, wc, 1, vDSP_Length(Self.taps))
            }
        }
    }
}
