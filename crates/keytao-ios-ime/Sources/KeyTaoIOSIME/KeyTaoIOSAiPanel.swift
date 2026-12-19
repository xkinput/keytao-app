import UIKit

struct KeyTaoIOSAiSource: Equatable {
    let text: String
    let selected: Bool
    let before: String
    let after: String

    static func latestSentence(_ before: String) -> String {
        let terminal = "。！？!?；;."
        let end = before.lastIndex { !$0.isWhitespace } ?? before.startIndex
        let content = before.isEmpty ? before[...] : before[...end]
        let boundary = content.lastIndex { !terminal.contains($0) }.flatMap { last in
            content[...last].lastIndex { terminal.contains($0) || $0.isNewline }
        }
        let start = boundary.map { before.index(after: $0) } ?? before.startIndex
        return String(before[start...].drop(while: \.isWhitespace))
    }
}

@MainActor
final class KeyTaoIOSAiPanel: UIView {
    private let stack = UIStackView()
    private let divider = UIView()
    private let capture: () -> KeyTaoIOSAiSource?
    private let write: (KeyTaoIOSAiSource, String, Bool) -> Bool
    private let hasFullAccess: () -> Bool
    private let modeChanged: () -> Void
    private let openSubscription: (String) -> Void
    private let close: () -> Void
    private var theme: KeyTaoImeTheme
    private let languages = [
        ("en", "英语"), ("zh", "中文"), ("ja", "日语"), ("ko", "韩语"),
        ("fr", "法语"), ("de", "德语"), ("es", "西班牙语"), ("ru", "俄语"),
    ]
    private let styles = [("natural", "自然"), ("formal", "正式"), ("concise", "精简"), ("friendly", "友好")]
    private var translates = false
    private var target = "en"
    private var style = "natural"
    private var source: KeyTaoIOSAiSource?
    private var result: AiTransformResult?
    private var status = ""
    private var subscription: (label: String, reason: String)?
    private var request: URLSessionDataTask?
    private var pendingRefresh: DispatchWorkItem?
    private var generation = 0
    private(set) var live = false
    private var stackTop: NSLayoutConstraint?
    private var stackBottom: NSLayoutConstraint?
    private var stackLeading: NSLayoutConstraint?
    private var stackTrailing: NSLayoutConstraint?

