import Foundation
import UIKit
import CoreGraphics
import Darwin

@_silgen_name("kt_io_reset") func kt_io_reset()
@_silgen_name("kt_io_set_enabled") func kt_io_set_enabled(_ enabled: Bool)
@_silgen_name("kt_io_open_count") func kt_io_open_count() -> UInt64
@_silgen_name("kt_io_dup_opens") func kt_io_dup_opens() -> UInt64
@_silgen_name("kt_io_summary") func kt_io_summary() -> UnsafeMutablePointer<CChar>?

// MARK: - Minimal Embedded Fixtures (Zero External Dependencies)

func buildEmbeddedThemeJson() -> String {
    let baseUrl = Bundle.main.url(forResource: "default-theme-light", withExtension: "json")!
    let baseData = try! Data(contentsOf: baseUrl)
    var theme = try! JSONDecoder().decode(KeyTaoImeTheme.self, from: baseData)
    theme.mobile.keyboard.backgroundGradient = [
        KeyTaoThemeColor(red: 47, green: 23, blue: 32, alpha: 255),
        KeyTaoThemeColor(red: 27, green: 12, blue: 18, alpha: 255),
    ]
    theme.mobile.keyboard.backgroundGradientAngle = 170
    theme.mobile.keyboard.backgroundTexture = "grain"
    theme.mobile.keyboard.backgroundTextureColor = KeyTaoThemeColor(red: 255, green: 185, blue: 195, alpha: 20)
    theme.mobile.keyboard.key.shadowBlur = 5
    theme.mobile.keyboard.key.shadowOffsetY = 3
    theme.mobile.keyboard.key.highlightColor = KeyTaoThemeColor(red: 255, green: 255, blue: 255, alpha: 31)
    theme.mobile.keyboard.key.highlightOffsetY = -1
    let data = try! JSONEncoder().encode(theme)
    return String(data: data, encoding: .utf8)!
}

