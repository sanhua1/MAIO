import Foundation

// 参考：references/pot-desktop/src/services/translate/deepl/index.jsx
/// DeepL 官方 API（Key 以 :fx 结尾时用免费版地址），或用户自建的 DeepLX 地址。
struct DeepLProvider: TranslationProvider {
    let authKey: String
    let customURL: String
    let http: HTTPClient

    private struct APIBody: Encodable {
        let text: [String]
        let target_lang: String
        let source_lang: String?
    }

    private struct APIResponse: Decodable {
        struct Item: Decodable {
            let text: String
        }

        let translations: [Item]?
        let message: String?
    }

    private struct DeepLXBody: Encodable {
        let text: String
        let source_lang: String
        let target_lang: String
    }

    private struct DeepLXResponse: Decodable {
        let data: String?
        let message: String?
    }

    func translate(_ request: TranslationRequest, onPartial _: @escaping @Sendable (String) -> Void) async throws
        -> TranslationResult {
        if !customURL.isEmpty {
            return try await translateWithDeepLX(request)
        }
        let items = try await sendOfficialBatch([request.text], source: request.source, target: request.target)
        return TranslationResult(text: items.joined(separator: "\n"))
    }

    /// DeepL 官方接口原生支持多条文本数组（单次最多 50 条）。
    func translateBatch(_ texts: [String], source: Language, target: Language, detected: Language?) async throws
        -> [String] {
        guard customURL.isEmpty else {
            return try await DefaultBatchTranslation.translate(
                texts, using: self, source: source, target: target, detected: detected,
            )
        }
        guard !texts.isEmpty else { return [] }
        let chunkSize = 50
        if texts.count <= chunkSize {
            return try await sendOfficialBatch(texts, source: source, target: target)
        }
        var results: [String] = []
        for start in stride(from: 0, to: texts.count, by: chunkSize) {
            let chunk = Array(texts[start ..< min(start + chunkSize, texts.count)])
            try await results.append(contentsOf: sendOfficialBatch(chunk, source: source, target: target))
        }
        return results
    }

    private func sendOfficialBatch(_ texts: [String], source: Language, target: Language) async throws -> [String] {
        guard !authKey.isEmpty else { throw TranslationError.missingSecret("Auth Key") }
        let probe = TranslationRequest(text: "", source: source, target: target, detected: nil)
        let targetCode = try probe.targetCode(Self.code)
        let sourceCode = source == .auto ? nil : try probe.sourceCode(Self.sourceCode)
        let body = APIBody(text: texts, target_lang: targetCode, source_lang: sourceCode)
        let url = try URL.fixed("\(Self.endpoint(authKey: authKey))/v2/translate")
        let headers = ["Authorization": "DeepL-Auth-Key \(authKey)"]
        let (data, status) = try await http.dataWithStatus(.postJSON(url, body: body, headers: headers))
        if status == 403 {
            throw TranslationError.service("DeepL 认证失败（HTTP 403），请检查 Auth Key")
        }
        if status == 456 {
            throw TranslationError.service("DeepL 本月额度已用完（HTTP 456）")
        }
        let response = try HTTPClient.decodeJSON(APIResponse.self, data, status: status)
        guard let items = response.translations, (200 ..< 300).contains(status) else {
            throw TranslationError.service("DeepL 错误（HTTP \(status)）：\(response.message ?? HTTPClient.snippet(data))")
        }
        return items.map(\.text)
    }

    private func translateWithDeepLX(_ request: TranslationRequest) async throws -> TranslationResult {
        let target = try request.targetCode(Self.sourceCode)
        let source = request.source == .auto ? "auto" : try request.sourceCode(Self.sourceCode)
        let body = DeepLXBody(text: request.text, source_lang: source, target_lang: target)
        let (data, status) = try await http.dataWithStatus(.postJSON(URL.userProvided(customURL), body: body))
        let response = try HTTPClient.decodeJSON(DeepLXResponse.self, data, status: status)
        guard let text = response.data, (200 ..< 300).contains(status) else {
            throw TranslationError.service("DeepLX 错误（HTTP \(status)）：\(response.message ?? HTTPClient.snippet(data))")
        }
        return TranslationResult(text: text)
    }

    static func endpoint(authKey: String) -> String {
        authKey.hasSuffix(":fx") ? "https://api-free.deepl.com" : "https://api.deepl.com"
    }

    /// 目标语言代码（中文、英语、葡萄牙语需要区分变体）。
    static func code(_ language: Language) -> String? {
        switch language {
        case .simplifiedChinese: "ZH-HANS"
        case .traditionalChinese: "ZH-HANT"
        case .english: "EN-US"
        case .portuguese: "PT-BR"
        default: sourceCode(language)
        }
    }

    /// 源语言代码（不区分变体；`.auto` 时不传 source_lang）。
    static func sourceCode(_ language: Language) -> String? {
        switch language {
        case .auto, .vietnamese, .thai, .malay: nil
        case .simplifiedChinese, .traditionalChinese: "ZH"
        default: language.rawValue.uppercased()
        }
    }
}
