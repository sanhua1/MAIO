import MAIOKit

/// 输入法固定设置：字段只增不删；结构不兼容的修改要提升 schemaVersion 并实现 migrate。
public struct InputMethodSettings: FeatureSettings {
    /// 微信输入法的系统输入源 ID（macOS）
    public static let defaultWeTypeID = "com.tencent.inputmethod.wetype.pinyin"
    public static let defaultWeTypeBundleID = "com.tencent.inputmethod.wetype"
    public static let defaultWeTypeName = "微信输入法"

    public static let defaultValue = InputMethodSettings()

    /// 需要固定的输入法 ID，默认微信输入法
    public var pinnedInputSourceID: String = defaultWeTypeID
    /// 记住选中时的显示名称，便于该输入法未开启时展示清晰提示
    public var pinnedInputSourceName: String = defaultWeTypeName

    public init(
        pinnedInputSourceID: String = defaultWeTypeID,
        pinnedInputSourceName: String = defaultWeTypeName,
    ) {
        self.pinnedInputSourceID = pinnedInputSourceID
        self.pinnedInputSourceName = pinnedInputSourceName
    }
}
