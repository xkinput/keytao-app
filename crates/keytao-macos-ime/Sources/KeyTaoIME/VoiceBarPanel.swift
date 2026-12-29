import Cocoa
import CoreText
import QuartzCore

/// Presentation seam for the floating voice dictation bar so coordinator tests
/// can verify visibility, marked-text hiding, and post-fade panel release.
protocol VoiceBarPresenting: AnyObject {
    var onButtonAction: ((VoiceBarButtonAction) -> Void)? { get set }
    func update(
        view: VoiceView,
        theme: ImeTheme,
        windowLevel: NSWindow.Level,
        near cursorRect: NSRect?,
        reduceMotion: Bool
    )
    func hide(animated: Bool, completion: (() -> Void)?)
}

/// Non-activating floating voice dictation bar styled identically to `CandidatePanel`.
final class VoiceBarPanel: NSPanel, VoiceBarPresenting {
    var onButtonAction: ((VoiceBarButtonAction) -> Void)?

    private let rootView = NSView()
    private let shadowBackdrop = PanelShadowBackdropView()
    private let containerView = NSView()
    private let panelContent = NSView()
    private let backdrop = PanelBackdrop()

    private let iconView = VoiceBarIconView()
    private let levelBarsView = VoiceBarLevelView()
    private let textView = VoiceBarTextView()
    private let actionButton = VoiceBarActionButton()

    private struct LevelOnlyFastPathKey: Equatable {
        let phase: VoicePhase
        let text: String
        let reduceMotion: Bool
        let cursorRect: NSRect?
        let windowLevel: NSWindow.Level
        let panelBackground: ThemeColor
        let candidateForeground: ThemeColor
        let accentColor: ThemeColor?
        let colorScheme: EffectiveThemeColorScheme
        let fontSize: CGFloat
    }

