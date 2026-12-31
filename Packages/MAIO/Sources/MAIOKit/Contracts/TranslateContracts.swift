/// 翻译功能（`FeatureTranslate`）提供的契约。
/// 调用方：截图 OCR（M5）识别出文字后，交给翻译窗口翻译。
public enum TranslateTextContract: CommandContract {
    public struct Input: Codable, Sendable, Equatable {
        public var text: String

        public init(text: String) {
            self.text = text
        }
    }

    public static let descriptor = CommandDescriptor(
        id: "translate.text",
        title: "翻译指定文字",
        summary: "打开翻译窗口并翻译传入的文字（供截图 OCR 等功能调用）",
        parameters: [ParameterSpec(key: "text", title: "文字", kind: .multilineText)],
    )
}

/// 批量翻译契约（无 UI，ADR-0037）：按顺序使用已启用的翻译源批量翻译多段文字，
/// 单源超时（默认 5 秒）或失败时自动顺延到下一个已启用源。
/// 调用方：截图原图嵌入翻译（`FeatureScreenshot`）。
public enum TranslateBatchContract: CommandContract {
    public struct Input: Codable, Sendable, Equatable {
        public var texts: [String]
        /// 单个翻译源的超时时间（秒）；nil 时由提供方使用默认值（5 秒）
        public var timeoutSeconds: Double?

        public init(texts: [String], timeoutSeconds: Double? = nil) {
            self.texts = texts
            self.timeoutSeconds = timeoutSeconds
        }
    }

    public struct Output: Codable, Sendable, Equatable {
        public var translations: [String]
        /// 实际完成翻译的翻译源显示名
        public var serviceName: String

        public init(translations: [String], serviceName: String) {
            self.translations = translations
            self.serviceName = serviceName
        }
    }

    public static let descriptor = CommandDescriptor(
        id: "translate.batch",
        title: "批量翻译文字",
        summary: "不打开窗口，按顺序用已启用的翻译源批量翻译多段文字（供原图翻译调用）",
        parameters: [ParameterSpec(key: "texts", title: "文字列表", kind: .multilineText)],
    )
}
