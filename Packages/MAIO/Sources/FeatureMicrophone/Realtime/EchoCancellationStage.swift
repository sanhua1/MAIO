import Foundation

/// 回声消除实时指标（DSP 线程 → 探针 → UI / 诊断录音）。
public struct EchoStageMetrics: Equatable, Sendable {
    public var referenceDBFS: Float = -90
    /// LocalVQE 在 0～8 kHz 压掉的量（输入 / 输出能量比，约 0.5 s 平均）。
    public var suppressionDB: Float = 0
    /// 方案 C 当前的高频（8 kHz 以上）增益。
    public var highBandGainDB: Float = 0
    public var reference = EchoReferenceStatus()
    /// 配对参考相对（已延后的）麦克风的落后量（毫秒，> 0 表示参考晚于采集；已计入 FIFO 积压与采集安全延迟），nil = 还没测出。
    public var pairedLagMs: Double?
    /// 采集端安全延迟（毫秒，`CaptureDelayController`）。
    public var captureDelayMs: Double = 0
    /// 自身回环保护状态。
    public var loopback = LoopbackCanceller.Status()
    /// 模型是否加载成功（失败时本级直通）。
    public var modelLoaded = true

    public init() {}
}

/// 效果链中的回声消除级（ADR-0033）：参考流对齐管线 + LocalVQE v1.4-AEC（0～8 kHz）+ 方案 C 高频同步压制 + 诊断录音。
///
/// 每帧 768 样本（48 kHz，16 ms）= LocalVQE 的一个 hop：
/// ```
/// mic48 ─┬─ ↓3 ─ m16 ─ LocalVQE(m16, r16) ─ y16 ─ ↑3 ─────────────── low48 ─┐
///        │         └─ 延迟 1 hop ─ m16d ─ ↑3 ─ dry48 ─┐                     ├─ + ─ 输出
///        └─ 延迟 864 ────────────────────────── x48d ─┴─ − ─ high48 × g ───┘
/// ```
/// 低频与「干」低频走同一组滤波器，LocalVQE 不动信号时输出严格等于 mic 延迟 864 样本（18 ms），8 kHz 附近没有坑或峰。
/// 参考按「能拿到的最新」与麦克风配对（`EchoReferenceFIFO`）；参考可能晚于回声时，`CaptureDelayController` 把麦克风整体延后。
/// 只在 DSP 实时线程调用 `process`；参考样本由 Tap 回调线程经 `pipeline.push` 写入。
public final class EchoCancellationStage: @unchecked Sendable {
    public static let frameSize = AudioConstants.echoFrameSize
    static let hop = NeuralEchoCanceller.hopSize
    /// 整级相对输入的延迟（48 kHz 样本）：降采样 48 + LocalVQE 一个 hop 768 + 升采样 48。
    public static let latencySamples = ThirdRateFilter.groupDelay48k * 2 + frameSize

    public let pipeline = EchoReferencePipeline()
    public let recorder = EchoDiagnosticsRecorder()
    public let loopback = LoopbackCanceller()

    private let canceller: NeuralEchoCanceller?
    private let fifo = EchoReferenceFIFO()
    private let micDelay = SampleDelayLine(maxDelay: Int(CaptureDelayController.maximumMs * 48), maxBlock: frameSize)
    private var delayController = CaptureDelayController()
    private let micDown = ThirdRateDecimator(blockInput: frameSize)
    private let refDown = ThirdRateDecimator(blockInput: frameSize)
    private let lowUp = ThirdRateInterpolator(blockOutput: frameSize)
    private let dryUp = ThirdRateInterpolator(blockOutput: frameSize)
    private let bandFFT = RealFFT(size: hop)
    private var gain = HighBandGainTracker()
    private let scratch = StageBuffers(frame: frameSize, hop: hop, delay: latencySamples)
    private var renderEnergy: Double = 0
    private var renderSamples = 0
    private var suppressionIn: Double = 0
    private var suppressionOut: Double = 0
    private var metricsCountdown = 0
    public private(set) var metrics = EchoStageMetrics()

    public init(modelURL: URL? = NeuralEchoCanceller.bundledModelURL) {
        canceller = try? NeuralEchoCanceller(modelURL: modelURL)
        metrics.modelLoaded = canceller != nil
    }

    /// 记录写往虚拟麦克风的最终输出（自身回环保护用）。
    public func recordOwnOutput(_ samples: UnsafePointer<Float>, count: Int) {
        loopback.recordOwnOutput(samples, count: count)
    }

