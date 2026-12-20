import FeatureMicrophone
import Foundation
import os
import Testing

/// 实机回声测试（默认跳过）。
/// 采集：`MAIO_AEC_LIVE_CAPTURE=<麦克风 UID> swift test --filter AECLiveTests` —— 用默认输出外放 22 s 类语音，
/// 同时按 App 的方式采集物理麦克风与系统外放 Tap，保存到 /tmp/maio-live/recording.plist。
/// 回放：`MAIO_AEC_LIVE_REPLAY=1` —— 按真实到达顺序喂给 `EchoCancellationStage`，中段混入合成人声，量 ERLE 与人声保真。
struct AECLiveTests {
    static let folder = URL(fileURLWithPath: "/tmp/maio-live")
    static let env = ProcessInfo.processInfo.environment

    @Test(.enabled(if: env["MAIO_AEC_LIVE_CAPTURE"] != nil))
    func capture() throws {
        let uid = try #require(Self.env["MAIO_AEC_LIVE_CAPTURE"])
        try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        let far = SpeechLikeSignal.make(count: 48000 * 22, sampleRate: 48000, seed: 2027, level: 0.2)
        let farURL = Self.folder.appendingPathComponent("far.wav")
        try EchoDiagnosticsExporter.encodeWAV(far, channels: 1).write(to: farURL)

        let collector = LiveCollector()
        let tap = SystemAudioTapCapture(logger: Logger(subsystem: "test", category: "live"))
        try tap.start { p, n, t in collector.addRef(p, n, t) }
        let mic = LiveMicInput(collector: collector)
        let deviceID = try #require(AudioDeviceCatalog().deviceID(forUID: uid))
        try mic.start(deviceID: deviceID)

        Thread.sleep(forTimeInterval: 1.0)
        let player = Process()
        player.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
        player.arguments = ["-v", "0.6", farURL.path]
        try player.run()
        Thread.sleep(forTimeInterval: 25.0)
        mic.stop()
        tap.stop()
        player.terminate()

        let rec = LiveRecording(micChunks: collector.mic, refChunks: collector.ref, refSampleRate: tap.sourceSampleRate, far: far)
        try rec.save(Self.folder.appendingPathComponent("recording.plist"))
        let refPeak = rec.refChunks.flatMap(\.samples).map(abs).max() ?? 0
        let micPeak = rec.micChunks.flatMap(\.samples).map(abs).max() ?? 0
        print(
            "LIVE mic chunks \(rec.micChunks.count) (\(rec.micChunks.first?.samples.count ?? 0)), ref chunks \(rec.refChunks.count) (\((rec.refChunks.first?.samples.count ?? 0) / 2)) @\(rec.refSampleRate), refPeak \(refPeak), micPeak \(micPeak)",
        )
    }
}

extension AECLiveTests {
    @Test(.enabled(if: env["MAIO_AEC_LIVE_REPLAY"] != nil))
    func replay() throws {
        let rec = try LiveRecording.load(Self.folder.appendingPathComponent("recording.plist"))
        let micRaw = rec.micChunks.flatMap(\.samples)
        let t0 = rec.micChunks[0].firstSampleHost
        // 远端外放约在 1～23 s；在 11～17 s 混入人声（双讲），23.8～25.5 s 只有人声
        let echoRMS = Self.rms(micRaw, 5 * 48000 ..< 10 * 48000)
        let nearLevel = Float(Double(Self.env["MAIO_NEAR_DB"].flatMap(Double.init) ?? 0))
        var near = SpeechLikeSignal.make(
            count: micRaw.count,
            sampleRate: 48000,
            seed: 77,
            level: Float(echoRMS) * pow(10, nearLevel / 20),
        )
        for i in near.indices
            where !(11 * 48000 ..< 17 * 48000).contains(i) && !(Int(23.8 * 48000) ..< Int(25.5 * 48000)).contains(i) {
            near[i] = 0
        }
        let mic = zip(micRaw, near).map { $0 + $1 }
        print(String(format: "LIVE echo rms %.4f (%.1f dBFS)", echoRMS, 20 * log10(echoRMS)))

        let strategy = PipelineStrategy(sourceRate: rec.refSampleRate)
        let out = Self.run(rec, mic: mic, strategy: strategy, t0: t0)
        Self.report("LocalVQE", mic: mic, near: near, out: out, strategy: strategy)
        try EchoDiagnosticsExporter.encodeWAV(out, channels: 1).write(to: Self.folder.appendingPathComponent("out-localvqe.wav"))
        try EchoDiagnosticsExporter.encodeWAV(mic, channels: 1).write(to: Self.folder.appendingPathComponent("mic-with-near.wav"))
    }

