import Foundation
import MAIOKit
import Observation
import os

/// 输入法固定主控制器：综合系统通知、前台 App 变化、唤醒事件与轻量兜底巡检，
/// 确保除安全密码输入外，输入法始终锁定在用户选定的目标上。
@MainActor
@Observable
final class InputMethodController {
    enum Status: Equatable {
        case idle
        case locked(InputSourceInfo)
        case waitingSecureInput(InputSourceInfo)
        case targetUnavailable(configuredName: String)
        case throttled(InputSourceInfo)
    }

    private(set) var availableSources: [InputSourceInfo] = []
    private(set) var currentSourceID: String?
    private(set) var status: Status = .idle
    private(set) var restoreCount = 0
    private(set) var lastRestoredAt: Date?

    @ObservationIgnored private var settings: InputMethodSettings
    @ObservationIgnored private let backend: any InputSourceBackend
    @ObservationIgnored private let watcher: any InputSourceWatching
    @ObservationIgnored private let events: any SystemEventService
    @ObservationIgnored private let logger: Logger
    @ObservationIgnored private let clock: () -> TimeInterval
    @ObservationIgnored private let pollInterval: Duration?
    @ObservationIgnored private let verifyDelays: [Duration]

    @ObservationIgnored private var guardState = InputMethodGuard()
    @ObservationIgnored private var isRunning = false
    @ObservationIgnored private var frontmostTask: Task<Void, Never>?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var verifyTask: Task<Void, Never>?
    @ObservationIgnored private var retryTask: Task<Void, Never>?

    init(
        settings: InputMethodSettings,
        backend: any InputSourceBackend = CarbonInputSourceBackend(),
        watcher: any InputSourceWatching = InputSourceWatcher(),
        events: any SystemEventService,
        logger: Logger,
        clock: @escaping () -> TimeInterval = { Date().timeIntervalSinceReferenceDate },
        pollInterval: Duration? = .milliseconds(500),
        verifyDelays: [Duration] = [.milliseconds(35), .milliseconds(180)],
    ) {
        self.settings = settings
        self.backend = backend
        self.watcher = watcher
        self.events = events
        self.logger = logger
        self.clock = clock
        self.pollInterval = pollInterval
        self.verifyDelays = verifyDelays
    }

    /// 当前激活输入法的友好名称（优先从已开启列表中查本地化名称）。
    var currentSourceName: String {
        guard let currentSourceID else { return "未知" }
        return availableSources.first { $0.id == currentSourceID }?.name ?? currentSourceID
    }

    /// 当前配置命中的已开启输入法（若系统未开启则为 nil）。
    var resolvedTarget: InputSourceInfo? {
        InputSourceMatcher.resolve(pinnedID: settings.pinnedInputSourceID, among: availableSources)
    }

    func start() {
        stop()
        isRunning = true
        guardState.reset()
        availableSources = backend.enabledInputSources()
        enforce(reason: "启动", scheduleVerify: true)

        watcher.start(
            onSelectedChanged: { [weak self] in
                self?.enforce(reason: "输入法切换", scheduleVerify: true)
            },
            onEnabledListChanged: { [weak self] in
                self?.handleEnabledListChanged()
            },
            onSystemWake: { [weak self] in
                self?.handleSystemWake()
            },
        )
        startFrontmostWatch()
        startPollingIfNeeded()
    }

    func stop() {
        isRunning = false
        watcher.stop()
        frontmostTask?.cancel()
        frontmostTask = nil
        pollTask?.cancel()
        pollTask = nil
        verifyTask?.cancel()
        verifyTask = nil
        retryTask?.cancel()
        retryTask = nil
        status = .idle
    }

    func apply(_ newSettings: InputMethodSettings) {
        settings = newSettings
        guardState.reset()
        guard isRunning else { return }
        availableSources = backend.enabledInputSources()
        enforce(reason: "修改配置", scheduleVerify: true)
    }

    func refreshSources() {
        availableSources = backend.enabledInputSources()
        guard isRunning else { return }
        guardState.reset()
        enforce(reason: "手动刷新", scheduleVerify: true)
    }

    func enforceNow() {
        guard isRunning else { return }
        guardState.reset()
        enforce(reason: "手动切回", scheduleVerify: true)
    }

    private func handleEnabledListChanged() {
        availableSources = backend.enabledInputSources()
        guardState.reset()
        enforce(reason: "输入法列表变更", scheduleVerify: true)
    }