    public func reset() {
        loopback.reset()
        resetSignalPath()
        metrics = EchoStageMetrics()
        metrics.modelLoaded = canceller != nil
    }

    private func resetSignalPath() {
        fifo.reset()
        micDelay.reset()
        delayController.reset()
        canceller?.reset()
        micDown.reset()
        refDown.reset()
        lowUp.reset()
        dryUp.reset()
        gain.reset()
        scratch.reset()
    }

    /// 原地处理一帧（768 样本）已过高通的麦克风信号。`captureBacklog` 返回采集缓冲里尚未处理的帧数。
    public func process(_ frame: UnsafeMutablePointer<Float>, captureBacklog: () -> Int) {
        let n = Self.frameSize
        let regenerated = pipeline.feed(captureBacklog: captureBacklog) { reference in
            scratch.stereo.withUnsafeMutableBufferPointer { copy in
                guard let base = copy.baseAddress else { return }
                base.update(from: reference, count: copy.count)
                loopback.process(reference: base, frames: n)
                accumulateEnergy(base)
                fifo.push(interleavedStereo: base, frames: n)
            }
        }
        if regenerated { // 参考源重启（换输出设备）：回声路径变了，LocalVQE 重新找延迟
            loopback.reset()
            resetSignalPath()
        }
        scratch.ref48.withUnsafeMutableBufferPointer { ref in
            guard let refBase = ref.baseAddress else { return }
            fifo.pop(into: refBase, frames: n)
            let backlogMs = Double(fifo.backlog) / AudioConstants.sampleRate * 1000
            delayController.update(pairedLagMs: pipeline.instantLagMs.map { $0 + backlogMs })
            micDelay.process(frame, count: n, delay: delayController.delaySamples)
            let recording = recorder.isRecording
            if recording {
                scratch.micCopy.withUnsafeMutableBufferPointer { $0.baseAddress?.update(from: frame, count: n) }
            }
            processPaired(frame, reference: refBase)
            if recording {
                recordFrame(output: frame, reference: refBase)
            }
        }
        refreshMetrics()
    }

    /// 用已配对好的单声道参考（48 kHz，768 样本）原地处理一帧；离线复现真实录音（`AECReplayTests`）也走这里。
    /// 模型没加载成功时直通。
    public func processPaired(_ frame: UnsafeMutablePointer<Float>, reference: UnsafePointer<Float>) {
        guard let canceller else { return }
        cancel(frame, reference: reference, canceller: canceller)
    }

    private func cancel(_ frame: UnsafeMutablePointer<Float>, reference: UnsafePointer<Float>, canceller: NeuralEchoCanceller) {
        scratch.withPointers { p in
            micDown.process(frame, into: p.mic16)
            refDown.process(reference, into: p.ref16)
            canceller.process(mic: p.mic16, reference: p.ref16, output: p.out16)
            // LocalVQE 输出比输入晚一个 hop：与上一帧的 m16 对齐
            lowUp.process(p.out16, into: p.low48)
            dryUp.process(p.micPrev16, into: p.dry48)
            let gIn = gain.bandEnergy(p.micPrev16, fft: bandFFT, real: &scratch.fftReal, imag: &scratch.fftImag)
            let gOut = gain.bandEnergy(p.out16, fft: bandFFT, real: &scratch.fftReal, imag: &scratch.fftImag)
            let previousGain = gain.linearGain
            let nextGain = gain.update(inputBandEnergy: gIn, outputBandEnergy: gOut)
            accumulateSuppression(input: p.micPrev16, output: p.out16)
            mixBands(frame, pointers: p, from: previousGain, to: nextGain)
            p.micPrev16.update(from: p.mic16, count: Self.hop)
        }
    }

    /// 输出 = 低频 + g ×（延迟后的原信号 − 干低频）；g 在一帧内线性过渡，避免帧边界台阶。
    private func mixBands(_ frame: UnsafeMutablePointer<Float>, pointers p: StageBuffers.Pointers, from g0: Float, to g1: Float) {
        let n = Self.frameSize
        let delay = Self.latencySamples
        // 延迟线：前 delay 个是历史，追加本帧后取最前面 n 个作为对齐的原信号
        (p.delayLine + delay).update(from: frame, count: n)
        let step = (g1 - g0) / Float(n)
        for i in 0 ..< n {
            let g = g0 + step * Float(i + 1)
            frame[i] = p.low48[i] + g * (p.delayLine[i] - p.dry48[i])
        }
        p.delayLine.update(from: p.delayLine + n, count: delay)
    }

