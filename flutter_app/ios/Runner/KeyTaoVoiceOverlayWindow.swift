import CoreText
import UIKit

private enum KeyTaoVoiceOverlayPalette {
    static let baseBackground = dynamic(
        light: UIColor(red: 0.929, green: 0.949, blue: 0.984, alpha: 1.0), // #EDF2FB
        dark: UIColor(red: 0.063, green: 0.078, blue: 0.122, alpha: 1.0)   // #10141F
    )
    static let topLeftGlow = dynamic(
        light: UIColor(red: 0.788, green: 0.863, blue: 1.0, alpha: 1.0),   // #C9DCFF
        dark: UIColor(red: 0.122, green: 0.216, blue: 0.404, alpha: 1.0)  // #1F3767
    )
    static let bottomRightGlow = dynamic(
        light: UIColor(red: 0.867, green: 0.839, blue: 1.0, alpha: 1.0), // #DDD6FF
        dark: UIColor(red: 0.208, green: 0.165, blue: 0.388, alpha: 1.0) // #352A63
    )
    static let ink = dynamic(
        light: UIColor(red: 0.090, green: 0.110, blue: 0.169, alpha: 1.0), // #171C2B
        dark: UIColor(red: 0.933, green: 0.945, blue: 0.980, alpha: 1.0)   // #EEF1FA
    )
    static let sub = dynamic(
        light: UIColor(red: 0.357, green: 0.392, blue: 0.471, alpha: 1.0), // #5B6478
        dark: UIColor(red: 0.651, green: 0.686, blue: 0.773, alpha: 1.0)   // #A6AFC5
    )
    static let accent = dynamic(
        light: UIColor(red: 0.231, green: 0.451, blue: 0.851, alpha: 1.0), // #3B73D9
        dark: UIColor(red: 0.549, green: 0.690, blue: 1.0, alpha: 1.0)     // #8CB0FF
    )
    static let primaryStart = UIColor(red: 0.231, green: 0.451, blue: 0.851, alpha: 1.0) // #3B73D9
    static let primaryEnd = UIColor(red: 0.333, green: 0.345, blue: 0.863, alpha: 1.0)   // #5558DC
    static let secondaryFill = dynamic(
        light: UIColor(white: 1.0, alpha: 0.72),
        dark: UIColor(white: 1.0, alpha: 0.08)
    )
    static let secondaryBorder = dynamic(
        light: UIColor(red: 0.788, green: 0.827, blue: 0.910, alpha: 1.0), // #C9D3E8
        dark: UIColor(white: 1.0, alpha: 0.15)
    )

    private static func dynamic(light: UIColor, dark: UIColor) -> UIColor {
        UIColor { traits in
            traits.userInterfaceStyle == .dark ? dark : light
        }
    }
}

private enum KeyTaoVoiceIconFont {
    static let microphoneGlyph = "\u{EAF0}"

    private static let registeredFontName: String? = {
        let candidates: [URL?] = [
            Bundle.main.url(forResource: "keytao_icons", withExtension: "ttf"),
            Bundle.main.bundleURL
                .appendingPathComponent("Frameworks/App.framework/flutter_assets/assets/fonts/keytao_icons.ttf"),
        ]
        for case let url? in candidates where FileManager.default.fileExists(atPath: url.path) {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
            if UIFont(name: "KeyTaoIcons", size: 24) != nil {
                return "KeyTaoIcons"
            }
        }
        return nil
    }()

    static func font(size: CGFloat) -> UIFont? {
        guard let name = registeredFontName else { return nil }
        return UIFont(name: name, size: size)
    }
}