    private var chromeInset: CGFloat = 0
    private var visibilityToken: UInt64 = 0
    private var currentButtonAction: VoiceBarButtonAction?
    private var isShowingLogical = false
    private var lastFastPathKey: LevelOnlyFastPathKey?
    private var lastAppliedAccentColor: NSColor?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: VoiceBarMetrics.barHeight),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        configure()
    }

    private func configure() {
        isFloatingPanel = true
        level = .popUpMenu
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovable = false
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        rootView.wantsLayer = true
        rootView.layer?.backgroundColor = NSColor.clear.cgColor
        rootView.addSubview(shadowBackdrop)

        containerView.wantsLayer = true
        containerView.layer?.masksToBounds = true
        backdrop.attach(to: containerView, content: panelContent)
        rootView.addSubview(containerView)

        panelContent.addSubview(iconView)
        panelContent.addSubview(levelBarsView)
        panelContent.addSubview(textView)
        actionButton.onClick = { [weak self] in
            guard let self, let action = self.currentButtonAction else { return }
            self.onButtonAction?(action)
        }
        panelContent.addSubview(actionButton)

        contentView = rootView
    }

    /// Updates layout, styling, animation, and placement for the current `VoiceView`.
    func update(
        view: VoiceView,
        theme: ImeTheme,
        windowLevel: NSWindow.Level,
        near cursorRect: NSRect?,
        reduceMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    ) {
        guard view.phase != .hidden && view.phase != .starting else {
            hide(animated: view.phase == .hidden && !reduceMotion)
            return
        }

        if level != windowLevel { level = windowLevel }

        let fastKey = LevelOnlyFastPathKey(
            phase: view.phase,
            text: view.text,
            reduceMotion: reduceMotion,
            cursorRect: cursorRect,
            windowLevel: windowLevel,
            panelBackground: theme.panel.background,
            candidateForeground: theme.candidate.foreground,
            accentColor: theme.ui.accentColor,
            colorScheme: theme.ui.effectiveColorScheme,
            fontSize: theme.font.size
        )

        // Fast path: when already showing `.listening` and only the audio level changed,
        // update only `levelBarsView` without re-running layout, theme backdrop, shadow, or text.
        if isShowingLogical && isVisible && view.phase == .listening,
           lastFastPathKey == fastKey,
           let accent = lastAppliedAccentColor {
            levelBarsView.update(
                level: view.level,
                reduceMotion: reduceMotion,
                color: accent
            )
            return
        }

        let layout = applyContent(
            view: view,
            theme: theme,
            reduceMotion: reduceMotion,
            snapshotTimeSeconds: nil
        )
        guard let layout else {
            hide(animated: false)
            return
        }
        lastFastPathKey = fastKey
        lastAppliedAccentColor = layout.colors.accent.nsColor

        let anchor: NSRect
        if let cursorRect, Self.isUsableCaretRect(cursorRect) {
            anchor = cursorRect
        } else {
            anchor = NSRect(origin: NSEvent.mouseLocation, size: .zero)
        }
        let screen = Self.screen(containing: anchor) ?? NSScreen.main
        let workArea = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let scale = screen?.backingScaleFactor ?? backingScaleFactor

        let pillOrigin = VoiceBarLayoutEngine.place(
            caret: anchor,
            barSize: layout.size,
            workArea: workArea
        )
        let windowSize = NSSize(
            width: layout.size.width + chromeInset * 2,
            height: layout.size.height + chromeInset * 2
        )
        let windowFrame = NSRect(
            x: (pillOrigin.x - chromeInset).rounded(),
            y: (pillOrigin.y - chromeInset).rounded(),
            width: ceil(windowSize.width),
            height: ceil(windowSize.height)
        )
        if frame != windowFrame {
            setFrame(windowFrame, display: false, animate: false)
        }
        applyGeometry(windowSize: windowFrame.size, layout: layout, scale: scale)

        let wasHidden = !isShowingLogical || !isVisible
        isShowingLogical = true
        if wasHidden {
            visibilityToken &+= 1
            rootView.layer?.removeAnimation(forKey: "voiceBarVisibility")
            rootView.layer?.opacity = 1
            rootView.layer?.transform = CATransform3DIdentity
            if NSApp.isHidden { NSApp.unhideWithoutActivation() }
            orderFrontRegardless()
            if !reduceMotion {
                animateVisibility(showing: true)
            }
        }
    }

    func hide(animated: Bool, completion: (() -> Void)? = nil) {
        let wasVisible = isShowingLogical || isVisible
        isShowingLogical = false
        currentButtonAction = nil
        lastFastPathKey = nil
        lastAppliedAccentColor = nil
        iconView.stopAnimating()
        levelBarsView.stopAnimating()

        guard wasVisible else {
            orderOut(nil)
            completion?()
            return
        }

        visibilityToken &+= 1
        let token = visibilityToken
        rootView.layer?.removeAnimation(forKey: "voiceBarVisibility")

        if !animated || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            rootView.layer?.opacity = 1
            rootView.layer?.transform = CATransform3DIdentity
            orderOut(nil)
            completion?()
            return
        }

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, self.visibilityToken == token, !self.isShowingLogical else { return }
            self.rootView.layer?.removeAnimation(forKey: "voiceBarVisibility")
            self.rootView.layer?.opacity = 1
            self.rootView.layer?.transform = CATransform3DIdentity
            self.orderOut(nil)
            completion?()
        }
        animateVisibility(showing: false)
        CATransaction.commit()
    }

    override func orderOut(_ sender: Any?) {
        iconView.stopAnimating()
        levelBarsView.stopAnimating()
        super.orderOut(sender)
    }

    /// Renders this panel's real view hierarchy into a `CGImage` at `scale` (e.g. 2.0)
    /// for visual verification and contact sheets, without ever showing the window on screen.
    func renderSnapshotImage(
        view: VoiceView,
        theme: ImeTheme,
        timeSeconds: Double = 0.25,
        reduceMotion: Bool = false,
        scale: CGFloat = 2.0
    ) -> CGImage? {
        guard let layout = applyContent(
            view: view,
            theme: theme,
            reduceMotion: reduceMotion,
            snapshotTimeSeconds: timeSeconds
        ) else {
            return nil
        }

        let inset = max(chromeInset, theme.panel.shadow ? 18 : 8)
        let windowSize = NSSize(
            width: ceil(layout.size.width + inset * 2),
            height: ceil(layout.size.height + inset * 2)
        )
        let previousInset = chromeInset
        chromeInset = inset
        setFrame(NSRect(origin: .zero, size: windowSize), display: false, animate: false)
        applyGeometry(windowSize: windowSize, layout: layout, scale: scale)
        chromeInset = previousInset

        rootView.layoutSubtreeIfNeeded()
        Self.applyContentsScale(scale, to: rootView)
        Self.markNeedsDisplayRecursively(rootView)
        CATransaction.flush()

        let pixelWidth = max(1, Int(ceil(windowSize.width * scale)))
        let pixelHeight = max(1, Int(ceil(windowSize.height * scale)))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelWidth,
            pixelsHigh: pixelHeight,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return nil
        }
        rep.size = windowSize
        // Populate layer-backed NSView backing stores via cacheDisplay, then composite
        // all CALayer/CAShapeLayer/shadow sublayers cleanly into the bitmap.
        rootView.cacheDisplay(in: rootView.bounds, to: rep)
        // Clear and render the full CALayer tree (including shadows, icon CAShapeLayer,
        // level bars, borders, backdrop image, and the freshly populated NSView layers).
        if let data = rep.bitmapData {
            memset(data, 0, rep.bytesPerRow * rep.pixelsHigh)
        }
        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = ctx
            ctx.cgContext.saveGState()
            // NSGraphicsContext(bitmapImageRep:) already scales user space to match rep.size.
            rootView.layer?.render(in: ctx.cgContext)
            ctx.cgContext.restoreGState()
        }
        NSGraphicsContext.restoreGraphicsState()
        return rep.cgImage
    }

    private static func applyContentsScale(_ scale: CGFloat, to view: NSView) {
        view.wantsLayer = true
        if let layer = view.layer {
            applyContentsScale(scale, to: layer)
        }
        for subview in view.subviews {
            applyContentsScale(scale, to: subview)
        }
    }

    private static func applyContentsScale(_ scale: CGFloat, to layer: CALayer) {
        layer.contentsScale = scale
        for sub in layer.sublayers ?? [] {
            applyContentsScale(scale, to: sub)
        }
    }

    private static func markNeedsDisplayRecursively(_ view: NSView) {
        view.needsDisplay = true
        for subview in view.subviews {
            markNeedsDisplayRecursively(subview)
        }
    }

    // MARK: - Private

    @discardableResult
    private func applyContent(
        view: VoiceView,
        theme: ImeTheme,
        reduceMotion: Bool,
        snapshotTimeSeconds: Double?
    ) -> VoiceBarComputedLayout? {
        let fontForSize: (CGFloat) -> NSFont = { size in
            NSFont.keytaoThemeFont(
                family: theme.font.effectiveFamily,
                file: theme.font.effectiveFile,
                index: theme.font.effectiveIndex,
                size: size,
                weight: theme.font.weight
            )
        }
        guard let layout = VoiceBarLayoutEngine.layout(
            theme: theme,
            phase: view.phase,
            text: view.text,
            measureText: { text, size in
                VoiceBarLayoutEngine.measureSingleLineText(text, font: fontForSize(size))
            }
        ) else {
            return nil
        }

        applyTheme(theme, cornerRadius: layout.cornerRadius)

        if let icon = layout.icon, let iconFrame = layout.iconFrame {
            iconView.isHidden = false
            iconView.frame = iconFrame
            iconView.update(
                icon: icon,
                color: layout.colors.accent.nsColor,
                spinning: icon == .loader && !reduceMotion && snapshotTimeSeconds == nil,
                snapshotRotationRad: (icon == .loader && !reduceMotion)
                    ? snapshotTimeSeconds.map { ($0 / VoiceBarMetrics.spinnerPeriodSeconds).truncatingRemainder(dividingBy: 1.0) * 2.0 * .pi }
                    : nil
            )
        } else {
            iconView.isHidden = true
            iconView.stopAnimating()
        }

        if layout.showsLevelBars, let levelFrame = layout.levelBarsFrame {
            levelBarsView.isHidden = false
            levelBarsView.frame = levelFrame
            if let t = snapshotTimeSeconds {
                levelBarsView.applySnapshot(
                    level: view.level,
                    timeSeconds: t,
                    reduceMotion: reduceMotion,
                    color: layout.colors.accent.nsColor
                )
            } else {
                levelBarsView.update(
                    level: view.level,
                    reduceMotion: reduceMotion,
                    color: layout.colors.accent.nsColor
                )
            }
        } else {
            levelBarsView.isHidden = true
            levelBarsView.stopAnimating()
        }

        if let text = layout.text, let clipFrame = layout.textClipFrame {
            textView.isHidden = false
            textView.frame = clipFrame
            textView.update(
                text: text,
                font: fontForSize(layout.fontSize),
                color: layout.colors.foreground.nsColor,
                overflow: layout.textOverflow,
                fadeLeftWidth: layout.fadeLeftWidth
            )
        } else {
            textView.isHidden = true
        }

        currentButtonAction = layout.buttonAction
        if let label = layout.buttonLabel, let btnFrame = layout.buttonFrame {
            actionButton.isHidden = false
            actionButton.frame = btnFrame
            actionButton.update(
                label: label,
                font: fontForSize(VoiceBarMetrics.buttonFontSize),
                background: layout.colors.buttonBackground.nsColor,
                foreground: layout.colors.buttonForeground.nsColor,
                cornerRadius: layout.buttonCornerRadius
            )
        } else {
            actionButton.isHidden = true
        }

        return layout
    }

    private func applyTheme(_ theme: ImeTheme, cornerRadius: CGFloat) {
        let ink = theme.candidate.foreground
        let needsDarkGlass = GlassBackdropPolicy.requiresDarkGlass(
            isLiquidMaterial: theme.panel.material == .liquid,
            isLightScheme: theme.ui.effectiveColorScheme == .light,
            foregroundRed: ink.red,
            foregroundGreen: ink.green,
            foregroundBlue: ink.blue
        )
        backdrop.apply(
            theme.panel.backgroundImage,
            fill: theme.panel.background,
            material: theme.panel.material,
            radius: cornerRadius,
            scheme: needsDarkGlass ? .dark : theme.ui.effectiveColorScheme,
            showsGlassRim: theme.panel.borderWidth == 0,
            strongGlassTint: needsDarkGlass
        )
        backdrop.finish(
            ThemeGradient(theme.panel.backgroundGradient, theme.panel.backgroundGradientAngle),
            highlight: theme.panel.highlightColor,
            radius: cornerRadius,
            borderWidth: theme.panel.borderWidth
        )
        let shadow = theme.panel.shadowStyle
        let glassScheme = backdrop.nativeGlassScheme
        chromeInset = theme.panel.shadow
            ? max(shadow?.margin ?? 0, glassScheme == nil ? 0 : GlassBackdropPolicy.liquidShadowInset)
            : 0
        shadowBackdrop.configure(style: shadow, enabled: theme.panel.shadow, liquidGlassScheme: glassScheme)
        containerView.layer?.masksToBounds = !backdrop.usesNativeGlass
        containerView.layer?.cornerRadius = cornerRadius
        containerView.layer?.borderColor = theme.panel.borderColor.cgColor
        containerView.layer?.borderWidth = theme.panel.borderWidth
    }

    private func applyGeometry(windowSize: NSSize, layout: VoiceBarComputedLayout, scale: CGFloat) {
        rootView.frame = NSRect(origin: .zero, size: windowSize)
        let chromeFrame = NSRect(
            x: chromeInset,
            y: chromeInset,
            width: layout.size.width,
            height: layout.size.height
        )
        if containerView.frame != chromeFrame {
            containerView.frame = chromeFrame
        }
        panelContent.frame = containerView.bounds
        shadowBackdrop.updateGeometry(
            in: windowSize,
            rects: [(chromeFrame, layout.cornerRadius)],
            scale: scale
        )
    }

    private static func isUsableCaretRect(_ rect: NSRect) -> Bool {
        !rect.isNull
            && rect.origin.x.isFinite
            && rect.origin.y.isFinite
            && rect.size.width.isFinite
            && rect.size.height.isFinite
            && rect.size.width >= 0
            && rect.size.height > 0
            && abs(rect.origin.x) < 100_000
            && abs(rect.origin.y) < 100_000
    }

    private static func screen(containing rect: NSRect) -> NSScreen? {
        let lookup = NSRect(
            x: rect.minX,
            y: rect.minY,
            width: max(rect.width, 1),
            height: max(rect.height, 1)
        )
        return NSScreen.screens.first {
            $0.frame.intersects(lookup) || $0.frame.contains(NSPoint(x: rect.minX, y: rect.minY))
        }
    }

    private func animateVisibility(showing: Bool) {
        guard let layer = rootView.layer else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = showing ? 0.0 : 1.0
        fade.toValue = showing ? 1.0 : 0.0

        // AppKit layer Y points up, so CSS translateY(-3px) corresponds to +3 px.
        let slide = CABasicAnimation(keyPath: "transform.translation.y")
        slide.fromValue = showing ? VoiceBarMetrics.fadeSlidePx : 0.0
        slide.toValue = showing ? 0.0 : VoiceBarMetrics.fadeSlidePx

        let group = CAAnimationGroup()
        group.animations = [fade, slide]
        group.duration = VoiceBarMetrics.fadeDurationSeconds
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.isRemovedOnCompletion = showing
        group.fillMode = showing ? .removed : .forwards

        layer.opacity = showing ? 1.0 : 0.0
        layer.add(group, forKey: "voiceBarVisibility")
    }
}

