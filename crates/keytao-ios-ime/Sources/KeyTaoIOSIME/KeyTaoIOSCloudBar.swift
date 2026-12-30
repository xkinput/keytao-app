import UIKit

/// Inline AI suggestion area that lives directly inside the candidate row.
/// Never allocates blur layers or cached bitmaps, and reuses its chip buttons.
final class KeyTaoIOSCloudBar: UIView, UIScrollViewDelegate {
    static let softEdgeWidth: CGFloat = 14
    private static let trailingFadeWidth: CGFloat = 14

    struct TapEvent {
        let pointInSuperview: CGPoint
        let touchDownTimeMs: Int64
        let isHandle: Bool
        let suggestionIndex: Int?
        let isClose: Bool
    }

    var onTap: ((TapEvent) -> Void)?
    var onInteractionChanged: ((Bool) -> Void)?
    var onHandleDragBegan: ((CGFloat) -> Void)?
    var onHandleDragChanged: ((CGFloat) -> Void)?
    var onHandleDragEnded: ((CGFloat) -> Void)?
    var onHandleDragCancelled: (() -> Void)?

    private let handleControl = KeyTaoIOSAiHandleControl()
    private let scroll = UIScrollView()
    private let chips = UIStackView()
    private let dismissButton = KeyTaoIOSCloseButton()
    private let trailingFadeLayer = CAGradientLayer()

    private var chipPool: [KeyTaoIOSCloudChipButton] = []
    private var candidates: [KeyTaoCandidate] = []
    private var currentLayout: KeyTaoCandidateAiRowLayout = .hidden
    private var currentTheme: KeyTaoImeTheme = .fallback
    private var currentFontScale: CGFloat = 1.0
    private var contentCenterYOffset: CGFloat = 0

    private var areaFillColor: UIColor = .clear
    private var areaFillIsOpaque = true
    private var softEdgeColor: UIColor = .clear
    private var panelCornerRadius: CGFloat = 10
    private var trailingFadeColor: UIColor = .clear

    private var isScrollDragging = false
    private var isChipPressed = false
    private var lastTouchDownTimeMs: Int64 = 0
    private var lastTouchDownPointInSuperview: CGPoint = .zero
    private var backgroundTapStartInSuperview: CGPoint?

    init() {
        super.init(frame: .zero)
        isHidden = true
        isOpaque = false
        backgroundColor = .clear
        clipsToBounds = false
        contentMode = .redraw
        accessibilityIdentifier = "keytao-cloud-predictions"

        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.isDirectionalLockEnabled = true
        scroll.alwaysBounceHorizontal = false
        scroll.bounces = true
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.clipsToBounds = true
        scroll.delegate = self
        scroll.hideEdgeEffects()

        chips.axis = .horizontal
        chips.spacing = 6
        chips.alignment = .center
        chips.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(chips)
        NSLayoutConstraint.activate([
            chips.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            chips.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -8),
            chips.centerYAnchor.constraint(equalTo: scroll.frameLayoutGuide.centerYAnchor),
            chips.topAnchor.constraint(greaterThanOrEqualTo: scroll.contentLayoutGuide.topAnchor),
            chips.bottomAnchor.constraint(lessThanOrEqualTo: scroll.contentLayoutGuide.bottomAnchor),
            scroll.contentLayoutGuide.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
        ])

