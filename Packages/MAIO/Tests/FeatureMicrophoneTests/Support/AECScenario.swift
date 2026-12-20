import Accelerate
import Foundation

/// 真实外放回声场景参数：两套独立声卡时钟、回调块大小、端到端延迟、房间混响、音箱失真。
struct AECScenarioConfig {
    var seconds: Double = 16
    /// 远端独占（前段）→ 双讲 → 近端独占（尾段）的切换时间点（秒）。
    var doubleTalkStart: Double = 10
    var nearOnlyStart: Double = 14
    /// 系统外放（Tap）时钟相对物理麦时钟的偏差（ppm）。
    var referenceClockPPM: Double = 0
    var referenceSampleRate: Double = 48000
    var micChunk = 512
    var referenceChunk = 512
    /// Tap 回调到达的随机抖动上限（毫秒）。
    var referenceJitterMs: Double = 2
    /// 外放 Tap 采样 → 音箱真正发声的输出延迟，以及麦克风采集 → 回调到达的输入延迟（毫秒）。
    var outputLatencyMs: Double = 18
    var inputLatencyMs: Double = 6
    var stereo = false
    /// 房间混响 RT60（秒）与音箱直达声增益。
    var rt60: Double = 0.30
    var echoGain: Float = 0.35
    /// 音箱非线性失真强度（0 = 纯线性）。
    var speakerDrive: Float = 0
    var farLevel: Float = 0.25
    var nearLevel: Float = 0.12
    var noiseLevel: Float = 0.002
    var seed: UInt64 = 7
}

/// 生成好的场景数据：参考流（Tap 原生采样率、可立体声）+ 物理麦采集（48 kHz）+ 各分量真值。
struct AECScenario {
    let config: AECScenarioConfig
    let referenceLeft: [Float]
    let referenceRight: [Float]
    let micEcho: [Float]
    let micNear: [Float]
    let mic: [Float]

    static let micRate = 48000.0

    init(_ cfg: AECScenarioConfig) {
        config = cfg
        let refRate = cfg.referenceSampleRate * (1 + cfg.referenceClockPPM * 1e-6)
        let micCount = Int(cfg.seconds * Self.micRate)
        let refCount = Int(cfg.seconds * cfg.referenceSampleRate) + 4096
        let farEnd = Int(cfg.nearOnlyStart * cfg.referenceSampleRate)

        var left = SpeechLikeSignal.make(
            count: refCount,
            sampleRate: cfg.referenceSampleRate,
            seed: cfg.seed,
            level: cfg.farLevel,
        )
        var right = left
        if cfg.stereo {
            let other = SpeechLikeSignal.make(
                count: refCount, sampleRate: cfg.referenceSampleRate, seed: cfg.seed &+ 11, level: cfg.farLevel,
            )
            for i in 0 ..< refCount {
                let l = left[i]
                left[i] = 0.85 * l + 0.25 * other[i]
                right[i] = 0.25 * l + 0.85 * other[i]
            }
        }
        for i in farEnd ..< refCount {
            left[i] = 0
            right[i] = 0
        }
        referenceLeft = left
        referenceRight = right

        let played = Self.acousticPath(left: left, right: right, cfg: cfg)
        let latency = (cfg.outputLatencyMs + 1.5) / 1000.0 // + 约 50 cm 声程
        var echo = [Float](repeating: 0, count: micCount)
        for m in 0 ..< micCount {
            let refPos = (Double(m) / Self.micRate - latency) * refRate
            echo[m] = Self.cubic(played, at: refPos)
        }
        micEcho = echo

        var near = SpeechLikeSignal.make(count: micCount, sampleRate: Self.micRate, seed: cfg.seed &+ 101, level: cfg.nearLevel)
        let nearStart = Int(cfg.doubleTalkStart * Self.micRate)
        for i in 0 ..< min(nearStart, micCount) {
            near[i] = 0
        }
        micNear = near

        var rng = SimRNG(state: cfg.seed &+ 999)
        mic = (0 ..< micCount).map { echo[$0] + near[$0] + cfg.noiseLevel * rng.bipolar() }
    }

    /// 音箱（可选软削波失真）→ 房间脉冲响应（直达 + 早期反射 + 指数衰减扩散尾），左右声道路径不同。
    static func acousticPath(left: [Float], right: [Float], cfg: AECScenarioConfig) -> [Float] {
        let rate = cfg.referenceSampleRate
        func drive(_ x: [Float]) -> [Float] {
            guard cfg.speakerDrive > 0 else { return x }
            let k = 1 + cfg.speakerDrive * 4
            return x.map { tanh(k * $0) / k }
        }
        let rirL = roomImpulse(rate: rate, rt60: cfg.rt60, gain: cfg.echoGain, seed: cfg.seed &+ 21, directDelayMs: 0)
        let pathL = convolve(drive(left), rirL)
        guard cfg.stereo else { return pathL }
        let rirR = roomImpulse(rate: rate, rt60: cfg.rt60, gain: cfg.echoGain * 0.9, seed: cfg.seed &+ 37, directDelayMs: 0.9)
        let pathR = convolve(drive(right), rirR)
        return zip(pathL, pathR).map { $0 + $1 }
    }

    static func roomImpulse(rate: Double, rt60: Double, gain: Float, seed: UInt64, directDelayMs: Double) -> [Float] {
        let length = Int(min(rt60, 0.5) * rate)
        var rir = [Float](repeating: 0, count: max(length, 64))
        var rng = SimRNG(state: seed)
        let direct = Int(directDelayMs / 1000 * rate)
        rir[min(direct, rir.count - 1)] = gain
        for _ in 0 ..< 6 { // 桌面、墙面早期反射
            let idx = direct + Int(rng.range(0.002, 0.018) * rate)
            if idx < rir.count {
                rir[idx] += gain * Float(rng.range(-0.45, 0.45))
            }
        }
        let decay = 6.9 / (rt60 * rate) // 60 dB 衰减常数
        let tailStart = direct + Int(0.004 * rate)
        for i in tailStart ..< rir.count {
            let t = Double(i - tailStart)
            rir[i] += gain * 0.02 * rng.bipolar() * Float(exp(-decay * t))
        }
        return rir
    }

    static func convolve(_ x: [Float], _ h: [Float]) -> [Float] {
        let padded = [Float](repeating: 0, count: h.count - 1) + x
        var out = [Float](repeating: 0, count: x.count)
        let reversed = Array(h.reversed())
        vDSP_conv(padded, 1, reversed, 1, &out, 1, vDSP_Length(x.count), vDSP_Length(h.count))
        return out
    }

    static func cubic(_ x: [Float], at pos: Double) -> Float {
        let i = Int(floor(pos))
        guard i >= 1, i + 2 < x.count else { return 0 }
        let t = Float(pos - Double(i))
        let y0 = x[i - 1], y1 = x[i], y2 = x[i + 1], y3 = x[i + 2]
        let c1 = 0.5 * (y2 - y0)
        let c2 = y0 - 2.5 * y1 + 2 * y2 - 0.5 * y3
        let c3 = 0.5 * (y3 - y0) + 1.5 * (y1 - y2)
        return ((c3 * t + c2) * t + c1) * t + y1
    }
}
