import Foundation

/// 流式交错立体声变步长重采样器（三次 Catmull-Rom 插值）。
/// 用于把系统外放参考流从 Tap 原生采样率（并叠加时钟漂移修正）转换到 48 kHz 采集时钟。
/// 步长 ≈ 1 时插值误差远低于回声消除自适应滤波器的建模误差；全部缓冲预分配，可在实时线程调用。
public final class StereoStreamResampler: @unchecked Sendable {
    public static let channels = 2

    private let capacityFrames: Int
    private let history: UnsafeMutablePointer<Float>
    private var count = 0
    private var position = 1.0

    public init(capacityFrames: Int = 8192) {
        self.capacityFrames = capacityFrames
        history = .allocate(capacity: capacityFrames * Self.channels)
        history.initialize(repeating: 0, count: capacityFrames * Self.channels)
        reset()
    }

    deinit {
        history.deallocate()
    }

    /// 还可以追加的输入帧数。
    public var freeFrames: Int {
        capacityFrames - count
    }

    /// 已缓存、尚未被插值消耗的输入帧数（含插值所需的前后邻点）。
    public var bufferedFrames: Double {
        max(0, Double(count) - position)
    }

    public func reset() {
        // 预置一个零帧作为插值的左邻点
        history.update(repeating: 0, count: Self.channels)
        count = 1
        position = 1.0
    }

    /// 追加交错立体声输入帧，返回实际追加的帧数。
    @discardableResult
    public func append(_ input: UnsafePointer<Float>, frames: Int) -> Int {
        let n = min(frames, freeFrames)
        guard n > 0 else { return 0 }
        history.advanced(by: count * Self.channels).update(from: input, count: n * Self.channels)
        count += n
        return n
    }

    /// 以 `step`（输入帧 / 输出帧）产出最多 `maxFrames` 帧交错立体声到 `output`，返回产出帧数。
    public func produce(into output: UnsafeMutablePointer<Float>, maxFrames: Int, step: Double) -> Int {
        var produced = 0
        while produced < maxFrames {
            let i = Int(position)
            guard i + 2 < count else { break }
            let t = Float(position - Double(i))
            for ch in 0 ..< Self.channels {
                output[produced * Self.channels + ch] = interpolate(index: i, channel: ch, t: t)
            }
            produced += 1
            position += step
        }
        compact()
        return produced
    }

    private func interpolate(index i: Int, channel ch: Int, t: Float) -> Float {
        let c = Self.channels
        let y0 = history[(i - 1) * c + ch]
        let y1 = history[i * c + ch]
        let y2 = history[(i + 1) * c + ch]
        let y3 = history[(i + 2) * c + ch]
        let a1 = 0.5 * (y2 - y0)
        let a2 = y0 - 2.5 * y1 + 2 * y2 - 0.5 * y3
        let a3 = 0.5 * (y3 - y0) + 1.5 * (y1 - y2)
        return ((a3 * t + a2) * t + a1) * t + y1
    }

    /// 丢弃插值已不再需要的历史帧（保留 position 左侧一个邻点）。
    private func compact() {
        let discard = Int(position) - 1
        guard discard > 0 else { return }
        let keep = count - discard
        if keep > 0 {
            history.update(from: history.advanced(by: discard * Self.channels), count: keep * Self.channels)
        }
        count = max(keep, 0)
        position -= Double(discard)
    }
}