let embeddedKeyboardJson: String = {
    let qRow = ["q","w","e","r","t","y","u","i","o","p"].map { #"{"label":"\#($0)","value":"\#($0)"}"# }.joined(separator: ",")
    let aRow = ["a","s","d","f","g","h","j","k","l"].map { #"{"label":"\#($0)","value":"\#($0)"}"# }.joined(separator: ",")
    let zRow = [#"{"label":"⇧","style":"function","weight":1.5,"action":{"type":"shift"}}"#]
        + ["z","x","c","v","b","n","m"].map { #"{"label":"\#($0)","value":"\#($0)"}"# }
        + [#"{"label":"⌫","style":"function","weight":1.5,"action":{"type":"backspace"}}"#]
    let bRow = [
        #"{"label":"123","style":"function","weight":1.3,"action":{"type":"keyboardMode","value":"numbers"}}"#,
        #"{"label":"☺","style":"function","weight":1.1,"action":{"type":"keyboardMode","value":"symbols_emoji_face"}}"#,
        #"{"label":"空格","style":"space","weight":4.6,"action":{"type":"space"}}"#,
        #"{"label":"↵","style":"accent","weight":1.6,"action":{"type":"enter"}}"#,
    ].joined(separator: ",")

    let numRow = ["1","2","3","4","5","6","7","8","9","0"].map { #"{"label":"\#($0)","value":"\#($0)"}"# }.joined(separator: ",")
    let emojiTabs = [
        #"{"label":"表情","action":{"type":"keyboardMode","value":"symbols_emoji_face"}}"#,
        #"{"label":"手势","action":{"type":"keyboardMode","value":"symbols_emoji_hand"}}"#,
    ].joined(separator: ",")
    let emojis = ["😀","😃","😄","😁","😆","😅","🤣","😂","🙂","🙃","😉","😊","😇","🥰","😍","🤩",
                  "😘","😗","😚","😙","🥲","😋","😛","😜","🤪","😝","🤑","🤗","🤭","🤫","🤔","🤐",
                  "🤨","😐","😑","😶","😏","😒","🙄","😬","🤥","😌","😔","😪","🤤","😴","😷","🤒",
                  "🤕","🤢","🤮","🤧","🥵","🥶","🥴","😵","🤯","🤠","🥳","🥸","😎","🤓","🧐","😕",
                  "😟","🙁","😮","😯","😲","😳","🥺","😦","😧","😨","😰","😥","😢","😭","😱","😖"]
    var emojiBodyRows: [String] = []
    for rowStart in stride(from: 0, to: emojis.count, by: 8) {
        let slice = emojis[rowStart..<min(rowStart + 8, emojis.count)]
        let cells = slice.map { #"{"label":"\#($0)","value":"\#($0)","action":{"type":"directInput","value":"\#($0)"}}"# }.joined(separator: ",")
        emojiBodyRows.append("[\(cells)]")
    }
    let emojiFooter = #"[{"label":"ABC","action":{"type":"keyboardMode","value":"letters"}}]"#
    let allEmojiRows = ["[\(emojiTabs)]"] + emojiBodyRows + [emojiFooter]
    let emojiLayer = "[\(allEmojiRows.joined(separator: ","))]"

    let symTabs = #"[{"label":"常用","action":{"type":"keyboardMode","value":"symbols"}},{"label":"数学","action":{"type":"keyboardMode","value":"symbols_math"}}]"#
    let syms = ["，","。","？","！","：","；","（","）","【","】","《","》","—","…","、","·",
                "+","-","×","÷","=","≠","<",">","≤","≥","%","‰","°","℃","¥","$"]
    var symBodyRows: [String] = []
    for rowStart in stride(from: 0, to: syms.count, by: 8) {
        let slice = syms[rowStart..<min(rowStart + 8, syms.count)]
        let cells = slice.map { #"{"label":"\#($0)","value":"\#($0)","action":{"type":"directInput","value":"\#($0)"}}"# }.joined(separator: ",")
        symBodyRows.append("[\(cells)]")
    }
    let allSymRows = [symTabs] + symBodyRows + [emojiFooter]
    let symLayer = "[\(allSymRows.joined(separator: ","))]"

    return """
    {
      "version": 1,
      "meta": { "id": "keytao.qwerty26", "name": "QWERTY 26" },
      "preferences": {
        "keyPreviewEnabled": true,
        "keyHintVisible": true,
        "clipboardHistoryEnabled": true,
        "clipboardSuggestionEnabled": true
      },
      "rows": [
        [\(qRow)],
        [\(aRow)],
        [\(zRow.joined(separator: ","))],
        [\(bRow)]
      ],
      "numberRows": [
        [\(numRow)],
        [\(numRow)],
        [\(numRow)],
        [\(bRow)]
      ],
      "symbolRows": \(symLayer),
      "layers": {
        "symbols_emoji_face": \(emojiLayer),
        "symbols_emoji_hand": \(emojiLayer),
        "symbols": \(symLayer)
      }
    }
    """
}()

// MARK: - Stub FFI Runtime

final class BudgetStubRuntime {
    static let shared = BudgetStubRuntime()
    var themeJson: String = ""
    var resolveThemeCalls = 0
    var resolveKeyboardCalls = 0
    var currentState = KeyTaoImeState.empty
    var onProcessKey: ((UInt32) -> KeyTaoImeState?)?

    func resetCounters() {
        resolveThemeCalls = 0
        resolveKeyboardCalls = 0
    }

    func encode(_ state: KeyTaoImeState) -> UnsafeMutablePointer<CChar>? {
        guard let data = try? JSONEncoder().encode(state),
              let str = String(data: data, encoding: .utf8) else { return nil }
        return strdup(str)
    }
}

@_cdecl("keytao_resolve_theme_json_with_system_scheme")
func budget_resolve_theme(_: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    BudgetStubRuntime.shared.resolveThemeCalls += 1
    let json = BudgetStubRuntime.shared.themeJson
    return json.isEmpty ? nil : strdup(json)
}

@_cdecl("keytao_resolve_keyboard_json")
func budget_resolve_keyboard(_: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    BudgetStubRuntime.shared.resolveKeyboardCalls += 1
    return strdup(embeddedKeyboardJson)
}

@_cdecl("keytao_free_string") func budget_free_string(_ p: UnsafeMutablePointer<CChar>?) { free(p) }
@_cdecl("keytao_utf16_offset_from_chars") func budget_utf16(_: UnsafePointer<CChar>?, _ n: Int) -> Int { n }
@_cdecl("keytao_init") func budget_init(_: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?) -> Bool { true }
@_cdecl("keytao_create_session") func budget_create_session() -> UnsafeMutableRawPointer? { UnsafeMutableRawPointer(bitPattern: 0x1001) }
@_cdecl("keytao_engine_capabilities") func budget_engine_caps() -> UInt32 { 0xFFFF }
@_cdecl("keytao_session_capabilities") func budget_session_caps(_: UnsafeMutableRawPointer?) -> UInt32 { 0xFFFF }
@_cdecl("keytao_text_to_keysym") func budget_text_to_keysym(_ text: UnsafePointer<CChar>?) -> UInt32 {
    guard let text, let s = String(validatingUTF8: text), s.count == 1,
          let scalar = s.unicodeScalars.first, scalar.isASCII else { return 0 }
    return scalar.value
}
@_cdecl("keytao_schema_availability_json") func budget_schema_avail(_: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    strdup(#"{"installed":true,"deployed":true,"deploying":false}"#)
}
@_cdecl("keytao_isolated_schema_state_at") func budget_iso_state(_: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?) -> Int32 { 2 }
@_cdecl("keytao_engine_enabled_at") func budget_enabled_at(_: UnsafePointer<CChar>?) -> Bool { true }
@_cdecl("keytao_session_state_json") func budget_state(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    BudgetStubRuntime.shared.encode(BudgetStubRuntime.shared.currentState)
}
@_cdecl("keytao_session_process_key_json") func budget_process_key(_: UnsafeMutableRawPointer?, _ key: UInt32, _: UInt32) -> UnsafeMutablePointer<CChar>? {
    let rt = BudgetStubRuntime.shared
    if let custom = rt.onProcessKey?(key) {
        rt.currentState = custom.withoutTransientCommit()
        return rt.encode(custom)
    }
    var s = rt.currentState.withoutTransientCommit()
    s.accepted = true
    return rt.encode(s)
}
@_cdecl("keytao_session_clear_composition_json") func budget_clear_comp(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    BudgetStubRuntime.shared.currentState = .empty
    return BudgetStubRuntime.shared.encode(.empty)
}
@_cdecl("keytao_session_reset_json") func budget_reset(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    budget_clear_comp(nil)
}
@_cdecl("keytao_session_set_ascii_mode_json") func budget_set_ascii(_: UnsafeMutableRawPointer?, _ ascii: Bool) -> UnsafeMutablePointer<CChar>? {
    BudgetStubRuntime.shared.currentState.asciiMode = ascii
    return BudgetStubRuntime.shared.encode(BudgetStubRuntime.shared.currentState)
}
@_cdecl("keytao_session_set_input_policy_json") func budget_set_policy(_: UnsafeMutableRawPointer?, _: Bool, _: Bool) -> UnsafeMutablePointer<CChar>? {
    BudgetStubRuntime.shared.encode(BudgetStubRuntime.shared.currentState)
}
@_cdecl("keytao_session_raw_input") func budget_raw_input(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    strdup(BudgetStubRuntime.shared.currentState.preedit)
}
@_cdecl("keytao_set_prediction_callback") func budget_pred_cb(_: (@convention(c) (UnsafeMutableRawPointer?) -> Void)?, _: UnsafeMutableRawPointer?) {}

// MARK: - Helpers

let screenWidth: CGFloat = 440.0
let screenScale: CGFloat = 3.0
var failures = 0
var checks = 0

func expect(_ cond: Bool, _ msg: String) {
    checks += 1
    if !cond {
        fputs("FAIL: \(msg)\n", stderr)
        failures += 1
    }
}

final class MockProxy: NSObject, UITextDocumentProxy {
    var mockDocId = UUID()
    var documentContextBeforeInput: String? = ""
    var documentContextAfterInput: String? = nil
    var selectedText: String? = nil
    var documentInputMode: UITextInputMode? = nil
    var documentIdentifier: UUID { mockDocId }
    var hasText: Bool { false }
    func adjustTextPosition(byCharacterOffset offset: Int) {}
    func setMarkedText(_ markedText: String, selectedRange: NSRange) {}
    func unmarkText() {}
    func insertText(_ text: String) {}
    func deleteBackward() {}
}

final class BudgetController: KeyTaoKeyboardViewController {
    let proxy = MockProxy()
    override init(nibName nibNameOrNil: String?, bundle nibBundleOrNil: Bundle?) {
        super.init(nibName: nibNameOrNil, bundle: nibBundleOrNil)
        forcePortraitForTesting = true
    }
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        forcePortraitForTesting = true
    }
    override var textDocumentProxy: UITextDocumentProxy { proxy }
    override var hasFullAccess: Bool { true }
    override var needsInputModeSwitchKey: Bool { true }
    override var traitCollection: UITraitCollection {
        UITraitCollection(traitsFrom: [
            super.traitCollection,
            UITraitCollection(userInterfaceIdiom: .phone),
            UITraitCollection(horizontalSizeClass: .compact),
            UITraitCollection(verticalSizeClass: .regular),
            UITraitCollection(displayScale: screenScale),
        ])
    }
}

final class BudgetBrowseDelegate: KeyTaoIOSKeyboardViewDelegate {
    func keyboardViewWillEnterDirectInputPage(_ view: KeyTaoIOSKeyboardView) -> Bool { true }
    func keyboardViewWillBeginChord(_ view: KeyTaoIOSKeyboardView) -> Bool { false }
    func keyboardView(_ view: KeyTaoIOSKeyboardView, didTrigger command: KeyTaoKeyCommand) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, didTriggerChordKey event: KeyTaoChordKeyEvent) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, didSelectCandidate index: Int, global: Bool) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, candidateIsUserPhrase index: Int) -> Bool { false }
    func candidateWordRequest(globalIndex: Int, word: String, schema: String) -> KeyTaoCandidateWordRequest? { nil }
    func performCandidateWordAction(globalIndex: Int, request: KeyTaoCandidateWordRequest, action: String) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, deleteCandidate index: Int) -> Bool { false }
    func keyboardView(_ view: KeyTaoIOSKeyboardView, requestExpandedCandidates completion: @escaping ([KeyTaoCandidate]) -> Void) { completion([]) }
    func keyboardView(_ view: KeyTaoIOSKeyboardView, requestClipboardHistory completion: @escaping ([ClipboardEntry]) -> Void) { completion([]) }
    func keyboardView(_ view: KeyTaoIOSKeyboardView, deleteClipboardEntry key: String, media: Bool) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, toggleClipboardPin key: String) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, commitEmojiSearchResult text: String) {}
    func keyboardViewEmojiSearchModeDidChange(_ view: KeyTaoIOSKeyboardView) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, searchLanguageDidChange english: Bool, dropComposition: Bool) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, searchDidEnd restoreEnglish: Bool) {}
    func keyboardViewClearClipboardHistory(_ view: KeyTaoIOSKeyboardView) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, commitClipboardMedia key: String) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, previewSetting key: String, value: String) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, persistSetting key: String, value: String) {}
    func keyboardViewCanUndo(_ view: KeyTaoIOSKeyboardView) -> Bool { false }
    func keyboardViewCanRedo(_ view: KeyTaoIOSKeyboardView) -> Bool { false }
    func keyboardViewNeedsFullAccessForHaptics(_ view: KeyTaoIOSKeyboardView) {}
    func keyboardViewDidDismissClipboardSuggestion(_ view: KeyTaoIOSKeyboardView) {}
}