private final class KeyTaoVoiceBackgroundView: UIView {
    private let topLeftLayer = CAGradientLayer()
    private let bottomRightLayer = CAGradientLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = KeyTaoVoiceOverlayPalette.baseBackground
        topLeftLayer.type = .radial
        topLeftLayer.startPoint = CGPoint(x: 0.0, y: 0.0)
        topLeftLayer.endPoint = CGPoint(x: 1.0, y: 0.85)
        bottomRightLayer.type = .radial
        bottomRightLayer.startPoint = CGPoint(x: 1.0, y: 1.0)
        bottomRightLayer.endPoint = CGPoint(x: 0.0, y: 0.25)
        layer.addSublayer(topLeftLayer)
        layer.addSublayer(bottomRightLayer)
        updateGradientColors()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        topLeftLayer.frame = bounds
        bottomRightLayer.frame = bounds
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        updateGradientColors()
    }

    private func updateGradientColors() {
        let top = KeyTaoVoiceOverlayPalette.topLeftGlow.resolvedColor(with: traitCollection)
        let bottom = KeyTaoVoiceOverlayPalette.bottomRightGlow.resolvedColor(with: traitCollection)
        topLeftLayer.colors = [top.cgColor, top.withAlphaComponent(0.0).cgColor]
        bottomRightLayer.colors = [bottom.cgColor, bottom.withAlphaComponent(0.0).cgColor]
    }
}

/// Curved pointer arrow matching `design.html` pointing up-left toward the iOS system back pill.
private final class KeyTaoReturnArrowView: UIView {
    private let shapeLayer = CAShapeLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isAccessibilityElement = false
        shapeLayer.fillColor = UIColor.clear.cgColor
        shapeLayer.lineWidth = 2.4
        shapeLayer.lineCap = .round
        shapeLayer.lineJoin = .round
        layer.addSublayer(shapeLayer)
        updateStrokeColor()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let sx = bounds.width / 24.0
        let sy = bounds.height / 26.0
        let path = UIBezierPath()
        path.move(to: CGPoint(x: 20 * sx, y: 24 * sy))
        path.addCurve(
            to: CGPoint(x: 5 * sx, y: 6 * sy),
            controlPoint1: CGPoint(x: 20 * sx, y: 14 * sy),
            controlPoint2: CGPoint(x: 14 * sx, y: 8 * sy)
        )
        path.move(to: CGPoint(x: 5 * sx, y: 6 * sy))
        path.addLine(to: CGPoint(x: 11 * sx, y: 2 * sy))
        path.move(to: CGPoint(x: 5 * sx, y: 6 * sy))
        path.addLine(to: CGPoint(x: 10 * sx, y: 12 * sy))
        shapeLayer.frame = bounds
        shapeLayer.path = path.cgPath
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        updateStrokeColor()
    }

    private func updateStrokeColor() {
        shapeLayer.strokeColor = KeyTaoVoiceOverlayPalette.accent.resolvedColor(with: traitCollection).cgColor
    }
}

private final class KeyTaoGradientButton: UIButton {
    private let gradientLayer = CAGradientLayer()

    var usesPrimaryGradient = false {
        didSet { updateAppearance() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        gradientLayer.startPoint = CGPoint(x: 0.0, y: 0.0)
        gradientLayer.endPoint = CGPoint(x: 1.0, y: 1.0)
        gradientLayer.colors = [
            KeyTaoVoiceOverlayPalette.primaryStart.cgColor,
            KeyTaoVoiceOverlayPalette.primaryEnd.cgColor,
        ]
        layer.insertSublayer(gradientLayer, at: 0)
        layer.cornerRadius = 14
        layer.masksToBounds = true
        titleLabel?.adjustsFontForContentSizeCategory = true
        titleLabel?.numberOfLines = 2
        titleLabel?.textAlignment = .center
        contentEdgeInsets = UIEdgeInsets(top: 12, left: 16, bottom: 12, right: 16)
        updateAppearance()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        gradientLayer.frame = bounds
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        updateAppearance()
    }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.82 : (isEnabled ? 1.0 : 0.6) }
    }

    override var isEnabled: Bool {
        didSet { alpha = isEnabled ? 1.0 : 0.6 }
    }

    private func updateAppearance() {
        gradientLayer.isHidden = !usesPrimaryGradient
        if usesPrimaryGradient {
            backgroundColor = .clear
            layer.borderWidth = 0
            setTitleColor(.white, for: .normal)
        } else {
            backgroundColor = KeyTaoVoiceOverlayPalette.secondaryFill
            layer.borderWidth = 1
            layer.borderColor = KeyTaoVoiceOverlayPalette.secondaryBorder
                .resolvedColor(with: traitCollection).cgColor
            setTitleColor(KeyTaoVoiceOverlayPalette.ink, for: .normal)
        }
    }
}

