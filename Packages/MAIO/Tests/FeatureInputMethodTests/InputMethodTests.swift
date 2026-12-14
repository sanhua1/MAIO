@testable import FeatureInputMethod
import Foundation
import MAIOKit
import MAIOTesting
import os
import Testing

@MainActor
struct InputMethodFeatureTests {
    @Test func `manifest defaults to disabled and requires no permissions`() {
        let manifest = InputMethodFeature.manifest
        #expect(manifest.id == "inputMethod")
        #expect(manifest.displayName == "输入法固定")
        #expect(!manifest.enabledByDefault)
        #expect(manifest.requiredPermissions.isEmpty)
    }

    @Test func `default settings pin WeType input method`() {
        let defaults = InputMethodSettings.defaultValue
        #expect(defaults.pinnedInputSourceID == "com.tencent.inputmethod.wetype.pinyin")
        #expect(defaults.pinnedInputSourceName == "微信输入法")
    }

    @Test func `activate and deactivate lifecycle succeeds`() async throws {
        let context = FakeFeatureContext(featureID: "inputMethod")
        let feature = InputMethodFeature(context: context)
        try await feature.activate()
        #expect(feature.makeSettingsView() != nil)
        await feature.deactivate()
    }
}

struct InputSourceMatcherTests {
    private let abc = InputSourceInfo(
        id: "com.apple.keylayout.ABC",
        name: "ABC",
        bundleID: "com.apple.keyboardlayout.all",
        isKeyboardLayout: true,
    )
    private let scim = InputSourceInfo(
        id: "com.apple.inputmethod.SCIM.ITABC",
        name: "Pinyin – Simplified",
        bundleID: "com.apple.inputmethod.SCIM",
    )
    private let wetype = InputSourceInfo(
        id: "com.tencent.inputmethod.wetype.pinyin",
        name: "微信输入法",
        bundleID: "com.tencent.inputmethod.wetype",
    )

    @Test func `matches exact input source id`() {
        let resolved = InputSourceMatcher.resolve(pinnedID: wetype.id, among: [abc, scim, wetype])
        #expect(resolved == wetype)
    }

    @Test func `falls back by bundle id or name for default WeType`() {
        let variantByBundle = InputSourceInfo(
            id: "com.tencent.inputmethod.wetype.shuangpin",
            name: "WeType",
            bundleID: "com.tencent.inputmethod.wetype",
        )
        #expect(InputSourceMatcher
            .resolve(pinnedID: InputMethodSettings.defaultWeTypeID, among: [abc, variantByBundle]) == variantByBundle)

        let variantByName = InputSourceInfo(
            id: "custom.wetype.id",
            name: "微信输入法（双拼）",
            bundleID: "custom.bundle",
        )
        #expect(InputSourceMatcher
            .resolve(pinnedID: InputMethodSettings.defaultWeTypeID, among: [abc, variantByName]) == variantByName)
    }

    @Test func `returns nil when non-default target is absent`() {
        #expect(InputSourceMatcher.resolve(pinnedID: "com.example.missing", among: [abc, wetype]) == nil)
        #expect(InputSourceMatcher.resolve(pinnedID: "", among: [abc, wetype]) == nil)
    }
}

struct InputMethodGuardTests {
    private let wetype = InputSourceInfo(id: "com.tencent.inputmethod.wetype.pinyin", name: "微信输入法")

    @Test func `returns alreadyPinned when current matches target`() {
        var guardState = InputMethodGuard()
        let decision = guardState.evaluate(currentID: wetype.id, target: wetype, isSecureInput: false, now: 10)
        #expect(decision == .alreadyPinned)
    }

    @Test func `switches back immediately when drifted`() {
        var guardState = InputMethodGuard()
        let decision = guardState.evaluate(currentID: "com.apple.keylayout.ABC", target: wetype, isSecureInput: false, now: 10)
        #expect(decision == .switchTo(wetype))
    }

    @Test func `pauses during secure input and resumes afterward`() {
        var guardState = InputMethodGuard()
        let paused = guardState.evaluate(currentID: "com.apple.keylayout.ABC", target: wetype, isSecureInput: true, now: 10)
        #expect(paused == .secureInputActive)

        let resumed = guardState.evaluate(currentID: "com.apple.keylayout.ABC", target: wetype, isSecureInput: false, now: 11)
        #expect(resumed == .switchTo(wetype))
    }

