import Cocoa

final class ModeIndicatorPanel: NSPanel {
    private let rootView = NSView()
    private let shadowBackdrop = PanelShadowBackdropView()
    private let containerView = NSView()
    private let panelContent = NSView()
    private let backdrop = PanelBackdrop()
    private let outlineLabel = NSTextField(labelWithString: "")
    private let label = NSTextField(labelWithString: "")
    private var hideTimer: Timer?

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 72, height: 48),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        configure()
    }

    func show(
        modeHint: KeyTaoModeHintModel,
        theme: ImeTheme,
        windowLevel: NSWindow.Level,
        near cursorRect: NSRect
    ) {
        level = windowLevel
        apply(theme)

        let hint = theme.modeHint
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.keytaoThemeFont(
                family: theme.font.effectiveFamily,
                file: theme.font.effectiveFile,
                index: theme.font.effectiveIndex,
                size: hint.fontSize,
                weight: theme.font.weight
            ),
            .foregroundColor: hint.foreground.nsColor,
        ]
        label.attributedStringValue = NSAttributedString(string: modeHint.text, attributes: attributes)
        outlineLabel.isHidden = hint.textOutlineColor == nil
        if let outline = hint.textOutlineColor {
            // Draw the outline behind the fill so it cannot cover thin strokes.
            var stroke = attributes
            stroke[.strokeColor] = outline.nsColor
            stroke[.strokeWidth] = 8
            outlineLabel.attributedStringValue = NSAttributedString(string: modeHint.text, attributes: stroke)
        }
        let margin = theme.modeHint.shadow
            ? max(theme.modeHint.shadowStyle?.margin ?? 0, backdrop.nativeGlassScheme == nil ? 0 : GlassBackdropPolicy.liquidShadowInset)
            : 0
        let padding = theme.modeHint.fontSize / 6
        let contentSize = label.intrinsicContentSize
        let bodySize = NSSize(width: max(theme.modeHint.width, contentSize.width + padding * 2), height: max(theme.modeHint.height, contentSize.height + padding * 2))
        let size = NSSize(width: bodySize.width + margin * 2, height: bodySize.height + margin * 2)
        let screen = NSScreen.screen(containing: cursorRect) ?? NSScreen.main
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let anchor = cursorRect.isUsableTextInputRect
            ? cursorRect
            : NSRect(origin: NSEvent.mouseLocation, size: .zero)

        var origin = NSPoint(
            x: anchor.midX - size.width / 2,
            y: anchor.minY - bodySize.height - margin - 8
        )
        origin.x = min(max(origin.x, visibleFrame.minX + 8), visibleFrame.maxX - size.width - 8)
        origin.y = min(max(origin.y, visibleFrame.minY + 8), visibleFrame.maxY - size.height - 8)

        setFrame(NSRect(origin: origin, size: size), display: true, animate: false)
        containerView.frame = NSRect(origin: NSPoint(x: margin, y: margin), size: bodySize)
        let scale = screen?.backingScaleFactor ?? backingScaleFactor
        shadowBackdrop.updateGeometry(
            in: size,
            rects: [(containerView.frame, theme.modeHint.cornerRadius)],
            scale: scale
        )
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        orderFrontRegardless()

        hideTimer?.invalidate()
        hideTimer = nil
        hideTimer = Timer.scheduledTimer(withTimeInterval: theme.modeHint.duration, repeats: false) { [weak self] _ in
            self?.orderOut(nil)
        }
    }

    override func orderOut(_ sender: Any?) {
        hideTimer?.invalidate()
        hideTimer = nil
        super.orderOut(sender)
    }

    private func configure() {
        isFloatingPanel = true
        level = .popUpMenu
        isOpaque = false
        backgroundColor = .clear
        isMovable = false
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        containerView.wantsLayer = true
        containerView.layer?.masksToBounds = true
        backdrop.attach(to: containerView, content: panelContent, imageGravity: .center)

        outlineLabel.setAccessibilityElement(false)
        for textField in [outlineLabel, label] {
            textField.alignment = .center
            textField.translatesAutoresizingMaskIntoConstraints = false
            panelContent.addSubview(textField)
            NSLayoutConstraint.activate([
                textField.centerXAnchor.constraint(equalTo: panelContent.centerXAnchor),
                textField.centerYAnchor.constraint(equalTo: panelContent.centerYAnchor),
            ])
        }

        rootView.wantsLayer = true
        rootView.layer?.backgroundColor = NSColor.clear.cgColor
        rootView.addSubview(shadowBackdrop)
        rootView.addSubview(containerView)
        contentView = rootView
    }

    private func apply(_ theme: ImeTheme) {
        hasShadow = false
        let followsPanel = theme.modeHintFollowsPanel
        let material: CandidatePanelMaterial = followsPanel ? (theme.panel.material ?? .flat) : .flat
        let ink = theme.modeHint.foreground
        let needsDarkGlass = GlassBackdropPolicy.requiresDarkGlass(
            isLiquidMaterial: material == .liquid,
            isLightScheme: theme.ui.effectiveColorScheme == .light,
            foregroundRed: ink.red,
            foregroundGreen: ink.green,
            foregroundBlue: ink.blue
        )
        backdrop.apply(followsPanel ? theme.panel.backgroundImage : nil,
                       fill: theme.modeHint.background, material: material,
                       radius: theme.modeHint.cornerRadius, scheme: needsDarkGlass ? .dark : theme.ui.effectiveColorScheme,
                       showsGlassRim: theme.modeHint.borderWidth == 0, strongGlassTint: needsDarkGlass)
        backdrop.finish(followsPanel ? ThemeGradient(theme.modeHint.backgroundGradient, theme.modeHint.backgroundGradientAngle) : nil,
                        highlight: followsPanel ? theme.modeHint.highlightColor : nil,
                        radius: theme.modeHint.cornerRadius, borderWidth: theme.modeHint.borderWidth)
        let shadow = theme.modeHint.shadowStyle
        shadowBackdrop.configure(style: shadow, enabled: theme.modeHint.shadow, liquidGlassScheme: backdrop.nativeGlassScheme)
        containerView.layer?.masksToBounds = !backdrop.usesNativeGlass
        containerView.layer?.borderColor = theme.modeHint.borderColor.cgColor
        containerView.layer?.borderWidth = theme.modeHint.borderWidth
        containerView.layer?.cornerRadius = theme.modeHint.cornerRadius
    }
}

extension NSScreen {
    static func screen(containing rect: NSRect) -> NSScreen? {
        guard rect.isUsableTextInputRect else {
            return nil
        }
        let lookup = rect.textInputLookupRect
        return screens.first {
            $0.frame.intersects(lookup) || $0.frame.contains(NSPoint(x: rect.minX, y: rect.minY))
        }
    }
}
