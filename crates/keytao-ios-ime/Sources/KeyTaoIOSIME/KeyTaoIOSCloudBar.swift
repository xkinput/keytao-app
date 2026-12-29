import UIKit

final class KeyTaoIOSCloudBar: UIView {
    static let height: CGFloat = 34

    var onSelect: ((KeyTaoCandidate) -> Void)?
    var onDismiss: (() -> Void)?

    private let sparkle = KeyTaoIOSAiSparkleView()
    private let divider = UIView()
    private let scroll = UIScrollView()
    private let chips = UIStackView()
    private let dismiss = UIButton(type: .system)
    private var candidates: [KeyTaoCandidate] = []

    init() {
        super.init(frame: .zero)
        isHidden = true
        clipsToBounds = true
        accessibilityIdentifier = "keytao-cloud-predictions"

        sparkle.isAccessibilityElement = true
        sparkle.accessibilityLabel = "AI 联想"
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.isDirectionalLockEnabled = true
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.hideEdgeEffects()
        chips.spacing = 5
        chips.alignment = .center
        if let icon = KeyTaoTablerIcons.templateImage(KeyTaoTablerIcons.x, pointSize: 13) {
            dismiss.setImage(icon, for: .normal)
        } else {
            dismiss.setTitle("×", for: .normal) // fallback: icon font unavailable
        }
        dismiss.accessibilityLabel = "关闭云联想"
        dismiss.addTarget(self, action: #selector(dismissPredictions), for: .touchUpInside)

        let row = UIStackView(arrangedSubviews: [sparkle, divider, scroll, dismiss])
        row.spacing = 6
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        chips.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(chips)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            row.heightAnchor.constraint(equalToConstant: Self.height),
            sparkle.widthAnchor.constraint(equalToConstant: 20),
            sparkle.heightAnchor.constraint(equalToConstant: 18),
            divider.widthAnchor.constraint(equalToConstant: 1),
            divider.heightAnchor.constraint(equalToConstant: 16),
            scroll.heightAnchor.constraint(equalToConstant: Self.height),
            chips.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            chips.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            chips.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 3),
            chips.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -3),
            chips.heightAnchor.constraint(equalToConstant: Self.height - 6),
            scroll.contentLayoutGuide.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
            dismiss.heightAnchor.constraint(equalToConstant: Self.height),
        ])
        // A low priority width lets the stack collapse the dismiss control in composition.
        let dismissWidth = dismiss.widthAnchor.constraint(equalToConstant: 32)
        dismissWidth.priority = .defaultHigh
        dismissWidth.isActive = true
    }

    required init?(coder: NSCoder) { nil }

    func update(candidates: [KeyTaoCandidate], postCommit: Bool, theme: KeyTaoImeTheme) {
        dismiss.isHidden = !postCommit
        let keyboard = theme.mobile.keyboard
        let toolbar = keyboard.toolbar
        let style = theme.mobile.candidateBar
        let pixel = 1.0 / UIScreen.main.scale
        let fallbackBase = theme.mobile.isDark
            ? KeyTaoRgba(red: 28, green: 30, blue: 38, alpha: 255)
            : KeyTaoRgba(red: 236, green: 239, blue: 244, alpha: 255)
        let keyboardBase = KeyTaoColorMath.compositeOver(keyboard.background.rgba, background: fallbackBase)
        let rawBarBg = postCommit && toolbar.background.alpha > 0 ? toolbar.background.rgba : style.background.rgba
        let barBase = KeyTaoColorMath.compositeOver(rawBarBg, background: keyboardBase)
        backgroundColor = barBase.uiColor

        let fgRgba = KeyTaoColorMath.readableForeground(
            preferred: (postCommit && toolbar.foreground.alpha > 0 ? toolbar.foreground : style.foreground).rgba,
            over: barBase,
            fallbacks: [style.foreground.rgba, toolbar.foreground.rgba, keyboard.key.foreground.rgba],
            minRatio: 4.5
        )
        let accentCandidates = [
            theme.ui.accentColor?.rgba,
            style.selectedBorderColor.alpha >= 120 ? style.selectedBorderColor.rgba : nil,
            toolbar.activeBorderColor.alpha >= 120 ? toolbar.activeBorderColor.rgba : nil,
            style.selectedLabelColor.alpha >= 120 ? style.selectedLabelColor.rgba : nil,
            fgRgba,
        ].compactMap { $0 }
        let accentRgba = KeyTaoColorMath.readableAccent(
            candidates: accentCandidates,
            over: barBase,
            fallbackForeground: fgRgba,
            minRatio: 3.0
        )
        sparkle.tintColor = accentRgba.uiColor
        let dividerColor: UIColor = if style.borderColor.alpha >= 30 {
            style.borderColor.uiColor
        } else if toolbar.buttonBorderColor.alpha >= 30 {
            toolbar.buttonBorderColor.uiColor
        } else {
            fgRgba.uiColor.withAlphaComponent(0.24)
        }
        divider.backgroundColor = dividerColor
        dismiss.tintColor = fgRgba.uiColor

        let chipHeight = Self.height - 6
        let cornerRadius = min(max(6, style.cornerRadius), chipHeight / 2)
        let fontSize = 14.5 * max(0.85, min(1.2, style.fontScale))
        let chipFont = UIFont.keytaoThemeFont(
            family: theme.font.effectiveFamily,
            file: theme.font.effectiveFile,
            index: theme.font.effectiveIndex,
            size: fontSize,
            weight: theme.font.weight
        )

        let rawSelectedBg = style.selectedBackground.alpha > 0
            ? style.selectedBackground.rgba
            : (toolbar.selectedBackground.alpha > 0 ? toolbar.selectedBackground.rgba : toolbar.activeBackground.rgba)
        let selectedBg = KeyTaoColorMath.compositeOver(rawSelectedBg, background: barBase)
        let selectedFg = KeyTaoColorMath.readableForeground(
            preferred: (style.selectedForeground.alpha > 0 ? style.selectedForeground : toolbar.selectedForeground).rgba,
            over: selectedBg,
            fallbacks: [toolbar.selectedForeground.rgba, fgRgba],
            minRatio: 4.5
        )
        let selectedBorder: UIColor = if style.selectedBorderColor.alpha > 0 {
            style.selectedBorderColor.uiColor
        } else if toolbar.activeBorderColor.alpha > 0 {
            toolbar.activeBorderColor.uiColor
        } else {
            .clear
        }
        let selectedBorderWidth: CGFloat = selectedBorder == .clear
            ? 0
            : max(pixel, style.selectedBorderWidth > 0 ? style.selectedBorderWidth : toolbar.buttonBorderWidth)

        let rawItemBg: KeyTaoRgba = if style.itemBackground.alpha >= 20 {
            style.itemBackground.rgba
        } else if toolbar.buttonBackground.alpha >= 20 {
            toolbar.buttonBackground.rgba
        } else {
            keyboard.key.background.rgba
        }
        let itemBg = KeyTaoColorMath.compositeOver(rawItemBg, background: barBase)
        let itemFg = KeyTaoColorMath.readableForeground(
            preferred: style.foreground.rgba,
            over: itemBg,
            fallbacks: [toolbar.foreground.rgba, keyboard.key.foreground.rgba, fgRgba],
            minRatio: 4.5
        )
        let itemBorder: UIColor = if style.borderColor.alpha >= 16 {
            style.borderColor.uiColor
        } else if toolbar.buttonBorderColor.alpha >= 16 {
            toolbar.buttonBorderColor.uiColor
        } else {
            .clear
        }
        let itemBorderWidth: CGFloat = itemBorder == .clear
            ? 0
            : max(pixel, style.borderWidth > 0 ? style.borderWidth : toolbar.buttonBorderWidth)

        if candidates != self.candidates {
            self.candidates = candidates
            for chip in chips.arrangedSubviews { chip.removeFromSuperview() }
            for (position, candidate) in candidates.enumerated() {
                let highlighted = position == 0 && (postCommit || candidate.replace != nil)
                let chip = KeyTaoIOSCloudChipButton(height: chipHeight)
                chip.apply(
                    text: candidate.text,
                    replaceText: candidate.replace,
                    font: chipFont,
                    foreground: (highlighted ? selectedFg : itemFg).uiColor,
                    background: (highlighted ? selectedBg : itemBg).uiColor,
                    borderColor: highlighted ? selectedBorder : itemBorder,
                    borderWidth: highlighted ? selectedBorderWidth : itemBorderWidth,
                    cornerRadius: cornerRadius
                )
                chip.addAction(UIAction { [weak self] _ in self?.onSelect?(candidate) }, for: .touchUpInside)
                chips.addArrangedSubview(chip)
            }
            scroll.setContentOffset(.zero, animated: false)
        }
        for (position, view) in chips.arrangedSubviews.enumerated() {
            guard let chip = view as? KeyTaoIOSCloudChipButton, position < candidates.count else { continue }
            let highlighted = position == 0 && (postCommit || candidates[position].replace != nil)
            chip.apply(
                text: candidates[position].text,
                replaceText: candidates[position].replace,
                font: chipFont,
                foreground: (highlighted ? selectedFg : itemFg).uiColor,
                background: (highlighted ? selectedBg : itemBg).uiColor,
                borderColor: highlighted ? selectedBorder : itemBorder,
                borderWidth: highlighted ? selectedBorderWidth : itemBorderWidth,
                cornerRadius: cornerRadius
            )
        }
    }

    @objc private func dismissPredictions() { onDismiss?() }
}

