import MAIOKit
import MAIOUI
import SwiftUI

/// 麦克风主设置页（嵌入统一设置窗口的 Section("设置") 中）。
struct MicrophoneSettingsView: View {
    let settings: any SettingsService
    let controller: MicrophoneController
    @State private var value: MicrophoneSettings

    init(settings: any SettingsService, controller: MicrophoneController) {
        self.settings = settings
        self.controller = controller
        _value = State(initialValue: settings.load(MicrophoneSettings.self))
    }

    var body: some View {
        Group {
            if !controller.driverStatus.isReady {
                DriverSetupBanner(
                    status: controller.driverStatus,
                    isBusy: controller.isPerformingDriverOp,
                    onInstall: { controller.installOrUpdateDriver() },
                    onRefresh: { controller.refreshAll() },
                )
            }

            signalFlowBar

            SpectrumVisualizerView(
                probe: controller.probe,
                denoiseEnabled: value.denoiseEnabled,
                isMuted: value.isMuted,
                isRunning: isEngineRunning,
            )

            EchoCancellationCard(settings: $value, controller: controller)

            DenoiseEffectCard(settings: $value, controller: controller)

            if let notice = controller.lastNotice {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(Color.accentColor)
                    Text(notice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if controller.driverStatus.isReady {
                driverMaintenanceRow
            }
        }
        .onChange(of: value) { _, newValue in
            settings.save(newValue)
        }
        .task {
            for await updated in settings.changes(MicrophoneSettings.self) where updated != value {
                value = updated
            }
        }
    }

    private var signalFlowBar: some View {
        HStack(spacing: 10) {
            Picker("上游麦克风", selection: inputDeviceBinding) {
                Text("自动（系统默认真实麦克风）").tag("")
                if !value.inputDeviceUID.isEmpty,
                   !controller.availableInputs.contains(where: { $0.uid == value.inputDeviceUID }) {
                    let offlineName = value.inputDeviceName.isEmpty ? value.inputDeviceUID : value.inputDeviceName
                    Text("\(offlineName)（已断开）").tag(value.inputDeviceUID)
                }
                ForEach(controller.availableInputs) { device in
                    Text(device.name).tag(device.uid)
                }
            }
            .labelsHidden()

            Image(systemName: "arrow.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(isEngineRunning && !value.isMuted ? Color.accentColor : .secondary)

            outputStatusPill

            Button {
                value.isMuted.toggle()
            } label: {
                Image(systemName: value.isMuted ? "mic.slash.fill" : "mic.fill")
                    .foregroundStyle(value.isMuted ? .red : .primary)
            }
            .buttonStyle(.bordered)
            .help(value.isMuted ? "取消虚拟麦克风静音" : "一键静音虚拟麦克风")
        }
    }

    private var outputStatusPill: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusDotColor)
                .frame(width: 7, height: 7)
            Text("MAIO 麦克风")
                .font(.caption.weight(.medium))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.quaternary.opacity(0.6), in: .capsule)
        .help(statusTooltip)
    }

    private var driverMaintenanceRow: some View {
        HStack(spacing: 8) {
            if case let .ready(version) = controller.driverStatus {
                StatusBadge("内置驱动 v\(version) · 正常", tone: .positive)
            }
            Spacer()
            Button("重新安装") { controller.installOrUpdateDriver() }
                .controlSize(.small)
                .disabled(controller.isPerformingDriverOp)
            Button("卸载驱动", role: .destructive) { controller.uninstallDriver() }
                .controlSize(.small)
                .disabled(controller.isPerformingDriverOp)
        }
    }

    private var inputDeviceBinding: Binding<String> {
        Binding(
            get: { value.inputDeviceUID },
            set: { newUID in
                value.inputDeviceUID = newUID
                value.inputDeviceName = controller.availableInputs.first { $0.uid == newUID }?.name ?? ""
            },
        )
    }

    private var isEngineRunning: Bool {
        if case .running = controller.engineStatus {
            return true
        }
        return false
    }

    private var statusDotColor: Color {
        switch controller.engineStatus {
        case .running: value.isMuted ? .red : .green
        case .waitingForDevice, .driverRequired: .orange
        case .failed: .red
        case .idle: .secondary
        }
    }

    private var statusTooltip: String {
        switch controller.engineStatus {
        case let .running(name):
            "正在处理「\(name)」→ 在会议或录音软件中将麦克风设为「MAIO 麦克风」"
        case let .waitingForDevice(name):
            "等待「\(name)」重新连接"
        case .driverRequired:
            "请先安装内置虚拟麦克风驱动"
        case let .failed(message):
            message
        case .idle:
            "未运行"
        }
    }
}
