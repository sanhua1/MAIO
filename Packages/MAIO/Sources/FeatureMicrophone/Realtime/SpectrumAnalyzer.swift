import Foundation

/// 频谱图用的幅度谱：最近 1024 个样本做一次加窗 FFT（降噪前 / 降噪后各一个实例）。
/// 只在实时线程调用；缓冲在初始化时分配。
final class SpectrumAnalyzer: @unchecked Sendable {
    private let fft = RealFFT(size: AudioConstants.fftSize)
    private var window = [Float](repeating: 0, count: AudioConstants.fftSize)
    private var real = [Float](repeating: 0, count: AudioConstants.binCount)
    private var imag = [Float](repeating: 0, count: AudioConstants.binCount)

    func analyze(_ hop: UnsafeBufferPointer<Float>, into magnitudes: inout [Float]) {
        let n = AudioConstants.fftSize
        let h = min(hop.count, n)
        for i in 0 ..< (n - h) {
            window[i] = window[i + h]
        }
        for i in 0 ..< h {
            window[n - h + i] = hop[i]
        }
        window.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            fft.forwardWindowed(base, outReal: &real, outImag: &imag)
        }
        for k in 0 ..< min(magnitudes.count, AudioConstants.binCount) {
            magnitudes[k] = sqrt(real[k] * real[k] + imag[k] * imag[k])
        }
    }
}