        dismissButton.accessibilityLabel = "关闭 AI 联想"
        dismissButton.accessibilityIdentifier = "keytao-cloud-dismiss"
        dismissButton.addTarget(self, action: #selector(handleDismissTouchDown), for: .touchDown)
        dismissButton.addTarget(self, action: #selector(handleDismissTap), for: .touchUpInside)

        handleControl.accessibilityIdentifier = "keytao-cloud-handle"
        handleControl.onDragBegan = { [weak self] x, point, downMs in
            guard let self else { return }
            self.lastTouchDownPointInSuperview = point
            self.lastTouchDownTimeMs = downMs
            self.onHandleDragBegan?(x)
        }
        handleControl.onDragChanged = { [weak self] x in
            self?.onHandleDragChanged?(x)
        }
        handleControl.onDragEnded = { [weak self] velocityX, wasTap, point, downMs in
            guard let self else { return }
            if wasTap {
                self.onHandleDragCancelled?()
                self.onTap?(TapEvent(
                    pointInSuperview: point,
                    touchDownTimeMs: downMs,
                    isHandle: true,
                    suggestionIndex: nil,
                    isClose: false
                ))
            } else {
                self.onHandleDragEnded?(velocityX)
            }
        }
        handleControl.onDragCancelled = { [weak self] in
            self?.onHandleDragCancelled?()
        }

        trailingFadeLayer.startPoint = CGPoint(x: 0, y: 0.5)
        trailingFadeLayer.endPoint = CGPoint(x: 1, y: 0.5)
        trailingFadeLayer.isHidden = true

        addSubview(scroll)
        layer.addSublayer(trailingFadeLayer)
        addSubview(handleControl)
        addSubview(dismissButton)
    }

    required init?(coder: NSCoder) { nil }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard !isHidden, isUserInteractionEnabled, alpha > 0.01 else { return false }
        let leftInset = currentLayout.showsSoftEdge ? Self.softEdgeWidth : 0
        let activeRect = CGRect(
            x: leftInset,
            y: 0,
            width: max(0, bounds.width - leftInset),
            height: bounds.height
        )
        return activeRect.contains(point)
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard let hit = super.hitTest(point, with: event) else { return nil }
        if event == nil || event?.type == .touches {
            lastTouchDownTimeMs = Self.currentTimeMs()
            lastTouchDownPointInSuperview = convert(point, to: superview)
        }
        return hit
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        if let touch = touches.first {
            lastTouchDownTimeMs = Self.currentTimeMs()
            let point = touch.location(in: superview)
            lastTouchDownPointInSuperview = point
            backgroundTapStartInSuperview = point
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        guard let start = backgroundTapStartInSuperview, let touch = touches.first else {
            backgroundTapStartInSuperview = nil
            return
        }
        backgroundTapStartInSuperview = nil
        let end = touch.location(in: superview)
        if hypot(end.x - start.x, end.y - start.y) <= KeyTaoCandidateAiRowModel.dragSlop {
            onTap?(TapEvent(
                pointInSuperview: start,
                touchDownTimeMs: lastTouchDownTimeMs,
                isHandle: false,
                suggestionIndex: nil,
                isClose: false
            ))
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        backgroundTapStartInSuperview = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let leftInset = currentLayout.showsSoftEdge ? Self.softEdgeWidth : 0
        let panelX = leftInset
        let panelWidth = max(0, bounds.width - leftInset)
        let h = bounds.height

        let handleWidth: CGFloat
        if currentLayout.placement == .afterCommit {
            handleWidth = min(32, panelWidth)
        } else if currentLayout.isCollapsed {
            handleWidth = panelWidth
        } else {
            handleWidth = min(max(36, currentLayout.collapsedWidth), panelWidth)
        }
        let yOffset = currentLayout.placement == .freeRoom ? contentCenterYOffset : 0
        handleControl.verticalIconOffset = yOffset
        handleControl.frame = CGRect(x: panelX, y: 0, width: handleWidth, height: h)

        let dismissWidth: CGFloat = currentLayout.showsCloseButton ? min(40, max(0, panelWidth - handleWidth)) : 0
        dismissButton.isHidden = !currentLayout.showsCloseButton || dismissWidth <= 0
        dismissButton.frame = CGRect(x: bounds.width - dismissWidth, y: 0, width: dismissWidth, height: h)

        let scrollX = handleControl.frame.maxX
        let scrollRight = currentLayout.showsCloseButton ? dismissButton.frame.minX : bounds.width
        let scrollWidth = max(0, scrollRight - scrollX)
        scroll.isHidden = !currentLayout.showsChips || scrollWidth <= 1
        let scrollTop = max(0, yOffset * 2)
        scroll.frame = CGRect(x: scrollX, y: scrollTop, width: scrollWidth, height: max(0, h - scrollTop))

        let showFade = !scroll.isHidden
            && (currentLayout.placement == .overlay || (currentLayout.placement == .afterCommit && areaFillIsOpaque))
            && scrollWidth > Self.trailingFadeWidth * 2
        trailingFadeLayer.isHidden = !showFade
        if showFade {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            trailingFadeLayer.frame = CGRect(
                x: scroll.frame.maxX - Self.trailingFadeWidth,
                y: 0,
                width: Self.trailingFadeWidth,
                height: h
            )
            trailingFadeLayer.colors = [
                trailingFadeColor.withAlphaComponent(0).cgColor,
                trailingFadeColor.cgColor,
            ]
            CATransaction.commit()
        }

        let targetChipHeight = Self.chipHeight(forBarHeight: h)
        for chip in chipPool where !chip.isHidden {
            chip.updateFixedHeight(targetChipHeight)
        }
    }

    override func draw(_ rect: CGRect) {
        guard bounds.width > 0, bounds.height > 0,
              currentLayout.isVisible,
              let context = UIGraphicsGetCurrentContext() else { return }

        switch currentLayout.placement {
        case .hidden, .freeRoom:
            return
        case .afterCommit:
            areaFillColor.setFill()
            UIRectFill(bounds)
        case .overlay:
            let edge = Self.softEdgeWidth
            let panelRect = CGRect(
                x: edge,
                y: 0,
                width: max(0, bounds.width - edge),
                height: bounds.height
            )
            guard panelRect.width > 0 else { return }
            let radius = min(panelCornerRadius, panelRect.height * 0.34, panelRect.width * 0.5)

            let panelPath = UIBezierPath(
                roundedRect: panelRect,
                byRoundingCorners: [.topLeft, .bottomLeft],
                cornerRadii: CGSize(width: radius, height: radius)
            )
            // Soft shadow following the rounded left corner (inset slightly at top/bottom so no square edge shows).
            let shadowRect = CGRect(
                x: panelRect.minX,
                y: min(4, panelRect.height * 0.10),
                width: panelRect.width,
                height: max(1, panelRect.height - min(8, panelRect.height * 0.20))
            )
            let shadowRadius = min(radius, shadowRect.height * 0.45, shadowRect.width * 0.5)
            let shadowPath = UIBezierPath(
                roundedRect: shadowRect,
                byRoundingCorners: [.topLeft, .bottomLeft],
                cornerRadii: CGSize(width: shadowRadius, height: shadowRadius)
            )
            context.saveGState()
            context.clip(to: bounds)
            context.setShadow(offset: CGSize(width: -3.5, height: 0), blur: 6.5, color: softEdgeColor.cgColor)
            areaFillColor.setFill()
            shadowPath.fill()
            context.restoreGState()

            areaFillColor.setFill()
            panelPath.fill()
        }
    }

    func setSparkleLoadingPhase(_ phase: CGFloat?) {
        handleControl.setLoadingPhase(phase)
    }

    func update(
        candidates: [KeyTaoCandidate],
        layout: KeyTaoCandidateAiRowLayout,
        theme: KeyTaoImeTheme,
        barHeight: CGFloat,
        fontScale: CGFloat,
        freeRoomCenterYOffset: CGFloat = 0,
        hasBackdrop: Bool = false
    ) {
        let layoutChanged = layout != currentLayout || abs(freeRoomCenterYOffset - contentCenterYOffset) > 0.5
        currentLayout = layout
        currentTheme = theme
        currentFontScale = fontScale
        contentCenterYOffset = freeRoomCenterYOffset

        let keyboard = theme.mobile.keyboard
        let toolbar = keyboard.toolbar
        let style = theme.mobile.candidateBar
        let pixel = 1.0 / max(1, UIScreen.main.scale)
        let isDark = theme.mobile.isDark
        let hasBgImage = keyboard.backgroundImage?.isEmpty == false

        let fallbackBase = isDark
            ? KeyTaoRgba(red: 28, green: 30, blue: 38, alpha: 255)
            : KeyTaoRgba(red: 236, green: 239, blue: 244, alpha: 255)
        let keyboardBase = KeyTaoColorMath.compositeOver(keyboard.background.rgba, background: fallbackBase)
        let rawBarBg = (layout.placement == .afterCommit && toolbar.background.alpha > 0)
            ? toolbar.background.rgba
            : style.background.rgba
        let barBase = KeyTaoColorMath.compositeOver(rawBarBg, background: keyboardBase)

        let fgRgba = KeyTaoColorMath.readableForeground(
            preferred: (layout.placement == .afterCommit && toolbar.foreground.alpha > 0
                ? toolbar.foreground
                : style.foreground).rgba,
            over: barBase,
            fallbacks: [style.foreground.rgba, toolbar.foreground.rgba, keyboard.key.foreground.rgba],
            minRatio: 4.5
        )
        let accentCandidates = [
            theme.ui.accentColor?.rgba,
            style.selectedLabelColor.alpha >= 120 ? style.selectedLabelColor.rgba : nil,
            style.selectedBorderColor.alpha >= 120 ? style.selectedBorderColor.rgba : nil,
            toolbar.activeBorderColor.alpha >= 120 ? toolbar.activeBorderColor.rgba : nil,
            style.selectedBackground.alpha >= 120 ? style.selectedBackground.rgba : nil,
            fgRgba,
        ].compactMap { $0 }

        let overlayBase = Self.computeOverlayAreaBackground(
            barBase: barBase,
            accent: accentCandidates.first ?? fgRgba,
            isDark: isDark
        )
        let effectiveAreaBase: KeyTaoRgba = switch layout.placement {
        case .overlay: overlayBase
        case .afterCommit: barBase
        case .freeRoom, .hidden: barBase
        }

        let accentRgba = KeyTaoColorMath.readableAccent(
            candidates: accentCandidates,
            over: effectiveAreaBase,
            fallbackForeground: fgRgba,
            minRatio: 3.0
        )

        if layout.placement == .afterCommit {
            let rawAfterBg = toolbar.background.rgba
            if hasBackdrop {
                areaFillColor = .clear
                areaFillIsOpaque = false
            } else if hasBgImage || rawAfterBg.alpha < 255 {
                areaFillColor = rawAfterBg.uiColor
                areaFillIsOpaque = rawAfterBg.alpha >= 250
            } else {
                areaFillColor = effectiveAreaBase.uiColor
                areaFillIsOpaque = true
            }
        } else {
            areaFillColor = effectiveAreaBase.uiColor
            areaFillIsOpaque = true
        }
        trailingFadeColor = effectiveAreaBase.uiColor
        panelCornerRadius = max(8, min(14, style.cornerRadius + 4))
        softEdgeColor = isDark
            ? UIColor.black.withAlphaComponent(0.32)
            : Self.mix(accentRgba, KeyTaoRgba(red: 51, green: 80, blue: 138, alpha: 255), amount: 0.55)
                .uiColor.withAlphaComponent(0.11)

        handleControl.tintColor = accentRgba.uiColor
        handleControl.isDraggable = (layout.placement == .overlay || layout.placement == .freeRoom)
        handleControl.isUserInteractionEnabled = (layout.placement == .overlay || layout.placement == .freeRoom)
        handleControl.showsBackdropPill = hasBgImage
            && (layout.placement == .freeRoom || (layout.placement == .afterCommit && !areaFillIsOpaque))
        handleControl.backdropPillColor = overlayBase.uiColor.withAlphaComponent(0.90)
        handleControl.updateAccessibility(
            interactive: layout.placement == .overlay || layout.placement == .freeRoom,
            collapsed: layout.isCollapsed
        )

        dismissButton.tintColor = fgRgba.uiColor

        let chipHeight = Self.chipHeight(forBarHeight: barHeight)
        let cornerRadius = min(max(6, style.cornerRadius), chipHeight / 2)
        let clampedScale = max(0.85, min(1.25, fontScale * style.fontScale))
        let fontSize = 14.5 * clampedScale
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
        let selectedBg = KeyTaoColorMath.compositeOver(rawSelectedBg, background: effectiveAreaBase)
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
        let itemBg = KeyTaoColorMath.compositeOver(rawItemBg, background: effectiveAreaBase)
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

        let candidatesChanged = candidates != self.candidates
        if candidatesChanged {
            self.candidates = candidates
            ensureChipPool(count: candidates.count, height: chipHeight)
            scroll.setContentOffset(.zero, animated: false)
        }

        for index in chipPool.indices {
            let chip = chipPool[index]
            if index < candidates.count {
                let candidate = candidates[index]
                let highlighted = index == 0
                chip.isHidden = false
                chip.updateFixedHeight(chipHeight)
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
            } else {
                chip.isHidden = true
            }
        }

        if layoutChanged {
            setNeedsLayout()
        }
        setNeedsDisplay()
    }

    func accessibleChildren() -> [Any] {
        guard currentLayout.isVisible, !isHidden else { return [] }
        var items: [Any] = [handleControl]
        if currentLayout.showsChips {
            for index in candidates.indices where index < chipPool.count {
                let chip = chipPool[index]
                if !chip.isHidden {
                    items.append(chip)
                }
            }
        }
        if currentLayout.showsCloseButton && !dismissButton.isHidden {
            items.append(dismissButton)
        }
        return items
    }

    // MARK: - UIScrollViewDelegate

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        isScrollDragging = true
        notifyInteractionChanged()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate {
            isScrollDragging = false
            notifyInteractionChanged()
        }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        isScrollDragging = false
        notifyInteractionChanged()
    }

    // MARK: - Private helpers

    private func ensureChipPool(count: Int, height: CGFloat) {
        while chipPool.count < count {
            let index = chipPool.count
            let chip = KeyTaoIOSCloudChipButton(height: height)
            chip.accessibilityIdentifier = "keytao-cloud-chip-\(index)"
            chip.onTouchStateChanged = { [weak self] pressed in
                guard let self else { return }
                self.isChipPressed = pressed
                self.notifyInteractionChanged()
            }
            chip.onTap = { [weak self] pointInKeyboard, downMs in
                guard let self else { return }
                self.onTap?(TapEvent(
                    pointInSuperview: pointInKeyboard,
                    touchDownTimeMs: downMs,
                    isHandle: false,
                    suggestionIndex: index,
                    isClose: false
                ))
            }
            chipPool.append(chip)
            chips.addArrangedSubview(chip)
        }
    }

    private func notifyInteractionChanged() {
        onInteractionChanged?(isScrollDragging || isChipPressed)
    }

    @objc private func handleDismissTouchDown() {
        lastTouchDownTimeMs = Self.currentTimeMs()
        lastTouchDownPointInSuperview = convert(dismissButton.center, to: superview)
    }

    @objc private func handleDismissTap() {
        onTap?(TapEvent(
            pointInSuperview: lastTouchDownPointInSuperview,
            touchDownTimeMs: lastTouchDownTimeMs,
            isHandle: false,
            suggestionIndex: nil,
            isClose: true
        ))
    }

    private static func chipHeight(forBarHeight barHeight: CGFloat) -> CGFloat {
        max(22, min(32, barHeight - 10))
    }

    private static func currentTimeMs() -> Int64 {
        Int64((ProcessInfo.processInfo.systemUptime * 1000.0).rounded())
    }

    private static func mix(_ a: KeyTaoRgba, _ b: KeyTaoRgba, amount: CGFloat) -> KeyTaoRgba {
        let t = max(0, min(1, amount))
        func ch(_ x: Int, _ y: Int) -> Int {
            max(0, min(255, Int((CGFloat(x) * (1 - t) + CGFloat(y) * t).rounded())))
        }
        return KeyTaoRgba(red: ch(a.red, b.red), green: ch(a.green, b.green), blue: ch(a.blue, b.blue), alpha: 255)
    }

    private static func computeOverlayAreaBackground(
        barBase: KeyTaoRgba,
        accent: KeyTaoRgba,
        isDark: Bool
    ) -> KeyTaoRgba {
        if isDark {
            let lifted = mix(barBase, KeyTaoRgba(red: 255, green: 255, blue: 255, alpha: 255), amount: 0.08)
            return mix(lifted, accent, amount: 0.06)
        }
        let luma = (0.299 * CGFloat(barBase.red) + 0.587 * CGFloat(barBase.green) + 0.114 * CGFloat(barBase.blue)) / 255.0
        if luma > 0.93 {
            return mix(barBase, accent, amount: 0.06)
        }
        let lifted = mix(barBase, KeyTaoRgba(red: 255, green: 255, blue: 255, alpha: 255), amount: 0.42)
        return mix(lifted, accent, amount: 0.05)
    }
}

/// Interactive `✦` handle supporting tap-to-toggle and hold-and-pull drag gestures.
private final class KeyTaoIOSAiHandleControl: UIControl {
    var isDraggable = true
    var verticalIconOffset: CGFloat = 0 {
        didSet {
            if abs(verticalIconOffset - oldValue) > 0.5 {
                setNeedsLayout()
                setNeedsDisplay()
            }
        }
    }
    var showsBackdropPill = false {
        didSet {
            if showsBackdropPill != oldValue { setNeedsDisplay() }
        }
    }
    var backdropPillColor: UIColor = .clear {
        didSet { setNeedsDisplay() }
    }

