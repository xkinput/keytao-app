import Cocoa
import CKeytaoCore

private final class TransparentPassThroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
}

/// A lightweight floating panel that displays Rime candidates.
/// Positioned just below the cursor of the active text field.
class CandidatePanel: NSPanel {

    var onSelect: ((Int) -> Void)?
    var onPageChange: ((Bool) -> Void)?
    var wordActionContext: ((Int) -> CandidateWordContext?)?
    var onMarkPredictionInUse: (() -> Void)?
    var onForgetHabit: ((String) -> Void)?

    private let rootView = TransparentPassThroughView()
    private let containerView = NSView()
    private let panelContent = NSView()
    private let backdrop = PanelBackdrop()
    private let cloudCard = NSView()
    private let cloudContent = NSView()
    private let cloudBackdrop = PanelBackdrop()
    private let cloudSparkle = AiSparkleIndicatorView()
    private let cloudHistory = HabitHistoryIndicatorView()
    private let cloudTabKeycap = NSView()
    private let cloudTabHint = ThemeInkTextView()
    private let cloudDivider = NSView()
    private var cloudOptions: [CandidateOptionView] = []
    private var currentCloudCandidates: [KeyTaoPanelCandidate] = []
    private var currentCloudAllowsForget = false
    private let shadowBackdrop = PanelShadowBackdropView()
    private let preeditField = ThemeInkTextView()
    private let candidateContent = NSView()
    private var options: [CandidateOptionView] = []
    private var separators: [NSView] = []
    private let previousButton = CandidateNavigationButton(symbol: "‹")
    private let nextButton = CandidateNavigationButton(symbol: "›")
    private var fonts: CandidatePanelFonts?
    private var lastAppliedTheme: ImeTheme?
    private var chromeInset: CGFloat = 0
    private struct PreeditSnapshot: Equatable {
        let text: String
        let caretRange: NSRange?
        let fontStyle: ImeTheme.Font
        let foreground: ThemeColor
        let caretColor: ThemeColor
    }
    private var lastPreeditSnapshot: PreeditSnapshot?
    private struct ScreenGeometry {
        let frame: NSRect
        let visibleFrame: NSRect
        let backingScaleFactor: CGFloat
    }
    private var cachedScreens: [ScreenGeometry] = []
    private var screenParamsObserver: NSObjectProtocol?
    private var isSoftHidden = false
    private var softHideWorkItem: DispatchWorkItem?
    private var shrinkWorkItem: DispatchWorkItem?
    private var pendingLogicalWindowFrame: NSRect?
    private var pendingLogicalChromeFrame: NSRect = .zero
    private var pendingLogicalCloudFrame: NSRect = .zero
    private var pendingShadowScale: CGFloat = 1
    private var pendingShowNative = false
    private var pendingShowsCloud = false
    private var pendingNativeCornerRadius: CGFloat = 0
    private var pendingCloudCornerRadius: CGFloat = 0

    var isShowingCandidates: Bool {
        isVisible && !isSoftHidden
    }