final class TestBacking {
    let context: CGContext
    init(size: CGSize) {
        UIGraphicsBeginImageContextWithOptions(size, false, screenScale)
        let ctx = UIGraphicsGetCurrentContext()!
        UIGraphicsEndImageContext()
        self.context = ctx
    }
    func draw(_ view: UIView, rect: CGRect) {
        let clamped = rect.intersection(view.bounds)
        guard !clamped.isNull, !clamped.isEmpty else { return }
        autoreleasepool {
            context.saveGState()
            context.clip(to: clamped)
            context.clear(clamped)
            UIGraphicsPushContext(context)
            view.draw(clamped)
            UIGraphicsPopContext()
            context.restoreGState()
        }
    }
}

func flushPaintedArea(kbView: KeyTaoIOSKeyboardView, kbStore: TestBacking, overlayStore: TestBacking) -> CGFloat {
    var area: CGFloat = 0
    if kbView.keyboardFullRedrawCountForTesting > 0 {
        let r = kbView.bounds
        kbStore.draw(kbView, rect: r)
        area += r.width * r.height
    } else if !kbView.keyboardInvalidatedRectsForTesting.isEmpty {
        var u = CGRect.null
        for r in kbView.keyboardInvalidatedRectsForTesting {
            let c = r.intersection(kbView.bounds)
            if !c.isNull, !c.isEmpty { u = u.isNull ? c : u.union(c) }
        }
        if !u.isNull, !u.isEmpty {
            kbStore.draw(kbView, rect: u)
            area += u.width * u.height
        }
    }
    let ov = kbView.feedbackOverlayViewForTesting
    if !ov.isHidden {
        if kbView.overlayFullRedrawCountForTesting > 0 {
            let r = ov.bounds
            overlayStore.draw(ov, rect: r)
            area += r.width * r.height
        } else if !kbView.overlayInvalidatedRectsForTesting.isEmpty {
            var u = CGRect.null
            for r in kbView.overlayInvalidatedRectsForTesting {
                let c = r.intersection(ov.bounds)
                if !c.isNull, !c.isEmpty { u = u.isNull ? c : u.union(c) }
            }
            if !u.isNull, !u.isEmpty {
                overlayStore.draw(ov, rect: u)
                area += u.width * u.height
            }
        }
    }
    return area
}

