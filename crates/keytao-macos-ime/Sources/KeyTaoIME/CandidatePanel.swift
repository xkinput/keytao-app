import Cocoa
import CKeytaoCore

/// A lightweight floating panel that displays Rime candidates.
/// Positioned just below the cursor of the active text field.
class CandidatePanel: NSPanel {

    var onSelect: ((Int) -> Void)?
    var onPageChange: ((Bool) -> Void)?
    var wordActionContext: ((Int) -> CandidateWordContext?)?

    private let rootView = NSView()
    private let containerView = NSView()
    private let panelContent = NSView()
    private let backdrop = PanelBackdrop()
    private let cloudCard = NSView()
    private let cloudContent = NSView()
    private let cloudBackdrop = PanelBackdrop()
    private let cloudSparkle = AiSparkleIndicatorView()
    private let cloudTabKeycap = NSView()
    private let cloudTabHint = ThemeInkTextView()
    private let cloudDivider = NSView()
    private var cloudOptions: [CandidateOptionView] = []
    private let shadowBackdrop = PanelShadowBackdropView()
    private let preeditField = ThemeInkTextView()
    private let candidateContent = NSView()
    private var options: [CandidateOptionView] = []
    private var separators: [NSView] = []
    private let previousButton = CandidateNavigationButton(symbol: "‹")
    private let nextButton = CandidateNavigationButton(symbol: "›")
    private var fonts: CandidatePanelFonts?
    private var chromeInset: CGFloat = 0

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
        containerView.isHidden = !showNative
        if level != windowLevel { level = windowLevel }
        apply(theme)
        let fonts: CandidatePanelFonts
        if let cached = self.fonts, cached.matches(theme.font) {
            fonts = cached
        } else {
            fonts = CandidatePanelFonts(theme.font)
            self.fonts = fonts
        }
        let screen = NSScreen.screen(containing: cursorRect) ?? NSScreen.main
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let screenMaxWidth = max(1, visibleFrame.width - theme.panel.screenMargin * 2 - chromeInset * 2)
        let maxWidth = min(screenMaxWidth, max(1, theme.ui.candidatePanelMaxWidth ?? 640))
        let showsCloudLoading = model.isPredictionLoading && cloudCandidates.isEmpty
        let showsCloud = !cloudCandidates.isEmpty || showsCloudLoading
        candidateContent.alphaValue = showNative && model.cloudFocused ? 0.65 : 1
        let cloudSize = layoutCloud(cloudCandidates, loading: showsCloudLoading, start: cloudStart ?? 0,
                                    focused: model.isPrediction || model.cloudFocused,
                                    maxWidth: maxWidth, theme: theme)
        let cloudGap: CGFloat = showsCloud && showNative ? 4 : 0
        let maxHeight = min(theme.panel.maxHeight, max(1, visibleFrame.height - theme.panel.screenMargin * 2
                            - chromeInset * 2 - cloudSize.height - cloudGap))
        let horizontal = model.orientation == .horizontal
        let gap = theme.panel.gap
        let horizontalPadding = theme.panel.paddingLeft + theme.panel.paddingRight
        let innerWidth = max(1, maxWidth - horizontalPadding)

        var preeditSize = NSSize.zero
        preeditField.isHidden = model.preedit?.isEmpty ?? true
        if let preedit = model.preedit, !preedit.isEmpty {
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
            preeditSize = preeditField.naturalSize
            preeditSize.width = min(preeditSize.width, innerWidth)
        }

