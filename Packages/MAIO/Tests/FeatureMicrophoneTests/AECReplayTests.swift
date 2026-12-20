import FeatureMicrophone
import Foundation
import Testing

/// 用户真实录音回归（ADR-0033，数据见 docs/specs/M10-neural-aec.md）。
/// 两段录音（放音乐 + 说话、游戏视频 + 说话）在本机 `~/Downloads/MAIO-回声诊断-20261219-*`，不在仓库里；
/// 换了电脑找不到时自动跳过。另外可用 `MAIO_AEC_DIAG_DIR=<文件夹>` 离线复现任意一份新的诊断录音（只打印、不断言）；
/// 设置 `MAIO_AEC_REPLAY_WRITE=1` 会把输出写成 `<文件夹>/replay-localvqe.wav` 供试听。
struct AECReplayTests {
    struct Recording: Sendable, CustomTestStringConvertible {
        let name: String
        let folder: String
        /// 只有音箱声、没有人说话的片段（秒）。
        let echoOnly: [ClosedRange<Double>]
        /// 剩余回声（0～8 kHz）上限，dBFS。离线 CLI 实测 −52～−71，实时级按 16 ms 帧处理、略有差异。
        let maxEchoResidualDBFS: Double
        /// 只有人说话的片段（秒）与 SI-SDR 下限（相对原始麦克风）。
        let speechOnly: ClosedRange<Double>?
        let minSpeechSISDR: Double
        /// 人声为主（可能有小音量外放）的片段：输出电平与高频都不应明显变化。
        let speechDominant: [ClosedRange<Double>]

        var testDescription: String {
            name
        }
    }

    static let downloads = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads").path
    static let recordings: [Recording] = [
        Recording(
            name: "音乐 + 说话",
            folder: "\(downloads)/MAIO-回声诊断-20261219-202719",
            echoOnly: [9.0 ... 10.5, 13.0 ... 14.5, 17.0 ... 18.5],
            maxEchoResidualDBFS: -45,
            speechOnly: 1.0 ... 8.0,
            minSpeechSISDR: 30,
            speechDominant: [1.0 ... 8.0, 15.0 ... 16.5],
        ),
        Recording(
            name: "游戏视频 + 说话",
            folder: "\(downloads)/MAIO-回声诊断-20261219-202838",
            echoOnly: [1.0 ... 2.0, 7.5 ... 8.5, 13.0 ... 14.5, 18.0 ... 20.0],
            maxEchoResidualDBFS: -42,
            speechOnly: nil,
            minSpeechSISDR: 0,
            speechDominant: [9.5 ... 12.5, 14.5 ... 16.5],
        ),
    ]
    static let available = recordings.filter { FileManager.default.fileExists(atPath: "\($0.folder)/mic.wav") }

