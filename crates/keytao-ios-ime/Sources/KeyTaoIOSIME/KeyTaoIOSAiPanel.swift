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
    private let onLoadingChanged: (Bool) -> Void
    private var theme: KeyTaoImeTheme
    private let languages = [
        ("en", "英语", "EN"), ("zh", "中文", "中文"), ("ja", "日语", "日语"), ("ko", "韩语", "韩语"),
        ("fr", "法语", "法语"), ("de", "德语", "德语"), ("es", "西班牙语", "西语"), ("ru", "俄语", "俄语"),
    ]
    private let styles = [("natural", "自然"), ("formal", "正式"), ("concise", "精简"), ("friendly", "友好")]
    private var translates = false
    private var target = "en"
    private var style = "natural"
    private var source: KeyTaoIOSAiSource?
    private var result: AiTransformResult?
    private var loading = false
    private var copied = false
    private var status = ""
    private var subscription: (label: String, reason: String)?
    private var request: URLSessionDataTask?
    private var pendingRefresh: DispatchWorkItem?
    private var pendingCopyReset: DispatchWorkItem?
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
        close: @escaping () -> Void,
        onLoadingChanged: @escaping (Bool) -> Void = { _ in }
    ) {
        self.theme = theme
        self.capture = capture
        self.write = write
        self.hasFullAccess = hasFullAccess
        self.modeChanged = modeChanged
        self.openSubscription = openSubscription
        self.close = close
        self.onLoadingChanged = onLoadingChanged
        super.init(frame: .zero)
        clipsToBounds = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        divider.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        addSubview(divider)
        let leading = stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10)
        let trailing = stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10)
        let top = stack.topAnchor.constraint(equalTo: topAnchor, constant: 8)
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

    private func setLoading(_ active: Bool) {
        guard loading != active else { return }
        loading = active
        onLoadingChanged(active)
    }

    func cancel() {
        generation += 1
        setLoading(false)
        pendingRefresh?.cancel()
        pendingCopyReset?.cancel()
        request?.cancel()
    }

    private func targetMeta() -> (code: String, name: String, short: String) {
        languages.first { $0.0 == target } ?? ("en", "英语", "EN")
    }

    private func styleName() -> String {
        styles.first { $0.0 == style }?.1 ?? "自然"
    }

    private func load(force: Bool = true) {
        let next = capture()
        if !force && next == source { return }
        cancel()
        source = next
        result = nil
        copied = false
        subscription = nil
        if !hasFullAccess() {
            setLoading(false)
            status = "请在系统设置中允许 KeyTao 完全访问"
            render()
            return
        }
        guard let next else {
            setLoading(false)
            status = live
                ? (translates ? "输入内容自动译为\(targetMeta().name)…" : "输入内容自动生成\(styleName())润色建议…")
                : "先在输入框选中文字，或输入一句话后再使用 AI"
            render()
            return
        }
        setLoading(true)
        status = translates ? "正在译为\(targetMeta().name)…" : "正在生成\(styleName())润色建议…"
        render()
        let revision = generation
        let isLivePolish = live && !translates
        let originalTrimmed = next.text.trimmingCharacters(in: .whitespacesAndNewlines)
        request = KeyTaoIOSCloudPredictionClient.shared.transform(
            mode: translates ? "translate" : "polish",
            text: next.text,
            targetLang: translates ? target : nil,
            style: translates ? nil : style,
            hasFullAccess: hasFullAccess()
        ) { [weak self] response in
            guard let self, generation == revision else { return }
            setLoading(false)
            switch response {
            case .success(let value):
                let outputTrimmed = value.result.trimmingCharacters(in: .whitespacesAndNewlines)
                if isLivePolish && outputTrimmed == originalTrimmed {
                    result = nil
                    status = "当前表达已很通顺，无需修改"
                } else {
                    result = value
                    status = ""
                }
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

    private func copyOutput() {
        guard let text = result?.result, !text.isEmpty else { return }
        UIPasteboard.general.string = text
        copied = true
        pendingCopyReset?.cancel()
        render()
        let reset = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.copied = false
            self.render()
        }
        pendingCopyReset = reset
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: reset)
    }

    private func setLive(_ value: Bool) {
        live = value
        modeChanged()
        if value {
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
        let cardBorderWidth: CGFloat
        let segmentBg: UIColor
        let segmentFg: UIColor
        let segmentBorder: UIColor
        let foreground: UIColor
        let muted: UIColor
        let buttonBg: UIColor
        let buttonFg: UIColor
        let buttonBorder: UIColor
        let disabledButtonBg: UIColor
        let disabledButtonFg: UIColor
        let disabledButtonBorder: UIColor
        let buttonBorderWidth: CGFloat
        let accentBg: UIColor
        let accentFg: UIColor
        let accentBorder: UIColor
        let accentSparkle: UIColor
        let softAccentBg: UIColor
        let softAccentFg: UIColor
        let softAccentBorder: UIColor
        let hairline: UIColor
        let buttonRadius: CGFloat
        let cardRadius: CGFloat
    }

    private func palette() -> Palette {
        let keyboard = theme.mobile.keyboard
        let bar = theme.mobile.candidateBar
        let toolbar = keyboard.toolbar
        let pixel = 1.0 / UIScreen.main.scale
        let fallbackBase = theme.mobile.isDark
            ? KeyTaoRgba(red: 28, green: 30, blue: 38, alpha: 255)
            : KeyTaoRgba(red: 236, green: 239, blue: 244, alpha: 255)
        let keyboardBase = KeyTaoColorMath.compositeOver(keyboard.background.rgba, background: fallbackBase)
        let pageBase = KeyTaoColorMath.compositeOver(keyboard.pageBackground.rgba, background: keyboardBase)
        let liveRaw = toolbar.background.alpha > 0 ? toolbar.background.rgba : bar.background.rgba
        let liveBase = KeyTaoColorMath.compositeOver(liveRaw, background: keyboardBase)
        let cardBase = KeyTaoColorMath.compositeOver(keyboard.key.background.rgba, background: pageBase)

        let rawButtonBg = toolbar.buttonBackground.alpha > 0
            ? toolbar.buttonBackground.rgba
            : (bar.itemBackground.alpha > 0 ? bar.itemBackground.rgba : keyboard.key.background.rgba)
        let buttonBase = KeyTaoColorMath.compositeOver(rawButtonBg, background: pageBase)

        let preferredFg = toolbar.foreground.alpha > 0
            ? toolbar.foreground.rgba
            : (bar.foreground.alpha > 0 ? bar.foreground.rgba : keyboard.key.foreground.rgba)
        let fgRgba = KeyTaoColorMath.readableForeground(
            preferred: preferredFg,
            over: cardBase,
            fallbacks: [bar.foreground.rgba, keyboard.key.foreground.rgba, toolbar.foreground.rgba],
            minRatio: 4.5
        )
        let buttonFgRgba = KeyTaoColorMath.readableForeground(
            preferred: preferredFg,
            over: buttonBase,
            fallbacks: [bar.foreground.rgba, keyboard.key.foreground.rgba, fgRgba],
            minRatio: 4.5
        )
        let rawMuted = bar.commentColor.alpha > 0
            ? bar.commentColor.rgba
            : (keyboard.key.hintForeground.alpha > 0 ? keyboard.key.hintForeground.rgba : fgRgba.withAlpha(158))
        let mutedRgba = KeyTaoColorMath.readableForeground(
            preferred: rawMuted,
            over: cardBase,
            fallbacks: [keyboard.key.hintForeground.rgba, fgRgba.withAlpha(178), fgRgba],
            minRatio: 3.0
        )

        let rawAccentBg: KeyTaoRgba = {
            if toolbar.selectedBackground.alpha > 0 { return toolbar.selectedBackground.rgba }
            if bar.selectedBackground.alpha > 0 { return bar.selectedBackground.rgba }
            if let accent = theme.ui.accentColor, accent.alpha > 0 { return accent.rgba }
            if toolbar.activeBackground.alpha > 0 { return toolbar.activeBackground.rgba }
            return keyboard.key.pressedBackground.rgba
        }()
        let accentBase = KeyTaoColorMath.compositeOver(rawAccentBg, background: pageBase)
        let preferredAccentFg = toolbar.selectedForeground.alpha > 0
            ? toolbar.selectedForeground.rgba
            : (bar.selectedForeground.alpha > 0 ? bar.selectedForeground.rgba : fgRgba)
        let accentFgRgba = KeyTaoColorMath.readableForeground(
            preferred: preferredAccentFg,
            over: accentBase,
            fallbacks: [bar.selectedForeground.rgba, toolbar.foreground.rgba, keyboard.key.foreground.rgba],
            minRatio: 4.5
        )
        let accentBorderRgba: KeyTaoRgba = {
            if toolbar.activeBorderColor.alpha > 0 { return toolbar.activeBorderColor.rgba }
            if bar.selectedBorderColor.alpha > 0 { return bar.selectedBorderColor.rgba }
            return accentBase
        }()

        let rawSoftBg = toolbar.activeBackground.alpha > 0
            ? toolbar.activeBackground.rgba
            : rawAccentBg.withAlpha(theme.mobile.isDark ? 96 : 36)
        let softBase = KeyTaoColorMath.compositeOver(rawSoftBg, background: pageBase)
        let softAccentCandidates = [
            toolbar.selectedForeground.rgba,
            theme.ui.accentColor?.rgba,
            toolbar.activeBorderColor.rgba,
            bar.selectedLabelColor.rgba,
            fgRgba,
        ].compactMap { $0 }
        let softFgRgba = KeyTaoColorMath.readableForeground(
            preferred: softAccentCandidates.first ?? fgRgba,
            over: softBase,
            fallbacks: Array(softAccentCandidates.dropFirst()),
            minRatio: 4.5
        )
        let softBorderColor: UIColor = {
            if toolbar.activeBorderColor.alpha > 0 { return toolbar.activeBorderColor.uiColor }
            if bar.selectedBorderColor.alpha > 0 { return bar.selectedBorderColor.uiColor }
            return softFgRgba.uiColor.withAlphaComponent(0.28)
        }()

        let buttonBorderColor: UIColor = {
            if toolbar.buttonBorderColor.alpha > 0 { return toolbar.buttonBorderColor.uiColor }
            if bar.borderColor.alpha > 0 { return bar.borderColor.uiColor }
            return fgRgba.uiColor.withAlphaComponent(0.14)
        }()
        let cardBorderColor: UIColor = {
            if keyboard.key.borderColor.alpha > 0 { return keyboard.key.borderColor.uiColor }
            if bar.borderColor.alpha > 0 { return bar.borderColor.uiColor }
            return fgRgba.uiColor.withAlphaComponent(0.14)
        }()
        let segmentTrackRaw = toolbar.buttonBackground.alpha > 0
            ? toolbar.buttonBackground.rgba.withAlpha(
                min(toolbar.buttonBackground.alpha, max(96, Int((Double(toolbar.buttonBackground.alpha) * 0.72).rounded())))
            )
            : fgRgba.withAlpha(theme.mobile.isDark ? 26 : 18)
        let segmentTrack = KeyTaoColorMath.compositeOver(segmentTrackRaw, background: pageBase)
        let segmentFgRgba = KeyTaoColorMath.readableForeground(
            preferred: mutedRgba,
            over: segmentTrack,
            fallbacks: [fgRgba, buttonFgRgba],
            minRatio: 4.5
        )

        let sparkleCandidates = [
            theme.ui.accentColor?.rgba,
            toolbar.activeBorderColor.alpha >= 120 ? toolbar.activeBorderColor.rgba : nil,
            bar.selectedBorderColor.alpha >= 120 ? bar.selectedBorderColor.rgba : nil,
            bar.selectedLabelColor.alpha >= 120 ? bar.selectedLabelColor.rgba : nil,
            accentBase,
        ].compactMap { $0 }
        let sparkleRgba = KeyTaoColorMath.readableAccent(
            candidates: sparkleCandidates,
            over: cardBase,
            fallbackForeground: fgRgba,
            minRatio: 3.0
        )

        let hairlineColor: UIColor = bar.borderColor.alpha > 0
            ? bar.borderColor.uiColor.withAlphaComponent(max(0.22, CGFloat(bar.borderColor.alpha) / 255.0 * 0.5))
            : fgRgba.uiColor.withAlphaComponent(0.12)

        let disabledBgRgba = KeyTaoColorMath.compositeOver(
            buttonBase.withAlpha(Int((Double(buttonBase.alpha) * 0.55).rounded())),
            background: pageBase
        )
        let disabledFgRgba: KeyTaoRgba = {
            for step in [0.55, 0.62, 0.70, 0.78, 0.86, 0.94, 1.0] {
                let candidate = buttonFgRgba.withAlpha(Int((Double(buttonFgRgba.alpha) * step).rounded()))
                let blended = KeyTaoColorMath.compositeOver(candidate, background: disabledBgRgba)
                if KeyTaoColorMath.contrastRatio(blended, disabledBgRgba) >= 4.5 {
                    return blended
                }
            }
            return KeyTaoColorMath.readableForeground(
                preferred: buttonFgRgba,
                over: disabledBgRgba,
                fallbacks: [fgRgba],
                minRatio: 4.5
            )
        }()

        let disabledBorderColor: UIColor = {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            if buttonBorderColor.getRed(&r, green: &g, blue: &b, alpha: &a) {
                return UIColor(red: r, green: g, blue: b, alpha: a * 0.55)
            }
            return buttonBorderColor.withAlphaComponent(0.55)
        }()

        return Palette(
            panelBg: pageBase.uiColor,
            liveBarBg: liveBase.uiColor,
            cardBg: cardBase.uiColor,
            cardBorder: cardBorderColor,
            cardBorderWidth: keyboard.key.borderWidth > 0 ? max(pixel, keyboard.key.borderWidth) : pixel,
            segmentBg: segmentTrack.uiColor,
            segmentFg: segmentFgRgba.uiColor,
            segmentBorder: buttonBorderColor,
            foreground: fgRgba.uiColor,
            muted: mutedRgba.uiColor,
            buttonBg: buttonBase.uiColor,
            buttonFg: buttonFgRgba.uiColor,
            buttonBorder: buttonBorderColor,
            disabledButtonBg: disabledBgRgba.uiColor,
            disabledButtonFg: disabledFgRgba.uiColor,
            disabledButtonBorder: disabledBorderColor,
            buttonBorderWidth: toolbar.buttonBorderWidth > 0 ? max(pixel, toolbar.buttonBorderWidth) : pixel,
            accentBg: accentBase.uiColor,
            accentFg: accentFgRgba.uiColor,
            accentBorder: accentBorderRgba.uiColor,
            accentSparkle: sparkleRgba.uiColor,
            softAccentBg: softBase.uiColor,
            softAccentFg: softFgRgba.uiColor,
            softAccentBorder: softBorderColor,
            hairline: hairlineColor,
            buttonRadius: max(6, toolbar.buttonCornerRadius),
            cardRadius: max(8, keyboard.key.cornerRadius)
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
        stackBottom?.constant = live ? 0 : -(10 + safeAreaInsets.bottom)

        stack.axis = live ? .horizontal : .vertical
        stack.spacing = live ? 6 : 8
        stack.alignment = live ? .center : .fill

        if live {
            renderLiveBar(colors: colors)
            return
        }

        // 1. Header bar: compact Back icon + segmented Mode switcher + prominent Live Translate pill
        let back = iconButton(
            glyph: KeyTaoTablerIcons.chevronLeft,
            fallback: "‹",
            accessibilityLabel: "返回键盘",
            size: 30,
            colors: colors,
            action: close
        )

        let segmentContainer = UIView()
        segmentContainer.backgroundColor = colors.segmentBg
        segmentContainer.layer.cornerRadius = colors.buttonRadius + 2
        segmentContainer.layer.borderWidth = colors.buttonBorderWidth
        segmentContainer.layer.borderColor = colors.segmentBorder.cgColor
        let segmentStack = UIStackView(arrangedSubviews: [
            segmentButton("润色", selected: !translates, colors: colors) { [weak self] in self?.selectMode(false) },
            segmentButton("翻译", selected: translates, colors: colors) { [weak self] in self?.selectMode(true) },
        ])
        segmentStack.axis = .horizontal
        segmentStack.spacing = 2
        segmentStack.distribution = .fillEqually
        segmentStack.translatesAutoresizingMaskIntoConstraints = false
        segmentContainer.addSubview(segmentStack)
        NSLayoutConstraint.activate([
            segmentStack.leadingAnchor.constraint(equalTo: segmentContainer.leadingAnchor, constant: 2),
            segmentStack.trailingAnchor.constraint(equalTo: segmentContainer.trailingAnchor, constant: -2),
            segmentStack.topAnchor.constraint(equalTo: segmentContainer.topAnchor, constant: 2),
            segmentStack.bottomAnchor.constraint(equalTo: segmentContainer.bottomAnchor, constant: -2),
            segmentContainer.heightAnchor.constraint(equalToConstant: 30),
        ])

        let spacer = UIView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let liveBtn = tintedPillButton(
            translates ? "边输边译" : "边输边润色",
            colors: colors
        ) { [weak self] in
            self?.setLive(true)
        }

        let headerRow = UIStackView(arrangedSubviews: [back, segmentContainer, spacer, liveBtn])
        headerRow.axis = .horizontal
        headerRow.alignment = .center
        headerRow.spacing = 8
        headerRow.heightAnchor.constraint(equalToConstant: 32).isActive = true
        stack.addArrangedSubview(headerRow)

        // 2. Style / Target language horizontal strip
        let optionButtons: [UIButton] = translates
            ? languages.map { id, name, _ in
                pillButton(
                    id == "en" ? "英语 EN" : name,
                    selected: id == target,
                    prominent: false,
                    compact: true,
                    colors: colors
                ) { [weak self] in
                    guard let self else { return }
                    target = id
                    load()
                }
            }
            : styles.map { id, name in
                pillButton(
                    name,
                    selected: id == style,
                    prominent: false,
                    compact: true,
                    colors: colors
                ) { [weak self] in
                    guard let self else { return }
                    style = id
                    load()
                }
            }
        addScrollRow(optionButtons)

        // 3. Structured Preview Card
        let card = UIView()
        card.backgroundColor = colors.cardBg
        card.layer.cornerRadius = colors.cardRadius
        card.layer.borderWidth = colors.cardBorderWidth
        card.layer.borderColor = colors.cardBorder.cgColor
        card.clipsToBounds = true

        let preview = UIStackView()
        preview.axis = .vertical
        preview.spacing = 8

        if let source {
            let sourceRow = UIStackView()
            sourceRow.axis = .horizontal
            sourceRow.alignment = .center
            sourceRow.spacing = 6

            let badge = tagBadge(source.selected ? "选中" : "上句", colors: colors)
            let sourceLabel = label(source.text, font: .systemFont(ofSize: 12), color: colors.muted)
            sourceLabel.numberOfLines = 2
            sourceLabel.lineBreakMode = .byTruncatingTail
            sourceLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
            sourceRow.addArrangedSubview(badge)
            sourceRow.addArrangedSubview(sourceLabel)

            if translates, let language = result?.detectedLang, !language.isEmpty {
                let code = language.split(separator: "-").first?.lowercased()
                let detected = languages.first { $0.0 == code }?.1 ?? language
                let destination = targetMeta().name
                let langFont = UIFont.systemFont(ofSize: 11, weight: .medium)
                let langLabel = UILabel()
                langLabel.numberOfLines = 1
                langLabel.attributedText = KeyTaoTablerIcons.attributedString(
                    [
                        ("\(detected) ", nil, nil),
                        ("", KeyTaoTablerIcons.arrowRight, "→"), // fallback: icon font unavailable
                        (" \(destination)", nil, nil),
                    ],
                    font: langFont,
                    iconSize: 12,
                    color: colors.muted
                )
                langLabel.accessibilityLabel = "\(detected) 到 \(destination)"
                langLabel.setContentHuggingPriority(.required, for: .horizontal)
                langLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
                sourceRow.addArrangedSubview(langLabel)
            }
            preview.addArrangedSubview(sourceRow)

            let line = UIView()
            line.backgroundColor = colors.hairline
            line.heightAnchor.constraint(equalToConstant: 1.0 / UIScreen.main.scale).isActive = true
            preview.addArrangedSubview(line)
        }

        if loading {
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.color = colors.accentSparkle
            spinner.startAnimating()
            let loadingLabel = label(status, font: .systemFont(ofSize: 13.5), color: colors.muted)
            let loadingRow = UIStackView(arrangedSubviews: [spinner, loadingLabel])
            loadingRow.axis = .horizontal
            loadingRow.alignment = .center
            loadingRow.spacing = 8
            preview.addArrangedSubview(loadingRow)
        } else if let output = result?.result {
            let outputLabel = label(output, font: .systemFont(ofSize: 14.5, weight: .medium), color: colors.foreground)
            preview.addArrangedSubview(outputLabel)
        } else {
            let emptyLabel = label(status, font: .systemFont(ofSize: 13.5), color: colors.muted)
            preview.addArrangedSubview(emptyLabel)
            if hasFullAccess() && source == nil && subscription == nil {
                let quickLiveRow = UIStackView()
                quickLiveRow.axis = .horizontal
                quickLiveRow.alignment = .center
                let quickLive = tintedPillButton(
                    translates ? "开启边输边译（输入即译）" : "开启边输边润色（输入即润色）",
                    colors: colors
                ) { [weak self] in
                    self?.setLive(true)
                }
                let filler = UIView()
                filler.setContentHuggingPriority(.defaultLow, for: .horizontal)
                quickLiveRow.addArrangedSubview(quickLive)
                quickLiveRow.addArrangedSubview(filler)
                preview.addArrangedSubview(quickLiveRow)
            }
        }

        let scroll = UIScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.hideEdgeEffects()
        preview.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(preview)
        card.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: card.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            preview.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 12),
            preview.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -12),
            preview.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 10),
            preview.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -10),
            preview.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -24),
        ])
        stack.addArrangedSubview(card)

        // 4. Bottom Action Bar
        let actionsRow = UIStackView()
        actionsRow.axis = .horizontal
        actionsRow.alignment = .center
        actionsRow.spacing = 6
        actionsRow.heightAnchor.constraint(equalToConstant: 36).isActive = true

        if let entry = subscription {
            let subBtn = pillButton(entry.label, selected: true, prominent: true, compact: false, colors: colors) { [weak self] in
                self?.openSubscription(entry.reason)
            }
            let retryBtn = pillButton("重试", selected: false, prominent: false, compact: false, colors: colors) { [weak self] in
                self?.load()
            }
            let bottomSpacer = UIView()
            bottomSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
            actionsRow.addArrangedSubview(subBtn)
            actionsRow.addArrangedSubview(bottomSpacer)
            actionsRow.addArrangedSubview(retryBtn)
        } else {
            let hasResult = result != nil
            let replaceBtn = pillButton(
                "替换原文",
                selected: hasResult,
                prominent: hasResult,
                enabled: hasResult,
                compact: false,
                colors: colors
            ) { [weak self] in
                self?.apply(replace: true)
            }
            let insertBtn = pillButton(
                "插入",
                selected: false,
                prominent: false,
                enabled: hasResult,
                compact: true,
                colors: colors
            ) { [weak self] in
                self?.apply(replace: false)
            }
            let copyBtn = pillButton(
                copied ? "已复制" : "复制",
                selected: copied,
                prominent: false,
                enabled: hasResult,
                compact: true,
                colors: colors
            ) { [weak self] in
                self?.copyOutput()
            }
            let bottomSpacer = UIView()
            bottomSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
            let retryBtn = iconButton(
                glyph: KeyTaoTablerIcons.refresh,
                fallback: "↻",
                accessibilityLabel: "重试",
                size: 32,
                enabled: !loading,
                colors: colors
            ) { [weak self] in
                self?.load()
            }
            actionsRow.addArrangedSubview(replaceBtn)
            actionsRow.addArrangedSubview(insertBtn)
            actionsRow.addArrangedSubview(copyBtn)
            actionsRow.addArrangedSubview(bottomSpacer)
            actionsRow.addArrangedSubview(retryBtn)
        }
        stack.addArrangedSubview(actionsRow)
    }

    private func renderLiveBar(colors: Palette) {
        let dismiss = iconButton(
            glyph: KeyTaoTablerIcons.x,
            fallback: "×",
            accessibilityLabel: translates ? "关闭边输边译" : "关闭边输边润色",
            size: 26,
            colors: colors,
            action: close
        )
        let modeFont = UIFont.systemFont(ofSize: 12, weight: .semibold)
        let modeAttr: NSAttributedString
        if translates {
            modeAttr = KeyTaoTablerIcons.attributedString(
                [
                    ("译", nil, nil),
                    ("", KeyTaoTablerIcons.arrowRight, "→"), // fallback: icon font unavailable
                    ("\(targetMeta().short) ", nil, nil),
                    ("", KeyTaoTablerIcons.chevronDown, "▾"), // fallback: icon font unavailable
                ],
                font: modeFont,
                iconSize: 12,
                color: colors.softAccentFg
            )
        } else {
            modeAttr = KeyTaoTablerIcons.attributedString(
                [
                    ("润色·\(styleName()) ", nil, nil),
                    ("", KeyTaoTablerIcons.chevronDown, "▾"), // fallback: icon font unavailable
                ],
                font: modeFont,
                iconSize: 12,
                color: colors.softAccentFg
            )
        }
        let modePill = tintedPillButton(
            translates ? "译到\(targetMeta().short)" : "润色·\(styleName())",
            attributedTitle: modeAttr,
            colors: colors
        ) { [weak self] in
            self?.setLive(false)
        }

        let previewContainer = UIStackView()
        previewContainer.axis = .horizontal
        previewContainer.alignment = .center
        previewContainer.spacing = 6
        previewContainer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        previewContainer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        if loading {
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.transform = CGAffineTransform(scaleX: 0.72, y: 0.72)
            spinner.color = colors.accentSparkle
            spinner.startAnimating()
            previewContainer.addArrangedSubview(spinner)
        }
        let preview = UILabel()
        preview.font = .systemFont(ofSize: 13, weight: result == nil ? .regular : .medium)
        preview.textColor = result == nil ? colors.muted : colors.foreground
        preview.text = result?.result ?? status
        preview.numberOfLines = 1
        preview.lineBreakMode = .byTruncatingTail
        preview.setContentHuggingPriority(.defaultLow, for: .horizontal)
        preview.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        previewContainer.addArrangedSubview(preview)

        let action: UIButton = subscription.map { entry in
            pillButton(entry.label, selected: true, prominent: true, compact: true, colors: colors) { [weak self] in
                self?.openSubscription(entry.reason)
            }
        } ?? (result == nil
            ? pillButton(translates ? "翻译" : "润色", selected: false, prominent: false, enabled: !loading && source != nil, compact: true, colors: colors) { [weak self] in self?.load() }
            : pillButton("替换上屏", selected: true, prominent: true, compact: true, colors: colors) { [weak self] in self?.apply(replace: true) })

        for view in [dismiss, modePill, previewContainer, action] as [UIView] {
            stack.addArrangedSubview(view)
        }
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        if !live {
            stackBottom?.constant = -(10 + safeAreaInsets.bottom)
        }
    }

    private func selectMode(_ translate: Bool) {
        translates = translate
        load()
    }

    private func addScrollRow(_ buttons: [UIButton]) {
        let scroll = UIScrollView()
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.hideEdgeEffects()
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

    private func tagBadge(_ text: String, colors: Palette) -> UILabel {
        let badge = PaddedLabel()
        badge.text = text
        badge.font = .systemFont(ofSize: 10.5, weight: .semibold)
        badge.textColor = colors.softAccentFg
        badge.backgroundColor = colors.softAccentBg
        badge.layer.cornerRadius = 5
        badge.clipsToBounds = true
        badge.setContentHuggingPriority(.required, for: .horizontal)
        badge.setContentCompressionResistancePriority(.required, for: .horizontal)
        return badge
    }

    private func label(_ text: String, font: UIFont, color: UIColor) -> UILabel {
        let label = UILabel()
        label.font = font
        label.textColor = color
        label.numberOfLines = 0
        label.text = text
        return label
    }

    private func segmentButton(_ title: String, selected: Bool, colors: Palette, action: @escaping () -> Void) -> UIButton {
        var config = UIButton.Configuration.filled()
        config.title = title
        config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12)
        let fgColor = selected ? colors.accentFg : colors.segmentFg
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = .systemFont(ofSize: 12.5, weight: selected ? .semibold : .medium)
            attributes.foregroundColor = fgColor
            return attributes
        }
        config.baseForegroundColor = fgColor
        config.baseBackgroundColor = selected ? colors.accentBg : .clear
        config.background.cornerRadius = max(6, colors.buttonRadius)
        let btn = UIButton(configuration: config, primaryAction: UIAction { _ in action() })
        if selected { btn.accessibilityTraits.insert(.selected) }
        btn.setContentHuggingPriority(.required, for: .horizontal)
        btn.setContentCompressionResistancePriority(.required, for: .horizontal)
        return btn
    }

    private func tintedPillButton(
        _ title: String,
        attributedTitle: NSAttributedString? = nil,
        iconGlyph: String? = nil,
        colors: Palette,
        action: @escaping () -> Void
    ) -> UIButton {
        var config = UIButton.Configuration.filled()
        if let attributedTitle {
            config.attributedTitle = AttributedString(attributedTitle)
        } else {
            config.title = title
        }
        if let iconGlyph, let img = KeyTaoTablerIcons.templateImage(iconGlyph, pointSize: 12) {
            config.image = img
            config.imagePadding = 4
        }
        config.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 10, bottom: 5, trailing: 10)
        if attributedTitle == nil {
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                var attributes = attributes
                attributes.font = .systemFont(ofSize: 12, weight: .semibold)
                return attributes
            }
        }
        config.baseForegroundColor = colors.softAccentFg
        config.baseBackgroundColor = colors.softAccentBg
        config.background.cornerRadius = colors.buttonRadius
        config.background.strokeColor = colors.softAccentBorder
        config.background.strokeWidth = colors.buttonBorderWidth
        let btn = UIButton(configuration: config, primaryAction: UIAction { _ in action() })
        btn.accessibilityLabel = title
        btn.setContentHuggingPriority(.required, for: .horizontal)
        btn.setContentCompressionResistancePriority(.required, for: .horizontal)
        return btn
    }

    private func iconButton(
        glyph: String,
        fallback: String,
        accessibilityLabel: String,
        size: CGFloat,
        enabled: Bool = true,
        colors: Palette,
        action: @escaping () -> Void
    ) -> UIButton {
        var config = UIButton.Configuration.filled()
        let iconSize: CGFloat = size <= 26 ? 15 : 17
        let fgColor = enabled ? colors.buttonFg : colors.disabledButtonFg
        let bgColor = enabled ? colors.buttonBg : colors.disabledButtonBg
        let borderColor = enabled ? colors.buttonBorder : colors.disabledButtonBorder
        if let img = KeyTaoTablerIcons.templateImage(glyph, pointSize: iconSize) {
            config.image = img
        } else {
            config.title = fallback
        }
        config.baseForegroundColor = fgColor
        config.baseBackgroundColor = bgColor
        if !enabled {
            config.imageColorTransformer = UIConfigurationColorTransformer { _ in fgColor }
            config.background.backgroundColor = bgColor
            config.background.backgroundColorTransformer = UIConfigurationColorTransformer { _ in bgColor }
        }
        config.cornerStyle = .capsule
        config.contentInsets = .zero
        config.background.strokeColor = borderColor
        config.background.strokeColorTransformer = UIConfigurationColorTransformer { _ in borderColor }
        config.background.strokeWidth = colors.buttonBorderWidth
        let btn = UIButton(configuration: config, primaryAction: UIAction { _ in action() })
        btn.isEnabled = enabled
        btn.alpha = 1.0
        btn.accessibilityLabel = accessibilityLabel
        btn.setContentHuggingPriority(.required, for: .horizontal)
        btn.setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            btn.widthAnchor.constraint(equalToConstant: size),
            btn.heightAnchor.constraint(equalToConstant: size),
        ])
        return btn
    }

    func setPreviewStateForTesting(
        sourceText: String?,
        resultText: String?,
        detectedLang: String? = nil,
        statusText: String = "",
        translates: Bool = true,
        live: Bool = false
    ) {
        self.translates = translates
        self.live = live
        self.loading = false
        self.subscription = nil
        self.source = sourceText.map { KeyTaoIOSAiSource(text: $0, selected: false, before: $0, after: "") }
        self.result = resultText.map {
            AiTransformResult(
                result: $0,
                mode: translates ? "translate" : "polish",
                detectedLang: detectedLang,
                targetLang: translates ? target : nil,
                style: translates ? nil : style
            )
        }
        self.status = statusText
        render()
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
        let fgColor = enabled ? (selected ? colors.accentFg : colors.buttonFg) : colors.disabledButtonFg
        let bgColor = enabled ? (selected ? colors.accentBg : colors.buttonBg) : colors.disabledButtonBg
        let borderColor = enabled ? (selected ? colors.accentBorder : colors.buttonBorder) : colors.disabledButtonBorder
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = .systemFont(ofSize: compact ? 12.5 : 13, weight: (selected || prominent) ? .semibold : .medium)
            attributes.foregroundColor = fgColor
            return attributes
        }
        configuration.baseForegroundColor = fgColor
        configuration.baseBackgroundColor = bgColor
        if !enabled {
            configuration.background.backgroundColor = bgColor
            configuration.background.backgroundColorTransformer = UIConfigurationColorTransformer { _ in bgColor }
        }
        configuration.background.cornerRadius = colors.buttonRadius
        configuration.background.strokeColor = borderColor
        configuration.background.strokeColorTransformer = UIConfigurationColorTransformer { _ in borderColor }
        configuration.background.strokeWidth = colors.buttonBorderWidth
        let button = UIButton(configuration: configuration, primaryAction: UIAction { _ in action() })
        button.isEnabled = enabled
        button.alpha = 1.0
        if selected { button.accessibilityTraits.insert(.selected) }
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        return button
    }
}

private final class PaddedLabel: UILabel {
    override var intrinsicContentSize: CGSize {
        let size = super.intrinsicContentSize
        return CGSize(width: size.width + 10, height: size.height + 4)
    }

    override func drawText(in rect: CGRect) {
        super.drawText(in: rect.insetBy(dx: 5, dy: 2))
    }
}
