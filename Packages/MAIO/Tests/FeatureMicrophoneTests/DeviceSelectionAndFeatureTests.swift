import FeatureMicrophone
import Foundation
import MAIOKit
import MAIOTesting
import Testing

struct DeviceSelectionAndFeatureTests {
    @Test
    func `DeviceSelectionRule 永远排除 MAIO 虚拟设备并优先物理默认麦`() {
        let devices = [
            AudioInputDevice(
                uid: AudioConstants.micDeviceUID,
                name: "MAIO 麦克风",
                channelCount: 2,
                sampleRate: 48000,
                isDefaultInput: true,
                isVirtualLoopback: true,
            ),
            AudioInputDevice(
                uid: AudioConstants.bridgeDeviceUID,
                name: "MAIO Audio Bridge",
                channelCount: 2,
                sampleRate: 48000,
                isVirtualLoopback: true,
            ),
            AudioInputDevice(
                uid: "virtual-bh",
                name: "BlackHole 2ch",
                channelCount: 2,
                sampleRate: 48000,
                isVirtualLoopback: true,
            ),
            AudioInputDevice(
                uid: "usb-razer",
                name: "Razer Seiren Mini",
                channelCount: 1,
                sampleRate: 48000,
                isDefaultInput: false,
                isVirtualLoopback: false,
            ),
        ]

        let eligible = DeviceSelectionRule.eligibleInputs(from: devices)
        #expect(eligible.map(\.uid) == ["virtual-bh", "usb-razer"])

        // 自动模式（系统默认被设为 MAIO 虚拟麦时）自动避开虚拟设备，选到物理麦
        let autoPicked = DeviceSelectionRule.resolveTarget(preferredUID: "", available: devices)
        #expect(autoPicked?.uid == "usb-razer")

        // 指定 UID 不在线时返回 nil，不悄悄切错设备
        let missing = DeviceSelectionRule.resolveTarget(preferredUID: "unplugged-mic", available: devices)
        #expect(missing == nil)
    }

    @Test
    func `DenoisePreset 强度越大，原始信号混入越少（压得越多），拉满不限`() {
        let gentle = DenoisePreset.dryMix(forStrength: DenoisePreset.gentleStrength)
        let balanced = DenoisePreset.dryMix(forStrength: DenoisePreset.balancedStrength)
        let strong = DenoisePreset.dryMix(forStrength: DenoisePreset.strongStrength)
        #expect(gentle > balanced && balanced > strong && strong > 0)
        #expect(DenoisePreset.dryMix(forStrength: 1) == 0)
    }

    @MainActor
    @Test
    func `MicrophoneFeature 激活后响应降噪与静音命令并弹出 HUD`() async throws {
        let context = FakeFeatureContext(featureID: "microphone")
        let feature = MicrophoneFeature(context: context)

        try await feature.activate()
        defer { Task { await feature.deactivate() } }

        #expect(context.settings.load(MicrophoneSettings.self).denoiseEnabled == true)
        #expect(context.settings.load(MicrophoneSettings.self).isMuted == false)

        try await context.commands.perform("microphone.toggleDenoise")
        #expect(context.settings.load(MicrophoneSettings.self).denoiseEnabled == false)
        #expect(context.fakeOverlay.messages.last == "麦克风已切换为直通")

        try await context.commands.perform("microphone.toggleMute")
        #expect(context.settings.load(MicrophoneSettings.self).isMuted == true)
        #expect(context.fakeOverlay.messages.last == "MAIO 麦克风已静音")

        await feature.deactivate()
    }
}
