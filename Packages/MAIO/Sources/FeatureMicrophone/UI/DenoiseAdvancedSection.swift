import SwiftUI

/// 降噪卡片里折叠的「高级参数」：低切高通滤波。
struct DenoiseAdvancedSection: View {
    @Binding var settings: MicrophoneSettings
    @State private var showAdvanced = false

    var body: some View {
        DisclosureGroup("高级参数", isExpanded: $showAdvanced) {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("低切高通滤波（去除桌面低频轰鸣 / 喷麦）", isOn: $settings.highPassEnabled)
                    .font(.caption)

                if settings.highPassEnabled {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text("高通截止频率").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Text("\(Int(settings.highPassFrequency)) Hz")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $settings.highPassFrequency, in: 40 ... 180)
                            .controlSize(.small)
                    }
                }

                HStack {
                    Spacer()
                    Button("恢复默认参数") {
                        let def = MicrophoneSettings.defaultValue
                        settings.strength = def.strength
                        settings.highPassEnabled = def.highPassEnabled
                        settings.highPassFrequency = def.highPassFrequency
                    }
                    .controlSize(.small)
                }
            }
            .padding(.top, 8)
        }
        .font(.subheadline)
    }
}
