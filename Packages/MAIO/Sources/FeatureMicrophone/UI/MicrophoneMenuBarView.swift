import MAIOKit
import SwiftUI

/// 菜单栏菜单里的紧凑麦克风面板（ADR-0028）：状态、迷你电平、开关按钮，
/// 以及回声消除状态、降噪强度（docs/specs/M10-aec-calibration.md 需求 2）。
/// 采样由控制器执行，菜单关掉也不会中断，下次打开显示当前进度或结果，完成时弹 HUD。
struct MicrophoneMenuBarView: View {
    let settings: any SettingsService
    let controller: MicrophoneController
    @State private var value: MicrophoneSettings

    init(settings: any SettingsService, controller: MicrophoneController) {
        self.settings = settings
        self.controller = controller
        _value = State(initialValue: settings.load(MicrophoneSettings.self))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: value.isMuted ? "mic.slash.fill" : "waveform.and.mic")
                    .foregroundStyle(value.isMuted ? .red : (value.denoiseEnabled ? Color.accentColor : .secondary))
                    .frame(width: 16)

                VStack(alignment: .leading, spacing: 1) {
                    Text("MAIO 麦克风")
                        .font(.system(size: 13, weight: .semibold))
                    Text(sourceSubtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                miniLevelMeter
            }

            HStack(spacing: 6) {
                Button {
                    controller.toggleEchoCancellation()
                    value = settings.load(MicrophoneSettings.self)
                } label: {
                    Label("消外放", systemImage: "hifispeaker.2")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(MenuToggleChipStyle(isOn: value.echoCancellationEnabled))

                Button {
                    controller.toggleDenoise()
                    value = settings.load(MicrophoneSettings.self)
                } label: {
                    Label(
                        value.denoiseEnabled ? "降噪中" : "直通",
                        systemImage: value.denoiseEnabled ? "sparkles" : "arrow.right",
                    )
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(MenuToggleChipStyle(isOn: value.denoiseEnabled))

                Button {
                    controller.toggleMute()
                    value = settings.load(MicrophoneSettings.self)
                } label: {
                    Label(
                        value.isMuted ? "已静音" : "静音",
                        systemImage: value.isMuted ? "mic.slash.fill" : "mic.fill",
                    )
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(MenuToggleChipStyle(isOn: value.isMuted, onColor: .red))
            }

            MenuBarEchoSection(controller: controller, value: $value)
            MenuBarDenoiseSection(controller: controller, value: $value, save: save)
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 6)
        .onAppear {
            value = settings.load(MicrophoneSettings.self)
            controller.probe.beginObserving()
        }
        .onDisappear {
            controller.probe.endObserving()
        }
    }

    private func save() {
        settings.save(value)
    }

    private var miniLevelMeter: some View {
        TimelineView(.periodic(from: .now, by: 1.0 / 15.0)) { _ in
            let db = controller.probe.latestSnapshot().processedDBFS
            let level = value.isMuted ? 0 : SpectrumBands.normalizeDB(db)
            HStack(spacing: 2) {
                ForEach(0 ..< 5, id: \.self) { index in
                    let threshold = Float(index + 1) / 5.5
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(level >= threshold ? Color.accentColor : Color.secondary.opacity(0.25))
                        .frame(width: 3, height: CGFloat(5 + index * 2))
                }
            }
            .frame(height: 14, alignment: .bottom)
        }
    }

    private var sourceSubtitle: String {
        switch controller.engineStatus {
        case let .running(name):
            value.isMuted ? "\(name) · 已静音" : name
        case let .waitingForDevice(name):
            "等待「\(name)」连接…"
        case .driverRequired:
            "驱动未安装"
        case .failed:
            "音频引擎异常"
        case .idle:
            "待机"
        }
    }
}
