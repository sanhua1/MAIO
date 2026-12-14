import Foundation

/// 系统当前开启的一个可选键盘输入法。
public struct InputSourceInfo: Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let bundleID: String
    public let isKeyboardLayout: Bool

    public init(id: String, name: String, bundleID: String = "", isKeyboardLayout: Bool = false) {
        self.id = id
        self.name = name
        self.bundleID = bundleID
        self.isKeyboardLayout = isKeyboardLayout
    }
}

/// 在系统已开启的输入法列表中定位目标输入法。
public enum InputSourceMatcher {
    /// 优先按输入源 ID 精确匹配；若配置为默认微信输入法但子模式 ID 略有差异，按 bundle ID 或名称兜底。
    public static func resolve(
        pinnedID: String,
        among available: [InputSourceInfo],
        defaultWeTypeID: String = InputMethodSettings.defaultWeTypeID,
        defaultWeTypeBundleID: String = InputMethodSettings.defaultWeTypeBundleID,
        defaultWeTypeName: String = InputMethodSettings.defaultWeTypeName,
    ) -> InputSourceInfo? {
        guard !pinnedID.isEmpty else { return nil }
        if let exact = available.first(where: { $0.id == pinnedID }) {
            return exact
        }
        guard pinnedID == defaultWeTypeID else { return nil }
        if let byBundle = available.first(where: { $0.bundleID == defaultWeTypeBundleID }) {
            return byBundle
        }
        return available.first { $0.name.contains(defaultWeTypeName) }
    }
}
