import AppKit
import MAIOKit

/// 原图嵌入翻译（ADR-0037）：识别图片中的语义块 → 通过 `TranslateBatchContract` 批量翻译
/// （默认首源，5 秒超时或失败自动顺延下一个启用源）→ 本地采样背景擦除并回填译文，覆盖在贴图上。
extension ScreenshotController {
    /// 截图工具栏「原图翻译（⌘⇧T）」：立刻原地贴出原图，后台完成识别、翻译与合成。
    func finishTranslateOverlay(result: CaptureResult, recordID: String?, editing: Editing?) {
        if let pin = editing?.pin {
            pin.replace(image: result.finalImage, scale: result.scale)
            pin.orderFrontRegardless()
            Task { await translateOverlay(on: pin) }
            return
        }
        let pin = pins.pin(
            image: result.finalImage, scale: result.scale, contentRect: result.frame, recordID: recordID,
            showsShadow: context.settings.load(ScreenshotSettings.self).pinShadow,
        )
        Task { await translateOverlay(on: pin) }
    }

    /// 在已有贴图上执行原图嵌入翻译。
    func translateOverlay(on pin: PinWindow) async {
        guard !pin.isTranslatingImage else { return }
        pin.setTranslatingImage(true)
        let started = ContinuousClock.now
        let turns = pin.state.quarterTurns
        let uprightImage = ImageRotation.rotated(pin.image, quarterTurns: turns) ?? pin.image

        do {
            let blocks = try await ImageTextAnalyzer.analyze(uprightImage)
            guard !blocks.isEmpty else {
                pin.setTranslatingImage(false)
                context.overlay.showError("没有识别到可翻译的文字")
                return
            }
            await saveOCRIfEmpty(blocks.map(\.text).joined(separator: "\n"), recordID: pin.recordID)
            let batch = try await context.commands.perform(
                TranslateBatchContract.self,
                .init(texts: blocks.map(\.text), timeoutSeconds: 5),
            )
            let alignedComposite = try await renderAlignedComposite(
                uprightImage: uprightImage, blocks: blocks, translations: batch.translations, turns: turns,
            )
            let elapsed = (ContinuousClock.now - started).formatted(.units(allowed: [.seconds, .milliseconds]))
            context.logger.info(
                "原图翻译完成：\(blocks.count) 块，源「\(batch.serviceName, privacy: .public)」，用时 \(elapsed, privacy: .public)",
            )
            guard pins.pins.contains(where: { $0 === pin }) else { return }
            pin.applyTranslation(
                image: alignedComposite, text: batch.translations.joined(separator: "\n"),
                serviceName: batch.serviceName,
            )
        } catch {
            pin.setTranslatingImage(false)
            context.logger.error("原图翻译失败：\(error.localizedDescription, privacy: .public)")
            context.overlay.showError("原图翻译失败：\(error.localizedDescription)")
        }
    }

    private func saveOCRIfEmpty(_ text: String, recordID: String?) async {
        guard let recordID, let history,
              let record = await history.record(id: recordID),
              record.ocrText?.isEmpty ?? true else { return }
        try? await history.setOCRText(text, id: recordID)
        historyWindow?.reload()
    }

    private func renderAlignedComposite(
        uprightImage: CGImage,
        blocks: [ImageTextBlock],
        translations: [String],
        turns: Int,
    ) async throws -> CGImage {
        guard translations.count == blocks.count else {
            throw TranslationOverlayError.mismatchedCount
        }
        let renderedUpright = await Task.detached(priority: .userInitiated) {
            let styles = ImageBlockSampler.sampleStyles(in: uprightImage, blocks: blocks)
            let items = zip(zip(blocks, translations), styles).map { pair, style in
                TranslatedTextBlock(
                    original: pair.0.text, translated: pair.1,
                    box: pair.0.box, lineHeight: pair.0.lineHeight, lineCount: pair.0.lineCount, style: style,
                )
            }
            return ImageTranslationRenderer.renderComposite(original: uprightImage, blocks: items)
        }.value
        guard let renderedUpright else {
            throw TranslationOverlayError.renderFailed
        }
        guard turns != 0 else { return renderedUpright }
        return ImageRotation.rotated(renderedUpright, quarterTurns: (4 - turns) % 4) ?? renderedUpright
    }
}

private enum TranslationOverlayError: LocalizedError {
    case mismatchedCount
    case renderFailed

    var errorDescription: String? {
        switch self {
        case .mismatchedCount: "译文段数与原文不匹配"
        case .renderFailed: "译图渲染失败"
        }
    }
}