    deinit {
        softHideWorkItem?.cancel()
        shrinkWorkItem?.cancel()
        if let observer = screenParamsObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: - Init

    override init(contentRect: NSRect, styleMask style: NSWindow.StyleMask,
                  backing backingStoreType: NSWindow.BackingStoreType, defer flag: Bool) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 400, height: 36),
                   styleMask: [.nonactivatingPanel, .borderless],
                   backing: .buffered, defer: false)
        configure()
    }

    convenience init() {
        self.init(contentRect: .zero, styleMask: [], backing: .buffered, defer: false)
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
        preeditField.auditLabel = "preedit"
        preeditField.auditBoxView = panelContent
        preeditField.auditCheckCentered = false

        rootView.addSubview(containerView)
        cloudCard.wantsLayer = true
        cloudCard.isHidden = true
        cloudBackdrop.attach(to: cloudCard, content: cloudContent)
        cloudContent.addSubview(cloudSparkle)
        cloudHistory.isHidden = true
        cloudContent.addSubview(cloudHistory)
        cloudTabHint.auditLabel = "cloudTab"
        cloudTabHint.auditBoxView = cloudTabKeycap
        cloudTabHint.auditCheckCentered = false
        cloudTabKeycap.wantsLayer = true
        cloudTabKeycap.layer?.cornerRadius = 5
        cloudTabKeycap.layer?.borderWidth = 0.5
        cloudTabKeycap.addSubview(cloudTabHint)
        cloudContent.addSubview(cloudTabKeycap)
        cloudDivider.wantsLayer = true
        cloudContent.addSubview(cloudDivider)
        rootView.addSubview(cloudCard)
        panelContent.addSubview(preeditField)
        panelContent.addSubview(candidateContent)
        previousButton.target = self
        previousButton.action = #selector(prevPage(_:))
        nextButton.target = self
        nextButton.action = #selector(nextPage(_:))
        panelContent.addSubview(previousButton)
        panelContent.addSubview(nextButton)
        contentView = rootView
        refreshCachedScreens()
        screenParamsObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshCachedScreens()
        }
    }

    private func refreshCachedScreens() {
        cachedScreens = NSScreen.screens.map {
            ScreenGeometry(
                frame: $0.frame,
                visibleFrame: $0.visibleFrame,
                backingScaleFactor: $0.backingScaleFactor
            )
        }
    }

    private func screenGeometry(containing rect: NSRect) -> ScreenGeometry? {
        if cachedScreens.isEmpty {
            refreshCachedScreens()
        }
        if rect.isUsableTextInputRect {
            let lookup = rect.textInputLookupRect
            let point = NSPoint(x: rect.minX, y: rect.minY)
            if let match = cachedScreens.first(where: { $0.frame.intersects(lookup) || $0.frame.contains(point) }) {
                return match
            }
        }
        return NSScreen.main.map {
            ScreenGeometry(
                frame: $0.frame,
                visibleFrame: $0.visibleFrame,
                backingScaleFactor: $0.backingScaleFactor
            )
        } ?? cachedScreens.first
    }

    // MARK: - Update

    /// Renders the panel model keytao-theme already built: labels, highlight and
    /// page availability are decided there, so every frontend shows the same
    /// candidate list.
    func update(model: KeyTaoPanelModel, theme: ImeTheme, windowLevel: NSWindow.Level, near cursorRect: NSRect,
                preferAboveAnchor: Bool = false) {
        var model = model
        let cloudStart = model.isPrediction ? 0 : model.cloudStart
        let cloudCandidates = cloudStart.map { start in
            model.candidates.filter { $0.index >= start }
        } ?? []
        if let cloudStart {
            model.candidates.removeAll { $0.index >= cloudStart }
        }
        let showNative = !model.isPrediction
            && (!model.candidates.isEmpty || !(model.preedit?.isEmpty ?? true))
        if containerView.isHidden != !showNative {
            containerView.isHidden = !showNative
        }
        if level != windowLevel { level = windowLevel }
        if lastAppliedTheme != theme || backdrop.refreshBackgroundImageIfNeeded(theme.panel.backgroundImage) {
            apply(theme)
            lastAppliedTheme = theme
        }
        let fonts: CandidatePanelFonts
        if let cached = self.fonts, cached.matches(theme.font) {
            fonts = cached
        } else {
            fonts = CandidatePanelFonts(theme.font)
            self.fonts = fonts
        }
        let screen = screenGeometry(containing: cursorRect)
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let screenMaxWidth = max(1, visibleFrame.width - theme.panel.screenMargin * 2 - chromeInset * 2)
        let maxWidth = min(screenMaxWidth, max(1, theme.ui.candidatePanelMaxWidth ?? 640))
        let showsCloudLoading = model.isPredictionLoading && cloudCandidates.isEmpty
        let showsCloud = !cloudCandidates.isEmpty || showsCloudLoading
        let targetCandidateAlpha: CGFloat = showNative && model.cloudFocused ? 0.65 : 1
        if candidateContent.alphaValue != targetCandidateAlpha {
            candidateContent.alphaValue = targetCandidateAlpha
        }
        let cloudSize = layoutCloud(cloudCandidates, loading: showsCloudLoading, start: cloudStart ?? 0,
                                    isPrediction: model.isPrediction,
                                    predictionSource: model.predictionSource,
                                    cloudFocused: model.cloudFocused,
                                    maxWidth: maxWidth, theme: theme)
        let cloudGap: CGFloat = showsCloud && showNative ? 4 : 0
        let maxHeight = min(theme.panel.maxHeight, max(1, visibleFrame.height - theme.panel.screenMargin * 2
                            - chromeInset * 2 - cloudSize.height - cloudGap))
        let horizontal = model.orientation == .horizontal
        let gap = theme.panel.gap
        let horizontalPadding = theme.panel.paddingLeft + theme.panel.paddingRight
        let innerWidth = max(1, maxWidth - horizontalPadding)

        var preeditSize = NSSize.zero
        let hidePreedit = model.preedit?.isEmpty ?? true
        if preeditField.isHidden != hidePreedit {
            preeditField.isHidden = hidePreedit
        }
        if let preedit = model.preedit, !preedit.isEmpty {
            let preeditSnap = PreeditSnapshot(
                text: preedit,
                caretRange: model.preeditCaretRange,
                fontStyle: fonts.fontStyle,
                foreground: theme.candidate.foreground,
                caretColor: theme.candidate.preeditCaretColor
            )
            if lastPreeditSnapshot != preeditSnap {
                lastPreeditSnapshot = preeditSnap
                if let caretRange = model.preeditCaretRange {
                    let text = NSMutableAttributedString(string: preedit, attributes: [
                        .font: fonts.preedit,
                        .foregroundColor: theme.candidate.foreground.nsColor,
                    ])
                    text.addAttribute(.foregroundColor, value: theme.candidate.preeditCaretColor.nsColor, range: caretRange)
                    preeditField.setAttributedText(text, primaryFont: fonts.preedit)
                } else {
                    preeditField.setPlainText(preedit, font: fonts.preedit, color: theme.candidate.foreground.nsColor)
                }
            }
            preeditSize = preeditField.naturalSize
            preeditSize.width = min(preeditSize.width, innerWidth)
        } else {
            lastPreeditSnapshot = nil
        }

        let hasPreedit = !(model.preedit?.isEmpty ?? true)
        let embedded = theme.ui.effectiveEmbeddedComposition || !hasPreedit
        let hideNav = theme.navigation.isHidden(horizontal: horizontal, embedded: embedded)
        let hidePrev = hideNav || !model.navigation.canGoPrevious
        let hideNext = hideNav || !model.navigation.canGoNext
        if previousButton.isHidden != hidePrev { previousButton.isHidden = hidePrev }
        if nextButton.isHidden != hideNext { nextButton.isHidden = hideNext }
        let navigation = [previousButton, nextButton].filter { !$0.isHidden }
        for button in navigation {
            button.update(theme.navigation, font: fonts.navigation)
        }
        let navigationSize = max(theme.navigation.buttonSize, fonts.navigationHeight)
        let navigationWidth = CGFloat(navigation.count) * navigationSize
        let navigationGaps = CGFloat(max(0, navigation.count - 1)) * gap
        let navigationTotalWidth = navigationWidth + navigationGaps
        let navInHeader = !horizontal && hasPreedit && !navigation.isEmpty

        while options.count < model.candidates.count {
            let option = CandidateOptionView(style: theme.candidate)
            option.target = self
            option.action = #selector(candidateClicked(_:))
            option.makeWordMenu = { [weak self] index in
                guard let self, isShowingCandidates, let context = wordActionContext?(index) else { return nil }
                return context.menu(target: self, action: #selector(openWordAction(_:)))
            }
            candidateContent.addSubview(option)
            options.append(option)
        }

        let alignsFirstRow = horizontal && theme.candidate.commentPosition == .below
            && model.candidates.contains { !($0.comment ?? "").isEmpty }
        let active = options.prefix(model.candidates.count)
        for (option, item) in zip(active, model.candidates) {
            var candidate = item
            if showsCloud {
                let number = candidate.index + 1
                candidate.label = !model.cloudFocused && (1...9).contains(number) ? String(number) : ""
            }
            option.update(candidate, style: theme.candidate, fonts: fonts,
                          usesNativeGlass: backdrop.usesNativeGlass, usesDarkGlass: backdrop.usesDarkGlass)
        }
        for option in options.dropFirst(model.candidates.count) {
            if !option.isHidden { option.isHidden = true }
        }

        var widths = active.map(\.naturalWidth)
        let separatorCount = theme.candidate.separatorVisible ? max(0, active.count - 1) : 0
        if horizontal && !active.isEmpty {
            let gaps = max(0, active.count + separatorCount + navigation.count - 1)
            let available = maxWidth - horizontalPadding - navigationWidth - CGFloat(separatorCount) - CGFloat(gaps) * gap
            if widths.reduce(0, +) > available {
                let selected = model.candidates.firstIndex(where: \.selected) ?? 0
                let natural = widths.map { Float($0) }
                let minimum = active.enumerated().map { position, option in
                    Float(option.minimumWidth(nearSelection: abs(position - selected) <= 1, font: fonts.text, ellipsisWidth: fonts.ellipsisWidth))
                }
                var fitted = Array(repeating: Float(0), count: active.count)
                if keytao_fit_candidate_widths(natural, minimum, UInt(active.count), UInt(selected), Float(available), &fitted) {
                    widths = fitted.map { CGFloat($0) }
                    for (position, option) in active.enumerated() where fitted[position] > 0 {
                        if abs(position - selected) > 1 && fitted[position] <= minimum[position] && fitted[position] < natural[position] {
                            option.collapseToEllipsis()
                        }
                    }
                }
            }
        } else {
            widths = widths.map { min($0, innerWidth) }
            if theme.candidate.verticalFullWidth == true, let maxOptionWidth = widths.max() {
                widths = Array(repeating: maxOptionWidth, count: widths.count)
            }
        }

        let visibleOptions = zip(active, widths).filter { option, width in
            let hide = width <= 0
            if option.isHidden != hide { option.isHidden = hide }
            return !hide
        }
        let visibleSeparators = theme.candidate.separatorVisible ? max(0, visibleOptions.count - 1) : 0
        while separators.count < visibleSeparators {
            let separator = NSView()
            separator.wantsLayer = true
            candidateContent.addSubview(separator)
            separators.append(separator)
        }
        let separatorColor = theme.candidate.separatorColor.cgColor
        for (index, separator) in separators.enumerated() {
            let hide = index >= visibleSeparators
            if separator.isHidden != hide { separator.isHidden = hide }
            if !hide, separator.layer?.backgroundColor != separatorColor {
                separator.layer?.backgroundColor = separatorColor
            }
        }

        let optionHeights = visibleOptions.map { $0.0.naturalHeight(alignsFirstRow: alignsFirstRow) }
        let rowHeight = optionHeights.max() ?? 0
        let separatorHeight = max(1, theme.candidate.minHeight - theme.candidate.paddingY * 2)
        let candidateNavHeight = (navigation.isEmpty || navInHeader) ? 0 : navigationSize
        let candidateNavCount = navInHeader ? 0 : (horizontal ? navigation.count : min(1, navigation.count))
        let itemCount = visibleOptions.count + visibleSeparators + candidateNavCount
        let distance = CGFloat(max(0, itemCount - 1)) * gap + CGFloat(visibleSeparators)
        let optionWidths = visibleOptions.map { $0.1 }
        let candidateSize = horizontal
            ? NSSize(width: min(innerWidth, (optionWidths.reduce(navigationWidth, +) + distance).rounded(.up)),
                     height: max(rowHeight, candidateNavHeight, visibleSeparators > 0 ? separatorHeight : 0))
            : NSSize(width: min(innerWidth, max(optionWidths.max() ?? 0, navInHeader ? 0 : navigationTotalWidth)),
                     height: optionHeights.reduce(candidateNavHeight, +) + distance)
        let hasCandidatesBelow = !model.candidates.isEmpty || (!navInHeader && !navigation.isEmpty)
        let preeditPadding = theme.panel.preeditPaddingX ?? 0
        let preeditRowHeight = max(preeditSize.height, theme.panel.preeditMinHeight ?? 0)
        let preeditRowWidth = min(innerWidth, preeditSize.width + 2 * preeditPadding)
        let headerRowHeight = hasPreedit ? (navInHeader ? max(preeditRowHeight, navigationSize) : preeditRowHeight) : 0
        let headerMinWidth = hasPreedit ? (navInHeader ? min(innerWidth, preeditRowWidth + gap + navigationTotalWidth) : preeditRowWidth) : 0
        let preeditHeight = headerRowHeight + (hasPreedit && hasCandidatesBelow ? theme.panel.preeditGap : 0)
        let naturalHeight = preeditHeight + candidateSize.height + theme.panel.paddingTop + theme.panel.paddingBottom
        let panelSize = NSSize(
            width: min(max(max(headerMinWidth, candidateSize.width) + horizontalPadding, theme.panel.minWidth), maxWidth),
            height: min(naturalHeight, maxHeight)
        )
        let wantsCloudEntrance = showsCloud && showNative && (cloudCard.isHidden || !isShowingCandidates)
        let reduceMotion = wantsCloudEntrance ? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion : false
        let animateCloud = wantsCloudEntrance && !reduceMotion
        let nativeHeight = showNative ? panelSize.height : 0
        let nativeWidth = showNative ? panelSize.width : 0
        let contentWidth = max(nativeWidth, cloudSize.width)
        let contentHeight = nativeHeight + cloudGap + cloudSize.height
        let windowSize = NSSize(width: contentWidth + chromeInset * 2,
                                height: contentHeight + chromeInset * 2)
        let anchor = cursorRect.isUsableTextInputRect
            ? cursorRect
            : NSRect(origin: NSEvent.mouseLocation, size: .zero)

        let margin = theme.panel.screenMargin
        var origin = NSPoint(
            x: anchor.minX - chromeInset - (showNative ? contentWidth - nativeWidth : 0),
            y: anchor.minY - contentHeight - margin / 2 - chromeInset
        )
        let aboveY = anchor.maxY + margin / 2 - chromeInset
        if preferAboveAnchor ? aboveY + windowSize.height <= visibleFrame.maxY - margin
            : origin.y < visibleFrame.minY + margin {
            origin.y = aboveY
        }
        origin.x = min(max(origin.x, visibleFrame.minX + margin), visibleFrame.maxX - windowSize.width - margin).rounded()
        origin.y = min(max(origin.y, visibleFrame.minY + margin), visibleFrame.maxY - windowSize.height - margin).rounded()
        let logicalWindowFrame = NSRect(
            origin: origin,
            size: NSSize(width: windowSize.width.rounded(.up), height: windowSize.height.rounded(.up))
        )
        softHideWorkItem?.cancel()
        softHideWorkItem = nil
        shrinkWorkItem?.cancel()
        shrinkWorkItem = nil

        let targetWindowFrame: NSRect
        if isVisible, frame.contains(logicalWindowFrame),
           frame.width <= visibleFrame.width, frame.height <= visibleFrame.height {
            targetWindowFrame = frame
        } else {
            let maxAvailWidth = max(windowSize.width, visibleFrame.maxX - margin - origin.x)
            let bucketWidth = min(maxAvailWidth, max(windowSize.width, (windowSize.width / 128.0).rounded(.up) * 128.0))
            var sized = NSRect(
                origin: origin,
                size: NSSize(width: bucketWidth, height: windowSize.height)
            )
            if isVisible, abs(frame.minX - origin.x) < 0.5, abs(frame.minY - origin.y) < 0.5 {
                let keepW = min(maxAvailWidth, max(sized.width, frame.width))
                let maxAvailHeight = max(windowSize.height, visibleFrame.maxY - margin - origin.y)
                let keepH = min(maxAvailHeight, max(sized.height, frame.height))
                sized.size = NSSize(width: keepW, height: keepH)
            }
            targetWindowFrame = sized
        }
        if frame != targetWindowFrame {
            setFrame(targetWindowFrame, display: false, animate: false)
        }
        let dx = logicalWindowFrame.minX - frame.minX
        let dy = logicalWindowFrame.minY - frame.minY

        let logicalChromeFrame = NSRect(x: chromeInset + contentWidth - nativeWidth, y: chromeInset,
                                        width: panelSize.width, height: panelSize.height)
        let logicalCloudFrame = NSRect(x: chromeInset + contentWidth - cloudSize.width,
                                       y: chromeInset + nativeHeight + cloudGap,
                                       width: cloudSize.width, height: cloudSize.height)
        let chromeFrame = logicalChromeFrame.offsetBy(dx: dx, dy: dy)
        let cloudFrame = logicalCloudFrame.offsetBy(dx: dx, dy: dy)
        if containerView.frame != chromeFrame {
            containerView.frame = chromeFrame
        }
        var shadowRects: [(NSRect, CGFloat)] = []
        if showNative {
            shadowRects.append((chromeFrame, theme.panel.cornerRadius))
        }
        if showsCloud {
            shadowRects.append((cloudFrame, cloudCard.layer?.cornerRadius ?? 0))
        }
        let scale = screen?.backingScaleFactor ?? backingScaleFactor
        shadowBackdrop.updateGeometry(in: frame.size, rects: shadowRects, scale: scale)

        pendingLogicalWindowFrame = logicalWindowFrame
        pendingLogicalChromeFrame = logicalChromeFrame
        pendingLogicalCloudFrame = logicalCloudFrame
        pendingShadowScale = scale
        pendingShowNative = showNative
        pendingShowsCloud = showsCloud
        pendingNativeCornerRadius = theme.panel.cornerRadius
        pendingCloudCornerRadius = cloudCard.layer?.cornerRadius ?? 0
        if frame != logicalWindowFrame {
            let work = DispatchWorkItem { [weak self] in
                self?.shrinkToLogicalFrameIfNeeded()
            }
            shrinkWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(450), execute: work)
        }
        let top = panelSize.height - theme.panel.paddingTop
        let panelInnerWidth = max(1, panelSize.width - horizontalPadding)
        let preeditWidthLimit = max(0, (navInHeader ? max(0, panelInnerWidth - navigationTotalWidth - gap) : panelInnerWidth) - 2 * preeditPadding)
        let preeditY = top - headerRowHeight
        let nextPreeditFrame = NSRect(
            x: theme.panel.paddingLeft + preeditPadding,
            y: preeditY,
            width: min(preeditSize.width, preeditWidthLimit),
            height: headerRowHeight
        )
        if preeditField.frame != nextPreeditFrame {
            preeditField.frame = nextPreeditFrame
        }
        let nextCandidateFrame = NSRect(
            x: theme.panel.paddingLeft, y: top - preeditHeight - candidateSize.height,
            width: candidateSize.width, height: candidateSize.height
        )
        if candidateContent.frame != nextCandidateFrame {
            candidateContent.frame = nextCandidateFrame
        }

        var offset: CGFloat = 0
        for (position, item) in visibleOptions.enumerated() {
            let (option, width) = item
            if position > 0 && visibleSeparators > 0 {
                let separator = separators[position - 1]
                let sepFrame = horizontal
                    ? NSRect(x: offset.rounded(), y: ((candidateSize.height - separatorHeight) / 2).rounded(), width: 1, height: separatorHeight)
                    : NSRect(x: 0, y: candidateSize.height - offset - 1, width: candidateSize.width, height: 1)
                if separator.frame != sepFrame {
                    separator.frame = sepFrame
                }
                offset += 1 + gap
            }
            let height = alignsFirstRow ? rowHeight : optionHeights[position]
            let x = offset.rounded(.down)
            let optionFrame = horizontal
                ? NSRect(x: x, y: ((candidateSize.height - height) / 2).rounded(),
                         width: (offset + width).rounded(.up) - x, height: height)
                : NSRect(x: 0, y: candidateSize.height - offset - height, width: width, height: height)
            if option.frame != optionFrame {
                option.frame = optionFrame
            }
            option.placeFields(alignsFirstRow: alignsFirstRow)
            offset += (horizontal ? width : height) + gap
        }

        var navX: CGFloat
        let navY: CGFloat
        let rightEdge: CGFloat
        if navInHeader {
            rightEdge = panelSize.width - theme.panel.paddingRight
            navX = max(theme.panel.paddingLeft, rightEdge - navigationTotalWidth)
            navY = top - headerRowHeight + ((headerRowHeight - navigationSize) / 2).rounded()
        } else {
            navX = candidateContent.frame.minX + (horizontal ? offset : 0)
            navY = candidateContent.frame.minY + (horizontal ? ((candidateSize.height - candidateNavHeight) / 2).rounded() : 0)
            rightEdge = candidateContent.frame.maxX
        }
        for button in navigation {
            let x = navX.rounded()
            let buttonFrame = NSRect(x: x, y: navY,
                                     width: max(0, min(rightEdge, (navX + navigationSize).rounded()) - x),
                                     height: navigationSize)
            if button.frame != buttonFrame {
                button.frame = buttonFrame
            }
            button.placeLabel()
            navX += navigationSize + gap
        }

        let hideShadow = (!showNative && !showsCloud) || !theme.panel.shadow
        if shadowBackdrop.isHidden != hideShadow {
            shadowBackdrop.isHidden = hideShadow
        }
        if cloudCard.isHidden != !showsCloud {
            cloudCard.isHidden = !showsCloud
        }
        if cloudCard.frame != cloudFrame {
            cloudCard.frame = cloudFrame
        }
        if animateCloud {
            let slide = CABasicAnimation(keyPath: "transform.translation.y")
            slide.fromValue = -12
            slide.toValue = 0
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            let entrance = CAAnimationGroup()
            entrance.animations = [slide, fade]
            entrance.duration = 0.18
            entrance.timingFunction = CAMediaTimingFunction(name: .easeOut)
            cloudCard.layer?.add(entrance, forKey: "cloudEntrance")
        } else if !showsCloud || reduceMotion {
            cloudCard.layer?.removeAnimation(forKey: "cloudEntrance")
        }

        // The text client stays active while IMKit presents this nonactivating panel.
        // If the input method was launched hidden (e.g. `open -j`), AppKit/WindowServer
        // suppresses ordering nonactivating panels until the accessory app is unhidden.
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        if isSoftHidden {
            isSoftHidden = false
            ignoresMouseEvents = false
            alphaValue = 1
        }
        orderFrontRegardless()
    }

    /// Hide visually between rapid words without tearing down the WindowServer
    /// backing store immediately; actually closes the window after a short pause.
    func hideBetweenWords() {
        cloudSparkle.stopAnimating()
        shrinkWorkItem?.cancel()
        shrinkWorkItem = nil
        guard isVisible else { return }
        if !isSoftHidden {
            isSoftHidden = true
            ignoresMouseEvents = true
            alphaValue = 0
        }
        softHideWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.orderOut(nil)
        }
        softHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(450), execute: work)
    }

    private func shrinkToLogicalFrameIfNeeded() {
        shrinkWorkItem = nil
        guard isShowingCandidates, let logical = pendingLogicalWindowFrame, frame != logical else { return }
        setFrame(logical, display: false, animate: false)
        if containerView.frame != pendingLogicalChromeFrame {
            containerView.frame = pendingLogicalChromeFrame
        }
        if cloudCard.frame != pendingLogicalCloudFrame {
            cloudCard.frame = pendingLogicalCloudFrame
        }
        var shadowRects: [(NSRect, CGFloat)] = []
        if pendingShowNative {
            shadowRects.append((pendingLogicalChromeFrame, pendingNativeCornerRadius))
        }
        if pendingShowsCloud {
            shadowRects.append((pendingLogicalCloudFrame, pendingCloudCornerRadius))
        }
        shadowBackdrop.updateGeometry(in: logical.size, rects: shadowRects, scale: pendingShadowScale)
    }

    override func orderOut(_ sender: Any?) {
        softHideWorkItem?.cancel()
        softHideWorkItem = nil
        shrinkWorkItem?.cancel()
        shrinkWorkItem = nil
        isSoftHidden = false
        ignoresMouseEvents = false
        alphaValue = 1
        cloudSparkle.stopAnimating()
        super.orderOut(sender)
    }

    private func layoutCloud(_ candidates: [KeyTaoPanelCandidate], loading: Bool, start: Int,
                             isPrediction: Bool, predictionSource: String?, cloudFocused: Bool,
                             maxWidth: CGFloat, theme: ImeTheme) -> NSSize {
        currentCloudCandidates = candidates
        currentCloudAllowsForget = isPrediction && (predictionSource == "habit" || predictionSource == "mixed")
        guard !candidates.isEmpty || loading else {
            cloudSparkle.stopAnimating()
            cloudHistory.isHidden = true
            return .zero
        }
        let ink = theme.candidate.foreground

        var font = theme.font
        font.size *= 0.84
        font.labelSize *= 0.85
        let fonts = CandidatePanelFonts(font)
        let iconWidth: CGFloat = max(16, min(font.size + 2, 24))
        let foreground = ink.nsColor
        let aiColor = VoiceBarLayoutEngine.panelAccentColor(theme: theme).nsColor
        cloudDivider.layer?.backgroundColor = foreground.withAlphaComponent(0.14).cgColor

        if candidates.isEmpty {
            for option in cloudOptions {
                option.isHidden = true
            }
            cloudTabKeycap.isHidden = true
            cloudDivider.isHidden = true
            cloudHistory.isHidden = true
            cloudSparkle.isHidden = false
            let rowHeight = ceil(max(iconWidth + 4, 24))
            let width = min(min(maxWidth, CloudCardLayout.maximumWidth), ceil(rowHeight + CloudCardLayout.padX * 2))
            let height = rowHeight + CloudCardLayout.padY * 2
            let radius = height / 2
            styleCloudCard(theme: theme, radius: radius)
            cloudSparkle.frame = NSRect(x: (width - iconWidth) / 2, y: (height - iconWidth) / 2,
                                        width: iconWidth, height: iconWidth)
            cloudSparkle.update(color: aiColor, loading: true)
            return NSSize(width: width, height: height)
        }

        let isHabitCard = isPrediction && predictionSource == "habit"
        let unfocusedHabit = isHabitCard && !cloudFocused
        let focused = isHabitCard ? cloudFocused : (isPrediction || cloudFocused)
        let softFirstColors = unfocusedHabit ? VoiceBarLayoutEngine.habitFirstOptionColors(theme: theme) : nil

        cloudDivider.isHidden = false
        var style = theme.candidate
        style.minHeight = max(24, style.minHeight * 0.78)
        style.paddingX = 8
        style.paddingY = 3
        while cloudOptions.count < candidates.count {
            let option = CandidateOptionView(style: style)
            option.target = self
            option.action = #selector(candidateClicked(_:))
            option.makeWordMenu = { [weak self] index in
                guard let self, isShowingCandidates, currentCloudAllowsForget,
                      let row = currentCloudCandidates.first(where: { $0.index == index }) else {
                    return nil
                }
                onMarkPredictionInUse?()
                let menu = NSMenu()
                let item = menu.addItem(withTitle: "忘记", action: #selector(forgetHabitAction(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = row.text
                return menu
            }
            cloudContent.addSubview(option)
            cloudOptions.append(option)
        }
        for (index, option) in cloudOptions.enumerated() {
            option.isHidden = index >= candidates.count
            guard !option.isHidden else { continue }
            var candidate = candidates[index]
            if unfocusedHabit {
                candidate.label = ""
                candidate.selected = false
            } else {
                let number = (focused ? candidate.index - start : candidate.index) + 1
                candidate.label = (1...9).contains(number) ? String(number) : ""
                candidate.selected = focused && candidate.selected
            }
            let softHighlight = (index == 0) ? softFirstColors : nil
            option.update(candidate, style: style, fonts: fonts,
                          usesNativeGlass: cloudBackdrop.usesNativeGlass, usesDarkGlass: cloudBackdrop.usesDarkGlass,
                          softBackground: softHighlight?.background,
                          softForeground: softHighlight?.foreground,
                          compactUnlabeled: unfocusedHabit)
        }

        let active = cloudOptions.prefix(candidates.count)
        cloudTabHint.setPlainText(
            "Tab",
            font: .systemFont(ofSize: max(9, font.labelSize)),
            color: aiColor,
            alignment: .center
        )
        cloudTabKeycap.layer?.backgroundColor = foreground.withAlphaComponent(0.08).cgColor
        cloudTabKeycap.layer?.borderColor = foreground.withAlphaComponent(0.18).cgColor
        let hintSize = cloudTabHint.naturalSize
        let hintWidth = ceil(hintSize.width) + 10
        let hintHeight = ceil(hintSize.height) + 4
        let innerWidth = min(maxWidth, CloudCardLayout.maximumWidth) - 2 * CloudCardLayout.padX
        for (index, option) in active.enumerated() where candidates[index].replace != nil {
            option.wrapCorrection(to: innerWidth)
        }
        let rowHeight = ceil(max(iconWidth, hintHeight,
                                 active.map { $0.naturalHeight(alignsFirstRow: false) }.max() ?? 0))
        let layout = CloudCardLayout(widths: active.map(\.naturalWidth), maxWidth: maxWidth,
                                     iconWidth: iconWidth, tabWidth: hintWidth,
                                     rowHeight: rowHeight)
        let radius = min(theme.panel.cornerRadius, layout.rowCount == 1 ? layout.size.height / 2 : 14)
        styleCloudCard(theme: theme, radius: radius)
        let chipRadius = max(5, min(style.cornerRadius, radius - CloudCardLayout.padY))
        let rowY = layout.topRowY
        let iconFrame = NSRect(x: CloudCardLayout.padX, y: rowY + (rowHeight - iconWidth) / 2,
                               width: iconWidth, height: iconWidth)
        if isHabitCard {
            cloudSparkle.stopAnimating()
            cloudSparkle.isHidden = true
            cloudHistory.isHidden = false
            cloudHistory.frame = iconFrame
            cloudHistory.update(color: aiColor)
        } else {
            cloudHistory.isHidden = true
            cloudSparkle.isHidden = false
            cloudSparkle.frame = iconFrame
            cloudSparkle.update(color: aiColor, loading: loading)
        }
        cloudTabKeycap.isHidden = layout.tabOrigin == nil
        if let origin = layout.tabOrigin {
            cloudTabKeycap.frame = NSRect(x: origin.x, y: origin.y + (rowHeight - hintHeight) / 2,
                                          width: hintWidth, height: hintHeight)
        }
        cloudTabHint.frame = NSRect(x: 0, y: 0, width: hintWidth, height: hintHeight)
        let dividerHeight = (rowHeight * 0.52).rounded()
        cloudDivider.frame = NSRect(x: layout.dividerX, y: rowY + (rowHeight - dividerHeight) / 2,
                                     width: 1, height: dividerHeight)
        for (option, frame) in zip(active, layout.frames) {
            option.frame = frame
            option.applyCloudAppearance(cornerRadius: chipRadius, usesNativeGlass: cloudBackdrop.usesNativeGlass,
                                        usesDarkGlass: cloudBackdrop.usesDarkGlass)
            option.placeFields(alignsFirstRow: false)
        }
        return layout.size
    }

    private func styleCloudCard(theme: ImeTheme, radius: CGFloat) {
        let ink = theme.candidate.foreground
        let needsDarkGlass = GlassBackdropPolicy.requiresDarkGlass(
            isLiquidMaterial: theme.panel.material == .liquid,
            isLightScheme: theme.ui.effectiveColorScheme == .light,
            foregroundRed: ink.red,
            foregroundGreen: ink.green,
            foregroundBlue: ink.blue
        )
        cloudBackdrop.apply(theme.panel.backgroundImage, fill: theme.panel.background,
                            material: theme.panel.material, radius: radius,
                            scheme: needsDarkGlass ? .dark : theme.ui.effectiveColorScheme,
                            showsGlassRim: theme.panel.borderWidth == 0, strongGlassTint: needsDarkGlass)
        cloudBackdrop.finish(ThemeGradient(theme.panel.backgroundGradient, theme.panel.backgroundGradientAngle),
                             highlight: theme.panel.highlightColor, radius: radius, borderWidth: theme.panel.borderWidth)
        cloudCard.layer?.cornerRadius = radius
        cloudCard.layer?.masksToBounds = !cloudBackdrop.usesNativeGlass
        cloudCard.layer?.borderColor = theme.panel.borderColor.cgColor
        cloudCard.layer?.borderWidth = theme.panel.borderWidth
    }

    private func apply(_ theme: ImeTheme) {
        let ink = theme.candidate.foreground
        let needsDarkGlass = GlassBackdropPolicy.requiresDarkGlass(
            isLiquidMaterial: theme.panel.material == .liquid,
            isLightScheme: theme.ui.effectiveColorScheme == .light,
            foregroundRed: ink.red,
            foregroundGreen: ink.green,
            foregroundBlue: ink.blue
        )
        backdrop.apply(theme.panel.backgroundImage, fill: theme.panel.background, material: theme.panel.material,
                       radius: theme.panel.cornerRadius, scheme: needsDarkGlass ? .dark : theme.ui.effectiveColorScheme,
                       showsGlassRim: theme.panel.borderWidth == 0, strongGlassTint: needsDarkGlass)
        backdrop.finish(ThemeGradient(theme.panel.backgroundGradient, theme.panel.backgroundGradientAngle),
                        highlight: theme.panel.highlightColor, radius: theme.panel.cornerRadius, borderWidth: theme.panel.borderWidth)
        let shadow = theme.panel.shadowStyle
        let glassScheme = backdrop.nativeGlassScheme
        chromeInset = theme.panel.shadow
            ? max(shadow?.margin ?? 0, glassScheme == nil ? 0 : GlassBackdropPolicy.liquidShadowInset)
            : 0
        shadowBackdrop.configure(style: shadow, enabled: theme.panel.shadow, liquidGlassScheme: glassScheme)
        containerView.layer?.masksToBounds = !backdrop.usesNativeGlass
        containerView.layer?.cornerRadius = theme.panel.cornerRadius
        containerView.layer?.borderColor = theme.panel.borderColor.cgColor
        containerView.layer?.borderWidth = theme.panel.borderWidth
    }

    // MARK: - Actions

    @objc private func openWordAction(_ sender: NSMenuItem) {
        (sender.representedObject as? CandidateWordContext)?.open()
    }

    @objc private func forgetHabitAction(_ sender: NSMenuItem) {
        guard isShowingCandidates, let text = sender.representedObject as? String, !text.isEmpty else { return }
        onForgetHabit?(text)
    }

    @objc private func candidateClicked(_ sender: NSControl) {
        guard isShowingCandidates, !sender.isHidden, sender.window === self,
              sender.isDescendant(of: candidateContent)
                || (!cloudCard.isHidden && sender.isDescendant(of: cloudContent)) else { return }
        onSelect?(sender.tag)
    }

    @objc private func prevPage(_ sender: NSControl) {
        guard isShowingCandidates, !sender.isHidden, sender.window === self, sender.isDescendant(of: candidateContent) else { return }
        onPageChange?(true)
    }
    @objc private func nextPage(_ sender: NSControl) {
        guard isShowingCandidates, !sender.isHidden, sender.window === self, sender.isDescendant(of: candidateContent) else { return }
        onPageChange?(false)
    }
}

