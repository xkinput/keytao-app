import CoreText
import UIKit

final class WeakDisplayLinkProxy: NSObject {
    private let handler: (CADisplayLink) -> Void
    init(_ handler: @escaping (CADisplayLink) -> Void) { self.handler = handler }
    @objc func tick(_ link: CADisplayLink) { handler(link) }
}

protocol KeyTaoIOSKeyboardViewDelegate: AnyObject {
    func keyboardViewWillEnterDirectInputPage(_ view: KeyTaoIOSKeyboardView) -> Bool
    func keyboardViewWillBeginChord(_ view: KeyTaoIOSKeyboardView) -> Bool
    func keyboardView(_ view: KeyTaoIOSKeyboardView, didTrigger command: KeyTaoKeyCommand)
    func keyboardView(_ view: KeyTaoIOSKeyboardView, didTriggerChordKey event: KeyTaoChordKeyEvent)
    func keyboardView(_ view: KeyTaoIOSKeyboardView, didSelectCandidate index: Int, global: Bool)
    func keyboardView(_ view: KeyTaoIOSKeyboardView, candidateIsUserPhrase index: Int) -> Bool
    func candidateWordRequest(globalIndex: Int, word: String, schema: String) -> KeyTaoCandidateWordRequest?
    func performCandidateWordAction(globalIndex: Int, request: KeyTaoCandidateWordRequest, action: String)
    func keyboardView(_ view: KeyTaoIOSKeyboardView, deleteCandidate index: Int) -> Bool
    func keyboardView(_ view: KeyTaoIOSKeyboardView, requestExpandedCandidates completion: @escaping ([KeyTaoCandidate]) -> Void)
    func keyboardView(_ view: KeyTaoIOSKeyboardView, requestClipboardHistory completion: @escaping ([ClipboardEntry]) -> Void)
    func keyboardView(_ view: KeyTaoIOSKeyboardView, deleteClipboardEntry key: String, media: Bool)
    func keyboardView(_ view: KeyTaoIOSKeyboardView, toggleClipboardPin key: String)
    func keyboardView(_ view: KeyTaoIOSKeyboardView, commitEmojiSearchResult text: String)
    func keyboardViewEmojiSearchModeDidChange(_ view: KeyTaoIOSKeyboardView)
    func keyboardView(_ view: KeyTaoIOSKeyboardView, searchLanguageDidChange english: Bool, dropComposition: Bool)
    func keyboardView(_ view: KeyTaoIOSKeyboardView, searchDidEnd restoreEnglish: Bool)
    func keyboardViewClearClipboardHistory(_ view: KeyTaoIOSKeyboardView)
    func keyboardView(_ view: KeyTaoIOSKeyboardView, commitClipboardMedia key: String)
    func keyboardView(_ view: KeyTaoIOSKeyboardView, previewSetting key: String, value: String)
    func keyboardView(_ view: KeyTaoIOSKeyboardView, persistSetting key: String, value: String)
    func keyboardViewCanUndo(_ view: KeyTaoIOSKeyboardView) -> Bool
    func keyboardViewCanRedo(_ view: KeyTaoIOSKeyboardView) -> Bool
    func keyboardViewNeedsFullAccessForHaptics(_ view: KeyTaoIOSKeyboardView)
    func keyboardViewDidDismissClipboardSuggestion(_ view: KeyTaoIOSKeyboardView)
    func keyboardView(_ view: KeyTaoIOSKeyboardView, didConsumeClipboardSuggestions items: [KeyTaoClipboardSuggestionItem])
    func keyboardViewDidUserInteract(_ view: KeyTaoIOSKeyboardView)
    func keyboardViewDidRequestVoiceInput(_ view: KeyTaoIOSKeyboardView) -> Bool
    func keyboardViewDidRequestVoiceFinish(_ view: KeyTaoIOSKeyboardView)
    func keyboardViewDidRequestVoiceCancel(_ view: KeyTaoIOSKeyboardView)
    func keyboardViewDidUpdateInteractiveRects(_ view: KeyTaoIOSKeyboardView)
    func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingPadVisibilityChanged visible: Bool)
    func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingPadSizeDidChange size: CGSize)
    func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingStrokeDown pointerID: Int, x: Float, y: Float, areaWidth: Float, areaHeight: Float) -> Bool
    func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingStrokeMove pointerID: Int, points: [(Float, Float)], areaWidth: Float, areaHeight: Float)
    func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingStrokeUp pointerID: Int, x: Float, y: Float, areaWidth: Float, areaHeight: Float)
    func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingStrokeCancel pointerID: Int)
    func keyboardViewDidTapHandwritingDownloadButton(_ view: KeyTaoIOSKeyboardView)
    func keyboardViewDidTapHandwritingTallToggle(_ view: KeyTaoIOSKeyboardView)
    func keyboardViewSyncHandwritingTallPresentationIfNeeded(_ view: KeyTaoIOSKeyboardView) -> Bool
    func keyboardViewDidFinishAllTouches(_ view: KeyTaoIOSKeyboardView)
    func keyboardView(_ view: KeyTaoIOSKeyboardView, shouldInterceptHandwritingKeyCommand command: KeyTaoKeyCommand) -> Bool
    func keyboardViewDidTapMemoryReminderLogin(_ view: KeyTaoIOSKeyboardView)
}

extension KeyTaoIOSKeyboardViewDelegate {
    func keyboardViewDidTapMemoryReminderLogin(_ view: KeyTaoIOSKeyboardView) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, didConsumeClipboardSuggestions items: [KeyTaoClipboardSuggestionItem]) {}
    func keyboardViewDidUserInteract(_ view: KeyTaoIOSKeyboardView) {}
    func keyboardViewDidRequestVoiceInput(_ view: KeyTaoIOSKeyboardView) -> Bool { false }
    func keyboardViewDidRequestVoiceFinish(_ view: KeyTaoIOSKeyboardView) {}
    func keyboardViewDidRequestVoiceCancel(_ view: KeyTaoIOSKeyboardView) {}
    func keyboardViewDidUpdateInteractiveRects(_ view: KeyTaoIOSKeyboardView) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingPadVisibilityChanged visible: Bool) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingPadSizeDidChange size: CGSize) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingStrokeDown pointerID: Int, x: Float, y: Float, areaWidth: Float, areaHeight: Float) -> Bool { false }
    func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingStrokeMove pointerID: Int, points: [(Float, Float)], areaWidth: Float, areaHeight: Float) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingStrokeUp pointerID: Int, x: Float, y: Float, areaWidth: Float, areaHeight: Float) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, handwritingStrokeCancel pointerID: Int) {}
    func keyboardViewDidTapHandwritingDownloadButton(_ view: KeyTaoIOSKeyboardView) {}
    func keyboardViewDidTapHandwritingTallToggle(_ view: KeyTaoIOSKeyboardView) {}
    func keyboardViewSyncHandwritingTallPresentationIfNeeded(_ view: KeyTaoIOSKeyboardView) -> Bool { false }
    func keyboardViewDidFinishAllTouches(_ view: KeyTaoIOSKeyboardView) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, shouldInterceptHandwritingKeyCommand command: KeyTaoKeyCommand) -> Bool { false }
}

private final class KeyTaoActivatingAccessibilityElement: UIAccessibilityElement {
    var activation: (() -> Bool)?

    override func accessibilityActivate() -> Bool {
        activation?() ?? false
    }
}

private enum KeyTaoNavigationDestination {
    case layer(String?)
    case closePanel
    case candidates
    case functionPanel(KeyTaoFunctionPanelMode)
    case emptyCandidates
    case reset(String?)
    case beginSearch
    case endSearch
}

private enum KeyTaoKeyVisualRole {
    case key
    case tabItem
    case tabAction
    case browseCell
    case browseSegment
    case searchResult
}

private enum KeyTaoContentTransitionMode {
    case panel
    case tabBody
}

private enum KeyTaoCandidateBarContent {
    case candidateMenu
    case voiceInput
    case statusMessage
    case functionPanel
    case unifiedSearch
    case fullHeightSymbolKeyboard
    case candidates
    case backspaceHint
    case clipboardSuggestion
    case memoryReminder
    case toolbar
}

final class KeyTaoIOSKeywordStore {
    static let shared = KeyTaoIOSKeywordStore()

    struct Snapshot {
        let baseEmojiIndex: KeyTaoCharacterSearchIndex
        let baseSymbolIndex: KeyTaoCharacterSearchIndex
    }

    private let queue = DispatchQueue(label: "ink.rea.keytao.keyboard.keywords", qos: .utility)
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var loaded = false
    private var loading = false
    private var baseEmojiIndex = KeyTaoCharacterSearchIndex(entries: [])
    private var baseSymbolIndex = KeyTaoCharacterSearchIndex(entries: [])
    private var completionHandlers: [() -> Void] = []

    /// Test hook to simulate delayed or custom keyword loading on the background queue.
    var loaderOverrideForTesting: (() -> Snapshot)?

    var isLoaded: Bool {
        lock.lock()
        defer { lock.unlock() }
        return loaded
    }

    var isLoading: Bool {
        lock.lock()
        defer { lock.unlock() }
        return loading
    }

    func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return Snapshot(
            baseEmojiIndex: baseEmojiIndex,
            baseSymbolIndex: baseSymbolIndex
        )
    }

    func preload(completion: @escaping () -> Void) {
        lock.lock()
        if loaded {
            lock.unlock()
            return
        }
        completionHandlers.append(completion)
        if loading {
            lock.unlock()
            return
        }
        loading = true
        let loadGeneration = generation
        let loader = loaderOverrideForTesting ?? Self.loadAllFromBundle
        lock.unlock()
        queue.async { [weak self] in
            guard let self else { return }
            let built: Snapshot = autoreleasepool { loader() }
            self.lock.lock()
            guard self.generation == loadGeneration else {
                self.lock.unlock()
                return
            }
            if !self.loaded {
                self.baseEmojiIndex = built.baseEmojiIndex
                self.baseSymbolIndex = built.baseSymbolIndex
                self.loaded = true
            }
            self.loading = false
            let handlers = self.completionHandlers
            self.completionHandlers.removeAll(keepingCapacity: false)
            self.lock.unlock()
            DispatchQueue.main.async {
                for handler in handlers { handler() }
            }
        }
    }

    func release() {
        lock.lock()
        generation &+= 1
        baseEmojiIndex = KeyTaoCharacterSearchIndex(entries: [])
        baseSymbolIndex = KeyTaoCharacterSearchIndex(entries: [])
        loaded = false
        loading = false
        completionHandlers.removeAll(keepingCapacity: false)
        lock.unlock()
    }

    func loadSynchronouslyIfNeeded() {
        lock.lock()
        if loaded {
            lock.unlock()
            return
        }
        let loadGeneration = generation
        let loader = loaderOverrideForTesting ?? Self.loadAllFromBundle
        lock.unlock()
        let built: Snapshot = autoreleasepool { loader() }
        lock.lock()
        if self.generation == loadGeneration && !loaded {
            baseEmojiIndex = built.baseEmojiIndex
            baseSymbolIndex = built.baseSymbolIndex
            loaded = true
            loading = false
        }
        lock.unlock()
    }

    func overrideForTesting(emoji: [String: [String]], symbol: [String: [String]]) {
        let emojiOrdered = emoji.keys.sorted().map { ($0, emoji[$0] ?? []) }
        let symbolOrdered = symbol.keys.sorted().map { ($0, symbol[$0] ?? []) }
        lock.lock()
        generation &+= 1
        baseEmojiIndex = KeyTaoCharacterSearchIndex(orderedEntries: emojiOrdered)
        baseSymbolIndex = KeyTaoCharacterSearchIndex(orderedEntries: symbolOrdered)
        loaded = true
        loading = false
        completionHandlers.removeAll(keepingCapacity: false)
        lock.unlock()
    }

    private static func loadAllFromBundle() -> Snapshot {
        let emojiIndex: KeyTaoCharacterSearchIndex = autoreleasepool {
            loadIndex(named: "emoji-keywords-zh")
        }
        let symbolIndex: KeyTaoCharacterSearchIndex = autoreleasepool {
            loadIndex(named: "symbol-keywords")
        }
        return Snapshot(
            baseEmojiIndex: emojiIndex,
            baseSymbolIndex: symbolIndex
        )
    }

    private static func loadIndex(named name: String) -> KeyTaoCharacterSearchIndex {
        guard let url = KeyTaoIOSBundle.url(forResource: name, withExtension: "json"),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            return KeyTaoCharacterSearchIndex(entries: [])
        }
        return KeyTaoCharacterSearchIndex(keywordJSONData: data)
    }
}

private enum KeyTaoPanelItemStyle {
    case standard
    case media
    case section
    case schema
    case option
    case radioOption
    case slider
    case swatches
    case empty
    case colorHue
    case colorSquare
    case colorPreview
}

private enum KeyTaoToolbarIcon: Equatable {
    /// An icon of `KeyTaoEditHintGlyphs.toolbarAction`, with the word shown without the icon font.
    case action(glyph: String, name: String)
    case ai
    case function
    case languageChinese
    case languageLatin
    case selection
    case clipboard
    case emoji
    case layout
    case back
    case close
    case previousPage
    case nextPage
    case edit
    case settings
}

private enum SettingsPanelLayout {
    static let horizontalPadding: CGFloat = 16
    static let sectionHeight: CGFloat = 28
    static let sectionTopSpacing: CGFloat = 12
    static let rowHeight: CGFloat = 52
    static let sliderRowHeight: CGFloat = 64
    static let labelTextSize: CGFloat = 14
    static let secondaryTextSize: CGFloat = 12
    static let sectionTextSize: CGFloat = 12
    static let labelMaxWidthFraction: CGFloat = 0.60
    static let controlGap: CGFloat = 8
    static let controlHeight: CGFloat = 28
    static let toggleWidth: CGFloat = 52
    static let segmentWidth: CGFloat = 56
    static let sliderTextBaseline: CGFloat = 20
    static let sliderTrackCenterY: CGFloat = 40
    static let sliderTrackHeight: CGFloat = 4
    static let sliderThumbDiameter: CGFloat = 16
    static let sliderThumbBorderWidth: CGFloat = 1
    static let swatchDiameter: CGFloat = 24
    static let swatchGap: CGFloat = 12
    static let swatchRingWidth: CGFloat = 2
    static let footerChipHeight: CGFloat = 36
    static let footerTextSize: CGFloat = 13
    static let footerGap: CGFloat = 8
    static let footerHorizontalPadding: CGFloat = 12
    static let dividerHeight: CGFloat = 1
    // 自定义颜色子页：色相条 / 明度饱和度方块 / 预览行，行间距 12。
    static let pickerRowGap: CGFloat = 12
    static let pickerCornerRadius: CGFloat = 8
    static let hueStripHeight: CGFloat = 28
    static let hueMarkerWidth: CGFloat = 4
    static let colorSquareHeight: CGFloat = 140
    static let colorMarkerDiameter: CGFloat = 14
    static let colorMarkerBorderWidth: CGFloat = 1
    static let colorMarkerBorderAlpha: CGFloat = 0.60
    static let previewSwatchWidth: CGFloat = 44
    static let previewSwatchHeight: CGFloat = 28
    static let customSwatchSegments = 24
}

enum KeyTaoTablerIcons {
    static let x = "\u{eb55}"
    static let chevronLeft = "\u{ea60}"
    static let chevronRight = "\u{ea61}"
    static let chevronDown = "\u{ea5f}"
    static let chevronUp = "\u{ea62}"
    static let refresh = "\u{eb13}"
    static let arrowRight = "\u{ea1f}"
    static let arrowLeft = "\u{ea19}"
    static let world = "\u{eb54}"
    static let search = "\u{eb1c}"
    static let backspace = "\u{ea2d}"
    static let backspaceFilled = "\u{f7dc}"
    static let cornerDownLeft = "\u{ea7c}"
    static let arrowBigUp = "\u{eddd}"
    static let arrowBigUpFilled = "\u{f6cf}"
    static let arrowBigUpLines = "\u{efef}"
    static let arrowBigUpLinesFilled = "\u{f6d1}"
    static let keyboardHide = "\u{ec7f}"
    static let microphone = "\u{eaf0}"
    static let download = "\u{ea96}"
    static let externalLink = "\u{ea99}"

    /// Exact Tabler `arrows-diagonal` vector path (viewBox 0 0 24 24) from `handwriting-full-1.html`.
    static func arrowsDiagonalPath(size: CGFloat) -> CGPath {
        let scale = size / 24.0
        let t = CGAffineTransform(scaleX: scale, y: scale)
        let p = CGMutablePath()
        // M16 4h4v4
        p.move(to: CGPoint(x: 16, y: 4), transform: t)
        p.addLine(to: CGPoint(x: 20, y: 4), transform: t)
        p.addLine(to: CGPoint(x: 20, y: 8), transform: t)
        // M14 10l6 -6
        p.move(to: CGPoint(x: 14, y: 10), transform: t)
        p.addLine(to: CGPoint(x: 20, y: 4), transform: t)
        // M8 20h-4v-4
        p.move(to: CGPoint(x: 8, y: 20), transform: t)
        p.addLine(to: CGPoint(x: 4, y: 20), transform: t)
        p.addLine(to: CGPoint(x: 4, y: 16), transform: t)
        // M4 20l6 -6
        p.move(to: CGPoint(x: 4, y: 20), transform: t)
        p.addLine(to: CGPoint(x: 10, y: 14), transform: t)
        return p
    }

    /// Exact Tabler `arrows-diagonal-minimize-2` vector path (viewBox 0 0 24 24) from `handwriting-full-1.html`.
    static func arrowsDiagonalMinimize2Path(size: CGFloat) -> CGPath {
        let scale = size / 24.0
        let t = CGAffineTransform(scaleX: scale, y: scale)
        let p = CGMutablePath()
        // M18 10h-4v-4
        p.move(to: CGPoint(x: 18, y: 10), transform: t)
        p.addLine(to: CGPoint(x: 14, y: 10), transform: t)
        p.addLine(to: CGPoint(x: 14, y: 6), transform: t)
        // M20 4l-6 6
        p.move(to: CGPoint(x: 20, y: 4), transform: t)
        p.addLine(to: CGPoint(x: 14, y: 10), transform: t)
        // M6 14h4v4
        p.move(to: CGPoint(x: 6, y: 14), transform: t)
        p.addLine(to: CGPoint(x: 10, y: 14), transform: t)
        p.addLine(to: CGPoint(x: 10, y: 18), transform: t)
        // M10 14l-6 6
        p.move(to: CGPoint(x: 10, y: 14), transform: t)
        p.addLine(to: CGPoint(x: 4, y: 20), transform: t)
        return p
    }

    static func templateImage(_ glyph: String, pointSize: CGFloat) -> UIImage? {
        guard let font = KeyTaoIOSKeyboardView.iconFont?.withSize(pointSize) else { return nil }
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.white]
        let size = (glyph as NSString).size(withAttributes: attrs)
        let side = max(ceil(size.width), ceil(size.height), ceil(pointSize))
        let format = UIGraphicsImageRendererFormat()
        format.scale = UIScreen.main.scale
        format.opaque = false
        let image = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
            let rect = CGRect(
                x: (side - size.width) / 2,
                y: (side - size.height) / 2,
                width: size.width,
                height: size.height
            )
            (glyph as NSString).draw(in: rect, withAttributes: attrs)
        }
        return image.withRenderingMode(.alwaysTemplate)
    }

    static func attributedString(
        _ parts: [(text: String, iconGlyph: String?, fallback: String?)],
        font: UIFont,
        iconSize: CGFloat? = nil,
        color: UIColor
    ) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let textAttrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let iconPt = iconSize ?? font.pointSize
        let iconFont = KeyTaoIOSKeyboardView.iconFont?.withSize(iconPt)
        let baselineOffset = iconFont.map { (font.capHeight - $0.capHeight) * 0.35 } ?? 0
        for part in parts {
            if let glyph = part.iconGlyph {
                if let iconFont {
                    result.append(NSAttributedString(string: glyph, attributes: [
                        .font: iconFont,
                        .foregroundColor: color,
                        .baselineOffset: baselineOffset,
                    ]))
                } else if let fallback = part.fallback {
                    result.append(NSAttributedString(string: fallback, attributes: textAttrs))
                }
            } else if !part.text.isEmpty {
                result.append(NSAttributedString(string: part.text, attributes: textAttrs))
            }
        }
        return result
    }
}

enum KeyTaoEditHintGlyphs {
    static let all: Set<String> = ["☑", "✂", "❐", "▣"]

    static func stripVariationSelectors(_ text: String) -> String {
        String(text.unicodeScalars.filter { $0.value != 0xFE0E && $0.value != 0xFE0F })
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func iconGlyph(for text: String) -> String? {
        switch stripVariationSelectors(text) {
        case "\u{2611}": return "\u{2611}" // selectAll -> select-all
        case "\u{2750}": return "\u{2750}" // copy -> copy
        case "\u{2702}", "\u{2701}", "\u{2704}": return "\u{2702}" // cut -> scissors (incl. ✁ ✄)
        case "\u{25A3}": return "\u{25A3}" // paste -> clipboard (key hint)
        default: return nil
        }
    }

    /// Maps all signs eligible to become a Tabler icon on a key (section G + section H).
    static func keySignIconGlyph(for text: String) -> String? {
        if let editGlyph = iconGlyph(for: text) { return editGlyph }
        switch stripVariationSelectors(text) {
        case "\u{00D7}": return "\u{eb55}" // x
        case "\u{21BB}": return "\u{eb13}" // refresh
        case "\u{25BE}", "\u{2304}": return "\u{ea5f}" // chevron-down
        case "\u{2303}": return "\u{ea62}" // chevron-up
        case "\u{2192}": return "\u{ea1f}" // arrow-right
        case "\u{1F310}": return "\u{eb54}" // world
        case "\u{232B}": return "\u{ea2d}" // backspace
        case "\u{21B5}", "\u{21A9}", "\u{23CE}": return "\u{ea7c}" // corner-down-left
        case "\u{21E7}": return "\u{eddd}" // arrow-big-up
        case "\u{21EA}": return "\u{efef}" // arrow-big-up-lines
        default: return nil
        }
    }

    /// Amendment 10: A sign that may become an icon (sections G and H) is drawn as
    /// TEXT wherever it stands on `key` when ANY command of `key` (tap, long press,
    /// swipes, alternates, and their English variants) types that exact text
    /// (`input`, `directInput`, `rimeInput`; ignoring U+FE0E / U+FE0F). Otherwise it
    /// becomes an icon only when `key` has at least one command that types nothing.
    static func iconGlyph(for text: String, on key: KeyTaoKeySpec) -> String? {
        guard let glyph = keySignIconGlyph(for: text) else { return nil }
        let normalized = stripVariationSelectors(text)
        var hasNonTypingCommand = false

        func isTextCommand(_ command: KeyTaoKeyCommand) -> Bool {
            command.type == KeyTaoCommandType.input
                || command.type == KeyTaoCommandType.directInput
                || command.type == KeyTaoCommandType.rimeInput
        }

        func inspect(_ command: KeyTaoKeyCommand?, implicitText: String? = nil) -> Bool {
            if let command {
                if isTextCommand(command) {
                    if let value = command.value, stripVariationSelectors(value) == normalized {
                        return true
                    }
                    if let fallback = command.fallbackValue, stripVariationSelectors(fallback) == normalized {
                        return true
                    }
                } else {
                    hasNonTypingCommand = true
                }
            } else if let implicitText, stripVariationSelectors(implicitText) == normalized {
                return true
            }
            return false
        }

        if inspect(key.action, implicitText: key.value ?? key.label) { return nil }
        if key.asciiAction != nil || key.asciiValue != nil || key.asciiLabel != nil {
            if inspect(key.asciiAction, implicitText: key.asciiValue ?? key.asciiLabel) { return nil }
        }
        if inspect(key.longPress) { return nil }
        if inspect(key.asciiLongPress) { return nil }
        if inspect(key.swipeUp) { return nil }
        if inspect(key.swipeDown) { return nil }
        if inspect(key.swipeLeft) { return nil }
        if inspect(key.swipeRight) { return nil }
        for alt in key.alternates ?? [] {
            if inspect(alt.action, implicitText: alt.value ?? alt.label) { return nil }
        }
        for alt in key.asciiAlternates ?? [] {
            if inspect(alt.action, implicitText: alt.value ?? alt.label) { return nil }
        }
        for item in key.stack ?? [] {
            if inspect(item.action, implicitText: item.value ?? item.label) { return nil }
            if item.asciiAction != nil || item.asciiValue != nil || item.asciiLabel != nil {
                if inspect(item.asciiAction, implicitText: item.asciiValue ?? item.asciiLabel) { return nil }
            }
        }
        return hasNonTypingCommand ? glyph : nil
    }

    static func usesIconFont(_ hint: String) -> Bool {
        iconGlyph(for: hint) != nil
    }

    static func resolvedGlyph(for text: String, isHintOrSlot: Bool, isEditAction: Bool) -> String? {
        guard isHintOrSlot || isEditAction else { return nil }
        return iconGlyph(for: text)
    }

    static func keyIconGlyph(forEditAction action: String?) -> String? {
        switch action {
        case "selectAll": return "\u{2611}"
        case "copy": return "\u{2750}"
        case "cut": return "\u{2702}"
        case "paste": return "\u{25A3}"
        default: return nil
        }
    }

    /// Icon and name of what a toolbar button does, the same on every platform
    /// (`crates/keytao-theme/fixtures/toolbar_icons.json`). Nil for actions that type text,
    /// and for the language switch, whose icon follows the current mode.
    static func toolbarAction(_ command: KeyTaoKeyCommand) -> (glyph: String, name: String)? {
        switch command.type {
        case KeyTaoCommandType.input, KeyTaoCommandType.directInput, KeyTaoCommandType.rimeInput,
             KeyTaoCommandType.mode:
            return nil
        case KeyTaoCommandType.edit:
            switch command.value {
            case "undo": return ("\u{eb77}", "撤销")
            case "redo": return ("\u{eb78}", "重做")
            case "forwardDelete": return ("\u{f8c8}", "向后删")
            case "paste": return ("\u{f089}", "粘贴")
            case "copy": return ("\u{2750}", "复制")
            case "cut": return ("\u{2702}", "剪切")
            case "selectAll": return ("\u{2611}", "全选")
            case "lineStart", "home": return ("\u{ec89}", "行首")
            case "lineEnd", "end": return ("\u{ec8a}", "行尾")
            case "cursorLeft", "left": return ("\u{ea19}", "左移")
            case "cursorRight", "right": return ("\u{ea1f}", "右移")
            case "cursorUp": return ("\u{ea25}", "上移")
            case "cursorDown": return ("\u{ea16}", "下移")
            case "selectLeft": return ("\u{f8c6}", "向左选")
            case "selectRight": return ("\u{f8c7}", "向右选")
            case "toggleSelection": return ("\u{eeae}", "选区")
            case "clearAll": return ("\u{eb41}", "清空")
            case "tab": return ("\u{eb92}", "制表符")
            case "repeatCommit": return ("\u{eb72}", "重复上次")
            default: return ("\u{ee6d}", "编辑")
            }
        case KeyTaoCommandType.panel:
            switch command.value {
            case "clipboard": return ("\u{ea6f}", "剪贴板")
            case "phrases": return ("\u{eaef}", "短语")
            case "settings": return ("\u{eb20}", "设置")
            case "close": return ("\u{eb55}", "关闭")
            case "addWord": return ("\u{f2a5}", "加词")
            case "ai": return ("\u{f6d7}", "AI")
            case "rime": return ("\u{edba}", "Rime")
            default: return ("\u{ebd6}", "面板")
            }
        case KeyTaoCommandType.openPage:
            switch command.value {
            case "add-word": return ("\u{f2a5}", "加词")
            case "settings": return ("\u{eb20}", "设置")
            default: return ("\u{ea99}", "应用页面")
            }
        case KeyTaoCommandType.keyboardMode:
            switch command.value {
            case "editor": return ("\u{ee6d}", "选择")
            case "emoji", "emoji:last": return ("\u{eaf7}", "Emoji")
            case "numbers": return ("\u{f554}", "123")
            case "symbols", "symbols:last": return ("\u{eabc}", "符号")
            case "letters": return ("\u{f567}", "ABC")
            case "back": return ("\u{ea60}", "返回")
            default: return ("\u{ebd6}", "键盘")
            }
        case KeyTaoCommandType.rimeMenu, KeyTaoCommandType.rimeSchema, KeyTaoCommandType.rimeOption:
            return ("\u{edba}", "Rime")
        case KeyTaoCommandType.oneHanded: return ("\u{eada}", "单手")
        case KeyTaoCommandType.floating: return ("\u{ed35}", "悬浮")
        case KeyTaoCommandType.dismissKeyboard: return ("\u{ec7f}", "收起")
        case KeyTaoCommandType.backspace, KeyTaoCommandType.backspaceGesture: return ("\u{ea2d}", "退格")
        case KeyTaoCommandType.enter: return ("\u{ea7c}", "回车")
        case KeyTaoCommandType.space: return ("\u{ec0c}", "空格")
        case KeyTaoCommandType.reset: return ("\u{eb13}", "清空编码")
        case KeyTaoCommandType.nextInputMethod, KeyTaoCommandType.keyboardPicker: return ("\u{eb54}", "切换输入法")
        case KeyTaoCommandType.nextCandidatePage: return ("\u{ea61}", "下一页")
        case KeyTaoCommandType.previousCandidatePage: return ("\u{ea60}", "上一页")
        case KeyTaoCommandType.shift: return ("\u{eddd}", "大写")
        case KeyTaoCommandType.setting: return ("\u{eb20}", "设置")
        default: return ("\u{ebd6}", "键盘")
        }
    }

    /// The words the user gave a toolbar button. Nil when there are none: an empty label, or a
    /// name KeyTao itself saved as the label ("行首", "快捷1").
    static func toolbarWords(_ label: String, name: String? = nil) -> String? {
        let words = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if words.isEmpty || words == name { return nil }
        if words.range(of: "^快捷[0-9]+$", options: .regularExpression) != nil { return nil }
        return words
    }

    /// What a toolbar button with an action shows: its icon, or the user's own words.
    static func toolbarFace(label: String, command: KeyTaoKeyCommand) -> (glyph: String?, text: String) {
        let action = toolbarAction(command)
        guard let words = toolbarWords(label, name: action?.name) else {
            if let action { return (action.glyph, action.name) }
            let typed = String((command.value ?? "").prefix(4))
            return (nil, typed.isEmpty ? "输入" : typed)
        }
        if let action, let sign = keySignIconGlyph(for: words) { return (sign, action.name) }
        return (nil, words)
    }
}

final class KeyTaoIOSKeyboardView: UIView {
    weak var delegate: KeyTaoIOSKeyboardViewDelegate?

    private let fontSize: CGFloat = 20
    private let labelSize: CGFloat = 15
    private let commentSize: CGFloat = 16
    private let preeditSize: CGFloat = 15
    private let panelGap: CGFloat = 4
    private let stackedCandidateHeight: CGFloat = 46

    private struct KeyRect {
        var spec: KeyTaoKeySpec
        var rect: CGRect
        var sticky: Bool = false
        var role: KeyTaoKeyVisualRole = .key
        var isWideBrowseCell: Bool = false
        var isEmojiResult: Bool = false
    }

    private struct ActiveTouch {
        var key: KeyRect
        var keyIndex: Int
        let originKey: KeyRect
        let originKeyIndex: Int
        var touchStart: CGPoint
        var currentTouchPoint: CGPoint
        let touchStartUptime: TimeInterval
        var longPressConsumed = false
        var backspaceGestureUnits = 0
        var backspaceGestureConsumed = false
        var backspaceGestureBegan = false
        var pressedStackIndex: Int?
        var stackDrag: KeyTaoSymbolStackDrag?
        var alternatePanel: AlternatePanel?
        var longPressWorkItem: DispatchWorkItem?
        var repeatTimer: Timer?
        var cursorGesture: KeyTaoCursorGestureTracker?
    }

    private struct AlternateOption {
        var label: String
        var command: KeyTaoKeyCommand
    }

    private struct AlternatePanel {
        var options: [AlternateOption]
        var rect: CGRect
        var selectionRect: CGRect
        var selectionTracker: KeyTaoAlternateSelectionTracker
        var selectedIndex: Int?
        var openedAt: CFTimeInterval
    }

    private struct ActiveRowSpan {
        var weight: CGFloat
        var reservedWidth: CGFloat? = nil
        var remainingRows: Int
    }

    private struct CandidateRect {
        var identifierIndex: Int
        var selectIndex: Int
        var rect: CGRect
        var global: Bool
        var command: KeyTaoKeyCommand?
        var drawingRect: CGRect? = nil
        var pageIndex: Int = 0
        var label: String = ""
        var accessibilityLabel: String? = nil
        var comment: String?
        var clipboardKey: String? = nil
        var selected: Bool = false
        var isRimeToggle: Bool = false
    }

    private struct ExpandedChoiceGroupChrome {
        var title: String
        var titleRect: CGRect
        var clippedTitleRect: CGRect?
        var trackRect: CGRect?
    }

    private struct CandidateMenuState {
        var globalIndex: Int
        var pageIndex: Int?
        var text: String
        var code: String
        var request: KeyTaoCandidateWordRequest?
        var deletionUnavailable: Bool = false
        var habitSuggestionOnly: Bool = false

        var label: String { habitSuggestionOnly ? text : "\(text) · 编码 \(code)" }

        var actions: [String] {
            if habitSuggestionOnly {
                return ["forget_habit"]
            }
            return keyTaoCandidateWordActions(
                hasTarget: request != nil,
                hasPackage: request?.packageKey?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
                canDelete: !deletionUnavailable
            )
        }
    }

    private struct CandidateMenuActionRect {
        var action: String
        var rect: CGRect
    }

    private struct ClipboardDeleteRect {
        var key: String
        var isMedia: Bool
        var rect: CGRect
        var togglesPin: Bool = false
        var pinned: Bool = false
    }

    private struct CandidateDrawItem {
        var identifierIndex: Int
        var selectIndex: Int
        var label: String
        var text: String
        var comment: String?
        var selected: Bool
        var global: Bool
        var command: KeyTaoKeyCommand?
        var clipboardKey: String? = nil
        var clipboardEntry: ClipboardEntry? = nil
        var style: KeyTaoPanelItemStyle = .standard
        var statusLabel: String? = nil
        var minimumValue: CGFloat? = nil
        var maximumValue: CGFloat? = nil
        var value: CGFloat? = nil
        var step: CGFloat? = nil
        var swatches: [String] = []
        var radioGroupID: Int = 0
    }

    private struct ToolbarAction {
        var label: String
        var command: KeyTaoKeyCommand
        var selected: Bool = false
        var secondaryLabel: String?
        var icon: KeyTaoToolbarIcon?
        var longPressCommand: KeyTaoKeyCommand?
        var id: String?
        var accessibilityLabel: String? = nil
        var accessibilityHint: String? = nil
    }

    private struct ToolbarRect {
        var action: ToolbarAction
        var rect: CGRect
        var drawingRect: CGRect? = nil
        var suggestionItem: KeyTaoClipboardSuggestionItem? = nil
        var fixedButton: Bool = false
    }

    private struct KeyPressAnimationState {
        var progress: CGFloat
        var startProgress: CGFloat
        var target: CGFloat
        var elapsed: TimeInterval
    }

    private struct ShadowLayer {
        let color: KeyTaoThemeColor
        var offsetX: CGFloat = 0
        let offsetY: CGFloat
        let blur: CGFloat
        var opacity: CGFloat = 1
    }

    private struct CachedPressFx {
        let key: KeyTaoKeySpec
        let command: String
        let selected: Bool
        let english: Bool
        let fx: KeyTaoIOSPressFx?
        let radius: CGFloat
    }

    private struct PressFxGlyph {
        let fx: KeyTaoIOSPressFx
        let rect: CGRect
        let value: String
        var isEditAction: Bool = false
    }

    private enum MotionlessPressFx {
        case instant, glass, cancelled
    }

    private enum VerticalScrollSurface {
        case expandedPanel
        case symbolKeyboard
    }

    private var config: KeyTaoIOSImeConfig
    private var settingsConfig: KeyTaoIOSImeConfig
    private var theme: KeyTaoImeTheme
    private let themeRoot: URL
    private var backgroundImageSignature: String?
    private var keyboardBackgroundImage: UIImage?
    private var keyboardBackgroundGradient: CGGradient?
    private var keyGradients: [[KeyTaoThemeColor]: CGGradient] = [:]
    private var keyboardTexture: UIColor?
    private var keyboardTextureScale: CGFloat = 0
    private var keyDrawingPadding = CGSize(width: 6, height: 5)
    private var bubbleDrawingPadding = CGSize(width: 6, height: 5)
    private var bubbleShadows: [ShadowLayer] = []
    private var keyInset = CGSize.zero
    private var candidateBackdrop: UIVisualEffectView?
    private var candidateBackdropMaterial: String?
    private var keyGlassGroup: UIVisualEffectView?
    private var keyGlassBackdrop: UIImageView?
    private var keyGlassViews: [UIVisualEffectView] = []
    private final class FeedbackOverlayView: UIView {
        weak var owner: KeyTaoIOSKeyboardView?
        var recordInvalidationsForTesting = false
        var invalidatedRectsForTesting: [CGRect] = []
        var fullRedrawCountForTesting = 0

        override init(frame: CGRect) {
            super.init(frame: frame)
            isOpaque = false
            backgroundColor = .clear
            isUserInteractionEnabled = false
            isAccessibilityElement = false
            accessibilityElementsHidden = true
            contentMode = .redraw
        }

        required init?(coder: NSCoder) { nil }

        override func setNeedsDisplay() {
            if recordInvalidationsForTesting {
                fullRedrawCountForTesting += 1
            }
            super.setNeedsDisplay()
        }

        override func setNeedsDisplay(_ rect: CGRect) {
            let aligned = owner?.pixelAlignedDirtyRect(rect) ?? rect
            if recordInvalidationsForTesting {
                invalidatedRectsForTesting.append(aligned)
            }
            super.setNeedsDisplay(aligned)
        }

        override func draw(_ rect: CGRect) {
            owner?.drawKeyFeedbackOverlays(in: rect)
        }
    }

    private struct InlineCandidateMetricsKey: Equatable {
        let candidateSignature: String
        let preedit: String
        let fontFamily: String?
        let fontFile: String?
        let fontIndex: Int?
        let fontWeight: KeyTaoThemeFontWeight
        let candidateFontScale: CGFloat
        let candidateBarHeightDp: CGFloat
        let styleFontScale: CGFloat
        let labelFontSize: CGFloat?
        let commentFontSize: CGFloat
        let labelSuffix: String?
        let desktopLabelSuffix: String
        let showComment: Bool
        let commentPosition: String?
        let paddingX: CGFloat
        let inlineGap: CGFloat
        let panelGap: CGFloat
        let inlineHeight: CGFloat
        let barItemHeight: CGFloat
        let twoLinePreeditFontSize: CGFloat
    }

    private struct InlineCandidateMetricsCache {
        var key: InlineCandidateMetricsKey?
        var items: [CandidateDrawItem] = []
        var widths: [CGFloat] = []
        var naturalWidth: CGFloat = 0
        var preeditWidth: CGFloat = 0
    }
    private let dismissKeyboardButton = UIButton(type: .system)
    private let candidateAiBar = KeyTaoIOSCloudBar()
    private var aiRowModel = KeyTaoCandidateAiRowModel(delayMs: 0)
    private var inlineCandidateMetricsCache = InlineCandidateMetricsCache()
    private var lastInteractiveRectsBounds: CGRect = .zero
    private var animateNextAiBarTransition = false
    private(set) var keyboardLayoutRebuildCountForTesting = 0
    private(set) var candidateMeasureCountForTesting = 0
    var onSelectCloudCandidate: ((KeyTaoCandidate) -> Void)?
    var onDismissCloudPrediction: (() -> Void)?
    var onPredictionInUse: (() -> Void)?
    var onForgetHabitSuggestion: ((String) -> Void)?
    private let feedbackOverlayView = FeedbackOverlayView()
    private var feedbackOverlayState = KeyTaoFeedbackOverlayDirtyState()
    var recordInvalidationsForTesting = false {
        didSet {
            feedbackOverlayView.recordInvalidationsForTesting = recordInvalidationsForTesting
            if recordInvalidationsForTesting {
                keyboardInvalidatedRectsForTesting.removeAll()
                keyboardFullRedrawCountForTesting = 0
                feedbackOverlayView.invalidatedRectsForTesting.removeAll()
                feedbackOverlayView.fullRedrawCountForTesting = 0
            }
        }
    }
    private(set) var keyboardInvalidatedRectsForTesting: [CGRect] = []
    private(set) var keyboardFullRedrawCountForTesting = 0
    var overlayInvalidatedRectsForTesting: [CGRect] { feedbackOverlayView.invalidatedRectsForTesting }
    var overlayFullRedrawCountForTesting: Int { feedbackOverlayView.fullRedrawCountForTesting }
    private var alternatePanelTapTouch: (tapID: ObjectIdentifier, ownerID: ObjectIdentifier)?
    private var hasValidPostCommitCloudBar: Bool {
        allowsCloudBar
            && aiRowModel.mode == .afterCommit
            && !aiRowModel.visibleSuggestions.isEmpty
    }

    var replacesToolbarWithCloudBar: Bool {
        hasValidPostCommitCloudBar && candidateBarContent() == .toolbar
    }

    private(set) var isPastingClipboardSuggestion = false
    var hasVisibleClipboardSuggestions: Bool { !visibleClipboardSuggestions.isEmpty }
    var visibleClipboardSuggestionTextsForTesting: [String] { visibleClipboardSuggestions.map(\.text) }
    var visibleClipboardSuggestionIDsForTesting: [String] { visibleClipboardSuggestions.map(\.id) }

    var allowsCloudBar: Bool {
        !hostTraits.bypassesRime && !hostTraits.isSensitive
            && !rawKeyboardEnglishMode && !candidatePanelExpanded
            && voiceDisplayPhase == .idle && !functionPanelActive && !isEmojiSearching
            && !usesFullHeightSymbolKeyboard() && visibleClipboardSuggestions.isEmpty
            && !handwritingHasCandidates && candidateMenu == nil
    }
    private struct PendingHandwritingToggleTouch {
        let identifier: ObjectIdentifier
        let downLocalPoint: CGPoint
        var bufferedLocalPoints: [CGPoint]
    }
    private var handwritingPadView: KeyTaoIOSHandwritingPadView?
    private var handwritingPadKeyIndex: Int?
    private var handwritingPadRect: CGRect = .zero
    private var handwritingPadVisible: Bool = false
    private var lastHandwritingPadSize: CGSize = .zero
    private var handwritingTouchIdentifier: ObjectIdentifier?
    private var handwritingTouchIgnored: Bool = false
    private var dispatchingHandwritingStrokeDownIdentifier: ObjectIdentifier?
    private var handwritingDownloadButtonTouchIdentifier: ObjectIdentifier?
    private var pendingHandwritingToggleTouch: PendingHandwritingToggleTouch?
    private var handwritingDownloadState: KeyTaoHandwritingDownloadState = .checking
    private var handwritingModelInfo: KeyTaoHandwritingModelInfo = .fallbackIPhone
    private var handwritingHasCandidates: Bool = false
    private var handwritingTallAvailable: Bool = false
    private var handwritingTallActive: Bool = false
    private var handwritingTallExtraHeight: CGFloat = 0
    private var handwritingPointerIDs: [ObjectIdentifier: Int] = [:]
    private var nextHandwritingPointerID: Int = 1
    private var voiceFeatureAvailable = false
    private var voiceFieldAllowed = true
    private(set) var voiceDisplayPhase: KeyTaoVoiceDisplayPhase = .idle
    internal let voiceBarWaveView = KeyTaoVoiceBarWaveView()
    private var voiceBarTouchIdentifier: ObjectIdentifier?
    private var voiceClosePressed = false
    private var voiceLongPressSuppressed = false
    var voiceLiveLevelProvider: (() -> (level: Float, timestamp: Double)?)? {
        get { voiceBarWaveView.liveLevelProvider }
        set { voiceBarWaveView.liveLevelProvider = newValue }
    }
    private static let backgroundImageQueue = DispatchQueue(label: "ink.rea.keytao.keyboard.background", qos: .utility)
    private var state: KeyTaoImeState
    private var layoutPresentation = KeyTaoIOSKeyboardLayoutPresentation(
        mode: .full,
        alternativeMode: .oneHanded,
        side: .right
    )
    private var availabilityMessage: String?
    private var switchHintMessage: String?
    private var switchHintHideWorkItem: DispatchWorkItem?
    private var navigation = KeyTaoKeyboardNavigation()
    private var layerMode: KeyTaoKeyboardLayer { navigation.layer }
    private var shiftState: KeyTaoShiftState {
        get { navigation.shift }
        set { navigation.shift = newValue }
    }
    private var showsInputModeSwitchKey = true
    private var capabilities = KeyTaoEngineCapabilities.current
    private var hostTraits = KeyTaoHostTraits.default
    private var hapticsAvailable = true
    private var hapticsAccessMessageShown = false
    private let customKeySoundPlayer = KeyTaoIOSKeySoundPlayer()
    private var lastShiftTap = Date.distantPast
    private var functionPanelActive: Bool {
        if case .function = navigation.panel { return true }
        return false
    }
    private var functionPanelMode: KeyTaoFunctionPanelMode {
        if case .function(let mode) = navigation.panel { return mode }
        return .rime
    }
    private var rimeOptionsState = KeyTaoRimeOptionsState.empty
    var themeOptionsForOpenPanel: [KeyTaoThemeOption]?
    // Keep engine schema identity independent of transient panel state.
    private var currentRimeSchemaID: String?
    private var englishSchemaID: String?
    private var lastLayoutWasEnglish = false
    private var stackOffsets: [Int: CGFloat] = [:]
    private var rawKeyboardEnglishMode: Bool {
        let schemaID = state.schemaId.isEmpty ? currentRimeSchemaID : state.schemaId
        return hostTraits.bypassesRime || state.asciiMode || (englishSchemaID != nil && schemaID == englishSchemaID)
    }
    private var isEnglishMode: Bool {
        if isEmojiSearching { return isSearchEnglish }
        let schemaID = state.schemaId.isEmpty ? currentRimeSchemaID : state.schemaId
        return hostTraits.bypassesRime || state.asciiMode || (englishSchemaID != nil && schemaID == englishSchemaID)
    }
    var learningEnabled: Bool = true {
        didSet {
            if oldValue != learningEnabled {
                visibleRecentEmojis = visibleRecentList(recentEmojis)
                visibleRecentSymbols = visibleRecentList(recentSymbols)
                refreshSearchResults()
                invalidateLayoutAndDisplay()
            }
        }
    }
    private var rimeOptionsLoading = false
    private var schemeOperationProgress: String?
    private var rimeSchemaSelection: (token: UUID, message: String)?
    private var expandedCandidates: [KeyTaoCandidate] = []
    private var expandedCandidateOrigin: KeyTaoCandidateWordRequest?
    private var expandedCandidatesLoading = false
    private var clipboardItemsLoading = false
    private var clipboardItems: [ClipboardEntry] = []
    private var clipboardClearConfirmationPending = false
    private var clipboardFullAccess = false
    private var clipboardSuggestionItems: [KeyTaoClipboardSuggestionItem] = []
    private var clipboardSuggestionScrollX: CGFloat = 0
    private var clipboardSuggestionContentWidth: CGFloat = 0
    private var clipboardSuggestionViewport: CGRect = .zero
    private var clipboardSuggestionTouchStartScrollX: CGFloat = 0
    private var clipboardSuggestionTouchGuard = KeyTaoClipboardSuggestionTouchGuard()
    private var clipboardSuggestionPrunePending = false
    private var clipboardSuggestionExpiryWorkItem: DispatchWorkItem?
    private var expandedCandidateItemsCacheSignature = ""
    private var expandedCandidateItemsCache: [CandidateDrawItem] = []
    private var expandedCandidateScrollY: CGFloat = 0
    private var expandedCandidateOverscrollY: CGFloat = 0
    private var expandedCandidateContentHeight: CGFloat = 0
    private var keyboardScrollY: CGFloat = 0
    private var keyboardOverscrollY: CGFloat = 0
    private var keyboardTouchStartY: CGFloat = 0
    private var keyboardTouchStartScrollY: CGFloat = 0
    private var keyboardDragging = false
    private var keyboardScrollTouchActive = false
    private var keyboardScrollContentHeight: CGFloat = 0
    private var keyboardScrollViewportHeight: CGFloat = 0
    private var keyboardScrollViewportTop: CGFloat = 0
    private var keyboardScrollViewportBottom: CGFloat = 0
    private var expandRequestToken = 0

    private struct ResolvedKeyStatesStamp: Equatable {
        var generation: Int
        var english: Bool
        var shiftState: KeyTaoShiftState
        var shiftHighlighted: Bool
        var schemaName: String
        var returnKeyLabel: String?
        var categorized: Bool
        var emojiSearchEnglish: Bool
        var modeHintEnglishText: String
        var modeHintChineseText: String
        var enterIcon: Bool
        var chordComposer: Bool
        var isSymbolLayer: Bool
    }

    private let keyHitLayout = KeyTaoImmediateHitLayout<KeyRect>()
    private var keyRectsGeneration = 0
    private var resolvedKeyStates: [KeyTaoResolvedKeyDrawState] = []
    private var resolvedKeyStatesStamp: ResolvedKeyStatesStamp?
    private var keyRects: [KeyRect] {
        get { keyHitLayout.items }
        set {
            keyHitLayout.rebuild(newValue)
            keyRectsGeneration &+= 1
        }
    }
    private struct ShadowCacheKey: Hashable {
        let widthMilliPx: Int
        let heightMilliPx: Int
        let subXMilliPx: Int
        let subYMilliPx: Int
        let radius: CGFloat
        let color: KeyTaoThemeColor
        let offsetX: CGFloat
        let offsetY: CGFloat
        let blur: CGFloat
        let opacity: CGFloat
        let scale: CGFloat
    }

    private struct CachedShadowImage {
        let image: CGImage
        let width: CGFloat
        let height: CGFloat
    }

    private struct BackgroundGradientCacheKey: Hashable {
        let width: CGFloat
        let height: CGFloat
        let angle: CGFloat
        let stops: [KeyTaoThemeColor]
        let scale: CGFloat
    }

    /// Snapshot of everything drawn or laid out in the keyboard area (below/outside the candidate bar).
    private struct KeysAreaSnapshot: Equatable {
        let layerMode: KeyTaoKeyboardLayer
        let panel: KeyTaoNavigationPanel?
        let isEmojiSearching: Bool
        let isSearchEnglish: Bool
        let isEnglishMode: Bool
        let asciiMode: Bool
        let isTemporaryEnglishActive: Bool
        let shiftState: KeyTaoShiftState
        let isShiftKeyHighlighted: Bool
        let usesFullHeightSymbolKeyboard: Bool
        let schemaName: String
        let schemaId: String
        let isPackageSwitcher: Bool
        let chordComposer: Bool
        let returnKeyLabel: String?
        let voiceOfferedOnSpace: Bool
        let disabledEditKeyIndices: [Int]
        let expandedOrSearchState: KeyTaoImeState?
    }

    /// Snapshot of everything drawn or laid out in the candidate bar.
    private struct CandidateBarSnapshot: Equatable {
        let content: KeyTaoCandidateBarContent
        let displayedPreedit: String
        let cursor: Int
        let candidatePanel: KeyTaoPanelModel
        let page: Int
        let pageSize: Int
        let highlightedCandidateIndex: Int
        let schemaName: String
        let message: String?
        let backspacePreviewText: String?
        let backspacePreviewPendingSelection: Bool
        let candidateMenuActions: [String]
        let candidateMenuLabel: String?
        let clipboardSuggestionIDs: [String]
        let voiceDisplayPhase: KeyTaoVoiceDisplayPhase
        let aiLayout: KeyTaoCandidateAiRowLayout
        let aiSuggestions: [KeyTaoCandidateAiItem]
        let aiMode: KeyTaoCandidateAiRowModel.Mode
        let aiSource: String?
        let aiPanelLoading: Bool
        let hasValidPostCommitCloudBar: Bool
        let isEmojiSearching: Bool
        let memoryReminderStep: Int?
    }

    private var shadowImageCache: [ShadowCacheKey: CachedShadowImage] = [:]
    private static let maxShadowImageCacheEntries = 160
    private var backgroundGradientCacheKey: BackgroundGradientCacheKey?
    private var backgroundGradientImage: CGImage?
    private var themeDrawingCacheValid = true
    private var lastKeysAreaSnapshot: KeysAreaSnapshot?
    private var lastCandidateBarSnapshot: CandidateBarSnapshot?
    private var lastBrowseScrollYApplied: CGFloat = 0
    private var activeDrawBackingScale: CGFloat?

    /// Test-only switch to compare cached drawing output against uncached reference drawing.
    static var bypassDrawCachesForTesting = false

    var cachedDrawObjectCountForTesting: Int {
        shadowImageCache.count
            + (backgroundGradientImage != nil ? 1 : 0)
    }

    private func currentDrawingScale(in context: CGContext?) -> CGFloat {
        if let activeDrawBackingScale {
            return activeDrawBackingScale
        }
        if let context {
            let sx = hypot(context.ctm.a, context.ctm.b)
            if sx.isFinite, sx >= 1 {
                return sx
            }
        }
        return max(traitCollection.displayScale, 1)
    }

    /// Renders `draw` into a `DeviceRGB` `CGImage` using UIKit's `UIGraphicsBeginImageContextWithOptions`
    /// so `BaseCTM`, shadow coordinates, and color space match UIKit's backing store bit-for-bit
    /// without per-blit sRGB-to-DeviceRGB color conversion.
    private static func renderUIKitCGImage(
        size: CGSize,
        opaque: Bool,
        scale: CGFloat,
        draw: (CGContext) -> Void
    ) -> CGImage? {
        guard size.width > 0, size.height > 0 else { return nil }
        return autoreleasepool {
            UIGraphicsBeginImageContextWithOptions(size, opaque, scale)
            guard let ctx = UIGraphicsGetCurrentContext() else {
                UIGraphicsEndImageContext()
                return nil
            }
            draw(ctx)
            let image = UIGraphicsGetImageFromCurrentImageContext()?.cgImage
            UIGraphicsEndImageContext()
            return image
        }
    }

    /// Draws a flipped-origin `CGImage` into a flipped UIKit `CGContext`.
    private static func drawFlippedCGImage(_ image: CGImage, in rect: CGRect, context: CGContext) {
        context.saveGState()
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(origin: .zero, size: rect.size))
        context.restoreGState()
    }

    private func clearSurfaceAndGlyphCaches() {
        shadowImageCache.removeAll(keepingCapacity: false)
        backgroundGradientCacheKey = nil
        backgroundGradientImage = nil
    }

    private func currentKeysAreaSnapshot() -> KeysAreaSnapshot {
        var disabledEditIndices: [Int] = []
        var voiceOffered = false
        for (index, item) in keyRects.enumerated() where item.role == .key {
            if isUnsupportedEditKey(item.spec) {
                disabledEditIndices.append(index)
            }
            if !voiceOffered && isVoiceInputOffered(item.spec) {
                voiceOffered = true
            }
        }
        return KeysAreaSnapshot(
            layerMode: layerMode,
            panel: navigation.panel,
            isEmojiSearching: isEmojiSearching,
            isSearchEnglish: isSearchEnglish,
            isEnglishMode: isEnglishMode,
            asciiMode: state.asciiMode,
            isTemporaryEnglishActive: isTemporaryEnglishActive,
            shiftState: shiftState,
            isShiftKeyHighlighted: isShiftKeyHighlighted,
            usesFullHeightSymbolKeyboard: usesFullHeightSymbolKeyboard(),
            schemaName: state.schemaName,
            schemaId: state.schemaId,
            isPackageSwitcher: state.isPackageSwitcher,
            chordComposer: state.chordComposer,
            returnKeyLabel: hostTraits.returnKeyLabel,
            voiceOfferedOnSpace: voiceOffered,
            disabledEditKeyIndices: disabledEditIndices,
            expandedOrSearchState: (candidatePanelExpanded || isEmojiSearching) ? state : nil
        )
    }

    private func currentCandidateBarSnapshot() -> CandidateBarSnapshot {
        CandidateBarSnapshot(
            content: candidateBarContent(),
            displayedPreedit: displayedBarPreedit,
            cursor: state.cursor,
            candidatePanel: state.candidatePanel,
            page: state.page,
            pageSize: state.pageSize,
            highlightedCandidateIndex: state.highlightedCandidateIndex,
            schemaName: state.schemaName,
            message: candidateBarMessage,
            backspacePreviewText: backspacePreviewText,
            backspacePreviewPendingSelection: backspacePreviewPendingSelection,
            candidateMenuActions: candidateMenu?.actions ?? [],
            candidateMenuLabel: candidateMenu?.label,
            clipboardSuggestionIDs: visibleClipboardSuggestions.map(\.id),
            voiceDisplayPhase: voiceDisplayPhase,
            aiLayout: aiRowModel.currentLayout(),
            aiSuggestions: aiRowModel.visibleSuggestions,
            aiMode: aiRowModel.mode,
            aiSource: aiRowModel.predictionSource,
            aiPanelLoading: aiPanelLoading,
            hasValidPostCommitCloudBar: hasValidPostCommitCloudBar,
            isEmojiSearching: isEmojiSearching,
            memoryReminderStep: memoryReminderStep
        )
    }

    private var keyRectsCategorized = false
    private var activeRowVerticalGap: CGFloat?
    private var accessibilityElementsDirty = true
    private var inlineCandidateRects: [CandidateRect] = []
    private var expandedCandidateRects: [CandidateRect] = []
    private var expandedSectionRects: [Int: CGRect] = [:]
    private var expandedChoiceGroups: [ExpandedChoiceGroupChrome] = []
    private var expandedSegmentedChoiceIDs: Set<Int> = []
    private var clipboardDeleteRects: [ClipboardDeleteRect] = []
    private var candidateRects: [CandidateRect] {
        inlineCandidateRects + expandedCandidateRects
    }
    private var toolbarRects: [ToolbarRect] = []
    private var candidateExpandRect: CGRect?
    private var aiSparkleDisplayLink: CADisplayLink?
    private var aiSparkleStartTime: CFTimeInterval = 0
    private var aiPanelLoading = false
    private var isAiWorking: Bool { aiPanelLoading || aiRowModel.isLoading }

    func setAiPanelLoading(_ loading: Bool) {
        guard aiPanelLoading != loading else { return }
        aiPanelLoading = loading
        syncAiSparkleAnimation()
        let dirty = candidateBarContent() == .toolbar
            ? (visibleToolbarAiButtonDirtyRect() ?? candidateBarDrawingBounds)
            : candidateBarDrawingBounds
        setNeedsDisplay(dirty)
    }

    private func cloudCandidate(from item: KeyTaoCandidateAiItem) -> KeyTaoCandidate {
        KeyTaoCandidate(
            text: item.text,
            comment: nil,
            index: item.index,
            replace: item.replace,
            deleteChars: item.deleteChars,
            replaceTail: item.replaceTail
        )
    }

    private var visibleCloudCandidates: [KeyTaoCandidate] {
        aiRowModel.visibleSuggestions.map { cloudCandidate(from: $0) }
    }

    func updateCloudPredictions(
        candidates: [KeyTaoCandidate],
        postCommit: Bool,
        loading: Bool,
        predictionSource: String? = nil,
        nowMs: Int64? = nil,
        isAsyncPredictionUpdate: Bool = false
    ) {
        let timestampMs = nowMs ?? Int64((ProcessInfo.processInfo.systemUptime * 1000.0).rounded())
        let previousLayout = aiRowModel.currentLayout()
        let beforeBar = currentCandidateBarSnapshot()
        let wasAiWorking = isAiWorking
        let clipboardBlocksAi = !visibleClipboardSuggestions.isEmpty
        let effectiveCandidates = clipboardBlocksAi ? [] : candidates
        let effectivePostCommit = clipboardBlocksAi ? false : postCommit
        let effectiveLoading = clipboardBlocksAi ? false : loading
        let effectiveSource = clipboardBlocksAi ? nil : predictionSource
        let items = effectiveCandidates.enumerated().map { offset, candidate in
            KeyTaoCandidateAiItem(
                index: candidate.index ?? offset,
                text: candidate.text,
                replace: candidate.replace,
                deleteChars: candidate.deleteChars,
                replaceTail: candidate.replaceTail
            )
        }
        let composing = !effectivePostCommit && !state.isPackageSwitcher
            && (!state.candidatePanel.candidates.isEmpty || !displayedBarPreedit.isEmpty)
        let code = !state.preedit.isEmpty ? state.preedit : candidateSignature(state)
        aiRowModel.syncEngineState(
            composing: composing,
            code: code,
            postCommit: effectivePostCommit,
            suggestions: items,
            loading: effectiveLoading,
            predictionSource: effectiveSource,
            nowMs: timestampMs,
            isAsyncPredictionUpdate: isAsyncPredictionUpdate
        )
        let nextLayout = aiRowModel.currentLayout()
        let afterBar = currentCandidateBarSnapshot()
        guard afterBar != (lastCandidateBarSnapshot ?? beforeBar) else {
            syncAiSparkleAnimation()
            // The toolbar draws its own AI icon; start and end of the work are not in the snapshot.
            if wasAiWorking != isAiWorking, let rect = visibleToolbarAiButtonDirtyRect() {
                setNeedsDisplay(rect)
            }
            return
        }
        if previousLayout.isVisible != nextLayout.isVisible
            || previousLayout.isCollapsed != nextLayout.isCollapsed
            || previousLayout.placement != nextLayout.placement {
            animateNextAiBarTransition = true
        }
        if isAsyncPredictionUpdate
            && previousLayout.placement == .afterCommit
            && nextLayout.placement == .afterCommit
            && previousLayout.isVisible
            && nextLayout.isVisible
            && candidateMenu == nil {
            animateNextAiBarTransition = false
            accessibilityElementsDirty = true
            layoutCandidateAiBar(frameOnly: false)
            syncAiSparkleAnimation()
            if keyGlassGroup != nil { layoutKeyGlass() }
            if candidateBackdrop != nil { layoutCandidateBackdrop() }
            lastCandidateBarSnapshot = currentCandidateBarSnapshot()
            return
        }
        if !candidatePanelExpanded, !bounds.isEmpty, !keyRects.isEmpty {
            rebuildCandidateBarOnly()
            setNeedsDisplay(candidateBarDrawingBounds)
        } else {
            invalidateLayoutAndDisplay()
        }
        syncAiSparkleAnimation()
    }

    func presentHabitSuggestionMenuForTesting(_ text: String) {
        presentHabitSuggestionMenu(text)
    }

    func markCloudRowTouchedForTesting() {
        if aiRowModel.markPredictionInUse() {
            onPredictionInUse?()
        }
    }

    func collapseCloudAiRowForTesting() {
        _ = aiRowModel.onCandidateScrollStarted()
        animateNextAiBarTransition = false
        invalidateLayoutAndDisplay()
    }

    func setCloudAiRowDragRatioForTesting(_ ratio: CGFloat) {
        let layout = aiRowModel.currentLayout()
        guard layout.isVisible else { return }
        let clamped = max(0, min(1, ratio))
        let targetWidth = layout.collapsedWidth + (layout.openWidth - layout.collapsedWidth) * clamped
        if aiRowModel.beginHandleDrag(atX: 0) {
            aiRowModel.updateHandleDrag(toX: layout.width - targetWidth)
        }
        animateNextAiBarTransition = false
        invalidateLayoutAndDisplay()
    }

    var cloudAiRowLayoutForTesting: KeyTaoCandidateAiRowLayout {
        aiRowModel.currentLayout()
    }

    var candidateAiBarForTesting: KeyTaoIOSCloudBar { candidateAiBar }
    var isAiWorkingForTesting: Bool { isAiWorking }
    var shouldRunAiSparkleDisplayLinkForTesting: Bool { hasVisibleMovingAiMark }
    var toolbarAiColorForTesting: UIColor { aiSparkleAccentColor() }
    static var sparklePhaseForTesting: CGFloat?
    var inlinePreeditRectForTesting: CGRect { inlinePreeditRect }
    /// Without the 8 pt of spare room in the measured width.
    var inlinePreeditTextWidthForTesting: CGFloat { inlineCandidateMetricsCache.preeditWidth - 8 }
    var candidateScrollXForTesting: CGFloat { candidateScrollX }
    func tickAiSparkleAnimationForTesting() { tickAiSparkleAnimation() }
    func toggleCandidatePanelForTesting() { toggleCandidatePanel() }
    func openSettingsPanelForTesting() { openFunctionPanel(.settings) }
    func closePanelForTesting() { closeCandidatePanel() }
    func closeCandidateMenuForTesting() { activateCandidateMenuAction("close") }
    func scrollToolbarForTesting(to offset: CGFloat) { _ = scrollToolbar(to: offset) }
    var visibleCloudSuggestionTextsForTesting: [String] { aiRowModel.visibleSuggestions.map(\.text) }
    var nextCandidatePageButtonFrameForTesting: CGRect? {
        toolbarRects.first(where: { $0.action.command.type == KeyTaoCommandType.nextCandidatePage })?.drawingRect
    }
    var firstInlineCandidateFrameForTesting: CGRect? { inlineCandidateRects.first?.drawingRect }
    var lastInlineCandidateFrameForTesting: CGRect? { inlineCandidateRects.last?.drawingRect }
    var candidateContentWidthForTesting: CGFloat { candidateContentWidth }
    var candidateViewportWidthForTesting: CGFloat { candidateViewportWidth }
    var inlineCandidateLabelsForTesting: [String] { inlineCandidateMetricsCache.items.map(\.label) }

    func scrollInlineCandidatesForTesting(to offset: CGFloat) {
        let collapsed = aiRowModel.onCandidateScrollStarted()
        if collapsed { candidateAiBar.resetScrollToStart() }
        let prevScrollX = candidateScrollX
        candidateScrollX = KeyTaoInlineCandidateBarLayout.offset(
            offset,
            contentWidth: candidateContentWidth,
            viewportWidth: candidateViewportWidth
        )
        refreshInlineCandidateBarForScrollOrDrag(
            aiStateChanged: collapsed,
            scrollChanged: abs(candidateScrollX - prevScrollX) > 0.01
        )
    }

    func beginAiHandleDragForTesting(atX x: CGFloat) {
        _ = aiRowModel.beginHandleDrag(atX: x)
    }

    func dragAiHandleForTesting(toX x: CGFloat) {
        aiRowModel.updateHandleDrag(toX: x)
        animateNextAiBarTransition = false
        refreshInlineCandidateBarForScrollOrDrag(aiStateChanged: false)
    }

    func endAiHandleDragForTesting(velocityX: CGFloat) {
        _ = aiRowModel.endHandleDrag(velocityX: velocityX)
        animateNextAiBarTransition = false
        refreshInlineCandidateBarForScrollOrDrag(aiStateChanged: true)
    }

    func beginAiAreaDragForTesting(atX x: CGFloat) {
        candidateAiBar.simulateAreaDragBeganForTesting(atX: x)
    }

    func dragAiAreaForTesting(toX x: CGFloat) {
        candidateAiBar.simulateAreaDragChangedForTesting(toX: x)
    }

    @discardableResult
    func endAiAreaDragForTesting(velocityX: CGFloat = 0) -> KeyTaoCandidateAiAreaDragResult? {
        candidateAiBar.simulateAreaDragEndedForTesting(velocityX: velocityX)
    }

    func resetPerfCountersForTesting() {
        keyboardLayoutRebuildCountForTesting = 0
        candidateMeasureCountForTesting = 0
    }

    func simulateAiBarInteractionForTesting(_ interacting: Bool) {
        handleCandidateAiBarInteraction(interacting)
    }

    func simulateAiChipTapForTesting(index: Int, point: CGPoint, downMs: Int64) {
        handleCandidateAiBarTap(KeyTaoIOSCloudBar.TapEvent(
            pointInSuperview: point,
            touchDownTimeMs: downMs,
            isHandle: false,
            suggestionIndex: index,
            isClose: false
        ))
    }

    func aiToolbarAnchorCenter() -> CGPoint? {
        if let item = toolbarRects.first(where: { $0.action.icon == .ai || $0.action.command.value == "ai" }) {
            let rect = item.drawingRect ?? item.rect
            return CGPoint(x: rect.midX, y: rect.midY)
        }
        guard bounds.width > 0 else { return nil }
        return CGPoint(x: bounds.width * 0.35, y: config.candidateBarHeightDp * 0.5)
    }
    private var inlineCandidateViewport: CGRect = .zero
    private var inlinePreeditRect: CGRect = .zero
    private var candidateScrollX: CGFloat = 0
    private var candidateContentWidth: CGFloat = 0
    private var candidateViewportWidth: CGFloat = 0
    private var candidateTouchStartScrollX: CGFloat = 0
    private var toolbarScrollX: CGFloat = 0
    private var toolbarContentWidth: CGFloat = 0
    private var toolbarTouchStartScrollX: CGFloat = 0
    private var toolbarTouchActive = false
    private var toolbarDragging = false
    private var toolbarLongPressWorkItem: DispatchWorkItem?
    private var toolbarLongPressConsumed = false
    private var inlineCandidateTouchActive = false
    private var candidateDragging = false
    private var candidateMenu: CandidateMenuState?
    private var candidateMenuActionRects: [CandidateMenuActionRect] = []
    private var pressedCandidateMenuAction: CandidateMenuActionRect?
    private var candidateLongPressWorkItem: DispatchWorkItem?
    private var candidateLongPressConsumed = false
    private var candidatePanelExpanded: Bool { navigation.panel != nil }
    private var keyPressAnimations: [Int: KeyPressAnimationState] = [:]
    private var keyPressDisplayLink: CADisplayLink?
    private var keyPressLastTimestamp: CFTimeInterval = 0
    private var motionDisplayLink: CADisplayLink?
    private var contentTransitionMode: KeyTaoContentTransitionMode = .panel
    private var contentTransitionStartTime: CFTimeInterval = 0
    private var contentTransitionDuration: TimeInterval = 0
    private var contentTransitionProgress: CGFloat = 1
    private var contentTransitionDirection: CGFloat = 1
    private var tabIndicatorFromRect: CGRect?
    private var hasPressFx = false
    private var pressFxStyles: [Int: CachedPressFx] = [:]
    private var pressFxSlots: KeyTaoIOSPressSlots?
    private var motionlessPressFx: [Int: MotionlessPressFx] = [:]
    private var pressFxBounds = CGRect.zero
    private var pressFxCounter = 0
    private var pressFxLayer: KeyTaoIOSPressFxLayer?
    private var observesPressFxMemoryWarnings = false
    private var pressFxMemoryWarningReceived = false
    private var pressFxGlyphTouches: [ObjectIdentifier: KeyTaoIOSPressFx] = [:]
    private var pressFxGlyphQueue: [PressFxGlyph] = []
    private var fxHistogram: KeyTaoDurationHistogram?
    private var fxOver8ms: UInt64 = 0
    private var drawHistogram = KeyTaoDurationHistogram()
    private var runtimeFrameTimestamp: CFTimeInterval = 0
    private var runtimeDisplayFrames: UInt64 = 0
    private var runtimeJankFrames: UInt64 = 0
    var runtimeMetricsEnabled = true
    private var verticalScrollSurface: VerticalScrollSurface?
    private var verticalScrollVelocityY: CGFloat = 0
    private var verticalScrollDisplayLink: CADisplayLink?
    private var verticalScrollLastTimestamp: CFTimeInterval = 0
    private var scrollGestureLastY: CGFloat = 0
    private var scrollGestureLastTimestamp: CFTimeInterval = 0
    private var scrollGestureVelocityY: CGFloat = 0
    private var scrollIndicatorSurface: VerticalScrollSurface?
    private var scrollIndicatorAlpha: CGFloat = 0
    private var scrollIndicatorHoldRemaining: TimeInterval = 0
    private var activeTouches = KeyTaoTouchRolloverStateMachine<ActiveTouch>()
    private var chordTouches = KeyTaoChordTouchStateMachine<ObjectIdentifier>()
    private let touchBounceTracker = KeyTaoPerPointerBounceTracker<Int>()
    private var pointerSlotsByTouchIdentifier: [ObjectIdentifier: Int] = [:]
    private var candidateGestureTouchIdentifier: ObjectIdentifier?
    private var keyboardScrollTouchIdentifier: ObjectIdentifier?
    private var expandedScrollWasAnimatingAtDown = false
    private var keyboardScrollWasAnimatingAtDown = false
    private var pressedToolbar: ToolbarRect?
    private var pressedCandidate: CandidateRect?
    private var pressedClipboardDelete: ClipboardDeleteRect?
    private var expandedTouchActive = false
    private var expandedDragging = false
    private var activeSettingItem: CandidateDrawItem?
    private var settingControlDragging = false
    private var activeSettingRect: CGRect?
    private var activeSettingOriginalValue: String?
    private var activeSettingValue: String?
    private var settingsColorPickerOpen = false
    private var colorPickerHSV = KeyTaoHSV(hue: 0, saturation: 0, value: 0)
    private var colorPickerEntryAccent: String?
    private var accentPreviewPending: String?
    private var accentPreviewLastApplied: TimeInterval = 0
    private var accentPreviewWorkItem: DispatchWorkItem?
    private var candidateExpandPressed = false
    private var gestureTouchStart: CGPoint = .zero
    private var backspacePreviewText: String?
    private var backspacePreviewRect: CGRect?
    private var backspacePreviewPressed = false
    private var backspacePreviewDismissRect: CGRect?
    private var backspacePreviewDismissPressed = false
    private var backspacePreviewPendingSelection = false
    private var backspacePreviewHideWorkItem: DispatchWorkItem?
    private var statusMessageDismissRect: CGRect?
    private var statusMessageDismissPressed = false
    private var memoryReminderStep: Int?
    private var memoryReminderActionRect: CGRect?
    private var memoryReminderActionPressed = false
    private let emojiPreferences = KeyTaoIOSAppGroup.resolve()?.defaults ?? .standard
    private lazy var recentEmojis: [String] = loadRecentList(forKey: Self.recentEmojiPreferenceKey)
    private lazy var recentSymbols: [String] = loadRecentList(forKey: Self.recentSymbolPreferenceKey)
    private var visibleRecentEmojis: [String] = []
    private var visibleRecentSymbols: [String] = []
    private var browseTabScrollXEmoji: CGFloat = 0
    private var browseTabScrollXSymbol: CGFloat = 0
    private var browseTabContentWidth: CGFloat = 0
    private var browseTabViewport: CGRect = .zero
    private var browseTabTouchActive = false
    private var browseTabDragging = false
    private var browseTabTouchStartX: CGFloat = 0
    private var browseTabTouchStartScrollX: CGFloat = 0
    private var browseTabTouchIdentifier: ObjectIdentifier?
    private var browseTabWidthCacheKey = ""
    private var browseTabWidthCache: [CGFloat] = []
    private var browseTabNeedsScrollToActive = false
    private var browseGridLayout: KeyTaoBrowseGridResult?
    private var browseSegmentRect: CGRect?
    private var browseHeaderTop: CGFloat = 0
    private var browseHeaderHeight: CGFloat = 38
    private var searchSession: KeyTaoSearchSession?
    private var searchEmojiResults: [String] = []
    private var searchSymbolResults: [String] = []
    private var searchResultScrollX: CGFloat = 0
    private var searchResultContentWidth: CGFloat = 0
    private var searchResultViewport: CGRect = .zero
    private var searchResultDividerX: CGFloat?
    private var searchResultTouchActive = false
    private var searchResultDragging = false
    private var searchResultTouchStartX: CGFloat = 0
    private var searchResultTouchStartScrollX: CGFloat = 0
    private var searchResultTouchIdentifier: ObjectIdentifier?
    private var searchFieldRect: CGRect = .zero
    private var searchClearRect: CGRect?
    private var searchClearPressed = false
    private var searchCandidateScrollX: CGFloat = 0
    private var searchCandidateContentWidth: CGFloat = 0
    private var searchCandidateRects: [CandidateRect] = []
    private var searchCandidateTouchActive = false
    private var searchCandidateDragging = false
    private var searchCandidateTouchStartScrollX: CGFloat = 0
    private var pressedSearchCandidate: CandidateRect?
    var isEmojiSearching: Bool { searchSession != nil }
    var isSearchEnglish: Bool { searchSession?.searchEnglish ?? false }
    var searchQueryText: String { searchSession?.query ?? "" }
    var emojiSearchExtraHeight: CGFloat { isEmojiSearching ? Self.searchResultRowHeight + keyboardVerticalGap() : 0 }
    private static let searchResultRowHeight: CGFloat = 44
    private static let searchResultDividerWidth: CGFloat = 13
    private static let searchResultCellHalfGap: CGFloat = searchResultDividerWidth / 2
    private static let browseCellHalfGap: CGFloat =
        (KeyTaoBrowseGridLayout.dividerMargin * 2 + KeyTaoBrowseGridLayout.dividerThickness) / 2
    private var cachedEmojiSearchIndex: KeyTaoCharacterSearchIndex?
    private var cachedSymbolSearchIndex: KeyTaoCharacterSearchIndex?
    private var cachedIndexKeywordsLoaded = false

    private func ensureSearchIndexes() -> (emoji: KeyTaoCharacterSearchIndex, symbol: KeyTaoCharacterSearchIndex) {
        let storeLoaded = KeyTaoIOSKeywordStore.shared.isLoaded
        if let emoji = cachedEmojiSearchIndex, let symbol = cachedSymbolSearchIndex, cachedIndexKeywordsLoaded == storeLoaded {
            return (emoji, symbol)
        }
        let snapshot = KeyTaoIOSKeywordStore.shared.snapshot()
        let emojiIndex = buildEmojiSearchIndex(base: snapshot.baseEmojiIndex)
        let symbolIndex = buildSymbolSearchIndex(base: snapshot.baseSymbolIndex)
        cachedEmojiSearchIndex = emojiIndex
        cachedSymbolSearchIndex = symbolIndex
        cachedIndexKeywordsLoaded = storeLoaded
        return (emojiIndex, symbolIndex)
    }

    private func buildEmojiSearchIndex(base: KeyTaoCharacterSearchIndex) -> KeyTaoCharacterSearchIndex {
        var tabKeywordsByText: [String: [String]] = [:]
        var extraEntries: [KeyTaoCharacterSearchEntry] = []
        let tabLabels = browseTabLabelMap(emoji: true)
        for layerID in orderedBrowseLayerIDs(emoji: true) {
            let rows = config.rows(for: KeyTaoKeyboardLayer(layerID), english: false)
            let bodyRows = hasCategoryTabs(rows) ? Array(rows.dropFirst().dropLast()) : rows
            let tabLabel = tabLabels[layerID]
            for row in bodyRows {
                for key in row where key.isTextInputKey {
                    let emoji = (key.value?.isEmpty == false ? key.value! : key.label)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !emoji.isEmpty else { continue }
                    if let tabLabel, !tabLabel.isEmpty {
                        tabKeywordsByText[emoji, default: []].append(tabLabel)
                    }
                    extraEntries.append(KeyTaoCharacterSearchEntry(text: emoji, keywords: []))
                }
            }
        }
        return base.applyingTabKeywords(tabKeywordsByText, extraEntries: extraEntries)
    }

    private func buildSymbolSearchIndex(base: KeyTaoCharacterSearchIndex) -> KeyTaoCharacterSearchIndex {
        var tabKeywordsByText: [String: [String]] = [:]
        var extraEntries: [KeyTaoCharacterSearchEntry] = []
        let tabLabels = browseTabLabelMap(emoji: false)
        for layerID in orderedBrowseLayerIDs(emoji: false) {
            let rows = config.rows(for: KeyTaoKeyboardLayer(layerID), english: false)
            let bodyRows = hasCategoryTabs(rows) ? Array(rows.dropFirst().dropLast()) : rows
            let tabLabel = tabLabels[layerID]
            for row in bodyRows {
                for key in row where key.isTextInputKey {
                    let sym = (key.value?.isEmpty == false ? key.value! : key.label)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !sym.isEmpty else { continue }
                    if let tabLabel, !tabLabel.isEmpty {
                        tabKeywordsByText[sym, default: []].append(tabLabel)
                    }
                    let labelWords = (!key.label.isEmpty && key.label != sym) ? [key.label] : []
                    extraEntries.append(KeyTaoCharacterSearchEntry(text: sym, keywords: labelWords))
                }
            }
        }
        return base.applyingTabKeywords(tabKeywordsByText, extraEntries: extraEntries)
    }

    private func browseTabLabelMap(emoji: Bool) -> [String: String] {
        var map: [String: String] = [:]
        let sourceRows: [[KeyTaoKeySpec]]
        if emoji {
            let firstEmoji = config.customLayerRows("symbols_emoji_face")
                ?? config.customLayerKeys.sorted().first(where: { $0.hasPrefix("symbols_emoji_") && $0 != "symbols_emoji_recent" }).flatMap { config.customLayerRows($0) }
            sourceRows = firstEmoji ?? []
        } else {
            sourceRows = config.symbolRows
        }
        guard hasCategoryTabs(sourceRows), let header = sourceRows.first else { return map }
        for key in header where key.action?.type == KeyTaoCommandType.keyboardMode {
            if let val = key.action?.value, !val.isEmpty {
                map[val] = key.label.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return map
    }

    private func orderedBrowseLayerIDs(emoji: Bool) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        func add(_ id: String) {
            if seen.insert(id).inserted { result.append(id) }
        }
        let headerRows: [[KeyTaoKeySpec]]
        if emoji {
            headerRows = config.customLayerRows("symbols_emoji_face")
                ?? config.customLayerKeys.sorted().first(where: { $0.hasPrefix("symbols_emoji_") && $0 != "symbols_emoji_recent" }).flatMap { config.customLayerRows($0) }
                ?? []
        } else {
            headerRows = config.symbolRows
        }
        if hasCategoryTabs(headerRows), let header = headerRows.first {
            for key in header where key.action?.type == KeyTaoCommandType.keyboardMode {
                guard let val = key.action?.value else { continue }
                if emoji {
                    if val.hasPrefix("symbols_emoji_") && val != "symbols_emoji_recent" { add(val) }
                } else {
                    if val.isSymbolLayer && !val.hasPrefix("symbols_emoji_") { add(val) }
                }
            }
        }
        if emoji {
            for id in config.customLayerKeys.sorted() where id.hasPrefix("symbols_emoji_") && id != "symbols_emoji_recent" {
                add(id)
            }
        } else {
            add("symbols")
            for id in config.customLayerKeys.sorted() where id.isSymbolLayer && !id.hasPrefix("symbols_emoji_") {
                add(id)
            }
        }
        return result
    }
    private var touchStartScrollY: CGFloat = 0
    private var pendingExpandedCandidateWorkItem: DispatchWorkItem?
    private lazy var lightHapticGenerator = UIImpactFeedbackGenerator(style: .light)
    private lazy var mediumHapticGenerator = UIImpactFeedbackGenerator(style: .medium)
    private lazy var selectionHapticGenerator = UISelectionFeedbackGenerator()
    private lazy var notificationHapticGenerator = UINotificationFeedbackGenerator()
    private var cachedLogoImage: UIImage?
    private var schemaLogoImage: UIImage?
    private var logoImage: UIImage? {
        if let cachedLogoImage {
            return cachedLogoImage
        }
        cachedLogoImage = Self.loadLogoImage()
        return cachedLogoImage
    }

    init(engine: KeyTaoIOSEngine, config: KeyTaoIOSImeConfig, theme: KeyTaoImeTheme, state: KeyTaoImeState) {
        self.config = config
        self.settingsConfig = config
        self.theme = theme
        self.themeRoot = engine.userRoot
        self.state = state
        super.init(frame: .zero)
        schemaLogoImage = engine.schemaLogoImage
        engine.onSchemaLogoChanged = { [weak self] image in
            guard let self, self.schemaLogoImage !== image else { return }
            self.schemaLogoImage = image
            self.setNeedsDisplay()
        }
        setup()
        refreshBackgroundImage()
        customKeySoundPlayer.update(userRoot: themeRoot, config: config, fullAccess: hapticsAvailable)
    }

    deinit {
        verticalScrollDisplayLink?.invalidate()
        keyPressDisplayLink?.invalidate()
        motionDisplayLink?.invalidate()
        aiSparkleDisplayLink?.invalidate()
        if observesPressFxMemoryWarnings {
            NotificationCenter.default.removeObserver(self)
        }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        guard let previousTraitCollection else { return }
        if previousTraitCollection.displayScale != traitCollection.displayScale
            || previousTraitCollection.legibilityWeight != traitCollection.legibilityWeight
            || previousTraitCollection.accessibilityContrast != traitCollection.accessibilityContrast
            || previousTraitCollection.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory
            || previousTraitCollection.userInterfaceStyle != traitCollection.userInterfaceStyle {
            clearSurfaceAndGlyphCaches()
            KeyTaoIOSTextMetrics.clearCaches()
            inlineCandidateMetricsCache = InlineCandidateMetricsCache()
            browseTabWidthCacheKey = ""
            invalidateLayoutAndDisplay()
        }
    }

    required init?(coder: NSCoder) {
        self.config = .fallback
        self.settingsConfig = .fallback
        self.theme = .fallback
        self.themeRoot = KeyTaoIOSPaths.userRoot()
        self.state = .empty
        super.init(coder: coder)
        setup()
        refreshBackgroundImage()
    }

    func update(config: KeyTaoIOSImeConfig) {
        if self.config == config {
            return
        }
        if self.config.requiresTouchReset(for: config) {
            clearActiveTouches()
            keyRects = []
            keyRectsCategorized = false
        }
        if self.config.clipboardHistoryEnabled != config.clipboardHistoryEnabled {
            clearCandidateOrPanelTouchState()
        }
        self.config = config
        cachedEmojiSearchIndex = nil
        cachedSymbolSearchIndex = nil
        browseTabWidthCacheKey = ""
        inlineCandidateMetricsCache = InlineCandidateMetricsCache()
        customKeySoundPlayer.update(userRoot: themeRoot, config: config, fullAccess: hapticsAvailable)
        scheduleClipboardSuggestionExpiry()
        if !config.hapticsEnabled {
            hapticsAccessMessageShown = false
        } else {
            showHapticsAccessMessageIfNeeded()
        }
        resetCandidateScroll()
        if navigation.panel != .function(.settings) && navigation.panel != .function(.rime) {
            resetExpandedCandidateScroll()
        }
        resetKeyboardScroll()
        invalidateLayoutAndDisplay()
    }

    func currentConfig() -> KeyTaoIOSImeConfig {
        config
    }

    func update(settingsConfig: KeyTaoIOSImeConfig) {
        if self.settingsConfig == settingsConfig {
            return
        }
        self.settingsConfig = settingsConfig
        expandedCandidateItemsCacheSignature = ""
        expandedCandidateItemsCache = []
        invalidateLayoutAndDisplay()
    }

    func currentThemeColorScheme() -> String { theme.ui.colorScheme }

    func previewAccent(_ value: String) {
        theme.ui.accentColor = KeyTaoThemeColor.from(hex: value)
        clearSurfaceAndGlyphCaches()
        setNeedsDisplay()
    }

    func update(theme: KeyTaoImeTheme) {
        cancelPressEffects()
        pressFxStyles.removeAll()
        clearSurfaceAndGlyphCaches()
        KeyTaoIOSTextMetrics.clearCaches()
        self.theme = theme
        refreshThemeDrawingCache()
        dismissKeyboardButton.setTitleColor(theme.mobile.keyboard.toolbar.foreground.uiColor, for: .normal)
        updateCandidateBackdrop()
        updateKeyGlassGroup()
        refreshBackgroundImage()
        expandedCandidateItemsCacheSignature = ""
        expandedCandidateItemsCache = []
        inlineCandidateMetricsCache = InlineCandidateMetricsCache()
        invalidateLayoutAndDisplay()
    }

    private func refreshThemeDrawingCache() {
        let keyboard = theme.mobile.keyboard
        hasPressFx = theme.hasPressFx
        pressFxBounds = bounds
        if hasPressFx, !observesPressFxMemoryWarnings {
            NotificationCenter.default.addObserver(
                self, selector: #selector(pressFxMemoryWarning(_:)),
                name: UIApplication.didReceiveMemoryWarningNotification, object: nil
            )
            observesPressFxMemoryWarnings = true
        }
        if let stops = keyboard.backgroundGradient, (2...3).contains(stops.count) {
            keyboardBackgroundGradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: stops.map { $0.uiColor.cgColor } as CFArray,
                locations: nil
            )
        } else {
            keyboardBackgroundGradient = nil
        }

        var overrides = Array(keyboard.keyTypes.values) + Array(keyboard.keyClasses.values) + Array(keyboard.keyStates.values)
        overrides += Array((keyboard.keyRows ?? [:]).values) + Array((keyboard.keyIds ?? [:]).values)
        let styles = [keyboard.key] + overrides.map { keyboard.key.applying($0) }
        let pressFx = hasPressFx
        keyDrawingPadding = keyShadowPadding(styles: styles.map { (style: KeyTaoImeTheme.KeyStyle) -> KeyShadowGeometry in
            KeyShadowGeometry(
                shadowOffsetX: style.shadowOffsetX, shadowOffsetY: style.shadowOffsetY, shadowBlur: style.shadowBlur,
                highlightOffsetX: style.highlightOffsetX, highlightOffsetY: style.highlightOffsetY,
                highlightBlur: style.highlightBlur, body: pressFx ? style.pressFx?.body : nil
            )
        })
        keyInset = CGSize(width: Self.clamped(keyboard.keyInsetX, 0...4), height: Self.clamped(keyboard.keyInsetY, 0...4))
        // The first layer is on top, as in CSS.
        bubbleShadows = (keyboard.bubble?.shadowLayers ?? []).reversed().map {
            ShadowLayer(color: $0.color, offsetY: Self.clamped($0.offsetY, 0...32), blur: Self.clamped($0.blurRadius, 0...64))
        }
        bubbleDrawingPadding = bubbleShadows.reduce(keyDrawingPadding) {
            CGSize(width: max($0.width, $1.blur + 1), height: max($0.height, $1.blur + $1.offsetY + 1))
        }
        // Like the preview, liquid material keeps solid key faces.
        keyGradients = [:]
        if theme.mobile.candidateBar.material != "liquid" {
            let gradients = styles.map(\.backgroundGradient)
                + [keyboard.bubble?.backgroundGradient, theme.mobile.candidateBar.selectedBackgroundGradient]
            for stops in gradients.compactMap({ $0 }) where (2...3).contains(stops.count) && keyGradients[stops] == nil {
                keyGradients[stops] = CGGradient(
                    colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: stops.map { $0.uiColor.cgColor } as CFArray, locations: nil
                )
            }
        }
        refreshKeyboardTexture()
        themeDrawingCacheValid = true
    }

    /// The texture tile at the display scale, premultiplied once.
    private func refreshKeyboardTexture(scale explicitScale: CGFloat? = nil) {
        let keyboard = theme.mobile.keyboard
        let scale = max(explicitScale ?? traitCollection.displayScale, 1)
        keyboardTextureScale = scale
        keyboardTexture = nil
        guard let pattern = keyboard.backgroundTexture, let color = keyboard.backgroundTextureColor,
              let tile = KeyTaoIOSTexture.tile(
                  pattern: pattern, scale: keyboard.backgroundTextureScale.map { Double($0) }, density: Double(scale),
                  red: color.red, green: color.green, blue: color.blue, alpha: color.alpha
              ),
              let provider = CGDataProvider(data: Data(KeyTaoIOSTexture.premultiplied(tile.pixels)) as CFData),
              let image = CGImage(
                  width: tile.size, height: tile.size, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: tile.size * 4,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ) else { return }
        keyboardTexture = UIColor(patternImage: UIImage(cgImage: image, scale: scale, orientation: .up))
    }

    func refreshBackgroundImage() {
        let file = KeyboardBackgroundImage.file(root: themeRoot, id: theme.mobile.keyboard.backgroundImage)
        let signature = file.flatMap { url -> String? in
            var st = stat()
            guard stat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
            return "\(url.path)|\(st.st_dev)|\(st.st_ino)|\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)|\(st.st_ctimespec.tv_sec).\(st.st_ctimespec.tv_nsec)|\(st.st_size)"
        }
        guard signature != backgroundImageSignature else { return }
        backgroundImageSignature = signature
        keyboardBackgroundImage = nil
        layoutKeyGlassBackdrop()
        setNeedsDisplay()
        guard let file, let signature else { return }
        Self.backgroundImageQueue.async { [weak self] in
            guard let image = KeyboardBackgroundImage.decode(file) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.backgroundImageSignature == signature else { return }
                self.keyboardBackgroundImage = UIImage(cgImage: image)
                self.layoutKeyGlassBackdrop()
                self.setNeedsDisplay()
            }
        }
    }

    func updateLayoutPresentation(_ presentation: KeyTaoIOSKeyboardLayoutPresentation) {
        guard layoutPresentation != presentation else {
            return
        }
        layoutPresentation = presentation
        invalidateLayoutAndDisplay()
    }

    func update(state: KeyTaoImeState) {
        let prevKeys = lastKeysAreaSnapshot
        let prevBar = lastCandidateBarSnapshot
        switchHintHideWorkItem?.cancel()
        switchHintHideWorkItem = nil
        switchHintMessage = nil

        let prevSig = candidateSignature(self.state)
        let nextSig = candidateSignature(state)
        if !state.isPackageSwitcher && state.hasComposition && !handwritingHasCandidates {
            clearClipboardSuggestion(consume: true)
        }
        if nextSig != prevSig {
            if let button = pressedToolbar, isCandidatePageCommand(button.action.command) {
                pressedToolbar = nil
            }
            candidateMenu = nil
            candidateMenuActionRects = []
            candidateLongPressWorkItem?.cancel()
            candidateLongPressWorkItem = nil
            cancelExpandedCandidateRequest()
            expandedCandidates = []
            resetCandidateScroll()
            if navigation.panel != .function(.settings) && navigation.panel != .function(.rime) {
                resetExpandedCandidateScroll()
            }
        }
        if let activeMenu = candidateMenu, activeMenu.habitSuggestionOnly,
           !state.prediction || !state.cloudCandidates.contains(where: { $0.text == activeMenu.text }) {
            candidateMenu = nil
            candidateMenuActionRects = []
        }
        if state.candidatePanel.candidates.isEmpty && !functionPanelActive {
            navigate(to: .emptyCandidates)
        }
        self.state = state
        if isEmojiSearching {
            if nextSig != prevSig {
                searchCandidateScrollX = 0
                searchResultScrollX = 0
            }
            refreshSearchResults()
        }
        syncAiSparkleAnimation()

        let nextKeys = currentKeysAreaSnapshot()
        let nextBar = currentCandidateBarSnapshot()
        if let prevKeys, prevKeys == nextKeys {
            if let prevBar, prevBar == nextBar {
                prunePressFxSnapshots()
                return
            }
            if !bounds.isEmpty && !keyRects.isEmpty {
                rebuildCandidateBarOnly()
                setNeedsDisplay(candidateBarDrawingBounds)
                prunePressFxSnapshots()
                return
            }
        }

        invalidateLayoutAndDisplay()
        prunePressFxSnapshots()
        if pressFxLayer?.markSnapshotsStale() == true { startPressFxDisplayLink() }
    }

    func updateAvailability(message: String?) {
        availabilityMessage = message
        invalidateLayoutAndDisplay()
    }

    func updateVoiceInput(
        featureAvailable: Bool,
        fieldAllowed: Bool,
        phase: KeyTaoVoiceDisplayPhase
    ) {
        let phaseChanged = voiceDisplayPhase != phase
        let changed = voiceFeatureAvailable != featureAvailable
            || voiceFieldAllowed != fieldAllowed
            || phaseChanged
        guard changed else { return }
        voiceFeatureAvailable = featureAvailable
        voiceFieldAllowed = fieldAllowed
        if phaseChanged {
            if phase != .idle {
                dismissSwitchHint()
                clearClipboardSuggestion(consume: true)
                if backspacePreviewText != nil {
                    backspacePreviewHideWorkItem?.cancel()
                    backspacePreviewHideWorkItem = nil
                    backspacePreviewText = nil
                    backspacePreviewRect = nil
                    backspacePreviewDismissRect = nil
                    backspacePreviewPendingSelection = false
                }
                candidateMenu = nil
                if candidatePanelExpanded {
                    closeCandidatePanel()
                }
            } else {
                voiceClosePressed = false
                voiceBarTouchIdentifier = nil
            }
        }
        voiceDisplayPhase = phase
        syncVoiceBarWaveView()
        accessibilityElementsDirty = true
        invalidateLayoutAndDisplay()
    }

    func setVoiceAnimationVisible(_ visible: Bool) {
        voiceBarWaveView.setHostVisible(visible)
    }

    func setVoiceDisplayForTesting(
        phase: KeyTaoVoiceDisplayPhase,
        levels: [CGFloat]? = nil,
        spinnerAngle: CGFloat? = nil
    ) {
        updateVoiceInput(
            featureAvailable: true,
            fieldAllowed: true,
            phase: phase
        )
        let bar = voiceBarRect()
        voiceBarWaveView.frame = bar
        voiceBarWaveView.setTestingState(
            phase: phase,
            accentColor: voiceBarAccentColor(),
            closeMinX: voiceCloseRect().minX - bar.minX,
            levels: levels,
            spinnerAngle: spinnerAngle
        )
    }

    private func syncVoiceBarWaveView() {
        let bar = voiceBarRect()
        if voiceBarWaveView.frame != bar {
            voiceBarWaveView.frame = bar
        }
        voiceBarWaveView.configure(
            phase: voiceDisplayPhase,
            accentColor: voiceBarAccentColor(),
            closeMinX: voiceCloseRect().minX - bar.minX
        )
    }

    func resetSpaceKeyAfterVoiceOpenFailure(_ message: String) {
        clearActiveTouches()
        cancelPressEffects()
        updateVoiceInput(
            featureAvailable: voiceFeatureAvailable,
            fieldAllowed: voiceFieldAllowed,
            phase: .idle
        )
        showSwitchHint(message, duration: 2.5)
    }

    static func spaceKeyHasConfiguredLongPress(_ key: KeyTaoKeySpec, english: Bool = false) -> Bool {
        keyTaoHasConfiguredLongPress(key, english: english)
    }

    func isVoiceInputOffered(_ key: KeyTaoKeySpec) -> Bool {
        isVoiceInputOfferedFor(
            isSpace: isSpaceKey(key),
            hasConfiguredLongPress: keyTaoHasConfiguredLongPress(key, english: isEnglishMode)
        )
    }

    private func isVoiceInputOfferedFor(isSpace: Bool, hasConfiguredLongPress: Bool) -> Bool {
        guard isSpace, !usesFullHeightSymbolKeyboard() else { return false }
        let inputs = KeyTaoVoiceOfferInputs(
            switchEnabled: voiceFeatureAvailable,
            modelInstalled: voiceFeatureAvailable,
            hasFullAccess: voiceFeatureAvailable,
            hasAppGroup: voiceFeatureAvailable,
            hasComposition: hasActiveComposition,
            searchActive: isEmojiSearching,
            spaceHasConfiguredLongPress: hasConfiguredLongPress,
            isSecureField: !voiceFieldAllowed,
            isNumberOrPhonePad: !voiceFieldAllowed
        )
        return inputs.isOffered
    }

    private func ensureResolvedKeyStates() {
        let currentStamp = ResolvedKeyStatesStamp(
            generation: keyRectsGeneration,
            english: isEnglishMode,
            shiftState: shiftState,
            shiftHighlighted: isShiftKeyHighlighted,
            schemaName: spaceSchemaName,
            returnKeyLabel: hostTraits.returnKeyLabel,
            categorized: keyRectsCategorized,
            emojiSearchEnglish: isEmojiSearching && isSearchEnglish,
            modeHintEnglishText: theme.modeHint.englishText,
            modeHintChineseText: theme.modeHint.chineseText,
            enterIcon: theme.mobile.keyboard.enterIcon == true,
            chordComposer: state.chordComposer,
            isSymbolLayer: layerMode.id.isSymbolLayer
        )
        if resolvedKeyStatesStamp == currentStamp && resolvedKeyStates.count == keyRects.count {
            return
        }
        resolvedKeyStatesStamp = currentStamp
        resolvedKeyStates.removeAll(keepingCapacity: true)
        resolvedKeyStates.reserveCapacity(keyRects.count)
        for item in keyRects {
            resolvedKeyStates.append(buildResolvedKeyDrawState(item.spec, stamp: currentStamp))
        }
    }

    private func buildResolvedKeyDrawState(
        _ key: KeyTaoKeySpec,
        stamp: ResolvedKeyStatesStamp? = nil
    ) -> KeyTaoResolvedKeyDrawState {
        let english = stamp?.english ?? isEnglishMode
        let shift = stamp?.shiftState ?? shiftState
        let shiftHighlighted = stamp?.shiftHighlighted ?? isShiftKeyHighlighted
        let schemaName = stamp?.schemaName ?? spaceSchemaName
        let returnKeyLabel = stamp?.returnKeyLabel ?? hostTraits.returnKeyLabel
        let categorized = stamp?.categorized ?? keyRectsCategorized
        let emojiSearchEnglish = stamp?.emojiSearchEnglish ?? (isEmojiSearching && isSearchEnglish)
        let modeHintEn = stamp?.modeHintEnglishText ?? theme.modeHint.englishText
        let modeHintZh = stamp?.modeHintChineseText ?? theme.modeHint.chineseText
        let enterIcon = stamp?.enterIcon ?? (theme.mobile.keyboard.enterIcon == true)
        let chordComposer = stamp?.chordComposer ?? state.chordComposer
        let isSymbolLayer = stamp?.isSymbolLayer ?? layerMode.id.isSymbolLayer

        let tapCommand = keyTaoResolveTapCommand(key, english: english, isSymbolLayer: isSymbolLayer)
        let label = keyTaoDisplayLabel(
            key,
            command: tapCommand,
            english: english,
            shiftState: shift,
            schemaName: schemaName,
            returnKeyLabel: returnKeyLabel,
            categorizedSymbolKeyboard: categorized,
            emojiSearchEnglish: emojiSearchEnglish,
            modeHintEnglishText: modeHintEn,
            modeHintChineseText: modeHintZh,
            chordComposer: chordComposer
        )
        let rawLabel = keyTaoLabelForMode(key, english: english)
        let symbolGlyph: String?
        var isPickerIcon = false
        switch tapCommand.type {
        case KeyTaoCommandType.keyboardPicker:
            if keyTaoShowsCustomFunctionKeyText(key, actionType: KeyTaoCommandType.keyboardPicker, rawLabel: rawLabel) {
                symbolGlyph = nil
            } else {
                symbolGlyph = "\u{eb54}"
                isPickerIcon = true
            }
        case KeyTaoCommandType.dismissKeyboard:
            symbolGlyph = keyTaoShowsCustomFunctionKeyText(key, actionType: KeyTaoCommandType.dismissKeyboard, rawLabel: rawLabel)
                ? nil
                : "\u{ea5f}"
        case KeyTaoCommandType.keyboardMode where label == "☺" && key.icon != "label":
            symbolGlyph = "\u{eaf7}"
        case KeyTaoCommandType.edit where key.icon != "label":
            symbolGlyph = KeyTaoEditHintGlyphs.iconGlyph(for: label, on: key)
        case KeyTaoCommandType.mode where !keyTaoShowsCustomFunctionKeyText(key, actionType: KeyTaoCommandType.mode, rawLabel: rawLabel):
            let targetEnglish = Self.fixedModeIsEnglish(tapCommand.value) ?? english
            symbolGlyph = targetEnglish ? "\u{f1e1}" : "\u{f8c5}"
        case KeyTaoCommandType.shift where keyTaoShouldUseShiftIcon(key, label: label):
            let filled = key.icon == "filled" || shiftHighlighted
            if shift == .locked {
                symbolGlyph = filled ? KeyTaoTablerIcons.arrowBigUpLinesFilled : KeyTaoTablerIcons.arrowBigUpLines
            } else {
                symbolGlyph = filled ? KeyTaoTablerIcons.arrowBigUpFilled : KeyTaoTablerIcons.arrowBigUp
            }
        case KeyTaoCommandType.backspace where keyTaoShouldUseBackspaceIcon(key, label: label):
            symbolGlyph = key.icon == "filled" ? KeyTaoTablerIcons.backspaceFilled : KeyTaoTablerIcons.backspace
        case KeyTaoCommandType.enter where !keyTaoShowsCustomFunctionKeyText(key, actionType: KeyTaoCommandType.enter, rawLabel: rawLabel)
            && (label == "\u{21B5}" || label == "\u{21A9}" || label == "\u{23CE}"
                || (enterIcon && (label == "换行" || label == "Return"))):
            symbolGlyph = KeyTaoTablerIcons.cornerDownLeft
        default:
            symbolGlyph = key.icon == "label" ? nil : KeyTaoEditHintGlyphs.iconGlyph(for: label, on: key)
        }
        return KeyTaoResolvedKeyDrawState(
            tapCommand: tapCommand,
            displayLabel: label,
            symbolGlyph: symbolGlyph,
            isKeyboardPickerIcon: isPickerIcon,
            isCharacterKey: (key.stack?.isEmpty != false) && keyTaoIsTextCommandType(tapCommand.type),
            isBackspaceKey: tapCommand.type == KeyTaoCommandType.backspace,
            isSpaceKey: tapCommand.type == KeyTaoCommandType.space,
            hasConfiguredLongPress: keyTaoHasConfiguredLongPress(key, english: english)
        )
    }

    func showSwitchHint(_ message: String, duration: TimeInterval = 1.2) {
        switchHintHideWorkItem?.cancel()
        switchHintMessage = message
        statusMessageDismissPressed = false
        memoryReminderActionPressed = false
        let workItem = DispatchWorkItem { [weak self] in
            self?.switchHintMessage = nil
            self?.switchHintHideWorkItem = nil
            self?.statusMessageDismissRect = nil
            self?.statusMessageDismissPressed = false
            self?.invalidateLayoutAndDisplay()
        }
        switchHintHideWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: workItem)
        invalidateLayoutAndDisplay()
    }

    private func dismissSwitchHint() {
        switchHintHideWorkItem?.cancel()
        switchHintHideWorkItem = nil
        switchHintMessage = nil
        statusMessageDismissRect = nil
        statusMessageDismissPressed = false
        memoryReminderActionPressed = false
        invalidateLayoutAndDisplay()
    }

    func showBackspaceDeletionPreview(_ text: String, pendingSelection: Bool = false) {
        backspacePreviewHideWorkItem?.cancel()
        backspacePreviewHideWorkItem = nil
        backspacePreviewText = text.isEmpty ? nil : text
        backspacePreviewPendingSelection = pendingSelection && !text.isEmpty
        invalidateLayoutAndDisplay()
    }

    func updateInputModeSwitchKey(visible: Bool) {
        guard showsInputModeSwitchKey != visible else {
            return
        }
        showsInputModeSwitchKey = visible
        invalidateLayoutAndDisplay()
    }

    func update(rimeOptions: KeyTaoRimeOptionsState) {
        rimeOptionsState = rimeOptions
        currentRimeSchemaID = rimeOptions.currentSchema?.id
        englishSchemaID = rimeOptions.englishSchemaID
        rimeOptionsLoading = false
        if navigation.panel != .function(.settings) && navigation.panel != .function(.rime) {
            resetExpandedCandidateScroll()
        }
        expandedCandidateItemsCacheSignature = ""
        expandedCandidateItemsCache = []
        invalidateLayoutAndDisplay()
    }

    func markCurrentTheme(_ id: String) {
        for index in rimeOptionsState.themes.indices {
            rimeOptionsState.themes[index].current = rimeOptionsState.themes[index].id == id
        }
        themeOptionsForOpenPanel = rimeOptionsState.themes
        expandedCandidateItemsCacheSignature = ""
        expandedCandidateItemsCache = []
        invalidateLayoutAndDisplay()
    }

    var isRimeMenuOpen: Bool { functionPanelActive && functionPanelMode == .rime }

    var rimeSchemaSelectionPending: Bool { rimeSchemaSelection != nil }

    private var rimeProgress: String? { schemeOperationProgress ?? rimeSchemaSelection?.message }

    @discardableResult
    func updateSchemeOperationProgress(_ message: String?) -> Bool {
        guard isRimeMenuOpen, schemeOperationProgress != message else { return false }
        schemeOperationProgress = message
        refreshRimeProgress()
        return message == nil
    }

    func selectRimeSchemaAfterFrame(_ command: KeyTaoKeyCommand, select: @escaping () -> Void) {
        guard !rimeSchemaSelectionPending else { return }
        let schemas = command.fallbackValue.flatMap { key in
            rimeOptionsState.packages.first { $0.packageKey == key }?.schemas
        } ?? rimeOptionsState.schemas
        let id = command.value ?? ""
        let name = schemas.first { $0.id == id }?.name
            ?? (rimeOptionsState.currentSchema?.id == id ? rimeOptionsState.currentSchema?.name : nil)
            ?? id
        let token = UUID()
        rimeSchemaSelection = (token, "\(name) 切换中")
        refreshRimeProgress()
        // Render before switching the engine on the keyboard's input thread.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(32)) { [weak self] in
            guard let self, self.isRimeMenuOpen, self.rimeSchemaSelection?.token == token else { return }
            select()
            self.rimeSchemaSelection = nil
            self.refreshRimeProgress()
        }
    }

    private func refreshRimeProgress() {
        expandedCandidateItemsCacheSignature = ""
        if let message = rimeProgress {
            resetExpandedCandidateScroll()
            UIAccessibility.post(notification: .announcement, argument: message)
        }
        invalidateLayoutAndDisplay()
    }

    /// Controls that need a librime entry point the running build does not
    /// export are dropped instead of being drawn and then synthesizing a key
    /// stroke: paging keys leave the layout, candidates stop taking taps.
    func update(engineCapabilities: KeyTaoEngineCapabilities) {
        guard capabilities != engineCapabilities else {
            return
        }
        capabilities = engineCapabilities
        invalidateLayoutAndDisplay()
    }

    func update(hostTraits: KeyTaoHostTraits) {
        guard self.hostTraits != hostTraits else {
            return
        }
        self.hostTraits = hostTraits
        if hostTraits.isSensitive || hostTraits.bypassesRime {
            candidateMenu = nil
            clearCandidateOrPanelTouchState()
        }
        if isEnglishMode, !hasActiveComposition, hostTraits.autocapitalizationType == .allCharacters {
            shiftState = .locked
        }
        visibleRecentEmojis = visibleRecentList(recentEmojis)
        visibleRecentSymbols = visibleRecentList(recentSymbols)
        refreshSearchResults()
        invalidateLayoutAndDisplay()
    }

    /// Frame of the "switch keyboard" key in this view's coordinate space, so
    /// that the controller can park its handleInputModeList overlay on it.
    func inputModeSwitchKeyFrame() -> CGRect? {
        guard showsInputModeSwitchKey, !candidatePanelExpanded, !functionPanelActive else {
            return nil
        }
        guard let rect = keyRects.first(where: {
            $0.role == .key && actionForMode($0.spec).type == KeyTaoCommandType.keyboardPicker
        })?.rect, !rect.isEmpty else {
            return nil
        }
        return rect
    }

    private var usesKeywordStore: Bool {
        isEmojiSearching || isEmojiLayer || layerMode.isSymbol
    }

    func ensureKeywordsLoadedIfNeeded() {
        guard usesKeywordStore, !KeyTaoIOSKeywordStore.shared.isLoaded else { return }
        KeyTaoIOSKeywordStore.shared.preload { [weak self] in
            guard let self else { return }
            self.cachedEmojiSearchIndex = nil
            self.cachedSymbolSearchIndex = nil
            self.cachedIndexKeywordsLoaded = false
            self.accessibilityElementsDirty = true
            if self.isEmojiSearching {
                self.refreshSearchResults()
                self.invalidateLayoutAndDisplay()
            }
        }
    }

    func releaseKeywordCaches() {
        cachedEmojiSearchIndex = nil
        cachedSymbolSearchIndex = nil
        cachedIndexKeywordsLoaded = false
        KeyTaoIOSKeywordStore.shared.release()
        accessibilityElementsDirty = true
    }

    func invalidateEditAvailabilityIfNeeded() {
        let hasEditKey = keyRects.contains { item in
            actionForMode(item.spec).type == KeyTaoCommandType.edit
        }
        if hasEditKey {
            lastKeysAreaSnapshot = currentKeysAreaSnapshot()
            accessibilityElementsDirty = true
            setNeedsDisplay()
        }
    }

    private func releaseFeedbackOverlayBackingStore() {
        feedbackOverlayView.layer.contents = nil
        feedbackOverlayState.reset()
    }

    func releaseTransientCachesOnDisappear() {
        clearSurfaceAndGlyphCaches()
        config.releaseDecodedLazyLayers()
        settingsConfig.releaseDecodedLazyLayers()
        releaseFeedbackOverlayBackingStore()
    }

    func releaseCaches(redraw: Bool = false) {
        cancelPressEffects()
        pressFxStyles.removeAll()
        clearSurfaceAndGlyphCaches()
        keyGradients.removeAll(keepingCapacity: false)
        keyboardBackgroundGradient = nil
        keyboardTexture = nil
        keyboardTextureScale = 0
        themeDrawingCacheValid = false
        keyboardBackgroundImage = nil
        backgroundImageSignature = nil
        expandedCandidateItemsCacheSignature = ""
        expandedCandidateItemsCache = []
        inlineCandidateMetricsCache = InlineCandidateMetricsCache()
        cachedLogoImage = nil
        releaseKeywordCaches()
        let keptLayer: KeyTaoKeyboardLayer? = redraw ? layerMode : nil
        config.releaseDecodedLazyLayers(keeping: keptLayer)
        settingsConfig.releaseDecodedLazyLayers(keeping: keptLayer)
        customKeySoundPlayer.release()
        layer.contents = nil
        releaseFeedbackOverlayBackingStore()
        if redraw {
            // Never empty what is currently shown on screen: keep active expanded candidates
            // and open clipboard items, and restore gradients, background image, sounds,
            // touch areas, and pressed-key overlay immediately.
            if !(candidatePanelExpanded && !functionPanelActive) {
                cancelExpandedCandidateRequest()
                expandedCandidates = []
                expandedCandidatesLoading = false
            }
            if !isClipboardPanelOpen {
                clipboardItems = []
                clipboardClearConfirmationPending = false
            }
            refreshThemeDrawingCache()
            refreshBackgroundImage()
            customKeySoundPlayer.update(userRoot: themeRoot, config: config, fullAccess: hapticsAvailable)
            customKeySoundPlayer.warmUp()
            invalidateLayoutAndDisplay()
        } else {
            cancelExpandedCandidateRequest()
            expandedCandidates = []
            expandedCandidatesLoading = false
            clipboardItems = []
            clipboardClearConfirmationPending = false
            schemaLogoImage = nil
            lastInteractiveRectsBounds = .zero
        }
    }

    var isClipboardPanelOpen: Bool {
        candidatePanelExpanded && functionPanelMode == .clipboard
    }

    func refreshClipboardItems(_ items: [ClipboardEntry]) {
        guard isClipboardPanelOpen else { return }
        clipboardItems = items
        clipboardItemsLoading = false
        if items.isEmpty {
            clipboardClearConfirmationPending = false
        }
        expandedCandidateItemsCacheSignature = ""
        expandedCandidateItemsCache = []
        invalidateLayoutAndDisplay()
    }

    func clearClipboardItems() {
        if functionPanelMode == .clipboard {
            cancelExpandedCandidateRequest()
        }
        clipboardItems = []
        clipboardItemsLoading = false
        clipboardClearConfirmationPending = false
        clipboardDeleteRects = []
        pressedClipboardDelete = nil
        expandedCandidateItemsCacheSignature = ""
        expandedCandidateItemsCache = []
        invalidateLayoutAndDisplay()
    }

    func update(clipboardFullAccess: Bool) {
        guard self.clipboardFullAccess != clipboardFullAccess else { return }
        self.clipboardFullAccess = clipboardFullAccess
        invalidateLayoutAndDisplay()
    }

    func update(clipboardSuggestion: String?, copiedAt: TimeInterval) {
        if let suggestion = clipboardSuggestion, !suggestion.isEmpty {
            update(clipboardSuggestions: [KeyTaoClipboardSuggestionItem(key: suggestion, text: suggestion, copiedAt: copiedAt)])
        } else {
            clearClipboardSuggestion(consume: false)
        }
    }

    func update(clipboardSuggestions items: [KeyTaoClipboardSuggestionItem]) {
        let now = Date().timeIntervalSince1970
        let window = TimeInterval(max(5, min(120, config.clipboardSuggestionTimeoutSec)))
        let valid = Array(items.filter { item in
            let elapsed = now - item.copiedAt
            return !item.preview.isEmpty && elapsed >= 0 && elapsed < window
        }.prefix(5))
        guard !valid.isEmpty else {
            clearClipboardSuggestion(consume: false)
            return
        }
        let changed = valid.map(\.id) != clipboardSuggestionItems.map(\.id)
        if !changed {
            clipboardSuggestionItems = valid
            dismissCloudRowForClipboardSuggestions()
            if clipboardSuggestionExpiryWorkItem == nil {
                scheduleClipboardSuggestionExpiry()
            }
            return
        }
        if !clipboardSuggestionItems.isEmpty {
            clipboardSuggestionTouchGuard.recordShift(now: ProcessInfo.processInfo.systemUptime)
        } else {
            clipboardSuggestionTouchGuard.invalidatePress()
        }
        if pressedToolbar?.suggestionItem != nil {
            pressedToolbar = nil
        }
        clipboardSuggestionItems = valid
        clipboardSuggestionScrollX = 0
        dismissCloudRowForClipboardSuggestions()
        scheduleClipboardSuggestionExpiry()
        invalidateLayoutAndDisplay()
    }

    private func dismissCloudRowForClipboardSuggestions() {
        guard !visibleClipboardSuggestions.isEmpty else { return }
        let hadAi = aiRowModel.mode != .none || !aiRowModel.visibleSuggestions.isEmpty || aiRowModel.isLoading
        guard hadAi else { return }
        let nowMs = Int64((ProcessInfo.processInfo.systemUptime * 1000.0).rounded())
        aiRowModel.syncEngineState(
            composing: false,
            code: "",
            postCommit: false,
            suggestions: [],
            loading: false,
            nowMs: nowMs
        )
        syncAiSparkleAnimation()
        onDismissCloudPrediction?()
    }

    func clearClipboardSuggestion(consume: Bool = true) {
        clipboardSuggestionExpiryWorkItem?.cancel()
        clipboardSuggestionExpiryWorkItem = nil
        clipboardSuggestionPrunePending = false
        let previous = clipboardSuggestionItems
        guard !previous.isEmpty else { return }
        clipboardSuggestionItems = []
        clipboardSuggestionScrollX = 0
        clipboardSuggestionContentWidth = 0
        clipboardSuggestionTouchGuard.recordShift(now: ProcessInfo.processInfo.systemUptime)
        if pressedToolbar?.suggestionItem != nil {
            pressedToolbar = nil
        }
        if consume {
            delegate?.keyboardView(self, didConsumeClipboardSuggestions: previous)
            delegate?.keyboardViewDidDismissClipboardSuggestion(self)
        }
        invalidateLayoutAndDisplay()
    }

    private func removeClipboardSuggestionItem(_ item: KeyTaoClipboardSuggestionItem) {
        let next = clipboardSuggestionItems.filter { $0.id != item.id }
        clipboardSuggestionTouchGuard.recordShift(now: ProcessInfo.processInfo.systemUptime)
        if next.isEmpty {
            clipboardSuggestionItems = []
            clipboardSuggestionScrollX = 0
            clipboardSuggestionContentWidth = 0
            clipboardSuggestionExpiryWorkItem?.cancel()
            clipboardSuggestionExpiryWorkItem = nil
        } else {
            clipboardSuggestionItems = next
            scheduleClipboardSuggestionExpiry()
        }
        invalidateLayoutAndDisplay()
    }

    private func pruneExpiredClipboardSuggestions() {
        if toolbarTouchActive && candidateBarContent() == .clipboardSuggestion {
            clipboardSuggestionPrunePending = true
            return
        }
        clipboardSuggestionPrunePending = false
        guard !clipboardSuggestionItems.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        let window = TimeInterval(max(5, min(120, config.clipboardSuggestionTimeoutSec)))
        let remaining = clipboardSuggestionItems.filter {
            let elapsed = now - $0.copiedAt
            return elapsed >= 0 && elapsed < window
        }
        if remaining.count != clipboardSuggestionItems.count {
            clipboardSuggestionTouchGuard.recordShift(now: ProcessInfo.processInfo.systemUptime)
            if pressedToolbar?.suggestionItem != nil {
                pressedToolbar = nil
            }
            clipboardSuggestionItems = remaining
            if remaining.isEmpty {
                clipboardSuggestionScrollX = 0
                clipboardSuggestionContentWidth = 0
            }
            invalidateLayoutAndDisplay()
        }
        scheduleClipboardSuggestionExpiry()
    }

    private func scheduleClipboardSuggestionExpiry() {
        clipboardSuggestionExpiryWorkItem?.cancel()
        clipboardSuggestionExpiryWorkItem = nil
        guard !clipboardSuggestionItems.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        let window = TimeInterval(max(5, min(120, config.clipboardSuggestionTimeoutSec)))
        guard let nextRemaining = clipboardSuggestionItems.map({ $0.copiedAt + window - now }).min() else { return }
        if nextRemaining <= 0 {
            pruneExpiredClipboardSuggestions()
            return
        }
        let workItem = DispatchWorkItem { [weak self] in
            self?.pruneExpiredClipboardSuggestions()
        }
        clipboardSuggestionExpiryWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + nextRemaining, execute: workItem)
    }

    private var visibleClipboardSuggestions: [KeyTaoClipboardSuggestionItem] {
        let access = KeyTaoClipboardAccessPolicy(
            historyEnabled: config.clipboardHistoryEnabled,
            hideSensitive: config.clipboardHideSensitive,
            isSensitive: hostTraits.isSensitive
        )
        guard access.canSuggest(enabled: config.clipboardSuggestionEnabled), clipboardFullAccess else { return [] }
        let now = Date().timeIntervalSince1970
        let window = TimeInterval(max(5, min(120, config.clipboardSuggestionTimeoutSec)))
        return clipboardSuggestionItems.filter {
            let elapsed = now - $0.copiedAt
            return elapsed >= 0 && elapsed < window
        }
    }

    private func maxClipboardSuggestionScroll() -> CGFloat {
        max(0, clipboardSuggestionContentWidth - clipboardSuggestionViewport.width)
    }

    func refreshKeySoundPlayer() {
        customKeySoundPlayer.update(userRoot: themeRoot, config: config, fullAccess: hapticsAvailable)
    }

    func warmUpKeySoundPlayer() {
        customKeySoundPlayer.warmUp()
        if config.hapticsEnabled && hapticsAvailable {
            lightHapticGenerator.prepare()
            if config.hapticIntensity > 50 {
                mediumHapticGenerator.prepare()
            }
        }
    }

    func pauseKeySoundPlayer() {
        customKeySoundPlayer.pause()
    }

    func releaseKeySoundPlayer() {
        customKeySoundPlayer.release()
    }

    /// Haptics need Full Access; without it `UIFeedbackGenerator` silently does
    /// nothing, so the keyboard stops asking for it.
    func update(hapticsAvailable: Bool) {
        self.hapticsAvailable = hapticsAvailable
        customKeySoundPlayer.update(userRoot: themeRoot, config: config, fullAccess: hapticsAvailable)
        if hapticsAvailable {
            hapticsAccessMessageShown = false
        } else {
            showHapticsAccessMessageIfNeeded()
        }
    }

    func toggleShift() {
        let now = Date()
        switch shiftState {
        case .off:
            lastShiftTap = now
            shiftState = .once
        case .once:
            let doubleTap = now.timeIntervalSince(lastShiftTap) <= 0.35
            lastShiftTap = .distantPast
            shiftState = doubleTap ? .locked : .off
        case .locked:
            lastShiftTap = .distantPast
            shiftState = .off
        }
        invalidateLayoutAndDisplay()
        if pressFxLayer?.markSnapshotsStale() == true { startPressFxDisplayLink() }
    }

    func clearOneShotShift(after command: KeyTaoKeyCommand) {
        guard shiftState == .once else {
            return
        }
        guard command.type == KeyTaoCommandType.input || (state.chordComposer && command.type == KeyTaoCommandType.rimeInput),
              let value = command.value,
              value.count == 1,
              value.range(of: "[A-Za-z]", options: .regularExpression) != nil else {
            return
        }
        shiftState = .off
        invalidateLayoutAndDisplay()
    }

    func setLayer(_ value: String?) {
        navigate(to: .layer(value))
    }

    func resetNavigation(forcedLayer: String? = nil) {
        navigate(to: .reset(forcedLayer))
    }

    func didCommitDirectInput() {
        if navigation.shouldReturnAfterDirectCommit(symbolAutoReturn: config.symbolAutoReturn) {
            navigate(to: .layer("letters"))
        } else if functionPanelActive, functionPanelMode != .clipboard || config.clipboardReturnAfterPaste {
            navigate(to: .closePanel)
        }
    }

    func beginSearch() {
        navigate(to: .beginSearch)
    }

    func endSearch() {
        navigate(to: .endSearch)
    }

    func toggleSearchLanguage() {
        guard var session = searchSession else { return }
        let hadComposition = hasActiveComposition
        session.toggleLanguage()
        searchSession = session
        searchCandidateScrollX = 0
        searchResultScrollX = 0
        delegate?.keyboardView(self, searchLanguageDidChange: session.searchEnglish, dropComposition: hadComposition)
        refreshSearchResults()
        invalidateLayoutAndDisplay()
    }

    func setSearchQueryForTesting(_ query: String) {
        guard searchSession != nil else { return }
        searchSession?.query = query
        searchResultScrollX = 0
        refreshSearchResults()
        invalidateLayoutAndDisplay()
    }

    func setRecentCharactersForTesting(emojis: [String], symbols: [String]) {
        recentEmojis = emojis
        recentSymbols = symbols
        visibleRecentEmojis = visibleRecentList(emojis)
        visibleRecentSymbols = visibleRecentList(symbols)
        refreshSearchResults()
        invalidateLayoutAndDisplay()
    }

    var currentRecentSymbols: [String] { recentSymbols }
    var currentRecentEmojis: [String] { recentEmojis }

    @discardableResult
    func appendEmojiSearchText(_ text: String) -> Bool {
        guard searchSession != nil else { return false }
        searchSession?.query += text
        searchResultScrollX = 0
        refreshSearchResults()
        invalidateLayoutAndDisplay()
        announceSearchResultsIfNeeded()
        return true
    }

    @discardableResult
    func applyEmojiSearchReplacement(deleteBefore: Int, replaceOriginal: String?, committed: String) -> Bool {
        guard var session = searchSession else { return false }
        var query = session.query
        if let original = replaceOriginal, !original.isEmpty {
            guard query.hasSuffix(original) else { return false }
            query.removeLast(original.count)
            query.append(committed)
        } else if deleteBefore > 0 {
            let removeCount = min(deleteBefore, query.count)
            if removeCount > 0 { query.removeLast(removeCount) }
            query.append(committed)
        } else {
            query.append(committed)
        }
        session.query = query
        searchSession = session
        searchResultScrollX = 0
        refreshSearchResults()
        invalidateLayoutAndDisplay()
        announceSearchResultsIfNeeded()
        return true
    }

    @discardableResult
    func deleteEmojiSearchText() -> Bool {
        guard searchSession != nil else { return false }
        if searchSession?.query.isEmpty == false {
            searchSession?.query.removeLast()
        }
        searchResultScrollX = 0
        refreshSearchResults()
        invalidateLayoutAndDisplay()
        announceSearchResultsIfNeeded()
        return true
    }

    private func announceSearchResultsIfNeeded() {
        guard UIAccessibility.isVoiceOverRunning, isEmojiSearching else { return }
        let total = searchEmojiResults.count + searchSymbolResults.count
        let liveQuery = effectiveSearchQuery().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !liveQuery.isEmpty else { return }
        let message = total == 0 ? "没有找到" : "找到 \(total) 个结果"
        UIAccessibility.post(notification: .announcement, argument: message)
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        updateCandidateBackdrop()
        updateKeyGlassGroup()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if hasPressFx, pressFxBounds != bounds {
            pressFxBounds = bounds
            cancelPressEffects()
        }
        guard lastInteractiveRectsBounds != bounds else { return }
        rebuildInteractiveRects()
        layoutCandidateBackdrop()
        syncVoiceBarWaveView()
        syncFeedbackOverlayFrame()
    }

    func attachFeedbackOverlay(to host: UIView) {
        feedbackOverlayView.owner = self
        if feedbackOverlayView.superview !== host {
            feedbackOverlayView.removeFromSuperview()
            host.addSubview(feedbackOverlayView)
        }
        syncFeedbackOverlayFrame()
        syncFeedbackOverlay()
    }

    private func syncFeedbackOverlayFrame() {
        guard let host = feedbackOverlayView.superview else { return }
        let frame = host === self ? bounds : convert(bounds, to: host)
        if feedbackOverlayView.frame != frame {
            feedbackOverlayView.frame = frame
            feedbackOverlayState.reset()
        }
    }

    private func alternatePanelDrawingBounds(_ rect: CGRect) -> CGRect {
        let base = keyDrawingBounds(rect)
        return base.union(base.offsetBy(dx: 0, dy: 6))
    }

    private func currentFeedbackOverlayRect() -> CGRect? {
        guard !candidatePanelExpanded else { return nil }
        var unionRect: CGRect?
        for touch in activeTouches.values {
            let rect: CGRect
            if let panel = touch.alternatePanel {
                rect = alternatePanelDrawingBounds(panel.rect)
            } else if previewText(for: touch) != nil {
                rect = bubbleDrawingBounds(keyPreviewRect(for: touch.key))
            } else {
                continue
            }
            unionRect = unionRect.map { $0.union(rect) } ?? rect
        }
        return unionRect
    }

    private func syncFeedbackOverlay() {
        let transition = feedbackOverlayState.sync(currentRect: currentFeedbackOverlayRect())
        if transition.isHidden {
            if let dirtyRect = transition.dirtyRect {
                feedbackOverlayView.setNeedsDisplay(dirtyRect)
            }
            if !feedbackOverlayView.isHidden {
                feedbackOverlayView.isHidden = true
            }
            return
        }
        syncFeedbackOverlayFrame()
        if feedbackOverlayView.isHidden {
            feedbackOverlayView.isHidden = false
        }
        if let host = feedbackOverlayView.superview, host.subviews.last !== feedbackOverlayView {
            host.bringSubviewToFront(feedbackOverlayView)
        }
        if let dirtyRect = transition.dirtyRect {
            feedbackOverlayView.setNeedsDisplay(dirtyRect)
        }
    }

    func openAlternatePanelRects() -> [CGRect] {
        guard !candidatePanelExpanded else { return [] }
        return activeTouches.values.compactMap { $0.alternatePanel?.rect }
    }

    func openAlternatePanelContains(_ point: CGPoint) -> Bool {
        openAlternatePanelRects().contains { $0.contains(point) }
    }

    private func openAlternatePanelOwner(at point: CGPoint) -> ObjectIdentifier? {
        guard !candidatePanelExpanded else { return nil }
        return activeTouches.firstIdentifier { touch in
            touch.alternatePanel?.rect.contains(point) == true
        }
    }

    private func clearAlternatePanelTapTouch(forOwner ownerID: ObjectIdentifier) {
        if alternatePanelTapTouch?.ownerID == ownerID {
            alternatePanelTapTouch = nil
        }
    }

    /// Keeps sibling host-attached backdrops and the iOS 26 Liquid Glass container
    /// aligned with this view when its `frame.origin` shifts inside the container
    /// (for example when the live translate bar or fused cloud bar inserts top inset)
    /// without changing `bounds.size`.
    func syncHostBackdropFrames() {
        layoutCandidateBackdrop()
        layoutKeyGlassBackdrop()
        syncFeedbackOverlayFrame()
        #if compiler(>=6.2)
        if #available(iOS 26.0, *), let group = keyGlassGroup, let host = group.superview {
            group.isHidden = bounds.isEmpty
            if !group.isHidden {
                group.frame = convert(bounds, to: host)
            }
        }
        #endif
    }

    private var usesNativeLiquidGlass: Bool {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) { return theme.mobile.candidateBar.material == "liquid" }
        #endif
        return false
    }

    private func updateCandidateBackdrop() {
        let material = theme.mobile.candidateBar.material
        guard let host = superview, !usesNativeLiquidGlass,
              material == "liquid" || material == "frosted" else {
            candidateBackdrop?.removeFromSuperview()
            candidateBackdrop = nil
            candidateBackdropMaterial = nil
            return
        }
        if candidateBackdropMaterial != material || candidateBackdrop?.superview !== host {
            candidateBackdrop?.removeFromSuperview()
            let backdrop = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
            backdrop.isUserInteractionEnabled = false
            backdrop.clipsToBounds = true
            // Keep the system effect behind the keyboard's custom-drawn content.
            host.insertSubview(backdrop, belowSubview: self)
            candidateBackdrop = backdrop
            candidateBackdropMaterial = material
        }
        if let backdrop = candidateBackdrop {
            backdrop.overrideUserInterfaceStyle = theme.ui.effectiveColorScheme == "dark" ? .dark : .light
            backdrop.layer.cornerRadius = theme.mobile.candidateBar.cornerRadius
        }
        layoutCandidateBackdrop()
    }

    private func layoutCandidateBackdrop() {
        guard let backdrop = candidateBackdrop, let host = backdrop.superview else { return }
        let bar = CGRect(x: 0, y: 0, width: bounds.width, height: config.candidateBarHeightDp)
        let frame = (showsFunctionPage ? bounds : bar).insetBy(dx: 2, dy: 2)
        backdrop.isHidden = frame.isEmpty || bounds.height < bar.height
            || candidateBarContent() == .fullHeightSymbolKeyboard
        if !backdrop.isHidden {
            backdrop.frame = convert(frame, to: host)
        }
    }

    private func updateKeyGlassGroup() {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *), usesNativeLiquidGlass,
           let host = superview {
            if keyGlassGroup?.superview !== host {
                keyGlassGroup?.removeFromSuperview()
                keyGlassBackdrop?.removeFromSuperview()
                keyGlassViews.removeAll()
                let effect = UIGlassContainerEffect()
                effect.spacing = 0
                let group = UIVisualEffectView(effect: effect)
                group.isUserInteractionEnabled = false
                group.accessibilityElementsHidden = true
                let backdrop = UIImageView()
                backdrop.contentMode = .scaleAspectFill
                backdrop.clipsToBounds = true
                host.insertSubview(group, belowSubview: self)
                host.insertSubview(backdrop, belowSubview: group)
                keyGlassBackdrop = backdrop
                keyGlassGroup = group
            }
            return
        }
        #endif
        keyGlassGroup?.removeFromSuperview()
        keyGlassBackdrop?.removeFromSuperview()
        keyGlassGroup = nil
        keyGlassBackdrop = nil
        keyGlassViews.removeAll()
    }

    private func layoutKeyGlassBackdrop() {
        guard let backdrop = keyGlassBackdrop, let host = backdrop.superview else { return }
        let rect = bounds.insetBy(dx: 2, dy: 2)
        backdrop.isHidden = rect.isEmpty
        guard !backdrop.isHidden else { return }
        let keyboard = theme.mobile.keyboard
        let color = (showsFunctionPage ? keyboard.pageBackground : keyboard.background).uiColor
        backdrop.frame = convert(rect, to: host)
        backdrop.layer.cornerRadius = min(theme.mobile.candidateBar.cornerRadius + 10, min(rect.width, rect.height) / 2)
        backdrop.layer.borderWidth = pixel
        backdrop.layer.borderColor = keyboard.key.borderColor.uiColor.cgColor
        backdrop.image = keyboardBackgroundImage
        backdrop.backgroundColor = keyboardBackgroundImage == nil
            ? color.withAlphaComponent(color.cgColor.alpha * 0.6) : .clear
        backdrop.alpha = keyboardBackgroundImage == nil ? 1 : CGFloat(keyboard.background.alpha) / 255
    }

    private func layoutKeyGlass() {
        #if compiler(>=6.2)
        guard #available(iOS 26.0, *), let group = keyGlassGroup,
              let host = group.superview else { return }
        group.isHidden = bounds.isEmpty
        layoutKeyGlassBackdrop()
        guard !group.isHidden else { return }
        group.frame = convert(bounds, to: host)
        group.overrideUserInterfaceStyle = theme.ui.effectiveColorScheme == "dark" ? .dark : .light
        let viewport = CGRect(x: 0, y: keyboardScrollViewportTop, width: bounds.width, height: keyboardScrollViewportHeight)
        var count = 0
        func placeGlass(_ frame: CGRect, color: KeyTaoThemeColor, radius: CGFloat, tintStrength: CGFloat = 0.30) {
            guard !frame.isEmpty else { return }
            if count == keyGlassViews.count {
                let view = UIVisualEffectView()
                group.contentView.addSubview(view)
                keyGlassViews.append(view)
            }
            let view = keyGlassViews[count]
            let corner = min(radius, min(frame.width, frame.height) / 2)
            let tint = color.alpha > 0 ? color.uiColor.withAlphaComponent(CGFloat(color.alpha) / 255 * tintStrength) : nil
            let currentEffect = view.effect as? UIGlassEffect
            if currentEffect == nil || currentEffect?.tintColor != tint {
                let effect = UIGlassEffect(style: .clear)
                effect.tintColor = tint
                view.effect = effect
            }
            view.cornerConfiguration = .corners(radius: .fixed(Double(corner)))
            view.frame = frame
            view.isHidden = false
            count += 1
        }
        for (index, key) in keyRects.enumerated() where !candidatePanelExpanded && key.role == .key {
            let visibleRect = key.rect.intersection(keyRectsCategorized && !key.sticky ? viewport : bounds)
            guard !visibleRect.isEmpty else { continue }
            let style = keyboardKeyStyle(key.spec, mnemonic: activeKeyMnemonic(key.spec))
            if let stack = key.spec.stack, !stack.isEmpty {
                let layout = stackLayout(key)
                let offset = layout.offset(stackOffsets[index] ?? 0)
                for item in stack.indices {
                    let frame = layout.rect(for: item, viewport: key.rect, offset: offset)
                    placeGlass(insetKey(frame).intersection(visibleRect), color: style.background, radius: style.cornerRadius)
                }
            } else {
                placeGlass(visibleRect.intersection(insetKey(key.rect)), color: style.background, radius: style.cornerRadius)
            }
        }
        let toolbar = theme.mobile.keyboard.toolbar
        func placeToolbarGlass(_ frame: CGRect, active: Bool = false, selected: Bool = false) {
            let color = toolbarButtonBackground(active: active, selected: selected)
            placeGlass(frame, color: color, radius: toolbar.buttonCornerRadius, tintStrength: selected ? 0.85 : 0.34)
        }
        for spec in toolbarGlassSpecs() {
            if spec.isSearchField {
                placeGlass(spec.frame, color: theme.mobile.keyboard.key.background, radius: 9)
            } else {
                placeToolbarGlass(spec.frame, active: spec.active, selected: spec.selected)
            }
        }
        if !dismissKeyboardButton.isHidden { placeToolbarGlass(dismissKeyboardChipRect, active: true) }
        for rect in [
            candidateExpandRect,
            statusMessageDismissRect,
            backspacePreviewDismissRect,
            candidateBarContent() == .voiceInput ? voiceCloseRect() : nil,
        ].compactMap({ $0 }) {
            placeToolbarGlass(rect)
        }
        for action in candidateMenuActionRects { placeToolbarGlass(action.rect) }
        let candidateBar = theme.mobile.candidateBar
        func placeCandidateGlass(_ frame: CGRect, selected: Bool) {
            let color = selected ? candidateBar.selectedBackground : candidateBar.itemBackground
            placeGlass(frame, color: color, radius: candidateBar.cornerRadius, tintStrength: selected ? 0.72 : 0.30)
        }
        if candidateBarContent() == .candidates {
            let selected = Set(state.candidatePanel.candidates.filter(\.selected).map(\.index))
            for row in inlineCandidateRects {
                let frame = (row.drawingRect ?? row.rect).intersection(inlineCandidateViewport)
                if !frame.isNull && !frame.isEmpty {
                    placeCandidateGlass(frame, selected: selected.contains(row.identifierIndex))
                }
            }
        }
        if candidatePanelExpanded {
            let panel = expandedPanelRect
            for item in expandedCandidateItemsCache {
                if item.style == .colorPreview, let rect = expandedSectionRects[item.identifierIndex] {
                    let chips = colorPickerChipRects(rect)
                    placeToolbarGlass(chips.cancel.intersection(panel))
                    placeToolbarGlass(chips.confirm.intersection(panel), selected: true)
                    continue
                }
                guard let row = expandedCandidateRects.first(where: { $0.identifierIndex == item.identifierIndex }) else {
                    continue
                }
                let rect = row.drawingRect ?? row.rect
                if showsFunctionPage && functionPanelMode == .settings {
                    guard item.style == .option else { continue }
                    let chip = isSettingsFooterItem(item) ? rect : settingsChoiceRect(item, in: rect)
                    placeToolbarGlass(chip.intersection(panel),
                                      selected: !isSettingsSegmentedItem(item) && item.selected)
                } else if showsFunctionPage && functionPanelMode == .rime && item.style == .option {
                    placeCandidateGlass(rect.intersection(panel), selected: false)
                } else if showsFunctionPage && functionPanelMode == .rime
                            && item.style == .radioOption
                            && expandedSegmentedChoiceIDs.contains(item.identifierIndex) {
                    if item.selected {
                        placeCandidateGlass(rect.intersection(panel), selected: true)
                    }
                } else {
                    placeCandidateGlass(rect.intersection(panel), selected: item.selected)
                }
            }
        }
        for view in keyGlassViews.dropFirst(count) { view.isHidden = true }
        #endif
    }

    struct ToolbarGlassSpec {
        let frame: CGRect
        let active: Bool
        let selected: Bool
        let isSearchField: Bool
    }

    func toolbarGlassSpecs() -> [ToolbarGlassSpec] {
        let barContent = candidateBarContent()
        let isUnifiedSearchBar = barContent == .unifiedSearch
        var result: [ToolbarGlassSpec] = []
        for chip in toolbarRects {
            if isUnifiedSearchBar && chip.action.icon == .back { continue }
            var frame = (chip.drawingRect ?? chip.rect).intersection(chip.rect)
            if chip.suggestionItem != nil {
                guard let clipped = keyTaoClipRectToViewport(frame, viewport: clipboardSuggestionViewport) else {
                    continue
                }
                frame = clipped
            }
            result.append(ToolbarGlassSpec(
                frame: frame,
                active: (chip.suggestionItem != nil || chip.fixedButton) ? false : isAccentToolbar(chip.action),
                selected: chip.action.selected,
                isSearchField: false
            ))
        }
        if isUnifiedSearchBar && !searchFieldRect.isEmpty && !isSearchComposing {
            result.append(ToolbarGlassSpec(
                frame: searchFieldRect,
                active: false,
                selected: false,
                isSearchField: true
            ))
        }
        return result
    }

    override var accessibilityElements: [Any]? {
        get {
            if accessibilityElementsDirty {
                accessibilityElementsDirty = false
                super.accessibilityElements = makeAccessibilityElements()
            }
            return super.accessibilityElements
        }
        set {
            accessibilityElementsDirty = false
            super.accessibilityElements = newValue
        }
    }

    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        if candidateBarContent() == .candidates, direction == .left || direction == .right {
            let delta = direction == .left ? candidateViewportWidth : -candidateViewportWidth
            let offset = KeyTaoInlineCandidateBarLayout.offset(candidateScrollX + delta,
                contentWidth: candidateContentWidth, viewportWidth: candidateViewportWidth)
            if offset != candidateScrollX {
                if aiRowModel.onCandidateScrollStarted() {
                    candidateAiBar.resetScrollToStart()
                    animateNextAiBarTransition = true
                }
                candidateScrollX = offset
                invalidateLayoutAndDisplay()
                UIAccessibility.post(notification: .pageScrolled, argument: nil)
                return true
            }
        }
        if candidateBarContent() == .clipboardSuggestion, !clipboardSuggestionItems.isEmpty,
           direction == .left || direction == .right {
            let target = keyTaoNextClipboardSuggestionScrollOffset(
                current: clipboardSuggestionScrollX,
                maxScroll: maxClipboardSuggestionScroll(),
                viewportWidth: clipboardSuggestionViewport.width,
                minStep: 44,
                forward: direction == .left
            )
            if scrollClipboardSuggestions(to: target) {
                UIAccessibility.post(notification: .pageScrolled, argument: nil)
                return true
            }
        }
        guard candidateBarContent() == .toolbar, !toolbarRects.isEmpty,
              direction == .left || direction == .right else {
            return super.accessibilityScroll(direction)
        }
        let step = max(44, toolbarViewportRect().width - 44)
        if scrollToolbar(to: toolbarScrollX + (direction == .left ? step : -step)) {
            UIAccessibility.post(notification: .pageScrolled, argument: nil)
            return true
        }
        return super.accessibilityScroll(direction)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            clearActiveTouches()
            cancelPressEffects()
            verticalScrollDisplayLink?.invalidate()
            verticalScrollDisplayLink = nil
            verticalScrollSurface = nil
            keyPressDisplayLink?.invalidate()
            keyPressDisplayLink = nil
            keyPressAnimations.removeAll()
            keyPressLastTimestamp = 0
            stopMotionDisplayLink()
            stopAiSparkleAnimation()
            contentTransitionProgress = 1
            tabIndicatorFromRect = nil
        } else {
            syncAiSparkleAnimation()
        }
    }

    private var hasVisibleMovingAiMark: Bool {
        guard isAiWorking else { return false }
        if !candidateAiBar.isHidden && aiRowModel.currentLayout().shouldPulseSparkle {
            return true
        }
        return visibleToolbarAiButtonDirtyRect() != nil
    }

    private func visibleToolbarAiButtonDirtyRect() -> CGRect? {
        guard !replacesToolbarWithCloudBar else { return nil }
        switch candidateBarContent() {
        case .toolbar:
            guard let item = toolbarRects.first(where: { $0.action.icon == .ai }) else { return nil }
            let clipped = (item.drawingRect ?? item.rect)
                .insetBy(dx: -keyDrawingPadding.width, dy: -keyDrawingPadding.height)
                .intersection(toolbarViewportRect())
            return clipped.isNull || clipped.isEmpty ? nil : clipped
        case .candidates:
            guard aiPanelLoading else { return nil }
            let leftPadding = panelGap * 1.5
            let badgeSize = min(18, max(12, config.candidateBarHeightDp - 10))
            let badgeRight = inlineCandidateViewport.isEmpty
                ? candidateBarContentWidth - leftPadding
                : inlineCandidateViewport.maxX
            let badgeLeft = inlineCandidateViewport.isEmpty ? leftPadding : inlineCandidateViewport.minX
            return CGRect(
                x: max(badgeLeft, badgeRight - 14 - badgeSize / 2),
                y: (config.candidateBarHeightDp - badgeSize) / 2,
                width: badgeSize,
                height: badgeSize
            ).insetBy(dx: -2, dy: -2)
        default:
            return nil
        }
    }

    private func syncAiSparkleAnimation() {
        let shouldAnimate = hasVisibleMovingAiMark && window != nil && !UIAccessibility.isReduceMotionEnabled
        if shouldAnimate {
            if aiSparkleDisplayLink == nil {
                aiSparkleStartTime = CACurrentMediaTime()
                let link = CADisplayLink(target: WeakDisplayLinkProxy { [weak self] l in guard let self else { l.invalidate(); return }; self.tickAiSparkleAnimation() }, selector: #selector(WeakDisplayLinkProxy.tick(_:)))
                link.preferredFramesPerSecond = 30
                link.add(to: .main, forMode: .common)
                aiSparkleDisplayLink = link
            }
        } else {
            stopAiSparkleAnimation()
        }
    }

    private func stopAiSparkleAnimation() {
        aiSparkleDisplayLink?.invalidate()
        aiSparkleDisplayLink = nil
    }

    @objc private func tickAiSparkleAnimation() {
        guard hasVisibleMovingAiMark else {
            stopAiSparkleAnimation()
            return
        }
        let phase = aiSparklePhase()
        let rowPulses = !candidateAiBar.isHidden && aiRowModel.currentLayout().shouldPulseSparkle
        candidateAiBar.setSparkleLoadingPhase(rowPulses ? phase : nil)
        if let rect = visibleToolbarAiButtonDirtyRect() {
            setNeedsDisplay(rect)
        }
    }

    private func aiSparklePhase() -> CGFloat? {
        guard isAiWorking else { return nil }
        if let fixed = Self.sparklePhaseForTesting { return fixed }
        if UIAccessibility.isReduceMotionEnabled { return 0.5 }
        let elapsed = CACurrentMediaTime() - aiSparkleStartTime
        return CGFloat((elapsed / 1.3).truncatingRemainder(dividingBy: 1.0))
    }

    private func aiSparkleAccentColor() -> UIColor {
        let style = theme.mobile.candidateBar
        let pick = theme.ui.accentColor
            ?? (style.selectedBorderColor.alpha >= 120 ? style.selectedBorderColor : nil)
            ?? (style.selectedLabelColor.alpha >= 120 ? style.selectedLabelColor : nil)
            ?? theme.mobile.keyboard.toolbar.foreground
        return UIColor(
            red: CGFloat(pick.red) / 255,
            green: CGFloat(pick.green) / 255,
            blue: CGFloat(pick.blue) / 255,
            alpha: 1
        )
    }

    override func setNeedsDisplay() {
        if recordInvalidationsForTesting {
            keyboardFullRedrawCountForTesting += 1
        }
        super.setNeedsDisplay()
        // Opening a panel or dragging the keyboard hides the preview without a touch event.
        syncFeedbackOverlay()
    }

    private func pixelAlignedDirtyRect(_ rect: CGRect) -> CGRect {
        guard !rect.isNull, !rect.isInfinite, !rect.isEmpty else { return rect }
        let scale = max(contentScaleFactor, traitCollection.displayScale, 1)
        let minX = floor(rect.minX * scale) / scale
        let minY = floor(rect.minY * scale) / scale
        let maxX = ceil(rect.maxX * scale) / scale
        let maxY = ceil(rect.maxY * scale) / scale
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    override func setNeedsDisplay(_ rect: CGRect) {
        let aligned = pixelAlignedDirtyRect(rect)
        if recordInvalidationsForTesting {
            keyboardInvalidatedRectsForTesting.append(aligned)
        }
        super.setNeedsDisplay(aligned)
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden, isUserInteractionEnabled, alpha > 0.01,
              self.point(inside: point, with: event) else {
            return nil
        }
        if openAlternatePanelContains(point) {
            return self
        }
        return super.hitTest(point, with: event)
    }

    override func draw(_ rect: CGRect) {
        let started = runtimeMetricsEnabled ? KeyTaoLog.now() : nil
        let previousBackingScale = activeDrawBackingScale
        if let ctx = UIGraphicsGetCurrentContext() {
            let sx = hypot(ctx.ctm.a, ctx.ctm.b)
            activeDrawBackingScale = (sx.isFinite && sx >= 1) ? sx : max(traitCollection.displayScale, 1)
        } else {
            activeDrawBackingScale = max(traitCollection.displayScale, 1)
        }
        defer {
            activeDrawBackingScale = previousBackingScale
            if let started { drawHistogram.record((KeyTaoLog.now() - started) * 1000) }
        }
        if !themeDrawingCacheValid {
            refreshThemeDrawingCache()
        }
        ensureResolvedKeyStates()
        drawBackground(in: rect)
        if rect.intersects(candidateBarDrawingBounds) {
            drawCandidateBar(in: rect)
        }
        if candidatePanelExpanded {
            if rect.intersects(expandedPanelRect) {
                drawExpandedCandidatePanel(in: rect)
            }
        } else if keyRectsCategorized || isEmojiSearching || rect.maxY > keyboardTop() - keyDrawingPadding.height {
            drawKeyboard(in: rect)
        }
        if layoutPresentation.isCompact {
            drawLayoutInteractionHints()
        }
    }

    func flushRuntimeMetrics() {
        var fields = drawHistogram.drain() ?? [:]
        fields["frames"] = fields["n"] ?? 0
        fields["draw_gt_16ms"] = fields["jank_gt_16ms"] ?? 0
        fields["display_frames"] = runtimeDisplayFrames
        fields["jank_gt_16ms"] = runtimeJankFrames
        if let fx = fxHistogram?.drain() {
            fields["fx_n"] = fx["n"]
            fields["fx_p95"] = fx["p95"]
            fields["fx_max"] = fx["max"]
            fields["fx_gt_8ms"] = fxOver8ms
            fxOver8ms = 0
        }
        if fields["n"] != nil || runtimeDisplayFrames > 0 || fields["fx_n"] != nil {
            KeyTaoLog.event("render", "draw_summary") { fields }
        }
        runtimeFrameTimestamp = 0
        runtimeDisplayFrames = 0
        runtimeJankFrames = 0
    }

    private func recordRuntimeDisplayFrame(_ timestamp: CFTimeInterval, previous: CFTimeInterval) {
        // Both existing display links may fire for the same frame.
        guard runtimeMetricsEnabled, previous > 0,
              timestamp > previous, timestamp > runtimeFrameTimestamp else { return }
        runtimeFrameTimestamp = timestamp
        runtimeDisplayFrames += 1
        if (timestamp - previous) * 1000 > 16 { runtimeJankFrames += 1 }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if event?.buttonMask.contains(.secondary) == true { return }
        for touch in touches {
            let id = ObjectIdentifier(touch)
            let point = touch.location(in: self)
            if handwritingPadKeyIndex != nil, handleHandwritingTouchBegan(identifier: id, point: point) {
                continue
            }
            handleTouchBegan(identifier: id, point: point, timestamp: touch.timestamp)
        }
    }

    var hasActiveKeyTouchForTesting: Bool { !activeTouches.isEmpty }

    func touchDownForTesting(id: ObjectIdentifier, at point: CGPoint, timestamp: TimeInterval = 0) {
        handleTouchBegan(identifier: id, point: point, timestamp: timestamp)
    }

    func touchMoveForTesting(id: ObjectIdentifier, at point: CGPoint) {
        handleTouchMoved(identifier: id, point: point)
    }

    func touchUpForTesting(id: ObjectIdentifier, at point: CGPoint, timestamp: TimeInterval = 0.05) {
        handleTouchEnded(identifier: id, point: point, timestamp: timestamp)
        if !hasAnyActiveTouch {
            delegate?.keyboardViewDidFinishAllTouches(self)
        }
    }

    func touchCancelForTesting(id: ObjectIdentifier) {
        handleTouchCancelled(identifier: id)
        setNeedsDisplay()
        if !hasAnyActiveTouch {
            delegate?.keyboardViewDidFinishAllTouches(self)
        }
    }

    func previewTextForTesting(id: ObjectIdentifier) -> String? {
        guard let touch = activeTouches[id] else { return nil }
        return previewText(for: touch)
    }

    func previewRectForTesting(id: ObjectIdentifier) -> CGRect? {
        guard let touch = activeTouches[id], previewText(for: touch) != nil else { return nil }
        return keyPreviewRect(for: touch.key)
    }

    func alternateLabelsForTesting(id: ObjectIdentifier) -> [String]? {
        activeTouches[id]?.alternatePanel?.options.map(\.label)
    }

    func alternatePanelRectForTesting(id: ObjectIdentifier) -> CGRect? {
        activeTouches[id]?.alternatePanel?.rect
    }

    var spaceKeyLabelForTesting: String? {
        keyRects.first { $0.role == .key && actionForMode($0.spec).type == KeyTaoCommandType.space }
            .map { displayLabel($0.spec) }
    }

    func resolvedKeyBackgroundForTesting(label: String) -> KeyTaoThemeColor? {
        guard let key = keyRects.first(where: { $0.role == .key && $0.spec.label == label }) else { return nil }
        return keyboardKeyStyle(key.spec, mnemonic: activeKeyMnemonic(key.spec)).background
    }

    var feedbackOverlayViewForTesting: UIView { feedbackOverlayView }
    var dismissKeyboardButtonForTesting: UIButton { dismissKeyboardButton }

    func triggerLongPressForTesting(id: ObjectIdentifier) {
        guard var touch = activeTouches[id], keySupportsLongPress(touch.key.spec) else { return }
        touch.longPressWorkItem?.cancel()
        touch.longPressWorkItem = nil
        touch.longPressConsumed = true
        let options = explicitAlternates(touch.key.spec)
        if !options.isEmpty {
            var panel = createAlternatePanel(
                for: touch.key,
                options: options,
                currentX: touch.currentTouchPoint.x
            )
            panel.openedAt = CACurrentMediaTime() - 1.0
            touch.alternatePanel = panel
            activeTouches[id] = touch
        } else {
            activeTouches[id] = touch
            dispatchKeyCommand(resolveLongPressCommand(touch.key.spec))
        }
        syncFeedbackOverlay()
        setNeedsDisplay(keyDrawingBounds(touch.key.rect))
    }

    func tapForTesting(at point: CGPoint, timestamp: TimeInterval = 1.0) {
        let token = NSObject()
        let id = ObjectIdentifier(token)
        handleTouchBegan(identifier: id, point: point, timestamp: timestamp)
        handleTouchEnded(identifier: id, point: point, timestamp: timestamp + 0.05)
    }

    private func handleTouchBegan(identifier: ObjectIdentifier, point: CGPoint, timestamp: TimeInterval) {
        if aiRowModel.isDraggingArea || aiRowModel.isDraggingHandle {
            candidateAiBar.cancelActiveInteractions()
        }
        beginTouch(identifier: identifier, point: point, timestamp: timestamp)
        if let keyTouch = activeTouches[identifier] {
            invalidateKeyTouchFeedback(keyTouch)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let id = ObjectIdentifier(touch)
            if id == handwritingTouchIdentifier
                || id == handwritingDownloadButtonTouchIdentifier
                || id == pendingHandwritingToggleTouch?.identifier {
                let coalesced = event?.coalescedTouches(for: touch) ?? [touch]
                let points = coalesced.map { $0.location(in: self) }
                handleHandwritingTouchMoved(identifier: id, points: points)
                continue
            }
            handleTouchMoved(identifier: id, point: touch.location(in: self))
        }
    }

    private func handleTouchMoved(identifier: ObjectIdentifier, point: CGPoint) {
        if let tap = alternatePanelTapTouch, tap.tapID == identifier {
            updateAlternatePanelTapSelection(ownerID: tap.ownerID, at: point)
            return
        }
        if identifier == voiceBarTouchIdentifier {
            let pressed = voiceDisplayPhase != .idle && voiceCloseRect().contains(point)
            if voiceClosePressed != pressed {
                voiceClosePressed = pressed
                setNeedsDisplay(voiceBarRect())
            }
            return
        }
        if chordTouches.contains(identifier) {
            return
        }
        if identifier == candidateGestureTouchIdentifier {
            updateCandidateOrPanelTouchMove(at: point)
            return
        }
        if identifier == browseTabTouchIdentifier {
            updateBrowseTabTouchMove(identifier: identifier, at: point)
            return
        }
        if identifier == searchResultTouchIdentifier {
            updateSearchResultTouchMove(identifier: identifier, at: point)
            return
        }
        if identifier == keyboardScrollTouchIdentifier {
            updateKeyboardScrollTouchMove(identifier: identifier, at: point)
            if keyboardDragging {
                return
            }
        }
        updateKeyTouchMove(identifier: identifier, point: point)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let id = ObjectIdentifier(touch)
            let point = touch.location(in: self)
            if id == handwritingTouchIdentifier
                || id == handwritingDownloadButtonTouchIdentifier
                || id == pendingHandwritingToggleTouch?.identifier {
                handleHandwritingTouchEnded(identifier: id, point: point)
                continue
            }
            handleTouchEnded(identifier: id, point: point, timestamp: touch.timestamp)
        }
        if !hasAnyActiveTouch {
            delegate?.keyboardViewDidFinishAllTouches(self)
        }
    }

    private func handleTouchEnded(identifier: ObjectIdentifier, point: CGPoint, timestamp: TimeInterval) {
        let pointerSlot = pointerSlotsByTouchIdentifier.removeValue(forKey: identifier)
        if pointerSlot.map({ touchBounceTracker.recordUp(
            pointerID: $0,
            eventTimeMs: timestamp * 1_000,
            x: point.x,
            y: point.y
        ) }) == true {
            return
        }
        if let tap = alternatePanelTapTouch, tap.tapID == identifier {
            alternatePanelTapTouch = nil
            finishAlternatePanelTap(ownerID: tap.ownerID, at: point)
            return
        }
        if identifier == voiceBarTouchIdentifier {
            voiceBarTouchIdentifier = nil
            if voiceClosePressed {
                voiceClosePressed = false
                setNeedsDisplay(voiceBarRect())
            }
            return
        }
        if identifier == candidateGestureTouchIdentifier {
            finishCandidateOrPanelTouch(at: point)
            return
        }
        if identifier == browseTabTouchIdentifier {
            let wasDragging = browseTabDragging
            clearBrowseTabTouchState()
            if wasDragging {
                cancelActiveTouch(identifier)
            } else {
                finishKeyTouch(identifier: identifier, point: point)
            }
            return
        }
        if identifier == searchResultTouchIdentifier {
            let wasDragging = searchResultDragging
            clearSearchResultTouchState()
            if wasDragging {
                cancelActiveTouch(identifier)
            } else {
                finishKeyTouch(identifier: identifier, point: point)
            }
            return
        }
        if identifier == keyboardScrollTouchIdentifier {
            let wasDragging = keyboardDragging
            let wasBrakingScroll = keyboardScrollWasAnimatingAtDown
            if wasDragging {
                startVerticalScrollAnimation(surface: .symbolKeyboard)
            }
            clearKeyboardScrollTouchState()
            if wasDragging {
                cancelActiveTouch(identifier)
                return
            }
            if wasBrakingScroll {
                cancelActiveTouch(identifier)
                return
            }
            finishKeyTouch(identifier: identifier, point: point)
            return
        }
        finishKeyTouch(identifier: identifier, point: point)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let id = ObjectIdentifier(touch)
            if id == handwritingTouchIdentifier
                || id == handwritingDownloadButtonTouchIdentifier
                || id == pendingHandwritingToggleTouch?.identifier {
                handleHandwritingTouchCancelled(identifier: id)
                continue
            }
            handleTouchCancelled(identifier: id)
        }
        setNeedsDisplay()
        if !hasAnyActiveTouch {
            delegate?.keyboardViewDidFinishAllTouches(self)
        }
    }

    private func handleTouchCancelled(identifier: ObjectIdentifier) {
        if let pointerSlot = pointerSlotsByTouchIdentifier.removeValue(forKey: identifier) {
            touchBounceTracker.cancel(pointerID: pointerSlot)
        }
        if alternatePanelTapTouch?.tapID == identifier {
            alternatePanelTapTouch = nil
            return
        }
        if identifier == voiceBarTouchIdentifier {
            voiceBarTouchIdentifier = nil
            voiceClosePressed = false
            setNeedsDisplay(voiceBarRect())
            return
        }
        if identifier == candidateGestureTouchIdentifier {
            _ = finishSettingControl(at: .zero, cancelled: true)
            settleVerticalScrollAfterCancellation()
            clearCandidateOrPanelTouchState()
            if clipboardSuggestionTouchGuard.onTouchCancelled(prunePending: clipboardSuggestionPrunePending) {
                pruneExpiredClipboardSuggestions()
            }
            return
        }
        if identifier == browseTabTouchIdentifier {
            clearBrowseTabTouchState()
            cancelActiveTouch(identifier)
            return
        }
        if identifier == searchResultTouchIdentifier {
            clearSearchResultTouchState()
            cancelActiveTouch(identifier)
            return
        }
        cancelActiveTouch(identifier)
        if identifier == keyboardScrollTouchIdentifier {
            settleVerticalScrollAfterCancellation()
            clearKeyboardScrollTouchState()
        }
    }

    private func setup() {
        refreshThemeDrawingCache()
        isOpaque = false
        backgroundColor = .clear
        isAccessibilityElement = false
        isMultipleTouchEnabled = true
        contentMode = .redraw
        dismissKeyboardButton.titleLabel?.font = Self.iconFont?.withSize(18) ?? .systemFont(ofSize: 18)
        // The down-chevron glyph is intentional for dismissing the keyboard.
        dismissKeyboardButton.setTitle(Self.iconFont == nil ? "⌄" : "\u{ec7f}", for: .normal)
        dismissKeyboardButton.setTitleColor(theme.mobile.keyboard.toolbar.foreground.uiColor, for: .normal)
        dismissKeyboardButton.accessibilityLabel = "收起键盘"
        dismissKeyboardButton.accessibilityIdentifier = "keytao-toolbar-dismiss-keyboard"
        dismissKeyboardButton.addTarget(self, action: #selector(dismissKeyboard), for: .touchUpInside)
        addSubview(dismissKeyboardButton)
        addSubview(voiceBarWaveView)
        candidateAiBar.onTap = { [weak self] event in
            self?.handleCandidateAiBarTap(event)
        }
        candidateAiBar.onRowTouchDown = { [weak self] in
            guard let self else { return }
            if self.aiRowModel.markPredictionInUse() {
                self.onPredictionInUse?()
            }
        }
        candidateAiBar.onLongPressSuggestion = { [weak self] index in
            guard let self, self.aiRowModel.visibleSuggestions.indices.contains(index) else { return }
            self.presentHabitSuggestionMenu(self.aiRowModel.visibleSuggestions[index].text)
        }
        candidateAiBar.onInteractionChanged = { [weak self] interacting in
            self?.handleCandidateAiBarInteraction(interacting)
        }
        candidateAiBar.onHandleDragBegan = { [weak self] x in
            guard let self else { return }
            _ = self.aiRowModel.beginHandleDrag(atX: x)
        }
        candidateAiBar.onHandleDragChanged = { [weak self] x in
            guard let self else { return }
            self.aiRowModel.updateHandleDrag(toX: x)
            self.animateNextAiBarTransition = false
            self.refreshInlineCandidateBarForScrollOrDrag(aiStateChanged: false)
        }
        candidateAiBar.onHandleDragEnded = { [weak self] velocityX in
            guard let self else { return }
            _ = self.aiRowModel.endHandleDrag(velocityX: velocityX)
            self.animateNextAiBarTransition = true
            self.refreshInlineCandidateBarForScrollOrDrag(aiStateChanged: true)
        }
        candidateAiBar.onHandleDragCancelled = { [weak self] in
            guard let self else { return }
            self.aiRowModel.cancelHandleDrag()
            self.animateNextAiBarTransition = true
            self.refreshInlineCandidateBarForScrollOrDrag(aiStateChanged: true)
        }
        candidateAiBar.onAreaDragBegan = { [weak self] x, scrollX in
            guard let self else { return }
            let displayedW = self.candidateAiBar.displayedPanelWidth
            self.candidateAiBar.layer.removeAllAnimations()
            _ = self.aiRowModel.beginAreaDrag(
                atX: x,
                currentScrollX: scrollX,
                currentDisplayedWidth: displayedW
            )
        }
        candidateAiBar.onAreaDragChanged = { [weak self] x in
            guard let self else { return 0 }
            let prevLayout = self.aiRowModel.currentLayout()
            let (nextWidth, scrollX) = self.aiRowModel.updateAreaDrag(toX: x)
            let nextLayout = self.aiRowModel.currentLayout()
            if abs(nextWidth - prevLayout.width) > 0.1 || nextLayout.showsSoftEdge != prevLayout.showsSoftEdge {
                self.animateNextAiBarTransition = false
                self.updateAiBarForAreaDragWidthChange(nextLayout)
            }
            return scrollX
        }
        candidateAiBar.onAreaDragEnded = { [weak self] velocityX in
            guard let self else {
                return KeyTaoCandidateAiAreaDragResult(
                    width: 0, scrollX: 0, moved: false, targetWidened: false, flingScrollVelocityX: 0
                )
            }
            let result = self.aiRowModel.endAreaDrag(velocityX: velocityX)
            self.animateNextAiBarTransition = result.moved
            self.refreshInlineCandidateBarForScrollOrDrag(aiStateChanged: result.moved)
            return result
        }
        candidateAiBar.onAreaDragCancelled = { [weak self] in
            guard let self else { return }
            self.aiRowModel.cancelAreaDrag()
            self.animateNextAiBarTransition = true
            self.refreshInlineCandidateBarForScrollOrDrag(aiStateChanged: true)
        }
        candidateAiBar.onScrollOffsetChanged = { [weak self] offsetX in
            self?.aiRowModel.setAreaScrollX(offsetX)
        }
        candidateAiBar.shouldPassThroughTouch = { [weak self] nowMs in
            self?.aiRowModel.isInGraceWindow(nowMs: nowMs) ?? false
        }
        addSubview(candidateAiBar)
        feedbackOverlayView.owner = self
        feedbackOverlayView.isHidden = true
        addSubview(feedbackOverlayView)
        let secondaryClick = UITapGestureRecognizer(target: self, action: #selector(secondaryCandidateClick(_:)))
        secondaryClick.buttonMaskRequired = .secondary
        secondaryClick.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        addGestureRecognizer(secondaryClick)
    }

    @objc private func dismissKeyboard() {
        handleToolbarCommand(KeyTaoKeyCommand(type: KeyTaoCommandType.dismissKeyboard, value: nil, fallbackValue: nil))
    }

    @objc private func secondaryCandidateClick(_ recognizer: UITapGestureRecognizer) {
        let point = recognizer.location(in: self)
        let rects: [CandidateRect]
        if point.y < config.candidateBarHeightDp {
            rects = inlineCandidateRects
        } else if point.y < keyboardBottom() {
            rects = expandedCandidateRects
        } else {
            return
        }
        if let candidate = rects.first(where: { $0.rect.contains(point) }) {
            presentCandidateMenu(candidate)
        }
    }

    private func invalidateLayoutAndDisplay(in dirtyRect: CGRect? = nil) {
        if lastLayoutWasEnglish != isEnglishMode {
            lastLayoutWasEnglish = isEnglishMode
            if !isEmojiSearching {
                navigation.setSymbolLanguage(english: isEnglishMode, hasEnglishSymbols: config.hasLayer(KeyTaoKeyboardLayer("symbols_en")))
                resetKeyboardScroll()
            }
            clearActiveTouches()
        }
        if dirtyRect == nil,
           delegate?.keyboardViewSyncHandwritingTallPresentationIfNeeded(self) == true,
           !bounds.isEmpty,
           lastInteractiveRectsBounds == bounds {
            return
        }
        backgroundColor = .clear
        guard !bounds.isEmpty else {
            lastInteractiveRectsBounds = .zero
            return
        }
        rebuildInteractiveRects()
        layoutCandidateBackdrop()
        syncFeedbackOverlay()
        if let dirtyRect {
            setNeedsDisplay(dirtyRect)
        } else {
            setNeedsDisplay()
        }
    }

    private func clearCandidateOrPanelTouchState() {
        candidateLongPressWorkItem?.cancel()
        candidateLongPressWorkItem = nil
        toolbarLongPressWorkItem?.cancel()
        toolbarLongPressWorkItem = nil
        pressedToolbar = nil
        pressedCandidate = nil
        pressedClipboardDelete = nil
        candidateExpandPressed = false
        expandedTouchActive = false
        expandedDragging = false
        inlineCandidateTouchActive = false
        candidateDragging = false
        candidateLongPressConsumed = false
        pressedCandidateMenuAction = nil
        backspacePreviewPressed = false
        backspacePreviewDismissPressed = false
        statusMessageDismissPressed = false
        memoryReminderActionPressed = false
        toolbarTouchActive = false
        toolbarDragging = false
        toolbarLongPressConsumed = false
        clipboardSuggestionTouchGuard.invalidatePress()
        searchClearPressed = false
        searchCandidateTouchActive = false
        searchCandidateDragging = false
        pressedSearchCandidate = nil
        expandedScrollWasAnimatingAtDown = false
        activeSettingItem = nil
        activeSettingRect = nil
        activeSettingOriginalValue = nil
        activeSettingValue = nil
        candidateGestureTouchIdentifier = nil
        setNeedsDisplay()
    }

    private func clearBrowseTabTouchState() {
        browseTabTouchActive = false
        browseTabDragging = false
        browseTabTouchIdentifier = nil
    }

    private func clearSearchResultTouchState() {
        searchResultTouchActive = false
        searchResultDragging = false
        searchResultTouchIdentifier = nil
    }

    private func updateBrowseTabTouchMove(identifier: ObjectIdentifier, at point: CGPoint) {
        let deltaX = point.x - browseTabTouchStartX
        if !browseTabDragging, abs(deltaX) > 6 {
            browseTabDragging = true
            cancelActiveTouch(identifier)
        }
        if browseTabDragging {
            let maxScroll = max(0, browseTabContentWidth - browseTabViewport.width)
            let next = max(0, min(maxScroll, browseTabTouchStartScrollX - deltaX))
            if isEmojiLayer {
                browseTabScrollXEmoji = next
            } else {
                browseTabScrollXSymbol = next
            }
            refreshScrollLayoutAndDisplay()
        }
    }

    private func updateSearchResultTouchMove(identifier: ObjectIdentifier, at point: CGPoint) {
        let deltaX = point.x - searchResultTouchStartX
        if !searchResultDragging, abs(deltaX) > 6 {
            searchResultDragging = true
            cancelActiveTouch(identifier)
        }
        if searchResultDragging {
            let maxScroll = max(0, searchResultContentWidth - searchResultViewport.width)
            searchResultScrollX = max(0, min(maxScroll, searchResultTouchStartScrollX - deltaX))
            refreshScrollLayoutAndDisplay()
        }
    }

    private func clearKeyboardScrollTouchState() {
        keyboardScrollTouchActive = false
        keyboardDragging = false
        keyboardScrollWasAnimatingAtDown = false
        keyboardScrollTouchIdentifier = nil
        setNeedsDisplay()
    }

    private func beginTouch(identifier: ObjectIdentifier, point: CGPoint, timestamp: TimeInterval) {
        let pointerSlot = allocatePointerSlot(for: identifier)
        if touchBounceTracker.isBounceDown(
            pointerID: pointerSlot,
            eventTimeMs: timestamp * 1_000,
            x: point.x,
            y: point.y
        ) {
            return
        }
        if let ownerID = openAlternatePanelOwner(at: point) {
            alternatePanelTapTouch = (tapID: identifier, ownerID: ownerID)
            updateAlternatePanelTapSelection(ownerID: ownerID, at: point)
            return
        }
        if voiceDisplayPhase != .idle {
            if voiceBarRect().contains(point) {
                voiceBarTouchIdentifier = identifier
                clearActiveTouches()
                if voiceCloseRect().contains(point) {
                    voiceClosePressed = true
                    setNeedsDisplay(voiceBarRect())
                    delegate?.keyboardViewDidRequestVoiceCancel(self)
                } else if voiceDisplayPhase == .listening {
                    delegate?.keyboardViewDidRequestVoiceFinish(self)
                }
                return
            }
            if voiceDisplayPhase == .listening,
               let spaceIndex = hitKeyIndex(at: point),
               isSpaceKey(keyRects[spaceIndex].spec) {
                voiceBarTouchIdentifier = identifier
                clearActiveTouches()
                performPressFeedback(slot: soundSlot(for: keyRects[spaceIndex].spec))
                delegate?.keyboardViewDidRequestVoiceFinish(self)
                return
            }
            voiceLongPressSuppressed = true
            delegate?.keyboardViewDidUserInteract(self)
        } else if activeTouches.isEmpty {
            voiceLongPressSuppressed = false
        }
        let candidateBarTouchBottom = (isEmojiSearching && !candidatePanelExpanded)
            ? unifiedSearchRow1TouchBottom()
            : config.candidateBarHeightDp
        let beginsCandidateOrPanelTouch = (!usesFullHeightSymbolKeyboard() && point.y < candidateBarTouchBottom) ||
            (candidatePanelExpanded && point.y >= config.candidateBarHeightDp && point.y < keyboardBottom())
        let beginsBrowseTabTouch = keyRectsCategorized
            && browseTabContentWidth > browseTabViewport.width
            && point.y < keyboardScrollViewportTop
            && point.x >= browseTabViewport.minX
            && point.x < browseTabViewport.maxX
        let beginsSearchResultTouch = isEmojiSearching
            && !candidatePanelExpanded
            && searchResultContentWidth > searchResultViewport.width
            && point.y >= unifiedSearchRow1TouchBottom()
            && point.y < unifiedSearchRow2TouchBottom()
        let beginsKeyboardScrollTouch = keyRectsCategorized &&
            maxKeyboardScroll() > 0 &&
            point.y >= keyboardScrollViewportTop &&
            point.y < keyboardScrollViewportBottom
        if beginsCandidateOrPanelTouch {
            guard candidateGestureTouchIdentifier == nil else { return }
            if beginAuxiliaryTouch(at: point) {
                candidateGestureTouchIdentifier = identifier
                setNeedsDisplay()
            }
            return
        }
        if beginsBrowseTabTouch, browseTabTouchIdentifier == nil {
            browseTabTouchIdentifier = identifier
            browseTabTouchActive = true
            browseTabDragging = false
            browseTabTouchStartX = point.x
            browseTabTouchStartScrollX = isEmojiLayer ? browseTabScrollXEmoji : browseTabScrollXSymbol
            if let keyIndex = hitKeyIndex(at: point) {
                beginKeyTouch(identifier: identifier, key: keyRects[keyIndex], keyIndex: keyIndex, point: point)
            }
            return
        }
        if beginsSearchResultTouch, searchResultTouchIdentifier == nil {
            searchResultTouchIdentifier = identifier
            searchResultTouchActive = true
            searchResultDragging = false
            searchResultTouchStartX = point.x
            searchResultTouchStartScrollX = searchResultScrollX
            if let keyIndex = hitKeyIndex(at: point) {
                beginKeyTouch(identifier: identifier, key: keyRects[keyIndex], keyIndex: keyIndex, point: point)
            }
            return
        }
        let hit = hitKeyIndex(at: point)
        let hitsStack = hit.flatMap { keyRects[$0].spec.stack }?.isEmpty == false
        if beginsKeyboardScrollTouch, keyboardDragging {
            return
        }
        if beginsKeyboardScrollTouch, !hitsStack, keyboardScrollTouchIdentifier == nil {
            keyboardScrollTouchIdentifier = identifier
            beginKeyboardScrollTouch(identifier: identifier, at: point)
            return
        }
        guard let keyIndex = hit else {
            return
        }
        let key = keyRects[keyIndex]
        if actionForMode(key.spec).type == KeyTaoCommandType.handwriting {
            return
        }
        guard !isUnsupportedEditKey(key.spec) else {
            performWarningFeedback()
            return
        }
        beginKeyTouch(identifier: identifier, key: key, keyIndex: keyIndex, point: point)
    }

    func beginAuxiliaryTouch(at point: CGPoint) -> Bool {
        gestureTouchStart = point
        if !backspacePreviewPendingSelection, backspacePreviewDismissRect?.contains(point) == true {
            backspacePreviewDismissPressed = true
            return true
        }
        if !backspacePreviewPendingSelection, backspacePreviewRect?.contains(point) == true {
            backspacePreviewPressed = true
            return true
        }
        if statusMessageDismissRect?.contains(point) == true {
            statusMessageDismissPressed = true
            return true
        }
        if candidateBarContent() == .memoryReminder, memoryReminderActionRect?.contains(point) == true {
            memoryReminderActionPressed = true
            return true
        }
        if candidateMenu != nil {
            pressedCandidateMenuAction = candidateMenuActionRects.first { $0.rect.contains(point) }
            return true
        }
        let barContent = candidateBarContent()
        if barContent == .unifiedSearch {
            searchClearPressed = searchClearTouchRect()?.contains(point) == true
            if searchClearPressed { return true }
            pressedToolbar = toolbarRects.first { $0.rect.contains(point) }
            if pressedToolbar != nil { return true }
            if isSearchComposing && point.y < unifiedSearchRow1TouchBottom()
                && point.x >= searchFieldRect.minX && point.x < searchFieldRect.maxX {
                searchCandidateTouchActive = true
                searchCandidateDragging = false
                searchCandidateTouchStartScrollX = searchCandidateScrollX
                pressedSearchCandidate = searchCandidateRects.first { $0.rect.contains(point) }
                    ?? nearestSearchCandidate(at: point)
                return true
            }
            return false
        }
        candidateTouchStartScrollX = candidateScrollX
        toolbarTouchStartScrollX = toolbarScrollX
        clipboardSuggestionTouchStartScrollX = clipboardSuggestionScrollX
        expandedDragging = false
        candidateDragging = false
        toolbarDragging = false
        inlineCandidateTouchActive = false
        let hasInlineCandidates = !inlineCandidateRects.isEmpty
        candidateExpandPressed = !functionPanelActive
            && !state.candidatePanel.candidates.isEmpty
            && point.y < config.candidateBarHeightDp
            && candidateExpandRect?.contains(point) == true
        let rawToolbar: ToolbarRect? = {
            guard point.y < config.candidateBarHeightDp else { return nil }
            if barContent == .clipboardSuggestion {
                if let fixed = toolbarRects.first(where: { $0.fixedButton && $0.rect.contains(point) }) {
                    return fixed
                }
                guard clipboardSuggestionViewport.contains(point) else { return nil }
                return toolbarRects.first(where: { $0.suggestionItem != nil && $0.rect.contains(point) })
            }
            return toolbarRects.first { $0.rect.contains(point) }
        }()
        if let rawToolbar, let chip = rawToolbar.suggestionItem {
            pressedToolbar = clipboardSuggestionTouchGuard.beginPress(
                chipID: chip.id,
                chipMinX: rawToolbar.rect.minX,
                now: ProcessInfo.processInfo.systemUptime
            ) ? rawToolbar : nil
        } else {
            pressedToolbar = rawToolbar
        }
        toolbarTouchActive = (barContent == .toolbar && !toolbarRects.isEmpty && toolbarViewportRect().contains(point))
            || (barContent == .clipboardSuggestion && !toolbarRects.isEmpty && (pressedToolbar != nil || clipboardSuggestionViewport.contains(point)))
        pressedCandidate = nil
        toolbarLongPressConsumed = false
        if pressedToolbar?.action.longPressCommand != nil {
            scheduleToolbarLongPress()
        }
        pressedClipboardDelete = nil
        expandedTouchActive = false
        if pressedToolbar == nil,
           !candidateExpandPressed,
           hasInlineCandidates,
           point.y < config.candidateBarHeightDp {
            inlineCandidateTouchActive = true
            pressedCandidate = inlineCandidateRects.first { $0.rect.contains(point) }
            if pressedCandidate != nil, pressedCandidate?.command == nil {
                scheduleCandidateLongPress()
            }
        } else if pressedToolbar == nil && !candidateExpandPressed && candidatePanelExpanded && point.y >= config.candidateBarHeightDp && point.y < keyboardBottom() {
            expandedTouchActive = true
            expandedScrollWasAnimatingAtDown = beginVerticalScrollGesture(at: point.y) == .expandedPanel
            touchStartScrollY = expandedCandidateScrollY
            pressedClipboardDelete = clipboardDeleteRects.first { $0.rect.contains(point) }
            if pressedClipboardDelete == nil {
                pressedCandidate = expandedCandidateRects.first { $0.rect.contains(point) }
                if !functionPanelActive, !expandedScrollWasAnimatingAtDown, pressedCandidate?.command == nil,
                   pressedCandidate != nil {
                    scheduleCandidateLongPress()
                }
            }
            beginSettingControl(at: point)
        }
        return candidateExpandPressed ||
            pressedToolbar != nil ||
            pressedCandidate != nil ||
            pressedClipboardDelete != nil ||
            expandedTouchActive ||
            inlineCandidateTouchActive ||
            toolbarTouchActive
    }

    private func beginKeyboardScrollTouch(identifier: ObjectIdentifier, at point: CGPoint) {
        keyboardScrollWasAnimatingAtDown = beginVerticalScrollGesture(at: point.y) == .symbolKeyboard
        keyboardTouchStartY = point.y
        keyboardTouchStartScrollY = keyboardScrollY
        keyboardDragging = false
        keyboardScrollTouchActive = true
        if let keyIndex = hitKeyIndex(at: point) {
            let key = keyRects[keyIndex]
            if !isUnsupportedEditKey(key.spec) {
                beginKeyTouch(identifier: identifier, key: key, keyIndex: keyIndex, point: point)
            }
        }
    }

    private func updateCandidateOrPanelTouchMove(at point: CGPoint) {
        if backspacePreviewDismissPressed {
            backspacePreviewDismissPressed = backspacePreviewDismissRect?.contains(point) == true
            setNeedsDisplay()
            return
        }
        if backspacePreviewPressed {
            backspacePreviewPressed = backspacePreviewRect?.contains(point) == true
            setNeedsDisplay()
            return
        }
        if statusMessageDismissPressed {
            statusMessageDismissPressed = statusMessageDismissRect?.contains(point) == true
            setNeedsDisplay()
            return
        }
        if memoryReminderActionPressed {
            memoryReminderActionPressed = memoryReminderActionRect?.contains(point) == true
            setNeedsDisplay()
            return
        }
        if candidateMenu != nil {
            if let pressed = pressedCandidateMenuAction, !pressed.rect.contains(point) {
                pressedCandidateMenuAction = nil
                setNeedsDisplay()
            }
            return
        }
        if searchClearPressed {
            searchClearPressed = searchClearTouchRect()?.contains(point) == true
            setNeedsDisplay()
            return
        }
        if searchCandidateTouchActive {
            let deltaX = point.x - gestureTouchStart.x
            let dragSlop = KeyTaoIMEInteractionTuning.candidateDragSlop
            if !searchCandidateDragging, abs(deltaX) > dragSlop {
                searchCandidateDragging = true
                pressedSearchCandidate = nil
            }
            if searchCandidateDragging {
                let maxScroll = max(0, searchCandidateContentWidth - searchFieldRect.width)
                searchCandidateScrollX = max(0, min(maxScroll, searchCandidateTouchStartScrollX - deltaX))
                invalidateLayoutAndDisplay()
            } else if let pressed = pressedSearchCandidate, !pressed.rect.contains(point) {
                pressedSearchCandidate = nil
                setNeedsDisplay()
            }
            return
        }
        if let button = pressedToolbar, isCandidatePageCommand(button.action.command) {
            if KeyTaoInlineCandidateBarLayout.isTap(from: gestureTouchStart, to: point) { return }
            pressedToolbar = nil
            setNeedsDisplay()
            guard button.action.command.type == KeyTaoCommandType.nextCandidatePage else { return }
            inlineCandidateTouchActive = true
        }
        if toolbarTouchActive {
            let deltaX = point.x - gestureTouchStart.x
            let deltaY = point.y - gestureTouchStart.y
            let dragSlop = KeyTaoIMEInteractionTuning.candidateDragSlop
            if !toolbarDragging, abs(deltaX) > dragSlop, abs(deltaX) > abs(deltaY) {
                toolbarDragging = true
                toolbarLongPressWorkItem?.cancel()
                toolbarLongPressWorkItem = nil
                pressedToolbar = nil
            }
            if toolbarDragging {
                if candidateBarContent() == .clipboardSuggestion {
                    clipboardSuggestionTouchGuard.invalidatePress()
                    scrollClipboardSuggestions(to: clipboardSuggestionTouchStartScrollX - deltaX)
                } else {
                    scrollToolbar(to: toolbarTouchStartScrollX - deltaX)
                }
            } else if let toolbar = pressedToolbar, !toolbar.rect.contains(point) {
                toolbarLongPressWorkItem?.cancel()
                toolbarLongPressWorkItem = nil
                if toolbar.suggestionItem != nil {
                    clipboardSuggestionTouchGuard.invalidatePress()
                }
                pressedToolbar = nil
            }
            setNeedsDisplay()
            return
        }
        if inlineCandidateTouchActive {
            let deltaX = point.x - gestureTouchStart.x
            let deltaY = point.y - gestureTouchStart.y
            let dragSlop = KeyTaoIMEInteractionTuning.candidateDragSlop
            var aiCollapsedNow = false
            if !candidateDragging, abs(deltaX) > dragSlop || abs(deltaY) > dragSlop {
                candidateDragging = true
                pressedCandidate = nil
                candidateLongPressWorkItem?.cancel()
                candidateLongPressWorkItem = nil
                if aiRowModel.onCandidateScrollStarted() {
                    candidateAiBar.resetScrollToStart()
                    animateNextAiBarTransition = true
                    aiCollapsedNow = true
                }
            }
            if candidateDragging {
                let prevScrollX = candidateScrollX
                candidateScrollX = KeyTaoInlineCandidateBarLayout.offset(candidateTouchStartScrollX - deltaX,
                    contentWidth: candidateContentWidth, viewportWidth: candidateViewportWidth)
                refreshInlineCandidateBarForScrollOrDrag(
                    aiStateChanged: aiCollapsedNow,
                    scrollChanged: abs(candidateScrollX - prevScrollX) > 0.01
                )
            }
            return
        }
        if expandedTouchActive {
            let deltaX = point.x - gestureTouchStart.x
            let deltaY = point.y - gestureTouchStart.y
            let slop = KeyTaoIMEInteractionTuning.candidateDragSlop
            if let setting = activeSettingItem {
                if settingControlDragging || (setting.style == .slider && abs(deltaX) > slop && abs(deltaX) > abs(deltaY)) {
                    settingControlDragging = true
                    _ = updateSettingControl(at: point)
                    setNeedsDisplay()
                    return
                }
                if abs(deltaX) <= slop && abs(deltaY) <= slop { return }
                _ = finishSettingControl(at: point, cancelled: true)
            }
            if functionPanelActive && functionPanelMode == .settings && abs(deltaX) > slop {
                pressedCandidate = nil
            }
            if !expandedDragging && abs(deltaY) > slop {
                expandedDragging = true
                pressedCandidate = nil
                candidateLongPressWorkItem?.cancel()
                candidateLongPressWorkItem = nil
                pressedClipboardDelete = nil
            }
            if expandedDragging {
                updateVerticalScrollGesture(at: point.y)
                setExpandedCandidateScroll(touchStartScrollY - deltaY, rubberBand: true)
                showScrollIndicator(.expandedPanel)
                refreshExpandedPanelScrollAndDisplay()
            }
        }
    }

    private func updateKeyboardScrollTouchMove(identifier: ObjectIdentifier, at point: CGPoint) {
        let deltaY = point.y - keyboardTouchStartY
        if !keyboardDragging && abs(deltaY) > 6 {
            keyboardDragging = true
            cancelActiveTouch(identifier)
        }
        if keyboardDragging {
            updateVerticalScrollGesture(at: point.y)
            setKeyboardScroll(keyboardTouchStartScrollY - deltaY, rubberBand: true)
            showScrollIndicator(.symbolKeyboard)
            refreshBrowseKeyboardScrollAndDisplay()
        }
    }

    func finishCandidateOrPanelTouch(at point: CGPoint) {
        if backspacePreviewDismissPressed || backspacePreviewDismissRect?.contains(gestureTouchStart) == true {
            let activate = backspacePreviewDismissPressed && backspacePreviewDismissRect?.contains(point) == true
            clearCandidateOrPanelTouchState()
            if activate {
                performSelectionFeedback(playSound: false)
                hideBackspaceDeletionPreview()
            } else {
                setNeedsDisplay()
            }
            return
        }
        if backspacePreviewPressed || backspacePreviewRect?.contains(gestureTouchStart) == true {
            let activate = backspacePreviewPressed && backspacePreviewRect?.contains(point) == true
            clearCandidateOrPanelTouchState()
            if activate {
                delegate?.keyboardView(
                    self,
                    didTrigger: KeyTaoKeyCommand(
                        type: KeyTaoCommandType.backspaceGesture,
                        value: "restoreGesture",
                        fallbackValue: nil
                    )
                )
                hideBackspaceDeletionPreview()
            }
            return
        }
        if statusMessageDismissPressed || statusMessageDismissRect?.contains(gestureTouchStart) == true {
            let activate = statusMessageDismissPressed && statusMessageDismissRect?.contains(point) == true
            clearCandidateOrPanelTouchState()
            if activate {
                performSelectionFeedback(playSound: false)
                dismissSwitchHint()
            } else {
                setNeedsDisplay()
            }
            return
        }
        if memoryReminderActionPressed || memoryReminderActionRect?.contains(gestureTouchStart) == true {
            let activate = memoryReminderActionPressed && memoryReminderActionRect?.contains(point) == true
            clearCandidateOrPanelTouchState()
            if activate {
                performSelectionFeedback(playSound: false)
                delegate?.keyboardViewDidTapMemoryReminderLogin(self)
            } else {
                setNeedsDisplay()
            }
            return
        }
        if candidateMenu != nil {
            let action = pressedCandidateMenuAction
            clearCandidateOrPanelTouchState()
            if let action, action.rect.contains(point) {
                activateCandidateMenuAction(action.action)
            }
            invalidateLayoutAndDisplay()
            return
        }
        if searchClearPressed || searchClearTouchRect()?.contains(gestureTouchStart) == true {
            let activate = searchClearPressed && searchClearTouchRect()?.contains(point) == true
            clearCandidateOrPanelTouchState()
            if activate {
                performSelectionFeedback(playSound: false)
                searchSession?.query = ""
                searchResultScrollX = 0
                refreshSearchResults()
                invalidateLayoutAndDisplay()
            }
            return
        }
        if searchCandidateTouchActive {
            let candidate = pressedSearchCandidate
            let wasDragging = searchCandidateDragging
            clearCandidateOrPanelTouchState()
            if !wasDragging, let candidate, candidate.rect.contains(point), isSelectable(candidate) {
                performSelectionFeedback()
                delegate?.keyboardView(self, didSelectCandidate: candidate.selectIndex, global: candidate.global)
            }
            return
        }
        if toolbarTouchActive {
            let toolbar = pressedToolbar
            let canTap = !toolbarDragging && !toolbarLongPressConsumed
            let allowSuggestionTap: Bool = {
                guard let chip = toolbar?.suggestionItem else { return true }
                guard let live = toolbarRects.first(where: { $0.suggestionItem?.id == chip.id }),
                      live.rect.contains(point),
                      clipboardSuggestionViewport.contains(point) else {
                    return false
                }
                return clipboardSuggestionTouchGuard.canActivate(chipID: chip.id, currentChipMinX: live.rect.minX)
            }()
            clearCandidateOrPanelTouchState()
            if canTap, allowSuggestionTap, let toolbar, toolbar.rect.contains(point) {
                handleToolbarCommand(toolbar.action.command)
            }
            if clipboardSuggestionPrunePending {
                pruneExpiredClipboardSuggestions()
            }
            return
        }
        if candidateExpandPressed,
           let expand = candidateExpandRect,
           expand.contains(point),
           expand.contains(gestureTouchStart) {
            clearCandidateOrPanelTouchState()
            toggleCandidatePanel()
            performSelectionFeedback()
            invalidateLayoutAndDisplay()
            return
        }
        if let toolbar = pressedToolbar, toolbar.rect.contains(point) {
            let shouldActivate = !isCandidatePageCommand(toolbar.action.command)
                || KeyTaoInlineCandidateBarLayout.isTap(from: gestureTouchStart, to: point)
            clearCandidateOrPanelTouchState()
            if shouldActivate { handleToolbarCommand(toolbar.action.command) }
            return
        }
        let settingsTap = !functionPanelActive || functionPanelMode != .settings
            || KeyTaoInlineCandidateBarLayout.isTap(from: gestureTouchStart, to: point)
        if activeSettingItem != nil {
            _ = finishSettingControl(at: point, cancelled: !settingControlDragging && !settingsTap)
            clearCandidateOrPanelTouchState()
            return
        }
        let wasBrakingScroll = expandedScrollWasAnimatingAtDown
        if let clipboardDelete = pressedClipboardDelete,
           !expandedDragging,
           !wasBrakingScroll,
           clipboardDelete.rect.contains(point) {
            clearCandidateOrPanelTouchState()
            if clipboardDelete.togglesPin {
                toggleClipboardPin(clipboardDelete.key)
            } else {
                deleteClipboardEntry(clipboardDelete.key, media: clipboardDelete.isMedia)
            }
            return
        }
        if let candidate = pressedCandidate, settingsTap, !candidateLongPressConsumed, !expandedDragging,
           !candidateDragging, !wasBrakingScroll, candidate.rect.contains(point) {
            clearCandidateOrPanelTouchState()
            if let command = candidate.command {
                dispatchKeyCommand(command)
                if candidate.clipboardKey != nil, config.clipboardReturnAfterPaste {
                    closeCandidatePanel()
                    invalidateLayoutAndDisplay()
                }
            } else if !isSelectable(candidate) {
                performWarningFeedback()
                delegate?.keyboardView(self, didSelectCandidate: candidate.selectIndex, global: candidate.global)
            } else {
                closeCandidatePanelIfNeeded(afterCandidateSelection: candidate.global)
                performSelectionFeedback()
                delegate?.keyboardView(self, didSelectCandidate: candidate.selectIndex, global: candidate.global)
            }
            return
        }
        if expandedDragging {
            startVerticalScrollAnimation(surface: .expandedPanel)
        }
        clearCandidateOrPanelTouchState()
    }

    private func beginSettingControl(at point: CGPoint) {
        guard functionPanelActive,
              functionPanelMode == .settings,
              !expandedScrollWasAnimatingAtDown,
              let candidate = pressedCandidate,
              let item = expandedCandidateItems().first(where: { $0.identifierIndex == candidate.identifierIndex }),
              item.style == .slider || item.style == .swatches || item.style == .colorHue
                || item.style == .colorSquare || isSettingsSegmentedItem(item) else { return }
        activeSettingItem = item
        settingControlDragging = isColorPickerStyle(item.style)
        activeSettingRect = candidate.drawingRect ?? candidate.rect
        switch item.style {
        case .slider:
            activeSettingOriginalValue = item.value.map(serializeSettingNumber)
        case .swatches:
            activeSettingOriginalValue = (theme.ui.accentColor ?? theme.mobile.candidateBar.selectedLabelColor).hex
        case .option:
            activeSettingOriginalValue = item.swatches.contains(theme.ui.colorScheme) ? theme.ui.colorScheme : "auto"
        default:
            activeSettingOriginalValue = nil
        }
        if settingControlDragging { _ = updateSettingControl(at: point) }
        pressedCandidate = nil
    }

    @discardableResult
    private func updateSettingControl(at point: CGPoint) -> Bool {
        guard let item = activeSettingItem,
              let rect = activeSettingRect,
              let key = item.command?.value else { return false }
        let x = point.x
        if item.style == .colorHue || item.style == .colorSquare {
            updateColorPickerDrag(style: item.style, rect: rect, point: point)
            return true
        }
        let value: String
        switch item.style {
        case .slider:
            guard let minimum = item.minimumValue,
                  let maximum = item.maximumValue else { return false }
            let step = item.step ?? 1
            let trackLeft = rect.minX
            let trackRight = rect.maxX
            let ratio = max(0, min(1, (x - trackLeft) / (trackRight - trackLeft)))
            let raw = minimum + (maximum - minimum) * ratio
            let snapped = max(minimum, min(maximum, minimum + ((raw - minimum) / step).rounded() * step))
            value = serializeSettingNumber(snapped)
        case .swatches:
            guard !item.swatches.isEmpty else { return false }
            let startX = settingsSwatchStartX(rect: rect, count: item.swatches.count)
            let step = SettingsPanelLayout.swatchDiameter + SettingsPanelLayout.swatchGap
            let firstCenter = startX + SettingsPanelLayout.swatchDiameter / 2
            let index = max(
                0,
                min(item.swatches.count - 1, Int(((x - firstCenter) / step).rounded()))
            )
            value = item.swatches[index]
        case .option:
            guard isSettingsSegmentedItem(item), !item.swatches.isEmpty else { return false }
            let startX = rect.maxX - SettingsPanelLayout.segmentWidth * CGFloat(item.swatches.count)
            let index = max(
                0,
                min(item.swatches.count - 1, Int((x - startX) / SettingsPanelLayout.segmentWidth))
            )
            value = item.swatches[index]
        default:
            return false
        }
        guard value != activeSettingValue else { return true }
        activeSettingValue = value
        if value == Self.customSwatch { return true }
        if key == "accentColor" {
            previewAccent(value)
        } else {
            delegate?.keyboardView(self, previewSetting: key, value: value)
        }
        return true
    }

    @discardableResult
    private func finishSettingControl(at point: CGPoint, cancelled: Bool) -> Bool {
        guard let item = activeSettingItem,
              let key = item.command?.value else { return false }
        if !cancelled { _ = updateSettingControl(at: point) }
        let pickerDrag = isColorPickerStyle(item.style)
        let original = activeSettingOriginalValue
        let value = cancelled ? (activeSettingValue == nil ? nil : original) : activeSettingValue
        activeSettingItem = nil
        settingControlDragging = false
        activeSettingRect = nil
        activeSettingOriginalValue = nil
        activeSettingValue = nil
        if pickerDrag {
            // A lifted or cancelled drag keeps what the user dragged to; only 取消 / 返回 roll back.
            flushAccentPreview(force: true)
        } else if value == Self.customSwatch {
            // `original` is the accent before this drag: previews from swatches slid over on the
            // way to 自定义 were never persisted and must not become the picker's entry colour.
            if !cancelled {
                openColorPicker(original ?? (theme.ui.accentColor ?? theme.mobile.candidateBar.selectedLabelColor).hex)
            }
        } else if let value {
            if cancelled {
                if key == "accentColor" {
                    previewAccent(value)
                } else {
                    delegate?.keyboardView(self, previewSetting: key, value: value)
                }
            } else {
                delegate?.keyboardView(self, persistSetting: key, value: value)
                performSelectionFeedback()
            }
        }
        invalidateLayoutAndDisplay()
        return true
    }

    private func updateColorPickerDrag(style: KeyTaoPanelItemStyle, rect: CGRect, point: CGPoint) {
        if style == .colorHue {
            let ratio = min(max((point.x - rect.minX) / max(rect.width, 1), 0), 1)
            colorPickerHSV.hue = ratio * 360
        } else {
            colorPickerHSV.saturation = min(max((point.x - rect.minX) / max(rect.width, 1), 0), 1)
            colorPickerHSV.value = 1 - min(max((point.y - rect.minY) / max(rect.height, 1), 0), 1)
        }
        throttledAccentPreview(colorPickerHex())
        setNeedsDisplay()
    }

    /// Leading-edge preview, then a trailing one so the last dragged colour always lands: the
    /// theme is re-derived at most once per `colorPreviewThrottleMs`. Nothing is written to
    /// disk here — 确定 persists.
    private func throttledAccentPreview(_ hex: String) {
        let now = CACurrentMediaTime()
        let elapsed = now - accentPreviewLastApplied
        accentPreviewWorkItem?.cancel()
        accentPreviewWorkItem = nil
        if elapsed >= KeyTaoIMEInteractionTuning.colorPreviewThrottleMs {
            accentPreviewPending = nil
            accentPreviewLastApplied = now
            previewAccent(hex)
            return
        }
        accentPreviewPending = hex
        let work = DispatchWorkItem { [weak self] in self?.flushAccentPreview() }
        accentPreviewWorkItem = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + (KeyTaoIMEInteractionTuning.colorPreviewThrottleMs - elapsed),
            execute: work
        )
    }

    private func flushAccentPreview(force: Bool = false) {
        accentPreviewWorkItem?.cancel()
        accentPreviewWorkItem = nil
        guard let hex = accentPreviewPending ?? (force ? colorPickerHex() : nil) else { return }
        accentPreviewPending = nil
        accentPreviewLastApplied = CACurrentMediaTime()
        previewAccent(hex)
    }

    private func openColorPicker(_ entry: String) {
        cancelPendingAccentPreview()
        previewAccent(entry)
        colorPickerEntryAccent = entry
        colorPickerHSV = KeyTaoColorMath.hsv(fromHex: entry) ?? KeyTaoHSV(hue: 0, saturation: 0, value: 0)
        settingsColorPickerOpen = true
        resetExpandedCandidateScroll()
        invalidateLayoutAndDisplay()
    }

    private func closeColorPicker() {
        settingsColorPickerOpen = false
        colorPickerEntryAccent = nil
        cancelPendingAccentPreview()
        resetExpandedCandidateScroll()
        invalidateLayoutAndDisplay()
    }

    private func restoreColorPickerAccent() {
        cancelPendingAccentPreview()
        if let accent = colorPickerEntryAccent { previewAccent(accent) }
    }

    /// Drops a trailing preview so a stale colour cannot land after the picker is gone.
    private func cancelPendingAccentPreview() {
        accentPreviewPending = nil
        accentPreviewWorkItem?.cancel()
        accentPreviewWorkItem = nil
    }

    private func serializeSettingNumber(_ value: CGFloat) -> String {
        abs(value - value.rounded()) < 0.0001
            ? String(Int(value.rounded()))
            : String(format: "%.1f", Double(value))
    }

    private func scheduleCandidateLongPress() {
        candidateLongPressWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self,
                  self.inlineCandidateTouchActive || self.expandedTouchActive,
                  !self.candidateDragging, !self.expandedDragging,
                  let candidate = self.pressedCandidate else {
                return
            }
            self.candidateLongPressConsumed = true
            self.presentCandidateMenu(candidate)
        }
        candidateLongPressWorkItem = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Double(config.longPressDelayMs) / 1_000,
            execute: workItem
        )
    }

    private func presentCandidateMenu(_ candidate: CandidateRect) {
        guard candidate.command == nil, candidate.global, !functionPanelActive,
              !hostTraits.isSensitive, !hostTraits.bypassesRime else { return }
        let pageIndex = candidate.selectIndex - panelCandidateGlobalIndex(0)
        let local = state.candidates.indices.contains(pageIndex) && state.candidates[pageIndex].text == candidate.label
            ? pageIndex : nil
        let request = delegate?.candidateWordRequest(globalIndex: candidate.selectIndex, word: candidate.label, schema: state.schemaId)
        if candidate.rect.midY >= config.candidateBarHeightDp, !expandedCandidates.isEmpty,
           (expandedCandidateOrigin?.packageKey != request?.packageKey ||
            expandedCandidateOrigin?.schema != request?.schema ||
            expandedCandidateOrigin?.code != request?.code) {
            expandedCandidates = []
            requestExpandedCandidatesAsync()
            return
        }
        let preedit = state.candidatePanel.preedit ?? state.preedit
        let menu = CandidateMenuState(
            globalIndex: candidate.selectIndex, pageIndex: local, text: candidate.label,
            code: request?.code ?? candidate.comment.flatMap { $0.isEmpty ? nil : $0 } ?? (preedit.isEmpty ? "暂无编码" : preedit),
            request: request,
            deletionUnavailable: local.map { delegate?.keyboardView(self, candidateIsUserPhrase: $0) != true } ?? true
        )
        guard !menu.actions.isEmpty else { return }
        candidateMenu = menu
        performMediumFeedback(playSound: false)
        invalidateLayoutAndDisplay()
    }

    private func presentHabitSuggestionMenu(_ text: String) {
        guard !text.isEmpty, aiRowModel.currentLayout().canForgetSuggestion else { return }
        candidateMenu = CandidateMenuState(
            globalIndex: -1,
            pageIndex: nil,
            text: text,
            code: "",
            request: nil,
            deletionUnavailable: true,
            habitSuggestionOnly: true
        )
        performMediumFeedback(playSound: false)
        invalidateLayoutAndDisplay()
    }

    private func activateCandidateMenuAction(_ action: String) {
        guard var menu = candidateMenu else { return }
        candidateMenu = nil
        switch action {
        case "pin_candidate", "hide_candidate", "edit_code_order", "insert_code_word":
            if let request = menu.request {
                delegate?.performCandidateWordAction(globalIndex: menu.globalIndex, request: request, action: action)
            }
        case "forget_habit":
            performSelectionFeedback(playSound: false)
            onForgetHabitSuggestion?(menu.text)
        case "delete":
            if let index = menu.pageIndex, state.candidates.indices.contains(index),
               panelCandidateGlobalIndex(index) == menu.globalIndex,
               state.candidates[index].text == menu.text,
               menu.request == nil || delegate?.candidateWordRequest(
                   globalIndex: menu.globalIndex, word: menu.text, schema: state.schemaId
               ) == menu.request,
               delegate?.keyboardView(self, deleteCandidate: index) != true {
                menu.deletionUnavailable = true
                if !menu.actions.isEmpty { candidateMenu = menu }
            }
            performSelectionFeedback(playSound: false)
        default:
            break
        }
        invalidateLayoutAndDisplay()
    }

    private func scheduleToolbarLongPress() {
        toolbarLongPressWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self,
                  self.toolbarTouchActive,
                  !self.toolbarDragging,
                  let command = self.pressedToolbar?.action.longPressCommand else {
                return
            }
            self.toolbarLongPressConsumed = true
            self.performMediumFeedback(playSound: false)
            self.handleToolbarCommand(command)
            self.setNeedsDisplay()
        }
        toolbarLongPressWorkItem = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Double(config.longPressDelayMs) / 1_000,
            execute: workItem
        )
    }

    private func beginKeyTouch(
        identifier: ObjectIdentifier,
        key: KeyRect,
        keyIndex: Int,
        point: CGPoint
    ) {
        let stack = key.spec.stack ?? []
        if !stack.isEmpty, activeTouches.values.contains(where: { $0.keyIndex == keyIndex }) { return }
        let offset = stackOffsets[keyIndex] ?? 0
        let chordEnabled: Bool
        // chord_composer rejects shifted letters; keep Shift on the normal input path.
        if stack.isEmpty && state.chordComposer && !isEnglishMode && shiftState == .off && !isEmojiSearching,
           let command = resolveCommand(key.spec, deltaY: 0) {
            chordEnabled = [KeyTaoCommandType.input, KeyTaoCommandType.rimeInput].contains(command.type)
                && delegate?.keyboardViewWillBeginChord(self) == true
        } else {
            chordEnabled = false
        }
        let layout = stackLayout(key)
        let pressedStackIndex = stack.isEmpty ? nil : layout.index(at: point, viewport: key.rect, offset: offset, count: stack.count)
        let isBackspace = stack.isEmpty && isBackspaceKey(key.spec)
        let customBackspaceLongPress = isBackspace && keyTaoHasConfiguredBackspaceLongPress(key.spec, english: isEnglishMode)
        let selectionBackspace = isBackspace && usesSelectionBackspaceGesture()
        let immediateBackspaceDown = isBackspace && !selectionBackspace && !customBackspaceLongPress
        activeTouches.begin(
            ActiveTouch(
                key: key,
                keyIndex: keyIndex,
                originKey: key,
                originKeyIndex: keyIndex,
                touchStart: point,
                currentTouchPoint: point,
                touchStartUptime: ProcessInfo.processInfo.systemUptime,
                longPressConsumed: immediateBackspaceDown,
                backspaceGestureUnits: immediateBackspaceDown ? 1 : 0,
                pressedStackIndex: pressedStackIndex,
                stackDrag: stack.isEmpty ? nil : KeyTaoSymbolStackDrag(start: point, initialOffset: layout.offset(offset)),
                cursorGesture: isSpaceKey(key.spec) && !hasActiveComposition
                    ? KeyTaoCursorGestureTracker(startX: point.x)
                    : nil
            ),
            for: identifier
        )
        let pressSoundSlot = soundSlot(for: key.spec)
        #if canImport(UIKit)
        if hasPressFx {
            performPressFeedback(slot: pressSoundSlot)
            pressKey(keyIndex, at: point, identifier: identifier)
        } else {
            animateKeyPress(keyIndex: keyIndex, pressed: true)
            performPressFeedback(slot: pressSoundSlot)
        }
        #else
        animateKeyPress(keyIndex: keyIndex, pressed: true)
        performPressFeedback(slot: pressSoundSlot)
        #endif
        if !stack.isEmpty { return }
        if chordEnabled, let command = resolveCommand(key.spec, deltaY: 0) {
            if let event = chordTouches.begin(
                identifier,
                text: command.value,
                enabled: [KeyTaoCommandType.input, KeyTaoCommandType.rimeInput].contains(command.type)
            ) {
                clearClipboardSuggestion()
                delegate?.keyboardView(self, didTriggerChordKey: event)
                return
            }
        }
        if isBackspace && !customBackspaceLongPress {
            if !selectionBackspace {
                clearClipboardSuggestion()
                if var active = activeTouches[identifier] {
                    active.backspaceGestureBegan = true
                    activeTouches[identifier] = active
                }
                delegate?.keyboardView(self, didTrigger: backspaceGestureCommand("begin"))
                delegate?.keyboardView(self, didTrigger: actionForMode(key.spec))
            }
            scheduleBackspaceRepeat(for: identifier)
        } else {
            scheduleLongPressIfNeeded(for: identifier)
        }
    }

    private func updateKeyTouchMove(identifier: ObjectIdentifier, point: CGPoint) {
        guard let currentTouch = activeTouches[identifier] else {
            return
        }
        if var drag = currentTouch.stackDrag {
            if let offset = drag.update(at: point) {
                stackOffsets[currentTouch.keyIndex] = stackLayout(currentTouch.key).offset(offset)
                accessibilityElementsDirty = true
                layoutKeyGlass()
                setNeedsDisplay(keyDrawingBounds(currentTouch.key.rect))
            }
            activeTouches.move(identifier) { touch in
                touch.stackDrag = drag
                if drag.moved { touch.pressedStackIndex = nil }
            }
            return
        }
        let previousPreview = previewText(for: currentTouch)
        defer {
            if let updatedTouch = activeTouches[identifier] {
                let keyChanged = currentTouch.keyIndex != updatedTouch.keyIndex
                if keyChanged || currentTouch.pressedStackIndex != updatedTouch.pressedStackIndex {
                    setNeedsDisplay(keyDrawingBounds(currentTouch.key.rect))
                    if keyChanged {
                        setNeedsDisplay(keyDrawingBounds(updatedTouch.key.rect))
                    }
                }
                let updatedPreview = previewText(for: updatedTouch)
                if keyChanged || previousPreview != updatedPreview {
                    #if canImport(UIKit)
                    prunePressFxSnapshots()
                    syncFeedbackOverlay()
                    #endif
                }
            } else {
                invalidateKeyTouchFeedback(currentTouch)
            }
        }
        activeTouches.move(identifier) { touch in
            touch.currentTouchPoint = point
        }
        if let panel = currentTouch.alternatePanel {
            updateAlternateSelection(identifier: identifier, at: point)
            if panel.selectedIndex != activeTouches[identifier]?.alternatePanel?.selectedIndex {
                #if canImport(UIKit)
                syncFeedbackOverlay()
                #endif
            }
            return
        }
        if handleBackspaceDrag(identifier: identifier, at: point) {
            return
        }
        if handleSpaceCursorDrag(identifier: identifier, at: point) {
            return
        }
        let direction = keyTaoSwipeDirection(
            dx: point.x - currentTouch.touchStart.x,
            dy: point.y - currentTouch.touchStart.y,
            threshold: config.swipeThresholdDp,
            horizontalEnabled: horizontalSwipeEnabled(currentTouch.originKey.spec)
        )
        if direction != .tap {
            if currentTouch.keyIndex != currentTouch.originKeyIndex {
                stopLongPressAndRepeat(for: identifier)
                activeTouches.move(identifier) { touch in
                    touch.key = touch.originKey
                    touch.keyIndex = touch.originKeyIndex
                }
                moveKeyPress(from: currentTouch.keyIndex, to: currentTouch.originKeyIndex, at: point, identifier: identifier)
            } else {
                stopLongPressAndRepeat(for: identifier)
            }
            return
        }
        if retargetKeyIfNeeded(identifier: identifier, at: point) {
            return
        }
        guard let updatedTouch = activeTouches[identifier] else {
            return
        }
        let holdRect = isBackspaceKey(updatedTouch.key.spec)
            ? updatedTouch.key.rect.insetBy(
                dx: -KeyTaoIMEInteractionTuning.backspaceHoldTolerance,
                dy: -KeyTaoIMEInteractionTuning.backspaceHoldTolerance
            )
            : updatedTouch.key.rect
        if !holdRect.contains(point) {
            stopLongPressAndRepeat(for: identifier)
        }
    }

    private func finishKeyTouch(identifier: ObjectIdentifier, point: CGPoint) {
        // Do not reintroduce release-time duration filtering; bounce suppression happens only on DOWN.
        guard let touch = activeTouches[identifier] else { return }
        #if canImport(UIKit)
        let glyphFx = hasPressFx ? pressFxGlyphTouches.removeValue(forKey: identifier) : nil
        // Restart a settled link after command dispatch, outside the release hot path.
        defer { if hasPressFx { wakePressFxReleases() } }
        #endif
        if touch.stackDrag != nil { updateKeyTouchMove(identifier: identifier, point: point) }
        setNeedsDisplay(keyDrawingBounds(touch.key.rect))
        activeTouches.move(identifier) { $0.currentTouchPoint = point }
        if activeTouches[identifier]?.backspaceGestureConsumed == true {
            _ = handleBackspaceDrag(identifier: identifier, at: point)
        }
        stopLongPressAndRepeat(for: identifier)
        guard let finishedTouch = activeTouches.finish(identifier, resolving: { $0 }).first else {
            return
        }
        #if canImport(UIKit)
        clearAlternatePanelTapTouch(forOwner: identifier)
        syncFeedbackOverlay()
        #endif
        if !activeTouches.values.contains(where: { $0.keyIndex == finishedTouch.keyIndex }) {
            animateKeyPress(keyIndex: finishedTouch.keyIndex, pressed: false)
        }
        if let drag = finishedTouch.stackDrag {
            let key = finishedTouch.key
            guard !drag.moved, let stack = key.spec.stack, let index = finishedTouch.pressedStackIndex,
                  stackLayout(key).index(at: point, viewport: key.rect,
                      offset: stackOffsets[finishedTouch.keyIndex] ?? 0, count: stack.count) == index else { return }
            activateStackItem(stack[index])
            return
        }
        if let event = chordTouches.end(identifier) {
            delegate?.keyboardView(self, didTriggerChordKey: event)
            if let command = resolveCommand(finishedTouch.key.spec, deltaY: 0) {
                clearOneShotShift(after: command)
            }
            return
        }
        if var panel = finishedTouch.alternatePanel {
            panel.selectedIndex = alternateIndex(in: &panel, at: point)
            if let selectedIndex = panel.selectedIndex,
               panel.selectionRect.contains(point) {
                let command = keyTaoNormalizeDispatchedCommand(
                    panel.options[selectedIndex].command,
                    isBackspaceKey: isBackspaceKey(finishedTouch.key.spec)
                )
                performSelectionFeedback(playSound: false)
                dispatchKeyCommand(command)
                clearOneShotShift(after: command)
            }
            return
        }
        if finishedTouch.backspaceGestureConsumed {
            if let command = KeyTaoBackspaceGesturePolicy.releaseCommand(
                mode: backspaceGestureMode(),
                selectedUnits: finishedTouch.backspaceGestureUnits
            ) {
                delegate?.keyboardView(self, didTrigger: backspaceGestureCommand(command.action, count: command.count))
            } else if finishedTouch.backspaceGestureBegan {
                delegate?.keyboardView(self, didTrigger: backspaceGestureCommand("end"))
            }
            settleBackspaceDeletionPreview()
            setNeedsDisplay()
            return
        }
        if handleBackspaceRelease(for: finishedTouch, at: point) {
            if finishedTouch.backspaceGestureBegan {
                delegate?.keyboardView(self, didTrigger: backspaceGestureCommand("end"))
            }
            settleBackspaceDeletionPreview()
            setNeedsDisplay()
            return
        }
        if finishedTouch.backspaceGestureBegan {
            delegate?.keyboardView(self, didTrigger: backspaceGestureCommand("end"))
        }
        guard !finishedTouch.longPressConsumed else {
            return
        }
        guard shouldAcceptKeyRelease(finishedTouch, at: point) else {
            return
        }
        let composingSpace = isSpaceKey(finishedTouch.key.spec) && hasActiveComposition
        let direction: KeyTaoSwipeDirection = composingSpace ? .tap : keyTaoSwipeDirection(
            dx: point.x - finishedTouch.touchStart.x,
            dy: point.y - finishedTouch.touchStart.y,
            threshold: config.swipeThresholdDp,
            horizontalEnabled: finishedTouch.keyIndex == finishedTouch.originKeyIndex
                && horizontalSwipeEnabled(finishedTouch.originKey.spec)
        )
        let swiping = direction != .tap
        let targetKey = swiping ? finishedTouch.originKey : finishedTouch.key
        guard let command = resolveCommand(
            targetKey.spec,
            deltaX: swiping ? point.x - finishedTouch.touchStart.x : 0,
            deltaY: swiping ? point.y - finishedTouch.touchStart.y : 0
        ) else {
            return
        }
        if isConfirmationCommand(command) {
            performMediumFeedback(playSound: false)
        }
        dispatchKeyCommand(command)
        #if canImport(UIKit)
        if let glyphFx { enqueuePressFxGlyph(command, fx: glyphFx, rect: finishedTouch.key.rect) }
        #endif
        clearOneShotShift(after: command)
    }

    private func settleBackspaceDeletionPreview() {
        guard backspacePreviewText?.isEmpty == false else {
            return
        }
        backspacePreviewHideWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.hideBackspaceDeletionPreview()
        }
        backspacePreviewHideWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.backspacePreviewDuration, execute: workItem)
    }

    private func hideBackspaceDeletionPreview() {
        backspacePreviewHideWorkItem?.cancel()
        backspacePreviewHideWorkItem = nil
        backspacePreviewText = nil
        backspacePreviewRect = nil
        backspacePreviewPressed = false
        backspacePreviewDismissRect = nil
        backspacePreviewDismissPressed = false
        backspacePreviewPendingSelection = false
        // The hint owns the whole bar while visible, so the toolbar/candidate
        // rects must be rebuilt when it goes away or the bar stays empty.
        invalidateLayoutAndDisplay()
    }

    private func canRetargetKey(_ key: KeyRect) -> Bool {
        key.role == .key
    }

    private func retargetKeyIfNeeded(identifier: ObjectIdentifier, at point: CGPoint) -> Bool {
        guard let touch = activeTouches[identifier],
              canRetargetKey(touch.originKey),
              canRetargetKey(touch.key),
              isCharacterKey(touch.originKey.spec),
              !horizontalSwipeEnabled(touch.originKey.spec),
              isCharacterKey(touch.key.spec) else {
            return false
        }
        let retainedRect = touch.key.rect.insetBy(
            dx: -KeyTaoIMEInteractionTuning.slideRetargetHysteresis,
            dy: -KeyTaoIMEInteractionTuning.slideRetargetHysteresis
        )
        guard !retainedRect.contains(point),
              let targetIndex = keyHitLayout.firstIndex(where: { canRetargetKey($0) && isVisibleKey($0, at: point) && $0.rect.contains(point) }),
              targetIndex != touch.keyIndex,
              isCharacterKey(keyRects[targetIndex].spec) else {
            return false
        }
        let previousIndex = touch.keyIndex
        stopLongPressAndRepeat(for: identifier)
        activeTouches.move(identifier) { activeTouch in
            activeTouch.key = keyRects[targetIndex]
            activeTouch.keyIndex = targetIndex
            activeTouch.pressedStackIndex = nil
            activeTouch.alternatePanel = nil
        }
        moveKeyPress(from: previousIndex, to: targetIndex, at: point, identifier: identifier)
        scheduleLongPressIfNeeded(for: identifier)
        return true
    }

    /// Call after the touch's keyIndex changed; releases the old key unless another finger still holds it.
    private func moveKeyPress(from previousIndex: Int, to targetIndex: Int, at point: CGPoint, identifier: ObjectIdentifier) {
        if !activeTouches.values.contains(where: { $0.keyIndex == previousIndex }) {
            animateKeyPress(keyIndex: previousIndex, pressed: false)
        }
        #if canImport(UIKit)
        if hasPressFx {
            pressKey(targetIndex, at: point, identifier: identifier, isTouchDown: false)
            wakePressFxReleases()
            return
        }
        #endif
        animateKeyPress(keyIndex: targetIndex, pressed: true)
    }

    private func handleSpaceCursorDrag(identifier: ObjectIdentifier, at point: CGPoint) -> Bool {
        guard var touch = activeTouches[identifier], let tracker = touch.cursorGesture else {
            return false
        }
        if hasActiveComposition {
            touch.cursorGesture = nil
            activeTouches[identifier] = touch
            return false
        }
        let update = tracker.update(x: point.x)
        guard update.active else {
            return false
        }
        touch.longPressConsumed = true
        activeTouches[identifier] = touch
        stopLongPressAndRepeat(for: identifier)
        let command = KeyTaoKeyCommand.edit(update.stepDelta < 0 ? "cursorLeft" : "cursorRight")
        for _ in 0..<abs(update.stepDelta) {
            delegate?.keyboardView(self, didTrigger: command)
        }
        setNeedsDisplay()
        return true
    }

    private func shouldAcceptKeyRelease(_ touch: ActiveTouch, at point: CGPoint) -> Bool {
        if isSpaceKey(touch.key.spec), hasActiveComposition {
            return true
        }
        if touch.key.rect.contains(point) {
            return true
        }
        if hitKeyIndex(at: point) == touch.keyIndex {
            return true
        }
        let retainedRect = touch.key.rect.insetBy(
            dx: -KeyTaoIMEInteractionTuning.slideRetargetHysteresis,
            dy: -KeyTaoIMEInteractionTuning.slideRetargetHysteresis
        )
        if retainedRect.contains(point) {
            return true
        }
        let deltaX = point.x - touch.touchStart.x
        let deltaY = point.y - touch.touchStart.y
        let horizontalEnabled = horizontalSwipeEnabled(touch.originKey.spec)
        let direction = keyTaoSwipeDirection(
            dx: deltaX,
            dy: deltaY,
            threshold: config.swipeThresholdDp,
            horizontalEnabled: horizontalEnabled
        )
        if direction == .left || direction == .right {
            return true
        }
        // A 4-way flick key never retargets across keys: a short slip under the
        // swipe threshold stays a tap even if it crosses a nearby key border.
        if horizontalEnabled && direction == .tap {
            return true
        }
        guard abs(deltaY) >= config.swipeThresholdDp else {
            return false
        }
        return keyTaoAcceptsVerticalSwipeRelease(
            dx: deltaX,
            dy: deltaY,
            keyWidth: touch.originKey.rect.width,
            minHorizontalLimit: 16
        )
    }

    private func isCharacterKey(_ key: KeyTaoKeySpec) -> Bool {
        guard key.stack?.isEmpty != false else {
            return false
        }
        return keyTaoIsTextCommandType(actionForMode(key).type)
    }

    private func explicitAlternates(_ key: KeyTaoKeySpec) -> [AlternateOption] {
        keyTaoResolveExplicitAlternates(
            key,
            english: isEnglishMode,
            isSymbolLayer: layerMode.id.isSymbolLayer,
            shiftActive: shiftState != .off,
            chordComposer: state.chordComposer,
            fallbackLabel: displayLabel(key)
        ).map { AlternateOption(label: $0.label, command: $0.command) }
    }

    private func editAlternateLabel(_ command: KeyTaoKeyCommand) -> String? {
        guard command.type == KeyTaoCommandType.edit else { return nil }
        return switch command.value {
        case "selectAll": "全选"
        case "toggleSelection": "切换选区"
        case "copy": "复制"
        case "cut": "剪切"
        case "paste": "粘贴"
        case "lineStart": "移至行首"
        case "lineEnd": "移至行尾"
        case "cursorLeft": "光标左移"
        case "cursorRight": "光标右移"
        case "cursorUp": "光标上移"
        case "cursorDown": "光标下移"
        case "clearAll": "清空内容"
        case "tab": "制表符"
        default: nil
        }
    }

    private func createAlternatePanel(
        for key: KeyRect,
        options: [AlternateOption],
        currentX: CGFloat
    ) -> AlternatePanel {
        let margin = Self.alternatePanelMargin
        let availableWidth = max(CGFloat(1), bounds.width - margin * 2)
        let style = theme.mobile.keyboard.key
        let font = themedFont(size: Self.alternatePanelTextSize * style.fontScale, weight: style.fontWeight)
        let labelWidth = options.map { option -> CGFloat in
            let optionKey = KeyTaoKeySpec(label: option.label, action: option.command)
            let resolved = Self.resolvedKeyTextAndFont(option.label, on: optionKey, baseFont: font)
            return resolved.text.size(withAttributes: [.font: resolved.font]).width
        }.max() ?? 0
        let desiredItemWidth = max(Self.alternatePanelMinimumItemWidth, key.rect.width, labelWidth + 12)
        let panelWidth = min(availableWidth, desiredItemWidth * CGFloat(options.count))
        let itemWidth = panelWidth / CGFloat(options.count)
        let left = max(margin, min(bounds.width - margin - panelWidth, key.rect.midX - itemWidth / 2))
        let panelHeight = max(
            Self.alternatePanelMinimumHeight,
            min(Self.alternatePanelMaximumHeight, key.rect.height)
        )
        let top = max(margin, key.rect.minY - panelHeight - Self.alternatePanelGap)
        let rect = CGRect(x: left, y: top, width: panelWidth, height: panelHeight)
        let selectionTop = max(0, rect.minY - 56)
        let selectionBottom = min(bounds.height, max(rect.maxY, key.rect.maxY) + 88)
        let selectionRect = CGRect(
            x: 0,
            y: selectionTop,
            width: bounds.width,
            height: max(rect.height, selectionBottom - selectionTop)
        )
        return AlternatePanel(
            options: options,
            rect: rect,
            selectionRect: selectionRect,
            selectionTracker: KeyTaoAlternateSelectionTracker(
                startX: currentX,
                movementThreshold: KeyTaoIMEInteractionTuning.candidateDragSlop
            ),
            selectedIndex: 0,
            openedAt: CACurrentMediaTime()
        )
    }

    private func updateAlternateSelection(identifier: ObjectIdentifier, at point: CGPoint) {
        var selectionChanged = false
        activeTouches.move(identifier) { touch in
            guard var panel = touch.alternatePanel else {
                return
            }
            let previousIndex = panel.selectedIndex
            panel.selectedIndex = alternateIndex(in: &panel, at: point)
            if panel.selectedIndex != previousIndex, panel.selectedIndex != nil {
                selectionChanged = true
            }
            touch.alternatePanel = panel
        }
        if selectionChanged {
            performSelectionFeedback()
        }
    }

    private func alternateIndex(in panel: inout AlternatePanel, at point: CGPoint) -> Int? {
        let itemWidth = panel.rect.width / CGFloat(panel.options.count)
        return panel.selectionTracker.selectedIndex(
            x: point.x,
            insideSelection: panel.selectionRect.contains(point),
            panelLeft: panel.rect.minX,
            itemWidth: itemWidth,
            itemCount: panel.options.count
        )
    }

    private func alternatePanelItemIndex(in panel: AlternatePanel, at point: CGPoint) -> Int? {
        guard panel.rect.contains(point), !panel.options.isEmpty else { return nil }
        let itemWidth = panel.rect.width / CGFloat(panel.options.count)
        guard itemWidth > 0 else { return nil }
        return max(0, min(panel.options.count - 1, Int((point.x - panel.rect.minX) / itemWidth)))
    }

    private func updateAlternatePanelTapSelection(ownerID: ObjectIdentifier, at point: CGPoint) {
        var changed = false
        var needsOverlaySync = false
        activeTouches.move(ownerID) { touch in
            guard var panel = touch.alternatePanel else { return }
            let nextIndex = alternatePanelItemIndex(in: panel, at: point)
            if panel.selectedIndex != nextIndex {
                panel.selectedIndex = nextIndex
                changed = nextIndex != nil
                needsOverlaySync = true
            }
            touch.alternatePanel = panel
        }
        if changed {
            performSelectionFeedback()
        }
        if needsOverlaySync {
            syncFeedbackOverlay()
        }
    }

    private func finishAlternatePanelTap(ownerID: ObjectIdentifier, at point: CGPoint) {
        var committedCommand: KeyTaoKeyCommand?
        activeTouches.move(ownerID) { touch in
            guard let panel = touch.alternatePanel else { return }
            if let index = alternatePanelItemIndex(in: panel, at: point) {
                committedCommand = panel.options[index].command
                touch.alternatePanel = nil
                touch.longPressConsumed = true
            }
        }
        if let command = committedCommand {
            performSelectionFeedback(playSound: false)
            dispatchKeyCommand(command)
            clearOneShotShift(after: command)
        }
        syncFeedbackOverlay()
    }

    private func cancelActiveTouch(_ identifier: ObjectIdentifier) {
        stopLongPressAndRepeat(for: identifier)
        guard let touch = activeTouches.cancel(identifier) else { return }
        if isBackspaceKey(touch.key.spec) {
            if touch.backspaceGestureConsumed, usesSelectionBackspaceGesture() {
                delegate?.keyboardView(self, didTrigger: backspaceGestureCommand("cancelSelection"))
            } else if !usesSelectionBackspaceGesture() {
                delegate?.keyboardView(self, didTrigger: backspaceGestureCommand("end"))
            }
        }
        if !activeTouches.values.contains(where: { $0.keyIndex == touch.keyIndex }) {
            animateKeyPress(keyIndex: touch.keyIndex, pressed: false)
        }
        if let event = chordTouches.end(identifier) {
            delegate?.keyboardView(self, didTriggerChordKey: event)
        }
        #if canImport(UIKit)
        if hasPressFx { pressFxGlyphTouches.removeValue(forKey: identifier) }
        clearAlternatePanelTapTouch(forOwner: identifier)
        syncFeedbackOverlay()
        wakePressFxReleases()
        #endif
    }

    func releaseChordTouches() {
        for identifier in chordTouches.identifiers {
            cancelActiveTouch(identifier)
        }
    }

    func clearActiveTouches() {
        let removedTouches = activeTouches.removeAll()
        let chordReleases = chordTouches.releaseAll()
        pressFxLayer?.clearNeighbors()
        if hasPressFx { pressFxGlyphTouches.removeAll(keepingCapacity: true) }
        if usesSelectionBackspaceGesture(), removedTouches.contains(where: { $0.backspaceGestureConsumed }) {
            delegate?.keyboardView(self, didTrigger: backspaceGestureCommand("cancelSelection"))
        } else if !usesSelectionBackspaceGesture(), removedTouches.contains(where: { isBackspaceKey($0.key.spec) }) {
            delegate?.keyboardView(self, didTrigger: backspaceGestureCommand("end"))
        }
        for touch in removedTouches {
            touch.longPressWorkItem?.cancel()
            touch.repeatTimer?.invalidate()
        }
        for keyIndex in Set(removedTouches.map(\.keyIndex)) {
            animateKeyPress(keyIndex: keyIndex, pressed: false)
        }
        wakePressFxReleases()
        touchBounceTracker.reset()
        alternatePanelTapTouch = nil
        syncFeedbackOverlay()
        pointerSlotsByTouchIdentifier.removeAll()
        if let hwID = handwritingTouchIdentifier {
            handleHandwritingTouchCancelled(identifier: hwID)
        }
        handwritingTouchIgnored = false
        handwritingDownloadButtonTouchIdentifier = nil
        pendingHandwritingToggleTouch = nil
        handwritingPointerIDs.removeAll()
        candidateGestureTouchIdentifier = nil
        candidateAiBar.cancelActiveInteractions()
        keyboardScrollTouchIdentifier = nil
        expandedScrollWasAnimatingAtDown = false
        keyboardScrollWasAnimatingAtDown = false
        keyboardScrollTouchActive = false
        keyboardDragging = false
        for event in chordReleases {
            delegate?.keyboardView(self, didTriggerChordKey: event)
        }
    }

    private func allocatePointerSlot(for identifier: ObjectIdentifier) -> Int {
        if let existing = pointerSlotsByTouchIdentifier[identifier] {
            return existing
        }
        let usedSlots = Set(pointerSlotsByTouchIdentifier.values)
        var pointerSlot = 0
        while usedSlots.contains(pointerSlot) {
            pointerSlot += 1
        }
        pointerSlotsByTouchIdentifier[identifier] = pointerSlot
        return pointerSlot
    }

    private func rebuildInteractiveRects() {
        lastInteractiveRectsBounds = bounds
        keyboardLayoutRebuildCountForTesting += 1
        let snapshots = pressFxLayer?.hasSnapshotSession == true
        let lights = pressFxLayer?.hasLightWaves == true
        let previousKeys = pressFxSlots == nil && !snapshots && !lights ? [] : keyRects
        (keyRects, keyRectsCategorized) = keyboardLayout()
        if snapshots, keyRectsCategorized || previousKeys.count != keyRects.count
            || zip(previousKeys, keyRects).contains(where: { $0.spec != $1.spec || $0.rect != $1.rect }) {
            pressFxLayer?.clearNeighbors()
        }
        if lights, !previousKeys.elementsEqual(keyRects, by: { $0.rect == $1.rect }) {
            pressFxLayer?.clearLightWaves()
        }
        if hasPressFx, pressFxSlots != nil || pressFxLayer != nil || !pressFxGlyphQueue.isEmpty {
            reconcilePressFxLayout(previousKeys)
        }
        accessibilityElementsDirty = true
        rebuildCandidateBarAndAuxiliaryRects()
        layoutKeyGlass()
        syncHandwritingPadLayout()
        lastKeysAreaSnapshot = currentKeysAreaSnapshot()
        lastCandidateBarSnapshot = currentCandidateBarSnapshot()
        delegate?.keyboardViewDidUpdateInteractiveRects(self)
    }

    private func rebuildCandidateBarOnly() {
        accessibilityElementsDirty = true
        rebuildCandidateBarAndAuxiliaryRects()
        if keyGlassGroup != nil {
            layoutKeyGlass()
        }
        if candidateBackdrop != nil {
            layoutCandidateBackdrop()
        }
        lastCandidateBarSnapshot = currentCandidateBarSnapshot()
    }

    private func rebuildCandidateBarAndAuxiliaryRects() {
        let barContent = candidateBarContent()
        let showsPostCommitCloud = barContent == .toolbar && hasValidPostCommitCloudBar
        dismissKeyboardButton.frame = CGRect(
            x: candidateBarContentWidth, y: 0, width: bounds.width - candidateBarContentWidth,
            height: config.candidateBarHeightDp
        )
        dismissKeyboardButton.isHidden = showsPostCommitCloud
            || barContent == .fullHeightSymbolKeyboard
            || barContent == .unifiedSearch
            || barContent == .voiceInput
            || barContent == .clipboardSuggestion
            || barContent == .memoryReminder
        candidateExpandRect = barContent == .candidates ? expandButtonRect() : nil
        searchFieldRect = .zero
        searchClearRect = nil
        searchCandidateRects = []
        searchCandidateContentWidth = 0
        toolbarRects = if showsPostCommitCloud {
            []
        } else if barContent == .unifiedSearch {
            unifiedSearchBarLayout()
        } else if barContent == .clipboardSuggestion {
            clipboardSuggestionToolbarLayout()
        } else if barContent == .functionPanel || barContent == .toolbar {
            toolbarLayout()
        } else {
            []
        }
        switch barContent {
        case .candidates:
            layoutInlineCandidateBar()
        default:
            inlinePreeditRect = .zero
            inlineCandidateViewport = .zero
            inlineCandidateRects = []
            candidateContentWidth = 0
            candidateViewportWidth = 0
            if showsPostCommitCloud {
                aiRowModel.setGeometry(
                    rowWidth: bounds.width,
                    candidatesNaturalWidth: 0,
                    hasCandidateRow: true
                )
            } else {
                aiRowModel.setGeometry(rowWidth: 0, candidatesNaturalWidth: 0, hasCandidateRow: false)
            }
            layoutCandidateAiBar()
        }
        if candidatePanelExpanded {
            expandedCandidateRects = expandedCandidateLayout()
        } else {
            expandedCandidateRects = []
            expandedSectionRects = [:]
            expandedChoiceGroups = []
            expandedSegmentedChoiceIDs = []
            clipboardDeleteRects = []
        }
        candidateMenuActionRects = barContent == .candidateMenu ? candidateMenuLayout() : []
        if barContent == .backspaceHint, let layout = backspacePreviewLayout() {
            backspacePreviewRect = layout.preview
            backspacePreviewDismissRect = layout.dismiss
        } else {
            backspacePreviewRect = nil
            backspacePreviewDismissRect = nil
        }
        statusMessageDismissRect = barContent == .statusMessage ? statusMessageDismissLayout() : nil
        memoryReminderActionRect = barContent == .memoryReminder ? memoryReminderActionRectLayout() : nil
        syncAiSparkleAnimation()
    }

    func update(memoryReminderStep step: Int?) {
        let next = (step ?? 0) > 0 ? step : nil
        guard memoryReminderStep != next else { return }
        memoryReminderStep = next
        if next == nil {
            memoryReminderActionRect = nil
            memoryReminderActionPressed = false
        }
        invalidateLayoutAndDisplay()
    }

    var currentMemoryReminderStepForTesting: Int? { memoryReminderStep }

    var isShowingMemoryReminderForTesting: Bool {
        candidateBarContent() == .memoryReminder
    }

    var memoryReminderActionRectForTesting: CGRect? { memoryReminderActionRect }

    func hasCompetingBarContentForMemoryReminder() -> Bool {
        candidateMenu != nil
            || voiceDisplayPhase != .idle
            || (!state.isPackageSwitcher && usesFullHeightSymbolKeyboard())
            || candidateBarMessage != nil
            || functionPanelActive
            || isEmojiSearching
            || candidatePanelExpanded
            || hasActiveComposition
            || !state.candidatePanel.candidates.isEmpty
            || !displayedBarPreedit.isEmpty
            || backspacePreviewText?.isEmpty == false
            || !visibleClipboardSuggestions.isEmpty
            || hasValidPostCommitCloudBar
    }

    private func memoryReminderActionRectLayout() -> CGRect? {
        guard memoryReminderStep != nil, bounds.width > 0 else { return nil }
        let barHeight = config.candidateBarHeightDp
        let font = UIFont.keytaoThemeFont(
            family: theme.font.effectiveFamily,
            file: theme.font.effectiveFile,
            index: theme.font.effectiveIndex,
            size: 13.5,
            weight: .semiBold
        )
        let actionWidth = ceil((KeyTaoMemoryReminder.actionLabel as NSString).size(withAttributes: [.font: font]).width)
        let layout = computeMemoryStripLayout(
            width: bounds.width,
            barHeight: barHeight,
            actionTextWidth: actionWidth,
            leftPadding: panelGap * 1.5
        )
        return layout.actionRect
    }

    private var candidateBarMessage: String? {
        availabilityMessage?.isEmpty == false ? availabilityMessage : switchHintMessage
    }

    private var candidateBarContentWidth: CGFloat { max(0, bounds.width - 44) }

    private static func fixedModeIsEnglish(_ value: String?) -> Bool? {
        switch value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "ascii", "english", "en": return true
        case "chinese", "zh", "cn": return false
        default: return nil
        }
    }

    private func candidateBarItemMetrics() -> KeyTaoIOSBarGeometry {
        let gap = (!candidatePanelExpanded && !keyRectsCategorized)
            ? (activeRowVerticalGap ?? keyboardVerticalGap())
            : keyboardVerticalGap()
        let iy = (!candidatePanelExpanded && !keyRectsCategorized) ? keyInset.height : 0
        return KeyTaoIOSKeyboardSizing.barGeometry(
            barHeight: config.candidateBarHeightDp,
            verticalGap: gap,
            keyInsetY: iy
        )
    }

    private var dismissKeyboardChipRect: CGRect {
        let frame = dismissKeyboardButton.frame
        let bar = candidateBarItemMetrics()
        return CGRect(
            x: frame.minX + 4,
            y: bar.itemTop,
            width: max(0, frame.width - 8),
            height: bar.itemHeight
        )
    }

    private var showsFunctionPage: Bool { candidatePanelExpanded && functionPanelActive }

    private var expandedPanelRect: CGRect {
        let top = config.candidateBarHeightDp
        return CGRect(x: 0, y: top, width: bounds.width, height: max(0, keyboardBottom() - top))
    }

    private var displayedBarPreedit: String {
        guard !state.isPackageSwitcher, !isEmojiSearching, voiceDisplayPhase == .idle else {
            return ""
        }
        return state.candidatePanel.preedit ?? state.preedit
    }

    private var hasInlineBarPreedit: Bool {
        !displayedBarPreedit.isEmpty
    }

    private func twoLineCandidateBarLayout() -> KeyTaoCandidateBarTwoLineLayout {
        let baseLabel = theme.mobile.candidateBar.labelFontSize ?? 14
        let baseComment: CGFloat
        if let size = theme.mobile.candidateBar.commentFontSize, size.isFinite, size > 0 {
            baseComment = size
        } else {
            baseComment = 12
        }
        return KeyTaoCandidateBarTwoLineLayout.compute(
            barHeight: config.candidateBarHeightDp,
            fontScale: config.candidateFontScale * theme.mobile.candidateBar.fontScale,
            baseCandidateSize: 18,
            baseLabelSize: baseLabel,
            baseCommentSize: baseComment
        )
    }

    private func candidateBarContent() -> KeyTaoCandidateBarContent {
        let message = candidateBarMessage
        if candidateMenu != nil { return .candidateMenu }
        if voiceDisplayPhase != .idle { return .voiceInput }
        // The page draws its own tabs in the bar; a message would lie on top of them.
        if !state.isPackageSwitcher && usesFullHeightSymbolKeyboard() { return .fullHeightSymbolKeyboard }
        if message != nil { return .statusMessage }
        if functionPanelActive { return .functionPanel }
        if isEmojiSearching { return .unifiedSearch }
        if !state.candidatePanel.candidates.isEmpty || !displayedBarPreedit.isEmpty { return .candidates }
        if backspacePreviewText?.isEmpty == false { return .backspaceHint }
        if !candidatePanelExpanded, !hasActiveComposition, !visibleClipboardSuggestions.isEmpty {
            return .clipboardSuggestion
        }
        if memoryReminderStep != nil, !candidatePanelExpanded, !hasActiveComposition, !hasValidPostCommitCloudBar {
            return .memoryReminder
        }
        return .toolbar
    }

    private func candidateMenuLayout() -> [CandidateMenuActionRect] {
        guard let menu = candidateMenu else { return [] }
        let gap = max(4, panelGap)
        let leftPadding = panelGap * 1.5
        let bar = candidateBarItemMetrics()
        let top = bar.itemTop
        let height = bar.itemHeight
        let buttons = menu.actions
        let buttonWidth: CGFloat
        if buttons == ["forget_habit"] {
            let minLabelW = max(56, ceil(textWidth("忘记", size: candidateLabelSize())) + 24)
            buttonWidth = min(minLabelW, max(0, (candidateBarContentWidth - 2 * leftPadding) * 0.45))
        } else {
            buttonWidth = min(48, max(0, (candidateBarContentWidth - 2 * leftPadding) / CGFloat(buttons.count + 2)))
        }
        let maxCodeWidth = candidateBarContentWidth - 2 * leftPadding - CGFloat(buttons.count) * buttonWidth - gap / 2
        let codeWidth = max(0, min(maxCodeWidth, ceil(textWidth(menu.label, size: candidateLabelSize())) + 14))
        let codeRight = leftPadding + codeWidth + gap / 2
        let codeRect = CGRect(
            x: leftPadding,
            y: top,
            width: codeWidth,
            height: height
        )
        var actions = [CandidateMenuActionRect(action: "close", rect: codeRect)]
        for (index, action) in buttons.enumerated() {
            let left = codeRight + CGFloat(index) * buttonWidth
            actions.append(
                CandidateMenuActionRect(
                    action: action,
                    rect: CGRect(
                        x: left + gap / 2,
                        y: top,
                        width: max(0, buttonWidth - gap / 2),
                        height: height
                    )
                )
            )
        }
        return actions
    }

    private func backspacePreviewLayout() -> (preview: CGRect, dismiss: CGRect?)? {
        guard backspacePreviewText?.isEmpty == false else { return nil }
        let gap = max(KeyTaoIMEInteractionTuning.backspacePreviewMinimumHorizontalInset, panelGap)
        let bar = candidateBarItemMetrics()
        let verticalInset = bar.itemTop
        let height = bar.itemHeight
        if !backspacePreviewPendingSelection {
            let dismissWidth: CGFloat = 40
            let dismissX = max(gap, candidateBarContentWidth - gap - dismissWidth)
            let previewWidth = max(0, dismissX - panelGap - gap)
            return (
                preview: CGRect(x: gap, y: verticalInset, width: previewWidth, height: height),
                dismiss: CGRect(x: dismissX, y: verticalInset, width: max(0, candidateBarContentWidth - gap - dismissX), height: height)
            )
        }
        return (
            preview: CGRect(x: gap, y: verticalInset, width: max(0, candidateBarContentWidth - gap * 2), height: height),
            dismiss: nil
        )
    }

    private func statusMessageDismissLayout() -> CGRect? {
        guard availabilityMessage?.isEmpty != false, switchHintMessage?.isEmpty == false else {
            return nil
        }
        let bar = candidateBarItemMetrics()
        let leftPadding = panelGap * 1.5
        let dismissHeight = bar.itemHeight
        let dismissWidth = min(40, max(0, candidateBarContentWidth - leftPadding * 2))
        let dismissX = max(leftPadding, candidateBarContentWidth - leftPadding - dismissWidth)
        return CGRect(x: dismissX, y: bar.itemTop, width: dismissWidth, height: dismissHeight)
    }

    private func makeAccessibilityElements() -> [Any] {
        var elements: [Any] = dismissKeyboardButton.isHidden ? [] : [dismissKeyboardButton]
        if let menu = candidateMenu {
            elements.append(contentsOf: candidateMenuActionRects.map { button in
                let element = KeyTaoActivatingAccessibilityElement(accessibilityContainer: self)
                element.accessibilityFrameInContainerSpace = button.rect
                element.accessibilityTraits = .button
                element.accessibilityLabel = button.action == "close"
                    ? "\(menu.text)，关闭候选操作" : candidateMenuActionLabel(button.action)
                element.activation = { [weak self] in
                    self?.activateCandidateMenuAction(button.action)
                    return self != nil
                }
                return element
            })
            return elements
        }
        if voiceDisplayPhase != .idle {
            let bar = voiceBarRect()
            let close = voiceCloseRect()
            let closeElement = KeyTaoActivatingAccessibilityElement(accessibilityContainer: self)
            closeElement.accessibilityFrameInContainerSpace = close
            closeElement.accessibilityTraits = .button
            closeElement.accessibilityIdentifier = "keytao-voice-cancel"
            closeElement.accessibilityLabel = "取消语音输入"
            closeElement.activation = { [weak self] in
                guard let self else { return false }
                self.delegate?.keyboardViewDidRequestVoiceCancel(self)
                return true
            }
            elements.append(closeElement)

            let bodyRect = CGRect(x: bar.minX, y: bar.minY, width: max(0, close.minX - bar.minX), height: bar.height)
            if voiceDisplayPhase == .listening {
                let statusElement = KeyTaoActivatingAccessibilityElement(accessibilityContainer: self)
                statusElement.accessibilityFrameInContainerSpace = bodyRect
                statusElement.accessibilityTraits = .button
                statusElement.accessibilityIdentifier = "keytao-voice-finish"
                statusElement.accessibilityLabel = "正在语音输入，点按结束"
                statusElement.activation = { [weak self] in
                    guard let self else { return false }
                    self.delegate?.keyboardViewDidRequestVoiceFinish(self)
                    return true
                }
                elements.append(statusElement)
            } else {
                let statusElement = UIAccessibilityElement(accessibilityContainer: self)
                statusElement.accessibilityFrameInContainerSpace = bodyRect
                statusElement.accessibilityTraits = .staticText
                statusElement.accessibilityIdentifier = "keytao-voice-converting"
                statusElement.accessibilityLabel = "正在识别语音"
                elements.append(statusElement)
            }
        }
        if candidateBarContent() == .memoryReminder, let step = memoryReminderStep, let actionRect = memoryReminderActionRect {
            let textFrame = CGRect(x: 0, y: 0, width: max(0, actionRect.minX), height: config.candidateBarHeightDp)
            if textFrame.width > 0 {
                let textElement = UIAccessibilityElement(accessibilityContainer: self)
                textElement.accessibilityFrameInContainerSpace = textFrame
                textElement.accessibilityTraits = .staticText
                textElement.accessibilityIdentifier = "keytao-memory-reminder-text"
                textElement.accessibilityLabel = KeyTaoMemoryReminder.message(forStep: step)
                elements.append(textElement)
            }
            let actionElement = KeyTaoActivatingAccessibilityElement(accessibilityContainer: self)
            actionElement.accessibilityFrameInContainerSpace = actionRect
            actionElement.accessibilityTraits = .button
            actionElement.accessibilityIdentifier = "keytao-memory-reminder-login"
            actionElement.accessibilityLabel = KeyTaoMemoryReminder.actionLabel
            actionElement.activation = { [weak self] in
                guard let self else { return false }
                self.delegate?.keyboardViewDidTapMemoryReminderLogin(self)
                return true
            }
            elements.append(actionElement)
        }
        let viewport = CGRect(x: 0, y: keyboardScrollViewportTop, width: bounds.width, height: keyboardScrollViewportHeight)
        let keywordSnapshot: KeyTaoIOSKeywordStore.Snapshot? = (keyRectsCategorized || isEmojiSearching)
            ? KeyTaoIOSKeywordStore.shared.snapshot()
            : nil
        if !candidatePanelExpanded {
            for (keyIndex, key) in keyRects.enumerated() {
                let visibleRect: CGRect
                switch key.role {
                case .tabItem:
                    visibleRect = key.rect.intersection(browseTabViewport)
                case .browseCell:
                    visibleRect = key.rect.intersection(viewport)
                case .searchResult:
                    visibleRect = key.rect.intersection(searchResultViewport)
                default:
                    visibleRect = key.sticky || !keyRectsCategorized ? key.rect : key.rect.intersection(viewport)
                }
                guard !visibleRect.isEmpty else { continue }
                if let stack = key.spec.stack, !stack.isEmpty {
                    let layout = stackLayout(key)
                    let offset = layout.offset(stackOffsets[keyIndex] ?? 0)
                    for (index, item) in stack.enumerated() {
                        let frame = layout.rect(for: index, viewport: key.rect, offset: offset).intersection(visibleRect)
                        guard !frame.isEmpty else { continue }
                        let element = KeyTaoActivatingAccessibilityElement(accessibilityContainer: self)
                        element.accessibilityFrameInContainerSpace = frame
                        element.accessibilityTraits = [.button, .keyboardKey]
                        element.accessibilityLabel = stackLabelForMode(item)
                        element.activation = { [weak self] in
                            guard let self else { return false }
                            self.performPressFeedback()
                            self.activateStackItem(item)
                            return true
                        }
                        element.accessibilityCustomActions = [-1, 1].compactMap { direction in
                            let next = layout.offset(offset + CGFloat(direction) * key.rect.height)
                            guard next != offset else { return nil }
                            return UIAccessibilityCustomAction(name: direction > 0 ? "后面的符号" : "前面的符号") { [weak self] _ in
                                guard let self else { return false }
                                self.stackOffsets[keyIndex] = next
                                self.accessibilityElementsDirty = true
                                self.layoutKeyGlass()
                                self.setNeedsDisplay(key.rect)
                                UIAccessibility.post(notification: .layoutChanged, argument: nil)
                                return true
                            }
                        }
                        elements.append(element)
                    }
                    continue
                }
                if actionForMode(key.spec).type == KeyTaoCommandType.handwriting {
                    if keyIndex == handwritingPadKeyIndex {
                        // Put the download button before the enclosing pad element so VoiceOver
                        // explore-by-touch hits the button directly instead of the pad background.
                        if let padView = handwritingPadView,
                           let buttonLocal = padView.visibleDownloadButtonFrame(),
                           let buttonLabel = handwritingDownloadState.buttonAccessibilityLabel(modelInfo: handwritingModelInfo) {
                            let btnElement = KeyTaoActivatingAccessibilityElement(accessibilityContainer: self)
                            btnElement.accessibilityFrameInContainerSpace = convert(buttonLocal, from: padView)
                            btnElement.accessibilityTraits = .button
                            btnElement.accessibilityIdentifier = "keytao-handwriting-download-button"
                            btnElement.accessibilityLabel = buttonLabel
                            btnElement.activation = { [weak self] in
                                guard let self else { return false }
                                self.delegate?.keyboardViewDidTapHandwritingDownloadButton(self)
                                return true
                            }
                            elements.append(btnElement)
                        }
                        if let padView = handwritingPadView,
                           let toggleLocal = padView.visibleToggleButtonFrame() {
                            let toggleElement = KeyTaoActivatingAccessibilityElement(accessibilityContainer: self)
                            toggleElement.accessibilityFrameInContainerSpace = convert(toggleLocal, from: padView)
                            toggleElement.accessibilityTraits = .button
                            toggleElement.accessibilityIdentifier = "keytao-handwriting-tall-toggle"
                            toggleElement.accessibilityLabel = padView.toggleButtonAccessibilityLabel
                            toggleElement.activation = { [weak self] in
                                guard let self,
                                      let pv = self.handwritingPadView,
                                      pv.isToggleButtonInteractive,
                                      !self.hasAnyActiveTouch else { return false }
                                self.delegate?.keyboardViewDidTapHandwritingTallToggle(self)
                                return true
                            }
                            elements.append(toggleElement)
                        }
                        let padElement = UIAccessibilityElement(accessibilityContainer: self)
                        padElement.accessibilityFrameInContainerSpace = insetKey(visibleRect)
                        padElement.accessibilityTraits = .none
                        padElement.accessibilityIdentifier = "keytao-handwriting-pad"
                        padElement.accessibilityLabel = key.spec.accessibilityLabel ?? KeyTaoIOSHandwritingModel<KeyTaoKeyCommand>.padAccessibilityLabel
                        elements.append(padElement)
                    }
                    continue
                }
                let element = KeyTaoActivatingAccessibilityElement(accessibilityContainer: self)
                element.accessibilityFrameInContainerSpace = visibleRect
                var traits: UIAccessibilityTraits = isUnsupportedEditKey(key.spec)
                    ? [.button, .keyboardKey, .notEnabled]
                    : [.button, .keyboardKey]
                if key.role == .tabItem || key.role == .browseSegment || key.role == .tabAction {
                    traits = .button
                }
                if isActiveKey(key.spec) { traits.insert(.selected) }
                element.accessibilityTraits = traits
                element.accessibilityIdentifier = keyAccessibilityIdentifier(key.spec)
                if key.role == .browseCell || key.role == .searchResult {
                    let ch = (key.spec.value?.isEmpty == false ? key.spec.value! : key.spec.label)
                    let isEmoji = key.role == .searchResult ? key.isEmojiResult : isEmojiLayer
                    let primaryKeyword = keywordSnapshot.flatMap {
                        (isEmoji ? $0.baseEmojiIndex : $0.baseSymbolIndex).firstKeyword(for: ch)
                    }
                    element.accessibilityLabel = primaryKeyword ?? ch
                } else {
                    element.accessibilityLabel = keyAccessibilityLabel(key.spec)
                }
                if actionForMode(key.spec).type == KeyTaoCommandType.mode,
                   Self.fixedModeIsEnglish(actionForMode(key.spec).value) == nil {
                    element.accessibilityHint = isEnglishMode ? "点按切换到中文" : "点按切换到英文"
                }
                var customActions: [UIAccessibilityCustomAction] = []
                if voiceDisplayPhase == .idle && isVoiceInputOffered(key.spec) {
                    customActions.append(
                        UIAccessibilityCustomAction(name: "语音输入") { [weak self] _ in
                            guard let self else { return false }
                            return self.delegate?.keyboardViewDidRequestVoiceInput(self) ?? false
                        }
                    )
                }
                if key.role == .key && horizontalSwipeEnabled(key.spec) && !isUnsupportedEditKey(key.spec) {
                    customActions.append(contentsOf: fourWayFlickAccessibilityActions(for: key))
                }
                if !customActions.isEmpty {
                    element.accessibilityCustomActions = customActions
                }
                element.activation = { [weak self] in
                    guard let self, !self.isUnsupportedEditKey(key.spec) else {
                        return false
                    }
                    if self.voiceDisplayPhase == .listening && self.isSpaceKey(key.spec) {
                        self.delegate?.keyboardViewDidRequestVoiceFinish(self)
                        return true
                    }
                    if self.voiceDisplayPhase != .idle {
                        self.delegate?.keyboardViewDidUserInteract(self)
                    }
                    self.activateAccessibilityKey(key)
                    return true
                }
                elements.append(element)
            }
        }
        for group in expandedChoiceGroups {
            guard !group.title.isEmpty, let frame = group.clippedTitleRect else { continue }
            let element = UIAccessibilityElement(accessibilityContainer: self)
            element.accessibilityFrameInContainerSpace = frame
            element.accessibilityTraits = .staticText
            element.accessibilityLabel = group.title
            elements.append(element)
        }
        if candidateBarContent() == .candidates, !displayedBarPreedit.isEmpty, !inlinePreeditRect.isEmpty {
            let preeditElement = UIAccessibilityElement(accessibilityContainer: self)
            preeditElement.accessibilityFrameInContainerSpace = inlinePreeditRect
            preeditElement.accessibilityTraits = .staticText
            preeditElement.accessibilityIdentifier = "keytao-preedit"
            preeditElement.accessibilityLabel = displayedBarPreedit
            elements.append(preeditElement)
        }
        for candidate in candidateRects {
            let element = KeyTaoActivatingAccessibilityElement(accessibilityContainer: self)
            if hasInlineBarPreedit, candidate.rect.minY < config.candidateBarHeightDp {
                let visualFrame = (candidate.drawingRect ?? candidate.rect).intersection(inlineCandidateViewport)
                element.accessibilityFrameInContainerSpace = visualFrame.isEmpty ? candidate.rect : visualFrame
            } else {
                element.accessibilityFrameInContainerSpace = candidate.rect
            }
            // A candidate the runtime cannot select is still worth reading out,
            // but announcing it as a button would promise an action that the
            // controller is about to refuse.
            element.accessibilityTraits = isSelectable(candidate) ? .button : .staticText
            if candidate.selected {
                element.accessibilityTraits.insert(.selected)
            }
            if candidate.isRimeToggle {
                element.accessibilityValue = candidate.selected ? "开" : "关"
            }
            element.accessibilityIdentifier = "keytao-candidate-\(candidate.identifierIndex)"
            element.accessibilityLabel = candidate.accessibilityLabel ?? [candidate.label, candidate.comment]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: "，")
            if candidate.command == nil, candidate.global, !functionPanelActive,
               !hostTraits.isSensitive, !hostTraits.bypassesRime {
                element.accessibilityCustomActions = [UIAccessibilityCustomAction(name: "词条操作") { [weak self] _ in
                    self?.presentCandidateMenu(candidate)
                    return self?.candidateMenu != nil
                }]
            }
            element.activation = { [weak self] in
                guard let self, self.isSelectable(candidate) else {
                    return false
                }
                if let command = candidate.command {
                    self.dispatchKeyCommand(command)
                    if candidate.clipboardKey != nil, self.config.clipboardReturnAfterPaste {
                        self.closeCandidatePanel()
                        self.invalidateLayoutAndDisplay()
                    }
                } else {
                    self.closeCandidatePanelIfNeeded(afterCandidateSelection: candidate.global)
                    self.performSelectionFeedback()
                    self.delegate?.keyboardView(
                        self,
                        didSelectCandidate: candidate.selectIndex,
                        global: candidate.global
                    )
                }
                return true
            }
            elements.append(element)
        }
        for (index, delete) in clipboardDeleteRects.enumerated() {
            let element = KeyTaoActivatingAccessibilityElement(accessibilityContainer: self)
            element.accessibilityFrameInContainerSpace = delete.rect
            element.accessibilityTraits = .button
            element.accessibilityIdentifier = "keytao-clipboard-\(delete.togglesPin ? "pin" : "delete")-\(index)"
            element.accessibilityLabel = delete.togglesPin
                ? "\(delete.pinned ? "取消置顶" : "置顶")：\(delete.key)"
                : "删除剪贴板项目：\(delete.key)"
            element.activation = { [weak self] in
                if delete.togglesPin {
                    self?.toggleClipboardPin(delete.key)
                } else {
                    self?.deleteClipboardEntry(delete.key, media: delete.isMedia)
                }
                return self != nil
            }
            elements.append(element)
        }
        if functionPanelActive, functionPanelMode == .clipboard,
           !clipboardFullAccess, clipboardPanelItems().isEmpty {
            let element = UIAccessibilityElement(accessibilityContainer: self)
            element.accessibilityTraits = .staticText
            element.accessibilityLabel = expandedPanelEmptyMessage()
            element.accessibilityFrameInContainerSpace = CGRect(
                x: 0, y: config.candidateBarHeightDp, width: bounds.width,
                height: max(0, keyboardBottom() - config.candidateBarHeightDp)
            )
            elements.append(element)
        }
        if candidateBarContent() == .unifiedSearch {
            if isSearchComposing {
                for cand in searchCandidateRects {
                    let element = KeyTaoActivatingAccessibilityElement(accessibilityContainer: self)
                    element.accessibilityFrameInContainerSpace = cand.rect
                    element.accessibilityTraits = isSelectable(cand) ? .button : .staticText
                    if cand.selected { element.accessibilityTraits.insert(.selected) }
                    element.accessibilityLabel = cand.label
                    element.activation = { [weak self] in
                        guard let self, self.isSelectable(cand) else { return false }
                        self.performSelectionFeedback()
                        self.delegate?.keyboardView(self, didSelectCandidate: cand.selectIndex, global: cand.global)
                        return true
                    }
                    elements.append(element)
                }
            } else if !searchFieldRect.isEmpty {
                let field = UIAccessibilityElement(accessibilityContainer: self)
                field.accessibilityFrameInContainerSpace = searchFieldRect
                field.accessibilityTraits = .searchField
                field.accessibilityLabel = "搜索表情和符号"
                field.accessibilityValue = searchSession?.query ?? ""
                field.accessibilityIdentifier = "keytao-search-field"
                elements.append(field)
                if let clearRect = searchClearRect {
                    let clear = KeyTaoActivatingAccessibilityElement(accessibilityContainer: self)
                    clear.accessibilityFrameInContainerSpace = clearRect
                    clear.accessibilityTraits = .button
                    clear.accessibilityLabel = "清除搜索"
                    clear.accessibilityIdentifier = "keytao-search-clear"
                    clear.activation = { [weak self] in
                        guard let self else { return false }
                        self.searchSession?.query = ""
                        self.searchResultScrollX = 0
                        self.refreshSearchResults()
                        self.invalidateLayoutAndDisplay()
                        return true
                    }
                    elements.append(clear)
                }
            }
        }
        for toolbar in toolbarRects {
            let frame: CGRect
            if toolbar.suggestionItem != nil {
                guard let clipped = keyTaoClipRectToViewport(toolbar.rect, viewport: clipboardSuggestionViewport) else {
                    continue
                }
                frame = clipped
            } else {
                frame = toolbar.rect
            }
            let element = KeyTaoActivatingAccessibilityElement(accessibilityContainer: self)
            element.accessibilityFrameInContainerSpace = frame
            element.accessibilityTraits = .button
            if toolbar.action.selected { element.accessibilityTraits.insert(.selected) }
            element.accessibilityIdentifier = commandAccessibilityIdentifier(toolbar.action.command, prefix: "keytao-toolbar")
            element.accessibilityLabel = toolbar.action.accessibilityLabel ?? toolbar.action.label
            element.accessibilityHint = toolbar.action.accessibilityHint
            element.activation = { [weak self] in
                self?.handleToolbarCommand(toolbar.action.command)
                return self != nil
            }
            elements.append(element)
        }
        if !candidateAiBar.isHidden && !candidateAiBar.accessibilityElementsHidden {
            elements.append(contentsOf: candidateAiBar.accessibleChildren())
        }
        return elements
    }

    private func activateAccessibilityKey(_ key: KeyRect) {
        guard let command = resolveCommand(key.spec, deltaY: 0) else { return }
        performPressFeedback(slot: soundSlot(for: command))
        dispatchKeyCommand(command)
        clearOneShotShift(after: command)
    }

    private func fourWayFlickAccessibilityActions(for key: KeyRect) -> [UIAccessibilityCustomAction] {
        let threshold = max(1, config.swipeThresholdDp)
        let directions: [(KeyTaoSwipeDirection, Bool, CGFloat, CGFloat)] = [
            (.left, key.spec.swipeLeft != nil, -threshold, 0),
            (.up, key.spec.swipeUp != nil, 0, -threshold),
            (.right, key.spec.swipeRight != nil, threshold, 0),
            (.down, key.spec.swipeDown != nil, 0, threshold),
        ]
        return directions.compactMap { direction, hasCommand, dx, dy in
            guard hasCommand,
                  let command = resolveCommand(key.spec, deltaX: dx, deltaY: dy) else {
                return nil
            }
            let name = slotPreviewText(for: direction, key: key.spec) ?? command.value ?? ""
            guard !name.isEmpty else { return nil }
            return UIAccessibilityCustomAction(name: name) { [weak self] _ in
                guard let self, !self.isUnsupportedEditKey(key.spec) else { return false }
                if self.voiceDisplayPhase != .idle {
                    self.delegate?.keyboardViewDidUserInteract(self)
                }
                return self.activateAccessibilityFlick(key, deltaX: dx, deltaY: dy)
            }
        }
    }

    private func activateAccessibilityFlick(_ key: KeyRect, deltaX: CGFloat, deltaY: CGFloat) -> Bool {
        guard let command = resolveCommand(key.spec, deltaX: deltaX, deltaY: deltaY) else {
            return false
        }
        if isConfirmationCommand(command) {
            performMediumFeedback(playSound: false)
        } else {
            performPressFeedback(slot: soundSlot(for: command))
        }
        dispatchKeyCommand(command)
        clearOneShotShift(after: command)
        return true
    }

    private func drawBackground(in dirtyRect: CGRect) {
        guard keyGlassBackdrop?.isHidden != false,
              !bounds.isEmpty, let context = UIGraphicsGetCurrentContext() else { return }
        let borderWidth = theme.mobile.keyboard.key.borderWidth
        let inset = borderWidth / 2
        let hasBackdrop = candidateBackdrop?.isHidden == false
        if !layoutPresentation.isCompact,
           keyboardBackgroundImage == nil,
           (candidatePanelExpanded || keyboardBackgroundGradient == nil),
           (candidatePanelExpanded || theme.mobile.keyboard.backgroundTexture == nil) {
            if !hasBackdrop || !showsFunctionPage {
                context.saveGState()
                if hasBackdrop { context.clip(to: expandedPanelRect) }
                theme.mobile.keyboard.background.uiColor.setFill()
                context.fill(dirtyRect)
                context.restoreGState()
            }
            return
        }
        let path = layoutPresentation.isCompact
            ? UIBezierPath(roundedRect: bounds.insetBy(dx: inset, dy: inset), cornerRadius: theme.mobile.keyboard.key.cornerRadius)
            : UIBezierPath(rect: bounds)
        context.saveGState()
        if hasBackdrop { context.clip(to: expandedPanelRect) }
        if let image = keyboardBackgroundImage {
            path.addClip()
            let scale = max(bounds.width / image.size.width, bounds.height / image.size.height)
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            let rect = CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
            image.draw(in: rect, blendMode: .normal, alpha: CGFloat(theme.mobile.keyboard.background.alpha) / 255)
        } else if !candidatePanelExpanded, let gradient = keyboardBackgroundGradient {
            if layoutPresentation.isCompact {
                path.addClip()
            } else {
                context.clip(to: dirtyRect)
            }
            let angle = theme.mobile.keyboard.backgroundGradientAngle ?? 180
            if !Self.bypassDrawCachesForTesting,
               handwritingPadKeyIndex == nil,
               handwritingTallExtraHeight <= 0,
               let stops = theme.mobile.keyboard.backgroundGradient,
               bounds.width > 0, bounds.height > 0 {
                let scale = currentDrawingScale(in: context)
                let key = BackgroundGradientCacheKey(
                    width: bounds.width,
                    height: bounds.height,
                    angle: angle,
                    stops: stops,
                    scale: scale
                )
                let img: CGImage?
                if backgroundGradientCacheKey == key, let existing = backgroundGradientImage {
                    img = existing
                } else {
                    let isOpaqueGrad = stops.allSatisfy { $0.alpha == 255 }
                    let rendered = Self.renderUIKitCGImage(size: bounds.size, opaque: isOpaqueGrad, scale: scale) { rctx in
                        let refRect = CGRect(origin: .zero, size: self.bounds.size)
                        let (s, e) = self.gradientEndpoints(angle: angle, rect: refRect)
                        rctx.drawLinearGradient(gradient, start: s, end: e, options: [])
                    }
                    backgroundGradientCacheKey = key
                    backgroundGradientImage = rendered
                    img = rendered
                }
                if let img {
                    context.interpolationQuality = .none
                    Self.drawFlippedCGImage(img, in: bounds, context: context)
                } else {
                    let (start, end) = gradientEndpoints(angle: angle, rect: bounds)
                    context.drawLinearGradient(gradient, start: start, end: end, options: [])
                }
            } else {
                let (start, end) = gradientEndpoints(angle: angle, rect: bounds)
                context.drawLinearGradient(gradient, start: start, end: end, options: [])
            }
        } else if !hasBackdrop || !showsFunctionPage {
            theme.mobile.keyboard.background.uiColor.setFill()
            path.fill()
        }
        if !candidatePanelExpanded, theme.mobile.keyboard.backgroundTexture != nil {
            let drawScale = currentDrawingScale(in: context)
            if keyboardTextureScale != drawScale { refreshKeyboardTexture(scale: drawScale) }
            if let texture = keyboardTexture {
                context.interpolationQuality = .none
                texture.setFill()
                if layoutPresentation.isCompact {
                    path.fill()
                } else {
                    context.fill(dirtyRect)
                }
            }
        }
        context.restoreGState()
        guard layoutPresentation.isCompact else { return }
        theme.mobile.keyboard.floating.borderColor.uiColor.setStroke()
        path.lineWidth = borderWidth
        path.stroke()
    }

    private func gradientEndpoints(angle: CGFloat, rect: CGRect) -> (start: CGPoint, end: CGPoint) {
        let radians = angle * .pi / 180
        let dx = sin(radians)
        let dy = -cos(radians)
        let length = (rect.width * abs(dx) + rect.height * abs(dy)) / 2
        return (
            CGPoint(x: rect.midX - dx * length, y: rect.midY - dy * length),
            CGPoint(x: rect.midX + dx * length, y: rect.midY + dy * length)
        )
    }

    private var candidateBarDrawingBounds: CGRect {
        // Toolbar chips share the key shadow and may paint below the nominal bar.
        var shadow: CGFloat = 0
        for layer in keyShadowLayers(style: theme.mobile.keyboard.key, pressAmount: 0, highlight: true) {
            shadow = max(shadow, max(0, layer.offsetY) + 2 * layer.blur)
        }
        return CGRect(x: 0, y: 0, width: bounds.width, height: config.candidateBarHeightDp + shadow)
    }

    private func drawCandidateBar(in dirtyRect: CGRect) {
        guard !replacesToolbarWithCloudBar else { return }
        let barHeight = config.candidateBarHeightDp
        let content = candidateBarContent()
        if candidateBackdrop?.isHidden != false && keyGlassBackdrop?.isHidden != false {
            let background = content == .toolbar || content == .functionPanel || content == .clipboardSuggestion || content == .voiceInput || content == .memoryReminder
                ? theme.mobile.keyboard.toolbar.background : theme.mobile.candidateBar.background
            if background.alpha > 0 {
                background.uiColor.setFill()
                UIRectFillUsingBlendMode(CGRect(x: 0, y: 0, width: bounds.width, height: barHeight).intersection(dirtyRect), .normal)
            }
        }
        if !dismissKeyboardButton.isHidden {
            let dismissBounds = dismissKeyboardChipRect.insetBy(dx: -keyDrawingPadding.width, dy: -keyDrawingPadding.height)
            if dismissBounds.intersects(dirtyRect) {
                drawToolbarSurface(dismissKeyboardChipRect, pressed: false, active: true, selected: false)
            }
        }
        let leftPadding = panelGap * 1.5
        let message = candidateBarMessage
        switch content {
        case .candidateMenu:
            if let candidateMenu {
                drawCandidateMenu(candidateMenu)
            }
            return
        case .voiceInput:
            drawVoiceInputBar()
            return
        case .statusMessage:
            let textRight = max(leftPadding, (statusMessageDismissRect?.minX ?? (candidateBarContentWidth - leftPadding)) - (statusMessageDismissRect != nil ? panelGap : 0))
            drawTruncatedText(
                message ?? "请先在 KeyTao App 安装键道方案",
                in: CGRect(x: leftPadding, y: 0, width: max(0, textRight - leftPadding), height: barHeight),
                color: statusMessageColor(),
                size: preeditSize,
                alignment: .left
            )
            if let dismissRect = statusMessageDismissRect {
                drawBannerBackButton(dismissRect, pressed: statusMessageDismissPressed)
            }
            return
        case .functionPanel:
            drawFunctionPanelBar()
            return
        case .unifiedSearch:
            drawUnifiedSearchBar()
            return
        case .fullHeightSymbolKeyboard:
            return
        case .candidates:
            let aiBadgeReserve: CGFloat = aiPanelLoading ? 28 : 0
            let twoLine = hasInlineBarPreedit ? twoLineCandidateBarLayout() : nil
            if twoLine != nil, !inlinePreeditRect.isEmpty {
                drawInlineBarPreedit(in: inlinePreeditRect)
            }
            if !inlineCandidateRects.isEmpty, let context = UIGraphicsGetCurrentContext() {
                context.saveGState()
                let clipY = twoLine?.candidateTop ?? inlineCandidateViewport.minY
                let clipHeight = twoLine?.candidateHeight ?? inlineCandidateViewport.height
                let clipRect = CGRect(
                    x: inlineCandidateViewport.minX,
                    y: clipY,
                    width: max(0, inlineCandidateViewport.width - aiBadgeReserve),
                    height: max(0, clipHeight)
                )
                UIBezierPath(rect: clipRect).addClip()
                let items = candidateDrawItems(inlineOnly: true)
                let stacked = items.contains { belowComment($0) != nil }
                let separator = theme.mobile.candidateBar.separatorColor?.uiColor
                var layoutById: [Int: CandidateRect] = [:]
                layoutById.reserveCapacity(inlineCandidateRects.count)
                for layout in inlineCandidateRects {
                    layoutById[layout.identifierIndex] = layout
                }
                var plainEnd: CGFloat?
                for candidate in items {
                    guard let layout = layoutById[candidate.identifierIndex] else {
                        continue
                    }
                    let pressed = pressedCandidate?.pageIndex == candidate.identifierIndex &&
                        inlineCandidateTouchActive && !candidateDragging && !candidateLongPressConsumed
                    let option = layout.drawingRect ?? layout.rect
                    // A line in the middle of the gap, but not beside a candidate that is filled.
                    let plain = !candidate.selected && !pressed
                    if let separator, plain, let end = plainEnd {
                        let sepRect = CGRect(x: (end + option.minX) / 2 - 0.5, y: option.midY - min(22, max(8, option.height - 6)) / 2, width: 1, height: min(22, max(8, option.height - 6)))
                        if sepRect.intersects(dirtyRect) {
                            separator.setFill()
                            UIRectFillUsingBlendMode(sepRect, .normal)
                        }
                    }
                    plainEnd = plain ? option.maxX : nil
                    if option.insetBy(dx: -keyDrawingPadding.width, dy: -keyDrawingPadding.height).intersects(dirtyRect) {
                        drawCandidateOption(candidate, rect: option, pressed: pressed, stacked: stacked)
                    }
                }
                context.restoreGState()
            }
            if aiPanelLoading {
                let badgeSize = min(18, max(12, config.candidateBarHeightDp - 10))
                let badgeRight = inlineCandidateViewport.isEmpty
                    ? candidateBarContentWidth - leftPadding
                    : inlineCandidateViewport.maxX
                let badgeLeft = inlineCandidateViewport.isEmpty ? leftPadding : inlineCandidateViewport.minX
                let badgeRect = CGRect(
                    x: max(badgeLeft, badgeRight - 14 - badgeSize / 2),
                    y: (config.candidateBarHeightDp - badgeSize) / 2,
                    width: badgeSize,
                    height: badgeSize
                )
                drawAiSparkle(in: badgeRect, color: aiSparkleAccentColor(), loadingPhase: aiSparklePhase())
            }
            for button in toolbarRects {
                let context = UIGraphicsGetCurrentContext()
                context?.saveGState()
                context?.clip(to: button.rect)
                drawToolbarChip(button)
                context?.restoreGState()
            }
            if let expand = candidateExpandRect {
                drawExpandButton(expand)
            }
            return
        case .backspaceHint:
            drawBackspaceDeletionPreview()
            return
        case .clipboardSuggestion:
            drawClipboardSuggestionBar()
            return
        case .memoryReminder:
            drawMemoryReminderStrip()
            return
        case .toolbar:
            break
        }

        if let context = UIGraphicsGetCurrentContext() {
            let vp = toolbarViewportRect()
            if vp.insetBy(dx: -keyDrawingPadding.width, dy: -keyDrawingPadding.height).intersects(dirtyRect) {
                context.saveGState()
                UIBezierPath(rect: vp).addClip()
                for toolbar in toolbarRects {
                    let tb = (toolbar.drawingRect ?? toolbar.rect).insetBy(dx: -keyDrawingPadding.width, dy: -keyDrawingPadding.height)
                    guard tb.intersects(dirtyRect) else { continue }
                    drawToolbarChip(toolbar)
                }
                context.restoreGState()
            }
        }
        let lRect = logoRect()
        if !isEmojiSearching, lRect.intersects(dirtyRect) { drawLogo(in: lRect) }
    }

    private func drawInlineBarPreedit(in rect: CGRect) {
        let preedit = displayedBarPreedit
        guard !preedit.isEmpty, !rect.isEmpty, let context = UIGraphicsGetCurrentContext() else { return }
        let layout = twoLineCandidateBarLayout()
        let weight: KeyTaoThemeFontWeight = theme.font.weight == .regular ? .regular : .medium
        let baseFont = themedFont(size: layout.preeditFontSize, weight: weight)
        let placed = KeyTaoIOSTextMetrics.placement(for: baseFont, boxHeight: rect.height)
        let font = placed.font
        let barBg = effectiveCandidateBarBackgroundRgba()
        let preeditBgColor = theme.mobile.candidateBar.preeditBackground
        let hasBackgroundPill = preeditBgColor.alpha > 0
        let pillPadX: CGFloat = hasBackgroundPill ? min(5, max(2, rect.height * 0.25)) : 0
        let textLeadInset: CGFloat = hasBackgroundPill ? pillPadX : min(2, candidatePaddingX() * 0.25)
        let availableTextWidth = max(0, rect.width - textLeadInset - pillPadX)
        let visible = keyTaoFitPreedit(
            preedit,
            cursor: state.cursor,
            maxWidth: availableTextWidth,
            measure: { KeyTaoIOSTextMetrics.measureWidth($0, font: font) }
        )
        guard !visible.text.isEmpty else { return }

        let textWidth = KeyTaoIOSTextMetrics.measureWidth(visible.text, font: font)
        let effectiveBg = hasBackgroundPill
            ? KeyTaoColorMath.compositeOver(preeditBgColor.rgba, background: barBg)
            : barBg
        let fgColor = KeyTaoColorMath.readableForeground(
            preferred: theme.mobile.candidateBar.preeditForeground.rgba,
            over: effectiveBg,
            fallbacks: [
                theme.mobile.candidateBar.foreground.rgba,
                theme.mobile.candidateBar.commentColor.rgba,
                theme.mobile.keyboard.toolbar.foreground.rgba,
            ],
            minRatio: 4.5
        ).uiColor

        context.saveGState()
        UIBezierPath(rect: rect).addClip()
        if hasBackgroundPill {
            let pillWidth = min(rect.width, ceil(textWidth) + pillPadX * 2)
            let pillRect = CGRect(x: rect.minX, y: rect.minY, width: pillWidth, height: rect.height)
            preeditBgColor.uiColor.setFill()
            UIBezierPath(roundedRect: pillRect, cornerRadius: min(4, rect.height / 2)).fill()
        }
        let textX = rect.minX + textLeadInset
        let textRect = CGRect(x: textX, y: rect.minY, width: max(0, rect.maxX - textX), height: rect.height)
        KeyTaoIOSTextMetrics.drawTextAtBaseline(
            visible.text,
            rect: textRect,
            baselineY: rect.minY + placed.baselineOffsetFromTop,
            color: fgColor,
            font: font,
            alignment: .left
        )
        if let caretOffset = visible.caretScalarOffset {
            let prefix = String(visible.text.unicodeScalars.prefix(caretOffset))
            let caretX = min(
                rect.maxX - 1,
                textX + KeyTaoIOSTextMetrics.measureWidth(prefix, font: font)
            )
            let caretHeight = min(rect.height - 1, max(6, placed.metrics.inkHeight * 0.90))
            let caretRect = CGRect(
                x: caretX,
                y: rect.midY - caretHeight / 2,
                width: max(1, pixel),
                height: caretHeight
            )
            fgColor.withAlphaComponent(0.85).setFill()
            UIBezierPath(roundedRect: caretRect, cornerRadius: 0.5).fill()
        }
        context.restoreGState()
    }

    func voiceBarRect() -> CGRect {
        CGRect(x: 0, y: 0, width: bounds.width, height: config.candidateBarHeightDp)
    }

    func voiceCloseRect() -> CGRect {
        let bar = voiceBarRect()
        let metrics = candidateBarItemMetrics()
        let buttonWidth = min(48, bar.width)
        let right = max(bar.minX + buttonWidth, bar.maxX - panelGap * 1.5)
        return CGRect(
            x: right - buttonWidth,
            y: metrics.itemTop,
            width: buttonWidth,
            height: metrics.itemHeight
        )
    }

    private func voiceBarAccentColor() -> UIColor {
        let isDark = theme.ui.effectiveColorScheme == "dark"
        let backdrop = isDark
            ? KeyTaoRgba(red: 28, green: 30, blue: 38, alpha: 255)
            : KeyTaoRgba(red: 245, green: 247, blue: 250, alpha: 255)
        let kbBg = KeyTaoColorMath.compositeOver(theme.mobile.keyboard.background.rgba, background: backdrop)
        let barBg = KeyTaoColorMath.compositeOver(theme.mobile.keyboard.toolbar.background.rgba, background: kbBg)
        let style = theme.mobile.candidateBar
        let candidates: [KeyTaoThemeColor?] = [
            theme.ui.accentColor,
            style.selectedBorderColor.alpha >= 120 ? style.selectedBorderColor : nil,
            style.selectedLabelColor.alpha >= 120 ? style.selectedLabelColor : nil,
            style.selectedBackground.alpha >= 120 ? style.selectedBackground : nil,
            theme.mobile.keyboard.toolbar.foreground,
        ]
        for candidate in candidates.compactMap({ $0 }) {
            let solid = candidate.rgba.withAlpha(255)
            if KeyTaoColorMath.contrastRatio(solid, barBg) >= 2.6 {
                return solid.uiColor
            }
        }
        return theme.mobile.keyboard.toolbar.foreground.rgba.withAlpha(255).uiColor
    }

    private func drawVoiceInputBar() {
        let close = voiceCloseRect()
        if voiceClosePressed {
            drawToolbarSurface(close, pressed: true, active: false, selected: false)
        }
        drawCloseXIcon(
            in: close,
            color: theme.mobile.keyboard.toolbar.foreground.uiColor,
            size: min(18, close.width, close.height)
        )
    }

    private func drawVoiceHintIcon(in keyRect: CGRect, style: KeyTaoImeTheme.KeyStyle) {
        let scale = min(max(style.hintFontScale, 0.8), 1.35)
        let size = min(13 * scale, keyRect.height * 0.34)
        let rightInset = min(10.5, max(6, keyRect.width * 0.14))
        let iconRect = CGRect(
            x: keyRect.maxX - rightInset - size / 2,
            y: keyRect.midY - size / 2,
            width: size,
            height: size
        )
        drawIcon(
            KeyTaoTablerIcons.microphone,
            in: iconRect,
            color: style.hintForeground.uiColor,
            size: size,
            fallback: ""
        )
    }

    private func candidateMenuActionLabel(_ action: String) -> String {
        switch action {
        case "pin_candidate": return "置顶候选词"
        case "hide_candidate": return "隐藏候选词"
        case "edit_code_order": return "编辑词条"
        case "insert_code_word": return "插入词条"
        case "delete": return "删除用户词"
        case "forget_habit": return "忘记"
        default: return "关闭候选操作"
        }
    }

    private func drawCandidateMenu(_ menu: CandidateMenuState) {
        guard let codeRect = candidateMenuActionRects.first(where: { $0.action == "close" })?.rect else {
            return
        }
        drawToolbarSurface(codeRect, pressed: false, active: false, selected: false)
        drawTruncatedText(
            menu.label,
            in: codeRect.insetBy(dx: 7, dy: 0),
            color: theme.mobile.candidateBar.foreground.uiColor,
            size: candidateLabelSize(),
            alignment: .left
        )
        for button in candidateMenuActionRects.dropFirst() {
            let pressed = pressedCandidateMenuAction?.action == button.action
            drawToolbarSurface(button.rect, pressed: pressed, active: false, selected: false)
            if button.action == "forget_habit" {
                drawText(
                    "忘记",
                    in: button.rect,
                    color: pressed ? theme.mobile.candidateBar.selectedForeground.uiColor : theme.mobile.candidateBar.foreground.uiColor,
                    size: candidateLabelSize(),
                    weight: .regular,
                    alignment: .center
                )
                continue
            }
            let (glyph, fallback): (String, String)
            switch button.action {
            case "pin_candidate": (glyph, fallback) = ("\u{ec9c}", "↑")
            case "hide_candidate": (glyph, fallback) = ("\u{ecf0}", "⊘")
            case "delete": (glyph, fallback) = ("\u{eb41}", "⌫")
            case "edit_code_order": (glyph, fallback) = ("\u{eb04}", "✎")
            case "insert_code_word": (glyph, fallback) = ("\u{eed0}", "+")
            default: continue
            }
            drawIcon(
                glyph,
                in: button.rect,
                color: pressed ? theme.mobile.candidateBar.selectedForeground.uiColor : theme.mobile.candidateBar.foreground.uiColor,
                size: min(20, button.rect.width, button.rect.height),
                fallback: fallback
            )
        }
    }

    private func drawBackspaceDeletionPreview() {
        guard let deleted = backspacePreviewText, !deleted.isEmpty, let rect = backspacePreviewRect else {
            return
        }
        drawSurfaceShadow(rect, pressed: backspacePreviewPressed)
        (backspacePreviewPressed ? theme.mobile.candidateBar.selectedBackground.uiColor : keyBackgroundColor()).setFill()
        UIBezierPath(roundedRect: rect, cornerRadius: candidateCornerRadius()).fill()
        let text = fittedBackspacePreviewText(
            deleted,
            availableWidth: max(
                0,
                rect.width - KeyTaoIMEInteractionTuning.backspacePreviewTextHorizontalPadding * 2
            )
        )
        drawText(
            text,
            in: rect,
            color: backspacePreviewPressed ? theme.mobile.candidateBar.selectedForeground.uiColor : theme.mobile.candidateBar.foreground.uiColor,
            size: candidateLabelSize(),
            weight: theme.font.weight,
            alignment: .center
        )
        if let dismissRect = backspacePreviewDismissRect {
            drawBannerBackButton(dismissRect, pressed: backspacePreviewDismissPressed)
        }
    }

    private func drawBannerBackButton(_ rect: CGRect, pressed: Bool) {
        drawToolbarSurface(rect, pressed: pressed, active: false, selected: false)
        let color = toolbarForegroundColor(pressed: pressed, active: false, selected: false)
        drawToolbarIcon(.back, in: rect, color: color)
    }

    private func fittedBackspacePreviewText(_ deleted: String, availableWidth: CGFloat) -> String {
        let graphemes = Array(deleted)
        let prefix = backspacePreviewPendingSelection
            ? "将删除 \(graphemes.count) 字："
            : "已删除 \(graphemes.count) 字："
        let suffix = backspacePreviewPendingSelection ? " · 抬手删除" : " · 点按恢复"
        var tailCount = min(graphemes.count, KeyTaoIMEInteractionTuning.backspacePreviewMaxTailGraphemes)
        while tailCount >= 0 {
            let tail = String(graphemes.suffix(tailCount))
            let text = "\(prefix)\(tailCount < graphemes.count ? "…" : "")\(tail)\(suffix)"
            if textWidth(text, size: candidateLabelSize()) <= availableWidth {
                return text
            }
            tailCount -= 1
        }
        return textWidth("…", size: candidateLabelSize()) <= availableWidth ? "…" : ""
    }

    private var isSearchComposing: Bool {
        guard isEmojiSearching, !isSearchEnglish else { return false }
        let preedit = state.candidatePanel.preedit ?? state.preedit
        return !preedit.isEmpty || !state.candidatePanel.candidates.isEmpty
    }

    private func effectiveSearchQuery() -> String {
        let base = searchSession?.query ?? ""
        guard isSearchComposing else { return base }
        if let selected = state.candidatePanel.candidates.first(where: \.selected)?.text ?? state.candidatePanel.candidates.first?.text,
           !selected.isEmpty {
            return base + selected
        }
        return base + (state.candidatePanel.preedit ?? state.preedit)
    }

    private func unifiedSearchRow1Metrics() -> (top: CGFloat, height: CGFloat) {
        let bar = candidateBarItemMetrics()
        let height = max(30, bar.itemHeight)
        let top = max(0, min(bar.itemTop, (config.candidateBarHeightDp - height) / 2))
        return (top, height)
    }

    private func unifiedSearchRow2Top() -> CGFloat {
        let row1 = unifiedSearchRow1Metrics()
        return max(config.candidateBarHeightDp, row1.top + row1.height + keyboardVerticalGap())
    }

    private func unifiedSearchRow1TouchBottom() -> CGFloat {
        let row1 = unifiedSearchRow1Metrics()
        return (row1.top + row1.height + unifiedSearchRow2Top()) / 2
    }

    private func unifiedSearchRow2TouchBottom() -> CGFloat {
        let row2Bottom = unifiedSearchRow2Top() + Self.searchResultRowHeight
        return (row2Bottom + keyboardTop()) / 2
    }

    private func searchClearTouchRect() -> CGRect? {
        guard let clear = searchClearRect else { return nil }
        return CGRect(
            x: clear.minX,
            y: 0,
            width: max(clear.width, searchFieldRect.maxX - clear.minX),
            height: unifiedSearchRow1TouchBottom()
        )
    }

    private func nearestSearchCandidate(at point: CGPoint) -> CandidateRect? {
        searchCandidateRects.min { lhs, rhs in
            let dxL = max(lhs.rect.minX - point.x, max(0, point.x - lhs.rect.maxX))
            let dxR = max(rhs.rect.minX - point.x, max(0, point.x - rhs.rect.maxX))
            return dxL < dxR
        }
    }

    private func unifiedSearchBarLayout() -> [ToolbarRect] {
        guard bounds.width > 0 else { return [] }
        let outerInset = keyboardOuterInset()
        let row1 = unifiedSearchRow1Metrics()
        let a = row1.height
        let y = row1.top
        let row1TouchBottom = unifiedSearchRow1TouchBottom()
        let backRect = CGRect(x: outerInset, y: y, width: a, height: a)
        let langAction = ToolbarAction(
            label: isSearchEnglish ? "英" : "中",
            command: .panel("searchToggleLanguage"),
            icon: isSearchEnglish ? .languageLatin : .languageChinese,
            id: "language",
            accessibilityLabel: isSearchEnglish ? "英文" : "中文",
            accessibilityHint: isSearchEnglish ? "点按切换到中文" : "点按切换到英文"
        )
        let langW = min(toolbarChipWidth(langAction), max(a, bounds.width * 0.18))
        let langRect = CGRect(x: bounds.width - outerInset - langW, y: y, width: langW, height: a)
        let fieldX = backRect.maxX + 4
        let fieldW = max(0, langRect.minX - 6 - fieldX)
        searchFieldRect = CGRect(x: fieldX, y: y, width: fieldW, height: a)

        let query = searchSession?.query ?? ""
        if isSearchComposing {
            searchClearRect = nil
            layoutSearchCandidates()
        } else {
            searchCandidateRects = []
            searchCandidateContentWidth = 0
            if !query.isEmpty, fieldW > 56 {
                let clearW = min(32, max(26, a - 6))
                searchClearRect = CGRect(x: searchFieldRect.maxX - clearW - 2, y: y, width: clearW, height: a)
            } else {
                searchClearRect = nil
            }
        }
        let backHitMaxX = (backRect.maxX + searchFieldRect.minX) / 2
        let langHitMinX = (searchFieldRect.maxX + langRect.minX) / 2
        return [
            ToolbarRect(
                action: ToolbarAction(label: "返回", command: .panel("emojiSearchCancel"), icon: .back, accessibilityLabel: "返回"),
                rect: CGRect(x: 0, y: 0, width: backHitMaxX, height: row1TouchBottom),
                drawingRect: backRect
            ),
            ToolbarRect(
                action: langAction,
                rect: CGRect(x: langHitMinX, y: 0, width: max(0, bounds.width - langHitMinX), height: row1TouchBottom),
                drawingRect: langRect
            ),
        ]
    }

    private func layoutSearchCandidates() {
        let field = searchFieldRect
        guard !field.isEmpty else {
            searchCandidateRects = []
            searchCandidateContentWidth = 0
            return
        }
        let query = searchSession?.query ?? ""
        let preedit = state.candidatePanel.preedit ?? state.preedit
        let prefixText = query + preedit
        let prefixW = prefixText.isEmpty ? 0 : ceil(textWidth(prefixText, size: 13)) + 8
        let candidates = state.candidatePanel.candidates
        let gap: CGFloat = 2
        var totalW = prefixW
        var widths: [CGFloat] = []
        for (idx, cand) in candidates.enumerated() {
            let font = themedFont(size: 18, weight: cand.selected || idx == 0 ? .semiBold : theme.font.weight)
            let w = ceil((cand.text as NSString).size(withAttributes: [.font: font]).width) + 24
            widths.append(w)
            totalW += w + (idx > 0 ? gap : 0)
        }
        searchCandidateContentWidth = totalW
        let maxScroll = max(0, totalW - field.width)
        searchCandidateScrollX = max(0, min(maxScroll, searchCandidateScrollX))

        var x = field.minX - searchCandidateScrollX + prefixW
        var rects: [CandidateRect] = []
        let hasExplicitSelection = candidates.contains(where: \.selected)
        let row1TouchBottom = unifiedSearchRow1TouchBottom()
        for (idx, cand) in candidates.enumerated() {
            let w = widths[idx]
            let drawRect = CGRect(x: x, y: field.minY, width: w, height: field.height)
            let visibleX = drawRect.intersection(field)
            if !visibleX.isNull, visibleX.width > 0 {
                let hitRect = CGRect(x: visibleX.minX, y: 0, width: visibleX.width, height: row1TouchBottom)
                rects.append(CandidateRect(
                    identifierIndex: cand.index,
                    selectIndex: idx,
                    rect: hitRect,
                    global: false,
                    command: nil,
                    drawingRect: drawRect,
                    pageIndex: cand.index,
                    label: cand.text,
                    comment: nil,
                    selected: hasExplicitSelection ? cand.selected : idx == 0
                ))
            }
            x += w + gap
        }
        searchCandidateRects = rects
    }

    private func drawUnifiedSearchBar() {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        let toolbar = theme.mobile.keyboard.toolbar
        let keyStyle = theme.mobile.keyboard.key
        let effectiveKbBg = effectiveKeyboardBackgroundRgba()

        // Back icon button (left) & Language chip button (right)
        for item in toolbarRects {
            let rect = item.drawingRect ?? item.rect
            let pressed = pressedToolbar?.action.command == item.action.command
            if item.action.icon == .back {
                if pressed {
                    toolbar.pressedBackground.uiColor.setFill()
                    UIBezierPath(roundedRect: rect, cornerRadius: min(9, toolbar.buttonCornerRadius)).fill()
                }
                let iconColor = toolbarForegroundColor(pressed: pressed, active: false, selected: false)
                drawChevronBackIcon(in: rect, color: iconColor, size: 20)
            } else {
                drawToolbarSurface(rect, pressed: pressed, active: true, selected: false)
                let color = toolbarForegroundColor(pressed: pressed, active: true, selected: false)
                if let icon = item.action.icon {
                    drawToolbarIcon(icon, in: rect, color: color)
                }
            }
        }

        // Middle field or Chinese composing candidate strip
        guard !searchFieldRect.isEmpty else { return }
        let field = searchFieldRect
        if isSearchComposing {
            context.saveGState()
            UIBezierPath(rect: field).addClip()
            let query = searchSession?.query ?? ""
            let preedit = state.candidatePanel.preedit ?? state.preedit
            let prefixText = query + preedit
            if !prefixText.isEmpty {
                let prefixW = ceil(textWidth(prefixText, size: 13)) + 8
                let prefixRect = CGRect(x: field.minX - searchCandidateScrollX + 2, y: field.minY, width: prefixW - 2, height: field.height)
                drawText(prefixText, in: prefixRect, color: theme.mobile.candidateBar.commentColor.uiColor, size: 13, weight: .regular, alignment: .left)
            }
            let pillBg = resolvedTabSelectedBackground(over: effectiveKbBg)
            let pillFg = KeyTaoColorMath.readableForeground(
                preferred: toolbar.selectedForeground.rgba,
                over: pillBg.effective,
                fallbacks: [theme.mobile.candidateBar.selectedForeground.rgba, toolbar.foreground.rgba, keyStyle.foreground.rgba],
                minRatio: 4.5
            ).uiColor
            let normalFg = KeyTaoColorMath.readableForeground(
                preferred: theme.mobile.candidateBar.foreground.rgba,
                over: effectiveKbBg,
                fallbacks: [toolbar.foreground.rgba, keyStyle.foreground.rgba],
                minRatio: 4.5
            ).uiColor
            for cand in searchCandidateRects {
                let rect = cand.drawingRect ?? cand.rect
                let pressed = pressedSearchCandidate?.selectIndex == cand.selectIndex && !searchCandidateDragging
                if cand.selected || pressed {
                    let fill = pressed ? toolbar.pressedBackground.uiColor : pillBg.fill.uiColor
                    fill.setFill()
                    UIBezierPath(roundedRect: rect, cornerRadius: min(9, rect.height / 2)).fill()
                }
                drawText(
                    cand.label,
                    in: rect.insetBy(dx: 4, dy: 0),
                    color: (cand.selected || pressed) ? pillFg : normalFg,
                    size: 18,
                    weight: cand.selected ? .semiBold : theme.font.weight,
                    alignment: .center
                )
            }
            context.restoreGState()
        } else {
            let fieldRadius: CGFloat = 9
            let fieldPath = UIBezierPath(roundedRect: field, cornerRadius: fieldRadius)
            keyStyle.background.uiColor.setFill()
            fieldPath.fill()
            if keyStyle.borderWidth > 0 {
                keyStyle.borderColor.uiColor.setStroke()
                fieldPath.lineWidth = keyStyle.borderWidth
                fieldPath.stroke()
            }
            let effectiveFieldBg = KeyTaoColorMath.compositeOver(keyStyle.background.rgba, background: effectiveKbBg)
            let mutedColor = KeyTaoColorMath.readableForeground(
                preferred: theme.mobile.candidateBar.commentColor.rgba,
                over: effectiveFieldBg,
                fallbacks: [keyStyle.hintForeground.rgba, keyStyle.foreground.rgba],
                minRatio: 3.0
            ).uiColor
            let textColor = KeyTaoColorMath.readableForeground(
                preferred: keyStyle.foreground.rgba,
                over: effectiveFieldBg,
                fallbacks: [theme.mobile.candidateBar.foreground.rgba],
                minRatio: 4.5
            ).uiColor
            let iconRect = CGRect(x: field.minX + 9, y: field.midY - 8.5, width: 17, height: 17)
            drawMagnifierIcon(in: iconRect, color: mutedColor, lineWidth: 1.7)

            let query = searchSession?.query ?? ""
            let textLeft = iconRect.maxX + 7
            let textRight = (searchClearRect?.minX ?? (field.maxX - 9)) - 4
            let textArea = CGRect(x: textLeft, y: field.minY, width: max(0, textRight - textLeft), height: field.height)
            let caretColor = (theme.ui.accentColor ?? toolbar.activeBorderColor).uiColor
            let caretH: CGFloat = min(17, max(12, field.height - 12))
            let caretY = field.midY - caretH / 2

            context.saveGState()
            UIBezierPath(rect: textArea).addClip()
            if query.isEmpty {
                caretColor.setFill()
                UIBezierPath(roundedRect: CGRect(x: textArea.minX, y: caretY, width: 1.5, height: caretH), cornerRadius: 0.75).fill()
                let placeholderRect = CGRect(x: textArea.minX + 4, y: textArea.minY, width: max(0, textArea.width - 4), height: textArea.height)
                drawTruncatedText("搜索表情和符号", in: placeholderRect, color: mutedColor, size: 15, alignment: .left)
            } else {
                let baseFont = themedFont(size: 15, weight: theme.font.weight)
                let placed = KeyTaoIOSTextMetrics.placement(for: baseFont, boxHeight: textArea.height)
                let font = placed.font
                let measuredWidth = KeyTaoIOSTextMetrics.measureWidth(query, font: font)
                let maxTextW = max(0, textArea.width - 4)
                let drawX = measuredWidth > maxTextW ? textArea.minX - (measuredWidth - maxTextW) : textArea.minX
                let queryRect = CGRect(x: drawX, y: textArea.minY, width: measuredWidth, height: textArea.height)
                KeyTaoIOSTextMetrics.drawTextAtBaseline(
                    query,
                    rect: queryRect,
                    baselineY: textArea.minY + placed.baselineOffsetFromTop,
                    color: textColor,
                    font: font,
                    alignment: .left
                )
                let caretX = min(textArea.maxX - 2, drawX + measuredWidth + 1.5)
                caretColor.setFill()
                UIBezierPath(roundedRect: CGRect(x: caretX, y: caretY, width: 1.5, height: caretH), cornerRadius: 0.75).fill()
            }
            context.restoreGState()

            if let clearRect = searchClearRect {
                if searchClearPressed {
                    toolbar.pressedBackground.uiColor.setFill()
                    UIBezierPath(roundedRect: clearRect.insetBy(dx: 2, dy: 4), cornerRadius: 6).fill()
                }
                drawCloseXIcon(in: clearRect, color: mutedColor, size: 14)
            }
        }
    }

    private func drawChevronBackIcon(in rect: CGRect, color: UIColor, size: CGFloat) {
        drawIcon(KeyTaoTablerIcons.chevronLeft, in: rect, color: color, size: min(size, rect.height - 6), fallback: "‹")
    }

    private func drawMagnifierIcon(in rect: CGRect, color: UIColor, lineWidth: CGFloat = 1.9) {
        drawIcon(KeyTaoTablerIcons.search, in: rect, color: color, size: min(20, max(15, min(rect.width, rect.height))), fallback: "⌕")
    }

    private func drawCloseXIcon(in rect: CGRect, color: UIColor, size: CGFloat) {
        drawIcon(KeyTaoTablerIcons.x, in: rect, color: color, size: min(size + 2, rect.height - 6), fallback: "×")
    }

    private func refreshSearchResults() {
        guard isEmojiSearching else {
            searchEmojiResults = []
            searchSymbolResults = []
            return
        }
        ensureKeywordsLoadedIfNeeded()
        let recEmoji = visibleRecentList(recentEmojis)
        let recSymbol = visibleRecentList(recentSymbols)
        let query = effectiveSearchQuery().trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty {
            searchEmojiResults = recEmoji
            searchSymbolResults = recSymbol
            return
        }
        let indexes = ensureSearchIndexes()
        searchEmojiResults = indexes.emoji.search(query: query, recents: recEmoji)
        searchSymbolResults = indexes.symbol.search(query: query, recents: recSymbol)
    }

    private func appendUnifiedSearchResultKeys(to keys: inout [KeyRect]) {
        searchResultDividerX = nil
        searchResultContentWidth = 0
        guard !candidatePanelExpanded, isEmojiSearching else {
            searchResultViewport = .zero
            return
        }
        let inset = keyboardOuterInset()
        let width = max(1, bounds.width - inset * 2)
        let row2Top = unifiedSearchRow2Top()
        let rowH = Self.searchResultRowHeight
        searchResultViewport = CGRect(x: inset, y: row2Top, width: width, height: rowH)
        let cols = KeyTaoBrowseGridLayout.regularColumns(bodyWidth: width)
        let cellW = width / CGFloat(cols)

        var totalW: CGFloat = 0
        var symbolWidths: [CGFloat] = []
        totalW += CGFloat(searchEmojiResults.count) * cellW
        let hasDivider = !searchEmojiResults.isEmpty && !searchSymbolResults.isEmpty
        if hasDivider { totalW += Self.searchResultDividerWidth }
        for sym in searchSymbolResults {
            let w: CGFloat
            if KeyTaoBrowseGridLayout.isLongEntry(sym) {
                w = max(cellW * 1.5, min(cellW * 2.2, ceil(textWidth(sym, size: 14)) + 16))
            } else {
                w = cellW
            }
            symbolWidths.append(w)
            totalW += w
        }
        searchResultContentWidth = totalW
        let maxScroll = max(0, totalW - width)
        searchResultScrollX = max(0, min(maxScroll, searchResultScrollX))

        var x = inset - searchResultScrollX
        for emoji in searchEmojiResults {
            keys.append(KeyRect(
                spec: KeyTaoKeySpec(label: emoji, value: emoji, action: .panel("searchResultEmoji:\(emoji)")),
                rect: CGRect(x: x, y: row2Top, width: cellW, height: rowH),
                sticky: true,
                role: .searchResult,
                isWideBrowseCell: false,
                isEmojiResult: true
            ))
            x += cellW
        }
        if hasDivider {
            searchResultDividerX = x + 6
            x += Self.searchResultDividerWidth
        }
        for (idx, sym) in searchSymbolResults.enumerated() {
            let w = symbolWidths[idx]
            keys.append(KeyRect(
                spec: KeyTaoKeySpec(label: sym, value: sym, action: .panel("searchResultSymbol:\(sym)")),
                rect: CGRect(x: x, y: row2Top, width: w, height: rowH),
                sticky: true,
                role: .searchResult,
                isWideBrowseCell: KeyTaoBrowseGridLayout.isLongEntry(sym),
                isEmojiResult: false
            ))
            x += w
        }
    }

    private func drawKeyboard(in dirtyRect: CGRect) {
        let activeTouchSnapshot = activeTouches.values
        let slots = pressFxSlots?.hasSlots == true ? pressFxSlots : nil
        let snapshots = pressFxLayer?.hasSnapshotSession == true ? pressFxLayer : nil
        let drawsPressFx = slots != nil || !motionlessPressFx.isEmpty || snapshots != nil
        func draw(_ key: KeyRect, index: Int, fx: KeyTaoIOSPressFrame?, motionless: MotionlessPressFx?) {
            let touchState = activeTouchState(forKeyAt: index, in: activeTouchSnapshot)
            let progress: CGFloat
            if let motionless {
                progress = motionless == .instant && touchState.pressed ? 1 : 0
            } else {
                progress = keyPressProgress(for: index, pressed: touchState.pressed)
            }
            drawKey(key, keyIndex: index, pressProgress: progress, pressedStackIndices: touchState.pressedStackIndices,
                    fx: fx, motionless: motionless != nil)
        }
        func drawKeys(in rect: CGRect, sticky: Bool? = nil, role: KeyTaoKeyVisualRole = .key) {
            guard !rect.isEmpty else { return }
            if !drawsPressFx {
                for (index, key) in keyRects.enumerated() where key.role == role && (sticky == nil || key.sticky == sticky) {
                    guard keyDrawingBounds(key.rect).intersects(rect) else { continue }
                    draw(key, index: index, fx: nil, motionless: nil)
                }
                return
            }
            for (index, key) in keyRects.enumerated() where key.role == role && (sticky == nil || key.sticky == sticky) {
                guard keyDrawingBounds(key.rect).intersects(rect),
                      snapshots?.isKeySuppressed(index) != true else { continue }
                let fx = slots?.state(for: index)
                if fx?.drawOnTop != true { draw(key, index: index, fx: fx, motionless: motionlessPressFx[index]) }
            }
            slots?.forEachSlot { index, fx in
                guard fx.drawOnTop, keyRects.indices.contains(index) else { return }
                let key = keyRects[index]
                guard key.role == role, sticky == nil || key.sticky == sticky,
                      keyDrawingBounds(key.rect).intersects(rect) else { return }
                draw(key, index: index, fx: fx, motionless: nil)
            }
        }
        let context = UIGraphicsGetCurrentContext()
        let panelAnimating = contentTransitionMode == .panel && contentTransitionProgress < 0.999
        let tabBodyAnimating = contentTransitionMode == .tabBody && contentTransitionProgress < 0.999
        if panelAnimating, let context {
            let eased = KeyTaoMotion.easeOut(contentTransitionProgress)
            let alpha = 0.18 + 0.82 * eased
            let translateY = 14 * (1 - eased)
            let scale = 0.978 + 0.022 * eased
            let pivotX = bounds.midX
            let pivotY = keyboardTop()
            context.saveGState()
            context.setAlpha(alpha)
            context.translateBy(x: pivotX, y: pivotY + translateY)
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: -pivotX, y: -pivotY)
        }
        if keyRectsCategorized, let context {
            let viewport = CGRect(x: 0, y: keyboardScrollViewportTop, width: bounds.width, height: keyboardScrollViewportHeight)
            context.saveGState()
            context.clip(to: viewport)
            if tabBodyAnimating {
                let eased = KeyTaoMotion.easeOut(contentTransitionProgress)
                let slideX = 18 * contentTransitionDirection * (1 - eased)
                context.setAlpha(0.25 + 0.75 * eased)
                context.translateBy(x: slideX, y: 0)
            }
            if dirtyRect.intersects(viewport) || tabBodyAnimating {
                drawBrowseBodyChrome(context: context, viewport: viewport)
                drawBrowseCells(in: tabBodyAnimating ? viewport : dirtyRect.intersection(viewport), activeTouches: activeTouchSnapshot)
            }
            context.restoreGState()
            // Footer & top tab bar remain motionless during tab switches
            if dirtyRect.maxY > keyboardScrollViewportBottom - keyDrawingPadding.height {
                drawKeys(in: dirtyRect, sticky: true, role: .key)
                if let seg = browseSegmentRect, seg.insetBy(dx: -keyDrawingPadding.width, dy: -keyDrawingPadding.height).intersects(dirtyRect) {
                    drawBrowseSegment(context: context, activeTouches: activeTouchSnapshot)
                }
            }
            if dirtyRect.minY < keyboardScrollViewportTop + 1 {
                drawCategoryTabBar(context: context, activeTouches: activeTouchSnapshot)
            }
            if dirtyRect.intersects(viewport) {
                drawVerticalScrollIndicator(
                    viewportTop: keyboardScrollViewportTop,
                    viewportBottom: keyboardScrollViewportBottom,
                    contentHeight: keyboardScrollContentHeight,
                    scrollY: keyboardScrollY,
                    surface: .symbolKeyboard
                )
            }
        } else {
            drawKeys(in: dirtyRect, role: .key)
            if isEmojiSearching {
                drawSearchResultStrip(context: context, activeTouches: activeTouchSnapshot)
            }
        }
        if panelAnimating, let context {
            context.restoreGState()
        }
    }

    private func resolvedTabSelectedBackground(over background: KeyTaoRgba) -> (fill: KeyTaoRgba, effective: KeyTaoRgba) {
        let toolbar = theme.mobile.keyboard.toolbar
        let primary = toolbar.selectedBackground.rgba.withAlpha(max(toolbar.selectedBackground.alpha, 218))
        let primaryEff = KeyTaoColorMath.compositeOver(primary, background: background)
        let candidate = theme.mobile.candidateBar.selectedBackground.rgba.withAlpha(max(theme.mobile.candidateBar.selectedBackground.alpha, 218))
        let candidateEff = KeyTaoColorMath.compositeOver(candidate, background: background)
        if KeyTaoColorMath.contrastRatio(primaryEff, background) < 1.18
            && KeyTaoColorMath.contrastRatio(candidateEff, background) > KeyTaoColorMath.contrastRatio(primaryEff, background) {
            return (candidate, candidateEff)
        }
        return (primary, primaryEff)
    }

    private func browseSeparatorColor() -> UIColor {
        if let sep = theme.mobile.candidateBar.separatorColor {
            return sep.uiColor
        }
        return theme.mobile.keyboard.key.borderColor.uiColor.withAlphaComponent(0.45)
    }

    private func drawBrowseBodyChrome(context: CGContext, viewport: CGRect) {
        guard let grid = browseGridLayout, grid.recentLabelRect != nil else { return }
        let bodyX = keyboardOuterInset()
        let bodyTop = keyboardScrollViewportTop
        let scrollY = keyboardVisualScrollY()
        if let labelRect = grid.recentLabelRect {
            let shifted = labelRect.offsetBy(dx: bodyX, dy: bodyTop - scrollY)
            if shifted.intersects(viewport) {
                let textRect = CGRect(x: shifted.minX + 4, y: shifted.minY + 2, width: max(0, shifted.width - 8), height: max(0, shifted.height - 2))
                let mutedColor = KeyTaoColorMath.readableForeground(
                    preferred: theme.mobile.candidateBar.commentColor.rgba,
                    over: effectiveKeyboardBackgroundRgba(),
                    fallbacks: [theme.mobile.keyboard.toolbar.foreground.rgba, theme.mobile.keyboard.key.foreground.rgba],
                    minRatio: 3.0
                ).uiColor
                drawText("最近", in: textRect, color: mutedColor, size: 12, weight: .regular, alignment: .left)
            }
        }
        if let dividerY = grid.dividerY {
            let y = bodyTop + dividerY - scrollY
            if y >= viewport.minY - 2 && y <= viewport.maxY + 2 {
                context.saveGState()
                browseSeparatorColor().setFill()
                let inset = bodyX + 4
                UIRectFillUsingBlendMode(CGRect(x: inset, y: y, width: max(0, bounds.width - inset * 2), height: max(0.5, pixel)), .normal)
                context.restoreGState()
            }
        }
    }

    private func drawBrowseCells(in rect: CGRect, activeTouches: [ActiveTouch]) {
        guard !rect.isEmpty else { return }
        let keyStyle = theme.mobile.keyboard.key
        let effectiveKbBg = effectiveKeyboardBackgroundRgba()
        let textColor = KeyTaoColorMath.readableForeground(
            preferred: keyStyle.foreground.rgba,
            over: effectiveKbBg,
            fallbacks: [theme.mobile.keyboard.toolbar.foreground.rgba],
            minRatio: 4.5
        ).uiColor
        let pressedFill = keyStyle.pressedBackground.uiColor
        let pressedColor = KeyTaoColorMath.readableForeground(
            preferred: keyStyle.pressedForeground.rgba,
            over: KeyTaoColorMath.compositeOver(keyStyle.pressedBackground.rgba, background: effectiveKbBg),
            fallbacks: [keyStyle.foreground.rgba],
            minRatio: 4.5
        ).uiColor

        for (index, item) in keyRects.enumerated() where item.role == .browseCell {
            guard item.rect.intersects(rect) else { continue }
            let pressed = activeTouchState(forKeyAt: index, in: activeTouches).pressed
            if pressed {
                pressedFill.setFill()
                UIBezierPath(roundedRect: item.rect.insetBy(dx: 1, dy: 1), cornerRadius: 8).fill()
            }
            let text = displayLabel(item.spec)
            let color = pressed ? pressedColor : textColor
            if item.isWideBrowseCell {
                drawTruncatedText(text, in: item.rect.insetBy(dx: 4, dy: 0), color: color, size: 14, alignment: .center)
            } else {
                let cellRect = item.rect.insetBy(dx: 2, dy: 0)
                let size: CGFloat = isEmojiLayer ? 26 : 21
                let font = fittedFont(for: text, size: size, maxWidth: max(8, cellRect.width), weight: .regular)
                drawText(
                    text,
                    in: cellRect,
                    color: color,
                    font: font,
                    alignment: .center
                )
            }
        }
    }

    private func drawBrowseSegment(context: CGContext, activeTouches: [ActiveTouch]) {
        guard let trackRect = browseSegmentRect else { return }
        let segments = keyRects.enumerated().filter { $0.element.role == .browseSegment }
        guard !segments.isEmpty else { return }
        let toolbar = theme.mobile.keyboard.toolbar
        let keyStyle = theme.mobile.keyboard.key
        let effectiveKbBg = effectiveKeyboardBackgroundRgba()
        let isDark = theme.ui.effectiveColorScheme == "dark"

        let selectedFillRgba = isDark ? toolbar.selectedBackground.rgba : keyStyle.background.rgba
        let buttonTrackCandidate = toolbar.buttonBackground.alpha >= 60
            ? toolbar.buttonBackground.rgba
            : keyStyle.background.rgba.withAlpha(max(90, Int((Double(keyStyle.background.alpha) * 0.45).rounded())))
        let buttonTrackEff = KeyTaoColorMath.compositeOver(buttonTrackCandidate, background: effectiveKbBg)
        let selectedEffOverButton = KeyTaoColorMath.compositeOver(selectedFillRgba, background: buttonTrackEff)
        let activeTrackCandidate = toolbar.activeBackground.rgba
        let activeTrackEff = KeyTaoColorMath.compositeOver(activeTrackCandidate, background: effectiveKbBg)
        let selectedEffOverActive = KeyTaoColorMath.compositeOver(selectedFillRgba, background: activeTrackEff)
        let trackColor: KeyTaoRgba
        if !isDark
            && KeyTaoColorMath.contrastRatio(selectedEffOverButton, buttonTrackEff) < 1.08
            && KeyTaoColorMath.contrastRatio(selectedEffOverActive, activeTrackEff)
                > KeyTaoColorMath.contrastRatio(selectedEffOverButton, buttonTrackEff) {
            trackColor = activeTrackCandidate
        } else {
            trackColor = buttonTrackCandidate
        }
        trackColor.uiColor.setFill()
        let trackRadius = min(9, toolbar.buttonCornerRadius, trackRect.height / 2)
        UIBezierPath(roundedRect: trackRect, cornerRadius: trackRadius).fill()

        let effectiveTrackBg = KeyTaoColorMath.compositeOver(trackColor, background: effectiveKbBg)
        let effectiveSelBg = KeyTaoColorMath.compositeOver(selectedFillRgba, background: effectiveTrackBg)
        let selectedFg = KeyTaoColorMath.readableForeground(
            preferred: (isDark ? toolbar.selectedForeground : keyStyle.foreground).rgba,
            over: effectiveSelBg,
            fallbacks: [keyStyle.foreground.rgba, toolbar.foreground.rgba],
            minRatio: 4.5
        ).uiColor
        let mutedFg = KeyTaoColorMath.readableForeground(
            preferred: theme.mobile.candidateBar.commentColor.rgba,
            over: effectiveTrackBg,
            fallbacks: [toolbar.foreground.rgba, keyStyle.foreground.rgba],
            minRatio: 3.5
        ).uiColor

        for (index, item) in segments {
            let selected = isActiveKey(item.spec)
            let pressed = activeTouchState(forKeyAt: index, in: activeTouches).pressed
            let pillRect = item.rect
            let pillRadius = min(7, pillRect.height / 2)
            if selected {
                if !isDark {
                    drawSurfaceShadow(pillRect, pressed: false, cornerRadius: pillRadius)
                }
                selectedFillRgba.uiColor.setFill()
                UIBezierPath(roundedRect: pillRect, cornerRadius: pillRadius).fill()
            } else if pressed {
                toolbar.pressedBackground.uiColor.withAlphaComponent(0.65).setFill()
                UIBezierPath(roundedRect: pillRect, cornerRadius: pillRadius).fill()
            }
            let label = item.spec.label
            drawText(
                label,
                in: pillRect.insetBy(dx: 2, dy: 0),
                color: selected ? selectedFg : mutedFg,
                font: fittedFont(for: label, size: 13, maxWidth: max(8, pillRect.width - 4), weight: selected ? .semiBold : .regular),
                alignment: .center
            )
        }
    }

    private func drawSearchResultStrip(context: CGContext?, activeTouches: [ActiveTouch]) {
        guard let context, !searchResultViewport.isEmpty else { return }
        let viewport = searchResultViewport
        let keyStyle = theme.mobile.keyboard.key
        let effectiveKbBg = effectiveKeyboardBackgroundRgba()

        if searchEmojiResults.isEmpty && searchSymbolResults.isEmpty {
            let liveQuery = effectiveSearchQuery().trimmingCharacters(in: .whitespacesAndNewlines)
            if !liveQuery.isEmpty {
                let mutedColor = KeyTaoColorMath.readableForeground(
                    preferred: theme.mobile.candidateBar.commentColor.rgba,
                    over: effectiveKbBg,
                    fallbacks: [theme.mobile.keyboard.toolbar.foreground.rgba, keyStyle.foreground.rgba],
                    minRatio: 3.0
                ).uiColor
                drawTruncatedText("没有找到", in: viewport, color: mutedColor, size: 14, alignment: .center)
            }
            return
        }

        context.saveGState()
        UIBezierPath(rect: viewport).addClip()
        let textColor = KeyTaoColorMath.readableForeground(
            preferred: keyStyle.foreground.rgba,
            over: effectiveKbBg,
            fallbacks: [theme.mobile.keyboard.toolbar.foreground.rgba],
            minRatio: 4.5
        ).uiColor
        let pressedFill = keyStyle.pressedBackground.uiColor
        let pressedColor = KeyTaoColorMath.readableForeground(
            preferred: keyStyle.pressedForeground.rgba,
            over: KeyTaoColorMath.compositeOver(keyStyle.pressedBackground.rgba, background: effectiveKbBg),
            fallbacks: [keyStyle.foreground.rgba],
            minRatio: 4.5
        ).uiColor

        for (index, item) in keyRects.enumerated() where item.role == .searchResult {
            guard item.rect.intersects(viewport) else { continue }
            let pressed = activeTouchState(forKeyAt: index, in: activeTouches).pressed
            if pressed {
                pressedFill.setFill()
                UIBezierPath(roundedRect: item.rect.insetBy(dx: 1, dy: 2), cornerRadius: 8).fill()
            }
            let text = item.spec.label
            let color = pressed ? pressedColor : textColor
            if item.isWideBrowseCell {
                drawTruncatedText(text, in: item.rect.insetBy(dx: 4, dy: 0), color: color, size: 14, alignment: .center)
            } else {
                let size: CGFloat = item.isEmojiResult ? 26 : 21
                drawText(
                    text,
                    in: item.rect.insetBy(dx: 2, dy: 0),
                    color: color,
                    font: fittedFont(for: text, size: size, maxWidth: max(8, item.rect.width - 4), weight: .regular),
                    alignment: .center
                )
            }
        }
        if let divX = searchResultDividerX, divX >= viewport.minX && divX <= viewport.maxX {
            browseSeparatorColor().setFill()
            UIRectFillUsingBlendMode(CGRect(x: divX, y: viewport.midY - 11, width: max(1, pixel), height: 22), .normal)
        }
        context.restoreGState()
    }

    private func drawCategoryTabBar(context: CGContext, activeTouches: [ActiveTouch]) {
        let tabItems = keyRects.enumerated().filter { $0.element.role == .tabItem }
        let tabActions = keyRects.enumerated().filter { $0.element.role == .tabAction }
        guard !tabItems.isEmpty || !tabActions.isEmpty else { return }

        let toolbar = theme.mobile.keyboard.toolbar
        let keyStyle = theme.mobile.keyboard.key
        let effectiveKbBg = effectiveKeyboardBackgroundRgba()

        let selectedPill = resolvedTabSelectedBackground(over: effectiveKbBg)
        let activeTextColor = KeyTaoColorMath.readableForeground(
            preferred: toolbar.selectedForeground.rgba,
            over: selectedPill.effective,
            fallbacks: [
                theme.mobile.candidateBar.selectedForeground.rgba,
                toolbar.foreground.rgba,
                keyStyle.foreground.rgba,
            ],
            minRatio: 4.5
        ).uiColor
        let inactiveTextColor = KeyTaoColorMath.readableForeground(
            preferred: theme.mobile.candidateBar.commentColor.rgba,
            over: effectiveKbBg,
            fallbacks: [toolbar.foreground.rgba, keyStyle.foreground.rgba],
            minRatio: 3.5
        ).uiColor

        // Clip horizontally-scrolling tabs to the header tabs viewport
        context.saveGState()
        UIBezierPath(rect: browseTabViewport).addClip()
        let tabCorner = min(9, toolbar.buttonCornerRadius, browseTabViewport.height / 2)
        for (index, item) in tabItems {
            guard item.rect.intersects(browseTabViewport) else { continue }
            let active = isActiveKey(item.spec)
            let pressed = activeTouchState(forKeyAt: index, in: activeTouches).pressed
            if active {
                selectedPill.fill.uiColor.setFill()
                UIBezierPath(roundedRect: item.rect, cornerRadius: tabCorner).fill()
            } else if pressed {
                toolbar.pressedBackground.uiColor.setFill()
                UIBezierPath(roundedRect: item.rect, cornerRadius: tabCorner).fill()
            }
            let label = displayLabel(item.spec)
            let weight: KeyTaoThemeFontWeight = active ? .semiBold : .regular
            drawText(
                label,
                in: item.rect.insetBy(dx: 4, dy: 0),
                color: active ? activeTextColor : inactiveTextColor,
                font: fittedFont(for: label, size: 14, maxWidth: max(8, item.rect.width - 8), weight: weight),
                alignment: .center
            )
        }
        context.restoreGState()

        // Draw borderless Back (<) and Search (magnifying glass) header icon buttons
        let iconColor = KeyTaoColorMath.readableForeground(
            preferred: toolbar.foreground.rgba,
            over: effectiveKbBg,
            fallbacks: [keyStyle.foreground.rgba, theme.mobile.candidateBar.foreground.rgba],
            minRatio: 4.5
        ).uiColor
        for (index, item) in tabActions {
            let pressed = activeTouchState(forKeyAt: index, in: activeTouches).pressed
            let rect = item.rect
            if pressed {
                toolbar.pressedBackground.uiColor.setFill()
                UIBezierPath(roundedRect: rect, cornerRadius: min(9, toolbar.buttonCornerRadius, rect.height / 2)).fill()
            }
            let color = pressed ? activeTextColor : iconColor
            let tabCmd = actionForMode(item.spec)
            if tabCmd.type == KeyTaoCommandType.keyboardMode && tabCmd.value == "back" {
                drawChevronBackIcon(in: rect, color: color, size: 20)
            } else {
                drawMagnifierIcon(in: rect.insetBy(dx: rect.width * 0.22, dy: rect.height * 0.22), color: color)
            }
        }
    }

    private func drawExpandedCandidatePanel(in dirtyRect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else {
            return
        }
        let panelRect = expandedPanelRect
        let top = panelRect.minY
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: panelRect)
        if contentTransitionMode == .panel && contentTransitionProgress < 0.999 {
            let eased = KeyTaoMotion.easeOut(contentTransitionProgress)
            let alpha = 0.18 + 0.82 * eased
            let translateY = 14 * (1 - eased)
            let scale = 0.978 + 0.022 * eased
            context.setAlpha(alpha)
            context.translateBy(x: panelRect.midX, y: top + translateY)
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: -panelRect.midX, y: -top)
        }
        if keyGlassBackdrop?.isHidden != false {
            let color = (showsFunctionPage ? theme.mobile.keyboard.pageBackground : theme.mobile.candidateBar.expandedBackground).uiColor
            let showsBackdrop = showsFunctionPage && candidateBackdrop?.isHidden == false
            let hasWallpaper = keyboardBackgroundImage != nil
            let opacity: CGFloat = showsBackdrop ? 0.38 : (showsFunctionPage && hasWallpaper ? 0.66 : 1)
            color.withAlphaComponent(color.cgColor.alpha * opacity).setFill()
            UIBezierPath(rect: panelRect).fill()
        }
        context.setStrokeColor(theme.mobile.keyboard.key.borderColor.uiColor.cgColor)
        context.setLineWidth(max(1, pixel))
        context.move(to: CGPoint(x: 0, y: top))
        context.addLine(to: CGPoint(x: bounds.width, y: top))
        context.strokePath()

        let items = expandedCandidateItems()
        if items.isEmpty {
            let message = expandedPanelEmptyMessage()
            let messageRect = panelRect.insetBy(dx: panelGap * 1.5, dy: 0)
            let messageSize = functionPanelActive && functionPanelMode == .clipboard && !clipboardFullAccess
                ? min(labelSize, labelSize * messageRect.width / max(1, textWidth(message, size: labelSize)))
                : labelSize
            drawTruncatedText(
                message,
                in: messageRect,
                color: theme.mobile.candidateBar.commentColor.uiColor,
                size: messageSize,
                alignment: .center
            )
            return
        }

        let stacked = items.contains { belowComment($0) != nil }
        for group in expandedChoiceGroups {
            if !group.title.isEmpty {
                drawTruncatedText(
                    group.title,
                    in: group.titleRect,
                    color: theme.mobile.candidateBar.commentColor.uiColor,
                    size: panelSecondaryTextSize(),
                    alignment: .left
                )
            }
            if let trackRect = group.trackRect {
                let trackRadius = min(theme.mobile.candidateBar.cornerRadius, 10)
                let trackColor = theme.mobile.candidateBar.foreground.uiColor.withAlphaComponent(theme.mobile.isDark ? 0.14 : 0.08)
                trackColor.setFill()
                UIBezierPath(roundedRect: trackRect, cornerRadius: trackRadius).fill()
            }
        }
        var rectById: [Int: CGRect] = [:]
        rectById.reserveCapacity(expandedCandidateRects.count)
        for layout in expandedCandidateRects {
            rectById[layout.identifierIndex] = layout.drawingRect ?? layout.rect
        }
        for item in items {
            guard let drawingRect = rectById[item.identifierIndex] ?? expandedSectionRects[item.identifierIndex] else {
                continue
            }
            guard drawingRect.insetBy(dx: -keyDrawingPadding.width, dy: -keyDrawingPadding.height).intersects(dirtyRect) else { continue }
            drawCandidateOption(item, rect: drawingRect, stacked: stacked)
        }
        drawVerticalScrollIndicator(
            viewportTop: top,
            viewportBottom: keyboardBottom(),
            contentHeight: expandedCandidateContentHeight,
            scrollY: expandedCandidateScrollY,
            surface: .expandedPanel
        )
    }

    private func drawFunctionPanelBar() {
        for toolbar in toolbarRects {
            drawToolbarChip(toolbar)
        }
        if functionPanelMode != .clipboard || clipboardItems.isEmpty {
            drawText(
                functionPanelTitle(),
                in: CGRect(x: 0, y: 0, width: candidateBarContentWidth, height: config.candidateBarHeightDp),
                color: theme.mobile.candidateBar.commentColor.uiColor,
                size: labelSize,
                weight: theme.font.weight,
                alignment: .center
            )
        }

        if expandedCandidatesLoading || clipboardItemsLoading || rimeOptionsLoading || (isRimeMenuOpen && rimeProgress != nil) {
            let width: CGFloat = 44
            let rect = CGRect(
                x: (candidateBarContentWidth - width) / 2,
                y: config.candidateBarHeightDp - 3,
                width: width,
                height: 2
            )
            readableAccentColor(over: effectiveCandidateBarBackgroundRgba()).setFill()
            UIBezierPath(roundedRect: rect, cornerRadius: 1).fill()
        }
    }

    private func drawExpandButton(_ rect: CGRect) {
        let pressed = candidateExpandPressed
        drawToolbarSurface(rect, pressed: pressed, active: false, selected: false)
        drawIcon(
            candidatePanelExpanded ? "\u{ea62}" : "\u{ea5f}",
            in: rect,
            color: toolbarForegroundColor(pressed: pressed, active: false, selected: false),
            size: fontSize,
            fallback: candidatePanelExpanded ? "⌃" : "⌄"
        )
    }

    private func drawCandidateOption(_ item: CandidateDrawItem, rect: CGRect, pressed: Bool = false, stacked: Bool = false) {
        if functionPanelActive, functionPanelMode == .settings {
            drawSettingsPanelItem(item, rect: rect, pressed: pressed)
            return
        }
        if item.style == .section {
            drawRimeSectionHeader(item, rect: rect)
            return
        }
        if item.style == .empty {
            drawRimeEmptyState(item, rect: rect)
            return
        }
        if item.style == .option {
            drawRimeToggleRow(item, rect: rect, pressed: pressed)
            return
        }
        if item.style == .radioOption, expandedSegmentedChoiceIDs.contains(item.identifierIndex) {
            drawRimeSegmentedChoiceCell(item, rect: rect, pressed: pressed)
            return
        }
        let selected = item.selected || pressed
        let candidateBar = theme.mobile.candidateBar
        let glass = keyGlassGroup?.isHidden == false
        if selected && !glass {
            drawSurfaceShadow(rect, pressed: pressed, cornerRadius: candidateBar.cornerRadius)
        }
        if selected, !glass, let stops = candidateBar.selectedBackgroundGradient, let gradient = keyGradients[stops] {
            fillGradient(gradient, angle: candidateBar.selectedBackgroundGradientAngle, rect: rect,
                         path: UIBezierPath(roundedRect: rect, cornerRadius: candidateBar.cornerRadius))
        } else if !glass || pressed {
            let color = (selected ? candidateBar.selectedBackground : candidateBar.itemBackground).uiColor
            color.withAlphaComponent(color.cgColor.alpha * (glass ? 0.45 : 1)).setFill()
            UIBezierPath(roundedRect: rect, cornerRadius: candidateBar.cornerRadius).fill()
        }
        let borderWidth = selected ? candidateBar.selectedBorderWidth : candidateBar.borderWidth
        if !glass && borderWidth > 0 {
            let outline = rect.insetBy(dx: borderWidth / 2, dy: borderWidth / 2)
            let path = UIBezierPath(roundedRect: outline, cornerRadius: candidateBar.cornerRadius)
            path.lineWidth = borderWidth
            (selected ? candidateBar.selectedBorderColor : candidateBar.borderColor).uiColor.setStroke()
            path.stroke()
        }

        if item.global, item.selected, let color = candidateBar.selectedIndicatorColor, color.alpha > 0 {
            let width = min(3, candidatePaddingX() / 3, rect.width / 3, rect.height / 3)
            if width > 0 {
                let height = min(20, rect.height * 0.55)
                let indicator = CGRect(x: rect.minX + width, y: rect.midY - height / 2, width: width, height: height)
                color.uiColor.setFill()
                UIBezierPath(roundedRect: indicator, cornerRadius: width / 2).fill()
            }
        }

        var displayItem = item
        displayItem.selected = selected
        switch item.style {
        case .schema:
            drawRimeSchemaRow(displayItem, rect: rect)
        case .radioOption:
            drawRimeWrappedChoiceCell(displayItem, rect: rect)
        case .slider:
            drawSettingsSlider(displayItem, rect: rect)
        case .swatches:
            drawSettingsSwatches(displayItem, rect: rect)
        default:
            switch panelColumns(for: functionPanelActive ? functionPanelMode : .rime) {
            case 4:
                drawCandidateGridCell(displayItem, rect: rect)
            case 1:
                if displayItem.style == .media {
                    drawClipboardMediaRow(displayItem, rect: rect)
                } else {
                    drawClipboardCandidateRow(displayItem, rect: rect)
                }
            default:
                drawInlineCandidateOption(displayItem, rect: rect, stacked: stacked)
            }
        }
    }

    private func drawSettingsPanelItem(_ item: CandidateDrawItem, rect: CGRect, pressed: Bool) {
        switch item.style {
        case .section:
            drawSettingsSectionHeader(item, rect: rect)
        case .slider:
            drawSettingsSlider(item, rect: rect)
        case .swatches:
            drawSettingsSwatches(item, rect: rect)
        case .option:
            if isSettingsFooterItem(item) {
                drawSettingsFooterChip(item, rect: rect, pressed: pressed)
            } else if isSettingsSegmentedItem(item) {
                drawSettingsSegmentedControl(item, rect: rect)
            } else {
                drawSettingsToggle(item, rect: rect)
            }
        case .empty:
            drawRimeEmptyState(item, rect: rect)
        case .colorHue:
            drawColorHueStrip(rect)
        case .colorSquare:
            drawColorSquare(rect)
        case .colorPreview:
            drawColorPreviewRow(rect)
        default:
            drawInlineCandidateOption(item, rect: rect)
        }
        if shouldDrawSettingsDivider(after: item) {
            drawSettingsDivider(rect)
        }
    }

    private func drawSettingsSectionHeader(_ item: CandidateDrawItem, rect: CGRect) {
        drawTruncatedText(
            item.label,
            in: rect,
            color: theme.mobile.candidateBar.commentColor.uiColor,
            size: panelSectionTextSize(),
            alignment: .left
        )
    }

    private func settingsChoiceRect(_ item: CandidateDrawItem, in rect: CGRect) -> CGRect {
        let width = isSettingsSegmentedItem(item)
            ? SettingsPanelLayout.segmentWidth * CGFloat(item.swatches.count)
            : SettingsPanelLayout.toggleWidth
        return CGRect(
            x: rect.maxX - width,
            y: rect.midY - SettingsPanelLayout.controlHeight / 2,
            width: width,
            height: SettingsPanelLayout.controlHeight
        )
    }

    private func drawSettingsToggle(_ item: CandidateDrawItem, rect: CGRect) {
        let controlRect = settingsChoiceRect(item, in: rect)
        let toolbar = theme.mobile.keyboard.toolbar
        drawSettingsLabel(item.label, rect: rect, controlLeft: controlRect.minX)
        drawToolbarSurface(controlRect, pressed: false, active: false, selected: item.selected)
        drawTruncatedText(
            item.text,
            in: controlRect,
            color: (item.selected ? toolbar.selectedForeground : toolbar.foreground).uiColor,
            size: panelSecondaryTextSize(),
            alignment: .center
        )
    }

    private func drawSettingsSegmentedControl(_ item: CandidateDrawItem, rect: CGRect) {
        let controlRect = settingsChoiceRect(item, in: rect)
        let toolbar = theme.mobile.keyboard.toolbar
        let radius = min(toolbar.buttonCornerRadius, controlRect.height / 2)
        drawSettingsLabel(item.label, rect: rect, controlLeft: controlRect.minX)
        drawToolbarSurface(controlRect, pressed: false, active: false, selected: false)
        for (index, value) in item.swatches.enumerated() {
            let segmentRect = CGRect(
                x: controlRect.minX + SettingsPanelLayout.segmentWidth * CGFloat(index),
                y: controlRect.minY,
                width: SettingsPanelLayout.segmentWidth,
                height: controlRect.height
            )
            let selected = schemeLabel(value) == item.text
            if selected {
                toolbar.selectedBackground.uiColor.setFill()
                UIBezierPath(roundedRect: segmentRect, cornerRadius: radius).fill()
            }
            drawTruncatedText(
                schemeLabel(value),
                in: segmentRect,
                color: (selected ? toolbar.selectedForeground : toolbar.foreground).uiColor,
                size: panelSecondaryTextSize(),
                alignment: .center
            )
        }
    }

    private func drawSettingsSlider(_ item: CandidateDrawItem, rect: CGRect) {
        guard let minimum = item.minimumValue,
              let maximum = item.maximumValue,
              let value = item.value else { return }
        let trackLeft = rect.minX
        let trackRight = rect.maxX
        let trackY = rect.minY + SettingsPanelLayout.sliderTrackCenterY
        let ratio = max(0, min(1, (value - minimum) / (maximum - minimum)))
        let valueFont = themedFont(size: panelSecondaryTextSize(), weight: theme.font.weight)
        let valueMaxWidth = max(
            0,
            rect.width * (1 - SettingsPanelLayout.labelMaxWidthFraction) - SettingsPanelLayout.controlGap
        )
        let valueText = truncatedText(item.text, font: valueFont, maxWidth: valueMaxWidth)
        let valueWidth = valueText.size(withAttributes: [.font: valueFont]).width
        let labelMaxWidth = max(
            0,
            min(
                rect.width * SettingsPanelLayout.labelMaxWidthFraction,
                rect.width - valueWidth - SettingsPanelLayout.controlGap
            )
        )
        drawSettingsBaselineText(
            item.label,
            x: rect.minX,
            baselineY: rect.minY + SettingsPanelLayout.sliderTextBaseline,
            maxWidth: labelMaxWidth,
            color: theme.mobile.candidateBar.foreground.uiColor,
            size: panelPrimaryTextSize(),
            alignment: .left
        )
        drawSettingsBaselineText(
            valueText,
            x: rect.maxX - valueWidth,
            baselineY: rect.minY + SettingsPanelLayout.sliderTextBaseline,
            maxWidth: valueWidth,
            color: theme.mobile.candidateBar.commentColor.uiColor,
            size: panelSecondaryTextSize(),
            alignment: .right
        )
        let trackRect = CGRect(
            x: trackLeft,
            y: trackY - SettingsPanelLayout.sliderTrackHeight / 2,
            width: trackRight - trackLeft,
            height: SettingsPanelLayout.sliderTrackHeight
        )
        theme.mobile.keyboard.key.borderColor.uiColor.setFill()
        UIBezierPath(roundedRect: trackRect, cornerRadius: SettingsPanelLayout.sliderTrackHeight / 2).fill()
        let sliderAccent = readableAccentColor(over: effectiveExpandedBackgroundRgba())
        let filledRight = trackLeft + (trackRight - trackLeft) * ratio
        if filledRight > trackLeft {
            sliderAccent.setFill()
            UIBezierPath(
                roundedRect: CGRect(
                    x: trackLeft,
                    y: trackRect.minY,
                    width: filledRight - trackLeft,
                    height: trackRect.height
                ),
                cornerRadius: SettingsPanelLayout.sliderTrackHeight / 2
            ).fill()
        }
        let thumbRadius = SettingsPanelLayout.sliderThumbDiameter / 2
        sliderAccent.setFill()
        UIBezierPath(
            ovalIn: CGRect(
                x: filledRight - thumbRadius,
                y: trackY - thumbRadius,
                width: SettingsPanelLayout.sliderThumbDiameter,
                height: SettingsPanelLayout.sliderThumbDiameter
            )
        ).fill()
        let thumbBorder = UIBezierPath(
            ovalIn: CGRect(
                x: filledRight - thumbRadius + SettingsPanelLayout.sliderThumbBorderWidth / 2,
                y: trackY - thumbRadius + SettingsPanelLayout.sliderThumbBorderWidth / 2,
                width: SettingsPanelLayout.sliderThumbDiameter - SettingsPanelLayout.sliderThumbBorderWidth,
                height: SettingsPanelLayout.sliderThumbDiameter - SettingsPanelLayout.sliderThumbBorderWidth
            )
        )
        thumbBorder.lineWidth = SettingsPanelLayout.sliderThumbBorderWidth
        theme.mobile.keyboard.key.borderColor.uiColor.setStroke()
        thumbBorder.stroke()
    }

    private func drawSettingsSwatches(_ item: CandidateDrawItem, rect: CGRect) {
        let radius = SettingsPanelLayout.swatchDiameter / 2
        let startX = settingsSwatchStartX(rect: rect, count: item.swatches.count)
        drawSettingsLabel(item.label, rect: rect, controlLeft: startX)
        let accent = (theme.ui.accentColor ?? theme.mobile.candidateBar.selectedLabelColor).hex
        let accentIsPreset = Self.accentPresets.contains { $0.caseInsensitiveCompare(accent) == .orderedSame }
        for (index, value) in item.swatches.enumerated() {
            let center = CGPoint(
                x: startX + radius
                    + (SettingsPanelLayout.swatchDiameter + SettingsPanelLayout.swatchGap) * CGFloat(index),
                y: rect.midY
            )
            let custom = value == Self.customSwatch
            let color = custom
                ? (accentIsPreset ? nil : KeyTaoThemeColor.from(hex: accent))
                : KeyTaoThemeColor.from(hex: value)
            if let color {
                color.uiColor.setFill()
                UIBezierPath(arcCenter: center, radius: radius, startAngle: 0, endAngle: .pi * 2, clockwise: true).fill()
            } else if custom {
                drawRainbowSwatch(center: center, radius: radius)
            } else {
                continue
            }
            let selected = custom ? !accentIsPreset : value.caseInsensitiveCompare(accent) == .orderedSame
            if selected {
                let ring = UIBezierPath(
                    arcCenter: center,
                    radius: radius - SettingsPanelLayout.swatchRingWidth / 2,
                    startAngle: 0,
                    endAngle: .pi * 2,
                    clockwise: true
                )
                ring.lineWidth = SettingsPanelLayout.swatchRingWidth
                let ringBase = color?.rgba ?? effectiveExpandedBackgroundRgba()
                KeyTaoColorMath.readableForeground(
                    preferred: theme.mobile.candidateBar.selectedLabelColor.rgba,
                    over: ringBase,
                    minRatio: 4.5
                ).uiColor.setStroke()
                ring.stroke()
            }
        }
    }

    /// The 自定义 swatch: a 24-wedge rainbow disc standing in for a conic gradient.
    private func drawRainbowSwatch(center: CGPoint, radius: CGFloat) {
        let segments = SettingsPanelLayout.customSwatchSegments
        let sweep = CGFloat.pi * 2 / CGFloat(segments)
        for segment in 0..<segments {
            let start = sweep * CGFloat(segment)
            let color = KeyTaoColorMath.rgb(hue: CGFloat(segment) * 360 / CGFloat(segments), saturation: 1, value: 1)
            let wedge = UIBezierPath()
            wedge.move(to: center)
            // Overlap by one degree so anti-aliasing does not leave hairlines between wedges.
            wedge.addArc(
                withCenter: center,
                radius: radius,
                startAngle: start,
                endAngle: start + sweep + .pi / 180,
                clockwise: true
            )
            wedge.close()
            uiColor(red: color.red, green: color.green, blue: color.blue).setFill()
            wedge.fill()
        }
    }

    private func drawColorHueStrip(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        let clip = UIBezierPath(roundedRect: rect, cornerRadius: SettingsPanelLayout.pickerCornerRadius)
        context.saveGState()
        clip.addClip()
        let stops = (0...6).map { stop -> CGColor in
            let color = KeyTaoColorMath.rgb(hue: CGFloat(stop) * 60, saturation: 1, value: 1)
            return uiColor(red: color.red, green: color.green, blue: color.blue).cgColor
        }
        if let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: stops as CFArray,
            locations: [0, 1.0 / 6, 2.0 / 6, 3.0 / 6, 4.0 / 6, 5.0 / 6, 1]
        ) {
            context.drawLinearGradient(
                gradient,
                start: CGPoint(x: rect.minX, y: rect.midY),
                end: CGPoint(x: rect.maxX, y: rect.midY),
                options: []
            )
        }
        context.restoreGState()
        let half = SettingsPanelLayout.hueMarkerWidth / 2
        let markerX = rect.minX + rect.width * (colorPickerHSV.hue / 360)
        let marker = CGRect(
            x: min(max(markerX - half, rect.minX), rect.maxX - half * 2),
            y: rect.minY,
            width: SettingsPanelLayout.hueMarkerWidth,
            height: rect.height
        )
        let markerInset = SettingsPanelLayout.colorMarkerBorderWidth / 2
        drawColorMarker(
            fill: UIBezierPath(roundedRect: marker, cornerRadius: half),
            stroke: UIBezierPath(
                roundedRect: marker.insetBy(dx: markerInset, dy: markerInset),
                cornerRadius: half
            )
        )
    }

    private func drawColorSquare(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        let space = CGColorSpaceCreateDeviceRGB()
        context.saveGState()
        UIBezierPath(roundedRect: rect, cornerRadius: SettingsPanelLayout.pickerCornerRadius).addClip()
        let hue = KeyTaoColorMath.rgb(hue: colorPickerHSV.hue, saturation: 1, value: 1)
        if let saturationGradient = CGGradient(
            colorsSpace: space,
            colors: [
                UIColor.white.cgColor,
                uiColor(red: hue.red, green: hue.green, blue: hue.blue).cgColor,
            ] as CFArray,
            locations: [0, 1]
        ) {
            context.drawLinearGradient(
                saturationGradient,
                start: CGPoint(x: rect.minX, y: rect.midY),
                end: CGPoint(x: rect.maxX, y: rect.midY),
                options: []
            )
        }
        if let valueGradient = CGGradient(
            colorsSpace: space,
            colors: [
                UIColor.black.withAlphaComponent(0).cgColor,
                UIColor.black.cgColor,
            ] as CFArray,
            locations: [0, 1]
        ) {
            context.drawLinearGradient(
                valueGradient,
                start: CGPoint(x: rect.midX, y: rect.minY),
                end: CGPoint(x: rect.midX, y: rect.maxY),
                options: []
            )
        }
        context.restoreGState()
        let markerRadius = SettingsPanelLayout.colorMarkerDiameter / 2
        let center = CGPoint(
            x: min(max(rect.minX + rect.width * colorPickerHSV.saturation, rect.minX + markerRadius), rect.maxX - markerRadius),
            y: min(max(rect.minY + rect.height * (1 - colorPickerHSV.value), rect.minY + markerRadius), rect.maxY - markerRadius)
        )
        drawColorMarker(
            fill: UIBezierPath(arcCenter: center, radius: markerRadius, startAngle: 0, endAngle: .pi * 2, clockwise: true),
            stroke: UIBezierPath(
                arcCenter: center,
                radius: markerRadius - SettingsPanelLayout.colorMarkerBorderWidth / 2,
                startAngle: 0,
                endAngle: .pi * 2,
                clockwise: true
            )
        )
    }

    private func drawColorMarker(fill: UIBezierPath, stroke: UIBezierPath) {
        UIColor.white.setFill()
        fill.fill()
        stroke.lineWidth = SettingsPanelLayout.colorMarkerBorderWidth
        UIColor.black.withAlphaComponent(SettingsPanelLayout.colorMarkerBorderAlpha).setStroke()
        stroke.stroke()
    }

    private func drawColorPreviewRow(_ rect: CGRect) {
        let swatch = CGRect(
            x: rect.minX,
            y: rect.midY - SettingsPanelLayout.previewSwatchHeight / 2,
            width: SettingsPanelLayout.previewSwatchWidth,
            height: SettingsPanelLayout.previewSwatchHeight
        )
        let color = KeyTaoColorMath.rgb(
            hue: colorPickerHSV.hue,
            saturation: colorPickerHSV.saturation,
            value: colorPickerHSV.value
        )
        let swatchPath = UIBezierPath(roundedRect: swatch, cornerRadius: SettingsPanelLayout.pickerCornerRadius)
        uiColor(red: color.red, green: color.green, blue: color.blue).setFill()
        swatchPath.fill()
        swatchPath.lineWidth = SettingsPanelLayout.colorMarkerBorderWidth
        accentBorderColor().setStroke()
        swatchPath.stroke()

        let font = UIFont.monospacedSystemFont(ofSize: panelSecondaryTextSize(), weight: .regular)
        let hex = colorPickerHex()
        let hexX = swatch.maxX + SettingsPanelLayout.controlGap
        let hexRect = CGRect(x: hexX, y: rect.minY, width: max(0, rect.maxX - hexX), height: rect.height)
        KeyTaoIOSTextMetrics.drawText(
            hex,
            in: hexRect,
            color: theme.mobile.candidateBar.commentColor.uiColor,
            font: font,
            alignment: .left
        )

        let chips = colorPickerChipRects(rect)
        drawColorPickerChip(chips.cancel, label: "取消", accentFilled: false)
        drawColorPickerChip(chips.confirm, label: "确定", accentFilled: true)
    }

    private func drawColorPickerChip(_ rect: CGRect, label: String, accentFilled: Bool) {
        let pressed = pressedCandidate?.rect == rect
        let toolbar = theme.mobile.keyboard.toolbar
        drawToolbarSurface(rect, pressed: pressed, active: false, selected: accentFilled)
        drawTruncatedText(
            label,
            in: rect.insetBy(dx: SettingsPanelLayout.footerHorizontalPadding, dy: 0),
            color: (accentFilled || pressed ? toolbar.selectedForeground : toolbar.foreground).uiColor,
            size: panelFooterTextSize(),
            alignment: .center
        )
    }

    private func colorPickerChipRects(_ rect: CGRect) -> (cancel: CGRect, confirm: CGRect) {
        let padding = SettingsPanelLayout.footerHorizontalPadding * 2
        let cancelWidth = textWidth("取消", size: panelFooterTextSize()) + padding
        let confirmWidth = textWidth("确定", size: panelFooterTextSize()) + padding
        let height = SettingsPanelLayout.footerChipHeight
        let top = rect.midY - height / 2
        let confirmLeft = rect.maxX - confirmWidth
        let cancelLeft = confirmLeft - SettingsPanelLayout.footerGap - cancelWidth
        return (
            CGRect(x: cancelLeft, y: top, width: cancelWidth, height: height),
            CGRect(x: confirmLeft, y: top, width: confirmWidth, height: height)
        )
    }

    private func uiColor(red: Int, green: Int, blue: Int) -> UIColor {
        UIColor(
            red: CGFloat(red) / 255,
            green: CGFloat(green) / 255,
            blue: CGFloat(blue) / 255,
            alpha: 1
        )
    }

    private func colorPickerHex() -> String {
        KeyTaoColorMath.hex(
            hue: colorPickerHSV.hue,
            saturation: colorPickerHSV.saturation,
            value: colorPickerHSV.value
        )
    }

    private func isColorPickerStyle(_ style: KeyTaoPanelItemStyle) -> Bool {
        style == .colorHue || style == .colorSquare || style == .colorPreview
    }

    private func drawSettingsLabel(_ label: String, rect: CGRect, controlLeft: CGFloat) {
        let maxWidth = max(
            0,
            min(
                rect.width * SettingsPanelLayout.labelMaxWidthFraction,
                controlLeft - SettingsPanelLayout.controlGap - rect.minX
            )
        )
        drawTruncatedText(
            label,
            in: CGRect(x: rect.minX, y: rect.minY, width: maxWidth, height: rect.height),
            color: theme.mobile.candidateBar.foreground.uiColor,
            size: panelPrimaryTextSize(),
            alignment: .left
        )
    }

    private func settingsFooterAttributedLabel(_ item: CandidateDrawItem, color: UIColor) -> NSAttributedString? {
        guard item.command?.type == KeyTaoCommandType.openPage else { return nil }
        let font = themedFont(size: panelFooterTextSize(), weight: theme.font.weight)
        return KeyTaoTablerIcons.attributedString(
            [
                ("更多设置 ", nil, nil),
                ("", KeyTaoTablerIcons.arrowRight, "→"), // fallback: icon font unavailable
                (" App", nil, nil),
            ],
            font: font,
            iconSize: panelFooterTextSize() + 1,
            color: color
        )
    }

    private func drawSettingsFooterChip(_ item: CandidateDrawItem, rect: CGRect, pressed: Bool) {
        let toolbar = theme.mobile.keyboard.toolbar
        drawToolbarSurface(rect, pressed: pressed, active: false, selected: false)
        let color = (pressed ? toolbar.selectedForeground : toolbar.foreground).uiColor
        let contentRect = rect.insetBy(dx: SettingsPanelLayout.footerHorizontalPadding, dy: 0)
        if let attr = settingsFooterAttributedLabel(item, color: color) {
            let primaryFont = themedFont(size: panelFooterTextSize(), weight: theme.font.weight)
            KeyTaoIOSTextMetrics.drawAttributedLine(attr, primaryFont: primaryFont, in: contentRect, alignment: .center)
        } else {
            drawTruncatedText(
                item.label,
                in: contentRect,
                color: color,
                size: panelFooterTextSize(),
                alignment: .center
            )
        }
    }

    private func drawSettingsDivider(_ rect: CGRect) {
        theme.mobile.keyboard.key.borderColor.uiColor.setFill()
        UIBezierPath(
            rect: CGRect(
                x: rect.minX,
                y: rect.maxY - SettingsPanelLayout.dividerHeight,
                width: rect.width,
                height: SettingsPanelLayout.dividerHeight
            )
        ).fill()
    }

    private func shouldDrawSettingsDivider(after item: CandidateDrawItem) -> Bool {
        guard item.style != .section, !isSettingsFooterItem(item) else { return false }
        guard !isColorPickerStyle(item.style) else { return false }
        let items = expandedCandidateItems()
        guard let index = items.firstIndex(where: { $0.identifierIndex == item.identifierIndex }),
              items.indices.contains(index + 1) else { return false }
        let next = items[index + 1]
        return next.style != .section && !isSettingsFooterItem(next)
    }

    private func isSettingsSegmentedItem(_ item: CandidateDrawItem) -> Bool {
        item.command?.type == KeyTaoCommandType.setting && item.command?.value == "colorScheme"
    }

    private func settingsHitRect(_ item: CandidateDrawItem, rect: CGRect) -> CGRect {
        let controlWidth: CGFloat
        if isSettingsFooterItem(item) { return rect }
        if item.style == .option {
            controlWidth = settingsChoiceRect(item, in: rect).width
        } else if item.style == .swatches {
            controlWidth = rect.maxX - settingsSwatchStartX(rect: rect, count: item.swatches.count)
        } else if item.style == .slider {
            return CGRect(x: rect.minX, y: rect.minY + SettingsPanelLayout.sliderTrackCenterY - 16,
                          width: rect.width, height: 32)
        } else {
            return rect
        }
        let width = min(rect.width, controlWidth)
        return CGRect(x: rect.maxX - width, y: rect.minY, width: width, height: rect.height)
    }

    private func isSettingsFooterItem(_ item: CandidateDrawItem) -> Bool {
        guard let command = item.command else { return false }
        return command.type == KeyTaoCommandType.openPage
            || (command.type == KeyTaoCommandType.setting && command.value == "reset")
    }

    private func settingsSwatchStartX(rect: CGRect, count: Int) -> CGFloat {
        let totalWidth = SettingsPanelLayout.swatchDiameter * CGFloat(count)
            + SettingsPanelLayout.swatchGap * CGFloat(max(0, count - 1))
        return rect.maxX - totalWidth
    }

    private func settingsFooterChipWidth(_ item: CandidateDrawItem) -> CGFloat {
        if let attr = settingsFooterAttributedLabel(item, color: .label) {
            return ceil(attr.size().width) + SettingsPanelLayout.footerHorizontalPadding * 2
        }
        return textWidth(item.label, size: panelFooterTextSize())
            + SettingsPanelLayout.footerHorizontalPadding * 2
    }

    private func drawSettingsBaselineText(
        _ text: String,
        x: CGFloat,
        baselineY: CGFloat,
        maxWidth: CGFloat,
        color: UIColor,
        size: CGFloat,
        alignment: NSTextAlignment
    ) {
        let bandTop = baselineY - SettingsPanelLayout.sliderTextBaseline
        let bandHeight = max(12, SettingsPanelLayout.sliderTrackCenterY - SettingsPanelLayout.sliderThumbDiameter / 2 - 2)
        let baseFont = themedFont(size: size, weight: theme.font.weight)
        let placed = KeyTaoIOSTextMetrics.placement(for: baseFont, boxHeight: bandHeight)
        let font = placed.font
        let value = truncatedText(text, font: font, maxWidth: maxWidth)
        let minBaseline = bandTop + placed.metrics.inkAscent
        let maxBaseline = bandTop + bandHeight - placed.metrics.inkDescent
        let clampedBaseline = minBaseline <= maxBaseline
            ? min(max(baselineY, minBaseline), maxBaseline)
            : bandTop + placed.baselineOffsetFromTop
        let rect = CGRect(x: x, y: bandTop, width: max(0, maxWidth), height: bandHeight)
        KeyTaoIOSTextMetrics.drawTextAtBaseline(
            value,
            rect: rect,
            baselineY: clampedBaseline,
            color: color,
            font: font,
            alignment: alignment
        )
    }

    private func truncatedText(_ text: String, font: UIFont, maxWidth: CGFloat) -> String {
        guard maxWidth > 0 else { return "" }
        if text.size(withAttributes: [.font: font]).width <= maxWidth { return text }
        let ellipsis = "…"
        var candidate = text
        while !candidate.isEmpty {
            candidate.removeLast()
            let result = candidate + ellipsis
            if result.size(withAttributes: [.font: font]).width <= maxWidth { return result }
        }
        return ellipsis.size(withAttributes: [.font: font]).width <= maxWidth ? ellipsis : ""
    }

    private func drawRimeEmptyState(_ item: CandidateDrawItem, rect: CGRect) {
        drawTruncatedText(
            item.label,
            in: rect,
            color: theme.mobile.candidateBar.commentColor.uiColor,
            size: panelSecondaryTextSize(),
            alignment: .center,
            lineBreakMode: .byTruncatingMiddle
        )
    }

    private func drawRimeSectionHeader(_ item: CandidateDrawItem, rect: CGRect) {
        let labelRect = CGRect(x: rect.minX + 4, y: rect.minY, width: rect.width - 4, height: rect.height)
        let font = themedFont(size: panelSectionTextSize(), weight: theme.font.weight)
        let labelWidth = item.label.size(withAttributes: [.font: font]).width
        drawText(
            item.label,
            in: labelRect,
            color: theme.mobile.candidateBar.commentColor.uiColor,
            font: font,
            alignment: .left
        )
        let lineLeft = labelRect.minX + labelWidth + 10
        if lineLeft < rect.maxX {
            let line = UIBezierPath()
            line.move(to: CGPoint(x: lineLeft, y: rect.midY))
            line.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
            line.lineWidth = max(pixel, theme.mobile.keyboard.key.borderWidth)
            theme.mobile.keyboard.key.borderColor.uiColor.setStroke()
            line.stroke()
        }
    }

    private func drawRimeSchemaRow(_ item: CandidateDrawItem, rect: CGRect) {
        let center = CGPoint(x: rect.minX + 18, y: rect.midY)
        let radio = UIBezierPath(arcCenter: center, radius: 7, startAngle: 0, endAngle: .pi * 2, clockwise: true)
        radio.lineWidth = item.selected ? 2 : 1.4
        (item.selected ? theme.mobile.candidateBar.selectedForeground.uiColor : theme.mobile.candidateBar.commentColor.uiColor).setStroke()
        radio.stroke()
        if item.selected {
            theme.mobile.candidateBar.selectedForeground.uiColor.setFill()
            UIBezierPath(arcCenter: center, radius: 3.5, startAngle: 0, endAngle: .pi * 2, clockwise: true).fill()
        }

        let textLeft = rect.minX + 36
        let badgeText = item.comment?.isEmpty == false ? item.comment : nil
        var textRight = rect.maxX - 10
        if let badgeText {
            let badgeWidth: CGFloat = 34
            let badgeHeight: CGFloat = 18
            let badgeRect = CGRect(
                x: rect.maxX - 10 - badgeWidth,
                y: rect.midY - badgeHeight / 2,
                width: badgeWidth,
                height: badgeHeight
            )
            textRight = badgeRect.minX - 6
            let badgeInk = (item.selected ? theme.mobile.candidateBar.selectedForeground : theme.mobile.candidateBar.foreground).uiColor
            badgeInk.withAlphaComponent(0.14).setFill()
            UIBezierPath(roundedRect: badgeRect, cornerRadius: 5).fill()
            drawText(
                badgeText,
                in: badgeRect,
                color: badgeInk,
                size: panelBadgeTextSize(),
                weight: theme.font.weight,
                alignment: .center
            )
        }
        let textWidth = max(0, textRight - textLeft)
        drawTruncatedText(
            item.text,
            in: CGRect(x: textLeft, y: rect.minY, width: textWidth, height: rect.height),
            color: item.selected ? theme.mobile.candidateBar.selectedForeground.uiColor : theme.mobile.candidateBar.foreground.uiColor,
            size: panelPrimaryTextSize(),
            alignment: .left
        )
    }

    private func drawRimeSegmentedChoiceCell(_ item: CandidateDrawItem, rect: CGRect, pressed: Bool) {
        let selected = item.selected || pressed
        let candidateBar = theme.mobile.candidateBar
        let glass = keyGlassGroup?.isHidden == false
        let radius = min(max(6, candidateBar.cornerRadius - 2), rect.height / 2)
        if selected {
            if !glass {
                drawSurfaceShadow(rect, pressed: pressed, cornerRadius: radius)
            }
            if !glass, let stops = candidateBar.selectedBackgroundGradient, let gradient = keyGradients[stops] {
                fillGradient(
                    gradient,
                    angle: candidateBar.selectedBackgroundGradientAngle,
                    rect: rect,
                    path: UIBezierPath(roundedRect: rect, cornerRadius: radius)
                )
            } else if !glass || pressed {
                let color = candidateBar.selectedBackground.uiColor
                color.withAlphaComponent(color.cgColor.alpha * (glass ? 0.45 : 1)).setFill()
                UIBezierPath(roundedRect: rect, cornerRadius: radius).fill()
            }
            if !glass && candidateBar.selectedBorderWidth > 0 {
                let outline = rect.insetBy(dx: candidateBar.selectedBorderWidth / 2, dy: candidateBar.selectedBorderWidth / 2)
                let path = UIBezierPath(roundedRect: outline, cornerRadius: radius)
                path.lineWidth = candidateBar.selectedBorderWidth
                candidateBar.selectedBorderColor.uiColor.setStroke()
                path.stroke()
            }
        }
        let color = selected ? candidateBar.selectedForeground.uiColor : candidateBar.commentColor.uiColor
        let size = panelSecondaryTextSize()
        let weight: KeyTaoThemeFontWeight = selected ? .medium : theme.font.weight
        drawTruncatedText(
            item.text,
            in: rect.insetBy(dx: 3, dy: 0),
            color: color,
            size: size,
            weight: weight,
            alignment: .center
        )
    }

    private func drawRimeWrappedChoiceCell(_ item: CandidateDrawItem, rect: CGRect) {
        let color = item.selected
            ? theme.mobile.candidateBar.selectedForeground.uiColor
            : theme.mobile.candidateBar.foreground.uiColor
        drawTruncatedText(
            item.text,
            in: rect.insetBy(dx: 8, dy: 0),
            color: color,
            size: panelPrimaryTextSize(),
            alignment: .center
        )
    }

    private func drawRimeToggleRow(_ item: CandidateDrawItem, rect: CGRect, pressed: Bool) {
        let candidateBar = theme.mobile.candidateBar
        let glass = keyGlassGroup?.isHidden == false
        if !glass || pressed {
            let bg = pressed ? candidateBar.selectedBackground : candidateBar.itemBackground
            if bg.alpha > 0 {
                let color = bg.uiColor
                color.withAlphaComponent(color.cgColor.alpha * (glass ? 0.45 : 1)).setFill()
                UIBezierPath(roundedRect: rect, cornerRadius: candidateBar.cornerRadius).fill()
            }
        }
        if !glass && candidateBar.borderWidth > 0 {
            let outline = rect.insetBy(dx: candidateBar.borderWidth / 2, dy: candidateBar.borderWidth / 2)
            let path = UIBezierPath(roundedRect: outline, cornerRadius: candidateBar.cornerRadius)
            path.lineWidth = candidateBar.borderWidth
            candidateBar.borderColor.uiColor.setStroke()
            path.stroke()
        }

        let switchWidth: CGFloat = 42
        let switchHeight: CGFloat = 25
        let switchRect = CGRect(
            x: rect.maxX - 8 - switchWidth,
            y: rect.midY - switchHeight / 2,
            width: switchWidth,
            height: switchHeight
        )
        let textLeft = rect.minX + 8
        let textWidth = max(0, switchRect.minX - 8 - textLeft)
        drawTruncatedText(
            item.label,
            in: CGRect(x: textLeft, y: rect.minY, width: textWidth, height: rect.height),
            color: candidateBar.foreground.uiColor,
            size: panelPrimaryTextSize(),
            alignment: .left
        )

        let expandedBg = effectiveExpandedBackgroundRgba()
        let accentTrackColor: UIColor = {
            var candidates: [KeyTaoRgba] = []
            if let accent = theme.ui.accentColor { candidates.append(accent.rgba) }
            if theme.mobile.isDark {
                if candidateBar.selectedBorderColor.alpha >= 180 { candidates.append(candidateBar.selectedBorderColor.rgba) }
                if candidateBar.selectedLabelColor.alpha >= 180 { candidates.append(candidateBar.selectedLabelColor.rgba) }
            } else {
                if candidateBar.selectedLabelColor.alpha >= 180 { candidates.append(candidateBar.selectedLabelColor.rgba) }
                if candidateBar.selectedBorderColor.alpha >= 180 { candidates.append(candidateBar.selectedBorderColor.rgba) }
            }
            return KeyTaoColorMath.readableAccent(
                candidates: candidates,
                over: expandedBg,
                fallbackForeground: candidateBar.foreground.rgba,
                minRatio: 2.5
            ).uiColor
        }()
        let trackColor = item.selected
            ? accentTrackColor
            : candidateBar.foreground.uiColor.withAlphaComponent(theme.mobile.isDark ? 0.22 : 0.16)
        trackColor.setFill()
        UIBezierPath(roundedRect: switchRect, cornerRadius: switchHeight / 2).fill()

        let thumbInset: CGFloat = 3
        let thumbDiameter = switchHeight - thumbInset * 2
        let thumbX = item.selected
            ? switchRect.maxX - thumbInset - thumbDiameter
            : switchRect.minX + thumbInset
        let thumbRect = CGRect(x: thumbX, y: switchRect.minY + thumbInset, width: thumbDiameter, height: thumbDiameter)
        if let context = UIGraphicsGetCurrentContext() {
            context.saveGState()
            context.setShadow(
                offset: CGSize(width: 0, height: 1),
                blur: 2,
                color: UIColor.black.withAlphaComponent(0.25).cgColor
            )
            UIColor.white.setFill()
            UIBezierPath(ovalIn: thumbRect).fill()
            context.restoreGState()
        } else {
            UIColor.white.setFill()
            UIBezierPath(ovalIn: thumbRect).fill()
        }
    }

    private func drawCandidateGridCell(_ item: CandidateDrawItem, rect: CGRect) {
        let selected = item.selected
        let contentRect = rect.insetBy(dx: 6, dy: 0)
        let labelRect = CGRect(x: contentRect.minX, y: rect.midY - 20, width: contentRect.width, height: 20)
        let captionRect = CGRect(x: contentRect.minX, y: rect.midY, width: contentRect.width, height: 20)
        drawTruncatedText(
            item.label,
            in: labelRect,
            color: selected ? theme.mobile.candidateBar.selectedForeground.uiColor : theme.mobile.candidateBar.foreground.uiColor,
            size: candidateTextSize(),
            alignment: .center
        )
        let caption = [item.text, theme.mobile.candidateBar.showComment ? item.comment : nil]
            .compactMap { value in value?.isEmpty == false ? value : nil }
            .joined(separator: " ")
        drawTruncatedText(
            caption,
            in: captionRect,
            color: (selected ? theme.mobile.candidateBar.selectedCommentColor : theme.mobile.candidateBar.commentColor).uiColor,
            size: candidateCommentSize(),
            alignment: .center
        )
    }

    private func drawClipboardCandidateRow(_ item: CandidateDrawItem, rect: CGRect) {
        let selected = item.selected
        let paddingX = candidatePaddingX()
        let inlineGap = candidateInlineGap()
        let actions = clipboardActionRects(in: rect)
        var x = rect.minX + paddingX
        if !item.label.isEmpty {
            x += drawInlineText(
                item.label,
                x: x,
                centerY: rect.midY,
                color: selected ? theme.mobile.candidateBar.selectedLabelColor.uiColor : theme.mobile.candidateBar.labelColor.uiColor,
                size: panelSecondaryTextSize(),
                weight: theme.font.weight,
                maxHeight: rect.height
            ) + inlineGap
        }
        var rightLimit = (item.clipboardKey == nil ? rect.maxX : actions.pin.minX) - paddingX
        if let ts = item.clipboardEntry?.timestamp, ts > 0 {
            let timeText = keyTaoFormatClipboardRelativeTime(timestamp: ts, now: Date().timeIntervalSince1970)
            if !timeText.isEmpty {
                let timeFont = themedFont(size: panelSecondaryTextSize(), weight: theme.font.weight)
                let timeWidth = ceil((timeText as NSString).size(withAttributes: [.font: timeFont]).width)
                if rightLimit - x > timeWidth + 36 {
                    drawText(
                        timeText,
                        in: CGRect(x: rightLimit - timeWidth, y: rect.minY, width: timeWidth, height: rect.height),
                        color: (selected ? theme.mobile.candidateBar.selectedCommentColor : theme.mobile.candidateBar.commentColor).uiColor,
                        font: timeFont,
                        alignment: .right
                    )
                    rightLimit -= timeWidth + 8
                }
            }
        }
        drawTruncatedText(
            item.text,
            in: CGRect(x: x, y: rect.minY,
                       width: max(0, rightLimit - x),
                       height: rect.height),
            color: selected ? theme.mobile.candidateBar.selectedForeground.uiColor : theme.mobile.candidateBar.foreground.uiColor,
            size: panelPrimaryTextSize(),
            alignment: .left
        )

        if item.clipboardKey != nil {
            drawClipboardActionZone(actions.pin, label: item.clipboardEntry?.pinned == true ? "取消置顶" : "置顶", selected: selected)
            drawClipboardActionZone(actions.delete, label: "删除", selected: selected)
        }
    }

    private func drawClipboardMediaRow(_ item: CandidateDrawItem, rect: CGRect) {
        guard let entry = item.clipboardEntry else { return }
        let selected = item.selected
        let inset: CGFloat = 8
        let actions = clipboardActionRects(in: rect)
        let side = max(0, min(rect.height - 2 * inset, actions.pin.minX - rect.minX - 2 * inset))
        let previewRect = CGRect(x: rect.minX + inset, y: rect.midY - side / 2, width: side, height: side)
        if let thumb = entry.thumb, thumb.size.width > 0, thumb.size.height > 0 {
            let scale = min(side / thumb.size.width, side / thumb.size.height)
            let size = CGSize(width: thumb.size.width * scale, height: thumb.size.height * scale)
            thumb.draw(in: CGRect(x: previewRect.midX - size.width / 2, y: previewRect.midY - size.height / 2,
                                  width: size.width, height: size.height))
        } else {
            let outline = UIBezierPath(roundedRect: previewRect.insetBy(dx: 1, dy: 1), cornerRadius: 6)
            outline.lineWidth = max(pixel, 1)
            theme.mobile.keyboard.key.borderColor.uiColor.setStroke()
            outline.stroke()
            let placeholder = entry.mime?.hasPrefix("image/") == true ? "IMG"
                : entry.mime?.hasPrefix("video/") == true ? "VID" : "DOC"
            drawText(placeholder, in: previewRect,
                     color: (selected ? theme.mobile.candidateBar.selectedCommentColor : theme.mobile.candidateBar.commentColor).uiColor,
                     size: panelSecondaryTextSize(), weight: theme.font.weight, alignment: .center)
        }
        let textX = previewRect.maxX + inset
        var rightLimit = actions.pin.minX - inset
        if entry.timestamp > 0 {
            let timeText = keyTaoFormatClipboardRelativeTime(timestamp: entry.timestamp, now: Date().timeIntervalSince1970)
            if !timeText.isEmpty {
                let timeFont = themedFont(size: panelSecondaryTextSize(), weight: theme.font.weight)
                let timeWidth = ceil((timeText as NSString).size(withAttributes: [.font: timeFont]).width)
                if rightLimit - textX > timeWidth + 36 {
                    drawText(
                        timeText,
                        in: CGRect(x: rightLimit - timeWidth, y: rect.minY, width: timeWidth, height: rect.height),
                        color: (selected ? theme.mobile.candidateBar.selectedCommentColor : theme.mobile.candidateBar.commentColor).uiColor,
                        font: timeFont,
                        alignment: .right
                    )
                    rightLimit -= timeWidth + 8
                }
            }
        }
        let textWidth = max(0, rightLimit - textX)
        drawTruncatedText(item.text, in: CGRect(x: textX, y: rect.midY - 21, width: textWidth, height: 22),
                          color: (selected ? theme.mobile.candidateBar.selectedForeground : theme.mobile.candidateBar.foreground).uiColor,
                          size: panelPrimaryTextSize(), alignment: .left)
        drawTruncatedText(item.comment ?? "", in: CGRect(x: textX, y: rect.midY + 2, width: textWidth, height: 19),
                          color: (selected ? theme.mobile.candidateBar.selectedCommentColor : theme.mobile.candidateBar.commentColor).uiColor,
                          size: panelSecondaryTextSize(), alignment: .left)
        drawClipboardActionZone(actions.pin, label: entry.pinned ? "取消置顶" : "置顶", selected: selected)
        drawClipboardActionZone(actions.delete, label: "删除", selected: selected)
    }

    private func clipboardActionRects(in rect: CGRect) -> (pin: CGRect, delete: CGRect) {
        let deleteWidth = max(44, config.clipboardDeleteHitWidthDp)
        let delete = CGRect(x: rect.maxX - deleteWidth, y: rect.minY, width: deleteWidth, height: rect.height)
        return (CGRect(x: delete.minX - 68, y: rect.minY, width: 68, height: rect.height), delete)
    }

    private func drawClipboardActionZone(_ deleteRect: CGRect, label: String, selected: Bool = false) {
        let divider = UIBezierPath()
        divider.move(to: CGPoint(x: deleteRect.minX, y: deleteRect.minY + 7))
        divider.addLine(to: CGPoint(x: deleteRect.minX, y: deleteRect.maxY - 7))
        divider.lineWidth = max(pixel, 0.7)
        theme.mobile.keyboard.key.borderColor.uiColor.setStroke()
        divider.stroke()
        drawText(
            label,
            in: deleteRect,
            color: (selected ? theme.mobile.candidateBar.selectedCommentColor : theme.mobile.candidateBar.commentColor).uiColor,
            size: panelSecondaryTextSize(),
            weight: theme.font.weight,
            alignment: .center
        )
    }

    private func drawInlineCandidateOption(_ item: CandidateDrawItem, rect: CGRect, stacked: Bool = false) {
        let comment = belowComment(item)
        if stacked || comment != nil {
            drawStackedCandidateOption(item, comment: comment, rect: rect)
            return
        }
        let selected = item.selected
        let paddingX = candidatePaddingX()
        let inlineGap = candidateInlineGap()
        var x = rect.minX + paddingX
        let centerY = rect.midY
        if !item.label.isEmpty {
            x += drawInlineText(
                item.label,
                x: x,
                centerY: centerY,
                color: selected ? theme.mobile.candidateBar.selectedLabelColor.uiColor : theme.mobile.candidateBar.labelColor.uiColor,
                size: candidateLabelSize(),
                weight: theme.font.weight,
                maxHeight: rect.height
            ) + inlineGap
        }
        x += drawInlineText(
            item.text,
            x: x,
            centerY: centerY,
            color: selected ? theme.mobile.candidateBar.selectedForeground.uiColor : theme.mobile.candidateBar.foreground.uiColor,
            size: candidateTextSize(),
            weight: theme.font.weight,
            maxHeight: rect.height
        ) + inlineGap
        if theme.mobile.candidateBar.showComment, let comment = item.comment, !comment.isEmpty {
            _ = drawInlineText(
                comment,
                x: x,
                centerY: centerY,
                color: selected ? theme.mobile.candidateBar.selectedCommentColor.uiColor : theme.mobile.candidateBar.commentColor.uiColor,
                size: candidateCommentSize(),
                weight: theme.font.weight,
                maxHeight: rect.height
            )
        }
    }

    private func drawStackedCandidateOption(_ item: CandidateDrawItem, comment: String?, rect: CGRect) {
        let candidateBar = theme.mobile.candidateBar
        let scale = stackedCandidateTextScale()
        let textSize = candidateTextSize() * scale
        let commentSize = candidateCommentSize() * scale
        let textMetrics = KeyTaoIOSTextMetrics.metrics(for: themedFont(size: textSize, weight: theme.font.weight))
        let commentMetrics = KeyTaoIOSTextMetrics.metrics(for: themedFont(size: commentSize, weight: theme.font.weight))
        let lineGap: CGFloat = 1
        let textHeight = min(rect.height, textMetrics.requiredBoxHeight(forPointSize: textSize))
        let commentHeight = min(max(1, rect.height - textHeight - lineGap), commentMetrics.requiredBoxHeight(forPointSize: commentSize))
        let totalHeight = textHeight + lineGap + commentHeight
        let topY = rect.midY - totalHeight / 2
        let textBand = CGRect(x: rect.minX, y: topY, width: rect.width, height: textHeight)
        let commentBand = CGRect(x: rect.minX, y: textBand.maxY + lineGap, width: rect.width, height: commentHeight)
        let padding = candidatePaddingX()
        var x = rect.minX + padding
        if !item.label.isEmpty {
            x += drawInlineText(
                item.label,
                x: x,
                centerY: textBand.midY,
                color: (item.selected ? candidateBar.selectedLabelColor : candidateBar.labelColor).uiColor,
                size: candidateLabelSize() * scale,
                weight: theme.font.weight,
                maxHeight: textBand.height
            ) + candidateInlineGap()
        }
        let width = max(0, rect.maxX - padding - x)
        drawTruncatedText(
            item.text,
            in: CGRect(x: x, y: textBand.minY, width: width, height: textBand.height),
            color: (item.selected ? candidateBar.selectedForeground : candidateBar.foreground).uiColor,
            size: textSize,
            alignment: .left
        )
        if let comment {
            drawTruncatedText(
                comment,
                in: CGRect(x: x, y: commentBand.minY, width: width, height: commentBand.height),
                color: (item.selected ? candidateBar.selectedCommentColor : candidateBar.commentColor).uiColor,
                size: commentSize,
                alignment: .left
            )
        }
    }

    private func clipboardSuggestionToolbarLayout() -> [ToolbarRect] {
        let offers = visibleClipboardSuggestions
        guard !offers.isEmpty else {
            clipboardSuggestionContentWidth = 0
            clipboardSuggestionViewport = .zero
            return []
        }
        let bar = candidateBarItemMetrics()
        let leftPadding = panelGap * 1.5
        let chipHeight = bar.itemHeight
        let top = bar.itemTop
        let gap: CGFloat = 6
        let contentRight = max(leftPadding, bounds.width - leftPadding)
        let buttonWidth = min(36, max(0, (contentRight - leftPadding) / 3))
        let closeLeft = max(leftPadding, contentRight - buttonWidth)
        let clipboardLeft = max(leftPadding, closeLeft - gap - buttonWidth)
        let viewportRight = max(leftPadding, clipboardLeft - gap)
        clipboardSuggestionViewport = CGRect(x: leftPadding, y: top, width: max(0, viewportRight - leftPadding), height: chipHeight)

        let single = offers.count == 1
        let maxChipWidth: CGFloat = single
            ? clipboardSuggestionViewport.width
            : min(max(96, bounds.width * 0.40), max(96, clipboardSuggestionViewport.width))
        let minChipWidth = min(56, maxChipWidth)
        let paddingX: CGFloat = 11
        let inlineGap: CGFloat = 6
        let labelFont = themedFont(size: min(labelSize, max(11, chipHeight * 0.46)), weight: .semiBold)
        let previewFont = themedFont(size: min(commentSize, max(11, chipHeight * 0.44)), weight: theme.font.weight)
        let pasteLabelWidth = ceil(("粘贴" as NSString).size(withAttributes: [.font: labelFont]).width)

        let previews = offers.map(\.preview)
        let chipWidths: [CGFloat] = offers.enumerated().map { index, _ in
            if single { return clipboardSuggestionViewport.width }
            let previewWidth = ceil((previews[index] as NSString).size(withAttributes: [.font: previewFont]).width)
            let contentWidth = (index == 0 ? pasteLabelWidth + inlineGap : 0) + previewWidth
            return max(minChipWidth, min(maxChipWidth, contentWidth + paddingX * 2))
        }
        clipboardSuggestionContentWidth = chipWidths.isEmpty ? 0 : chipWidths.reduce(0, +) + gap * CGFloat(chipWidths.count - 1)
        clipboardSuggestionScrollX = max(0, min(maxClipboardSuggestionScroll(), clipboardSuggestionScrollX))

        var rects: [ToolbarRect] = []
        var x = leftPadding - clipboardSuggestionScrollX
        for (index, item) in offers.enumerated() {
            let width = chipWidths[index]
            let preview = previews[index]
            rects.append(ToolbarRect(
                action: ToolbarAction(
                    label: index == 0 ? "粘贴" : preview,
                    command: .panel("pasteClipboardSuggestion:\(item.id)"),
                    secondaryLabel: preview,
                    accessibilityLabel: "粘贴 \(preview)"
                ),
                rect: CGRect(x: x, y: top, width: width, height: chipHeight),
                suggestionItem: item
            ))
            x += width + gap
        }
        rects.append(ToolbarRect(
            action: ToolbarAction(label: "剪贴板", command: .panel("clipboard"), icon: .clipboard, accessibilityLabel: "打开剪贴板"),
            rect: CGRect(x: clipboardLeft, y: top, width: buttonWidth, height: chipHeight),
            fixedButton: true
        ))
        rects.append(ToolbarRect(
            action: ToolbarAction(label: "关闭", command: .panel("dismissClipboardSuggestion"), icon: .close, accessibilityLabel: "关闭粘贴提示"),
            rect: CGRect(x: closeLeft, y: top, width: buttonWidth, height: chipHeight),
            fixedButton: true
        ))
        return rects
    }

    private func drawMemoryReminderStrip() {
        guard let step = memoryReminderStep, bounds.width > 0 else { return }
        let barHeight = config.candidateBarHeightDp
        let colors = resolveMemoryStripColors(theme: theme)
        let textFont = UIFont.keytaoThemeFont(
            family: theme.font.effectiveFamily,
            file: theme.font.effectiveFile,
            index: theme.font.effectiveIndex,
            size: 13.5,
            weight: theme.font.weight
        )
        let actionFont = UIFont.keytaoThemeFont(
            family: theme.font.effectiveFamily,
            file: theme.font.effectiveFile,
            index: theme.font.effectiveIndex,
            size: 13.5,
            weight: .semiBold
        )
        let actionTextSize = (KeyTaoMemoryReminder.actionLabel as NSString).size(withAttributes: [.font: actionFont])
        let layout = computeMemoryStripLayout(
            width: bounds.width,
            barHeight: barHeight,
            actionTextWidth: ceil(actionTextSize.width),
            leftPadding: panelGap * 1.5
        )

        drawMemoryHistoryIcon(in: layout.iconRect, color: colors.iconColor.uiColor)

        if layout.textRect.width > 0 {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            paragraph.alignment = .left
            let message = KeyTaoMemoryReminder.message(forStep: step) as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: textFont,
                .foregroundColor: colors.textColor.uiColor,
                .paragraphStyle: paragraph,
            ]
            let measuredHeight = ceil(message.size(withAttributes: [.font: textFont]).height)
            let drawRect = CGRect(
                x: layout.textRect.minX,
                y: layout.centerY - measuredHeight * 0.5,
                width: layout.textRect.width,
                height: measuredHeight
            )
            message.draw(with: drawRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs, context: nil)
        }

        if memoryReminderActionPressed {
            colors.actionPressedBackground.uiColor.setFill()
            UIBezierPath(roundedRect: layout.actionRect, cornerRadius: 8).fill()
        }
        let actionLabel = KeyTaoMemoryReminder.actionLabel as NSString
        let actionColor = (memoryReminderActionPressed ? colors.actionPressedTextColor : colors.actionTextColor).uiColor
        let actionDrawRect = CGRect(
            x: layout.actionRect.midX - actionTextSize.width * 0.5,
            y: layout.centerY - actionTextSize.height * 0.5,
            width: ceil(actionTextSize.width),
            height: ceil(actionTextSize.height)
        )
        actionLabel.draw(in: actionDrawRect, withAttributes: [.font: actionFont, .foregroundColor: actionColor])
    }

    private func drawMemoryHistoryIcon(in rect: CGRect, color: UIColor) {
        let scale = rect.width / 24.0
        let path = UIBezierPath()
        let center = CGPoint(x: rect.minX + 12.0 * scale, y: rect.minY + 12.0 * scale)
        let radius = 9.0 * scale
        // Open circle from ~9:15 clockwise to ~8:15 (Tabler history icon)
        let startAngle = CGFloat(186.0 * .pi / 180.0)
        let endAngle = CGFloat((186.0 + 328.0) * .pi / 180.0)
        path.addArc(withCenter: center, radius: radius, startAngle: startAngle, endAngle: endAngle, clockwise: true)
        // Counter-clockwise arrow head at lower-left
        path.move(to: CGPoint(x: rect.minX + 3.05 * scale, y: rect.minY + 19.6 * scale))
        path.addLine(to: CGPoint(x: rect.minX + 3.05 * scale, y: rect.minY + 15.0 * scale))
        path.addLine(to: CGPoint(x: rect.minX + 7.65 * scale, y: rect.minY + 15.0 * scale))
        // Clock hands: 12 o'clock -> center -> 4:30
        path.move(to: CGPoint(x: rect.minX + 12.0 * scale, y: rect.minY + 8.0 * scale))
        path.addLine(to: CGPoint(x: rect.minX + 12.0 * scale, y: rect.minY + 12.0 * scale))
        path.addLine(to: CGPoint(x: rect.minX + 14.5 * scale, y: rect.minY + 14.0 * scale))
        path.lineWidth = max(1.2, 1.9 * scale)
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        color.setStroke()
        path.stroke()
    }

    private func drawClipboardSuggestionBar() {
        let chips = toolbarRects.filter { $0.suggestionItem != nil }
        let fixed = toolbarRects.filter { $0.fixedButton }
        let viewport = clipboardSuggestionViewport
        if !chips.isEmpty, viewport.width > 1, let context = UIGraphicsGetCurrentContext() {
            let hasRightOverflow = maxClipboardSuggestionScroll() - clipboardSuggestionScrollX > 1
            if hasRightOverflow {
                context.saveGState()
                context.clip(to: viewport)
                context.beginTransparencyLayer(in: viewport, auxiliaryInfo: nil)
                for (index, chip) in chips.enumerated() where chip.rect.maxX > viewport.minX && chip.rect.minX < viewport.maxX {
                    drawClipboardPasteChip(chip, isFirst: index == 0)
                }
                let fadeWidth = min(24, viewport.width * 0.25)
                let colorSpace = CGColorSpaceCreateDeviceRGB()
                if let gradient = CGGradient(
                    colorsSpace: colorSpace,
                    colors: [UIColor.black.cgColor, UIColor.clear.cgColor] as CFArray,
                    locations: [0, 1]
                ) {
                    context.setBlendMode(.destinationIn)
                    context.drawLinearGradient(
                        gradient,
                        start: CGPoint(x: viewport.maxX - fadeWidth, y: viewport.midY),
                        end: CGPoint(x: viewport.maxX, y: viewport.midY),
                        options: [.drawsBeforeStartLocation]
                    )
                }
                context.endTransparencyLayer()
                context.restoreGState()
            } else {
                context.saveGState()
                context.clip(to: viewport)
                for (index, chip) in chips.enumerated() where chip.rect.maxX > viewport.minX && chip.rect.minX < viewport.maxX {
                    drawClipboardPasteChip(chip, isFirst: index == 0)
                }
                context.restoreGState()
            }
        }
        for button in fixed {
            let pressed = pressedToolbar?.action.command == button.action.command && pressedToolbar?.action.label == button.action.label
            let rect = button.drawingRect ?? button.rect
            if pressed {
                drawToolbarSurface(rect, pressed: true, active: false, selected: false)
            }
            let color = toolbarForegroundColor(pressed: pressed, active: false, selected: false)
            if let icon = button.action.icon {
                drawToolbarIcon(icon, in: rect, color: color)
            }
        }
    }

    private func drawClipboardPasteChip(_ item: ToolbarRect, isFirst: Bool) {
        let pressed = pressedToolbar?.action.command == item.action.command && pressedToolbar?.action.label == item.action.label
        let rect = item.drawingRect ?? item.rect
        let toolbar = theme.mobile.keyboard.toolbar
        let keyStyle = theme.mobile.keyboard.key
        let spaceStyle = keyStyle.applying(theme.mobile.keyboard.keyTypes["space"])
        let surface = keyTaoResolveClipboardChipSurface(
            toolbarButtonBg: toolbar.buttonBackground.rgba,
            toolbarButtonBorder: toolbar.buttonBorderColor.rgba,
            toolbarButtonBorderWidth: toolbar.buttonBorderWidth,
            toolbarPressedBg: toolbar.pressedBackground.rgba,
            toolbarActiveBorder: toolbar.activeBorderColor.rgba,
            toolbarCornerRadius: toolbar.buttonCornerRadius,
            toolbarForeground: toolbar.foreground.rgba,
            toolbarSelectedForeground: toolbar.selectedForeground.rgba,
            keyBg: keyStyle.background.rgba,
            keyPressedBg: keyStyle.pressedBackground.rgba,
            keyBorder: keyStyle.borderColor.rgba,
            keyBorderWidth: keyStyle.borderWidth,
            keyCornerRadius: keyStyle.cornerRadius,
            keyForeground: keyStyle.foreground.rgba,
            spaceKeyBg: spaceStyle.background.rgba,
            spaceKeyPressedBg: spaceStyle.pressedBackground.rgba,
            spaceKeyBorder: spaceStyle.borderColor.rgba,
            spaceKeyBorderWidth: spaceStyle.borderWidth,
            barBackground: effectiveCandidateBarBackgroundRgba(),
            pressed: pressed
        )
        let glass = keyGlassGroup?.isHidden == false
        let cornerRadius = min(surface.cornerRadius, min(rect.width, rect.height) / 2)
        let path = UIBezierPath(roundedRect: rect, cornerRadius: cornerRadius)
        if !glass {
            drawSurfaceShadow(rect, pressed: pressed, cornerRadius: surface.cornerRadius)
            surface.fill.uiColor.setFill()
            path.fill()
            if surface.borderWidth > 0 && surface.borderColor.alpha > 0 {
                let outline = rect.insetBy(dx: surface.borderWidth / 2, dy: surface.borderWidth / 2)
                let borderPath = UIBezierPath(roundedRect: outline, cornerRadius: cornerRadius)
                borderPath.lineWidth = surface.borderWidth
                surface.borderColor.uiColor.setStroke()
                borderPath.stroke()
            }
        } else if pressed {
            let tint = surface.fill.uiColor
            tint.withAlphaComponent(tint.cgColor.alpha * 0.32).setFill()
            path.fill()
            UIColor.black.withAlphaComponent(0.18).setFill()
            path.fill()
        }
        let fgColor = surface.foreground.uiColor
        let accentColor = readableAccentColor(over: surface.compositedFill)
        let padding: CGFloat = 11
        let inlineGap: CGFloat = 6
        var cursorX = rect.minX + padding
        let maxRight = max(cursorX, rect.maxX - padding)

        if isFirst {
            let labelFont = themedFont(size: min(labelSize, max(11, rect.height * 0.46)), weight: .semiBold)
            let labelWidth = ceil(("粘贴" as NSString).size(withAttributes: [.font: labelFont]).width)
            let labelRect = CGRect(x: cursorX, y: rect.minY, width: min(labelWidth, max(0, maxRight - cursorX)), height: rect.height)
            drawText("粘贴", in: labelRect, color: accentColor, font: labelFont, alignment: .left)
            cursorX = labelRect.maxX + inlineGap
        }

        let preview = item.action.secondaryLabel ?? item.suggestionItem?.preview ?? ""
        let previewWidth = maxRight - cursorX
        if !preview.isEmpty, previewWidth > 4 {
            let previewRect = CGRect(x: cursorX, y: rect.minY, width: previewWidth, height: rect.height)
            drawTruncatedText(preview, in: previewRect, color: fgColor, size: min(commentSize, max(11, rect.height * 0.44)), alignment: .left)
        }
    }

    private func drawToolbarChip(_ item: ToolbarRect) {
        let pressed = pressedToolbar?.action.command == item.action.command && pressedToolbar?.action.label == item.action.label
        let rect = item.drawingRect ?? item.rect
        let aiActive = item.action.icon == .ai && isAiWorking
        let active = isAccentToolbar(item.action) || aiActive
        drawToolbarSurface(rect, pressed: pressed, active: active, selected: item.action.selected)
        let color = toolbarForegroundColor(pressed: pressed, active: active, selected: item.action.selected)
        if let icon = item.action.icon {
            drawToolbarIcon(icon, in: rect, color: color)
        } else {
            drawText(
                item.action.label,
                in: rect,
                color: color,
                font: fittedFont(for: item.action.label, size: labelSize, maxWidth: rect.width - 10, weight: theme.font.weight),
                alignment: .center
            )
        }
    }

    private func toolbarForegroundColor(pressed: Bool, active: Bool, selected: Bool) -> UIColor {
        let toolbar = theme.mobile.keyboard.toolbar
        let barBg = KeyTaoColorMath.compositeOver(toolbar.background.rgba, background: effectiveKeyboardBackgroundRgba())
        let glass = keyGlassGroup?.isHidden == false
        return KeyTaoColorMath.toolbarButtonForeground(
            foreground: toolbar.foreground.rgba,
            selectedForeground: toolbar.selectedForeground.rgba,
            buttonBackground: toolbar.buttonBackground.rgba,
            activeBackground: toolbar.activeBackground.rgba,
            selectedBackground: toolbar.selectedBackground.rgba,
            pressedBackground: toolbar.pressedBackground.rgba,
            barBackground: barBg,
            pressed: pressed,
            active: active,
            selected: selected,
            glass: glass
        ).uiColor
    }

    private func toolbarButtonBackground(active: Bool, selected: Bool) -> KeyTaoThemeColor {
        let toolbar = theme.mobile.keyboard.toolbar
        if selected { return toolbar.selectedBackground }
        return active ? toolbar.activeBackground : toolbar.buttonBackground
    }

    private func deepenedToolbarColor(_ color: UIColor, factor: CGFloat) -> UIColor {
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        guard color.getRed(&r, green: &g, blue: &b, alpha: &a) else { return color }
        let scale = max(0, 1 - factor)
        return UIColor(red: r * scale, green: g * scale, blue: b * scale, alpha: a)
    }

    private func drawToolbarSurface(_ rect: CGRect, pressed: Bool, active: Bool, selected: Bool) {
        guard !rect.isEmpty else { return }
        let toolbar = theme.mobile.keyboard.toolbar
        let accent = active || selected || pressed
        let background = pressed
            ? toolbar.pressedBackground
            : toolbarButtonBackground(active: active, selected: selected)
        let glass = keyGlassGroup?.isHidden == false
        if !glass {
            drawSurfaceShadow(rect, pressed: pressed, cornerRadius: toolbar.buttonCornerRadius)
        }
        let path = UIBezierPath(roundedRect: rect, cornerRadius: toolbar.buttonCornerRadius)
        if !glass {
            let base = background.uiColor
            let fill = pressed
                ? deepenedToolbarColor(base, factor: 0.14)
                : selected
                    ? deepenedToolbarColor(base, factor: 0.11)
                    : base
            fill.setFill()
            path.fill()
        } else if pressed || selected {
            if pressed {
                let color = background.uiColor
                color.withAlphaComponent(color.cgColor.alpha * 0.32).setFill()
                path.fill()
            }
            UIColor.black.withAlphaComponent(pressed ? 0.18 : 0.10).setFill()
            path.fill()
        }
        if !glass && toolbar.buttonBorderWidth > 0 {
            let outline = rect.insetBy(dx: toolbar.buttonBorderWidth / 2, dy: toolbar.buttonBorderWidth / 2)
            let borderPath = UIBezierPath(roundedRect: outline, cornerRadius: toolbar.buttonCornerRadius)
            borderPath.lineWidth = toolbar.buttonBorderWidth
            (accent ? toolbar.activeBorderColor : toolbar.buttonBorderColor).uiColor.setStroke()
            borderPath.stroke()
        }
    }

    private func isAccentToolbar(_ action: ToolbarAction) -> Bool {
        true
    }

    static let iconFont: UIFont? = {
        if let existing = UIFont(name: "KeyTaoIcons", size: 20) {
            return existing
        }
        guard let url = KeyTaoIOSBundle.url(forResource: "keytao_icons", withExtension: "ttf") else { return nil }
        CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        return UIFont(name: "KeyTaoIcons", size: 20)
    }()

    private func drawIcon(_ glyph: String, in rect: CGRect, color: UIColor, size: CGFloat, fallback: String) {
        if let font = Self.iconFont {
            drawText(glyph, in: rect, color: color, font: font.withSize(size), alignment: .center)
        } else {
            drawText(fallback, in: rect, color: color, size: size, weight: .regular, alignment: .center)
        }
    }

    private func drawAiSparkle(in rect: CGRect, color: UIColor, loadingPhase: CGFloat?) {
        let size = min(rect.width, rect.height)
        guard size > 0 else { return }
        let unit = size / 24.0
        let ox = rect.midX - size * 0.5
        let oy = rect.midY - size * 0.5
        func wave(_ p: CGFloat) -> CGFloat { 0.5 - 0.5 * cos(p * 2.0 * .pi) }

        let glowAlpha: CGFloat
        let mainScale: CGFloat
        let mainAlpha: CGFloat
        let sub1Scale: CGFloat
        let sub1Alpha: CGFloat
        let sub2Scale: CGFloat
        let sub2Alpha: CGFloat
        if let phase = loadingPhase {
            let mainW = wave(phase)
            let sub1W = wave((phase * 1.18).truncatingRemainder(dividingBy: 1.0))
            let sub2W = wave((phase * 1.18 + 0.5).truncatingRemainder(dividingBy: 1.0))
            glowAlpha = 0.08 + 0.18 * mainW
            mainScale = 0.90 + 0.16 * mainW
            mainAlpha = 0.55 + 0.45 * mainW
            sub1Scale = 0.45 + 0.77 * sub1W
            sub1Alpha = 0.14 + 0.86 * sub1W
            sub2Scale = 0.45 + 0.77 * sub2W
            sub2Alpha = 0.14 + 0.86 * sub2W
        } else {
            glowAlpha = 0
            mainScale = 1
            mainAlpha = 1
            sub1Scale = 1
            sub1Alpha = 0.65
            sub2Scale = 1
            sub2Alpha = 0.45
        }

        if glowAlpha > 0.005 {
            let r = size * (0.48 + 0.08 * wave(loadingPhase ?? 0))
            color.withAlphaComponent(glowAlpha).setFill()
            UIBezierPath(ovalIn: CGRect(x: rect.midX - r, y: rect.midY - r, width: r * 2, height: r * 2)).fill()
        }

        func drawStar(sx: CGFloat, sy: CGFloat, baseR: CGFloat, insetRatio: CGFloat, scale: CGFloat, opacity: CGFloat) {
            let r = baseR * unit * scale
            guard r > 0.1 else { return }
            let i = r * insetRatio
            let cx = ox + sx * unit
            let cy = oy + sy * unit
            let path = UIBezierPath()
            path.move(to: CGPoint(x: cx, y: cy - r))
            path.addLine(to: CGPoint(x: cx + i, y: cy - i))
            path.addLine(to: CGPoint(x: cx + r, y: cy))
            path.addLine(to: CGPoint(x: cx + i, y: cy + i))
            path.addLine(to: CGPoint(x: cx, y: cy + r))
            path.addLine(to: CGPoint(x: cx - i, y: cy + i))
            path.addLine(to: CGPoint(x: cx - r, y: cy))
            path.addLine(to: CGPoint(x: cx - i, y: cy - i))
            path.close()
            color.withAlphaComponent(opacity).setFill()
            path.fill()
        }

        drawStar(sx: 10.5, sy: 11.5, baseR: 8.0, insetRatio: 0.28, scale: mainScale, opacity: mainAlpha)
        drawStar(sx: 18.5, sy: 5.5, baseR: 3.2, insetRatio: 0.30, scale: sub1Scale, opacity: sub1Alpha)
        drawStar(sx: 18.0, sy: 18.0, baseR: 2.7, insetRatio: 0.30, scale: sub2Scale, opacity: sub2Alpha)
    }

    private func drawToolbarIcon(_ icon: KeyTaoToolbarIcon, in rect: CGRect, color: UIColor) {
        let glyph: String
        let fallback: String
        switch icon {
        case .ai:
            let size = min(20, rect.width - 8, rect.height - 6)
            let activeColor = isAiWorking ? aiSparkleAccentColor() : color
            drawAiSparkle(
                in: CGRect(x: rect.midX - size / 2, y: rect.midY - size / 2, width: size, height: size),
                color: activeColor,
                loadingPhase: aiSparklePhase()
            )
            return
        case .function: (glyph, fallback) = ("\u{edba}", "•")
        case .languageChinese: (glyph, fallback) = ("\u{f8c5}", "中")
        case .languageLatin: (glyph, fallback) = ("\u{f1e1}", "英")
        case .selection: (glyph, fallback) = ("\u{ee6d}", "•")
        case .clipboard: (glyph, fallback) = ("\u{ea6f}", "•")
        case .emoji: (glyph, fallback) = ("\u{eaf7}", "•")
        case .layout:
            switch layoutPresentation.displayedMode {
            case .oneHanded: (glyph, fallback) = (layoutPresentation.side == .left ? "\u{eada}" : "\u{ead9}", "•")
            case .split: (glyph, fallback) = ("\u{ead4}", "•")
            case .full: (glyph, fallback) = ("\u{ebd6}", "•")
            }
        case .back: (glyph, fallback) = (KeyTaoTablerIcons.chevronLeft, "‹")
        case .close:
            let half = max(5, min(rect.width, rect.height) * 0.22)
            let path = UIBezierPath()
            path.move(to: CGPoint(x: rect.midX - half, y: rect.midY - half))
            path.addLine(to: CGPoint(x: rect.midX + half, y: rect.midY + half))
            path.move(to: CGPoint(x: rect.midX + half, y: rect.midY - half))
            path.addLine(to: CGPoint(x: rect.midX - half, y: rect.midY + half))
            path.lineWidth = 1.8
            path.lineCapStyle = .round
            color.setStroke()
            path.stroke()
            return
        case .previousPage: (glyph, fallback) = ("\u{ea60}", "•")
        case .nextPage: (glyph, fallback) = ("\u{ea61}", "•")
        case .edit: (glyph, fallback) = ("\u{ea98}", "•")
        case .settings: (glyph, fallback) = ("\u{eb20}", "•")
        case let .action(actionGlyph, name): (glyph, fallback) = (actionGlyph, name)
        }
        drawIcon(glyph, in: rect, color: color, size: max(14, min(23, rect.width - 12, rect.height - 8)), fallback: fallback)
    }

    private func drawLogo(in rect: CGRect) {
        guard !rect.isEmpty else {
            return
        }
        if let logoImage = schemaLogoImage ?? logoImage {
            logoImage.draw(in: rect, blendMode: .normal, alpha: 0.86)
            return
        }
        let color = theme.mobile.candidateBar.selectedLabelColor.uiColor
        color.setFill()
        UIBezierPath(ovalIn: rect).fill()
        drawText(
            "K",
            in: rect,
            color: theme.mobile.candidateBar.selectedForeground.uiColor,
            size: commentSize,
            weight: theme.font.weight,
            alignment: .center
        )
    }

    private func drawKey(
        _ bounds: KeyRect,
        keyIndex: Int,
        pressProgress: CGFloat,
        pressedStackIndices: Set<Int> = [],
        fx: KeyTaoIOSPressFrame? = nil,
        motionless: Bool = false
    ) {
        let key = bounds.spec
        let rect = bounds.rect
        let context = UIGraphicsGetCurrentContext()
        context?.saveGState()
        defer { context?.restoreGState() }
        let unsupportedEdit = isUnsupportedEditKey(key)
        if unsupportedEdit {
            context?.setAlpha(0.38)
        }
        let activeMnemonic = activeKeyMnemonic(key)
        let style = keyboardKeyStyle(key, mnemonic: activeMnemonic)
        if handwritingPadKeyIndex != nil, actionForMode(key).type == KeyTaoCommandType.handwriting {
            let keyRect = insetKey(rect)
            drawKeySurface(keyRect, style: style, pressProgress: 0, fx: nil, motionless: true, allowCache: false)
            return
        }
        if let stack = key.stack, !stack.isEmpty {
            drawStackKey(
                stack,
                on: key,
                style: style,
                rect: rect,
                layout: stackLayout(KeyRect(spec: key, rect: rect)),
                offset: stackOffsets[keyIndex] ?? 0,
                pressProgress: pressProgress,
                pressedStackIndices: pressedStackIndices
            )
            return
        }

        let resolved = resolvedKeyStates.indices.contains(keyIndex)
            ? resolvedKeyStates[keyIndex]
            : buildResolvedKeyDrawState(key)
        let label = resolved.displayLabel
        var keyRect = insetKey(rect)
        if let fx {
            keyRect.origin.y += fx.offsetY(shadowBlur: style.shadowBlur, shadowOffsetY: style.shadowOffsetY)
            let x = min(fx.scale(horizontal: true), 1 + 12 / max(1, keyRect.width))
            let y = min(fx.scale(horizontal: false), 1 + 12 / max(1, keyRect.height))
            let turn = fx.turnRadians(width: keyRect.width)
            if x != 1 || y != 1 || turn != 0 {
                context?.translateBy(x: keyRect.midX, y: keyRect.midY)
                if x != 1 || y != 1 { context?.scaleBy(x: x, y: y) }
                if turn != 0 { context?.rotate(by: turn) }
                context?.translateBy(x: -keyRect.midX, y: -keyRect.midY)
            }
        } else if !motionless, pressProgress > 0, keyGlassGroup?.isHidden != false {
            keyRect.origin.y += KeyTaoIOSPressFx.sinkDepth(shadowBlur: style.shadowBlur, shadowOffsetY: style.shadowOffsetY) * pressProgress
        }
        drawKeySurface(keyRect, style: style, pressProgress: pressProgress, fx: fx, motionless: motionless, allowCache: !unsupportedEdit)
        drawShiftStateDecoration(key, rect: keyRect, style: style)
        if let fx, fx.fx.body == .labelPop {
            let k = fx.labelEnvelope
            let scale = 1 + k * (min(1.45, 1 + 12 / max(1, keyRect.width)) - 1)
            context?.translateBy(x: keyRect.midX, y: keyRect.midY - 3 * k)
            context?.scaleBy(x: scale, y: scale)
            context?.translateBy(x: -keyRect.midX, y: -keyRect.midY)
        }
        defer {
            if let fx, fx.fx.body == .flash, let color = fx.fx.color, fx.flashOpacity > 0 {
                UIColor(red: color.red, green: color.green, blue: color.blue,
                        alpha: color.alpha * fx.flashOpacity).setFill()
                UIBezierPath(roundedRect: keyRect, cornerRadius: style.cornerRadius).fill()
            } else if let fx, fx.fx.body == .shine, let color = fx.fx.color,
                      let shine = fx.shineGeometry(in: keyRect.size), let context {
                drawPressFxShine(in: context, keyRect: keyRect, cornerRadius: style.cornerRadius,
                                 color: color, shine: shine)
            }
        }

        let voiceHint = isVoiceInputOfferedFor(
            isSpace: resolved.isSpaceKey,
            hasConfiguredLongPress: resolved.hasConfiguredLongPress
        )
        let baseSize = keyLabelSize(for: label, keySize: keyRect.size, isCharacter: resolved.isCharacterKey) * style.fontScale
        let maxLabelWidth = max(0, keyRect.width - (voiceHint ? 32 : 10))
        let font = fittedFont(for: label, size: baseSize, maxWidth: maxLabelWidth, weight: style.fontWeight)
        let foregroundProgress = fx.map { $0.swapForeground ? CGFloat(1) : 0 } ?? pressProgress
        let color = keyForegroundColor(style, pressProgress: foregroundProgress)
        if let mnemonic = activeMnemonic,
           mnemonic.topText != nil || !mnemonic.resolvedBottomLines.isEmpty {
            drawMnemonicKeyLabel(
                label,
                on: key,
                mnemonic: mnemonic,
                rect: keyRect,
                color: color,
                font: font,
                style: style
            )
            return
        }
        if let slots = key.slots, slots.hasContent, !isEnglishMode, !state.asciiMode {
            drawSlottedKeyLabel(
                label,
                on: key,
                slots: slots,
                rect: keyRect,
                color: color,
                font: font,
                style: style
            )
            if voiceHint && (slots.topRight?.isEmpty != false) {
                drawVoiceHintIcon(in: keyRect, style: style)
            }
            return
        }
        let symbol = resolved.symbolGlyph
        let topHint = config.keyHintVisible ? visibleKeyHint(key.slots?.topRight ?? key.hint, style: style) : nil
        let bottomHint = config.keyHintVisible ? visibleKeyHint(key.bottomHint, style: style) : nil
        if resolved.isKeyboardPickerIcon, let symbol {
            drawIcon(symbol, in: keyRect, color: color,
                     size: min(22 * style.fontScale, keyRect.height * 0.55, keyRect.width * 0.6), fallback: label)
        } else if let symbol {
            drawIcon(symbol, in: keyRect, color: color,
                     size: min(25 * style.fontScale, keyRect.height * 0.55, keyRect.width * 0.6), fallback: label)
        } else {
            let narrowTopHintShift: CGFloat = (topHint != nil && bottomHint == nil && keyRect.width < 34) ? 5 : 0
            let textRect = narrowTopHintShift > 0
                ? CGRect(
                    x: keyRect.minX,
                    y: keyRect.minY + narrowTopHintShift,
                    width: keyRect.width,
                    height: max(1, keyRect.height - narrowTopHintShift)
                )
                : keyRect
            drawText(label, in: textRect, color: color, font: font, alignment: .center)
        }

        if voiceHint {
            drawVoiceHintIcon(in: keyRect, style: style)
            return
        }

        guard topHint != nil || bottomHint != nil else { return }
        let baseHintSize = keyHintSize(keySize: keyRect.size) * style.hintFontScale
        let hintSize = keyRect.width < 34 ? min(baseHintSize, 8.5) : baseHintSize
        let hintFont = themedFont(size: hintSize, weight: style.fontWeight)
        if let topHint {
            // slots.topRight keeps its old right-hand place.
            let align = key.slots?.topRight == nil ? config.hintAlign : "right"
            drawKeyHint(topHint, on: key, align: align, top: true, rect: keyRect, font: hintFont, style: style)
        }
        if let bottomHint {
            drawKeyHint(bottomHint, on: key, align: config.bottomHintAlign, top: false, rect: keyRect, font: hintFont, style: style)
        }
    }

    /// The hint to draw, or nil when it is empty or a 1-char swipe hint the theme hides.
    private func visibleKeyHint(_ hint: String?, style: KeyTaoImeTheme.KeyStyle) -> String? {
        guard let hint, !hint.isEmpty, hint.count != 1 || style.swipeHintVisible else { return nil }
        return hint
    }

    static func resolvedKeyTextAndFont(
        _ text: String,
        on key: KeyTaoKeySpec,
        baseFont: UIFont
    ) -> (text: String, font: UIFont) {
        if let glyph = KeyTaoEditHintGlyphs.iconGlyph(for: text, on: key),
           let iconFont = Self.iconFont {
            return (glyph, iconFont.withSize(baseFont.pointSize))
        }
        return (text, baseFont)
    }

    static func resolvedEditTextAndFont(
        _ text: String,
        baseFont: UIFont,
        isHintOrSlot: Bool,
        isEditAction: Bool
    ) -> (text: String, font: UIFont) {
        if let glyph = KeyTaoEditHintGlyphs.resolvedGlyph(
            for: text,
            isHintOrSlot: isHintOrSlot,
            isEditAction: isEditAction
        ), let iconFont = Self.iconFont {
            return (glyph, iconFont.withSize(baseFont.pointSize))
        }
        return (text, baseFont)
    }

    private func drawKeyHint(
        _ hint: String,
        on key: KeyTaoKeySpec,
        align: String,
        top: Bool,
        rect: CGRect,
        font: UIFont,
        style: KeyTaoImeTheme.KeyStyle
    ) {
        let resolved = Self.resolvedKeyTextAndFont(hint, on: key, baseFont: font)
        let color = (hint.count == 1 ? style.swipeHintForeground : style.hintForeground).uiColor
        let inset = keyTaoKeyHintInset(cornerRadius: style.cornerRadius, keyWidth: rect.width)
        if KeyTaoIOSTextMetrics.isIconFont(resolved.font) {
            let attributes: [NSAttributedString.Key: Any] = [.font: resolved.font, .foregroundColor: color]
            let size = resolved.text.size(withAttributes: attributes)
            let x: CGFloat
            switch align {
            case "center": x = rect.midX - size.width / 2
            case "right": x = rect.maxX - size.width - inset.x
            default: x = rect.minX + inset.x
            }
            let y: CGFloat = top ? rect.minY + inset.y : rect.maxY - size.height - inset.y
            resolved.text.draw(at: CGPoint(x: x, y: y), withAttributes: attributes)
            return
        }

        let maxHintHeight = max(8, rect.height * 0.30)
        let placed = KeyTaoIOSTextMetrics.placement(for: resolved.font, boxHeight: maxHintHeight)
        let horizontalRect = CGRect(
            x: rect.minX + inset.x,
            y: rect.minY + inset.y,
            width: max(0, rect.width - inset.x * 2),
            height: max(1, rect.height - inset.y * 2)
        )
        let alignment: NSTextAlignment
        switch align {
        case "center": alignment = .center
        case "right": alignment = .right
        default: alignment = .left
        }
        let baselineY: CGFloat = top
            ? (rect.minY + inset.y + placed.metrics.inkAscent)
            : (rect.maxY - inset.y - placed.metrics.inkDescent)
        KeyTaoIOSTextMetrics.drawTextAtBaseline(
            resolved.text,
            rect: horizontalRect,
            baselineY: baselineY,
            color: color,
            font: placed.font,
            alignment: alignment
        )
    }

    private func drawSlottedKeyLabel(
        _ label: String,
        on key: KeyTaoKeySpec,
        slots: KeyTaoKeySlots,
        rect: CGRect,
        color: UIColor,
        font: UIFont,
        style: KeyTaoImeTheme.KeyStyle
    ) {
        let content = rect.insetBy(dx: 3, dy: 2.5)
        let hasTop = !(slots.topLeft?.isEmpty ?? true)
            || !(slots.topCenter?.isEmpty ?? true)
            || !(slots.topRight?.isEmpty ?? true)
        let hasCenterLeft = !(slots.centerLeft?.isEmpty ?? true)
        let hasCenterRight = !(slots.centerRight?.isEmpty ?? true)
        let hasCenterSides = hasCenterLeft || hasCenterRight
        let bottomLines = slots.resolvedBottomLines
        let hasBottom = !bottomLines.isEmpty
        let topBand = hasTop ? content.height * 0.25 : 0
        let bottomBand = hasBottom ? content.height * (hasCenterSides ? 0.25 : 0.27) : 0
        let middleTop = content.minY + topBand
        let middleHeight = max(1, content.height - topBand - bottomBand)
        let hintFontSize = hasCenterSides
            ? min(11, max(8.5, min(content.width * 0.16, content.height * 0.22))) * style.hintFontScale
            : min(10.5, keyHintSize(keySize: rect.size)) * style.hintFontScale
        let hintFont = themedFont(size: hintFontSize, weight: style.fontWeight)
        let hintColor = style.hintForeground.uiColor
        let centerRect: CGRect
        let leftRect: CGRect
        let rightRect: CGRect
        if hasCenterSides {
            let centerWidth = min(content.width * 0.48, max(middleHeight * 1.15, 24))
            centerRect = CGRect(
                x: content.midX - centerWidth / 2,
                y: middleTop,
                width: max(1, centerWidth),
                height: middleHeight
            )
            let sideWidth = min(max(1, (content.width - centerWidth) / 2), max(14, hintFontSize * 1.85))
            leftRect = CGRect(
                x: centerRect.minX - sideWidth,
                y: middleTop,
                width: sideWidth,
                height: middleHeight
            )
            rightRect = CGRect(
                x: centerRect.maxX,
                y: middleTop,
                width: sideWidth,
                height: middleHeight
            )
        } else {
            centerRect = CGRect(
                x: content.minX,
                y: middleTop,
                width: content.width,
                height: middleHeight
            )
            leftRect = .zero
            rightRect = .zero
        }
        let mainText = (slots.labelSub?.isEmpty == false) ? "\(label) \(slots.labelSub!)" : label
        func fitting(_ text: String, font: UIFont, rect: CGRect) -> UIFont {
            KeyTaoIOSTextMetrics.fittedFont(text, font: font, in: rect)
        }
        let resolvedMain = Self.resolvedKeyTextAndFont(mainText, on: key, baseFont: font)
        drawText(
            resolvedMain.text,
            in: centerRect,
            color: color,
            font: fitting(resolvedMain.text, font: resolvedMain.font, rect: centerRect),
            alignment: .center
        )
        if hasCenterLeft, let cl = slots.centerLeft {
            let r = Self.resolvedKeyTextAndFont(cl, on: key, baseFont: hintFont)
            drawText(r.text, in: leftRect, color: hintColor, font: fitting(r.text, font: r.font, rect: leftRect), alignment: .center)
        }
        if hasCenterRight, let cr = slots.centerRight {
            let r = Self.resolvedKeyTextAndFont(cr, on: key, baseFont: hintFont)
            drawText(r.text, in: rightRect, color: hintColor, font: fitting(r.text, font: r.font, rect: rightRect), alignment: .center)
        }
        if hasTop, hasCenterSides || config.keyHintVisible {
            let topRect = CGRect(x: content.minX, y: content.minY, width: content.width, height: topBand)
            if let tl = slots.topLeft, !tl.isEmpty {
                let r = Self.resolvedKeyTextAndFont(tl, on: key, baseFont: hintFont)
                drawText(r.text, in: topRect, color: hintColor, font: fitting(r.text, font: r.font, rect: topRect), alignment: .left)
            }
            if let tc = slots.topCenter, !tc.isEmpty {
                let r = Self.resolvedKeyTextAndFont(tc, on: key, baseFont: hintFont)
                drawText(r.text, in: topRect, color: hintColor, font: fitting(r.text, font: r.font, rect: topRect), alignment: .center)
            }
            if let tr = slots.topRight, !tr.isEmpty {
                let r = Self.resolvedKeyTextAndFont(tr, on: key, baseFont: hintFont)
                drawText(r.text, in: topRect, color: hintColor, font: fitting(r.text, font: r.font, rect: topRect), alignment: .right)
            }
        }
        if !bottomLines.isEmpty {
            let lineHeight = max(1, bottomBand / CGFloat(bottomLines.count))
            for (index, line) in bottomLines.enumerated() {
                let lineRect = CGRect(
                    x: content.minX,
                    y: centerRect.maxY + CGFloat(index) * lineHeight,
                    width: content.width,
                    height: lineHeight
                )
                let r = Self.resolvedKeyTextAndFont(line, on: key, baseFont: hintFont)
                drawText(r.text, in: lineRect, color: hintColor, font: fitting(r.text, font: r.font, rect: lineRect), alignment: .center)
            }
        }
    }

    private func drawMnemonicKeyLabel(
        _ label: String,
        on key: KeyTaoKeySpec,
        mnemonic: KeyTaoKeyMnemonic,
        rect: CGRect,
        color: UIColor,
        font: UIFont,
        style: KeyTaoImeTheme.KeyStyle
    ) {
        let contentRect = rect.insetBy(dx: 3, dy: 3)
        let hintFont = themedFont(size: min(10, keyHintSize(keySize: rect.size)) * style.hintFontScale, weight: style.fontWeight)
        let bottomLines = mnemonic.resolvedBottomLines
        let hintInkHeight = KeyTaoIOSTextMetrics.metrics(for: hintFont).inkHeight + 2
        let lineHeight = min(hintInkHeight, contentRect.height * 0.22)
        let bodyHeight = lineHeight * CGFloat(bottomLines.count)
        let labelRect = CGRect(
            x: contentRect.minX, y: contentRect.minY,
            width: contentRect.width * (mnemonic.topText == nil ? 1 : 0.62),
            height: contentRect.height - bodyHeight - 2
        )
        func fitting(_ text: String, font: UIFont, rect: CGRect) -> UIFont {
            KeyTaoIOSTextMetrics.fittedFont(text, font: font, in: rect)
        }
        let resolvedLabel = Self.resolvedKeyTextAndFont(label, on: key, baseFont: font)
        drawText(resolvedLabel.text, in: labelRect, color: color, font: fitting(resolvedLabel.text, font: resolvedLabel.font, rect: labelRect), alignment: .center)
        let hintColor = style.hintForeground.uiColor
        if let topText = mnemonic.topText {
            let topRect = CGRect(
                x: labelRect.maxX + 1, y: labelRect.minY,
                width: contentRect.maxX - labelRect.maxX - 1, height: min(lineHeight, labelRect.height)
            )
            let r = Self.resolvedKeyTextAndFont(topText, on: key, baseFont: hintFont)
            drawText(r.text, in: topRect, color: hintColor, font: fitting(r.text, font: r.font, rect: topRect), alignment: .center)
        }
        for (index, line) in bottomLines.enumerated() {
            let lineRect = CGRect(
                x: contentRect.minX, y: contentRect.maxY - bodyHeight + CGFloat(index) * lineHeight,
                width: contentRect.width, height: lineHeight
            )
            let r = Self.resolvedKeyTextAndFont(line, on: key, baseFont: hintFont)
            drawText(r.text, in: lineRect, color: hintColor, font: fitting(r.text, font: r.font, rect: lineRect), alignment: .center)
        }
    }

    private func drawStackKey(
        _ stack: [KeyTaoKeyStackItem],
        on key: KeyTaoKeySpec,
        style: KeyTaoImeTheme.KeyStyle,
        rect: CGRect,
        layout: KeyTaoSymbolStackLayout,
        offset: CGFloat,
        pressProgress: CGFloat,
        pressedStackIndices: Set<Int>
    ) {
        UIGraphicsGetCurrentContext()?.clip(to: rect)
        for (index, item) in stack.enumerated() {
            let pressed = pressedStackIndices.contains(index)
            let itemPressProgress = pressed ? pressProgress : 0
            var itemRect = insetKey(layout.rect(for: index, viewport: rect, offset: offset))
            guard itemRect.intersects(rect) else { continue }
            if itemPressProgress > 0, keyGlassGroup?.isHidden != false {
                itemRect.origin.y += KeyTaoIOSPressFx.sinkDepth(shadowBlur: style.shadowBlur, shadowOffsetY: style.shadowOffsetY) * itemPressProgress
            }
            // Stack items are clipped to a fractional-pixel viewport (`rect`), where CGImage blitting
            // and direct CGContext.setShadow handle fractional clip edges differently; draw uncached.
            drawKeySurface(itemRect, style: style, pressProgress: itemPressProgress, allowCache: false)

            let label = stackLabelForMode(item)
            let baseSize = keyLabelSize(for: label, keySize: itemRect.size) * style.fontScale
            let baseFont = fittedFont(for: label, size: baseSize, maxWidth: itemRect.width - 10, weight: style.fontWeight)
            let resolved = Self.resolvedKeyTextAndFont(label, on: key, baseFont: baseFont)
            let color = keyForegroundColor(style, pressProgress: itemPressProgress)
            drawText(resolved.text, in: itemRect, color: color, font: resolved.font, alignment: .center)
        }
    }

    private func drawKeySurface(
        _ rect: CGRect,
        style: KeyTaoImeTheme.KeyStyle,
        pressProgress: CGFloat,
        fx: KeyTaoIOSPressFrame? = nil,
        motionless: Bool = false,
        allowCache: Bool = true
    ) {
        let path = UIBezierPath(roundedRect: rect, cornerRadius: style.cornerRadius)
        if let fx {
            drawPressFxSurface(rect, path: path, style: style, fx: fx)
            return
        }
        if keyGlassGroup?.isHidden == false {
            if pressProgress > 0 {
                let color = style.pressedBackground.uiColor
                color.withAlphaComponent(color.cgColor.alpha * pressProgress * 0.48).setFill()
                path.fill()
            }
            return
        }
        drawSurfaceShadow(rect, pressed: pressProgress > 0, style: style, sinkAmount: motionless ? 0 : pressProgress, allowCache: allowCache)
        fillKeyFace(path, rect: rect, style: style, pressProgress: pressProgress)
        drawKeyOutline(style, rect: rect)
    }

    /// A raised key may show a cached gradient face; a pressed key stays solid (D2).
    private func fillKeyFace(_ path: UIBezierPath, rect: CGRect, style: KeyTaoImeTheme.KeyStyle, pressProgress: CGFloat) {
        if pressProgress <= 0, let stops = style.backgroundGradient, let gradient = keyGradients[stops] {
            fillGradient(gradient, stops: stops, angle: style.backgroundGradientAngle, rect: rect, path: path)
            return
        }
        keySurfaceColor(style, pressProgress: pressProgress).setFill()
        path.fill()
    }

    private func fillGradient(_ gradient: CGGradient, stops: [KeyTaoThemeColor]? = nil, angle: CGFloat?, rect: CGRect, path: UIBezierPath) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        let clampedAngle = angle.map { $0.isNaN ? 180 : min(max($0, 0), 360) } ?? 180
        let (start, end) = gradientEndpoints(angle: clampedAngle, rect: rect)
        context.saveGState()
        path.addClip()
        context.drawLinearGradient(gradient, start: start, end: end,
                                   options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        context.restoreGState()
    }

    /// The part of a cell that is drawn; the whole cell takes touches.
    private func insetKey(_ rect: CGRect) -> CGRect {
        rect.insetBy(dx: keyInset.width, dy: keyInset.height)
    }

    private func drawPressFxSurface(_ rect: CGRect, path: UIBezierPath, style: KeyTaoImeTheme.KeyStyle, fx: KeyTaoIOSPressFrame) {
        let glass = keyGlassGroup?.isHidden == false
        let fillProgress: CGFloat = fx.swapFill ? 1 : 0
        let tint = fx.fx.body == .colorCycle ? fx.fx.color : nil
        if !glass {
            let layers: [ShadowLayer]
            if fx.fx.body == .lift || fx.fx.body == .glow {
                layers = keyShadowLayers(style: style, pressAmount: fx.progress, fx: fx.fx, highlight: fx.showsHighlight)
            } else {
                layers = keyShadowLayers(
                    style: style,
                    pressAmount: fillProgress,
                    highlight: fx.showsHighlight,
                    sinkAmount: fx.sinkAmount
                )
            }
            drawShadowLayers(rect, radius: style.cornerRadius, layers: layers)
        }
        if let tint {
            colorCycleFill(tint, background: style.background.pressFxColor, fx: fx, glass: glass).setFill()
            path.fill()
        } else if !glass {
            fillKeyFace(path, rect: rect, style: style, pressProgress: fillProgress)
        }
        switch fx.fx.body {
        case .ripple:
            if let context = UIGraphicsGetCurrentContext() {
                let radius = fx.rippleRadius(in: rect)
                let color = style.pressedBackground.uiColor
                context.saveGState()
                path.addClip()
                color.withAlphaComponent(color.cgColor.alpha * fx.rippleOpacity * (glass ? 0.48 : 1)).setFill()
                UIBezierPath(ovalIn: CGRect(x: fx.origin.x - radius, y: fx.origin.y - radius,
                                            width: 2 * radius, height: 2 * radius)).fill()
                context.restoreGState()
            }
        case .outline:
            if !glass { drawKeyOutline(style, rect: rect) }
            let width = fx.outlineWidth
            if let color = fx.fx.color, width > 0, let context = UIGraphicsGetCurrentContext() {
                let inset = width / 2
                let outline = UIBezierPath(roundedRect: rect.insetBy(dx: inset, dy: inset),
                                           cornerRadius: max(0, style.cornerRadius - inset))
                context.saveGState()
                path.addClip()
                UIColor(red: color.red, green: color.green, blue: color.blue, alpha: color.alpha).setStroke()
                outline.lineWidth = width
                outline.stroke()
                context.restoreGState()
            }
            return
        default:
            break
        }
        if !glass { drawKeyOutline(style, rect: rect) }
    }

    private func drawPressFxShine(
        in context: CGContext, keyRect: CGRect, cornerRadius: CGFloat,
        color: KeyTaoIOSPressFx.Color, shine: KeyTaoIOSPressFrame.ShineGeometry
    ) {
        let clear = UIColor(red: color.red, green: color.green, blue: color.blue, alpha: 0).cgColor
        let peak = UIColor(red: color.red, green: color.green, blue: color.blue,
                           alpha: color.alpha * shine.peakAlpha).cgColor
        let locations: [CGFloat] = [0, 0.5, 1]
        guard let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: [clear, peak, clear] as CFArray,
            locations: locations
        ) else { return }
        context.saveGState()
        UIBezierPath(roundedRect: keyRect, cornerRadius: cornerRadius).addClip()
        context.translateBy(x: keyRect.minX + shine.centerX, y: keyRect.midY)
        context.concatenate(CGAffineTransform(a: 1, b: 0, c: shine.skewX, d: 1, tx: 0, ty: 0))
        context.clip(to: shine.rect)
        context.drawLinearGradient(
            gradient,
            start: CGPoint(x: shine.rect.minX, y: 0),
            end: CGPoint(x: shine.rect.maxX, y: 0),
            options: []
        )
        context.restoreGState()
    }

    private func colorCycleFill(_ color: KeyTaoIOSPressFx.Color, background: KeyTaoIOSPressFx.Color,
                                fx: KeyTaoIOSPressFrame, glass: Bool) -> UIColor {
        let source = UIColor(red: color.red, green: color.green, blue: color.blue, alpha: color.alpha)
        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        source.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: nil)
        let rotated = (hue + CGFloat(47 * fx.pressCounter) / 360).truncatingRemainder(dividingBy: 1)
        let tint = UIColor(hue: rotated, saturation: saturation, brightness: brightness, alpha: color.alpha)
        let mix = fx.colorCycleMix
        if glass { return tint.withAlphaComponent(color.alpha * (1 - mix) * 0.48) }
        if mix == 0 { return tint }
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        tint.getRed(&red, green: &green, blue: &blue, alpha: nil)
        return UIColor(red: red + (background.red - red) * mix,
                       green: green + (background.green - green) * mix,
                       blue: blue + (background.blue - blue) * mix,
                       alpha: color.alpha + (background.alpha - color.alpha) * mix)
    }

    private func keySurfaceColor(_ style: KeyTaoImeTheme.KeyStyle, pressProgress: CGFloat) -> UIColor {
        return (pressProgress > 0 ? style.pressedBackground : style.background).uiColor
    }

    private var isTemporaryEnglishActive: Bool {
        guard !state.asciiMode, !isEnglishMode, !state.isPackageSwitcher else {
            return false
        }
        let panelPreedit = state.candidatePanel.preedit ?? ""
        let preedit = panelPreedit.isEmpty ? state.preedit : panelPreedit
        guard let first = preedit.unicodeScalars.first,
              first.value >= 0x41 && first.value <= 0x5A else {
            return false
        }
        return preedit.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value <= 0x7E }
    }

    private var isShiftKeyHighlighted: Bool {
        shiftState != .off || isTemporaryEnglishActive
    }

    private func drawShiftStateDecoration(_ key: KeyTaoKeySpec, rect: CGRect, style: KeyTaoImeTheme.KeyStyle) {
        let temporaryEnglish = isTemporaryEnglishActive
        guard actionForMode(key).type == KeyTaoCommandType.shift,
              shiftState != .off || temporaryEnglish else {
            return
        }
        // A theme without borders still has to show the lock.
        let color = (style.borderColor.alpha > 0 ? style.borderColor : style.foreground).uiColor
        if shiftState == .once || (shiftState == .off && temporaryEnglish) {
            color.setStroke()
            let outline = UIBezierPath(
                roundedRect: rect.insetBy(dx: 1.5, dy: 1.5),
                cornerRadius: style.cornerRadius
            )
            outline.lineWidth = style.borderWidth
            outline.stroke()
        }
        if shiftState == .locked || temporaryEnglish {
            color.setFill()
            let barWidth = rect.width * 0.36
            let barHeight: CGFloat = 2.5
            let bar = CGRect(
                x: rect.midX - barWidth / 2,
                y: rect.maxY - 7,
                width: barWidth,
                height: barHeight
            )
            UIBezierPath(roundedRect: bar, cornerRadius: barHeight / 2).fill()
        }
    }

    private func drawKeyFeedbackOverlays(in dirtyRect: CGRect) {
        feedbackOverlayState.didDraw(rect: dirtyRect, currentRect: currentFeedbackOverlayRect())
        guard !candidatePanelExpanded else { return }
        for touch in activeTouches.values {
            if let panel = touch.alternatePanel {
                guard dirtyRect.intersects(alternatePanelDrawingBounds(panel.rect)) else { continue }
                drawAlternatePanel(panel)
            } else if let text = previewText(for: touch) {
                guard dirtyRect.intersects(bubbleDrawingBounds(keyPreviewRect(for: touch.key))) else { continue }
                drawKeyPreview(for: touch.key, text: text, isEditAction: previewIsEditAction(for: touch))
            }
        }
    }

    private func previewIsEditAction(for touch: ActiveTouch) -> Bool {
        let deltaX = touch.keyIndex == touch.originKeyIndex ? touch.currentTouchPoint.x - touch.touchStart.x : 0
        let deltaY = touch.currentTouchPoint.y - touch.touchStart.y
        let direction = keyTaoSwipeDirection(
            dx: deltaX,
            dy: deltaY,
            threshold: config.swipeThresholdDp,
            horizontalEnabled: horizontalSwipeEnabled(touch.originKey.spec)
        )
        let key = direction != .tap ? touch.originKey : touch.key
        return resolveCommand(key.spec, deltaX: deltaX, deltaY: deltaY)?.type == KeyTaoCommandType.edit
    }

    private func slotPreviewText(for direction: KeyTaoSwipeDirection, key: KeyTaoKeySpec) -> String? {
        guard horizontalSwipeEnabled(key) else { return nil }
        return key.fourWaySlotPreviewText(for: direction, english: isEnglishMode || state.asciiMode)
    }

    private func previewText(for touch: ActiveTouch) -> String? {
        guard config.keyPreviewEnabled,
              touch.key.role == .key,
              !touch.longPressConsumed,
              !keyboardDragging,
              !functionPanelActive else {
            return nil
        }
        // As on release: left/right only while the touch is still on the key it started on.
        let horizontalEnabled = horizontalSwipeEnabled(touch.originKey.spec)
        let deltaX = touch.keyIndex == touch.originKeyIndex ? touch.currentTouchPoint.x - touch.touchStart.x : 0
        let deltaY = touch.currentTouchPoint.y - touch.touchStart.y
        let direction = keyTaoSwipeDirection(
            dx: deltaX,
            dy: deltaY,
            threshold: config.swipeThresholdDp,
            horizontalEnabled: horizontalEnabled
        )
        let swiping = direction != .tap
        let key = swiping ? touch.originKey : touch.key
        let command = resolveCommand(key.spec, deltaX: deltaX, deltaY: deltaY)
        let isEditIconPreview = command?.type == KeyTaoCommandType.edit
            && KeyTaoEditHintGlyphs.iconGlyph(for: displayLabel(key.spec)) != nil
        guard isCharacterKey(key.spec) || isEditIconPreview else {
            return nil
        }
        if !swiping {
            if !horizontalEnabled {
                let retainedRect = key.rect.insetBy(
                    dx: -KeyTaoIMEInteractionTuning.slideRetargetHysteresis,
                    dy: -KeyTaoIMEInteractionTuning.slideRetargetHysteresis
                )
                guard retainedRect.contains(touch.currentTouchPoint) else {
                    return nil
                }
            }
        } else if (direction == .up || direction == .down),
                  !key.rect.contains(touch.currentTouchPoint),
                  !keyTaoAcceptsVerticalSwipeRelease(
                      dx: touch.currentTouchPoint.x - touch.touchStart.x,
                      dy: deltaY,
                      keyWidth: key.rect.width,
                      minHorizontalLimit: 16
                  ) {
            return nil
        }
        guard let command else { return nil }
        if command.type == KeyTaoCommandType.edit {
            let candidate = displayLabel(key.spec)
            return KeyTaoEditHintGlyphs.iconGlyph(for: candidate) != nil ? candidate : nil
        }
        guard [
            KeyTaoCommandType.input,
            KeyTaoCommandType.directInput,
            KeyTaoCommandType.rimeInput,
        ].contains(command.type) else {
            return nil
        }
        if direction == .tap {
            let label = displayLabel(key.spec)
            return label.isEmpty ? command.value : label
        }
        if let slotLabel = slotPreviewText(for: direction, key: key.spec) {
            return slotLabel
        }
        return command.value?.isEmpty == false ? command.value : displayLabel(key.spec)
    }

    private func keyDrawingBounds(_ rect: CGRect) -> CGRect {
        rect.insetBy(dx: -keyDrawingPadding.width, dy: -keyDrawingPadding.height)
    }

    private func bubbleDrawingBounds(_ rect: CGRect) -> CGRect {
        rect.insetBy(dx: -bubbleDrawingPadding.width, dy: -bubbleDrawingPadding.height)
    }

    private func invalidateKeyTouchFeedback(_ touch: ActiveTouch) {
        setNeedsDisplay(keyDrawingBounds(touch.key.rect))
        syncFeedbackOverlay()
    }

    private func keyPreviewRect(for key: KeyRect) -> CGRect {
        let margin = Self.keyPreviewMargin
        let look = theme.mobile.keyboard.bubble
        let width = Self.clamped(look?.width, 0...96)
        let height = Self.clamped(look?.height, 0...96)
        let bubbleWidth = min(
            width > 0 ? width : max(Self.keyPreviewMinimumWidth, key.rect.width * 1.08),
            max(CGFloat(1), bounds.width - margin * 2)
        )
        let bubbleHeight = height > 0 ? height : max(
            Self.keyPreviewMinimumHeight,
            min(Self.keyPreviewMaximumHeight, key.rect.height * 1.12)
        )
        let gap = look.map { Self.clamped($0.gap, -12...16) } ?? -Self.keyPreviewKeyOverlap
        let left = max(margin, min(bounds.width - margin - bubbleWidth, key.rect.midX - bubbleWidth / 2))
        let top = max(margin, insetKey(key.rect).minY - bubbleHeight - gap)
        return CGRect(x: left, y: top, width: bubbleWidth, height: bubbleHeight)
    }

    private func drawKeyPreview(for key: KeyRect, text: String, isEditAction: Bool = false) {
        let bubble = keyPreviewRect(for: key)
        let style = resolvedKeyStyle(key.spec, selected: isActiveKey(key.spec))
        let look = theme.mobile.keyboard.bubble
        if let look {
            drawBubbleSurface(bubble, look: look)
        } else {
            drawSurfaceShadow(bubble, pressed: true, style: style)
            let bubblePath = UIBezierPath(roundedRect: bubble, cornerRadius: style.cornerRadius)
            if style.pressedBackground.alpha < 255 {
                theme.mobile.keyboard.pageBackground.uiColor.withAlphaComponent(1).setFill()
                bubblePath.fill()
            }
            style.pressedBackground.uiColor.setFill()
            bubblePath.fill()
            style.borderColor.uiColor.setStroke()
            let border = UIBezierPath(roundedRect: bubble, cornerRadius: style.cornerRadius)
            border.lineWidth = style.borderWidth
            border.stroke()
        }
        let size = look?.fontSize ?? Self.keyPreviewTextSize * style.fontScale
        let baseFont = themedFont(size: size, weight: style.fontWeight)
        let resolved = Self.resolvedKeyTextAndFont(text, on: key.spec, baseFont: baseFont)
        let fitted = KeyTaoIOSTextMetrics.isIconFont(resolved.font)
            ? resolved.font
            : KeyTaoIOSTextMetrics.fittedFont(resolved.text, font: resolved.font, in: bubble.insetBy(dx: 4, dy: 4))
        drawText(
            resolved.text,
            in: bubble,
            color: (look?.foreground ?? style.pressedForeground).uiColor,
            font: fitted,
            alignment: .center
        )
    }

    private func drawBubbleSurface(_ rect: CGRect, look: KeyTaoImeTheme.Mobile.Keyboard.Bubble) {
        let radius = min(Self.clamped(look.cornerRadius, 0...64), min(rect.width, rect.height) / 2)
        drawShadowLayers(rect, radius: radius, layers: bubbleShadows)
        let path = UIBezierPath(roundedRect: rect, cornerRadius: radius)
        let needsOpaqueBacking = look.backgroundGradient?.contains(where: { $0.alpha < 255 })
            ?? (look.background.alpha < 255)
        if needsOpaqueBacking {
            theme.mobile.keyboard.pageBackground.uiColor.withAlphaComponent(1).setFill()
            path.fill()
        }
        if let stops = look.backgroundGradient, let gradient = keyGradients[stops] {
            fillGradient(gradient, angle: look.backgroundGradientAngle, rect: rect, path: path)
        } else {
            look.background.uiColor.setFill()
            path.fill()
        }
        guard look.borderColor.alpha > 0 else { return }
        look.borderColor.uiColor.setStroke()
        let border = UIBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: radius)
        border.lineWidth = 1
        border.stroke()
    }

    private func drawAlternatePanel(_ panel: AlternatePanel) {
        let style = theme.mobile.keyboard.key
        let popupDuration = theme.mobile.keyboard.resolvedPopupEnterDuration
        let rawProgress: CGFloat = (UIAccessibility.isReduceMotionEnabled || popupDuration <= 0)
            ? 1
            : CGFloat(min(1, max(0, (CACurrentMediaTime() - panel.openedAt) / popupDuration)))
        let eased = KeyTaoMotion.easeOut(rawProgress)
        let context = UIGraphicsGetCurrentContext()
        if let context, eased < 0.999 {
            let scale = 0.90 + 0.10 * eased
            let translateY = 6 * (1 - eased)
            context.saveGState()
            context.setAlpha(0.15 + 0.85 * eased)
            context.translateBy(x: panel.rect.midX, y: panel.rect.maxY + translateY)
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: -panel.rect.midX, y: -panel.rect.maxY)
        }
        drawSurfaceShadow(panel.rect, pressed: false, style: style)
        theme.mobile.keyboard.pageBackground.uiColor.withAlphaComponent(1).setFill()
        UIBezierPath(roundedRect: panel.rect, cornerRadius: style.cornerRadius).fill()
        let itemWidth = panel.rect.width / CGFloat(panel.options.count)
        for (index, option) in panel.options.enumerated() {
            let item = CGRect(
                x: panel.rect.minX + itemWidth * CGFloat(index),
                y: panel.rect.minY,
                width: itemWidth,
                height: panel.rect.height
            )
            if panel.selectedIndex == index {
                let highlight = item.insetBy(dx: 2, dy: 2)
                style.pressedBackground.uiColor.setFill()
                UIBezierPath(roundedRect: highlight, cornerRadius: max(4, style.cornerRadius - 2)).fill()
            }
            let labelRect = item.insetBy(dx: min(6, itemWidth / 4), dy: 0)
            let baseFont = fittedFont(
                for: option.label,
                size: Self.alternatePanelTextSize * style.fontScale,
                maxWidth: labelRect.width,
                weight: style.fontWeight
            )
            let optionKey = KeyTaoKeySpec(label: option.label, action: option.command)
            let resolved = Self.resolvedKeyTextAndFont(option.label, on: optionKey, baseFont: baseFont)
            drawText(
                resolved.text,
                in: labelRect,
                color: panel.selectedIndex == index
                    ? style.pressedForeground.uiColor
                    : style.foreground.uiColor,
                font: resolved.font,
                alignment: .center
            )
        }
        style.borderColor.uiColor.setStroke()
        let border = UIBezierPath(roundedRect: panel.rect, cornerRadius: style.cornerRadius)
        border.lineWidth = style.borderWidth
        border.stroke()
        if let context, eased < 0.999 {
            context.restoreGState()
        }
    }

    private func drawKeyOutline(_ style: KeyTaoImeTheme.KeyStyle, rect: CGRect) {
        guard style.borderWidth > 0 else { return }
        let outline = rect.insetBy(dx: style.borderWidth / 2, dy: style.borderWidth / 2)
        let path = UIBezierPath(roundedRect: outline, cornerRadius: style.cornerRadius)
        path.lineWidth = style.borderWidth
        style.borderColor.uiColor.setStroke()
        path.stroke()
    }

    private func drawSurfaceShadow(
        _ rect: CGRect,
        pressed: Bool,
        cornerRadius: CGFloat? = nil,
        style: KeyTaoImeTheme.KeyStyle? = nil,
        sinkAmount: CGFloat = 0,
        allowCache: Bool = true
    ) {
        let style = style ?? theme.mobile.keyboard.key
        let layers = keyShadowLayers(style: style, pressAmount: pressed ? 1 : 0, highlight: !pressed, sinkAmount: sinkAmount)
        drawShadowLayers(rect, radius: cornerRadius ?? style.cornerRadius, layers: layers, allowCache: allowCache)
    }

    /// Renderers re-clamp, because compiled mobile JSON is merged in verbatim.
    private static func clamped(_ value: CGFloat?, _ range: ClosedRange<CGFloat>) -> CGFloat {
        guard let value, !value.isNaN else { return 0 }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    private func keyShadowLayers(
        style: KeyTaoImeTheme.KeyStyle, pressAmount: CGFloat, fx: KeyTaoIOSPressFx? = nil, highlight: Bool,
        sinkAmount: CGFloat = 0
    ) -> [ShadowLayer] {
        let pressed = fx == nil && pressAmount > 0
        let color = pressed ? style.pressedShadowColor ?? style.shadowColor : style.shadowColor
        let dx = Self.clamped(style.shadowOffsetX, -4...4)
        let blur = style.shadowBlur ?? 0
        let hard = KeyTaoIOSPressFx.hardShadowSink(
            offsetX: dx,
            offsetY: style.shadowOffsetY,
            blur: blur,
            sinkAmount: sinkAmount
        )
        var layers: [ShadowLayer] = hard.visible
            ? [ShadowLayer(color: color, offsetX: hard.offsetX, offsetY: hard.offsetY, blur: blur)]
            : []
        if highlight, let lit = style.highlightColor {
            // Below the shadow, as in the preview.
            let x = Self.clamped(style.highlightOffsetX, -4...4)
            let y = Self.clamped(style.highlightOffsetY, -4...4)
            layers.insert(ShadowLayer(color: lit, offsetX: x, offsetY: y, blur: Self.clamped(style.highlightBlur, 0...8)), at: 0)
        }
        guard pressAmount > 0 else { return layers }
        if fx?.body == .lift {
            let lift = KeyTaoThemeColor(red: 0, green: 0, blue: 0, alpha: 64)
            return layers + [ShadowLayer(color: lift, offsetY: 3 * pressAmount, blur: 6)]
        }
        if fx?.body == .glow, let glow = fx?.color {
            let color = KeyTaoThemeColor(red: Int((255 * glow.red).rounded()), green: Int((255 * glow.green).rounded()),
                                         blue: Int((255 * glow.blue).rounded()), alpha: Int((255 * glow.alpha).rounded()))
            return layers + [ShadowLayer(color: color, offsetY: 0, blur: 8, opacity: pressAmount)]
        }
        return layers
    }

    private func drawShadowLayers(_ rect: CGRect, radius: CGFloat, layers: [ShadowLayer], allowCache: Bool = true) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        let baseScale = activeDrawBackingScale ?? max(traitCollection.displayScale, 1)
        let unscaledCtm = abs(context.ctm.a - baseScale) < 1e-4
            && abs(context.ctm.b) < 1e-4
            && abs(context.ctm.c) < 1e-4
            && abs(abs(context.ctm.d) - baseScale) < 1e-4
        let offscreenShift: CGFloat = 10000
        for layer in layers where layer.offsetX != 0 || layer.offsetY != 0 || layer.blur > 0 {
            var color = layer.color.uiColor
            if layer.opacity != 1 { color = color.withAlphaComponent(color.cgColor.alpha * layer.opacity) }
            guard color.cgColor.alpha > 0 else { continue }
            if allowCache, unscaledCtm, !Self.bypassDrawCachesForTesting, layer.blur > 0, rect.width > 0, rect.height > 0 {
                let scale = currentDrawingScale(in: context)
                let spread = ceil(2 * layer.blur) + 1
                let padLeft = ceil(max(0, -layer.offsetX)) + spread
                let padRight = ceil(max(0, layer.offsetX)) + spread
                let padTop = ceil(max(0, -layer.offsetY)) + spread
                let padBottom = ceil(max(0, layer.offsetY)) + spread
                let rawOriginX = rect.minX - padLeft
                let rawOriginY = rect.minY - padTop
                let snappedPxX = Int(floor(rawOriginX * scale))
                let snappedPxY = Int(floor(rawOriginY * scale))
                let snappedX = CGFloat(snappedPxX) / scale
                let snappedY = CGFloat(snappedPxY) / scale
                let subX = rawOriginX - snappedX
                let subY = rawOriginY - snappedY
                let key = ShadowCacheKey(
                    widthMilliPx: Int((rect.width * scale * 1024).rounded()),
                    heightMilliPx: Int((rect.height * scale * 1024).rounded()),
                    subXMilliPx: Int((subX * scale * 1024).rounded()),
                    subYMilliPx: Int((subY * scale * 1024).rounded()),
                    radius: radius,
                    color: layer.color,
                    offsetX: layer.offsetX,
                    offsetY: layer.offsetY,
                    blur: layer.blur,
                    opacity: layer.opacity,
                    scale: scale
                )
                let cached: CachedShadowImage?
                if let hit = shadowImageCache[key] {
                    cached = hit
                } else {
                    let canvasPxW = max(1, Int(ceil((rect.width + padLeft + padRight + subX) * scale)))
                    let canvasPxH = max(1, Int(ceil((rect.height + padTop + padBottom + subY) * scale)))
                    let canvasSize = CGSize(
                        width: CGFloat(canvasPxW) / scale,
                        height: CGFloat(canvasPxH) / scale
                    )
                    let localRect = CGRect(x: padLeft + subX, y: padTop + subY, width: rect.width, height: rect.height)
                    let localShadow = localRect.offsetBy(dx: layer.offsetX, dy: layer.offsetY)
                    if let img = Self.renderUIKitCGImage(size: canvasSize, opaque: false, scale: scale, draw: { ctx in
                        let body = UIBezierPath(roundedRect: localRect, cornerRadius: radius)
                        let outside = UIBezierPath(rect: localRect.union(localShadow).insetBy(dx: -2 * layer.blur, dy: -2 * layer.blur))
                        outside.append(body)
                        outside.usesEvenOddFillRule = true
                        ctx.saveGState()
                        outside.addClip()
                        // Cast the shadow from an offscreen-shifted body so only the blurred
                        // shadow renders inside `outside`, avoiding opaque body-edge bleed
                        // along the anti-aliased clip boundary and making cached/uncached bit-exact.
                        ctx.setShadow(
                            offset: CGSize(width: layer.offsetX + offscreenShift, height: layer.offsetY),
                            blur: layer.blur,
                            color: color.cgColor
                        )
                        ctx.translateBy(x: -offscreenShift, y: 0)
                        color.withAlphaComponent(1).setFill()
                        body.fill()
                        ctx.restoreGState()
                    }) {
                        let entry = CachedShadowImage(
                            image: img,
                            width: CGFloat(img.width) / scale,
                            height: CGFloat(img.height) / scale
                        )
                        if shadowImageCache.count >= Self.maxShadowImageCacheEntries {
                            shadowImageCache.removeAll(keepingCapacity: true)
                        }
                        shadowImageCache[key] = entry
                        cached = entry
                    } else {
                        cached = nil
                    }
                }
                if let cached {
                    context.saveGState()
                    context.interpolationQuality = .none
                    let drawRect = CGRect(
                        x: snappedX,
                        y: snappedY,
                        width: cached.width,
                        height: cached.height
                    )
                    Self.drawFlippedCGImage(cached.image, in: drawRect, context: context)
                    context.restoreGState()
                    continue
                }
            }
            let shadow = rect.offsetBy(dx: layer.offsetX, dy: layer.offsetY)
            let body = UIBezierPath(roundedRect: rect, cornerRadius: radius)
            let outside = UIBezierPath(rect: rect.union(shadow).insetBy(dx: -2 * layer.blur, dy: -2 * layer.blur))
            outside.append(body)
            outside.usesEvenOddFillRule = true
            context.saveGState()
            outside.addClip()
            if layer.blur > 0 {
                if unscaledCtm {
                    context.setShadow(
                        offset: CGSize(width: layer.offsetX + offscreenShift, height: layer.offsetY),
                        blur: layer.blur,
                        color: color.cgColor
                    )
                    context.translateBy(x: -offscreenShift, y: 0)
                } else {
                    context.setShadow(offset: CGSize(width: layer.offsetX, height: layer.offsetY), blur: layer.blur, color: color.cgColor)
                }
                color.withAlphaComponent(1).setFill()
                body.fill()
            } else {
                color.setFill()
                UIBezierPath(roundedRect: shadow, cornerRadius: radius).fill()
            }
            context.restoreGState()
        }
    }

    private func drawText(_ text: String, in rect: CGRect, color: UIColor, size: CGFloat, weight: KeyTaoThemeFontWeight, alignment: NSTextAlignment) {
        drawText(text, in: rect, color: color, font: themedFont(size: size, weight: weight), alignment: alignment)
    }

    private func drawText(_ text: String, in rect: CGRect, color: UIColor, font: UIFont, alignment: NSTextAlignment) {
        KeyTaoIOSTextMetrics.drawText(text, in: rect, color: color, font: font, alignment: alignment)
    }

    private func drawTruncatedText(
        _ text: String,
        in rect: CGRect,
        color: UIColor,
        size: CGFloat,
        weight: KeyTaoThemeFontWeight? = nil,
        alignment: NSTextAlignment,
        lineBreakMode: NSLineBreakMode = .byTruncatingTail
    ) {
        let font = themedFont(size: size, weight: weight ?? theme.font.weight)
        KeyTaoIOSTextMetrics.drawText(
            text,
            in: rect,
            color: color,
            font: font,
            alignment: alignment,
            truncation: lineBreakMode
        )
    }

    private func drawInlineText(
        _ text: String,
        x: CGFloat,
        centerY: CGFloat,
        color: UIColor,
        size: CGFloat,
        weight: KeyTaoThemeFontWeight,
        maxHeight: CGFloat? = nil
    ) -> CGFloat {
        let font = themedFont(size: size, weight: weight)
        let height = maxHeight ?? max(1, KeyTaoIOSTextMetrics.metrics(for: font).requiredBoxHeight(forPointSize: size))
        let rect = CGRect(x: x, y: centerY - height / 2, width: 0, height: height)
        return KeyTaoIOSTextMetrics.drawText(text, in: rect, color: color, font: font, alignment: .left)
    }

    private func keyboardLayout() -> (keys: [KeyRect], categorized: Bool) {
        let rows = activeRows()
        guard !rows.isEmpty, bounds.width > 0, bounds.height > 0 else {
            activeRowVerticalGap = nil
            return ([], false)
        }
        let categorized = usesCategorizedSymbolKeyboard(rows)
        let ignoreGaps = categorized
        let top = keyboardTop()
        let bottom = keyboardBottom()
        let horizontalGap = keyboardHorizontalGap()
        let verticalGapFloor = keyboardVerticalGap()
        let availableHeight = max(0, bottom - top)
        let screenBounds = window?.windowScene?.screen.bounds ?? UIScreen.main.bounds
        let compactLandscape = layoutPresentation.mode == .full
            && traitCollection.userInterfaceIdiom == .phone
            && traitCollection.verticalSizeClass == .compact
            && screenBounds.width > screenBounds.height
        var next: [KeyRect] = []
        let maximumRowWidth = max(1, bounds.width - keyboardOuterInset() * 2)
        let referenceUnitWidth = keyboardReferenceUnitWidth(rows: rows, horizontalGap: horizontalGap, ignoreGaps: ignoreGaps)

        func appendSplitRow(
            _ row: [KeyTaoKeySpec],
            rowIndex: Int,
            y: CGFloat,
            rowHeight: CGFloat,
            sticky: Bool,
            hasLeadingSpans: Bool
        ) -> Bool {
            guard layoutPresentation.mode == .split,
                  layerMode == .letters,
                  rowIndex < rows.count - 1,
                  row.count >= 7,
                  !hasLeadingSpans,
                  row.allSatisfy({ keyRowSpan($0) == 1 }) else {
                return false
            }
            let splitIndex = (row.count + 1) / 2
            let leftKeys = Array(row[..<splitIndex])
            let rightKeys = Array(row[splitIndex...])
            let centerGap = min(96, max(52, bounds.width * 0.10))
            let groupAvailableWidth = max(1, (maximumRowWidth - centerGap) / 2)
            let referenceWeight = max(
                rowPlaceWeight(leftKeys, ignoreGaps: ignoreGaps),
                rowPlaceWeight(rightKeys, ignoreGaps: ignoreGaps)
            )
            let referenceCount = max(leftKeys.count, rightKeys.count)
            let referenceGapWidth = horizontalGap * CGFloat(max(0, referenceCount - 1))
            let unitWidth = max(1, (groupAvailableWidth - referenceGapWidth) / referenceWeight)

            func appendGroup(_ keys: [KeyTaoKeySpec], startX: CGFloat) {
                var x = startX
                for key in keys {
                    let gapLeft = keyGapLeft(key, ignoreGaps: ignoreGaps)
                    let gapRight = keyGapRight(key, ignoreGaps: ignoreGaps)
                    let width = unitWidth * keyWeight(key)
                    let rect = CGRect(x: x + unitWidth * gapLeft, y: y, width: width, height: rowHeight)
                    next.append(KeyRect(spec: key, rect: rect, sticky: sticky))
                    x = rect.maxX + unitWidth * gapRight + horizontalGap
                }
            }

            let rightWidth = unitWidth * rowPlaceWeight(rightKeys, ignoreGaps: ignoreGaps)
                + horizontalGap * CGFloat(max(0, rightKeys.count - 1))
            appendGroup(leftKeys, startX: keyboardOuterInset())
            appendGroup(rightKeys, startX: bounds.width - keyboardOuterInset() - rightWidth)
            return true
        }

        func appendRows(
            _ layoutRows: [[KeyTaoKeySpec]],
            rowIndexOffset: Int,
            startY: CGFloat,
            rowHeight: CGFloat,
            verticalGap: CGFloat,
            sticky: Bool,
            rowHeights: [CGFloat]? = nil
        ) {
            var y = startY
            var activeLeadingSpans: [ActiveRowSpan] = []
            var activeTrailingSpans: [ActiveRowSpan] = []
            for (localRowIndex, row) in layoutRows.enumerated() {
                let rowIndex = rowIndexOffset + localRowIndex
                let currentRowHeight = rowHeights?[localRowIndex] ?? rowHeight
                let remainingRowSlots = max(1, layoutRows.count - localRowIndex)
                guard !row.isEmpty else {
                    activeLeadingSpans = advanceRowSpans(activeLeadingSpans)
                    activeTrailingSpans = advanceRowSpans(activeTrailingSpans)
                    y += currentRowHeight + verticalGap
                    continue
                }
                let hasActiveSpans = !activeLeadingSpans.isEmpty || !activeTrailingSpans.isEmpty
                if appendSplitRow(
                    row,
                    rowIndex: rowIndex,
                    y: y,
                    rowHeight: currentRowHeight,
                    sticky: sticky,
                    hasLeadingSpans: hasActiveSpans
                ) {
                    activeLeadingSpans = advanceRowSpans(activeLeadingSpans)
                    activeTrailingSpans = advanceRowSpans(activeTrailingSpans)
                    y += currentRowHeight + verticalGap
                    continue
                }
                let leadingWeight = activeLeadingSpans.reduce(CGFloat(0)) { $0 + $1.weight }
                let trailingWeight = activeTrailingSpans.reduce(CGFloat(0)) { $0 + $1.weight }
                let splitsGlobe = splitsFirstSlotWithGlobe(row, hasTrailingSpans: !activeTrailingSpans.isEmpty)
                let layoutKeys = splitsGlobe ? Array(row.dropFirst()) : row
                let ownRowWeight = rowPlaceWeight(layoutKeys, ignoreGaps: ignoreGaps)
                let totalWeight = max(1, leadingWeight + ownRowWeight + trailingWeight)
                let effectiveKeyCount = activeLeadingSpans.count + layoutKeys.count + activeTrailingSpans.count
                let isCategoryRow = categorized && rowIndex == 0
                let rowGap = isCategoryRow && maximumRowWidth >= CGFloat(effectiveKeyCount) * 44
                    ? min(horizontalGap, max(0, (maximumRowWidth - CGFloat(effectiveKeyCount) * 44) / CGFloat(max(1, effectiveKeyCount - 1))))
                    : horizontalGap
                let gapWidth = rowGap * CGFloat(max(0, effectiveKeyCount - 1))
                let isEmojiBody = isEmojiLayer && !sticky
                let emojiColumns = CGFloat(max(1, rows.dropFirst().dropLast().map(\.count).max() ?? 1))
                let rowWidth = isEmojiBody
                    ? (maximumRowWidth - horizontalGap * (emojiColumns - 1)) / emojiColumns * totalWeight + gapWidth
                    : keyboardRowWidth(
                    layoutKeys,
                    rowIndex: rowIndex,
                    rows: rows,
                    referenceUnitWidth: referenceUnitWidth,
                    horizontalGap: rowGap,
                    maximumRowWidth: maximumRowWidth,
                    effectiveKeyCount: effectiveKeyCount,
                    effectiveWeight: totalWeight,
                    hasActiveLeadingSpans: hasActiveSpans
                )
                let fallbackUnitWidth = max(1, (rowWidth - gapWidth) / totalWeight)
                let leadingReserved = activeLeadingSpans.reduce(CGFloat(0)) {
                    $0 + ($1.reservedWidth ?? (fallbackUnitWidth * $1.weight)) + rowGap
                }
                let trailingReserved = activeTrailingSpans.reduce(CGFloat(0)) {
                    $0 + ($1.reservedWidth ?? (fallbackUnitWidth * $1.weight)) + rowGap
                }
                let ownGapWidth = rowGap * CGFloat(max(0, layoutKeys.count - 1))
                let ownAvailableWidth = max(1, rowWidth - leadingReserved - trailingReserved)
                let unitWidth = hasActiveSpans
                    ? max(1, (ownAvailableWidth - ownGapWidth) / ownRowWeight)
                    : fallbackUnitWidth
                var x = (isEmojiBody ? (bounds.width - maximumRowWidth) / 2 : (bounds.width - rowWidth) / 2) + leadingReserved
                var leadingCount = 0
                for key in row {
                    if min(keyRowSpan(key), remainingRowSlots) > 1 {
                        leadingCount += 1
                    } else {
                        break
                    }
                }
                var trailingStart = row.count
                while trailingStart > leadingCount && min(keyRowSpan(row[trailingStart - 1]), remainingRowSlots) > 1 {
                    trailingStart -= 1
                }
                var nextLeadingSpans: [ActiveRowSpan] = []
                var nextTrailingSpans: [ActiveRowSpan] = []
                let startKeyIndex: Int
                if splitsGlobe {
                    let globeKey = row[0]
                    let pairedKey = row[1]
                    let gapLeft = keyGapLeft(pairedKey, ignoreGaps: ignoreGaps)
                    let gapRight = keyGapRight(pairedKey, ignoreGaps: ignoreGaps)
                    let slotWidth = unitWidth * keyWeight(pairedKey)
                    let slotX = x + unitWidth * gapLeft
                    let innerGap = min(rowGap, max(0, slotWidth - 2))
                    let globeWidth = (slotWidth - innerGap) / 2
                    let pairedWidth = max(1, slotWidth - globeWidth - innerGap)
                    next.append(KeyRect(
                        spec: globeKey,
                        rect: CGRect(x: slotX, y: y, width: globeWidth, height: currentRowHeight),
                        sticky: sticky
                    ))
                    next.append(KeyRect(
                        spec: pairedKey,
                        rect: CGRect(x: slotX + globeWidth + innerGap, y: y, width: pairedWidth, height: currentRowHeight),
                        sticky: sticky
                    ))
                    x = slotX + slotWidth + unitWidth * gapRight + rowGap
                    startKeyIndex = 2
                } else {
                    startKeyIndex = 0
                }
                for keyIndex in startKeyIndex..<row.count {
                    let key = row[keyIndex]
                    let gapLeft = keyGapLeft(key, ignoreGaps: ignoreGaps)
                    let gapRight = keyGapRight(key, ignoreGaps: ignoreGaps)
                    let width = unitWidth * keyWeight(key)
                    let spanRows = min(keyRowSpan(key), remainingRowSlots)
                    let height: CGFloat
                    if let rowHeights {
                        let spanEnd = min(rowHeights.count, localRowIndex + spanRows)
                        height = rowHeights[localRowIndex..<spanEnd].reduce(CGFloat(0), +)
                            + verticalGap * CGFloat(max(0, spanEnd - localRowIndex - 1))
                    } else {
                        height = rowHeight * CGFloat(spanRows) + verticalGap * CGFloat(spanRows - 1)
                    }
                    let rect = CGRect(x: x + unitWidth * gapLeft, y: y, width: width, height: height)
                    next.append(KeyRect(spec: key, rect: rect, sticky: sticky))
                    if spanRows > 1 {
                        let span = ActiveRowSpan(
                            weight: keyPlaceWeight(key, ignoreGaps: ignoreGaps),
                            reservedWidth: unitWidth * keyPlaceWeight(key, ignoreGaps: ignoreGaps),
                            remainingRows: spanRows - 1
                        )
                        if keyIndex < leadingCount {
                            nextLeadingSpans.append(span)
                        } else if keyIndex >= trailingStart {
                            nextTrailingSpans.append(span)
                        }
                    }
                    x = rect.maxX + unitWidth * gapRight + rowGap
                }
                activeLeadingSpans = advanceRowSpans(activeLeadingSpans) + nextLeadingSpans
                activeTrailingSpans = nextTrailingSpans + advanceRowSpans(activeTrailingSpans)
                y += currentRowHeight + verticalGap
            }
        }

        if categorized {
            activeRowVerticalGap = nil
            let outerInset = keyboardOuterInset()
            let verticalGap = verticalGapFloor
            let bar = KeyTaoIOSKeyboardSizing.barGeometry(barHeight: config.candidateBarHeightDp, verticalGap: verticalGap)
            let rawHeaderH = max(30, bar.itemHeight)
            let headerTopGuess = max(0, min(bar.itemTop, (config.candidateBarHeightDp - rawHeaderH) / 2))
            let footerH = KeyTaoBrowseFooterLayout.footerHeight(
                totalHeight: availableHeight,
                headerBottom: headerTopGuess + rawHeaderH,
                verticalGap: verticalGap
            )
            let headerH = min(rawHeaderH, max(30, availableHeight - footerH - verticalGap * 4 - 42))
            let headerTop = max(0, min(bar.itemTop, (config.candidateBarHeightDp - headerH) / 2))
            browseHeaderTop = headerTop
            browseHeaderHeight = headerH

            let footerTop = bottom - verticalGap - footerH
            keyboardScrollViewportTop = headerTop + headerH + verticalGap
            keyboardScrollViewportBottom = max(keyboardScrollViewportTop, footerTop - verticalGap)
            keyboardScrollViewportHeight = max(0, keyboardScrollViewportBottom - keyboardScrollViewportTop)

            // Header: Back (a) · Tabs (scrolling sideways) · Search (a), 4pt gaps
            let backRect = CGRect(x: outerInset, y: headerTop, width: headerH, height: headerH)
            let searchRect = CGRect(x: bounds.width - outerInset - headerH, y: headerTop, width: headerH, height: headerH)
            browseTabViewport = CGRect(
                x: backRect.maxX + 4,
                y: headerTop,
                width: max(0, searchRect.minX - 4 - (backRect.maxX + 4)),
                height: headerH
            )
            next.append(KeyRect(
                spec: KeyTaoKeySpec(
                    label: "返回",
                    action: KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: "back", fallbackValue: nil)
                ),
                rect: backRect,
                sticky: true,
                role: .tabAction
            ))
            let headerRow = rows.first ?? []
            let bothPages = hasBothBrowsePages
            let tabSpecs = headerRow.filter { key in
                guard let action = key.action else { return false }
                if action.type == KeyTaoCommandType.panel && (action.value == "emojiSearch" || action.value == "symbolSearch") {
                    return false
                }
                guard action.type == KeyTaoCommandType.keyboardMode else { return false }
                let val = action.value ?? ""
                if val == "back" || val == "letters" || val == "symbols_emoji_recent" { return false }
                if key.label.trimmingCharacters(in: .whitespacesAndNewlines) == "最近" { return false }
                if bothPages {
                    if !isEmojiLayer && (val == "emoji:last" || val.hasPrefix("symbols_emoji_")) { return false }
                    if isEmojiLayer && (val == "symbols" || val == "symbols:last") { return false }
                }
                return true
            }
            let tabLabels = tabSpecs.map { displayLabel($0) }
            let cacheKey = tabLabels.joined(separator: "\u{1F}") + "|\(Int((config.candidateFontScale * 100).rounded()))"
            let tabWidths: [CGFloat]
            if browseTabWidthCacheKey == cacheKey, browseTabWidthCache.count == tabLabels.count {
                tabWidths = browseTabWidthCache
            } else {
                let tabFont = themedFont(size: 14, weight: .semiBold)
                tabWidths = tabLabels.map { label in
                    ceil((label as NSString).size(withAttributes: [.font: tabFont]).width) + 22
                }
                browseTabWidthCacheKey = cacheKey
                browseTabWidthCache = tabWidths
            }
            let tabGap: CGFloat = 2
            browseTabContentWidth = tabWidths.reduce(0, +) + CGFloat(max(0, tabWidths.count - 1)) * tabGap
            let maxTabScroll = max(0, browseTabContentWidth - browseTabViewport.width)
            var tabScrollX = max(0, min(maxTabScroll, isEmojiLayer ? browseTabScrollXEmoji : browseTabScrollXSymbol))
            if browseTabNeedsScrollToActive {
                browseTabNeedsScrollToActive = false
                var cursor: CGFloat = 0
                for (idx, spec) in tabSpecs.enumerated() {
                    let w = tabWidths[idx]
                    if isActiveKey(spec) {
                        if cursor < tabScrollX {
                            tabScrollX = cursor
                        } else if cursor + w > tabScrollX + browseTabViewport.width {
                            tabScrollX = max(0, cursor + w - browseTabViewport.width)
                        }
                        break
                    }
                    cursor += w + tabGap
                }
            }
            tabScrollX = max(0, min(maxTabScroll, tabScrollX))
            if isEmojiLayer {
                browseTabScrollXEmoji = tabScrollX
            } else {
                browseTabScrollXSymbol = tabScrollX
            }
            var tabX = browseTabViewport.minX - tabScrollX
            for (idx, spec) in tabSpecs.enumerated() {
                let w = tabWidths[idx]
                next.append(KeyRect(
                    spec: spec,
                    rect: CGRect(x: tabX, y: headerTop, width: w, height: headerH),
                    sticky: true,
                    role: .tabItem
                ))
                tabX += w + tabGap
            }
            next.append(KeyRect(
                spec: KeyTaoKeySpec(label: "搜索", action: .panel("emojiSearch")),
                rect: searchRect,
                sticky: true,
                role: .tabAction
            ))

            // Body: Recent section (up to 2 rows) + divider + main grid in reading order, skipping empty fillers
            let bodyRows = Array(rows.dropFirst().dropLast())
            var mainSpecs: [KeyTaoKeySpec] = []
            for row in bodyRows {
                for key in row where key.isTextInputKey {
                    let text = (key.value?.isEmpty == false ? key.value! : key.label)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }
                    mainSpecs.append(key)
                }
            }
            let mainEntries = mainSpecs.map { ($0.value?.isEmpty == false ? $0.value! : $0.label) }
            let recentSource = isEmojiLayer ? visibleRecentEmojis : visibleRecentSymbols
            let recentEntries = KeyTaoRecentCharactersPolicy.visible(
                recentSource,
                isSensitive: hostTraits.isSensitive,
                learningEnabled: learningEnabled
            )
            let activeTabTitle = tabSpecs.first(where: { isActiveKey($0) })?.label ?? ""
            let forceWideMain = layerMode.id == "symbols_kaomoji"
                || activeTabTitle == "颜文"
                || activeTabTitle == "颜文字"
            let grid = KeyTaoBrowseGridLayout.layout(
                bodyWidth: maximumRowWidth,
                recentTexts: recentEntries,
                mainTexts: mainEntries,
                forceWideMain: forceWideMain
            )
            browseGridLayout = grid
            keyboardScrollContentHeight = grid.contentHeight
            keyboardScrollY = max(0, min(maxKeyboardScroll(), keyboardScrollY))
            let visualScrollY = keyboardVisualScrollY()
            lastBrowseScrollYApplied = visualScrollY

            for cell in grid.recentCells {
                let text = recentEntries[cell.index]
                next.append(KeyRect(
                    spec: KeyTaoKeySpec(label: text, value: text, action: .directInput(text)),
                    rect: cell.rect.offsetBy(dx: outerInset, dy: keyboardScrollViewportTop - visualScrollY),
                    sticky: false,
                    role: .browseCell,
                    isWideBrowseCell: cell.wide
                ))
            }
            for cell in grid.mainCells {
                let spec = mainSpecs[cell.index]
                next.append(KeyRect(
                    spec: spec,
                    rect: cell.rect.offsetBy(dx: outerInset, dy: keyboardScrollViewportTop - visualScrollY),
                    sticky: false,
                    role: .browseCell,
                    isWideBrowseCell: cell.wide
                ))
            }

            // Footer: ABC · 123 · [表情 | 符号] · 空格 · ⌫ · ↵
            let footerResult = KeyTaoBrowseFooterLayout.layout(
                width: bounds.width,
                outerInset: outerInset,
                horizontalGap: horizontalGap,
                top: footerTop,
                height: footerH,
                hasBothPages: bothPages
            )
            browseSegmentRect = footerResult.segmentTrackRect
            for slot in footerResult.slots {
                switch slot.kind {
                case .abc:
                    next.append(KeyRect(
                        spec: KeyTaoKeySpec(
                            label: "ABC",
                            weight: 1.15,
                            style: "function",
                            action: KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: "letters", fallbackValue: nil)
                        ),
                        rect: slot.rect,
                        sticky: true,
                        role: .key
                    ))
                case .numbers:
                    next.append(KeyRect(
                        spec: KeyTaoKeySpec(
                            label: "123",
                            weight: 1.15,
                            style: "function",
                            action: KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: "numbers", fallbackValue: nil)
                        ),
                        rect: slot.rect,
                        sticky: true,
                        role: .key
                    ))
                case .segmentEmoji:
                    next.append(KeyRect(
                        spec: KeyTaoKeySpec(
                            label: "表情",
                            action: KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: "emoji:last", fallbackValue: nil)
                        ),
                        rect: slot.rect,
                        sticky: true,
                        role: .browseSegment
                    ))
                case .segmentSymbol:
                    next.append(KeyRect(
                        spec: KeyTaoKeySpec(
                            label: "符号",
                            action: KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: "symbols:last", fallbackValue: nil)
                        ),
                        rect: slot.rect,
                        sticky: true,
                        role: .browseSegment
                    ))
                case .space:
                    next.append(KeyRect(
                        spec: KeyTaoKeySpec(
                            label: "空格",
                            weight: bothPages ? 3.2 : 5.5,
                            style: "space",
                            action: KeyTaoKeyCommand(type: KeyTaoCommandType.space, value: nil, fallbackValue: nil)
                        ),
                        rect: slot.rect,
                        sticky: true,
                        role: .key
                    ))
                case .backspace:
                    next.append(KeyRect(
                        spec: KeyTaoKeySpec(
                            label: "⌫",
                            weight: 1.15,
                            style: "function",
                            action: KeyTaoKeyCommand(type: KeyTaoCommandType.backspace, value: nil, fallbackValue: nil)
                        ),
                        rect: slot.rect,
                        sticky: true,
                        role: .key
                    ))
                case .enter:
                    next.append(KeyRect(
                        spec: KeyTaoKeySpec(
                            label: "↵",
                            weight: 1.25,
                            style: "accent",
                            action: KeyTaoKeyCommand(type: KeyTaoCommandType.enter, value: nil, fallbackValue: nil)
                        ),
                        rect: slot.rect,
                        sticky: true,
                        role: .key
                    ))
                }
            }
        } else {
            browseGridLayout = nil
            browseSegmentRect = nil
            browseTabViewport = .zero
            let minimumRowHeight = compactLandscape
                ? KeyTaoIOSKeyboardSizing.minimumLandscapeKeyHeight
                : KeyTaoIOSKeyboardSizing.minimumPortraitKeyHeight
            let padRowRange = (!candidatePanelExpanded && !functionPanelActive && !isEmojiSearching)
                ? handwritingPadRowRange(in: rows)
                : nil
            let tallExtra: CGFloat = (handwritingTallExtraHeight > 0 && padRowRange != nil)
                ? min(handwritingTallExtraHeight, max(0, availableHeight - 1))
                : 0
            let layout = KeyTaoIOSKeyboardSizing.rowLayout(
                availableHeight: max(0, availableHeight - tallExtra),
                rowCount: rows.count,
                verticalGap: verticalGapFloor,
                barHeight: config.candidateBarHeightDp,
                minimumRowHeight: minimumRowHeight,
                includeStartOffset: !isEmojiSearching,
                keyInsetY: keyInset.height
            )
            activeRowVerticalGap = layout.verticalGap
            let rowHeight = layout.rowHeight
            let verticalGap = layout.verticalGap
            let startY = top + layout.startOffset
            let customRowHeights: [CGFloat]?
            if tallExtra > 0, let padRowRange, !padRowRange.isEmpty {
                let bonusPerPadRow = tallExtra / CGFloat(padRowRange.count)
                customRowHeights = (0..<rows.count).map { index in
                    padRowRange.contains(index) ? (rowHeight + bonusPerPadRow) : rowHeight
                }
            } else {
                customRowHeights = nil
            }
            keyboardScrollY = 0
            keyboardScrollContentHeight = availableHeight
            keyboardScrollViewportHeight = availableHeight
            keyboardScrollViewportTop = top
            keyboardScrollViewportBottom = bottom
            appendRows(
                rows,
                rowIndexOffset: 0,
                startY: startY,
                rowHeight: rowHeight,
                verticalGap: verticalGap,
                sticky: false,
                rowHeights: customRowHeights
            )
        }
        appendUnifiedSearchResultKeys(to: &next)
        return (next, categorized)
    }

    private func cachedInlineCandidateMetrics(twoLine: KeyTaoCandidateBarTwoLineLayout?) -> InlineCandidateMetricsCache {
        let preedit = displayedBarPreedit
        let style = theme.mobile.candidateBar
        let commentFontSize = style.commentFontSize.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 0
        let key = InlineCandidateMetricsKey(
            candidateSignature: candidateSignature(state),
            preedit: preedit,
            fontFamily: theme.font.effectiveFamily,
            fontFile: theme.font.effectiveFile,
            fontIndex: theme.font.effectiveIndex,
            fontWeight: theme.font.weight,
            candidateFontScale: config.candidateFontScale,
            candidateBarHeightDp: config.candidateBarHeightDp,
            styleFontScale: style.fontScale,
            labelFontSize: style.labelFontSize,
            commentFontSize: commentFontSize,
            labelSuffix: style.labelSuffix,
            desktopLabelSuffix: theme.candidate.labelSuffix,
            showComment: style.showComment,
            commentPosition: style.commentPosition,
            paddingX: style.paddingX,
            inlineGap: style.inlineGap,
            panelGap: panelGap,
            inlineHeight: inlineCandidateHeight(stacked: false),
            barItemHeight: candidateBarItemMetrics().itemHeight,
            twoLinePreeditFontSize: twoLine?.preeditFontSize ?? 0
        )
        if inlineCandidateMetricsCache.key == key {
            return inlineCandidateMetricsCache
        }
        candidateMeasureCountForTesting += 1
        let items = candidateDrawItems(inlineOnly: true)
        let stacked = items.contains { belowComment($0) != nil }
        let widths = items.map { candidateWidth($0, stacked: stacked) }
        let naturalWidth = widths.reduce(0, +) + panelGap * CGFloat(max(0, widths.count - 1))
        let preeditWidth: CGFloat
        if let twoLine, !preedit.isEmpty {
            let weight: KeyTaoThemeFontWeight = theme.font.weight == .regular ? .regular : .medium
            let preeditFont = themedFont(size: twoLine.preeditFontSize, weight: weight)
            preeditWidth = ceil(KeyTaoIOSTextMetrics.measureWidth(preedit, font: preeditFont)) + 8
        } else {
            preeditWidth = 0
        }
        let cache = InlineCandidateMetricsCache(
            key: key,
            items: items,
            widths: widths,
            naturalWidth: naturalWidth,
            preeditWidth: preeditWidth
        )
        inlineCandidateMetricsCache = cache
        return cache
    }

    private func inlineCandidateLayout(trailingSpace: CGFloat, metrics: InlineCandidateMetricsCache) -> [CandidateRect] {
        let gap = panelGap
        let viewport = inlineCandidateViewport
        candidateViewportWidth = viewport.width
        let twoLine = hasInlineBarPreedit ? twoLineCandidateBarLayout() : nil
        let bar = candidateBarItemMetrics()
        let candidateHeight = twoLine?.candidateHeight ?? bar.itemHeight
        let top = twoLine?.candidateTop ?? bar.itemTop
        candidateContentWidth = metrics.naturalWidth + trailingSpace
        coerceCandidateScroll()
        var x = viewport.minX - candidateScrollX
        var rects: [CandidateRect] = []
        rects.reserveCapacity(metrics.items.count)
        for (item, width) in zip(metrics.items, metrics.widths) {
            let drawingRect = CGRect(x: x, y: top, width: width, height: candidateHeight)
            let touchRect = twoLine != nil
                ? CGRect(x: x, y: 0, width: width, height: config.candidateBarHeightDp)
                : drawingRect
            let hitRect = touchRect.intersection(viewport)
            if !hitRect.isNull, hitRect.width > 0 {
                rects.append(
                    CandidateRect(
                        identifierIndex: item.identifierIndex,
                        selectIndex: item.selectIndex,
                        rect: hitRect,
                        global: item.global,
                        command: item.command,
                        drawingRect: drawingRect,
                        pageIndex: item.identifierIndex,
                        label: item.text,
                        comment: item.comment,
                        clipboardKey: item.clipboardKey
                    )
                )
            }
            x = drawingRect.maxX + gap
        }
        return rects
    }

    private func refreshInlineCandidateBarForScrollOrDrag(aiStateChanged: Bool, scrollChanged: Bool = false) {
        guard candidateBarContent() == .candidates else {
            invalidateLayoutAndDisplay()
            return
        }
        let prevScrollX = candidateScrollX
        let prevPreeditRect = inlinePreeditRect
        toolbarRects.removeAll { isCandidatePageCommand($0.action.command) }
        layoutInlineCandidateBar(frameOnlyAiBar: !aiStateChanged)
        let preeditNeedsRedraw = inlinePreeditRect != prevPreeditRect
            && (inlinePreeditRect.width < inlineCandidateMetricsCache.preeditWidth
                || prevPreeditRect.width < inlineCandidateMetricsCache.preeditWidth)
        if scrollChanged || abs(candidateScrollX - prevScrollX) > 0.01 || preeditNeedsRedraw || aiStateChanged {
            accessibilityElementsDirty = true
            if keyGlassGroup != nil { layoutKeyGlass() }
            if candidateBackdrop != nil { layoutCandidateBackdrop() }
            setNeedsDisplay(candidateBarDrawingBounds)
        }
    }

    private func layoutInlineCandidateBar(frameOnlyAiBar: Bool = false) {
        let leftPadding = panelGap * 1.5
        let aiBadgeReserve: CGFloat = aiPanelLoading ? 28 : 0
        let twoLine = hasInlineBarPreedit ? twoLineCandidateBarLayout() : nil
        guard let expand = candidateExpandRect else {
            inlineCandidateViewport = .zero
            inlineCandidateRects = []
            candidateContentWidth = 0
            candidateViewportWidth = 0
            if let twoLine {
                let right = max(leftPadding, candidateBarContentWidth - leftPadding - aiBadgeReserve)
                inlinePreeditRect = CGRect(
                    x: leftPadding,
                    y: twoLine.preeditTop,
                    width: max(0, right - leftPadding),
                    height: twoLine.preeditHeight
                )
            } else {
                inlinePreeditRect = .zero
            }
            aiRowModel.setGeometry(rowWidth: 0, candidatesNaturalWidth: 0, hasCandidateRow: false)
            layoutCandidateAiBar()
            return
        }
        let navigation = state.candidatePanel.navigation
        let bar = CGRect(x: 0, y: 0, width: bounds.width, height: config.candidateBarHeightDp)
        let layout = KeyTaoInlineCandidateBarLayout(bounds: bar, expand: expand, gap: panelGap,
            previousAvailable: capabilities.nativePaging && navigation.canGoPrevious,
            nextAvailable: capabilities.nativePaging && navigation.canGoNext)
        inlineCandidateViewport = layout.viewport

        let metrics = cachedInlineCandidateMetrics(twoLine: twoLine)
        var occupiedWidth = metrics.naturalWidth + layout.trailingSpace
        if twoLine != nil, metrics.preeditWidth > 0 {
            occupiedWidth = max(occupiedWidth, min(layout.viewport.width * 0.65, metrics.preeditWidth))
        }
        let firstCandidateExtent: CGFloat = metrics.widths.first.map { $0 + panelGap } ?? 0
        aiRowModel.setGeometry(
            rowWidth: layout.viewport.width,
            candidatesNaturalWidth: occupiedWidth,
            hasCandidateRow: allowsCloudBar,
            firstCandidateExtent: firstCandidateExtent
        )
        let aiLayout = aiRowModel.currentLayout()

        if let twoLine {
            let preeditLeft = layout.viewport.minX
            let aiRightLimit = (aiLayout.isVisible && (aiLayout.placement == .overlay || aiLayout.placement == .freeRoom))
                ? (layout.viewport.maxX - aiLayout.width - 4)
                : (layout.viewport.maxX - aiBadgeReserve)
            let preeditRight = max(preeditLeft, min(layout.viewport.maxX - aiBadgeReserve, aiRightLimit))
            inlinePreeditRect = CGRect(
                x: preeditLeft,
                y: twoLine.preeditTop,
                width: max(0, preeditRight - preeditLeft),
                height: twoLine.preeditHeight
            )
        } else {
            inlinePreeditRect = .zero
        }
        inlineCandidateRects = inlineCandidateLayout(
            trailingSpace: layout.trailingSpace + aiLayout.extraCandidateTrailingPadding,
            metrics: metrics
        )
        if let rect = layout.previous {
            let command = KeyTaoKeyCommand(type: KeyTaoCommandType.previousCandidatePage, value: nil, fallbackValue: nil)
            toolbarRects.append(ToolbarRect(action: ToolbarAction(label: "上一页", command: command, icon: .previousPage), rect: rect))
        }
        if let rect = layout.next(contentWidth: candidateContentWidth - aiLayout.extraCandidateTrailingPadding, offset: candidateScrollX) {
            let command = KeyTaoKeyCommand(type: KeyTaoCommandType.nextCandidatePage, value: nil, fallbackValue: nil)
            toolbarRects.append(ToolbarRect(action: ToolbarAction(label: "下一页", command: command, icon: .nextPage),
                rect: rect.intersection(layout.viewport), drawingRect: rect))
        }
        layoutCandidateAiBar(frameOnly: frameOnlyAiBar)
    }

    private func updateAiBarForAreaDragWidthChange(_ aiLayout: KeyTaoCandidateAiRowLayout) {
        if hasInlineBarPreedit, !inlineCandidateViewport.isEmpty {
            let prevPreeditRect = inlinePreeditRect
            let twoLine = twoLineCandidateBarLayout()
            let aiBadgeReserve: CGFloat = aiPanelLoading ? 28 : 0
            let preeditLeft = inlineCandidateViewport.minX
            let aiRightLimit = (aiLayout.isVisible && (aiLayout.placement == .overlay || aiLayout.placement == .freeRoom))
                ? (inlineCandidateViewport.maxX - aiLayout.width - 4)
                : (inlineCandidateViewport.maxX - aiBadgeReserve)
            let preeditRight = max(preeditLeft, min(inlineCandidateViewport.maxX - aiBadgeReserve, aiRightLimit))
            inlinePreeditRect = CGRect(
                x: preeditLeft,
                y: twoLine.preeditTop,
                width: max(0, preeditRight - preeditLeft),
                height: twoLine.preeditHeight
            )
            if inlinePreeditRect != prevPreeditRect
                && (inlinePreeditRect.width < inlineCandidateMetricsCache.preeditWidth
                    || prevPreeditRect.width < inlineCandidateMetricsCache.preeditWidth) {
                setNeedsDisplay(candidateBarDrawingBounds)
            }
        }
        layoutCandidateAiBar(frameOnly: true)
    }

    private func layoutCandidateAiBar(frameOnly: Bool = false) {
        let aiLayout = aiRowModel.currentLayout()
        let isWaiting = aiRowModel.visibleSuggestions.isEmpty
        guard aiLayout.isVisible, bounds.width > 0,
              candidateMenu == nil, allowsCloudBar else {
            candidateAiBar.layer.removeAllAnimations()
            candidateAiBar.isHidden = true
            candidateAiBar.isUserInteractionEnabled = false
            candidateAiBar.releaseHiddenResources()
            aiRowModel.onRowHidden()
            // A hidden row cannot be held by a finger; otherwise its old list would come back.
            if aiRowModel.isInteractingWithSuggestions {
                aiRowModel.endSuggestionInteraction(nowMs: Int64(ProcessInfo.processInfo.systemUptime * 1000.0))
            }
            animateNextAiBarTransition = false
            return
        }
        candidateAiBar.longPressDelayMs = config.longPressDelayMs
        let barHeight = config.candidateBarHeightDp
        let targetFrame: CGRect
        switch aiLayout.placement {
        case .afterCommit:
            targetFrame = CGRect(x: 0, y: 0, width: bounds.width, height: barHeight)
        case .freeRoom, .overlay:
            let edge = aiLayout.showsSoftEdge ? KeyTaoIOSCloudBar.softEdgeWidth : 0
            let panelX = inlineCandidateViewport.maxX - aiLayout.width
            targetFrame = CGRect(
                x: panelX - edge,
                y: 0,
                width: aiLayout.width + edge,
                height: barHeight
            )
        case .hidden:
            targetFrame = .zero
        }
        let wasHidden = candidateAiBar.isHidden
        candidateAiBar.isHidden = false
        candidateAiBar.isUserInteractionEnabled = !isWaiting
        candidateAiBar.accessibilityElementsHidden = isWaiting
        if frameOnly && !wasHidden {
            if candidateAiBar.frame != targetFrame {
                candidateAiBar.frame = targetFrame
            }
            candidateAiBar.updateLayoutFrameOnly(aiLayout, scrollX: aiRowModel.areaScrollX)
            return
        }
        let freeRoomOffset: CGFloat = if aiLayout.placement == .freeRoom, hasInlineBarPreedit {
            (twoLineCandidateBarLayout().candidateTop + twoLineCandidateBarLayout().candidateHeight * 0.5) - barHeight * 0.5
        } else {
            0
        }
        let hasBackdrop = candidateBackdrop?.isHidden == false || keyGlassBackdrop?.isHidden == false
        candidateAiBar.update(
            candidates: visibleCloudCandidates,
            layout: aiLayout,
            theme: theme,
            barHeight: barHeight,
            fontScale: config.candidateFontScale,
            freeRoomCenterYOffset: freeRoomOffset,
            hasBackdrop: hasBackdrop
        )
        candidateAiBar.syncTypingScrollOffset(aiRowModel.areaScrollX)
        let neededW = candidateAiBar.answersNeededWidth(handleWidth: KeyTaoCandidateAiRowModel.minHandleWidth)
        if abs(neededW - aiRowModel.answersNeededWidth) > 0.25 {
            aiRowModel.setAnswersNeededWidth(neededW)
        }
        candidateAiBar.setSparkleLoadingPhase(aiLayout.shouldPulseSparkle ? aiSparklePhase() : nil)
        let shouldAnimate = animateNextAiBarTransition
            && !aiLayout.isDraggingHandle
            && !aiLayout.isDraggingArea
            && !UIAccessibility.isReduceMotionEnabled
            && window != nil
        animateNextAiBarTransition = false
        if shouldAnimate {
            if wasHidden {
                candidateAiBar.layer.removeAllAnimations()
                candidateAiBar.frame = targetFrame
                candidateAiBar.layoutIfNeeded()
                candidateAiBar.alpha = 0
                UIView.animate(
                    withDuration: KeyTaoCandidateAiRowModel.motionDurationSeconds,
                    delay: 0,
                    options: [.curveEaseOut, .allowUserInteraction, .beginFromCurrentState],
                    animations: { self.candidateAiBar.alpha = 1 }
                )
            } else if candidateAiBar.frame != targetFrame {
                UIView.animate(
                    withDuration: KeyTaoCandidateAiRowModel.motionDurationSeconds,
                    delay: 0,
                    options: [.curveEaseOut, .allowUserInteraction, .beginFromCurrentState],
                    animations: {
                        self.candidateAiBar.frame = targetFrame
                        self.candidateAiBar.alpha = 1
                        self.candidateAiBar.layoutIfNeeded()
                    }
                )
            } else {
                candidateAiBar.alpha = 1
            }
        } else {
            candidateAiBar.layer.removeAllAnimations()
            candidateAiBar.alpha = 1
            candidateAiBar.frame = targetFrame
            candidateAiBar.layoutIfNeeded()
        }
    }

    private func handleCandidateAiBarInteraction(_ interacting: Bool) {
        if interacting {
            aiRowModel.beginSuggestionInteraction()
        } else {
            let nowMs = Int64((ProcessInfo.processInfo.systemUptime * 1000.0).rounded())
            aiRowModel.endSuggestionInteraction(nowMs: nowMs)
            if currentCandidateBarSnapshot() != lastCandidateBarSnapshot {
                invalidateLayoutAndDisplay()
            }
        }
    }

    private func handleCandidateAiBarTap(_ event: KeyTaoIOSCloudBar.TapEvent) {
        let layout = aiRowModel.currentLayout()
        let originX: CGFloat = layout.placement == .afterCommit ? 0 : inlineCandidateViewport.minX
        let slots: [KeyTaoCandidateSlot] = inlineCandidateRects.map { cand in
            KeyTaoCandidateSlot(
                index: cand.identifierIndex,
                minX: cand.rect.minX - originX,
                maxX: cand.rect.maxX - originX
            )
        }
        let result = aiRowModel.resolveTap(
            atX: event.pointInSuperview.x - originX,
            touchDownTimeMs: event.touchDownTimeMs,
            candidates: slots,
            tappedHandle: event.isHandle,
            tappedSuggestionIndex: event.suggestionIndex,
            tappedClose: event.isClose
        )
        switch result {
        case .none:
            break
        case .candidate(let identifierIndex):
            if let cand = inlineCandidateRects.first(where: { $0.identifierIndex == identifierIndex }),
               isSelectable(cand) {
                closeCandidatePanelIfNeeded(afterCandidateSelection: cand.global)
                performSelectionFeedback()
                delegate?.keyboardView(self, didSelectCandidate: cand.selectIndex, global: cand.global)
            }
        case .suggestion(let suggestionIndex):
            if aiRowModel.visibleSuggestions.indices.contains(suggestionIndex) {
                let candidate = cloudCandidate(from: aiRowModel.visibleSuggestions[suggestionIndex])
                // The tap ends the touch on this list; otherwise the next own words and the AI
                // answer for them would be dropped as arriving under the finger.
                aiRowModel.endSuggestionInteraction(nowMs: event.touchDownTimeMs)
                performSelectionFeedback()
                onSelectCloudCandidate?(candidate)
            }
        case .toggleHandle:
            if aiRowModel.toggleHandle() {
                candidateAiBar.resetScrollToStart()
                performSelectionFeedback(playSound: false)
                animateNextAiBarTransition = true
                invalidateLayoutAndDisplay()
            }
        case .dismiss:
            // ✕ also ends a glide; otherwise the dismissed list would stay.
            aiRowModel.endSuggestionInteraction(nowMs: event.touchDownTimeMs)
            performSelectionFeedback(playSound: false)
            onDismissCloudPrediction?()
        }
    }

    private func expandedCandidateLayout() -> [CandidateRect] {
        let top = config.candidateBarHeightDp
        let bottom = keyboardBottom()
        let items = expandedCandidateItems()
        let visualScrollY = expandedCandidateVisualScrollY()
        if functionPanelActive, functionPanelMode == .settings {
            expandedChoiceGroups = []
            expandedSegmentedChoiceIDs = []
            return settingsPanelLayout(top: top, bottom: bottom, visualScrollY: visualScrollY, items: items)
        }
        let gap: CGFloat = 7
        let left = gap * 1.5
        let right = bounds.width - left
        let columns = panelColumns(for: functionPanelActive ? functionPanelMode : .rime)
        let stacked = columns == nil && items.contains { belowComment($0) != nil }
        let defaultRowHeight: CGFloat
        switch columns {
        case 4:
            defaultRowHeight = 52
        case 1:
            defaultRowHeight = config.clipboardRowHeightDp
        default:
            defaultRowHeight = stacked ? stackedCandidateHeight : 36
        }
        let cellWidth = columns.map { columnCount in
            (right - left - gap * CGFloat(columnCount - 1)) / CGFloat(columnCount)
        }
        var x = left
        var y = top + gap - visualScrollY
        var contentBottom = top + gap
        var rects: [CandidateRect] = []
        var sectionRects: [Int: CGRect] = [:]
        var choiceGroups: [ExpandedChoiceGroupChrome] = []
        var segmentedChoiceIDs = Set<Int>()
        var deleteRects: [ClipboardDeleteRect] = []
        let panelBounds = CGRect(x: 0, y: top, width: bounds.width, height: max(0, bottom - top))
        let structuredRime = functionPanelActive && functionPanelMode == .rime
        let choiceTitleSize = panelSecondaryTextSize()
        let choiceTitleColumnWidth: CGFloat = {
            guard structuredRime else { return 0 }
            var seen = Set<Int>()
            var titles: [String] = []
            for item in items where item.style == .radioOption && item.radioGroupID >= 0 && seen.insert(item.radioGroupID).inserted {
                if !item.label.isEmpty { titles.append(item.label) }
            }
            return KeyTaoRimeSwitchPanel.choiceTitleColumnWidth(
                titles: titles,
                availableWidth: max(0, right - left),
                measureTitle: { [self] title in self.textWidth(title, size: choiceTitleSize) }
            )
        }()
        var index = 0
        while index < items.count {
            let item = items[index]
            if structuredRime && item.style == .radioOption {
                let groupID = item.radioGroupID
                let groupStart = index
                while index < items.count,
                      items[index].style == .radioOption,
                      items[index].radioGroupID == groupID {
                    index += 1
                }
                let groupItems = Array(items[groupStart..<index])
                let groupTitle = groupItems.first?.label ?? ""
                if x > left {
                    x = left
                    y += KeyTaoRimeSwitchPanel.toggleRowHeight + gap
                }
                let primarySize = panelPrimaryTextSize()
                let groupTitleColumnWidth: CGFloat = groupID < 0
                    ? KeyTaoRimeSwitchPanel.choiceTitleColumnWidth(
                        titles: groupTitle.isEmpty ? [] : [groupTitle],
                        availableWidth: max(0, right - left),
                        measureTitle: { [self] title in self.textWidth(title, size: choiceTitleSize) }
                    )
                    : choiceTitleColumnWidth
                let layout = KeyTaoRimeSwitchPanel.layoutChoiceGroup(
                    labels: groupItems.map(\.text),
                    availableWidth: max(0, right - left),
                    titleColumnWidth: groupTitleColumnWidth,
                    rowHeight: KeyTaoRimeSwitchPanel.radioRowHeight,
                    gap: gap,
                    horizontalChrome: KeyTaoRimeSwitchPanel.radioHorizontalChrome,
                    minCellWidth: KeyTaoRimeSwitchPanel.radioMinCellWidth,
                    measureSegmentText: { [self] label in self.textWidth(label, size: choiceTitleSize) },
                    measureWrappedText: { [self] label in self.textWidth(label, size: primarySize) }
                )
                let groupBottom = y + layout.totalHeight
                if groupBottom >= top && y <= bottom {
                    let titleRect = layout.titleRect.offsetBy(dx: left, dy: y)
                    let clippedTitle = titleRect.intersection(panelBounds)
                    choiceGroups.append(
                        ExpandedChoiceGroupChrome(
                            title: groupTitle,
                            titleRect: titleRect,
                            clippedTitleRect: (!clippedTitle.isNull && !clippedTitle.isEmpty) ? clippedTitle : nil,
                            trackRect: layout.trackRect?.offsetBy(dx: left, dy: y)
                        )
                    )
                }
                for placement in layout.cells {
                    let groupItem = groupItems[placement.index]
                    if !layout.wrapped {
                        segmentedChoiceIDs.insert(groupItem.identifierIndex)
                    }
                    let drawingRect = CGRect(
                        x: left + placement.left,
                        y: y + placement.top,
                        width: placement.width,
                        height: placement.height
                    )
                    if drawingRect.maxY >= top && drawingRect.minY <= bottom {
                        let clippedRect = drawingRect.intersection(panelBounds)
                        if !clippedRect.isNull && !clippedRect.isEmpty {
                            let isVariantChoice = groupItem.command?.type == KeyTaoCommandType.setting
                                && groupItem.command?.value == "keyboardProfile"
                            let choiceA11yLabel = (isVariantChoice && !groupTitle.isEmpty)
                                ? "\(groupTitle)，\(groupItem.text)"
                                : nil
                            rects.append(
                                CandidateRect(
                                    identifierIndex: groupItem.identifierIndex,
                                    selectIndex: groupItem.selectIndex,
                                    rect: clippedRect,
                                    global: false,
                                    command: groupItem.command,
                                    drawingRect: drawingRect,
                                    pageIndex: groupItem.identifierIndex,
                                    label: groupItem.text,
                                    accessibilityLabel: choiceA11yLabel,
                                    comment: groupItem.comment,
                                    clipboardKey: nil,
                                    selected: groupItem.selected
                                )
                            )
                        }
                    }
                }
                contentBottom = max(contentBottom, groupBottom + visualScrollY)
                x = left
                y = groupBottom + gap
                continue
            }
            let width: CGFloat
            let itemRowHeight: CGFloat
            if structuredRime {
                switch item.style {
                case .section:
                    if x > left {
                        x = left
                        y += 44 + gap
                    }
                    width = right - left
                    itemRowHeight = 28
                case .schema, .option:
                    width = (right - left - gap) / 2
                    itemRowHeight = 44
                case .slider:
                    if x > left {
                        x = left
                        y += 44 + gap
                    }
                    width = right - left
                    itemRowHeight = 56
                case .swatches:
                    if x > left {
                        x = left
                        y += 44 + gap
                    }
                    width = right - left
                    itemRowHeight = 44
                default:
                    width = right - left
                    itemRowHeight = defaultRowHeight
                }
            } else if columns == 1 {
                width = right - left
                itemRowHeight = item.style == .media ? 2 * defaultRowHeight : defaultRowHeight
            } else if let columns, let cellWidth {
                let column = index % columns
                let row = index / columns
                x = left + CGFloat(column) * (cellWidth + gap)
                y = top + gap + CGFloat(row) * (defaultRowHeight + gap) - visualScrollY
                width = cellWidth
                itemRowHeight = defaultRowHeight
            } else {
                width = min(max(candidateWidth(item, stacked: stacked), 56), right - left)
                if x + width > right && x > left {
                    x = left
                    y += defaultRowHeight + gap
                }
                itemRowHeight = defaultRowHeight
            }
            let drawingRect = CGRect(x: x, y: y, width: width, height: itemRowHeight)
            if drawingRect.maxY >= top && drawingRect.minY <= bottom {
                let hitRect: CGRect
                if let clipboardKey = item.clipboardKey {
                    let actions = clipboardActionRects(in: drawingRect)
                    hitRect = CGRect(
                        x: drawingRect.minX,
                        y: drawingRect.minY,
                        width: max(0, actions.pin.minX - drawingRect.minX),
                        height: drawingRect.height
                    )
                    let clippedPin = actions.pin.intersection(panelBounds)
                    if !clippedPin.isNull && !clippedPin.isEmpty {
                        deleteRects.append(ClipboardDeleteRect(
                            key: clipboardKey,
                            isMedia: item.style == .media,
                            rect: clippedPin,
                            togglesPin: true,
                            pinned: item.clipboardEntry?.pinned == true
                        ))
                    }
                    let clippedDelete = actions.delete.intersection(panelBounds)
                    if !clippedDelete.isNull && !clippedDelete.isEmpty {
                        deleteRects.append(
                            ClipboardDeleteRect(
                                key: clipboardKey,
                                isMedia: item.style == .media,
                                rect: clippedDelete
                            )
                        )
                    }
                } else {
                    hitRect = drawingRect
                }
                if item.style == .section || item.style == .empty {
                    sectionRects[item.identifierIndex] = drawingRect
                } else {
                    let clippedHitRect = hitRect.intersection(panelBounds)
                    if !clippedHitRect.isNull && !clippedHitRect.isEmpty {
                        rects.append(
                            CandidateRect(
                                identifierIndex: item.identifierIndex,
                                selectIndex: item.selectIndex,
                                rect: clippedHitRect,
                                global: item.global,
                                command: item.command,
                                drawingRect: drawingRect,
                                pageIndex: item.identifierIndex,
                                label: item.style == .media || item.style == .option
                                    ? [item.label, item.text].filter { !$0.isEmpty }.joined(separator: " ")
                                    : item.text,
                                comment: item.comment,
                                clipboardKey: item.clipboardKey,
                                selected: item.selected,
                                isRimeToggle: structuredRime && item.style == .option
                            )
                        )
                    }
                }
            }
            contentBottom = max(contentBottom, drawingRect.maxY + visualScrollY)
            if structuredRime {
                switch item.style {
                case .schema, .option:
                    if x > left {
                        x = left
                        y = drawingRect.maxY + gap
                    } else {
                        x = drawingRect.maxX + gap
                    }
                default:
                    x = left
                    y = drawingRect.maxY + gap
                }
            } else if columns == 1 {
                x = left
                y = drawingRect.maxY + gap
            } else if columns == nil {
                x += width + gap
            }
            index += 1
        }
        expandedCandidateContentHeight = max(contentBottom - top + gap, expandedCandidatePanelHeight())
        expandedSectionRects = sectionRects
        expandedChoiceGroups = choiceGroups
        expandedSegmentedChoiceIDs = segmentedChoiceIDs
        clipboardDeleteRects = deleteRects
        let previousScrollY = expandedCandidateScrollY
        coerceExpandedCandidateScroll()
        if expandedCandidateScrollY != previousScrollY {
            return expandedCandidateLayout()
        }
        return rects
    }

    private func settingsPanelLayout(
        top: CGFloat,
        bottom: CGFloat,
        visualScrollY: CGFloat,
        items: [CandidateDrawItem]
    ) -> [CandidateRect] {
        let left = SettingsPanelLayout.horizontalPadding
        let right = bounds.width - left
        var y = top - visualScrollY
        var contentBottom = top
        var rects: [CandidateRect] = []
        var sectionRects: [Int: CGRect] = [:]
        let panelBounds = CGRect(x: 0, y: top, width: bounds.width, height: max(0, bottom - top))
        let footerItems = items.filter(isSettingsFooterItem)
        let availableFooterWidth = max(0, right - left)
        let naturalFooterWidths = footerItems.map(settingsFooterChipWidth)
        let naturalFooterTotal = naturalFooterWidths.reduce(0, +)
            + SettingsPanelLayout.footerGap * CGFloat(max(0, footerItems.count - 1))
        let footerWidths: [CGFloat]
        if naturalFooterTotal <= availableFooterWidth {
            footerWidths = naturalFooterWidths
        } else {
            let splitWidth = max(
                0,
                (availableFooterWidth
                    - SettingsPanelLayout.footerGap * CGFloat(max(0, footerItems.count - 1)))
                    / CGFloat(max(1, footerItems.count))
            )
            footerWidths = Array(repeating: splitWidth, count: footerItems.count)
        }
        let footerStartX = naturalFooterTotal <= availableFooterWidth
            ? right - naturalFooterTotal
            : left
        var footerRowTop: CGFloat = 0

        for (index, item) in items.enumerated() {
            let footer = isSettingsFooterItem(item)
            let rowTop: CGFloat
            let rowBottom: CGFloat
            let drawingRect: CGRect
            if item.style == .section {
                if index > 0 { y += SettingsPanelLayout.sectionTopSpacing }
                rowTop = y
                rowBottom = rowTop + SettingsPanelLayout.sectionHeight
                drawingRect = CGRect(x: left, y: rowTop, width: right - left, height: SettingsPanelLayout.sectionHeight)
                y = rowBottom
            } else if footer {
                let footerIndex = footerItems.firstIndex(where: { $0.identifierIndex == item.identifierIndex }) ?? 0
                if footerIndex == 0 { footerRowTop = y }
                rowTop = footerRowTop
                rowBottom = rowTop + SettingsPanelLayout.rowHeight
                let chipTop = rowTop + (SettingsPanelLayout.rowHeight - SettingsPanelLayout.footerChipHeight) / 2
                let precedingWidth = footerWidths.prefix(footerIndex).reduce(0, +)
                let chipLeft = footerStartX + precedingWidth + SettingsPanelLayout.footerGap * CGFloat(footerIndex)
                drawingRect = CGRect(
                    x: chipLeft,
                    y: chipTop,
                    width: footerWidths.indices.contains(footerIndex) ? footerWidths[footerIndex] : 0,
                    height: SettingsPanelLayout.footerChipHeight
                )
                if footerIndex == footerItems.indices.last { y = rowBottom }
            } else if item.style == .colorPreview {
                // Pinned to the panel bottom: 取消 / 确定 can never scroll out of reach.
                rowBottom = bottom
                rowTop = bottom - SettingsPanelLayout.rowHeight
                drawingRect = CGRect(x: left, y: rowTop, width: right - left, height: SettingsPanelLayout.rowHeight)
            } else {
                if isColorPickerStyle(item.style) { y += SettingsPanelLayout.pickerRowGap }
                rowTop = y
                let rowHeight: CGFloat
                switch item.style {
                case .slider: rowHeight = SettingsPanelLayout.sliderRowHeight
                case .colorHue: rowHeight = SettingsPanelLayout.hueStripHeight
                case .colorSquare: rowHeight = colorSquareHeight()
                default: rowHeight = SettingsPanelLayout.rowHeight
                }
                rowBottom = rowTop + rowHeight
                drawingRect = CGRect(x: left, y: rowTop, width: right - left, height: rowHeight)
                y = rowBottom
            }

            if drawingRect.maxY >= top, drawingRect.minY <= bottom {
                if item.style == .section || item.style == .empty {
                    sectionRects[item.identifierIndex] = drawingRect
                } else if item.style == .colorPreview {
                    // The preview row draws as one item but exposes 取消 / 确定 as separate targets.
                    sectionRects[item.identifierIndex] = drawingRect
                    let chips = colorPickerChipRects(drawingRect)
                    let clippedCancel = chips.cancel.intersection(panelBounds)
                    if !clippedCancel.isNull && !clippedCancel.isEmpty {
                        rects.append(
                            CandidateRect(
                                identifierIndex: Self.colorPickerCancelRectIndex,
                                selectIndex: Self.colorPickerCancelRectIndex,
                                rect: clippedCancel,
                                global: false,
                                command: .panel("colorPickerCancel"),
                                drawingRect: chips.cancel,
                                pageIndex: Self.colorPickerCancelRectIndex,
                                label: "取消",
                                comment: nil,
                                clipboardKey: nil
                            )
                        )
                    }
                    let clippedConfirm = chips.confirm.intersection(panelBounds)
                    if !clippedConfirm.isNull && !clippedConfirm.isEmpty {
                        rects.append(
                            CandidateRect(
                                identifierIndex: Self.colorPickerConfirmRectIndex,
                                selectIndex: Self.colorPickerConfirmRectIndex,
                                rect: clippedConfirm,
                                global: false,
                                command: .panel("colorPickerConfirm"),
                                drawingRect: chips.confirm,
                                pageIndex: Self.colorPickerConfirmRectIndex,
                                label: "确定",
                                comment: nil,
                                clipboardKey: nil
                            )
                        )
                    }
                } else {
                    let clippedHit = settingsHitRect(item, rect: drawingRect).intersection(panelBounds)
                    if !clippedHit.isNull && !clippedHit.isEmpty {
                        rects.append(
                            CandidateRect(
                                identifierIndex: item.identifierIndex,
                                selectIndex: item.selectIndex,
                                rect: clippedHit,
                                global: item.global,
                                command: item.command,
                                drawingRect: drawingRect,
                                pageIndex: item.identifierIndex,
                                label: [item.label, item.text].filter { !$0.isEmpty }.joined(separator: " "),
                                comment: item.comment,
                                clipboardKey: item.clipboardKey
                            )
                        )
                    }
                }
            }
            if item.style != .colorPreview {
                contentBottom = max(contentBottom, rowBottom + visualScrollY)
            }
        }

        expandedCandidateContentHeight = max(contentBottom - top, expandedCandidatePanelHeight())
        expandedSectionRects = sectionRects
        clipboardDeleteRects = []
        let previousScrollY = expandedCandidateScrollY
        coerceExpandedCandidateScroll()
        if expandedCandidateScrollY != previousScrollY {
            return expandedCandidateLayout()
        }
        return rects
    }

    /// Shrinks the SV square so hue strip + square + the pinned preview row always fit the panel.
    private func colorSquareHeight() -> CGFloat {
        let fixed = SettingsPanelLayout.pickerRowGap * 3
            + SettingsPanelLayout.hueStripHeight
            + SettingsPanelLayout.rowHeight
        return min(max(expandedCandidatePanelHeight() - fixed, 0), SettingsPanelLayout.colorSquareHeight)
    }

    private func panelColumns(for mode: KeyTaoFunctionPanelMode) -> Int? {
        switch mode {
        case .clipboard, .phrases:
            return 1
        case .settings:
            return 1
        case .rime:
            return nil
        }
    }

    private func toolbarLayout() -> [ToolbarRect] {
        if functionPanelActive {
            let barHeight = config.candidateBarHeightDp
            let leftPadding = panelGap * 1.5
            let bar = candidateBarItemMetrics()
            let chipHeight = bar.itemHeight
            let top = bar.itemTop
            let backCommand: String
            if settingsColorPickerOpen {
                backCommand = "colorPickerCancel"
            } else {
                backCommand = "close"
            }
            let backAction = ToolbarAction(
                label: "返回",
                command: .panel(backCommand),
                icon: .back
            )
            if functionPanelMode == .phrases, config.phrases.isEmpty {
                let width = toolbarChipWidth(backAction)
                return [ToolbarRect(
                    action: backAction,
                    rect: CGRect(x: leftPadding, y: 0, width: width, height: barHeight),
                    drawingRect: CGRect(x: leftPadding, y: top, width: width, height: chipHeight)
                )]
            }
            let activeAction = ToolbarAction(
                label: functionPanelTitle(),
                command: .panel(functionPanelModeName(functionPanelMode)),
                selected: true,
                icon: functionPanelMode == .clipboard ? .clipboard : (functionPanelMode == .rime ? .function : .edit)
            )
            let pasteAction = ToolbarAction(
                label: "粘贴",
                command: .edit("paste"),
                icon: editToolbarIcon("paste"),
                accessibilityLabel: "粘贴"
            )
            let clearAction = ToolbarAction(
                label: clipboardClearConfirmationPending ? "确认清空" : "清空",
                command: .panel("clearClipboardHistory")
            )
            let editAction = ToolbarAction(
                label: "编辑键盘设置",
                command: .panel("settings"),
                icon: .edit
            )
            let settingsAction = ToolbarAction(
                label: "设置",
                command: KeyTaoKeyCommand(type: KeyTaoCommandType.openPage, value: "settings", fallbackValue: nil),
                icon: .settings
            )
            let backWidth = toolbarChipWidth(backAction)
            let activeWidth = toolbarChipWidth(activeAction)
            let pasteWidth = toolbarChipWidth(pasteAction)
            let clearWidth = toolbarChipWidth(clearAction)
            let editWidth = toolbarChipWidth(editAction)
            let settingsWidth = toolbarChipWidth(settingsAction)
            let controlsWidth = functionPanelMode == .clipboard
                ? pasteWidth + 6 + (clipboardItems.isEmpty ? 0 : clearWidth + 6)
                : (functionPanelMode == .rime ? editWidth + 6 : 0)
            let hidesClipboardEntry = functionPanelMode == .clipboard && !config.clipboardHistoryEnabled
            let showsActiveEntry = !settingsColorPickerOpen && !hidesClipboardEntry
                && candidateBarContentWidth >= leftPadding * 2 + backWidth + activeWidth + settingsWidth + controlsWidth + 12
            let activeOffset = showsActiveEntry ? activeWidth + 6 : 0
            var rects = [
                ToolbarRect(
                    action: showsActiveEntry || settingsColorPickerOpen || hidesClipboardEntry ? backAction : activeAction,
                    rect: CGRect(x: leftPadding, y: top, width: backWidth, height: chipHeight)
                ),
            ]
            if showsActiveEntry {
                rects.append(ToolbarRect(
                    action: activeAction,
                    rect: CGRect(x: leftPadding + backWidth + 6, y: top, width: activeWidth, height: chipHeight)
                ))
            }
            if functionPanelMode == .clipboard {
                rects.append(
                    ToolbarRect(
                        action: pasteAction,
                        rect: CGRect(x: leftPadding + backWidth + activeOffset + 6, y: top, width: pasteWidth, height: chipHeight)
                    )
                )
                if !clipboardItems.isEmpty {
                    rects.append(
                        ToolbarRect(
                            action: clearAction,
                            rect: CGRect(
                                x: leftPadding + backWidth + activeOffset + pasteWidth + 12,
                                y: top,
                                width: clearWidth,
                                height: chipHeight
                            )
                        )
                    )
                }
            }
            rects.append(
                ToolbarRect(
                    action: settingsAction,
                    rect: CGRect(x: candidateBarContentWidth - leftPadding - settingsWidth, y: top, width: settingsWidth, height: chipHeight)
                )
            )
            if functionPanelMode == .rime {
                let settingsLeft = candidateBarContentWidth - leftPadding - settingsWidth
                rects.insert(
                    ToolbarRect(
                        action: editAction,
                        rect: CGRect(x: settingsLeft - 6 - editWidth, y: top, width: editWidth, height: chipHeight)
                    ),
                    at: rects.count - 1
                )
            }
            return rects.map { item in
                var item = item
                item.drawingRect = item.rect
                item.rect = CGRect(x: item.rect.minX, y: 0, width: item.rect.width, height: barHeight)
                return item
            }
        }
        if usesFullHeightSymbolKeyboard() {
            return []
        }
        let barHeight = config.candidateBarHeightDp
        if !state.candidatePanel.candidates.isEmpty || !displayedBarPreedit.isEmpty {
            return []
        }
        let bar = candidateBarItemMetrics()
        let chipHeight = bar.itemHeight
        let top = bar.itemTop
        let viewport = toolbarViewportRect()
        let actions = toolbarActions()
        let naturalWidths = actions.map { toolbarChipWidth($0) }
        let naturalGap: CGFloat = 6
        let naturalTotal = naturalWidths.reduce(0, +) + naturalGap * CGFloat(max(0, actions.count - 1))
        let compression = naturalTotal > 0 ? max(0.85, min(1, viewport.width / naturalTotal)) : 1
        let gap = naturalGap * compression
        let widths = naturalWidths.map { max(44, $0 * compression) }
        toolbarContentWidth = widths.reduce(0, +) + gap * CGFloat(max(0, actions.count - 1))
        toolbarScrollX = max(0, min(maxToolbarScroll(), toolbarScrollX))
        var x = viewport.minX - toolbarScrollX
        var rects: [ToolbarRect] = []
        for (action, chipWidth) in zip(actions, widths) {
            let drawingRect = CGRect(x: x, y: top, width: chipWidth, height: chipHeight)
            let hitRect = CGRect(x: x, y: 0, width: chipWidth, height: barHeight).intersection(viewport)
            if !hitRect.isNull, hitRect.width > 0 {
                rects.append(ToolbarRect(action: action, rect: hitRect, drawingRect: drawingRect))
            }
            x = drawingRect.maxX + gap
        }
        return rects
    }

    private func toolbarViewportRect() -> CGRect {
        let left = panelGap * 1.5
        let right = logoRect().minX - (bounds.width < 300 ? 4 : 8)
        return CGRect(x: left, y: 0, width: max(0, right - left), height: config.candidateBarHeightDp)
    }

    private func expandButtonRect() -> CGRect? {
        guard !state.candidatePanel.candidates.isEmpty else {
            return nil
        }
        let bar = candidateBarItemMetrics()
        let leftPadding = panelGap * 1.5
        let height = bar.itemHeight
        let width = min(38, max(30, height))
        return CGRect(x: candidateBarContentWidth - leftPadding - width, y: bar.itemTop, width: width, height: height)
    }

    private func logoRect() -> CGRect {
        let size: CGFloat = bounds.width < 300 ? 24 : 30
        let leftPadding = panelGap * 1.5
        let barHeight = config.candidateBarHeightDp
        return CGRect(x: candidateBarContentWidth - leftPadding - size, y: (barHeight - size) / 2, width: size, height: size)
    }

    private func candidateDrawItems(inlineOnly: Bool) -> [CandidateDrawItem] {
        if state.candidatePanel.candidates.isEmpty {
            return []
        }
        return state.candidatePanel.candidates.map { candidate in
            let global = panelCandidateGlobalIndex(candidate.index)
            return CandidateDrawItem(
                identifierIndex: candidate.index,
                selectIndex: inlineOnly ? global : global,
                label: theme.candidateLabel(candidate.label),
                text: candidate.text,
                comment: candidate.comment,
                selected: candidate.selected,
                global: true,
                command: nil
            )
        }
    }

    private func expandedCandidateItems() -> [CandidateDrawItem] {
        let items: [CandidateDrawItem]
        if functionPanelActive {
            switch functionPanelMode {
            case .rime:
                items = rimePanelItems()
            case .clipboard:
                items = clipboardPanelItems()
            case .settings:
                items = settingsPanelItems()
            case .phrases:
                items = panelItems(config.phrases.map { phrase in
                    PanelItem(label: "", text: phrase, command: .directInput(phrase), comment: nil)
                })
            }
        } else {
            items = rimePanelItems()
        }
        let signature = expandedCandidateItemsSignature(items)
        if signature == expandedCandidateItemsCacheSignature {
            return expandedCandidateItemsCache
        }
        expandedCandidateItemsCacheSignature = signature
        expandedCandidateItemsCache = items
        return items
    }

    private func expandedCandidateItemsSignature(_ items: [CandidateDrawItem]) -> String {
        let mode = functionPanelActive ? functionPanelMode : .rime
        let itemSignature = items.map { item -> String in
            // Split into typed statements: a single 13-element literal with mixed
            // ternaries and `??` makes the release type-checker time out.
            let selected: String = item.selected ? "1" : "0"
            let global: String = item.global ? "1" : "0"
            let commandType: String = item.command?.type ?? ""
            let commandValue: String = item.command?.value ?? ""
            let commandFallback: String = item.command?.fallbackValue ?? ""
            var parts: [String] = [String(item.identifierIndex), String(item.selectIndex), item.label, item.text]
            parts.append(item.comment ?? "")
            parts.append(selected)
            parts.append(global)
            parts.append(commandType)
            parts.append(commandValue)
            parts.append(commandFallback)
            parts.append(item.clipboardKey ?? "")
            parts.append(String(describing: item.style))
            parts.append(item.statusLabel ?? "")
            return parts.joined(separator: "\u{0}")
        }.joined(separator: "\u{1}")
        return [
            functionPanelActive ? "1" : "0",
            functionPanelModeName(mode),
            panelColumns(for: mode).map { String($0) } ?? "flow",
            itemSignature,
        ].joined(separator: "|")
    }

    private func rimePanelItems() -> [CandidateDrawItem] {
        if functionPanelActive && functionPanelMode == .rime {
            if rimeOptionsLoading && rimeOptionsState == .empty && rimeProgress == nil {
                return []
            }
            var schemas = rimeOptionsState.schemas
            if let current = rimeOptionsState.currentSchema,
               !schemas.contains(where: { $0.id == current.id }) {
                schemas.append(current)
            }
            if rimeOptionsState.packages.contains(where: {
                !$0.active && $0.ready && $0.packageKey == "easy_en" && $0.schemas.contains { $0.id == "easy_en" }
            }) {
                schemas.removeAll { $0.id == "easy_en" }
            }
            var items = [
                CandidateDrawItem(
                    identifierIndex: -2000,
                    selectIndex: -2000,
                    label: "输入方案",
                    text: "",
                    comment: nil,
                    selected: false,
                    global: false,
                    command: nil,
                    style: .section
                ),
            ]
            if let message = rimeProgress {
                items.append(CandidateDrawItem(
                    identifierIndex: -2001, selectIndex: -2001,
                    label: message, text: "", comment: nil,
                    selected: false, global: false, command: nil, style: .empty
                ))
            }
            if rimeOptionsLoading && rimeOptionsState == .empty { return items }
            items.append(contentsOf: schemas.enumerated().map { index, schema in
                CandidateDrawItem(
                    identifierIndex: -2100 - index,
                    selectIndex: -2100 - index,
                    label: "",
                    text: schema.name,
                    comment: nil,
                    selected: schema.id == rimeOptionsState.currentSchema?.id,
                    global: false,
                    command: KeyTaoKeyCommand(
                        type: KeyTaoCommandType.rimeSchema,
                        value: schema.id,
                        fallbackValue: nil
                    ),
                    style: .schema
                )
            })
            for package in rimeOptionsState.packages where !package.active && package.ready {
                for schema in package.schemas {
                    let index = -10000 - items.count
                    items.append(CandidateDrawItem(
                        identifierIndex: index,
                        selectIndex: index,
                        label: "",
                        text: schema.name,
                        comment: nil,
                        selected: package.packageKey == "easy_en" && schema.id == rimeOptionsState.currentSchema?.id,
                        global: false,
                        command: KeyTaoKeyCommand(
                            type: KeyTaoCommandType.rimeSchema,
                            value: schema.id,
                            fallbackValue: package.packageKey
                        ),
                        style: .schema
                    ))
                }
            }
            items.append(
                CandidateDrawItem(
                    identifierIndex: -3000,
                    selectIndex: -3000,
                    label: "选项",
                    text: "",
                    comment: nil,
                    selected: false,
                    global: false,
                    command: nil,
                    style: .section
                )
            )
            let switchEntries = KeyTaoRimeSwitchPanel.resolveEntries(
                switches: rimeOptionsState.switches,
                options: rimeOptionsState.options,
                hideAsciiMode: config.englishMode == "schema" && rimeOptionsState.englishSchemaID != nil
            )
            if switchEntries.isEmpty {
                items.append(
                    CandidateDrawItem(
                        identifierIndex: -3100,
                        selectIndex: -3100,
                        label: "当前方案没有可用选项",
                        text: "",
                        comment: nil,
                        selected: false,
                        global: false,
                        command: nil,
                        style: .empty
                    )
                )
            } else {
                var nextSwitchItemIndex = -3100
                var nextRadioGroupID = 1
                func allocItemIndex() -> Int {
                    defer { nextSwitchItemIndex -= 1 }
                    return nextSwitchItemIndex > -3999 ? nextSwitchItemIndex : (Int.min + items.count)
                }
                for entry in switchEntries {
                    switch entry {
                    case let .toggle(title, optionName, action, enabled):
                        let itemIndex = allocItemIndex()
                        items.append(
                            CandidateDrawItem(
                                identifierIndex: itemIndex,
                                selectIndex: itemIndex,
                                label: title,
                                text: "",
                                comment: nil,
                                selected: enabled,
                                global: false,
                                command: KeyTaoKeyCommand(
                                    type: KeyTaoCommandType.rimeOption,
                                    value: optionName,
                                    fallbackValue: action
                                ),
                                style: .option
                            )
                        )
                    case let .choiceGroup(title, options, _):
                        let groupID = nextRadioGroupID
                        nextRadioGroupID += 1
                        for option in options {
                            let itemIndex = allocItemIndex()
                            items.append(
                                CandidateDrawItem(
                                    identifierIndex: itemIndex,
                                    selectIndex: itemIndex,
                                    label: title,
                                    text: option.label,
                                    comment: nil,
                                    selected: option.selected,
                                    global: false,
                                    command: KeyTaoKeyCommand(
                                        type: KeyTaoCommandType.rimeOption,
                                        value: option.optionName,
                                        fallbackValue: option.action
                                    ),
                                    style: .radioOption,
                                    radioGroupID: groupID
                                )
                            )
                        }
                    }
                }
            }
            if !rimeOptionsState.showThemeAccessHint, !rimeOptionsState.keyboards.isEmpty {
                items.append(
                    CandidateDrawItem(
                        identifierIndex: -4000,
                        selectIndex: -4000,
                        label: "键盘切换",
                        text: "",
                        comment: nil,
                        selected: false,
                        global: false,
                        command: nil,
                        style: .section
                    )
                )
                let keyboards = rimeOptionsState.keyboards
                var variantGroupCounter = 0
                for rowStart in stride(from: 0, to: keyboards.count, by: 2) {
                    let rowEnd = min(rowStart + 2, keyboards.count)
                    var activeInRow: KeyTaoKeyboardOption?
                    for index in rowStart..<rowEnd {
                        let keyboard = keyboards[index]
                        items.append(
                            CandidateDrawItem(
                                identifierIndex: -4100 - index,
                                selectIndex: -4100 - index,
                                label: "",
                                text: keyboard.name,
                                comment: keyboard.recommended ? "推荐" : nil,
                                selected: keyboard.current,
                                global: false,
                                command: KeyTaoKeyCommand(
                                    type: KeyTaoCommandType.setting,
                                    value: "keyboardProfile",
                                    fallbackValue: keyboard.selectionTargetID
                                ),
                                style: .schema
                            )
                        )
                        if keyboard.current && keyboard.variants.count >= 2 && activeInRow == nil {
                            activeInRow = keyboard
                        }
                    }
                    if let activeKeyboard = activeInRow {
                        variantGroupCounter += 1
                        let groupID = -4200 - variantGroupCounter
                        let variantTitle = "\(activeKeyboard.name) 变体"
                        for (vIndex, variant) in activeKeyboard.variants.enumerated() {
                            let itemIndex = -4300 - variantGroupCounter * 16 - vIndex
                            items.append(
                                CandidateDrawItem(
                                    identifierIndex: itemIndex,
                                    selectIndex: itemIndex,
                                    label: variantTitle,
                                    text: variant.name,
                                    comment: nil,
                                    selected: variant.current,
                                    global: false,
                                    command: KeyTaoKeyCommand(
                                        type: KeyTaoCommandType.setting,
                                        value: "keyboardProfile",
                                        fallbackValue: variant.id
                                    ),
                                    style: .radioOption,
                                    radioGroupID: groupID
                                )
                            )
                        }
                    }
                }
            }
            if rimeOptionsState.showThemeAccessHint {
                let sectionIndex = Int.min + items.count
                items.append(CandidateDrawItem(
                    identifierIndex: sectionIndex, selectIndex: sectionIndex,
                    label: "主题与键盘", text: "", comment: nil,
                    selected: false, global: false, command: nil, style: .section
                ))
                let hintIndex = Int.min + items.count
                items.append(CandidateDrawItem(
                    identifierIndex: hintIndex, selectIndex: hintIndex,
                    label: "开启「允许完全访问」后可切换主题和键盘", text: "", comment: nil,
                    selected: false, global: false, command: nil, style: .empty
                ))
                return items
            }
            let themeSections = [("solid", "纯色"), ("custom", "定制")]
            for (category, title) in themeSections {
                let themes = rimeOptionsState.themes.filter { ($0.category == "solid" ? "solid" : "custom") == category }
                guard !themes.isEmpty else { continue }
                let sectionIndex = Int.min + items.count
                items.append(CandidateDrawItem(
                    identifierIndex: sectionIndex, selectIndex: sectionIndex,
                    label: "主题 · \(title)", text: "", comment: nil,
                    selected: false, global: false, command: nil, style: .section
                ))
                for theme in themes {
                    let themeIndex = Int.min + items.count
                    items.append(CandidateDrawItem(
                        identifierIndex: themeIndex,
                        selectIndex: themeIndex,
                        label: "",
                        text: theme.name,
                        comment: nil,
                        selected: theme.current,
                        global: false,
                        command: KeyTaoKeyCommand(
                            type: KeyTaoCommandType.setting,
                            value: "theme",
                            fallbackValue: theme.id
                        ),
                        style: .schema
                    ))
                }
            }
            return items
        }
        let source = !expandedCandidates.isEmpty
            ? expandedCandidates
            : (!state.nativeCandidates.isEmpty
                ? Array(state.nativeCandidates)
                : state.candidatePanel.candidates.map {
                    KeyTaoCandidate(
                        text: $0.text,
                        comment: $0.comment,
                        index: panelCandidateGlobalIndex($0.index)
                    )
                })
        let selected = selectedGlobalCandidateIndex()
        return source.enumerated().map { index, candidate in
            let globalIndex = candidate.index ?? (expandedCandidates.isEmpty ? panelCandidateGlobalIndex(index) : index)
            return CandidateDrawItem(
                identifierIndex: globalIndex,
                selectIndex: globalIndex,
                label: "\(globalIndex + 1)\(theme.mobile.candidateBar.labelSuffix ?? ".")",
                text: candidate.text,
                comment: candidate.comment,
                selected: globalIndex == selected,
                global: true,
                command: nil
            )
        }
    }

    private func clipboardPanelItems() -> [CandidateDrawItem] {
        guard !config.clipboardHideSensitive || !hostTraits.isSensitive else { return [] }
        return clipboardItems.filter { config.clipboardHistoryEnabled || $0.pinned }.enumerated().map { index, entry in
            let isMedia = entry.text == nil
            let size = entry.size >= 1024 * 1024
                ? String(format: "%.1f MB", Double(entry.size) / (1024 * 1024))
                : String(format: "%.1f KB", Double(entry.size) / 1024)
            let title = entry.mime?.hasPrefix("image/") == true
                ? (entry.width > 0 && entry.height > 0 ? "图片 \(entry.width)×\(entry.height)" : "图片")
                : (entry.name ?? "文件")
            return CandidateDrawItem(
                identifierIndex: -1000 - index,
                selectIndex: -1000 - index,
                label: entry.pinned ? "已置顶" : "剪贴 \(index + 1)",
                text: isMedia ? "\(title) · \(size)" : entry.preview,
                comment: isMedia ? "复制到剪贴板" : nil,
                selected: false,
                global: false,
                command: isMedia ? .panel("pasteMedia:\(entry.key)") : .directInput(entry.text ?? ""),
                clipboardKey: entry.key,
                clipboardEntry: entry,
                style: isMedia ? .media : .standard
            )
        }
    }

    private func colorPickerPanelItems() -> [CandidateDrawItem] {
        let dragCommand = KeyTaoKeyCommand.panel("colorPickerDrag")
        return [
            CandidateDrawItem(
                identifierIndex: -4900, selectIndex: -4900, label: "色相", text: "",
                comment: nil, selected: false, global: false, command: dragCommand, style: .colorHue
            ),
            CandidateDrawItem(
                identifierIndex: -4901, selectIndex: -4901, label: "饱和度与亮度", text: "",
                comment: nil, selected: false, global: false, command: dragCommand, style: .colorSquare
            ),
            CandidateDrawItem(
                identifierIndex: -4902, selectIndex: -4902, label: "当前颜色", text: "",
                comment: nil, selected: false, global: false, command: nil, style: .colorPreview
            ),
        ]
    }

    private func settingsPanelItems() -> [CandidateDrawItem] {
        if settingsColorPickerOpen { return colorPickerPanelItems() }
        let scheme = ["auto", "light", "dark"].contains(theme.ui.colorScheme) ? theme.ui.colorScheme : "auto"
        let nextScheme = scheme == "auto" ? "light" : (scheme == "light" ? "dark" : "auto")
        let currentAccent = (theme.ui.accentColor ?? theme.mobile.candidateBar.selectedLabelColor).hex
        let swatches = Self.accentPresets + [Self.customSwatch]
        var index = -4000
        func nextIndex() -> Int { defer { index -= 1 }; return index }
        func section(_ label: String) -> CandidateDrawItem {
            let id = nextIndex()
            return CandidateDrawItem(
                identifierIndex: id, selectIndex: id, label: label, text: "", comment: nil,
                selected: false, global: false, command: nil, style: .section
            )
        }
        func toggle(_ label: String, _ key: String, _ enabled: Bool) -> CandidateDrawItem {
            let id = nextIndex()
            return CandidateDrawItem(
                identifierIndex: id, selectIndex: id, label: label, text: enabled ? "开" : "关",
                comment: nil, selected: enabled, global: false,
                command: KeyTaoKeyCommand(type: KeyTaoCommandType.setting, value: key, fallbackValue: String(!enabled)),
                style: .option
            )
        }
        func slider(
            _ label: String,
            _ key: String,
            _ value: CGFloat,
            _ minimum: CGFloat,
            _ maximum: CGFloat,
            _ step: CGFloat,
            _ text: String
        ) -> CandidateDrawItem {
            let id = nextIndex()
            return CandidateDrawItem(
                identifierIndex: id, selectIndex: id, label: label, text: text,
                comment: nil, selected: false, global: false,
                command: KeyTaoKeyCommand(type: KeyTaoCommandType.setting, value: key, fallbackValue: String(Double(value))),
                style: .slider, minimumValue: minimum, maximumValue: maximum, value: value, step: step
            )
        }
        func indexed(_ makeItem: (Int) -> CandidateDrawItem) -> CandidateDrawItem {
            let id = nextIndex()
            return makeItem(id)
        }
        let items: [CandidateDrawItem?] = [
            section("外观"),
            indexed { id in CandidateDrawItem(
                identifierIndex: id, selectIndex: id, label: "主题色", text: currentAccent,
                comment: nil, selected: true, global: false,
                command: KeyTaoKeyCommand(type: KeyTaoCommandType.setting, value: "accentColor", fallbackValue: currentAccent),
                style: .swatches, swatches: swatches
            ) },
            indexed { id in CandidateDrawItem(
                identifierIndex: id, selectIndex: id, label: "配色", text: schemeLabel(scheme),
                comment: nil, selected: scheme != "auto", global: false,
                command: KeyTaoKeyCommand(type: KeyTaoCommandType.setting, value: "colorScheme", fallbackValue: nextScheme),
                style: .option, statusLabel: "切换", swatches: ["auto", "light", "dark"]
            ) },
            slider("候选字号", "candidateFontScale", settingsConfig.candidateFontScale, 0.8, 1.4, 0.1, String(format: "%.1f×", Double(settingsConfig.candidateFontScale))),
            toggle("键角提示", "keyHintVisible", settingsConfig.keyHintVisible),
            settingsConfig.hasMnemonics ? toggle("键位助记", "mnemonicHintsEnabled", settingsConfig.mnemonicHintsEnabled) : nil,
            section("布局"),
            slider("键盘高度", "keyboardHeightDp", settingsConfig.keyboardHeightDp, 160, 420, 2, "\(Int(settingsConfig.keyboardHeightDp.rounded())) dp"),
            slider("候选栏高度", "candidateBarHeightDp", settingsConfig.candidateBarHeightDp, 36, 96, 1, "\(Int(settingsConfig.candidateBarHeightDp.rounded())) dp"),
            settingsConfig.numberRow == "auto" ? toggle("常驻数字行", "numberRowEnabled", settingsConfig.numberRowEnabled) : nil,
            section("反馈"),
            toggle("震动", "haptics.enabled", settingsConfig.hapticsEnabled),
            slider("强度", "haptics.intensity", CGFloat(settingsConfig.hapticIntensity), 1, 100, 1, "\(settingsConfig.hapticIntensity)"),
            toggle("按键音", "keySoundEnabled", settingsConfig.keySoundEnabled),
            slider("按键音量", "keySoundVolume", CGFloat(settingsConfig.keySoundVolume), 0, 100, 1, "\(settingsConfig.keySoundVolume)"),
            toggle("按键预览气泡", "keyPreviewEnabled", settingsConfig.keyPreviewEnabled),
            indexed { id in CandidateDrawItem(
                identifierIndex: id, selectIndex: id, label: "更多设置 App", text: "",
                comment: nil, selected: false, global: false,
                command: KeyTaoKeyCommand(type: KeyTaoCommandType.openPage, value: "settings", fallbackValue: nil),
                style: .option
            ) },
            indexed { id in CandidateDrawItem(
                identifierIndex: id, selectIndex: id, label: "恢复默认", text: "",
                comment: nil, selected: false, global: false,
                command: KeyTaoKeyCommand(type: KeyTaoCommandType.setting, value: "reset", fallbackValue: "true"),
                style: .option
            ) },
        ]
        return items.compactMap { $0 }
    }

    private func schemeLabel(_ value: String) -> String {
        value == "light" ? "白天" : (value == "dark" ? "夜间" : "自动")
    }

    private struct PanelItem {
        var label: String
        var text: String
        var command: KeyTaoKeyCommand
        var comment: String?
    }

    private func panelItems(_ items: [PanelItem]) -> [CandidateDrawItem] {
        items.enumerated().map { index, item in
            CandidateDrawItem(
                identifierIndex: -1000 - index,
                selectIndex: -1000 - index,
                label: item.label,
                text: item.text,
                comment: item.comment,
                selected: false,
                global: false,
                command: item.command
            )
        }
    }

    private func panelItems(_ items: PanelItem...) -> [CandidateDrawItem] {
        panelItems(items)
    }

    private func candidateWidth(_ item: CandidateDrawItem, stacked: Bool) -> CGFloat {
        let scale = stacked ? stackedCandidateTextScale() : 1
        let bandHeight = stacked ? max(1, inlineCandidateHeight(stacked: true) * 0.6) : inlineCandidateHeight(stacked: false)
        func fittedWidth(_ text: String, size: CGFloat) -> CGFloat {
            guard !text.isEmpty else { return 0 }
            let font = KeyTaoIOSTextMetrics.fittedFont(themedFont(size: size, weight: theme.font.weight), maxHeight: bandHeight)
            return KeyTaoIOSTextMetrics.measureWidth(text, font: font)
        }
        let labelWidth = fittedWidth(item.label, size: candidateLabelSize() * scale)
        let bodyWidth = fittedWidth(item.text, size: candidateTextSize() * scale)
        let commentWidth = theme.mobile.candidateBar.showComment ? (item.comment.map { fittedWidth($0, size: candidateCommentSize() * scale) } ?? 0) : 0
        let widths = stacked ? [labelWidth, max(bodyWidth, commentWidth)] : [labelWidth, bodyWidth, commentWidth]
        let segmentCount = widths.filter { $0 > 0 }.count
        let gaps = CGFloat(max(0, segmentCount - 1)) * candidateInlineGap()
        let width = widths.reduce(0, +) + gaps + candidatePaddingX() * 2
        return stacked ? ceil(width) : width
    }

    private func belowComment(_ item: CandidateDrawItem) -> String? {
        let candidateBar = theme.mobile.candidateBar
        guard candidateBar.commentPosition == "below", candidateBar.showComment, item.command == nil,
              let comment = item.comment, comment.contains(where: { !$0.isWhitespace }) else { return nil }
        return comment
    }

    private func inlineCandidateHeight(stacked: Bool) -> CGFloat {
        _ = stacked
        if hasInlineBarPreedit {
            return twoLineCandidateBarLayout().candidateHeight
        }
        return candidateBarItemMetrics().itemHeight
    }

    private func stackedCandidateTextScale() -> CGFloat {
        let textSize = candidateTextSize()
        let commentSize = candidateCommentSize()
        let textHeight = KeyTaoIOSTextMetrics.metrics(for: themedFont(size: textSize, weight: theme.font.weight))
            .requiredBoxHeight(forPointSize: textSize)
        let commentHeight = KeyTaoIOSTextMetrics.metrics(for: themedFont(size: commentSize, weight: theme.font.weight))
            .requiredBoxHeight(forPointSize: commentSize)
        let availableHeight = max(1, inlineCandidateHeight(stacked: true) - (hasInlineBarPreedit ? 2 : 4))
        return max(0, min(1, availableHeight / max(1, textHeight + commentHeight + 1)))
    }

    private func toolbarChipWidth(_ action: ToolbarAction, horizontalPadding: CGFloat = 22, minimumWidth: CGFloat? = nil) -> CGFloat {
        if action.icon != nil && (action.secondaryLabel?.isEmpty ?? true) {
            return minimumWidth ?? 46
        }
        let labelWidth = textWidth(action.label, size: labelSize)
        return max(labelWidth + horizontalPadding, minimumWidth ?? 48)
    }

    private func activeRows() -> [[KeyTaoKeySpec]] {
        var rows = config.rows(for: layerMode, english: isEnglishMode)
        if layerMode == .letters {
            if config.numberRowEnabled, config.numberRow != "hidden",
               isEnglishMode || config.numberRow == "auto", !rows.isEmpty {
                rows.insert(persistentNumberRow(), at: 0)
            }
        }
        if usesCategorizedSymbolKeyboard(rows) {
            return rows
        }
        return applyInputModeSwitchKey(to: applyEngineCapabilities(to: rows))
    }

    /// Without `RimeChangePage` the common layer degrades paging to a
    /// synthesized `-`/`=`. A schema that does not import the default
    /// `paging_with_minus_equal` bindings types those characters into the
    /// composition instead of turning the page, so the key is removed from the
    /// layout rather than offered as a control that corrupts the code (D4).
    /// The runtime is asked for the bit; nothing here assumes an OS.
    private func applyEngineCapabilities(to rows: [[KeyTaoKeySpec]]) -> [[KeyTaoKeySpec]] {
        guard !capabilities.nativePaging else {
            return rows
        }
        let filtered = rows
            .map { row in row.filter { !$0.isCandidatePagingKey } }
            .filter { !$0.isEmpty }
        // A layout made of nothing but paging keys would collapse the keyboard
        // and take Apple's mandatory switch key with it, so keep it drawn and
        // let the controller refuse the command instead.
        return filtered.isEmpty ? rows : filtered
    }

    /// Apple requires every custom keyboard to offer a way out to another
    /// keyboard whenever `needsInputModeSwitchKey` is true. The layout comes
    /// from user-editable YAML, so the key is enforced here instead of trusting
    /// whatever `keyboard.yaml` happens to contain.
    private func applyInputModeSwitchKey(to rows: [[KeyTaoKeySpec]]) -> [[KeyTaoKeySpec]] {
        guard !rows.isEmpty else {
            return rows
        }
        let hasSwitchKey = rows.contains { row in
            row.contains { actionForMode($0).type == KeyTaoCommandType.keyboardPicker }
        }
        if showsInputModeSwitchKey {
            guard !hasSwitchKey else {
                return rows
            }
            var next = rows
            let index = next.count - 1
            next[index] = insertingInputModeSwitchKey(into: next[index])
            return next
        }
        guard hasSwitchKey else {
            return rows
        }
        return rows.map { row in
            row.filter { actionForMode($0).type != KeyTaoCommandType.keyboardPicker }
        }
    }

    private func insertingInputModeSwitchKey(into row: [KeyTaoKeySpec]) -> [KeyTaoKeySpec] {
        let switchKey = KeyTaoKeySpec(
            label: "🌐",
            accessibilityLabel: "切换键盘",
            weight: Self.inputModeSwitchKeyWeight,
            action: KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardPicker, value: nil, fallbackValue: nil)
        )
        return insertingSystemKey(switchKey, into: row, at: 0)
    }

    private func insertingSystemKey(_ key: KeyTaoKeySpec, into row: [KeyTaoKeySpec], at index: Int) -> [KeyTaoKeySpec] {
        var next = row
        // The bottom row already scales all weights to fit the available width.
        next.insert(key, at: index)
        return next
    }

    private func persistentNumberRow() -> [KeyTaoKeySpec] {
        let digits = Array("1234567890")
        let symbols = Array("!@#$%^&*()")
        return digits.enumerated().map { index, ch in
            let digit = String(ch)
            let symbol = String(symbols[index])
            return KeyTaoKeySpec(
                label: digit,
                value: digit,
                rimeValue: nil,
                hint: symbol,
                weight: 1,
                style: nil,
                action: .input(digit),
                swipeUp: nil,
                swipeDown: nil,
                longPress: .input(symbol),
                asciiLongPress: .input(symbol),
                asciiLabel: digit,
                asciiValue: digit,
                asciiAction: .input(digit),
                alternates: [KeyTaoKeyAlternate(label: symbol, value: symbol)],
                asciiAlternates: [KeyTaoKeyAlternate(label: symbol, value: symbol)]
            )
        }
    }

    private func toolbarActions() -> [ToolbarAction] {
        let base = baseToolbarActions()
        if !config.toolbarButtons.isEmpty {
            return buildCustomToolbarActions(base: base)
        }
        let byID = Dictionary(uniqueKeysWithValues: base.compactMap { action in
            action.id.map { ($0, action) }
        })
        return keyTaoToolbarActionOrder(
            config.toolbarActionOrder,
            available: base.compactMap(\.id),
            clipboardHistoryEnabled: config.clipboardHistoryEnabled
        ).compactMap { byID[$0] }
    }

    private func buildCustomToolbarActions(base: [ToolbarAction]) -> [ToolbarAction] {
        let byID = Dictionary(uniqueKeysWithValues: base.compactMap { action in
            action.id.map { ($0, action) }
        })
        var result: [ToolbarAction] = []
        for spec in config.toolbarButtons {
            guard spec.enabled else { continue }
            if spec.id == "clipboard" && !config.clipboardHistoryEnabled && spec.action == nil {
                continue
            }
            guard let command = spec.action ?? (spec.id == "phrases" ? .panel("phrases") : nil) else {
                guard var builtIn = byID[spec.id] else { continue }
                if let words = KeyTaoEditHintGlyphs.toolbarWords(spec.label) {
                    builtIn.label = words
                    builtIn.icon = nil
                }
                if let longPress = spec.longPress {
                    builtIn.longPressCommand = longPress
                }
                if let icon = parseToolbarIcon(spec.icon) {
                    builtIn.icon = icon
                }
                result.append(builtIn)
                continue
            }
            let face = KeyTaoEditHintGlyphs.toolbarFace(label: spec.label, command: command)
            var action = ToolbarAction(
                label: face.text,
                command: command,
                selected: isToolbarCommandSelected(command),
                icon: face.glyph.map { toolbarIcon(for: command, glyph: $0, name: face.text) },
                longPressCommand: spec.longPress,
                id: spec.id
            )
            if command.type == KeyTaoCommandType.mode {
                let fixedEnglish = Self.fixedModeIsEnglish(command.value)
                let english = fixedEnglish ?? isEnglishMode
                action.accessibilityLabel = english ? "英文" : "中文"
                if fixedEnglish == nil {
                    action.accessibilityHint = english ? "点按切换到中文" : "点按切换到英文"
                }
                if KeyTaoEditHintGlyphs.toolbarWords(spec.label) == nil {
                    action.icon = english ? .languageLatin : .languageChinese
                }
            }
            if let icon = parseToolbarIcon(spec.icon) {
                action.icon = icon
            }
            result.append(action)
        }
        return result
    }

    /// The AI mark moves and the layout icon follows the current layout; the rest are plain icons.
    private func toolbarIcon(for command: KeyTaoKeyCommand, glyph: String, name: String) -> KeyTaoToolbarIcon {
        switch command.type {
        case KeyTaoCommandType.panel where command.value == "ai": return .ai
        case KeyTaoCommandType.floating: return .layout
        default: return .action(glyph: glyph, name: name)
        }
    }

    private func isToolbarCommandSelected(_ command: KeyTaoKeyCommand) -> Bool {
        switch command.type {
        case KeyTaoCommandType.panel:
            guard functionPanelActive, let value = command.value else { return false }
            return value == functionPanelModeName(functionPanelMode)
        case KeyTaoCommandType.keyboardMode:
            if command.value == "emoji:last" {
                return isEmojiLayer
            }
            let target = config.normalizedLayer(navigation.resolve(command.value).id)
            return target == layerMode
        case KeyTaoCommandType.mode:
            return Self.fixedModeIsEnglish(command.value).map { $0 == isEnglishMode } ?? false
        case KeyTaoCommandType.floating:
            return layoutPresentation.isEnabled
        default:
            return false
        }
    }

    private func parseToolbarIcon(_ name: String?) -> KeyTaoToolbarIcon? {
        switch name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "ai": return .ai
        case "function", "rime": return .function
        case "language": return isEnglishMode ? .languageLatin : .languageChinese
        case "alphabet_chinese", "alphabet-chinese", "chinese": return .languageChinese
        case "alphabet_latin", "alphabet-latin", "latin", "english": return .languageLatin
        case "selection", "editor": return .selection
        case "clipboard": return .clipboard
        case "clipboard_text", "clipboard-text", "paste": return editToolbarIcon("paste")
        case "selectall", "select_all", "select-all": return editToolbarIcon("selectAll")
        case "copy": return editToolbarIcon("copy")
        case "cut", "scissors": return editToolbarIcon("cut")
        case "undo", "arrow-back-up", "arrow_back_up": return editToolbarIcon("undo")
        case "redo", "arrow-forward-up", "arrow_forward_up": return editToolbarIcon("redo")
        case "emoji": return .emoji
        case "layout", "floating", "onehanded", "one_handed": return .layout
        case "back": return .back
        case "edit": return .edit
        case "settings": return .settings
        default: return nil
        }
    }

    private func editToolbarIcon(_ verb: String) -> KeyTaoToolbarIcon? {
        KeyTaoEditHintGlyphs.toolbarAction(.edit(verb)).map { .action(glyph: $0.glyph, name: $0.name) }
    }

    private func baseToolbarActions() -> [ToolbarAction] {
        let function = ToolbarAction(
            label: "Rime",
            command: KeyTaoKeyCommand(type: KeyTaoCommandType.panel, value: "rime", fallbackValue: nil),
            selected: functionPanelActive && functionPanelMode == .rime,
            icon: .function,
            id: "rime"
        )
        let languageToggle = languageToggleAction()
        let layoutModeName = layoutPresentation.displayedMode == .split ? "分栏" : "单手"
        let layout = ToolbarAction(
            label: layoutPresentation.isEnabled ? "退出\(layoutModeName)" : layoutModeName,
            command: KeyTaoKeyCommand(type: KeyTaoCommandType.floating, value: nil, fallbackValue: nil),
            selected: layoutPresentation.isEnabled,
            icon: .layout,
            id: "layout"
        )
        return [
            function,
            languageToggle,
            ToolbarAction(label: "AI", command: .panel("ai"), icon: .ai, id: "ai"),
            ToolbarAction(label: "选择", command: KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: "editor", fallbackValue: nil), selected: layerMode.id == "editor", icon: .selection, id: "editor"),
            ToolbarAction(
                label: "剪贴板",
                command: KeyTaoKeyCommand(type: KeyTaoCommandType.panel, value: "clipboard", fallbackValue: nil),
                selected: functionPanelActive && functionPanelMode == .clipboard,
                icon: .clipboard,
                longPressCommand: .panel("clearClipboardHistoryNow"),
                id: "clipboard"
            ),
            ToolbarAction(
                label: "Emoji",
                command: KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: "emoji:last", fallbackValue: nil),
                selected: isEmojiLayer,
                icon: .emoji,
                id: "emoji"
            ),
            layout,
        ]
    }

    private func drawLayoutInteractionHints() {
        guard layoutPresentation.isCompact else {
            return
        }
        let color = theme.mobile.candidateBar.commentColor.uiColor
        color.setFill()
        let handleWidth = max(2, theme.mobile.keyboard.key.borderWidth)
        let handleHeight = min(30, bounds.height * 0.12)
        let x = layoutPresentation.side == .left
            ? bounds.maxX - handleWidth - 2
            : bounds.minX + 2
        UIBezierPath(
            roundedRect: CGRect(
                x: x,
                y: bounds.midY - handleHeight / 2,
                width: handleWidth,
                height: handleHeight
            ),
            cornerRadius: handleWidth / 2
        ).fill()
    }

    private func languageToggleAction() -> ToolbarAction {
        ToolbarAction(
            label: isEnglishMode ? "英" : "中",
            command: KeyTaoKeyCommand(type: KeyTaoCommandType.mode, value: nil, fallbackValue: nil),
            icon: isEnglishMode ? .languageLatin : .languageChinese,
            longPressCommand: KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: "symbols:last", fallbackValue: nil),
            id: "language",
            accessibilityLabel: isEnglishMode ? "英文" : "中文",
            accessibilityHint: isEnglishMode ? "点按切换到中文" : "点按切换到英文"
        )
    }

    private func isCandidatePageCommand(_ command: KeyTaoKeyCommand) -> Bool {
        command.type == KeyTaoCommandType.previousCandidatePage || command.type == KeyTaoCommandType.nextCandidatePage
    }

    private func handleToolbarCommand(_ command: KeyTaoKeyCommand) {
        if isCandidatePageCommand(command), !toolbarRects.contains(where: { $0.action.command == command }) {
            return
        }
        if command.type == KeyTaoCommandType.keyboardMode {
            let target = config.normalizedLayer(navigation.resolve(command.value).id)
            if target == layerMode || (command.value == "emoji:last" && isEmojiLayer) {
                navigate(to: .layer("back"))
                return
            }
        }
        if command.type == KeyTaoCommandType.panel,
           functionPanelActive,
           command.value == functionPanelModeName(functionPanelMode) {
            closeCandidatePanel()
            return
        }
        performSelectionFeedback()
        dispatchKeyCommand(command)
    }

    func dispatchKeyCommandForTesting(_ command: KeyTaoKeyCommand) {
        dispatchKeyCommand(command)
    }

    func replayHandwritingDeferredCommand(_ command: KeyTaoKeyCommand) {
        dispatchKeyCommand(command, bypassHandwritingIntercept: true)
    }

    private func dispatchKeyCommand(_ command: KeyTaoKeyCommand, bypassHandwritingIntercept: Bool = false) {
        if !bypassHandwritingIntercept,
           (handwritingPadVisible || handwritingHasCandidates),
           delegate?.keyboardView(self, shouldInterceptHandwritingKeyCommand: command) == true {
            return
        }
        let isClipboardSuggestionCommand = command.type == KeyTaoCommandType.panel
            && (command.value == "pasteClipboardSuggestion"
                || command.value?.hasPrefix("pasteClipboardSuggestion:") == true
                || command.value == "dismissClipboardSuggestion")
        let consumesClipboardSuggestion = [
            KeyTaoCommandType.input,
            KeyTaoCommandType.directInput,
            KeyTaoCommandType.rimeInput,
            KeyTaoCommandType.space,
            KeyTaoCommandType.enter,
            KeyTaoCommandType.backspace,
            KeyTaoCommandType.backspaceGesture,
            KeyTaoCommandType.edit,
        ].contains(command.type)
        if consumesClipboardSuggestion {
            clearClipboardSuggestion(consume: true)
        } else if command.type != KeyTaoCommandType.shift && !isClipboardSuggestionCommand {
            clearClipboardSuggestion(consume: false)
        }
        let returnsAfterPaste = functionPanelActive && functionPanelMode == .clipboard
            && config.clipboardReturnAfterPaste && command.type == KeyTaoCommandType.edit && command.value == "paste"
        if command.type == KeyTaoCommandType.mode, isEmojiSearching {
            let value = command.value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if value == "chinese" || value == "zh" || value == "cn" {
                if isSearchEnglish { toggleSearchLanguage() }
            } else if value == "english" || value == "ascii" || value == "en" {
                if !isSearchEnglish { toggleSearchLanguage() }
            } else {
                toggleSearchLanguage()
            }
            return
        }
        if command.type == KeyTaoCommandType.keyboardMode {
            if isEmojiSearching {
                if command.value == "numbers" || command.value == "letters" {
                    navigate(to: .layer(command.value))
                } else if command.value == "back" && layerMode == .numbers {
                    navigate(to: .layer("letters"))
                } else {
                    navigate(to: .endSearch)
                }
            } else {
                navigate(to: .layer(command.value))
            }
        } else if !handlePanelCommand(command) {
            rememberRecentBrowseCharacter(command)
            delegate?.keyboardView(self, didTrigger: command)
        }
        if returnsAfterPaste { closeCandidatePanel() }
    }

    @discardableResult
    private func handlePanelCommand(_ command: KeyTaoKeyCommand) -> Bool {
        if command.type == KeyTaoCommandType.setting {
            guard let key = command.value else { return true }
            let value = command.fallbackValue ?? ""
            if key == "accentColor" {
                previewAccent(value)
            } else if key != "colorScheme" && key != "reset" {
                delegate?.keyboardView(self, previewSetting: key, value: value)
            }
            delegate?.keyboardView(self, persistSetting: key, value: value)
            performSelectionFeedback()
            invalidateLayoutAndDisplay()
            return true
        }
        if command.type == KeyTaoCommandType.panel {
            if let value = command.value, value.hasPrefix("searchResultEmoji:") {
                let result = String(value.dropFirst("searchResultEmoji:".count))
                rememberEmoji(result)
                delegate?.keyboardView(self, commitEmojiSearchResult: result)
                invalidateLayoutAndDisplay()
                return true
            }
            if let value = command.value, value.hasPrefix("searchResultSymbol:") {
                let result = String(value.dropFirst("searchResultSymbol:".count))
                rememberSymbol(result)
                delegate?.keyboardView(self, commitEmojiSearchResult: result)
                invalidateLayoutAndDisplay()
                return true
            }
            if let value = command.value, value.hasPrefix("emojiSearchResult:") {
                let result = String(value.dropFirst("emojiSearchResult:".count))
                rememberEmoji(result)
                delegate?.keyboardView(self, commitEmojiSearchResult: result)
                invalidateLayoutAndDisplay()
                return true
            }
            if let value = command.value, value.hasPrefix("pasteMedia:") {
                delegate?.keyboardView(self, commitClipboardMedia: String(value.dropFirst("pasteMedia:".count)))
                performSelectionFeedback()
                if config.clipboardReturnAfterPaste { closeCandidatePanel() }
                return true
            }
            if let value = command.value, value.hasPrefix("pasteClipboardSuggestion:") {
                let id = String(value.dropFirst("pasteClipboardSuggestion:".count))
                if let item = visibleClipboardSuggestions.first(where: { $0.id == id }) {
                    isPastingClipboardSuggestion = true
                    defer { isPastingClipboardSuggestion = false }
                    delegate?.keyboardView(self, didConsumeClipboardSuggestions: [item])
                    removeClipboardSuggestionItem(item)
                    delegate?.keyboardView(self, didTrigger: .directInput(item.text))
                }
                return true
            }
            switch command.value {
            case "emojiSearch", "symbolSearch":
                navigate(to: .beginSearch)
            case "emojiSearchCancel":
                navigate(to: .endSearch)
            case "searchToggleLanguage":
                toggleSearchLanguage()
                performSelectionFeedback()
                return true
            case "close":
                closeCandidatePanel()
            case "rime":
                openFunctionPanel(.rime)
                delegate?.keyboardView(self, didTrigger: KeyTaoKeyCommand(type: KeyTaoCommandType.rimeMenu, value: nil, fallbackValue: nil))
            case "ai", "addWord":
                delegate?.keyboardView(self, didTrigger: command)
            case "clipboard":
                openFunctionPanel(.clipboard)
            case "dismissClipboardSuggestion":
                clearClipboardSuggestion(consume: true)
            case "pasteClipboardSuggestion":
                if let first = visibleClipboardSuggestions.first {
                    isPastingClipboardSuggestion = true
                    defer { isPastingClipboardSuggestion = false }
                    delegate?.keyboardView(self, didConsumeClipboardSuggestions: [first])
                    removeClipboardSuggestionItem(first)
                    delegate?.keyboardView(self, didTrigger: .directInput(first.text))
                }
            case "phrases":
                openFunctionPanel(.phrases)
            case "settings":
                openFunctionPanel(.settings)
            case "clearClipboardHistory":
                handleClearClipboardHistory()
            case "clearClipboardHistoryNow":
                openFunctionPanel(.clipboard)
                clipboardClearConfirmationPending = true
            // The hue strip / SV square are drag surfaces; a plain activation does nothing.
            case "colorPickerDrag":
                break
            case "colorPickerConfirm":
                let hex = colorPickerHex()
                flushAccentPreview(force: true)
                delegate?.keyboardView(self, persistSetting: "accentColor", value: hex)
                closeColorPicker()
            case "colorPickerCancel":
                restoreColorPickerAccent()
                closeColorPicker()
            default:
                break
            }
            performSelectionFeedback()
            invalidateLayoutAndDisplay()
            return true
        }
        return false
    }

    private func toggleCandidatePanel() {
        if candidatePanelExpanded {
            closeCandidatePanel()
        } else {
            openCandidatePanel()
        }
    }

    private func openCandidatePanel() {
        navigate(to: .candidates)
    }

    private func closeCandidatePanel() {
        navigate(to: .closePanel)
    }

    private func openFunctionPanel(_ mode: KeyTaoFunctionPanelMode) {
        navigate(to: .functionPanel(mode))
    }

    private func navigate(to destination: KeyTaoNavigationDestination) {
        if isEmojiSearching {
            switch destination {
            case .layer(let value):
                let target = config.normalizedLayer(navigation.resolve(value).id)
                if target != .letters && target != .numbers {
                    navigate(to: .endSearch)
                    guard !isEmojiSearching else { return }
                }
            case .functionPanel:
                navigate(to: .endSearch)
                guard !isEmojiSearching else { return }
            default: break
            }
        }
        let wasEmojiSearching = isEmojiSearching
        defer {
            if wasEmojiSearching != isEmojiSearching {
                delegate?.keyboardViewEmojiSearchModeDidChange(self)
            }
        }
        let previousLayer = layerMode
        let previousPanel = navigation.panel
        let previousTabItems = keyRects.filter { $0.role == .tabItem }
        let previousActiveTabIndex = previousTabItems.firstIndex(where: { isActiveKey($0.spec) })
        let previousActiveTabRect = previousActiveTabIndex.map { previousTabItems[$0].rect }

        var restoredScrollY: CGFloat?
        var restoredTabScrollX: CGFloat?
        var restoredSearchEndEnglish: Bool?

        let action: KeyTaoNavigationAction
        switch destination {
        case .beginSearch:
            guard !isEmojiSearching,
                  delegate?.keyboardViewWillEnterDirectInputPage(self) == true else { return }
            let tabScroll = isEmojiLayer ? browseTabScrollXEmoji : browseTabScrollXSymbol
            searchSession = KeyTaoSearchSession(
                originNavigation: navigation,
                originScrollY: keyboardScrollY,
                originTabScrollX: tabScroll,
                keyboardEnglish: rawKeyboardEnglishMode
            )
            searchResultScrollX = 0
            searchCandidateScrollX = 0
            visibleRecentEmojis = visibleRecentList(recentEmojis)
            visibleRecentSymbols = visibleRecentList(recentSymbols)
            refreshSearchResults()
            action = .layer(.letters)
        case .endSearch:
            guard let session = searchSession else { return }
            let savedEnglish = session.savedKeyboardEnglish
            navigation = session.originNavigation
            restoredScrollY = session.originScrollY
            restoredTabScrollX = session.originTabScrollX
            restoredSearchEndEnglish = savedEnglish
            visibleRecentEmojis = visibleRecentList(recentEmojis)
            visibleRecentSymbols = visibleRecentList(recentSymbols)
            searchSession = nil
            searchEmojiResults = []
            searchSymbolResults = []
            searchResultScrollX = 0
            searchCandidateScrollX = 0
            action = .panel(nil)
        case .layer(let value):
            action = value == "back" ? .back : .layer(config.normalizedLayer(navigation.resolve(value).id))
        case .reset(let value):
            if let session = searchSession {
                restoredSearchEndEnglish = session.savedKeyboardEnglish
            }
            searchSession = nil
            searchEmojiResults = []
            searchSymbolResults = []
            searchResultScrollX = 0
            searchCandidateScrollX = 0
            action = .reset(config.normalizedLayer(value))
        case .emptyCandidates:
            guard navigation.panel == .candidates else { return }
            action = .panel(nil)
        case .candidates:
            guard !state.candidatePanel.candidates.isEmpty else { return }
            action = .panel(.candidates)
        case .closePanel:
            guard candidatePanelExpanded || !expandedCandidates.isEmpty else { return }
            action = .panel(nil)
        case .functionPanel(let mode):
            action = .panel(.function(mode))
        }
        if !isEmojiSearching && action.requiresCompositionCommit {
            guard delegate?.keyboardViewWillEnterDirectInputPage(self) == true else { return }
        }
        navigation.navigate(to: action)
        ensureKeywordsLoadedIfNeeded()
        if let restoreEnglish = restoredSearchEndEnglish {
            delegate?.keyboardView(self, searchDidEnd: restoreEnglish)
        }
        if isEmojiLayer, !previousLayer.isEmoji || previousLayer != layerMode {
            visibleRecentEmojis = visibleRecentList(recentEmojis)
        }
        if layerMode.isSymbol && !isEmojiLayer, !(previousLayer.isSymbol && !previousLayer.isEmoji) || previousLayer != layerMode {
            visibleRecentSymbols = visibleRecentList(recentSymbols)
        }
        settingsColorPickerOpen = false
        colorPickerEntryAccent = nil
        cancelPendingAccentPreview()
        rimeOptionsState = .empty
        themeOptionsForOpenPanel = nil
        rimeOptionsLoading = functionPanelActive && functionPanelMode == .rime
        schemeOperationProgress = nil
        rimeSchemaSelection = nil
        clipboardClearConfirmationPending = false
        expandedCandidates = []
        cancelExpandedCandidateRequest()
        clipboardItemsLoading = functionPanelActive && functionPanelMode == .clipboard
        if !clipboardItemsLoading { clipboardItems = [] }
        resetExpandedCandidateScroll()
        expandedCandidateItemsCacheSignature = ""
        expandedCandidateItemsCache = []
        switch action {
        case .layer, .back, .reset:
            if case .reset = action {
                releaseChordTouches()
            } else {
                clearActiveTouches()
            }
            pressedToolbar = nil
            resetKeyboardScroll()
        default: break
        }
        if case .reset = action {
            toolbarScrollX = 0
            lastShiftTap = .distantPast
        }
        if let restoredScrollY, let restoredTabScrollX {
            clearActiveTouches()
            pressedToolbar = nil
            keyboardScrollY = restoredScrollY
            if isEmojiLayer {
                browseTabScrollXEmoji = restoredTabScrollX
            } else {
                browseTabScrollXSymbol = restoredTabScrollX
            }
            browseTabNeedsScrollToActive = false
        } else {
            switch action {
            case .layer, .back, .reset:
                browseTabNeedsScrollToActive = layerMode.isSymbol
            default: break
            }
        }
        if navigation.panel == .candidates {
            requestExpandedCandidatesAsync()
        } else if clipboardItemsLoading {
            requestClipboardItemsAsync()
        }
        invalidateLayoutAndDisplay()
        let isReset: Bool
        if case .reset = action { isReset = true } else { isReset = false }
        if !isReset && (previousLayer != layerMode || previousPanel != navigation.panel || wasEmojiSearching != isEmojiSearching) {
            let sameEmojiTabGroup = previousPanel == nil && navigation.panel == nil
                && previousLayer.isEmoji && layerMode.isEmoji && previousLayer != layerMode
            let sameSymbolTabGroup = previousPanel == nil && navigation.panel == nil
                && previousLayer.isSymbol && !previousLayer.isEmoji
                && layerMode.isSymbol && !layerMode.isEmoji && previousLayer != layerMode
            if sameEmojiTabGroup || sameSymbolTabGroup {
                let nextTabItems = keyRects.filter { $0.role == .tabItem }
                let nextActiveTabIndex = nextTabItems.firstIndex(where: { isActiveKey($0.spec) })
                let direction: CGFloat = {
                    if let prev = previousActiveTabIndex, let next = nextActiveTabIndex, prev != next {
                        return next > prev ? 1 : -1
                    }
                    return 1
                }()
                startContentTransition(mode: .tabBody, direction: direction, fromTabRect: previousActiveTabRect)
            } else {
                startContentTransition(mode: .panel, direction: 1, fromTabRect: nil)
            }
        }
    }

    private func startContentTransition(mode: KeyTaoContentTransitionMode, direction: CGFloat, fromTabRect: CGRect?) {
        if UIAccessibility.isReduceMotionEnabled || window == nil {
            contentTransitionMode = mode
            contentTransitionProgress = 1
            tabIndicatorFromRect = nil
            return
        }
        contentTransitionMode = mode
        contentTransitionDirection = direction
        tabIndicatorFromRect = mode == .tabBody ? fromTabRect : nil
        contentTransitionStartTime = CACurrentMediaTime()
        contentTransitionDuration = mode == .tabBody
            ? theme.mobile.keyboard.resolvedTabSwitchDuration
            : theme.mobile.keyboard.resolvedPanelTransitionDuration
        if contentTransitionDuration <= 0 {
            contentTransitionProgress = 1
            tabIndicatorFromRect = nil
            setNeedsDisplay()
            return
        }
        contentTransitionProgress = 0
        startMotionDisplayLink()
        setNeedsDisplay()
    }

    private func startMotionDisplayLink() {
        guard window != nil, !UIAccessibility.isReduceMotionEnabled else { return }
        guard motionDisplayLink == nil else { return }
        let link = CADisplayLink(target: WeakDisplayLinkProxy { [weak self] l in guard let self else { l.invalidate(); return }; self.stepMotionAnimations(l) }, selector: #selector(WeakDisplayLinkProxy.tick(_:)))
        link.add(to: .main, forMode: .common)
        motionDisplayLink = link
    }

    private func stopMotionDisplayLink() {
        motionDisplayLink?.invalidate()
        motionDisplayLink = nil
    }

    @objc private func stepMotionAnimations(_ displayLink: CADisplayLink) {
        let now = CACurrentMediaTime()
        var needsAnotherFrame = false
        let hadContentTransition = contentTransitionProgress < 1
        if hadContentTransition {
            let elapsed = max(0, now - contentTransitionStartTime)
            if contentTransitionDuration <= 0 || elapsed >= contentTransitionDuration {
                contentTransitionProgress = 1
                tabIndicatorFromRect = nil
            } else {
                contentTransitionProgress = CGFloat(elapsed / contentTransitionDuration)
                needsAnotherFrame = true
            }
        }
        let popupDuration = theme.mobile.keyboard.resolvedPopupEnterDuration
        let hasOpenAlternatePanel = activeTouches.values.contains { $0.alternatePanel != nil }
        let popupAnimating = popupDuration > 0 && activeTouches.values.contains { touch in
            guard let panel = touch.alternatePanel else { return false }
            return (now - panel.openedAt) < popupDuration
        }
        if popupAnimating {
            needsAnotherFrame = true
        }
        if hadContentTransition {
            setNeedsDisplay()
        }
        if hasOpenAlternatePanel {
            syncFeedbackOverlay()
        }
        if !needsAnotherFrame {
            stopMotionDisplayLink()
        }
    }

    private func closeCandidatePanelIfNeeded(afterCandidateSelection global: Bool) {
        guard global, candidatePanelExpanded, !functionPanelActive else {
            return
        }
        closeCandidatePanel()
    }

    private func requestExpandedCandidatesAsync() {
        cancelPendingExpandedCandidateWorkItem()
        guard canRequestExpandedCandidates() else {
            expandedCandidatesLoading = false
            return
        }
        let token = nextExpandRequestToken()
        expandedCandidatesLoading = true
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, token == self.expandRequestToken, self.canRequestExpandedCandidates() else {
                return
            }
            let origin = self.currentPageWordOrigin()
            self.delegate?.keyboardView(self, requestExpandedCandidates: { [weak self] candidates in
                DispatchQueue.main.async {
                    guard let self, token == self.expandRequestToken, self.canRequestExpandedCandidates() else {
                        return
                    }
                    self.expandedCandidateOrigin = origin
                    self.expandedCandidates = origin == self.currentPageWordOrigin() ? candidates : []
                    self.expandedCandidatesLoading = false
                    self.resetExpandedCandidateScroll()
                    self.invalidateLayoutAndDisplay()
                }
            })
        }
        pendingExpandedCandidateWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(Self.expandedCandidateLoadDelayMs), execute: workItem)
        invalidateLayoutAndDisplay()
    }

    private func currentPageWordOrigin() -> KeyTaoCandidateWordRequest? {
        guard let first = state.candidatePanel.candidates.first else { return nil }
        return delegate?.candidateWordRequest(
            globalIndex: panelCandidateGlobalIndex(first.index), word: first.text, schema: state.schemaId
        )
    }

    private func requestClipboardItemsAsync() {
        let token = nextExpandRequestToken()
        clipboardItemsLoading = true
        delegate?.keyboardView(self, requestClipboardHistory: { [weak self] items in
            DispatchQueue.main.async {
                guard let self,
                      token == self.expandRequestToken,
                      self.candidatePanelExpanded,
                      self.functionPanelMode == .clipboard else {
                    return
                }
                self.clipboardItems = items
                if items.isEmpty {
                    self.clipboardClearConfirmationPending = false
                }
                self.clipboardItemsLoading = false
                self.resetExpandedCandidateScroll()
                self.invalidateLayoutAndDisplay()
            }
        })
    }

    private func deleteClipboardEntry(_ key: String, media: Bool) {
        guard functionPanelActive, functionPanelMode == .clipboard else {
            return
        }
        clipboardClearConfirmationPending = false
        performSelectionFeedback()
        delegate?.keyboardView(self, deleteClipboardEntry: key, media: media)
        requestClipboardItemsAsync()
        invalidateLayoutAndDisplay()
    }

    private func toggleClipboardPin(_ key: String) {
        guard functionPanelActive, functionPanelMode == .clipboard else { return }
        clipboardClearConfirmationPending = false
        performSelectionFeedback()
        delegate?.keyboardView(self, toggleClipboardPin: key)
        requestClipboardItemsAsync()
    }

    private func handleClearClipboardHistory() {
        guard functionPanelActive, functionPanelMode == .clipboard, !clipboardItems.isEmpty else {
            clipboardClearConfirmationPending = false
            return
        }
        if !clipboardClearConfirmationPending {
            clipboardClearConfirmationPending = true
            return
        }
        clipboardClearConfirmationPending = false
        delegate?.keyboardViewClearClipboardHistory(self)
        requestClipboardItemsAsync()
    }

    private func canRequestExpandedCandidates() -> Bool {
        guard candidatePanelExpanded, !state.candidatePanel.candidates.isEmpty else {
            return false
        }
        return !functionPanelActive
    }

    private func cancelExpandedCandidateRequest() {
        cancelPendingExpandedCandidateWorkItem()
        expandRequestToken += 1
        expandedCandidatesLoading = false
    }

    private func cancelPendingExpandedCandidateWorkItem() {
        pendingExpandedCandidateWorkItem?.cancel()
        pendingExpandedCandidateWorkItem = nil
    }

    private func nextExpandRequestToken() -> Int {
        expandRequestToken += 1
        return expandRequestToken
    }

    private func resetExpandedCandidateScroll() {
        if verticalScrollSurface == .expandedPanel {
            stopVerticalScrollAnimation()
        }
        expandedCandidateScrollY = 0
        expandedCandidateOverscrollY = 0
        expandedCandidateContentHeight = expandedCandidatePanelHeight()
    }

    private func resetCandidateScroll() {
        candidateScrollX = 0
        candidateContentWidth = bounds.width
        candidateViewportWidth = bounds.width
    }

    private func resetKeyboardScroll() {
        stackOffsets.removeAll()
        if verticalScrollSurface == .symbolKeyboard {
            stopVerticalScrollAnimation()
        }
        keyboardScrollTouchIdentifier = nil
        keyboardScrollY = 0
        keyboardOverscrollY = 0
        keyboardTouchStartY = 0
        keyboardTouchStartScrollY = 0
        keyboardDragging = false
        keyboardScrollTouchActive = false
        keyboardScrollContentHeight = 0
        keyboardScrollViewportHeight = 0
        keyboardScrollViewportTop = keyboardTop()
        keyboardScrollViewportBottom = keyboardBottom()
    }

    private func maxExpandedCandidateScroll() -> CGFloat {
        max(0, expandedCandidateContentHeight - expandedCandidatePanelHeight())
    }

    private func maxToolbarScroll() -> CGFloat {
        max(0, toolbarContentWidth - toolbarViewportRect().width)
    }

    @discardableResult
    private func scrollClipboardSuggestions(to offset: CGFloat) -> Bool {
        let scrollX = max(0, min(maxClipboardSuggestionScroll(), offset))
        guard scrollX != clipboardSuggestionScrollX else { return false }
        clipboardSuggestionScrollX = scrollX
        toolbarRects = clipboardSuggestionToolbarLayout()
        layoutKeyGlass()
        accessibilityElementsDirty = true
        setNeedsDisplay()
        return true
    }

    @discardableResult
    private func scrollToolbar(to offset: CGFloat) -> Bool {
        let scrollX = max(0, min(maxToolbarScroll(), offset))
        guard scrollX != toolbarScrollX else { return false }
        toolbarScrollX = scrollX
        toolbarRects = toolbarLayout()
        syncAiSparkleAnimation()
        layoutKeyGlass()
        accessibilityElementsDirty = true
        setNeedsDisplay()
        return true
    }

    private func coerceCandidateScroll() {
        candidateScrollX = KeyTaoInlineCandidateBarLayout.offset(candidateScrollX,
            contentWidth: candidateContentWidth, viewportWidth: candidateViewportWidth)
    }

    private func maxKeyboardScroll() -> CGFloat {
        max(0, keyboardScrollContentHeight - keyboardScrollViewportHeight)
    }

    private func coerceExpandedCandidateScroll() {
        expandedCandidateScrollY = max(0, min(maxExpandedCandidateScroll(), expandedCandidateScrollY))
    }

    private func expandedCandidateVisualScrollY() -> CGFloat {
        expandedCandidateScrollY + expandedCandidateOverscrollY
    }

    private func keyboardVisualScrollY() -> CGFloat {
        keyboardScrollY + keyboardOverscrollY
    }

    private func setExpandedCandidateScroll(_ rawScrollY: CGFloat, rubberBand: Bool) {
        let maximum = maxExpandedCandidateScroll()
        let clamped = max(0, min(maximum, rawScrollY))
        expandedCandidateScrollY = clamped
        let overscroll = rawScrollY - clamped
        expandedCandidateOverscrollY = max(
            -Self.scrollOverscrollDistance,
            min(
                Self.scrollOverscrollDistance,
                overscroll * (rubberBand ? Self.scrollRubberBandFactor : 1)
            )
        )
    }

    private func setKeyboardScroll(_ rawScrollY: CGFloat, rubberBand: Bool) {
        let maximum = maxKeyboardScroll()
        let clamped = max(0, min(maximum, rawScrollY))
        keyboardScrollY = clamped
        let overscroll = rawScrollY - clamped
        keyboardOverscrollY = max(
            -Self.scrollOverscrollDistance,
            min(
                Self.scrollOverscrollDistance,
                overscroll * (rubberBand ? Self.scrollRubberBandFactor : 1)
            )
        )
    }

    private func beginVerticalScrollGesture(at y: CGFloat) -> VerticalScrollSurface? {
        let interruptedSurface = verticalScrollSurface
        stopVerticalScrollAnimation(settleAtBoundary: true)
        scrollGestureLastY = y
        scrollGestureLastTimestamp = CACurrentMediaTime()
        scrollGestureVelocityY = 0
        return interruptedSurface
    }

    private func updateVerticalScrollGesture(at y: CGFloat) {
        let now = CACurrentMediaTime()
        let elapsed = now - scrollGestureLastTimestamp
        if elapsed > 0 {
            let instantVelocity = -(y - scrollGestureLastY) / CGFloat(elapsed)
            scrollGestureVelocityY = scrollGestureVelocityY * 0.72 + instantVelocity * 0.28
        }
        scrollGestureLastY = y
        scrollGestureLastTimestamp = now
    }

    private func startVerticalScrollAnimation(surface: VerticalScrollSurface) {
        verticalScrollSurface = surface
        verticalScrollVelocityY = abs(scrollGestureVelocityY) >= Self.minimumScrollVelocity
            ? max(-Self.maximumScrollVelocity, min(Self.maximumScrollVelocity, scrollGestureVelocityY))
            : 0
        showScrollIndicator(surface)
        ensureVerticalScrollDisplayLink()
    }

    private func settleVerticalScrollAfterCancellation() {
        let surface: VerticalScrollSurface?
        if expandedCandidateOverscrollY != 0 {
            surface = .expandedPanel
        } else if keyboardOverscrollY != 0 {
            surface = .symbolKeyboard
        } else {
            surface = nil
        }
        guard let surface else { return }
        verticalScrollSurface = surface
        verticalScrollVelocityY = 0
        showScrollIndicator(surface)
        ensureVerticalScrollDisplayLink()
    }

    private func showScrollIndicator(_ surface: VerticalScrollSurface) {
        scrollIndicatorSurface = surface
        scrollIndicatorAlpha = 1
        scrollIndicatorHoldRemaining = Self.scrollIndicatorHoldDuration
    }

    private func ensureVerticalScrollDisplayLink() {
        guard verticalScrollDisplayLink == nil else { return }
        verticalScrollLastTimestamp = 0
        let displayLink = CADisplayLink(target: WeakDisplayLinkProxy { [weak self] l in guard let self else { l.invalidate(); return }; self.stepVerticalScroll(l) }, selector: #selector(WeakDisplayLinkProxy.tick(_:)))
        displayLink.add(to: .main, forMode: .common)
        verticalScrollDisplayLink = displayLink
    }

    private func stopVerticalScrollAnimation(settleAtBoundary: Bool = false) {
        verticalScrollDisplayLink?.invalidate()
        verticalScrollDisplayLink = nil
        verticalScrollLastTimestamp = 0
        verticalScrollSurface = nil
        verticalScrollVelocityY = 0
        if settleAtBoundary {
            scrollIndicatorAlpha = 0
            scrollIndicatorSurface = nil
            scrollIndicatorHoldRemaining = 0
            expandedCandidateOverscrollY = 0
            keyboardOverscrollY = 0
            coerceExpandedCandidateScroll()
            keyboardScrollY = max(0, min(maxKeyboardScroll(), keyboardScrollY))
            if candidatePanelExpanded {
                refreshExpandedPanelScrollAndDisplay()
            } else if keyRectsCategorized {
                refreshBrowseKeyboardScrollAndDisplay()
            } else {
                refreshScrollLayoutAndDisplay()
            }
        }
    }

    @objc private func stepVerticalScroll(_ displayLink: CADisplayLink) {
        let previousTimestamp = verticalScrollLastTimestamp
        verticalScrollLastTimestamp = displayLink.timestamp
        recordRuntimeDisplayFrame(displayLink.timestamp, previous: previousTimestamp)
        guard previousTimestamp > 0 else { return }
        let elapsed = min(1.0 / 30.0, displayLink.timestamp - previousTimestamp)
        if let surface = verticalScrollSurface {
            let current = surface == .expandedPanel
                ? expandedCandidateVisualScrollY()
                : keyboardVisualScrollY()
            let maximum = surface == .expandedPanel
                ? maxExpandedCandidateScroll()
                : maxKeyboardScroll()
            var velocity = verticalScrollVelocityY
            var next = current + velocity * CGFloat(elapsed)
            if next < 0 || next > maximum {
                let boundary = max(0, min(maximum, next))
                velocity += (boundary - next) * Self.scrollSpringStrength * CGFloat(elapsed)
                velocity *= CGFloat(pow(Self.scrollBoundaryDamping, elapsed * 60))
            } else {
                velocity *= CGFloat(pow(Self.scrollFrictionPerFrame, elapsed * 60))
            }
            verticalScrollVelocityY = velocity
            if surface == .expandedPanel {
                setExpandedCandidateScroll(next, rubberBand: false)
                next = expandedCandidateVisualScrollY()
            } else {
                setKeyboardScroll(next, rubberBand: false)
                next = keyboardVisualScrollY()
            }
            let overscroll = next - max(0, min(maximum, next))
            if abs(velocity) < Self.scrollStopVelocity && abs(overscroll) < 0.5 {
                if surface == .expandedPanel {
                    setExpandedCandidateScroll(next, rubberBand: false)
                    expandedCandidateOverscrollY = 0
                } else {
                    setKeyboardScroll(next, rubberBand: false)
                    keyboardOverscrollY = 0
                }
                verticalScrollSurface = nil
                verticalScrollVelocityY = 0
            }
            if surface == .expandedPanel {
                refreshExpandedPanelScrollAndDisplay()
            } else {
                refreshBrowseKeyboardScrollAndDisplay()
            }
        } else if scrollIndicatorHoldRemaining > 0 {
            scrollIndicatorHoldRemaining = max(0, scrollIndicatorHoldRemaining - elapsed)
        } else if scrollIndicatorAlpha > 0 {
            scrollIndicatorAlpha = max(0, scrollIndicatorAlpha - CGFloat(elapsed / Self.scrollIndicatorFadeDuration))
            if scrollIndicatorSurface == .expandedPanel {
                setNeedsDisplay(expandedPanelRect)
            } else if scrollIndicatorSurface == .symbolKeyboard {
                setNeedsDisplay(CGRect(x: 0, y: keyboardScrollViewportTop, width: bounds.width, height: keyboardScrollViewportHeight))
            } else {
                setNeedsDisplay()
            }
        }
        if verticalScrollSurface == nil && scrollIndicatorAlpha <= 0 {
            stopVerticalScrollAnimation()
        }
    }

    private func refreshExpandedPanelScrollAndDisplay() {
        guard candidatePanelExpanded else {
            refreshScrollLayoutAndDisplay()
            return
        }
        expandedCandidateRects = expandedCandidateLayout()
        accessibilityElementsDirty = true
        if keyGlassGroup != nil { layoutKeyGlass() }
        if candidateBackdrop != nil { layoutCandidateBackdrop() }
        setNeedsDisplay(expandedPanelRect)
    }

    private func refreshBrowseKeyboardScrollAndDisplay() {
        guard keyRectsCategorized else {
            refreshScrollLayoutAndDisplay()
            return
        }
        let nextScrollY = keyboardVisualScrollY()
        let deltaY = lastBrowseScrollYApplied - nextScrollY
        if abs(deltaY) > 0.0001 {
            keyHitLayout.mutateEach { item in
                if item.role == .browseCell {
                    item.rect.origin.y += deltaY
                }
            }
            lastBrowseScrollYApplied = nextScrollY
            accessibilityElementsDirty = true
            if keyGlassGroup != nil { layoutKeyGlass() }
            if candidateBackdrop != nil { layoutCandidateBackdrop() }
        }
        setNeedsDisplay(CGRect(x: 0, y: keyboardScrollViewportTop, width: bounds.width, height: keyboardScrollViewportHeight))
    }

    private func refreshScrollLayoutAndDisplay() {
        rebuildInteractiveRects()
        setNeedsDisplay()
    }

    private func drawVerticalScrollIndicator(
        viewportTop: CGFloat,
        viewportBottom: CGFloat,
        contentHeight: CGFloat,
        scrollY: CGFloat,
        surface: VerticalScrollSurface
    ) {
        guard scrollIndicatorSurface == surface, scrollIndicatorAlpha > 0 else { return }
        let viewportHeight = viewportBottom - viewportTop
        guard viewportHeight > 0, contentHeight > viewportHeight else { return }
        let maximum = contentHeight - viewportHeight
        let thumbHeight = max(Self.scrollIndicatorMinimumThumb, viewportHeight * viewportHeight / contentHeight)
        let travel = max(0, viewportHeight - thumbHeight - 4)
        let thumbTop = viewportTop + 2 + travel * (max(0, min(maximum, scrollY)) / maximum)
        let indicatorAlpha = KeyTaoMotion.easeOut(scrollIndicatorAlpha)
        theme.mobile.candidateBar.commentColor.uiColor
            .withAlphaComponent(theme.mobile.candidateBar.commentColor.uiColor.cgColor.alpha * indicatorAlpha)
            .setFill()
        UIBezierPath(
            roundedRect: CGRect(
                x: bounds.width - Self.scrollIndicatorWidth - 2,
                y: thumbTop,
                width: Self.scrollIndicatorWidth,
                height: thumbHeight
            ),
            cornerRadius: Self.scrollIndicatorWidth / 2
        ).fill()
    }

    private func expandedCandidatePanelHeight() -> CGFloat {
        guard candidatePanelExpanded else {
            return 0
        }
        return max(0, keyboardBottom() - config.candidateBarHeightDp)
    }

    private func functionPanelTitle() -> String {
        switch functionPanelMode {
        case .rime:
            return "选项"
        case .clipboard:
            return "剪贴板"
        case .settings:
            return settingsColorPickerOpen ? "自定义颜色" : "键盘设置"
        case .phrases:
            return "短语"
        }
    }

    private func functionPanelModeName(_ mode: KeyTaoFunctionPanelMode) -> String {
        switch mode {
        case .rime:
            return "rime"
        case .clipboard:
            return "clipboard"
        case .settings:
            return "settings"
        case .phrases:
            return "phrases"
        }
    }

    private func expandedPanelEmptyMessage() -> String {
        if functionPanelActive && functionPanelMode == .clipboard && !clipboardFullAccess {
            return "需要在 设置 › 通用 › 键盘 › 键盘 › KeyTao 中开启“允许完全访问”"
        }
        if clipboardItemsLoading {
            return "正在读取剪贴板"
        }
        if rimeOptionsLoading && functionPanelMode == .rime {
            return "正在加载输入方案和选项"
        }
        if expandedCandidatesLoading {
            return functionPanelActive ? "正在加载功能" : "正在加载候选"
        }
        if functionPanelActive && functionPanelMode == .clipboard {
            return "剪贴板为空"
        }
        if functionPanelActive {
            return "暂无功能项"
        }
        return "没有更多候选"
    }

    private func handleBackspaceDrag(identifier: ObjectIdentifier, at point: CGPoint) -> Bool {
        guard var touch = activeTouches[identifier], isBackspaceKey(touch.key.spec) else {
            return false
        }
        let deltaX = point.x - touch.touchStart.x
        let deltaY = point.y - touch.touchStart.y
        let threshold = max(CGFloat(8), config.swipeThresholdDp * 0.65)
        if usesSelectionBackspaceGesture(), touch.backspaceGestureConsumed, abs(deltaX) <= threshold {
            if let command = KeyTaoBackspaceGesturePolicy.dragCommand(
                mode: .selectThenDelete,
                currentUnits: touch.backspaceGestureUnits,
                requestedUnits: 0,
                maximumUnits: Self.maxBackspaceGestureUnitsPerGesture
            ) {
                delegate?.keyboardView(self, didTrigger: backspaceGestureCommand(command.action, count: command.count))
            }
            touch.backspaceGestureUnits = 0
            activeTouches[identifier] = touch
            return true
        }
        guard abs(deltaX) > threshold, abs(deltaX) > abs(deltaY) * 0.75 else {
            return false
        }

        let firstDragUpdate = !touch.backspaceGestureConsumed
        stopLongPressAndRepeat(for: identifier)
        touch.longPressConsumed = true
        touch.backspaceGestureConsumed = true

        let stepWidth = max(CGFloat(8), touch.key.rect.width * 0.22)
        let moved = max(CGFloat(0), abs(deltaX) - threshold)
        let stepCount = max(1, Int(floor(moved / stepWidth)) + 1)
        let requestedUnits = deltaX < 0 ? stepCount : -stepCount
        let targetUnits = usesSelectionBackspaceGesture()
            ? max(0, min(Self.maxBackspaceGestureUnitsPerGesture, requestedUnits))
            : max(-Self.maxBackspaceGestureUnitsPerGesture, min(Self.maxBackspaceGestureUnitsPerGesture, requestedUnits))
        let command = KeyTaoBackspaceGesturePolicy.dragCommand(
            mode: backspaceGestureMode(),
            currentUnits: touch.backspaceGestureUnits,
            requestedUnits: targetUnits,
            maximumUnits: Self.maxBackspaceGestureUnitsPerGesture
        )
        touch.backspaceGestureUnits = targetUnits
        activeTouches[identifier] = touch
        guard let command else {
            if firstDragUpdate {
                delegate?.keyboardView(self, didTrigger: backspaceGestureCommand("preview"))
            }
            return true
        }
        delegate?.keyboardView(self, didTrigger: backspaceGestureCommand(command.action, count: command.count))
        performConfiguredHaptic(soundSlot: .delete)
        return true
    }

    private func handleBackspaceRelease(for touch: ActiveTouch, at point: CGPoint) -> Bool {
        guard isBackspaceKey(touch.key.spec), !touch.backspaceGestureConsumed else {
            return false
        }
        let deltaX = point.x - touch.touchStart.x
        let deltaY = point.y - touch.touchStart.y
        let threshold = max(CGFloat(12), config.swipeThresholdDp)
        guard abs(deltaY) > threshold, abs(deltaY) > abs(deltaX) * 1.1 else {
            return false
        }

        if let explicitSwipe = deltaY < 0 ? touch.key.spec.swipeUp : touch.key.spec.swipeDown {
            let command = keyTaoNormalizeDispatchedCommand(applyShift(explicitSwipe), isBackspaceKey: true)
            dispatchKeyCommand(command)
            performConfiguredHaptic(strong: true, soundSlot: soundSlot(for: touch.key.spec))
            clearOneShotShift(after: command)
            return true
        }
        delegate?.keyboardView(
            self,
            didTrigger: backspaceGestureCommand(deltaY < 0 ? "deleteAll" : "restoreAll")
        )
        performConfiguredHaptic(strong: true, soundSlot: .delete)
        return true
    }

    private func backspaceGestureCommand(_ action: String, count: Int = 1) -> KeyTaoKeyCommand {
        KeyTaoKeyCommand(
            type: KeyTaoCommandType.backspaceGesture,
            value: action,
            fallbackValue: String(max(1, count))
        )
    }

    private func backspaceGestureMode() -> KeyTaoBackspaceGestureMode {
        hostTraits.isSensitive
            ? .immediate
            : KeyTaoBackspaceGestureMode(setting: config.backspaceGestureMode)
    }

    private func usesSelectionBackspaceGesture() -> Bool {
        backspaceGestureMode() == .selectThenDelete
    }

    private func isBackspaceKey(_ key: KeyTaoKeySpec) -> Bool {
        actionForMode(key).type == KeyTaoCommandType.backspace
    }

    private func isSpaceKey(_ key: KeyTaoKeySpec) -> Bool {
        actionForMode(key).type == KeyTaoCommandType.space
    }

    private var hasActiveComposition: Bool {
        state.hasComposition || !(state.candidatePanel.preedit ?? "").isEmpty
    }

    /// nil only for a left/right swipe the key leaves unset: that swipe does nothing.
    private func resolveCommand(
        _ key: KeyTaoKeySpec,
        deltaX: CGFloat = 0,
        deltaY: CGFloat
    ) -> KeyTaoKeyCommand? {
        let direction = keyTaoSwipeDirection(
            dx: deltaX,
            dy: deltaY,
            threshold: config.swipeThresholdDp,
            horizontalEnabled: horizontalSwipeEnabled(key)
        )
        let swipeKey = KeyTaoSwipeKey(
            swipeUp: key.swipeUp,
            swipeDown: key.swipeDown,
            swipeLeft: key.swipeLeft,
            swipeRight: key.swipeRight,
            asciiLongPress: key.asciiLongPress,
            longPress: key.longPress,
            hint: key.hint
        )
        let tap = actionForMode(key)
        guard let command = keyTaoSwipeCommand(
            direction,
            key: swipeKey,
            english: isEnglishMode,
            flickKeysEnabled: config.flickKeysEnabled,
            tap: tap,
            isBackspace: tap.type == KeyTaoCommandType.backspace,
            input: KeyTaoKeyCommand.input
        ) else {
            return nil
        }
        return keyTaoNormalizeDispatchedCommand(applyShift(command), isBackspaceKey: tap.type == KeyTaoCommandType.backspace)
    }

    /// Space and backspace keep their built-in drags, so their left/right swipes never fire.
    private func horizontalSwipeEnabled(_ key: KeyTaoKeySpec) -> Bool {
        (key.swipeLeft != nil || key.swipeRight != nil) && !isSpaceKey(key) && !isBackspaceKey(key)
    }

    private func resolveLongPressCommand(_ key: KeyTaoKeySpec) -> KeyTaoKeyCommand {
        let tap = actionForMode(key)
        let isBs = tap.type == KeyTaoCommandType.backspace
        let raw: KeyTaoKeyCommand
        if isEnglishMode, let asciiLongPress = key.asciiLongPress {
            raw = asciiLongPress
        } else if let longPress = key.longPress {
            raw = longPress
        } else if !isBs, let hint = key.hint, keyTaoIsSingleHintScalar(hint) {
            raw = .input(hint)
        } else {
            raw = tap
        }
        return keyTaoNormalizeDispatchedCommand(applyShift(raw), isBackspaceKey: isBs)
    }

    private func actionForMode(_ key: KeyTaoKeySpec) -> KeyTaoKeyCommand {
        keyTaoResolveTapCommand(key, english: isEnglishMode, isSymbolLayer: layerMode.id.isSymbolLayer)
    }

    private var unsupportedEditVerbs: Set<String> {
        var verbs = Self.alwaysUnsupportedEditVerbs
        if delegate?.keyboardViewCanUndo(self) != true {
            verbs.insert("undo")
        }
        if delegate?.keyboardViewCanRedo(self) != true {
            verbs.insert("redo")
        }
        return verbs
    }

    private func isUnsupportedEditKey(_ key: KeyTaoKeySpec) -> Bool {
        let command = actionForMode(key)
        guard command.type == KeyTaoCommandType.edit, let value = command.value else {
            return false
        }
        return unsupportedEditVerbs.contains(value)
    }

    private func activateStackItem(_ item: KeyTaoKeyStackItem) {
        let command = applyShift(actionForMode(item))
        dispatchKeyCommand(command)
        clearOneShotShift(after: command)
    }

    private func activeTouchState(
        forKeyAt keyIndex: Int,
        in activeTouchSnapshot: [ActiveTouch]
    ) -> (pressed: Bool, pressedStackIndices: Set<Int>) {
        var pressed = false
        var pressedStackIndices = Set<Int>()
        for touch in activeTouchSnapshot where touch.keyIndex == keyIndex {
            pressed = true
            if let pressedStackIndex = touch.pressedStackIndex {
                pressedStackIndices.insert(pressedStackIndex)
            }
        }
        return (pressed, pressedStackIndices)
    }

    private func keyPressProgress(for keyIndex: Int, pressed: Bool) -> CGFloat {
        keyPressAnimations[keyIndex]?.progress ?? (pressed ? 1 : 0)
    }

    private func pressKey(_ index: Int, at point: CGPoint, identifier: ObjectIdentifier, isTouchDown: Bool = true) {
        pressFxGlyphTouches.removeValue(forKey: identifier)
        prunePressFxSnapshots()
        guard keyRects.indices.contains(index), !candidatePanelExpanded, !functionPanelActive,
              keyRects[index].role == .key,
              keyRects[index].spec.stack?.isEmpty != false else {
            animateKeyPress(keyIndex: index, pressed: true)
            return
        }
        let style = cachedPressFx(for: index)
        guard let fx = style.fx else {
            animateKeyPress(keyIndex: index, pressed: true)
            return
        }
        if pressFxSlots == nil { pressFxSlots = KeyTaoIOSPressSlots() }
        guard let slots = pressFxSlots else { return }
        pressFxCounter = (pressFxCounter + 1) % 360
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        let pressTime = CACurrentMediaTime()
        if !reduceMotion, fx.duration > 0, fx.color != nil, fx.overlay != .none, isPressFxAttached {
            if fx.overlay == .bubble || fx.overlay == .charFly {
                pressFxGlyphTouches[identifier] = fx
            } else {
                let started = runtimeMetricsEnabled ? KeyTaoLog.now() : nil
                let needsCanvasTick = overlayLayer().spawn(
                    fx, rect: keyRects[index].rect, origin: point, radius: style.radius,
                    seed: pressFxCounter, contentsScale: pressFxContentsScale, now: pressTime
                )
                if needsCanvasTick { startPressFxDisplayLink() }
                recordPressFxWork(since: started)
            }
        }
        let instant = fx.duration == 0 || fx.body == .none || reduceMotion
        let glass = keyGlassGroup?.isHidden == false
        if !reduceMotion, fx.duration > 0, isPressFxAttached, !keyRectsCategorized {
            startPressFxNeighbors(
                fx, keyIndex: index, origin: point, glass: glass,
                isTouchDown: isTouchDown, seed: pressFxCounter, now: pressTime
            )
        }
        let glassBodyOverride = Self.glassBodyOverride(for: fx.body, glass: glass)
        if let motionless = instant ? .instant : glassBodyOverride {
            slots.remove(keyIndex: index)
            motionlessPressFx[index] = motionless
        } else {
            motionlessPressFx.removeValue(forKey: index)
            let result = slots.acquire(keyIndex: index, fx: fx, origin: point, now: pressTime, pressCounter: pressFxCounter)
            if result.acquired {
                if let index = result.evicted { invalidatePressFxKey(index) }
                startPressFxDisplayLink()
            } else if glass {
                motionlessPressFx[index] = .instant
            } else {
                animateKeyPress(keyIndex: index, pressed: true)
                return
            }
        }
        keyPressAnimations.removeValue(forKey: index)
        invalidatePressFxKey(index)
    }

    private func cachedPressFx(for index: Int) -> CachedPressFx {
        let key = keyRects[index].spec
        let command = actionForMode(key).type
        let selected = isActiveKey(key)
        let english = isEnglishMode
        if let cached = pressFxStyles[index], cached.key == key, cached.command == command,
           cached.selected == selected, cached.english == english {
            return cached
        }
        let style = keyboardKeyStyle(key, mnemonic: activeKeyMnemonic(key))
        let cached = CachedPressFx(key: key, command: command, selected: selected, english: english,
                                  fx: style.pressFx, radius: style.cornerRadius)
        pressFxStyles[index] = cached
        return cached
    }

    private func overlayLayer() -> KeyTaoIOSPressFxLayer {
        if let pressFxLayer { return pressFxLayer }
        let effects = KeyTaoIOSPressFxLayer(parent: layer)
        pressFxLayer = effects
        return effects
    }

    @objc private func pressFxMemoryWarning(_ notification: Notification) {
        pressFxMemoryWarningReceived = true
        pressFxLayer?.memoryWarning()
    }

    private static func glassBodyOverride(for body: KeyTaoIOSPressFx.Body, glass: Bool) -> MotionlessPressFx? {
        guard glass else { return nil }
        switch body {
        case .sink, .scale: return .instant
        case .bounce, .jelly, .lift, .glow, .swing: return .glass
        default: return nil
        }
    }

    static var allowDetachedPressFxForTesting = false
    private var isPressFxAttached: Bool { window != nil || Self.allowDetachedPressFxForTesting }
    private var pressFxContentsScale: CGFloat { window?.screen.scale ?? 2 }

    var isPressDisplayLinkActiveForTesting: Bool { keyPressDisplayLink != nil }
    var pressFxLayerForTesting: KeyTaoIOSPressFxLayer? { pressFxLayer }
    static func ignoresBodyOnGlassForTesting(_ body: KeyTaoIOSPressFx.Body) -> Bool {
        glassBodyOverride(for: body, glass: true) == .glass
    }
    static func runsBodyOnGlassForTesting(_ body: KeyTaoIOSPressFx.Body) -> Bool {
        glassBodyOverride(for: body, glass: true) == nil
    }
    func keyCenterForTesting(label: String) -> CGPoint? {
        guard let key = keyRects.first(where: { $0.role == .key && $0.spec.label == label }) else { return nil }
        return CGPoint(x: key.rect.midX, y: key.rect.midY)
    }
    func stepPressFxForTesting(now: TimeInterval) -> Bool {
        let live = hasPressFx && stepPressEffects(now: now)
        if !live && keyPressAnimations.values.allSatisfy({ abs($0.progress - $0.target) < 0.001 }) {
            keyPressDisplayLink?.invalidate()
            keyPressDisplayLink = nil
            keyPressLastTimestamp = 0
        }
        return live
    }

    private func startPressFxNeighbors(
        _ fx: KeyTaoIOSPressFx, keyIndex: Int, origin: CGPoint, glass: Bool,
        isTouchDown: Bool, seed: Int, now: TimeInterval
    ) {
        if fx.color != nil, fx.neighbors.isLightWave {
            let started = runtimeMetricsEnabled ? KeyTaoLog.now() : nil
            defer { recordPressFxWork(since: started) }
            let keyCaps: [KeyTaoIOSLightWaves.KeyCap] = keyRects.enumerated().compactMap { idx, key in
                guard key.role == .key, key.spec.stack?.isEmpty != false, idx != handwritingPadKeyIndex,
                      !key.rect.isEmpty else { return nil }
                let rect = insetKey(key.rect)
                guard !rect.isEmpty else { return nil }
                return KeyTaoIOSLightWaves.KeyCap(rect: rect, cornerRadius: cachedPressFx(for: idx).radius)
            }
            let needsTick = overlayLayer().startLightWave(
                fx, origin: origin, keyboardBounds: bounds, keys: keyCaps,
                seed: seed, contentsScale: pressFxContentsScale, now: now
            )
            if needsTick { startPressFxDisplayLink() }
            return
        }
        let wave = fx.overlay == .wave && fx.color != nil
        let shakeLayer = fx.neighbors == .shake && isTouchDown ? superview?.layer : nil
        let allowsSnapshots = !glass && !pressFxMemoryWarningReceived
            && (wave || fx.neighbors == .avoid || fx.neighbors == .shrink || fx.neighbors == .domino)
        guard allowsSnapshots || shakeLayer != nil else { return }
        let started = runtimeMetricsEnabled ? KeyTaoLog.now() : nil
        defer { recordPressFxWork(since: started) }
        var targets: [Int: CGRect] = [:]
        if allowsSnapshots {
            let blockers = snapshotBlockers()
            for (index, key) in keyRects.enumerated() where index != keyIndex {
                if allowsPressFxSnapshot(index, blockers: blockers) { targets[index] = key.rect }
            }
        }
        let needsTick = overlayLayer().startNeighbors(
            fx, keyIndex: keyIndex, origin: origin, rect: keyRects[keyIndex].rect, keyboardBounds: bounds,
            targets: targets, allowsSnapshots: allowsSnapshots, shakeLayer: shakeLayer, now: now
        ) { [weak self] rect in
            self?.setNeedsDisplay(rect)
        }
        if needsTick { startPressFxDisplayLink() }
    }

    private func snapshotBlockers() -> (pressed: [Int], overlays: [CGRect]) {
        let touches = activeTouches.values
        return (touches.map(\.keyIndex), touches.compactMap { touch in
            if let panel = touch.alternatePanel { return panel.rect }
            return previewText(for: touch) == nil ? nil : keyPreviewRect(for: touch.key)
        })
    }

    private func allowsPressFxSnapshot(_ index: Int, blockers: (pressed: [Int], overlays: [CGRect])) -> Bool {
        guard keyRects.indices.contains(index), keyRects[index].role == .key,
              keyRects[index].spec.stack?.isEmpty != false,
              keyPressAnimations[index] == nil, pressFxSlots?.state(for: index) == nil,
              !blockers.pressed.contains(index) else { return false }
        let rect = keyRects[index].rect
        guard !rect.isEmpty else { return false }
        if blockers.overlays.isEmpty { return true }
        // The snapshot layer sits above the CG-drawn previews and panels.
        let drawingBounds = keyDrawingBounds(rect).insetBy(dx: -7, dy: -7)
        let footprint = drawingBounds.union(drawingBounds.offsetBy(dx: 0, dy: -6))
        return !blockers.overlays.contains { $0.intersects(footprint) }
    }

    private func prunePressFxSnapshots() {
        guard let effects = pressFxLayer, effects.hasSnapshotSession else { return }
        let blockers = snapshotBlockers()
        effects.pruneSnapshots { !allowsPressFxSnapshot($0, blockers: blockers) }
    }

    static func pressFxGlyphValue(for command: KeyTaoKeyCommand) -> (value: String, isEditAction: Bool)? {
        switch command.type {
        case KeyTaoCommandType.input, KeyTaoCommandType.rimeInput, KeyTaoCommandType.directInput:
            guard let v = command.value, v.count == 1 else { return nil }
            return (v, false)
        case KeyTaoCommandType.edit:
            guard let glyph = KeyTaoEditHintGlyphs.keyIconGlyph(forEditAction: command.value)
                ?? command.value.flatMap(KeyTaoEditHintGlyphs.iconGlyph(for:)) else { return nil }
            return (glyph, true)
        default:
            return nil
        }
    }

    private func enqueuePressFxGlyph(_ command: KeyTaoKeyCommand, fx: KeyTaoIOSPressFx, rect: CGRect) {
        guard hasPressFx, !UIAccessibility.isReduceMotionEnabled, window != nil, !candidatePanelExpanded, !functionPanelActive else { return }
        guard let resolved = Self.pressFxGlyphValue(for: command) else { return }
        if pressFxGlyphQueue.count == 8 { pressFxGlyphQueue.removeFirst() }
        pressFxGlyphQueue.append(PressFxGlyph(fx: fx, rect: rect, value: resolved.value, isEditAction: resolved.isEditAction))
        startPressFxDisplayLink()
    }

    private func drainPressFxGlyphs(reduceMotion: Bool) {
        guard !pressFxGlyphQueue.isEmpty else { return }
        defer { pressFxGlyphQueue.removeAll(keepingCapacity: true) }
        guard !reduceMotion, !candidatePanelExpanded, !functionPanelActive, let window else { return }
        let baseFont = themedFont(size: 18, weight: .regular)
        for request in pressFxGlyphQueue {
            var target: CGPoint?
            if request.fx.overlay == .charFly {
                let height = config.candidateBarHeightDp
                guard height > 0, bounds.height >= height, candidateBarContent() != .fullHeightSymbolKeyboard else { continue }
                target = CGPoint(x: 20, y: height / 2)
            }
            let resolved = Self.resolvedEditTextAndFont(
                request.value,
                baseFont: baseFont,
                isHintOrSlot: false,
                isEditAction: request.isEditAction
            )
            overlayLayer().spawn(request.fx, rect: request.rect, origin: .zero,
                                 glyph: resolved.text, font: resolved.font, target: target, contentsScale: window.screen.scale)
        }
    }

    /// Test & screenshot helper: opens the candidate word action menu for the first candidate.
    func presentCandidateMenuForTesting(word: String, code: String) {
        candidateMenu = CandidateMenuState(
            globalIndex: 0,
            pageIndex: 0,
            text: word,
            code: code,
            request: KeyTaoCandidateWordRequest(
                action: "pin_candidate",
                packageKey: "wanxiang",
                schema: "wanxiang_pro",
                word: word,
                code: code
            ),
            deletionUnavailable: false
        )
        invalidateLayoutAndDisplay()
    }

    /// Test & screenshot helper: presses the key with matching label, optionally opening its long-press alternate popup.
    func simulateKeyPressForTesting(label: String, openAlternates: Bool = false) {
        guard let index = keyRects.firstIndex(where: { $0.role == .key && $0.spec.label == label }) else { return }
        let key = keyRects[index]
        let token = NSObject()
        let id = ObjectIdentifier(token)
        let center = CGPoint(x: key.rect.midX, y: key.rect.midY)
        var touch = ActiveTouch(
            key: key,
            keyIndex: index,
            originKey: key,
            originKeyIndex: index,
            touchStart: center,
            currentTouchPoint: center,
            touchStartUptime: ProcessInfo.processInfo.systemUptime,
            longPressConsumed: openAlternates
        )
        if openAlternates {
            let options = explicitAlternates(key.spec)
            if !options.isEmpty {
                var panel = createAlternatePanel(for: key, options: options, currentX: center.x)
                panel.openedAt = CACurrentMediaTime() - 10
                touch.alternatePanel = panel
            }
        }
        activeTouches.begin(touch, for: id)
        keyPressAnimations[index] = KeyPressAnimationState(progress: 1, startProgress: 1, target: 1, elapsed: 1)
        syncFeedbackOverlay()
        setNeedsDisplay()
    }

    private func enqueuePressFxRelease(for index: Int) -> Bool {
        guard let slots = pressFxSlots,
              motionlessPressFx[index] != nil || slots.state(for: index) != nil else { return false }
        slots.enqueueRelease(keyIndex: index, time: CACurrentMediaTime())
        return true
    }

    private func wakePressFxReleases() {
        if pressFxSlots?.hasPendingReleases == true { startPressFxDisplayLink() }
    }

    private func startPressFxDisplayLink() {
        guard keyPressDisplayLink == nil else { return }
        keyPressLastTimestamp = 0
        let displayLink = CADisplayLink(target: WeakDisplayLinkProxy { [weak self] l in guard let self else { l.invalidate(); return }; self.stepKeyPressAnimations(l) }, selector: #selector(WeakDisplayLinkProxy.tick(_:)))
        displayLink.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        displayLink.add(to: .main, forMode: .common)
        keyPressDisplayLink = displayLink
    }

    private func invalidatePressFxKey(_ index: Int) {
        guard keyRects.indices.contains(index) else { return }
        setNeedsDisplay(keyDrawingBounds(keyRects[index].rect))
    }

    private func stepPressEffects(now: TimeInterval = CACurrentMediaTime()) -> Bool {
        let slots = pressFxSlots
        let effects = pressFxLayer
        guard slots?.hasPendingReleases == true || slots?.hasSlots == true || !pressFxGlyphQueue.isEmpty
            || effects?.hasPendingSnapshots == true || effects?.hasActiveCanvasEffects == true else { return false }
        let started = runtimeMetricsEnabled ? KeyTaoLog.now() : nil
        defer { recordPressFxWork(since: started) }
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        drainPressFxGlyphs(reduceMotion: reduceMotion)
        if reduceMotion {
            effects?.clearNeighbors()
            effects?.clearCanvasEffects()
        }
        var snapshotsPending = false
        if !reduceMotion, let effects, effects.hasPendingSnapshots, let window {
            ensureResolvedKeyStates()
            let blockers = snapshotBlockers()
            snapshotsPending = effects.drainSnapshots(scale: window.screen.scale, drawingBounds: { index in
                guard allowsPressFxSnapshot(index, blockers: blockers) else { return nil }
                return keyDrawingBounds(keyRects[index].rect)
            }, draw: { index in
                drawKey(keyRects[index], keyIndex: index, pressProgress: 0)
            })
        }
        let canvasLive = !reduceMotion && (effects?.stepCanvasEffects(now: now) ?? false)
        guard let slots else { return snapshotsPending || canvasLive }
        var touches: [ActiveTouch]?
        func isHeld(_ index: Int) -> Bool {
            if touches == nil { touches = activeTouches.values }
            return touches?.contains { $0.keyIndex == index } == true
        }
        slots.drainReleases()
        for (index, state) in motionlessPressFx {
            if !isHeld(index) {
                motionlessPressFx.removeValue(forKey: index)
                invalidatePressFxKey(index)
            } else if reduceMotion && state == .glass {
                motionlessPressFx[index] = .instant
                invalidatePressFxKey(index)
            }
        }
        if reduceMotion {
            slots.forEachSlot { index, _ in
                if isHeld(index) { motionlessPressFx[index] = .instant }
                invalidatePressFxKey(index)
            }
            slots.clear()
            return false
        }
        let bodyLive = slots.advance(now: now, invalidate: invalidatePressFxKey)
        return bodyLive || snapshotsPending || canvasLive
    }

    private func recordPressFxWork(since started: TimeInterval?) {
        guard let started else { return }
        let elapsed = (KeyTaoLog.now() - started) * 1000
        if fxHistogram == nil { fxHistogram = KeyTaoDurationHistogram() }
        fxHistogram?.record(elapsed)
        if elapsed > 8 { fxOver8ms += 1 }
    }

    private func reconcilePressFxLayout(_ previousKeys: [KeyRect]) {
        func keyChanged(_ index: Int) -> Bool {
            !previousKeys.indices.contains(index) || !keyRects.indices.contains(index)
                || previousKeys[index].spec != keyRects[index].spec
        }
        var changed = candidatePanelExpanded || functionPanelActive || motionlessPressFx.contains {
            $0.value != .cancelled && keyChanged($0.key)
        }
        pressFxSlots?.forEachSlot { index, _ in
            if keyChanged(index) { changed = true }
        }
        if changed { cancelPressEffects() }
    }

    func cancelPressEffects() {
        let slots = pressFxSlots
        guard slots != nil || pressFxLayer != nil || !pressFxGlyphQueue.isEmpty else { return }
        pressFxGlyphTouches.removeAll()
        pressFxGlyphQueue.removeAll()
        pressFxLayer?.clearNeighbors()
        pressFxLayer = nil
        let needsDisplay = slots?.hasSlots == true || !motionlessPressFx.isEmpty
        pressFxSlots = nil
        // A finger can survive a theme, bounds or cache reset. Keep its input but clear its feedback.
        var cancelled: [Int: MotionlessPressFx] = [:]
        for touch in activeTouches.values {
            let index = touch.keyIndex
            if motionlessPressFx[index] != nil || slots?.state(for: index) != nil { cancelled[index] = .cancelled }
        }
        motionlessPressFx = cancelled
        if keyPressAnimations.values.allSatisfy({ abs($0.progress - $0.target) < 0.001 }) {
            keyPressDisplayLink?.invalidate()
            keyPressDisplayLink = nil
            keyPressLastTimestamp = 0
        }
        if needsDisplay { setNeedsDisplay() }
    }

    private func animateKeyPress(keyIndex: Int, pressed: Bool) {
        #if canImport(UIKit)
        if !motionlessPressFx.isEmpty, motionlessPressFx[keyIndex] == .cancelled {
            motionlessPressFx.removeValue(forKey: keyIndex)
            if !pressed { return }
        }
        if hasPressFx, !pressed, enqueuePressFxRelease(for: keyIndex) { return }
        #endif
        guard keyRects.indices.contains(keyIndex) else {
            keyPressAnimations.removeValue(forKey: keyIndex)
            return
        }
        let rect = keyRects[keyIndex].rect
        let target: CGFloat = pressed ? 1 : 0
        let current = keyPressAnimations[keyIndex]?.progress ?? (1 - target)
        let keyPressDuration = theme.mobile.keyboard.resolvedKeyPressDuration
        if UIAccessibility.isReduceMotionEnabled || keyPressDuration <= 0 || abs(current - target) < 0.001 {
            if target == 0 {
                keyPressAnimations.removeValue(forKey: keyIndex)
            } else {
                keyPressAnimations[keyIndex] = KeyPressAnimationState(
                    progress: target,
                    startProgress: target,
                    target: target,
                    elapsed: keyPressDuration
                )
            }
            setNeedsDisplay(keyDrawingBounds(rect))
            return
        }
        keyPressAnimations[keyIndex] = KeyPressAnimationState(
            progress: current,
            startProgress: current,
            target: target,
            elapsed: 0
        )
        if keyPressDisplayLink == nil {
            keyPressLastTimestamp = 0
            #if canImport(UIKit)
            let displayLink = CADisplayLink(target: WeakDisplayLinkProxy { [weak self] l in guard let self else { l.invalidate(); return }; self.stepKeyPressAnimations(l) }, selector: #selector(WeakDisplayLinkProxy.tick(_:)))
            if hasPressFx {
                displayLink.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            }
            #else
            let displayLink = CADisplayLink(target: self, selector: #selector(stepKeyPressAnimations(_:)))
            #endif
            displayLink.add(to: .main, forMode: .common)
            keyPressDisplayLink = displayLink
        }
    }

    @objc private func stepKeyPressAnimations(_ displayLink: CADisplayLink) {
        let previousTimestamp = keyPressLastTimestamp
        keyPressLastTimestamp = displayLink.timestamp
        recordRuntimeDisplayFrame(displayLink.timestamp, previous: previousTimestamp)
        #if canImport(UIKit)
        let fxLive = hasPressFx && stepPressEffects()
        #else
        let fxLive = false
        #endif
        if previousTimestamp == 0 {
            #if canImport(UIKit)
            if hasPressFx, !fxLive, keyPressAnimations.values.allSatisfy({ abs($0.progress - $0.target) < 0.001 }) {
                displayLink.invalidate()
                keyPressDisplayLink = nil
                keyPressLastTimestamp = 0
            }
            #endif
            return
        }
        var completed: [Int] = []
        let dt = max(0, displayLink.timestamp - previousTimestamp)
        let keyPressDuration = theme.mobile.keyboard.resolvedKeyPressDuration
        for (keyIndex, var animation) in keyPressAnimations {
            animation.elapsed += dt
            let raw: CGFloat = keyPressDuration <= 0 ? 1 : CGFloat(min(1, animation.elapsed / keyPressDuration))
            let eased = KeyTaoMotion.easeOut(raw)
            animation.progress = animation.startProgress + (animation.target - animation.startProgress) * eased
            if raw >= 1 || abs(animation.target - animation.progress) < 0.001 {
                animation.progress = animation.target
                completed.append(keyIndex)
            }
            keyPressAnimations[keyIndex] = animation
            if keyRects.indices.contains(keyIndex) {
                setNeedsDisplay(keyDrawingBounds(keyRects[keyIndex].rect))
            }
        }
        for keyIndex in completed where keyPressAnimations[keyIndex]?.target == 0 {
            keyPressAnimations.removeValue(forKey: keyIndex)
        }
        if !fxLive && keyPressAnimations.values.allSatisfy({ abs($0.progress - $0.target) < 0.001 }) {
            displayLink.invalidate()
            keyPressDisplayLink = nil
            keyPressLastTimestamp = 0
        }
    }

    private func stackLayout(_ key: KeyRect) -> KeyTaoSymbolStackLayout {
        KeyTaoSymbolStackLayout(height: key.rect.height, count: key.spec.stack?.count ?? 0,
            requested: key.spec.stackItemHeight, gap: max(0, min(keyboardVerticalGap(), 6)))
    }

    private func actionForMode(_ item: KeyTaoKeyStackItem) -> KeyTaoKeyCommand {
        keyTaoResolveStackItemCommand(item, english: isEnglishMode, isSymbolLayer: layerMode.id.isSymbolLayer)
    }

    private func applyShift(_ command: KeyTaoKeyCommand) -> KeyTaoKeyCommand {
        keyTaoApplyShift(command, shiftActive: shiftState != .off, chordComposer: state.chordComposer)
    }

    private func scheduleLongPressIfNeeded(for identifier: ObjectIdentifier) {
        guard var touch = activeTouches[identifier], keySupportsLongPress(touch.key.spec) else {
            return
        }
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, var activeTouch = self.activeTouches[identifier], activeTouch.longPressWorkItem != nil else {
                return
            }
            activeTouch.longPressWorkItem = nil
            activeTouch.longPressConsumed = true
            if self.isVoiceInputOffered(activeTouch.key.spec) && !self.voiceLongPressSuppressed {
                activeTouch.cursorGesture = nil
                self.activeTouches[identifier] = activeTouch
                let started = self.delegate?.keyboardViewDidRequestVoiceInput(self) ?? false
                if started {
                    self.performConfiguredHaptic(strong: true, playSound: false)
                } else {
                    self.animateKeyPress(keyIndex: activeTouch.keyIndex, pressed: false)
                    self.clearActiveTouches()
                    self.cancelPressEffects()
                }
                self.setNeedsDisplay()
                return
            }
            let options = self.explicitAlternates(activeTouch.key.spec)
            if !options.isEmpty {
                activeTouch.alternatePanel = self.createAlternatePanel(
                    for: activeTouch.key,
                    options: options,
                    currentX: activeTouch.currentTouchPoint.x
                )
                self.activeTouches[identifier] = activeTouch
                self.prunePressFxSnapshots()
                self.startMotionDisplayLink()
            } else if self.isRepeatableKey(activeTouch.key.spec) {
                self.activeTouches[identifier] = activeTouch
                self.startRepeating(identifier: identifier)
            } else {
                self.activeTouches[identifier] = activeTouch
                let command = self.resolveLongPressCommand(activeTouch.key.spec)
                let glyphFx = self.hasPressFx ? self.pressFxGlyphTouches.removeValue(forKey: identifier) : nil
                self.dispatchKeyCommand(command)
                if let glyphFx { self.enqueuePressFxGlyph(command, fx: glyphFx, rect: activeTouch.key.rect) }
                self.clearOneShotShift(after: command)
            }
            self.performConfiguredHaptic(strong: true, playSound: false)
            self.syncFeedbackOverlay()
            if options.isEmpty {
                self.setNeedsDisplay()
            }
        }
        touch.longPressWorkItem = workItem
        activeTouches[identifier] = touch
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(config.longPressDelayMs), execute: workItem)
    }

    private func scheduleBackspaceRepeat(for identifier: ObjectIdentifier) {
        guard var touch = activeTouches[identifier] else {
            return
        }
        let profile = backspaceRepeatProfile()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, var activeTouch = self.activeTouches[identifier], activeTouch.longPressWorkItem != nil else {
                return
            }
            activeTouch.longPressWorkItem = nil
            self.activeTouches[identifier] = activeTouch
            self.startRepeating(identifier: identifier)
        }
        touch.longPressWorkItem = workItem
        activeTouches[identifier] = touch
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(profile.initialDelayMs), execute: workItem)
    }

    private func stopLongPressAndRepeat(for identifier: ObjectIdentifier) {
        guard var touch = activeTouches[identifier] else {
            return
        }
        touch.longPressWorkItem?.cancel()
        touch.longPressWorkItem = nil
        touch.repeatTimer?.invalidate()
        touch.repeatTimer = nil
        activeTouches[identifier] = touch
    }

    private func keySupportsLongPress(_ key: KeyTaoKeySpec) -> Bool {
        if isBackspaceKey(key) {
            return keyTaoHasConfiguredBackspaceLongPress(key, english: isEnglishMode) || isRepeatableKey(key)
        }
        return keyTaoHasConfiguredLongPress(key, english: isEnglishMode) ||
            isRepeatableKey(key) ||
            (!voiceLongPressSuppressed && isVoiceInputOffered(key))
    }

    private func isRepeatableKey(_ key: KeyTaoKeySpec) -> Bool {
        let command = actionForMode(key)
        return command.type == KeyTaoCommandType.backspace ||
            (command.type == KeyTaoCommandType.edit && Self.repeatableEditVerbs.contains(command.value ?? ""))
    }

    private func startRepeating(identifier: ObjectIdentifier) {
        guard let touch = activeTouches[identifier] else {
            return
        }
        let repeatingKeyIndex = touch.keyIndex
        dispatchRepeatedKey(identifier: identifier)
        guard var activeTouch = activeTouches[identifier] else {
            return
        }
        activeTouch.repeatTimer?.invalidate()
        let intervalMs = isBackspaceKey(activeTouch.key.spec)
            ? backspaceRepeatProfile().intervalMs
            : KeyTaoIMEInteractionTuning.repeatableEditIntervalMs
        let interval = TimeInterval(intervalMs) / 1000
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] timer in
            guard let self,
                  let currentTouch = self.activeTouches[identifier],
                  currentTouch.keyIndex == repeatingKeyIndex,
                  !currentTouch.backspaceGestureConsumed else {
                timer.invalidate()
                return
            }
            self.dispatchRepeatedKey(identifier: identifier)
        }
        timer.tolerance = min(
            interval * KeyTaoIMEInteractionTuning.repeatTimerToleranceFraction,
            KeyTaoIMEInteractionTuning.repeatTimerMaximumToleranceSeconds
        )
        RunLoop.main.add(timer, forMode: .common)
        activeTouch.repeatTimer = timer
        activeTouches[identifier] = activeTouch
    }

    private func dispatchRepeatedKey(identifier: ObjectIdentifier) {
        guard let touch = activeTouches[identifier] else {
            return
        }
        let holdDurationMs = Int(
            max(0, ProcessInfo.processInfo.systemUptime - touch.touchStartUptime) * 1000
        )
        let command: KeyTaoKeyCommand
        if isBackspaceKey(touch.key.spec),
           KeyTaoBackspaceRepeatPolicy(profile: backspaceRepeatProfile()).granularity(at: holdDurationMs) == .segment {
            command = backspaceGestureCommand("deleteSegment")
        } else if let resolved = resolveCommand(touch.key.spec, deltaY: 0) {
            command = resolved
        } else {
            return
        }
        performConfiguredHaptic()
        delegate?.keyboardView(self, didTrigger: command)
        clearOneShotShift(after: command)
    }

    private func backspaceRepeatProfile() -> KeyTaoBackspaceRepeatProfile {
        KeyTaoIMEInteractionTuning.backspaceProfile(for: KeyTaoDeleteSpeed(setting: config.deleteSpeed))
    }

    /// The writing keyboard does not use the scheme, so its space key keeps its own label.
    private var spaceSchemaName: String {
        let hasPad = config.rows.contains { $0.contains { $0.action?.type == KeyTaoCommandType.handwriting } }
        return hasPad ? "" : state.schemaName
    }

    private func displayLabel(_ key: KeyTaoKeySpec) -> String {
        keyTaoDisplayLabel(
            key,
            command: actionForMode(key),
            english: isEnglishMode,
            shiftState: shiftState,
            schemaName: spaceSchemaName,
            returnKeyLabel: hostTraits.returnKeyLabel,
            categorizedSymbolKeyboard: keyRectsCategorized,
            emojiSearchEnglish: isEmojiSearching && isSearchEnglish,
            modeHintEnglishText: theme.modeHint.englishText,
            modeHintChineseText: theme.modeHint.chineseText,
            chordComposer: state.chordComposer
        )
    }

    private func keyAccessibilityLabel(_ key: KeyTaoKeySpec) -> String {
        let command = actionForMode(key)
        return keyTaoAccessibilityLabel(
            key,
            command: command,
            displayLabel: displayLabel(key),
            english: isEnglishMode,
            shiftState: shiftState,
            temporaryEnglishActive: isTemporaryEnglishActive,
            returnKeyLabel: hostTraits.returnKeyLabel
        )
    }

    private func stackLabelForMode(_ item: KeyTaoKeyStackItem) -> String {
        if isEnglishMode, let asciiLabel = item.asciiLabel, !asciiLabel.isEmpty {
            return asciiLabel
        }
        return item.label
    }

    private func valueForMode(_ key: KeyTaoKeySpec) -> String {
        if isEnglishMode {
            return key.asciiValue ?? key.value ?? key.label
        }
        return key.value ?? key.label
    }

    private func valueForMode(_ item: KeyTaoKeyStackItem) -> String {
        let value = item.value ?? item.label
        if isEnglishMode {
            return item.asciiValue ?? value
        }
        return value
    }

    private func isActiveKey(_ key: KeyTaoKeySpec) -> Bool {
        let command = actionForMode(key)
        if command.type == KeyTaoCommandType.shift { return isShiftKeyHighlighted }
        guard command.type == KeyTaoCommandType.keyboardMode,
              let value = command.value, value != "back" else { return false }
        if value == "emoji:last" { return isEmojiLayer }
        if value == "symbols:last" { return layerMode.isSymbol && !isEmojiLayer }
        return config.normalizedLayer(navigation.resolve(value).id) == layerMode
    }

    /// Whether tapping this cell can do anything. Panel rows carry their own
    /// command and never reach librime, so only real candidates are gated: a
    /// tap on one needs `RimeSelectCandidate`/`RimeSelectCandidateOnCurrentPage`
    /// or the common layer falls back to sending the schema's select key, which
    /// a schema without `menu/select_keys` types into the composition (D4).
    private func isSelectable(_ candidate: CandidateRect) -> Bool {
        if candidate.command != nil {
            return true
        }
        return candidate.global
            ? capabilities.globalCandidateSelection
            : capabilities.candidateSelection
    }

    private func panelCandidateGlobalIndex(_ localIndex: Int) -> Int {
        let pageSize = state.pageSize > 0 ? state.pageSize : max(state.candidatePanel.candidates.count, 1)
        return state.page * pageSize + localIndex
    }

    /// The highlight drawn on a candidate is librime's own
    /// `highlighted_candidate_index` — what Space is about to commit — so it
    /// stays truthful on a runtime without `RimeHighlightCandidateOnCurrentPage`
    /// and is deliberately not gated on `capabilities.candidateHighlight`.
    /// That bit buys moving the highlight from the frontend (hover, arrow keys);
    /// this keyboard offers no such gesture and draws no hover state, so there
    /// is nothing for it to switch off. Anything added here that would call
    /// `keytao_session_highlight_candidate` has to check it first, or the
    /// common layer degrades the move to a no-op the user cannot see.
    private func selectedGlobalCandidateIndex() -> Int {
        panelCandidateGlobalIndex(state.highlightedCandidateIndex)
    }

    private func candidateSignature(_ state: KeyTaoImeState) -> String {
        var parts: [String] = [
            state.candidatePanel.preedit ?? "",
            "\(state.candidatePanel.navigation.canGoPrevious):\(state.candidatePanel.navigation.canGoNext)",
            state.schemaName,
            "\(state.pageSize)",
            "\(state.page)",
        ]
        parts.append(contentsOf: state.candidatePanel.candidates.map { candidate in
            [
                "\(candidate.index)",
                candidate.label,
                candidate.text,
                candidate.comment ?? "",
                "\(candidate.selected)",
            ].joined(separator: ":")
        })
        return parts.joined(separator: "|")
    }

    private func keyboardTop() -> CGFloat {
        if isEmojiSearching {
            return unifiedSearchRow2Top() + Self.searchResultRowHeight + keyboardVerticalGap()
        }
        if usesFullHeightSymbolKeyboard() {
            return 0
        }
        return config.candidateBarHeightDp
    }

    private func keyboardBottom() -> CGFloat {
        bounds.height
    }

    private func hasCategoryTabs(_ rows: [[KeyTaoKeySpec]]) -> Bool {
        guard rows.count >= 3, let firstRow = rows.first else { return false }
        let tabCount = firstRow.filter { key in
            key.action?.type == KeyTaoCommandType.keyboardMode
                && key.action?.value != "back"
                && key.action?.value != "letters"
        }.count
        return tabCount >= 2
    }

    private var hasEmojiBrowsePage: Bool {
        config.customLayerKeys.contains(where: { $0.hasPrefix("symbols_emoji_") && $0 != "symbols_emoji_recent" })
    }

    private var hasSymbolBrowsePage: Bool {
        if hasCategoryTabs(config.symbolRows) { return true }
        for key in config.customLayerKeys where key.isSymbolLayer && !key.hasPrefix("symbols_emoji_") {
            if let rows = config.customLayerRows(key), hasCategoryTabs(rows) {
                return true
            }
        }
        return false
    }

    private var hasBothBrowsePages: Bool {
        hasEmojiBrowsePage && hasSymbolBrowsePage
    }

    private func usesFullHeightSymbolKeyboard() -> Bool {
        guard layerMode.id.isSymbolLayer, !candidatePanelExpanded, !functionPanelActive, !isEmojiSearching else {
            return false
        }
        return hasCategoryTabs(config.rows(for: layerMode, english: isEnglishMode))
    }

    private func usesCategorizedSymbolKeyboard(_ rows: [[KeyTaoKeySpec]]) -> Bool {
        usesFullHeightSymbolKeyboard() && hasCategoryTabs(rows)
    }

    private var isEmojiLayer: Bool {
        layerMode.id.hasPrefix("symbols_emoji_")
    }

    private func visibleRecentList(_ stored: [String]) -> [String] {
        KeyTaoRecentCharactersPolicy.visible(
            stored,
            isSensitive: hostTraits.isSensitive,
            learningEnabled: learningEnabled
        )
    }

    private func rememberRecentBrowseCharacter(_ command: KeyTaoKeyCommand) {
        guard [KeyTaoCommandType.input, KeyTaoCommandType.directInput, KeyTaoCommandType.rimeInput].contains(command.type),
              let value = command.value,
              !value.isEmpty else {
            return
        }
        if isEmojiLayer {
            rememberEmoji(value)
        } else if layerMode.isSymbol {
            rememberSymbol(value)
        }
    }

    private func rememberEmoji(_ emoji: String) {
        let updated = KeyTaoRecentCharactersPolicy.record(
            emoji,
            into: recentEmojis,
            isSensitive: hostTraits.isSensitive,
            learningEnabled: learningEnabled
        )
        guard updated != recentEmojis else { return }
        recentEmojis = updated
        emojiPreferences.set(recentEmojis, forKey: Self.recentEmojiPreferenceKey)
        if isEmojiSearching {
            visibleRecentEmojis = visibleRecentList(recentEmojis)
            refreshSearchResults()
        }
    }

    private func rememberSymbol(_ symbol: String) {
        let updated = KeyTaoRecentCharactersPolicy.record(
            symbol,
            into: recentSymbols,
            isSensitive: hostTraits.isSensitive,
            learningEnabled: learningEnabled
        )
        guard updated != recentSymbols else { return }
        recentSymbols = updated
        emojiPreferences.set(recentSymbols, forKey: Self.recentSymbolPreferenceKey)
        if isEmojiSearching {
            visibleRecentSymbols = visibleRecentList(recentSymbols)
            refreshSearchResults()
        }
    }

    private func loadRecentList(forKey key: String) -> [String] {
        let values = emojiPreferences.stringArray(forKey: key) ?? []
        var seen = Set<String>()
        return values.filter { !$0.isEmpty && seen.insert($0).inserted }.prefix(Self.maxRecentEmojiCount).map { $0 }
    }

    private func isVisibleKey(_ key: KeyRect, at point: CGPoint) -> Bool {
        switch key.role {
        case .tabItem:
            return browseTabViewport.contains(point) && key.rect.intersects(browseTabViewport)
        case .browseCell:
            return point.y >= keyboardScrollViewportTop && point.y < keyboardScrollViewportBottom
        case .searchResult:
            return searchResultViewport.contains(point) && key.rect.intersects(searchResultViewport)
        default:
            return key.sticky
                || !keyRectsCategorized
                || (point.y >= keyboardScrollViewportTop && point.y < keyboardScrollViewportBottom)
        }
    }

    func hitKeyLabel(at point: CGPoint) -> String? {
        hitKeyIndex(at: point).map { keyRects[$0].spec.label }
    }

    private func hitKeyIndex(at point: CGPoint) -> Int? {
        guard bounds.contains(point) else { return nil }
        if let exact = keyHitLayout.firstIndex(where: { isVisibleKey($0, at: point) && $0.rect.contains(point) }) {
            return exact
        }
        guard !candidatePanelExpanded else { return nil }
        if isEmojiSearching {
            let row1Bottom = unifiedSearchRow1TouchBottom()
            guard point.y >= row1Bottom else { return nil }
            let row2Bottom = unifiedSearchRow2TouchBottom()
            if point.y < row2Bottom {
                return nearestKeyIndex(
                    at: point,
                    matching: {
                        guard $0.role == .searchResult && $0.rect.intersects(searchResultViewport) else {
                            return false
                        }
                        let clipped = $0.rect.intersection(searchResultViewport)
                        return isPointInBoundedCell(
                            point,
                            rect: clipped,
                            margin: Self.searchResultCellHalfGap,
                            outerLeftEdge: searchResultViewport.minX,
                            outerRightEdge: searchResultViewport.maxX,
                            minYOverride: row1Bottom,
                            maxYOverride: row2Bottom
                        )
                    },
                    rectFor: { $0.rect.intersection(searchResultViewport) }
                )
            }
            guard point.y < keyboardBottom() else { return nil }
            return nearestKeyIndex(at: point, matching: { $0.role == .key && isVisibleKey($0, at: point) })
        }
        if keyRectsCategorized {
            if point.y < keyboardScrollViewportTop {
                return nearestKeyIndex(
                    at: point,
                    matching: {
                        $0.role == .tabAction
                            || ($0.role == .tabItem && $0.rect.intersects(browseTabViewport))
                    },
                    rectFor: { key in
                        key.role == .tabItem ? key.rect.intersection(browseTabViewport) : key.rect
                    }
                )
            }
            if point.y >= keyboardScrollViewportBottom {
                return nearestKeyIndex(at: point, matching: {
                    ($0.role == .key || $0.role == .browseSegment) && $0.sticky
                })
            }
            let bodyViewport = CGRect(
                x: 0,
                y: keyboardScrollViewportTop,
                width: bounds.width,
                height: max(0, keyboardScrollViewportBottom - keyboardScrollViewportTop)
            )
            let outerInset = keyboardOuterInset()
            return nearestKeyIndex(
                at: point,
                matching: {
                    guard $0.role == .browseCell
                        && $0.rect.maxY > keyboardScrollViewportTop
                        && $0.rect.minY < keyboardScrollViewportBottom else {
                        return false
                    }
                    let clipped = $0.rect.intersection(bodyViewport)
                    return isPointInBoundedCell(
                        point,
                        rect: clipped,
                        margin: Self.browseCellHalfGap,
                        outerLeftEdge: outerInset,
                        outerRightEdge: bounds.width - outerInset
                    )
                },
                rectFor: { $0.rect.intersection(bodyViewport) }
            )
        }
        guard point.y >= keyboardTop(), point.y < keyboardBottom() else {
            return nil
        }
        return nearestKeyIndex(at: point, matching: { $0.role == .key && isVisibleKey($0, at: point) })
    }

    private func isPointInBoundedCell(
        _ point: CGPoint,
        rect: CGRect,
        margin: CGFloat,
        outerLeftEdge: CGFloat,
        outerRightEdge: CGFloat,
        minYOverride: CGFloat? = nil,
        maxYOverride: CGFloat? = nil
    ) -> Bool {
        let minX = rect.minX <= outerLeftEdge + 0.5 ? 0 : rect.minX - margin
        let maxX = rect.maxX >= outerRightEdge - 0.5 ? bounds.width : rect.maxX + margin
        let minY = minYOverride ?? (rect.minY - margin)
        let maxY = maxYOverride ?? (rect.maxY + margin)
        return point.x >= minX && point.x <= maxX && point.y >= minY && point.y <= maxY
    }

    private func nearestKeyIndex(
        at point: CGPoint,
        matching predicate: (KeyRect) -> Bool,
        rectFor: (KeyRect) -> CGRect = { $0.rect }
    ) -> Int? {
        var bestSameRow: (index: Int, dx: CGFloat)?
        var bestAny: (index: Int, distSq: CGFloat, dy: CGFloat, dx: CGFloat)?
        for (index, key) in keyRects.enumerated() where predicate(key) {
            let rect = rectFor(key)
            guard !rect.isNull, !rect.isEmpty else { continue }
            let dx = max(rect.minX - point.x, max(0, point.x - rect.maxX))
            let dy = max(rect.minY - point.y, max(0, point.y - rect.maxY))
            if dy == 0 {
                if bestSameRow == nil || dx < bestSameRow!.dx {
                    bestSameRow = (index, dx)
                }
            } else if bestSameRow == nil {
                let distSq = dx * dx + dy * dy
                if let current = bestAny {
                    if distSq < current.distSq
                        || (distSq == current.distSq && (dy < current.dy || (dy == current.dy && dx < current.dx))) {
                        bestAny = (index, distSq, dy, dx)
                    }
                } else {
                    bestAny = (index, distSq, dy, dx)
                }
            }
        }
        return bestSameRow?.index ?? bestAny?.index
    }

    private func keyboardHorizontalGap() -> CGFloat {
        config.horizontalGapDp
    }

    private func keyboardVerticalGap() -> CGFloat {
        config.verticalGapDp
    }

    private func candidateTextSize() -> CGFloat {
        if hasInlineBarPreedit {
            return twoLineCandidateBarLayout().candidateFontSize
        }
        let desired = 20 * config.candidateFontScale * theme.mobile.candidateBar.fontScale
        return max(10, min(desired, candidateFontHeightLimit()))
    }

    private func candidateLabelSize() -> CGFloat {
        if hasInlineBarPreedit {
            return twoLineCandidateBarLayout().candidateLabelSize
        }
        let desired = (theme.mobile.candidateBar.labelFontSize ?? 14) * config.candidateFontScale
            * theme.mobile.candidateBar.fontScale
        return max(9, min(desired, candidateFontHeightLimit() * 0.76))
    }

    private func candidateCommentSize() -> CGFloat {
        if hasInlineBarPreedit {
            return twoLineCandidateBarLayout().candidateCommentSize
        }
        if let size = theme.mobile.candidateBar.commentFontSize, size.isFinite, size > 0 {
            return min(size, candidateFontHeightLimit())
        }
        return candidateSecondarySize()
    }

    private func candidateSecondarySize() -> CGFloat {
        let desired = 12 * config.candidateFontScale * theme.mobile.candidateBar.fontScale
        return max(9, min(desired, candidateFontHeightLimit() * 0.68))
    }

    private func panelPrimaryTextSize() -> CGFloat {
        KeyTaoPanelTypography.primarySize(
            candidateFontScale: config.candidateFontScale,
            themeFontScale: theme.mobile.candidateBar.fontScale
        )
    }

    private func panelSecondaryTextSize() -> CGFloat {
        KeyTaoPanelTypography.secondarySize(
            candidateFontScale: config.candidateFontScale,
            themeFontScale: theme.mobile.candidateBar.fontScale
        )
    }

    private func panelSectionTextSize() -> CGFloat {
        KeyTaoPanelTypography.sectionSize(
            candidateFontScale: config.candidateFontScale,
            themeFontScale: theme.mobile.candidateBar.fontScale
        )
    }

    private func panelFooterTextSize() -> CGFloat {
        KeyTaoPanelTypography.footerSize(
            candidateFontScale: config.candidateFontScale,
            themeFontScale: theme.mobile.candidateBar.fontScale
        )
    }

    private func panelBadgeTextSize() -> CGFloat {
        KeyTaoPanelTypography.badgeSize(
            candidateFontScale: config.candidateFontScale,
            themeFontScale: theme.mobile.candidateBar.fontScale
        )
    }

    private func effectiveBackdropRgba() -> KeyTaoRgba {
        theme.mobile.isDark
            ? KeyTaoRgba(red: 17, green: 18, blue: 20, alpha: 255)
            : KeyTaoRgba(red: 255, green: 255, blue: 255, alpha: 255)
    }

    private func effectiveKeyboardBackgroundRgba() -> KeyTaoRgba {
        KeyTaoColorMath.compositeOver(theme.mobile.keyboard.background.rgba, background: effectiveBackdropRgba())
    }

    private func effectiveCandidateBarBackgroundRgba() -> KeyTaoRgba {
        KeyTaoColorMath.compositeOver(theme.mobile.candidateBar.background.rgba, background: effectiveKeyboardBackgroundRgba())
    }

    private func effectiveExpandedBackgroundRgba() -> KeyTaoRgba {
        KeyTaoColorMath.compositeOver(theme.mobile.candidateBar.expandedBackground.rgba, background: effectiveBackdropRgba())
    }

    private func readableAccentColor(over background: KeyTaoRgba) -> UIColor {
        var candidates: [KeyTaoRgba] = []
        if let accent = theme.ui.accentColor {
            candidates.append(accent.rgba)
        }
        candidates.append(theme.mobile.candidateBar.selectedBackground.rgba)
        candidates.append(theme.mobile.keyboard.toolbar.selectedBackground.rgba)
        candidates.append(theme.mobile.keyboard.toolbar.activeBorderColor.rgba)
        candidates.append(theme.mobile.candidateBar.selectedLabelColor.rgba)
        return KeyTaoColorMath.readableAccent(
            candidates: candidates,
            over: background,
            fallbackForeground: theme.mobile.candidateBar.foreground.rgba,
            minRatio: 3.0
        ).uiColor
    }

    private func candidateFontHeightLimit() -> CGFloat {
        let inlineHeight = max(24, candidateBarItemMetrics().itemHeight)
        return inlineHeight * 0.72
    }

    private func keyLabelSize(for label: String, keySize: CGSize, isCharacter: Bool = false) -> CGFloat {
        if layerMode.id.isSymbolLayer && !containsCJK(label) && label.count <= 2 {
            return max(fontSize, 22)
        }
        if label.count == 1 && (isCharacter || !containsCJK(label)) {
            return min(fontSize, keySize.width * 0.67, keySize.height * 0.45)
        }
        if label.count > 2 || containsCJK(label) {
            return max(12, min(labelSize, fontSize - 4, 16))
        }
        return fontSize
    }

    private func keyHintSize(keySize: CGSize) -> CGFloat {
        let base = max(10, min(commentSize - 1, keyLabelSize(for: "中", keySize: keySize) - 2, 13))
        return max(10, min(14, base * max(0.9, min(1.2, keySize.height / 54))))
    }

    private func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value) ||
                (0x3400...0x4DBF).contains(scalar.value) ||
                (0x20000...0x2A6DF).contains(scalar.value) ||
                (0xF900...0xFAFF).contains(scalar.value)
        }
    }

    private func candidatePaddingX() -> CGFloat {
        theme.mobile.candidateBar.paddingX
    }

    private func candidateInlineGap() -> CGFloat {
        theme.mobile.candidateBar.inlineGap
    }

    private func candidateCornerRadius() -> CGFloat {
        theme.mobile.candidateBar.cornerRadius
    }

    private func keyWeight(_ key: KeyTaoKeySpec) -> CGFloat {
        min(8.0, max(key.weight ?? 1, 0.25))
    }

    private func keyGapLeft(_ key: KeyTaoKeySpec, ignoreGaps: Bool = false) -> CGFloat {
        ignoreGaps ? 0 : (KeyTaoIOSKeyboardSizing.sanitizedKeyGap(key.gapLeft) ?? 0)
    }

    private func keyGapRight(_ key: KeyTaoKeySpec, ignoreGaps: Bool = false) -> CGFloat {
        ignoreGaps ? 0 : (KeyTaoIOSKeyboardSizing.sanitizedKeyGap(key.gapRight) ?? 0)
    }

    private func keyPlaceWeight(_ key: KeyTaoKeySpec, ignoreGaps: Bool = false) -> CGFloat {
        keyGapLeft(key, ignoreGaps: ignoreGaps) + keyWeight(key) + keyGapRight(key, ignoreGaps: ignoreGaps)
    }

    private func rowPlaceWeight(_ row: [KeyTaoKeySpec], ignoreGaps: Bool = false) -> CGFloat {
        max(1, row.reduce(CGFloat(0)) { $0 + keyPlaceWeight($1, ignoreGaps: ignoreGaps) })
    }

    private func keyRowSpan(_ key: KeyTaoKeySpec) -> Int {
        max(1, min(8, Int(key.rowSpan ?? 1)))
    }

    private func advanceRowSpans(_ spans: [ActiveRowSpan]) -> [ActiveRowSpan] {
        spans.compactMap { span in
            let remainingRows = span.remainingRows - 1
            guard remainingRows > 0 else {
                return nil
            }
            return ActiveRowSpan(weight: span.weight, reservedWidth: span.reservedWidth, remainingRows: remainingRows)
        }
    }

    private func keyboardOuterInset() -> CGFloat {
        config.outerInsetDp
    }

    private func splitsFirstSlotWithGlobe(_ row: [KeyTaoKeySpec], hasTrailingSpans: Bool) -> Bool {
        hasTrailingSpans
            && row.count >= 2
            && row[0].action?.type == KeyTaoCommandType.keyboardPicker
            && !row.contains(where: { $0.action?.type == KeyTaoCommandType.space })
    }

    private func keyboardReferenceUnitWidth(
        rows: [[KeyTaoKeySpec]],
        horizontalGap: CGFloat,
        ignoreGaps: Bool = false
    ) -> CGFloat {
        var activeLeadingSpans: [ActiveRowSpan] = []
        var activeTrailingSpans: [ActiveRowSpan] = []
        var referenceKeyCount = 0
        var referenceWeight = CGFloat(1)
        for (rowIndex, row) in rows.enumerated() {
            let remainingRowSlots = max(1, rows.count - rowIndex)
            let splitsGlobe = splitsFirstSlotWithGlobe(row, hasTrailingSpans: !activeTrailingSpans.isEmpty)
            let layoutKeys = splitsGlobe ? Array(row.dropFirst()) : row
            let effectiveKeyCount = activeLeadingSpans.count + layoutKeys.count + activeTrailingSpans.count
            let effectiveWeight = max(
                CGFloat(1),
                activeLeadingSpans.reduce(CGFloat(0)) { $0 + $1.weight }
                    + rowPlaceWeight(layoutKeys, ignoreGaps: ignoreGaps)
                    + activeTrailingSpans.reduce(CGFloat(0)) { $0 + $1.weight }
            )
            if effectiveKeyCount > referenceKeyCount ||
                (effectiveKeyCount == referenceKeyCount && effectiveWeight > referenceWeight) {
                referenceKeyCount = effectiveKeyCount
                referenceWeight = effectiveWeight
            }
            var leadingCount = 0
            for key in row {
                if min(keyRowSpan(key), remainingRowSlots) > 1 {
                    leadingCount += 1
                } else {
                    break
                }
            }
            var trailingStart = row.count
            while trailingStart > leadingCount && min(keyRowSpan(row[trailingStart - 1]), remainingRowSlots) > 1 {
                trailingStart -= 1
            }
            let nextLeadingSpans = row.prefix(leadingCount).map {
                ActiveRowSpan(
                    weight: keyPlaceWeight($0, ignoreGaps: ignoreGaps),
                    remainingRows: min(keyRowSpan($0), remainingRowSlots) - 1
                )
            }
            let nextTrailingSpans = row[trailingStart...].map {
                ActiveRowSpan(
                    weight: keyPlaceWeight($0, ignoreGaps: ignoreGaps),
                    remainingRows: min(keyRowSpan($0), remainingRowSlots) - 1
                )
            }
            activeLeadingSpans = advanceRowSpans(activeLeadingSpans) + nextLeadingSpans
            activeTrailingSpans = nextTrailingSpans + advanceRowSpans(activeTrailingSpans)
        }
        guard referenceKeyCount > 0 else {
            return 32
        }
        let gapWidth = horizontalGap * CGFloat(max(0, referenceKeyCount - 1))
        let availableWidth = max(1, bounds.width - keyboardOuterInset() * 2 - gapWidth)
        return max(24, availableWidth / referenceWeight)
    }

    private func keyboardRowWidth(
        _ row: [KeyTaoKeySpec],
        rowIndex: Int,
        rows: [[KeyTaoKeySpec]],
        referenceUnitWidth: CGFloat,
        horizontalGap: CGFloat,
        maximumRowWidth: CGFloat,
        effectiveKeyCount: Int,
        effectiveWeight: CGFloat,
        hasActiveLeadingSpans: Bool = false
    ) -> CGFloat {
        if keyboardRowShouldFillWidth(row, rowIndex: rowIndex, rows: rows, hasActiveLeadingSpans: hasActiveLeadingSpans) {
            return maximumRowWidth
        }
        let gapWidth = horizontalGap * CGFloat(max(0, effectiveKeyCount - 1))
        return min(maximumRowWidth, referenceUnitWidth * effectiveWeight + gapWidth)
    }

    private func keyboardRowShouldFillWidth(
        _ row: [KeyTaoKeySpec],
        rowIndex: Int,
        rows: [[KeyTaoKeySpec]],
        hasActiveLeadingSpans: Bool = false
    ) -> Bool {
        if layerMode != .letters {
            return true
        }
        if rowIndex == 0 || rowIndex == rows.count - 1 {
            return true
        }
        if hasActiveLeadingSpans || row.contains(where: { keyRowSpan($0) > 1 }) {
            return true
        }
        if row.count <= 5 {
            return true
        }
        return row.contains { key in
            let type = actionForMode(key).type
            return type == KeyTaoCommandType.shift || type == KeyTaoCommandType.backspace
        }
    }

    private func statusMessageColor() -> UIColor {
        theme.mobile.candidateBar.foreground.uiColor
    }

    private func activeKeyMnemonic(_ key: KeyTaoKeySpec) -> KeyTaoKeyMnemonic? {
        guard config.mnemonicHintsEnabled, config.hasMnemonics,
              layerMode == .letters, !isEnglishMode, !state.asciiMode else { return nil }
        return KeyTaoMnemonicHints.forKey(key)
    }

    private func keyboardKeyStyle(_ key: KeyTaoKeySpec, mnemonic: KeyTaoKeyMnemonic?) -> KeyTaoImeTheme.KeyStyle {
        let groupName = mnemonic?.group ?? key.group
        let isDark = theme.ui.effectiveColorScheme == "dark"
        let groupStyle = groupName.flatMap { config.keyGroups[$0]?.resolve(isDark: isDark) }
        if groupName == "tone", groupStyle == nil {
            return resolvedKeyStyle(key, selected: isActiveKey(key), forceFunctionStyle: true)
        }
        return resolvedKeyStyle(key, selected: isActiveKey(key)).applying(
            groupStyle: groupStyle, backgroundOpacity: theme.mobile.keyboard.backgroundOpacity ?? 1
        )
    }

    private func resolvedKeyStyle(
        _ key: KeyTaoKeySpec? = nil,
        selected: Bool = false,
        forceFunctionStyle: Bool = false
    ) -> KeyTaoImeTheme.KeyStyle {
        let keyboard = theme.mobile.keyboard
        guard let key else { return keyboard.key }
        let command = actionForMode(key).type
        let function = forceFunctionStyle || keyboard.isFunctionCommand(command)
        var style = keyboard.key.applying(keyboard.keyTypes[function ? "function" : "character"])
        // D11: rows tint letters-layer character keys (not shift) whose id is one a-z or 0-9.
        let id = keyboard.keyRows == nil && keyboard.keyIds == nil ? "" : valueForMode(key)
        if let rows = keyboard.keyRows, let row = key.row, layerMode == .letters, !function,
           command != KeyTaoCommandType.shift, id.utf8.count == 1, let byte = id.utf8.first,
           (97...122).contains(byte) || (48...57).contains(byte) {
            style = style.applying(rows[String(row)])
        }
        if [KeyTaoCommandType.space, KeyTaoCommandType.enter, KeyTaoCommandType.backspace, KeyTaoCommandType.shift].contains(command) {
            style = style.applying(keyboard.keyTypes[command])
        }
        let accent = key.style == "accent"
        if accent { style = style.applying(keyboard.keyClasses["accent"]) }
        if let ids = keyboard.keyIds { style = style.applying(ids[id]) }
        if selected, var state = keyboard.keyStates["selected"] {
            if function || accent {
                state.background = state.softBackground ?? state.background
            }
            style = style.applying(state)
        }
        if command == KeyTaoCommandType.shift, isShiftKeyHighlighted {
            style = style.applying(keyboard.keyStates["shiftOn"])
        }
        return style
    }

    private func keyBackgroundColor(_ key: KeyTaoKeySpec? = nil, selected: Bool = false) -> UIColor {
        resolvedKeyStyle(key, selected: selected).background.uiColor
    }

    private func keyForegroundColor(_ style: KeyTaoImeTheme.KeyStyle, pressProgress: CGFloat) -> UIColor {
        return (pressProgress > 0 ? style.pressedForeground : style.foreground).uiColor
    }

    private func accentBorderColor() -> UIColor {
        theme.mobile.keyboard.key.borderColor.uiColor
    }

    /// Respects KeyTao's `keySoundEnabled` / `keySoundVolume` / `keySoundProfile`
    /// settings: plays custom audio via AVAudioEngine when configured and Full
    /// Access is granted, falling back cleanly to iOS' system input click.
    private func playConfiguredKeySound(slot: KeyTaoKeySoundSlot = .standard) {
        guard config.keySoundEnabled else { return }
        if customKeySoundPlayer.play(slot: slot, volume: Float(config.keySoundVolume) / 100.0) {
            return
        }
        UIDevice.current.playInputClick()
    }

    private func soundSlot(for key: KeyTaoKeySpec) -> KeyTaoKeySoundSlot {
        soundSlot(for: actionForMode(key))
    }

    private func soundSlot(for command: KeyTaoKeyCommand) -> KeyTaoKeySoundSlot {
        switch command.type {
        case KeyTaoCommandType.backspace, KeyTaoCommandType.backspaceGesture:
            return .delete
        case KeyTaoCommandType.space:
            return .space
        case KeyTaoCommandType.enter:
            return .return
        default:
            return .standard
        }
    }

    private func performConfiguredHaptic(
        strong: Bool = false,
        playSound: Bool = true,
        soundSlot: KeyTaoKeySoundSlot = .standard
    ) {
        if playSound {
            playConfiguredKeySound(slot: soundSlot)
        }
        guard configuredHapticsAreAvailable() else {
            return
        }
        let intensity = min(1, max(0.15, CGFloat(config.hapticIntensity) / 100))
        let generator = strong ? mediumHapticGenerator : lightHapticGenerator
        generator.impactOccurred(intensity: intensity)
        generator.prepare()
    }

    private func performPressFeedback(slot: KeyTaoKeySoundSlot = .standard) {
        performConfiguredHaptic(soundSlot: slot)
    }

    private func performMediumFeedback(playSound: Bool = true, soundSlot: KeyTaoKeySoundSlot = .standard) {
        performConfiguredHaptic(strong: true, playSound: playSound, soundSlot: soundSlot)
    }

    private func performSelectionFeedback(playSound: Bool = true) {
        if playSound {
            playConfiguredKeySound(slot: .standard)
        }
        guard configuredHapticsAreAvailable() else {
            return
        }
        selectionHapticGenerator.selectionChanged()
        selectionHapticGenerator.prepare()
    }

    private func performWarningFeedback() {
        guard configuredHapticsAreAvailable() else {
            return
        }
        notificationHapticGenerator.notificationOccurred(.warning)
        notificationHapticGenerator.prepare()
    }

    private func configuredHapticsAreAvailable() -> Bool {
        guard config.hapticsEnabled else {
            return false
        }
        guard hapticsAvailable else {
            showHapticsAccessMessageIfNeeded()
            return false
        }
        return true
    }

    private func showHapticsAccessMessageIfNeeded() {
        guard config.hapticsEnabled, !hapticsAvailable, !hapticsAccessMessageShown else {
            return
        }
        hapticsAccessMessageShown = true
        delegate?.keyboardViewNeedsFullAccessForHaptics(self)
    }

    private func isConfirmationCommand(_ command: KeyTaoKeyCommand) -> Bool {
        [
            KeyTaoCommandType.shift,
            KeyTaoCommandType.mode,
            KeyTaoCommandType.openPage,
            KeyTaoCommandType.keyboardPicker,
            KeyTaoCommandType.nextInputMethod,
            KeyTaoCommandType.keyboardMode,
            KeyTaoCommandType.nextCandidatePage,
            KeyTaoCommandType.previousCandidatePage,
            KeyTaoCommandType.reset,
            KeyTaoCommandType.rimeMenu,
            KeyTaoCommandType.rimeSchema,
            KeyTaoCommandType.rimeOption,
            KeyTaoCommandType.setting,
            KeyTaoCommandType.panel,
            KeyTaoCommandType.floating,
        ].contains(command.type)
    }

    private func fittedFont(for text: String, size: CGFloat, maxWidth: CGFloat, weight: KeyTaoThemeFontWeight) -> UIFont {
        var nextSize = size
        var font = themedFont(size: nextSize, weight: weight)
        while nextSize > 12 && text.size(withAttributes: [.font: font]).width > maxWidth {
            nextSize -= 1
            font = themedFont(size: nextSize, weight: weight)
        }
        return font
    }

    private func themedFont(size: CGFloat, weight: KeyTaoThemeFontWeight) -> UIFont {
        .keytaoThemeFont(
            family: theme.font.effectiveFamily,
            file: theme.font.effectiveFile,
            index: theme.font.effectiveIndex,
            size: size,
            weight: weight
        )
    }

    private static func loadLogoImage() -> UIImage? {
        for bundle in KeyTaoIOSBundle.resourceBundles {
            // Avoid UIKit's process-wide image cache so the view can release it.
            if let url = bundle.url(forResource: "keytao-logo", withExtension: "png"),
               let image = UIImage(contentsOfFile: url.path) {
                return image
            }
        }
        return nil
    }

    private func textWidth(_ text: String, size: CGFloat) -> CGFloat {
        text.size(withAttributes: [.font: themedFont(size: size, weight: theme.font.weight)]).width
    }

    private func keyAccessibilityIdentifier(_ spec: KeyTaoKeySpec) -> String {
        if let action = spec.action {
            return commandAccessibilityIdentifier(action, prefix: "keytao-key")
        }
        let value = spec.value ?? spec.rimeValue ?? spec.label
        return "keytao-key-\(asciiSlug(value))"
    }

    private func commandAccessibilityIdentifier(_ command: KeyTaoKeyCommand, prefix: String) -> String {
        if let value = command.value, !value.isEmpty {
            return "\(prefix)-\(asciiSlug(command.type))-\(asciiSlug(value))"
        }
        return "\(prefix)-\(asciiSlug(command.type))"
    }

    private func asciiSlug(_ value: String) -> String {
        let scalars = value.unicodeScalars.map { scalar -> Character in
            if scalar.value >= 48 && scalar.value <= 57
                || scalar.value >= 65 && scalar.value <= 90
                || scalar.value >= 97 && scalar.value <= 122 {
                return Character(scalar)
            }
            return "-"
        }
        let slug = String(scalars)
            .split(separator: "-")
            .joined(separator: "-")
            .lowercased()
        return slug.isEmpty ? "unknown" : slug
    }

    private var pixel: CGFloat {
        1 / max(traitCollection.displayScale, 1)
    }

    private static let inputModeSwitchKeyWeight: CGFloat = 1.05
    private static let keyPreviewMargin: CGFloat = 4
    private static let keyPreviewMinimumWidth: CGFloat = 48
    private static let keyPreviewMinimumHeight: CGFloat = 48
    private static let keyPreviewMaximumHeight: CGFloat = 64
    private static let keyPreviewKeyOverlap: CGFloat = 6
    private static let keyPreviewTextSize: CGFloat = 28
    private static let alternatePanelMargin: CGFloat = 4
    private static let alternatePanelGap: CGFloat = 6
    private static let alternatePanelMinimumItemWidth: CGFloat = 40
    private static let alternatePanelMinimumHeight: CGFloat = 44
    private static let alternatePanelMaximumHeight: CGFloat = 56
    private static let alternatePanelTextSize: CGFloat = 20
    private static let expandedCandidateLoadDelayMs = 180
    private static let backspacePreviewDuration: TimeInterval = 2
    private static let maxBackspaceGestureUnitsPerGesture = 96
    private static let recentEmojiPreferenceKey = "recent_emoji"
    private static let recentSymbolPreferenceKey = "recent_symbol"
    private static let maxRecentEmojiCount = 32
    private static let accentPresets = ["#3B73D9", "#0F9F8F", "#D87A32", "#8B5CF6"]
    /// Sentinel occupying the last 主题色 swatch: opens the custom colour picker instead of applying a colour.
    private static let customSwatch = "custom"
    private static let colorPickerCancelRectIndex = -4903
    private static let colorPickerConfirmRectIndex = -4904
    private static let scrollRubberBandFactor: CGFloat = 0.28
    private static let scrollOverscrollDistance: CGFloat = 18
    private static let minimumScrollVelocity: CGFloat = 120
    private static let maximumScrollVelocity: CGFloat = 8_000
    private static let scrollStopVelocity: CGFloat = 8
    private static let scrollFrictionPerFrame = 0.92
    private static let scrollBoundaryDamping = 0.78
    private static let scrollSpringStrength: CGFloat = 180
    private static let scrollIndicatorHoldDuration: TimeInterval = 0.32
    private static let scrollIndicatorFadeDuration: TimeInterval = 0.22
    private static let scrollIndicatorMinimumThumb: CGFloat = 18
    private static let scrollIndicatorWidth: CGFloat = 2.5
    private static let repeatableEditVerbs: Set<String> = [
        "cursorLeft",
        "cursorRight",
        "cursorUp",
        "cursorDown",
        "forwardDelete",
    ]
    private static let alwaysUnsupportedEditVerbs: Set<String> = [
        "selectAll",
        "toggleSelection",
        "selectLeft",
        "selectRight",
        "clearAll",
    ]
}

extension KeyTaoIOSKeyboardView: UIInputViewAudioFeedback {
    var enableInputClicksWhenVisible: Bool { true }
    // MARK: - Handwriting Pad Integration

    var hasVisibleHandwritingPad: Bool { handwritingPadVisible }

    /// Fast O(rows) check on the base layout: returns false immediately for keyboards without a pad.
    var hasHandwritingKeyInConfig: Bool {
        config.rows.contains { row in
            row.contains { $0.action?.type == KeyTaoCommandType.handwriting }
        }
    }

    var isHandwritingPadSurfaceActive: Bool {
        isHandwritingPadSurfaceActive(for: config)
    }

    func isHandwritingPadSurfaceActive(for candidateConfig: KeyTaoIOSImeConfig) -> Bool {
        guard !candidatePanelExpanded, !functionPanelActive, !isEmojiSearching else {
            return false
        }
        let rows = activeRows(for: candidateConfig)
        return handwritingPadRowRange(in: rows) != nil
    }

    var hasAnyActiveTouch: Bool {
        !activeTouches.isEmpty
            || handwritingTouchIdentifier != nil
            || pendingHandwritingToggleTouch != nil
            || handwritingDownloadButtonTouchIdentifier != nil
            || candidateGestureTouchIdentifier != nil
            || browseTabTouchIdentifier != nil
            || searchResultTouchIdentifier != nil
            || keyboardScrollTouchIdentifier != nil
            || voiceBarTouchIdentifier != nil
            || alternatePanelTapTouch != nil
    }

    private func activeRows(for candidateConfig: KeyTaoIOSImeConfig) -> [[KeyTaoKeySpec]] {
        var rows = candidateConfig.rows(for: layerMode, english: isEnglishMode)
        if layerMode == .letters {
            if candidateConfig.numberRowEnabled, candidateConfig.numberRow != "hidden",
               isEnglishMode || candidateConfig.numberRow == "auto", !rows.isEmpty {
                rows.insert(persistentNumberRow(), at: 0)
            }
        }
        return rows
    }

    private func handwritingPadRowRange(in rows: [[KeyTaoKeySpec]]) -> Range<Int>? {
        for (rowIndex, row) in rows.enumerated() {
            for key in row where actionForMode(key).type == KeyTaoCommandType.handwriting {
                let span = min(keyRowSpan(key), max(1, rows.count - rowIndex))
                return rowIndex ..< (rowIndex + span)
            }
        }
        return nil
    }

    /// Computes the normal-mode drawn size of the handwriting pad before AutoLayout runs so
    /// `applyKeyboardPresentation` can pick the exact target height in a single pass.
    func estimatedNormalHandwritingPadSize(
        for candidateConfig: KeyTaoIOSImeConfig,
        keyboardWidth: CGFloat,
        compactLandscape: Bool
    ) -> CGSize? {
        guard keyboardWidth > 0, !candidatePanelExpanded, !functionPanelActive, !isEmojiSearching else {
            return nil
        }
        let rows = activeRows(for: candidateConfig)
        guard !rows.isEmpty else { return nil }
        for (rowIndex, row) in rows.enumerated() {
            for key in row where actionForMode(key).type == KeyTaoCommandType.handwriting {
                let span = min(keyRowSpan(key), max(1, rows.count - rowIndex))
                let minimumRowHeight = compactLandscape
                    ? KeyTaoIOSKeyboardSizing.minimumLandscapeKeyHeight
                    : KeyTaoIOSKeyboardSizing.minimumPortraitKeyHeight
                let verticalGapFloor = candidateConfig.verticalGapDp
                let layout = KeyTaoIOSKeyboardSizing.rowLayout(
                    availableHeight: candidateConfig.effectiveKeyboardHeightDp,
                    rowCount: rows.count,
                    verticalGap: verticalGapFloor,
                    barHeight: candidateConfig.candidateBarHeightDp,
                    minimumRowHeight: minimumRowHeight,
                    includeStartOffset: true,
                    keyInsetY: keyInset.height
                )
                let padSpanHeight = layout.rowHeight * CGFloat(span)
                    + layout.verticalGap * CGFloat(max(0, span - 1))
                let drawnHeight = max(0, padSpanHeight - keyInset.height * 2)

                let horizontalGap = candidateConfig.horizontalGapDp
                let outerInset = candidateConfig.outerInsetDp
                let maxRowW = max(1, keyboardWidth - outerInset * 2)
                let gapW = horizontalGap * CGFloat(max(0, row.count - 1))
                let totalWeight = max(1, rowPlaceWeight(row, ignoreGaps: false))
                let unitWidth = max(1, (maxRowW - gapW) / totalWeight)
                let drawnWidth = max(0, unitWidth * keyWeight(key) - keyInset.width * 2)
                return CGSize(width: drawnWidth, height: drawnHeight)
            }
        }
        return nil
    }

    func updateHandwritingTallPresentation(
        available: Bool,
        isTall: Bool,
        extraHeight: CGFloat
    ) {
        let clampedExtra = max(0, extraHeight)
        let extraChanged = abs(handwritingTallExtraHeight - clampedExtra) > 0.5
        let toggleChanged = (handwritingTallAvailable != available) || (handwritingTallActive != isTall)
        handwritingTallAvailable = available
        handwritingTallActive = isTall
        handwritingTallExtraHeight = clampedExtra

        if extraChanged {
            // Release tall-mode shadow/gradient caches, old backing store, and idle overlay
            // backing store so switching back to normal mode gives back 100% of tall-mode RAM
            // without holding both old and new backing bitmaps simultaneously.
            clearSurfaceAndGlyphCaches()
            layer.contents = nil
            if feedbackOverlayView.isHidden || currentFeedbackOverlayRect() == nil {
                releaseFeedbackOverlayBackingStore()
            }
            lastInteractiveRectsBounds = .zero
            lastKeysAreaSnapshot = nil
            lastCandidateBarSnapshot = nil
        }
        if toggleChanged || extraChanged {
            handwritingPadView?.updateToggleButton(available: available, isTall: isTall)
            accessibilityElementsDirty = true
        }
    }

    var hasPendingHandwritingToggleTouchForTesting: Bool { pendingHandwritingToggleTouch != nil }

    func updateHandwritingHasCandidates(_ hasCandidates: Bool) {
        guard handwritingHasCandidates != hasCandidates else { return }
        handwritingHasCandidates = hasCandidates
        accessibilityElementsDirty = true
    }

    func updateHandwritingUI(
        downloadState: KeyTaoHandwritingDownloadState,
        modelInfo: KeyTaoHandwritingModelInfo,
        animateReadyFade: Bool
    ) {
        handwritingDownloadState = downloadState
        handwritingModelInfo = modelInfo
        handwritingPadView?.update(
            downloadState: downloadState,
            modelInfo: modelInfo,
            animateReadyFade: animateReadyFade
        )
        handwritingPadView?.updateToggleButton(
            available: handwritingTallAvailable,
            isTall: handwritingTallActive
        )
        accessibilityElementsDirty = true
    }

    func clearHandwritingStrokes() {
        pendingHandwritingToggleTouch = nil
        handwritingPadView?.clearAllStrokes()
        if let activeID = handwritingTouchIdentifier,
           activeID != dispatchingHandwritingStrokeDownIdentifier {
            handwritingTouchIgnored = true
        }
    }

    func popLastHandwritingStroke() {
        handwritingPadView?.popLastCommittedStroke()
    }

    func finishActiveHandwritingStroke() {
        handwritingPadView?.finishActiveStroke()
        if let activeID = handwritingTouchIdentifier,
           activeID != dispatchingHandwritingStrokeDownIdentifier {
            handwritingTouchIgnored = true
        }
    }

    func discardActiveHandwritingStroke() {
        handwritingPadView?.discardActiveStroke()
        if let activeID = handwritingTouchIdentifier,
           activeID != dispatchingHandwritingStrokeDownIdentifier {
            handwritingTouchIgnored = true
        }
    }

    var handwritingPadViewForTesting: KeyTaoIOSHandwritingPadView? { handwritingPadView }
    var handwritingPadFrameForTesting: CGRect { handwritingPadView?.frame ?? .zero }
    var handwritingPadHitRectForTesting: CGRect { handwritingPadRect }

    func handwritingTouchDownForTesting(id: ObjectIdentifier, at point: CGPoint) -> Bool {
        handleHandwritingTouchBegan(identifier: id, point: point)
    }

    func handwritingTouchMoveForTesting(id: ObjectIdentifier, points: [CGPoint]) {
        handleHandwritingTouchMoved(identifier: id, points: points)
    }

    func handwritingTouchUpForTesting(id: ObjectIdentifier, at point: CGPoint) {
        handleHandwritingTouchEnded(identifier: id, point: point)
        if !hasAnyActiveTouch {
            delegate?.keyboardViewDidFinishAllTouches(self)
        }
    }

    func handwritingTouchCancelForTesting(id: ObjectIdentifier) {
        handleHandwritingTouchCancelled(identifier: id)
        if !hasAnyActiveTouch {
            delegate?.keyboardViewDidFinishAllTouches(self)
        }
    }

    private func syncHandwritingPadLayout() {
        // When only the expanded candidate sheet covers the handwriting pad (not a function panel
        // or emoji search), hide the pad view and cancel any active finger touch without resetting
        // the handwriting session so handwriting candidates & strokes survive expansion.
        if candidatePanelExpanded && !functionPanelActive && !isEmojiSearching {
            let underlyingHasPad = activeRows().contains { row in
                row.contains { actionForMode($0).type == KeyTaoCommandType.handwriting }
            }
            if underlyingHasPad {
                handwritingPadKeyIndex = nil
                handwritingPadRect = .zero
                if let hwID = handwritingTouchIdentifier {
                    handleHandwritingTouchCancelled(identifier: hwID)
                }
                handwritingDownloadButtonTouchIdentifier = nil
                pendingHandwritingToggleTouch = nil
                handwritingPadView?.isHidden = true
                return
            }
        }

        let padIndex: Int?
        if !candidatePanelExpanded && !functionPanelActive && !isEmojiSearching {
            padIndex = keyRects.firstIndex {
                $0.role == .key && actionForMode($0.spec).type == KeyTaoCommandType.handwriting
            }
        } else {
            padIndex = nil
        }

        guard let padIndex else {
            let wasVisible = handwritingPadVisible
            handwritingPadKeyIndex = nil
            handwritingPadRect = .zero
            handwritingPadVisible = false
            lastHandwritingPadSize = .zero
            if let hwID = handwritingTouchIdentifier {
                handleHandwritingTouchCancelled(identifier: hwID)
            }
            handwritingDownloadButtonTouchIdentifier = nil
            pendingHandwritingToggleTouch = nil
            if let padView = handwritingPadView, !padView.isHidden {
                padView.clearAllStrokes()
                padView.isHidden = true
            }
            if wasVisible {
                delegate?.keyboardView(self, handwritingPadVisibilityChanged: false)
            }
            return
        }

        let key = keyRects[padIndex]
        handwritingPadKeyIndex = padIndex
        handwritingPadRect = key.rect
        let drawnRect = insetKey(key.rect)
        let padView: KeyTaoIOSHandwritingPadView
        if let existing = handwritingPadView {
            padView = existing
        } else {
            let created = KeyTaoIOSHandwritingPadView(frame: drawnRect)
            created.onInkPresenceChanged = { [weak self] _ in
                self?.accessibilityElementsDirty = true
            }
            insertSubview(created, belowSubview: candidateAiBar)
            handwritingPadView = created
            padView = created
        }
        let previousSize = lastHandwritingPadSize
        let sizeChanged = previousSize.width > 0 && previousSize.height > 0
            && drawnRect.width > 0 && drawnRect.height > 0
            && (abs(previousSize.width - drawnRect.width) > 0.5 || abs(previousSize.height - drawnRect.height) > 0.5)
        if drawnRect.width > 0 && drawnRect.height > 0 {
            lastHandwritingPadSize = drawnRect.size
        }
        if padView.frame != drawnRect {
            padView.frame = drawnRect
        }
        if sizeChanged {
            // Rotation / resize while writing: cancel active finger and drop drawing and Rust session together.
            if let hwID = handwritingTouchIdentifier {
                handleHandwritingTouchCancelled(identifier: hwID)
            }
            pendingHandwritingToggleTouch = nil
            padView.clearAllStrokes()
            delegate?.keyboardView(self, handwritingPadSizeDidChange: drawnRect.size)
        }
        let keyStyle = keyboardKeyStyle(key.spec, mnemonic: nil)
        let fnStyle = resolvedKeyStyle(key.spec, selected: false, forceFunctionStyle: true)
        padView.applyTheme(
            theme,
            keyStyle: keyStyle,
            fnStyle: fnStyle,
            isGlass: keyGlassGroup?.isHidden == false
        )
        padView.update(
            downloadState: handwritingDownloadState,
            modelInfo: handwritingModelInfo,
            animateReadyFade: false
        )
        padView.updateToggleButton(
            available: handwritingTallAvailable,
            isTall: handwritingTallActive
        )
        padView.isHidden = false
        if !handwritingPadVisible {
            handwritingPadVisible = true
            delegate?.keyboardView(self, handwritingPadVisibilityChanged: true)
        }
    }

    private func startHandwritingStroke(
        identifier: ObjectIdentifier,
        localPoints: [CGPoint],
        in padView: KeyTaoIOSHandwritingPadView
    ) -> Bool {
        guard let first = localPoints.first else { return false }
        handwritingTouchIdentifier = identifier
        handwritingTouchIgnored = false
        dispatchingHandwritingStrokeDownIdentifier = identifier
        defer { dispatchingHandwritingStrokeDownIdentifier = nil }
        let pointerID = handwritingPointerID(for: identifier)
        let areaW = Float(padView.bounds.width)
        let areaH = Float(padView.bounds.height)
        // Mandatory Contract order: session.strokeDown() may commit + clear pad + replay keys
        // before starting the new stroke on the freshly cleared pad. Only draw if accepted.
        let accepted = delegate?.keyboardView(
            self,
            handwritingStrokeDown: pointerID,
            x: Float(first.x),
            y: Float(first.y),
            areaWidth: areaW,
            areaHeight: areaH
        ) ?? false
        if accepted, handwritingTouchIdentifier == identifier, !handwritingTouchIgnored, !padView.isHidden {
            padView.beginStroke(at: first)
            if localPoints.count > 1 {
                let tail = Array(localPoints.dropFirst())
                padView.appendStrokePoints(tail)
                let floatTail = tail.map { (Float($0.x), Float($0.y)) }
                delegate?.keyboardView(
                    self,
                    handwritingStrokeMove: pointerID,
                    points: floatTail,
                    areaWidth: areaW,
                    areaHeight: areaH
                )
            }
            return true
        } else if !accepted, handwritingTouchIdentifier == identifier {
            handwritingTouchIdentifier = nil
            handwritingTouchIgnored = false
            handwritingPointerIDs.removeValue(forKey: identifier)
        }
        return false
    }

    private func handwritingPointerID(for identifier: ObjectIdentifier) -> Int {
        if let existing = handwritingPointerIDs[identifier] {
            return existing
        }
        let id = nextHandwritingPointerID
        nextHandwritingPointerID &+= 1
        if nextHandwritingPointerID == 0 { nextHandwritingPointerID = 1 }
        handwritingPointerIDs[identifier] = id
        return id
    }

    private func handleHandwritingTouchBegan(identifier: ObjectIdentifier, point: CGPoint) -> Bool {
        guard handwritingPadKeyIndex != nil,
              let padView = handwritingPadView,
              !padView.isHidden,
              !candidatePanelExpanded,
              !functionPanelActive,
              openAlternatePanelOwner(at: point) == nil,
              handwritingPadRect.contains(point) else {
            return false
        }
        let localPoint = convert(point, to: padView)
        if !handwritingDownloadState.isWritable {
            if padView.containsDownloadButton(at: localPoint), handwritingDownloadButtonTouchIdentifier == nil {
                handwritingDownloadButtonTouchIdentifier = identifier
            }
            return true
        }
        // One finger on pad: additional touches landing on the pad are ignored.
        guard handwritingTouchIdentifier == nil, pendingHandwritingToggleTouch == nil else {
            return true
        }
        // Common Rule 2: when there is NO ink on the pad and the touch begins inside the
        // 44x44 corner toggle area, wait up to touch slop to decide tap (switch) vs stroke.
        if padView.containsToggleButton(at: localPoint) {
            pendingHandwritingToggleTouch = PendingHandwritingToggleTouch(
                identifier: identifier,
                downLocalPoint: localPoint,
                bufferedLocalPoints: [localPoint]
            )
            return true
        }
        _ = startHandwritingStroke(identifier: identifier, localPoints: [localPoint], in: padView)
        return true
    }

    private func handleHandwritingTouchMoved(identifier: ObjectIdentifier, points: [CGPoint]) {
        if identifier == handwritingDownloadButtonTouchIdentifier {
            return
        }
        if var pending = pendingHandwritingToggleTouch, pending.identifier == identifier {
            guard let padView = handwritingPadView, !padView.isHidden else {
                pendingHandwritingToggleTouch = nil
                return
            }
            var movedBeyondSlop = false
            for pt in points {
                let local = convert(pt, to: padView)
                pending.bufferedLocalPoints.append(local)
                if !movedBeyondSlop {
                    let dist = hypot(local.x - pending.downLocalPoint.x, local.y - pending.downLocalPoint.y)
                    if dist > KeyTaoHandwritingTallPadSizing.toggleTouchSlop {
                        movedBeyondSlop = true
                    }
                }
            }
            if movedBeyondSlop {
                pendingHandwritingToggleTouch = nil
                _ = startHandwritingStroke(identifier: identifier, localPoints: pending.bufferedLocalPoints, in: padView)
            } else {
                pendingHandwritingToggleTouch = pending
            }
            return
        }
        guard identifier == handwritingTouchIdentifier,
              !handwritingTouchIgnored,
              let padView = handwritingPadView else {
            return
        }
        let areaW = Float(padView.bounds.width)
        let areaH = Float(padView.bounds.height)
        var localPoints: [CGPoint] = []
        var floatPoints: [(Float, Float)] = []
        localPoints.reserveCapacity(points.count)
        floatPoints.reserveCapacity(points.count)
        for pt in points {
            let local = convert(pt, to: padView)
            localPoints.append(local)
            floatPoints.append((Float(local.x), Float(local.y)))
        }
        padView.appendStrokePoints(localPoints)
        let pointerID = handwritingPointerID(for: identifier)
        delegate?.keyboardView(
            self,
            handwritingStrokeMove: pointerID,
            points: floatPoints,
            areaWidth: areaW,
            areaHeight: areaH
        )
    }

    private func handleHandwritingTouchEnded(identifier: ObjectIdentifier, point: CGPoint) {
        if identifier == handwritingDownloadButtonTouchIdentifier {
            handwritingDownloadButtonTouchIdentifier = nil
            if let padView = handwritingPadView,
               padView.containsDownloadButton(at: convert(point, to: padView)) {
                delegate?.keyboardViewDidTapHandwritingDownloadButton(self)
            }
            return
        }
        if let pending = pendingHandwritingToggleTouch, pending.identifier == identifier {
            pendingHandwritingToggleTouch = nil
            guard let padView = handwritingPadView, !padView.isHidden else { return }
            let localPoint = convert(point, to: padView)
            let dist = hypot(localPoint.x - pending.downLocalPoint.x, localPoint.y - pending.downLocalPoint.y)
            if dist > KeyTaoHandwritingTallPadSizing.toggleTouchSlop {
                var allPoints = pending.bufferedLocalPoints
                allPoints.append(localPoint)
                if startHandwritingStroke(identifier: identifier, localPoints: allPoints, in: padView) {
                    handleHandwritingTouchEnded(identifier: identifier, point: point)
                }
            } else if padView.isToggleButtonInteractive && !hasAnyActiveTouch {
                performSelectionFeedback()
                delegate?.keyboardViewDidTapHandwritingTallToggle(self)
            }
            return
        }
        guard identifier == handwritingTouchIdentifier else {
            return
        }
        let wasIgnored = handwritingTouchIgnored
        handwritingTouchIdentifier = nil
        handwritingTouchIgnored = false
        let pointerID = handwritingPointerIDs.removeValue(forKey: identifier) ?? 0
        if wasIgnored {
            let localPoint = handwritingPadView.map { convert(point, to: $0) } ?? .zero
            let areaW = Float(handwritingPadView?.bounds.width ?? 0)
            let areaH = Float(handwritingPadView?.bounds.height ?? 0)
            delegate?.keyboardView(
                self,
                handwritingStrokeUp: pointerID,
                x: Float(localPoint.x),
                y: Float(localPoint.y),
                areaWidth: areaW,
                areaHeight: areaH
            )
            return
        }
        guard let padView = handwritingPadView else {
            delegate?.keyboardView(self, handwritingStrokeCancel: pointerID)
            return
        }
        let localPoint = convert(point, to: padView)
        padView.endStroke(at: localPoint)
        delegate?.keyboardView(
            self,
            handwritingStrokeUp: pointerID,
            x: Float(localPoint.x),
            y: Float(localPoint.y),
            areaWidth: Float(padView.bounds.width),
            areaHeight: Float(padView.bounds.height)
        )
    }

    private func handleHandwritingTouchCancelled(identifier: ObjectIdentifier) {
        if identifier == handwritingDownloadButtonTouchIdentifier {
            handwritingDownloadButtonTouchIdentifier = nil
            return
        }
        if pendingHandwritingToggleTouch?.identifier == identifier {
            pendingHandwritingToggleTouch = nil
            return
        }
        guard identifier == handwritingTouchIdentifier else {
            return
        }
        let wasIgnored = handwritingTouchIgnored
        handwritingTouchIdentifier = nil
        handwritingTouchIgnored = false
        let pointerID = handwritingPointerIDs.removeValue(forKey: identifier) ?? 0
        if !wasIgnored {
            handwritingPadView?.discardActiveStroke()
        }
        delegate?.keyboardView(self, handwritingStrokeCancel: pointerID)
    }
}

private extension String {
    var isSymbolLayer: Bool {
        self == "symbols" || hasPrefix("symbols_")
    }
}

private extension KeyTaoKeyCommand {
    var isTextInputCommand: Bool {
        type == KeyTaoCommandType.input ||
            type == KeyTaoCommandType.rimeInput ||
            type == KeyTaoCommandType.directInput
    }
}

private extension KeyTaoKeySpec {
    var isTextInputKey: Bool {
        action?.isTextInputCommand ?? true
    }

    var isCandidatePagingKey: Bool {
        guard let type = action?.type else {
            return false
        }
        return type == KeyTaoCommandType.nextCandidatePage
            || type == KeyTaoCommandType.previousCandidatePage
    }
}

private extension KeyTaoKeyStackItem {
    var isTextInputItem: Bool {
        action?.isTextInputCommand ?? true
    }
}
