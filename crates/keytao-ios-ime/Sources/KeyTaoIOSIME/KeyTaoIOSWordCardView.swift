import UIKit

/// Single-row quick-add word card mounted directly on top of the keyboard extension.
/// Uses CoreGraphics + CoreText (`KeyTaoIOSTextMetrics`) so large text / Dynamic Type
/// never clips, and allocates zero blur layers or cached bitmaps.
final class KeyTaoIOSWordCardView: UIView {
    var onSelectField: ((KeyTaoWordCardField) -> Void)?
    var onPaste: (() -> Void)?
    var onSubmit: (() -> Void)?
    var onClose: (() -> Void)?

    private let wordField = WordCardFieldControl(placeholder: "词条")
    private let codeField = WordCardFieldControl(placeholder: "编码")
    private let pasteButton = WordCardPillButton(title: "粘贴")
    private let addButton = WordCardPillButton(title: "添加")
    private let closeButton = WordCardCloseButton()
    private let errorLabel = WordCardErrorView()

    private var model = KeyTaoWordCardModel()
    private var theme: KeyTaoImeTheme = .fallback
    private var fontScale: CGFloat = 1.0
    private(set) var updateCountForTesting: Int = 0

    private var stripBackgroundColor: UIColor = .clear
    private var cardBackgroundColor: UIColor = .white
    private var cardBorderColor: UIColor = .separator
    private var cardCornerRadius: CGFloat = 10

