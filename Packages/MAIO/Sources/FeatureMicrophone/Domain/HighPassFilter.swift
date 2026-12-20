import Foundation

/// 2 阶 Butterworth 高通双二阶滤波器（Direct Form II Transposed）。
/// 用于在降噪前切掉桌面低频轰鸣、电源工频和喷麦气流。
public struct HighPassFilter: AudioProcessor {
    public let id = "highPass"
    public var isBypassed: Bool

    private var b0: Double = 1
    private var b1: Double = 0
    private var b2: Double = 0
    private var a1: Double = 0
    private var a2: Double = 0
    private var z1: Double = 0
    private var z2: Double = 0
    private var sampleRate: Double
    private var cutoffHz: Double

    public init(
        cutoffHz: Double = 80,
        sampleRate: Double = AudioConstants.sampleRate,
        isBypassed: Bool = false,
    ) {
        self.sampleRate = sampleRate
        self.cutoffHz = cutoffHz
        self.isBypassed = isBypassed
        recomputeCoefficients()
    }

    public mutating func setCutoff(_ newCutoffHz: Double) {
        let clamped = min(max(newCutoffHz, 20), 300)
        guard abs(clamped - cutoffHz) > 0.1 else { return }
        cutoffHz = clamped
        recomputeCoefficients()
    }

    public mutating func process(_ samples: UnsafeMutableBufferPointer<Float>) {
        guard !isBypassed else { return }
        for i in 0 ..< samples.count {
            let x = Double(samples[i])
            let y = b0 * x + z1
            z1 = b1 * x - a1 * y + z2
            z2 = b2 * x - a2 * y
            samples[i] = Float(y)
        }
    }

    public mutating func reset() {
        z1 = 0
        z2 = 0
    }

    private mutating func recomputeCoefficients() {
        let omega = 2.0 * Double.pi * cutoffHz / sampleRate
        let cosW = cos(omega)
        let sinW = sin(omega)
        // 2 阶 Butterworth Q = sqrt(2) / 2
        let alpha = sinW / sqrt(2.0)
        let a0 = 1.0 + alpha
        b0 = ((1.0 + cosW) * 0.5) / a0
        b1 = -(1.0 + cosW) / a0
        b2 = ((1.0 + cosW) * 0.5) / a0
        a1 = (-2.0 * cosW) / a0
        a2 = (1.0 - alpha) / a0
    }
}