private struct CandidatePanelFonts {
    private let style: ImeTheme.Font
    var fontStyle: ImeTheme.Font { style }
    let preedit: NSFont
    let label: NSFont
    let text: NSFont
    let comment: NSFont
    let correctionContext: NSFont
    let correctionWrong: NSFont
    let correctionFixed: NSFont
    let correctionArrow: NSFont
    let navigation: NSFont
    let navigationHeight: CGFloat
    let ellipsisWidth: CGFloat

    private static func lighterWeight(than weight: ThemeFontWeight) -> ThemeFontWeight {
        switch weight {
        case .black, .heavy, .bold:
            return .regular
        case .semiBold, .medium, .regular:
            return .light
        case .light, .thin, .ultraLight:
            return .thin
        }
    }

    private static func emphasizedWeight(for weight: ThemeFontWeight) -> ThemeFontWeight {
        switch weight {
        case .ultraLight, .thin, .light, .regular, .medium:
            return .semiBold
        case .semiBold, .bold, .heavy, .black:
            return weight
        }
    }

    init(_ style: ImeTheme.Font) {
        self.style = style
        preedit = .keytaoThemeFont(family: style.effectiveFamily, file: style.effectiveFile, index: style.effectiveIndex, size: style.preeditSize, weight: style.weight)
        label = .keytaoThemeFont(family: style.effectiveFamily, file: style.effectiveFile, index: style.effectiveIndex, size: style.labelSize, weight: style.weight)
        text = .keytaoThemeFont(family: style.effectiveFamily, file: style.effectiveFile, index: style.effectiveIndex, size: style.size, weight: style.weight)
        comment = .keytaoThemeFont(family: style.effectiveFamily, file: style.effectiveFile, index: style.effectiveIndex, size: style.commentSize, weight: style.weight)
        let lightWeight = Self.lighterWeight(than: style.weight)
        let boldWeight = Self.emphasizedWeight(for: style.weight)
        correctionContext = .keytaoThemeFont(family: style.effectiveFamily, file: style.effectiveFile, index: style.effectiveIndex, size: max(11, style.size - 2), weight: lightWeight)
        correctionWrong = .keytaoThemeFont(family: style.effectiveFamily, file: style.effectiveFile, index: style.effectiveIndex, size: max(11, style.size - 1.5), weight: lightWeight)
        correctionFixed = .keytaoThemeFont(family: style.effectiveFamily, file: style.effectiveFile, index: style.effectiveIndex, size: style.size, weight: boldWeight)
        correctionArrow = .keytaoThemeFont(family: style.effectiveFamily, file: style.effectiveFile, index: style.effectiveIndex, size: max(10, style.size - 3), weight: .regular)
        navigation = .keytaoThemeFont(family: style.effectiveFamily, file: style.effectiveFile, index: style.effectiveIndex, size: style.size * 1.3)
        navigationHeight = ThemeFontInkMetrics.metrics(for: navigation).lineHeight
        ellipsisWidth = ("…" as NSString).size(withAttributes: [.font: text]).width
    }

