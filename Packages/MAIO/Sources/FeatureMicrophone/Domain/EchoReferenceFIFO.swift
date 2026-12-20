import Foundation

/// 回声消除级的参考 FIFO（ADR-0033）：把参考管线送来的立体声帧混成单声道，与采集逐样本配对。
///
/// LocalVQE 每个 hop 需要同时拿到 mic 与参考；参考由 Tap 线程按自己的节奏到达（每帧采集 0～多帧）。
/// LocalVQE 自己会找延迟（GCC-PHAT 预对齐 + 1 s 自适应滤波），参考比回声早多少都行，**只怕参考晚于回声**。所以：
/// - 参考不够：缺的部分补零，不记欠账（记欠账会在参考稳定晚到一帧时永久错位、模型一直拿到零参考）；
/// - 积压保持在最少：每约 1 秒看一次这段时间里积压的最小值，超过 `trimAbove` 就丢掉多余的旧样本，只留 `keep` 当抖动余量；
/// - 积压超过 `maxBacklog`（DSP 停摆后恢复等）立即丢最旧的。
/// 只在 DSP 线程使用，缓冲预分配。
public final class EchoReferenceFIFO: @unchecked Sendable {
    public static let windowPops = 62 // ≈ 1 s（每帧 16 ms）
    public static let trimAbove = 384 // 8 ms
    public static let keep = 192 // 4 ms

    private var storage: [Float]
    private let capacity: Int
    private let maxBacklog: Int
    private var readIndex = 0
    private var count = 0
    private var windowMin = Int.max
    private var windowCount = 0

    /// - Parameter maxBacklog: 允许积压的最大样本数（48 kHz）；默认 200 ms。
    public init(maxBacklog: Int = 9600) {
        self.maxBacklog = maxBacklog
        capacity = maxBacklog + AudioConstants.echoFrameSize * 4
        storage = [Float](repeating: 0, count: capacity)
    }

    /// 当前积压的参考样本数（48 kHz）。
    public var backlog: Int {
        count
    }

    public func reset() {
        readIndex = 0
        count = 0
        windowMin = .max
        windowCount = 0
    }

    /// 写入交错立体声参考（混成单声道）。
    public func push(interleavedStereo source: UnsafePointer<Float>, frames: Int) {
        if count + frames > capacity {
            drop(count + frames - capacity)
        }
        storage.withUnsafeMutableBufferPointer { buf in
            var index = (readIndex + count) % capacity
            for i in 0 ..< frames {
                buf[index] = 0.5 * (source[2 * i] + source[2 * i + 1])
                index = index + 1 == capacity ? 0 : index + 1
            }
        }
        count += frames
        if count > maxBacklog {
            drop(count - maxBacklog)
        }
    }

    /// 取出 `frames` 个单声道样本；不够时补零。
    public func pop(into destination: UnsafeMutablePointer<Float>, frames: Int) {
        let available = min(count, frames)
        storage.withUnsafeBufferPointer { buf in
            for i in 0 ..< available {
                destination[i] = buf[(readIndex + i) % capacity]
            }
        }
        readIndex = (readIndex + available) % capacity
        count -= available
        if available < frames {
            (destination + available).initialize(repeating: 0, count: frames - available)
        }
        trimIfLagging()
    }

    private func trimIfLagging() {
        windowMin = min(windowMin, count)
        windowCount += 1
        guard windowCount >= Self.windowPops else { return }
        if windowMin > Self.trimAbove {
            drop(windowMin - Self.keep)
        }
        windowMin = .max
        windowCount = 0
    }

    private func drop(_ n: Int) {
        let k = min(n, count)
        readIndex = (readIndex + k) % capacity
        count -= k
    }
}
