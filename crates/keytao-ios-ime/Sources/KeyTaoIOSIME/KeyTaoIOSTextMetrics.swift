import CoreGraphics
import CoreText
import Foundation
import UIKit

/// Cached optical ink metrics for a concrete `UIFont` instance.
///
/// Font files can declare arbitrary ascent, descent, or line-gap tables that do
/// not match the rendered shapes of their glyphs. Sizing and vertical placement
/// therefore derive from the real CoreText image bounds of reference glyphs
/// (`"国"` for visual center and `"AgypÉÅ国"` for the full vertical envelope),
/// measured once per typeface and point size.
struct KeyTaoInkMetrics: Equatable {
    /// Distance from baseline up to the topmost ink pixel of the reference envelope.
    let inkAscent: CGFloat
    /// Distance from baseline down to the bottommost ink pixel of the reference envelope.
    let inkDescent: CGFloat
    /// Visual center of `"国"` above the baseline (positive upward).
    let centerMid: CGFloat
    /// Preferred visual anchor above the baseline: halfway toward the envelope
    /// center, clamped near `centerMid` so `"国"` stays well within 6% of box center
    /// while matching native Apple font baselines within 1 px.
    let anchorMid: CGFloat

    var inkHeight: CGFloat { max(1, inkAscent + inkDescent) }

    /// Minimum box height that fits the full ink envelope while keeping `"国"`
    /// within `maxCenterShiftFraction` of the box center.
    func requiredBoxHeight(forPointSize pointSize: CGFloat, maxCenterShiftFraction: CGFloat = 0.025) -> CGFloat {
        let maxShift = max(0, maxCenterShiftFraction * pointSize)
        let topHalf = max(0, inkAscent - centerMid - maxShift)
        let botHalf = max(0, inkDescent + centerMid - maxShift)
        return max(inkHeight, 2 * topHalf, 2 * botHalf)
    }
}

struct KeyTaoFittedTextPlacement {
    let font: UIFont
    let metrics: KeyTaoInkMetrics
    /// Baseline Y relative to the top of the box (`rect.minY + baselineOffsetFromTop`).
    let baselineOffsetFromTop: CGFloat
}

enum KeyTaoIOSTextMetrics {
    private struct CacheKey: Hashable {
        let fontName: String
        let sizeTenths: Int
        let ascentHundredths: Int
        let descentHundredths: Int
        let capHundredths: Int
    }

    private struct FittedFontCacheKey: Hashable {
        let text: String
        let fontName: String
        let sizeTenths: Int
        let widthTenths: Int
        let heightTenths: Int
        let minSizeTenths: Int
    }

    private struct WidthCacheKey: Hashable {
        let text: String
        let fontName: String
        let sizeTenths: Int
    }

    private struct LineCacheKey: Hashable {
        let text: String
        let fontName: String
        let sizeTenths: Int
        let rgba: UInt32
        let truncSpec: Int
    }

    private struct CachedLine {
        let line: CTLine
        let width: CGFloat
    }

    private static let lock = NSLock()
    private static var cache: [CacheKey: KeyTaoInkMetrics] = [:]
    private static let maxCacheEntries = 256
    private static var fittedFontCache: [FittedFontCacheKey: CGFloat] = [:]
    private static let maxFittedFontCacheEntries = 256
    private static var widthCache: [WidthCacheKey: CGFloat] = [:]
    private static let maxWidthCacheEntries = 384
    private static var lineCache: [LineCacheKey: CachedLine] = [:]
    private static let maxLineCacheEntries = 384
    private(set) static var uncachedMeasureCount = 0
    private(set) static var uncachedFittedFontCount = 0
    private(set) static var uncachedLineCreateCount = 0

    static func clearCaches() {
        lock.lock()
        cache.removeAll(keepingCapacity: false)
        fittedFontCache.removeAll(keepingCapacity: false)
        widthCache.removeAll(keepingCapacity: false)
        lineCache.removeAll(keepingCapacity: false)
        lock.unlock()
    }

