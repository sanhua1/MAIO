import CoreGraphics
import Foundation

/// 归一化的 sRGB 颜色（0...1），放进 Domain 供色彩对比度计算与单测使用。
struct RGBAColor: Equatable, Sendable {
    var r: Double
    var g: Double
    var b: Double
    var a: Double = 1

    static let white = RGBAColor(r: 1, g: 1, b: 1)
    static let darkText = RGBAColor(r: 0.08, g: 0.08, b: 0.09)
    static let darkFrost = RGBAColor(r: 0.09, g: 0.09, b: 0.11, a: 0.80)
    static let lightFrost = RGBAColor(r: 0.98, g: 0.98, b: 0.99, a: 0.86)

    /// WCAG 2.1 相对亮度（0 黑 ～ 1 白）
    var relativeLuminance: Double {
        func linear(_ value: Double) -> Double {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }

    /// WCAG 2.1 对比度（1 ～ 21）
    func contrastRatio(with other: RGBAColor) -> Double {
        let l1 = max(relativeLuminance, other.relativeLuminance)
        let l2 = min(relativeLuminance, other.relativeLuminance)
        return (l1 + 0.05) / (l2 + 0.05)
    }

    /// 感知加权欧氏色差平方（用于分离文字像素与背景像素）
    func distanceSquared(to other: RGBAColor) -> Double {
        let dr = r - other.r
        let dg = g - other.g
        let db = b - other.b
        return 0.299 * dr * dr + 0.587 * dg * dg + 0.114 * db * db
    }

    /// 确保文字与背景至少达到可读对比度（默认 WCAG AA 4.5:1），不够时回退高对比深灰或纯白。
    func ensuringContrast(against background: RGBAColor, minimum: Double = 4.5) -> RGBAColor {
        if contrastRatio(with: background) >= minimum {
            return RGBAColor(r: r, g: g, b: b, a: 1)
        }
        let darkRatio = Self.darkText.contrastRatio(with: background)
        let whiteRatio = Self.white.contrastRatio(with: background)
        return whiteRatio >= darkRatio ? .white : .darkText
    }
}

/// 擦除原文字用的背景样式
enum BlockBackdrop: Equatable, Sendable {
    /// 纯色（常见网页、文档、UI 背景）
    case solid(RGBAColor)
    /// 垂直平滑渐变（常见标题栏、按钮、卡片）
    case verticalGradient(top: RGBAColor, bottom: RGBAColor)
    /// 复杂照片/花纹背景：先局部高斯模糊，再叠加半透明磨砂底
    case frosted(tint: RGBAColor)

    /// 代表背景色（用于计算文字对比度）
    var representativeColor: RGBAColor {
        switch self {
        case let .solid(color):
            color
        case let .verticalGradient(top, bottom):
            RGBAColor(r: (top.r + bottom.r) / 2, g: (top.g + bottom.g) / 2, b: (top.b + bottom.b) / 2)
        case let .frosted(tint):
            RGBAColor(r: tint.r, g: tint.g, b: tint.b, a: 1)
        }
    }
}

/// 单个文本块的擦除底色与前景色
struct BlockStyle: Equatable, Sendable {
    var backdrop: BlockBackdrop
    var foreground: RGBAColor
}

/// 图上识别出的一个语义文本块（段落、单元格或独立标签）
struct ImageTextBlock: Equatable, Sendable {
    var text: String
    /// 归一化坐标（0...1，左上角原点）
    var box: CGRect
    /// 原文单行平均高度（归一化 0...1），用于锚定译文字号上限
    var lineHeight: CGFloat
    var lineCount: Int
}

/// 翻译完成、已采样样式的文本块，直接用于回填渲染
struct TranslatedTextBlock: Equatable, Sendable {
    var original: String
    var translated: String
    /// 归一化坐标（0...1，左上角原点）
    var box: CGRect
    var lineHeight: CGFloat
    var lineCount: Int
    var style: BlockStyle
}

/// 文本块过滤与几何聚类（当文档版面分析不可用或未检出时作为兜底）。
enum ImageTextGrouping {
    /// 判断一段文字是否值得翻译（跳过纯数字、纯标点/符号、纯版本号/时间等，避免无意义覆盖）。
    static func shouldTranslate(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let scalars = trimmed.unicodeScalars
        let hasLetter = scalars.contains { CharacterSet.letters.contains($0) }
        guard hasLetter else { return false }
        // 仅含单个拉丁字母（如快捷键图标 "A"、序号 "x"）通常无需翻译，汉字单字则保留
        if trimmed.count == 1, let scalar = scalars.first, scalar.isASCII {
            return false
        }
        return true
    }

