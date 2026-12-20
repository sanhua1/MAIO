import Foundation

/// 将 513 点线性 STFT 频谱压缩到对数分布的可视化柱状数组（80 Hz – 16 kHz），
/// 同时计算 dBFS 电平，全部为纯数学函数。
public enum SpectrumBands {
    public static let bandCount = 40
    public static let minDB: Float = -80
    public static let maxDB: Float = -6

    /// 预计算每个可视化频段对应的 `[startBin, endBin]` 索引区间。
    public static let binRanges: [Range<Int>] = {
        let minFreq = 80.0
        let maxFreq = 16000.0
        let binHz = AudioConstants.sampleRate / Double(AudioConstants.fftSize)
        let ratio = pow(maxFreq / minFreq, 1.0 / Double(bandCount))

        var ranges: [Range<Int>] = []
        ranges.reserveCapacity(bandCount)
        for i in 0 ..< bandCount {
            let f0 = minFreq * pow(ratio, Double(i))
            let f1 = minFreq * pow(ratio, Double(i + 1))
            let b0 = max(1, min(AudioConstants.binCount - 2, Int(floor(f0 / binHz))))
            let b1 = max(b0 + 1, min(AudioConstants.binCount - 1, Int(ceil(f1 / binHz))))
            ranges.append(b0 ..< b1)
        }
        return ranges
    }()

    /// 从幅度谱（长度 513）写入归一化的 [0, 1] 频谱高度（长度 `bandCount`）。
    public static func mapMagnitudes(_ magnitudes: [Float], into bands: inout [Float]) {
        guard magnitudes.count == AudioConstants.binCount, bands.count == bandCount else { return }
        let normScale: Float = 1.0 / (Float(AudioConstants.fftSize) * 0.25)
        for i in 0 ..< bandCount {
            let range = binRanges[i]
            var peak: Float = 0
            for k in range {
                let m = magnitudes[k]
                if m > peak {
                    peak = m
                }
            }
            let db = 20.0 * log10(max(peak * normScale, 1e-7))
            bands[i] = normalizeDB(db)
        }
    }

    public static func rmsDBFS(_ samples: UnsafeBufferPointer<Float>) -> Float {
        guard !samples.isEmpty else { return -90 }
        var sumSq: Float = 0
        for s in samples {
            sumSq += s * s
        }
        let rms = sqrt(sumSq / Float(samples.count))
        return max(-90, 20.0 * log10(max(rms, 1e-7)))
    }

    public static func normalizeDB(_ db: Float) -> Float {
        min(max((db - minDB) / (maxDB - minDB), 0), 1)
    }
}
