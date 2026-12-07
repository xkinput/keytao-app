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
    private let cloudIcon = NSImageView()
    private let cloudGlyph = NSTextField(labelWithString: "☁")
    private let cloudTabKeycap = NSView()
    private let cloudTabHint = NSTextField(labelWithString: "Tab")
    private let cloudDivider = NSView()
    private var cloudOptions: [CandidateOptionView] = []
    private let shadowHost = CALayer()
    private let shadowLayer = CAShapeLayer()
    private let contactShadowLayer = CAShapeLayer()
    private let exteriorMask = CAShapeLayer()
    private let preeditField = NSTextField(labelWithString: "")
    private let candidateContent = NSView()
    private var options: [CandidateOptionView] = []
    private var separators: [NSView] = []
    private let previousButton = CandidateNavigationButton(symbol: "‹")
    private let nextButton = CandidateNavigationButton(symbol: "›")
    private var fonts: CandidatePanelFonts?
    private var chromeInset: CGFloat = 0
    private var shadowCornerRadius: CGFloat?
    private var lastCloudShadowFrame: NSRect = .zero
    private var lastCloudShadowRadius: CGFloat = 0
    private var lastCloudShadowVisible = false
    private var lastNativeShadowVisible = true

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
        exteriorMask.fillRule = .evenOdd
        shadowHost.mask = exteriorMask
        for layer in [shadowHost, shadowLayer, contactShadowLayer, exteriorMask] {
            layer.actions = Dictionary(uniqueKeysWithValues: [
                "bounds", "position", "path", "shadowPath", "hidden", "shadowColor",
                "shadowRadius", "shadowOpacity", "shadowOffset"
            ].map { ($0, NSNull()) })
        }
        contactShadowLayer.isHidden = true
        shadowHost.addSublayer(shadowLayer)
        shadowHost.addSublayer(contactShadowLayer)
        rootView.layer?.addSublayer(shadowHost)
        containerView.wantsLayer = true
        containerView.layer?.masksToBounds = true
        backdrop.attach(to: containerView, content: panelContent)
        preeditField.lineBreakMode = .byTruncatingTail

        rootView.addSubview(containerView)
        cloudCard.wantsLayer = true
        cloudCard.isHidden = true
        cloudBackdrop.attach(to: cloudCard, content: cloudContent)
        cloudIcon.image = NSImage(systemSymbolName: "cloud.fill", accessibilityDescription: "Cloud prediction")
        cloudContent.addSubview(cloudIcon)
        cloudContent.addSubview(cloudGlyph)
        cloudTabHint.alignment = .center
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
        let showsCloud = !cloudCandidates.isEmpty
        candidateContent.alphaValue = showNative && model.cloudFocused ? 0.65 : 1
        let cloudSize = layoutCloud(cloudCandidates, start: cloudStart ?? 0,
                                    focused: model.isPrediction || model.cloudFocused, tabInHeader: showNative,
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
            if preeditField.font != fonts.preedit { preeditField.font = fonts.preedit }
            preeditField.stringValue = preedit
            preeditField.textColor = theme.candidate.foreground.nsColor
            if let caretRange = model.preeditCaretRange {
                let text = NSMutableAttributedString(attributedString: preeditField.attributedStringValue)
                text.addAttribute(.foregroundColor, value: theme.candidate.preeditCaretColor.nsColor, range: caretRange)
                preeditField.attributedStringValue = text
            }
            preeditSize = preeditField.intrinsicContentSize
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
        let headerRowHeight = hasPreedit ? (navInHeader ? max(preeditSize.height, navigationSize) : preeditSize.height) : 0
        let headerMinWidth = hasPreedit ? (navInHeader ? min(innerWidth, preeditSize.width + gap + navigationTotalWidth) : preeditSize.width) : 0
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
        let cloudCorner = cloudCard.layer?.cornerRadius ?? 0
        if containerView.frame != chromeFrame || shadowHost.frame.size != windowSize
            || shadowCornerRadius != theme.panel.cornerRadius
            || lastNativeShadowVisible != showNative
            || lastCloudShadowVisible != showsCloud
            || (showsCloud && (lastCloudShadowFrame != cloudFrame || lastCloudShadowRadius != cloudCorner)) {
            containerView.frame = chromeFrame
            shadowCornerRadius = theme.panel.cornerRadius
            lastNativeShadowVisible = showNative
            lastCloudShadowVisible = showsCloud
            lastCloudShadowFrame = cloudFrame
            lastCloudShadowRadius = cloudCorner
            let combined = CGMutablePath()
            if showNative && !chromeFrame.isEmpty {
                let corner = max(0, min(theme.panel.cornerRadius, min(chromeFrame.width, chromeFrame.height) / 2))
                combined.addRoundedRect(in: chromeFrame, cornerWidth: corner, cornerHeight: corner)
            }
            if showsCloud && !cloudFrame.isEmpty {
                let corner = max(0, min(cloudCorner, min(cloudFrame.width, cloudFrame.height) / 2))
                combined.addRoundedRect(in: cloudFrame, cornerWidth: corner, cornerHeight: corner)
            }
            shadowHost.frame = CGRect(origin: .zero, size: windowSize)
            shadowLayer.frame = shadowHost.bounds
            shadowLayer.path = combined
            shadowLayer.shadowPath = combined
            contactShadowLayer.frame = shadowHost.bounds
            contactShadowLayer.path = combined
            contactShadowLayer.shadowPath = combined
            exteriorMask.frame = shadowHost.bounds
            let exterior = CGMutablePath()
            exterior.addRect(shadowHost.bounds)
            exterior.addPath(combined)
            exteriorMask.path = exterior
        }
        let top = panelSize.height - theme.panel.paddingTop
        let panelInnerWidth = max(1, panelSize.width - horizontalPadding)
        let preeditWidthLimit = navInHeader ? max(0, panelInnerWidth - navigationTotalWidth - gap) : panelInnerWidth
        let preeditY = top - headerRowHeight + ((headerRowHeight - preeditSize.height) / 2).rounded()
        preeditField.frame = preeditField.frame(forAlignmentRect: NSRect(
            x: theme.panel.paddingLeft, y: preeditY, width: min(preeditSize.width, preeditWidthLimit), height: preeditSize.height
        ))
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

        if navInHeader {
            let rightEdge = panelSize.width - theme.panel.paddingRight
            var navX = max(theme.panel.paddingLeft, rightEdge - navigationTotalWidth)
            let navY = top - headerRowHeight + ((headerRowHeight - navigationSize) / 2).rounded()
            for button in navigation {
                let x = navX.rounded()
                button.frame = NSRect(x: x, y: navY,
                                      width: max(0, min(rightEdge, (navX + navigationSize).rounded()) - x),
                                      height: navigationSize)
                button.placeLabel()
                navX += navigationSize + gap
            }
        } else {
            var navX = candidateContent.frame.minX + (horizontal ? offset : 0)
            let navY = candidateContent.frame.minY + (horizontal ? ((candidateSize.height - candidateNavHeight) / 2).rounded() : 0)
            let rightEdge = candidateContent.frame.maxX
            for button in navigation {
                let x = navX.rounded()
                button.frame = NSRect(x: x, y: navY,
                                      width: max(0, min(rightEdge, (navX + navigationSize).rounded()) - x),
                                      height: navigationSize)
                button.placeLabel()
                navX += navigationSize + gap
            }
        }

        shadowHost.isHidden = (!showNative && !showsCloud) || !theme.panel.shadow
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
        orderFrontRegardless()
    }

    private func layoutCloud(_ candidates: [KeyTaoPanelCandidate], start: Int, focused: Bool, tabInHeader: Bool,
                             maxWidth: CGFloat, theme: ImeTheme) -> NSSize {
        guard !candidates.isEmpty else { return .zero }
        let ink = theme.candidate.foreground

        var font = theme.font
        font.size *= 0.84
        font.labelSize *= 0.85
        let fonts = CandidatePanelFonts(font)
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
        let iconWidth: CGFloat = max(14, min(font.size, 24))
        let foreground = ink.nsColor
        let tint = foreground.withAlphaComponent(0.65)
        cloudTabHint.font = .systemFont(ofSize: max(9, font.labelSize))
        cloudTabHint.textColor = tint
        cloudTabKeycap.layer?.backgroundColor = foreground.withAlphaComponent(0.08).cgColor
        cloudTabKeycap.layer?.borderColor = foreground.withAlphaComponent(0.18).cgColor
        cloudDivider.layer?.backgroundColor = foreground.withAlphaComponent(0.14).cgColor
        let hintSize = cloudTabHint.intrinsicContentSize
        let hintWidth = ceil(hintSize.width) + 10
        let hintHeight = ceil(hintSize.height) + 4
        let tabBeforeFirst = !tabInHeader && candidates.first?.replace != nil
        let innerWidth = min(maxWidth, CloudCardLayout.maximumWidth) - 2 * CloudCardLayout.padX
        let hintReservation = hintWidth + CloudCardLayout.candidateTabGap
        for (index, option) in active.enumerated() where candidates[index].replace != nil {
            let maxOptionWidth = index == 0 && tabBeforeFirst
                ? innerWidth - (hintReservation < innerWidth ? hintReservation : 0)
                : innerWidth
            option.wrapCorrection(to: maxOptionWidth)
        }
        let rowHeight = ceil(max(iconWidth, hintHeight,
                                 active.map { $0.naturalHeight(alignsFirstRow: false) }.max() ?? 0))
        let layout = CloudCardLayout(widths: active.map(\.naturalWidth), maxWidth: maxWidth,
                                     iconWidth: iconWidth, tabWidth: hintWidth,
                                     tabInHeader: tabInHeader, tabBeforeFirst: tabBeforeFirst,
                                     rowHeight: rowHeight)
        let radius = min(theme.panel.cornerRadius, layout.rowCount == 1 ? layout.size.height / 2 : 14)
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
        cloudCard.layer?.cornerRadius = radius
        cloudCard.layer?.masksToBounds = !cloudBackdrop.usesNativeGlass
        cloudCard.layer?.borderColor = theme.panel.borderColor.cgColor
        cloudCard.layer?.borderWidth = theme.panel.borderWidth
        let chipRadius = max(5, min(style.cornerRadius, radius - CloudCardLayout.padY))
        let rowY = layout.topRowY
        let iconFrame = NSRect(x: CloudCardLayout.padX, y: rowY + (rowHeight - iconWidth) / 2,
                               width: iconWidth, height: iconWidth)
        cloudIcon.isHidden = cloudIcon.image == nil
        cloudGlyph.isHidden = !cloudIcon.isHidden
        cloudIcon.contentTintColor = tint
        cloudIcon.frame = iconFrame
        cloudGlyph.textColor = tint
        cloudGlyph.font = fonts.label
        cloudGlyph.frame = iconFrame
        cloudTabKeycap.isHidden = layout.tabOrigin == nil
        if let origin = layout.tabOrigin {
            cloudTabKeycap.frame = NSRect(x: origin.x, y: origin.y + (rowHeight - hintHeight) / 2,
                                          width: hintWidth, height: hintHeight)
        }
        cloudTabHint.frame = cloudTabHint.frame(forAlignmentRect: NSRect(
            x: (hintWidth - hintSize.width) / 2, y: (hintHeight - hintSize.height) / 2,
            width: hintSize.width, height: hintSize.height
        ))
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
        let shadow = theme.panel.shadowStyle
        let usesLightLiquidElevation = backdrop.usesNativeGlass && !backdrop.usesDarkGlass && theme.panel.shadow
        chromeInset = theme.panel.shadow ? max(shadow?.margin ?? 0, usesLightLiquidElevation ? 28 : 0) : 0
        shadowHost.isHidden = !theme.panel.shadow
        if usesLightLiquidElevation {
            // Two-layer exterior shadow gives white Liquid Glass clear lift on bright white pages
            // without darkening the transparent glass interior.
            shadowLayer.shadowOpacity = 1
            shadowLayer.shadowColor = NSColor(calibratedRed: 0.06, green: 0.11, blue: 0.22, alpha: 0.18).cgColor
            shadowLayer.shadowOffset = CGSize(width: 0, height: -6)
            shadowLayer.shadowRadius = 11
            contactShadowLayer.isHidden = false
            contactShadowLayer.shadowOpacity = 1
            contactShadowLayer.shadowColor = NSColor(calibratedRed: 0.06, green: 0.11, blue: 0.22, alpha: 0.12).cgColor
            contactShadowLayer.shadowOffset = CGSize(width: 0, height: -1.5)
            contactShadowLayer.shadowRadius = 2.5
        } else {
            shadowLayer.shadowOpacity = 1
            shadowLayer.shadowColor = shadow?.color.cgColor
            shadowLayer.shadowOffset = CGSize(width: 0, height: -(shadow?.offsetY ?? 0))
            shadowLayer.shadowRadius = (shadow?.blurRadius ?? 0) / 2
            contactShadowLayer.isHidden = true
        }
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
    let navigation: NSFont
    let navigationHeight: CGFloat
    let ellipsisWidth: CGFloat

    init(_ style: ImeTheme.Font) {
        self.style = style
        preedit = .keytaoThemeFont(family: style.effectiveFamily, size: style.preeditSize, weight: style.weight)
        label = .keytaoThemeFont(family: style.effectiveFamily, size: style.labelSize, weight: style.weight)
        text = .keytaoThemeFont(family: style.effectiveFamily, size: style.size, weight: style.weight)
        comment = .keytaoThemeFont(family: style.effectiveFamily, size: style.commentSize, weight: style.weight)
        navigation = .keytaoThemeFont(family: style.effectiveFamily, size: style.size * 1.3)
        let navigationLabel = NSTextField(labelWithString: "‹")
        navigationLabel.font = navigation
        navigationHeight = navigationLabel.intrinsicContentSize.height
        ellipsisWidth = ("…" as NSString).size(withAttributes: [.font: text]).width
    }

    func matches(_ other: ImeTheme.Font) -> Bool {
        style.effectiveFamily == other.effectiveFamily && style.weight == other.weight
            && style.size == other.size && style.labelSize == other.labelSize
            && style.commentSize == other.commentSize && style.preeditSize == other.preeditSize
    }
}

