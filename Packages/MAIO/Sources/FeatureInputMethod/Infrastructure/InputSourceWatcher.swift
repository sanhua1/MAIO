import AppKit
import Carbon

/// 系统输入法事件监听协议，便于测试替身驱动事件。
@MainActor
protocol InputSourceWatching: AnyObject {
    func start(
        onSelectedChanged: @escaping @MainActor () -> Void,
        onEnabledListChanged: @escaping @MainActor () -> Void,
        onSystemWake: @escaping @MainActor () -> Void,
    )
    func stop()
}

/// 监听系统输入法切换、输入法启用列表变化以及睡眠唤醒通知。
/// 使用 CFNotificationCenterGetDistributedCenter 订阅 Carbon TIS 分布式通知。
@MainActor
final class InputSourceWatcher: InputSourceWatching {
    private var onSelectedChanged: (@MainActor () -> Void)?
    private var onEnabledListChanged: (@MainActor () -> Void)?
    private var onSystemWake: (@MainActor () -> Void)?
    private var token: Unmanaged<WatcherToken>?
    private var workspaceObservers: [NSObjectProtocol] = []

    func start(
        onSelectedChanged: @escaping @MainActor () -> Void,
        onEnabledListChanged: @escaping @MainActor () -> Void,
        onSystemWake: @escaping @MainActor () -> Void,
    ) {
        stop()
        self.onSelectedChanged = onSelectedChanged
        self.onEnabledListChanged = onEnabledListChanged
        self.onSystemWake = onSystemWake

        let box = WatcherToken()
        box.watcher = self
        let retained = Unmanaged.passRetained(box)
        token = retained
        let pointer = retained.toOpaque()

        if let center = CFNotificationCenterGetDistributedCenter() {
            CFNotificationCenterAddObserver(
                center,
                pointer,
                selectedInputSourceDidChange,
                kTISNotifySelectedKeyboardInputSourceChanged,
                nil,
                .deliverImmediately,
            )
            CFNotificationCenterAddObserver(
                center,
                pointer,
                enabledInputSourcesDidChange,
                kTISNotifyEnabledKeyboardInputSourcesChanged,
                nil,
                .deliverImmediately,
            )
        }

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            let observer = workspaceCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.onSystemWake?() }
            }
            workspaceObservers.append(observer)
        }
    }

    func stop() {
        if let token {
            token.takeUnretainedValue().watcher = nil
            if let center = CFNotificationCenterGetDistributedCenter() {
                CFNotificationCenterRemoveEveryObserver(center, token.toOpaque())
            }
            token.release()
            self.token = nil
        }
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceObservers.forEach(workspaceCenter.removeObserver)
        workspaceObservers.removeAll()
        onSelectedChanged = nil
        onEnabledListChanged = nil
        onSystemWake = nil
    }

    fileprivate func notifySelectedChanged() {
        onSelectedChanged?()
    }

    fileprivate func notifyEnabledListChanged() {
        onEnabledListChanged?()
    }
}

/// 交给 CFNotificationCenter C 回调的中转对象，只在主线程读写 watcher。
private final class WatcherToken: @unchecked Sendable {
    weak var watcher: InputSourceWatcher?
}

private func selectedInputSourceDidChange(
    _: CFNotificationCenter?,
    observer: UnsafeMutableRawPointer?,
    _: CFNotificationName?,
    _: UnsafeRawPointer?,
    _: CFDictionary?,
) {
    guard let observer else { return }
    let token = Unmanaged<WatcherToken>.fromOpaque(observer).takeUnretainedValue()
    if Thread.isMainThread {
        MainActor.assumeIsolated { token.watcher?.notifySelectedChanged() }
    } else {
        DispatchQueue.main.async {
            MainActor.assumeIsolated { token.watcher?.notifySelectedChanged() }
        }
    }
}

private func enabledInputSourcesDidChange(
    _: CFNotificationCenter?,
    observer: UnsafeMutableRawPointer?,
    _: CFNotificationName?,
    _: UnsafeRawPointer?,
    _: CFDictionary?,
) {
    guard let observer else { return }
    let token = Unmanaged<WatcherToken>.fromOpaque(observer).takeUnretainedValue()
    if Thread.isMainThread {
        MainActor.assumeIsolated { token.watcher?.notifyEnabledListChanged() }
    } else {
        DispatchQueue.main.async {
            MainActor.assumeIsolated { token.watcher?.notifyEnabledListChanged() }
        }
    }
}
