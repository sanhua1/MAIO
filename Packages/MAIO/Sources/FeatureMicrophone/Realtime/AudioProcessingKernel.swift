import Foundation
import Synchronization

/// 实时 DSP 配置快照（主线程构建，原子交换给实时音频处理线程）。
public struct AudioKernelConfig: Equatable, Sendable {
    public var echoCancellationEnabled: Bool
    public var denoiseEnabled: Bool
    /// DeepFilterNet3 的原始信号混入比例（强度滑块映射）
    public var dryMix: Float
    public var highPassEnabled: Bool
    public var highPassFrequency: Double
    public var isMuted: Bool

    public init(from settings: MicrophoneSettings) {
        echoCancellationEnabled = settings.echoCancellationEnabled
        denoiseEnabled = settings.denoiseEnabled
        dryMix = DenoisePreset.dryMix(forStrength: settings.strength)
        highPassEnabled = settings.highPassEnabled
        highPassFrequency = settings.highPassFrequency
        isMuted = settings.isMuted
    }
}

/// 独立实时处理内核：
/// `InputRing` → 80 Hz 高通 → [可选 `EchoCancellationStage`：LocalVQE v1.4-AEC (16 ms / 768 帧) + 逐样本配对的系统外放参考流] →
/// DeepFilterNet3 降噪（`NeuralDenoiseStage`，ADR-0034）→
/// 静音淡入淡出 → `OutputRing` → `AdaptiveResampler`。
/// 仅在独立实时音频线程中运行，不触碰主线程状态或界面框架。
public final class AudioProcessingKernel: @unchecked Sendable {
    public let probe: SpectrumProbe

    private let inputRing = LockFreeRingBuffer(powerOfTwoCapacity: 16384)
    private let rawStageRing = LockFreeRingBuffer(powerOfTwoCapacity: 4096)
    private let aecStageRing = LockFreeRingBuffer(powerOfTwoCapacity: 4096)
    private let outputRing = LockFreeRingBuffer(powerOfTwoCapacity: 16384)
    private let outResampler = AdaptiveResampler(targetLevel: 1024, maxLevel: 4096)

    private let pendingConfig: Mutex<AudioKernelConfig>
    private let running = Atomic<Bool>(false)
    private let signal = DispatchSemaphore(value: 0)
    private var workerThread: Thread?

    private var wasAECEnabled: Bool = false
    private var highPass = HighPassFilter(cutoffHz: 80)
    private let echoStage = EchoCancellationStage()
    private let neuralStage: NeuralDenoiseStage
    private let rawSpectrum = SpectrumAnalyzer()
    private let outputSpectrum = SpectrumAnalyzer()
    private var muteGain: Float = 1.0

    // 预分配实时线程工作缓冲
    private var aecInFrame = [Float](repeating: 0, count: EchoCancellationStage.frameSize)
    private var rawHop = [Float](repeating: 0, count: AudioConstants.hopSize)
    private var procHop = [Float](repeating: 0, count: AudioConstants.hopSize)
    private var rawMagScratch = [Float](repeating: 0, count: AudioConstants.binCount)
    private var procMagScratch = [Float](repeating: 0, count: AudioConstants.binCount)

    public init(
        config: AudioKernelConfig,
        probe: SpectrumProbe = SpectrumProbe(),
        denoiseModel: (any FrameDenoiser)? = NeuralDenoiseModelLoader.loadBundled(),
    ) {
        self.probe = probe
        neuralStage = NeuralDenoiseStage(model: denoiseModel)
        pendingConfig = Mutex(config)
    }

    public func start() {
        guard !running.exchange(true, ordering: .acquiringAndReleasing) else { return }
        resetBuffers()
        echoStage.pipeline.resetCaptureClock()

        let thread = Thread { [weak self] in
            self?.runLoop()
        }
        thread.name = "app.maio.microphone.dsp"
        thread.qualityOfService = .userInteractive
        workerThread = thread
        thread.start()
    }

    public func stop() {
        guard running.exchange(false, ordering: .acquiringAndReleasing) else { return }
        signal.signal()
        workerThread = nil
        resetBuffers()
    }

    public func updateConfig(_ config: AudioKernelConfig) {
        pendingConfig.withLock { $0 = config }
    }