    static func run(_ rec: LiveRecording, mic: [Float], strategy: PipelineStrategy, t0 _: Double) -> [Float] {
        var events: [(Double, Bool, Int)] = rec.micChunks.indices.map { (rec.micChunks[$0].arrivalHost, true, $0) }
        events += rec.refChunks.indices.map { (rec.refChunks[$0].arrivalHost, false, $0) }
        events.sort { $0.0 < $1.0 }
        var out: [Float] = []
        var offset = 0
        for (_, isMic, i) in events {
            if isMic {
                let c = rec.micChunks[i]
                let samples = Array(mic[offset ..< offset + c.samples.count])
                offset += c.samples.count
                out += strategy.pushCapture(samples, hostSeconds: c.firstSampleHost)
            } else {
                let c = rec.refChunks[i]
                strategy.pushReference(interleaved: c.samples, channels: 2, hostSeconds: c.firstSampleHost)
            }
        }
        return out
    }

    static func report(_ name: String, mic: [Float], near: [Float], out: [Float], strategy: PipelineStrategy) {
        let m = strategy.stage.metrics
        var lag = 0
        var best = -1e9
        for l in stride(from: 0, through: 2400, by: 4) {
            let v = AECQuality.sdr(near, out, Int(23.9 * 48000) ..< Int(25.3 * 48000), lag: l, bins: 2 ... 85)
            if v > best {
                best = v; lag = l
            }
        }
        let erle = 10 * log10(
            rms(mic, 5 * 48000 ..< 10 * 48000) / max(rms(out, (5 * 48000 + lag) ..< (10 * 48000 + lag)), 1e-9),
        ) *
            2
        let dt = AECQuality.sdr(near, out, Int(11.5 * 48000) ..< 17 * 48000, lag: lag)
        let keep = 20 * log10(rms(out, (Int(11.5 * 48000) + lag) ..< (17 * 48000 + lag)) / rms(
            near,
            Int(11.5 * 48000) ..< 17 * 48000,
        ))
        print(String(
            format: "LIVE [%@] ERLE %.1f dB | 双讲SDR %.1f dB | 双讲输出/人声 %.1f dB | 近端SDR %.1f dB | lag %d | 配对参考落后 %.1f ms | 漂移 %.1f ppm",
            name, erle, dt, keep, best, lag, m.pairedLagMs ?? -999, m.reference.driftPPM,
        ))
    }

    static func rms(_ x: [Float], _ r: Range<Int>) -> Double {
        let hi = min(r.upperBound, x.count)
        guard r.lowerBound < hi else { return 1e-9 }
        return sqrt((r.lowerBound ..< hi).reduce(0.0) { $0 + Double(x[$1] * x[$1]) } / Double(hi - r.lowerBound))
    }
}

extension AECLiveTests {
    /// 模拟「输入监听」闭环：MAIO 输出经 D ms 又从音箱放出 → 进入参考流（数字）与麦克风（声学回声）。
    @Test(.enabled(if: env["MAIO_AEC_LIVE_REPLAY"] != nil), arguments: [0, 20, 60, 150, 400])
    func `monitoring loop`(delayMs: Int) throws {
        let rec = try LiveRecording.load(Self.folder.appendingPathComponent("recording.plist"))
        let micRaw = rec.micChunks.flatMap(\.samples)
        let echoRMS = Self.rms(micRaw, 5 * 48000 ..< 10 * 48000)
        var near = SpeechLikeSignal.make(count: micRaw.count, sampleRate: 48000, seed: 77, level: Float(echoRMS))
        for i in near.indices
            where !(11 * 48000 ..< 17 * 48000).contains(i) && !(Int(23.8 * 48000) ..< Int(25.5 * 48000)).contains(i) {
            near[i] = 0
        }
        let mic = zip(micRaw, near).map { $0 + $1 }
        let strategy = PipelineStrategy(sourceRate: rec.refSampleRate)
        if delayMs > 0 {
            strategy.monitorDelay = delayMs * 48
            strategy.monitorGain = 2
            strategy.acousticGain = 0.3
        }
        let out = Self.run(rec, mic: mic, strategy: strategy, t0: rec.micChunks[0].firstSampleHost)
        let lb = strategy.stage.metrics.loopback
        print("LOOP \(delayMs) ms -> active \(lb.isActive) delay \(lb.delayMs) corr \(lb.correlation)")
        Self.report("监听延迟 \(delayMs) ms", mic: mic, near: near, out: out, strategy: strategy)
    }
}