    func matches(_ other: ImeTheme.Font) -> Bool {
        style.effectiveFamily == other.effectiveFamily
            && style.effectiveFile == other.effectiveFile
            && style.effectiveIndex == other.effectiveIndex
            && style.weight == other.weight
            && style.size == other.size && style.labelSize == other.labelSize
            && style.commentSize == other.commentSize && style.preeditSize == other.preeditSize
    }
}

private final class CandidateOptionView: NSControl {
    var makeWordMenu: ((Int) -> NSMenu?)?
    private let labelField = ThemeInkTextView()
    private let textField = ThemeInkTextView()
    private let commentField = ThemeInkTextView()
    private var style: ImeTheme.CandidateOption
    private var isSelectedOption = false
    private var revision: UInt = 0
    private var labelString = ""
    private var candidateText = ""
    private var commentString = ""
    private var currentFonts: CandidatePanelFonts?
    private var labelSize = NSSize.zero
    private var textSize = NSSize.zero
    private var commentSize = NSSize.zero
    private var stacksComment = false
    private var usesNativeGlass = false
    private var usesDarkGlass = true
    private var softBackground: ThemeColor? = nil
    private var softForeground: ThemeColor? = nil
    private var compactUnlabeled = false
    private struct AppliedSnapshot: Equatable {
        let label: String
        let text: String
        let comment: String
        let selected: Bool
        let hovered: Bool
        let pressed: Bool
        let replacedText: String?
        let replaceTail: String?
        let wrapWidth: CGFloat?
        let style: ImeTheme.CandidateOption
        let fontStyle: ImeTheme.Font?
        let usesNativeGlass: Bool
        let usesDarkGlass: Bool
        let softBackground: ThemeColor?
        let softForeground: ThemeColor?
        let compactUnlabeled: Bool
    }
    private var lastAppliedSnapshot: AppliedSnapshot?
    private let glassRim = PanelBackdrop.GlassRimView()
    private var hovered = false {
        didSet { applyState() }
    }
    private var pressed = false {
        didSet { applyState() }
    }