private final class CandidateOptionView: NSControl {
    var makeWordMenu: ((Int) -> NSMenu?)?
    private let labelField = NSTextField(labelWithString: "")
    private let textField = NSTextField(labelWithString: "")
    private let commentField = NSTextField(labelWithString: "")
    private var style: ImeTheme.CandidateOption
    private var isSelectedOption = false
    private var revision: UInt = 0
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
        for field in [labelField, textField, commentField] {
            field.lineBreakMode = .byTruncatingTail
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
        isSelectedOption = candidate.selected
        labelSize = setText(candidate.label, font: fonts.label, field: labelField, previous: labelSize)
        let wasCorrection = replacedText != nil
        correctionTextWidth = nil
        textField.preferredMaxLayoutWidth = 0
        textField.maximumNumberOfLines = 1
        textField.lineBreakMode = .byTruncatingTail
        replacedText = candidate.replace
        correctedText = candidate.text
        if replacedText != nil {
            textField.font = fonts.text
        } else {
            if wasCorrection { textField.stringValue = "" }
            textSize = setText(candidate.text, font: fonts.text, field: textField, previous: textSize)
        }
        let comment = candidate.comment ?? ""
        commentField.isHidden = comment.isEmpty
        if !comment.isEmpty {
            commentSize = setText(comment, font: fonts.comment, field: commentField, previous: commentSize)
        }
        stacksComment = style.commentPosition == .below && !comment.isEmpty
        applyState()
    }

