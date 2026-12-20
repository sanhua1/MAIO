import SwiftUI

/// 效果链中的「智能降噪」卡片（后续 EQ / 压缩 / 混响沿用同款卡片风格纵向堆叠）。
/// DeepFilterNet3（ADR-0034）：单一强度滑块 + 5 秒 A/B 试听，高级参数默认折叠。
struct DenoiseEffectCard: View {
    @Binding var settings: MicrophoneSettings
    let controller: MicrophoneController

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerRow
            Divider()
            modelCaption
            strengthRow
            actionsRow
            if controller.auditionPlayer.hasRecording {
                auditionBar
            }
            DenoiseAdvancedSection(settings: $settings)
        }
        .padding(12)
        .background(.quaternary.opacity(0.32), in: .rect(cornerRadius: 10))
    }

    private var headerRow: some View {
        HStack {
            Label("智能降噪", systemImage: "waveform.and.mic")
                .font(.headline)
            Spacer()
            Toggle("", isOn: $settings.denoiseEnabled)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }

    @ViewBuilder
    private var modelCaption: some View {
        if controller.kernel.isDenoiseModelAvailable {
            Text("DeepFilterNet3 全频带神经网络降噪：人声饱满，风扇、电流、嗡嗡声和键盘声都能压掉（约 4% CPU，延迟约 40 ms）。")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            Text("DeepFilterNet3 模型加载失败，降噪暂不可用（原声直通）。请重新安装 MAIO。")
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }

    private var strengthRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("降噪强度")
                    .font(.subheadline)
                Spacer()
                Text(DenoisePreset.label(forStrength: settings.strength))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            Slider(value: $settings.strength, in: 0 ... 1)
                .disabled(!settings.denoiseEnabled)
            HStack {
                Text("轻柔").font(.caption2).foregroundStyle(.tertiary)
                Spacer()
                Text("均衡").font(.caption2).foregroundStyle(.tertiary)
                Spacer()
                Text("强力").font(.caption2).foregroundStyle(.tertiary)
                Spacer()
                Text("不限").font(.caption2).foregroundStyle(.tertiary)
            }
        }
    }

    private var actionsRow: some View {
        let snap = controller.probe.latestSnapshot()
        let noDevice = controller.activeDevice == nil
        return HStack(spacing: 8) {
            Button {
                controller.startAuditionRecording()
            } label: {
                Label("5 秒试听对比", systemImage: "ear.badge.waveform")
            }
            .disabled(noDevice || snap.isAuditionRecording)

            Spacer()
        }
    }

    private var auditionBar: some View {
        let player = controller.auditionPlayer
        return HStack(spacing: 10) {
            Button {
                player.togglePlayback()
            } label: {
                Image(systemName: player.isPlaying ? "stop.fill" : "play.fill")
                    .frame(width: 16)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)

            Picker("", selection: Binding(
                get: { player.activeTrack },
                set: { player.activeTrack = $0 },
            )) {
                ForEach(AuditionPlayer.Track.allCases) { track in
                    Text(track.displayName).tag(track)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(maxWidth: 190)

            Text("循环试听中，可实时切换对比")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button {
                player.clear()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.background.secondary, in: .rect(cornerRadius: 8))
    }
}
