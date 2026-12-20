import Foundation
import Synchronization

/// 参考流诊断状态（DSP 线程产出，UI / 诊断录音读取）。
public struct EchoReferenceStatus: Equatable, Sendable {
    public var driftPPM: Double = 0
    /// 最近 5 秒内「采集帧时间 − 已送参考末端时间」的最大值（毫秒）：参考落后于采集多少。
    /// 回声消除要求参考不晚于对应回声，这里只做诊断（显示在设置页、写进诊断录音）。
    public var lagMs: Double?
    public var isStalled: Bool = false
    public var sourceSampleRate: Int = 0
}

/// 系统外放参考流 → 回声消除级的对齐管线（ADR-0031，ADR-0033 沿用）。
///
/// 回声消除级按累计样本序号把参考与采集一一配对（`EchoReferenceFIFO`），能吸收回调块造成的短时抖动，
/// 但不能容忍帧数长期失衡或时间轴断裂。所以这里：
/// 1. Tap 回调线程只把原生采样率交错立体声写进无锁环形缓冲，并记录硬件时间戳；
/// 2. DSP 线程每处理一帧采集，把已到达的参考全部经重采样（原生采样率 → 48 kHz，叠加漂移修正）凑成 16 ms 帧
///    立即交给回声消除级，不在 MAIO 侧囤积（囤积会推迟参考、破坏因果性）；正常流动时绝不补零、不丢帧；
/// 3. `ReferenceDriftController` 用两路时间戳测得的真实采样率比锁定长期帧数平衡；
/// 4. Tap 真正停流（≥ 100 ms 无数据）时才逐帧补静音，保持帧数对齐；
/// 5. 用时间戳测量参考相对采集的落后量（`status.lagMs`），供上层保证因果性。
public final class EchoReferencePipeline: @unchecked Sendable {
    private static let channels = StereoStreamResampler.channels
    private static let stallFrames = 6
    private static let lagWindowFrames = 62
    private static let lagWindows = 5

    private let ring = LockFreeRingBuffer(powerOfTwoCapacity: 32768)
    private let arrivals = Atomic<Int>(0)
    private let generation = Atomic<Int>(0)
    private let sourceRate = Atomic<Int>(Int(AudioConstants.sampleRate))
    private let referenceRateBits = Atomic<UInt64>(0)
    private let captureRateBits = Atomic<UInt64>(0)
    private let referenceEndBits = Atomic<UInt64>(0)
    private let captureEndBits = Atomic<UInt64>(0)

    // Tap 回调线程独占
    private var referenceEstimator = StreamRateEstimator()
    private var producerGeneration = 0
    // 麦克风回调线程独占
    private var captureEstimator = StreamRateEstimator()

    // 以下仅 DSP 线程访问
    private let resampler = StereoStreamResampler()
    private var controller = ReferenceDriftController()
    private var appliedGeneration = 0
    private var lastArrivals = 0
    private var framesWithoutArrival = 0
    private var stagedFrames = 0
    private var renderTotal = 0.0
    private var captureTotal = 0.0
    private var lagWindowMax = -Double.infinity
    private var lagWindowCount = 0
    private var lagHistory = [Double](repeating: -Double.infinity, count: EchoReferencePipeline.lagWindows)
    private var lagHistoryIndex = 0
    private var staging = [Float](repeating: 0, count: AudioConstants.echoFrameSize * 2)
    private var drainScratch = [Float](repeating: 0, count: 4096 * 2)
    public private(set) var status = EchoReferenceStatus()
    /// 本帧刚测得的参考落后量（毫秒，未取窗口最大值）；参考停流或还没有时间戳时为 nil。
    public private(set) var instantLagMs: Double?

    public init() {}

    // MARK: - 控制线程

    /// 参考源（重新）启动时调用：设置 Tap 原生采样率，并让 DSP 线程在下一帧整体重置对齐状态。
    public func configure(sourceSampleRate: Double) {
        sourceRate.store(Int(sourceSampleRate.rounded()), ordering: .releasing)
        generation.add(1, ordering: .acquiringAndReleasing)
    }