    @Test(.enabled(if: !available.isEmpty), arguments: available)
    func `真实录音：只有音箱声时压到底噪，只说话时人声不受损`(recording: Recording) throws {
        let folder = URL(fileURLWithPath: recording.folder)
        let mic = try RecordingMetrics.readWAV(folder.appendingPathComponent("mic.wav")).mono
        let reference = try RecordingMetrics.readWAV(folder.appendingPathComponent("reference.wav")).mono
        let output = RecordingMetrics.replay(mic: mic, reference: reference)
        let lag = EchoCancellationStage.latencySamples

        for segment in recording.echoOnly {
            let micLow = RecordingMetrics.bandLevel(mic, seconds: segment, highHz: 8000)
            let outLow = RecordingMetrics.bandLevel(output, seconds: segment, highHz: 8000, offset: lag)
            let micHigh = RecordingMetrics.bandLevel(mic, seconds: segment, lowHz: 8500)
            let outHigh = RecordingMetrics.bandLevel(output, seconds: segment, lowHz: 8500, offset: lag)
            print(String(
                format: "REPLAY [%@ %.1f-%.1f s] 0~8k: mic %.1f → %.1f dBFS；8.5k 以上: mic %.1f → %.1f dBFS",
                recording.name, segment.lowerBound, segment.upperBound, micLow, outLow, micHigh, outHigh,
            ))
            #expect(outLow < recording.maxEchoResidualDBFS, "\(recording.name) \(segment) 剩余回声 \(outLow) dBFS")
            #expect(outLow < micLow - 12, "\(recording.name) \(segment) 只压了 \(micLow - outLow) dB")
            // 这台麦克风 8.5 kHz 以上本来只比自身底噪高几 dB（约 −72 dBFS），能压的有限
            #expect(outHigh < micHigh - 6, "\(recording.name) \(segment) 高频只压了 \(micHigh - outHigh) dB（方案 C）")
        }
        if let speech = recording.speechOnly {
            let sdr = RecordingMetrics.siSDR(reference: mic, estimate: output, seconds: speech, lag: lag)
            let micLevel = RecordingMetrics.bandLevel(mic, seconds: speech)
            let outLevel = RecordingMetrics.bandLevel(output, seconds: speech, offset: lag)
            print(String(format: "REPLAY [%@ 说话段] SI-SDR %.1f dB，电平 %.1f → %.1f dBFS", recording.name, sdr, micLevel, outLevel))
            #expect(sdr > recording.minSpeechSISDR)
            #expect(abs(outLevel - micLevel) < 1.5)
        }
        for segment in recording.speechDominant {
            let micLevel = RecordingMetrics.bandLevel(mic, seconds: segment)
            let outLevel = RecordingMetrics.bandLevel(output, seconds: segment, offset: lag)
            let micHigh = RecordingMetrics.bandLevel(mic, seconds: segment, lowHz: 8500)
            let outHigh = RecordingMetrics.bandLevel(output, seconds: segment, lowHz: 8500, offset: lag)
            print(String(
                format: "REPLAY [%@ 人声 %.1f-%.1f s] 全频 %.1f → %.1f dBFS；8.5k 以上 %.1f → %.1f dBFS",
                recording.name, segment.lowerBound, segment.upperBound, micLevel, outLevel, micHigh, outHigh,
            ))
            #expect(abs(outLevel - micLevel) < 1.5, "\(recording.name) \(segment) 人声电平变化")
            #expect(outHigh > micHigh - 3, "\(recording.name) \(segment) 人声高频被压 \(micHigh - outHigh) dB")
        }
        if ProcessInfo.processInfo.environment["MAIO_AEC_REPLAY_WRITE"] == "1" {
            try EchoDiagnosticsExporter.encodeWAV(output, channels: 1)
                .write(to: folder.appendingPathComponent("replay-localvqe.wav"))
        }
    }

    private static let directory = ProcessInfo.processInfo.environment["MAIO_AEC_DIAG_DIR"]

    @Test(.enabled(if: directory != nil))
    func `离线复现任意诊断录音`() throws {
        let folder = try URL(fileURLWithPath: #require(Self.directory))
        let mic = try RecordingMetrics.readWAV(folder.appendingPathComponent("mic.wav")).mono
        let reference = try RecordingMetrics.readWAV(folder.appendingPathComponent("reference.wav")).mono
        let output = RecordingMetrics.replay(mic: mic, reference: reference)
        let lag = EchoCancellationStage.latencySamples
        let seconds = Double(output.count) / 48000
        var t = 0.0
        while t + 0.5 <= seconds - 0.1 {
            let range = t ... t + 0.5
            print(String(
                format: "REPLAY %5.1f s  mic %6.1f  ref %6.1f  out %6.1f dBFS",
                t, RecordingMetrics.bandLevel(mic, seconds: range), RecordingMetrics.bandLevel(reference, seconds: range),
                RecordingMetrics.bandLevel(output, seconds: range, offset: lag),
            ))
            t += 0.5
        }
        if ProcessInfo.processInfo.environment["MAIO_AEC_REPLAY_WRITE"] == "1" {
            try EchoDiagnosticsExporter.encodeWAV(output, channels: 1)
                .write(to: folder.appendingPathComponent("replay-localvqe.wav"))
        }
    }

    @Test
    func `诊断录音导出后可被复现测试原样读回`() throws {
        let n = EchoCancellationStage.frameSize
        let capture = EchoDiagnosticsCapture(
            microphone: (0 ..< 2 * n).map { Float($0) / Float(4 * n) },
            reference: (0 ..< 2 * n).map { -Float($0) / Float(8 * n) },
            echoCancelled: [Float](repeating: 0.1, count: 2 * n),
            suppressionDB: [3, 4], highBandGainDB: [-1, -2], pairedLagMs: [5, .nan], driftPPM: [1, 2],
        )
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: parent) }
        let folder = try EchoDiagnosticsExporter.write(capture, info: "test", into: parent)
        let mic = try RecordingMetrics.readWAV(folder.appendingPathComponent("mic.wav"))
        let ref = try RecordingMetrics.readWAV(folder.appendingPathComponent("reference.wav"))
        #expect(mic.samples == capture.microphone && mic.channels == 1)
        #expect(ref.samples == capture.reference && ref.channels == 1)
        let csv = try String(contentsOf: folder.appendingPathComponent("frames.csv"), encoding: .utf8)
        #expect(csv.split(separator: "\n").count == 3)
    }
}