private final class KeyTaoVoiceOrbView: UIView {
    private let outerRing = UIView()
    private let innerRing = UIView()
    private let circle = UIView()
    private let gradientLayer = CAGradientLayer()
    private let iconLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isAccessibilityElement = false

        outerRing.backgroundColor = KeyTaoVoiceOverlayPalette.primaryStart.withAlphaComponent(0.07)
        innerRing.backgroundColor = KeyTaoVoiceOverlayPalette.primaryStart.withAlphaComponent(0.13)
        addSubview(outerRing)
        addSubview(innerRing)
        addSubview(circle)

        gradientLayer.startPoint = CGPoint(x: 0.0, y: 0.0)
        gradientLayer.endPoint = CGPoint(x: 1.0, y: 1.0)
        gradientLayer.colors = [
            KeyTaoVoiceOverlayPalette.primaryStart.cgColor,
            KeyTaoVoiceOverlayPalette.primaryEnd.cgColor,
        ]
        circle.layer.addSublayer(gradientLayer)
        circle.clipsToBounds = true

        iconLabel.textAlignment = .center
        iconLabel.textColor = .white
        iconLabel.text = KeyTaoVoiceIconFont.microphoneGlyph
        circle.addSubview(iconLabel)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side = min(bounds.width, bounds.height)
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let circleSize = side * 0.59
        let innerSize = side * 0.78
        let outerSize = side

        outerRing.bounds = CGRect(x: 0, y: 0, width: outerSize, height: outerSize)
        outerRing.center = center
        outerRing.layer.cornerRadius = outerSize * 0.5

        innerRing.bounds = CGRect(x: 0, y: 0, width: innerSize, height: innerSize)
        innerRing.center = center
        innerRing.layer.cornerRadius = innerSize * 0.5

        circle.bounds = CGRect(x: 0, y: 0, width: circleSize, height: circleSize)
        circle.center = center
        circle.layer.cornerRadius = circleSize * 0.5
        gradientLayer.frame = circle.bounds

        iconLabel.frame = circle.bounds
        let iconSize = circleSize * 0.42
        iconLabel.font = KeyTaoVoiceIconFont.font(size: iconSize) ?? UIFont.systemFont(ofSize: iconSize, weight: .medium)
    }

    func update(level: Float, muted: Bool) {
        let clamped = CGFloat(min(max(level, 0.0), 1.0))
        let innerScale: CGFloat = muted ? 1.0 : (1.0 + clamped * 0.08)
        let outerScale: CGFloat = muted ? 1.0 : (1.0 + clamped * 0.14)
        circle.alpha = muted ? 0.55 : 1.0
        innerRing.isHidden = muted
        outerRing.isHidden = muted
        UIView.animate(withDuration: 0.12, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.innerRing.transform = CGAffineTransform(scaleX: innerScale, y: innerScale)
            self.outerRing.transform = CGAffineTransform(scaleX: outerScale, y: outerScale)
        }
    }
}

private final class KeyTaoVoiceOverlayViewController: UIViewController {
    var onCancel: (() -> Void)?
    var onPrimary: (() -> Void)?

    private let backgroundView = KeyTaoVoiceBackgroundView()
    private let backHintStack = UIStackView()
    private let returnArrow = KeyTaoReturnArrowView()
    private let backHintLabel = UILabel()

