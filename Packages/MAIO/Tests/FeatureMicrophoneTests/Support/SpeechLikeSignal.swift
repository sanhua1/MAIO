import Foundation

/// 测试用确定性伪随机数（LCG）。
struct SimRNG {
    var state: UInt64

    mutating func unit() -> Double {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Double((state >> 11) & 0x1F_FFFF_FFFF_FFFF) / Double(0x1F_FFFF_FFFF_FFFF)
    }

    mutating func bipolar() -> Float {
        Float(unit() * 2 - 1)
    }

    mutating func range(_ lo: Double, _ hi: Double) -> Double {
        lo + (hi - lo) * unit()
    }
}

/// 生成非稳态、类语音的测试信号：音节包络 + 变化基频脉冲/噪声激励 + 两个随音节切换的共振峰。
/// 比白噪声更接近真实人声/外放内容，能暴露延迟估计、双讲检测和非线性抑制的问题。
enum SpeechLikeSignal {
    static func make(count: Int, sampleRate: Double, seed: UInt64, level: Float = 0.25) -> [Float] {
        var rng = SimRNG(state: seed)
        var out = [Float](repeating: 0, count: count)
        var pos = 0
        var phase = 0.0
        var f1 = Resonator()
        var f2 = Resonator()
        while pos < count {
            let syllable = Int(rng.range(0.12, 0.32) * sampleRate)
            let gap = rng.unit() < 0.25 ? Int(rng.range(0.15, 0.45) * sampleRate) : Int(0.02 * sampleRate)
            let pitch = rng.range(110, 230)
            f1.tune(freq: rng.range(300, 900), q: 6, sampleRate: sampleRate)
            f2.tune(freq: rng.range(1000, 2800), q: 8, sampleRate: sampleRate)
            let voiced = rng.unit() < 0.8
            for i in 0 ..< syllable where pos + i < count {
                let env = Float(sin(Double.pi * Double(i) / Double(syllable)))
                phase += pitch / sampleRate
                var excitation: Float = rng.bipolar() * 0.35
                if voiced, phase >= 1 {
                    phase -= 1
                    excitation += 3.0
                }
                let shaped = f1.process(excitation) + 0.6 * f2.process(excitation)
                out[pos + i] = env * shaped
            }
            pos += syllable + gap
        }
        normalize(&out, rms: level)
        return out
    }

    static func normalize(_ x: inout [Float], rms target: Float) {
        let sum = x.reduce(0.0) { $0 + Double($1 * $1) }
        let rms = sqrt(sum / Double(max(x.count, 1)))
        guard rms > 1e-9 else { return }
        let g = target / Float(rms)
        for i in x.indices {
            x[i] *= g
        }
    }
}

/// 二阶带通共振器（RBJ）。
struct Resonator {
    private var b0: Float = 0, b2: Float = 0, a1: Float = 0, a2: Float = 0
    private var x1: Float = 0, x2: Float = 0, y1: Float = 0, y2: Float = 0

    mutating func tune(freq: Double, q: Double, sampleRate: Double) {
        let w = 2 * Double.pi * freq / sampleRate
        let alpha = sin(w) / (2 * q)
        let a0 = 1 + alpha
        b0 = Float(alpha / a0)
        b2 = Float(-alpha / a0)
        a1 = Float(-2 * cos(w) / a0)
        a2 = Float((1 - alpha) / a0)
    }

    mutating func process(_ x: Float) -> Float {
        let y = b0 * x + b2 * x2 - a1 * y1 - a2 * y2
        x2 = x1
        x1 = x
        y2 = y1
        y1 = y
        return y
    }
}
