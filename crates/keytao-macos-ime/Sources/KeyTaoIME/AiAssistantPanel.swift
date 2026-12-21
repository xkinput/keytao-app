import Carbon
import Cocoa
import CKeytaoCore

final class AiAssistantPanel: NSPanel, NSTextViewDelegate {
    private struct Reply: Decodable {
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

    private static let styles = ["natural", "formal", "concise", "friendly"]
    private static let languages = ["en", "zh", "ja", "ko", "fr", "de", "es", "ru"]
    private static let languageNames = ["英语", "中文", "日语", "韩语", "法语", "德语", "西班牙语", "俄语"]
    private let backdrop = PanelBackdrop()
    private let root = NSView()
    private let body = NSView()
    private let source = NSTextView()
    private let preview = NSTextView()
    private let mode = NSSegmentedControl(labels: ["润色", "翻译"], trackingMode: .selectOne, target: nil, action: nil)
    private let style = NSSegmentedControl(labels: ["自然", "正式", "精简", "友好"], trackingMode: .selectOne, target: nil, action: nil)
    private let language = NSPopUpButton()
    private let detected = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private lazy var runButton = button("润色", #selector(run))
    private lazy var replaceButton = button("替换原文", #selector(replace))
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
        style.selectedSegment = 0
        language.addItems(withTitles: zip(Self.languageNames, Self.languages).map { name, code in
            "\(name) \(code.uppercased())"
        })
        let saved = UserDefaults.standard.string(forKey: "aiAssistantLanguage") ?? "en"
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

        let close = button("关闭", #selector(dismiss))
        close.setAccessibilityLabel("关闭 AI 助手")
        let title = NSTextField(labelWithString: "AI 润色与翻译")
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        let header = row([title, NSView(), close])
        let options = row([style, language, detected, NSView(), spinner])
        let actions = row([runButton, subscriptionButton, NSView(), copyButton, insertButton, replaceButton])
        subscriptionButton.isHidden = true
        let sourceCard = textCard(source, height: 70)
        let resultCard = textCard(preview, height: 88)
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
        replaceButton.bezelColor = .controlAccentColor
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
        scroll.borderType = .bezelBorder
        text.font = .systemFont(ofSize: 13)
        text.isRichText = false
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
        appearance = NSAppearance(named: theme.ui.effectiveColorScheme == .dark ? .darkAqua : .aqua)
        backdrop.apply(theme.panel.backgroundImage, fill: theme.panel.background, material: theme.panel.material,
                       radius: 16, scheme: theme.ui.effectiveColorScheme, showsGlassRim: true)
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
    }

    @objc private func optionsChanged() {
        UserDefaults.standard.set(mode.selectedSegment, forKey: "aiAssistantMode")
        UserDefaults.standard.set(Self.languages[language.indexOfSelectedItem], forKey: "aiAssistantLanguage")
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
        preview.textColor = .secondaryLabelColor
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
                    self.preview.textColor = .labelColor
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

    private func showFailure(_ reply: Reply?) {
        let guidance: (String, String)? = switch reply?.code {
        case "AUTH_REQUIRED": ("请先登录 KeyTao App。", "前往登录")
        case "TRIAL_AVAILABLE": ("可免费开启 3 天体验。", "开启 3 天试用")
        case "TRIAL_EXHAUSTED": ("体验用量已用完。", "继续订阅使用")
        case "TRIAL_EXPIRED": ("3 天免费体验已结束。", "继续订阅使用")
        case "SUBSCRIPTION_REQUIRED": ("AI 订阅未开通或已到期。", "前往订阅")
        case "DAILY_QUOTA_EXCEEDED": ("今日 AI 额度已用完。", "升级额度")
        case "MONTHLY_QUOTA_EXCEEDED": ("当前周期 AI 额度已用完。", "升级额度")
        default: nil
        }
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

    private static func transform(_ payload: [String: String]) -> Reply? {
        guard let data = try? JSONEncoder().encode(payload) else { return nil }
        return String(decoding: data, as: UTF8.self).withCString { request in
            guard let response = keytao_ai_transform_json(request) else { return nil }
            defer { keytao_string_free(response) }
            return try? JSONDecoder().decode(Reply.self, from: Foundation.Data(String(cString: response).utf8))
        }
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