/// Fixed-height prediction chip that lays out and draws its theme-font text
/// from cached CoreText ink bounds rather than `UIButton`'s font-metric label,
/// so fonts with extreme ascent, descent, or line gap are never clipped or
/// shifted off center.
private final class KeyTaoIOSCloudChipButton: UIButton {
    private static let horizontalPadding: CGFloat = 11

    private let fixedHeight: CGFloat
    private var text: String = ""
    private var replaceText: String?
    private var baseFont: UIFont = .systemFont(ofSize: 14.5)
    private var foregroundColor: UIColor = .label
    private var pillBackgroundColor: UIColor = .clear
    private var strokeColor: UIColor = .clear
    private var strokeWidth: CGFloat = 0
    private var pillCornerRadius: CGFloat = 6

    init(height: CGFloat) {
        self.fixedHeight = height
        super.init(frame: .zero)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        heightAnchor.constraint(equalToConstant: height).isActive = true
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { nil }

    override var isHighlighted: Bool {
        didSet {
            if isHighlighted != oldValue {
                setNeedsDisplay()
            }
        }
    }

    func apply(
        text: String,
        replaceText: String?,
        font: UIFont,
        foreground: UIColor,
        background: UIColor,
        borderColor: UIColor,
        borderWidth: CGFloat,
        cornerRadius: CGFloat
    ) {
        self.text = text
        self.replaceText = replaceText
        self.baseFont = font
        self.foregroundColor = foreground
        self.pillBackgroundColor = background
        self.strokeColor = borderColor
        self.strokeWidth = borderWidth
        self.pillCornerRadius = cornerRadius
        self.accessibilityLabel = replaceText.map { "\($0) 替换为 \(text)" } ?? text
        invalidateIntrinsicContentSize()
        setNeedsDisplay()
    }

    private func fittedPlacement(for height: CGFloat) -> KeyTaoFittedTextPlacement {
        let verticalPad = max(1, strokeWidth)
        let boxH = max(1, height - verticalPad * 2)
        let placed = KeyTaoIOSTextMetrics.placement(for: baseFont, boxHeight: boxH)
        return KeyTaoFittedTextPlacement(
            font: placed.font,
            metrics: placed.metrics,
            baselineOffsetFromTop: verticalPad + placed.baselineOffsetFromTop
        )
    }

    override var intrinsicContentSize: CGSize {
        let placed = fittedPlacement(for: fixedHeight)
        let fullText = replaceText.map { "\($0) \(text)" } ?? text
        let textWidth = ceil(KeyTaoIOSTextMetrics.measureWidth(fullText, font: placed.font))
        return CGSize(width: textWidth + Self.horizontalPadding * 2, height: fixedHeight)
    }

    override func draw(_ rect: CGRect) {
        guard rect.width > 0, rect.height > 0, let context = UIGraphicsGetCurrentContext() else { return }
        let radius = min(pillCornerRadius, rect.height * 0.5)
        let fillPath = UIBezierPath(roundedRect: rect, cornerRadius: radius)
        let fillColor = isHighlighted ? pillBackgroundColor.withAlphaComponent(max(0.65, pillBackgroundColor.cgColor.alpha * 0.8)) : pillBackgroundColor
        fillColor.setFill()
        fillPath.fill()

        if strokeWidth > 0, strokeColor != .clear {
            let inset = strokeWidth * 0.5
            let borderPath = UIBezierPath(
                roundedRect: rect.insetBy(dx: inset, dy: inset),
                cornerRadius: max(0, radius - inset)
            )
            borderPath.lineWidth = strokeWidth
            strokeColor.setStroke()
            borderPath.stroke()
        }

        let placed = fittedPlacement(for: rect.height)
        let baselineY = rect.minY + placed.baselineOffsetFromTop
        let textRect = rect.insetBy(dx: Self.horizontalPadding, dy: 0)
        guard textRect.width > 0 else { return }

        if let wrong = replaceText, !wrong.isEmpty {
            let strikeColor = foregroundColor.withAlphaComponent(0.58)
            let wrongWidth = KeyTaoIOSTextMetrics.measureWidth(wrong, font: placed.font)
            let suffix = " " + text
            let suffixWidth = KeyTaoIOSTextMetrics.measureWidth(suffix, font: placed.font)
            let totalWidth = wrongWidth + suffixWidth
            let startX = textRect.midX - totalWidth * 0.5
            let wrongRect = CGRect(x: startX, y: rect.minY, width: wrongWidth, height: rect.height)
            KeyTaoIOSTextMetrics.drawTextAtBaseline(
                wrong,
                rect: wrongRect,
                baselineY: baselineY,
                color: strikeColor,
                font: placed.font,
                alignment: .left
            )
            let strikeY = baselineY - placed.metrics.centerMid
            context.saveGState()
            strikeColor.setStroke()
            let line = UIBezierPath()
            line.lineWidth = max(1, 1 / UIScreen.main.scale)
            line.move(to: CGPoint(x: startX, y: strikeY))
            line.addLine(to: CGPoint(x: startX + wrongWidth, y: strikeY))
            line.stroke()
            context.restoreGState()

            let suffixRect = CGRect(x: startX + wrongWidth, y: rect.minY, width: suffixWidth, height: rect.height)
            KeyTaoIOSTextMetrics.drawTextAtBaseline(
                suffix,
                rect: suffixRect,
                baselineY: baselineY,
                color: foregroundColor,
                font: placed.font,
                alignment: .left
            )
        } else {
            KeyTaoIOSTextMetrics.drawTextAtBaseline(
                text,
                rect: textRect,
                baselineY: baselineY,
                color: foregroundColor,
                font: placed.font,
                alignment: .center
            )
        }
    }
}

private final class KeyTaoIOSAiSparkleView: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
    }

    required init?(coder: NSCoder) { nil }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        let size = min(bounds.width, bounds.height)
        guard size > 0 else { return }
        let unit = size / 24.0
        let ox = (bounds.width - size) * 0.5
        let oy = (bounds.height - size) * 0.5
        let base = tintColor ?? .label
        drawStar(cx: ox + 10.5 * unit, cy: oy + 11.5 * unit, radius: 8.0 * unit, insetRatio: 0.28, color: base.withAlphaComponent(1.0))
        drawStar(cx: ox + 18.5 * unit, cy: oy + 5.5 * unit, radius: 3.2 * unit, insetRatio: 0.30, color: base.withAlphaComponent(0.78))
        drawStar(cx: ox + 18.0 * unit, cy: oy + 18.0 * unit, radius: 2.7 * unit, insetRatio: 0.30, color: base.withAlphaComponent(0.55))
    }

    private func drawStar(cx: CGFloat, cy: CGFloat, radius: CGFloat, insetRatio: CGFloat, color: UIColor) {
        let i = radius * insetRatio
        let path = UIBezierPath()
        path.move(to: CGPoint(x: cx, y: cy - radius))
        path.addLine(to: CGPoint(x: cx + i, y: cy - i))
        path.addLine(to: CGPoint(x: cx + radius, y: cy))
        path.addLine(to: CGPoint(x: cx + i, y: cy + i))
        path.addLine(to: CGPoint(x: cx, y: cy + radius))
        path.addLine(to: CGPoint(x: cx - i, y: cy + i))
        path.addLine(to: CGPoint(x: cx - radius, y: cy))
        path.addLine(to: CGPoint(x: cx - i, y: cy - i))
        path.close()
        color.setFill()
        path.fill()
    }
}

extension UIScrollView {
    func hideEdgeEffects() {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            topEdgeEffect.isHidden = true
            bottomEdgeEffect.isHidden = true
            leftEdgeEffect.isHidden = true
            rightEdgeEffect.isHidden = true
        }
        #endif
    }
}
