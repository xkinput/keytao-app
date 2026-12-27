import Carbon
import Cocoa
import CKeytaoCore

enum AiLiveMode: Int {
    case polish = 0
    case translate = 1
}

private struct AiTransformReply: Decodable {
    struct Data: Decodable {
        let result: String
        let detectedLang: String?
    }

    let ok: Bool
    let data: Data?
    let error: String?
    let code: String?
    let resetAt: String?
}

private enum AiTransformShared {
    static let styles = ["natural", "formal", "concise", "friendly"]
    static let styleNames = ["自然", "正式", "精简", "友好"]
    static let languages = ["en", "zh", "ja", "ko", "fr", "de", "es", "ru"]
    static let languageNames = ["英语", "中文", "日语", "韩语", "法语", "德语", "西班牙语", "俄语"]
    static let languageShorts = ["EN", "中文", "日语", "韩语", "法语", "德语", "西语", "俄语"]

    static func savedLanguage() -> String {
        UserDefaults.standard.string(forKey: "aiAssistantLanguage") ?? "en"
    }

    static func saveLanguage(_ code: String) {
        UserDefaults.standard.set(code, forKey: "aiAssistantLanguage")
    }

    static func savedStyle() -> String {
        UserDefaults.standard.string(forKey: "aiAssistantStyle") ?? "natural"
    }

    static func saveStyle(_ style: String) {
        UserDefaults.standard.set(style, forKey: "aiAssistantStyle")
    }

    static func languageName(for code: String) -> String {
        languages.firstIndex(of: code).map { languageNames[$0] } ?? code
    }

    static func languageShort(for code: String) -> String {
        languages.firstIndex(of: code).map { languageShorts[$0] } ?? code.uppercased()
    }

    static func styleName(for style: String) -> String {
        styles.firstIndex(of: style).map { styleNames[$0] } ?? "自然"
    }

    static func transform(_ payload: [String: String]) -> AiTransformReply? {
        guard let data = try? JSONEncoder().encode(payload) else { return nil }
        return String(decoding: data, as: UTF8.self).withCString { request in
            guard let response = keytao_ai_transform_json(request) else { return nil }
            defer { keytao_string_free(response) }
            return try? JSONDecoder().decode(AiTransformReply.self, from: Foundation.Data(String(cString: response).utf8))
        }
    }

    static func guidance(for reply: AiTransformReply?) -> (String, String)? {
        switch reply?.code {
        case "AUTH_REQUIRED": ("请先登录 KeyTao App。", "前往登录")
        case "UPGRADE_REQUIRED": (reply?.error ?? "当前客户端版本过旧，请升级至最新版 KeyTao App。", "前往更新")
        case "TRIAL_AVAILABLE": ("可免费开启 3 天体验。", "开启 3 天试用")
        case "TRIAL_EXHAUSTED": ("体验用量已用完。", "继续订阅使用")
        case "TRIAL_EXPIRED": ("3 天免费体验已结束。", "继续订阅使用")
        case "SUBSCRIPTION_REQUIRED": ("AI 订阅未开通或已到期。", "前往订阅")
        case "DAILY_QUOTA_EXCEEDED": ("今日 AI 额度已用完。", "升级额度")
        case "MONTHLY_QUOTA_EXCEEDED": ("当前周期 AI 额度已用完。", "升级额度")
        default: nil
        }
    }
}