    private static func packRGBA(_ color: UIColor) -> UInt32 {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        if color.getRed(&r, green: &g, blue: &b, alpha: &a) {
            let ri = UInt32(max(0, min(255, Int((r * 255.0).rounded()))))
            let gi = UInt32(max(0, min(255, Int((g * 255.0).rounded()))))
            let bi = UInt32(max(0, min(255, Int((b * 255.0).rounded()))))
            let ai = UInt32(max(0, min(255, Int((a * 255.0).rounded()))))
            return (ri << 24) | (gi << 16) | (bi << 8) | ai
        }
        return UInt32(truncatingIfNeeded: color.hash)
    }
    private static let measurementContext: CGContext? = {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        return CGContext(
            data: nil,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
    }()

    static func isIconFont(_ font: UIFont) -> Bool {
        font.fontName == "KeyTaoIcons" || font.familyName == "KeyTaoIcons"
    }

    static func metrics(for font: UIFont) -> KeyTaoInkMetrics {
        let key = CacheKey(
            fontName: font.fontName,
            sizeTenths: Int((font.pointSize * 10).rounded()),
            ascentHundredths: Int((font.ascender * 100).rounded()),
            descentHundredths: Int((font.descender * 100).rounded()),
            capHundredths: Int((font.capHeight * 100).rounded())
        )
        lock.lock()
        if let hit = cache[key] {
            lock.unlock()
            return hit
        }
        let measured = measureUncached(font)
        uncachedMeasureCount += 1
        if cache.count >= maxCacheEntries {
            cache.removeAll(keepingCapacity: true)
        }
        cache[key] = measured
        lock.unlock()
        return measured
    }

    private static func measureUncached(_ font: UIFont) -> KeyTaoInkMetrics {
        let pointSize = max(1, font.pointSize)
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        let centerLine = CTLineCreateWithAttributedString(NSAttributedString(string: "国", attributes: attrs))
        let envLine = CTLineCreateWithAttributedString(NSAttributedString(string: "AgypÉÅ国", attributes: attrs))

        let centerBounds = CTLineGetImageBounds(centerLine, measurementContext)
        let envBounds = CTLineGetImageBounds(envLine, measurementContext)

        let validCenter = !centerBounds.isNull && !centerBounds.isEmpty && centerBounds.height.isFinite
        let validEnv = !envBounds.isNull && !envBounds.isEmpty && envBounds.height.isFinite

        let fallbackAscent = pointSize * 0.85
        let fallbackDescent = pointSize * 0.20

        let centerMaxY = validCenter ? centerBounds.maxY : fallbackAscent
        let centerMinY = validCenter ? centerBounds.minY : -fallbackDescent * 0.5
        let envMaxY = validEnv ? envBounds.maxY : fallbackAscent
        let envMinY = validEnv ? envBounds.minY : -fallbackDescent

        let inkAscent = max(envMaxY, centerMaxY, pointSize * 0.2)
        let inkDescent = max(-envMinY, -centerMinY, 0)
        let centerMid = (centerMaxY + centerMinY) * 0.5

        return KeyTaoInkMetrics(
            inkAscent: inkAscent,
            inkDescent: inkDescent,
            centerMid: centerMid,
            anchorMid: centerMid
        )
    }

    /// Fits `font` vertically into `boxHeight` using cached ink bounds and
    /// computes the exact baseline offset from the box top.
    static func placement(
        for font: UIFont,
        boxHeight: CGFloat,
        minPointSize: CGFloat = 5
    ) -> KeyTaoFittedTextPlacement {
        let height = max(1, boxHeight)
        var currentFont = font
        var m = metrics(for: currentFont)

        let needed = m.requiredBoxHeight(forPointSize: currentFont.pointSize)
        if needed > height {
            // Leave a tiny edge margin so anti-aliased pixels stay strictly inside the box.
            let target = max(1, height - min(1.0, height * 0.04))
            var scaledSize = max(minPointSize, floor(currentFont.pointSize * (target / needed) * 2) / 2)
            if scaledSize < currentFont.pointSize {
                currentFont = currentFont.withSize(scaledSize)
                m = metrics(for: currentFont)
                let recheck = m.requiredBoxHeight(forPointSize: currentFont.pointSize)
                if recheck > height, currentFont.pointSize > minPointSize {
                    scaledSize = max(minPointSize, floor(currentFont.pointSize * (target / recheck) * 2) / 2)
                    currentFont = currentFont.withSize(scaledSize)
                    m = metrics(for: currentFont)
                }
            }
        }

        let ideal = height * 0.5 + m.anchorMid
        let minBaseline = m.inkAscent
        let maxBaseline = height - m.inkDescent
        let baseline: CGFloat
        if minBaseline <= maxBaseline {
            baseline = min(max(ideal, minBaseline), maxBaseline)
        } else {
            baseline = (minBaseline + maxBaseline) * 0.5
        }
        return KeyTaoFittedTextPlacement(
            font: currentFont,
            metrics: m,
            baselineOffsetFromTop: baseline
        )
    }

    /// Shrinks `font` if needed so its ink height fits inside `maxHeight`.
    static func fittedFont(_ font: UIFont, maxHeight: CGFloat, minPointSize: CGFloat = 5) -> UIFont {
        guard maxHeight > 0, !isIconFont(font) else { return font }
        return placement(for: font, boxHeight: maxHeight, minPointSize: minPointSize).font
    }

    /// Shrinks `font` so `text` fits both `rect.width` and `rect.height` using ink bounds.
    static func fittedFont(_ text: String, font: UIFont, in rect: CGRect, minPointSize: CGFloat = 5) -> UIFont {
        guard rect.width > 0, rect.height > 0 else { return font }
        if isIconFont(font) {
            let size = (text as NSString).size(withAttributes: [.font: font])
            let scale = min(1, rect.width / max(1, size.width), rect.height / max(1, size.height))
            return font.withSize(max(minPointSize, font.pointSize * max(0.01, scale)))
        }
        let cacheKey = FittedFontCacheKey(
            text: text,
            fontName: font.fontName,
            sizeTenths: Int((font.pointSize * 10).rounded()),
            widthTenths: Int((rect.width * 10).rounded()),
            heightTenths: Int((rect.height * 10).rounded()),
            minSizeTenths: Int((minPointSize * 10).rounded())
        )
        lock.lock()
        if let cachedSize = fittedFontCache[cacheKey] {
            lock.unlock()
            return cachedSize == font.pointSize ? font : font.withSize(cachedSize)
        }
        lock.unlock()

        var current = placement(for: font, boxHeight: rect.height, minPointSize: minPointSize).font
        // Skip CoreText width measurement when a single scalar already fits comfortably by nominal em size.
        if text.unicodeScalars.count > 1 || current.pointSize * 1.15 > rect.width {
            let width = measureWidth(text, font: current)
            if width > rect.width, current.pointSize > minPointSize {
                let scale = rect.width / max(1, width)
                let nextSize = max(minPointSize, floor(current.pointSize * scale * 2) / 2)
                current = current.withSize(nextSize)
            }
        }
        lock.lock()
        uncachedFittedFontCount += 1
        if fittedFontCache.count >= maxFittedFontCacheEntries {
            fittedFontCache.removeAll(keepingCapacity: true)
        }
        fittedFontCache[cacheKey] = current.pointSize
        lock.unlock()
        return current
    }

    static func measureWidth(_ text: String, font: UIFont) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        let key = WidthCacheKey(
            text: text,
            fontName: font.fontName,
            sizeTenths: Int((font.pointSize * 10).rounded())
        )
        lock.lock()
        if let hit = widthCache[key] {
            lock.unlock()
            return hit
        }
        lock.unlock()
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        lock.lock()
        if widthCache.count >= maxWidthCacheEntries {
            widthCache.removeAll(keepingCapacity: true)
        }
        widthCache[key] = width
        lock.unlock()
        return width
    }