func makeState(preedit: String) -> KeyTaoImeState {
    let cands = (0..<8).map { KeyTaoCandidate(text: "词\($0 + 1)", comment: preedit, index: $0) }
    let panel = cands.enumerated().map { idx, c in
        KeyTaoPanelCandidate(index: idx, label: "\(idx + 1)", text: c.text, comment: c.comment ?? "", selected: idx == 0)
    }
    return KeyTaoImeState(
        preedit: preedit, cursor: preedit.count, selStart: 0, selEnd: 0,
        candidates: cands, highlightedCandidateIndex: 0, pageSize: 8, page: 0,
        isLastPage: false, committed: "", selectKeys: "123456789", asciiMode: false,
        schemaId: "keytao", schemaName: "键道6", accepted: true,
        candidatePanel: KeyTaoPanelModel(
            preedit: preedit, candidates: panel,
            navigation: KeyTaoPanelNavigation(canGoPrevious: false, canGoNext: true)
        )
    )
}

// MARK: - Prepare User Data Directory

let userDir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["KEYTAO_IOS_USER_DATA_DIR"] ?? NSTemporaryDirectory())
try? FileManager.default.createDirectory(at: userDir.appendingPathComponent("build"), withIntermediateDirectories: true)
try? FileManager.default.createDirectory(at: userDir.appendingPathComponent("clipboard"), withIntermediateDirectories: true)
try? "schema_list:\n  - schema: keytao\n".write(to: userDir.appendingPathComponent("default.yaml"), atomically: true, encoding: .utf8)
try? "{\"schemas\":[\"keytao\"]}".write(to: userDir.appendingPathComponent("build/.keytao-deployed"), atomically: true, encoding: .utf8)
try? #"{"haptics":{"enabled":true},"clipboardHistoryEnabled":true,"clipboardSuggestionEnabled":true}"#.write(to: userDir.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
try? "version: 3\n".write(to: userDir.appendingPathComponent("theme.yaml"), atomically: true, encoding: .utf8)
try? "version: 1\n".write(to: userDir.appendingPathComponent("keyboard.yaml"), atomically: true, encoding: .utf8)
// Old history.json (>30s old mtime) should NOT be read on cold open
let histUrl = userDir.appendingPathComponent("clipboard/history.json")
try? #"[{"key":"old","text":"旧剪贴板","pinned":false,"timestamp":1700000000}]"#.write(to: histUrl, atomically: true, encoding: .utf8)
try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: histUrl.path)

