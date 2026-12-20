import MAIOKit

/// 麦克风模块对外暴露的命令定义与路由。
enum MicrophoneCommands {
    static let toggleEchoCancellation = CommandDescriptor(
        id: "microphone.toggleEchoCancellation",
        title: "切换消除音响外放",
        summary: "开启或关闭神经网络回声消除（消除麦克风录到的音箱声）",
    )

    static let toggleDenoise = CommandDescriptor(
        id: "microphone.toggleDenoise",
        title: "切换麦克风降噪",
        summary: "在降噪处理与原声直通之间切换",
    )

    static let toggleMute = CommandDescriptor(
        id: "microphone.toggleMute",
        title: "切换麦克风静音",
        summary: "一键静音或恢复「MAIO 麦克风」虚拟输出",
    )

    static let descriptors: [CommandDescriptor] = [
        toggleEchoCancellation,
        toggleDenoise,
        toggleMute,
    ]

    @MainActor
    static func register(in context: any FeatureContext, controller: MicrophoneController) {
        context.commands.register(toggleEchoCancellation) { [weak controller] _ in
            controller?.toggleEchoCancellation(showHUD: true)
        }
        context.commands.register(toggleDenoise) { [weak controller] _ in
            controller?.toggleDenoise(showHUD: true)
        }
        context.commands.register(toggleMute) { [weak controller] _ in
            controller?.toggleMute(showHUD: true)
        }
    }
}
