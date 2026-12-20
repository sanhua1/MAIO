import Foundation

public extension MicrophoneController {
    /// 录制 20 秒回声诊断样本（ADR-0033），保存到「下载」文件夹，用于在用户真实房间离线复现与调参。
    func startEchoDiagnostics() {
        guard currentSettings.echoCancellationEnabled, case .running = engineStatus else { return }
        let snap = probe.latestSnapshot()
        let lag = snap.echoReferenceLagMs.map { String(format: "%.1f ms", $0) } ?? "未测出"
        let lines = [
            "MAIO 回声消除诊断录音（LocalVQE v1.4-AEC）",
            "时间：\(Date().formatted(date: .numeric, time: .standard))",
            "麦克风：\(activeDevice?.name ?? "未知")（\(activeDevice?.uid ?? "-")）",
            "输出设备 UID：\(catalog.defaultOutputDeviceUID() ?? "未知")",
            "降噪：\(currentSettings.denoiseEnabled ? "开" : "关")，高通：\(currentSettings.highPassEnabled ? "开" : "关")",
            "开始时：参考落后 \(lag)，采集安全延迟 \(String(format: "%.0f", snap.echoCaptureDelayMs)) ms，"
                + "时钟漂移 \(String(format: "%.1f", snap.echoDriftPPM)) ppm",
            "",
            "文件：mic.wav（回声消除前）、reference.wav（与 mic 逐样本配对的系统外放参考，单声道）、",
            "aec.wav（回声消除后、降噪前，比 mic 晚 18 ms）、frames.csv（每 16 ms 的指标）。",
            "录制时请让音箱正常外放，中途自己说几句话（双讲）。",
        ]
        echoDiagnostics.start(info: lines.joined(separator: "\n") + "\n")
    }
}