// MARK: - 1. First Opening Budgets

BudgetStubRuntime.shared.themeJson = buildEmbeddedThemeJson()
KeyTaoDecodeCounters.reset()
BudgetStubRuntime.shared.resetCounters()
kt_io_reset()
kt_io_set_enabled(true)

let vc = BudgetController()
vc.loadViewIfNeeded()
let kbView = vc.keyboardViewForTesting()!
let targetH = kbView.currentConfig().candidateBarHeightDp + kbView.currentConfig().effectiveKeyboardHeightDp
vc.view.frame = CGRect(x: 0, y: 0, width: screenWidth, height: targetH)
vc.view.layoutIfNeeded()
vc.viewWillAppear(false)
vc.view.layoutIfNeeded()
vc.viewDidAppear(false)
let kbStore = TestBacking(size: kbView.bounds.size)
let ovStore = TestBacking(size: kbView.bounds.size)
kbStore.draw(kbView, rect: kbView.bounds)
kt_io_set_enabled(false)

let openIoPtr = kt_io_summary()
let openIoSummary = openIoPtr.map { String(cString: $0) } ?? ""
if let openIoPtr { free(openIoPtr) }

expect(KeyTaoDecodeCounters.keyboardHeaderDecodes <= 1, "1st open keyboard header decodes <= 1 (got \(KeyTaoDecodeCounters.keyboardHeaderDecodes))")
expect(KeyTaoDecodeCounters.lazyLayerDecodes == 0, "1st open unopened lazy layers decoded == 0 (got \(KeyTaoDecodeCounters.lazyLayerDecodes))")
expect(KeyTaoDecodeCounters.themeDecodes <= 1, "1st open theme decodes <= 1 (got \(KeyTaoDecodeCounters.themeDecodes))")
expect(BudgetStubRuntime.shared.resolveThemeCalls <= 1, "1st open theme FFI calls <= 1 (got \(BudgetStubRuntime.shared.resolveThemeCalls))")
expect(BudgetStubRuntime.shared.resolveKeyboardCalls <= 1, "1st open keyboard FFI calls <= 1 (got \(BudgetStubRuntime.shared.resolveKeyboardCalls))")
expect(!openIoSummary.contains("history.json"), "1st open must not synchronously read stale history.json (summary=\(openIoSummary))")

RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

// MARK: - 2. Second Opening (Fresh VC in Same Process) Budgets
// No process cache: a fresh VC resolves theme and keyboard cleanly through the core
// (1 header decode, 0 unopened lazy layers decoded) so App edits are never stale.

KeyTaoDecodeCounters.reset()
BudgetStubRuntime.shared.resetCounters()
kt_io_reset()
kt_io_set_enabled(true)
do {
    let vc2 = BudgetController()
    vc2.loadViewIfNeeded()
    let kv2 = vc2.keyboardViewForTesting()!
    vc2.view.frame = CGRect(x: 0, y: 0, width: screenWidth, height: targetH)
    vc2.view.layoutIfNeeded()
    vc2.viewWillAppear(false)
    vc2.view.layoutIfNeeded()
    vc2.viewDidAppear(false)
    TestBacking(size: kv2.bounds.size).draw(kv2, rect: kv2.bounds)
    vc2.viewWillDisappear(false)
    vc2.viewDidDisappear(false)
}
kt_io_set_enabled(false)

expect(BudgetStubRuntime.shared.resolveThemeCalls == 1, "2nd open (fresh VC) theme FFI calls == 1 (got \(BudgetStubRuntime.shared.resolveThemeCalls))")
expect(BudgetStubRuntime.shared.resolveKeyboardCalls == 1, "2nd open (fresh VC) keyboard FFI calls == 1 (got \(BudgetStubRuntime.shared.resolveKeyboardCalls))")
expect(KeyTaoDecodeCounters.keyboardHeaderDecodes == 1, "2nd open (fresh VC) keyboard header decodes == 1 (got \(KeyTaoDecodeCounters.keyboardHeaderDecodes))")
expect(KeyTaoDecodeCounters.lazyLayerDecodes == 0, "2nd open (fresh VC) unopened lazy layers decoded == 0 (got \(KeyTaoDecodeCounters.lazyLayerDecodes))")
expect(KeyTaoDecodeCounters.themeDecodes == 1, "2nd open (fresh VC) theme decodes == 1 (got \(KeyTaoDecodeCounters.themeDecodes))")

// MARK: - 3. Per-Key Budgets (Touch Down & Touch Up -> Candidates)

var preedit = ""
BudgetStubRuntime.shared.onProcessKey = { key in
    let ch = String(UnicodeScalar(key) ?? "a")
    preedit.append(ch)
    if preedit.count > 4 { preedit = ch }
    return makeState(preedit: preedit)
}

let row2Y = kbView.currentConfig().candidateBarHeightDp + (kbView.bounds.height - kbView.currentConfig().candidateBarHeightDp) * 0.39
let pts = [0.15, 0.25, 0.45, 0.65].map { CGPoint(x: screenWidth * $0, y: row2Y) }
// Warm up 2 keys
for i in 0..<2 {
    let tok = NSObject()
    kbView.touchDownForTesting(id: ObjectIdentifier(tok), at: pts[i], timestamp: Double(i) * 0.2)
    kbView.touchUpForTesting(id: ObjectIdentifier(tok), at: pts[i], timestamp: Double(i) * 0.2 + 0.04)
}

