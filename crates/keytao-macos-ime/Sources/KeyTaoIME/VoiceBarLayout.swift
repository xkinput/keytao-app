import Cocoa
import CoreText

/// Constants, color contrast rules, icon paths, layout, and screen placement
/// mirrored from `crates/keytao-theme/src/voice_bar.rs`.
///
/// `test-voice.sh` parses `crates/keytao-theme/src/voice_bar.rs` and asserts
/// every mirrored constant and wording matches so they cannot drift.
enum VoiceBarMetrics {
    static let barHeight: CGFloat = 38.0
    static let barMaxWidth: CGFloat = 420.0
    static let barPaddingX: CGFloat = 10.0
    static let barItemGap: CGFloat = 9.0

    static let iconSize: CGFloat = 18.0
    static let iconViewBox: CGFloat = 24.0
    static let iconStrokeWidth: CGFloat = 1.75
    static let iconLevelGap: CGFloat = 6.0

    static let levelBarCount: Int = 4
    static let levelBarWidth: CGFloat = 3.0
    static let levelBarGap: CGFloat = 2.0
    static let levelBarRadius: CGFloat = 2.0
    static let levelBarMinHeight: CGFloat = 4.0
    static let levelBarMaxHeight: CGFloat = 16.0
    static let levelBarReducedHeight: CGFloat = 10.0
    static let levelBarCycleSeconds: Double = 1.0
    static let levelBarDelaysSeconds: [Double] = [0.0, 0.17, 0.33, 0.08]

    static let textFadeLeftWidth: CGFloat = 26.0

    static let buttonFontSize: CGFloat = 13.0
    static let buttonPaddingX: CGFloat = 10.0
    static let buttonPaddingY: CGFloat = 4.0
    static let buttonMarginRight: CGFloat = -3.0
    static let buttonRadiusFactor: CGFloat = 0.55

    static let caretGapY: CGFloat = 8.0
    static let spinnerPeriodSeconds: Double = 0.8
    static let fadeDurationMs: Int = 140
    static let fadeDurationSeconds: TimeInterval = 0.140
    static let fadeSlidePx: CGFloat = 3.0
    static let voiceModelDownloadURI: String = "keytao://ime/voice"

    static let minTextContrast: Double = 4.5
    static let minAccentContrast: Double = 2.2
}

enum VoiceBarIcon: Equatable {
    case microphone
    case loader
    case microphoneOff
    case download
}

enum VoiceBarButtonAction: Equatable {
    case openSettings
    case openModelDownload
}

struct VoiceBarErrorSpec: Equatable {
    let icon: VoiceBarIcon?
    let text: String
    let buttonLabel: String?
    let buttonAction: VoiceBarButtonAction?

    static func forPhase(_ phase: VoicePhase) -> VoiceBarErrorSpec? {
        switch phase {
        case .noPermission:
            return VoiceBarErrorSpec(
                icon: .microphoneOff,
                text: "没有麦克风权限",
                buttonLabel: "去开启",
                buttonAction: .openSettings
            )
        case .noModel:
            return VoiceBarErrorSpec(
                icon: .download,
                text: "还没有语音模型",
                buttonLabel: "去下载",
                buttonAction: .openModelDownload
            )
        case .noMicrophone:
            return VoiceBarErrorSpec(
                icon: .microphoneOff,
                text: "没有找到麦克风",
                buttonLabel: nil,
                buttonAction: nil
            )
        case .failed:
            return VoiceBarErrorSpec(
                icon: nil,
                text: "没有识别成功",
                buttonLabel: nil,
                buttonAction: nil
            )
        case .hidden, .starting, .listening, .converting:
            return nil
        }
    }
}

struct VoiceBarResolvedColors: Equatable {
    let effectiveBackground: ThemeColor
    let foreground: ThemeColor
    let accent: ThemeColor
    let buttonBackground: ThemeColor
    let buttonForeground: ThemeColor
}