    // MARK: - Tap 回调线程

    /// 写入原生采样率交错立体声参考样本；`hostSeconds` 为该缓冲首帧的主机时间（秒）。
    public func push(interleaved: UnsafePointer<Float>, frames: Int, hostSeconds: Double) {
        guard frames > 0 else { return }
        let gen = generation.load(ordering: .acquiring)
        if gen != producerGeneration {
            producerGeneration = gen
            referenceEstimator.reset()
        }
        referenceEstimator.record(frames: frames, hostSeconds: hostSeconds)
        referenceRateBits.store(referenceEstimator.rate?.bitPattern ?? 0, ordering: .relaxed)
        guard ring.availableToWrite >= frames * Self.channels else { return } // DSP 停摆：丢新数据，不制造时间轴跳变
        ring.write(interleaved, count: frames * Self.channels)
        let rate = Double(max(sourceRate.load(ordering: .relaxed), 1))
        referenceEndBits.store((hostSeconds + Double(frames) / rate).bitPattern, ordering: .releasing)
        arrivals.add(1, ordering: .releasing)
    }

    // MARK: - 麦克风回调线程

    /// 每个物理麦克风输入缓冲调用一次（48 kHz 域帧数 + 首帧主机时间），须在样本写入采集缓冲**之后**调用。
    public func recordCapture(frames: Int, hostSeconds: Double) {
        captureEstimator.record(frames: frames, hostSeconds: hostSeconds)
        captureRateBits.store(captureEstimator.rate?.bitPattern ?? 0, ordering: .relaxed)
        captureEndBits.store((hostSeconds + Double(frames) / AudioConstants.sampleRate).bitPattern, ordering: .releasing)
    }

    /// 采集端重新启动（换麦 / 引擎重启）时在音频回调停止期间调用。
    public func resetCaptureClock() {
        captureEstimator.reset()
        captureRateBits.store(0, ordering: .relaxed)
        captureEndBits.store(0, ordering: .relaxed)
    }

    // MARK: - DSP 线程

    /// 处理一帧采集（768 帧）前调用：把已到达的参考全部送入 `render`（每次 16 ms 交错立体声，可能 0～多次）。
    /// - Parameter captureBacklog: 读取后采集缓冲里还剩多少帧（用于计算这帧采集的时间戳）。
    /// - Returns: `true` 表示参考源已重新配置，调用方应重置回声消除。
    @discardableResult
    public func feed(captureBacklog: () -> Int, render: (UnsafePointer<Float>) -> Void) -> Bool {
        let regenerated = syncGeneration()
        trackArrivals()
        drainRing()

        let nominal = Double(sourceRate.load(ordering: .relaxed)) / AudioConstants.sampleRate
        controller.updateRates(
            referenceRate: Self.decode(referenceRateBits),
            captureRate: Self.decode(captureRateBits),
            nominalRatio: nominal,
        )
        let step = nominal * (1 + controller.correction)
        captureTotal += Double(AudioConstants.echoFrameSize)

        let emitted = renderAvailable(step: step, render: render)
        if emitted == 0, framesWithoutArrival >= Self.stallFrames {
            emitSilence(render: render)
        } else if status.isStalled, framesWithoutArrival == 0 {
            status.isStalled = false
            controller.restartOffsetTracking()
        }
        controller.updateOffset(renderTotal - captureTotal)
        measureLag(step: step, captureBacklog: captureBacklog)
        status.driftPPM = controller.estimatedDriftPPM
        return regenerated
    }