final class AiAssistantPanel: NSPanel, NSTextViewDelegate {
    private static let styles = AiTransformShared.styles
    private static let languages = AiTransformShared.languages
    private static let languageNames = AiTransformShared.languageNames
    private let backdrop = PanelBackdrop()
    private let root = NSView()
    private let body = NSView()
    private let titleField = NSTextField(labelWithString: "AI 润色与翻译")
    private let source = NSTextView()
    private let preview = NSTextView()
    private var sourceCardView: NSScrollView?
    private var resultCardView: NSScrollView?
    private var currentTheme: ImeTheme = .default
    private let mode = NSSegmentedControl(labels: ["润色", "翻译"], trackingMode: .selectOne, target: nil, action: nil)
    private let style = NSSegmentedControl(labels: ["自然", "正式", "精简", "友好"], trackingMode: .selectOne, target: nil, action: nil)
    private let language = NSPopUpButton()
    private let detected = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private lazy var closeButton = button("关闭", #selector(dismiss))
    private lazy var liveModeButton = button("边输边润色", #selector(switchToLive))
    private lazy var runButton = button("润色", #selector(run))
    private lazy var replaceButton = button("替换原文 ⌃↩", #selector(replace))
    private lazy var insertButton = button("插入", #selector(insert))
    private lazy var copyButton = button("复制", #selector(copyResult))
    private lazy var subscriptionButton = button("订阅", #selector(openSubscription))
    private var subscriptionReason: String?
    private var requestID = UUID()
    private var result: String?
    private var canReplace = false
    private var canInsert = false
    private var restoringFocus = false
    private var applyToHost: ((String, Bool, Bool, @escaping (String?) -> Void) -> Void)?
    var escapeImeState: (() -> (hasComposition: Bool, hasVisiblePopup: Bool))?
    var dismissImePopup: (() -> Void)?
    var onDismiss: (() -> Void)?
    var onSwitchToLive: ((AiLiveMode) -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    var isApplying: Bool { restoringFocus }

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 420, height: 324),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .popUpMenu
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        root.wantsLayer = true
        root.layer?.cornerRadius = 16
        root.layer?.masksToBounds = true
        contentView = root
        backdrop.attach(to: root, content: body)

        mode.selectedSegment = UserDefaults.standard.integer(forKey: "aiAssistantMode") == 1 ? 1 : 0
        let savedStyle = AiTransformShared.savedStyle()
        style.selectedSegment = Self.styles.firstIndex(of: savedStyle) ?? 0
        language.addItems(withTitles: zip(Self.languageNames, Self.languages).map { name, code in
            "\(name) \(code.uppercased())"
        })
        let saved = AiTransformShared.savedLanguage()
        language.selectItem(at: Self.languages.firstIndex(of: saved) ?? 0)
        for control in [mode, style, language] {
            control.target = self
            control.action = #selector(optionsChanged)
        }
        source.delegate = self
        source.setAccessibilityLabel("原文")
        preview.isEditable = false
        preview.setAccessibilityLabel("AI 结果")
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        detected.font = .systemFont(ofSize: 11)
        detected.textColor = .secondaryLabelColor

        closeButton.setAccessibilityLabel("关闭 AI 助手")
        titleField.font = .systemFont(ofSize: 15, weight: .semibold)
        let header = row([titleField, NSView(), liveModeButton, closeButton])
        let options = row([style, language, detected, NSView(), spinner])
        let actions = row([runButton, subscriptionButton, NSView(), copyButton, insertButton, replaceButton])
        subscriptionButton.isHidden = true
        let sourceCard = textCard(source, height: 70)
        let resultCard = textCard(preview, height: 88)
        sourceCardView = sourceCard
        resultCardView = resultCard
        let stack = NSStackView(views: [header, mode, sourceCard, options, resultCard, actions])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: body.topAnchor, constant: 14),
        ] + [header, sourceCard, options, resultCard, actions].map {
            $0.widthAnchor.constraint(equalTo: stack.widthAnchor)
        })
        applyTheme(.default)
    }

    private func resolvedAccentColor(_ theme: ImeTheme) -> NSColor {
        if let accent = theme.ui.accentColor, accent.alpha >= 120 { return accent.nsColor }
        if theme.candidate.selectedBorderColor.alpha >= 120 { return theme.candidate.selectedBorderColor.nsColor }
        if theme.candidate.selectedLabelColor.alpha >= 120 { return theme.candidate.selectedLabelColor.nsColor }
        if theme.candidate.selectedBackground.alpha >= 120 { return theme.candidate.selectedBackground.nsColor }
        return theme.candidate.foreground.nsColor
    }

    private func resolvedCardSurface(_ theme: ImeTheme) -> NSColor {
        if theme.candidate.background.alpha >= 24 { return theme.candidate.background.nsColor }
        if theme.candidate.hoverBackground.alpha >= 24 {
            return theme.candidate.hoverBackground.nsColor.withAlphaComponent(0.75)
        }
        return theme.candidate.foreground.nsColor.withAlphaComponent(
            theme.ui.effectiveColorScheme == .dark ? 0.08 : 0.05
        )
    }

    private func applyTheme(_ theme: ImeTheme) {
        currentTheme = theme
        let radius = max(12, theme.panel.cornerRadius)
        appearance = NSAppearance(named: theme.ui.effectiveColorScheme == .dark ? .darkAqua : .aqua)
        root.layer?.cornerRadius = radius
        root.layer?.borderColor = theme.panel.borderColor.alpha > 0 ? theme.panel.borderColor.cgColor : nil
        root.layer?.borderWidth = theme.panel.borderColor.alpha > 0 ? max(0.5, theme.panel.borderWidth) : 0
        backdrop.apply(
            theme.panel.backgroundImage,
            fill: theme.panel.background,
            material: theme.panel.material,
            radius: radius,
            scheme: theme.ui.effectiveColorScheme,
            showsGlassRim: true
        )

        let fg = theme.candidate.foreground.nsColor
        let muted = theme.candidate.commentColor.alpha > 0
            ? theme.candidate.commentColor.nsColor
            : fg.withAlphaComponent(0.65)
        let accent = resolvedAccentColor(theme)
        let selectedBg = theme.candidate.selectedBackground.alpha > 0
            ? theme.candidate.selectedBackground.nsColor
            : accent
        let cardSurface = resolvedCardSurface(theme)
        let cardBorder = theme.panel.borderColor.alpha > 0
            ? theme.panel.borderColor.cgColor
            : fg.withAlphaComponent(0.16).cgColor
        let cardRadius = max(6, theme.candidate.cornerRadius)

        titleField.textColor = fg
        detected.textColor = muted
        source.drawsBackground = false
        source.textColor = fg
        source.insertionPointColor = theme.candidate.preeditCaretColor.alpha > 0
            ? theme.candidate.preeditCaretColor.nsColor
            : accent
        preview.drawsBackground = false
        preview.textColor = result != nil ? fg : muted

        for card in [sourceCardView, resultCardView].compactMap({ $0 }) {
            card.drawsBackground = true
            card.backgroundColor = cardSurface
            card.wantsLayer = true
            card.layer?.cornerRadius = cardRadius
            card.layer?.borderColor = cardBorder
            card.layer?.borderWidth = max(0.5, theme.panel.borderWidth)
            card.layer?.masksToBounds = true
        }

        mode.selectedSegmentBezelColor = selectedBg
        style.selectedSegmentBezelColor = selectedBg
        replaceButton.bezelColor = accent
        subscriptionButton.bezelColor = accent
        liveModeButton.contentTintColor = accent
        closeButton.contentTintColor = theme.navigation.foreground.alpha > 0
            ? theme.navigation.foreground.nsColor
            : muted
    }

    private func row(_ views: [NSView]) -> NSStackView {
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        return row
    }

    private func button(_ title: String, _ action: Selector) -> NSButton {
        NSButton(title: title, target: self, action: action)
    }

    private func textCard(_ text: NSTextView, height: CGFloat) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        text.font = .systemFont(ofSize: 13)
        text.isRichText = false
        text.drawsBackground = false
        text.textContainerInset = NSSize(width: 7, height: 6)
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        scroll.documentView = text
        scroll.heightAnchor.constraint(equalToConstant: height).isActive = true
        return scroll
    }

    func show(text: String, canReplace: Bool, canInsert: Bool, theme: ImeTheme, near anchor: NSRect,
              apply: @escaping (String, Bool, Bool, @escaping (String?) -> Void) -> Void) {
        source.string = text
        self.canReplace = canReplace
        self.canInsert = canInsert
        applyToHost = apply
        applyTheme(theme)
        let usableAnchor = anchor.isUsableTextInputRect ? anchor : NSRect(origin: NSEvent.mouseLocation, size: .zero)
        if let screen = NSScreen.screen(containing: usableAnchor) ?? NSScreen.main {
            let area = screen.visibleFrame.insetBy(dx: 8, dy: 8)
            let x = min(max(usableAnchor.minX, area.minX), area.maxX - frame.width)
            let below = usableAnchor.minY - frame.height - 8
            let y = below >= area.minY ? below : min(usableAnchor.maxY + 8, area.maxY - frame.height)
            setFrameOrigin(NSPoint(x: x, y: max(y, area.minY)))
        }
        makeFirstResponder(nil)
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        orderFrontRegardless()
        updateOptions()
        run()
        if text.isEmpty {
            makeKey()
            makeFirstResponder(source)
        }
    }

    static func isToggle(_ event: NSEvent) -> Bool {
        event.keyCode == kVK_ANSI_A &&
            event.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.control, .option]
    }

    func handleShortcut(_ event: NSEvent) -> Bool {
        guard isVisible, event.type == .keyDown else { return false }
        if Self.isToggle(event) {
            if !event.isARepeat { dismiss() }
            return true
        }
        if event.keyCode == kVK_Escape {
            let imeState = escapeImeState?() ?? (hasComposition: false, hasVisiblePopup: false)
            let hasExternalMarked = firstResponder === source && source.hasMarkedText()
            switch InlineCorrection.aiPanelEscapeAction(
                hasComposition: imeState.hasComposition,
                hasVisibleImePopup: imeState.hasVisiblePopup,
                hasExternalMarkedText: hasExternalMarked,
                isRepeat: event.isARepeat
            ) {
            case .forwardToIme:
                return false
            case .dismissImePopup:
                dismissImePopup?()
                return true
            case .dismissPanel:
                dismiss()
                return true
            case .ignore:
                return true
            }
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard event.keyCode == kVK_Return || event.keyCode == kVK_ANSI_KeypadEnter else { return false }
        if flags == [.control], replaceButton.isEnabled {
            replace()
            return true
        }
        if flags == [.command], firstResponder === source {
            run()
            return true
        }
        if (flags.isEmpty && firstResponder !== source) || flags == [.command], replaceButton.isEnabled {
            replace()
            return true
        }
        return false
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.command] {
            if firstResponder === source {
                switch Int(event.keyCode) {
                case kVK_ANSI_V: source.paste(nil); return
                case kVK_ANSI_C: source.copy(nil); return
                case kVK_ANSI_X: source.cut(nil); return
                case kVK_ANSI_A: source.selectAll(nil); return
                case kVK_ANSI_Z: source.undoManager?.undo(); return
                default: break
                }
            } else if firstResponder === preview {
                switch Int(event.keyCode) {
                case kVK_ANSI_C: preview.copy(nil); return
                case kVK_ANSI_A: preview.selectAll(nil); return
                default: break
                }
            }
        }
        if !handleShortcut(event) { super.sendEvent(event) }
    }

    @objc func dismiss() {
        requestID = UUID()
        restoringFocus = false
        source.string = ""
        preview.string = ""
        result = nil
        applyToHost = nil
        orderOut(nil)
        onDismiss?()
    }

    func textDidChange(_ notification: Notification) {
        clearResult(prompt: "点击\(actionTitle)生成结果")
    }

    private var translating: Bool { mode.selectedSegment == 1 }
    private var actionTitle: String { translating ? "翻译" : "润色" }

    private func updateOptions() {
        style.isHidden = translating
        language.isHidden = !translating
        liveModeButton.title = translating ? "边输边译" : "边输边润色"
    }

    @objc private func switchToLive() {
        let targetMode: AiLiveMode = translating ? .translate : .polish
        let handler = onSwitchToLive
        dismiss()
        handler?(targetMode)
    }

    @objc private func optionsChanged() {
        UserDefaults.standard.set(mode.selectedSegment, forKey: "aiAssistantMode")
        AiTransformShared.saveLanguage(Self.languages[language.indexOfSelectedItem])
        AiTransformShared.saveStyle(Self.styles[style.selectedSegment])
        updateOptions()
        run()
    }

    private func clearResult(prompt: String) {
        subscriptionButton.isHidden = true
        requestID = UUID()
        result = nil
        detected.stringValue = ""
        spinner.stopAnimation(nil)
        preview.string = prompt
        preview.textColor = currentTheme.candidate.commentColor.alpha > 0
            ? currentTheme.candidate.commentColor.nsColor
            : currentTheme.candidate.foreground.nsColor.withAlphaComponent(0.65)
        runButton.title = actionTitle
        updateActions()
    }

    private func updateActions() {
        replaceButton.isEnabled = result != nil && canReplace && !restoringFocus
        replaceButton.isHidden = !canReplace
        insertButton.isEnabled = result != nil && canInsert && !restoringFocus
        copyButton.isEnabled = result != nil && !restoringFocus
        runButton.isEnabled = !source.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @objc private func run() {
        let text = source.string
        clearResult(prompt: "输入或粘贴原文")
        guard runButton.isEnabled else { return }
        guard text.unicodeScalars.count <= 500 else {
            preview.string = "请输入 1–500 个字符。"
            return
        }
        let payload = translating
            ? ["mode": "translate", "text": text, "targetLang": Self.languages[language.indexOfSelectedItem]]
            : ["mode": "polish", "text": text, "style": Self.styles[style.selectedSegment]]
        let id = requestID
        preview.string = "正在\(actionTitle)…"
        spinner.startAnimation(nil)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let reply = Self.transform(payload)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.requestID == id, self.isVisible else { return }
                self.spinner.stopAnimation(nil)
                if let reply, reply.ok, let data = reply.data, !data.result.isEmpty {
                    self.result = data.result
                    self.preview.string = data.result
                    self.preview.textColor = self.currentTheme.candidate.foreground.nsColor
                    if self.translating, let code = data.detectedLang, !code.isEmpty {
                        let name = Self.languages.firstIndex(of: code).map { Self.languageNames[$0] } ?? code
                        self.detected.stringValue = "自动检测：\(name)"
                    }
                } else {
                    self.showFailure(reply)
                    self.runButton.title = "重试"
                }
                self.updateActions()
            }
        }
    }

