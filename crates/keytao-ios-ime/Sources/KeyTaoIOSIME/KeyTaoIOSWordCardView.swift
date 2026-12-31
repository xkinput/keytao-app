import UIKit

/// Inline quick-add word card mounted directly on top of the keyboard extension.
/// Uses CoreGraphics + CoreText (`KeyTaoIOSTextMetrics`) so large text / Dynamic Type
/// never clips, and allocates zero blur layers or cached bitmaps.
final class KeyTaoIOSWordCardView: UIView {
    var onSelectField: ((KeyTaoWordCardField) -> Void)?
    var onSelectSuggestedCode: ((String) -> Void)?
    var onPaste: (() -> Void)?
    var onSubmit: (() -> Void)?
    var onClose: (() -> Void)?

    private let wordField = WordCardFieldControl(placeholder: "词条")
    private let codeField = WordCardFieldControl(placeholder: "编码")
    private let pasteButton = WordCardPillButton(title: "粘贴")
    private let addButton = WordCardPillButton(title: "添加")
    private let closeButton = WordCardCloseButton()
    private let suggestStrip = WordCardSuggestStripView()
    private let errorLabel = WordCardErrorView()

    private var model = KeyTaoWordCardModel()
    private var theme: KeyTaoImeTheme?
    private var fontScale: CGFloat = 1.0
    private(set) var updateCountForTesting: Int = 0

    var suggestChipCountForTesting: Int { suggestStrip.visibleChipCountForTesting }
    var suggestStripHiddenForTesting: Bool { suggestStrip.isHidden }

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

        suggestStrip.accessibilityIdentifier = "keytao-word-card-suggest-row"
        suggestStrip.isHidden = true
        suggestStrip.onSelectCode = { [weak self] code in
            self?.onSelectSuggestedCode?(code)
        }

        errorLabel.accessibilityIdentifier = "keytao-word-card-error"

        addSubview(wordField)
        addSubview(pasteButton)
        addSubview(codeField)
        addSubview(addButton)
        addSubview(closeButton)
        addSubview(suggestStrip)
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

        if !model.isOpen {
            suggestStrip.clearForClose()
            suggestStrip.isHidden = true
            errorLabel.isHidden = true
            setNeedsLayout()
            setNeedsDisplay()
            return
        }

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