    init(style: ImeTheme.CandidateOption) {
        self.style = style
        super.init(frame: .zero)
        wantsLayer = true
        glassRim.frame = bounds
        glassRim.autoresizingMask = [.width, .height]
        glassRim.layerContentsRedrawPolicy = .duringViewResize
        glassRim.isHidden = true
        addSubview(glassRim)
        labelField.auditLabel = "label"
        textField.auditLabel = "text"
        commentField.auditLabel = "comment"
        for field in [labelField, textField, commentField] {
            field.auditBoxView = self
            addSubview(field)
        }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) {
        return nil
    }

    func update(_ candidate: KeyTaoPanelCandidate, style: ImeTheme.CandidateOption, fonts: CandidatePanelFonts,
                usesNativeGlass: Bool, usesDarkGlass: Bool,
                softBackground: ThemeColor? = nil, softForeground: ThemeColor? = nil,
                compactUnlabeled: Bool = false) {
        revision &+= 1
        tag = candidate.index
        self.style = style
        self.usesNativeGlass = usesNativeGlass
        self.usesDarkGlass = usesDarkGlass
        self.softBackground = softBackground
        self.softForeground = softForeground
        self.compactUnlabeled = compactUnlabeled
        self.currentFonts = fonts
        isSelectedOption = candidate.selected
        labelString = candidate.label
        candidateText = candidate.text
        correctionTextWidth = nil
        replacedText = candidate.replace
        correctedText = candidate.text
        correctionReplaceTail = candidate.replaceTail
        correctionFonts = fonts
        commentString = candidate.comment ?? ""
        commentField.isHidden = commentString.isEmpty
        stacksComment = style.commentPosition == .below && !commentString.isEmpty
        applyState()
    }

