import CoreGraphics
import Foundation
@testable import MAIOCore
import MAIOKit
import Testing

/// 远程桌面 App 在前台时让出快捷键和按键过滤器（ADR-0027）
struct RemoteDesktopRoutingTests {
    private let remote = "com.netease.uuremote"

    private func key(_ chord: String, _ kind: KeyEvent.Kind = .down, isRepeat: Bool = false) -> KeyEvent {
        let parsed = KeyChord(string: chord)!
        return KeyEvent(kind: kind, keyCode: parsed.keyCode, modifiers: parsed.modifiers, isRepeat: isRepeat)
    }

    private func router(frontmost: String?) throws -> KeyboardRouter {
        var router = KeyboardRouter()
        let binding = try CommandBinding(
            id: "b",
            trigger: .hotkey(#require(KeyChord(string: "opt+tab"))),
            command: "system.openApp",
        )
        router.table = HotkeyTable(bindings: [binding]) { _ in true }
        router.filters = [KeyFilterEntry(token: FilterToken(rawValue: 1), filter: SwallowFilter())]
        router.passthroughApps = [remote]
        router.repeatFixApps = [remote]
        router.frontmost = frontmost
        return router
    }

    @Test func `remote desktop in front gets every key`() throws {
        var router = try router(frontmost: remote)
        #expect(router.route(key("opt+tab")) == .pass)
        #expect(router.route(key("opt+tab", .up)) == .pass)
        #expect(router.route(key("x")) == .pass)
    }

    @Test func `other apps still use bindings and filters`() throws {
        var router = try router(frontmost: "com.apple.Safari")
        #expect(router.route(key("x")) == .swallow)
        guard case .fire = router.route(key("opt+tab")).effect else {
            Issue.record("⌥Tab 应该触发绑定")
            return
        }
    }

    @Test func `key swallowed before switching still swallows its key up`() throws {
        var router = try router(frontmost: "com.apple.Safari")
        #expect(router.route(key("x")) == .swallow)
        router.frontmost = remote
        #expect(router.route(key("x", .up)) == .swallow)
    }

    /// UU 远程丢掉所有长按重复（ADR-0036）
    @Test func `held key repeats as new presses in UU`() throws {
        var router = try router(frontmost: remote)
        #expect(router.route(key("delete")) == .pass)
        #expect(router.route(key("delete", isRepeat: true)) == .init(consume: true, effect: .repostAsNewPress))
        #expect(router.route(key("delete", isRepeat: true)) == .init(consume: true, effect: .repostAsNewPress))
        #expect(router.route(key("delete", .up)) == .pass)
        #expect(router.route(key("delete", isRepeat: true)) == .pass)
    }

    @Test func `key held before entering UU keeps its repeat flag`() throws {
        var router = try router(frontmost: "com.apple.Safari")
        #expect(router.route(key("delete")) == .pass)
        router.frontmost = remote
        #expect(router.route(key("delete", isRepeat: true)) == .pass)
    }

    @Test func `other remote apps keep the repeat flag`() throws {
        var router = try router(frontmost: "com.apple.ScreenSharing")
        router.passthroughApps.insert("com.apple.ScreenSharing")
        #expect(router.route(key("delete")) == .pass)
        #expect(router.route(key("delete", isRepeat: true)) == .pass)
    }

    @Test func `sessions keep their keys`() throws {
        var router = try router(frontmost: remote)
        router.hasSession = true
        #expect(router.route(key("tab")) == .init(consume: true, effect: .toSession(key("tab"))))
    }
}

/// 吞掉 x
private struct SwallowFilter: RealtimeKeyFilter {
    func process(_ event: KeyEvent, _: RealtimeEnvironment) -> KeyFilterDecision {
        event.keyCode == KeyChord(string: "x")?.keyCode ? .consume : .pass
    }
}

@MainActor
struct RemoteDesktopModeTests {
    private func makeConfig() -> ConfigStore {
        ConfigStore(root: FileManager.default.temporaryDirectory.appending(path: "maio-rd-\(UUID().uuidString)"))
    }

    @Test func `defaults on with UU remote`() {
        let mode = RemoteDesktopMode(config: makeConfig(), input: InputEngine { _ in })
        #expect(mode.settings.enabled)
        #expect(mode.settings.bundleIDs.contains("com.netease.uuremote"))
    }

