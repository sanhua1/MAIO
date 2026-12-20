import Foundation
import MAIOKit
import Observation
import os

/// 麦克风功能主控制器：协调驱动状态、物理麦热插拔、实时音频引擎与 5 秒 A/B 试听。
@MainActor
@Observable
public final class MicrophoneController {
    public enum EngineStatus: Equatable, Sendable {
        case idle
        case driverRequired
        case waitingForDevice(name: String)
        case running(deviceName: String)
        case failed(String)
    }

    public private(set) var driverStatus: DriverStatus = .notInstalled
    public private(set) var engineStatus: EngineStatus = .idle
    public private(set) var availableInputs: [AudioInputDevice] = []
    public private(set) var activeDevice: AudioInputDevice?
    public private(set) var isPerformingDriverOp = false
    public private(set) var echoTapError: String?
    public internal(set) var lastNotice: String?

    public let auditionPlayer = AuditionPlayer()
    public let echoDiagnostics: EchoDiagnosticsSession
    public var probe: SpectrumProbe {
        kernel.probe
    }

    let settingsService: any SettingsService
    let overlay: any OverlayService
    let logger: Logger
    let catalog: AudioDeviceCatalog
    private let driverManager: DriverManager
    let kernel: AudioProcessingKernel
    private let ioEngine: AudioIOEngine

    private(set) var currentSettings: MicrophoneSettings
    private var activeInputUID: String?
    private var activeEchoOutputUID: String?
    private var isStarted = false

    public init(context: any FeatureContext) {
        settingsService = context.settings
        overlay = context.overlay
        logger = context.logger
        catalog = AudioDeviceCatalog()
        driverManager = DriverManager(catalog: catalog, logger: context.logger)
        let loaded = context.settings.load(MicrophoneSettings.self)
        currentSettings = loaded
        kernel = AudioProcessingKernel(config: AudioKernelConfig(from: loaded))
        ioEngine = AudioIOEngine(kernel: kernel, catalog: catalog, logger: context.logger)
        echoDiagnostics = EchoDiagnosticsSession(recorder: kernel.echoDiagnostics, logger: context.logger)
    }

    public func start() {
        guard !isStarted else { return }
        isStarted = true
        catalog.startListening { [weak self] in
            Task { @MainActor [weak self] in
                self?.reconcileDevicesAndEngine()
            }
        }
        reconcileDevicesAndEngine()
    }

    public func stop() {
        guard isStarted else { return }
        isStarted = false
        catalog.stopListening()
        probe.cancelAuditionRecording()
        auditionPlayer.stop()
        echoDiagnostics.cancel()
        ioEngine.stop()
        activeInputUID = nil
        activeDevice = nil
        engineStatus = .idle
    }

    public func apply(_ settings: MicrophoneSettings) {
        let deviceChanged = settings.inputDeviceUID != currentSettings.inputDeviceUID
        let aecChanged = settings.echoCancellationEnabled != currentSettings.echoCancellationEnabled
        currentSettings = settings
        kernel.updateConfig(AudioKernelConfig(from: settings))
        if deviceChanged {
            reconcileDevicesAndEngine()
        } else if aecChanged {
            syncEchoTap()
        }
        if !settings.echoCancellationEnabled {
            echoDiagnostics.cancel()
        }
    }

    public func retryEchoTap() {
        syncEchoTap()
    }

    public func refreshAll() {
        reconcileDevicesAndEngine()
    }
}

public extension MicrophoneController {
    func installOrUpdateDriver() {
        guard !isPerformingDriverOp else { return }
        isPerformingDriverOp = true
        lastNotice = nil
        Task { [weak self] in
            guard let self else { return }
            defer { isPerformingDriverOp = false }
            do {
                ioEngine.stop()
                activeInputUID = nil
                try await driverManager.installOrUpdate()
                reconcileDevicesAndEngine()
                if driverStatus.isReady {
                    lastNotice = "已安装「MAIO 麦克风」，可在会议或录音软件中直接选用。"
                }
            } catch {
                lastNotice = error.localizedDescription
            }
        }
    }