    override init(frame: CGRect) {
        super.init(frame: frame)
        isHidden = true
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        accessibilityIdentifier = "keytao-word-card"

        wordField.accessibilityIdentifier = "keytao-word-card-word"
        wordField.addTarget(self, action: #selector(tapWordField), for: .touchUpInside)

        codeField.accessibilityIdentifier = "keytao-word-card-code"
        codeField.addTarget(self, action: #selector(tapCodeField), for: .touchUpInside)

        pasteButton.accessibilityIdentifier = "keytao-word-card-paste"
        pasteButton.accessibilityLabel = "粘贴词条"
        pasteButton.addTarget(self, action: #selector(tapPaste), for: .touchUpInside)

        addButton.accessibilityIdentifier = "keytao-word-card-add"
        addButton.accessibilityLabel = "添加词条"
        addButton.addTarget(self, action: #selector(tapAdd), for: .touchUpInside)

        closeButton.accessibilityIdentifier = "keytao-word-card-close"
        closeButton.accessibilityLabel = "关闭加词卡片"
        closeButton.addTarget(self, action: #selector(tapClose), for: .touchUpInside)

        errorLabel.accessibilityIdentifier = "keytao-word-card-error"

        addSubview(wordField)
        addSubview(pasteButton)
        addSubview(codeField)
        addSubview(addButton)
        addSubview(closeButton)
        addSubview(errorLabel)
    }

    required init?(coder: NSCoder) { nil }

    func update(
        model: KeyTaoWordCardModel,
        theme: KeyTaoImeTheme,
        fontScale: CGFloat = 1.0,
        traitCollection: UITraitCollection? = nil
    ) {
        updateCountForTesting += 1
        self.model = model
        self.theme = theme
        self.fontScale = max(0.85, min(1.5, fontScale))

        let isDark = theme.mobile.isDark
        let keyboard = theme.mobile.keyboard
        let toolbar = keyboard.toolbar
        let style = theme.mobile.candidateBar
        let pixel = 1.0 / max(1, UIScreen.main.scale)

        let fallbackBase = isDark
            ? KeyTaoRgba(red: 28, green: 30, blue: 38, alpha: 255)
            : KeyTaoRgba(red: 236, green: 239, blue: 244, alpha: 255)
        let keyboardBase = KeyTaoColorMath.compositeOver(keyboard.background.rgba, background: fallbackBase)
        let rawBarBg = style.background.alpha > 0 ? style.background.rgba : toolbar.background.rgba
        let barBase = KeyTaoColorMath.compositeOver(rawBarBg, background: keyboardBase)
        stripBackgroundColor = barBase.uiColor

        let rawCardBg = keyboard.key.background.alpha >= 120
            ? keyboard.key.background.rgba
            : (isDark
                ? KeyTaoRgba(red: 40, green: 44, blue: 54, alpha: 255)
                : KeyTaoRgba(red: 252, green: 253, blue: 255, alpha: 255))
        let cardBg = KeyTaoColorMath.compositeOver(rawCardBg, background: barBase)
        cardBackgroundColor = cardBg.uiColor

        let fgRgba = KeyTaoColorMath.readableForeground(
            preferred: style.foreground.rgba,
            over: cardBg,
            fallbacks: [keyboard.key.foreground.rgba, toolbar.foreground.rgba],
            minRatio: 4.5
        )
        let mutedRgba = KeyTaoColorMath.readableForeground(
            preferred: style.commentColor.rgba,
            over: cardBg,
            fallbacks: [style.labelColor.rgba, fgRgba],
            minRatio: 3.0
        )

        let accentCandidates = [
            theme.ui.accentColor?.rgba,
            style.selectedBackground.alpha >= 120 ? style.selectedBackground.rgba : nil,
            style.selectedLabelColor.alpha >= 120 ? style.selectedLabelColor.rgba : nil,
            style.selectedBorderColor.alpha >= 120 ? style.selectedBorderColor.rgba : nil,
            KeyTaoRgba(red: 63, green: 111, blue: 216, alpha: 255),
        ].compactMap { $0 }
        let accentRgba = KeyTaoColorMath.readableAccent(
            candidates: accentCandidates,
            over: cardBg,
            fallbackForeground: fgRgba,
            minRatio: 3.0
        )

        let rawBtnBg = style.selectedBackground.alpha >= 120 ? style.selectedBackground.rgba : accentRgba
        let btnBg = KeyTaoColorMath.compositeOver(rawBtnBg, background: cardBg)
        let btnFg = KeyTaoColorMath.readableForeground(
            preferred: style.selectedForeground.alpha > 0 ? style.selectedForeground.rgba : KeyTaoRgba(red: 255, green: 255, blue: 255, alpha: 255),
            over: btnBg,
            fallbacks: [
                KeyTaoRgba(red: 255, green: 255, blue: 255, alpha: 255),
                KeyTaoRgba(red: 20, green: 22, blue: 28, alpha: 255),
            ],
            minRatio: 4.5
        )

        let fieldBg = KeyTaoColorMath.compositeOver(
            isDark
                ? KeyTaoRgba(red: 18, green: 20, blue: 26, alpha: 180)
                : KeyTaoRgba(red: 255, green: 255, blue: 255, alpha: 220),
            background: cardBg
        )
        let fieldFg = KeyTaoColorMath.readableForeground(
            preferred: fgRgba,
            over: fieldBg,
            fallbacks: [keyboard.key.foreground.rgba],
            minRatio: 4.5
        )
        let borderBase = fgRgba.uiColor.withAlphaComponent(isDark ? 0.22 : 0.18)
        cardBorderColor = fgRgba.uiColor.withAlphaComponent(isDark ? 0.18 : 0.14)
        cardCornerRadius = max(8, min(14, style.cornerRadius + 2))

        let effectiveTraits = traitCollection ?? self.traitCollection
        let dynamicMultiplier = min(
            1.35,
            max(1.0, UIFontMetrics.default.scaledValue(for: 14, compatibleWith: effectiveTraits) / 14.0)
        )
        let effectiveScale = max(0.85, min(1.35, self.fontScale * dynamicMultiplier))
        let textFont = UIFont.keytaoThemeFont(
            family: theme.font.effectiveFamily,
            file: theme.font.effectiveFile,
            index: theme.font.effectiveIndex,
            size: 14 * effectiveScale,
            weight: theme.font.weight
        )
        let labelFont = UIFont.keytaoThemeFont(
            family: theme.font.effectiveFamily,
            file: theme.font.effectiveFile,
            index: theme.font.effectiveIndex,
            size: 11.5 * effectiveScale,
            weight: .medium
        )

        wordField.apply(
            text: model.word,
            focused: model.isOpen && model.activeField == .word,
            textFont: textFont,
            labelFont: labelFont,
            textColor: fieldFg.uiColor,
            placeholderColor: mutedRgba.uiColor,
            fillColor: fieldBg.uiColor,
            borderColor: borderBase,
            focusBorderColor: accentRgba.uiColor,
            caretColor: accentRgba.uiColor,
            cornerRadius: max(6, min(10, style.cornerRadius)),
            pixel: pixel,
            trailingReserve: model.showsPasteButton ? pasteWidth() + 4 : 0
        )
        wordField.accessibilityLabel = "词条"
        wordField.accessibilityValue = model.word.isEmpty ? "空" : model.word
        wordField.accessibilityTraits = (model.isOpen && model.activeField == .word) ? [.button, .selected] : .button
        wordField.accessibilityHint = "轻点输入词条"

        codeField.apply(
            text: model.code,
            focused: model.isOpen && model.activeField == .code,
            textFont: textFont,
            labelFont: labelFont,
            textColor: fieldFg.uiColor,
            placeholderColor: mutedRgba.uiColor,
            fillColor: fieldBg.uiColor,
            borderColor: borderBase,
            focusBorderColor: accentRgba.uiColor,
            caretColor: accentRgba.uiColor,
            cornerRadius: max(6, min(10, style.cornerRadius)),
            pixel: pixel,
            trailingReserve: 0
        )
        codeField.accessibilityLabel = "编码"
        codeField.accessibilityValue = model.code.isEmpty ? "空" : model.code
        codeField.accessibilityTraits = (model.isOpen && model.activeField == .code) ? [.button, .selected] : .button
        codeField.accessibilityHint = "轻点输入编码"

        pasteButton.isHidden = !model.showsPasteButton
        pasteButton.apply(
            font: labelFont,
            foreground: accentRgba.uiColor,
            background: accentRgba.uiColor.withAlphaComponent(isDark ? 0.22 : 0.12),
            cornerRadius: 5
        )

        addButton.apply(
            font: textFont,
            foreground: btnFg.uiColor,
            background: btnBg.uiColor,
            cornerRadius: max(6, min(10, style.cornerRadius))
        )

        closeButton.tintColor = fgRgba.uiColor

        let errorColor = isDark
            ? UIColor(red: 1.0, green: 0.48, blue: 0.45, alpha: 1)
            : UIColor(red: 0.78, green: 0.16, blue: 0.14, alpha: 1)
        errorLabel.isHidden = (model.errorMessage == nil)
        errorLabel.apply(text: model.errorMessage ?? "", font: labelFont, color: errorColor)

        setNeedsLayout()
        setNeedsDisplay()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width
        guard w > 0 else { return }

        let outerPadX: CGFloat = w < 340 ? 5 : 7
        let outerPadTop: CGFloat = 5
        let cardH = max(34, KeyTaoWordCardModel.rowHeight - outerPadTop - 2)
        let cardRect = CGRect(x: outerPadX, y: outerPadTop, width: max(0, w - outerPadX * 2), height: cardH)

        let innerPadX: CGFloat = w < 340 ? 5 : 6
        let innerPadY: CGFloat = 4
        let gap: CGFloat = w < 340 ? 4 : 6
        let controlH = max(24, cardRect.height - innerPadY * 2)
        let controlY = cardRect.minY + (cardRect.height - controlH) * 0.5

        let closeW: CGFloat = w < 340 ? 26 : 30
        let addW: CGFloat = w < 340 ? 44 : 52
        let closeX = cardRect.maxX - innerPadX - closeW
        let addX = closeX - gap * 0.6 - addW

        let fieldsLeft = cardRect.minX + innerPadX
        let fieldsAvailable = max(0, addX - gap - fieldsLeft - gap)
        let wordRatio: CGFloat = (model.activeField == .word) ? 0.56 : 0.44
        let wordW = max(56, (fieldsAvailable * wordRatio).rounded(.down))
        let codeW = max(48, fieldsAvailable - wordW)

        wordField.frame = CGRect(x: fieldsLeft, y: controlY, width: wordW, height: controlH)
        codeField.frame = CGRect(x: wordField.frame.maxX + gap, y: controlY, width: codeW, height: controlH)
        addButton.frame = CGRect(x: addX, y: controlY, width: addW, height: controlH)
        closeButton.frame = CGRect(x: closeX, y: controlY, width: closeW, height: controlH)

        if !pasteButton.isHidden {
            let pw = min(pasteWidth(), max(0, wordField.frame.width - 42))
            let ph = max(18, controlH - 8)
            pasteButton.isHidden = pw < 28
            pasteButton.frame = CGRect(
                x: wordField.frame.maxX - pw - 4,
                y: wordField.frame.midY - ph * 0.5,
                width: pw,
                height: ph
            )
        }

        if !errorLabel.isHidden {
            let errTop = cardRect.maxY + 2
            errorLabel.frame = CGRect(
                x: outerPadX + 4,
                y: errTop,
                width: max(0, w - (outerPadX + 4) * 2),
                height: max(14, bounds.height - errTop - 2)
            )
        }
    }

    override func draw(_ rect: CGRect) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        stripBackgroundColor.setFill()
        UIRectFill(bounds)

        let outerPadX: CGFloat = bounds.width < 340 ? 5 : 7
        let outerPadTop: CGFloat = 5
        let cardH = max(34, KeyTaoWordCardModel.rowHeight - outerPadTop - 2)
        let cardRect = CGRect(x: outerPadX, y: outerPadTop, width: max(0, bounds.width - outerPadX * 2), height: cardH)
        guard cardRect.width > 0, cardRect.height > 0 else { return }

        let radius = min(cardCornerRadius, cardRect.height * 0.5)
        let path = UIBezierPath(roundedRect: cardRect, cornerRadius: radius)
        cardBackgroundColor.setFill()
        path.fill()

        let pixel = 1.0 / max(1, UIScreen.main.scale)
        let strokeRect = cardRect.insetBy(dx: pixel * 0.5, dy: pixel * 0.5)
        let strokePath = UIBezierPath(roundedRect: strokeRect, cornerRadius: max(0, radius - pixel * 0.5))
        strokePath.lineWidth = pixel
        cardBorderColor.setStroke()
        strokePath.stroke()
    }

    private func pasteWidth() -> CGFloat {
        bounds.width < 340 ? 34 : 38
    }

    @objc private func tapWordField() { onSelectField?(.word) }
    @objc private func tapCodeField() { onSelectField?(.code) }
    @objc private func tapPaste() { onPaste?() }
    @objc private func tapAdd() { onSubmit?() }
    @objc private func tapClose() { onClose?() }
}

private final class WordCardFieldControl: UIControl {
    private let placeholder: String
    private var text: String = ""
    private var isFieldFocused = false
    private var textFont: UIFont = .systemFont(ofSize: 14)
    private var labelFont: UIFont = .systemFont(ofSize: 11.5)
    private var textColor: UIColor = .label
    private var placeholderColor: UIColor = .secondaryLabel
    private var fillColor: UIColor = .white
    private var borderColor: UIColor = .separator
    private var focusBorderColor: UIColor = .systemBlue
    private var caretColor: UIColor = .systemBlue
    private var cornerRadius: CGFloat = 7
    private var pixel: CGFloat = 0.5
    private var trailingReserve: CGFloat = 0
    private var cachedBoundsSize: CGSize = .zero
    private var cachedLabelPlaced: KeyTaoFittedTextPlacement?
    private var cachedLabelWidth: CGFloat = 0
    private var cachedValuePlaced: KeyTaoFittedTextPlacement?
    private var cachedDisplayText: String = ""
    private var cachedDisplayWidth: CGFloat = 0
    private var metricsDirty = true

    init(placeholder: String) {
        self.placeholder = placeholder
        super.init(frame: .zero)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    required init?(coder: NSCoder) { nil }

    func apply(
        text: String,
        focused: Bool,
        textFont: UIFont,
        labelFont: UIFont,
        textColor: UIColor,
        placeholderColor: UIColor,
        fillColor: UIColor,
        borderColor: UIColor,
        focusBorderColor: UIColor,
        caretColor: UIColor,
        cornerRadius: CGFloat,
        pixel: CGFloat,
        trailingReserve: CGFloat
    ) {
        self.text = text
        self.isFieldFocused = focused
        self.textFont = textFont
        self.labelFont = labelFont
        self.textColor = textColor
        self.placeholderColor = placeholderColor
        self.fillColor = fillColor
        self.borderColor = borderColor
        self.focusBorderColor = focusBorderColor
        self.caretColor = caretColor
        self.cornerRadius = cornerRadius
        self.pixel = pixel
        self.trailingReserve = trailingReserve
        metricsDirty = true
        recomputeMetricsIfNeeded()
        setNeedsDisplay()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if cachedBoundsSize != bounds.size {
            metricsDirty = true
            recomputeMetricsIfNeeded()
        }
    }

    private func recomputeMetricsIfNeeded() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        guard metricsDirty || cachedBoundsSize != bounds.size else { return }
        metricsDirty = false
        cachedBoundsSize = bounds.size

        let padX: CGFloat = 7
        let innerH = max(1, bounds.height - 4)
        let labelPlaced = KeyTaoIOSTextMetrics.placement(for: labelFont, boxHeight: innerH)
        let labelW = ceil(KeyTaoIOSTextMetrics.measureWidth(placeholder, font: labelPlaced.font))
        cachedLabelPlaced = labelPlaced
        cachedLabelWidth = labelW

        let valueX = padX + labelW + 5
        let valueRight = max(valueX, bounds.width - padX - trailingReserve)
        let valueAvail = max(0, valueRight - valueX)
        let caretW: CGFloat = 1.6
        let caretGap: CGFloat = 2
        let textMaxW = max(0, valueAvail - (isFieldFocused ? (caretW + caretGap) : 0))

        let valuePlaced = KeyTaoIOSTextMetrics.placement(for: textFont, boxHeight: innerH)
        cachedValuePlaced = valuePlaced

        if text.isEmpty {
            cachedDisplayText = ""
            cachedDisplayWidth = 0
            return
        }
        let fullW = KeyTaoIOSTextMetrics.measureWidth(text, font: valuePlaced.font)
        if fullW <= textMaxW {
            cachedDisplayText = text
            cachedDisplayWidth = fullW
            return
        }
        let chars = Array(text)
        var lo = 1
        var hi = chars.count
        var bestText = "…" + String(chars.suffix(1))
        var bestW = KeyTaoIOSTextMetrics.measureWidth(bestText, font: valuePlaced.font)
        while lo <= hi {
            let mid = (lo + hi) / 2
            let candidate = "…" + String(chars.suffix(mid))
            let w = KeyTaoIOSTextMetrics.measureWidth(candidate, font: valuePlaced.font)
            if w <= textMaxW {
                bestText = candidate
                bestW = w
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        cachedDisplayText = bestText
        cachedDisplayWidth = bestW
    }

    override func draw(_ rect: CGRect) {
        guard rect.width > 0, rect.height > 0, let ctx = UIGraphicsGetCurrentContext() else { return }
        if metricsDirty || cachedBoundsSize != bounds.size {
            recomputeMetricsIfNeeded()
        }
        let radius = min(cornerRadius, rect.height * 0.5)
        let borderW: CGFloat = isFieldFocused ? 1.6 : max(pixel, 1.0)
        let inset = borderW * 0.5
        let box = rect.insetBy(dx: inset, dy: inset)
        let path = UIBezierPath(roundedRect: box, cornerRadius: max(0, radius - inset))
        fillColor.setFill()
        path.fill()
        (isFieldFocused ? focusBorderColor : borderColor).setStroke()
        path.lineWidth = borderW
        path.stroke()

        let padX: CGFloat = 7
        let innerTop = rect.minY + 2
        let innerH = max(1, rect.height - 4)
        guard let labelPlaced = cachedLabelPlaced, let valuePlaced = cachedValuePlaced else { return }
        let labelRect = CGRect(x: rect.minX + padX, y: innerTop, width: cachedLabelWidth, height: innerH)
        KeyTaoIOSTextMetrics.drawTextAtBaseline(
            placeholder,
            rect: labelRect,
            baselineY: innerTop + labelPlaced.baselineOffsetFromTop,
            color: placeholderColor,
            font: labelPlaced.font,
            alignment: .left
        )

        let valueX = labelRect.maxX + 5
        let valueRight = max(valueX, rect.maxX - padX - trailingReserve)
        let valueAvail = max(0, valueRight - valueX)
        let caretW: CGFloat = 1.6
        let caretGap: CGFloat = 2
        let textMaxW = max(0, valueAvail - (isFieldFocused ? (caretW + caretGap) : 0))

        ctx.saveGState()
        ctx.clip(to: CGRect(x: valueX, y: rect.minY, width: valueAvail, height: rect.height))
        var caretX = valueX
        if !cachedDisplayText.isEmpty {
            KeyTaoIOSTextMetrics.drawTextAtBaseline(
                cachedDisplayText,
                rect: CGRect(x: valueX, y: innerTop, width: max(cachedDisplayWidth, textMaxW), height: innerH),
                baselineY: innerTop + valuePlaced.baselineOffsetFromTop,
                color: textColor,
                font: valuePlaced.font,
                alignment: .left
            )
            caretX = min(valueRight - caretW, valueX + cachedDisplayWidth + caretGap)
        }
        if isFieldFocused && valueAvail >= caretW {
            let caretH = min(innerH - 6, max(12, valuePlaced.font.pointSize * 1.15))
            let caretRect = CGRect(x: caretX, y: rect.midY - caretH * 0.5, width: caretW, height: caretH)
            caretColor.setFill()
            UIBezierPath(roundedRect: caretRect, cornerRadius: caretW * 0.5).fill()
        }
        ctx.restoreGState()
    }
}

private final class WordCardPillButton: UIControl {
    private let title: String
    private var font: UIFont = .systemFont(ofSize: 13.5, weight: .medium)
    private var fgColor: UIColor = .white
    private var bgColor: UIColor = .systemBlue
    private var cornerRadius: CGFloat = 7

    init(title: String) {
        self.title = title
        super.init(frame: .zero)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    required init?(coder: NSCoder) { nil }

    override var isHighlighted: Bool {
        didSet { if isHighlighted != oldValue { setNeedsDisplay() } }
    }

    func apply(font: UIFont, foreground: UIColor, background: UIColor, cornerRadius: CGFloat) {
        self.font = font
        self.fgColor = foreground
        self.bgColor = background
        self.cornerRadius = cornerRadius
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard rect.width > 0, rect.height > 0 else { return }
        let radius = min(cornerRadius, rect.height * 0.5)
        let fill = isHighlighted ? bgColor.withAlphaComponent(max(0.65, bgColor.cgColor.alpha * 0.8)) : bgColor
        fill.setFill()
        UIBezierPath(roundedRect: rect, cornerRadius: radius).fill()

        let padX: CGFloat = 4
        let innerH = max(1, rect.height - 4)
        let placed = KeyTaoIOSTextMetrics.placement(for: font, boxHeight: innerH)
        let textRect = rect.insetBy(dx: padX, dy: 2)
        guard textRect.width > 0 else { return }
        KeyTaoIOSTextMetrics.drawTextAtBaseline(
            title,
            rect: textRect,
            baselineY: rect.minY + 2 + placed.baselineOffsetFromTop,
            color: fgColor,
            font: placed.font,
            alignment: .center
        )
    }
}

private final class WordCardCloseButton: UIControl {
    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    required init?(coder: NSCoder) { nil }

    override var isHighlighted: Bool {
        didSet { if isHighlighted != oldValue { setNeedsDisplay() } }
    }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        let side = min(12, min(bounds.width, bounds.height) * 0.42)
        guard side > 0 else { return }
        let half = side * 0.5
        let cx = bounds.midX
        let cy = bounds.midY
        let path = UIBezierPath()
        path.move(to: CGPoint(x: cx - half, y: cy - half))
        path.addLine(to: CGPoint(x: cx + half, y: cy + half))
        path.move(to: CGPoint(x: cx + half, y: cy - half))
        path.addLine(to: CGPoint(x: cx - half, y: cy + half))
        path.lineWidth = 1.75
        path.lineCapStyle = .round
        (tintColor ?? .label).withAlphaComponent(isHighlighted ? 0.45 : 0.85).setStroke()
        path.stroke()
    }
}

private final class WordCardErrorView: UIView {
    private var text: String = ""
    private var font: UIFont = .systemFont(ofSize: 11.5)
    private var color: UIColor = .systemRed

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        isAccessibilityElement = true
        accessibilityTraits = .staticText
    }

    required init?(coder: NSCoder) { nil }

    func apply(text: String, font: UIFont, color: UIColor) {
        self.text = text
        self.font = font
        self.color = color
        self.accessibilityLabel = text
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard !text.isEmpty, rect.width > 0, rect.height > 0 else { return }
        let placed = KeyTaoIOSTextMetrics.placement(for: font, boxHeight: rect.height)
        KeyTaoIOSTextMetrics.drawTextAtBaseline(
            text,
            rect: rect,
            baselineY: rect.minY + placed.baselineOffsetFromTop,
            color: color,
            font: placed.font,
            alignment: .left
        )
    }
}
