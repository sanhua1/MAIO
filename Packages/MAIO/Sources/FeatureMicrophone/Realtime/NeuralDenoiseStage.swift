import Foundation

/// DeepFilterNet3 降噪级（ADR-0034）：把内核每次 512 个样本的节奏适配到模型的 480 样本帧，并做干湿混合。
/// - 输出 = 模型输出 ×（1 − lim）+ 同样延迟的原始信号 × lim。lim 来自强度滑块对应的「最多压多少 dB」，
///   关闭降噪时 lim 平滑地走到 1（模型继续跑，延迟不变，开关不会爆音）。
/// - 总延迟 = 模型延迟 + 480（拼帧 FIFO 预先垫 480 个零，保证每次都能交出 512 个样本）。
/// - 只在实时线程调用；所有缓冲在初始化时分配。
final class NeuralDenoiseStage: @unchecked Sendable {
    static let hop = AudioConstants.hopSize
    static let frame = FrameDenoiserConstants.frameSize

    private let model: (any FrameDenoiser)?
    private var started = false

    private let inFifo: UnsafeMutablePointer<Float>
    private let outFifo: UnsafeMutablePointer<Float>
    private let dryLine: UnsafeMutablePointer<Float>
    private let wet: UnsafeMutablePointer<Float>
    private let fifoCapacity = 4096
    private let dryCapacity = 4096
    private var inCount = 0
    private var outCount = 0
    private var dryWrite = 0
    private var dryMix: Float = 1

    init(model: (any FrameDenoiser)?) {
        self.model = model
        inFifo = .allocate(capacity: fifoCapacity)
        outFifo = .allocate(capacity: fifoCapacity)
        dryLine = .allocate(capacity: dryCapacity)
        wet = .allocate(capacity: Self.frame)
        dryLine.initialize(repeating: 0, count: dryCapacity)
    }

    deinit {
        inFifo.deallocate()
        outFifo.deallocate()
        dryLine.deallocate()
        wet.deallocate()
    }

    /// 模型是否加载成功
    var isAvailable: Bool {
        model != nil
    }

    /// 总延迟（样本）；模型不可用时为 nil
    var latencySamples: Int? {
        model.map { $0.latencySamples + Self.frame }
    }

    func reset() {
        started = false
    }

    /// 处理一个 512 样本的 hop；模型没加载成功时原样放过。
    /// `limGain`：原始信号混入比例（0 = 不限，1 = 完全不降噪）。
    func process(_ samples: UnsafeMutableBufferPointer<Float>, limGain: Float) {
        guard samples.count == Self.hop, let base = samples.baseAddress, let model else { return }
        if !started {
            start(model, initialDryMix: limGain)
        }
        (inFifo + inCount).update(from: base, count: Self.hop)
        inCount += Self.hop
        while inCount >= Self.frame {
            runFrame(model, limGain: limGain)
        }
        base.update(from: outFifo, count: Self.hop)
        outCount -= Self.hop
        outFifo.update(from: outFifo + Self.hop, count: outCount)
    }

    private func start(_ model: any FrameDenoiser, initialDryMix: Float) {
        started = true
        model.reset()
        inCount = 0
        outFifo.update(repeating: 0, count: Self.frame)
        outCount = Self.frame
        dryLine.update(repeating: 0, count: dryCapacity)
        dryWrite = 0
        dryMix = initialDryMix
    }

    private func runFrame(_ model: any FrameDenoiser, limGain: Float) {
        model.process(inFifo, wet)
        let delay = model.latencySamples
        let step = (limGain - dryMix) / Float(Self.frame)
        let out = outFifo + outCount
        for i in 0 ..< Self.frame {
            dryLine[dryWrite] = inFifo[i]
            let dry = dryLine[(dryWrite - delay + dryCapacity) % dryCapacity]
            dryWrite = (dryWrite + 1) % dryCapacity
            dryMix += step
            out[i] = wet[i] + dryMix * (dry - wet[i])
        }
        outCount += Self.frame
        inCount -= Self.frame
        inFifo.update(from: inFifo + Self.frame, count: inCount)
    }
}