    /// 由物理麦克风 AUHAL 输入回调调用（48 kHz 单声道 Float32）。
    /// `hostSeconds` 为该缓冲首帧的主机时间（秒），供回声消除测量采集端真实采样率。
    public func pushInputSamples(_ samples: UnsafePointer<Float>, count: Int, hostSeconds: Double) {
        guard running.load(ordering: .acquiring), count > 0 else { return }
        writeDroppingOldest(to: inputRing, source: samples, count: count)
        echoStage.pipeline.recordCapture(frames: count, hostSeconds: hostSeconds)
        if inputRing.availableToRead >= AudioConstants.hopSize {
            signal.signal()
        }
    }

    /// 系统外放参考源（重新）启动时调用，传入 Tap 原生采样率；DSP 线程会在下一帧重置对齐状态与回声消除。
    public func configureReference(sourceSampleRate: Double) {
        echoStage.pipeline.configure(sourceSampleRate: sourceSampleRate)
    }

    /// 由系统外放 Process Tap 回调调用（原生采样率交错立体声 Float32 参考信号 + 首帧主机时间）。
    public func pushReferenceSamples(interleaved samples: UnsafePointer<Float>, frames: Int, hostSeconds: Double) {
        guard running.load(ordering: .acquiring), frames > 0 else { return }
        echoStage.pipeline.push(interleaved: samples, frames: frames, hostSeconds: hostSeconds)
    }

    /// 回声消除诊断录音器（主线程 arm / collect，DSP 线程写入）。
    /// DeepFilterNet3 模型是否加载成功（初始化后不变）
    public var isDenoiseModelAvailable: Bool {
        neuralStage.isAvailable
    }

    public var echoDiagnostics: EchoDiagnosticsRecorder {
        echoStage.recorder
    }

    /// 由虚拟桥 AUHAL 输出回调调用（48 kHz 单声道 Float32，自动完成时钟漂移重采样）。
    public func pullOutputSamples(into destination: UnsafeMutablePointer<Float>, count: Int) {
        guard running.load(ordering: .acquiring), count > 0 else {
            destination.initialize(repeating: 0, count: count)
            return
        }
        outResampler.pull(from: outputRing, into: destination, frameCount: count)
    }

    private func resetBuffers() {
        inputRing.reset()
        rawStageRing.reset()
        aecStageRing.reset()
        outputRing.reset()
        outResampler.reset()
        highPass.reset()
        echoStage.reset()
        neuralStage.reset()
        wasAECEnabled = false
        probe.resetEchoMetrics()
    }

    private func runLoop() {
        while running.load(ordering: .acquiring) {
            let cfg = syncParameters()
            let minNeeded = cfg.echoCancellationEnabled ? EchoCancellationStage.frameSize : AudioConstants.hopSize
            if inputRing.availableToRead < minNeeded {
                _ = signal.wait(timeout: .now() + .milliseconds(30))
                continue
            }
            if cfg.echoCancellationEnabled {
                drainWithAEC(config: cfg)
            } else {
                drainWithoutAEC(config: cfg)
            }
        }
    }

    private func drainWithAEC(config cfg: AudioKernelConfig) {
        if !wasAECEnabled {
            wasAECEnabled = true
            rawStageRing.reset()
            aecStageRing.reset()
            echoStage.reset()
        }
        while running.load(ordering: .acquiring), inputRing.availableToRead >= EchoCancellationStage.frameSize {
            processOneAECFrame(config: cfg)
            while aecStageRing.availableToRead >= AudioConstants.hopSize,
                  rawStageRing.availableToRead >= AudioConstants.hopSize {
                runDenoiseHop(fromRaw: rawStageRing, fromSignal: aecStageRing, config: cfg)
            }
        }
    }

    private func drainWithoutAEC(config cfg: AudioKernelConfig) {
        if wasAECEnabled {
            wasAECEnabled = false
            rawStageRing.reset()
            aecStageRing.reset()
            probe.resetEchoMetrics()
        }
        while running.load(ordering: .acquiring), inputRing.availableToRead >= AudioConstants.hopSize {
            runDirectHop(config: cfg)
        }
    }