    private let scrollView = UIScrollView()
    private let contentStack = UIStackView()
    private let orbView = KeyTaoVoiceOrbView()
    private let titleLabel = UILabel()
    private let liveLabel = UILabel()

    private let buttonRow = UIStackView()
    private let cancelButton = KeyTaoGradientButton(type: .system)
    private let primaryButton = KeyTaoGradientButton(type: .system)

    private var orbWidthConstraint: NSLayoutConstraint?
    private var orbHeightConstraint: NSLayoutConstraint?
    private var currentKind: KeyTaoVoiceOverlayKind = .hidden

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityViewIsModal = true

        backgroundView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(backgroundView)

        backHintStack.axis = .horizontal
        backHintStack.alignment = .bottom
        backHintStack.spacing = 8
        backHintStack.translatesAutoresizingMaskIntoConstraints = false
        backHintStack.isAccessibilityElement = true
        backHintStack.accessibilityLabel = "点这里返回原应用"
        backHintStack.accessibilityTraits = .staticText

        returnArrow.translatesAutoresizingMaskIntoConstraints = false
        backHintLabel.text = "点这里返回"
        backHintLabel.textColor = KeyTaoVoiceOverlayPalette.accent
        backHintLabel.font = scaledFont(size: 16, weight: .semibold, style: .callout)
        backHintLabel.adjustsFontForContentSizeCategory = true
        backHintLabel.numberOfLines = 0
        backHintStack.addArrangedSubview(returnArrow)
        backHintStack.addArrangedSubview(backHintLabel)
        view.addSubview(backHintStack)

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.alwaysBounceVertical = false
        view.addSubview(scrollView)

        contentStack.axis = .vertical
        contentStack.alignment = .center
        contentStack.spacing = 16
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(contentStack)

        orbView.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.textColor = KeyTaoVoiceOverlayPalette.ink
        titleLabel.font = scaledFont(size: 24, weight: .semibold, style: .title2)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textAlignment = .center
        titleLabel.numberOfLines = 0
        titleLabel.accessibilityTraits = .header

        liveLabel.textColor = KeyTaoVoiceOverlayPalette.sub
        liveLabel.font = scaledFont(size: 17, weight: .regular, style: .body)
        liveLabel.adjustsFontForContentSizeCategory = true
        liveLabel.textAlignment = .center
        liveLabel.numberOfLines = 0

        contentStack.addArrangedSubview(orbView)
        contentStack.setCustomSpacing(24, after: orbView)
        contentStack.addArrangedSubview(titleLabel)
        contentStack.setCustomSpacing(10, after: titleLabel)
        contentStack.addArrangedSubview(liveLabel)

        buttonRow.axis = .horizontal
        buttonRow.distribution = .fillEqually
        buttonRow.spacing = 12
        buttonRow.translatesAutoresizingMaskIntoConstraints = false

