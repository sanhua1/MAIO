import FeatureMicrophone
import Foundation
import Testing

/// 真实外放场景回归（ADR-0033）：两套独立时钟 + 回调抖动 + 时钟漂移 + 房间混响 + 双讲，走与 App 相同的
/// `EchoReferencePipeline` → `EchoReferenceFIFO` → LocalVQE 调用顺序。阈值低于实测值约 3 dB，防止后续改动悄悄劣化。
/// 合成的「类语音」信号不是真人声，LocalVQE 的掩码对它的保真度比真实录音低（真实录音见 `AECReplayTests`）。
struct AECRealisticTests {
    @Test(arguments: [
        ("抖动 + 漂移 60 ppm", AECScenarioConfig(referenceClockPPM: 60), 37.0, 4.5),
        ("Tap 1024 帧回调 + 漂移 -120 ppm", AECScenarioConfig(referenceClockPPM: -120, referenceChunk: 1024), 44.0, 5.5),
        ("44.1 kHz 输出设备", AECScenarioConfig(referenceClockPPM: 40, referenceSampleRate: 44100), 38.0, 13.0),
        ("强混响 RT60 0.6 s", AECScenarioConfig(referenceClockPPM: 60, rt60: 0.6), 40.0, 7.5),
        ("低延迟扬声器 + 大回调块", AECScenarioConfig(
            referenceClockPPM: 60, referenceChunk: 1024, outputLatencyMs: 8, inputLatencyMs: 3,
        ), 42.0, 4.5),
        ("Tap 到达抖动 8 ms", AECScenarioConfig(referenceClockPPM: 60, referenceJitterMs: 8), 43.0, 4.5),
        ("音箱失真", AECScenarioConfig(referenceClockPPM: 60, speakerDrive: 0.6), 30.0, 2.5),
    ])
    func `真实外放场景下消除回声且保留双讲人声`(name: String, cfg: AECScenarioConfig, minERLE: Double, minDT: Double) {
        let scenario = AECScenario(cfg)
        let strategy = PipelineStrategy(sourceRate: cfg.referenceSampleRate)
        let quality = AECQuality.measure(scenario, output: AECStreamingSimulator.run(scenario, strategy: strategy))
        print("AEC [\(name)] \(quality) 安全延迟 \(strategy.stage.metrics.captureDelayMs) ms")
        #expect(quality.erleDB > minERLE, "\(name): \(quality)")
        #expect(quality.doubleTalkSDR > minDT, "\(name): \(quality)")
        #expect(quality.nearOnlySDR > 23, "\(name): 只有人声时不应被损伤 \(quality)")
        #expect(!strategy.pipeline.status.isStalled)
    }

    @Test
    func `时钟漂移 300 ppm 时几秒内精确锁定且长时间不失效`() {
        let cfg = AECScenarioConfig(seconds: 40, doubleTalkStart: 34, nearOnlyStart: 38, referenceClockPPM: 300)
        let scenario = AECScenario(cfg)
        let strategy = PipelineStrategy()
        let quality = AECQuality.measure(
            scenario,
            output: AECStreamingSimulator.run(scenario, strategy: strategy),
            convergeSeconds: 10,
        )
        let status = strategy.pipeline.status
        print("AEC [漂移 300 ppm 40 s] \(quality) 估计漂移=\(status.driftPPM) ppm")
        #expect(abs(status.driftPPM - 300) < 5)
        #expect(quality.erleDB > 40)
        #expect(!status.isStalled)
    }

    /// LocalVQE 只接受单声道参考，立体声先混缩。左右声道完全不相关（极端宽声场）时一个线性滤波器无法同时拟合两条声学路径，
    /// 消除量明显下降（实测约 16.6 dB，单声道约 40 dB）；真实音乐左右高度相关，用户录音里没有这个问题。这里只防止进一步劣化。
    @Test
    func `左右声道完全不同的立体声音箱仍有明显消除`() {
        let cfg = AECScenarioConfig(seconds: 24, doubleTalkStart: 22, nearOnlyStart: 23, referenceClockPPM: 60, stereo: true)
        let scenario = AECScenario(cfg)
        let stereo = AECQuality.measure(
            scenario, output: AECStreamingSimulator.run(scenario, strategy: PipelineStrategy()), convergeSeconds: 12,
        )
        print("AEC [立体声不相关] ERLE=\(stereo.erleDB) dB")
        #expect(stereo.erleDB > 13)
    }
}

extension AECRealisticTests {
    /// 录音软件「输入监听」把 MAIO 输出实时放回音箱：人声进入参考流。没有回环保护时人声被压 20 dB 以上。
    @Test(arguments: [30, 80])
    func `自身输出被实时放回音箱时仍保留人声`(delayMs: Int) {
        let scenario = AECScenario(AECScenarioConfig(referenceClockPPM: 60))
        let strategy = PipelineStrategy()
        strategy.monitorDelay = delayMs * 48
        strategy.monitorGain = 2
        strategy.acousticGain = 0.3
        let output = AECStreamingSimulator.run(scenario, strategy: strategy)
        let r = AECScenario.micRate
        let range = Int(11 * r) ..< Int(14 * r)
        let lag = 910
        func rms(_ x: [Float], _ shift: Int) -> Double {
            let sum = range.reduce(0.0) { $0 + Double(x[$1 + shift] * x[$1 + shift]) }
            return sqrt(sum / Double(range.count))
        }
        let keepDB = 20 * log10(rms(output, lag) / rms(scenario.micNear, 0))
        print("AEC [输入监听 \(delayMs) ms] 双讲输出/人声 \(String(format: "%.1f", keepDB)) dB")
        #expect(keepDB > -5)
    }
}
