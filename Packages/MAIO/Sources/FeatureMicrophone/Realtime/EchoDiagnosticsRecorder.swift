import Foundation
import Synchronization

/// 一次诊断录音的结果：回声消除级实际看到的三路信号（逐样本对齐）+ 每帧（16 ms）一条指标。
public struct EchoDiagnosticsCapture: Sendable {
    public static let sampleRate = AudioConstants.sampleRate
    public static let metricsPerFrame = 4

    /// 进入回声消除级前的麦克风（已过高通），48 kHz 单声道。
    public let microphone: [Float]
    /// 与麦克风逐样本配对送入 LocalVQE 的参考（已重采样、混单声道），48 kHz 单声道。
    public let reference: [Float]
    /// 回声消除级输出（降噪前），48 kHz 单声道，比输入晚 `EchoCancellationStage.latencySamples`。
    public let echoCancelled: [Float]
    public let suppressionDB: [Float]
    public let highBandGainDB: [Float]
    /// 配对参考相对采集的落后量（毫秒），NaN = 还没测出。
    public let pairedLagMs: [Float]
    public let driftPPM: [Float]

    public init(
        microphone: [Float],
        reference: [Float],
        echoCancelled: [Float],
        suppressionDB: [Float],
        highBandGainDB: [Float],
        pairedLagMs: [Float],
        driftPPM: [Float],
    ) {
        self.microphone = microphone
        self.reference = reference
        self.echoCancelled = echoCancelled
        self.suppressionDB = suppressionDB
        self.highBandGainDB = highBandGainDB
        self.pairedLagMs = pairedLagMs
        self.driftPPM = driftPPM
    }
}

/// 实时线程零分配的诊断录音器：主线程 `arm` 预分配缓冲 → DSP 线程逐帧写入 → 写满后主线程 `collect`。
/// 用于把用户真实房间、真实音箱下的三路信号导出，离线复现与调参（见 `AECReplayTests`）。
public final class EchoDiagnosticsRecorder: @unchecked Sendable {
    private enum State: Int {
        case idle = 0, recording = 1, finished = 2
    }

    private static let frame = AudioConstants.echoFrameSize
    private static let metricCount = EchoDiagnosticsCapture.metricsPerFrame

    private let state = Atomic<Int>(State.idle.rawValue)
    private let framesWritten = Atomic<Int>(0)
    /// DSP 线程正在写缓冲：主线程释放 / 读取缓冲前必须等它归零，防止释放正在写的内存。
    private let writerBusy = Atomic<Bool>(false)
    private var capacityFrames = 0
    private var mic: UnsafeMutablePointer<Float>?
    private var ref: UnsafeMutablePointer<Float>?
    private var out: UnsafeMutablePointer<Float>?
    private var metrics: UnsafeMutablePointer<Float>?

    public init() {}

    deinit {
        release()
    }

    public var isRecording: Bool {
        state.load(ordering: .acquiring) == State.recording.rawValue
    }

    public var progress: Double {
        guard capacityFrames > 0 else { return 0 }
        return Double(framesWritten.load(ordering: .relaxed)) / Double(capacityFrames)
    }

    // MARK: - 主线程

    /// 预分配缓冲并开始录制；正在录制时返回 false。
    @discardableResult
    public func arm(seconds: Double) -> Bool {
        guard state.load(ordering: .acquiring) != State.recording.rawValue else { return false }
        release()
        capacityFrames = max(Int(seconds * AudioConstants.sampleRate / Double(Self.frame)), 1)
        let samples = capacityFrames * Self.frame
        mic = .allocate(capacity: samples)
        ref = .allocate(capacity: samples)
        out = .allocate(capacity: samples)
        metrics = .allocate(capacity: capacityFrames * Self.metricCount)
        framesWritten.store(0, ordering: .relaxed)
        state.store(State.recording.rawValue, ordering: .releasing)
        return true
    }

    /// 录制结束后取出结果并释放缓冲；尚未结束返回 nil。
    public func collect() -> EchoDiagnosticsCapture? {
        waitForWriter()
        guard state.load(ordering: .acquiring) == State.finished.rawValue,
              let mic, let ref, let out, let metrics
        else { return nil }
        let n = framesWritten.load(ordering: .acquiring)
        let samples = n * Self.frame
        func column(_ k: Int) -> [Float] {
            stride(from: k, to: n * Self.metricCount, by: Self.metricCount).map { metrics[$0] }
        }
        let capture = EchoDiagnosticsCapture(
            microphone: Array(UnsafeBufferPointer(start: mic, count: samples)),
            reference: Array(UnsafeBufferPointer(start: ref, count: samples)),
            echoCancelled: Array(UnsafeBufferPointer(start: out, count: samples)),
            suppressionDB: column(0),
            highBandGainDB: column(1),
            pairedLagMs: column(2),
            driftPPM: column(3),
        )
        release()
        return capture
    }

    /// 放弃当前录制（例如引擎停止）。
    public func cancel() {
        state.store(State.finished.rawValue, ordering: .sequentiallyConsistent)
        release()
    }

    private func waitForWriter() {
        while writerBusy.load(ordering: .sequentiallyConsistent) {
            sched_yield()
        }
    }

    /// DSP 线程：进入写区。返回 false 表示当前不在录制，不能写。
    private func beginWrite() -> Bool {
        guard state.load(ordering: .sequentiallyConsistent) == State.recording.rawValue else { return false }
        writerBusy.store(true, ordering: .sequentiallyConsistent)
        if state.load(ordering: .sequentiallyConsistent) != State.recording.rawValue {
            writerBusy.store(false, ordering: .sequentiallyConsistent)
            return false
        }
        return true
    }

    private func endWrite() {
        writerBusy.store(false, ordering: .sequentiallyConsistent)
    }

    private func release() {
        guard state.load(ordering: .acquiring) != State.recording.rawValue else { return }
        waitForWriter()
        mic?.deallocate()
        ref?.deallocate()
        out?.deallocate()
        metrics?.deallocate()
        mic = nil
        ref = nil
        out = nil
        metrics = nil
        capacityFrames = 0
        state.store(State.idle.rawValue, ordering: .releasing)
    }

    // MARK: - DSP 线程

    /// 每处理一帧（768 样本）调用一次：麦克风（级输入）、配对参考、级输出。
    public func writeFrame(
        microphone: UnsafePointer<Float>,
        reference: UnsafePointer<Float>,
        output: UnsafePointer<Float>,
        metrics frameMetrics: EchoStageMetrics,
    ) {
        guard beginWrite() else { return }
        defer { endWrite() }
        guard let mic, let ref, let out, let metrics else { return }
        let index = framesWritten.load(ordering: .relaxed)
        guard index < capacityFrames else { return }
        let n = Self.frame
        (mic + index * n).update(from: microphone, count: n)
        (ref + index * n).update(from: reference, count: n)
        (out + index * n).update(from: output, count: n)
        let m = metrics + index * Self.metricCount
        m[0] = frameMetrics.suppressionDB
        m[1] = frameMetrics.highBandGainDB
        m[2] = frameMetrics.pairedLagMs.map { Float($0) } ?? .nan
        m[3] = Float(frameMetrics.reference.driftPPM)
        framesWritten.store(index + 1, ordering: .releasing)
        if index + 1 == capacityFrames {
            state.store(State.finished.rawValue, ordering: .releasing)
        }
    }
}
