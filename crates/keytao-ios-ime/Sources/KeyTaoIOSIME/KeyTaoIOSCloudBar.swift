import UIKit

final class KeyTaoIOSCloudBar: UIView {
    static let height: CGFloat = 34

    var onSelect: ((KeyTaoCandidate) -> Void)?
    var onDismiss: (() -> Void)?

    private let cloud = UIImageView(image: UIImage(systemName: "cloud.fill"))
    private let fallback = UILabel()
    private let divider = UIView()
    private let loadingSpinner = UIActivityIndicatorView(style: .medium)
    private let loadingLabel = UILabel()
    private let loadingView = UIStackView()
    private let scroll = UIScrollView()
    private let chips = UIStackView()
    private let dismiss = UIButton(type: .system)
    private var candidates: [KeyTaoCandidate] = []

    init() {
        super.init(frame: .zero)
        isHidden = true
        clipsToBounds = true
        accessibilityIdentifier = "keytao-cloud-predictions"

        cloud.contentMode = .scaleAspectFit
        fallback.text = "☁"
        fallback.textAlignment = .center
        fallback.font = .systemFont(ofSize: 16)
        fallback.isHidden = cloud.image != nil
        cloud.isAccessibilityElement = cloud.image != nil
        cloud.accessibilityLabel = "云联想"
        fallback.accessibilityLabel = cloud.accessibilityLabel
        scroll.showsHorizontalScrollIndicator = false
        scroll.isDirectionalLockEnabled = true
        chips.spacing = 5
        loadingSpinner.transform = CGAffineTransform(scaleX: 0.72, y: 0.72)
        loadingSpinner.hidesWhenStopped = true
        loadingLabel.text = "联想中…"
        loadingLabel.font = .systemFont(ofSize: 13, weight: .regular)
        loadingView.axis = .horizontal
        loadingView.alignment = .center
        loadingView.spacing = 4
        loadingView.isHidden = true
        loadingView.addArrangedSubview(loadingSpinner)
        loadingView.addArrangedSubview(loadingLabel)
        dismiss.setImage(UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 11)), for: .normal)
        dismiss.accessibilityLabel = "关闭云联想"
        dismiss.addTarget(self, action: #selector(dismissPredictions), for: .touchUpInside)

        let row = UIStackView(arrangedSubviews: [cloud, divider, loadingView, scroll, dismiss])
        row.spacing = 6
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        fallback.translatesAutoresizingMaskIntoConstraints = false
        addSubview(fallback)
        chips.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(chips)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            row.heightAnchor.constraint(equalToConstant: Self.height),
            cloud.widthAnchor.constraint(equalToConstant: 20),
            cloud.heightAnchor.constraint(equalToConstant: 16),
            fallback.centerXAnchor.constraint(equalTo: cloud.centerXAnchor),
            fallback.centerYAnchor.constraint(equalTo: cloud.centerYAnchor),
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

    func update(candidates: [KeyTaoCandidate], loading: Bool = false, postCommit: Bool, theme: KeyTaoImeTheme) {
        let showLoading = loading && candidates.isEmpty
        dismiss.isHidden = !postCommit || showLoading
        let style = theme.mobile.candidateBar
        backgroundColor = KeyTaoColorMath.compositeOver(
            style.background.rgba, background: theme.mobile.keyboard.background.rgba
        ).uiColor
        cloud.tintColor = style.foreground.uiColor
        fallback.textColor = cloud.tintColor
        divider.backgroundColor = cloud.tintColor.withAlphaComponent(0.24)
        dismiss.tintColor = cloud.tintColor
        loadingSpinner.color = cloud.tintColor.withAlphaComponent(0.75)
        loadingLabel.textColor = cloud.tintColor.withAlphaComponent(0.75)
        loadingView.isHidden = !showLoading
        scroll.isHidden = showLoading
        if showLoading {
            loadingSpinner.startAnimating()
        } else {
            loadingSpinner.stopAnimating()
        }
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
