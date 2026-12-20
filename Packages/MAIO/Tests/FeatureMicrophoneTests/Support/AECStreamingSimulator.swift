import FeatureMicrophone
import Foundation

/// 被测的「参考流 + 麦克风 → AEC」流式接入策略。
protocol AECStreamingStrategy: AnyObject {
    /// Tap 回调：交错立体声（或单声道）原生采样率参考样本 + 首帧主机时间（秒）。
    func pushReference(interleaved: [Float], channels: Int, hostSeconds: Double)
    /// 麦克风回调：48 kHz 单声道样本 + 首帧主机时间；返回本次 DSP 调度处理完成的输出样本。
    func pushCapture(_ samples: [Float], hostSeconds: Double) -> [Float]
}

/// 按真实时间线交替投递两路回调（两套独立时钟 + Tap 到达抖动），模拟 CoreAudio 实际调度。
enum AECStreamingSimulator {
    static func run(_ scenario: AECScenario, strategy: AECStreamingStrategy) -> [Float] {
        let cfg = scenario.config
        let refRate = cfg.referenceSampleRate * (1 + cfg.referenceClockPPM * 1e-6)
        let channels = cfg.stereo ? 2 : 1
        var rng = SimRNG(state: cfg.seed &+ 555)

        var output: [Float] = []
        output.reserveCapacity(scenario.mic.count)
        var micPos = 0
        var refPos = 0
        let refLimit = scenario.referenceLeft.count - cfg.referenceChunk

        var nextMicTime = Double(cfg.micChunk) / AECScenario.micRate + cfg.inputLatencyMs / 1000
        var nextRefTime = Double(cfg.referenceChunk) / refRate
        var refJitter = rng.range(0, cfg.referenceJitterMs / 1000)

        while micPos + cfg.micChunk <= scenario.mic.count {
            if refPos < refLimit, nextRefTime + refJitter <= nextMicTime {
                var chunk = [Float](repeating: 0, count: cfg.referenceChunk * channels)
                for i in 0 ..< cfg.referenceChunk {
                    if channels == 2 {
                        chunk[2 * i] = scenario.referenceLeft[refPos + i]
                        chunk[2 * i + 1] = scenario.referenceRight[refPos + i]
                    } else {
                        chunk[i] = scenario.referenceLeft[refPos + i]
                    }
                }
                let stamp = Double(refPos) / refRate + rng.range(-2e-5, 2e-5)
                strategy.pushReference(interleaved: chunk, channels: channels, hostSeconds: stamp)
                refPos += cfg.referenceChunk
                nextRefTime += Double(cfg.referenceChunk) / refRate
                refJitter = rng.range(0, cfg.referenceJitterMs / 1000)
            } else {
                let chunk = Array(scenario.mic[micPos ..< micPos + cfg.micChunk])
                let stamp = Double(micPos) / AECScenario.micRate + rng.range(-2e-5, 2e-5)
                output += strategy.pushCapture(chunk, hostSeconds: stamp)
                micPos += cfg.micChunk
                nextMicTime += Double(cfg.micChunk) / AECScenario.micRate
            }
        }
        return output
    }
}

/// 回声消除质量指标。
struct AECQuality: CustomStringConvertible {
    /// 远端独占段（已收敛）回声抑制量（dB），越大越好。
    var erleDB: Double
    /// 双讲段近端人声保真度 SDR（dB），越大越好。
    var doubleTalkSDR: Double
    /// 近端独占段人声保真度 SDR（dB），越大越好。
    var nearOnlySDR: Double

    var description: String {
        String(format: "ERLE=%.1f dB, 双讲SDR=%.1f dB, 近端SDR=%.1f dB", erleDB, doubleTalkSDR, nearOnlySDR)
    }

    static func measure(_ scenario: AECScenario, output: [Float], convergeSeconds: Double = 4) -> AECQuality {
        let cfg = scenario.config
        let r = AECScenario.micRate
        let lag = bestLag(reference: scenario.micNear, output: output, from: Int(cfg.nearOnlyStart * r), maxLag: 2400)
        let echoRange = Int(convergeSeconds * r) ..< Int(cfg.doubleTalkStart * r)
        let dtRange = Int((cfg.doubleTalkStart + 0.5) * r) ..< Int(cfg.nearOnlyStart * r)
        let nearRange = Int((cfg.nearOnlyStart + 0.3) * r) ..< min(scenario.mic.count, output.count + lag) - 1

        let echoIn = power(scenario.mic, echoRange)
        let echoOut = power(output, echoRange.shifted(by: lag), limit: output.count)
        return AECQuality(
            erleDB: 10 * log10(echoIn / max(echoOut, 1e-14)),
            doubleTalkSDR: sdr(scenario.micNear, output, dtRange, lag: lag),
            nearOnlySDR: sdr(scenario.micNear, output, nearRange, lag: lag),
        )
    }

    /// AEC 内部有固定处理延迟：在近端独占段用互相关找到输出相对输入的样本延迟。
    private static func bestLag(reference: [Float], output: [Float], from start: Int, maxLag: Int) -> Int {
        let len = 24000
        guard start + len + maxLag < output.count else { return 0 }
        var best = 0
        var bestScore = -Double.infinity
        for lag in 0 ... maxLag {
            var acc = 0.0
            for i in stride(from: start, to: start + len, by: 2) {
                acc += Double(reference[i]) * Double(output[i + lag])
            }
            if acc > bestScore {
                bestScore = acc
                best = lag
            }
        }
        return best
    }

    private static func power(_ x: [Float], _ range: Range<Int>, limit: Int? = nil) -> Double {
        let hi = min(range.upperBound, limit ?? x.count)
        guard range.lowerBound < hi else { return 0 }
        var acc = 0.0
        for i in range.lowerBound ..< hi {
            acc += Double(x[i]) * Double(x[i])
        }
        return acc / Double(hi - range.lowerBound)
    }

    /// 频谱幅度域 SDR（对 AEC 子带滤波器组的相位变化不敏感）：Σ|N|² / Σ(|Y|−|N|)²，统计 190 Hz～16 kHz。
    /// 同时惩罚近端人声被压（|Y|<|N|）与残留回声（|Y|>|N|）。
    static func sdr(
        _ near: [Float],
        _ output: [Float],
        _ range: Range<Int>,
        lag: Int,
        bins: ClosedRange<Int> = 2 ... 170,
    ) -> Double {
        let fft = RealFFT(size: 512)
        var nr = [Float](repeating: 0, count: fft.binCount), ni = nr, yr = nr, yi = nr
        var sig = 0.0
        var err = 0.0
        var start = range.lowerBound
        while start + 512 <= range.upperBound, start + lag + 512 <= output.count {
            near.withUnsafeBufferPointer { p in
                if let b = p.baseAddress {
                    fft.forwardWindowed(b + start, outReal: &nr, outImag: &ni)
                }
            }
            output.withUnsafeBufferPointer { p in
                if let b = p.baseAddress {
                    fft.forwardWindowed(b + start + lag, outReal: &yr, outImag: &yi)
                }
            }
            for k in bins {
                let n = Double(hypot(nr[k], ni[k]))
                let y = Double(hypot(yr[k], yi[k]))
                sig += n * n
                err += (y - n) * (y - n)
            }
            start += 256
        }
        return 10 * log10(sig / max(err, 1e-14))
    }
}

private extension Range<Int> {
    func shifted(by d: Int) -> Range<Int> {
        (lowerBound + d) ..< (upperBound + d)
    }
}
