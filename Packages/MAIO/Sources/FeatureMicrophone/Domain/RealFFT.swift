import Accelerate
import Foundation

/// 固定 1024 点实数 FFT 封装（基于 Accelerate vDSP，零热路径堆分配）。
/// 遵循 Apple packed split-complex 格式：
/// - bin 0 (DC): real[0], imag = 0
/// - bin 1..<512: real[k] + j * imag[k]
/// - bin 512 (Nyquist): imag[0], imag = 0
public final class RealFFT: @unchecked Sendable {
    public let size: Int
    public let halfSize: Int
    public let binCount: Int
    public let window: [Float]

    private let log2n: vDSP_Length
    private let setup: FFTSetup?
    private var realBuf: [Float]
    private var imagBuf: [Float]
    private var windowed: [Float]

    public init(size: Int = AudioConstants.fftSize) {
        self.size = size
        halfSize = size / 2
        binCount = halfSize + 1
        log2n = vDSP_Length(round(log2(Double(size))))
        setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))
        realBuf = [Float](repeating: 0, count: halfSize)
        imagBuf = [Float](repeating: 0, count: halfSize)
        windowed = [Float](repeating: 0, count: size)
        // Periodic sqrt-Hann 窗：50% 重叠相加时 w^2(n) + w^2(n + N/2) == 1.0，完美重建
        window = (0 ..< size).map { i in
            let phase = 2.0 * Double.pi * Double(i) / Double(size)
            let hann = 0.5 * (1.0 - cos(phase))
            return Float(sqrt(max(hann, 0)))
        }
    }

    deinit {
        if let setup {
            vDSP_destroy_fftsetup(setup)
        }
    }

    /// 对长度为 `size` 的实数帧乘以分析窗并执行正向 RFFT，写入 `outReal` / `outImag`（各长度 `binCount`）。
    /// 已归一到标准 DFT 幅度尺度（消去 vDSP 的 2x 因子）。
    public func forwardWindowed(
        _ input: UnsafePointer<Float>,
        outReal: inout [Float],
        outImag: inout [Float],
    ) {
        guard let setup else { return }
        vDSP_vmul(input, 1, window, 1, &windowed, 1, vDSP_Length(size))
        realBuf.withUnsafeMutableBufferPointer { rPtr in
            imagBuf.withUnsafeMutableBufferPointer { iPtr in
                guard let rBase = rPtr.baseAddress, let iBase = iPtr.baseAddress else { return }
                var split = DSPSplitComplex(realp: rBase, imagp: iBase)
                windowed.withUnsafeBufferPointer { wPtr in
                    guard let wBase = wPtr.baseAddress else { return }
                    wBase.withMemoryRebound(to: DSPComplex.self, capacity: halfSize) { complexPtr in
                        vDSP_ctoz(complexPtr, 2, &split, 1, vDSP_Length(halfSize))
                    }
                }
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
                // vDSP 正向实数 FFT 输出是标准 DFT 的 2 倍，乘 0.5 还原标准尺度
                var half: Float = 0.5
                vDSP_vsmul(rBase, 1, &half, rBase, 1, vDSP_Length(halfSize))
                vDSP_vsmul(iBase, 1, &half, iBase, 1, vDSP_Length(halfSize))
                unpackToBins(realSrc: rBase, imagSrc: iBase, outReal: &outReal, outImag: &outImag)
            }
        }
    }

    /// 从标准尺度 `inReal` / `inImag`（长度 `binCount`）执行逆向 RFFT 并乘以合成窗写入 `output`（长度 `size`）。
    public func inverseWindowed(
        inReal: [Float],
        inImag: [Float],
        output: inout [Float],
    ) {
        guard let setup else { return }
        realBuf.withUnsafeMutableBufferPointer { rPtr in
            imagBuf.withUnsafeMutableBufferPointer { iPtr in
                guard let rBase = rPtr.baseAddress, let iBase = iPtr.baseAddress else { return }
                packFromBins(inReal: inReal, inImag: inImag, realDst: rBase, imagDst: iBase)
                var split = DSPSplitComplex(realp: rBase, imagp: iBase)
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Inverse))
                output.withUnsafeMutableBufferPointer { outPtr in
                    guard let outBase = outPtr.baseAddress else { return }
                    outBase.withMemoryRebound(to: DSPComplex.self, capacity: halfSize) { complexPtr in
                        vDSP_ztoc(&split, 1, complexPtr, 2, vDSP_Length(halfSize))
                    }
                    // 正向已乘 0.5，逆向再乘 1/N 精确还原原幅度
                    var invN = 1.0 / Float(size)
                    vDSP_vsmul(outBase, 1, &invN, outBase, 1, vDSP_Length(size))
                    vDSP_vmul(outBase, 1, window, 1, outBase, 1, vDSP_Length(size))
                }
            }
        }
    }

    private func unpackToBins(
        realSrc: UnsafePointer<Float>,
        imagSrc: UnsafePointer<Float>,
        outReal: inout [Float],
        outImag: inout [Float],
    ) {
        outReal[0] = realSrc[0]
        outImag[0] = 0
        for k in 1 ..< halfSize {
            outReal[k] = realSrc[k]
            outImag[k] = imagSrc[k]
        }
        outReal[halfSize] = imagSrc[0]
        outImag[halfSize] = 0
    }

    private func packFromBins(
        inReal: [Float],
        inImag: [Float],
        realDst: UnsafeMutablePointer<Float>,
        imagDst: UnsafeMutablePointer<Float>,
    ) {
        realDst[0] = inReal[0]
        imagDst[0] = inReal[halfSize]
        for k in 1 ..< halfSize {
            realDst[k] = inReal[k]
            imagDst[k] = inImag[k]
        }
    }
}
