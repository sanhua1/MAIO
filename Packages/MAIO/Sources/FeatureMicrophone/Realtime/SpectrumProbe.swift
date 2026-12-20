import Foundation
import Synchronization

/// 供 UI 60 fps 渲染的轻量实时音频快照。
public struct AudioVisualSnapshot: Equatable, Sendable {
    public var rawBands: [Float]
    public var processedBands: [Float]
    public var rawDBFS: Float
    public var processedDBFS: Float
    public var referenceDBFS: Float
    /// LocalVQE 在 0～8 kHz 的实时抑制量（dB）。
    public var echoSuppressionDB: Float
    /// 8 kHz 以上的同步压制增益（dB，方案 C）。
    public var echoHighBandGainDB: Float
    public var echoDriftPPM: Float
    /// 采集端安全延迟（毫秒）：参考可能晚于回声时把麦克风整体延后。
    public var echoCaptureDelayMs: Double
    /// 检测到 MAIO 自身输出被实时放回音箱（输入监听等）时的回环延迟（毫秒），nil 表示没有回环。
    public var echoLoopbackMs: Double?
    public var echoReferenceStalled: Bool
    /// 配对参考相对麦克风的落后量（毫秒，按时间戳测得，> 0 表示参考晚于采集）。
    public var echoReferenceLagMs: Double?
    /// 回声消除模型是否加载成功。
    public var echoModelLoaded: Bool
    public var isAuditionRecording: Bool
    public var auditionProgress: Double

    public static let empty = AudioVisualSnapshot(
        rawBands: [Float](repeating: 0, count: SpectrumBands.bandCount),
        processedBands: [Float](repeating: 0, count: SpectrumBands.bandCount),
        rawDBFS: -90,
        processedDBFS: -90,
        referenceDBFS: -90,
        echoSuppressionDB: 0,
        echoHighBandGainDB: 0,
        echoDriftPPM: 0,
        echoCaptureDelayMs: 0,
        echoLoopbackMs: nil,
        echoReferenceStalled: false,
        echoReferenceLagMs: nil,
        echoModelLoaded: true,
        isAuditionRecording: false,
        auditionProgress: 0,
    )
}

/// 5 秒 A/B 试听录制的双轨音频载荷。
public struct AuditionRecordingPair: Sendable {
    public let rawSamples: [Float]
    public let processedSamples: [Float]
    public let sampleRate: Double
}

/// 实时线程与 UI 之间的轻量探针：
/// - 仅在有观测者（设置页/菜单栏可见）时更新频谱快照；
/// - 兼管 5 秒 A/B 试听双轨缓冲。
public final class SpectrumProbe: @unchecked Sendable {
    private struct State: Sendable {
        var observers: Int = 0
        var snapshot: AudioVisualSnapshot = .empty
        var auditionTargetFrames: Int = 0
        var auditionRaw: [Float] = []
        var auditionProcessed: [Float] = []
        var auditionCompletion: (@Sendable (AuditionRecordingPair) -> Void)?
    }

    private let state = Mutex(State())
    private var rawBandsScratch = [Float](repeating: 0, count: SpectrumBands.bandCount)
    private var processedBandsScratch = [Float](repeating: 0, count: SpectrumBands.bandCount)
    private var smoothRawBands = [Float](repeating: 0, count: SpectrumBands.bandCount)
    private var smoothProcessedBands = [Float](repeating: 0, count: SpectrumBands.bandCount)

    public init() {}

    public func beginObserving() {
        state.withLock { $0.observers += 1 }
    }

    public func endObserving() {
        state.withLock { $0.observers = max(0, $0.observers - 1) }
    }

    public func latestSnapshot() -> AudioVisualSnapshot {
        state.withLock { $0.snapshot }
    }

    public func startAuditionRecording(
        durationSeconds: Double,
        onComplete: @escaping @Sendable (AuditionRecordingPair) -> Void,
    ) {
        let frames = Int(durationSeconds * AudioConstants.sampleRate)
        state.withLock { s in
            s.auditionTargetFrames = frames
            s.auditionRaw = []
            s.auditionRaw.reserveCapacity(frames + AudioConstants.hopSize)
            s.auditionProcessed = []
            s.auditionProcessed.reserveCapacity(frames + AudioConstants.hopSize)
            s.auditionCompletion = onComplete
            s.snapshot.isAuditionRecording = true
            s.snapshot.auditionProgress = 0
        }
    }

    public func cancelAuditionRecording() {
        state.withLock { s in
            s.auditionTargetFrames = 0
            s.auditionRaw.removeAll()
            s.auditionProcessed.removeAll()
            s.auditionCompletion = nil
            s.snapshot.isAuditionRecording = false
            s.snapshot.auditionProgress = 0
        }
    }

