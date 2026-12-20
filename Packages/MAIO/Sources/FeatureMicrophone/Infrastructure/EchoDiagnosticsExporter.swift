import Foundation

/// 把一次回声诊断录音写成可直接试听、也可离线复现的文件夹（ADR-0033）：
/// - `mic.wav`：进入回声消除级前的麦克风（已过高通，48 kHz 单声道 Float32）
/// - `reference.wav`：与 mic 逐样本配对送入 LocalVQE 的系统外放参考（48 kHz 单声道）
/// - `aec.wav`：回声消除级输出（降噪前，比 mic 晚 18 ms）
/// - `frames.csv`：每 16 ms 一行：抑制量、高频增益、参考落后量、时钟漂移
/// - `info.txt`：设备等环境信息
/// 离线复现见 `Tests/FeatureMicrophoneTests/AECReplayTests.swift`（设置环境变量 `MAIO_AEC_DIAG_DIR`）。
public enum EchoDiagnosticsExporter {
    public static func write(_ capture: EchoDiagnosticsCapture, info: String, into parent: URL) throws -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let folder = parent.appendingPathComponent("MAIO-回声诊断-\(formatter.string(from: Date()))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        try encodeWAV(capture.microphone, channels: 1).write(to: folder.appendingPathComponent("mic.wav"))
        try encodeWAV(capture.reference, channels: 1).write(to: folder.appendingPathComponent("reference.wav"))
        try encodeWAV(capture.echoCancelled, channels: 1).write(to: folder.appendingPathComponent("aec.wav"))
        try csv(capture).write(to: folder.appendingPathComponent("frames.csv"), atomically: true, encoding: .utf8)
        try info.write(to: folder.appendingPathComponent("info.txt"), atomically: true, encoding: .utf8)
        return folder
    }

    static func csv(_ capture: EchoDiagnosticsCapture) -> String {
        var lines = ["frame,suppression_db,highband_gain_db,paired_lag_ms,drift_ppm"]
        lines.reserveCapacity(capture.suppressionDB.count + 1)
        for i in capture.suppressionDB.indices {
            lines.append(String(
                format: "%d,%.2f,%.2f,%.2f,%.2f",
                i, capture.suppressionDB[i], capture.highBandGainDB[i], capture.pairedLagMs[i], capture.driftPPM[i],
            ))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// 48 kHz IEEE Float32 WAV（交错）。
    public static func encodeWAV(_ samples: [Float], channels: Int) -> Data {
        let sampleRate = UInt32(EchoDiagnosticsCapture.sampleRate)
        let dataBytes = UInt32(samples.count * MemoryLayout<Float>.size)
        var data = Data()
        data.reserveCapacity(Int(dataBytes) + 44)
        data.append(contentsOf: Array("RIFF".utf8))
        append(&data, UInt32(36) + dataBytes)
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        append(&data, UInt32(16))
        append(&data, UInt16(3)) // WAVE_FORMAT_IEEE_FLOAT
        append(&data, UInt16(channels))
        append(&data, sampleRate)
        append(&data, sampleRate * UInt32(channels * 4))
        append(&data, UInt16(channels * 4))
        append(&data, UInt16(32))
        data.append(contentsOf: Array("data".utf8))
        append(&data, dataBytes)
        samples.withUnsafeBufferPointer { data.append(UnsafeBufferPointer(start: $0.baseAddress, count: $0.count)) }
        return data
    }

    private static func append(_ data: inout Data, _ value: some FixedWidthInteger) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
}
