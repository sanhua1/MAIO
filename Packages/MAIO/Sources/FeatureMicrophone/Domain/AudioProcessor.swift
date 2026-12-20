import Foundation

/// 音频信号处理公共常量（与内置 HAL 驱动固定 48 kHz 对齐）。
public enum AudioConstants {
    public static let sampleRate: Double = 48000
    /// 频谱图的 FFT 长度
    public static let fftSize: Int = 1024
    /// 内核每次处理的样本数（降噪级内部再拼成 DeepFilterNet3 的 480 样本帧）
    public static let hopSize: Int = 512
    public static let binCount: Int = fftSize / 2 + 1 // 513
    /// 回声消除级每帧样本数（48 kHz 下 16 ms）：正好对应 LocalVQE 在 16 kHz 下的一个 256 样本 hop（ADR-0033）。
    public static let echoFrameSize: Int = 768
    public static let micDeviceUID = "app.maio.audio.mic"
    public static let bridgeDeviceUID = "app.maio.audio.bridge"
}

/// 可扩展音频效果节点协议（未来 EQ / 噪声门 / 压缩器 / 限幅器 / 混响均实现此协议）。
/// 实现需保证实时线程安全：process 内严禁锁与堆分配。
public protocol AudioProcessor: Sendable {
    var id: String { get }
    var isBypassed: Bool { get set }
    mutating func process(_ samples: UnsafeMutableBufferPointer<Float>)
    mutating func reset()
}

/// 串联多个 AudioProcessor 的顺序效果链。
public struct AudioEffectPipeline: Sendable {
    public var processors: [any AudioProcessor]

    public init(processors: [any AudioProcessor] = []) {
        self.processors = processors
    }

    public mutating func process(_ samples: UnsafeMutableBufferPointer<Float>) {
        for index in processors.indices {
            guard !processors[index].isBypassed else { continue }
            processors[index].process(samples)
        }
    }

    public mutating func reset() {
        for index in processors.indices {
            processors[index].reset()
        }
    }
}