        let hasPreedit = !(model.preedit?.isEmpty ?? true)
        let embedded = theme.ui.effectiveEmbeddedComposition || !hasPreedit
        let hideNav = theme.navigation.isHidden(horizontal: horizontal, embedded: embedded)
        previousButton.isHidden = hideNav || !model.navigation.canGoPrevious
        nextButton.isHidden = hideNav || !model.navigation.canGoNext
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
                guard let self, isVisible, let context = wordActionContext?(index) else { return nil }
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
            option.isHidden = true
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
            option.isHidden = width <= 0
            return !option.isHidden
        }
        let visibleSeparators = theme.candidate.separatorVisible ? max(0, visibleOptions.count - 1) : 0
        while separators.count < visibleSeparators {
            let separator = NSView()
            separator.wantsLayer = true
            candidateContent.addSubview(separator)
            separators.append(separator)
        }
        for (index, separator) in separators.enumerated() {
            separator.isHidden = index >= visibleSeparators
            if !separator.isHidden {
                separator.layer?.backgroundColor = theme.candidate.separatorColor.cgColor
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
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let animateCloud = showsCloud && showNative && (cloudCard.isHidden || !isVisible) && !reduceMotion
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
        origin.x = min(max(origin.x, visibleFrame.minX + margin), visibleFrame.maxX - windowSize.width - margin)
        origin.y = min(max(origin.y, visibleFrame.minY + margin), visibleFrame.maxY - windowSize.height - margin)
        let windowFrame = NSRect(origin: origin, size: windowSize)
        if frame != windowFrame {
            setFrame(windowFrame, display: false, animate: false)
        }

        let chromeFrame = NSRect(x: chromeInset + contentWidth - nativeWidth, y: chromeInset,
                                 width: panelSize.width, height: panelSize.height)
        let cloudFrame = NSRect(x: chromeInset + contentWidth - cloudSize.width,
                                y: chromeInset + nativeHeight + cloudGap,
                                width: cloudSize.width, height: cloudSize.height)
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
        shadowBackdrop.updateGeometry(in: windowSize, rects: shadowRects, scale: scale)
        let top = panelSize.height - theme.panel.paddingTop
        let panelInnerWidth = max(1, panelSize.width - horizontalPadding)
        let preeditWidthLimit = max(0, (navInHeader ? max(0, panelInnerWidth - navigationTotalWidth - gap) : panelInnerWidth) - 2 * preeditPadding)
        let preeditY = top - headerRowHeight
        preeditField.frame = NSRect(
            x: theme.panel.paddingLeft + preeditPadding,
            y: preeditY,
            width: min(preeditSize.width, preeditWidthLimit),
            height: headerRowHeight
        )
        candidateContent.frame = NSRect(
            x: theme.panel.paddingLeft, y: top - preeditHeight - candidateSize.height,
            width: candidateSize.width, height: candidateSize.height
        )

        var offset: CGFloat = 0
        for (position, item) in visibleOptions.enumerated() {
            let (option, width) = item
            if position > 0 && visibleSeparators > 0 {
                let separator = separators[position - 1]
                separator.frame = horizontal
                    ? NSRect(x: offset.rounded(), y: ((candidateSize.height - separatorHeight) / 2).rounded(), width: 1, height: separatorHeight)
                    : NSRect(x: 0, y: candidateSize.height - offset - 1, width: candidateSize.width, height: 1)
                offset += 1 + gap
            }
            let height = alignsFirstRow ? rowHeight : optionHeights[position]
            let x = offset.rounded(.down)
            option.frame = horizontal
                ? NSRect(x: x, y: ((candidateSize.height - height) / 2).rounded(),
                         width: (offset + width).rounded(.up) - x, height: height)
                : NSRect(x: 0, y: candidateSize.height - offset - height, width: width, height: height)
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
            button.frame = NSRect(x: x, y: navY,
                                  width: max(0, min(rightEdge, (navX + navigationSize).rounded()) - x),
                                  height: navigationSize)
            button.placeLabel()
            navX += navigationSize + gap
        }

        shadowBackdrop.isHidden = (!showNative && !showsCloud) || !theme.panel.shadow
        cloudCard.isHidden = !showsCloud
        cloudCard.frame = cloudFrame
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
        orderFrontRegardless()
    }

    override func orderOut(_ sender: Any?) {
        cloudSparkle.stopAnimating()
        super.orderOut(sender)
    }

    private func layoutCloud(_ candidates: [KeyTaoPanelCandidate], loading: Bool, start: Int, focused: Bool,
                             maxWidth: CGFloat, theme: ImeTheme) -> NSSize {
        guard !candidates.isEmpty || loading else {
            cloudSparkle.stopAnimating()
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

        cloudDivider.isHidden = false
        var style = theme.candidate
        style.minHeight = max(24, style.minHeight * 0.78)
        style.paddingX = 8
        style.paddingY = 3
        while cloudOptions.count < candidates.count {
            let option = CandidateOptionView(style: style)
            option.target = self
            option.action = #selector(candidateClicked(_:))
            cloudContent.addSubview(option)
            cloudOptions.append(option)
        }
        for (index, option) in cloudOptions.enumerated() {
            option.isHidden = index >= candidates.count
            guard !option.isHidden else { continue }
            var candidate = candidates[index]
            let number = (focused ? candidate.index - start : candidate.index) + 1
            candidate.label = (1...9).contains(number) ? String(number) : ""
            candidate.selected = focused && candidate.selected
            option.update(candidate, style: style, fonts: fonts,
                          usesNativeGlass: cloudBackdrop.usesNativeGlass, usesDarkGlass: cloudBackdrop.usesDarkGlass)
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
        cloudSparkle.frame = iconFrame
        cloudSparkle.update(color: aiColor, loading: loading)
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

    @objc private func candidateClicked(_ sender: NSControl) {
        guard isVisible, !sender.isHidden, sender.window === self,
              sender.isDescendant(of: candidateContent)
                || (!cloudCard.isHidden && sender.isDescendant(of: cloudContent)) else { return }
        onSelect?(sender.tag)
    }

    @objc private func prevPage(_ sender: NSControl) {
        guard isVisible, !sender.isHidden, sender.window === self, sender.isDescendant(of: candidateContent) else { return }
        onPageChange?(true)
    }
    @objc private func nextPage(_ sender: NSControl) {
        guard isVisible, !sender.isHidden, sender.window === self, sender.isDescendant(of: candidateContent) else { return }
        onPageChange?(false)
    }
}

private struct CandidatePanelFonts {
    private let style: ImeTheme.Font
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
                usesNativeGlass: Bool, usesDarkGlass: Bool) {
        revision &+= 1
        tag = candidate.index
        self.style = style
        self.usesNativeGlass = usesNativeGlass
        self.usesDarkGlass = usesDarkGlass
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
        style.cornerRadius = cornerRadius
        self.usesNativeGlass = usesNativeGlass
        self.usesDarkGlass = usesDarkGlass
        applyState()
    }

    var naturalWidth: CGFloat {
        let gap = style.inlineGap
        let commentWidth = commentField.isHidden ? 0 : commentSize.width + gap
        let wordWidth = stacksComment ? max(textSize.width, commentSize.width) : textSize.width + commentWidth
        return labelSize.width + gap + wordWidth + style.paddingX * 2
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
        let labelWidth = min(labelSize.width, max(0, contentWidth - gap))
        let wordX = padding + labelWidth + gap
        let wordWidth = max(0, contentWidth - labelWidth - gap)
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

            labelField.frame = NSRect(x: padding, y: row1OriginY, width: labelWidth, height: row1H)
            labelField.customBaselineY = row1Base
            textField.frame = NSRect(x: wordX, y: row1OriginY, width: textWidth, height: row1H)
            textField.customBaselineY = textField.isMultiLine ? nil : row1Base

            if !commentField.isHidden {
                if stacksComment {
                    let commentH = commentSize.height
                    let commentOriginY = max(0, row1OriginY - gap * 0.5 - commentH)
                    commentField.frame = NSRect(x: wordX, y: commentOriginY, width: commentWidth, height: commentH)
                    commentField.customBaselineY = nil
                } else {
                    commentField.frame = NSRect(x: wordX + textWidth + gap, y: row1OriginY, width: commentWidth, height: row1H)
                    commentField.customBaselineY = row1Base
                }
            }
            return
        }

        // Single-line candidate or AI card chip (centered vertically inside bounds).
        if textField.isMultiLine {
            textField.auditCheckCentered = false
            textField.frame = NSRect(x: wordX, y: 0, width: textWidth, height: bounds.height)
            textField.customBaselineY = nil
            let firstBaseline = textField.resolvedDrawBaselineY()
            labelField.frame = NSRect(x: padding, y: 0, width: labelWidth, height: bounds.height)
            labelField.customBaselineY = firstBaseline
            if !commentField.isHidden {
                commentField.frame = NSRect(x: wordX + textWidth + gap, y: 0, width: commentWidth, height: bounds.height)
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
        labelField.frame = NSRect(x: padding, y: 0, width: labelWidth, height: bounds.height)
        labelField.customBaselineY = baselineY
        textField.frame = NSRect(x: wordX, y: 0, width: textWidth, height: bounds.height)
        textField.customBaselineY = baselineY
        if !commentField.isHidden {
            commentField.frame = NSRect(x: wordX + textWidth + gap, y: 0, width: commentWidth, height: bounds.height)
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

    private func applyState() {
        let background = pressed ? style.pressedBackground
            : isSelectedOption ? style.selectedBackground
            : hovered ? style.hoverBackground : style.background
        layer?.backgroundColor = selectedGradient == nil ? background.cgColor : nil
        layer?.cornerRadius = style.cornerRadius
        let showsGlassRim = usesNativeGlass && isSelectedOption
        glassRim.isHidden = !showsGlassRim
        if glassRim.radius != style.cornerRadius { glassRim.radius = style.cornerRadius }
        glassRim.appearanceStyle = usesDarkGlass ? .darkSelectedPill : .lightSelectedPill
        layer?.borderWidth = showsGlassRim ? 0 : style.borderWidth
        layer?.borderColor = (isSelectedOption ? style.selectedBorderColor : style.borderColor).cgColor
        let labelColor = (isSelectedOption ? style.selectedLabelColor : style.labelColor).nsColor
        let foreground = (pressed ? style.pressedForeground : isSelectedOption ? style.selectedForeground : style.foreground).nsColor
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
        needsDisplay = true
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
        self.style = style
        self.symbolFont = font
        applyState()
    }

    func placeLabel() {
        label.frame = bounds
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