    var onDragBegan: ((CGFloat, CGPoint, Int64) -> Void)?
    var onDragChanged: ((CGFloat) -> Void)?
    var onDragEnded: ((CGFloat, Bool, CGPoint, Int64) -> Void)?
    var onDragCancelled: (() -> Void)?

    private let sparkle = KeyTaoIOSAiSparkleView()
    private var dragStartX: CGFloat = 0
    private var dragStartPointInKeyboard: CGPoint = .zero
    private var dragStartTimeMs: Int64 = 0
    private var lastX: CGFloat = 0
    private var lastTimestamp: TimeInterval = 0
    private var velocityX: CGFloat = 0
    private var moved = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        sparkle.isUserInteractionEnabled = false
        addSubview(sparkle)
    }

    required init?(coder: NSCoder) { nil }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        sparkle.tintColor = tintColor
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let iconSize = min(20, max(14, min(bounds.width - 8, bounds.height - 10)))
        sparkle.frame = CGRect(
            x: (bounds.width - iconSize) * 0.5,
            y: (bounds.height - iconSize) * 0.5 + verticalIconOffset,
            width: iconSize,
            height: iconSize
        )
    }

    override func draw(_ rect: CGRect) {
        guard showsBackdropPill, bounds.width > 8, bounds.height > 8 else { return }
        let pillSize = min(bounds.width - 6, bounds.height - 8, 30)
        let pillRect = CGRect(
            x: (bounds.width - pillSize) * 0.5,
            y: (bounds.height - pillSize) * 0.5 + verticalIconOffset,
            width: pillSize,
            height: pillSize
        )
        backdropPillColor.setFill()
        UIBezierPath(roundedRect: pillRect, cornerRadius: pillSize * 0.4).fill()
    }

    func setLoadingPhase(_ phase: CGFloat?) {
        sparkle.loadingPhase = phase
    }

    func updateAccessibility(interactive: Bool, collapsed: Bool) {
        isAccessibilityElement = true
        accessibilityLabel = "AI 联想"
        if interactive {
            accessibilityTraits = .button
            accessibilityValue = collapsed ? "已收起" : "已展开"
            accessibilityHint = collapsed ? "轻点展开，或向左拖动" : "轻点收起，或向右拖动"
        } else {
            accessibilityTraits = .staticText
            accessibilityValue = nil
            accessibilityHint = nil
        }
    }

    override func accessibilityActivate() -> Bool {
        guard isDraggable else { return false }
        let centerInKeyboard = convert(CGPoint(x: bounds.midX, y: bounds.midY), to: superview?.superview)
        let nowMs = Int64((ProcessInfo.processInfo.systemUptime * 1000.0).rounded())
        onDragEnded?(0, true, centerInKeyboard, nowMs)
        return true
    }

    private func locationInKeyboard(_ touch: UITouch) -> CGPoint {
        touch.location(in: superview?.superview ?? superview)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard isDraggable, let touch = touches.first else { return }
        let pt = locationInKeyboard(touch)
        dragStartX = pt.x
        dragStartPointInKeyboard = pt
        dragStartTimeMs = Int64((ProcessInfo.processInfo.systemUptime * 1000.0).rounded())
        lastX = pt.x
        lastTimestamp = touch.timestamp
        velocityX = 0
        moved = false
        isHighlighted = true
        onDragBegan?(pt.x, pt, dragStartTimeMs)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard isDraggable, let touch = touches.first else { return }
        let pt = locationInKeyboard(touch)
        let dt = touch.timestamp - lastTimestamp
        if dt > 0.002 {
            let instant = (pt.x - lastX) / CGFloat(dt)
            velocityX = velocityX * 0.35 + instant * 0.65
        }
        lastX = pt.x
        lastTimestamp = touch.timestamp
        if !moved && abs(pt.x - dragStartX) >= KeyTaoCandidateAiRowModel.dragSlop {
            moved = true
        }
        onDragChanged?(pt.x)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard isDraggable else { return }
        isHighlighted = false
        onDragEnded?(velocityX, !moved, dragStartPointInKeyboard, dragStartTimeMs)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard isDraggable else { return }
        isHighlighted = false
        onDragCancelled?()
    }
}

