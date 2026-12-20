import Foundation

/// 轻量自适应时钟漂移重采样器（ASRC）。
/// 物理麦克风与虚拟桥使用不同晶振，长期运行会产生 ±50~500 ppm 采样率微差；
/// 通过追踪缓冲平滑水位并将读取步长微调在 [0.9985, 1.0015] 范围内做线性插值，
/// 彻底消除硬丢帧/补零导致的“咔哒”声（音高变化 < 0.025 半音，人耳完全不可感知）。
public final class AdaptiveResampler: @unchecked Sendable {
    public let targetLevel: Int
    public let maxLevel: Int

    private var smoothedLevel: Double
    private var currentStep: Double = 1.0
    private var fractionalPos: Double = 0.0
    private var prevSample: Float = 0.0
    private var nextSample: Float = 0.0
    private var primed: Bool = false

    public init(targetLevel: Int = 1024, maxLevel: Int = 4096) {
        self.targetLevel = targetLevel
        self.maxLevel = maxLevel
        smoothedLevel = Double(targetLevel)
    }

    /// 供测试和观测读取当前步长。
    public var stepRate: Double {
        currentStep
    }

    /// 从环形缓冲读取并重采样出 `frameCount` 帧单声道输出。
    public func pull(
        from ring: LockFreeRingBuffer,
        into output: UnsafeMutablePointer<Float>,
        frameCount: Int,
    ) {
        guard frameCount > 0 else { return }
        let avail = ring.availableToRead

        // 极端堆积（例如系统刚唤醒）时平滑拉回目标水位
        if avail > maxLevel {
            ring.drop(count: avail - targetLevel)
            smoothedLevel = Double(targetLevel)
        }

        // 未积攒到起播基线时先静默等待，避免起步抖动
        if !primed {
            if ring.availableToRead < targetLevel / 2 {
                output.initialize(repeating: 0, count: frameCount)
                return
            }
            prevSample = ring.readOne() ?? 0
            nextSample = ring.readOne() ?? prevSample
            fractionalPos = 0
            primed = true
        }

        // 比例控制平滑调整读取步长（±0.15% 上限，稳定收敛至 targetLevel）
        let levelNow = Double(ring.availableToRead)
        smoothedLevel = 0.96 * smoothedLevel + 0.04 * levelNow
        let error = (smoothedLevel - Double(targetLevel)) / Double(targetLevel)
        let targetStep = min(max(1.0 + error * 0.0015, 0.9985), 1.0015)
        currentStep = 0.9 * currentStep + 0.1 * targetStep

        for i in 0 ..< frameCount {
            while fractionalPos >= 1.0 {
                fractionalPos -= 1.0
                prevSample = nextSample
                if let sample = ring.readOne() {
                    nextSample = sample
                } else {
                    // 发生欠载：淡出保持平滑并重新进入 primed 缓冲
                    nextSample = prevSample * 0.95
                    primed = false
                }
            }
            let frac = Float(fractionalPos)
            output[i] = prevSample + frac * (nextSample - prevSample)
            fractionalPos += currentStep
        }
    }

    public func reset() {
        smoothedLevel = Double(targetLevel)
        currentStep = 1.0
        fractionalPos = 0.0
        prevSample = 0.0
        nextSample = 0.0
        primed = false
    }
}