    private func handleSystemWake() {
        availableSources = backend.enabledInputSources()
        guardState.reset()
        enforce(reason: "系统唤醒", scheduleVerify: true)
        scheduleFollowUp(after: .milliseconds(400), reason: "唤醒复核")
    }

    private func startFrontmostWatch() {
        let stream = events.frontmostApplicationChanges()
        frontmostTask = Task { [weak self] in
            for await _ in stream {
                guard let self, !Task.isCancelled else { break }
                enforce(reason: "切换应用", scheduleVerify: true)
                scheduleFollowUp(after: .milliseconds(120), reason: "切换应用复核")
            }
        }
    }

    private func startPollingIfNeeded() {
        guard let pollInterval else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: pollInterval)
                guard let self, !Task.isCancelled, isRunning else { break }
                enforce(reason: "定时巡检", scheduleVerify: false)
            }
        }
    }

    private func enforce(reason: String, scheduleVerify: Bool) {
        guard isRunning else { return }
        let currentID = backend.currentInputSourceID()
        let isSecure = backend.isSecureInputEnabled()
        currentSourceID = currentID

        let target = resolvedTarget
        let now = clock()
        let decision = guardState.evaluate(
            currentID: currentID,
            target: target,
            isSecureInput: isSecure,
            now: now,
        )
        handleDecision(decision, fromID: currentID, reason: reason, now: now, scheduleVerify: scheduleVerify)
    }

    private func handleDecision(
        _ decision: InputMethodGuard.Decision,
        fromID: String?,
        reason: String,
        now: TimeInterval,
        scheduleVerify: Bool,
    ) {
        switch decision {
        case .alreadyPinned:
            if let target = resolvedTarget {
                status = .locked(target)
            }
        case .targetUnavailable:
            let fallbackName = settings.pinnedInputSourceName.isEmpty
                ? settings.pinnedInputSourceID
                : settings.pinnedInputSourceName
            status = .targetUnavailable(configuredName: fallbackName)
        case .secureInputActive:
            if let target = resolvedTarget {
                status = .waitingSecureInput(target)
            }
        case let .throttled(retryAfter):
            if let target = resolvedTarget {
                status = .throttled(target)
            }
            scheduleRetry(after: retryAfter)
        case let .switchTo(target):
            performSwitch(to: target, fromID: fromID, reason: reason, now: now, scheduleVerify: scheduleVerify)
        }
    }

    private func performSwitch(
        to target: InputSourceInfo,
        fromID: String?,
        reason: String,
        now: TimeInterval,
        scheduleVerify: Bool,
    ) {
        let selected = backend.selectInputSource(id: target.id)
        let afterID = backend.currentInputSourceID()
        currentSourceID = afterID
        let succeeded = selected && afterID == target.id
        guardState.recordSelectionResult(succeeded: succeeded, now: now)

        if succeeded {
            restoreCount += 1
            lastRestoredAt = Date()
            status = .locked(target)
            let fromText = fromID ?? "未知"
            logger.info("已从 \(fromText, privacy: .public) 切回 \(target.name, privacy: .public)（\(reason, privacy: .public)）")
        } else {
            let afterText = afterID ?? "未知"
            logger
                .warning(
                    "切回 \(target.name, privacy: .public) 未立即生效（返回：\(selected)，当前：\(afterText, privacy: .public)，\(reason, privacy: .public)）",
                )
            status = .locked(target)
        }

        if scheduleVerify {
            scheduleVerification()
        }
    }

    private func scheduleVerification() {
        guard !verifyDelays.isEmpty else { return }
        verifyTask?.cancel()
        let delays = verifyDelays
        verifyTask = Task { [weak self] in
            var previous = Duration.zero
            for delay in delays {
                let delta = delay - previous
                previous = delay
                if delta > .zero {
                    try? await Task.sleep(for: delta)
                }
                guard let self, !Task.isCancelled, isRunning else { return }
                if backend.currentInputSourceID() != resolvedTarget?.id {
                    enforce(reason: "切回复核", scheduleVerify: false)
                }
            }
        }
    }

    private func scheduleFollowUp(after delay: Duration, reason: String) {
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled, isRunning else { return }
            if backend.currentInputSourceID() != resolvedTarget?.id {
                enforce(reason: reason, scheduleVerify: false)
            }
        }
    }

    private func scheduleRetry(after seconds: TimeInterval) {
        retryTask?.cancel()
        let millis = max(50, Int((seconds * 1000).rounded(.up)))
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(millis))
            guard let self, !Task.isCancelled, isRunning else { return }
            enforce(reason: "退避重试", scheduleVerify: false)
        }
    }
}
