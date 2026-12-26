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
        dismiss.setImage(UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 11)), for: .normal)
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
        let chipFont: UIFont = {
            let weight: UIFont.Weight = switch theme.font.weight {
            case .ultraLight: .ultraLight
            case .thin: .thin
            case .light: .light
            case .regular: .regular
            case .medium: .medium
            case .semiBold: .semibold
            case .bold: .bold
            case .heavy: .heavy
            case .black: .black
            }
            if let family = theme.font.effectiveFamily, !family.isEmpty,
               let custom = UIFont(name: family, size: fontSize) {
                return custom
            }
            return .systemFont(ofSize: fontSize, weight: weight)
        }()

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
                let chip = UIButton(type: .system)
                var config = UIButton.Configuration.filled()
                if let wrong = candidate.replace {
                    let strikeColor = (highlighted ? selectedFg : itemFg).uiColor.withAlphaComponent(0.58)
                    let diff = NSMutableAttributedString(string: wrong, attributes: [
                        .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                        .foregroundColor: strikeColor,
                    ])
                    diff.append(NSAttributedString(string: " " + candidate.text))
                    config.attributedTitle = AttributedString(diff)
                } else {
                    config.title = candidate.text
                }
                config.titleLineBreakMode = .byClipping
                config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 11, bottom: 0, trailing: 11)
                config.background.cornerRadius = cornerRadius
                config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                    var attributes = attributes
                    attributes.font = chipFont
                    return attributes
                }
                chip.configuration = config
                chip.heightAnchor.constraint(equalToConstant: chipHeight).isActive = true
                chip.setContentCompressionResistancePriority(.required, for: .horizontal)
                chip.addAction(UIAction { [weak self] _ in self?.onSelect?(candidate) }, for: .touchUpInside)
                chips.addArrangedSubview(chip)
            }
            scroll.setContentOffset(.zero, animated: false)
        }
        for (position, view) in chips.arrangedSubviews.enumerated() {
            guard let chip = view as? UIButton, position < candidates.count else { continue }
            let highlighted = position == 0 && (postCommit || candidates[position].replace != nil)
            chip.configuration?.baseForegroundColor = (highlighted ? selectedFg : itemFg).uiColor
            chip.configuration?.baseBackgroundColor = (highlighted ? selectedBg : itemBg).uiColor
            chip.configuration?.background.cornerRadius = cornerRadius
            chip.configuration?.background.strokeColor = highlighted ? selectedBorder : itemBorder
            chip.configuration?.background.strokeWidth = highlighted ? selectedBorderWidth : itemBorderWidth
            if let wrong = candidates[position].replace {
                let strikeColor = (highlighted ? selectedFg : itemFg).uiColor.withAlphaComponent(0.58)
                let diff = NSMutableAttributedString(string: wrong, attributes: [
                    .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                    .foregroundColor: strikeColor,
                ])
                diff.append(NSAttributedString(string: " " + candidates[position].text))
                chip.configuration?.attributedTitle = AttributedString(diff)
            }
        }
    }

    @objc private func dismissPredictions() { onDismiss?() }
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