    func uninstallDriver() {
        guard !isPerformingDriverOp else { return }
        isPerformingDriverOp = true
        lastNotice = nil
        Task { [weak self] in
            guard let self else { return }
            defer { isPerformingDriverOp = false }
            do {
                ioEngine.stop()
                activeInputUID = nil
                try await driverManager.uninstall()
                reconcileDevicesAndEngine()
                lastNotice = "已卸载 MAIO 虚拟麦克风驱动。"
            } catch {
                lastNotice = error.localizedDescription
            }
        }
    }

    func toggleEchoCancellation(showHUD: Bool = false) {
        var next = currentSettings
        next.echoCancellationEnabled.toggle()
        settingsService.save(next)
        if showHUD {
            let msg = next.echoCancellationEnabled ? "已开启音响回声消除" : "已关闭音响回声消除"
            let sym = next.echoCancellationEnabled ? "hifispeaker.2.fill" : "hifispeaker.2"
            overlay.showHUD(msg, symbol: sym)
        }
    }

    func toggleDenoise(showHUD: Bool = false) {
        var next = currentSettings
        next.denoiseEnabled.toggle()
        settingsService.save(next)
        if showHUD {
            let msg = next.denoiseEnabled ? "麦克风降噪已开启" : "麦克风已切换为直通"
            let sym = next.denoiseEnabled ? "waveform.and.mic" : "mic"
            overlay.showHUD(msg, symbol: sym)
        }
    }

    func toggleMute(showHUD: Bool = false) {
        var next = currentSettings
        next.isMuted.toggle()
        settingsService.save(next)
        if showHUD {
            let msg = next.isMuted ? "MAIO 麦克风已静音" : "MAIO 麦克风已取消静音"
            let sym = next.isMuted ? "mic.slash.fill" : "mic.fill"
            overlay.showHUD(msg, symbol: sym)
        }
    }

    func startAuditionRecording() {
        guard activeDevice != nil else { return }
        auditionPlayer.stop()
        probe.startAuditionRecording(durationSeconds: 5.0) { [weak self] pair in
            Task { @MainActor [weak self] in
                self?.auditionPlayer.load(pair)
                self?.auditionPlayer.play()
            }
        }
    }
}

private extension MicrophoneController {
    func reconcileDevicesAndEngine() {
        driverStatus = driverManager.currentStatus()
        let allInputs = catalog.inputDevices()
        availableInputs = DeviceSelectionRule.eligibleInputs(from: allInputs)

        guard driverStatus.isReady else {
            ioEngine.stop()
            activeInputUID = nil
            activeDevice = nil
            engineStatus = .driverRequired
            return
        }

        guard let target = DeviceSelectionRule.resolveTarget(
            preferredUID: currentSettings.inputDeviceUID,
            available: allInputs,
        ) else {
            ioEngine.stop()
            activeInputUID = nil
            activeDevice = nil
            let waitName = currentSettings.inputDeviceName.isEmpty ? "物理麦克风" : currentSettings.inputDeviceName
            engineStatus = .waitingForDevice(name: waitName)
            return
        }

        activeDevice = target

        guard activeInputUID != target.uid else {
            engineStatus = .running(deviceName: target.name)
            if currentSettings.echoCancellationEnabled,
               catalog.defaultOutputDeviceUID() != activeEchoOutputUID {
                syncEchoTap()
            }
            return
        }

        do {
            try ioEngine.start(inputDeviceUID: target.uid)
            activeInputUID = target.uid
            engineStatus = .running(deviceName: target.name)
            syncEchoTap()
        } catch {
            activeInputUID = nil
            engineStatus = .failed(error.localizedDescription)
            logger.error("音频引擎启动失败：\(error.localizedDescription)")
        }
    }

    func syncEchoTap() {
        guard activeInputUID != nil else {
            activeEchoOutputUID = nil
            echoTapError = nil
            return
        }
        do {
            try ioEngine.setReferenceTapEnabled(currentSettings.echoCancellationEnabled)
            activeEchoOutputUID = currentSettings.echoCancellationEnabled ? catalog.defaultOutputDeviceUID() : nil
            echoTapError = nil
        } catch {
            activeEchoOutputUID = nil
            echoTapError = error.localizedDescription
            logger.error("音响回声消除参考流启动失败：\(error.localizedDescription)")
        }
    }
}
