import CoreGraphics
@testable import FeatureScreenshot
import Testing

struct ImageTranslationLayoutTests {
    @Test func `filters non-translatable symbols and numbers`() {
        #expect(!ImageTextGrouping.shouldTranslate(""))
        #expect(!ImageTextGrouping.shouldTranslate("   "))
        #expect(!ImageTextGrouping.shouldTranslate("12345"))
        #expect(!ImageTextGrouping.shouldTranslate("2026-12-31"))
        #expect(!ImageTextGrouping.shouldTranslate("99.5%"))
        #expect(!ImageTextGrouping.shouldTranslate("X"))
        #expect(ImageTextGrouping.shouldTranslate("OK"))
        #expect(ImageTextGrouping.shouldTranslate("中"))
        #expect(ImageTextGrouping.shouldTranslate("Save Changes"))
    }

    @Test func `groups stacked lines in same column but separates distinct columns`() {
        let lines = [
            RecognizedLine(text: "First line of", box: CGRect(x: 0.05, y: 0.10, width: 0.35, height: 0.05)),
            RecognizedLine(text: "the paragraph.", box: CGRect(x: 0.05, y: 0.17, width: 0.33, height: 0.05)),
            RecognizedLine(text: "Right button", box: CGRect(x: 0.65, y: 0.10, width: 0.20, height: 0.05)),
        ]
        let blocks = ImageTextGrouping.group(lines)
        #expect(blocks.count == 2)
        #expect(blocks[0].text == "First line of\nthe paragraph.")
        #expect(blocks[1].text == "Right button")
    }

    @Test func `expands box without colliding with neighboring blocks`() {
        let rects = [
            CGRect(x: 20, y: 20, width: 100, height: 30),
            CGRect(x: 150, y: 20, width: 100, height: 30),
        ]
        let expanded = ImageBlockLayout.expandedRect(at: 0, in: rects, canvas: CGSize(width: 400, height: 200))
        // 右侧邻居在 x=150，留 4px 间距，右边界最多到 146
        #expect(expanded.maxX <= 146)
        #expect(expanded.width > 100)
    }

    @Test func `enforces readable WCAG contrast for low-contrast ink`() {
        let lightGray = RGBAColor(r: 0.85, g: 0.85, b: 0.85)
        let onWhite = lightGray.ensuringContrast(against: .white)
        #expect(onWhite.contrastRatio(with: .white) >= 4.5)

        let darkGray = RGBAColor(r: 0.18, g: 0.18, b: 0.18)
        let onBlack = darkGray.ensuringContrast(against: RGBAColor(r: 0.05, g: 0.05, b: 0.05))
        #expect(onBlack.contrastRatio(with: RGBAColor(r: 0.05, g: 0.05, b: 0.05)) >= 4.5)
    }
}

struct ImageTranslationRenderTests {
    @MainActor @Test func `analyzes samples and renders composite with matching dimensions`() async throws {
        let content = try #require(PasteboardImage.render(text: "Hello World\nSave Changes", scale: 2))
        let blocks = try await ImageTextAnalyzer.analyze(content.image)
        #expect(!blocks.isEmpty)

        let styles = ImageBlockSampler.sampleStyles(in: content.image, blocks: blocks)
        #expect(styles.count == blocks.count)
        for style in styles {
            #expect(style.foreground.contrastRatio(with: style.backdrop.representativeColor) >= 4.5)
        }

        let translated = zip(blocks, styles).map { block, style in
            TranslatedTextBlock(
                original: block.text, translated: "保存更改测试译文",
                box: block.box, lineHeight: block.lineHeight, lineCount: block.lineCount, style: style,
            )
        }
        let composite = try #require(ImageTranslationRenderer.renderComposite(original: content.image, blocks: translated))
        #expect(composite.width == content.image.width)
        #expect(composite.height == content.image.height)
    }
}
