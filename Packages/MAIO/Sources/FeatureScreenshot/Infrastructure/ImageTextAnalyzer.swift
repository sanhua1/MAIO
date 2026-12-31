import CoreGraphics
import MAIOUI
import Vision

/// 提取截图中的语义文本块及其精确位置（ADR-0037）：
/// 优先使用 macOS 26 原生 `RecognizeDocumentsRequest` 拿到段落与表格单元格；
/// 识别失败或无结果时自动回退到 `TextRecognition.lines` + 几何聚类。
enum ImageTextAnalyzer {
    static func analyze(_ image: CGImage) async throws -> [ImageTextBlock] {
        if let documentBlocks = try? await recognizeDocumentBlocks(image), !documentBlocks.isEmpty {
            return sortReadingOrder(documentBlocks)
        }
        let lines = try await TextRecognition.lines(in: image).map { RecognizedLine(text: $0.text, box: $0.box) }
        return sortReadingOrder(ImageTextGrouping.group(lines))
    }

    private static func recognizeDocumentBlocks(_ image: CGImage) async throws -> [ImageTextBlock] {
        var request = RecognizeDocumentsRequest()
        request.textRecognitionOptions.automaticallyDetectLanguage = true
        request.textRecognitionOptions.useLanguageCorrection = true
        let observations = try await request.perform(on: image)
        guard let document = observations.first?.document else { return [] }

        var blocks: [ImageTextBlock] = []
        var tableRegions: [CGRect] = []

        // 表格按单元格拆开，避免横向整行串成一句话覆盖错位
        for table in document.tables {
            for row in table.rows {
                for cell in row {
                    let box = topLeftRect(from: cell.content.boundingRegion.boundingBox.cgRect)
                    tableRegions.append(box)
                    let text = cell.content.text.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard ImageTextGrouping.shouldTranslate(text), box.width > 0, box.height > 0 else { continue }
                    let lines = cell.content.text.lines
                    let lineHeight = medianLineHeight(lines
                        .map { topLeftRect(from: $0.boundingRegion.boundingBox.cgRect).height })
                        ?? box.height
                    blocks.append(ImageTextBlock(
                        text: text, box: box, lineHeight: lineHeight, lineCount: max(1, lines.count),
                    ))
                }
            }
        }

        for paragraph in document.paragraphs {
            let box = topLeftRect(from: paragraph.boundingRegion.boundingBox.cgRect)
            guard !isCovered(box, by: tableRegions) else { continue }
            let text = paragraph.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            guard ImageTextGrouping.shouldTranslate(text), box.width > 0, box.height > 0 else { continue }
            let lines = paragraph.lines
            let lineHeight = medianLineHeight(lines.map { topLeftRect(from: $0.boundingRegion.boundingBox.cgRect).height })
                ?? box.height
            blocks.append(ImageTextBlock(
                text: text, box: box, lineHeight: lineHeight, lineCount: max(1, lines.count),
            ))
        }
        return blocks
    }

    /// Vision 归一化坐标（左下角原点）→ 左上角原点
    private static func topLeftRect(from rect: CGRect) -> CGRect {
        let clampedX = min(max(rect.minX, 0), 1)
        let clampedY = min(max(1 - rect.maxY, 0), 1)
        let width = min(max(rect.width, 0), 1 - clampedX)
        let height = min(max(rect.height, 0), 1 - clampedY)
        return CGRect(x: clampedX, y: clampedY, width: width, height: height)
    }

    private static func medianLineHeight(_ heights: [CGFloat]) -> CGFloat? {
        let valid = heights.filter { $0 > 0 }.sorted()
        guard !valid.isEmpty else { return nil }
        return valid[valid.count / 2]
    }

    private static func isCovered(_ box: CGRect, by regions: [CGRect]) -> Bool {
        let area = box.width * box.height
        guard area > 0 else { return true }
        for region in regions {
            let overlap = box.intersection(region)
            if !overlap.isNull, overlap.width * overlap.height >= area * 0.5 {
                return true
            }
        }
        return false
    }

    private static func sortReadingOrder(_ blocks: [ImageTextBlock]) -> [ImageTextBlock] {
        blocks.sorted { lhs, rhs in
            if abs(lhs.box.minY - rhs.box.minY) > min(lhs.lineHeight, rhs.lineHeight) * 0.5 {
                return lhs.box.minY < rhs.box.minY
            }
            return lhs.box.minX < rhs.box.minX
        }
    }
}
