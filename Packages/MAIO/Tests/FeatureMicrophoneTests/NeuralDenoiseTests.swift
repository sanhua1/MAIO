@testable import FeatureMicrophone
import Foundation
import Testing

struct NeuralDenoiseTests {
    @Test
    func `DeepFilterNet3 模型能加载并把纯白噪声压低 20 dB 以上`() throws {
        let model = try DeepFilterNetDenoiser()
        var rng = NeuralSeededRNG(seed: 3)
        let frame = FrameDenoiserConstants.frameSize
        let frames = 300 // 3 秒
        let input = (0 ..< frame * frames).map { _ in rng.nextFloat(amplitude: 0.05) }
        var output = [Float](repeating: 0, count: input.count)
        input.withUnsafeBufferPointer { inPtr in
            output.withUnsafeMutableBufferPointer { outPtr in
                guard let i = inPtr.baseAddress, let o = outPtr.baseAddress else { return }
                for f in 0 ..< frames {
                    model.process(i + f * frame, o + f * frame)
                }
            }
        }
        let tail = 48000
        let ratio = 20 * log10(rms(Array(output.suffix(tail))) / rms(Array(input.suffix(tail))))
        #expect(ratio < -20)
        #expect(model.latencySamples == 1440)
    }

    @Test
    func `DeepFilterNet3 重置后输出与新建实例完全一致`() throws {
        let model = try DeepFilterNetDenoiser()
        var rng = NeuralSeededRNG(seed: 9)
        let input = (0 ..< FrameDenoiserConstants.frameSize * 100).map { _ in rng.nextFloat(amplitude: 0.05) }
        _ = run(model, input)
        model.reset()
        let afterReset = run(model, input)
        let fresh = try run(DeepFilterNetDenoiser(), input)
        #expect(afterReset == fresh)
    }

    @Test
    func `神经降噪级把 512 节奏适配到 480 帧，干声与模型输出严格按总延迟对齐`() {
        let fake = DelayModel(latency: 100)
        let stage = NeuralDenoiseStage(model: fake)
        let total = 100 + FrameDenoiserConstants.frameSize
        #expect(stage.latencySamples == total)
        let hop = AudioConstants.hopSize
        let input = (0 ..< hop * 40).map { Float(sin(Double($0) * 0.013)) }
        // limGain = 0.5：模型输出（= 延迟的输入）与延迟的干声各一半，相加仍应严格等于延迟的输入
        let output = runStage(stage, input: input, limGain: 0.5)
        var maxErr: Float = 0
        for i in total ..< input.count {
            maxErr = max(maxErr, abs(output[i] - input[i - total]))
        }
        #expect(maxErr < 1e-5)
    }

    @Test
    func `模型没加载成功时原样放过`() {
        let stage = NeuralDenoiseStage(model: nil)
        let input = (0 ..< AudioConstants.hopSize * 4).map { Float($0 % 7) * 0.01 }
        #expect(!stage.isAvailable)
        #expect(runStage(stage, input: input, limGain: 0) == input)
    }

    @Test
    func `旧配置里已删除的经典降噪 / RNNoise 字段被忽略，强度映射到最多压多少 dB`() throws {
        let legacy = Data(#"""
        {"denoiseEnabled": true, "denoiseEngine": "rnnoise", "denoiseMode": "profile",
         "useCustomParameters": true, "customAlpha": 2.5, "strength": 0.3}
        """#.utf8)
        let migrated = try JSONDecoder().decode(MicrophoneSettings.self, from: legacy)
        #expect(migrated.denoiseEnabled)
        #expect(migrated.strength == 0.3)
        #expect(DenoisePreset.dryMix(forStrength: 1) == 0)
        #expect(abs(DenoisePreset.dryMix(forStrength: 0.25) - Float(pow(10, -18.0 / 20))) < 1e-4)
    }

    private func runStage(
        _ stage: NeuralDenoiseStage,
        input: [Float],
        limGain: Float,
    ) -> [Float] {
        let hop = AudioConstants.hopSize
        var output: [Float] = []
        var offset = 0
        while offset + hop <= input.count {
            var chunk = Array(input[offset ..< offset + hop])
            chunk.withUnsafeMutableBufferPointer { stage.process($0, limGain: limGain) }
            output.append(contentsOf: chunk)
            offset += hop
        }
        return output
    }

    private func run(_ model: any FrameDenoiser, _ input: [Float]) -> [Float] {
        let frame = FrameDenoiserConstants.frameSize
        var output = [Float](repeating: 0, count: input.count)
        input.withUnsafeBufferPointer { inPtr in
            output.withUnsafeMutableBufferPointer { outPtr in
                guard let i = inPtr.baseAddress, let o = outPtr.baseAddress else { return }
                for f in 0 ..< input.count / frame {
                    model.process(i + f * frame, o + f * frame)
                }
            }
        }
        return output
    }

    private func rms(_ x: [Float]) -> Double {
        sqrt(x.reduce(0.0) { $0 + Double($1 * $1) } / Double(max(x.count, 1)))
    }
}

/// 假模型：输出 = 输入延迟 latency 个样本
private final class DelayModel: FrameDenoiser, @unchecked Sendable {
    let latencySamples: Int
    private var history: [Float]

    init(latency: Int) {
        latencySamples = latency
        history = [Float](repeating: 0, count: latency)
    }

    func process(_ input: UnsafePointer<Float>, _ output: UnsafeMutablePointer<Float>) {
        let frame = FrameDenoiserConstants.frameSize
        history.append(contentsOf: UnsafeBufferPointer(start: input, count: frame))
        for i in 0 ..< frame {
            output[i] = history[i]
        }
        history.removeFirst(frame)
    }

    func reset() {
        history = [Float](repeating: 0, count: latencySamples)
    }
}

private struct NeuralSeededRNG {
    var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func nextFloat(amplitude: Float) -> Float {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        let unit = Float((state >> 33) & 0x7FFF_FFFF) / Float(0x7FFF_FFFF)
        return (unit * 2.0 - 1.0) * amplitude
    }
}
