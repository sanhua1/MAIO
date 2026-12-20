import AppKit
import SwiftUI

/// 效果链第一级卡片：「消除音响外放」（LocalVQE v1.4-AEC + CoreAudio Process Tap，ADR-0033）。
/// 极简：总开关 + 实时外放参考与抑制状态 + 诊断录音。
struct EchoCancellationCard: View {
    @Binding var settings: MicrophoneSettings
    let controller: MicrophoneController

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerRow
            if settings.echoCancellationEnabled {
                Divider()
                statusRow
                EchoDiagnosticsRow(controller: controller)
            } else {
                Text("外放音响播放语音、音乐或游戏时，实时捕获系统音频，用神经网络消除麦克风录到的音响声音（只去回声，人声和房间声保留；不影响外放音质）。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.32), in: .rect(cornerRadius: 10))
    }

    private var headerRow: some View {
        HStack {
            Label("消除音响外放", systemImage: "hifispeaker.and.homepodmini")
                .font(.headline)
            Spacer()
            Toggle("", isOn: $settings.echoCancellationEnabled)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }

    @ViewBuilder
    private var statusRow: some View {
        if let err = controller.echoTapError {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("打开系统设置") { openAudioCaptureSettings() }
                    .controlSize(.small)
                Button("重试") { controller.retryEchoTap() }
                    .controlSize(.small)
            }
        } else {
            TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                let snap = controller.probe.latestSnapshot()
                let status = EchoStatusText.summary(controller: controller, snapshot: snap)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(status.hasReference ? Color.green : Color.secondary.opacity(0.45))
                            .frame(width: 6, height: 6)
                        Text(status.text)
                            .font(.caption)
                            .foregroundStyle(status.isWarning ? .orange : .secondary)
                            .monospacedDigit()
                        Spacer()
                    }
                    if let loop = snap.echoLoopbackMs {
                        Label(
                            String(format: "检测到你的声音被实时放回音箱（约 %.0f ms，例如录音软件的输入监听），已自动从参考中剔除以保留人声；建议关闭监听或戴耳机", loop),
                            systemImage: "arrow.triangle.2.circlepath",
                        )
                        .font(.caption2)
                        .foregroundStyle(.orange)
                    }
                    if case .running = controller.engineStatus, !snap.echoReferenceStalled {
                        Text(EchoStatusText.detail(snap))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .monospacedDigit()
                            .help(
                                "参考落后量：系统外放参考相对麦克风的时间差，参考必须不晚于音箱声传到麦克风。安全延迟：参考可能晚于回声时，自动把麦克风延后这么多（只增不减，换输出设备时重来）。时钟漂移：两颗晶振的速度差，已自动补偿。8 kHz 以上同步压制：神经网络只处理 0～8 kHz，更高频按它压掉的比例同步压低。",
                            )
                    }
                }
            }
        }
    }

    private func openAudioCaptureSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture") {
            NSWorkspace.shared.open(url)
        }
    }
}
