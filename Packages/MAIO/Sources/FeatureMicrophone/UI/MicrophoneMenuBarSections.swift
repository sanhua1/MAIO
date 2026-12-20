import MAIOKit
import SwiftUI

/// 菜单栏面板的「回声」行：一行实时状态（参考 / 抑制量），开关在上面的「消外放」按钮。
/// 菜单里的视图尺寸在打开时就固定了，所以状态始终只占一行。
struct MenuBarEchoSection: View {
    let controller: MicrophoneController
    @Binding var value: MicrophoneSettings

    var body: some View {
        HStack(spacing: 6) {
            Text("回声").font(.caption).frame(width: 28, alignment: .leading)
            TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                statusLine
            }
            .font(.caption2)
            .lineLimit(1)
            Spacer(minLength: 0)
        }
        .frame(height: 16, alignment: .leading)
    }

    private var statusLine: Text {
        guard value.echoCancellationEnabled else {
            return Text("消除音响外放未开启").foregroundStyle(.tertiary)
        }
        if let err = controller.echoTapError {
            return Text(err).foregroundStyle(.orange)
        }
        let status = EchoStatusText.summary(controller: controller, snapshot: controller.probe.latestSnapshot())
        return Text(status.text).foregroundStyle(status.isWarning ? .orange : .secondary)
    }
}

/// 菜单栏面板的「降噪」行：强度滑块 + 一行状态（DeepFilterNet3）。
struct MenuBarDenoiseSection: View {
    let controller: MicrophoneController
    @Binding var value: MicrophoneSettings
    let save: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text("降噪").font(.caption).frame(width: 28, alignment: .leading)
                Slider(value: Binding(
                    get: { value.strength },
                    set: { value.strength = $0; save() },
                ), in: 0 ... 1)
                    .disabled(!value.denoiseEnabled)
            }
            .controlSize(.small)
            statusText
                .font(.caption2)
                .lineLimit(1)
                .frame(height: 16, alignment: .leading)
        }
    }

    private var statusText: Text {
        guard value.denoiseEnabled else { return Text("降噪已关闭（直通）").foregroundStyle(.tertiary) }
        guard controller.kernel.isDenoiseModelAvailable else {
            return Text("DeepFilterNet3 模型加载失败（直通）").foregroundStyle(.orange)
        }
        return Text("\(DenoisePreset.label(forStrength: value.strength)) · DeepFilterNet3").foregroundStyle(.secondary)
    }
}
