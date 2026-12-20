import FeatureMicrophone
import Foundation
import Testing

struct DSPPrimitiveTests {
    @Test
    func `RealFFT 50% 重叠相加能够精确重建原始信号`() {
        let fft = RealFFT(size: AudioConstants.fftSize)
        let hop = AudioConstants.hopSize
        let total = hop * 16
        let input = (0 ..< total).map { i in
            Float(0.6 * sin(2.0 * Double.pi * 440.0 * Double(i) / AudioConstants.sampleRate))
        }

        var output = [Float](repeating: 0, count: total)
        var real = [Float](repeating: 0, count: fft.binCount)
        var imag = [Float](repeating: 0, count: fft.binCount)
        var synth = [Float](repeating: 0, count: fft.size)

        var offset = 0
        input.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            while offset + fft.size <= total {
                fft.forwardWindowed(base.advanced(by: offset), outReal: &real, outImag: &imag)
                fft.inverseWindowed(inReal: real, inImag: imag, output: &synth)
                for i in 0 ..< fft.size {
                    output[offset + i] += synth[i]
                }
                offset += hop
            }
        }

        // 中间稳定段应与原信号完全重合
        var maxErr: Float = 0
        for i in fft.size ..< (total - fft.size) {
            maxErr = max(maxErr, abs(output[i] - input[i]))
        }
        #expect(maxErr < 1e-4)
    }

    @Test
    func `HighPassFilter 抑制 30 Hz 低频嗡鸣并保留 1000 Hz 语音`() {
        var lowSignal = makeSine(freq: 30, amplitude: 0.5, count: 48000)
        var midSignal = makeSine(freq: 1000, amplitude: 0.5, count: 48000)

        var hpfLow = HighPassFilter(cutoffHz: 80)
        lowSignal.withUnsafeMutableBufferPointer { hpfLow.process($0) }

        var hpfMid = HighPassFilter(cutoffHz: 80)
        midSignal.withUnsafeMutableBufferPointer { hpfMid.process($0) }

        let lowRMS = rms(Array(lowSignal.suffix(24000)))
        let midRMS = rms(Array(midSignal.suffix(24000)))
        #expect(lowRMS < 0.08)
        #expect(midRMS > 0.34)
    }

    private func makeSine(freq: Double, amplitude: Double, count: Int) -> [Float] {
        (0 ..< count).map { i in
            Float(amplitude * sin(2.0 * Double.pi * freq * Double(i) / AudioConstants.sampleRate))
        }
    }

    private func rms(_ samples: [Float]) -> Double {
        let sumSq = samples.reduce(0.0) { $0 + Double($1 * $1) }
        return sqrt(sumSq / Double(max(samples.count, 1)))
    }
}
