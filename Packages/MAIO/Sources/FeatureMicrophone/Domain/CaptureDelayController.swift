import Foundation

/// 采集端安全延迟（ADR-0033）：LocalVQE 自己会找延迟，参考比回声早多少都行，但**参考晚于回声的那部分回声消不掉**。
/// 低延迟扬声器 + Tap 大回调块（或 Tap 到达抖动）时，参考可能比麦克风里的回声还晚到，这时把麦克风整体延后一点。
///
/// - 输入：每帧配对参考相对麦克风的落后量（毫秒，按两路硬件时间戳测得，已含 FIFO 积压）；
/// - 每约 1 秒取一次窗口最大值，保留最近 5 个窗口，用**第二大**的值（偶发一次的 Tap 卡顿不会把延迟顶上去）；
/// - 需要的延迟 = 落后量 + 余量 − 假设的最短物理回声路径（音箱输出缓冲 + 声音传播，保守取 5 ms），限制在 0～40 ms；
/// - 只增不减（每次改变都会让麦克风流跳一下、模型重新适应），两次增加之间至少隔 2 秒；参考源重启时 `reset`。
public struct CaptureDelayController: Sendable {
    public static let windowFrames = 62 // ≈ 1 s（每帧 16 ms）
    public static let windows = 5
    public static let marginMs = 2.0
    public static let echoPathCreditMs = 5.0
    public static let maximumMs = 40.0
    public static let cooldownFrames = 125 // ≈ 2 s
    public static let stepThresholdMs = 1.0

    public private(set) var delayMs = 0.0
    private var windowMax = -Double.infinity
    private var windowCount = 0
    private var history = [Double](repeating: -.infinity, count: CaptureDelayController.windows)
    private var historyIndex = 0
    private var cooldown = 0

    public init() {}

    public var delaySamples: Int {
        Int((delayMs * AudioConstants.sampleRate / 1000).rounded())
    }

    public mutating func reset() {
        self = CaptureDelayController()
    }

    /// 每帧调用一次；返回 true 表示延迟变了。
    @discardableResult
    public mutating func update(pairedLagMs: Double?) -> Bool {
        if cooldown > 0 {
            cooldown -= 1
        }
        if let pairedLagMs {
            windowMax = max(windowMax, pairedLagMs)
        }
        windowCount += 1
        guard windowCount >= Self.windowFrames else { return false }
        history[historyIndex] = windowMax
        historyIndex = (historyIndex + 1) % Self.windows
        windowMax = -.infinity
        windowCount = 0

        let sorted = history.sorted(by: >)
        guard sorted[1].isFinite else { return false }
        let needed = min(max(sorted[1] + Self.marginMs - Self.echoPathCreditMs, 0), Self.maximumMs)
        guard needed > delayMs + Self.stepThresholdMs, cooldown == 0 else { return false }
        delayMs = needed.rounded(.up)
        cooldown = Self.cooldownFrames
        return true
    }
}