    private func showFailure(_ reply: AiTransformReply?) {
        let guidance = AiTransformShared.guidance(for: reply)
        preview.string = guidance?.0 ?? reply?.error ?? "无法读取 AI 结果，请重试。"
        if let value = reply?.resetAt {
            let parser = ISO8601DateFormatter()
            parser.formatOptions.insert(.withFractionalSeconds)
            if let date = parser.date(from: value) ?? ISO8601DateFormatter().date(from: value) {
                preview.string += " 重置时间：\(date.formatted(date: .abbreviated, time: .shortened))"
            }
        }
        subscriptionButton.isHidden = guidance == nil
        subscriptionReason = guidance == nil ? nil : reply?.code
        if let guidance { subscriptionButton.title = guidance.1 }
    }

    @objc private func openSubscription() {
        guard let subscriptionReason else { return }
        var destination = URLComponents(string: "keytao://ime/ai-subscribe")
        destination?.queryItems = [URLQueryItem(name: "reason", value: subscriptionReason)]
        dismiss()
        if let url = destination?.url {
            KeyTaoRuntime.openAppAction(url)
        }
    }

    private static func transform(_ payload: [String: String]) -> AiTransformReply? {
        AiTransformShared.transform(payload)
    }

    @objc private func copyResult() {
        guard let result else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(result, forType: .string)
    }

