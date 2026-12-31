import AppKit
import CoreGraphics
import CoreImage
import CoreText

/// 原图嵌入译文渲染器（ADR-0037）：
/// 按原图物理像素合成高清译图（擦除原文字背景 + CoreText 二分自适应排版）。
enum ImageTranslationRenderer {
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    /// 把译文块渲染到原图副本上，返回同尺寸高清 `CGImage`。
    static func renderComposite(original: CGImage, blocks: [TranslatedTextBlock]) -> CGImage? {
        guard !blocks.isEmpty else { return original }
        let width = original.width
        let height = original.height
        let colorSpace = original.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: bitmapInfo,
        ) else { return nil }

        let fullRect = CGRect(x: 0, y: 0, width: width, height: height)
        context.draw(original, in: fullRect)

        let canvasSize = CGSize(width: width, height: height)
        let baseRects = blocks.map { pixelRect(for: $0.box, in: canvasSize) }
        let blurred = blocks.contains {
            if case .frosted = $0.style.backdrop {
                true
            } else {
                false
            }
        }
            ? makeBlurredImage(original, radius: max(8, min(22, CGFloat(min(width, height)) * 0.015)))
            : nil
        let renderCanvas = RenderCanvas(context: context, fullRect: fullRect, blurred: blurred)

        for (index, block) in blocks.enumerated() {
            let placement = resolvePlacement(
                block: block, index: index, baseRects: baseRects, canvas: canvasSize,
            )
            drawBackdrop(block.style.backdrop, in: placement.backdropRect, on: renderCanvas)
            drawText(block, placement: placement, on: renderCanvas)
        }
        return context.makeImage()
    }

    private struct RenderCanvas {
        let context: CGContext
        let fullRect: CGRect
        let blurred: CGImage?
    }

    // MARK: 排版求解

    private struct Placement {
        var backdropRect: CGRect
        var textRect: CGRect
        var fontSize: CGFloat
        var alignment: CTTextAlignment
    }

    private static func resolvePlacement(
        block: TranslatedTextBlock,
        index: Int,
        baseRects: [CGRect],
        canvas: CGSize,
    ) -> Placement {
        let originalRect = baseRects[index]
        let linePx = max(12, block.lineHeight * canvas.height)
        // 字号上限锚定原文字单行高度，避免短短两三个中文撑成特大字
        let maxFont = max(11, min(linePx * 0.86, 120))
        let minFont = max(9, min(maxFont, linePx * 0.52))
        let padX = max(2, min(6, linePx * 0.14))
        let padY = max(2, min(5, linePx * 0.12))

        var chosenRect = originalRect
        var fontSize = bestFontSize(
            for: block.translated, in: chosenRect.size, minSize: minFont, maxSize: maxFont,
        )
        // 译文偏长装不下时，在不撞相邻块前提下弹性扩框一次
        if fontSize == nil {
            let expanded = ImageBlockLayout.expandedRect(at: index, in: baseRects, canvas: canvas)
            if expanded.width > originalRect.width + 2 || expanded.height > originalRect.height + 2 {
                chosenRect = expanded
                fontSize = bestFontSize(
                    for: block.translated, in: chosenRect.size, minSize: max(8.5, minFont * 0.88), maxSize: maxFont,
                )
            }
        }
        let resolvedFont = fontSize ?? max(8.5, minFont * 0.85)
        let backdrop = chosenRect.insetBy(dx: -padX, dy: -padY).intersection(CGRect(origin: .zero, size: canvas))
        // 极窄单行按钮/标签用居中，其余保持左对齐更符合阅读习惯
        let isShortSingleLine = block.lineCount == 1 && block.translated.count <= 10 && chosenRect.width <= linePx * 9
        return Placement(
            backdropRect: backdrop,
            textRect: chosenRect,
            fontSize: resolvedFont,
            alignment: isShortSingleLine ? .center : .left,
        )
    }

    /// 二分查找能完整装入 `size` 的最大字号；即使 `minSize` 也装不下时返回 nil。
    private static func bestFontSize(
        for text: String,
        in size: CGSize,
        minSize: CGFloat,
        maxSize: CGFloat,
    ) -> CGFloat? {
        guard size.width > 4, size.height > 4 else { return minSize }
        let allowance = CGSize(width: size.width, height: size.height * 1.06)
        guard fits(text, fontSize: minSize, in: allowance) else { return nil }
        if fits(text, fontSize: maxSize, in: allowance) {
            return maxSize
        }
        var low = minSize
        var high = maxSize
        for _ in 0 ..< 10 {
            let mid = (low + high) / 2
            if fits(text, fontSize: mid, in: allowance) {
                low = mid
            } else {
                high = mid
            }
        }
        return low
    }

    private static func fits(_ text: String, fontSize: CGFloat, in size: CGSize) -> Bool {
        let measured = measureText(text, fontSize: fontSize, maxWidth: size.width)
        return measured.height <= size.height && measured.width <= size.width + 1
    }

    private static func measureText(_ text: String, fontSize: CGFloat, maxWidth: CGFloat) -> CGSize {
        let attr = makeAttributedString(text, fontSize: fontSize, color: .darkText, alignment: .left)
        let framesetter = CTFramesetterCreateWithAttributedString(attr)
        let constraint = CGSize(width: max(1, maxWidth), height: .greatestFiniteMagnitude)
        return CTFramesetterSuggestFrameSizeWithConstraints(framesetter, CFRange(), nil, constraint, nil)
    }

    // MARK: 绘制

    private static func drawBackdrop(
        _ backdrop: BlockBackdrop,
        in topLeftRect: CGRect,
        on canvas: RenderCanvas,
    ) {
        let context = canvas.context
        let cgRect = flipToCG(topLeftRect, canvasHeight: canvas.fullRect.height)
        let radius = min(6, min(cgRect.width, cgRect.height) * 0.22)
        let path = CGPath(roundedRect: cgRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

        context.saveGState()
        context.addPath(path)
        context.clip()

        switch backdrop {
        case let .solid(color):
            context.setFillColor(cgColor(color))
            context.fill(cgRect)
        case let .verticalGradient(top, bottom):
            let space = CGColorSpaceCreateDeviceRGB()
            let colors = [cgColor(top), cgColor(bottom)] as CFArray
            if let gradient = CGGradient(colorsSpace: space, colors: colors, locations: [0, 1]) {
                // CGContext 原点在左下角，top 对应 maxY，bottom 对应 minY
                context.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: cgRect.midX, y: cgRect.maxY),
                    end: CGPoint(x: cgRect.midX, y: cgRect.minY),
                    options: [.drawsBeforeStartLocation, .drawsAfterEndLocation],
                )
            }
        case let .frosted(tint):
            if let blurred = canvas.blurred {
                context.draw(blurred, in: canvas.fullRect)
            }
            context.setFillColor(cgColor(tint))
            context.fill(cgRect)
        }
        context.restoreGState()
    }

    private static func drawText(_ block: TranslatedTextBlock, placement: Placement, on canvas: RenderCanvas) {
        let attr = makeAttributedString(
            block.translated, fontSize: placement.fontSize,
            color: block.style.foreground, alignment: placement.alignment,
        )
        let framesetter = CTFramesetterCreateWithAttributedString(attr)
        let constraint = CGSize(width: max(1, placement.textRect.width), height: .greatestFiniteMagnitude)
        let suggested = CTFramesetterSuggestFrameSizeWithConstraints(framesetter, CFRange(), nil, constraint, nil)
        let cgRect = flipToCG(placement.textRect, canvasHeight: canvas.fullRect.height)
        // 垂直居中（内容超框时贴顶绘制）
        let drawHeight = max(cgRect.height, suggested.height)
        let verticalOffset = suggested.height < cgRect.height ? (cgRect.height - suggested.height) / 2 : 0
        let frameRect = CGRect(
            x: cgRect.minX,
            y: cgRect.maxY - verticalOffset - drawHeight,
            width: max(1, cgRect.width),
            height: drawHeight,
        )
        let path = CGPath(rect: frameRect, transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(), path, nil)
        canvas.context.saveGState()
        canvas.context.clip(to: cgRect.insetBy(dx: -2, dy: -2))
        canvas.context.textMatrix = .identity
        CTFrameDraw(frame, canvas.context)
        canvas.context.restoreGState()
    }

    private static func makeAttributedString(
        _ text: String,
        fontSize: CGFloat,
        color: RGBAColor,
        alignment: CTTextAlignment,
    ) -> CFAttributedString {
        let font = NSFont.systemFont(ofSize: fontSize, weight: .regular)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment == .center ? .center : .left
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineSpacing = max(1, fontSize * 0.14)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor(
                srgbRed: color.r, green: color.g, blue: color.b, alpha: color.a,
            ),
            .paragraphStyle: paragraph,
        ]
        return NSAttributedString(string: text, attributes: attrs)
    }

    private static func makeBlurredImage(_ image: CGImage, radius: CGFloat) -> CGImage? {
        let input = CIImage(cgImage: image)
        let blurred = input
            .clampedToExtent()
            .applyingGaussianBlur(sigma: Double(radius))
            .cropped(to: input.extent)
        return ciContext.createCGImage(blurred, from: input.extent)
    }

    private static func pixelRect(for normalized: CGRect, in size: CGSize) -> CGRect {
        CGRect(
            x: normalized.minX * size.width,
            y: normalized.minY * size.height,
            width: normalized.width * size.width,
            height: normalized.height * size.height,
        )
    }

    private static func flipToCG(_ topLeft: CGRect, canvasHeight: CGFloat) -> CGRect {
        CGRect(
            x: topLeft.minX,
            y: canvasHeight - topLeft.maxY,
            width: topLeft.width,
            height: topLeft.height,
        )
    }

    private static func cgColor(_ color: RGBAColor) -> CGColor {
        CGColor(srgbRed: color.r, green: color.g, blue: color.b, alpha: color.a)
    }
}