    private var replacedText: String?
    private var correctedText = ""
    private var correctionReplaceTail: String?
    private var correctionFonts: CandidatePanelFonts?
    private var correctionTextWidth: CGFloat?

    func wrapCorrection(to optionWidth: CGFloat) {
        guard replacedText != nil, naturalWidth > optionWidth else { return }
        let width = max(1, optionWidth - labelSize.width - style.inlineGap - style.paddingX * 2)
        correctionTextWidth = width
        applyState()
    }

    func applyCloudAppearance(cornerRadius: CGFloat, usesNativeGlass: Bool, usesDarkGlass: Bool) {
        let changed = style.cornerRadius != cornerRadius
            || self.usesNativeGlass != usesNativeGlass
            || self.usesDarkGlass != usesDarkGlass
        style.cornerRadius = cornerRadius
        self.usesNativeGlass = usesNativeGlass
        self.usesDarkGlass = usesDarkGlass
        guard changed else { return }
        applyChromeOnly()
    }

    private var labelSlotWidth: CGFloat {
        (compactUnlabeled && labelString.isEmpty) ? 0 : (labelSize.width + style.inlineGap)
    }

    var naturalWidth: CGFloat {
        let gap = style.inlineGap
        let commentWidth = commentField.isHidden ? 0 : commentSize.width + gap
        let wordWidth = stacksComment ? max(textSize.width, commentSize.width) : textSize.width + commentWidth
        return labelSlotWidth + wordWidth + style.paddingX * 2
    }

    private func combinedInkEnvelope(includeComment: Bool) -> (minY: CGFloat, maxY: CGFloat) {
        var minY = textField.inkMetrics.inkMinY
        var maxY = textField.inkMetrics.inkMaxY
        if !labelString.isEmpty {
            minY = min(minY, labelField.inkMetrics.inkMinY)
            maxY = max(maxY, labelField.inkMetrics.inkMaxY)
        }
        if includeComment && !commentField.isHidden {
            minY = min(minY, commentField.inkMetrics.inkMinY)
            maxY = max(maxY, commentField.inkMetrics.inkMaxY)
        }
        return (minY, maxY)
    }

    private func singleRowHeight(includeComment: Bool) -> CGFloat {
        let env = combinedInkEnvelope(includeComment: includeComment)
        let pad = max(1.5, textField.font.pointSize * 0.08)
        let fromEnvelope = ceil(env.maxY - env.minY + pad)
        let fromFields = max(
            labelString.isEmpty ? 0 : labelSize.height,
            textSize.height,
            (includeComment && !commentField.isHidden) ? commentSize.height : 0
        )
        return max(fromEnvelope, fromFields)
    }

    func naturalHeight(alignsFirstRow: Bool) -> CGFloat {
        let height: CGFloat
        if stacksComment {
            let row1 = singleRowHeight(includeComment: false)
            height = row1 + style.inlineGap * 0.5 + commentSize.height
        } else if alignsFirstRow {
            height = singleRowHeight(includeComment: true)
        } else {
            height = singleRowHeight(includeComment: true)
        }
        return max(style.minHeight, height + style.paddingY * 2)
    }

    func minimumWidth(nearSelection: Bool, font: NSFont, ellipsisWidth: CGFloat) -> CGFloat {
        let width: CGFloat
        if nearSelection {
            let prefix = String(candidateText.prefix(1))
            width = ((prefix + "…") as NSString).size(withAttributes: [.font: font]).width
        } else {
            width = ellipsisWidth
        }
        return ceil(labelSize.width + style.inlineGap + width + style.paddingX * 2)
    }

    func collapseToEllipsis() {
        candidateText = "…"
        commentString = ""
        commentField.isHidden = true
        stacksComment = false
        applyState()
    }

