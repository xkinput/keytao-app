#if canImport(UIKit)
import QuartzCore
import UIKit

/// Pure vector handwriting pad + first-use download UI (`CAShapeLayer` only, zero pad-size bitmap).
///
/// Visual specification from approved mockups (`handwriting-kb-1.html`, `handwriting-download-2.html`)
/// and Contract Section 2:
/// - Smooth ink with round caps/joins, stroke width `6 * (padHeight / 176)`, incremental
///   `activeInkLayer` updated per move without recalculating finished strokes in `committedInkLayer`.
/// - Centered `176`-wide download block (never wider than `padWidth - 24`, scaled down when
///   `padHeight < 176`, button minimum height `44`; if both cells and button do not fit, only the
///   button is shown).
/// - Practice cells `176 × 88` (`viewBox 0 0 160 80`), corner radius `12`, 1 px border and center
///   divider in function-key border color, dashed cross lines (`3 / 3.5`), 9 strokes of `手写`
///   filled incrementally via `CAShapeLayer.strokeEnd` (`clamp(p * 9 - i, 0, 1)`).
/// - Pill button `176 × 44`, corner radius `12`, accent fill with >= 4.5:1 contrast for
///   `missing`/`failed`, 45%-blended function-key track + left-anchored progress fill for
///   `downloading`, 250 ms fade-out (opacity + scale 0.97) on `ready` while immediately accepting
///   writing, respecting `UIAccessibility.isReduceMotionEnabled`.
final class KeyTaoIOSHandwritingPadView: UIView {
    struct Palette: Equatable {
        let padBackground: UIColor
        let padBorder: UIColor
        let ink: UIColor
        let paleStroke: UIColor
        let fnBackground: UIColor
        let fnBorder: UIColor
        let accent: UIColor
        let toggleAccent: UIColor
        let onAccent: UIColor
        let downloadingTrack: UIColor
        let downloadingFill: UIColor
        let downloadingText: UIColor
        let downloadingClose: UIColor
        let cornerRadius: CGFloat
        let borderWidth: CGFloat
        let isGlass: Bool
    }

    // MARK: - Callbacks

    var onDownloadButtonTapped: (() -> Void)?
    var onInkPresenceChanged: ((Bool) -> Void)?

    // MARK: - Ink Vector Layers (Zero Bitmaps)

    static let toggleHitSize: CGFloat = 44.0
    static let toggleEdgeInset: CGFloat = 4.0
    static let toggleIconSize: CGFloat = 22.0

    private let toggleIconLayer = CAShapeLayer()
    private let committedInkLayer = CAShapeLayer()
    private let activeInkLayer = CAShapeLayer()
    private var committedStrokePaths: [CGPath] = []
    private var committedCombinedPath = CGMutablePath()
    private var activeStrokePath = CGMutablePath()
    private var activeStrokePoints: [CGPoint] = []
    private var currentStrokeWidth: CGFloat = 6.0
    private var toggleButtonAvailable: Bool = false
    private var isTallMode: Bool = false
    private var lastReportedHasInk: Bool = false

    // MARK: - Download Block Views & Layers

    private let downloadContainerView = UIView()
    private let cellsView = PracticeCellsView()
    private let actionButton = UIControl()
    private let progressFillLayer = CALayer()
    private let buttonIconLabel = UILabel()
    private let buttonTitleLabel = UILabel()
    private let buttonSizeLabel = UILabel()
    private let buttonProgressLabel = UILabel()
    private let buttonCloseLabel = UILabel()

    private var currentState: KeyTaoHandwritingDownloadState = .checking
    private var modelInfo: KeyTaoHandwritingModelInfo = .fallbackIPhone
    private var palette: Palette?
    private var lastAppliedProgress: Double = 0
    private var isFadingOutReady: Bool = false

    // MARK: - Init

    override init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        backgroundColor = .clear
        isOpaque = false
        clipsToBounds = true
        // KeyboardView handles pad touches directly (coalesced touches, single-pointer lock)
        // so touches on the pad do not conflict with key touches; download button hit-test is
        // routed cleanly through `hitTestDownloadButton(at:)`.
        isUserInteractionEnabled = false

        configureToggleIconLayer(toggleIconLayer)
        configureInkLayer(committedInkLayer)
        configureInkLayer(activeInkLayer)
        layer.addSublayer(toggleIconLayer)
        layer.addSublayer(committedInkLayer)
        layer.addSublayer(activeInkLayer)

        downloadContainerView.backgroundColor = .clear
        downloadContainerView.isHidden = true
        downloadContainerView.isUserInteractionEnabled = false
        addSubview(downloadContainerView)

        cellsView.backgroundColor = .clear
        cellsView.isUserInteractionEnabled = false
        downloadContainerView.addSubview(cellsView)

        actionButton.clipsToBounds = true
        actionButton.layer.cornerRadius = 12
        actionButton.isUserInteractionEnabled = false
        downloadContainerView.addSubview(actionButton)

        progressFillLayer.isHidden = true
        actionButton.layer.addSublayer(progressFillLayer)

        buttonIconLabel.textAlignment = .center
        buttonIconLabel.isUserInteractionEnabled = false
        actionButton.addSubview(buttonIconLabel)

        buttonTitleLabel.textAlignment = .center
        buttonTitleLabel.lineBreakMode = .byTruncatingTail
        buttonTitleLabel.adjustsFontSizeToFitWidth = true
        buttonTitleLabel.minimumScaleFactor = 0.78
        buttonTitleLabel.isUserInteractionEnabled = false
        actionButton.addSubview(buttonTitleLabel)

        buttonSizeLabel.textAlignment = .center
        buttonSizeLabel.isUserInteractionEnabled = false
        actionButton.addSubview(buttonSizeLabel)

        buttonProgressLabel.textAlignment = .left
        buttonProgressLabel.adjustsFontSizeToFitWidth = true
        buttonProgressLabel.minimumScaleFactor = 0.80
        buttonProgressLabel.isUserInteractionEnabled = false
        actionButton.addSubview(buttonProgressLabel)

        buttonCloseLabel.textAlignment = .center
        buttonCloseLabel.isUserInteractionEnabled = false
        actionButton.addSubview(buttonCloseLabel)

        updateButtonFonts()

