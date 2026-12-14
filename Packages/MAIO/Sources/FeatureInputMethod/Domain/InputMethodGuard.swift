import Foundation

/// 输入法固定守护状态机（纯逻辑，不依赖系统框架）：
/// 决定何时切回目标输入法，并在密码框或连续切换失败时提供安全保护，避免死循环。
public struct InputMethodGuard: Sendable {
    public enum Decision: Equatable, Sendable {
        case alreadyPinned
        case targetUnavailable
        case secureInputActive
        case throttled(retryAfter: TimeInterval)
        case switchTo(InputSourceInfo)
    }

    /// 滑动统计窗口（秒）
    public let burstWindow: TimeInterval
    /// 单个窗口内允许的最大自动切回次数
    public let maxAttemptsInWindow: Int
    /// 触发防风暴保护后的退避时长（秒）
    public let backoffDuration: TimeInterval
    /// 连续切换失败多少次后进入短暂退避
    public let maxConsecutiveFailures: Int

    private var attemptTimestamps: [TimeInterval] = []
    private var backoffUntil: TimeInterval?
    private var consecutiveFailures = 0

    public init(
        burstWindow: TimeInterval = 1.0,
        maxAttemptsInWindow: Int = 8,
        backoffDuration: TimeInterval = 0.5,
        maxConsecutiveFailures: Int = 3,
    ) {
        self.burstWindow = burstWindow
        self.maxAttemptsInWindow = maxAttemptsInWindow
        self.backoffDuration = backoffDuration
        self.maxConsecutiveFailures = maxConsecutiveFailures
    }

    /// 根据当前输入法、目标输入法、安全输入状态和当前时间戳给出下一步动作。
    public mutating func evaluate(
        currentID: String?,
        target: InputSourceInfo?,
        isSecureInput: Bool,
        now: TimeInterval,
    ) -> Decision {
        guard let target else {
            reset()
            return .targetUnavailable
        }
        if isSecureInput {
            return .secureInputActive
        }
        if currentID == target.id {
            consecutiveFailures = 0
            backoffUntil = nil
            return .alreadyPinned
        }
        if let until = backoffUntil, now < until {
            return .throttled(retryAfter: until - now)
        }
        let cutoff = now - burstWindow
        attemptTimestamps.removeAll { $0 < cutoff }
        if attemptTimestamps.count >= maxAttemptsInWindow {
            backoffUntil = now + backoffDuration
            return .throttled(retryAfter: backoffDuration)
        }
        attemptTimestamps.append(now)
        return .switchTo(target)
    }

    /// 记录一次切换调用的结果。
    public mutating func recordSelectionResult(succeeded: Bool, now: TimeInterval) {
        if succeeded {
            consecutiveFailures = 0
        } else {
            consecutiveFailures += 1
            if consecutiveFailures >= maxConsecutiveFailures {
                backoffUntil = now + backoffDuration
            }
        }
    }

    /// 重置退避和计数（例如切换了固定目标或重新启动时）。
    public mutating func reset() {
        attemptTimestamps.removeAll()
        backoffUntil = nil
        consecutiveFailures = 0
    }
}
