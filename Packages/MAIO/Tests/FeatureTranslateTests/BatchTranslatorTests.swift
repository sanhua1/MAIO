@testable import FeatureTranslate
import Foundation
import Synchronization
import Testing

private struct MockProvider: TranslationProvider {
    let handler: @Sendable ([String]) async throws -> [String]

    func translate(_ request: TranslationRequest, onPartial _: @escaping @Sendable (String) -> Void) async throws
        -> TranslationResult {
        let out = try await handler([request.text])
        return TranslationResult(text: out.first ?? "")
    }

    func translateBatch(_ texts: [String], source _: Language, target _: Language, detected _: Language?) async throws
        -> [String] {
        try await handler(texts)
    }
}

private struct SingleOnlyProvider: TranslationProvider {
    let handler: @Sendable (String) async throws -> String

    func translate(_ request: TranslationRequest, onPartial _: @escaping @Sendable (String) -> Void) async throws
        -> TranslationResult {
        try await TranslationResult(text: handler(request.text))
    }
}

struct BatchTranslatorTests {
    @Test func `uses first enabled candidate when it succeeds`() async throws {
        let secondCalled = Mutex(false)
        let first = MockProvider { texts in texts.map { "v1:\($0)" } }
        let second = MockProvider { texts in
            secondCalled.withLock { $0 = true }
            return texts.map { "v2:\($0)" }
        }
        let outcome = try await BatchTranslator.translate(
            texts: ["Hello", "World"],
            candidates: [.init(name: "火山", provider: first), .init(name: "Google", provider: second)],
            target: .simplifiedChinese,
            detected: .english,
            timeout: .seconds(2),
        )
        #expect(outcome.serviceName == "火山")
        #expect(outcome.translations == ["v1:Hello", "v1:World"])
        #expect(!secondCalled.withLock { $0 })
    }

    @Test func `falls back to next candidate when first times out`() async throws {
        let slow = MockProvider { texts in
            try await Task.sleep(for: .seconds(5))
            return texts
        }
        let fast = MockProvider { texts in texts.map { "快:\($0)" } }
        let fallbacks = Mutex<[String]>([])
        let outcome = try await BatchTranslator.translate(
            texts: ["Settings"],
            candidates: [.init(name: "慢源", provider: slow), .init(name: "备用源", provider: fast)],
            target: .simplifiedChinese,
            detected: .english,
            timeout: .milliseconds(120),
            onFallback: { name, _ in fallbacks.withLock { $0.append(name) } },
        )
        #expect(outcome.serviceName == "备用源")
        #expect(outcome.translations == ["快:Settings"])
        #expect(fallbacks.withLock { $0 } == ["慢源"])
    }

    @Test func `falls back to next candidate when first fails`() async throws {
        let broken = MockProvider { _ in throw TranslationError.service("服务不可用") }
        let backup = MockProvider { texts in texts.map { "ok:\($0)" } }
        let outcome = try await BatchTranslator.translate(
            texts: ["Save", "Cancel"],
            candidates: [.init(name: "源1", provider: broken), .init(name: "源2", provider: backup)],
            target: .simplifiedChinese,
            detected: .english,
            timeout: .seconds(2),
        )
        #expect(outcome.serviceName == "源2")
        #expect(outcome.translations == ["ok:Save", "ok:Cancel"])
    }

    @Test func `throws summary error when every candidate fails`() async {
        let broken = MockProvider { _ in throw TranslationError.service("失败") }
        await #expect(throws: TranslationError.self) {
            _ = try await BatchTranslator.translate(
                texts: ["Hello"],
                candidates: [.init(name: "源1", provider: broken), .init(name: "源2", provider: broken)],
                target: .simplifiedChinese,
                detected: .english,
                timeout: .seconds(1),
            )
        }
    }

    @Test func `default batch packs lines into single call when line count matches`() async throws {
        let calls = Mutex(0)
        let provider = SingleOnlyProvider { text in
            calls.withLock { $0 += 1 }
            return text.split(separator: "\n").map { "译:\($0)" }.joined(separator: "\n")
        }
        let result = try await provider.translateBatch(
            ["One\nLine", "Two"], source: .auto, target: .simplifiedChinese, detected: .english,
        )
        #expect(result == ["译:One Line", "译:Two"])
        #expect(calls.withLock { $0 } == 1)
    }

    @Test func `default batch degrades to individual calls when packed line count mismatches`() async throws {
        let calls = Mutex(0)
        let provider = SingleOnlyProvider { text in
            calls.withLock { $0 += 1 }
            // 模拟打包请求被翻译源合并成了一行
            if text.contains("\n") {
                return "merged into one line"
            }
            return "单:\(text)"
        }
        let result = try await provider.translateBatch(
            ["Alpha", "Beta", "Gamma"], source: .auto, target: .simplifiedChinese, detected: .english,
        )
        #expect(result == ["单:Alpha", "单:Beta", "单:Gamma"])
        #expect(calls.withLock { $0 } == 4)
    }
}