    private var replacedText: String?
    private var correctedText = ""
    private var correctionTextWidth: CGFloat?

    func wrapCorrection(to optionWidth: CGFloat) {
        guard replacedText != nil, naturalWidth > optionWidth else { return }
        let width = max(1, optionWidth - labelSize.width - style.inlineGap - style.paddingX * 2)
        correctionTextWidth = width
        textField.maximumNumberOfLines = 0
        textField.lineBreakMode = .byCharWrapping
        textField.preferredMaxLayoutWidth = width
        applyState()
    }

    private func setText(_ text: String, font: NSFont, field: NSTextField, previous: NSSize) -> NSSize {
        let fontChanged = field.font != font
        guard fontChanged || field.stringValue != text else { return previous }
        if fontChanged { field.font = font }
        field.stringValue = text
        return field.intrinsicContentSize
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

    private var baseline: CGFloat {
        max(labelField.firstBaselineOffsetFromTop, textField.firstBaselineOffsetFromTop,
            commentField.isHidden ? 0 : commentField.firstBaselineOffsetFromTop)
    }

    func naturalHeight(alignsFirstRow: Bool) -> CGFloat {
        let height: CGFloat
        if stacksComment {
            height = max(labelSize.height, textSize.height + (commentField.isHidden ? 0 : style.inlineGap * 0.5 + commentSize.height))
        } else if alignsFirstRow {
            height = max(labelSize.height, textSize.height, commentField.isHidden ? 0 : commentSize.height)
        } else {
            let descent = max(labelSize.height - labelField.firstBaselineOffsetFromTop,
                              textSize.height - textField.firstBaselineOffsetFromTop,
                              commentField.isHidden ? 0 : commentSize.height - commentField.firstBaselineOffsetFromTop)
            height = baseline + descent
        }
        return max(style.minHeight, height + style.paddingY * 2)
    }

    func minimumWidth(nearSelection: Bool, font: NSFont, ellipsisWidth: CGFloat) -> CGFloat {
        let width: CGFloat
        if nearSelection {
            let prefix = String(textField.stringValue.prefix(1))
            width = ((prefix + "…") as NSString).size(withAttributes: [.font: font]).width
        } else {
            width = ellipsisWidth
        }
        return ceil(labelSize.width + style.inlineGap + width + style.paddingX * 2)
    }

    func collapseToEllipsis() {
        textField.stringValue = "…"
        textSize = textField.intrinsicContentSize
        commentField.isHidden = true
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

        let top = bounds.height - style.paddingY
        if stacksComment || alignsFirstRow {
            place(labelField, x: padding, top: top, width: labelWidth, height: labelSize.height)
            place(textField, x: wordX, top: top, width: textWidth, height: textSize.height)
            if !commentField.isHidden {
                let commentX = stacksComment ? wordX : wordX + textWidth + gap
                let commentTop = stacksComment ? top - textSize.height - gap * 0.5 : top
                place(commentField, x: commentX, top: commentTop, width: commentWidth, height: commentSize.height)
            }
        } else {
            let baselineY = top - baseline
            place(labelField, x: padding, top: baselineY + labelField.firstBaselineOffsetFromTop,
                  width: labelWidth, height: labelSize.height)
            place(textField, x: wordX, top: baselineY + textField.firstBaselineOffsetFromTop,
                  width: textWidth, height: textSize.height)
            if !commentField.isHidden {
                place(commentField, x: wordX + textWidth + gap, top: baselineY + commentField.firstBaselineOffsetFromTop,
                      width: commentWidth, height: commentSize.height)
            }
        }
    }

    private func place(_ field: NSTextField, x: CGFloat, top: CGFloat, width: CGFloat, height: CGFloat) {
        field.frame = field.frame(forAlignmentRect: NSRect(x: x, y: top - height, width: width, height: height))
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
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

    private func applyState() {
        let background = pressed ? style.pressedBackground
            : isSelectedOption ? style.selectedBackground
            : hovered ? style.hoverBackground : style.background
        layer?.backgroundColor = background.cgColor
        layer?.cornerRadius = style.cornerRadius
        let showsGlassRim = usesNativeGlass && isSelectedOption
        glassRim.isHidden = !showsGlassRim
        if glassRim.radius != style.cornerRadius { glassRim.radius = style.cornerRadius }
        glassRim.appearanceStyle = usesDarkGlass ? .darkOuterRim : .lightSelectedPill
        layer?.borderWidth = showsGlassRim ? 0 : style.borderWidth
        layer?.borderColor = (isSelectedOption ? style.selectedBorderColor : style.borderColor).cgColor
        labelField.textColor = (isSelectedOption ? style.selectedLabelColor : style.labelColor).nsColor
        let foreground = (pressed ? style.pressedForeground : isSelectedOption ? style.selectedForeground : style.foreground).nsColor
        textField.textColor = foreground
        if let replacedText, let font = textField.font {
            let pieces = InlineCorrection.diffPieces(replace: replacedText, text: correctedText)
            let diff = NSMutableAttributedString()
            let contextAttributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: foreground.withAlphaComponent(0.88),
            ]
            let wrongAttributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: foreground.withAlphaComponent(0.58),
                .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                .strikethroughColor: NSColor.systemRed.withAlphaComponent(0.88),
            ]
            let fixedAttributes: [NSAttributedString.Key: Any] = [
                .font: font,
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
                    if !fixed.isEmpty {
                        let separator = wrong.isEmpty ? "" : (isWholeWord ? " " : "\u{2009}")
                        diff.append(NSAttributedString(string: separator + fixed, attributes: fixedAttributes))
                    }
                }
            }
            textField.attributedStringValue = diff
            textSize = textField.intrinsicContentSize
            if let width = correctionTextWidth {
                textSize.width = width
                let measured = textField.cell?.cellSize(forBounds: NSRect(
                    x: 0, y: 0, width: width, height: .greatestFiniteMagnitude
                )).height ?? 0
                textSize.height = ceil(max(textSize.height, measured))
            }
        }
        commentField.textColor = (isSelectedOption ? style.selectedCommentColor : style.commentColor).nsColor
        needsDisplay = true
    }
}

private final class CandidateNavigationButton: NSControl {
    private let label = NSTextField(labelWithString: "")
    private var style: ImeTheme.Navigation?
    private var hovered = false {
        didSet { applyState() }
    }

    init(symbol: String) {
        super.init(frame: .zero)
        wantsLayer = true
        label.stringValue = symbol
        label.alignment = .center
        addSubview(label)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) {
        return nil
    }

    func update(_ style: ImeTheme.Navigation, font: NSFont) {
        self.style = style
        if label.font != font { label.font = font }
        applyState()
    }

    func placeLabel() {
        label.frame = label.frame(forAlignmentRect: bounds)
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
        label.textColor = style.foreground.nsColor
    }
}