    public func updateEchoMetrics(_ metrics: EchoStageMetrics) {
        state.withLock { s in
            s.snapshot.referenceDBFS = 0.75 * s.snapshot.referenceDBFS + 0.25 * metrics.referenceDBFS
            s.snapshot.echoSuppressionDB = metrics.suppressionDB
            s.snapshot.echoHighBandGainDB = metrics.highBandGainDB
            s.snapshot.echoDriftPPM = Float(metrics.reference.driftPPM)
            s.snapshot.echoCaptureDelayMs = metrics.captureDelayMs
            s.snapshot.echoLoopbackMs = metrics.loopback.isActive ? metrics.loopback.delayMs : nil
            s.snapshot.echoReferenceStalled = metrics.reference.isStalled
            s.snapshot.echoReferenceLagMs = metrics.pairedLagMs
            s.snapshot.echoModelLoaded = metrics.modelLoaded
        }
    }

    public func resetEchoMetrics() {
        state.withLock { s in
            s.snapshot.referenceDBFS = -90
            s.snapshot.echoSuppressionDB = 0
            s.snapshot.echoHighBandGainDB = 0
            s.snapshot.echoDriftPPM = 0
            s.snapshot.echoCaptureDelayMs = 0
            s.snapshot.echoLoopbackMs = nil
            s.snapshot.echoReferenceStalled = false
            s.snapshot.echoReferenceLagMs = nil
        }
    }

    /// 由 DSP 实时线程在每帧（512 样本）调用。
    public func ingestFrame(
        rawSamples: UnsafeBufferPointer<Float>,
        processedSamples: UnsafeBufferPointer<Float>,
        rawMagnitudes: [Float],
        processedMagnitudes: [Float],
    ) {
        let rawDB = SpectrumBands.rmsDBFS(rawSamples)
        let procDB = SpectrumBands.rmsDBFS(processedSamples)

        let needsBands = state.withLock { $0.observers > 0 }
        if needsBands {
            SpectrumBands.mapMagnitudes(rawMagnitudes, into: &rawBandsScratch)
            SpectrumBands.mapMagnitudes(processedMagnitudes, into: &processedBandsScratch)
            for i in 0 ..< SpectrumBands.bandCount {
                smoothRawBands[i] = smoothBand(current: smoothRawBands[i], target: rawBandsScratch[i])
                smoothProcessedBands[i] = smoothBand(current: smoothProcessedBands[i], target: processedBandsScratch[i])
            }
        }

        var finishedAudition: (AuditionRecordingPair, @Sendable (AuditionRecordingPair) -> Void)?

        state.withLock { s in
            s.snapshot.rawDBFS = 0.75 * s.snapshot.rawDBFS + 0.25 * rawDB
            s.snapshot.processedDBFS = 0.75 * s.snapshot.processedDBFS + 0.25 * procDB
            if needsBands {
                s.snapshot.rawBands = smoothRawBands
                s.snapshot.processedBands = smoothProcessedBands
            }
            finishedAudition = appendAuditionIfNeeded(state: &s, raw: rawSamples, processed: processedSamples)
        }

        if let (pair, callback) = finishedAudition {
            callback(pair)
        }
    }

    private func appendAuditionIfNeeded(
        state s: inout State,
        raw: UnsafeBufferPointer<Float>,
        processed: UnsafeBufferPointer<Float>,
    ) -> (AuditionRecordingPair, @Sendable (AuditionRecordingPair) -> Void)? {
        guard s.auditionTargetFrames > 0 else { return nil }
        s.auditionRaw.append(contentsOf: raw)
        s.auditionProcessed.append(contentsOf: processed)
        s.snapshot.auditionProgress = min(1.0, Double(s.auditionRaw.count) / Double(s.auditionTargetFrames))

        guard s.auditionRaw.count >= s.auditionTargetFrames else { return nil }
        let pair = AuditionRecordingPair(
            rawSamples: s.auditionRaw,
            processedSamples: s.auditionProcessed,
            sampleRate: AudioConstants.sampleRate,
        )
        let callback = s.auditionCompletion
        s.auditionTargetFrames = 0
        s.auditionRaw.removeAll()
        s.auditionProcessed.removeAll()
        s.auditionCompletion = nil
        s.snapshot.isAuditionRecording = false
        s.snapshot.auditionProgress = 1.0
        return callback.map { (pair, $0) }
    }

    private func smoothBand(current: Float, target: Float) -> Float {
        target > current ? (0.45 * current + 0.55 * target) : (0.82 * current + 0.18 * target)
    }
}