struct VoiceBarComputedLayout: Equatable {
    let size: NSSize
    let cornerRadius: CGFloat
    let fontSize: CGFloat
    let icon: VoiceBarIcon?
    let iconFrame: NSRect?
    let showsLevelBars: Bool
    let levelBarsFrame: NSRect?
    let text: String?
    let textClipFrame: NSRect?
    let textWidth: CGFloat
    let textOverflow: Bool
    let fadeLeftWidth: CGFloat
    let buttonLabel: String?
    let buttonAction: VoiceBarButtonAction?
    let buttonFrame: NSRect?
    let buttonCornerRadius: CGFloat
    let colors: VoiceBarResolvedColors
}

enum VoiceBarLayoutEngine {
    static func levelBarHeights(level: Float, timeSeconds: Double, reduceMotion: Bool) -> [CGFloat] {
        if reduceMotion {
            return Array(repeating: VoiceBarMetrics.levelBarReducedHeight, count: VoiceBarMetrics.levelBarCount)
        }
        let clamped = level.isFinite ? CGFloat(min(max(level, 0), 1)) : 0
        let amplitude = (VoiceBarMetrics.levelBarMaxHeight - VoiceBarMetrics.levelBarMinHeight)
            * (0.25 + 0.75 * clamped)
        let cycle = VoiceBarMetrics.levelBarCycleSeconds
        return (0..<VoiceBarMetrics.levelBarCount).map { i in
            let raw = (timeSeconds + VoiceBarMetrics.levelBarDelaysSeconds[i]).truncatingRemainder(dividingBy: cycle)
            let wrapped = raw < 0 ? raw + cycle : raw
            let phase = wrapped / cycle
            let triangle = phase < 0.5 ? phase * 2.0 : (1.0 - phase) * 2.0
            let eased = triangle * triangle * (3.0 - 2.0 * triangle)
            return VoiceBarMetrics.levelBarMinHeight + amplitude * CGFloat(eased)
        }
    }

    static func resolveColors(theme: ImeTheme) -> VoiceBarResolvedColors {
        let effectiveBg = effectiveBackground(theme: theme)
        let fg = readableInk(preferred: theme.candidate.foreground, background: effectiveBg)
        let accent = panelAccentColor(theme: theme)
        let (btnBg, btnFg) = buttonColors(accent: accent)
        return VoiceBarResolvedColors(
            effectiveBackground: effectiveBg,
            foreground: fg,
            accent: accent,
            buttonBackground: btnBg,
            buttonForeground: btnFg
        )
    }

    static func layout(
        theme: ImeTheme,
        phase: VoicePhase,
        text rawText: String,
        measureText: (String, CGFloat) -> NSSize
    ) -> VoiceBarComputedLayout? {
        guard phase != .hidden else { return nil }

        let barH = VoiceBarMetrics.barHeight
        let maxW = VoiceBarMetrics.barMaxWidth
        let padX = VoiceBarMetrics.barPaddingX
        let itemGap = VoiceBarMetrics.barItemGap
        let iconSize = VoiceBarMetrics.iconSize
        let iconLevelGap = VoiceBarMetrics.iconLevelGap
        let cornerRadius = min(theme.panel.cornerRadius, barH * 0.5)
        let colors = resolveColors(theme: theme)

        let fontSize: CGFloat
        if theme.font.size.isFinite && theme.font.size > 0 {
            fontSize = min(max(theme.font.size, 12.0), 22.0)
        } else {
            fontSize = 15.0
        }

        let iconKind: VoiceBarIcon?
        let hasLevels: Bool
        let textStr: String
        let buttonLabel: String?
        let buttonAction: VoiceBarButtonAction?

        switch phase {
        case .hidden:
            return nil
        case .starting:
            iconKind = .loader
            hasLevels = false
            textStr = ""
            buttonLabel = nil
            buttonAction = nil
        case .listening:
            iconKind = .microphone
            hasLevels = true
            textStr = rawText
            buttonLabel = nil
            buttonAction = nil
        case .converting:
            iconKind = .loader
            hasLevels = false
            textStr = rawText
            buttonLabel = nil
            buttonAction = nil
        default:
            guard let spec = VoiceBarErrorSpec.forPhase(phase) else { return nil }
            iconKind = spec.icon
            hasLevels = false
            if phase == .noModel && !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                textStr = rawText
            } else {
                textStr = spec.text
            }
            buttonLabel = spec.buttonLabel
            buttonAction = spec.buttonAction
        }