// MARK: - Subviews

private final class VoiceBarIconView: NSView {
    private let shapeLayer = CAShapeLayer()
    private var currentIcon: VoiceBarIcon?
    private var isSpinning = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        shapeLayer.fillColor = nil
        shapeLayer.lineCap = .round
        shapeLayer.lineJoin = .round
        shapeLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        shapeLayer.actions = [
            "path": NSNull(),
            "strokeColor": NSNull(),
            "bounds": NSNull(),
            "position": NSNull(),
            "transform": NSNull(),
        ]
        layer?.addSublayer(shapeLayer)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        updateShapeGeometry()
    }

    func update(icon: VoiceBarIcon, color: NSColor, spinning: Bool, snapshotRotationRad: Double?) {
        let iconChanged = currentIcon != icon
        currentIcon = icon
        shapeLayer.strokeColor = color.cgColor
        if iconChanged || shapeLayer.path == nil {
            updateShapeGeometry()
        }
        if let rad = snapshotRotationRad {
            stopAnimating()
            // Negative angle rotates clockwise in AppKit bottom-up coordinates.
            shapeLayer.transform = CATransform3DMakeRotation(CGFloat(-rad), 0, 0, 1)
        } else if spinning {
            shapeLayer.transform = CATransform3DIdentity
            startSpinning()
        } else {
            stopAnimating()
            shapeLayer.transform = CATransform3DIdentity
        }
    }

    func stopAnimating() {
        isSpinning = false
        shapeLayer.removeAnimation(forKey: "spin")
    }

    private func startSpinning() {
        guard !isSpinning else { return }
        isSpinning = true
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0.0
        spin.toValue = -2.0 * Double.pi
        spin.duration = VoiceBarMetrics.spinnerPeriodSeconds
        spin.repeatCount = .infinity
        spin.timingFunction = CAMediaTimingFunction(name: .linear)
        shapeLayer.add(spin, forKey: "spin")
    }

    private func updateShapeGeometry() {
        guard let icon = currentIcon else { return }
        let size = min(bounds.width, bounds.height)
        guard size > 0 else { return }
        let scale = size / VoiceBarMetrics.iconViewBox
        shapeLayer.bounds = CGRect(x: 0, y: 0, width: size, height: size)
        shapeLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        shapeLayer.lineWidth = VoiceBarMetrics.iconStrokeWidth * scale
        shapeLayer.path = VoiceBarLayoutEngine.iconPath(icon, size: size)
    }
}

