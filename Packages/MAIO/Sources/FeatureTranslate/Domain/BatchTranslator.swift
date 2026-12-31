import Foundation

/// 批量翻译调度（ADR-0037）：按配置顺序尝试已启用的翻译源；
/// 单源超时（默认 5 秒）或失败时取消当前源并立即顺延到下一个已启用源。
enum BatchTranslator {
    struct Candidate: Sendable {
        var name: String
        var provider: any TranslationProvider
    }

    struct Outcome: Sendable, Equatable {
        var translations: [String]
        var serviceName: String
    }

    static let defaultTimeout: Duration = .seconds(5)

    static func translate(
        texts: [String],
        candidates: [Candidate],
        source: Language = .auto,
        target: Language,
        detected: Language?,
        timeout: Duration = defaultTimeout,
        onFallback: @Sendable (String, String) -> Void = { _, _ in },
    ) async throws -> Outcome {
        guard !texts.isEmpty else {
            return Outcome(translations: [], serviceName: candidates.first?.name ?? "")
        }
        guard !candidates.isEmpty else {
            throw TranslationError.service("没有启用的翻译源")
        }
        var failures: [String] = []
        for candidate in candidates {
            do {
                let translated = try await runWithTimeout(timeout) {
                    try await candidate.provider.translateBatch(
                        texts, source: source, target: target, detected: detected,
                    )
                }
                guard translated.count == texts.count else {
                    let reason = "返回条数不匹配（期望 \(texts.count)，实际 \(translated.count)）"
                    failures.append("\(candidate.name)：\(reason)")
                    onFallback(candidate.name, reason)
                    continue
                }
                return Outcome(translations: translated, serviceName: candidate.name)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let reason = (error as? TranslationError)?.message ?? error.localizedDescription
                failures.append("\(candidate.name)：\(reason)")
                onFallback(candidate.name, reason)
            }
        }
        throw TranslationError.service("所有翻译源均失败：\(failures.joined(separator: "；"))")
    }

    /// 让任务与超时计时竞争，先完成者胜出并取消另一个。
    static func runWithTimeout<T: Sendable>(
        _ timeout: Duration,
        operation: @escaping @Sendable () async throws -> T,
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw TranslationError.service("请求超时")
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else {
                throw CancellationError()
            }
            return first
        }
    }
}

/// 不支持原生数组接口的翻译源的通用批量翻译策略：
/// 先把每段压成单行后按 `\n` 打包成一次请求；若返回行数与原文条数不符，再降级为有界并发逐条翻译。
enum DefaultBatchTranslation {
    static let maxConcurrency = 4

    static func translate(
        _ texts: [String],
        using provider: any TranslationProvider,
        source: Language,
        target: Language,
        detected: Language?,
    ) async throws -> [String] {
        guard !texts.isEmpty else { return [] }
        let normalized = texts.map(flattenLines)
        if normalized.count == 1 {
            let request = TranslationRequest(text: normalized[0], source: source, target: target, detected: detected)
            let result = try await provider.translate(request) { _ in }
            return [result.text.trimmingCharacters(in: .whitespacesAndNewlines)]
        }
        if let packed = try await tryPacked(
            normalized, using: provider, source: source, target: target, detected: detected,
        ) {
            return packed
        }
        return try await translateIndividually(
            normalized, using: provider, source: source, target: target, detected: detected,
        )
    }

    private static func tryPacked(
        _ texts: [String],
        using provider: any TranslationProvider,
        source: Language,
        target: Language,
        detected: Language?,
    ) async throws -> [String]? {
        let joined = texts.joined(separator: "\n")
        let request = TranslationRequest(text: joined, source: source, target: target, detected: detected)
        let result = try await provider.translate(request) { _ in }
        let lines = result.text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard lines.count == texts.count else { return nil }
        return lines
    }

    private static func translateIndividually(
        _ texts: [String],
        using provider: any TranslationProvider,
        source: Language,
        target: Language,
        detected: Language?,
    ) async throws -> [String] {
        var results = Array(repeating: "", count: texts.count)
        try await withThrowingTaskGroup(of: (Int, String).self) { group in
            var nextIndex = 0
            let initial = min(maxConcurrency, texts.count)
            while nextIndex < initial {
                let index = nextIndex
                nextIndex += 1
                group.addTask {
                    let request = TranslationRequest(
                        text: texts[index], source: source, target: target, detected: detected,
                    )
                    let result = try await provider.translate(request) { _ in }
                    return (index, result.text.trimmingCharacters(in: .whitespacesAndNewlines))
                }
            }
            for try await (index, translated) in group {
                results[index] = translated
                if nextIndex < texts.count {
                    let next = nextIndex
                    nextIndex += 1
                    group.addTask {
                        let request = TranslationRequest(
                            text: texts[next], source: source, target: target, detected: detected,
                        )
                        let result = try await provider.translate(request) { _ in }
                        return (next, result.text.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                }
            }
        }
        return results
    }

    static func flattenLines(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }
}