        cancelButton.usesPrimaryGradient = false
        cancelButton.setTitle("取消", for: .normal)
        cancelButton.titleLabel?.font = scaledFont(size: 17, weight: .semibold, style: .body)
        cancelButton.addTarget(self, action: #selector(didTapCancel), for: .touchUpInside)

        primaryButton.usesPrimaryGradient = true
        primaryButton.setTitle("完成", for: .normal)
        primaryButton.titleLabel?.font = scaledFont(size: 17, weight: .semibold, style: .body)
        primaryButton.addTarget(self, action: #selector(didTapPrimary), for: .touchUpInside)

        buttonRow.addArrangedSubview(cancelButton)
        buttonRow.addArrangedSubview(primaryButton)
        view.addSubview(buttonRow)

        let safe = view.safeAreaLayoutGuide
        let orbWidth = orbView.widthAnchor.constraint(equalToConstant: 210)
        let orbHeight = orbView.heightAnchor.constraint(equalToConstant: 210)
        orbWidthConstraint = orbWidth
        orbHeightConstraint = orbHeight

        let buttonMaxWidth = buttonRow.widthAnchor.constraint(lessThanOrEqualToConstant: 440)
        let buttonPreferredWidth = buttonRow.widthAnchor.constraint(equalTo: safe.widthAnchor, constant: -60)
        buttonPreferredWidth.priority = .defaultHigh

        let contentMaxWidth = contentStack.widthAnchor.constraint(lessThanOrEqualToConstant: 480)
        let contentPreferredWidth = contentStack.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor, constant: -48)
        contentPreferredWidth.priority = .defaultHigh

        NSLayoutConstraint.activate([
            backgroundView.topAnchor.constraint(equalTo: view.topAnchor),
            backgroundView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            backgroundView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            backgroundView.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            returnArrow.widthAnchor.constraint(equalToConstant: 32),
            returnArrow.heightAnchor.constraint(equalToConstant: 36),
            backHintStack.topAnchor.constraint(equalTo: safe.topAnchor, constant: 8),
            backHintStack.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 24),
            backHintStack.trailingAnchor.constraint(lessThanOrEqualTo: safe.trailingAnchor, constant: -24),

            scrollView.topAnchor.constraint(equalTo: backHintStack.bottomAnchor, constant: 12),
            scrollView.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: buttonRow.topAnchor, constant: -16),

            contentStack.centerXAnchor.constraint(equalTo: scrollView.frameLayoutGuide.centerXAnchor),
            contentMaxWidth,
            contentPreferredWidth,
            contentStack.topAnchor.constraint(greaterThanOrEqualTo: scrollView.contentLayoutGuide.topAnchor, constant: 8),
            contentStack.bottomAnchor.constraint(lessThanOrEqualTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -8),
            contentStack.centerYAnchor.constraint(greaterThanOrEqualTo: scrollView.frameLayoutGuide.centerYAnchor, constant: -18),
            scrollView.contentLayoutGuide.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),

            orbWidth,
            orbHeight,
            titleLabel.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            liveLabel.widthAnchor.constraint(equalTo: contentStack.widthAnchor),

            buttonRow.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            buttonMaxWidth,
            buttonPreferredWidth,
            buttonRow.leadingAnchor.constraint(greaterThanOrEqualTo: safe.leadingAnchor, constant: 24),
            buttonRow.trailingAnchor.constraint(lessThanOrEqualTo: safe.trailingAnchor, constant: -24),
            buttonRow.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -24),
            cancelButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 48),
            primaryButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 48),
        ])

        updateOrbMetrics()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateOrbMetrics()
    }

    private func updateOrbMetrics() {
        let compactHeight = view.bounds.height < 520
        let orbSide: CGFloat = compactHeight ? 132 : 210
        if orbWidthConstraint?.constant != orbSide {
            orbWidthConstraint?.constant = orbSide
            orbHeightConstraint?.constant = orbSide
        }
        contentStack.setCustomSpacing(compactHeight ? 12 : 24, after: orbView)
    }

    func apply(state: KeyTaoVoiceOverlayState) {
        let kindChanged = currentKind != state.kind
        currentKind = state.kind

        switch state.kind {
        case .hidden:
            return
        case .listening:
            backHintStack.isHidden = false
            titleLabel.text = "可以说话了"
            liveLabel.text = state.combinedText
            liveLabel.isHidden = state.combinedText.isEmpty
            primaryButton.setTitle("完成", for: .normal)
            primaryButton.isEnabled = true
            orbView.update(level: keyTaoVoiceDisplayLevel(rms: state.level), muted: false)
        case .converting:
            backHintStack.isHidden = false
            titleLabel.text = "正在识别"
            liveLabel.text = state.combinedText
            liveLabel.isHidden = state.combinedText.isEmpty
            primaryButton.setTitle("完成", for: .normal)
            primaryButton.isEnabled = false
            orbView.update(level: 0, muted: false)
        case .permissionDenied:
            backHintStack.isHidden = true
            titleLabel.text = "需要麦克风权限"
            liveLabel.text = ""
            liveLabel.isHidden = true
            primaryButton.setTitle("打开设置", for: .normal)
            primaryButton.isEnabled = true
            orbView.update(level: 0, muted: true)
        }

        if kindChanged {
            UIAccessibility.post(notification: .screenChanged, argument: titleLabel)
        }
    }

    func updateLiveLevel(_ level: Float) {
        guard currentKind == .listening else { return }
        orbView.update(level: keyTaoVoiceDisplayLevel(rms: level), muted: false)
    }

    @objc private func didTapCancel() {
        onCancel?()
    }

    @objc private func didTapPrimary() {
        onPrimary?()
    }

    private func scaledFont(size: CGFloat, weight: UIFont.Weight, style: UIFont.TextStyle) -> UIFont {
        let base = UIFont.systemFont(ofSize: size, weight: weight)
        return UIFontMetrics(forTextStyle: style).scaledFont(for: base)
    }
}

