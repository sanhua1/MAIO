import Accelerate
import Foundation

/// 方案 C 的高频增益（ADR-0033）：LocalVQE 只处理 0～8 kHz，8 kHz 以上按它在 4～7.5 kHz 实际压掉的比例同步压低。
///
/// 每个 hop（16 kHz、256 样本）比较 LocalVQE 的输入（已延迟对齐）与输出在 4～7.5 kHz 的能量，
/// 目标增益 = √(输出 / 输入)，限制在 [下限, 1]；在 dB 域平滑：变小（回声出现）快跟，变大（回声消失 / 说话）慢放，
/// 避免高频随帧抖动产生「咝咝」调制。思路参考 NWPU TBNN（arXiv 2303.06828，宽带与高频带分开处理）。
public struct HighBandGainTracker: Sendable {
    public static let bandLowHz: Double = 4000
    public static let bandHighHz: Double = 7500
    /// 增益下限（dB）：LocalVQE 把整段压到底时高频也压到这里。
    public static let floorDB: Float = -60
    /// 每 hop（16 ms）的平滑系数：变小时 0.6（约 20 ms 跟上），变大时 0.12（约 130 ms 释放）。
    public static let attack: Float = 0.6
    public static let release: Float = 0.12

    public private(set) var gainDB: Float = 0

    private let lowBin: Int
    private let highBin: Int

    public init(hopSize: Int = NeuralEchoCanceller.hopSize, sampleRate: Double = Double(NeuralEchoCanceller.sampleRate)) {
        let binHz = sampleRate / Double(hopSize)
        lowBin = Int((Self.bandLowHz / binHz).rounded())
        highBin = Int((Self.bandHighHz / binHz).rounded())
    }

    public var linearGain: Float {
        powf(10, gainDB / 20)
    }

    public mutating func reset() {
        gainDB = 0
    }

    /// 由两段频带能量更新增益，返回平滑后的线性增益。
    @discardableResult
    public mutating func update(inputBandEnergy: Float, outputBandEnergy: Float) -> Float {
        let tiny: Float = 1e-12
        let ratio = (outputBandEnergy + tiny) / (inputBandEnergy + tiny)
        let targetDB = min(0, max(Self.floorDB, 10 * log10f(ratio)))
        let coefficient = targetDB < gainDB ? Self.attack : Self.release
        gainDB += coefficient * (targetDB - gainDB)
        return linearGain
    }

    /// 计算 hop 在 4～7.5 kHz 的能量（复用调用方的 FFT 与缓冲，实时线程零分配）。
    public func bandEnergy(_ hop: UnsafePointer<Float>, fft: RealFFT, real: inout [Float], imag: inout [Float]) -> Float {
        fft.forwardWindowed(hop, outReal: &real, outImag: &imag)
        var energy: Float = 0
        for k in lowBin ... highBin {
            energy += real[k] * real[k] + imag[k] * imag[k]
        }
        return energy
    }
}
