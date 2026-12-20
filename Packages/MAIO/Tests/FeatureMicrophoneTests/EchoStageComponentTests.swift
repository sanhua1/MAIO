@testable import FeatureMicrophone
import Foundation
import Testing

/// 回声消除级各组件（ADR-0033）。
struct EchoStageComponentTests {
    private static func noise(_ count: Int, seed: UInt64, level: Float = 0.1) -> [Float] {
        var rng = SimRNG(state: seed)
        return (0 ..< count).map { _ in Float(rng.range(-1, 1)) * level }
    }

    private static func correlationLag(_ a: [Float], _ b: [Float], maxLag: Int, from: Int, length: Int) -> Int {
        var best = 0
        var bestScore = -Double.infinity
        for lag in 0 ... maxLag {
            var acc = 0.0
            for i in from ..< from + length {
                acc += Double(a[i]) * Double(b[i + lag])
            }
            if acc > bestScore {
                bestScore = acc
                best = lag
            }
        }
        return best
    }

    @Test
    func `内置模型能加载，参考为零时输出约等于输入且晚一个 hop`() throws {
        let canceller = try NeuralEchoCanceller()
        let hop = NeuralEchoCanceller.hopSize
        let mic = SpeechLikeSignal.make(count: hop * 250, sampleRate: 16000, seed: 3, level: 0.2)
        let zero = [Float](repeating: 0, count: hop)
        var out = [Float](repeating: 0, count: mic.count)
        mic.withUnsafeBufferPointer { m in
            out.withUnsafeMutableBufferPointer { o in
                for f in 0 ..< mic.count / hop {
                    canceller.process(
                        mic: m.baseAddress.unsafelyUnwrapped + f * hop,
                        reference: zero,
                        output: o.baseAddress.unsafelyUnwrapped + f * hop,
                    )
                }
            }
        }
        let lag = Self.correlationLag(mic, out, maxLag: 600, from: 16000, length: 16000)
        #expect(lag == hop)
        let rmsIn = sqrt(mic[16000 ..< 48000].map { Double($0 * $0) }.reduce(0, +) / 32000)
        let rmsOut = sqrt(out[(16000 + hop) ..< (48000 + hop)].map { Double($0 * $0) }.reduce(0, +) / 32000)
        #expect(abs(20 * log10(rmsOut / rmsIn)) < 1.5)
    }