    @Test func `throttles burst loop and recovers after backoff`() {
        var guardState = InputMethodGuard(burstWindow: 1.0, maxAttemptsInWindow: 3, backoffDuration: 0.5)
        for offset in 0 ..< 3 {
            let decision = guardState.evaluate(
                currentID: "com.apple.keylayout.ABC",
                target: wetype,
                isSecureInput: false,
                now: 10.0 + Double(offset) * 0.1,
            )
            #expect(decision == .switchTo(wetype))
        }
        let throttled = guardState.evaluate(currentID: "com.apple.keylayout.ABC", target: wetype, isSecureInput: false, now: 10.3)
        #expect(throttled == .throttled(retryAfter: 0.5))

        let recovered = guardState.evaluate(currentID: "com.apple.keylayout.ABC", target: wetype, isSecureInput: false, now: 11.5)
        #expect(recovered == .switchTo(wetype))
    }

    @Test func `backs off after consecutive selection failures`() {
        var guardState = InputMethodGuard(backoffDuration: 0.5, maxConsecutiveFailures: 2)
        guardState.recordSelectionResult(succeeded: false, now: 10.0)
        let first = guardState.evaluate(currentID: "com.apple.keylayout.ABC", target: wetype, isSecureInput: false, now: 10.1)
        #expect(first == .switchTo(wetype))

        guardState.recordSelectionResult(succeeded: false, now: 10.1)
        let backedOff = guardState.evaluate(currentID: "com.apple.keylayout.ABC", target: wetype, isSecureInput: false, now: 10.2)
        if case .throttled = backedOff {
            // expected
        } else {
            Issue.record("连续失败后应触发短暂退避，实际：\(backedOff)")
        }
    }
}

@MainActor
struct InputMethodControllerTests {
    private let abc = InputSourceInfo(id: "com.apple.keylayout.ABC", name: "ABC", isKeyboardLayout: true)
    private let scim = InputSourceInfo(id: "com.apple.inputmethod.SCIM.ITABC", name: "Pinyin – Simplified")
    private let wetype = InputSourceInfo(
        id: "com.tencent.inputmethod.wetype.pinyin",
        name: "微信输入法",
        bundleID: "com.tencent.inputmethod.wetype",
    )

    @Test func `restores pinned WeType on start and on manual switch`() {
        let backend = FakeBackend(sources: [abc, scim, wetype], currentID: abc.id)
        let watcher = FakeWatcher()
        let events = FakeSystemEvents()
        var now = 100.0
        let controller = InputMethodController(
            settings: .defaultValue,
            backend: backend,
            watcher: watcher,
            events: events,
            logger: Logger(subsystem: "app.maio.tests", category: "inputMethod"),
            clock: { now },
            pollInterval: nil,
            verifyDelays: [],
        )

        controller.start()
        #expect(backend.currentID == wetype.id)
        #expect(controller.restoreCount == 1)
        #expect(controller.status == .locked(wetype))

        // 模拟用户手动切换到 ABC
        now += 1
        backend.currentID = abc.id
        watcher.fireSelectedChanged()
        #expect(backend.currentID == wetype.id)
        #expect(controller.restoreCount == 2)

        // 模拟用户手动切换到系统简体拼音
        now += 1
        backend.currentID = scim.id
        watcher.fireSelectedChanged()
        #expect(backend.currentID == wetype.id)
        #expect(controller.restoreCount == 3)

        controller.stop()
        #expect(!watcher.isStarted)
    }

    @Test func `yields to secure input and restores when secure input ends`() {
        let backend = FakeBackend(sources: [abc, wetype], currentID: wetype.id)
        let watcher = FakeWatcher()
        let events = FakeSystemEvents()
        let controller = InputMethodController(
            settings: .defaultValue,
            backend: backend,
            watcher: watcher,
            events: events,
            logger: Logger(subsystem: "app.maio.tests", category: "inputMethod"),
            pollInterval: nil,
            verifyDelays: [],
        )

        controller.start()
        #expect(controller.restoreCount == 0)

        // 进入密码框，系统切到 ABC
        backend.secureInput = true
        backend.currentID = abc.id
        watcher.fireSelectedChanged()
        #expect(backend.currentID == abc.id)
        #expect(controller.status == .waitingSecureInput(wetype))

        // 离开密码框
        backend.secureInput = false
        controller.enforceNow()
        #expect(backend.currentID == wetype.id)
        #expect(controller.status == .locked(wetype))
        #expect(controller.restoreCount == 1)
        controller.stop()
    }

