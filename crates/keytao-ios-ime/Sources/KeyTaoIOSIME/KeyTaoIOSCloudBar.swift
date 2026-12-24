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
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            scroll.topEdgeEffect.isHidden = true
            scroll.bottomEdgeEffect.isHidden = true
            scroll.leftEdgeEffect.isHidden = true
            scroll.rightEdgeEffect.isHidden = true
        }
        #endif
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
        let style = theme.mobile.candidateBar
        backgroundColor = KeyTaoColorMath.compositeOver(
            style.background.rgba, background: theme.mobile.keyboard.background.rgba
        ).uiColor
        let fg = style.foreground.uiColor
        let accentPick = theme.ui.accentColor
            ?? (style.selectedBorderColor.alpha >= 120 ? style.selectedBorderColor : nil)
            ?? (style.selectedLabelColor.alpha >= 120 ? style.selectedLabelColor : nil)
            ?? style.foreground
        let accent = UIColor(
            red: CGFloat(accentPick.red) / 255,
            green: CGFloat(accentPick.green) / 255,
            blue: CGFloat(accentPick.blue) / 255,
            alpha: 1
        )
        sparkle.tintColor = accent
        divider.backgroundColor = fg.withAlphaComponent(0.24)
        dismiss.tintColor = fg
        if candidates != self.candidates {
            self.candidates = candidates
            for chip in chips.arrangedSubviews { chip.removeFromSuperview() }
            for candidate in candidates {
                let chip = UIButton(type: .system)
                var config = UIButton.Configuration.plain()
                if let wrong = candidate.replace {
                    let diff = NSMutableAttributedString(string: wrong, attributes: [
                        .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                        .foregroundColor: UIColor.systemRed.withAlphaComponent(0.75),
                    ])
                    diff.append(NSAttributedString(string: " " + candidate.text))
                    config.attributedTitle = AttributedString(diff)
                } else {
                    config.title = candidate.text
                }
                config.titleLineBreakMode = .byClipping
                config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 11, bottom: 0, trailing: 11)
                config.cornerStyle = .capsule
                config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                    var attributes = attributes
                    attributes.font = .systemFont(ofSize: 15, weight: .medium)
                    return attributes
                }
                chip.configuration = config
                chip.heightAnchor.constraint(equalToConstant: Self.height - 6).isActive = true
                chip.setContentCompressionResistancePriority(.required, for: .horizontal)
                chip.addAction(UIAction { [weak self] _ in self?.onSelect?(candidate) }, for: .touchUpInside)
                chips.addArrangedSubview(chip)
            }
            scroll.setContentOffset(.zero, animated: false)
        }
        for case let chip as UIButton in chips.arrangedSubviews {
            chip.configuration?.baseForegroundColor = style.selectedForeground.uiColor
            chip.configuration?.background.backgroundColor = style.selectedBackground.uiColor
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