        let activeBtnBg = KeyTaoColorMath.compositeOver(accentRgba, background: cardBg)
        let activeBtnFg = KeyTaoColorMath.readableForeground(
            preferred: isDark
                ? KeyTaoRgba(red: 16, green: 32, blue: 58, alpha: 255)
                : KeyTaoRgba(red: 255, green: 255, blue: 255, alpha: 255),
            over: activeBtnBg,
            fallbacks: [
                KeyTaoRgba(red: 255, green: 255, blue: 255, alpha: 255),
                KeyTaoRgba(red: 16, green: 22, blue: 32, alpha: 255),
            ],
            minRatio: 4.5
        )
        let idleBtnBg = KeyTaoColorMath.compositeOver(
            accentRgba.withAlpha(isDark ? 68 : 42),
            background: cardBg
        )
        let idleBtnFg = KeyTaoColorMath.readableForeground(
            preferred: fgRgba,
            over: idleBtnBg,
            fallbacks: [keyboard.key.foreground.rgba, activeBtnFg],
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
        let chipCodeFont = UIFont.keytaoThemeFont(
            family: theme.font.effectiveFamily,
            file: theme.font.effectiveFile,
            index: theme.font.effectiveIndex,
            size: 15 * effectiveScale,
            weight: .medium
        )
        let chipBadgeFont = UIFont.keytaoThemeFont(
            family: theme.font.effectiveFamily,
            file: theme.font.effectiveFile,
            index: theme.font.effectiveIndex,
            size: 11.5 * effectiveScale,
            weight: .regular
        )

        let selectionFillColor = accentRgba.uiColor.withAlphaComponent(isDark ? 0.30 : 0.22)

        wordField.apply(
            text: model.word,
            focused: model.isOpen && model.activeField == .word,
            textSelected: false,
            selectionFillColor: selectionFillColor,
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
            textSelected: model.isCodeSuggestionSelected && !model.code.isEmpty,
            selectionFillColor: selectionFillColor,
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

        let btnBg = model.canSubmit ? activeBtnBg : idleBtnBg
        let btnFg = model.canSubmit ? activeBtnFg : idleBtnFg
        addButton.apply(
            font: textFont,
            foreground: btnFg.uiColor,
            background: btnBg.uiColor,
            cornerRadius: max(6, min(10, style.cornerRadius))
        )

        closeButton.tintColor = fgRgba.uiColor

        let selectedChipBg = KeyTaoColorMath.compositeOver(
            accentRgba.withAlpha(isDark ? 72 : 46),
            background: cardBg
        )
        let selectedChipFg = KeyTaoColorMath.readableForeground(
            preferred: fgRgba,
            over: selectedChipBg,
            fallbacks: [activeBtnFg, keyboard.key.foreground.rgba],
            minRatio: 4.5
        )
        let selectedChipBadge = KeyTaoColorMath.readableForeground(
            preferred: accentRgba,
            over: selectedChipBg,
            fallbacks: [selectedChipFg, mutedRgba],
            minRatio: 3.0
        )

        let chipStyle = WordCardSuggestChipStyle(
            codeFont: chipCodeFont,
            badgeFont: chipBadgeFont,
            normalBg: cardBg.uiColor,
            normalBorder: accentRgba.uiColor.withAlphaComponent(isDark ? 0.44 : 0.38),
            normalFg: fgRgba.uiColor,
            selectedBg: selectedChipBg.uiColor,
            selectedBorder: accentRgba.uiColor,
            selectedFg: selectedChipFg.uiColor,
            selectedBadgeFg: selectedChipBadge.uiColor,
            takenBg: cardBg.uiColor,
            takenBorder: cardBorderColor,
            takenFg: mutedRgba.uiColor,
            takenBadgeFg: mutedRgba.uiColor,
            cornerRadius: max(7, min(10, style.cornerRadius + 1)),
            pixel: pixel
        )
        if model.showsSuggestChips {
            suggestStrip.isHidden = false
            suggestStrip.update(
                chips: model.suggestedCodes,
                selectedCode: model.code,
                style: chipStyle
            )
        } else {
            suggestStrip.clearChips()
            suggestStrip.isHidden = true
        }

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

        let hasRoomForSuggest = model.showsSuggestRowSlot
            && bounds.height >= KeyTaoWordCardModel.rowHeight + KeyTaoWordCardModel.suggestRowHeight - 2
        if hasRoomForSuggest && !model.suggestedCodes.isEmpty {
            suggestStrip.isHidden = false
            suggestStrip.horizontalInset = outerPadX
            suggestStrip.frame = CGRect(
                x: 0,
                y: cardRect.maxY + 2,
                width: w,
                height: KeyTaoWordCardModel.suggestRowHeight
            )
        } else {
            suggestStrip.isHidden = true
            suggestStrip.frame = .zero
        }

        if !errorLabel.isHidden {
            let errTop = hasRoomForSuggest
                ? (cardRect.maxY + 2 + KeyTaoWordCardModel.suggestRowHeight)
                : (cardRect.maxY + 2)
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

private struct WordCardSuggestChipStyle {
    let codeFont: UIFont
    let badgeFont: UIFont
    let normalBg: UIColor
    let normalBorder: UIColor
    let normalFg: UIColor
    let selectedBg: UIColor
    let selectedBorder: UIColor
    let selectedFg: UIColor
    let selectedBadgeFg: UIColor
    let takenBg: UIColor
    let takenBorder: UIColor
    let takenFg: UIColor
    let takenBadgeFg: UIColor
    let cornerRadius: CGFloat
    let pixel: CGFloat
}

private final class WordCardSuggestStripView: UIView {
    var onSelectCode: ((String) -> Void)?
    var horizontalInset: CGFloat = 7 {
        didSet {
            if abs(horizontalInset - oldValue) > 0.5 {
                setNeedsLayout()
            }
        }
    }

    private let scrollView = UIScrollView()
    private var chipPool: [WordCardSuggestChipControl] = []
    private var chips: [KeyTaoWordCodeChip] = []
    private var selectedCode: String = ""
    private var chipStyle: WordCardSuggestChipStyle?

    var visibleChipCountForTesting: Int { chips.count }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.delaysContentTouches = false
        scrollView.canCancelContentTouches = true
        scrollView.alwaysBounceHorizontal = false
        scrollView.bounces = true
        scrollView.backgroundColor = .clear
        scrollView.isOpaque = false
        addSubview(scrollView)
    }

    required init?(coder: NSCoder) { nil }

    func update(
        chips: [KeyTaoWordCodeChip],
        selectedCode: String,
        style: WordCardSuggestChipStyle
    ) {
        let listChanged = self.chips != chips
        self.chips = chips
        self.selectedCode = selectedCode
        self.chipStyle = style

        while chipPool.count < chips.count {
            let control = WordCardSuggestChipControl()
            control.addTarget(self, action: #selector(handleChipTap(_:)), for: .touchUpInside)
            scrollView.addSubview(control)
            chipPool.append(control)
        }

        for (index, control) in chipPool.enumerated() {
            if index < chips.count {
                let chip = chips[index]
                let isSelected = !selectedCode.isEmpty && chip.code == selectedCode
                control.isHidden = false
                control.accessibilityIdentifier = "keytao-word-card-chip-\(index)"
                control.apply(chip: chip, selected: isSelected, style: style)
            } else {
                control.isHidden = true
            }
        }

        if listChanged {
            scrollView.contentOffset = .zero
        }
        setNeedsLayout()
    }

    func clearChips() {
        chips = []
        selectedCode = ""
        for control in chipPool {
            control.isHidden = true
        }
        scrollView.contentOffset = .zero
        scrollView.contentSize = .zero
    }

    func clearForClose() {
        chips = []
        selectedCode = ""
        chipStyle = nil
        for control in chipPool {
            control.removeFromSuperview()
        }
        chipPool.removeAll(keepingCapacity: false)
        scrollView.contentOffset = .zero
        scrollView.contentSize = .zero
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        scrollView.frame = bounds
        guard bounds.width > 0, bounds.height > 0, !chips.isEmpty else {
            scrollView.contentSize = .zero
            return
        }

        let gap: CGFloat = 5
        let chipHeight = min(34, max(28, bounds.height - 6))
        let chipY = ((bounds.height - chipHeight) * 0.5).rounded(.down)
        var x = horizontalInset

        for index in 0..<chips.count {
            let control = chipPool[index]
            let w = control.preferredWidth(forHeight: chipHeight)
            control.frame = CGRect(x: x, y: chipY, width: w, height: chipHeight)
            x += w + gap
        }

        let contentW = max(bounds.width, x - gap + horizontalInset)
        scrollView.contentSize = CGSize(width: contentW, height: bounds.height)
    }

    @objc private func handleChipTap(_ sender: WordCardSuggestChipControl) {
        let code = sender.chipCode
        guard !code.isEmpty else { return }
        onSelectCode?(code)
    }
}

private final class WordCardSuggestChipControl: UIControl {
    private(set) var chipCode: String = ""
    private var badgeText: String? = nil
    private var fillColor: UIColor = .white
    private var borderColor: UIColor = .separator
    private var codeColor: UIColor = .label
    private var badgeColor: UIColor = .secondaryLabel
    private var codeFont: UIFont = .systemFont(ofSize: 15, weight: .medium)
    private var badgeFont: UIFont = .systemFont(ofSize: 11.5)
    private var cornerRadius: CGFloat = 8
    private var borderWidth: CGFloat = 1.0

    private var cachedHeight: CGFloat = 0
    private var cachedCodePlaced: KeyTaoFittedTextPlacement?
    private var cachedCodeWidth: CGFloat = 0
    private var cachedBadgePlaced: KeyTaoFittedTextPlacement?
    private var cachedBadgeDisplay: String = ""
    private var cachedBadgeWidth: CGFloat = 0
    private var metricsDirty = true

    private static let padX: CGFloat = 9
    private static let innerGap: CGFloat = 4
    private static let maxBadgeWidth: CGFloat = 108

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

    /// Expand vertical hit target slightly to cover the full 40 pt row height.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        let expandY = max(0, (KeyTaoWordCardModel.suggestRowHeight - bounds.height) * 0.5)
        return bounds.insetBy(dx: -2, dy: -expandY).contains(point)
    }

    func apply(chip: KeyTaoWordCodeChip, selected: Bool, style: WordCardSuggestChipStyle) {
        chipCode = chip.code
        badgeText = chip.badgeText
        codeFont = style.codeFont
        badgeFont = style.badgeFont
        cornerRadius = style.cornerRadius
        if selected {
            fillColor = style.selectedBg
            borderColor = style.selectedBorder
            codeColor = style.selectedFg
            badgeColor = style.selectedBadgeFg
            borderWidth = max(style.pixel, 1.2)
        } else if chip.isTaken {
            fillColor = style.takenBg
            borderColor = style.takenBorder
            codeColor = style.takenFg
            badgeColor = style.takenBadgeFg
            borderWidth = max(style.pixel, 1.0)
        } else {
            fillColor = style.normalBg
            borderColor = style.normalBorder
            codeColor = style.normalFg
            badgeColor = style.takenBadgeFg
            borderWidth = max(style.pixel, 1.0)
        }

        if let badge = chip.badgeText {
            if chip.isSameWord {
                accessibilityLabel = "编码 \(chip.code)，已收录"
            } else {
                accessibilityLabel = "编码 \(chip.code)，已被\(badge)占用"
            }
        } else {
            accessibilityLabel = "编码 \(chip.code)"
        }
        accessibilityTraits = selected ? [.button, .selected] : .button
        metricsDirty = true
        setNeedsDisplay()
    }

    func preferredWidth(forHeight height: CGFloat) -> CGFloat {
        recomputeMetricsIfNeeded(forHeight: height)
        var width = Self.padX * 2 + cachedCodeWidth
        if !cachedBadgeDisplay.isEmpty {
            width += Self.innerGap + cachedBadgeWidth
        }
        return max(38, ceil(width))
    }

    private func recomputeMetricsIfNeeded(forHeight height: CGFloat) {
        let clampedH = max(16, height)
        guard metricsDirty || abs(cachedHeight - clampedH) > 0.5 else { return }
        metricsDirty = false
        cachedHeight = clampedH

        let innerH = max(1, clampedH - 4)
        let codePlaced = KeyTaoIOSTextMetrics.placement(for: codeFont, boxHeight: innerH)
        cachedCodePlaced = codePlaced
        cachedCodeWidth = ceil(KeyTaoIOSTextMetrics.measureWidth(chipCode, font: codePlaced.font))

        guard let badge = badgeText, !badge.isEmpty else {
            cachedBadgePlaced = nil
            cachedBadgeDisplay = ""
            cachedBadgeWidth = 0
            return
        }
        let badgePlaced = KeyTaoIOSTextMetrics.placement(for: badgeFont, boxHeight: innerH)
        cachedBadgePlaced = badgePlaced
        let fullW = ceil(KeyTaoIOSTextMetrics.measureWidth(badge, font: badgePlaced.font))
        if fullW <= Self.maxBadgeWidth {
            cachedBadgeDisplay = badge
            cachedBadgeWidth = fullW
        } else {
            let chars = Array(badge)
            var lo = 1
            var hi = chars.count
            var best = String(chars.prefix(1)) + "…"
            var bestW = ceil(KeyTaoIOSTextMetrics.measureWidth(best, font: badgePlaced.font))
            while lo <= hi {
                let mid = (lo + hi) / 2
                let candidate = String(chars.prefix(mid)) + "…"
                let w = ceil(KeyTaoIOSTextMetrics.measureWidth(candidate, font: badgePlaced.font))
                if w <= Self.maxBadgeWidth {
                    best = candidate
                    bestW = w
                    lo = mid + 1
                } else {
                    hi = mid - 1
                }
            }
            cachedBadgeDisplay = best
            cachedBadgeWidth = bestW
        }
    }

    override func draw(_ rect: CGRect) {
        guard rect.width > 0, rect.height > 0 else { return }
        if metricsDirty || abs(cachedHeight - rect.height) > 0.5 {
            recomputeMetricsIfNeeded(forHeight: rect.height)
        }
        let radius = min(cornerRadius, rect.height * 0.5)
        let inset = borderWidth * 0.5
        let box = rect.insetBy(dx: inset, dy: inset)
        let path = UIBezierPath(roundedRect: box, cornerRadius: max(0, radius - inset))
        let fill = isHighlighted ? fillColor.withAlphaComponent(max(0.65, fillColor.cgColor.alpha * 0.82)) : fillColor
        fill.setFill()
        path.fill()
        borderColor.setStroke()
        path.lineWidth = borderWidth
        path.stroke()

        let innerTop = rect.minY + 2
        let innerH = max(1, rect.height - 4)
        guard let codePlaced = cachedCodePlaced else { return }

        let totalContentW = cachedCodeWidth + (cachedBadgeDisplay.isEmpty ? 0 : Self.innerGap + cachedBadgeWidth)
        let startX = max(rect.minX + Self.padX, rect.midX - totalContentW * 0.5)

        let codeRect = CGRect(x: startX, y: innerTop, width: cachedCodeWidth, height: innerH)
        KeyTaoIOSTextMetrics.drawTextAtBaseline(
            chipCode,
            rect: codeRect,
            baselineY: innerTop + codePlaced.baselineOffsetFromTop,
            color: codeColor,
            font: codePlaced.font,
            alignment: .left
        )

        if !cachedBadgeDisplay.isEmpty, let badgePlaced = cachedBadgePlaced {
            let badgeX = codeRect.maxX + Self.innerGap
            let badgeRect = CGRect(x: badgeX, y: innerTop, width: cachedBadgeWidth, height: innerH)
            KeyTaoIOSTextMetrics.drawTextAtBaseline(
                cachedBadgeDisplay,
                rect: badgeRect,
                baselineY: innerTop + badgePlaced.baselineOffsetFromTop,
                color: badgeColor,
                font: badgePlaced.font,
                alignment: .left
            )
        }
    }
}

private final class WordCardFieldControl: UIControl {
    private let placeholder: String
    private var text: String = ""
    private var isFieldFocused = false
    private var isTextSelected = false
    private var selectionFillColor: UIColor = UIColor.systemBlue.withAlphaComponent(0.22)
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
        textSelected: Bool,
        selectionFillColor: UIColor,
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
        self.isTextSelected = textSelected
        self.selectionFillColor = selectionFillColor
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
        let needsCaret = isFieldFocused && !isTextSelected
        let textMaxW = max(0, valueAvail - (needsCaret ? (caretW + caretGap) : 0))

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
        let needsCaret = isFieldFocused && !isTextSelected
        let textMaxW = max(0, valueAvail - (needsCaret ? (caretW + caretGap) : 0))

        ctx.saveGState()
        ctx.clip(to: CGRect(x: valueX - 2, y: rect.minY, width: valueAvail + 4, height: rect.height))
        var caretX = valueX
        if !cachedDisplayText.isEmpty {
            if isTextSelected {
                let markH = min(innerH - 2, max(16, valuePlaced.font.pointSize * 1.28))
                let markW = min(valueAvail + 2, cachedDisplayWidth + 4)
                let markRect = CGRect(
                    x: valueX - 2,
                    y: rect.midY - markH * 0.5,
                    width: markW,
                    height: markH
                )
                selectionFillColor.setFill()
                UIBezierPath(roundedRect: markRect, cornerRadius: 3.5).fill()
            }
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
        if needsCaret && valueAvail >= caretW {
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