    @Test func `switches pinned target when settings change and reports unavailable target`() {
        let backend = FakeBackend(sources: [abc, wetype], currentID: wetype.id)
        let watcher = FakeWatcher()
        let events = FakeSystemEvents()
        let controller = InputMethodController(
            settings: .defaultValue,
            backend: backend,
            watcher: watcher,
            events: events,
            logger: Logger(subsystem: "app.maio.tests", category: "inputMethod"),
            pollInterval: nil,
            verifyDelays: [],
        )

        controller.start()
        #expect(backend.currentID == wetype.id)

        // 用户改为固定 ABC
        controller.apply(InputMethodSettings(pinnedInputSourceID: abc.id, pinnedInputSourceName: abc.name))
        #expect(backend.currentID == abc.id)
        #expect(controller.status == .locked(abc))

        // 手动切回微信输入法，应立刻切回 ABC
        backend.currentID = wetype.id
        watcher.fireSelectedChanged()
        #expect(backend.currentID == abc.id)

        // 模拟用户在系统设置里移除了 ABC
        backend.sources = [wetype]
        backend.currentID = wetype.id
        watcher.fireEnabledListChanged()
        #expect(controller.status == .targetUnavailable(configuredName: abc.name))
        #expect(backend.currentID == wetype.id)
        controller.stop()
    }

    @Test func `enforces when frontmost app changes`() async {
        let backend = FakeBackend(sources: [abc, wetype], currentID: wetype.id)
        let watcher = FakeWatcher()
        let events = FakeSystemEvents()
        let controller = InputMethodController(
            settings: .defaultValue,
            backend: backend,
            watcher: watcher,
            events: events,
            logger: Logger(subsystem: "app.maio.tests", category: "inputMethod"),
            pollInterval: nil,
            verifyDelays: [],
        )

        controller.start()
        // 等待监听 Task 启动
        await Task.yield()
        backend.currentID = abc.id
        events.setFrontmost("com.apple.Terminal")
        try? await Task.sleep(for: .milliseconds(30))
        #expect(backend.currentID == wetype.id)
        controller.stop()
    }
}

@MainActor
private final class FakeBackend: InputSourceBackend {
    var sources: [InputSourceInfo]
    var currentID: String?
    var secureInput = false
    var selectCalls: [String] = []

    init(sources: [InputSourceInfo], currentID: String?) {
        self.sources = sources
        self.currentID = currentID
    }

    func enabledInputSources() -> [InputSourceInfo] {
        sources
    }

    func currentInputSourceID() -> String? {
        currentID
    }

    func isSecureInputEnabled() -> Bool {
        secureInput
    }

    func selectInputSource(id: String) -> Bool {
        selectCalls.append(id)
        guard sources.contains(where: { $0.id == id }) else { return false }
        currentID = id
        return true
    }
}

@MainActor
private final class FakeWatcher: InputSourceWatching {
    private(set) var isStarted = false
    private var onSelected: (@MainActor () -> Void)?
    private var onEnabledList: (@MainActor () -> Void)?
    private var onWake: (@MainActor () -> Void)?

    func start(
        onSelectedChanged: @escaping @MainActor () -> Void,
        onEnabledListChanged: @escaping @MainActor () -> Void,
        onSystemWake: @escaping @MainActor () -> Void,
    ) {
        isStarted = true
        onSelected = onSelectedChanged
        onEnabledList = onEnabledListChanged
        onWake = onSystemWake
    }

    func stop() {
        isStarted = false
        onSelected = nil
        onEnabledList = nil
        onWake = nil
    }

    func fireSelectedChanged() {
        onSelected?()
    }

    func fireEnabledListChanged() {
        onEnabledList?()
    }
}