    @Test
    func `不在白名单里的模型文件加载失败`() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).gguf")
        try Data(repeating: 7, count: 4096).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(throws: NeuralEchoCanceller.LoadError.loadFailed) { try NeuralEchoCanceller(modelURL: url) }
        #expect(throws: NeuralEchoCanceller.LoadError.modelMissing) { try NeuralEchoCanceller(modelURL: nil) }
    }

    @Test
    func `降采样再升采样：低频原样保留并延迟 96 样本，8 kHz 以上被滤掉`() {
        let n = EchoCancellationStage.frameSize
        let frames = 40
        let x = Self.noise(n * frames, seed: 11)
        let down = ThirdRateDecimator(blockInput: n)
        let up = ThirdRateInterpolator(blockOutput: n)
        var y = [Float](repeating: 0, count: x.count)
        var mid = [Float](repeating: 0, count: n / 3)
        x.withUnsafeBufferPointer { xp in
            y.withUnsafeMutableBufferPointer { yp in
                for f in 0 ..< frames {
                    down.process(xp.baseAddress.unsafelyUnwrapped + f * n, into: &mid)
                    up.process(mid, into: yp.baseAddress.unsafelyUnwrapped + f * n)
                }
            }
        }
        let delay = ThirdRateFilter.groupDelay48k * 2
        #expect(Self.correlationLag(x, y, maxLag: 300, from: 4000, length: 8000) == delay)
        let seconds = 0.1 ... 0.6
        let lowIn = RecordingMetrics.bandLevel(x, seconds: seconds, highHz: 6000)
        let lowOut = RecordingMetrics.bandLevel(y, seconds: seconds, highHz: 6000, offset: delay)
        let highOut = RecordingMetrics.bandLevel(y, seconds: seconds, lowHz: 9000, offset: delay)
        let highIn = RecordingMetrics.bandLevel(x, seconds: seconds, lowHz: 9000)
        #expect(abs(lowOut - lowIn) < 0.3)
        #expect(highOut < highIn - 60)
    }

    @Test
    func `没有回声时整级输出与输入一致：高频不被压、延迟固定`() {
        let n = EchoCancellationStage.frameSize
        let stage = EchoCancellationStage()
        let mic = SpeechLikeSignal.make(count: n * 250, sampleRate: 48000, seed: 5, level: 0.2)
        let output = RecordingMetrics.replay(mic: mic, reference: [Float](repeating: 0, count: mic.count), stage: stage)
        let lag = EchoCancellationStage.latencySamples
        #expect(Self.correlationLag(mic, output, maxLag: 1200, from: 48000, length: 24000) == lag)
        let seconds = 1.0 ... 3.5
        let full = RecordingMetrics.bandLevel(output, seconds: seconds, offset: lag) - RecordingMetrics.bandLevel(
            mic,
            seconds: seconds,
        )
        let high = RecordingMetrics.bandLevel(output, seconds: seconds, lowHz: 8500, offset: lag)
            - RecordingMetrics.bandLevel(mic, seconds: seconds, lowHz: 8500)
        #expect(abs(full) < 1)
        #expect(abs(high) < 1.5)
        #expect(stage.metrics.highBandGainDB > -1)
    }

    @Test
    func `参考 FIFO：不够补零不记欠账，长期积压时丢掉旧的只留 4 ms`() {
        let fifo = EchoReferenceFIFO()
        var out = [Float](repeating: 1, count: 768)
        fifo.pop(into: &out, frames: 768)
        #expect(out.allSatisfy { $0 == 0 })
        let stereo = (0 ..< 768 * 2).map { Float($0 / 2) } // 左右相同：第 k 帧 = k
        stereo.withUnsafeBufferPointer { fifo.push(interleavedStereo: $0.baseAddress.unsafelyUnwrapped, frames: 768) }
        fifo.pop(into: &out, frames: 768)
        #expect(out[0] == 0 && out[767] == 767) // 刚到的参考直接配对，不被之前的欠账吃掉

        stereo.withUnsafeBufferPointer { fifo.push(interleavedStereo: $0.baseAddress.unsafelyUnwrapped, frames: 600) }
        for _ in 0 ..< EchoReferenceFIFO.windowPops * 2 { // 一直多积压 600 个样本（12.5 ms）
            stereo.withUnsafeBufferPointer { fifo.push(interleavedStereo: $0.baseAddress.unsafelyUnwrapped, frames: 768) }
            fifo.pop(into: &out, frames: 768)
        }
        #expect(fifo.backlog == EchoReferenceFIFO.keep)
    }

    @Test
    func `安全延迟：只按持续的落后量增加，偶发尖峰不加，只增不减`() {
        var controller = CaptureDelayController()
        let window = CaptureDelayController.windowFrames
        for i in 0 ..< window * 5 { // 每个窗口只有一帧尖峰 30 ms，其余 2 ms
            controller.update(pairedLagMs: i % window == 0 && i < window ? 30 : 2)
        }
        #expect(controller.delayMs == 0)
        for _ in 0 ..< window * 5 {
            controller.update(pairedLagMs: 12)
        }
        #expect(controller.delayMs == 9) // 12 + 2 余量 − 5 物理路径
        for _ in 0 ..< window * 10 {
            controller.update(pairedLagMs: -20)
        }
        #expect(controller.delayMs == 9)
        for _ in 0 ..< window * 10 {
            controller.update(pairedLagMs: 300)
        }
        #expect(controller.delayMs == CaptureDelayController.maximumMs)
    }

    @Test
    func `高频增益：回声出现时快压、消失后慢放，不低于下限`() {
        var tracker = HighBandGainTracker()
        tracker.update(inputBandEnergy: 1, outputBandEnergy: 1e-4) // 目标 −40 dB
        #expect(tracker.gainDB < -20)
        for _ in 0 ..< 5 {
            tracker.update(inputBandEnergy: 1, outputBandEnergy: 1e-4)
        }
        #expect(tracker.gainDB < -39)
        tracker.update(inputBandEnergy: 1, outputBandEnergy: 1)
        #expect(tracker.gainDB < -30) // 释放慢
        for _ in 0 ..< 60 {
            tracker.update(inputBandEnergy: 1, outputBandEnergy: 1)
        }
        #expect(tracker.gainDB > -0.5)
        for _ in 0 ..< 30 {
            tracker.update(inputBandEnergy: 1, outputBandEnergy: 0)
        }
        #expect(tracker.gainDB >= HighBandGainTracker.floorDB - 0.01)
    }

    @Test
    func `延迟线：按指定样本数延后，延迟变大时接续`() {
        let line = SampleDelayLine(maxDelay: 1920, maxBlock: 768)
        var block = (0 ..< 768).map(Float.init)
        line.process(&block, count: 768, delay: 100)
        #expect(block[99] == 0 && block[100] == 0 && block[101] == 1)
        var next = (768 ..< 1536).map(Float.init)
        line.process(&next, count: 768, delay: 100)
        #expect(next[0] == 668)
    }
}