    func placeFields(alignsFirstRow: Bool) {
        let padding = style.paddingX
        let gap = style.inlineGap
        let contentWidth = max(0, bounds.width - padding * 2)
        let omitLabelSlot = compactUnlabeled && labelString.isEmpty
        let labelWidth = omitLabelSlot ? 0 : min(labelSize.width, max(0, contentWidth - gap))
        let wordX = omitLabelSlot ? padding : (padding + labelWidth + gap)
        let wordWidth = omitLabelSlot ? contentWidth : max(0, contentWidth - labelWidth - gap)
        let textWidth: CGFloat
        let commentWidth: CGFloat
        if stacksComment {
            textWidth = min(textSize.width, wordWidth)
            commentWidth = min(commentSize.width, wordWidth)
        } else if commentField.isHidden {
            textWidth = wordWidth
            commentWidth = 0
        } else {
            textWidth = min(textSize.width, max(0, wordWidth - gap))
            commentWidth = max(0, wordWidth - textWidth - gap)
        }

        labelField.auditCheckCentered = false
        commentField.auditCheckCentered = false

        if stacksComment || alignsFirstRow {
            textField.auditCheckCentered = false
            let row1H = singleRowHeight(includeComment: !stacksComment)
            let totalH = stacksComment ? (row1H + gap * 0.5 + commentSize.height) : row1H
            let row1Top: CGFloat
            if alignsFirstRow {
                row1Top = bounds.height - style.paddingY
            } else {
                row1Top = bounds.height - max(style.paddingY, ((bounds.height - totalH) * 0.5).rounded())
            }
            let row1OriginY = max(0, row1Top - row1H)
            let env1 = combinedInkEnvelope(includeComment: !stacksComment)
            var row1Base = textField.inkMetrics.centeredBaselineY(inHeight: row1H)
            if -env1.minY <= row1H - env1.maxY {
                row1Base = min(max(row1Base, (-env1.minY).rounded(.up)), (row1H - env1.maxY).rounded(.down))
            }

            let labelFrame = NSRect(x: padding, y: row1OriginY, width: labelWidth, height: row1H)
            if labelField.frame != labelFrame { labelField.frame = labelFrame }
            labelField.customBaselineY = row1Base
            let textFrame = NSRect(x: wordX, y: row1OriginY, width: textWidth, height: row1H)
            if textField.frame != textFrame { textField.frame = textFrame }
            textField.customBaselineY = textField.isMultiLine ? nil : row1Base

            if !commentField.isHidden {
                if stacksComment {
                    let commentH = commentSize.height
                    let commentOriginY = max(0, row1OriginY - gap * 0.5 - commentH)
                    let commentFrame = NSRect(x: wordX, y: commentOriginY, width: commentWidth, height: commentH)
                    if commentField.frame != commentFrame { commentField.frame = commentFrame }
                    commentField.customBaselineY = nil
                } else {
                    let commentFrame = NSRect(x: wordX + textWidth + gap, y: row1OriginY, width: commentWidth, height: row1H)
                    if commentField.frame != commentFrame { commentField.frame = commentFrame }
                    commentField.customBaselineY = row1Base
                }
            }
            return
        }

        // Single-line candidate or AI card chip (centered vertically inside bounds).
        if textField.isMultiLine {
            textField.auditCheckCentered = false
            let textFrame = NSRect(x: wordX, y: 0, width: textWidth, height: bounds.height)
            if textField.frame != textFrame { textField.frame = textFrame }
            textField.customBaselineY = nil
            let firstBaseline = textField.resolvedDrawBaselineY()
            let labelFrame = NSRect(x: padding, y: 0, width: labelWidth, height: bounds.height)
            if labelField.frame != labelFrame { labelField.frame = labelFrame }
            labelField.customBaselineY = firstBaseline
            if !commentField.isHidden {
                let commentFrame = NSRect(x: wordX + textWidth + gap, y: 0, width: commentWidth, height: bounds.height)
                if commentField.frame != commentFrame { commentField.frame = commentFrame }
                commentField.customBaselineY = firstBaseline
            }
            return
        }

        textField.auditCheckCentered = candidateText.contains("国")
        let env = combinedInkEnvelope(includeComment: true)
        var baselineY = textField.inkMetrics.centeredBaselineY(inHeight: bounds.height)
        if -env.minY <= bounds.height - env.maxY {
            baselineY = min(max(baselineY, (-env.minY).rounded(.up)), (bounds.height - env.maxY).rounded(.down))
        }
        let labelFrame = NSRect(x: padding, y: 0, width: labelWidth, height: bounds.height)
        if labelField.frame != labelFrame { labelField.frame = labelFrame }
        labelField.customBaselineY = baselineY
        let textFrame = NSRect(x: wordX, y: 0, width: textWidth, height: bounds.height)
        if textField.frame != textFrame { textField.frame = textFrame }
        textField.customBaselineY = baselineY
        if !commentField.isHidden {
            let commentFrame = NSRect(x: wordX + textWidth + gap, y: 0, width: commentWidth, height: bounds.height)
            if commentField.frame != commentFrame { commentField.frame = commentFrame }
            commentField.customBaselineY = baselineY
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if let gradient = selectedGradient, let context = NSGraphicsContext.current?.cgContext {
            gradient.fill(bounds, radius: style.cornerRadius, in: context)
        }
        guard isSelectedOption, let color = style.selectedIndicatorColor, color.alpha > 0 else { return }
        let width = min(3, style.paddingX / 3, bounds.width / 3, bounds.height / 3)
        guard width > 0 else { return }
        let height = min(20, bounds.height * 0.55)
        let rect = NSRect(x: bounds.minX + width, y: bounds.midY - height / 2, width: width, height: height)
        color.nsColor.setFill()
        NSBezierPath(roundedRect: rect, xRadius: width / 2, yRadius: width / 2).fill()
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Labels are decorative; the whole row owns both primary and secondary clicks.
        super.hitTest(point) == nil ? nil : self
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard !isHidden else { return nil }
        return makeWordMenu?(tag)
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let menu = menu(for: event) else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            rightMouseDown(with: event)
            return
        }
        let pressedRevision = revision
        pressed = true
        defer { pressed = false }
        while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            pressed = bounds.contains(convert(next.locationInWindow, from: nil))
            if next.type == .leftMouseUp {
                if pressed && revision == pressedRevision { sendAction(action, to: target) }
                break
            }
        }
    }

    private var selectedGradient: ThemeGradient? {
        guard isSelectedOption, !pressed else { return nil }
        return ThemeGradient(style.selectedBackgroundGradient, style.selectedBackgroundGradientAngle)
    }

    private var drewCustomChrome = false

    private func applyChromeOnly() {
        let hasCustomChrome = selectedGradient != nil
            || (isSelectedOption && (style.selectedIndicatorColor?.alpha ?? 0) > 0)
        let background = pressed ? style.pressedBackground
            : isSelectedOption ? style.selectedBackground
            : hovered ? style.hoverBackground
            : softBackground ?? style.background
        layer?.backgroundColor = selectedGradient == nil ? background.cgColor : nil
        layer?.cornerRadius = style.cornerRadius
        let showsGlassRim = usesNativeGlass && isSelectedOption
        glassRim.isHidden = !showsGlassRim
        if glassRim.radius != style.cornerRadius { glassRim.radius = style.cornerRadius }
        glassRim.appearanceStyle = usesDarkGlass ? .darkSelectedPill : .lightSelectedPill
        layer?.borderWidth = showsGlassRim ? 0 : style.borderWidth
        layer?.borderColor = (isSelectedOption ? style.selectedBorderColor : style.borderColor).cgColor
        if let prev = lastAppliedSnapshot {
            lastAppliedSnapshot = AppliedSnapshot(
                label: prev.label,
                text: prev.text,
                comment: prev.comment,
                selected: prev.selected,
                hovered: prev.hovered,
                pressed: prev.pressed,
                replacedText: prev.replacedText,
                replaceTail: prev.replaceTail,
                wrapWidth: prev.wrapWidth,
                style: style,
                fontStyle: prev.fontStyle,
                usesNativeGlass: usesNativeGlass,
                usesDarkGlass: usesDarkGlass,
                softBackground: prev.softBackground,
                softForeground: prev.softForeground,
                compactUnlabeled: prev.compactUnlabeled
            )
        }
        if hasCustomChrome || drewCustomChrome {
            drewCustomChrome = hasCustomChrome
            needsDisplay = true
        }
    }

    private func applyState() {
        let snapshot = AppliedSnapshot(
            label: labelString,
            text: candidateText,
            comment: commentString,
            selected: isSelectedOption,
            hovered: hovered,
            pressed: pressed,
            replacedText: replacedText,
            replaceTail: correctionReplaceTail,
            wrapWidth: correctionTextWidth,
            style: style,
            fontStyle: currentFonts?.fontStyle,
            usesNativeGlass: usesNativeGlass,
            usesDarkGlass: usesDarkGlass,
            softBackground: softBackground,
            softForeground: softForeground,
            compactUnlabeled: compactUnlabeled
        )
        if lastAppliedSnapshot == snapshot {
            return
        }
        let chromeChanged = lastAppliedSnapshot.map { prev in
            prev.selected != snapshot.selected
                || prev.hovered != snapshot.hovered
                || prev.pressed != snapshot.pressed
                || prev.style != snapshot.style
                || prev.usesNativeGlass != snapshot.usesNativeGlass
                || prev.usesDarkGlass != snapshot.usesDarkGlass
                || prev.softBackground != snapshot.softBackground
        } ?? true
        lastAppliedSnapshot = snapshot

        let hasCustomChrome = selectedGradient != nil
            || (isSelectedOption && (style.selectedIndicatorColor?.alpha ?? 0) > 0)
        let background = pressed ? style.pressedBackground
            : isSelectedOption ? style.selectedBackground
            : hovered ? style.hoverBackground
            : softBackground ?? style.background
        if chromeChanged {
            layer?.backgroundColor = selectedGradient == nil ? background.cgColor : nil
            layer?.cornerRadius = style.cornerRadius
            let showsGlassRim = usesNativeGlass && isSelectedOption
            glassRim.isHidden = !showsGlassRim
            if glassRim.radius != style.cornerRadius { glassRim.radius = style.cornerRadius }
            glassRim.appearanceStyle = usesDarkGlass ? .darkSelectedPill : .lightSelectedPill
            layer?.borderWidth = showsGlassRim ? 0 : style.borderWidth
            layer?.borderColor = (isSelectedOption ? style.selectedBorderColor : style.borderColor).cgColor
        }
        let labelColor = (isSelectedOption ? style.selectedLabelColor : style.labelColor).nsColor
        let foreground = (pressed ? style.pressedForeground
            : isSelectedOption ? style.selectedForeground
            : softForeground ?? style.foreground).nsColor
        let commentColor = (isSelectedOption ? style.selectedCommentColor : style.commentColor).nsColor
        if let fonts = currentFonts {
            labelField.setPlainText(labelString, font: fonts.label, color: labelColor)
            labelSize = labelField.naturalSize
            if !commentField.isHidden {
                commentField.setPlainText(commentString, font: fonts.comment, color: commentColor)
                commentSize = commentField.naturalSize
            } else {
                commentSize = .zero
            }
            if let replacedText {
                let pieces = InlineCorrection.displayPieces(
                    replace: replacedText,
                    text: correctedText,
                    replaceTail: correctionReplaceTail
                )
                let diff = NSMutableAttributedString()
                let contextFont = correctionFonts?.correctionContext ?? fonts.text
                let wrongFont = correctionFonts?.correctionWrong ?? fonts.text
                let fixedFont = correctionFonts?.correctionFixed ?? fonts.text
                let arrowFont = correctionFonts?.correctionArrow ?? fonts.text
                let contextAttributes: [NSAttributedString.Key: Any] = [
                    .font: contextFont,
                    .foregroundColor: foreground.withAlphaComponent(0.62),
                    .baselineOffset: 0.5,
                ]
                let wrongAttributes: [NSAttributedString.Key: Any] = [
                    .font: wrongFont,
                    .foregroundColor: foreground.withAlphaComponent(0.55),
                    .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                    .strikethroughColor: NSColor.systemRed.withAlphaComponent(0.88),
                    .baselineOffset: 0.3,
                ]
                let arrowAttributes: [NSAttributedString.Key: Any] = [
                    .font: arrowFont,
                    .foregroundColor: foreground.withAlphaComponent(0.48),
                    .baselineOffset: 0.8,
                ]
                let fixedAttributes: [NSAttributedString.Key: Any] = [
                    .font: fixedFont,
                    .foregroundColor: foreground,
                ]
                for piece in pieces {
                    switch piece {
                    case let .context(text):
                        diff.append(NSAttributedString(string: text, attributes: contextAttributes))
                    case let .change(wrong, fixed, isWholeWord):
                        if !wrong.isEmpty {
                            diff.append(NSAttributedString(string: wrong, attributes: wrongAttributes))
                        }
                        if !wrong.isEmpty && !fixed.isEmpty {
                            let arrow = isWholeWord ? " → " : "\u{200A}→\u{200A}"
                            diff.append(NSAttributedString(string: arrow, attributes: arrowAttributes))
                        }
                        if !fixed.isEmpty {
                            diff.append(NSAttributedString(string: fixed, attributes: fixedAttributes))
                        }
                    }
                }
                textField.setAttributedText(diff, primaryFont: fonts.text, wrapWidth: correctionTextWidth)
                textSize = textField.naturalSize
                if let width = correctionTextWidth {
                    textSize.width = width
                }
            } else {
                textField.setPlainText(candidateText, font: fonts.text, color: foreground)
                textSize = textField.naturalSize
            }
        }
        if chromeChanged && (hasCustomChrome || drewCustomChrome) {
            drewCustomChrome = hasCustomChrome
            needsDisplay = true
        }
    }
}