private final class VoiceBarLevelView: NSView {
    private var barLayers: [CALayer] = []
    private var isAnimating = false
    private var targetLevel: Float = 0
    private var displayedLevel: Float = 0
    private var animStartTime: TimeInterval = 0
    private var lastFrameTime: TimeInterval = 0
    private var animTimer: Timer?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        let radius = min(VoiceBarMetrics.levelBarRadius, VoiceBarMetrics.levelBarWidth * 0.5)
        for _ in 0..<VoiceBarMetrics.levelBarCount {
            let bar = CALayer()
            bar.cornerRadius = radius
            bar.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            bar.actions = [
                "bounds": NSNull(),
                "position": NSNull(),
                "backgroundColor": NSNull(),
            ]
            layer?.addSublayer(bar)
            barLayers.append(bar)
        }
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        stopAnimating()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        positionBars()
    }

    func update(level: Float, reduceMotion: Bool, color: NSColor) {
        let cg = color.cgColor
        for bar in barLayers {
            bar.backgroundColor = cg
        }
        positionBars()

        if reduceMotion {
            stopAnimating()
            setStaticHeights(Array(repeating: VoiceBarMetrics.levelBarReducedHeight, count: VoiceBarMetrics.levelBarCount))
            return
        }

        targetLevel = level.isFinite ? min(max(level, 0), 1) : 0
        if !isAnimating {
            isAnimating = true
            let now = CACurrentMediaTime()
            animStartTime = now
            lastFrameTime = now
            displayedLevel = targetLevel
            renderFrame(now: now)
            startTimer()
        }
    }

    func applySnapshot(level: Float, timeSeconds: Double, reduceMotion: Bool, color: NSColor) {
        stopAnimating()
        let cg = color.cgColor
        for bar in barLayers { bar.backgroundColor = cg }
        positionBars()
        let heights = VoiceBarLayoutEngine.levelBarHeights(
            level: level,
            timeSeconds: timeSeconds,
            reduceMotion: reduceMotion
        )
        setStaticHeights(heights)
    }

    func stopAnimating() {
        isAnimating = false
        animTimer?.invalidate()
        animTimer = nil
        targetLevel = 0
        displayedLevel = 0
        for bar in barLayers {
            bar.removeAnimation(forKey: "levelPulse")
        }
    }

    private func startTimer() {
        guard animTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            guard let self, self.isAnimating, !self.isHidden else {
                self?.stopAnimating()
                return
            }
            self.renderFrame(now: CACurrentMediaTime())
        }
        animTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func renderFrame(now: TimeInterval) {
        let dt = min(max(now - lastFrameTime, 0.001), 0.064)
        lastFrameTime = now
        let tau = targetLevel >= displayedLevel ? 0.025 : 0.095
        let alpha = Float(1.0 - exp(-dt / tau))
        displayedLevel = min(1, max(0, displayedLevel + (targetLevel - displayedLevel) * alpha))
        let heights = VoiceBarLayoutEngine.levelBarHeights(
            level: displayedLevel,
            timeSeconds: max(0, now - animStartTime),
            reduceMotion: false
        )
        setStaticHeights(heights)
    }

    private func positionBars() {
        let midY = bounds.height * 0.5
        for (i, bar) in barLayers.enumerated() {
            let x = CGFloat(i) * (VoiceBarMetrics.levelBarWidth + VoiceBarMetrics.levelBarGap)
                + VoiceBarMetrics.levelBarWidth * 0.5
            bar.position = CGPoint(x: x, y: midY)
        }
    }

    private func setStaticHeights(_ heights: [CGFloat]) {
        for (bar, h) in zip(barLayers, heights) {
            bar.bounds = CGRect(x: 0, y: 0, width: VoiceBarMetrics.levelBarWidth, height: h)
        }
    }
}

