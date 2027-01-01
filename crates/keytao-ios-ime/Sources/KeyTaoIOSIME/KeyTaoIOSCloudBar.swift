import UIKit

/// Inline AI suggestion area that lives directly inside the candidate row.
/// Never allocates blur layers or cached bitmaps, and reuses its chip buttons.
final class KeyTaoIOSCloudBar: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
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
    var onRowTouchDown: (() -> Void)?
    var onLongPressSuggestion: ((Int) -> Void)?
    var longPressDelayMs: Int = 300
    var onInteractionChanged: ((Bool) -> Void)?
    var onHandleDragBegan: ((CGFloat) -> Void)?
    var onHandleDragChanged: ((CGFloat) -> Void)?
    var onHandleDragEnded: ((CGFloat) -> Void)?
    var onHandleDragCancelled: (() -> Void)?
    var onAreaDragBegan: ((CGFloat, CGFloat) -> Void)?
    var onAreaDragChanged: ((CGFloat) -> CGFloat)?
    var onAreaDragEnded: ((CGFloat) -> KeyTaoCandidateAiAreaDragResult)?
    var onAreaDragCancelled: (() -> Void)?
    var onScrollOffsetChanged: ((CGFloat) -> Void)?
    var shouldPassThroughTouch: ((Int64) -> Bool)?

    private let handleControl = KeyTaoIOSAiHandleControl()
    private let scroll = UIScrollView()
    private let areaPan = UIPanGestureRecognizer()
    private let dismissButton = KeyTaoIOSCloseButton()
    private let softEdgeLayer = CAGradientLayer()
    private let panelLayer = CAShapeLayer()
    private let trailingFadeLayer = CAGradientLayer()

    private var chipPool: [KeyTaoIOSCloudChipButton] = []
    private var candidates: [KeyTaoCandidate] = []
    private var currentLayout: KeyTaoCandidateAiRowLayout = .hidden
    private var currentTheme: KeyTaoImeTheme?
    private var currentFontScale: CGFloat = 1.0
    private var contentCenterYOffset: CGFloat = 0
    private var lastStyleKey: StyleKey?
    private var lastPanelBounds: CGRect = .zero
    private var lastPanelPlacement: KeyTaoCandidateAiPlacement = .hidden
    private var lastPanelCornerRadius: CGFloat = 0
    private var lastTargetChipHeight: CGFloat = 0
    private var lastChipsScrollHeight: CGFloat = 0
    private(set) var fullUpdateCountForTesting = 0
    private(set) var chipApplyCountForTesting = 0
    var retainedChipCountForTesting: Int { chipPool.count }
    var hasRetainedPanelPathForTesting: Bool { panelLayer.path != nil }
    /// Fixed soft cool grey (`#8B93A1`) for still own-word sparkle icons
    /// (matches `keytao_theme::ai_card::HABIT_SPARKLE_COLOR`).
    static let habitSparkleColor = KeyTaoRgba(red: 0x8B, green: 0x93, blue: 0xA1, alpha: 0xFF)

    private(set) var usesHabitSparkleColorForTesting = false
    var sparkleColorForTesting: UIColor? { handleControl.tintColor }
    var scrollContentOffsetXForTesting: CGFloat { scroll.contentOffset.x }
    var isScrollFlingActiveForTesting: Bool { flingDisplayLink != nil }
    var isTrailingFadeHiddenForTesting: Bool { trailingFadeLayer.isHidden }
    var displayedPanelWidth: CGFloat {
        let frameW = layer.presentation()?.frame.width ?? frame.width
        guard frameW > 0 else { return currentLayout.width }
        let handleMinX = handleControl.layer.presentation()?.frame.minX ?? handleControl.frame.minX
        return max(0, frameW - handleMinX)
    }
    func answersNeededWidth(handleWidth: CGFloat) -> CGFloat {
        guard !candidates.isEmpty, scroll.contentSize.width > 0 else { return 0 }
        return handleWidth + scroll.contentSize.width
    }
    func setScrollOffsetForTesting(_ x: CGFloat) {
        stopScrollFling()
        scroll.setContentOffset(CGPoint(x: x, y: 0), animated: false)
        if currentLayout.placement != .afterCommit {
            onScrollOffsetChanged?(x)
        }
        updateTrailingFadeLayer()
    }
    func simulateAreaDragBeganForTesting(atX x: CGFloat) {
        beginAreaPan(startX: x, currentX: x)
    }
    func simulateAreaDragChangedForTesting(toX x: CGFloat) {
        changeAreaPan(toX: x)
    }
    @discardableResult
    func simulateAreaDragEndedForTesting(velocityX: CGFloat) -> KeyTaoCandidateAiAreaDragResult? {
        endAreaPan(velocityX: velocityX)
    }
    func stepScrollFlingForTesting(dt: CGFloat) {
        stepScrollFling(dt: dt)
    }
    func simulateScrollGlideForTesting() {
        scrollViewWillBeginDragging(scroll)
        scrollViewDidEndDragging(scroll, willDecelerate: true)
    }
    @discardableResult
    func tapChipForTesting(at index: Int) -> Bool {
        guard chipPool.indices.contains(index), !chipPool[index].isHidden else { return false }
        chipPool[index].simulateTapForTesting()
        return true
    }
    func tapDismissForTesting() {
        handleDismissTouchDown()
        handleDismissTap()
    }
    func accessibilityActivateHandleForTesting() -> Bool {
        handleControl.accessibilityActivate()
    }

    private struct StyleKey: Equatable {
        let themeSig: String
        let barHeight: CGFloat
        let fontScale: CGFloat
        let freeRoomCenterYOffset: CGFloat
        let hasBackdrop: Bool
        let placement: KeyTaoCandidateAiPlacement
        let isCollapsed: Bool
        let showsSoftEdge: Bool
        let showsCloseButton: Bool
        let showsChips: Bool
        let predictionSource: String?
        let usesHabitSparkleColor: Bool
    }

    private static func themeSignature(_ theme: KeyTaoImeTheme) -> String {
        let kb = theme.mobile.keyboard
        let tb = kb.toolbar
        let cb = theme.mobile.candidateBar
        func hex(_ c: KeyTaoRgba?) -> String {
            guard let c else { return "-" }
            return "\(c.red),\(c.green),\(c.blue),\(c.alpha)"
        }
        return "\(theme.mobile.isDark)|\(kb.backgroundImage ?? "")|\(hex(kb.background.rgba))|\(hex(kb.key.background.rgba))|\(hex(kb.key.foreground.rgba))|\(hex(tb.background.rgba))|\(hex(tb.foreground.rgba))|\(hex(tb.selectedBackground.rgba))|\(hex(tb.selectedForeground.rgba))|\(hex(tb.activeBackground.rgba))|\(hex(tb.activeBorderColor.rgba))|\(hex(tb.buttonBackground.rgba))|\(hex(tb.buttonBorderColor.rgba))|\(tb.buttonBorderWidth)|\(hex(cb.background.rgba))|\(hex(cb.foreground.rgba))|\(hex(cb.selectedBackground.rgba))|\(hex(cb.selectedForeground.rgba))|\(hex(cb.selectedLabelColor.rgba))|\(hex(cb.selectedBorderColor.rgba))|\(cb.selectedBorderWidth)|\(hex(cb.itemBackground.rgba))|\(hex(cb.borderColor.rgba))|\(cb.borderWidth)|\(cb.cornerRadius)|\(cb.fontScale)|\(hex(theme.ui.accentColor?.rgba))|\(theme.font.effectiveFamily ?? "")|\(theme.font.effectiveFile ?? "")|\(theme.font.effectiveIndex ?? -1)|\(theme.font.weight.rawValue)"
    }

    private var areaFillColor: UIColor = .clear
    private var overlayFillColor: UIColor = .clear
    private var areaFillIsOpaque = true
    private var softEdgeColor: UIColor = .clear
    private var panelCornerRadius: CGFloat = 10
    private var trailingFadeColor: UIColor = .clear

    private var isScrollDragging = false
    private var isChipPressed = false
    private var isAreaPanning = false
    private var isScrollDecelerating = false
    private var flingBrakedForTouch = false
    private var flingBrakedEventTimestamp: TimeInterval?
    private var flingDisplayLink: CADisplayLink?
    private var flingVelocityX: CGFloat = 0
    private var flingLastTimestamp: CFTimeInterval = 0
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

        areaPan.maximumNumberOfTouches = 1
        areaPan.delegate = self
        areaPan.addTarget(self, action: #selector(handleAreaPan(_:)))
        areaPan.isEnabled = false
        scroll.addGestureRecognizer(areaPan)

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
                if self.isScrollDecelerating || self.flingBrakedForTouch {
                    self.flingBrakedForTouch = false
                    self.flingBrakedEventTimestamp = nil
                    self.stopScrollFling()
                    return
                }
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

        softEdgeLayer.startPoint = CGPoint(x: 0, y: 0.5)
        softEdgeLayer.endPoint = CGPoint(x: 1, y: 0.5)
        softEdgeLayer.locations = [0.0, 0.35, 0.72, 1.0]
        softEdgeLayer.isHidden = true

        panelLayer.isHidden = true

        trailingFadeLayer.startPoint = CGPoint(x: 0, y: 0.5)
        trailingFadeLayer.endPoint = CGPoint(x: 1, y: 0.5)
        trailingFadeLayer.isHidden = true

        layer.addSublayer(softEdgeLayer)
        layer.addSublayer(panelLayer)
        addSubview(scroll)
        layer.addSublayer(trailingFadeLayer)
        addSubview(handleControl)
        addSubview(dismissButton)
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        stopScrollFling()
    }

    override var isHidden: Bool {
        didSet {
            if isHidden && !oldValue {
                cancelActiveInteractions()
            }
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            cancelActiveInteractions()
        }
    }

    func cancelActiveInteractions() {
        let hadInteraction = isScrollDragging || isChipPressed || isAreaPanning || isScrollDecelerating
        for chip in chipPool {
            chip.cancelLongPress()
        }
        handleControl.cancelActiveDrag()
        if isAreaPanning {
            isAreaPanning = false
            onAreaDragCancelled?()
        }
        isScrollDragging = false
        isChipPressed = false
        flingBrakedForTouch = false
        flingBrakedEventTimestamp = nil
        backgroundTapStartInSuperview = nil
        stopScrollFling()
        if hadInteraction {
            notifyInteractionChanged()
        }
    }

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
            let nowMs = Self.currentTimeMs()
            if shouldPassThroughTouch?(nowMs) == true {
                return nil
            }
            if isScrollDecelerating {
                stopScrollFling()
                flingBrakedForTouch = true
                flingBrakedEventTimestamp = event?.timestamp
                lastTouchDownTimeMs = nowMs
                lastTouchDownPointInSuperview = convert(point, to: superview)
                return self
            }
            if flingBrakedForTouch {
                if let event, event.timestamp == flingBrakedEventTimestamp {
                    return self
                }
                flingBrakedForTouch = false
                flingBrakedEventTimestamp = nil
            }
            lastTouchDownTimeMs = nowMs
            lastTouchDownPointInSuperview = convert(point, to: superview)
        }
        return hit
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        if flingBrakedForTouch {
            backgroundTapStartInSuperview = nil
            return
        }
        if let touch = touches.first {
            lastTouchDownTimeMs = Self.currentTimeMs()
            let point = touch.location(in: superview)
            lastTouchDownPointInSuperview = point
            backgroundTapStartInSuperview = point
            if currentLayout.placement == .afterCommit {
                let localPt = touch.location(in: self)
                if dismissButton.isHidden || !dismissButton.frame.contains(localPt) {
                    onRowTouchDown?()
                }
            }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        if flingBrakedForTouch {
            flingBrakedForTouch = false
            flingBrakedEventTimestamp = nil
            backgroundTapStartInSuperview = nil
            return
        }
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
        flingBrakedForTouch = false
        flingBrakedEventTimestamp = nil
        backgroundTapStartInSuperview = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let leftInset = currentLayout.showsSoftEdge ? Self.softEdgeWidth : 0
        let panelX = leftInset
        let panelWidth = max(0, bounds.width - leftInset)
        let h = bounds.height

        updateBackgroundLayers()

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
        let handleFrame = CGRect(x: panelX, y: 0, width: handleWidth, height: h)
        if handleControl.frame != handleFrame {
            handleControl.frame = handleFrame
        }

        let dismissWidth: CGFloat = currentLayout.showsCloseButton ? min(40, max(0, panelWidth - handleWidth)) : 0
        let dismissHidden = !currentLayout.showsCloseButton || dismissWidth <= 0
        if dismissButton.isHidden != dismissHidden {
            dismissButton.isHidden = dismissHidden
        }
        let dismissFrame = CGRect(x: bounds.width - dismissWidth, y: 0, width: dismissWidth, height: h)
        if dismissButton.frame != dismissFrame {
            dismissButton.frame = dismissFrame
        }

        let scrollX = handleFrame.maxX
        let scrollRight = currentLayout.showsCloseButton ? dismissFrame.minX : bounds.width
        let scrollWidth = max(0, scrollRight - scrollX)
        let scrollHidden = !currentLayout.showsChips || scrollWidth <= 1
        if scroll.isHidden != scrollHidden {
            scroll.isHidden = scrollHidden
        }
        let useAreaPan = (currentLayout.placement == .overlay || currentLayout.placement == .freeRoom)
            && !scrollHidden && !candidates.isEmpty
        if scroll.isScrollEnabled == useAreaPan {
            scroll.isScrollEnabled = !useAreaPan
        }
        if areaPan.isEnabled != useAreaPan {
            areaPan.isEnabled = useAreaPan
        }
        let scrollTop = max(0, yOffset * 2)
        let scrollFrame = CGRect(x: scrollX, y: scrollTop, width: scrollWidth, height: max(0, h - scrollTop))
        if scroll.frame != scrollFrame {
            scroll.frame = scrollFrame
        }

        let targetChipHeight = Self.chipHeight(forBarHeight: h)
        if abs(targetChipHeight - lastTargetChipHeight) > 0.5 || abs(scrollFrame.height - lastChipsScrollHeight) > 0.5 {
            lastTargetChipHeight = targetChipHeight
            lastChipsScrollHeight = scrollFrame.height
            for chip in chipPool where !chip.isHidden {
                chip.updateFixedHeight(targetChipHeight)
            }
            layoutChipsInScroll(scrollHeight: scrollFrame.height, chipHeight: targetChipHeight)
        }
        updateTrailingFadeLayer()
    }

    private func updateTrailingFadeLayer() {
        let scrollFrame = scroll.frame
        let scrollWidth = scrollFrame.width
        let showFade = !scroll.isHidden
            && (currentLayout.showsSoftEdge || (currentLayout.placement == .afterCommit && areaFillIsOpaque))
            && scrollWidth > Self.trailingFadeWidth * 2
            && (scroll.contentSize.width - scroll.contentOffset.x) > scrollWidth + 1
        if trailingFadeLayer.isHidden != !showFade {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            trailingFadeLayer.isHidden = !showFade
            CATransaction.commit()
        }
        if showFade {
            let fadeFrame = CGRect(
                x: scrollFrame.maxX - Self.trailingFadeWidth,
                y: 0,
                width: Self.trailingFadeWidth,
                height: bounds.height
            )
            if trailingFadeLayer.frame != fadeFrame {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                trailingFadeLayer.frame = fadeFrame
                CATransaction.commit()
            }
        }
    }

    private func layoutChipsInScroll(scrollHeight: CGFloat, chipHeight: CGFloat) {
        let spacing: CGFloat = 6
        let trailingPad: CGFloat = 8
        let y = max(0, (scrollHeight - chipHeight) * 0.5)
        var x: CGFloat = 0
        for index in candidates.indices where index < chipPool.count {
            let chip = chipPool[index]
            guard !chip.isHidden else { continue }
            let w = chip.intrinsicContentSize.width
            let frame = CGRect(x: x, y: y, width: w, height: chipHeight)
            if chip.frame != frame {
                chip.frame = frame
            }
            x += w + spacing
        }
        let contentW = x > 0 ? (x - spacing + trailingPad) : 0
        let targetSize = CGSize(width: contentW, height: max(scrollHeight, chipHeight))
        if scroll.contentSize != targetSize {
            scroll.contentSize = targetSize
        }
    }

    private func updateBackgroundLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        guard bounds.width > 0, bounds.height > 0, currentLayout.isVisible else {
            panelLayer.isHidden = true
            softEdgeLayer.isHidden = true
            return
        }
        switch currentLayout.placement {
        case .hidden:
            panelLayer.isHidden = true
            softEdgeLayer.isHidden = true
        case .freeRoom where !currentLayout.showsSoftEdge:
            panelLayer.isHidden = true
            softEdgeLayer.isHidden = true
        case .afterCommit:
            softEdgeLayer.isHidden = true
            let clearFill = areaFillColor == .clear || areaFillColor.cgColor.alpha < 0.005
            panelLayer.isHidden = clearFill
            if !clearFill {
                panelLayer.frame = bounds
                if lastPanelBounds != bounds || lastPanelPlacement != .afterCommit {
                    panelLayer.path = CGPath(rect: bounds, transform: nil)
                    lastPanelBounds = bounds
                    lastPanelPlacement = .afterCommit
                    lastPanelCornerRadius = 0
                }
                panelLayer.fillColor = areaFillColor.cgColor
            }
        case .overlay, .freeRoom:
            let edge = Self.softEdgeWidth
            let panelRect = CGRect(
                x: edge,
                y: 0,
                width: max(0, bounds.width - edge),
                height: bounds.height
            )
            guard panelRect.width > 0 else {
                panelLayer.isHidden = true
                softEdgeLayer.isHidden = true
                return
            }
            let radius = min(panelCornerRadius, panelRect.height * 0.34, panelRect.width * 0.5)
            panelLayer.isHidden = false
            panelLayer.frame = bounds
            panelLayer.fillColor = overlayFillColor.cgColor
            if lastPanelBounds != bounds || lastPanelPlacement != .overlay || abs(lastPanelCornerRadius - radius) > 0.25 {
                let panelPath = UIBezierPath(
                    roundedRect: panelRect,
                    byRoundingCorners: [.topLeft, .bottomLeft],
                    cornerRadii: CGSize(width: radius, height: radius)
                )
                panelLayer.path = panelPath.cgPath
                lastPanelBounds = bounds
                lastPanelPlacement = .overlay
                lastPanelCornerRadius = radius
            }

            // Soft left shadow via GPU gradient layer inset vertically so no square edge protrudes behind the rounded corner.
            let vInset = min(4.5, max(2, radius * 0.35))
            let edgeFrame = CGRect(
                x: 0,
                y: vInset,
                width: edge + min(radius * 0.4, 4),
                height: max(1, bounds.height - vInset * 2)
            )
            softEdgeLayer.isHidden = false
            if softEdgeLayer.frame != edgeFrame {
                softEdgeLayer.frame = edgeFrame
                softEdgeLayer.cornerRadius = min(radius * 0.5, edgeFrame.height * 0.4)
                softEdgeLayer.maskedCorners = [.layerMinXMinYCorner, .layerMinXMaxYCorner]
            }
        }
    }

    func updateLayoutFrameOnly(_ layout: KeyTaoCandidateAiRowLayout, scrollX: CGFloat? = nil) {
        currentLayout = layout
        if let scrollX {
            syncTypingScrollOffset(scrollX)
        }
        setNeedsLayout()
        updateBackgroundLayers()
    }

    func syncTypingScrollOffset(_ scrollX: CGFloat) {
        guard !isAreaPanning, !isScrollDecelerating, currentLayout.placement != .afterCommit else { return }
        if abs(scroll.contentOffset.x - scrollX) > 0.25 {
            scroll.setContentOffset(CGPoint(x: scrollX, y: 0), animated: false)
            updateTrailingFadeLayer()
        }
    }

    func resetScrollToStart() {
        stopScrollFling()
        if scroll.contentOffset.x != 0 {
            scroll.setContentOffset(.zero, animated: false)
            updateTrailingFadeLayer()
        }
    }

    func setSparkleLoadingPhase(_ phase: CGFloat?) {
        handleControl.setLoadingPhase(phase)
    }

    /// Release all chip subviews, text placements, and GPU paths when the row
    /// is hidden so a hidden row retains zero layout or picture memory on iOS.
    func releaseHiddenResources() {
        for chip in chipPool {
            chip.cancelLongPress()
            chip.removeFromSuperview()
        }
        chipPool.removeAll(keepingCapacity: false)
        candidates.removeAll(keepingCapacity: false)
        currentLayout = .hidden
        lastStyleKey = nil
        lastPanelBounds = .zero
        lastPanelPlacement = .hidden
        lastPanelCornerRadius = 0
        lastTargetChipHeight = 0
        lastChipsScrollHeight = 0
        isScrollDragging = false
        isChipPressed = false
        isAreaPanning = false
        stopScrollFling()
        scroll.contentSize = .zero
        scroll.setContentOffset(.zero, animated: false)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        panelLayer.path = nil
        panelLayer.isHidden = true
        softEdgeLayer.isHidden = true
        trailingFadeLayer.isHidden = true
        CATransaction.commit()
        handleControl.setLoadingPhase(nil)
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
        let styleKey = StyleKey(
            themeSig: Self.themeSignature(theme),
            barHeight: barHeight,
            fontScale: fontScale,
            freeRoomCenterYOffset: freeRoomCenterYOffset,
            hasBackdrop: hasBackdrop,
            placement: layout.placement,
            isCollapsed: layout.isCollapsed,
            showsSoftEdge: layout.showsSoftEdge,
            showsCloseButton: layout.showsCloseButton,
            showsChips: layout.showsChips,
            predictionSource: layout.predictionSource,
            usesHabitSparkleColor: layout.usesHabitSparkleColor
        )
        let sourceChanged = layout.predictionSource != lastStyleKey?.predictionSource
        let styleChanged = styleKey != lastStyleKey
        let candidatesChanged = candidates != self.candidates
        if !styleChanged && !candidatesChanged {
            if layout != currentLayout {
                currentLayout = layout
                setNeedsLayout()
            }
            return
        }
        fullUpdateCountForTesting += 1
        lastStyleKey = styleKey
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
            style.selectedBorderColor.alpha >= 120 ? style.selectedBorderColor.rgba : nil,
            style.selectedLabelColor.alpha >= 120 ? style.selectedLabelColor.rgba : nil,
            toolbar.activeBorderColor.alpha >= 120 ? toolbar.activeBorderColor.rgba : nil,
            style.selectedBackground.alpha >= 120 ? style.selectedBackground.rgba : nil,
            fgRgba,
        ].compactMap { $0 }

        let overlayBase = Self.computeOverlayAreaBackground(
            barBase: barBase,
            accent: accentCandidates.first ?? fgRgba,
            isDark: isDark
        )
        overlayFillColor = overlayBase.uiColor
        let effectiveAreaBase: KeyTaoRgba = switch layout.placement {
        case .overlay: overlayBase
        case .freeRoom where layout.showsSoftEdge: overlayBase
        case .afterCommit: barBase
        case .freeRoom, .hidden: barBase
        }

        let accentRgba = KeyTaoColorMath.readableAccent(
            candidates: accentCandidates,
            over: effectiveAreaBase,
            fallbackForeground: fgRgba,
            minRatio: KeyTaoColorMath.aiMarkMinContrast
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
        trailingFadeColor = (layout.placement == .afterCommit ? effectiveAreaBase : overlayBase).uiColor
        panelCornerRadius = max(8, min(14, style.cornerRadius + 4))
        softEdgeColor = isDark
            ? UIColor.black.withAlphaComponent(0.32)
            : Self.mix(accentRgba, KeyTaoRgba(red: 51, green: 80, blue: 138, alpha: 255), amount: 0.55)
                .uiColor.withAlphaComponent(0.11)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        trailingFadeLayer.colors = [
            trailingFadeColor.withAlphaComponent(0).cgColor,
            trailingFadeColor.cgColor,
        ]
        softEdgeLayer.colors = [
            softEdgeColor.withAlphaComponent(0).cgColor,
            softEdgeColor.withAlphaComponent(softEdgeColor.cgColor.alpha * 0.14).cgColor,
            softEdgeColor.withAlphaComponent(softEdgeColor.cgColor.alpha * 0.55).cgColor,
            softEdgeColor.cgColor,
        ]
        panelLayer.fillColor = (layout.placement == .afterCommit ? areaFillColor : overlayFillColor).cgColor
        CATransaction.commit()

        usesHabitSparkleColorForTesting = layout.usesHabitSparkleColor
        handleControl.tintColor = layout.usesHabitSparkleColor
            ? Self.habitSparkleColor.uiColor
            : accentRgba.uiColor
        let handleVisible = !candidates.isEmpty
        let handleInteractive = handleVisible && (layout.placement == .overlay || (layout.placement == .freeRoom && layout.showsSoftEdge))
        handleControl.isDraggable = handleInteractive
        handleControl.isUserInteractionEnabled = handleInteractive
        handleControl.showsBackdropPill = hasBgImage
            && (layout.placement == .freeRoom || (layout.placement == .afterCommit && !areaFillIsOpaque))
        handleControl.backdropPillColor = overlayBase.uiColor.withAlphaComponent(0.90)
        handleControl.updateAccessibility(
            visible: handleVisible,
            interactive: handleInteractive,
            collapsed: layout.isCollapsed
        )

        dismissButton.tintColor = fgRgba.uiColor
        dismissButton.accessibilityLabel = "关闭 AI 联想"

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

        if candidatesChanged || sourceChanged {
            self.candidates = candidates
            ensureChipPool(count: candidates.count, height: chipHeight)
            isScrollDragging = false
            isAreaPanning = false
            stopScrollFling()
            scroll.setContentOffset(.zero, animated: false)
        }

        let allowLongPress = layout.canForgetSuggestion
        for index in chipPool.indices {
            let chip = chipPool[index]
            if index < candidates.count {
                let candidate = candidates[index]
                let highlighted = index == 0
                chip.isHidden = false
                chip.longPressEnabled = allowLongPress
                chip.longPressDelayMs = longPressDelayMs
                chip.updateFixedHeight(chipHeight)
                if chip.apply(
                    text: candidate.text,
                    replaceText: candidate.replace,
                    font: chipFont,
                    foreground: (highlighted ? selectedFg : itemFg).uiColor,
                    background: (highlighted ? selectedBg : itemBg).uiColor,
                    borderColor: highlighted ? selectedBorder : itemBorder,
                    borderWidth: highlighted ? selectedBorderWidth : itemBorderWidth,
                    cornerRadius: cornerRadius
                ) {
                    chipApplyCountForTesting += 1
                }
            } else {
                chip.cancelLongPress()
                chip.isHidden = true
            }
        }

        let scrollTop = max(0, (layout.placement == .freeRoom ? freeRoomCenterYOffset : 0) * 2)
        layoutChipsInScroll(scrollHeight: max(0, barHeight - scrollTop), chipHeight: chipHeight)
        if layoutChanged || styleChanged {
            setNeedsLayout()
        }
        updateBackgroundLayers()
    }

    func accessibleChildren() -> [Any] {
        guard currentLayout.isVisible, !isHidden, !accessibilityElementsHidden, !candidates.isEmpty else {
            return []
        }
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
        for chip in chipPool { chip.cancelLongPress() }
        if currentLayout.placement == .afterCommit {
            onRowTouchDown?()
        }
        isScrollDragging = true
        notifyInteractionChanged()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate {
            isScrollDragging = false
            notifyInteractionChanged()
        }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateTrailingFadeLayer()
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        isScrollDragging = false
        notifyInteractionChanged()
    }

    // MARK: - Area swipe pan & fling deceleration (typing mode)

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === areaPan else { return true }
        let v = areaPan.velocity(in: superview ?? self)
        if abs(v.x) < 0.01 && abs(v.y) < 0.01 { return true }
        return abs(v.x) >= abs(v.y)
    }

    @objc private func handleAreaPan(_ pan: UIPanGestureRecognizer) {
        let coordView = superview ?? self
        let pt = pan.location(in: coordView)
        switch pan.state {
        case .began:
            let startX = pt.x - pan.translation(in: coordView).x
            beginAreaPan(startX: startX, currentX: pt.x)
        case .changed:
            changeAreaPan(toX: pt.x)
        case .ended:
            _ = endAreaPan(velocityX: pan.velocity(in: coordView).x)
        case .cancelled, .failed:
            cancelAreaPan()
        default:
            break
        }
    }

    private func beginAreaPan(startX: CGFloat, currentX: CGFloat) {
        stopScrollFling()
        for chip in chipPool { chip.cancelLongPress() }
        isAreaPanning = true
        notifyInteractionChanged()
        onAreaDragBegan?(startX, scroll.contentOffset.x)
        if abs(currentX - startX) > 0.01 {
            changeAreaPan(toX: currentX)
        }
    }

    private func changeAreaPan(toX x: CGFloat) {
        guard isAreaPanning else { return }
        if let nextScrollX = onAreaDragChanged?(x) {
            if abs(scroll.contentOffset.x - nextScrollX) > 0.1 {
                scroll.setContentOffset(CGPoint(x: nextScrollX, y: 0), animated: false)
                updateTrailingFadeLayer()
            }
        }
    }

    @discardableResult
    private func endAreaPan(velocityX: CGFloat) -> KeyTaoCandidateAiAreaDragResult? {
        guard isAreaPanning else { return nil }
        isAreaPanning = false
        guard let result = onAreaDragEnded?(velocityX) else {
            notifyInteractionChanged()
            return nil
        }
        if abs(scroll.contentOffset.x - result.scrollX) > 0.1 {
            scroll.setContentOffset(CGPoint(x: result.scrollX, y: 0), animated: false)
            updateTrailingFadeLayer()
        }
        if abs(result.flingScrollVelocityX) >= KeyTaoCandidateAiRowModel.minFlingScrollVelocity {
            startScrollFling(velocityX: result.flingScrollVelocityX)
        } else {
            notifyInteractionChanged()
        }
        return result
    }

    private func cancelAreaPan() {
        guard isAreaPanning else { return }
        isAreaPanning = false
        stopScrollFling()
        onAreaDragCancelled?()
        notifyInteractionChanged()
    }

    private func startScrollFling(velocityX: CGFloat) {
        stopScrollFling()
        flingVelocityX = velocityX
        flingLastTimestamp = 0
        isScrollDecelerating = true
        notifyInteractionChanged()
        let proxy = WeakDisplayLinkProxy { [weak self] link in
            guard let self else {
                link.invalidate()
                return
            }
            self.tickScrollFling(link)
        }
        let link = CADisplayLink(target: proxy, selector: #selector(WeakDisplayLinkProxy.tick(_:)))
        flingDisplayLink = link
        link.add(to: .main, forMode: .common)
    }

    private func tickScrollFling(_ link: CADisplayLink) {
        let dt: CGFloat
        if flingLastTimestamp == 0 {
            dt = CGFloat(link.duration > 0 ? link.duration : (1.0 / 60.0))
        } else {
            dt = CGFloat(max(0.001, min(0.05, link.timestamp - flingLastTimestamp)))
        }
        flingLastTimestamp = link.timestamp
        stepScrollFling(dt: dt)
    }

    private func stepScrollFling(dt: CGFloat) {
        guard isScrollDecelerating else { return }
        let safeDt = max(0.001, min(0.05, dt))
        let decay = pow(0.998, safeDt * 1000.0)
        let dx = flingVelocityX * (1.0 - decay) / KeyTaoCandidateAiRowModel.scrollFlingDecayPerSecond
        flingVelocityX *= decay
        let maxScroll = max(0, scroll.contentSize.width - scroll.bounds.width)
        let rawNext = scroll.contentOffset.x + dx
        let clampedNext = max(0, min(maxScroll, rawNext))
        scroll.setContentOffset(CGPoint(x: clampedNext, y: 0), animated: false)
        updateTrailingFadeLayer()
        onScrollOffsetChanged?(clampedNext)
        let hitEdge = (dx > 0 && clampedNext >= maxScroll - 0.25) || (dx < 0 && clampedNext <= 0.25)
        if hitEdge || abs(flingVelocityX) < 15 {
            stopScrollFling()
        }
    }

    private func stopScrollFling() {
        let wasDecelerating = isScrollDecelerating
        flingDisplayLink?.invalidate()
        flingDisplayLink = nil
        flingVelocityX = 0
        flingLastTimestamp = 0
        isScrollDecelerating = false
        if wasDecelerating {
            updateTrailingFadeLayer()
            notifyInteractionChanged()
        }
    }

    // MARK: - Private helpers

    private func ensureChipPool(count: Int, height: CGFloat) {
        while chipPool.count < count {
            let index = chipPool.count
            let chip = KeyTaoIOSCloudChipButton(height: height)
            chip.accessibilityIdentifier = "keytao-cloud-chip-\(index)"
            chip.onTouchStateChanged = { [weak self] pressed in
                guard let self else { return }
                if pressed && self.currentLayout.placement == .afterCommit {
                    self.onRowTouchDown?()
                }
                self.isChipPressed = pressed
                self.notifyInteractionChanged()
            }
            chip.onTap = { [weak self] pointInKeyboard, downMs in
                guard let self else { return }
                if self.isScrollDecelerating || self.flingBrakedForTouch {
                    self.flingBrakedForTouch = false
                    self.flingBrakedEventTimestamp = nil
                    self.stopScrollFling()
                    return
                }
                // A tap stops the glide, even when the next list is the same and nothing is rebuilt.
                self.isScrollDragging = false
                self.onTap?(TapEvent(
                    pointInSuperview: pointInKeyboard,
                    touchDownTimeMs: downMs,
                    isHandle: false,
                    suggestionIndex: index,
                    isClose: false
                ))
            }
            chip.onLongPress = { [weak self] in
                self?.onLongPressSuggestion?(index)
            }
            chipPool.append(chip)
            scroll.addSubview(chip)
        }
    }

    private func notifyInteractionChanged() {
        onInteractionChanged?(isScrollDragging || isChipPressed || isAreaPanning || isScrollDecelerating)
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
    private var isTrackingTouch = false

    func cancelActiveDrag() {
        guard isTrackingTouch else { return }
        isTrackingTouch = false
        isHighlighted = false
        moved = false
        onDragCancelled?()
    }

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
        if showsBackdropPill, bounds.width > 8, bounds.height > 8 {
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
    }

    func setLoadingPhase(_ phase: CGFloat?) {
        sparkle.loadingPhase = phase
    }

    func updateAccessibility(visible: Bool, interactive: Bool, collapsed: Bool) {
        isAccessibilityElement = visible
        guard visible else {
            accessibilityLabel = nil
            accessibilityTraits = []
            accessibilityValue = nil
            accessibilityHint = nil
            return
        }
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
        isTrackingTouch = true
        isHighlighted = true
        onDragBegan?(pt.x, pt, dragStartTimeMs)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard isDraggable, isTrackingTouch, let touch = touches.first else { return }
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
        guard isDraggable, isTrackingTouch else { return }
        isTrackingTouch = false
        isHighlighted = false
        onDragEnded?(velocityX, !moved, dragStartPointInKeyboard, dragStartTimeMs)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard isDraggable, isTrackingTouch else { return }
        isTrackingTouch = false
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
    var onLongPress: (() -> Void)?
    var longPressEnabled: Bool = false
    var longPressDelayMs: Int = 300

    private var fixedHeight: CGFloat
    private var longPressWorkItem: DispatchWorkItem?
    private var longPressConsumed = false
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
    private var cachedPlaced: KeyTaoFittedTextPlacement?
    private var cachedIntrinsicWidth: CGFloat = 0
    private var cachedWrongWidth: CGFloat = 0
    private var cachedSuffixText: String = ""
    private var cachedSuffixWidth: CGFloat = 0

    init(height: CGFloat) {
        self.fixedHeight = height
        super.init(frame: .zero)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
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
        recomputeTextMetrics()
        setNeedsDisplay()
    }

    @discardableResult
    func apply(
        text: String,
        replaceText: String?,
        font: UIFont,
        foreground: UIColor,
        background: UIColor,
        borderColor: UIColor,
        borderWidth: CGFloat,
        cornerRadius: CGFloat
    ) -> Bool {
        let textOrFontChanged = self.text != text
            || self.replaceText != replaceText
            || self.baseFont != font
            || abs(self.strokeWidth - borderWidth) > 0.01
            || cachedPlaced == nil
        let visualsChanged = textOrFontChanged
            || self.foregroundColor != foreground
            || self.pillBackgroundColor != background
            || self.strokeColor != borderColor
            || abs(self.pillCornerRadius - cornerRadius) > 0.01
        guard visualsChanged else { return false }

        self.text = text
        self.replaceText = replaceText
        self.baseFont = font
        self.foregroundColor = foreground
        self.pillBackgroundColor = background
        self.strokeColor = borderColor
        self.strokeWidth = borderWidth
        self.pillCornerRadius = cornerRadius
        if textOrFontChanged {
            self.accessibilityLabel = replaceText.map { "\($0) 替换为 \(text)" } ?? text
            recomputeTextMetrics()
        }
        setNeedsDisplay()
        return true
    }

    private func recomputeTextMetrics() {
        let placed = fittedPlacement(for: fixedHeight)
        cachedPlaced = placed
        if let wrong = replaceText, !wrong.isEmpty {
            let suffix = " " + text
            cachedWrongWidth = KeyTaoIOSTextMetrics.measureWidth(wrong, font: placed.font)
            cachedSuffixText = suffix
            cachedSuffixWidth = KeyTaoIOSTextMetrics.measureWidth(suffix, font: placed.font)
            cachedIntrinsicWidth = ceil(cachedWrongWidth + cachedSuffixWidth) + Self.horizontalPadding * 2
        } else {
            cachedWrongWidth = 0
            cachedSuffixText = ""
            cachedSuffixWidth = 0
            let textWidth = ceil(KeyTaoIOSTextMetrics.measureWidth(text, font: placed.font))
            cachedIntrinsicWidth = textWidth + Self.horizontalPadding * 2
        }
    }

    func cancelLongPress() {
        longPressWorkItem?.cancel()
        longPressWorkItem = nil
    }

    @objc private func handleTouchDown(_ sender: UIButton, event: UIEvent) {
        touchDownTimeMs = Int64((ProcessInfo.processInfo.systemUptime * 1000.0).rounded())
        longPressConsumed = false
        let keyboardView = findKeyboardSuperview()
        if let touch = event.allTouches?.first {
            touchDownPointInKeyboard = touch.location(in: keyboardView)
        } else {
            touchDownPointInKeyboard = convert(CGPoint(x: bounds.midX, y: bounds.midY), to: keyboardView)
        }
        onTouchStateChanged?(true)
        cancelLongPress()
        if longPressEnabled {
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.isHighlighted, self.longPressEnabled else { return }
                self.longPressWorkItem = nil
                self.longPressConsumed = true
                self.isHighlighted = false
                self.onTouchStateChanged?(false)
                self.onLongPress?()
            }
            longPressWorkItem = work
            DispatchQueue.main.asyncAfter(
                deadline: .now() + Double(max(100, longPressDelayMs)) / 1_000.0,
                execute: work
            )
        }
    }

    func simulateTapForTesting() {
        touchDownTimeMs = Int64((ProcessInfo.processInfo.systemUptime * 1000.0).rounded())
        longPressConsumed = false
        touchDownPointInKeyboard = convert(CGPoint(x: bounds.midX, y: bounds.midY), to: findKeyboardSuperview())
        onTouchStateChanged?(true)
        handleTouchUpInside()
    }

    @objc private func handleTouchUpInside() {
        cancelLongPress()
        let consumed = longPressConsumed
        longPressConsumed = false
        if !consumed {
            onTap?(touchDownPointInKeyboard, touchDownTimeMs)
        }
        onTouchStateChanged?(false)
    }

    @objc private func handleTouchEndOther() {
        cancelLongPress()
        longPressConsumed = false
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
        if cachedPlaced == nil { recomputeTextMetrics() }
        return CGSize(width: cachedIntrinsicWidth, height: fixedHeight)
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

        let placed = cachedPlaced ?? fittedPlacement(for: rect.height)
        let baselineY = rect.minY + placed.baselineOffsetFromTop
        let textRect = rect.insetBy(dx: Self.horizontalPadding, dy: 0)
        guard textRect.width > 0 else { return }

        if let wrong = replaceText, !wrong.isEmpty {
            let strikeColor = foregroundColor.withAlphaComponent(0.58)
            let wrongWidth = cachedWrongWidth
            let suffix = cachedSuffixText
            let suffixWidth = cachedSuffixWidth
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