    private func recordFrame(output: UnsafePointer<Float>, reference: UnsafePointer<Float>) {
        scratch.micCopy.withUnsafeBufferPointer { mic in
            guard let micBase = mic.baseAddress else { return }
            recorder.writeFrame(microphone: micBase, reference: reference, output: output, metrics: metrics)
        }
    }

    private func accumulateEnergy(_ reference: UnsafePointer<Float>) {
        let count = Self.frameSize * 2
        var acc: Float = 0
        for i in 0 ..< count {
            acc += reference[i] * reference[i]
        }
        renderEnergy += Double(acc)
        renderSamples += count
    }

    private func accumulateSuppression(input: UnsafePointer<Float>, output: UnsafePointer<Float>) {
        var eIn: Float = 0
        var eOut: Float = 0
        for i in 0 ..< Self.hop {
            eIn += input[i] * input[i]
            eOut += output[i] * output[i]
        }
        suppressionIn += Double(eIn)
        suppressionOut += Double(eOut)
    }

    /// 指标每 4 帧（64 ms）刷新一次；抑制量按约 0.5 s 指数平均。
    private func refreshMetrics() {
        metricsCountdown -= 1
        guard metricsCountdown <= 0 else { return }
        metricsCountdown = 4
        let meanSquare = renderSamples > 0 ? renderEnergy / Double(renderSamples) : 0
        metrics.referenceDBFS = Float(10 * log10(max(meanSquare, 1e-9)))
        renderEnergy = 0
        renderSamples = 0
        let suppression = Float(10 * log10((suppressionIn + 1e-9) / (suppressionOut + 1e-9)))
        metrics.suppressionDB = 0.85 * metrics.suppressionDB + 0.15 * suppression
        suppressionIn = 0
        suppressionOut = 0
        metrics.highBandGainDB = gain.gainDB
        metrics.reference = pipeline.status
        let backlogMs = Double(fifo.backlog) / AudioConstants.sampleRate * 1000
        metrics.pairedLagMs = pipeline.status.lagMs.map { $0 + backlogMs - delayController.delayMs }
        metrics.captureDelayMs = delayController.delayMs
        metrics.loopback = loopback.status
    }
}

/// 回声消除级的预分配工作缓冲（实时线程零分配）。
final class StageBuffers {
    struct Pointers {
        let mic16: UnsafeMutablePointer<Float>
        let micPrev16: UnsafeMutablePointer<Float>
        let ref16: UnsafeMutablePointer<Float>
        let out16: UnsafeMutablePointer<Float>
        let low48: UnsafeMutablePointer<Float>
        let dry48: UnsafeMutablePointer<Float>
        let delayLine: UnsafeMutablePointer<Float>
    }

    var micCopy: [Float]
    var stereo: [Float]
    var ref48: [Float]
    var fftReal: [Float]
    var fftImag: [Float]
    private let hop: Int
    private let frame: Int
    private let delay: Int
    /// 16 kHz 四段 + 48 kHz 两段 + 延迟线，放在一块内存里，避免多层 withUnsafe 嵌套。
    private let block: UnsafeMutablePointer<Float>
    private let blockCount: Int

    init(frame: Int, hop: Int, delay: Int) {
        self.frame = frame
        self.hop = hop
        self.delay = delay
        micCopy = [Float](repeating: 0, count: frame)
        stereo = [Float](repeating: 0, count: frame * 2)
        ref48 = [Float](repeating: 0, count: frame)
        fftReal = [Float](repeating: 0, count: hop / 2 + 1)
        fftImag = [Float](repeating: 0, count: hop / 2 + 1)
        blockCount = hop * 4 + frame * 2 + delay + frame
        block = .allocate(capacity: blockCount)
        block.initialize(repeating: 0, count: blockCount)
    }

    func reset() {
        block.update(repeating: 0, count: blockCount)
    }

    func withPointers<R>(_ body: (Pointers) -> R) -> R {
        body(Pointers(
            mic16: block,
            micPrev16: block + hop,
            ref16: block + hop * 2,
            out16: block + hop * 3,
            low48: block + hop * 4,
            dry48: block + hop * 4 + frame,
            delayLine: block + hop * 4 + frame * 2,
        ))
    }

    deinit {
        block.deallocate()
    }
}