    @objc private func replace() { apply(replacing: true) }
    @objc private func insert() { apply(replacing: false) }

    private func apply(replacing: Bool) {
        guard let result, let applyToHost, !restoringFocus else { return }
        let wasKey = isKeyWindow
        restoringFocus = true
        orderOut(nil)
        applyToHost(result, replacing, wasKey) { [weak self] error in
            guard let self, self.restoringFocus else { return }
            self.restoringFocus = false
            if let error {
                self.preview.string = error + "\n\n" + result
                if NSApp.isHidden { NSApp.unhideWithoutActivation() }
                self.orderFrontRegardless()
                self.updateActions()
            } else {
                self.dismiss()
            }
        }
    }
}

/// Compact non-activating floating bar for macOS inline Live Translate (⌃⌥T)
/// and Live Polish (⌃⌥P). Follows the user's cursor while typing without
/// stealing keyboard focus, debounces until the user pauses, and replaces the
/// current sentence in-place via ⌃↩ or one click.
final class AiLiveBarPanel: NSPanel {
    struct CapturedSource {
        let text: String
        let selection: NSRange
        let canReplace: Bool
        let apply: (String, @escaping (String?) -> Void) -> Void
    }

    private static let debounceInterval: TimeInterval = 0.90
    private static let barWidth: CGFloat = 468
    private static let minBarHeight: CGFloat = 46
    private static let maxBarHeight: CGFloat = 76

