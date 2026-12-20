import AppKit
import SwiftUI

/// 「消除音响外放」卡片底部的诊断录音入口：录 20 秒真实场景样本，导出到「下载」文件夹供离线调参。
struct EchoDiagnosticsRow: View {
    let controller: MicrophoneController

    var body: some View {
        HStack(spacing: 8) {
            content
            Spacer()
        }
        .font(.caption)
    }

    @ViewBuilder
    private var content: some View {
        switch controller.echoDiagnostics.state {
        case .idle:
            idleButton
        case let .recording(progress):
            ProgressView(value: progress)
                .frame(width: 120)
            Text("正在录制诊断样本… 请保持外放，并说几句话")
                .foregroundStyle(.secondary)
        case let .saved(url):
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
            Text("已保存到「下载」")
                .foregroundStyle(.secondary)
            Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                .controlSize(.small)
            idleButton
        case let .failed(message):
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .foregroundStyle(.secondary)
            idleButton
        }
    }

    private var idleButton: some View {
        Button("录制诊断样本") { controller.startEchoDiagnostics() }
            .controlSize(.small)
            .help("录制 20 秒：麦克风原声、系统外放参考、消除后的声音和每 10 ms 的算法指标，保存到「下载」文件夹，用于针对你的房间和音箱进一步调优。")
    }
}