/// Draws single-line text with ink centered vertically (measured via `"中"`),
/// right-aligned when overflowing, with a smooth 26 px left fade mask.
private final class VoiceBarTextView: NSView {
    private var text: String = ""
    private var font: NSFont = .systemFont(ofSize: 15)
    private var color: NSColor = .labelColor
    private var overflow: Bool = false
    private var fadeLeftWidth: CGFloat = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(text: String, font: NSFont, color: NSColor, overflow: Bool, fadeLeftWidth: CGFloat) {
        let changed = self.text != text
            || self.font != font
            || self.color != color
            || self.overflow != overflow
            || abs(self.fadeLeftWidth - fadeLeftWidth) > 0.1
        self.text = text
        self.font = font
        self.color = color
        self.overflow = overflow
        self.fadeLeftWidth = fadeLeftWidth
        if changed { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !text.isEmpty, !bounds.isEmpty,
              let context = NSGraphicsContext.current?.cgContext else { return }

        let fitted = VoiceBarLayoutEngine.fittedFontAndBaseline(font: font, inHeight: bounds.height)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: fitted.font,
            .foregroundColor: color,
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let line = CTLineCreateWithAttributedString(attrStr)
        let textWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let drawX = overflow ? (bounds.width - textWidth) : 0
        let baselineY = fitted.baselineY

        context.saveGState()
        context.clip(to: bounds)

        if overflow && fadeLeftWidth > 0 {
            context.beginTransparencyLayer(in: bounds, auxiliaryInfo: nil)
            context.textMatrix = .identity
            context.textPosition = CGPoint(x: drawX, y: baselineY)
            CTLineDraw(line, context)

            // Apply smooth 0 -> 1 alpha ramp across the leftmost `fadeLeftWidth` px.
            context.setBlendMode(.destinationIn)
            let clear = CGColor(colorSpace: ThemeColor.srgbColorSpace, components: [0, 0, 0, 0])!
            let solid = CGColor(colorSpace: ThemeColor.srgbColorSpace, components: [0, 0, 0, 1])!
            if let gradient = CGGradient(
                colorsSpace: ThemeColor.srgbColorSpace,
                colors: [clear, solid] as CFArray,
                locations: [0, 1]
            ) {
                context.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: bounds.minX, y: bounds.midY),
                    end: CGPoint(x: bounds.minX + fadeLeftWidth, y: bounds.midY),
                    options: [.drawsAfterEndLocation]
                )
            }
            context.endTransparencyLayer()
        } else {
            context.textMatrix = .identity
            context.textPosition = CGPoint(x: drawX, y: baselineY)
            CTLineDraw(line, context)
        }