    /// Draws single-line text vertically centered by ink inside `rect` (or
    /// preserving legacy icon placement when `font` is `KeyTaoIcons`).
    /// Returns the drawn typographic width.
    @discardableResult
    static func drawText(
        _ text: String,
        in rect: CGRect,
        color: UIColor,
        font: UIFont,
        alignment: NSTextAlignment,
        truncation: NSLineBreakMode? = nil,
        minPointSize: CGFloat = 5
    ) -> CGFloat {
        guard !text.isEmpty, rect.height > 0 else { return 0 }
        if isIconFont(font) {
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = alignment
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: color,
                .paragraphStyle: paragraph,
            ]
            let size = (text as NSString).size(withAttributes: attributes)
            let x: CGFloat
            switch alignment {
            case .left: x = rect.minX
            case .right: x = rect.maxX - size.width
            default: x = rect.midX - size.width * 0.5
            }
            (text as NSString).draw(at: CGPoint(x: x, y: rect.midY - size.height * 0.5), withAttributes: attributes)
            return size.width
        }

        let placed = placement(for: font, boxHeight: rect.height, minPointSize: minPointSize)
        let baselineY = rect.minY + placed.baselineOffsetFromTop
        return drawTextAtBaseline(
            text,
            rect: rect,
            baselineY: baselineY,
            color: color,
            font: placed.font,
            alignment: alignment,
            truncation: truncation
        )
    }

    /// Draws single-line text at an explicit `baselineY` using CoreText so
    /// font-declared ascent/descent/leading never shift or clip glyphs.
    @discardableResult
    static func drawTextAtBaseline(
        _ text: String,
        rect: CGRect,
        baselineY: CGFloat,
        color: UIColor,
        font: UIFont,
        alignment: NSTextAlignment,
        truncation: NSLineBreakMode? = nil
    ) -> CGFloat {
        guard !text.isEmpty, let context = UIGraphicsGetCurrentContext() else { return 0 }
        let rgba = packRGBA(color)
        let truncSpec: Int
        if let truncation, rect.width > 0 {
            let modeCode: Int
            switch truncation {
            case .byTruncatingHead: modeCode = 1
            case .byTruncatingMiddle: modeCode = 2
            default: modeCode = 3
            }
            truncSpec = (modeCode << 22) | max(1, Int((rect.width * 10).rounded()))
        } else {
            truncSpec = 0
        }
        let cacheKey = LineCacheKey(
            text: text,
            fontName: font.fontName,
            sizeTenths: Int((font.pointSize * 10).rounded()),
            rgba: rgba,
            truncSpec: truncSpec
        )
        let line: CTLine
        let drawnWidth: CGFloat
        lock.lock()
        let cached = lineCache[cacheKey]
        lock.unlock()
        if let cached {
            line = cached.line
            drawnWidth = cached.width
        } else {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: color,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color.cgColor,
            ]
            let fullLine = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
            let fullWidth = CGFloat(CTLineGetTypographicBounds(fullLine, nil, nil, nil))

            if let truncation, rect.width > 0, fullWidth > rect.width {
                let ctType: CTLineTruncationType
                switch truncation {
                case .byTruncatingHead: ctType = .start
                case .byTruncatingMiddle: ctType = .middle
                default: ctType = .end
                }
                let token = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attrs))
                if let truncated = CTLineCreateTruncatedLine(fullLine, Double(rect.width), ctType, token) {
                    line = truncated
                    drawnWidth = CGFloat(CTLineGetTypographicBounds(truncated, nil, nil, nil))
                } else {
                    // Even "…" is wider than rect.width: draw nothing rather than overflow.
                    return 0
                }
            } else {
                line = fullLine
                drawnWidth = fullWidth
            }
            lock.lock()
            uncachedLineCreateCount += 1
            if lineCache.count >= maxLineCacheEntries {
                lineCache.removeAll(keepingCapacity: true)
            }
            lineCache[cacheKey] = CachedLine(line: line, width: drawnWidth)
            lock.unlock()
        }

        let x: CGFloat
        switch alignment {
        case .left: x = rect.minX
        case .right: x = rect.maxX - drawnWidth
        default: x = rect.midX - drawnWidth * 0.5
        }

        context.saveGState()
        if truncation != nil, rect.width > 0 {
            context.clip(to: CGRect(x: rect.minX, y: rect.minY - 2, width: rect.width, height: rect.height + 4))
        }
        context.textMatrix = .identity
        context.translateBy(x: x, y: baselineY)
        context.scaleBy(x: 1, y: -1)
        CTLineDraw(line, context)
        context.restoreGState()
        return drawnWidth
    }

    /// Draws an `NSAttributedString` (for example text mixed with an icon font
    /// run) centered vertically by the primary font's ink metrics inside `rect`.
    @discardableResult
    static func drawAttributedLine(
        _ attributed: NSAttributedString,
        primaryFont: UIFont,
        in rect: CGRect,
        alignment: NSTextAlignment = .center
    ) -> CGFloat {
        guard attributed.length > 0, rect.height > 0, let context = UIGraphicsGetCurrentContext() else { return 0 }
        let placed = placement(for: primaryFont, boxHeight: rect.height)
        let scaled: NSAttributedString
        if abs(placed.font.pointSize - primaryFont.pointSize) > 0.01 {
            let ratio = placed.font.pointSize / max(1, primaryFont.pointSize)
            let mutable = NSMutableAttributedString(attributedString: attributed)
            mutable.enumerateAttribute(.font, in: NSRange(location: 0, length: mutable.length)) { value, range, _ in
                if let runFont = value as? UIFont {
                    mutable.addAttribute(.font, value: runFont.withSize(max(5, runFont.pointSize * ratio)), range: range)
                }
            }
            scaled = mutable
        } else {
            scaled = attributed
        }
        let line = CTLineCreateWithAttributedString(scaled)
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let x: CGFloat
        switch alignment {
        case .left: x = rect.minX
        case .right: x = rect.maxX - width
        default: x = rect.midX - width * 0.5
        }
        let baselineY = rect.minY + placed.baselineOffsetFromTop
        context.saveGState()
        if rect.width > 0, width > rect.width {
            context.clip(to: CGRect(x: rect.minX, y: rect.minY - 2, width: rect.width, height: rect.height + 4))
        }
        context.textMatrix = .identity
        context.translateBy(x: x, y: baselineY)
        context.scaleBy(x: 1, y: -1)
        CTLineDraw(line, context)
        context.restoreGState()
        return width
    }
}