/// Manages the dedicated UIWindow displayed above Flutter during voice dictation.
final class KeyTaoVoiceOverlayWindowPresenter {
    var onCancel: (() -> Void)?
    var onFinish: (() -> Void)?
    var onOpenSettings: (() -> Void)?

    private weak var attachedScene: UIWindowScene?
    private var window: UIWindow?
    private var viewController: KeyTaoVoiceOverlayViewController?
    private var latestState: KeyTaoVoiceOverlayState = .hidden

    func attachScene(_ scene: UIWindowScene?) {
        assert(Thread.isMainThread)
        if let scene {
            attachedScene = scene
        }
        if latestState.kind != .hidden {
            presentIfNeeded()
            viewController?.apply(state: latestState)
        }
    }

    func update(state: KeyTaoVoiceOverlayState) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.update(state: state)
            }
            return
        }
        latestState = state
        if state.kind == .hidden {
            dismiss()
            return
        }
        presentIfNeeded()
        viewController?.apply(state: state)
    }

    /// Updates only the orb level of an already-shown listening overlay; never shows a window
    /// and never changes the overlay phase.
    func updateLiveLevel(_ level: Float) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.updateLiveLevel(level)
            }
            return
        }
        guard latestState.kind == .listening,
              let window, !window.isHidden,
              let viewController else {
            return
        }
        let clamped = level.isFinite ? min(1, max(0, level)) : 0
        latestState = KeyTaoVoiceOverlayState(
            kind: latestState.kind,
            fixed: latestState.fixed,
            open: latestState.open,
            level: clamped
        )
        viewController.updateLiveLevel(clamped)
    }

    private func presentIfNeeded() {
        if let window {
            if window.isHidden {
                window.isHidden = false
                window.makeKeyAndVisible()
            }
            return
        }
        let scene = attachedScene ?? UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive })
            ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first

        let overlayWindow: UIWindow
        if let scene {
            overlayWindow = UIWindow(windowScene: scene)
        } else {
            overlayWindow = UIWindow(frame: UIScreen.main.bounds)
        }
        overlayWindow.windowLevel = .normal + 1
        overlayWindow.backgroundColor = .clear

        let controller = KeyTaoVoiceOverlayViewController()
        controller.onCancel = { [weak self] in
            self?.onCancel?()
        }
        controller.onPrimary = { [weak self] in
            guard let self else { return }
            if self.latestState.kind == .permissionDenied {
                self.onOpenSettings?()
            } else {
                self.onFinish?()
            }
        }

        overlayWindow.rootViewController = controller
        overlayWindow.isHidden = false
        overlayWindow.makeKeyAndVisible()
        window = overlayWindow
        viewController = controller
    }

    private func dismiss() {
        guard let window else { return }
        window.isHidden = true
        window.rootViewController = nil
        self.window = nil
        self.viewController = nil
    }
}
