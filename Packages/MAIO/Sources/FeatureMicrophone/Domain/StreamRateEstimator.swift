import Foundation

/// 用回调硬件时间戳测量音频流真实采样率（帧 / 主机秒）（ADR-0031）。
///
/// CoreAudio 每次回调都带着该缓冲首帧的主机时间（`AudioTimeStamp.mHostTime`），精度在微秒级、与回调到达抖动无关。
/// 每隔 `checkpointInterval` 记一个（累计帧数, 主机时间）检查点，用最早的检查点与当前点求斜率：
/// 基线越长越准（30 s 基线、50 µs 时间戳误差 ≈ 1.7 ppm），且不受「块到达相位」影响。
public struct StreamRateEstimator: Sendable {
    public static let checkpointInterval = 0.5
    public static let maxCheckpoints = 120 // 60 s 基线
    /// 至少要这么长的基线才给出估计。
    public static let minimumBaseline = 2.0

    private var times = [Double](repeating: 0, count: StreamRateEstimator.maxCheckpoints)
    private var frameMarks = [Double](repeating: 0, count: StreamRateEstimator.maxCheckpoints)
    private var head = 0
    private var stored = 0
    private var totalFrames = 0.0
    private var lastHostSeconds: Double?
    public private(set) var rate: Double?

    public init() {}

    public mutating func reset() {
        head = 0
        stored = 0
        totalFrames = 0
        lastHostSeconds = nil
        rate = nil
    }

    /// 记录一个回调缓冲：`hostSeconds` 为该缓冲首帧的主机时间（秒），`frames` 为帧数。
    public mutating func record(frames: Int, hostSeconds: Double) {
        if let last = lastHostSeconds, hostSeconds <= last || hostSeconds - last > 1.0 {
            reset() // 时间倒退或长时间中断（设备重启 / 系统睡眠）：重新测量
        }
        lastHostSeconds = hostSeconds

        if stored == 0 || hostSeconds - newestTime >= Self.checkpointInterval {
            times[head] = hostSeconds
            frameMarks[head] = totalFrames
            head = (head + 1) % Self.maxCheckpoints
            stored = min(stored + 1, Self.maxCheckpoints)
            updateRate()
        }
        totalFrames += Double(frames)
    }

    private var newestTime: Double {
        times[(head - 1 + Self.maxCheckpoints) % Self.maxCheckpoints]
    }

    private mutating func updateRate() {
        guard stored >= 2 else { return }
        let oldest = (head - stored + Self.maxCheckpoints) % Self.maxCheckpoints
        let newest = (head - 1 + Self.maxCheckpoints) % Self.maxCheckpoints
        let span = times[newest] - times[oldest]
        guard span >= Self.minimumBaseline else { return }
        rate = (frameMarks[newest] - frameMarks[oldest]) / span
    }
}