    private let backdrop = PanelBackdrop()
    private let root = NSView()
    private let body = NSView()
    private let modeButton = NSButton(title: "", target: nil, action: nil)
    private let spinner = NSProgressIndicator()
    private let previewLabel = NSTextField(wrappingLabelWithString: "")
    private let actionButton = NSButton(title: "替换 ⌃↩", target: nil, action: nil)
    private let closeButton = NSButton(title: "×", target: nil, action: nil)

    private(set) var liveMode: AiLiveMode = .translate
    private var targetLanguage: String = AiTransformShared.savedLanguage()
    private var polishStyle: String = AiTransformShared.savedStyle()
    private var requestID = UUID()
    private var pendingRefresh: DispatchWorkItem?
    private var currentSource: CapturedSource?
    private var currentResult: String?
    private var lastRequestedText: String?
    private var lastAppliedResult: String?
    private var subscriptionReason: String?
    private var isApplying = false
    private var currentTheme: ImeTheme = .default
    private var lastAnchor: NSRect = .zero
    private var preferAbove = false

    private var captureSource: (() -> CapturedSource?)?
    private var expandHandler: (() -> Void)?
    var onDismiss: (() -> Void)?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    var hasReadyResult: Bool { currentResult != nil && currentSource?.canReplace == true && !isApplying }

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: Self.barWidth, height: Self.minBarHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .popUpMenu
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        root.wantsLayer = true
        root.layer?.cornerRadius = 13
        root.layer?.masksToBounds = true
        contentView = root
        backdrop.attach(to: root, content: body)

        modeButton.bezelStyle = .inline
        modeButton.font = .systemFont(ofSize: 12, weight: .semibold)
        modeButton.target = self
        modeButton.action = #selector(openModeMenu)
        modeButton.setContentHuggingPriority(.required, for: .horizontal)
        modeButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        spinner.style = .spinning
        spinner.controlSize = .mini
        spinner.isIndeterminate = true
        spinner.isDisplayedWhenStopped = false
        spinner.setContentHuggingPriority(.required, for: .horizontal)