private final class CandidateNavigationButton: NSControl {
    private let symbol: String
    private let label = ThemeInkTextView()
    private var style: ImeTheme.Navigation?
    private var symbolFont: NSFont = .systemFont(ofSize: 16)
    private var hovered = false {
        didSet { applyState() }
    }

    init(symbol: String) {
        self.symbol = symbol
        super.init(frame: .zero)
        wantsLayer = true
        label.centersOwnGlyphInk = true
        label.shrinksToFitHeight = true
        label.auditLabel = "nav(\(symbol))"
        label.auditBoxView = self
        label.auditCheckCentered = false
        addSubview(label)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) {
        return nil
    }

    func update(_ style: ImeTheme.Navigation, font: NSFont) {
        if self.style == style && self.symbolFont == font {
            return
        }
        self.style = style
        self.symbolFont = font
        applyState()
    }

    func placeLabel() {
        if label.frame != bounds {
            label.frame = bounds
        }
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
    }

    override func mouseDown(with event: NSEvent) {
        sendAction(action, to: target)
    }

    private func applyState() {
        guard let style else { return }
        layer?.backgroundColor = hovered ? style.hoverBackground.cgColor : NSColor.clear.cgColor
        layer?.cornerRadius = style.cornerRadius
        label.setPlainText(symbol, font: symbolFont, color: style.foreground.nsColor, alignment: .center)
    }
}

/// Vector 3-star AI sparkle badge with Scheme B twinkle animation (main star breathe + 2 sub-stars alternating twinkle).
private final class AiSparkleIndicatorView: NSView {
    private let glowLayer = CALayer()
    private let mainStar = CAShapeLayer()
    private let subStar1 = CAShapeLayer()
    private let subStar2 = CAShapeLayer()
    private var isLoading = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        glowLayer.opacity = 0
        layer?.addSublayer(glowLayer)
        for star in [mainStar, subStar1, subStar2] {
            star.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            layer?.addSublayer(star)
        }
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        updateGeometry()
    }

    func update(color: NSColor, loading: Bool) {
        let cgColor = color.cgColor
        glowLayer.backgroundColor = cgColor
        mainStar.fillColor = cgColor
        subStar1.fillColor = cgColor
        subStar2.fillColor = cgColor
        updateGeometry()
        if loading {
            startAnimating()
        } else {
            stopAnimating()
        }
    }

    func startAnimating() {
        if isLoading { return }
        isLoading = true
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            glowLayer.opacity = 0.22
            mainStar.opacity = 1
            subStar1.opacity = 0.82
            subStar2.opacity = 0.62
            return
        }
        let now = CACurrentMediaTime()
        glowLayer.opacity = 0.22
        glowLayer.add(Self.pulseAnimation(fromOpacity: 0.08, toOpacity: 0.28, fromScale: 0.86, toScale: 1.14, duration: 0.65, offset: 0, now: now), forKey: "twinkle")
        mainStar.add(Self.pulseAnimation(fromOpacity: 0.55, toOpacity: 1.0, fromScale: 0.90, toScale: 1.06, duration: 0.65, offset: 0, now: now), forKey: "twinkle")
        subStar1.add(Self.pulseAnimation(fromOpacity: 0.14, toOpacity: 1.0, fromScale: 0.45, toScale: 1.22, duration: 0.55, offset: 0, now: now), forKey: "twinkle")
        subStar2.add(Self.pulseAnimation(fromOpacity: 0.14, toOpacity: 1.0, fromScale: 0.45, toScale: 1.22, duration: 0.55, offset: 0.55, now: now), forKey: "twinkle")
    }

    func stopAnimating() {
        isLoading = false
        for sub in [glowLayer, mainStar, subStar1, subStar2] {
            sub.removeAnimation(forKey: "twinkle")
        }
        glowLayer.opacity = 0
        mainStar.opacity = 1.0
        subStar1.opacity = 0.78
        subStar2.opacity = 0.55
    }

    private func updateGeometry() {
        let size = min(bounds.width, bounds.height)
        guard size > 0 else { return }
        let unit = size / 24.0
        let ox = (bounds.width - size) / 2
        let oy = (bounds.height - size) / 2

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glowLayer.frame = CGRect(x: ox, y: oy, width: size, height: size)
        glowLayer.cornerRadius = size / 2

        // AppKit layer coordinates are bottom-up, so flip Y from 24x24 top-down space.
        placeStar(mainStar, cx: ox + 10.5 * unit, cy: oy + (24.0 - 11.5) * unit, radius: 8.0 * unit, insetRatio: 0.28)
        placeStar(subStar1, cx: ox + 18.5 * unit, cy: oy + (24.0 - 5.5) * unit, radius: 3.2 * unit, insetRatio: 0.30)
        placeStar(subStar2, cx: ox + 18.0 * unit, cy: oy + (24.0 - 18.0) * unit, radius: 2.7 * unit, insetRatio: 0.30)
        CATransaction.commit()
    }

    private func placeStar(_ layer: CAShapeLayer, cx: CGFloat, cy: CGFloat, radius: CGFloat, insetRatio: CGFloat) {
        let diameter = radius * 2
        layer.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
        layer.position = CGPoint(x: cx, y: cy)
        layer.path = Self.starPath(radius: radius, insetRatio: insetRatio)
    }

    private static func starPath(radius: CGFloat, insetRatio: CGFloat) -> CGPath {
        let r = radius
        let i = r * insetRatio
        let path = CGMutablePath()
        path.move(to: CGPoint(x: r, y: r - r))
        path.addLine(to: CGPoint(x: r + i, y: r - i))
        path.addLine(to: CGPoint(x: r + r, y: r))
        path.addLine(to: CGPoint(x: r + i, y: r + i))
        path.addLine(to: CGPoint(x: r, y: r + r))
        path.addLine(to: CGPoint(x: r - i, y: r + i))
        path.addLine(to: CGPoint(x: r - r, y: r))
        path.addLine(to: CGPoint(x: r - i, y: r - i))
        path.closeSubpath()
        return path
    }

    private static func pulseAnimation(
        fromOpacity: Float,
        toOpacity: Float,
        fromScale: CGFloat,
        toScale: CGFloat,
        duration: CFTimeInterval,
        offset: CFTimeInterval,
        now: CFTimeInterval
    ) -> CAAnimationGroup {
        let opacity = CABasicAnimation(keyPath: "opacity")
        opacity.fromValue = fromOpacity
        opacity.toValue = toOpacity
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = fromScale
        scale.toValue = toScale
        let group = CAAnimationGroup()
        group.animations = [opacity, scale]
        group.duration = duration
        group.autoreverses = true
        group.repeatCount = .infinity
        group.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        group.beginTime = now - offset
        return group
    }
}

/// Static vector Tabler `history` icon for habit-only suggestion cards.
private final class HabitHistoryIndicatorView: NSView {
    private let shapeLayer = CAShapeLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        shapeLayer.fillColor = nil
        shapeLayer.lineCap = .round
        shapeLayer.lineJoin = .round
        layer?.addSublayer(shapeLayer)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        updateGeometry()
    }

    func update(color: NSColor) {
        shapeLayer.strokeColor = color.cgColor
        updateGeometry()
    }

    private func updateGeometry() {
        let size = min(bounds.width, bounds.height)
        guard size > 1 else { return }
        let unit = size / 24.0
        let ox = (bounds.width - size) / 2
        let oy = (bounds.height - size) / 2
        // Flip Y from top-down 24x24 SVG viewBox into AppKit bottom-up layer coordinates.
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: ox + x * unit, y: oy + (24.0 - y) * unit)
        }

        let path = CGMutablePath()
        // Clock hands: M 12 8 L 12 12 L 14 14
        path.move(to: pt(12, 8))
        path.addLine(to: pt(12, 12))
        path.addLine(to: pt(14, 14))

        // Arc: M 3.05 11 A 9 9 0 1 1 3.55 15 (clockwise in top-down SVG coords)
        let startAngle = atan2(-1.0, -8.95)
        var endAngle = atan2(3.0, -8.45)
        if endAngle <= startAngle { endAngle += 2.0 * .pi }
        let steps = 48
        for i in 0...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let angle = startAngle + (endAngle - startAngle) * t
            let p = pt(12.0 + 9.0 * cos(angle), 12.0 + 9.0 * sin(angle))
            if i == 0 {
                path.move(to: p)
            } else {
                path.addLine(to: p)
            }
        }

        // Counterclockwise arrowhead: M 3.05 20 L 3.05 15 L 8.05 15
        path.move(to: pt(3.05, 20))
        path.addLine(to: pt(3.05, 15))
        path.addLine(to: pt(8.05, 15))

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shapeLayer.frame = bounds
        shapeLayer.lineWidth = max(1.25, 2.0 * unit)
        shapeLayer.path = path
        CATransaction.commit()
    }
}