    init(
        theme: KeyTaoImeTheme,
        capture: @escaping () -> KeyTaoIOSAiSource?,
        write: @escaping (KeyTaoIOSAiSource, String, Bool) -> Bool,
        hasFullAccess: @escaping () -> Bool,
        modeChanged: @escaping () -> Void,
        openSubscription: @escaping (String) -> Void,
        close: @escaping () -> Void
    ) {
        self.theme = theme
        self.capture = capture
        self.write = write
        self.hasFullAccess = hasFullAccess
        self.modeChanged = modeChanged
        self.openSubscription = openSubscription
        self.close = close
        super.init(frame: .zero)
        clipsToBounds = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        divider.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        addSubview(divider)
        let leading = stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8)
        let trailing = stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8)
        let top = stack.topAnchor.constraint(equalTo: topAnchor, constant: 6)
        let bottom = stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8)
        stackLeading = leading
        stackTrailing = trailing
        stackTop = top
        stackBottom = bottom
        NSLayoutConstraint.activate([
            leading, trailing, top, bottom,
            divider.leadingAnchor.constraint(equalTo: leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: bottomAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1.0 / UIScreen.main.scale),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func open() { load() }

    func updateTheme(_ theme: KeyTaoImeTheme) {
        self.theme = theme
        render()
    }

    func editorChanged() {
        guard live else { return }
        pendingRefresh?.cancel()
        let refresh = DispatchWorkItem { [weak self] in self?.load(force: false) }
        pendingRefresh = refresh
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55, execute: refresh)
    }

    func cancel() {
        generation += 1
        pendingRefresh?.cancel()
        request?.cancel()
    }

    private func load(force: Bool = true) {
        let next = capture()
        if !force && next == source { return }
        cancel()
        source = next
        result = nil
        subscription = nil
        status = hasFullAccess()
            ? (next == nil ? "请选择文字或输入一句话" : "处理中…")
            : "请在系统设置中允许 KeyTao 完全访问"
        render()
        guard hasFullAccess(), let next else { return }
        let revision = generation
        request = KeyTaoIOSCloudPredictionClient.shared.transform(
            mode: translates ? "translate" : "polish",
            text: next.text,
            targetLang: translates ? target : nil,
            style: translates ? nil : style,
            hasFullAccess: hasFullAccess()
        ) { [weak self] response in
            guard let self, generation == revision else { return }
            switch response {
            case .success(let value):
                result = value
                status = ""
            case .failure(let error):
                status = error.guidance?.message ?? error.message
                if let action = error.guidance?.action, let code = error.code {
                    subscription = (action, code)
                }
            }
            render()
        }
    }

    private func apply(replace: Bool) {
        guard let source, let result else { return }
        if write(source, result.result, replace) {
            close()
        } else {
            cancel()
            self.result = nil
            status = "编辑位置已变化，请重试"
            render()
        }
    }

    private func setLive(_ value: Bool) {
        live = value
        modeChanged()
        if value {
            translates = true
            load()
        } else {
            render()
        }
    }

    private struct Palette {
        let panelBg: UIColor
        let liveBarBg: UIColor
        let cardBg: UIColor
        let cardBorder: UIColor
        let foreground: UIColor
        let muted: UIColor
        let buttonBg: UIColor
        let buttonBorder: UIColor
        let accentBg: UIColor
        let accentFg: UIColor
        let hairline: UIColor
        let buttonRadius: CGFloat
        let cardRadius: CGFloat
    }

    private func palette() -> Palette {
        let keyboard = theme.mobile.keyboard
        let bar = theme.mobile.candidateBar
        let toolbar = keyboard.toolbar
        let fallbackBase = theme.mobile.isDark
            ? KeyTaoRgba(red: 28, green: 30, blue: 38, alpha: 255)
            : KeyTaoRgba(red: 236, green: 239, blue: 244, alpha: 255)
        let keyboardBase = KeyTaoColorMath.compositeOver(keyboard.background.rgba, background: fallbackBase)
        let pageBase = KeyTaoColorMath.compositeOver(keyboard.pageBackground.rgba, background: keyboardBase)
        let liveBase = KeyTaoColorMath.compositeOver(bar.background.rgba, background: keyboardBase)
        let cardBase = KeyTaoColorMath.compositeOver(keyboard.key.background.rgba, background: pageBase)
        let buttonBase = KeyTaoColorMath.compositeOver(toolbar.buttonBackground.rgba, background: pageBase)
        let fg = bar.foreground.alpha > 0 ? bar.foreground.uiColor : keyboard.key.foreground.uiColor
        let accentBg = bar.selectedBackground.alpha > 0
            ? bar.selectedBackground.uiColor
            : (theme.ui.accentColor?.uiColor ?? UIColor.systemBlue)
        let accentFg = bar.selectedForeground.alpha > 0
            ? bar.selectedForeground.uiColor
            : UIColor.white
        let borderColor = toolbar.buttonBorderColor.alpha > 0
            ? toolbar.buttonBorderColor.uiColor
            : fg.withAlphaComponent(0.14)
        let cardBorder = keyboard.key.borderColor.alpha > 0
            ? keyboard.key.borderColor.uiColor
            : fg.withAlphaComponent(0.14)
        return Palette(
            panelBg: pageBase.uiColor,
            liveBarBg: liveBase.uiColor,
            cardBg: cardBase.uiColor,
            cardBorder: cardBorder,
            foreground: fg,
            muted: fg.withAlphaComponent(0.62),
            buttonBg: buttonBase.uiColor,
            buttonBorder: borderColor,
            accentBg: accentBg,
            accentFg: accentFg,
            hairline: fg.withAlphaComponent(0.12),
            buttonRadius: max(8, toolbar.buttonCornerRadius),
            cardRadius: max(10, keyboard.key.cornerRadius)
        )
    }

    private func render() {
        let colors = palette()
        overrideUserInterfaceStyle = theme.mobile.isDark ? .dark : .light
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        backgroundColor = live ? colors.liveBarBg : colors.panelBg
        divider.backgroundColor = colors.hairline
        divider.isHidden = !live

        stackLeading?.constant = live ? 8 : 10
        stackTrailing?.constant = live ? -8 : -10
        stackTop?.constant = live ? 0 : 8
        stackBottom?.constant = live ? 0 : -8

        stack.axis = live ? .horizontal : .vertical
        stack.spacing = live ? 6 : 7
        stack.alignment = live ? .center : .fill

        if live {
            let dismiss = iconButton(systemName: "xmark", accessibilityLabel: "关闭边打边译", colors: colors, action: close)
            let modePill = pillButton("译→" + target.uppercased(), selected: false, prominent: false, compact: true, colors: colors) { [weak self] in
                self?.setLive(false)
            }
            let preview = UILabel()
            preview.font = .systemFont(ofSize: 13, weight: result == nil ? .regular : .medium)
            preview.textColor = result == nil ? colors.muted : colors.foreground
            preview.text = result?.result ?? status
            preview.numberOfLines = 1
            preview.lineBreakMode = .byTruncatingTail
            preview.setContentHuggingPriority(.defaultLow, for: .horizontal)
            preview.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            let action: UIButton = subscription.map { entry in
                pillButton(entry.label, selected: true, prominent: true, compact: true, colors: colors) { [weak self] in
                    self?.openSubscription(entry.reason)
                }
            } ?? (result == nil
                ? pillButton("翻译", selected: false, prominent: false, compact: true, colors: colors) { [weak self] in self?.load() }
                : pillButton("替换上屏", selected: true, prominent: true, compact: true, colors: colors) { [weak self] in self?.apply(replace: true) })

            for view in [dismiss, modePill, preview, action] as [UIView] {
                stack.addArrangedSubview(view)
            }
            return
        }

        // Header bar: Back + Mode Switch + Live Translate toggle
        let back = pillButton("← 返回", selected: false, prominent: false, compact: true, colors: colors, action: close)
        let polishBtn = pillButton("润色", selected: !translates, prominent: false, compact: true, colors: colors) { [weak self] in
            self?.selectMode(false)
        }
        let translateBtn = pillButton("翻译", selected: translates, prominent: false, compact: true, colors: colors) { [weak self] in
            self?.selectMode(true)
        }
        let spacer = UIView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let liveBtn = pillButton("边打边译", selected: false, prominent: false, compact: true, colors: colors) { [weak self] in
            self?.setLive(true)
        }
        let headerRow = UIStackView(arrangedSubviews: [back, polishBtn, translateBtn, spacer, liveBtn])
        headerRow.axis = .horizontal
        headerRow.alignment = .center
        headerRow.spacing = 6
        headerRow.heightAnchor.constraint(equalToConstant: 32).isActive = true
        stack.addArrangedSubview(headerRow)

        // Style / Language option strip
        addScrollRow((translates ? languages : styles).map { id, name in
            pillButton(
                id == "en" ? "英语 EN" : name,
                selected: id == (translates ? target : style),
                prominent: false,
                compact: true,
                colors: colors
            ) { [weak self] in
                guard let self else { return }
                if translates { target = id } else { style = id }
                load()
            }
        })

        // Preview Card
        let card = UIView()
        card.backgroundColor = colors.cardBg
        card.layer.cornerRadius = colors.cardRadius
        card.layer.borderWidth = 1.0 / UIScreen.main.scale
        card.layer.borderColor = colors.cardBorder.cgColor
        card.clipsToBounds = true

        let preview = UIStackView()
        preview.axis = .vertical
        preview.spacing = 6
        if let source {
            let sourceLabel = label("原文  " + source.text, font: .systemFont(ofSize: 12), color: colors.muted)
            sourceLabel.numberOfLines = 2
            sourceLabel.lineBreakMode = .byTruncatingTail
            preview.addArrangedSubview(sourceLabel)

            let line = UIView()
            line.backgroundColor = colors.hairline
            line.heightAnchor.constraint(equalToConstant: 1.0 / UIScreen.main.scale).isActive = true
            preview.addArrangedSubview(line)
        }
        if translates, let language = result?.detectedLang, !language.isEmpty {
            let code = language.split(separator: "-").first?.lowercased()
            let detected = languages.first { $0.0 == code }?.1 ?? language
            let destination = languages.first { $0.0 == target }?.1 ?? target
            preview.addArrangedSubview(label("自动检测：\(detected) → \(destination)", font: .systemFont(ofSize: 11), color: colors.muted))
        }
        let outputLabel = label(
            result?.result ?? status,
            font: .systemFont(ofSize: 14, weight: result == nil ? .regular : .medium),
            color: result == nil ? colors.muted : colors.foreground
        )
        preview.addArrangedSubview(outputLabel)

        let scroll = UIScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        preview.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(preview)
        card.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: card.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            preview.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 10),
            preview.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -10),
            preview.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 8),
            preview.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -8),
            preview.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -20),
        ])
        stack.addArrangedSubview(card)

        // Bottom Actions
        let replaceBtn = pillButton("替换原文", selected: result != nil, prominent: result != nil, enabled: result != nil, compact: false, colors: colors) { [weak self] in
            self?.apply(replace: true)
        }
        let insertBtn = pillButton("插入", selected: false, prominent: false, enabled: result != nil, compact: false, colors: colors) { [weak self] in
            self?.apply(replace: false)
        }
        let retryOrSub: UIButton = subscription.map { entry in
            pillButton(entry.label, selected: true, prominent: true, compact: false, colors: colors) { [weak self] in
                self?.openSubscription(entry.reason)
            }
        } ?? pillButton("重试", selected: false, prominent: false, compact: false, colors: colors) { [weak self] in
            self?.load()
        }
        let bottomSpacer = UIView()
        bottomSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let actionsRow = UIStackView(arrangedSubviews: [replaceBtn, insertBtn, bottomSpacer, retryOrSub])
        actionsRow.axis = .horizontal
        actionsRow.alignment = .center
        actionsRow.spacing = 8
        actionsRow.heightAnchor.constraint(equalToConstant: 34).isActive = true
        stack.addArrangedSubview(actionsRow)
    }

    private func selectMode(_ translate: Bool) {
        translates = translate
        load()
    }

    private func addScrollRow(_ buttons: [UIButton]) {
        let scroll = UIScrollView()
        scroll.showsHorizontalScrollIndicator = false
        let row = UIStackView(arrangedSubviews: buttons)
        row.spacing = 6
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            row.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            row.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            row.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
            scroll.heightAnchor.constraint(equalToConstant: 30),
        ])
        stack.addArrangedSubview(scroll)
    }

    private func label(_ text: String, font: UIFont, color: UIColor) -> UILabel {
        let label = UILabel()
        label.font = font
        label.textColor = color
        label.numberOfLines = 0
        label.text = text
        return label
    }

    private func iconButton(
        systemName: String,
        accessibilityLabel: String,
        colors: Palette,
        action: @escaping () -> Void
    ) -> UIButton {
        var config = UIButton.Configuration.filled()
        config.image = UIImage(systemName: systemName, withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold))
        config.baseForegroundColor = colors.foreground
        config.baseBackgroundColor = colors.buttonBg
        config.cornerStyle = .capsule
        config.contentInsets = .zero
        config.background.strokeColor = colors.buttonBorder
        config.background.strokeWidth = 1.0 / UIScreen.main.scale
        let btn = UIButton(configuration: config, primaryAction: UIAction { _ in action() })
        btn.accessibilityLabel = accessibilityLabel
        btn.setContentHuggingPriority(.required, for: .horizontal)
        btn.setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            btn.widthAnchor.constraint(equalToConstant: 26),
            btn.heightAnchor.constraint(equalToConstant: 26),
        ])
        return btn
    }

    private func pillButton(
        _ text: String,
        selected: Bool,
        prominent: Bool,
        enabled: Bool = true,
        compact: Bool,
        colors: Palette,
        action: @escaping () -> Void
    ) -> UIButton {
        var configuration = UIButton.Configuration.filled()
        configuration.title = text
        configuration.contentInsets = compact
            ? NSDirectionalEdgeInsets(top: 5, leading: 10, bottom: 5, trailing: 10)
            : NSDirectionalEdgeInsets(top: 6, leading: 14, bottom: 6, trailing: 14)
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = .systemFont(ofSize: compact ? 12.5 : 13, weight: (selected || prominent) ? .semibold : .medium)
            return attributes
        }
        configuration.baseForegroundColor = selected ? colors.accentFg : colors.foreground
        configuration.baseBackgroundColor = selected ? colors.accentBg : colors.buttonBg
        configuration.background.cornerRadius = colors.buttonRadius
        if !selected {
            configuration.background.strokeColor = colors.buttonBorder
            configuration.background.strokeWidth = 1.0 / UIScreen.main.scale
        }
        let button = UIButton(configuration: configuration, primaryAction: UIAction { _ in action() })
        button.isEnabled = enabled
        button.alpha = enabled ? 1.0 : 0.42
        if selected { button.accessibilityTraits.insert(.selected) }
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        return button
    }
}