let fullArea = kbView.bounds.width * kbView.bounds.height
var maxDownArea: CGFloat = 0
var maxUpArea: CGFloat = 0
var totalDownFullRedraws = 0
var totalUpFullRedraws = 0
var totalDownRebuilds = 0
var totalUpRebuilds = 0
var totalDownCandMeasures = 0

KeyTaoDecodeCounters.reset()
kt_io_reset()
kt_io_set_enabled(true)

for i in 0..<10 {
    let pt = pts[i % pts.count]
    let tok = NSObject()
    let id = ObjectIdentifier(tok)
    let ts = 10.0 + Double(i) * 0.2

    kbView.recordInvalidationsForTesting = false
    kbView.recordInvalidationsForTesting = true
    kbView.resetPerfCountersForTesting()
    kbView.touchDownForTesting(id: id, at: pt, timestamp: ts)
    kbView.layoutIfNeeded()
    let aDown = flushPaintedArea(kbView: kbView, kbStore: kbStore, overlayStore: ovStore)
    maxDownArea = max(maxDownArea, aDown)
    totalDownFullRedraws += kbView.keyboardFullRedrawCountForTesting
    totalDownRebuilds += kbView.keyboardLayoutRebuildCountForTesting
    totalDownCandMeasures += kbView.candidateMeasureCountForTesting

    kbView.recordInvalidationsForTesting = false
    kbView.recordInvalidationsForTesting = true
    kbView.resetPerfCountersForTesting()
    kbView.touchUpForTesting(id: id, at: pt, timestamp: ts + 0.04)
    kbView.layoutIfNeeded()
    let aUp = flushPaintedArea(kbView: kbView, kbStore: kbStore, overlayStore: ovStore)
    maxUpArea = max(maxUpArea, aUp)
    totalUpFullRedraws += kbView.keyboardFullRedrawCountForTesting
    totalUpRebuilds += kbView.keyboardLayoutRebuildCountForTesting
}
kt_io_set_enabled(false)

expect(kt_io_open_count() == 0, "Per-key file opens == 0 (got \(kt_io_open_count()))")
expect(KeyTaoDecodeCounters.keyboardHeaderDecodes == 0 && KeyTaoDecodeCounters.lazyLayerDecodes == 0 && KeyTaoDecodeCounters.themeDecodes == 0,
       "Per-key config/theme/layer decodes == 0")
expect(totalDownFullRedraws == 0, "Touch down full redraws == 0 (got \(totalDownFullRedraws))")
expect(totalDownRebuilds == 0, "Touch down layout rebuilds == 0 (got \(totalDownRebuilds))")
expect(totalDownCandMeasures == 0, "Touch down candidate measures == 0 (got \(totalDownCandMeasures))")
expect(maxDownArea < fullArea * 0.35, "Touch down painted area < 35% of full view (got \(Int(maxDownArea))/\(Int(fullArea)))")
expect(totalUpFullRedraws == 0, "Touch up candidate change full redraws == 0 (got \(totalUpFullRedraws))")
expect(totalUpRebuilds == 0, "Touch up candidate change layout rebuilds == 0 (got \(totalUpRebuilds))")
expect(maxUpArea < fullArea * 0.65, "Touch up candidate change painted area < 65% of full view (got \(Int(maxUpArea))/\(Int(fullArea)))")

BudgetStubRuntime.shared.onProcessKey = nil
vc.setCurrentStateForTesting(.empty)

// MARK: - 4. Lazy Layer Decode & Zero-Rebuild Browse Scroll Budget

let browseDelegate = BudgetBrowseDelegate()
kbView.delegate = browseDelegate
let lazyBeforeEmoji = KeyTaoDecodeCounters.lazyLayerDecodes
kbView.dispatchKeyCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: "symbols_emoji_face"))
kbView.layoutIfNeeded()
kbStore.draw(kbView, rect: kbView.bounds)
let lazyAfterEmoji = KeyTaoDecodeCounters.lazyLayerDecodes
// Opening emoji decodes emoji layer (and may check symbolRows header once for segment visibility), never unopened layers like numbers/emoji_hand
expect(lazyAfterEmoji - lazyBeforeEmoji <= 2, "Opening emoji decodes <= 2 lazy layers (got \(lazyAfterEmoji - lazyBeforeEmoji))")

