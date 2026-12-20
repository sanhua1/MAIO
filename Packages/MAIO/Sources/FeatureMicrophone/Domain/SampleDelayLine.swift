import Foundation

/// 可变整数样本延迟线（原地处理，缓冲预分配，可在实时线程调用）。延迟变大时读指针后跳，会重复一小段已输出的信号。
public final class SampleDelayLine: @unchecked Sendable {
    private var ring: [Float]
    private let capacity: Int
    private var writeIndex = 0

    /// - Parameter maxDelay: 最大延迟（样本）；每次处理的块长不能超过 `maxBlock`。
    public init(maxDelay: Int, maxBlock: Int) {
        capacity = maxDelay + maxBlock + 1
        ring = [Float](repeating: 0, count: capacity)
    }

    public func reset() {
        ring.withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
        writeIndex = 0
    }

    public func process(_ samples: UnsafeMutablePointer<Float>, count: Int, delay: Int) {
        let d = min(max(delay, 0), capacity - count - 1)
        guard d > 0 else {
            ring.withUnsafeMutableBufferPointer { buf in
                for i in 0 ..< count {
                    buf[(writeIndex + i) % capacity] = samples[i]
                }
            }
            writeIndex = (writeIndex + count) % capacity
            return
        }
        ring.withUnsafeMutableBufferPointer { buf in
            for i in 0 ..< count {
                let w = (writeIndex + i) % capacity
                buf[w] = samples[i]
                samples[i] = buf[(w + capacity - d) % capacity]
            }
        }
        writeIndex = (writeIndex + count) % capacity
    }
}
