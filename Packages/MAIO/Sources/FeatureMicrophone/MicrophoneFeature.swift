import MAIOKit
import SwiftUI

/// 麦克风（docs/specs/M10-microphone.md，ADR-0029）：
/// 将任意物理麦克风经原生 DSP 实时降噪后输出到内置虚拟麦克风「MAIO 麦克风」，
/// 并为后续 EQ、压缩、混响等效果预留可扩展处理链。
@MainActor
public final class MicrophoneFeature: Feature {
    public static let manifest = FeatureManifest(
        id: "microphone",
        displayName: "麦克风",
        symbol: "waveform.and.mic",
        summary: """
        把任意真实麦克风接入 MAIO 实时降噪，向系统输出干净的「MAIO 麦克风」：
        • 内置虚拟麦克风驱动，不依赖第三方软件，不污染系统扬声器列表
        • DeepFilterNet3 神经网络降噪：去掉风扇、电流、嗡嗡声和键盘声，人声依旧饱满
        • 实时双轨频谱可视化与 5 秒 A/B 试听对比，菜单栏可一键降噪或静音
        """,
        requiredPermissions: [.microphone],
        commands: MicrophoneCommands.descriptors,
        defaultBindings: [],
        enabledByDefault: false,
    )

    private let context: any FeatureContext
    private var controller: MicrophoneController?
    private var settingsTask: Task<Void, Never>?

    public init(context: any FeatureContext) {
        self.context = context
    }

    public func activate() async throws {
        let controller = MicrophoneController(context: context)
        MicrophoneCommands.register(in: context, controller: controller)
        controller.start()
        self.controller = controller

        let changes = context.settings.changes(MicrophoneSettings.self)
        settingsTask = Task { [weak self] in
            for await settings in changes {
                self?.controller?.apply(settings)
            }
        }
    }

    public func deactivate() async {
        settingsTask?.cancel()
        settingsTask = nil
        controller?.stop()
        controller = nil
    }

    public func makeSettingsView() -> AnyView? {
        guard let controller else { return nil }
        return AnyView(MicrophoneSettingsView(settings: context.settings, controller: controller))
    }

    public func makeMenuBarView() -> AnyView? {
        guard let controller, controller.driverStatus.isReady else { return nil }
        return AnyView(MicrophoneMenuBarView(settings: context.settings, controller: controller))
    }
}