    @Test func `tracks front app and persists changes`() {
        let config = makeConfig()
        let mode = RemoteDesktopMode(config: config, input: InputEngine { _ in })
        mode.updateFrontmost("com.netease.uuremote")
        #expect(mode.isActive)
        mode.setEnabled(false)
        #expect(!mode.isActive)
        mode.setEnabled(true)
        mode.add(" com.example.vm ")
        mode.add("com.example.vm")
        mode.remove("com.netease.uuremote")
        #expect(!mode.isActive)
        let reloaded = RemoteDesktopMode(config: config, input: InputEngine { _ in })
        #expect(reloaded.settings.bundleIDs.filter { $0 == "com.example.vm" }.count == 1)
        #expect(!reloaded.settings.bundleIDs.contains("com.netease.uuremote"))
        reloaded.restoreDefaults()
        #expect(reloaded.settings.bundleIDs == RemoteDesktopSettings.defaultBundleIDs)
    }

    @Test func `reports active changes as a system fact`() async {
        let mode = RemoteDesktopMode(config: makeConfig(), input: InputEngine { _ in })
        let events = WorkspaceEvents()
        mode.onCapsForwardingChange = { events.updateCapsForwarding($0) }
        var changes = events.capsForwardingChanges().makeAsyncIterator()
        mode.updateFrontmost("com.netease.uuremote")
        #expect(events.forwardsCapsToRemote)
        #expect(await changes.next() == true)
        // 总开关关掉：立即不再算远程
        mode.setEnabled(false)
        #expect(!events.forwardsCapsToRemote)
        #expect(await changes.next() == false)
    }

    @Test func `caps forwarding has its own switch`() {
        let mode = RemoteDesktopMode(config: makeConfig(), input: InputEngine { _ in })
        var changes: [Bool] = []
        mode.onCapsForwardingChange = { changes.append($0) }
        mode.updateFrontmost("com.netease.uuremote")
        mode.setForwardsCaps(false)
        #expect(mode.isActive)
        mode.updateFrontmost("com.apple.Safari")
        mode.updateFrontmost("com.netease.uuremote")
        #expect(changes == [true, false])
    }

    @Test func `repeat fix follows both switches and the app list`() {
        var settings = RemoteDesktopSettings()
        #expect(settings.repeatFixApps == ["com.netease.uuremote"])
        settings.repeatsHeldKeys = false
        #expect(settings.repeatFixApps.isEmpty)
        settings.repeatsHeldKeys = true
        settings.enabled = false
        #expect(settings.repeatFixApps.isEmpty)
        settings.enabled = true
        settings.bundleIDs = ["com.apple.ScreenSharing"]
        #expect(settings.repeatFixApps.isEmpty)
    }

    /// v0.4.0 及以前的配置文件没有这两个开关
    @Test func `old config keeps its list and gets the new switches`() throws {
        let config = makeConfig()
        try config.write(["schemaVersion": 1, "enabled": true, "bundleIDs": ["com.example.vm"]], to: RemoteDesktopSettings.path)
        let mode = RemoteDesktopMode(config: config, input: InputEngine { _ in })
        #expect(mode.settings.bundleIDs == ["com.example.vm"])
        #expect(mode.settings.forwardsCaps)
        #expect(mode.settings.repeatsHeldKeys)
    }
}

struct SyntheticKeyEventTests {
    /// 系统默认给 Caps 的键码生成 flagsChanged，远程软件只会当成切换大写
    @Test func `caps is sent as a plain key`() throws {
        let down = try #require(EventPoster.keyEvent(keyCode: 57, isDown: true, flags: [.maskShift, .maskAlphaShift]))
        let up = try #require(EventPoster.keyEvent(keyCode: 57, isDown: false, flags: []))
        #expect(down.type == .keyDown)
        #expect(up.type == .keyUp)
        #expect(down.getIntegerValueField(.keyboardEventKeycode) == 57)
        #expect(down.flags.contains(.maskShift))
        #expect(!down.flags.contains(.maskAlphaShift))
        #expect(SyntheticMarker.isMarked(down))
        #expect(down.getIntegerValueField(.keyboardEventAutorepeat) == 0)
    }
}