        let btnFontSize = VoiceBarMetrics.buttonFontSize
        var btnWidth: CGFloat = 0
        var btnHeight: CGFloat = 0
        var btnRadius: CGFloat = 0
        if let label = buttonLabel {
            let measured = measureText(label, btnFontSize)
            let tw = max(0, measured.width.isFinite ? measured.width : 0)
            let th = max(btnFontSize, measured.height.isFinite ? measured.height : 0)
            btnWidth = tw + VoiceBarMetrics.buttonPaddingX * 2.0
            btnHeight = min(th + VoiceBarMetrics.buttonPaddingY * 2.0, max(1.0, barH - 6.0))
            btnRadius = min(cornerRadius * VoiceBarMetrics.buttonRadiusFactor, btnHeight * 0.5)
        }

        let levelGroupW: CGFloat = hasLevels
            ? CGFloat(VoiceBarMetrics.levelBarCount) * VoiceBarMetrics.levelBarWidth
                + CGFloat(max(0, VoiceBarMetrics.levelBarCount - 1)) * VoiceBarMetrics.levelBarGap
            : 0
        let leadingW: CGFloat
        switch (iconKind != nil, hasLevels) {
        case (true, true): leadingW = iconSize + iconLevelGap + levelGroupW
        case (true, false): leadingW = iconSize
        case (false, true): leadingW = levelGroupW
        case (false, false): leadingW = 0
        }

        let hasText = !textStr.isEmpty
        var measuredTextW: CGFloat = 0
        if hasText {
            let measured = measureText(textStr, fontSize)
            measuredTextW = max(0, measured.width.isFinite ? measured.width : 0)
        }

        let rightPad = buttonLabel != nil ? max(0, padX + VoiceBarMetrics.buttonMarginRight) : padX
        let leadingGap: CGFloat = (leadingW > 0 && (hasText || buttonLabel != nil)) ? itemGap : 0
        let trailingGap: CGFloat = (hasText && buttonLabel != nil) ? itemGap : 0

        let fixedW = padX + leadingW + leadingGap + trailingGap + btnWidth + rightPad
        let availableTextW = max(0, maxW - fixedW)
        let slotTextW = hasText ? min(measuredTextW, availableTextW) : 0
        let barW = min(fixedW + slotTextW, maxW)

        var cursorX = padX
        var iconFrame: NSRect?
        if iconKind != nil {
            iconFrame = NSRect(x: cursorX, y: (barH - iconSize) * 0.5, width: iconSize, height: iconSize)
            cursorX += iconSize
            if hasLevels { cursorX += iconLevelGap }
        }

        var levelBarsFrame: NSRect?
        if hasLevels {
            levelBarsFrame = NSRect(
                x: cursorX,
                y: (barH - VoiceBarMetrics.iconSize) * 0.5,
                width: levelGroupW,
                height: VoiceBarMetrics.iconSize
            )
            cursorX += levelGroupW
        }

        if leadingGap > 0 { cursorX += leadingGap }

        var textClipFrame: NSRect?
        var textOverflow = false
        var fadeLeftWidth: CGFloat = 0
        if hasText {
            textClipFrame = NSRect(x: cursorX, y: 0, width: slotTextW, height: barH)
            textOverflow = measuredTextW > slotTextW + 0.25
            fadeLeftWidth = textOverflow ? min(VoiceBarMetrics.textFadeLeftWidth, slotTextW) : 0
            cursorX += slotTextW
        }

        if trailingGap > 0 { cursorX += trailingGap }

