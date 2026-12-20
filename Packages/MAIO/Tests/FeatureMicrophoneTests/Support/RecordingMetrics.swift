import FeatureMicrophone
import Foundation

/// 真实录音回归用的读文件与指标（ADR-0033）。
enum RecordingMetrics {
    struct WAV {
        let samples: [Float]
        let channels: Int

        /// 多声道取平均混成单声道。
        var mono: [Float] {
            guard channels > 1 else { return samples }
            return stride(from: 0, to: samples.count - channels + 1, by: channels).map { i in
                (0 ..< channels).reduce(Float(0)) { $0 + samples[i + $1] } / Float(channels)
            }
        }
    }

    /// 读 MAIO 自己导出的 48 kHz Float32 WAV（44 字节标准头）。
    static func readWAV(_ url: URL) throws -> WAV {
        let data = try Data(contentsOf: url)
        guard data.count > 44 else { throw CocoaError(.fileReadCorruptFile) }
        let channels = Int(data[22]) | Int(data[23]) << 8
        let samples = data.subdata(in: 44 ..< data.count).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        return WAV(samples: samples, channels: max(channels, 1))
    }

    /// 按录音里的配对方式（参考第 n 个样本 ↔ 麦克风第 n 个样本）离线跑回声消除级。输出比输入晚 `latencySamples`。
    static func replay(mic: [Float], reference: [Float], stage: EchoCancellationStage = EchoCancellationStage()) -> [Float] {
        let n = EchoCancellationStage.frameSize
        var output = mic
        let frames = min(mic.count, reference.count) / n
        output.withUnsafeMutableBufferPointer { out in
            reference.withUnsafeBufferPointer { ref in
                guard let o = out.baseAddress, let r = ref.baseAddress else { return }
                for f in 0 ..< frames {
                    stage.processPaired(o + f * n, reference: r + f * n)
                }
            }
        }
        return Array(output.prefix(frames * n))
    }

    /// 一段信号在 `lowHz...highHz` 频带内的电平（dBFS，sqrt-Hann 1024 点 STFT 估计）。
    static func bandLevel(
        _ x: [Float],
        seconds: ClosedRange<Double>,
        lowHz: Double = 0,
        highHz: Double = 24000,
        offset: Int = 0,
    ) -> Double {
        let fft = RealFFT(size: 1024)
        let binHz = 48000.0 / 1024
        let lo = max(Int(lowHz / binHz), 0)
        let hi = min(Int(highHz / binHz), fft.binCount - 1)
        var re = [Float](repeating: 0, count: fft.binCount)
        var im = re
        var sum = 0.0
        var frames = 0
        var start = Int(seconds.lowerBound * 48000) + offset
        let end = min(Int(seconds.upperBound * 48000) + offset, x.count)
        x.withUnsafeBufferPointer { p in
            guard let base = p.baseAddress else { return }
            while start + 1024 <= end {
                fft.forwardWindowed(base + start, outReal: &re, outImag: &im)
                for k in lo ... hi {
                    sum += Double(re[k] * re[k] + im[k] * im[k])
                }
                frames += 1
                start += 512
            }
        }
        guard frames > 0 else { return -120 }
        // 单边谱 + 窗能量 N/2：均方 ≈ 4 Σ|X|² / N²
        let meanSquare = 4 * sum / Double(frames) / (1024.0 * 1024.0)
        return 10 * log10(meanSquare + 1e-14)
    }

    /// 尺度不变 SDR（dB）：输出按固定延迟对齐后与原始麦克风比较。
    static func siSDR(reference: [Float], estimate: [Float], seconds: ClosedRange<Double>, lag: Int) -> Double {
        let lo = Int(seconds.lowerBound * 48000)
        let hi = min(Int(seconds.upperBound * 48000), reference.count, estimate.count - lag)
        var dot = 0.0
        var refPower = 0.0
        for i in lo ..< hi {
            dot += Double(estimate[i + lag]) * Double(reference[i])
            refPower += Double(reference[i]) * Double(reference[i])
        }
        let scale = dot / max(refPower, 1e-14)
        var target = 0.0
        var noise = 0.0
        for i in lo ..< hi {
            let t = scale * Double(reference[i])
            let e = Double(estimate[i + lag]) - t
            target += t * t
            noise += e * e
        }
        return 10 * log10(target / max(noise, 1e-14))
    }
}