        previewLabel.font = .systemFont(ofSize: 13)
        previewLabel.maximumNumberOfLines = 2
        previewLabel.lineBreakMode = .byTruncatingTail
        previewLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        previewLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        actionButton.bezelStyle = .rounded
        actionButton.controlSize = .small
        actionButton.font = .systemFont(ofSize: 12, weight: .medium)
        actionButton.target = self
        actionButton.action = #selector(primaryAction)
        actionButton.setContentHuggingPriority(.required, for: .horizontal)
        actionButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        closeButton.bezelStyle = .inline
        closeButton.isBordered = false
        closeButton.font = .systemFont(ofSize: 14, weight: .medium)
        closeButton.target = self
        closeButton.action = #selector(dismiss)
        closeButton.setAccessibilityLabel("关闭实时 AI 条")
        closeButton.setContentHuggingPriority(.required, for: .horizontal)
        closeButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let row = NSStackView(views: [modeButton, spinner, previewLabel, actionButton, closeButton])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -10),
            row.topAnchor.constraint(equalTo: body.topAnchor, constant: 8),
            row.bottomAnchor.constraint(equalTo: body.bottomAnchor, constant: -8),
        ])
    }

    static func liveToggleMode(_ event: NSEvent) -> AiLiveMode? {
        guard event.type == .keyDown else { return nil }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags == [.control, .option] else { return nil }
        switch Int(event.keyCode) {
        case kVK_ANSI_T: return .translate
        case kVK_ANSI_P: return .polish
        default: return nil
        }
    }

    static func isApplyShortcut(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags == [.control] else { return false }
        return event.keyCode == kVK_Return || event.keyCode == kVK_ANSI_KeypadEnter
    }

    func open(
        mode: AiLiveMode,
        theme: ImeTheme,
        near anchor: NSRect,
        preferAbove: Bool,
        capture: @escaping () -> CapturedSource?,
        expand: @escaping () -> Void
    ) {
        liveMode = mode
        targetLanguage = AiTransformShared.savedLanguage()
        polishStyle = AiTransformShared.savedStyle()
        UserDefaults.standard.set(mode.rawValue, forKey: "aiAssistantMode")
        captureSource = capture
        expandHandler = expand
        lastRequestedText = nil
        lastAppliedResult = nil
        currentSource = nil
        currentResult = nil
        subscriptionReason = nil
        isApplying = false

        applyTheme(theme)
        updateModeButtonTitle()
        setIdlePrompt()
        reposition(near: anchor, preferAbove: preferAbove)
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        orderFrontRegardless()
        triggerRefresh(force: true)
    }

    private var livePrimaryTextColor: NSColor {
        currentTheme.candidate.foreground.nsColor
    }

    private var liveMutedTextColor: NSColor {
        currentTheme.candidate.commentColor.alpha > 0
            ? currentTheme.candidate.commentColor.nsColor
            : currentTheme.candidate.foreground.nsColor.withAlphaComponent(0.65)
    }

    private func liveAccentColor(_ theme: ImeTheme) -> NSColor {
        if let accent = theme.ui.accentColor, accent.alpha >= 120 { return accent.nsColor }
        if theme.candidate.selectedBorderColor.alpha >= 120 { return theme.candidate.selectedBorderColor.nsColor }
        if theme.candidate.selectedLabelColor.alpha >= 120 { return theme.candidate.selectedLabelColor.nsColor }
        if theme.candidate.selectedBackground.alpha >= 120 { return theme.candidate.selectedBackground.nsColor }
        return theme.candidate.foreground.nsColor
    }

    func applyTheme(_ theme: ImeTheme) {
        currentTheme = theme
        let radius = max(10, theme.panel.cornerRadius)
        appearance = NSAppearance(named: theme.ui.effectiveColorScheme == .dark ? .darkAqua : .aqua)
        root.layer?.cornerRadius = radius
        root.layer?.borderColor = theme.panel.borderColor.alpha > 0 ? theme.panel.borderColor.cgColor : nil
        root.layer?.borderWidth = theme.panel.borderColor.alpha > 0 ? max(0.5, theme.panel.borderWidth) : 0
        backdrop.apply(
            theme.panel.backgroundImage,
            fill: theme.panel.background,
            material: theme.panel.material,
            radius: radius,
            scheme: theme.ui.effectiveColorScheme,
            showsGlassRim: true
        )
        let accent = liveAccentColor(theme)
        actionButton.bezelColor = accent
        modeButton.contentTintColor = theme.candidate.selectedLabelColor.alpha >= 120
            ? theme.candidate.selectedLabelColor.nsColor
            : accent
        closeButton.contentTintColor = theme.navigation.foreground.alpha > 0
            ? theme.navigation.foreground.nsColor
            : liveMutedTextColor
        previewLabel.textColor = currentResult != nil ? livePrimaryTextColor : liveMutedTextColor
    }

    func reposition(near anchor: NSRect, preferAbove: Bool) {
        if anchor.isUsableTextInputRect {
            lastAnchor = anchor
        }
        self.preferAbove = preferAbove
        updateFrame()
    }

    func notifyTypingActivity(isComposing: Bool) {
        guard isVisible, !isApplying else { return }
        pendingRefresh?.cancel()
        pendingRefresh = nil
        if isComposing {
            // Cancel any stale in-flight request while the user is composing syllables.
            requestID = UUID()
            spinner.stopAnimation(nil)
            return
        }
        let work = DispatchWorkItem { [weak self] in
            self?.triggerRefresh(force: false)
        }
        pendingRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.debounceInterval, execute: work)
    }

    func notifySentenceBoundaryReset() {
        guard isVisible, !isApplying else { return }
        pendingRefresh?.cancel()
        pendingRefresh = nil
        requestID = UUID()
        spinner.stopAnimation(nil)
        currentSource = nil
        currentResult = nil
        lastRequestedText = nil
        lastAppliedResult = nil
        subscriptionReason = nil
        setIdlePrompt()
    }

    @objc func dismiss() {
        pendingRefresh?.cancel()
        pendingRefresh = nil
        requestID = UUID()
        spinner.stopAnimation(nil)
        currentSource = nil
        currentResult = nil
        lastRequestedText = nil
        lastAppliedResult = nil
        subscriptionReason = nil
        isApplying = false
        captureSource = nil
        expandHandler = nil
        orderOut(nil)
        onDismiss?()
    }

    func applyCurrentResult() {
        guard isVisible, !isApplying, let result = currentResult, let source = currentSource, source.canReplace else {
            return
        }
        isApplying = true
        pendingRefresh?.cancel()
        pendingRefresh = nil
        requestID = UUID()
        spinner.stopAnimation(nil)
        actionButton.isEnabled = false

        source.apply(result) { [weak self] error in
            guard let self else { return }
            self.isApplying = false
            if let error {
                self.previewLabel.stringValue = error
                self.previewLabel.textColor = self.liveMutedTextColor
                self.currentResult = nil
                self.updateActionButton()
                self.updateFrame()
            } else {
                self.lastAppliedResult = result
                self.lastRequestedText = result
                self.currentSource = nil
                self.currentResult = nil
                self.subscriptionReason = nil
                self.previewLabel.stringValue = "已替换 · 继续输入下一句将自动\(self.liveMode == .translate ? "翻译" : "建议润色")"
                self.previewLabel.textColor = self.liveMutedTextColor
                self.updateActionButton()
                self.updateFrame()
            }
        }
    }

    private func updateModeButtonTitle() {
        switch liveMode {
        case .translate:
            modeButton.title = "译→\(AiTransformShared.languageShort(for: targetLanguage)) ▾"
        case .polish:
            modeButton.title = "润色·\(AiTransformShared.styleName(for: polishStyle)) ▾"
        }
    }

    private func setIdlePrompt() {
        spinner.stopAnimation(nil)
        previewLabel.textColor = liveMutedTextColor
        switch liveMode {
        case .translate:
            previewLabel.stringValue = "边输边译已开启 · 停顿后自动译为\(AiTransformShared.languageName(for: targetLanguage))"
        case .polish:
            previewLabel.stringValue = "边输边润色已开启 · 停顿后自动给出\(AiTransformShared.styleName(for: polishStyle))建议"
        }
        updateActionButton()
        updateFrame()
    }

    private func updateActionButton() {
        if let reason = subscriptionReason {
            let title = switch reason {
            case "AUTH_REQUIRED": "前往登录"
            case "UPGRADE_REQUIRED": "前往更新"
            case "TRIAL_AVAILABLE": "开启试用"
            default: "前往订阅"
            }
            actionButton.title = title
            actionButton.isEnabled = true
            actionButton.isHidden = false
            return
        }
        actionButton.title = "替换 ⌃↩"
        actionButton.isHidden = false
        actionButton.isEnabled = hasReadyResult
    }

    private func updateFrame() {
        let textWidth = Self.barWidth - 220
        let measured = previewLabel.sizeThatFits(NSSize(width: max(120, textWidth), height: 48))
        let height = min(Self.maxBarHeight, max(Self.minBarHeight, ceil(measured.height) + 22))
        let size = NSSize(width: Self.barWidth, height: height)
        let anchor = lastAnchor.isUsableTextInputRect
            ? lastAnchor
            : NSRect(origin: NSEvent.mouseLocation, size: .zero)
        let screen = NSScreen.screen(containing: anchor) ?? NSScreen.main
        let area = (screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)).insetBy(dx: 8, dy: 8)
        let x = min(max(anchor.minX, area.minX), area.maxX - size.width)
        let above = anchor.maxY + 10
        let below = anchor.minY - size.height - 10
        let y: CGFloat
        if preferAbove {
            y = above + size.height <= area.maxY ? above : max(below, area.minY)
        } else {
            y = below >= area.minY ? below : min(above, area.maxY - size.height)
        }
        let targetFrame = NSRect(origin: NSPoint(x: x, y: min(max(y, area.minY), area.maxY - size.height)), size: size)
        if frame != targetFrame {
            setFrame(targetFrame, display: true, animate: false)
        }
    }

    private func triggerRefresh(force: Bool) {
        guard isVisible, !isApplying, let captured = captureSource?() else { return }
        let trimmed = captured.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count < 2 {
            if force { setIdlePrompt() }
            return
        }
        if !force && (trimmed == lastRequestedText || trimmed == lastAppliedResult) {
            return
        }
        if trimmed.unicodeScalars.count > 500 {
            previewLabel.stringValue = "当前句超过 500 字符，暂不自动处理"
            previewLabel.textColor = liveMutedTextColor
            currentResult = nil
            updateActionButton()
            updateFrame()
            return
        }

        lastRequestedText = trimmed
        currentSource = captured
        currentResult = nil
        subscriptionReason = nil
        let id = UUID()
        requestID = id

        let mode = liveMode
        let payload: [String: String] = mode == .translate
            ? ["mode": "translate", "text": trimmed, "targetLang": targetLanguage]
            : ["mode": "polish", "text": trimmed, "style": polishStyle]

        spinner.startAnimation(nil)
        previewLabel.textColor = liveMutedTextColor
        previewLabel.stringValue = mode == .translate
            ? "正在译为\(AiTransformShared.languageName(for: targetLanguage))…"
            : "正在生成\(AiTransformShared.styleName(for: polishStyle))润色建议…"
        updateActionButton()
        updateFrame()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let reply = AiTransformShared.transform(payload)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.requestID == id, self.isVisible else { return }
                self.spinner.stopAnimation(nil)
                if let reply, reply.ok, let data = reply.data, !data.result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let output = data.result.trimmingCharacters(in: .whitespacesAndNewlines)
                    if mode == .polish && output == trimmed {
                        self.currentResult = nil
                        self.previewLabel.stringValue = "当前表达已经很通顺，无需修改"
                        self.previewLabel.textColor = self.liveMutedTextColor
                    } else {
                        self.currentResult = output
                        self.previewLabel.stringValue = output
                        self.previewLabel.textColor = self.livePrimaryTextColor
                    }
                } else {
                    let guidance = AiTransformShared.guidance(for: reply)
                    self.currentResult = nil
                    self.subscriptionReason = guidance == nil ? nil : reply?.code
                    self.previewLabel.stringValue = guidance?.0 ?? reply?.error ?? "暂时无法生成建议，请稍后重试"
                    self.previewLabel.textColor = self.liveMutedTextColor
                }
                self.updateActionButton()
                self.updateFrame()
            }
        }
    }

    @objc private func primaryAction() {
        if let reason = subscriptionReason {
            var destination = URLComponents(string: "keytao://ime/ai-subscribe")
            destination?.queryItems = [URLQueryItem(name: "reason", value: reason)]
            dismiss()
            if let url = destination?.url {
                KeyTaoRuntime.openAppAction(url)
            }
            return
        }
        applyCurrentResult()
    }

    @objc private func openModeMenu() {
        let menu = NSMenu()
        let translateItem = NSMenuItem(title: "边输边译 (⌃⌥T)", action: #selector(selectTranslateMode), keyEquivalent: "")
        translateItem.target = self
        translateItem.state = liveMode == .translate ? .on : .off
        menu.addItem(translateItem)

        let polishItem = NSMenuItem(title: "边输边润色 (⌃⌥P)", action: #selector(selectPolishMode), keyEquivalent: "")
        polishItem.target = self
        polishItem.state = liveMode == .polish ? .on : .off
        menu.addItem(polishItem)

        menu.addItem(.separator())

        if liveMode == .translate {
            for (index, code) in AiTransformShared.languages.enumerated() {
                let item = NSMenuItem(
                    title: "目标语言：\(AiTransformShared.languageNames[index]) \(code.uppercased())",
                    action: #selector(selectLanguage(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = code
                item.state = code == targetLanguage ? .on : .off
                menu.addItem(item)
            }
        } else {
            for (index, style) in AiTransformShared.styles.enumerated() {
                let item = NSMenuItem(
                    title: "润色风格：\(AiTransformShared.styleNames[index])",
                    action: #selector(selectStyle(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = style
                item.state = style == polishStyle ? .on : .off
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())
        let expandItem = NSMenuItem(title: "展开完整 AI 面板 (⌃⌥A)", action: #selector(expandFullPanel), keyEquivalent: "")
        expandItem.target = self
        menu.addItem(expandItem)

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: modeButton.bounds.height + 4), in: modeButton)
    }

    @objc private func selectTranslateMode() {
        guard liveMode != .translate else { return }
        liveMode = .translate
        UserDefaults.standard.set(liveMode.rawValue, forKey: "aiAssistantMode")
        lastRequestedText = nil
        updateModeButtonTitle()
        triggerRefresh(force: true)
    }

    @objc private func selectPolishMode() {
        guard liveMode != .polish else { return }
        liveMode = .polish
        UserDefaults.standard.set(liveMode.rawValue, forKey: "aiAssistantMode")
        lastRequestedText = nil
        updateModeButtonTitle()
        triggerRefresh(force: true)
    }

    @objc private func selectLanguage(_ sender: NSMenuItem) {
        guard let code = sender.representedObject as? String, code != targetLanguage else { return }
        targetLanguage = code
        AiTransformShared.saveLanguage(code)
        lastRequestedText = nil
        updateModeButtonTitle()
        triggerRefresh(force: true)
    }

    @objc private func selectStyle(_ sender: NSMenuItem) {
        guard let style = sender.representedObject as? String, style != polishStyle else { return }
        polishStyle = style
        AiTransformShared.saveStyle(style)
        lastRequestedText = nil
        updateModeButtonTitle()
        triggerRefresh(force: true)
    }

    @objc private func expandFullPanel() {
        let handler = expandHandler
        dismiss()
        handler?()
    }
}