        activeStrokePoints.reserveCapacity(128)
        committedStrokePaths.reserveCapacity(32)
    }

    private func updateButtonFonts() {
        let titleBase = UIFont.systemFont(ofSize: 16, weight: .semibold)
        buttonTitleLabel.font = UIFontMetrics(forTextStyle: .callout)
            .scaledFont(for: titleBase, maximumPointSize: 19, compatibleWith: traitCollection)
        let sizeBase = UIFont.systemFont(ofSize: 13, weight: .medium)
        buttonSizeLabel.font = UIFontMetrics(forTextStyle: .footnote)
            .scaledFont(for: sizeBase, maximumPointSize: 15, compatibleWith: traitCollection)
        let progressBase = UIFont.monospacedDigitSystemFont(ofSize: 14, weight: .semibold)
        buttonProgressLabel.font = UIFontMetrics(forTextStyle: .subheadline)
            .scaledFont(for: progressBase, maximumPointSize: 17, compatibleWith: traitCollection)
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory {
            updateButtonFonts()
            setNeedsLayout()
        }
    }

    private func configureToggleIconLayer(_ shape: CAShapeLayer) {
        shape.fillColor = nil
        shape.lineCap = .round
        shape.lineJoin = .round
        shape.lineWidth = 1.9 * (Self.toggleIconSize / 24.0)
        shape.isHidden = true
        shape.opacity = 1.0
        shape.actions = [
            "path": NSNull(),
            "position": NSNull(),
            "bounds": NSNull(),
            "lineWidth": NSNull(),
            "strokeColor": NSNull(),
            "hidden": NSNull(),
            "opacity": NSNull(),
        ]
    }

    private func configureInkLayer(_ shape: CAShapeLayer) {
        shape.fillColor = nil
        shape.lineCap = .round
        shape.lineJoin = .round
        shape.lineWidth = currentStrokeWidth
        shape.actions = [
            "path": NSNull(),
            "position": NSNull(),
            "bounds": NSNull(),
            "lineWidth": NSNull(),
            "strokeColor": NSNull(),
        ]
    }

    // MARK: - Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        committedInkLayer.frame = bounds
        activeInkLayer.frame = bounds
        let nextWidth = Self.strokeWidth(forPadSize: bounds.size)
        if abs(nextWidth - currentStrokeWidth) > 0.01 {
            currentStrokeWidth = nextWidth
            committedInkLayer.lineWidth = nextWidth
            activeInkLayer.lineWidth = nextWidth
        }
        layoutToggleIconLayer(animatedOpacity: false)
        CATransaction.commit()
        layoutDownloadBlock(animateProgress: false)
    }

    static func strokeWidth(forPadHeight height: CGFloat) -> CGFloat {
        guard height > 0 else { return 6.0 }
        return max(2.0, 6.0 * (height / 176.0))
    }

    static func strokeWidth(forPadSize size: CGSize) -> CGFloat {
        guard size.height > 0 else { return 6.0 }
        let effectiveHeight = size.width > 0 ? min(size.height, size.width * 0.7) : size.height
        return max(2.0, min(7.5, 6.0 * (effectiveHeight / 176.0)))
    }

    // MARK: - Theme & Palette

    private static func blend(_ fg: KeyTaoRgba, over bg: KeyTaoRgba, alpha: Double) -> KeyTaoRgba {
        let clamped = max(0.0, min(1.0, alpha))
        let fgWithAlpha = KeyTaoRgba(
            red: fg.red,
            green: fg.green,
            blue: fg.blue,
            alpha: Int((clamped * 255.0).rounded())
        )
        return KeyTaoColorMath.compositeOver(fgWithAlpha, background: bg)
    }

    static func resolvePalette(
        theme: KeyTaoImeTheme,
        keyStyle: KeyTaoImeTheme.KeyStyle,
        fnStyle: KeyTaoImeTheme.KeyStyle,
        isGlass: Bool,
        displayScale: CGFloat
    ) -> Palette {
        let isDark = theme.ui.effectiveColorScheme == "dark"
        let fallbackBase = isDark
            ? KeyTaoRgba(red: 24, green: 28, blue: 36, alpha: 255)
            : KeyTaoRgba(red: 233, green: 240, blue: 252, alpha: 255)
        let keyboard = theme.mobile.keyboard
        let barStyle = theme.mobile.candidateBar
        let keyboardBase = KeyTaoColorMath.compositeOver(keyboard.background.rgba, background: fallbackBase)
        let padBase = KeyTaoColorMath.compositeOver(keyStyle.background.rgba, background: keyboardBase)
        let fnBgRgba = KeyTaoColorMath.compositeOver(fnStyle.background.rgba, background: keyboardBase)

        let inkRgba = KeyTaoColorMath.readableForeground(
            preferred: keyStyle.foreground.rgba,
            over: padBase,
            fallbacks: [barStyle.foreground.rgba, keyboard.toolbar.foreground.rgba],
            minRatio: 4.5
        )

        // Practice cells outline & divider: prefer theme fnBorder/keyBorder/fnBg when clearly
        // visible on padBase (contrast in [1.55, 3.2]); derive from ink over padBase on
        // borderless/transparent themes (keytao.blank, keytao.flow) and soften overly dark
        // function-key fills (keytao.keycap).
        let rawFnBorder = fnStyle.borderColor.alpha >= 48
            ? fnStyle.borderColor.rgba
            : (keyStyle.borderColor.alpha >= 48 ? keyStyle.borderColor.rgba : fnBgRgba)
        var fnBorderRgba = KeyTaoColorMath.compositeOver(rawFnBorder, background: padBase)
        let rawBorderContrast = KeyTaoColorMath.contrastRatio(fnBorderRgba, padBase)
        if rawBorderContrast < 1.55 {
            var derived = blend(inkRgba, over: padBase, alpha: 0.22)
            var a = 0.22
            while KeyTaoColorMath.contrastRatio(derived, padBase) < 1.65 && a < 0.46 {
                a += 0.03
                derived = blend(inkRgba, over: padBase, alpha: a)
            }
            fnBorderRgba = derived
        } else if rawBorderContrast > 3.2 {
            var softened = fnBorderRgba
            var a = 0.80
            while KeyTaoColorMath.contrastRatio(softened, padBase) > 2.8 && a > 0.20 {
                let candidate = blend(fnBorderRgba, over: padBase, alpha: a)
                if KeyTaoColorMath.contrastRatio(candidate, padBase) < 1.65 { break }
                softened = candidate
                a -= 0.06
            }
            fnBorderRgba = softened
        }

        // Pale `手写` guide strokes: always genuinely pale relative to ink (>= 4.5:1) yet
        // clearly visible over padBase (target contrast in [1.32, 1.80]).
        var paleStrokeRgba = KeyTaoColorMath.compositeOver(fnBgRgba, background: padBase)
        let rawPaleContrast = KeyTaoColorMath.contrastRatio(paleStrokeRgba, padBase)
        if rawPaleContrast < 1.32 {
            var derived = blend(inkRgba, over: padBase, alpha: 0.14)
            var a = 0.14
            while KeyTaoColorMath.contrastRatio(derived, padBase) < 1.38 && a < 0.36 {
                a += 0.02
                derived = blend(inkRgba, over: padBase, alpha: a)
            }
            paleStrokeRgba = derived
        } else if rawPaleContrast > 1.80 {
            var softened = paleStrokeRgba
            var a = 0.80
            while KeyTaoColorMath.contrastRatio(softened, padBase) > 1.72 && a >= 0.14 {
                let candidate = blend(paleStrokeRgba, over: padBase, alpha: a)
                if KeyTaoColorMath.contrastRatio(candidate, padBase) < 1.32 { break }
                softened = candidate
                a -= 0.06
            }
            paleStrokeRgba = softened
        }

        // Keep the theme's accent color untouched wherever it already achieves >= 4.5:1 with
        // white or darkInk text.
        let defaultAccent = isDark
            ? KeyTaoRgba(red: 156, green: 194, blue: 255, alpha: 255)
            : KeyTaoRgba(red: 47, green: 111, blue: 224, alpha: 255)
        let accentCandidates = [
            theme.ui.accentColor?.rgba,
            barStyle.selectedBorderColor.alpha >= 120 ? barStyle.selectedBorderColor.rgba : nil,
            barStyle.selectedBackground.alpha >= 120 ? barStyle.selectedBackground.rgba : nil,
            barStyle.selectedLabelColor.alpha >= 120 ? barStyle.selectedLabelColor.rgba : nil,
            defaultAccent,
        ].compactMap { $0 }
        let accentRaw = KeyTaoColorMath.readableAccent(
            candidates: accentCandidates,
            over: padBase,
            fallbackForeground: inkRgba,
            minRatio: 3.0
        )
        let toggleAccentRgba = KeyTaoColorMath.compositeOver(accentRaw, background: padBase)
        var accentRgba = toggleAccentRgba

        let white = KeyTaoRgba(red: 255, green: 255, blue: 255, alpha: 255)
        let darkInk = KeyTaoRgba(red: 16, green: 33, blue: 60, alpha: 255)
        let preferredOnAccent = isDark ? darkInk : white
        let alternateOnAccent = isDark ? white : darkInk
        let onAccentRgba: KeyTaoRgba
        if KeyTaoColorMath.contrastRatio(preferredOnAccent, accentRgba) >= 4.5 {
            onAccentRgba = preferredOnAccent
        } else if KeyTaoColorMath.contrastRatio(alternateOnAccent, accentRgba) >= 4.5 {
            onAccentRgba = alternateOnAccent
        } else {
            // Only adjust a mid-luminance accent where neither white nor darkInk passes 4.5:1.
            var adjusted = accentRgba
            var factor = 0.92
            while KeyTaoColorMath.contrastRatio(preferredOnAccent, adjusted) < 4.55 && factor >= 0.45 {
                adjusted = KeyTaoRgba(
                    red: max(0, min(255, Int((Double(accentRgba.red) * factor).rounded()))),
                    green: max(0, min(255, Int((Double(accentRgba.green) * factor).rounded()))),
                    blue: max(0, min(255, Int((Double(accentRgba.blue) * factor).rounded()))),
                    alpha: 255
                )
                factor -= 0.06
            }
            accentRgba = adjusted
            onAccentRgba = KeyTaoColorMath.readableForeground(
                preferred: preferredOnAccent,
                over: accentRgba,
                fallbacks: [white, darkInk],
                minRatio: 4.5
            )
        }

        // Downloading progress pill: quiet 45% track over padBase, clearly visible fill,
        // and text >= 4.5:1 (close >= 3.5:1) against BOTH track and fill.
        var trackRgba = blend(paleStrokeRgba, over: padBase, alpha: 0.45)
        if KeyTaoColorMath.contrastRatio(trackRgba, padBase) < 1.10 {
            trackRgba = blend(inkRgba, over: padBase, alpha: isDark ? 0.10 : 0.07)
        }
        var fillRgba = fnBorderRgba
        if KeyTaoColorMath.contrastRatio(fillRgba, trackRgba) < 1.25 {
            var derivedFill = blend(inkRgba, over: trackRgba, alpha: 0.16)
            var a = 0.16
            while KeyTaoColorMath.contrastRatio(derivedFill, trackRgba) < 1.30 && a < 0.34 {
                a += 0.03
                derivedFill = blend(inkRgba, over: trackRgba, alpha: a)
            }
            fillRgba = derivedFill
        }

        let textCandidates = [
            inkRgba,
            KeyTaoRgba(red: 18, green: 24, blue: 36, alpha: 255),
            white,
        ]
        func pickBestText(track: KeyTaoRgba, fill: KeyTaoRgba) -> (KeyTaoRgba, Double) {
            var best = inkRgba
            var bestMin = 0.0
            for candidate in textCandidates {
                let m = min(
                    KeyTaoColorMath.contrastRatio(candidate, track),
                    KeyTaoColorMath.contrastRatio(candidate, fill)
                )
                if m > bestMin {
                    bestMin = m
                    best = candidate
                }
            }
            return (best, bestMin)
        }

        var (bestText, bestMinRatio) = pickBestText(track: trackRgba, fill: fillRgba)
        if bestMinRatio < 4.55 {
            // Soften fillRgba toward padBase until progress text passes >= 4.55:1 on both
            // track and fill while keeping fill visibly distinct from track.
            var alpha = 0.88
            while bestMinRatio < 4.55 && alpha >= 0.20 {
                let candidateFill = blend(fillRgba, over: padBase, alpha: alpha)
                let (t, m) = pickBestText(track: trackRgba, fill: candidateFill)
                if m > bestMinRatio {
                    fillRgba = candidateFill
                    bestText = t
                    bestMinRatio = m
                }
                alpha -= 0.06
            }
        }
        if bestMinRatio < 4.55 {
            // Final safeguard: ensure track and fill are near padBase so inkRgba passes >= 4.5:1.
            trackRgba = blend(inkRgba, over: padBase, alpha: 0.08)
            fillRgba = blend(inkRgba, over: padBase, alpha: 0.22)
            (bestText, _) = pickBestText(track: trackRgba, fill: fillRgba)
        }

        let preferredClose = barStyle.commentColor.rgba
        let closeMinOnBoth = min(
            KeyTaoColorMath.contrastRatio(preferredClose, trackRgba),
            KeyTaoColorMath.contrastRatio(preferredClose, fillRgba)
        )
        let closeRgba = closeMinOnBoth >= 3.5 ? preferredClose : bestText

        // Avoid double border: when keyStyle.borderWidth > 0, KeyboardView.drawKeySurface already
        // draws the key border around the pad; only draw a subtle 1 px layer border otherwise.
        let padBorderColor: UIColor
        if keyStyle.borderColor.alpha >= 20 {
            padBorderColor = keyStyle.borderColor.uiColor
        } else {
            padBorderColor = fnBorderRgba.uiColor.withAlphaComponent(isDark ? 0.32 : 0.38)
        }
        let pixel = 1.0 / max(1.0, displayScale)
        let borderW: CGFloat = keyStyle.borderWidth > 0 ? 0 : pixel

        return Palette(
            padBackground: padBase.uiColor,
            padBorder: padBorderColor,
            ink: inkRgba.uiColor,
            paleStroke: paleStrokeRgba.uiColor,
            fnBackground: fnBgRgba.uiColor,
            fnBorder: fnBorderRgba.uiColor,
            accent: accentRgba.uiColor,
            toggleAccent: toggleAccentRgba.uiColor,
            onAccent: onAccentRgba.uiColor,
            downloadingTrack: trackRgba.uiColor,
            downloadingFill: fillRgba.uiColor,
            downloadingText: bestText.uiColor,
            downloadingClose: closeRgba.uiColor,
            cornerRadius: keyStyle.cornerRadius > 0 ? keyStyle.cornerRadius : 12,
            borderWidth: borderW,
            isGlass: isGlass
        )
    }

    func applyTheme(
        _ theme: KeyTaoImeTheme,
        keyStyle: KeyTaoImeTheme.KeyStyle,
        fnStyle: KeyTaoImeTheme.KeyStyle,
        isGlass: Bool
    ) {
        let scale = window?.screen.scale ?? traitCollection.displayScale
        let next = Self.resolvePalette(
            theme: theme,
            keyStyle: keyStyle,
            fnStyle: fnStyle,
            isGlass: isGlass,
            displayScale: scale > 0 ? scale : 2.0
        )
        guard next != palette else { return }
        palette = next

        layer.cornerRadius = next.cornerRadius
        layer.borderWidth = next.borderWidth
        layer.borderColor = next.padBorder.cgColor

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        committedInkLayer.strokeColor = next.ink.cgColor
        activeInkLayer.strokeColor = next.ink.cgColor
        toggleIconLayer.strokeColor = next.toggleAccent.cgColor
        CATransaction.commit()

        cellsView.applyColors(
            border: next.fnBorder,
            paleStroke: next.paleStroke,
            inkStroke: next.ink
        )
        applyStateAppearance(animateProgress: false)
    }

    // MARK: - Incremental Vector Ink API (Main Thread, Zero Bitmap, <= 4 ms/move)

    func beginStroke(at point: CGPoint) {
        let clamped = clampToBounds(point)
        activeStrokePoints.removeAll(keepingCapacity: true)
        activeStrokePoints.append(clamped)

        let path = CGMutablePath()
        path.move(to: clamped)
        // Tiny sub-pixel segment so a single-point dot renders immediately with round line cap.
        path.addLine(to: CGPoint(x: clamped.x + 0.01, y: clamped.y))
        activeStrokePath = path

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        activeInkLayer.path = activeStrokePath
        CATransaction.commit()
        notifyInkPresenceIfChanged(animatedOpacity: true)
    }

    func appendStrokePoints(_ points: [CGPoint]) {
        guard !activeStrokePoints.isEmpty else { return }
        var appended = false
        for raw in points {
            let p = clampToBounds(raw)
            let prev = activeStrokePoints[activeStrokePoints.count - 1]
            if prev.x == p.x && prev.y == p.y {
                continue
            }
            if activeStrokePoints.count == 1 {
                let mid = CGPoint(x: (prev.x + p.x) * 0.5, y: (prev.y + p.y) * 0.5)
                activeStrokePath.addLine(to: mid)
            } else {
                let mid = CGPoint(x: (prev.x + p.x) * 0.5, y: (prev.y + p.y) * 0.5)
                activeStrokePath.addQuadCurve(to: mid, control: prev)
            }
            activeStrokePoints.append(p)
            appended = true
        }
        guard appended else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        activeInkLayer.path = activeStrokePath
        CATransaction.commit()
    }

    func endStroke(at point: CGPoint?) {
        guard !activeStrokePoints.isEmpty else { return }
        if let point {
            let clamped = clampToBounds(point)
            let prev = activeStrokePoints[activeStrokePoints.count - 1]
            if prev.x != clamped.x || prev.y != clamped.y {
                activeStrokePath.addQuadCurve(
                    to: CGPoint(x: (prev.x + clamped.x) * 0.5, y: (prev.y + clamped.y) * 0.5),
                    control: prev
                )
                activeStrokePoints.append(clamped)
            }
            activeStrokePath.addLine(to: clamped)
        } else if let last = activeStrokePoints.last {
            activeStrokePath.addLine(to: last)
        }
        if let immutable = activeStrokePath.copy() {
            committedStrokePaths.append(immutable)
            committedCombinedPath.addPath(immutable)
        }
        activeStrokePoints.removeAll(keepingCapacity: true)
        activeStrokePath = CGMutablePath()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        committedInkLayer.path = committedCombinedPath
        activeInkLayer.path = nil
        CATransaction.commit()
        notifyInkPresenceIfChanged(animatedOpacity: true)
    }

    func finishActiveStroke() {
        endStroke(at: nil)
    }

    func discardActiveStroke() {
        guard !activeStrokePoints.isEmpty || activeInkLayer.path != nil else { return }
        activeStrokePoints.removeAll(keepingCapacity: true)
        activeStrokePath = CGMutablePath()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        activeInkLayer.path = nil
        CATransaction.commit()
        notifyInkPresenceIfChanged(animatedOpacity: true)
    }

    func popLastCommittedStroke() {
        guard !committedStrokePaths.isEmpty else { return }
        committedStrokePaths.removeLast()
        let rebuilt = CGMutablePath()
        for stroke in committedStrokePaths {
            rebuilt.addPath(stroke)
        }
        committedCombinedPath = rebuilt
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        committedInkLayer.path = committedStrokePaths.isEmpty ? nil : committedCombinedPath
        CATransaction.commit()
        notifyInkPresenceIfChanged(animatedOpacity: true)
    }

    func clearAllStrokes() {
        activeStrokePoints.removeAll(keepingCapacity: true)
        activeStrokePath = CGMutablePath()
        committedStrokePaths.removeAll(keepingCapacity: true)
        committedCombinedPath = CGMutablePath()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        activeInkLayer.path = nil
        committedInkLayer.path = nil
        CATransaction.commit()
        notifyInkPresenceIfChanged(animatedOpacity: true)
    }

    /// Directly loads strokes for screenshot/rendering harnesses without going through touches.
    func setStrokesForRendering(_ strokes: [[CGPoint]]) {
        clearAllStrokes()
        for stroke in strokes where !stroke.isEmpty {
            beginStroke(at: stroke[0])
            if stroke.count > 1 {
                appendStrokePoints(Array(stroke.dropFirst()))
            }
            endStroke(at: stroke.last)
        }
    }

    var hasInk: Bool { !committedStrokePaths.isEmpty || !activeStrokePoints.isEmpty }
    var committedStrokeCountForTesting: Int { committedStrokePaths.count }
    var hasActiveStrokeForTesting: Bool { !activeStrokePoints.isEmpty }
    var isDownloadButtonIconHiddenForTesting: Bool { buttonIconLabel.isHidden }
    var buttonTitleFontPointSizeForTesting: CGFloat { buttonTitleLabel.font?.pointSize ?? 0 }
    var isToggleButtonVisibleForTesting: Bool { !toggleIconLayer.isHidden }
    var isToggleButtonInteractiveForTesting: Bool { isToggleButtonInteractive }
    var toggleIconOpacityForTesting: Float { toggleIconLayer.opacity }
    var toggleButtonHitRectForTesting: CGRect { toggleButtonHitRect }
    var toggleIconFrameForTesting: CGRect { toggleIconLayer.frame }
    var hasInkForTesting: Bool { hasInk }

    // MARK: - Tall Mode Toggle Button (Corner Vector Icon)

    var toggleButtonHitRect: CGRect {
        CGRect(
            x: bounds.width - Self.toggleEdgeInset - Self.toggleHitSize,
            y: bounds.height - Self.toggleEdgeInset - Self.toggleHitSize,
            width: Self.toggleHitSize,
            height: Self.toggleHitSize
        )
    }

    var isToggleButtonVisible: Bool {
        guard toggleButtonAvailable,
              case .ready = currentState,
              bounds.width >= KeyTaoHandwritingTallPadSizing.minPadWidth,
              bounds.height >= KeyTaoHandwritingTallPadSizing.minPadHeight else {
            return false
        }
        return true
    }

    var isToggleButtonInteractive: Bool {
        isToggleButtonVisible && !hasInk
    }

    var toggleButtonAccessibilityLabel: String {
        isTallMode ? "回到键盘区" : "全屏手写"
    }

    func updateToggleButton(available: Bool, isTall: Bool) {
        let changed = (toggleButtonAvailable != available) || (isTallMode != isTall)
        toggleButtonAvailable = available
        isTallMode = isTall
        if changed || toggleIconLayer.path == nil {
            layoutToggleIconLayer(animatedOpacity: false)
        }
    }

    func containsToggleButton(at localPoint: CGPoint) -> Bool {
        isToggleButtonInteractive && toggleButtonHitRect.contains(localPoint)
    }

    func visibleToggleButtonFrame() -> CGRect? {
        isToggleButtonInteractive ? toggleButtonHitRect : nil
    }

    private func notifyInkPresenceIfChanged(animatedOpacity: Bool) {
        let nowHasInk = hasInk
        guard nowHasInk != lastReportedHasInk else { return }
        lastReportedHasInk = nowHasInk
        layoutToggleIconLayer(animatedOpacity: animatedOpacity)
        onInkPresenceChanged?(nowHasInk)
    }

    private func layoutToggleIconLayer(animatedOpacity: Bool) {
        let visible = isToggleButtonVisible
        let targetOpacity: Float = hasInk ? 0.30 : 1.0
        let hit = toggleButtonHitRect
        let iconSide = Self.toggleIconSize
        let iconFrame = CGRect(
            x: (hit.midX - iconSide * 0.5).rounded(),
            y: (hit.midY - iconSide * 0.5).rounded(),
            width: iconSide,
            height: iconSide
        )
        let path = isTallMode
            ? KeyTaoTablerIcons.arrowsDiagonalMinimize2Path(size: iconSide)
            : KeyTaoTablerIcons.arrowsDiagonalPath(size: iconSide)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        toggleIconLayer.isHidden = !visible
        toggleIconLayer.frame = iconFrame
        toggleIconLayer.path = path
        if let palette {
            toggleIconLayer.strokeColor = palette.toggleAccent.cgColor
        } else {
            toggleIconLayer.strokeColor = UIColor.systemBlue.cgColor
        }
        CATransaction.commit()

        if visible && animatedOpacity && !UIAccessibility.isReduceMotionEnabled && abs(toggleIconLayer.opacity - targetOpacity) > 0.001 {
            let anim = CABasicAnimation(keyPath: "opacity")
            anim.fromValue = toggleIconLayer.presentation()?.opacity ?? toggleIconLayer.opacity
            anim.toValue = targetOpacity
            anim.duration = 0.15
            anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
            toggleIconLayer.add(anim, forKey: "toggleInkOpacity")
        } else {
            toggleIconLayer.removeAnimation(forKey: "toggleInkOpacity")
        }
        toggleIconLayer.opacity = targetOpacity
    }

    private func clampToBounds(_ p: CGPoint) -> CGPoint {
        guard bounds.width > 0, bounds.height > 0 else { return .zero }
        let x = min(max(p.x.isFinite ? p.x : 0, 0), bounds.width)
        let y = min(max(p.y.isFinite ? p.y : 0, 0), bounds.height)
        return CGPoint(x: x, y: y)
    }

    // MARK: - Download Block State & Hit-Testing

    func update(
        downloadState: KeyTaoHandwritingDownloadState,
        modelInfo: KeyTaoHandwritingModelInfo,
        animateReadyFade: Bool
    ) {
        let prevState = currentState
        currentState = downloadState
        self.modelInfo = modelInfo

        let shouldShowBlock: Bool
        switch downloadState {
        case .checking, .ready:
            shouldShowBlock = false
        case .missing, .downloading, .failed:
            shouldShowBlock = true
        }

        if shouldShowBlock {
            isFadingOutReady = false
            downloadContainerView.layer.removeAllAnimations()
            downloadContainerView.isHidden = false
            downloadContainerView.alpha = 1.0
            downloadContainerView.transform = .identity
            let animateProgress: Bool
            if case .downloading = prevState, case .downloading = downloadState {
                animateProgress = true
            } else {
                animateProgress = false
            }
            applyStateAppearance(animateProgress: animateProgress)
        } else if animateReadyFade && !downloadContainerView.isHidden && !UIAccessibility.isReduceMotionEnabled {
            // Contract Section 2: fade out in 250 ms (opacity + scale 0.97);
            // writing is possible immediately even during fade.
            isFadingOutReady = true
            cellsView.setProgress(1.0, animated: false)
            UIView.animate(
                withDuration: 0.25,
                delay: 0,
                options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction],
                animations: {
                    self.downloadContainerView.alpha = 0
                    self.downloadContainerView.transform = CGAffineTransform(scaleX: 0.97, y: 0.97)
                },
                completion: { [weak self] _ in
                    guard let self, self.isFadingOutReady else { return }
                    self.isFadingOutReady = false
                    self.downloadContainerView.isHidden = true
                    self.downloadContainerView.alpha = 1
                    self.downloadContainerView.transform = .identity
                }
            )
        } else {
            isFadingOutReady = false
            downloadContainerView.layer.removeAllAnimations()
            downloadContainerView.isHidden = true
            downloadContainerView.alpha = 1
            downloadContainerView.transform = .identity
        }
        layoutToggleIconLayer(animatedOpacity: false)
    }

    /// Returns true if `point` (in this pad view's local coordinates) hits the visible download button.
    func containsDownloadButton(at localPoint: CGPoint) -> Bool {
        guard !currentState.isWritable, !downloadContainerView.isHidden, !isFadingOutReady else {
            return false
        }
        let buttonFrameInSelf = convert(actionButton.frame, from: downloadContainerView)
        return buttonFrameInSelf.insetBy(dx: -4, dy: -4).contains(localPoint)
    }

    /// Returns the download button rect in this pad view's local coordinates when visible (for VoiceOver).
    func visibleDownloadButtonFrame() -> CGRect? {
        guard !currentState.isWritable, !downloadContainerView.isHidden, !isFadingOutReady else {
            return nil
        }
        return convert(actionButton.frame, from: downloadContainerView)
    }

    var currentDownloadState: KeyTaoHandwritingDownloadState { currentState }

    private func applyStateAppearance(animateProgress: Bool) {
        let iconFont = KeyTaoIOSKeyboardView.iconFont
        let p = currentState.progress
        let allowAnim = animateProgress && !UIAccessibility.isReduceMotionEnabled && abs(p - lastAppliedProgress) > 0.0001
        lastAppliedProgress = p
        cellsView.setProgress(p, animated: allowAnim)

        let colors = palette
        let buttonCorner: CGFloat = 12

        switch currentState {
        case .checking, .ready:
            break
        case .missing(let needsFullAccess):
            actionButton.backgroundColor = colors?.accent ?? .systemBlue
            actionButton.layer.borderWidth = 0
            actionButton.layer.cornerRadius = buttonCorner
            progressFillLayer.isHidden = true
            buttonProgressLabel.isHidden = true
            buttonCloseLabel.isHidden = true

            let fg = colors?.onAccent ?? .white
            buttonIconLabel.isHidden = false
            buttonTitleLabel.isHidden = false
            if needsFullAccess {
                applyIcon(KeyTaoTablerIcons.externalLink, fallback: "↗", size: 19, color: fg, font: iconFont, to: buttonIconLabel)
                buttonTitleLabel.text = "去 App 下载"
                buttonTitleLabel.textColor = fg
                buttonSizeLabel.isHidden = true
            } else {
                applyIcon(KeyTaoTablerIcons.download, fallback: "↓", size: 19, color: fg, font: iconFont, to: buttonIconLabel)
                buttonTitleLabel.text = "下载"
                buttonTitleLabel.textColor = fg
                buttonSizeLabel.isHidden = false
                buttonSizeLabel.text = modelInfo.sizeDisplayMB
                buttonSizeLabel.textColor = fg.withAlphaComponent(0.86)
            }

        case .downloading(let done, let total):
            actionButton.backgroundColor = colors?.downloadingTrack ?? .secondarySystemBackground
            actionButton.layer.borderWidth = 1.0
            actionButton.layer.borderColor = (colors?.fnBorder ?? .separator).cgColor
            actionButton.layer.cornerRadius = buttonCorner
            progressFillLayer.isHidden = false
            progressFillLayer.backgroundColor = (colors?.downloadingFill ?? .systemFill).cgColor

            buttonIconLabel.isHidden = true
            buttonTitleLabel.isHidden = true
            buttonSizeLabel.isHidden = true
            buttonProgressLabel.isHidden = false
            buttonCloseLabel.isHidden = false

            buttonProgressLabel.text = KeyTaoHandwritingModelInfo.formatProgress(done: done, total: total)
            buttonProgressLabel.textColor = colors?.downloadingText ?? .label
            applyIcon(
                KeyTaoTablerIcons.x,
                fallback: "×",
                size: 16,
                color: colors?.downloadingClose ?? .secondaryLabel,
                font: iconFont,
                to: buttonCloseLabel
            )

        case .failed(let message, _, let canRetryInKeyboard):
            actionButton.backgroundColor = colors?.accent ?? .systemBlue
            actionButton.layer.borderWidth = 0
            actionButton.layer.cornerRadius = buttonCorner
            progressFillLayer.isHidden = true
            buttonProgressLabel.isHidden = true
            buttonCloseLabel.isHidden = true

            let fg = colors?.onAccent ?? .white
            buttonTitleLabel.isHidden = false
            buttonSizeLabel.isHidden = true
            if canRetryInKeyboard {
                buttonIconLabel.isHidden = false
                applyIcon(KeyTaoTablerIcons.refresh, fallback: "↻", size: 19, color: fg, font: iconFont, to: buttonIconLabel)
            } else {
                buttonIconLabel.isHidden = true
            }
            buttonTitleLabel.text = message
            buttonTitleLabel.textColor = fg
        }

        layoutDownloadBlock(animateProgress: allowAnim)
    }

    private func applyIcon(
        _ glyph: String,
        fallback: String,
        size: CGFloat,
        color: UIColor,
        font: UIFont?,
        to label: UILabel
    ) {
        if let font {
            label.font = font.withSize(size)
            label.text = glyph
        } else {
            label.font = .systemFont(ofSize: size, weight: .semibold)
            label.text = fallback
        }
        label.textColor = color
    }

    private func layoutDownloadBlock(animateProgress: Bool) {
        guard bounds.width > 0, bounds.height > 0 else { return }

        // Contract Section 2 geometry:
        // Centered block, 176 wide, never wider than pad - 2 * 12, scaled down as a whole
        // when pad height < 176; button min height 44; if both do not fit, only button is shown.
        let maxW = max(44, bounds.width - 24)
        let nominalW: CGFloat = 176
        let nominalGap: CGFloat = 12
        let nominalButtonH: CGFloat = 44

        let scaleW = min(1.0, maxW / nominalW)
        let scaleH = bounds.height < 176 ? max(0.45, bounds.height / 176.0) : 1.0
        let scale = min(scaleW, scaleH)

        let buttonH = max(nominalButtonH, (nominalButtonH * scale).rounded())
        let cellsW = min(maxW, (nominalW * scale).rounded())
        let cellsH = (cellsW * 0.5).rounded() // exact 2:1 aspect ratio (176 x 88)
        let gap = (nominalGap * scale).rounded()
        let showCells = (cellsH + gap + buttonH <= bounds.height - 8) && (cellsH >= 36)

        let finalButtonW = min(nominalW, maxW)
        let blockW = showCells ? max(cellsW, finalButtonW) : finalButtonW
        let totalH = showCells ? (cellsH + gap + buttonH) : buttonH
        let originX = ((bounds.width - blockW) * 0.5).rounded()
        let originY = ((bounds.height - totalH) * 0.5).rounded()

        downloadContainerView.frame = CGRect(x: originX, y: originY, width: blockW, height: totalH)

        if showCells {
            cellsView.isHidden = false
            let cx = ((blockW - cellsW) * 0.5).rounded()
            cellsView.frame = CGRect(x: cx, y: 0, width: cellsW, height: cellsH)
            cellsView.layer.cornerRadius = max(6, (12 * (cellsW / nominalW)).rounded())
            let bx = ((blockW - finalButtonW) * 0.5).rounded()
            actionButton.frame = CGRect(x: bx, y: cellsH + gap, width: finalButtonW, height: buttonH)
        } else {
            cellsView.isHidden = true
            let bx = ((blockW - finalButtonW) * 0.5).rounded()
            actionButton.frame = CGRect(x: bx, y: 0, width: finalButtonW, height: buttonH)
        }

        // Progress fill inside button
        let btnBounds = actionButton.bounds
        let targetWidth = (btnBounds.width * CGFloat(currentState.progress)).rounded(.toNearestOrAwayFromZero)
        let targetFrame = CGRect(x: 0, y: 0, width: targetWidth, height: btnBounds.height)
        if animateProgress && !UIAccessibility.isReduceMotionEnabled {
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.25)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
            progressFillLayer.frame = targetFrame
            CATransaction.commit()
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            progressFillLayer.frame = targetFrame
            CATransaction.commit()
        }

        // Inner button content layout
        switch currentState {
        case .checking, .ready:
            break
        case .downloading:
            let padX: CGFloat = 14
            let closeSide: CGFloat = 20
            buttonCloseLabel.frame = CGRect(
                x: btnBounds.width - padX - closeSide,
                y: (btnBounds.height - closeSide) * 0.5,
                width: closeSide,
                height: closeSide
            )
            buttonProgressLabel.frame = CGRect(
                x: padX,
                y: 0,
                width: max(0, buttonCloseLabel.frame.minX - padX - 6),
                height: btnBounds.height
            )
        case .missing, .failed:
            let itemGap: CGFloat = 7
            let hasIcon = !buttonIconLabel.isHidden
            let iconW: CGFloat = hasIcon ? 20 : 0
            let titleSize = buttonTitleLabel.sizeThatFits(CGSize(width: btnBounds.width - (hasIcon ? 36 : 16), height: btnBounds.height))
            let hasSize = !buttonSizeLabel.isHidden && (buttonSizeLabel.text?.isEmpty == false)
            let sizeSize = hasSize ? buttonSizeLabel.sizeThatFits(CGSize(width: 72, height: btnBounds.height)) : .zero
            let maxContentW = max(20, btnBounds.width - 16)
            var titleW = ceil(titleSize.width)
            let sizeW = hasSize ? ceil(sizeSize.width) : 0
            let gapsW = (hasIcon ? itemGap : 0) + (hasSize ? itemGap : 0)
            let totalNeeded = iconW + gapsW + titleW + sizeW
            if totalNeeded > maxContentW {
                titleW = max(24, maxContentW - iconW - gapsW - sizeW)
            }
            let contentW = iconW + gapsW + titleW + sizeW
            var x = ((btnBounds.width - contentW) * 0.5).rounded()
            if hasIcon {
                buttonIconLabel.frame = CGRect(x: x, y: (btnBounds.height - 22) * 0.5, width: iconW, height: 22)
                x += iconW + itemGap
            } else {
                buttonIconLabel.frame = .zero
            }
            buttonTitleLabel.frame = CGRect(x: x, y: 0, width: titleW, height: btnBounds.height)
            if hasSize {
                x += titleW + itemGap
                buttonSizeLabel.frame = CGRect(x: x, y: 0, width: sizeW, height: btnBounds.height)
            }
        }
    }

    // MARK: - Practice Cells View (Exact 9-Stroke `手写` SVG Paths from Contract)

    private final class PracticeCellsView: UIView {
        private let dividerLayer = CAShapeLayer()
        private let dashedLayer = CAShapeLayer()
        private let paleStrokesLayer = CAShapeLayer()
        private var inkStrokeLayers: [CAShapeLayer] = []
        private var lastBounds: CGRect = .zero
        private var currentProgress: Double = 0

        override init(frame: CGRect) {
            super.init(frame: frame)
            clipsToBounds = true
            layer.borderWidth = 1.0
            layer.cornerRadius = 12

            dividerLayer.fillColor = nil
            dividerLayer.actions = ["path": NSNull(), "lineWidth": NSNull(), "strokeColor": NSNull()]
            layer.addSublayer(dividerLayer)

            dashedLayer.fillColor = nil
            dashedLayer.lineCap = .butt
            dashedLayer.actions = ["path": NSNull(), "lineWidth": NSNull(), "strokeColor": NSNull(), "lineDashPattern": NSNull()]
            layer.addSublayer(dashedLayer)

            paleStrokesLayer.fillColor = nil
            paleStrokesLayer.lineCap = .round
            paleStrokesLayer.lineJoin = .round
            paleStrokesLayer.actions = ["path": NSNull(), "lineWidth": NSNull(), "strokeColor": NSNull()]
            layer.addSublayer(paleStrokesLayer)

            for _ in 0..<9 {
                let s = CAShapeLayer()
                s.fillColor = nil
                s.lineCap = .round
                s.lineJoin = .round
                s.strokeStart = 0
                s.strokeEnd = 0
                s.opacity = 0
                s.actions = [
                    "path": NSNull(),
                    "lineWidth": NSNull(),
                    "strokeColor": NSNull(),
                    "strokeEnd": NSNull(),
                    "opacity": NSNull(),
                ]
                layer.addSublayer(s)
                inkStrokeLayers.append(s)
            }
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func applyColors(border: UIColor, paleStroke: UIColor, inkStroke: UIColor) {
            layer.borderColor = border.cgColor
            dividerLayer.strokeColor = border.cgColor
            dashedLayer.strokeColor = border.cgColor
            paleStrokesLayer.strokeColor = paleStroke.cgColor
            for s in inkStrokeLayers {
                s.strokeColor = inkStroke.cgColor
            }
        }

        func setProgress(_ progress: Double, animated: Bool) {
            let clamped = min(1.0, max(0.0, progress))
            currentProgress = clamped
            let total = Double(inkStrokeLayers.count)
            let s = clamped * total

            for (index, shape) in inkStrokeLayers.enumerated() {
                let k = min(1.0, max(0.0, s - Double(index)))
                let targetOpacity: Float = k > 0 ? 1.0 : 0.0
                if animated && !UIAccessibility.isReduceMotionEnabled {
                    let fromEnd = shape.presentation()?.strokeEnd ?? shape.strokeEnd
                    if abs(Double(fromEnd) - k) > 0.001 {
                        let anim = CABasicAnimation(keyPath: "strokeEnd")
                        anim.fromValue = fromEnd
                        anim.toValue = CGFloat(k)
                        anim.duration = 0.25
                        anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
                        shape.add(anim, forKey: "strokeEndProgress")
                    }
                    shape.strokeEnd = CGFloat(k)
                    shape.opacity = targetOpacity
                } else {
                    shape.removeAnimation(forKey: "strokeEndProgress")
                    shape.strokeEnd = CGFloat(k)
                    shape.opacity = targetOpacity
                }
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.width > 0, bounds.height > 0, bounds != lastBounds else { return }
            lastBounds = bounds
            rebuildPaths()
            setProgress(currentProgress, animated: false)
        }

        private func rebuildPaths() {
            let sx = bounds.width / 160.0
            let sy = bounds.height / 80.0
            var transform = CGAffineTransform(scaleX: sx, y: sy)

            // Center vertical divider: M80 0 V80
            let div = CGMutablePath()
            div.move(to: CGPoint(x: 80, y: 0), transform: transform)
            div.addLine(to: CGPoint(x: 80, y: 80), transform: transform)
            dividerLayer.frame = bounds
            dividerLayer.lineWidth = max(0.75, 0.9 * sx)
            dividerLayer.path = div

            // Dashed cross lines: M40 4V76 M120 4V76 M4 40H76 M84 40H156
            let dash = CGMutablePath()
            dash.move(to: CGPoint(x: 40, y: 4), transform: transform)
            dash.addLine(to: CGPoint(x: 40, y: 76), transform: transform)
            dash.move(to: CGPoint(x: 120, y: 4), transform: transform)
            dash.addLine(to: CGPoint(x: 120, y: 76), transform: transform)
            dash.move(to: CGPoint(x: 4, y: 40), transform: transform)
            dash.addLine(to: CGPoint(x: 76, y: 40), transform: transform)
            dash.move(to: CGPoint(x: 84, y: 40), transform: transform)
            dash.addLine(to: CGPoint(x: 156, y: 40), transform: transform)
            dashedLayer.frame = bounds
            dashedLayer.lineWidth = max(0.65, 0.8 * sx)
            dashedLayer.lineDashPattern = [NSNumber(value: Double(3.0 * sx)), NSNumber(value: Double(3.5 * sx))]
            dashedLayer.path = dash

            // Exact 9 strokes of `手写` in writing order (Contract Section 2, viewBox 0 0 160 80, stroke-width 5.2).
            let rawStrokes = Self.makeHandwritingTemplateStrokes()
            let strokeWidth = max(2.2, 5.2 * min(sx, sy))
            let combinedPale = CGMutablePath()
            for (index, raw) in rawStrokes.enumerated() {
                if let scaled = raw.copy(using: &transform) {
                    combinedPale.addPath(scaled)
                    inkStrokeLayers[index].frame = bounds
                    inkStrokeLayers[index].lineWidth = strokeWidth
                    inkStrokeLayers[index].path = scaled
                }
            }
            paleStrokesLayer.frame = bounds
            paleStrokesLayer.lineWidth = strokeWidth
            paleStrokesLayer.path = combinedPale
        }

        private static func makeHandwritingTemplateStrokes() -> [CGPath] {
            // 手 (strokes 1-4)
            let s1 = CGMutablePath()
            s1.move(to: CGPoint(x: 55, y: 16))
            s1.addCurve(to: CGPoint(x: 27, y: 24.5), control1: CGPoint(x: 47, y: 21), control2: CGPoint(x: 38, y: 23))

            let s2 = CGMutablePath()
            s2.move(to: CGPoint(x: 25, y: 37))
            s2.addCurve(to: CGPoint(x: 57, y: 33), control1: CGPoint(x: 36, y: 36.5), control2: CGPoint(x: 46, y: 35))

            let s3 = CGMutablePath()
            s3.move(to: CGPoint(x: 14, y: 51.5))
            s3.addCurve(to: CGPoint(x: 66, y: 46), control1: CGPoint(x: 32, y: 51), control2: CGPoint(x: 49, y: 49))

            let s4 = CGMutablePath()
            s4.move(to: CGPoint(x: 42, y: 23.5))
            s4.addCurve(to: CGPoint(x: 43.5, y: 63.5), control1: CGPoint(x: 46, y: 37), control2: CGPoint(x: 47, y: 52))
            s4.addCurve(to: CGPoint(x: 34, y: 61.5), control1: CGPoint(x: 42.3, y: 67.5), control2: CGPoint(x: 39, y: 66))

            // 写 (strokes 5-9)
            let s5 = CGMutablePath()
            s5.move(to: CGPoint(x: 98.5, y: 19.5))
            s5.addCurve(to: CGPoint(x: 94, y: 33), control1: CGPoint(x: 98, y: 25), control2: CGPoint(x: 96.5, y: 29))

            let s6 = CGMutablePath()
            s6.move(to: CGPoint(x: 99.5, y: 22))
            s6.addCurve(to: CGPoint(x: 142, y: 17.8), control1: CGPoint(x: 113, y: 20.8), control2: CGPoint(x: 128, y: 19.2))
            s6.addCurve(to: CGPoint(x: 138.5, y: 28.5), control1: CGPoint(x: 146, y: 17.6), control2: CGPoint(x: 143.5, y: 23))

            let s7 = CGMutablePath()
            s7.move(to: CGPoint(x: 116.5, y: 38))
            s7.addCurve(to: CGPoint(x: 135.5, y: 35), control1: CGPoint(x: 123, y: 37.3), control2: CGPoint(x: 129, y: 36.3))

            let s8 = CGMutablePath()
            s8.move(to: CGPoint(x: 115.5, y: 28.5))
            s8.addCurve(to: CGPoint(x: 111, y: 49), control1: CGPoint(x: 114.3, y: 36), control2: CGPoint(x: 113, y: 42.5))
            s8.addCurve(to: CGPoint(x: 137.5, y: 45.5), control1: CGPoint(x: 121, y: 48), control2: CGPoint(x: 130, y: 46.7))
            s8.addCurve(to: CGPoint(x: 136, y: 64), control1: CGPoint(x: 141.5, y: 45.2), control2: CGPoint(x: 139.5, y: 56))
            s8.addCurve(to: CGPoint(x: 126, y: 62), control1: CGPoint(x: 134.3, y: 68), control2: CGPoint(x: 130.5, y: 66.2))

            let s9 = CGMutablePath()
            s9.move(to: CGPoint(x: 94, y: 58.5))
            s9.addCurve(to: CGPoint(x: 127, y: 54.5), control1: CGPoint(x: 105, y: 57.5), control2: CGPoint(x: 116, y: 56))

            return [s1, s2, s3, s4, s5, s6, s7, s8, s9]
        }
    }
}
#endif
