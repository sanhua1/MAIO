import CoreGraphics
import Foundation

/// 从原图像素中为每个文本块自动采样背景样式（纯色 / 垂直渐变 / 复杂背景磨砂）和文字前景色。
/// 只解码原图一次为 RGBA8 缓冲，单张 4K 截图通常 < 5 ms，零外部依赖。
enum ImageBlockSampler {
    private struct PixelBuffer {
        let width: Int
        let height: Int
        let bytes: [UInt8]

        init?(_ image: CGImage) {
            let imageWidth = image.width
            let imageHeight = image.height
            guard imageWidth > 0, imageHeight > 0 else { return nil }
            var data = [UInt8](repeating: 0, count: imageWidth * imageHeight * 4)
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            let rendered = data.withUnsafeMutableBytes { raw -> Bool in
                guard let base = raw.baseAddress,
                      let ctx = CGContext(
                          data: base, width: imageWidth, height: imageHeight, bitsPerComponent: 8,
                          bytesPerRow: imageWidth * 4, space: colorSpace, bitmapInfo: bitmapInfo,
                      )
                else { return false }
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight))
                return true
            }
            guard rendered else { return nil }
            width = imageWidth
            height = imageHeight
            bytes = data
        }

        /// 左上角原点的像素坐标
        func color(x: Int, y: Int) -> RGBAColor {
            let cx = min(max(x, 0), width - 1)
            let cy = min(max(y, 0), height - 1)
            let offset = (cy * width + cx) * 4
            let a = Double(bytes[offset + 3]) / 255
            if a > 0.001, a < 0.999 {
                return RGBAColor(
                    r: min(1, Double(bytes[offset]) / 255 / a),
                    g: min(1, Double(bytes[offset + 1]) / 255 / a),
                    b: min(1, Double(bytes[offset + 2]) / 255 / a),
                    a: a,
                )
            }
            return RGBAColor(
                r: Double(bytes[offset]) / 255,
                g: Double(bytes[offset + 1]) / 255,
                b: Double(bytes[offset + 2]) / 255,
                a: a,
            )
        }
    }

    static func sampleStyles(in image: CGImage, blocks: [ImageTextBlock]) -> [BlockStyle] {
        guard let buffer = PixelBuffer(image) else {
            return blocks.map { _ in BlockStyle(backdrop: .solid(.white), foreground: .darkText) }
        }
        return blocks.map { sampleStyle(for: $0.box, in: buffer) }
    }

    private static func sampleStyle(for normalizedBox: CGRect, in buffer: PixelBuffer) -> BlockStyle {
        let pxRect = CGRect(
            x: normalizedBox.minX * CGFloat(buffer.width),
            y: normalizedBox.minY * CGFloat(buffer.height),
            width: normalizedBox.width * CGFloat(buffer.width),
            height: normalizedBox.height * CGFloat(buffer.height),
        )
        let backdrop = sampleBackdrop(around: pxRect, in: buffer)
        let foreground = sampleForeground(inside: pxRect, against: backdrop.representativeColor, in: buffer)
        return BlockStyle(backdrop: backdrop, foreground: foreground)
    }

    /// 取文字框外扩 2~4 px 的一圈边框环像素判断背景类型（避开文字笔画污染）。
    private static func sampleBackdrop(around rect: CGRect, in buffer: PixelBuffer) -> BlockBackdrop {
        let pad = max(2, min(5, Int((min(rect.width, rect.height) * 0.08).rounded())))
        let minX = max(0, Int(rect.minX.rounded(.down)) - pad)
        let maxX = min(buffer.width - 1, Int(rect.maxX.rounded(.up)) + pad)
        let minY = max(0, Int(rect.minY.rounded(.down)) - pad)
        let maxY = min(buffer.height - 1, Int(rect.maxY.rounded(.up)) + pad)
        let stepX = max(1, (maxX - minX) / 40)
        let stepY = max(1, (maxY - minY) / 24)

        var topSamples: [RGBAColor] = []
        var bottomSamples: [RGBAColor] = []
        var sideSamples: [(yRatio: Double, color: RGBAColor)] = []

        for x in stride(from: minX, through: maxX, by: stepX) {
            topSamples.append(buffer.color(x: x, y: minY))
            bottomSamples.append(buffer.color(x: x, y: maxY))
        }
        let spanY = max(1, maxY - minY)
        for y in stride(from: minY, through: maxY, by: stepY) {
            let ratio = Double(y - minY) / Double(spanY)
            sideSamples.append((ratio, buffer.color(x: minX, y: y)))
            sideSamples.append((ratio, buffer.color(x: maxX, y: y)))
        }

        let all = topSamples + bottomSamples + sideSamples.map(\.color)
        guard !all.isEmpty else { return .solid(.white) }

        let overall = medianColor(all)
        let solidSpread = meanDistance(all, to: overall)
        if solidSpread <= 0.0045 {
            return .solid(overall)
        }

        let topColor = medianColor(topSamples)
        let bottomColor = medianColor(bottomSamples)
        let gradientSpread = gradientResidual(
            top: topSamples, bottom: bottomSamples, sides: sideSamples,
            topColor: topColor, bottomColor: bottomColor,
        )
        if gradientSpread <= 0.0055 {
            return .verticalGradient(top: topColor, bottom: bottomColor)
        }

        // 复杂照片/花纹背景：按背景明暗选用高对比磨砂底
        let tint: RGBAColor = overall.relativeLuminance < 0.45 ? .darkFrost : .lightFrost
        return .frosted(tint: tint)
    }

    private static func sampleForeground(inside rect: CGRect, against bg: RGBAColor, in buffer: PixelBuffer) -> RGBAColor {
        let minX = max(0, Int(rect.minX.rounded(.down)))
        let maxX = min(buffer.width - 1, Int(rect.maxX.rounded(.up)))
        let minY = max(0, Int(rect.minY.rounded(.down)))
        let maxY = min(buffer.height - 1, Int(rect.maxY.rounded(.up)))
        let stepX = max(1, (maxX - minX) / 24)
        let stepY = max(1, (maxY - minY) / 16)

        var candidates: [(distance: Double, color: RGBAColor)] = []
        for y in stride(from: minY, through: maxY, by: stepY) {
            for x in stride(from: minX, through: maxX, by: stepX) {
                let c = buffer.color(x: x, y: y)
                candidates.append((c.distanceSquared(to: bg), c))
            }
        }
        guard !candidates.isEmpty else { return RGBAColor.darkText.ensuringContrast(against: bg) }
        candidates.sort { $0.distance > $1.distance }
        let topCount = max(1, min(candidates.count, candidates.count / 5))
        let ink = medianColor(candidates.prefix(topCount).map(\.color))
        return ink.ensuringContrast(against: bg, minimum: 4.5)
    }

    private static func medianColor(_ colors: [RGBAColor]) -> RGBAColor {
        guard !colors.isEmpty else { return .white }
        let rs = colors.map(\.r).sorted()
        let gs = colors.map(\.g).sorted()
        let bs = colors.map(\.b).sorted()
        let mid = colors.count / 2
        return RGBAColor(r: rs[mid], g: gs[mid], b: bs[mid], a: 1)
    }

    private static func meanDistance(_ colors: [RGBAColor], to target: RGBAColor) -> Double {
        guard !colors.isEmpty else { return 0 }
        return colors.reduce(0) { $0 + $1.distanceSquared(to: target) } / Double(colors.count)
    }

    private static func gradientResidual(
        top: [RGBAColor],
        bottom: [RGBAColor],
        sides: [(yRatio: Double, color: RGBAColor)],
        topColor: RGBAColor,
        bottomColor: RGBAColor,
    ) -> Double {
        var total = 0.0
        var count = 0
        for color in top {
            total += color.distanceSquared(to: topColor)
            count += 1
        }
        for color in bottom {
            total += color.distanceSquared(to: bottomColor)
            count += 1
        }
        for sample in sides {
            let t = sample.yRatio
            let expected = RGBAColor(
                r: topColor.r + (bottomColor.r - topColor.r) * t,
                g: topColor.g + (bottomColor.g - topColor.g) * t,
                b: topColor.b + (bottomColor.b - topColor.b) * t,
            )
            total += sample.color.distanceSquared(to: expected)
            count += 1
        }
        return count > 0 ? total / Double(count) : 0
    }
}
