import FeatureMicrophone
import Foundation

/// 被测实现：与 `AudioProcessingKernel` 相同的 `EchoCancellationStage`（参考对齐管线 + 配对 FIFO + LocalVQE + 方案 C）。
final class PipelineStrategy: AECStreamingStrategy {
    let stage: EchoCancellationStage
    private var input: [Float] = []
    private var configured = false
    /// 模拟「输入监听」闭环：自身输出经 `monitorDelay` 帧后以 `monitorGain` 混入参考，并以 `acousticGain` 回到麦克风。
    var monitorDelay = 0
    var monitorGain: Float = 0
    var acousticGain: Float = 0
    private(set) var output: [Float] = []
    private var refPos = 0
    private var micPos = 0
    private let sourceRate: Double

    var pipeline: EchoReferencePipeline {
        stage.pipeline
    }

    init(sourceRate: Double = 48000) {
        stage = EchoCancellationStage()
        self.sourceRate = sourceRate
    }

    func pushReference(interleaved: [Float], channels: Int, hostSeconds: Double) {
        if !configured {
            pipeline.configure(sourceSampleRate: sourceRate)
            configured = true
        }
        var stereo: [Float] = channels == 2 ? interleaved : interleaved.flatMap { [$0, $0] }
        if monitorGain > 0 {
            for k in 0 ..< stereo.count / 2 {
                let src = refPos + k - monitorDelay
                let v = src >= 0 && src < output.count ? output[src] * monitorGain : 0
                stereo[2 * k] += v
                stereo[2 * k + 1] += v
            }
        }
        refPos += stereo.count / 2
        stereo.withUnsafeBufferPointer { p in
            if let b = p.baseAddress {
                pipeline.push(interleaved: b, frames: stereo.count / 2, hostSeconds: hostSeconds)
            }
        }
    }

    func pushCapture(_ samples: [Float], hostSeconds: Double) -> [Float] {
        var samples = samples
        if acousticGain > 0 {
            for k in samples.indices {
                let src = micPos + k - monitorDelay - 768
                if src >= 0, src < output.count {
                    samples[k] += output[src] * acousticGain
                }
            }
        }
        micPos += samples.count
        input += samples
        pipeline.recordCapture(frames: samples.count, hostSeconds: hostSeconds)
        var out: [Float] = []
        let n = EchoCancellationStage.frameSize
        while input.count >= n {
            var frame = Array(input[0 ..< n])
            input.removeFirst(n)
            let backlog = input.count
            frame.withUnsafeMutableBufferPointer { p in
                if let b = p.baseAddress {
                    stage.process(b, captureBacklog: { backlog })
                    stage.recordOwnOutput(b, count: n)
                }
            }
            out += frame
            output += frame
        }
        return out
    }
}
