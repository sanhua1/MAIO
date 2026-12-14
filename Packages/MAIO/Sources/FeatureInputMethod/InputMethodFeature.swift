import MAIOKit
import SwiftUI

/// 输入法固定：读取系统当前开启的输入法，选择一个固定；发生任何切换（含手动切换）时立即切回。
@MainActor
public final class InputMethodFeature: Feature {
    public static let manifest = FeatureManifest(
        id: "inputMethod",
        displayName: "输入法固定",
        symbol: "globe",
        summary: """
        选择系统当前开启的某个输入法进行固定（默认配置为微信输入法）：
        • 无论是手动切换、切换应用还是系统自动切换，都会立即切回已固定的输入法
        • 进入密码输入框时自动避让，离开后自动恢复
        """,
        requiredPermissions: [],
        commands: [],
        defaultBindings: [],
        enabledByDefault: false,
    )

    private let context: any FeatureContext
    private var controller: InputMethodController?
    private var settingsTask: Task<Void, Never>?

    public init(context: any FeatureContext) {
        self.context = context
    }

    public func activate() async throws {
        let controller = InputMethodController(
            settings: context.settings.load(InputMethodSettings.self),
            events: context.events,
            logger: context.logger,
        )
        controller.start()
        self.controller = controller

        let changes = context.settings.changes(InputMethodSettings.self)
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
        AnyView(InputMethodSettingsView(settings: context.settings, controller: controller))
    }
}