    /// 将 Vision 逐行结果按水平同栏 + 垂直行距聚成自然段落块。
    static func group(_ lines: [RecognizedLine]) -> [ImageTextBlock] {
        let cleaned = lines.compactMap { line -> RecognizedLine? in
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, line.box.width > 0, line.box.height > 0 else { return nil }
            return RecognizedLine(text: text, box: line.box)
        }
        let sorted = cleaned.sorted { lhs, rhs in
            if abs(lhs.box.minY - rhs.box.minY) > min(lhs.box.height, rhs.box.height) * 0.45 {
                return lhs.box.minY < rhs.box.minY
            }
            return lhs.box.minX < rhs.box.minX
        }
        var clusters: [[RecognizedLine]] = []
        for line in sorted {
            if let index = matchingClusterIndex(for: line, in: clusters) {
                clusters[index].append(line)
            } else {
                clusters.append([line])
            }
        }
        return clusters.compactMap(makeBlock(from:))
    }

    private static func matchingClusterIndex(for line: RecognizedLine, in clusters: [[RecognizedLine]]) -> Int? {
        for (index, cluster) in clusters.enumerated().reversed() {
            guard let last = cluster.last else { continue }
            let minH = min(last.box.height, line.box.height)
            let maxH = max(last.box.height, line.box.height)
            guard maxH <= minH * 1.4 else { continue }

            // 情况 1：同一行相邻短块（水平间距不超过 1.5 倍行高）
            let sameRow = abs(last.box.midY - line.box.midY) <= minH * 0.55
            if sameRow {
                let gap = line.box.minX - last.box.maxX
                if gap >= -minH * 0.3, gap <= minH * 1.5 {
                    return index
                }
                continue
            }

            // 情况 2：下一行续段（垂直间距合理 + 水平对齐或明显重叠）
            let verticalGap = line.box.minY - last.box.maxY
            guard verticalGap >= -minH * 0.25, verticalGap <= minH * 0.75 else { continue }
            let clusterBox = cluster.map(\.box).reduce(CGRect.null) { $0.union($1) }
            let overlapX = min(clusterBox.maxX, line.box.maxX) - max(clusterBox.minX, line.box.minX)
            let leftAligned = abs(clusterBox.minX - line.box.minX) <= minH * 1.2
            let centerAligned = abs(clusterBox.midX - line.box.midX) <= minH * 1.2
            if overlapX > 0, leftAligned || centerAligned || overlapX >= min(clusterBox.width, line.box.width) * 0.5 {
                return index
            }
        }
        return nil
    }

    private static func makeBlock(from lines: [RecognizedLine]) -> ImageTextBlock? {
        let rows = OCRLayout.rows(from: lines)
        let joined = rows
            .map { row in row.map(\.text).joined(separator: " ") }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard shouldTranslate(joined) else { return nil }
        let box = lines.map(\.box).reduce(CGRect.null) { $0.union($1) }
        let avgHeight = lines.map(\.box.height).reduce(0, +) / CGFloat(lines.count)
        return ImageTextBlock(text: joined, box: box, lineHeight: avgHeight, lineCount: max(1, rows.count))
    }
}

/// 渲染期的防碰撞弹性扩框（纯几何，单位为像素）。
enum ImageBlockLayout {
    /// 当译文比原文更长（如中译英）在原矩形内挤不下时，在不撞到相邻块与画布边界的前提下向右、向下适度扩框。
    static func expandedRect(
        at index: Int,
        in rects: [CGRect],
        canvas: CGSize,
        maxWidthFactor: CGFloat = 1.65,
        maxHeightFactor: CGFloat = 1.85,
        clearance: CGFloat = 4,
    ) -> CGRect {
        guard rects.indices.contains(index) else { return .zero }
        let original = rects[index]
        let canvasRect = CGRect(origin: .zero, size: canvas)
        let targetMaxX = min(canvasRect.maxX - 2, original.minX + original.width * maxWidthFactor)
        var rightLimit = targetMaxX
        for (otherIndex, other) in rects.enumerated() where otherIndex != index {
            let verticalOverlap = other.maxY > original.minY + 1 && other.minY < original.maxY - 1
            if verticalOverlap, other.minX >= original.maxX - 1 {
                rightLimit = min(rightLimit, other.minX - clearance)
            }
        }
        let width = max(original.width, rightLimit - original.minX)

        let targetMaxY = min(canvasRect.maxY - 2, original.minY + original.height * maxHeightFactor)
        var bottomLimit = targetMaxY
        let widened = CGRect(x: original.minX, y: original.minY, width: width, height: original.height)
        for (otherIndex, other) in rects.enumerated() where otherIndex != index {
            let horizontalOverlap = other.maxX > widened.minX + 1 && other.minX < widened.maxX - 1
            if horizontalOverlap, other.minY >= widened.maxY - 1 {
                bottomLimit = min(bottomLimit, other.minY - clearance)
            }
        }
        let height = max(original.height, bottomLimit - original.minY)
        return CGRect(x: original.minX, y: original.minY, width: width, height: height)
    }
}