        var buttonFrame: NSRect?
        if buttonLabel != nil {
            buttonFrame = NSRect(x: cursorX, y: (barH - btnHeight) * 0.5, width: btnWidth, height: btnHeight)
        }

        return VoiceBarComputedLayout(
            size: NSSize(width: barW, height: barH),
            cornerRadius: cornerRadius,
            fontSize: fontSize,
            icon: iconKind,
            iconFrame: iconFrame,
            showsLevelBars: hasLevels,
            levelBarsFrame: levelBarsFrame,
            text: hasText ? textStr : nil,
            textClipFrame: textClipFrame,
            textWidth: measuredTextW,
            textOverflow: textOverflow,
            fadeLeftWidth: fadeLeftWidth,
            buttonLabel: buttonLabel,
            buttonAction: buttonAction,
            buttonFrame: buttonFrame,
            buttonCornerRadius: btnRadius,
            colors: colors
        )
    }

    /// Places the voice bar 8 px below `caret` in AppKit bottom-up screen coordinates,
    /// flipping above `caret` when there is not enough room below, clamped inside `workArea`.
    static func place(caret: NSRect, barSize: NSSize, workArea: NSRect) -> NSPoint {
        let gap = VoiceBarMetrics.caretGapY
        let barW = max(0, barSize.width)
        let barH = max(0, barSize.height)

        let maxX = max(workArea.minX, workArea.maxX - barW)
        let x = min(max(caret.minX, workArea.minX), maxX)

        let belowY = caret.minY - gap - barH
        let aboveY = caret.maxY + gap
        let maxY = max(workArea.minY, workArea.maxY - barH)

        let y: CGFloat
        if belowY >= workArea.minY {
            y = min(belowY, maxY)
        } else if aboveY + barH <= workArea.maxY {
            y = max(aboveY, workArea.minY)
        } else {
            let spaceBelow = caret.minY - workArea.minY
            let spaceAbove = workArea.maxY - caret.maxY
            let preferred = spaceAbove > spaceBelow ? aboveY : belowY
            y = min(max(preferred, workArea.minY), maxY)
        }
        return NSPoint(x: x, y: y)
    }

    /// Computes the CoreGraphics baseline Y inside a bottom-up box of height `boxHeight`
    /// such that the visual ink of `"国"` is vertically centered (cached per font & size).
    static func inkCenteredBaselineY(font: NSFont, inHeight boxHeight: CGFloat) -> CGFloat {
        ThemeFontInkMetrics.metrics(for: font).centeredBaselineY(inHeight: boxHeight)
    }

    /// Fits `font` into a fixed-height box so descenders and accents stay inside
    /// and `"国"` stays vertically centered.
    static func fittedFontAndBaseline(
        font: NSFont,
        inHeight boxHeight: CGFloat
    ) -> (font: NSFont, baselineY: CGFloat) {
        let fitted = ThemeFontInkMetrics.fit(font: font, inHeight: boxHeight, minPad: 1.5)
        return (fitted.font, fitted.baselineY)
    }

    static func measureSingleLineText(_ text: String, font: NSFont) -> NSSize {
        let attr = NSAttributedString(string: text, attributes: [.font: font])
        let line = CTLineCreateWithAttributedString(attr)
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let inkHeight = ThemeFontInkMetrics.metrics(for: font).lineHeight
        return NSSize(width: ceil(width), height: inkHeight)
    }

    // MARK: - Icon CGPath construction (exact mirror of voice_bar.rs 24×24 viewBox)

    /// Builds a `CGPath` for `icon` scaled into `size×size` in AppKit bottom-up coordinates.
    static func iconPath(_ icon: VoiceBarIcon, size: CGFloat) -> CGPath {
        let scale = size / VoiceBarMetrics.iconViewBox
        let path = CGMutablePath()
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: x * scale, y: (VoiceBarMetrics.iconViewBox - y) * scale)
        }
        func move(_ x: CGFloat, _ y: CGFloat) { path.move(to: pt(x, y)) }
        func line(_ x: CGFloat, _ y: CGFloat) { path.addLine(to: pt(x, y)) }
        func arc(
            from: (Double, Double),
            to: (Double, Double),
            rx: Double,
            ry: Double,
            largeArc: Bool,
            sweep: Bool
        ) {
            for seg in svgArcCubics(from: from, to: to, rxIn: rx, ryIn: ry, largeArc: largeArc, sweep: sweep) {
                path.addCurve(
                    to: pt(CGFloat(seg.x), CGFloat(seg.y)),
                    control1: pt(CGFloat(seg.x1), CGFloat(seg.y1)),
                    control2: pt(CGFloat(seg.x2), CGFloat(seg.y2))
                )
            }
        }

        switch icon {
        case .microphone:
            move(9, 5)
            arc(from: (9, 5), to: (15, 5), rx: 3, ry: 3, largeArc: false, sweep: true)
            line(15, 10)
            arc(from: (15, 10), to: (9, 10), rx: 3, ry: 3, largeArc: false, sweep: true)
            path.closeSubpath()
            move(5, 10)
            arc(from: (5, 10), to: (19, 10), rx: 7, ry: 7, largeArc: false, sweep: false)
            move(8, 21)
            line(16, 21)
            move(12, 17)
            line(12, 21)

        case .loader:
            move(12, 3)
            arc(from: (12, 3), to: (21, 12), rx: 9, ry: 9, largeArc: true, sweep: false)

        case .microphoneOff:
            move(3, 3)
            line(21, 21)
            move(9, 5)
            arc(from: (9, 5), to: (15, 5), rx: 3, ry: 3, largeArc: false, sweep: true)
            line(15, 10)
            arc(from: (15, 10), to: (14.87, 10.87), rx: 3, ry: 3, largeArc: false, sweep: true)
            move(12.87, 12.87)
            arc(from: (12.87, 12.87), to: (9, 10), rx: 3, ry: 3, largeArc: false, sweep: true)
            line(9, 9)
            move(5, 10)
            arc(from: (5, 10), to: (15.85, 15.85), rx: 7, ry: 7, largeArc: false, sweep: false)
            move(17.85, 13.85)
            arc(from: (17.85, 13.85), to: (19, 10), rx: 7, ry: 7, largeArc: false, sweep: false)
            move(8, 21)
            line(16, 21)
            move(12, 17)
            line(12, 21)

        case .download:
            move(4, 17)
            line(4, 19)
            arc(from: (4, 19), to: (6, 21), rx: 2, ry: 2, largeArc: false, sweep: false)
            line(18, 21)
            arc(from: (18, 21), to: (20, 19), rx: 2, ry: 2, largeArc: false, sweep: false)
            line(20, 17)
            move(7, 11)
            line(12, 16)
            line(17, 11)
            move(12, 4)
            line(12, 16)
        }
        return path
    }

    private struct CubicSeg {
        let x1, y1, x2, y2, x, y: Double
    }

    /// W3C SVG 1.1 F.6.5/F.6.6 elliptical arc to cubic Bezier conversion (x-rotation = 0).
    private static func svgArcCubics(
        from: (Double, Double),
        to: (Double, Double),
        rxIn: Double,
        ryIn: Double,
        largeArc: Bool,
        sweep: Bool
    ) -> [CubicSeg] {
        let (x1, y1) = from
        let (x2, y2) = to
        if abs(x1 - x2) < 1e-6 && abs(y1 - y2) < 1e-6 { return [] }
        var rx = abs(rxIn)
        var ry = abs(ryIn)
        let dx2 = (x1 - x2) * 0.5
        let dy2 = (y1 - y2) * 0.5
        let lambda = (dx2 * dx2) / (rx * rx) + (dy2 * dy2) / (ry * ry)
        if lambda > 1.0 {
            let s = sqrt(lambda)
            rx *= s
            ry *= s
        }
        let num = max(0, rx * rx * ry * ry - rx * rx * dy2 * dy2 - ry * ry * dx2 * dx2)
        let den = rx * rx * dy2 * dy2 + ry * ry * dx2 * dx2
        let coef = (largeArc == sweep ? -1.0 : 1.0) * (den > 1e-12 ? sqrt(num / den) : 0)
        let cxp = coef * (rx * dy2 / ry)
        let cyp = coef * -(ry * dx2 / rx)
        let cx = cxp + (x1 + x2) * 0.5
        let cy = cyp + (y1 + y2) * 0.5

        func vecAngle(_ ux: Double, _ uy: Double, _ vx: Double, _ vy: Double) -> Double {
            let dot = ux * vx + uy * vy
            let mag = sqrt((ux * ux + uy * uy) * (vx * vx + vy * vy))
            let cosA = mag > 1e-12 ? min(max(dot / mag, -1.0), 1.0) : 1.0
            let sign = (ux * vy - uy * vx) < 0 ? -1.0 : 1.0
            return sign * acos(cosA)
        }

        let ux = (dx2 - cxp) / rx
        let uy = (dy2 - cyp) / ry
        let vx = (-dx2 - cxp) / rx
        let vy = (-dy2 - cyp) / ry
        let theta1 = vecAngle(1, 0, ux, uy)
        var dTheta = vecAngle(ux, uy, vx, vy)
        if !sweep && dTheta > 0 { dTheta -= 2 * .pi }
        if sweep && dTheta < 0 { dTheta += 2 * .pi }

        let segs = max(1, Int(ceil(abs(dTheta) / (.pi * 0.5))))
        let step = dTheta / Double(segs)
        let alpha = (4.0 / 3.0) * tan(step * 0.25)

        var result: [CubicSeg] = []
        result.reserveCapacity(segs)
        for i in 0..<segs {
            let t1 = theta1 + Double(i) * step
            let t2 = t1 + step
            let c1 = cos(t1), s1 = sin(t1)
            let c2 = cos(t2), s2 = sin(t2)
            result.append(CubicSeg(
                x1: cx + rx * (c1 - alpha * s1),
                y1: cy + ry * (s1 + alpha * c1),
                x2: cx + rx * (c2 + alpha * s2),
                y2: cy + ry * (s2 - alpha * c2),
                x: cx + rx * c2,
                y: cy + ry * s2
            ))
        }
        return result
    }

    // MARK: - Contrast & Color Resolution (mirrors crates/keytao-theme/src/voice_bar.rs)

    private static func effectiveBackground(theme: ImeTheme) -> ThemeColor {
        let backdrop: ThemeColor = theme.ui.effectiveColorScheme == .light
            ? ThemeColor(red: 255, green: 255, blue: 255, alpha: 255)
            : ThemeColor(red: 30, green: 32, blue: 40, alpha: 255)
        let bg = theme.panel.background
        if bg.alpha >= 255 { return bg }
        return mixColor(backdrop, bg, Double(max(0, bg.alpha)) / 255.0)
    }

    private static func readableInk(preferred: ThemeColor, background: ThemeColor) -> ThemeColor {
        if contrastRatio(background, preferred) >= VoiceBarMetrics.minTextContrast {
            return preferred
        }
        let black = ThemeColor(red: 0, green: 0, blue: 0, alpha: 255)
        let white = ThemeColor(red: 255, green: 255, blue: 255, alpha: 255)
        let base = ThemeColor(red: preferred.red, green: preferred.green, blue: preferred.blue, alpha: 255)
        let target = contrastRatio(background, black) > contrastRatio(background, white) ? black : white
        for step in 1...20 {
            let candidate = mixColor(base, target, Double(step) / 20.0)
            if contrastRatio(background, candidate) >= VoiceBarMetrics.minTextContrast {
                return candidate
            }
        }
        return target
    }

    /// The theme's accent for small marks on the panel (voice bar, AI card and
    /// AI window): the first accent candidate visible on the panel background.
    static func panelAccentColor(theme: ImeTheme) -> ThemeColor {
        let effectiveBg = effectiveBackground(theme: theme)
        let foreground = readableInk(preferred: theme.candidate.foreground, background: effectiveBg)
        let candidates: [ThemeColor?] = [
            theme.ui.accentColor,
            theme.candidate.selectedBorderColor,
            theme.candidate.selectedLabelColor,
            theme.candidate.selectedBackground,
            foreground,
        ]
        for case let candidate? in candidates {
            if candidate.alpha < 120 { continue }
            let solid = ThemeColor(red: candidate.red, green: candidate.green, blue: candidate.blue, alpha: 255)
            if contrastRatio(effectiveBg, solid) >= VoiceBarMetrics.minAccentContrast {
                return solid
            }
        }
        return ThemeColor(red: foreground.red, green: foreground.green, blue: foreground.blue, alpha: 255)
    }

    /// Soft accent-tinted background and readable foreground for the first
    /// suggestion of an unfocused habit card (mirrors `keytao_theme::ai_card::habit_first_option_colors`).
    static func habitFirstOptionColors(theme: ImeTheme) -> (background: ThemeColor, foreground: ThemeColor) {
        let effectiveBg = effectiveBackground(theme: theme)
        let accent = panelAccentColor(theme: theme)
        let isDark = relativeLuminance(effectiveBg) < 0.35
        let tintAlpha = isDark ? 62 : 42
        let softBg = ThemeColor(red: accent.red, green: accent.green, blue: accent.blue, alpha: tintAlpha)
        let renderedBg = mixColor(effectiveBg, softBg, Double(tintAlpha) / 255.0)
        let text = readableInk(preferred: accent, background: renderedBg)
        return (softBg, text)
    }

    private static func buttonColors(accent: ThemeColor) -> (ThemeColor, ThemeColor) {
        let white = ThemeColor(red: 255, green: 255, blue: 255, alpha: 255)
        let black = ThemeColor(red: 0, green: 0, blue: 0, alpha: 255)
        let whiteContrast = contrastRatio(accent, white)
        if whiteContrast >= VoiceBarMetrics.minTextContrast {
            return (accent, white)
        }
        if whiteContrast >= 3.2 {
            for step in 1...20 {
                let darkened = mixColor(accent, black, Double(step) / 20.0)
                if contrastRatio(darkened, white) >= VoiceBarMetrics.minTextContrast {
                    return (darkened, white)
                }
            }
        }
        let deepInk = ThemeColor(red: 0, green: 0, blue: 51, alpha: 255)
        let fg = contrastRatio(accent, deepInk) >= VoiceBarMetrics.minTextContrast ? deepInk : black
        return (accent, fg)
    }

    private static func mixColor(_ a: ThemeColor, _ b: ThemeColor, _ t: Double) -> ThemeColor {
        let w = min(max(t, 0), 1)
        func lerp(_ x: Int, _ y: Int) -> Int {
            Int((Double(x) + (Double(y) - Double(x)) * w).rounded())
        }
        return ThemeColor(
            red: min(max(lerp(a.red, b.red), 0), 255),
            green: min(max(lerp(a.green, b.green), 0), 255),
            blue: min(max(lerp(a.blue, b.blue), 0), 255),
            alpha: min(max(lerp(a.alpha, b.alpha), 0), 255)
        )
    }

    private static func relativeLuminance(_ c: ThemeColor) -> Double {
        func linear(_ channel: Int) -> Double {
            let v = Double(min(max(channel, 0), 255)) / 255.0
            return v <= 0.04045 ? (v / 12.92) : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(c.red) + 0.7152 * linear(c.green) + 0.0722 * linear(c.blue)
    }

    static func contrastRatio(_ a: ThemeColor, _ b: ThemeColor) -> Double {
        let la = relativeLuminance(a)
        let lb = relativeLuminance(b)
        let hi = max(la, lb)
        let lo = min(la, lb)
        return (hi + 0.05) / (lo + 0.05)
    }
}
