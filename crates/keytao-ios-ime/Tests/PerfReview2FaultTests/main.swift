import CoreGraphics
import Foundation
import UIKit

// MARK: - Stub FFI Runtime

final class Review2FaultStubRuntime {
    static let shared = Review2FaultStubRuntime()

    var resolveThemeHandler: ((String?, String?) -> String?)?
    var resolveKeyboardHandler: ((String?) -> String?)?
    var resolveThemeCalls = 0
    var resolveKeyboardCalls = 0
    var currentState = KeyTaoImeState.empty

    func encode(_ state: KeyTaoImeState) -> UnsafeMutablePointer<CChar>? {
        guard let data = try? JSONEncoder().encode(state),
              let str = String(data: data, encoding: .utf8) else { return nil }
        return strdup(str)
    }
}

@_cdecl("keytao_resolve_theme_json_with_system_scheme")
func r2f_resolve_theme(_: UnsafePointer<CChar>?, _ userPath: UnsafePointer<CChar>?, _ scheme: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    Review2FaultStubRuntime.shared.resolveThemeCalls += 1
    let p = userPath.map { String(cString: $0) }
    let s = scheme.map { String(cString: $0) }
    guard let json = Review2FaultStubRuntime.shared.resolveThemeHandler?(p, s) else { return nil }
    return strdup(json)
}

@_cdecl("keytao_resolve_keyboard_json")
func r2f_resolve_keyboard(_: UnsafePointer<CChar>?, _ userPath: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    Review2FaultStubRuntime.shared.resolveKeyboardCalls += 1
    let p = userPath.map { String(cString: $0) }
    guard let json = Review2FaultStubRuntime.shared.resolveKeyboardHandler?(p) else { return nil }
    return strdup(json)
}