/// Fixed-height prediction chip that lays out and draws its theme-font text
/// from cached CoreText ink bounds rather than `UIButton`'s font-metric label,
/// so fonts with extreme ascent, descent, or line gap are never clipped or
/// shifted off center.
private final class KeyTaoIOSCloudChipButton: UIButton {
    private static let horizontalPadding: CGFloat = 10

    var onTouchStateChanged: ((Bool) -> Void)?
    var onTap: ((CGPoint, Int64) -> Void)?

    private var fixedHeight: CGFloat
    private var heightConstraint: NSLayoutConstraint?
    private var text: String = ""
    private var replaceText: String?
    private var baseFont: UIFont = .systemFont(ofSize: 14.5)
    private var foregroundColor: UIColor = .label
    private var pillBackgroundColor: UIColor = .clear
    private var strokeColor: UIColor = .clear
    private var strokeWidth: CGFloat = 0
    private var pillCornerRadius: CGFloat = 6
    private var touchDownTimeMs: Int64 = 0
    private var touchDownPointInKeyboard: CGPoint = .zero

    init(height: CGFloat) {
        self.fixedHeight = height
        super.init(frame: .zero)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        let hc = heightAnchor.constraint(equalToConstant: height)
        hc.isActive = true
        self.heightConstraint = hc
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .horizontal)
        accessibilityTraits = .button
        addTarget(self, action: #selector(handleTouchDown(_:event:)), for: .touchDown)
        addTarget(self, action: #selector(handleTouchUpInside), for: .touchUpInside)
        addTarget(self, action: #selector(handleTouchEndOther), for: [.touchUpOutside, .touchCancel, .touchDragExit])
    }

    required init?(coder: NSCoder) { nil }

    override var isHighlighted: Bool {
        didSet {
            if isHighlighted != oldValue {
                setNeedsDisplay()
            }
        }
    }

    func updateFixedHeight(_ height: CGFloat) {
        guard abs(height - fixedHeight) > 0.5 else { return }
        fixedHeight = height
        heightConstraint?.constant = height
        invalidateIntrinsicContentSize()
        setNeedsDisplay()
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

    @objc private func handleTouchDown(_ sender: UIButton, event: UIEvent) {
        touchDownTimeMs = Int64((ProcessInfo.processInfo.systemUptime * 1000.0).rounded())
        let keyboardView = findKeyboardSuperview()
        if let touch = event.allTouches?.first {
            touchDownPointInKeyboard = touch.location(in: keyboardView)
        } else {
            touchDownPointInKeyboard = convert(CGPoint(x: bounds.midX, y: bounds.midY), to: keyboardView)
        }
        onTouchStateChanged?(true)
    }

    @objc private func handleTouchUpInside() {
        onTap?(touchDownPointInKeyboard, touchDownTimeMs)
        onTouchStateChanged?(false)
    }

    @objc private func handleTouchEndOther() {
        onTouchStateChanged?(false)
    }

    override func accessibilityActivate() -> Bool {
        let keyboardView = findKeyboardSuperview()
        let pt = convert(CGPoint(x: bounds.midX, y: bounds.midY), to: keyboardView)
        let nowMs = Int64((ProcessInfo.processInfo.systemUptime * 1000.0).rounded())
        onTap?(pt, nowMs)
        return true
    }

    private func findKeyboardSuperview() -> UIView? {
        var cursor: UIView? = superview
        while let view = cursor {
            if view is KeyTaoIOSCloudBar {
                return view.superview
            }
            cursor = view.superview
        }
        return superview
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
        let fillColor = isHighlighted
            ? pillBackgroundColor.withAlphaComponent(max(0.65, pillBackgroundColor.cgColor.alpha * 0.8))
            : pillBackgroundColor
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
            line.lineWidth = max(1, 1 / max(1, UIScreen.main.scale))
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

private final class KeyTaoIOSCloseButton: UIControl {
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    required init?(coder: NSCoder) { nil }

    override var isHighlighted: Bool {
        didSet {
            if isHighlighted != oldValue { setNeedsDisplay() }
        }
    }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        let side = min(13, min(bounds.width, bounds.height) * 0.34)
        guard side > 0 else { return }
        let half = side * 0.5
        let cx = bounds.midX
        let cy = bounds.midY
        let path = UIBezierPath()
        path.move(to: CGPoint(x: cx - half, y: cy - half))
        path.addLine(to: CGPoint(x: cx + half, y: cy + half))
        path.move(to: CGPoint(x: cx + half, y: cy - half))
        path.addLine(to: CGPoint(x: cx - half, y: cy + half))
        path.lineWidth = 1.8
        path.lineCapStyle = .round
        let base = tintColor ?? .label
        base.withAlphaComponent(isHighlighted ? 0.5 : 0.88).setStroke()
        path.stroke()
    }
}

private final class KeyTaoIOSAiSparkleView: UIView {
    var loadingPhase: CGFloat? {
        didSet {
            if loadingPhase != oldValue {
                setNeedsDisplay()
            }
        }
    }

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
        let pulse = loadingPhase.map { phase -> (CGFloat, CGFloat, CGFloat) in
            let w0 = 0.65 + 0.35 * sin(phase * .pi * 2)
            let w1 = 0.50 + 0.50 * sin((phase + 0.33) * .pi * 2)
            let w2 = 0.45 + 0.55 * sin((phase + 0.66) * .pi * 2)
            return (w0, w1, w2)
        } ?? (1.0, 0.78, 0.55)
        drawStar(cx: ox + 10.5 * unit, cy: oy + 11.5 * unit, radius: 8.0 * unit, insetRatio: 0.28, color: base.withAlphaComponent(pulse.0))
        drawStar(cx: ox + 18.5 * unit, cy: oy + 5.5 * unit, radius: 3.2 * unit, insetRatio: 0.30, color: base.withAlphaComponent(pulse.1))
        drawStar(cx: ox + 18.0 * unit, cy: oy + 18.0 * unit, radius: 2.7 * unit, insetRatio: 0.30, color: base.withAlphaComponent(pulse.2))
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