    private func processOneAECFrame(config cfg: AudioKernelConfig) {
        let frame = EchoCancellationStage.frameSize
        aecInFrame.withUnsafeMutableBufferPointer { inPtr in
            guard let inBase = inPtr.baseAddress else { return }
            _ = inputRing.read(into: inBase, count: frame)
            writeDroppingOldest(to: rawStageRing, source: inBase, count: frame)

            highPass.isBypassed = !cfg.highPassEnabled
            highPass.setCutoff(cfg.highPassFrequency)
            highPass.process(inPtr)

            echoStage.process(inBase, captureBacklog: { inputRing.availableToRead })
            probe.updateEchoMetrics(echoStage.metrics)
            writeDroppingOldest(to: aecStageRing, source: inBase, count: frame)
        }
    }

    private func runDirectHop(config cfg: AudioKernelConfig) {
        let hop = AudioConstants.hopSize
        rawHop.withUnsafeMutableBufferPointer { rawPtr in
            guard let rawBase = rawPtr.baseAddress else { return }
            _ = inputRing.read(into: rawBase, count: hop)
            procHop.withUnsafeMutableBufferPointer { procPtr in
                guard let procBase = procPtr.baseAddress else { return }
                procBase.update(from: rawBase, count: hop)
                highPass.isBypassed = !cfg.highPassEnabled
                highPass.setCutoff(cfg.highPassFrequency)
                highPass.process(procPtr)
                finishHop(rawPtr: rawPtr, procPtr: procPtr, config: cfg)
            }
        }
    }

    private func runDenoiseHop(
        fromRaw: LockFreeRingBuffer,
        fromSignal: LockFreeRingBuffer,
        config cfg: AudioKernelConfig,
    ) {
        let hop = AudioConstants.hopSize
        rawHop.withUnsafeMutableBufferPointer { rawPtr in
            guard let rawBase = rawPtr.baseAddress else { return }
            _ = fromRaw.read(into: rawBase, count: hop)
            procHop.withUnsafeMutableBufferPointer { procPtr in
                guard let procBase = procPtr.baseAddress else { return }
                _ = fromSignal.read(into: procBase, count: hop)
                finishHop(rawPtr: rawPtr, procPtr: procPtr, config: cfg)
            }
        }
    }

    private func finishHop(
        rawPtr: UnsafeMutableBufferPointer<Float>,
        procPtr: UnsafeMutableBufferPointer<Float>,
        config cfg: AudioKernelConfig,
    ) {
        guard let procBase = procPtr.baseAddress else { return }
        rawSpectrum.analyze(UnsafeBufferPointer(procPtr), into: &rawMagScratch)
        // 关闭降噪时模型继续跑、原始信号比例平滑升到 1：开关不爆音、延迟不跳
        neuralStage.process(procPtr, limGain: cfg.denoiseEnabled ? cfg.dryMix : 1)
        applySmoothMute(procPtr, isMuted: cfg.isMuted)
        outputSpectrum.analyze(UnsafeBufferPointer(procPtr), into: &procMagScratch)
        probe.ingestFrame(
            rawSamples: UnsafeBufferPointer(rawPtr),
            processedSamples: UnsafeBufferPointer(procPtr),
            rawMagnitudes: rawMagScratch,
            processedMagnitudes: procMagScratch,
        )
        if wasAECEnabled {
            echoStage.recordOwnOutput(procBase, count: AudioConstants.hopSize)
        }
        writeDroppingOldest(to: outputRing, source: procBase, count: AudioConstants.hopSize)
    }

    private func syncParameters() -> AudioKernelConfig {
        pendingConfig.withLock { $0 }
    }

    private func applySmoothMute(_ buffer: UnsafeMutableBufferPointer<Float>, isMuted: Bool) {
        let target: Float = isMuted ? 0.0 : 1.0
        guard abs(target - muteGain) > 1e-4 || isMuted else { return }
        let step = (target - muteGain) / Float(min(buffer.count, 240))
        for i in 0 ..< buffer.count {
            muteGain = step > 0 ? min(target, muteGain + step) : max(target, muteGain + step)
            buffer[i] *= muteGain
        }
    }

    private func writeDroppingOldest(to ring: LockFreeRingBuffer, source: UnsafePointer<Float>, count: Int) {
        if ring.availableToWrite < count {
            ring.drop(count: count - ring.availableToWrite)
        }
        ring.write(source, count: count)
    }
}