@_cdecl("keytao_free_string") func r2f_free_string(_ p: UnsafeMutablePointer<CChar>?) { free(p) }
@_cdecl("keytao_utf16_offset_from_chars") func r2f_utf16(_: UnsafePointer<CChar>?, _ n: Int) -> Int { n }
@_cdecl("keytao_init") func r2f_init(_: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?) -> Bool { true }
@_cdecl("keytao_create_session") func r2f_create_session() -> UnsafeMutableRawPointer? { UnsafeMutableRawPointer(bitPattern: 0x4004) }
@_cdecl("keytao_engine_capabilities") func r2f_engine_caps() -> UInt32 { 0xFFFF }
@_cdecl("keytao_session_capabilities") func r2f_session_caps(_: UnsafeMutableRawPointer?) -> UInt32 { 0xFFFF }
@_cdecl("keytao_text_to_keysym") func r2f_text_to_keysym(_ text: UnsafePointer<CChar>?) -> UInt32 {
    guard let text, let s = String(validatingUTF8: text), s.count == 1,
          let scalar = s.unicodeScalars.first, scalar.isASCII else { return 0 }
    return scalar.value
}
@_cdecl("keytao_schema_availability_json") func r2f_schema_avail(_: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    strdup(#"{"installed":true,"deployed":true,"deploying":false}"#)
}
@_cdecl("keytao_isolated_schema_state_at") func r2f_iso_state(_: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?) -> Int32 { 2 }
@_cdecl("keytao_engine_enabled_at") func r2f_enabled_at(_: UnsafePointer<CChar>?) -> Bool { true }
@_cdecl("keytao_session_state_json") func r2f_state(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    Review2FaultStubRuntime.shared.encode(Review2FaultStubRuntime.shared.currentState)
}
@_cdecl("keytao_session_process_key_json") func r2f_process_key(_: UnsafeMutableRawPointer?, _: UInt32, _: UInt32) -> UnsafeMutablePointer<CChar>? {
    Review2FaultStubRuntime.shared.encode(Review2FaultStubRuntime.shared.currentState)
}
@_cdecl("keytao_session_select_candidate_json") func r2f_select_cand(_: UnsafeMutableRawPointer?, _: UInt32) -> UnsafeMutablePointer<CChar>? {
    Review2FaultStubRuntime.shared.encode(Review2FaultStubRuntime.shared.currentState)
}
@_cdecl("keytao_session_clear_composition_json") func r2f_clear_comp(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    Review2FaultStubRuntime.shared.currentState = .empty
    return Review2FaultStubRuntime.shared.encode(.empty)
}
@_cdecl("keytao_session_reset_json") func r2f_reset(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? { r2f_clear_comp(nil) }
@_cdecl("keytao_session_set_ascii_mode_json") func r2f_set_ascii(_: UnsafeMutableRawPointer?, _ ascii: Bool) -> UnsafeMutablePointer<CChar>? {
    Review2FaultStubRuntime.shared.currentState.asciiMode = ascii
    return Review2FaultStubRuntime.shared.encode(Review2FaultStubRuntime.shared.currentState)
}
@_cdecl("keytao_session_set_input_policy_json") func r2f_set_policy(_: UnsafeMutableRawPointer?, _: Bool, _: Bool) -> UnsafeMutablePointer<CChar>? {
    Review2FaultStubRuntime.shared.encode(Review2FaultStubRuntime.shared.currentState)
}
@_cdecl("keytao_session_raw_input") func r2f_raw_input(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    strdup(Review2FaultStubRuntime.shared.currentState.preedit)
}
@_cdecl("keytao_session_candidates_json") func r2f_candidates(_: UnsafeMutableRawPointer?, _: UInt32) -> UnsafeMutablePointer<CChar>? { strdup("[]") }
@_cdecl("keytao_set_prediction_callback") func r2f_pred_cb(_: (@convention(c) (UnsafeMutableRawPointer?) -> Void)?, _: UnsafeMutableRawPointer?) {}

// MARK: - Helpers

let scale3x: CGFloat = 3.0
var totalChecks = 0
var totalFailures = 0

func expect(_ cond: Bool, _ label: String) {
    totalChecks += 1
    if !cond {
        totalFailures += 1
        print("FAIL: \(label)")
    } else {
        print("PASS: \(label)")
    }
}

final class PixelBackingStore {
    let size: CGSize
    let scale: CGFloat
    let widthPx: Int
    let heightPx: Int
    let context: CGContext

    init(size: CGSize, scale: CGFloat = scale3x) {
        self.size = size
        self.scale = scale
        UIGraphicsBeginImageContextWithOptions(size, false, scale)
        let ctx = UIGraphicsGetCurrentContext()!
        UIGraphicsEndImageContext()
        self.context = ctx
        self.widthPx = ctx.width
        self.heightPx = ctx.height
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

    func renderFull(_ view: UIView) {
        autoreleasepool {
            context.saveGState()
            context.clear(CGRect(origin: .zero, size: size))
            UIGraphicsPushContext(context)
            view.draw(view.bounds)
            UIGraphicsPopContext()
            context.restoreGState()
        }
    }

    func rgbaBytes() -> Data {
        guard let ptr = context.data else { return Data() }
        return Data(bytes: ptr, count: context.bytesPerRow * heightPx)
    }
}

func compareRGBA(_ a: Data, _ b: Data, widthPx: Int) -> (diffPixels: Int, maxChannelDelta: Int, worstInfo: String) {
    let count = min(a.count, b.count) / 4
    var diffs = 0
    var maxDelta = 0
    var worstP = -1
    var wa: (UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 0)
    var wb: (UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 0)
    a.withUnsafeBytes { ab in
        b.withUnsafeBytes { bb in
            let ap = ab.bindMemory(to: UInt8.self)
            let bp = bb.bindMemory(to: UInt8.self)
            for p in 0..<count {
                let i = p * 4
                let d = max(
                    max(abs(Int(ap[i]) - Int(bp[i])), abs(Int(ap[i + 1]) - Int(bp[i + 1]))),
                    max(abs(Int(ap[i + 2]) - Int(bp[i + 2])), abs(Int(ap[i + 3]) - Int(bp[i + 3])))
                )
                if d > 0 {
                    diffs += 1
                    if d > maxDelta {
                        maxDelta = d
                        worstP = p
                        wa = (ap[i], ap[i + 1], ap[i + 2], ap[i + 3])
                        wb = (bp[i], bp[i + 1], bp[i + 2], bp[i + 3])
                    }
                }
            }
        }
    }
    let info = worstP >= 0 ? "px(\(worstP % max(1, widthPx)),\(worstP / max(1, widthPx))) got=\(wa) truth=\(wb)" : "none"
    return (diffs, maxDelta, info)
}

func resetInvalidations(_ kbView: KeyTaoIOSKeyboardView) {
    kbView.recordInvalidationsForTesting = false
    kbView.recordInvalidationsForTesting = true
}

func flushPartialInvalidations(kbView: KeyTaoIOSKeyboardView, store: PixelBackingStore) {
    if kbView.keyboardFullRedrawCountForTesting > 0 {
        store.draw(kbView, rect: kbView.bounds)
    } else if !kbView.keyboardInvalidatedRectsForTesting.isEmpty {
        var union = CGRect.null
        for r in kbView.keyboardInvalidatedRectsForTesting {
            let c = r.intersection(kbView.bounds)
            if !c.isNull, !c.isEmpty {
                union = union.isNull ? c : union.union(c)
            }
        }
        if !union.isNull, !union.isEmpty {
            store.draw(kbView, rect: union)
        }
    }
}

final class FaultDelegate: KeyTaoIOSKeyboardViewDelegate {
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

final class FaultController: KeyTaoKeyboardViewController {
    let mockProxy = MockProxy()
    override init(nibName nibNameOrNil: String?, bundle nibBundleOrNil: Bundle?) {
        super.init(nibName: nibNameOrNil, bundle: nibBundleOrNil)
        forcePortraitForTesting = true
    }
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        forcePortraitForTesting = true
    }
    override var textDocumentProxy: UITextDocumentProxy { mockProxy }
    override var hasFullAccess: Bool { true }
    override var needsInputModeSwitchKey: Bool { true }
    override var traitCollection: UITraitCollection {
        UITraitCollection(traitsFrom: [
            super.traitCollection,
            UITraitCollection(userInterfaceIdiom: .phone),
            UITraitCollection(horizontalSizeClass: .compact),
            UITraitCollection(verticalSizeClass: .regular),
            UITraitCollection(displayScale: scale3x),
        ])
    }
}

// MARK: - Main

guard CommandLine.arguments.count >= 3 else {
    fputs("usage: perf-review-2-fault-tests <fixtures-dir> <user-data-dir>\n", stderr)
    exit(2)
}
let fixturesDir = URL(fileURLWithPath: CommandLine.arguments[1])
let userDataDir = URL(fileURLWithPath: CommandLine.arguments[2])

let themeJson = try! String(contentsOf: fixturesDir.appendingPathComponent("themes/keytao_blank-light.json"), encoding: .utf8)
let qwertyJson = try! String(contentsOf: fixturesDir.appendingPathComponent("keyboards/keytao_qwerty26.json"), encoding: .utf8)
let blankTheme = KeyTaoIOSThemeResolver.decode(json: themeJson)!
let baseConfig = KeyTaoIOSImeConfig.load(resolvedKeyboardJson: qwertyJson, userConfigURL: nil)

// R2-1: keyboardOnlyLayerSwitch skips redrawing candidate bar, leaving toolbar "选择" / custom keyboardMode buttons stale
do {
    let delegate = FaultDelegate()
    let kbView = KeyTaoIOSKeyboardView(engine: KeyTaoIOSEngine(), config: baseConfig, theme: blankTheme, state: .empty)
    kbView.delegate = delegate
    kbView.contentScaleFactor = scale3x
    let h = baseConfig.candidateBarHeightDp + baseConfig.effectiveKeyboardHeightDp
    let container = UIView(frame: CGRect(x: 0, y: 0, width: 440, height: h))
    kbView.frame = container.bounds
    container.addSubview(kbView)
    kbView.attachFeedbackOverlay(to: container)
    kbView.layoutIfNeeded()
    let store = PixelBackingStore(size: kbView.bounds.size, scale: scale3x)
    store.renderFull(kbView)

    // R2-1a: Entering editor layer must highlight the built-in "选择" toolbar button
    resetInvalidations(kbView)
    kbView.setLayer("editor")
    flushPartialInvalidations(kbView: kbView, store: store)

    let truthEnter = KeyTaoIOSKeyboardView(engine: KeyTaoIOSEngine(), config: baseConfig, theme: blankTheme, state: .empty)
    truthEnter.delegate = delegate
    truthEnter.contentScaleFactor = scale3x
    truthEnter.frame = container.bounds
    truthEnter.layoutIfNeeded()
    truthEnter.setLayer("editor")
    let truthEnterStore = PixelBackingStore(size: truthEnter.bounds.size, scale: scale3x)
    truthEnterStore.renderFull(truthEnter)

    let diffEnter = compareRGBA(store.rgbaBytes(), truthEnterStore.rgbaBytes(), widthPx: store.widthPx)
    expect(
        diffEnter.maxChannelDelta <= 2,
        "R2-1a setLayer(\"editor\") must redraw toolbar \"选择\" selected state (diffPx=\(diffEnter.diffPixels), maxDelta=\(diffEnter.maxChannelDelta), \(diffEnter.worstInfo))"
    )

    // R2-1b: Leaving editor layer back to letters must clear the built-in "选择" toolbar button highlight
    store.renderFull(kbView)
    resetInvalidations(kbView)
    kbView.setLayer("letters")
    flushPartialInvalidations(kbView: kbView, store: store)

    let truthLeave = KeyTaoIOSKeyboardView(engine: KeyTaoIOSEngine(), config: baseConfig, theme: blankTheme, state: .empty)
    truthLeave.delegate = delegate
    truthLeave.contentScaleFactor = scale3x
    truthLeave.frame = container.bounds
    truthLeave.layoutIfNeeded()
    let truthLeaveStore = PixelBackingStore(size: truthLeave.bounds.size, scale: scale3x)
    truthLeaveStore.renderFull(truthLeave)

    let diffLeave = compareRGBA(store.rgbaBytes(), truthLeaveStore.rgbaBytes(), widthPx: store.widthPx)
    expect(
        diffLeave.maxChannelDelta <= 2,
        "R2-1b setLayer(\"letters\") from editor must clear toolbar \"选择\" selected state (diffPx=\(diffLeave.diffPixels), maxDelta=\(diffLeave.maxChannelDelta), \(diffLeave.worstInfo))"
    )

    // R2-1c: Custom toolbar button bound to keyboardMode("numbers") must redraw on setLayer("numbers")
    var customCfg = baseConfig
    customCfg.toolbarButtons = [
        KeyTaoToolbarButtonSpec(id: "num", label: "123", action: KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: "numbers", fallbackValue: nil), enabled: true),
        KeyTaoToolbarButtonSpec(id: "lang", label: "", action: KeyTaoKeyCommand(type: KeyTaoCommandType.mode, value: nil, fallbackValue: nil), enabled: true),
    ]
    let customView = KeyTaoIOSKeyboardView(engine: KeyTaoIOSEngine(), config: customCfg, theme: blankTheme, state: .empty)
    customView.delegate = delegate
    customView.contentScaleFactor = scale3x
    customView.frame = CGRect(x: 0, y: 0, width: 440, height: customCfg.candidateBarHeightDp + customCfg.effectiveKeyboardHeightDp)
    customView.layoutIfNeeded()
    let customStore = PixelBackingStore(size: customView.bounds.size, scale: scale3x)
    customStore.renderFull(customView)

    resetInvalidations(customView)
    customView.setLayer("numbers")
    flushPartialInvalidations(kbView: customView, store: customStore)

    let truthCustom = KeyTaoIOSKeyboardView(engine: KeyTaoIOSEngine(), config: customCfg, theme: blankTheme, state: .empty)
    truthCustom.delegate = delegate
    truthCustom.contentScaleFactor = scale3x
    truthCustom.frame = customView.bounds
    truthCustom.layoutIfNeeded()
    truthCustom.setLayer("numbers")
    let truthCustomStore = PixelBackingStore(size: truthCustom.bounds.size, scale: scale3x)
    truthCustomStore.renderFull(truthCustom)

    let diffCustom = compareRGBA(customStore.rgbaBytes(), truthCustomStore.rgbaBytes(), widthPx: customStore.widthPx)
    expect(
        diffCustom.maxChannelDelta <= 2,
        "R2-1c custom toolbar keyboardMode(\"numbers\") button must redraw on setLayer(\"numbers\") (diffPx=\(diffCustom.diffPixels), maxDelta=\(diffCustom.maxChannelDelta), \(diffCustom.worstInfo))"
    )
}

// R2-2: Strict JSON slicer diverges from Foundation on nested "label" keys and lone UTF-16 surrogates
do {
    // R2-2a: Valid RFC 8259 JSON with "label" only inside a nested object (not top-level key object)
    let nestedLabelJson = #"{"id":"u.spoof2","rows":[[{"label":"a"}]],"layers":{"spoof":[[{"nested":{"label":"y"}}]]}}"#
    let cfgA = KeyTaoIOSImeConfig.decodeKeyboardWithProblem(json: nestedLabelJson).config!
    expect(
        cfgA.customLayerKeys.isEmpty && !cfgA.hasLayer(KeyTaoKeyboardLayer("spoof")),
        "R2-2a nested \"label\" inside invalid key object must not advertise phantom custom layer before decode (keys=\(cfgA.customLayerKeys), hasLayer=\(cfgA.hasLayer(KeyTaoKeyboardLayer("spoof"))))"
    )

    // R2-2b: Lone UTF-16 surrogate \uD83D inside custom layer must fall back to Foundation (which drops the invalid key -> empty layer)
    let loneSurrogateJson = #"{"id":"u.surr3","rows":[[{"label":"a"}]],"layers":{"c1":[[{"label":"\uD83D"}]]}}"#
    let cfgB = KeyTaoIOSImeConfig.decodeKeyboardWithProblem(json: loneSurrogateJson).config!
    expect(
        cfgB.customLayerKeys.isEmpty && !cfgB.hasLayer(KeyTaoKeyboardLayer("c1")),
        "R2-2b lone UTF-16 surrogate \\uD83D in custom layer must fall back to Foundation and not advertise phantom layer (keys=\(cfgB.customLayerKeys), hasLayer=\(cfgB.hasLayer(KeyTaoKeyboardLayer("c1"))))"
    )

    // R2-2c: Same nested-"label" spoof under symbols_emoji_* falsely advertises an emoji browse page
    let emojiSpoofJson = #"{"id":"u.emoji_spoof","rows":[[{"label":"a"}]],"layers":{"symbols_emoji_fake":[[{"nested":{"label":"y"}}]]}}"#
    let cfgC = KeyTaoIOSImeConfig.decodeKeyboardWithProblem(json: emojiSpoofJson).config!
    expect(
        !cfgC.hasLayer(KeyTaoKeyboardLayer("symbols_emoji_fake")),
        "R2-2c invalid symbols_emoji_* layer with nested \"label\" must not falsely enable emoji layer (keys=\(cfgC.customLayerKeys))"
    )
}

// R2-3: viewWillDisappear unconditionally invalidates resolved signatures, forcing FFI re-resolve on 2nd open (same VC) even when nothing changed on disk
do {
    try! "version: 3\n".write(to: userDataDir.appendingPathComponent("theme.yaml"), atomically: true, encoding: .utf8)
    try! "version: 1\n".write(to: userDataDir.appendingPathComponent("keyboard.yaml"), atomically: true, encoding: .utf8)
    Review2FaultStubRuntime.shared.resolveThemeHandler = { _, _ in themeJson }
    Review2FaultStubRuntime.shared.resolveKeyboardHandler = { _ in qwertyJson }

    let vc = FaultController()
    vc.loadViewIfNeeded()
    let kv = vc.keyboardViewForTesting()!
    let h = kv.currentConfig().candidateBarHeightDp + kv.currentConfig().effectiveKeyboardHeightDp
    vc.view.frame = CGRect(x: 0, y: 0, width: 440, height: h)
    vc.view.layoutIfNeeded()
    vc.viewWillAppear(false)
    vc.view.layoutIfNeeded()
    vc.viewDidAppear(false)

    // Disappear and reopen the same VC with ZERO disk changes
    vc.viewWillDisappear(false)
    vc.viewDidDisappear(false)
    Review2FaultStubRuntime.shared.resolveThemeCalls = 0
    Review2FaultStubRuntime.shared.resolveKeyboardCalls = 0

    vc.viewWillAppear(false)
    vc.view.layoutIfNeeded()
    vc.viewDidAppear(false)
    let themeCallsUnchanged = Review2FaultStubRuntime.shared.resolveThemeCalls
    let kbCallsUnchanged = Review2FaultStubRuntime.shared.resolveKeyboardCalls

    expect(
        themeCallsUnchanged == 0 && kbCallsUnchanged == 0,
        "R2-3 2nd open (same VC) with nothing changed on disk must reuse stat-verified cache instead of re-resolving FFI (themeCalls=\(themeCallsUnchanged), kbCalls=\(kbCallsUnchanged))"
    )
    vc.viewWillDisappear(false)
    vc.viewDidDisappear(false)
}

print("\nREVIEW2 FAULT PROOFS SUMMARY: \(totalChecks) checks, \(totalFailures) failures")
if totalFailures > 0 {
    exit(1)
}