        context.restoreGState()
    }
}

/// Non-activating pill action button (`去开启` / `去下载`) with ink-centered label.
private final class VoiceBarActionButton: NSView {
    var onClick: (() -> Void)?

    private var label: String = ""
    private var font: NSFont = .systemFont(ofSize: VoiceBarMetrics.buttonFontSize)
    private var bgColor: NSColor = .controlAccentColor
    private var fgColor: NSColor = .white
    private var radius: CGFloat = 8
    private var hovered = false { didSet { if oldValue != hovered { needsDisplay = true } } }
    private var pressed = false { didSet { if oldValue != pressed { needsDisplay = true } } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    required init?(coder: NSCoder) { nil }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func update(label: String, font: NSFont, background: NSColor, foreground: NSColor, cornerRadius: CGFloat) {
        self.label = label
        self.font = font
        self.bgColor = background
        self.fgColor = foreground
        self.radius = cornerRadius
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !bounds.isEmpty, let context = NSGraphicsContext.current?.cgContext else { return }
        let corner = max(0, min(radius, min(bounds.width, bounds.height) * 0.5))
        let fill: NSColor
        if pressed {
            fill = bgColor.blended(withFraction: 0.18, of: .black) ?? bgColor
        } else if hovered {
            fill = bgColor.blended(withFraction: 0.08, of: .white) ?? bgColor
        } else {
            fill = bgColor
        }

        context.saveGState()
        let path = CGPath(roundedRect: bounds, cornerWidth: corner, cornerHeight: corner, transform: nil)
        context.addPath(path)
        context.setFillColor(fill.cgColor)
        context.fillPath()

        if !label.isEmpty {
            let fitted = VoiceBarLayoutEngine.fittedFontAndBaseline(font: font, inHeight: bounds.height)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: fitted.font,
                .foregroundColor: fgColor,
            ]
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: label, attributes: attrs))
            let textW = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            let drawX = ((bounds.width - textW) * 0.5).rounded()
            let baselineY = fitted.baselineY
            context.textMatrix = .identity
            context.textPosition = CGPoint(x: drawX, y: baselineY)
            CTLineDraw(line, context)
        }
        context.restoreGState()
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    override func mouseDown(with event: NSEvent) {
        pressed = true
        defer { pressed = false }
        while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            pressed = bounds.contains(convert(next.locationInWindow, from: nil))
            if next.type == .leftMouseUp {
                if pressed { onClick?() }
                break
            }
        }
    }
}