let scrollTok = NSObject()
let scrollId = ObjectIdentifier(scrollTok)
let startY = kbView.bounds.height * 0.65
kbView.touchDownForTesting(id: scrollId, at: CGPoint(x: screenWidth * 0.5, y: startY), timestamp: 30.0)
kbView.touchMoveForTesting(id: scrollId, at: CGPoint(x: screenWidth * 0.5, y: startY - 24))
kbView.recordInvalidationsForTesting = false
kbView.recordInvalidationsForTesting = true
kbView.resetPerfCountersForTesting()
kbView.touchMoveForTesting(id: scrollId, at: CGPoint(x: screenWidth * 0.5, y: startY - 40))
kbView.layoutIfNeeded()
let scrollArea = flushPaintedArea(kbView: kbView, kbStore: kbStore, overlayStore: ovStore)
expect(kbView.keyboardFullRedrawCountForTesting == 0, "Emoji vertical scroll full redraws == 0 (got \(kbView.keyboardFullRedrawCountForTesting))")
expect(kbView.keyboardLayoutRebuildCountForTesting == 0, "Emoji vertical scroll layout rebuilds == 0 (got \(kbView.keyboardLayoutRebuildCountForTesting))")
expect(scrollArea < fullArea * 0.85, "Emoji scroll painted area < 85% of full view (got \(Int(scrollArea))/\(Int(fullArea)))")
kbView.touchUpForTesting(id: scrollId, at: CGPoint(x: screenWidth * 0.5, y: startY - 40), timestamp: 30.1)

// MARK: - 5. Memory Warning Cache Reclamation Budget

// Return to letters before firing memory warning so emoji is an inactive cached layer.
kbView.dispatchKeyCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: "letters"))
kbView.layoutIfNeeded()
let cachedBeforeWarn = kbView.cachedDrawObjectCountForTesting
expect(cachedBeforeWarn > 0, "Warm draw caches populated before memory warning (got \(cachedBeforeWarn))")
kbView.delegate = vc
vc.didReceiveMemoryWarning()
let cachedAfterWarn = kbView.cachedDrawObjectCountForTesting
expect(cachedAfterWarn == 0, "didReceiveMemoryWarning clears all draw caches (got \(cachedAfterWarn))")

// Re-accessing emoji after warning must lazily re-decode (proving inactive lazy layer storage was freed)
let lazyBeforeReopen = KeyTaoDecodeCounters.lazyLayerDecodes
kbView.delegate = browseDelegate
kbView.dispatchKeyCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: "symbols_emoji_face"))
let lazyAfterReopen = KeyTaoDecodeCounters.lazyLayerDecodes
expect(lazyAfterReopen > lazyBeforeReopen, "didReceiveMemoryWarning released decoded lazy layers (re-decode delta=\(lazyAfterReopen - lazyBeforeReopen))")
kbView.dispatchKeyCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: "letters"))
kbView.delegate = vc

// MARK: - 6. Idle (Nothing Happens) Budget

RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
kbView.recordInvalidationsForTesting = false
kbView.recordInvalidationsForTesting = true
kbView.resetPerfCountersForTesting()
kt_io_reset()
kt_io_set_enabled(true)
RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.4))
kt_io_set_enabled(false)

expect(kbView.keyboardFullRedrawCountForTesting == 0, "Idle full redraws == 0 (got \(kbView.keyboardFullRedrawCountForTesting))")
expect(kbView.keyboardInvalidatedRectsForTesting.isEmpty, "Idle partial redraws == 0 (got \(kbView.keyboardInvalidatedRectsForTesting.count))")
expect(kbView.overlayFullRedrawCountForTesting == 0 && kbView.overlayInvalidatedRectsForTesting.isEmpty, "Idle overlay redraws == 0")
expect(kbView.keyboardLayoutRebuildCountForTesting == 0, "Idle layout rebuilds == 0 (got \(kbView.keyboardLayoutRebuildCountForTesting))")
expect(kt_io_open_count() == 0, "Idle file opens == 0 (got \(kt_io_open_count()))")
expect(!kbView.voiceBarWaveView.isAnimating, "Idle voiceWaveAnimating == false")

vc.viewWillDisappear(false)
vc.viewDidDisappear(false)
expect(kbView.cachedDrawObjectCountForTesting == 0, "viewWillDisappear clears transient draw caches (got \(kbView.cachedDrawObjectCountForTesting))")

if failures > 0 {
    fputs("PerfBudgetTests FAILED: \(failures) of \(checks) checks failed\n", stderr)
    exit(1)
}
print("PerfBudgetTests PASSED: \(checks) checks passed")
