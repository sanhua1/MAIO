import FeatureMicrophone
import Foundation
import Testing

/// 参考流对齐组件单测（ADR-0031）。
struct EchoReferenceAlignmentTests {
    @Test
    func `时间戳测速在回调抖动下仍精确到 2 ppm 以内`() throws {
        var estimator = StreamRateEstimator()
        var rng = SimRNG(state: 42)
        let trueRate = 48000.0 * (1 + 137e-6)
        var frames = 0
        while Double(frames) / trueRate < 30 {
            let stamp = Double(frames) / trueRate + rng.range(-5e-5, 5e-5) // 时间戳 ±50 µs 误差
            estimator.record(frames: 512, hostSeconds: stamp)
            frames += 512
        }
        let rate = try #require(estimator.rate)
        #expect(abs(rate / trueRate - 1) < 2e-6)
    }

    @Test
    func `时间戳倒退或长时间中断时重新测速`() {
        var estimator = StreamRateEstimator()
        for i in 0 ..< 600 {
            estimator.record(frames: 480, hostSeconds: Double(i) * 0.01)
        }
        #expect(estimator.rate != nil)
        estimator.record(frames: 480, hostSeconds: 100) // 中断 > 1 s
        #expect(estimator.rate == nil)
    }

    @Test
    func `漂移控制器直接采用实测采样率比，死区内不做兜底修正`() {
        var controller = ReferenceDriftController()
        controller.updateRates(referenceRate: 44100 * (1 + 80e-6), captureRate: 48000, nominalRatio: 44100.0 / 48000.0)
        #expect(abs(controller.estimatedDriftPPM - 80) < 0.5)
        for i in 0 ..< 1000 { // 帧数差在死区内来回抖动
            controller.updateOffset(Double(i % 15) * 32)
        }
        #expect(controller.guardCorrection == 0)
    }

    @Test
    func `帧数差长期越过死区时兜底环缓慢拉回`() {
        var controller = ReferenceDriftController()
        for _ in 0 ..< ReferenceDriftController.settleFrames + 1 {
            controller.updateOffset(0)
        }
        for _ in 0 ..< 3000 {
            controller.updateOffset(2000)
        }
        #expect(controller.guardCorrection > 0)
        #expect(controller.correction <= ReferenceDriftController.maxCorrection)
    }

    @Test
    func `重采样器步长为 1 时逐样本无损直通`() {
        let resampler = StereoStreamResampler()
        let input = (0 ..< 2000).map { Float(sin(Double($0) * 0.37)) }
        input.withUnsafeBufferPointer { p in
            _ = resampler.append(p.baseAddress.unsafelyUnwrapped, frames: 1000)
        }
        var out = [Float](repeating: 0, count: 2000)
        let got = out.withUnsafeMutableBufferPointer { p in
            resampler.produce(into: p.baseAddress.unsafelyUnwrapped, maxFrames: 1000, step: 1.0)
        }
        #expect(got >= 990)
        var maxErr: Float = 0
        for i in 0 ..< got {
            maxErr = max(maxErr, abs(out[2 * i] - input[2 * i]), abs(out[2 * i + 1] - input[2 * i + 1]))
        }
        #expect(maxErr < 1e-6)
    }

    @Test
    func `重采样器把 44.1 kHz 正弦准确转换到 48 kHz`() {
        let resampler = StereoStreamResampler()
        let f = 1000.0
        let input = (0 ..< 8820).flatMap { i -> [Float] in
            let v = Float(sin(2 * Double.pi * f * Double(i) / 44100))
            return [v, v]
        }
        input.withUnsafeBufferPointer { p in
            _ = resampler.append(p.baseAddress.unsafelyUnwrapped, frames: 4410)
        }
        var out = [Float](repeating: 0, count: 9600)
        let got = out.withUnsafeMutableBufferPointer { p in
            resampler.produce(into: p.baseAddress.unsafelyUnwrapped, maxFrames: 4800, step: 44100.0 / 48000.0)
        }
        #expect(got > 4700)
        var maxErr: Float = 0
        for i in 10 ..< got {
            let t = Double(i) * 44100.0 / 48000.0 // 输出第 i 帧对应的输入位置
            let expected = Float(sin(2 * Double.pi * f * t / 44100))
            maxErr = max(maxErr, abs(out[2 * i] - expected))
        }
        #expect(maxErr < 2e-3)
    }

    @Test
    func `参考停流时逐帧补静音保持帧数对齐`() {
        let pipeline = EchoReferencePipeline()
        pipeline.configure(sourceSampleRate: 48000)
        var rendered = 0
        for _ in 0 ..< 30 { // 从未收到参考
            pipeline.feed(captureBacklog: { 0 }, render: { _ in rendered += 1 })
        }
        #expect(pipeline.status.isStalled)
        #expect(rendered == 30 - 6 + 1) // 第 6 帧（约 100 ms）起每帧补一帧静音
    }

    @Test
    func `诊断录音逐帧记录三路信号与指标`() throws {
        let n = EchoCancellationStage.frameSize
        let recorder = EchoDiagnosticsRecorder()
        #expect(recorder.arm(seconds: Double(5 * n) / 48000)) // 5 帧
        let ref = [Float](repeating: 0.5, count: n)
        let mic = [Float](repeating: 0.25, count: n)
        var metrics = EchoStageMetrics()
        metrics.suppressionDB = 12
        metrics.pairedLagMs = -4
        for _ in 0 ..< 6 {
            ref.withUnsafeBufferPointer { r in
                mic.withUnsafeBufferPointer { m in
                    recorder.writeFrame(
                        microphone: m.baseAddress.unsafelyUnwrapped,
                        reference: r.baseAddress.unsafelyUnwrapped,
                        output: m.baseAddress.unsafelyUnwrapped,
                        metrics: metrics,
                    )
                }
            }
        }
        #expect(!recorder.isRecording)
        let capture = try #require(recorder.collect())
        #expect(capture.microphone.count == 5 * n)
        #expect(capture.reference.count == 5 * n)
        #expect(capture.suppressionDB.allSatisfy { $0 == 12 })
        #expect(capture.pairedLagMs.allSatisfy { $0 == -4 })
    }
}