    private func renderAvailable(step: Double, render: (UnsafePointer<Float>) -> Void) -> Int {
        var emitted = 0
        staging.withUnsafeMutableBufferPointer { stage in
            guard let base = stage.baseAddress else { return }
            while true {
                let want = AudioConstants.echoFrameSize - stagedFrames
                stagedFrames += resampler.produce(into: base + stagedFrames * Self.channels, maxFrames: want, step: step)
                guard stagedFrames == AudioConstants.echoFrameSize else { break }
                render(base)
                stagedFrames = 0
                emitted += 1
                renderTotal += Double(AudioConstants.echoFrameSize)
            }
        }
        return emitted
    }

    private func emitSilence(render: (UnsafePointer<Float>) -> Void) {
        staging.withUnsafeMutableBufferPointer { stage in
            guard let base = stage.baseAddress else { return }
            base.initialize(repeating: 0, count: stage.count)
            stagedFrames = 0
            render(base)
        }
        renderTotal += Double(AudioConstants.echoFrameSize)
        status.isStalled = true
    }

    /// 参考落后量 = 这帧采集的末端时间 − 已交给回声消除级的参考末端时间。
    /// 读取顺序保证并发写入只会让单次测量偏小（被窗口最大值忽略），不会偏大。
    private func measureLag(step _: Double, captureBacklog: () -> Int) {
        instantLagMs = nil
        guard !status.isStalled, let captureEnd = Self.decode(captureEndBits) else { return }
        let ringPending = ring.availableToRead / Self.channels // 先读环形缓冲余量，再读参考末端时间
        guard let referenceEnd = Self.decode(referenceEndBits) else { return }
        let rate = Double(max(sourceRate.load(ordering: .relaxed), 1))
        let pendingReference = Double(ringPending) / rate
            + resampler.bufferedFrames / rate + Double(stagedFrames) / AudioConstants.sampleRate
        let frameEnd = captureEnd - Double(captureBacklog()) / AudioConstants.sampleRate
        let lag = frameEnd - (referenceEnd - pendingReference)
        instantLagMs = lag * 1000
        lagWindowMax = max(lagWindowMax, lag)
        lagWindowCount += 1
        guard lagWindowCount >= Self.lagWindowFrames else { return }
        lagHistory[lagHistoryIndex] = lagWindowMax
        lagHistoryIndex = (lagHistoryIndex + 1) % Self.lagWindows
        lagWindowMax = -.infinity
        lagWindowCount = 0
        let worst = lagHistory.max() ?? -.infinity
        status.lagMs = worst.isFinite ? worst * 1000 : nil
    }

    private func trackArrivals() {
        let current = arrivals.load(ordering: .acquiring)
        if current != lastArrivals {
            lastArrivals = current
            framesWithoutArrival = 0
        } else {
            framesWithoutArrival += 1
        }
    }

    private func syncGeneration() -> Bool {
        let gen = generation.load(ordering: .acquiring)
        guard gen != appliedGeneration else { return false }
        appliedGeneration = gen
        ring.reset()
        resampler.reset()
        controller.reset()
        stagedFrames = 0
        renderTotal = 0
        captureTotal = 0
        framesWithoutArrival = 0
        lagWindowMax = -.infinity
        lagWindowCount = 0
        lagHistory.withUnsafeMutableBufferPointer { $0.update(repeating: -.infinity) }
        lastArrivals = arrivals.load(ordering: .acquiring)
        status = EchoReferenceStatus(sourceSampleRate: sourceRate.load(ordering: .acquiring))
        return true
    }

    private func drainRing() {
        drainScratch.withUnsafeMutableBufferPointer { scratch in
            guard let base = scratch.baseAddress else { return }
            while true {
                let chunk = min(ring.availableToRead / Self.channels, resampler.freeFrames, scratch.count / Self.channels)
                guard chunk > 0 else { break }
                _ = ring.read(into: base, count: chunk * Self.channels)
                resampler.append(base, frames: chunk)
            }
        }
    }

    private static func decode(_ bits: borrowing Atomic<UInt64>) -> Double? {
        let raw = bits.load(ordering: .acquiring)
        return raw == 0 ? nil : Double(bitPattern: raw)
    }
}
