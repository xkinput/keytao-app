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

    // R2-3b: Prove the other side — changing theme.yaml, themes/*, keyboards/*, fonts/*, ios_ime.json, keyboard.yaml
    // while hidden (same inode, same byte size, same second mtime) MUST update the next opening's visible state.
    func overwriteSameSizeSameSecond(_ url: URL, content: String) {
        let newData = Data(content.utf8)
        var oldSt = stat()
        precondition(stat(url.path, &oldSt) == 0, "missing \(url.path)")
        precondition(Int(oldSt.st_size) == newData.count, "same-size invariant broken for \(url.lastPathComponent): \(oldSt.st_size) vs \(newData.count)")
        let fd = open(url.path, O_WRONLY)
        precondition(fd >= 0, "open failed for \(url.path)")
        _ = newData.withUnsafeBytes { ptr in pwrite(fd, ptr.baseAddress, ptr.count, 0) }
        var times: [timespec] = [oldSt.st_atimespec, oldSt.st_mtimespec]
        _ = futimens(fd, &times)
        close(fd)
        var newSt = stat()
        precondition(stat(url.path, &newSt) == 0)
        precondition(newSt.st_ino == oldSt.st_ino && newSt.st_size == oldSt.st_size && newSt.st_mtimespec.tv_sec == oldSt.st_mtimespec.tv_sec)
    }

    let fm = FileManager.default
    let themesDir = userDataDir.appendingPathComponent("themes", isDirectory: true)
    let keyboardsDir = userDataDir.appendingPathComponent("keyboards", isDirectory: true)
    let fontsDir = userDataDir.appendingPathComponent("fonts", isDirectory: true)
    try! fm.createDirectory(at: themesDir, withIntermediateDirectories: true)
    try! fm.createDirectory(at: keyboardsDir, withIntermediateDirectories: true)
    try! fm.createDirectory(at: fontsDir, withIntermediateDirectories: true)

    let themeYamlUrl = userDataDir.appendingPathComponent("theme.yaml")
    let themeDirFileUrl = themesDir.appendingPathComponent("custom.yaml")
    let kbYamlUrl = userDataDir.appendingPathComponent("keyboard.yaml")
    let kbDirFileUrl = keyboardsDir.appendingPathComponent("custom.yaml")
    let fontFileUrl = fontsDir.appendingPathComponent("custom.ttf")
    let iosImeJsonUrl = userDataDir.appendingPathComponent("ios_ime.json")

    try! "version: 3\nid: tA\n".write(to: themeYamlUrl, atomically: true, encoding: .utf8)
    try! "name: customA\n".write(to: themeDirFileUrl, atomically: true, encoding: .utf8)
    try! "version: 1\nid: kA\n".write(to: kbYamlUrl, atomically: true, encoding: .utf8)
    try! "name: customA\n".write(to: kbDirFileUrl, atomically: true, encoding: .utf8)
    try! "FONT_DATA_VER_A!".write(to: fontFileUrl, atomically: true, encoding: .utf8)
    try! #"{"keyPreviewEnabled":true }"#.write(to: iosImeJsonUrl, atomically: true, encoding: .utf8)

    let themeDarkJson = themeJson.replacingOccurrences(of: #""colorScheme":"auto""#, with: #""colorScheme":"dark""#)
    let themeDarkAlt = themeJson.replacingOccurrences(of: #""colorScheme":"auto""#, with: #""colorScheme":"light""#)
    let themeFontJson = themeJson.replacingOccurrences(of: #""effectiveFamily":null"#, with: #""effectiveFamily":null,"effectiveFile":"\#(fontFileUrl.path)""#)
    let qwertyAltJson = qwertyJson.replacingOccurrences(of: #""name":"标准 26 键""#, with: #""name":"标准 26 键B""#)
    let qwertyAlt2Json = qwertyJson.replacingOccurrences(of: #""name":"标准 26 键""#, with: #""name":"标准 26 键C""#)

    var activeThemeJson = themeJson
    var activeKbJson = qwertyJson
    Review2FaultStubRuntime.shared.resolveThemeHandler = { _, _ in activeThemeJson }
    Review2FaultStubRuntime.shared.resolveKeyboardHandler = { _ in activeKbJson }

    // Seed initial state on the same VC
    vc.viewWillDisappear(false)
    vc.viewDidDisappear(false)
    vc.viewWillAppear(false)
    vc.view.layoutIfNeeded()
    vc.viewDidAppear(false)
    expect(kv.currentConfig().keyPreviewEnabled == true, "R2-3b seed ios_ime.json keyPreviewEnabled=true")

    // 1) theme.yaml changed while hidden (same size, same second)
    vc.viewWillDisappear(false); vc.viewDidDisappear(false)
    activeThemeJson = themeDarkJson
    Review2FaultStubRuntime.shared.resolveThemeCalls = 0
    overwriteSameSizeSameSecond(themeYamlUrl, content: "version: 3\nid: tB\n")
    vc.viewWillAppear(false); vc.view.layoutIfNeeded(); vc.viewDidAppear(false)
    expect(
        Review2FaultStubRuntime.shared.resolveThemeCalls == 1 && kv.currentThemeColorScheme() == "dark",
        "R2-3b1 theme.yaml same-size same-second change while hidden reloads theme (calls=\(Review2FaultStubRuntime.shared.resolveThemeCalls), scheme=\(kv.currentThemeColorScheme()))"
    )

    // 2) themes/custom.yaml changed while hidden (same size, same second)
    vc.viewWillDisappear(false); vc.viewDidDisappear(false)
    activeThemeJson = themeDarkAlt
    Review2FaultStubRuntime.shared.resolveThemeCalls = 0
    overwriteSameSizeSameSecond(themeDirFileUrl, content: "name: customB\n")
    vc.viewWillAppear(false); vc.view.layoutIfNeeded(); vc.viewDidAppear(false)
    expect(
        Review2FaultStubRuntime.shared.resolveThemeCalls == 1 && kv.currentThemeColorScheme() == "light",
        "R2-3b2 themes/ file same-size same-second change while hidden reloads theme (calls=\(Review2FaultStubRuntime.shared.resolveThemeCalls), scheme=\(kv.currentThemeColorScheme()))"
    )

    // 3) fonts/custom.ttf changed while hidden (same size, same second)
    // First open with theme referencing fonts/custom.ttf
    vc.viewWillDisappear(false); vc.viewDidDisappear(false)
    let registry = KeyTaoIOSImportedFontRegistry.shared
    let origReg = registry.registerFontURL
    let origUnreg = registry.unregisterFontURL
    let origDesc = registry.createDescriptorsForURL
    defer {
        registry.registerFontURL = origReg
        registry.unregisterFontURL = origUnreg
        registry.createDescriptorsForURL = origDesc
    }
    var fontRegCalls = 0
    var fontUnregCalls = 0
    registry.registerFontURL = { _, _ in fontRegCalls += 1; return true }
    registry.unregisterFontURL = { _ in fontUnregCalls += 1; return true }
    registry.createDescriptorsForURL = { _ in
        [UIFont.systemFont(ofSize: 16).fontDescriptor as CTFontDescriptor]
    }
    activeThemeJson = themeFontJson
    overwriteSameSizeSameSecond(themeYamlUrl, content: "version: 3\nid: tC\n")
    vc.viewWillAppear(false); vc.view.layoutIfNeeded(); vc.viewDidAppear(false)
    let regBeforeFontEdit = fontRegCalls
    let unregBeforeFontEdit = fontUnregCalls

    vc.viewWillDisappear(false); vc.viewDidDisappear(false)
    Review2FaultStubRuntime.shared.resolveThemeCalls = 0
    overwriteSameSizeSameSecond(fontFileUrl, content: "FONT_DATA_VER_B!")
    vc.viewWillAppear(false); vc.view.layoutIfNeeded(); vc.viewDidAppear(false)
    expect(
        Review2FaultStubRuntime.shared.resolveThemeCalls == 1
            && fontRegCalls > regBeforeFontEdit
            && fontUnregCalls > unregBeforeFontEdit,
        "R2-3b3 fonts/ file same-size same-second change while hidden reloads theme and re-registers font (themeCalls=\(Review2FaultStubRuntime.shared.resolveThemeCalls), reg=\(regBeforeFontEdit)->\(fontRegCalls), unreg=\(unregBeforeFontEdit)->\(fontUnregCalls))"
    )

    // 4) keyboard.yaml changed while hidden (same size, same second)
    vc.viewWillDisappear(false); vc.viewDidDisappear(false)
    activeKbJson = qwertyAltJson
    Review2FaultStubRuntime.shared.resolveKeyboardCalls = 0
    overwriteSameSizeSameSecond(kbYamlUrl, content: "version: 1\nid: kB\n")
    vc.viewWillAppear(false); vc.view.layoutIfNeeded(); vc.viewDidAppear(false)
    expect(
        Review2FaultStubRuntime.shared.resolveKeyboardCalls == 1 && kv.currentConfig().name == "标准 26 键B",
        "R2-3b4 keyboard.yaml same-size same-second change while hidden reloads keyboard (calls=\(Review2FaultStubRuntime.shared.resolveKeyboardCalls), name=\(kv.currentConfig().name))"
    )

    // 5) keyboards/custom.yaml changed while hidden (same size, same second)
    vc.viewWillDisappear(false); vc.viewDidDisappear(false)
    activeKbJson = qwertyAlt2Json
    Review2FaultStubRuntime.shared.resolveKeyboardCalls = 0
    overwriteSameSizeSameSecond(kbDirFileUrl, content: "name: customB\n")
    vc.viewWillAppear(false); vc.view.layoutIfNeeded(); vc.viewDidAppear(false)
    expect(
        Review2FaultStubRuntime.shared.resolveKeyboardCalls == 1 && kv.currentConfig().name == "标准 26 键C",
        "R2-3b5 keyboards/ file same-size same-second change while hidden reloads keyboard (calls=\(Review2FaultStubRuntime.shared.resolveKeyboardCalls), name=\(kv.currentConfig().name))"
    )

    // 6) ios_ime.json changed while hidden (same size, same second)
    vc.viewWillDisappear(false); vc.viewDidDisappear(false)
    Review2FaultStubRuntime.shared.resolveKeyboardCalls = 0
    overwriteSameSizeSameSecond(iosImeJsonUrl, content: #"{"keyPreviewEnabled":false}"#)
    vc.viewWillAppear(false); vc.view.layoutIfNeeded(); vc.viewDidAppear(false)
    expect(
        kv.currentConfig().keyPreviewEnabled == false,
        "R2-3b6 ios_ime.json same-size same-second change while hidden updates config (keyPreviewEnabled=\(kv.currentConfig().keyPreviewEnabled))"
    )

    vc.viewWillDisappear(false)
    vc.viewDidDisappear(false)
}

// R2-2d: Differential fuzz of KeyTaoRawJsonLayerExtractor vs Foundation JSONDecoder over 20,000 random small JSON documents
do {
    struct SplitMix64 {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
        mutating func int(_ upper: Int) -> Int { Int(next() % UInt64(upper)) }
        mutating func pick<T>(_ arr: [T]) -> T { arr[int(arr.count)] }
    }

    var rng = SplitMix64(state: 0x2026_1231_BEEF_CAFE)

    let strPool = [
        #""a""#, #""ok""#, #""中""#, #""a\"b""#, #""a\\b\/c\n\t\r\b\f""#,
        #""\u0041""#, #""\u4E2D""#, #""\u0000""#,
        #""\uD83D\uDE00""#,       // valid surrogate pair
        #""\uD83D""#,             // lone high surrogate
        #""\uDE00""#,             // lone low surrogate
        #""\uD83D\u0041""#,       // high surrogate followed by non-low
        #""\uD83D\uD83D""#,       // two high surrogates
        #""\uDE00\uD83D""#,       // reversed surrogates
        #""bad\x01""#,            // invalid escape
        #""bad\u123G""#,          // invalid hex escape
        "\"raw\nctrl\"",          // unescaped control char
    ]
    let cleanStrPool = [
        #""a""#, #""b""#, #""1""#, #""中""#, #""a\"b""#, #""\u0041""#, #""\uD83D\uDE00""#, #""x y""#,
    ]
    let numPool = [
        "0", "-0", "1", "-1", "42", "0.5", "-12.34", "1.1499999999999999",
        "1e2", "1E-2", "1e+5", "1e400", "-1e400", "1e-400",
        "99999999999999999999999", "01", "-01", "+1", ".5", "1.", "1e", "1e+",
    ]
    let cleanNumPool = ["0", "1", "1.25", "-0.5", "1.1499999999999999"]
    let layerNamePool = [
        "c1", "c2", "my layer", " c1 ", " c2", "c2 ", "   ", "",
        "letters", "numbers", "symbols", "symbols_emoji_test", "symbols_emoji_my face",
        #"c\u0031"#, #"my\nlayer"#,
    ]
    let cleanLayerNames = ["c1", "c2", "my layer", "symbols_emoji_test", "extra"]

    func randomValue(depth: Int, clean: Bool) -> String {
        if depth >= 8 {
            return clean ? rng.pick(cleanStrPool) : rng.pick(strPool)
        }
        let kind = rng.int(clean ? 6 : 8)
        switch kind {
        case 0: return clean ? rng.pick(cleanStrPool) : rng.pick(strPool)
        case 1: return clean ? rng.pick(cleanNumPool) : rng.pick(numPool)
        case 2: return rng.int(2) == 0 ? "true" : "false"
        case 3: return "null"
        case 4:
            let n = rng.int(3)
            return "[" + (0..<n).map { _ in randomValue(depth: depth + 1, clean: clean) }.joined(separator: ",") + "]"
        case 5:
            let keys = clean ? ["k1", "k2", "label", "nested"] : ["k1", "label", #"la\u0062el"#, "nested", "k1"]
            let n = rng.int(3)
            var parts: [String] = []
            for _ in 0..<n {
                parts.append("\"\(rng.pick(keys))\":\(randomValue(depth: depth + 1, clean: clean))")
            }
            return "{" + parts.joined(separator: ",") + "}"
        case 6:
            // Deep 8-level nested object containing a nested "label" at the bottom
            var s = #"{"label":"deep"}"#
            for d in depth..<7 {
                s = (d % 2 == 0) ? #"{"n":\#(s)}"# : "[\(s)]"
            }
            return s
        default:
            return #"{"nested":{"label":"spoof"}}"#
        }
    }

    func randomKeyObj(clean: Bool) -> String {
        if clean {
            var fields = [#""label":\#(rng.pick(cleanStrPool))"#]
            if rng.int(2) == 0 { fields.append(#""weight":\#(rng.pick(cleanNumPool))"#) }
            if rng.int(3) == 0 { fields.append(#""nested":\#(randomValue(depth: 5, clean: true))"#) }
            return "{" + fields.joined(separator: ",") + "}"
        }
        let variant = rng.int(10)
        switch variant {
        case 0: return #"{"label":\#(rng.pick(strPool))}"#
        case 1: return #"{"nested":{"label":\#(rng.pick(strPool))}}"#
        case 2: return #"{"label":\#(rng.pick(cleanStrPool)),"label":\#(rng.pick(numPool))}"#
        case 3: return #"{"label":\#(rng.pick(numPool)),"label":\#(rng.pick(cleanStrPool))}"#
        case 4: return #"{"la\u0062el":\#(rng.pick(cleanStrPool))}"#
        case 5: return #"{"label":\#(rng.pick(cleanStrPool)),"w":\#(rng.pick(numPool)),"d":\#(randomValue(depth: 2, clean: false))}"#
        case 6: return #"{"a":\#(randomValue(depth: 1, clean: false))}"#
        case 7: return "{}"
        case 8: return #"{"label":\#(rng.pick(["null", "true", "123", "[]", "{}"]))}"#
        default: return rng.pick(["123", #""str""#, "null", "[]"])
        }
    }

    func randomLayerVal(clean: Bool) -> String {
        if clean {
            let rowCount = 1 + rng.int(2)
            let rows = (0..<rowCount).map { _ in
                let kCount = 1 + rng.int(2)
                return "[" + (0..<kCount).map { _ in randomKeyObj(clean: true) }.joined(separator: ",") + "]"
            }
            return "[" + rows.joined(separator: ",") + "]"
        }
        let variant = rng.int(9)
        switch variant {
        case 0...3:
            let rowCount = rng.int(3)
            let rows = (0..<rowCount).map { _ -> String in
                if rng.int(5) == 0 { return rng.pick(["123", "null", "{}"]) }
                let kCount = rng.int(3)
                return "[" + (0..<kCount).map { _ in randomKeyObj(clean: false) }.joined(separator: ",") + "]"
            }
            return "[" + rows.joined(separator: ",") + "]"
        case 4:
            return #"{"rows":[[\#(randomKeyObj(clean: rng.int(2) == 0))]]}"#
        case 5:
            return "[[],[\(randomKeyObj(clean: true))]]"
        case 6:
            return "[[123,\(randomKeyObj(clean: true))]]"
        case 7:
            return "[]"
        default:
            return rng.pick(["null", "123", #""x""#, "true", "{}"])
        }
    }

    let docCount = 20_000
    let probeLayers = ["letters", "numbers", "symbols", "c1", "c2", "my layer", "symbols_emoji_test", "symbols_emoji_my face", "extra"]
    var fuzzMismatches = 0
    var firstMismatch = ""
    var fastPathDocs = 0
    var fallbackDocs = 0
    let fuzzStart = CFAbsoluteTimeGetCurrent()

    for idx in 0..<docCount {
        let clean = (idx % 3 == 0)
        var topParts: [String] = [#""id":"u.f\#(idx)""#, #""rows":[[{"label":"a"}]]"#]
        if rng.int(3) != 0 {
            let nv = clean ? randomLayerVal(clean: true) : (rng.int(4) == 0 ? rng.pick(["null", "123", #""bad""#, "{}"]) : randomLayerVal(clean: false))
            topParts.append(#""numberRows":\#(nv)"#)
        }
        if rng.int(3) != 0 {
            let sv = clean ? randomLayerVal(clean: true) : (rng.int(4) == 0 ? rng.pick(["null", "123", #""bad""#, "{}"]) : randomLayerVal(clean: false))
            topParts.append(#""symbolRows":\#(sv)"#)
        }
        if !clean && rng.int(10) == 0 {
            // Duplicate top-level key
            topParts.append(#""numberRows":[[{"label":"9"}]]"#)
        }
        if rng.int(5) != 0 {
            if !clean && rng.int(10) == 0 {
                topParts.append(#""layers":\#(rng.pick(["null", "[]", "123", #""bad""#]))"#)
            } else {
                let lCount = rng.int(4)
                var lParts: [String] = []
                var usedClean: Set<String> = []
                for _ in 0..<lCount {
                    let lname: String
                    if clean {
                        let cand = rng.pick(cleanLayerNames)
                        if usedClean.contains(cand) { continue }
                        usedClean.insert(cand)
                        lname = cand
                    } else {
                        lname = rng.pick(layerNamePool)
                    }
                    let lval = randomLayerVal(clean: clean)
                    lParts.append("\"\(lname)\":\(lval)")
                }
                topParts.append(#""layers":{\#(lParts.joined(separator: ","))}"#)
            }
        }
        let doc = "{" + topParts.joined(separator: ",") + "}"

        KeyTaoDecodeCounters.reset()
        KeyTaoIOSImeConfig.disableRawLayerExtractorForTesting = false
        let resFast = KeyTaoIOSImeConfig.decodeKeyboardWithProblem(json: doc)
        let fastCfg = resFast.config
        let fastKeysBefore = fastCfg.map { Set($0.customLayerKeys) }
        let fastHasBefore = fastCfg.map { cfg in probeLayers.map { cfg.hasLayer(KeyTaoKeyboardLayer($0)) } }

        KeyTaoIOSImeConfig.disableRawLayerExtractorForTesting = true
        let resRef = KeyTaoIOSImeConfig.decodeKeyboardWithProblem(json: doc)
        KeyTaoIOSImeConfig.disableRawLayerExtractorForTesting = false
        let refCfg = resRef.config

        if (fastCfg == nil) != (refCfg == nil) {
            fuzzMismatches += 1
            if firstMismatch.isEmpty { firstMismatch = "idx=\(idx) nil mismatch fast=\(fastCfg != nil) ref=\(refCfg != nil) doc=\(doc)" }
            continue
        }
        guard let f = fastCfg, let r = refCfg else {
            fallbackDocs += 1
            continue
        }

        let lazyBefore = KeyTaoDecodeCounters.lazyLayerDecodes
        let refKeys = Set(r.customLayerKeys)
        let refHas = probeLayers.map { r.hasLayer(KeyTaoKeyboardLayer($0)) }
        var ok = (fastKeysBefore == refKeys) && (fastHasBefore == refHas)
            && (f.rows == r.rows) && (f.asciiRows == r.asciiRows)
            && (f.numberRows == r.numberRows) && (f.symbolRows == r.symbolRows)
        if ok {
            for k in refKeys {
                if f.customLayerRows(k) != r.customLayerRows(k) {
                    ok = false; break
                }
            }
        }
        if ok && Set(f.customLayerKeys) != refKeys {
            ok = false
        }
        if KeyTaoDecodeCounters.lazyLayerDecodes > lazyBefore {
            fastPathDocs += 1
        } else {
            fallbackDocs += 1
        }
        if !ok {
            fuzzMismatches += 1
            if firstMismatch.isEmpty {
                firstMismatch = "idx=\(idx) fastKeys=\(fastKeysBefore ?? []) refKeys=\(refKeys) doc=\(doc)"
            }
        }
    }
    let fuzzElapsed = CFAbsoluteTimeGetCurrent() - fuzzStart
    expect(
        fuzzMismatches == 0 && fastPathDocs > 4000 && fallbackDocs > 4000,
        String(format: "R2-2d 20,000 random JSON docs slicer vs JSONDecoder (mismatches=%d, fastPath=%d, fallback=%d, elapsed=%.2fs, first=%@)",
               fuzzMismatches, fastPathDocs, fallbackDocs, fuzzElapsed, firstMismatch.isEmpty ? "none" : firstMismatch)
    )
}

// Small-1: KeyTaoLazyLayerStorage.== must stay O(1) with 0 lazy decodes when customRows is empty
do {
    let noCustomJson = #"{"id":"u.nocust","rows":[[{"label":"a"}]],"numberRows":[[{"label":"1"}]],"symbolRows":[[{"label":"!"}]]}"#
    KeyTaoDecodeCounters.reset()
    let c1 = KeyTaoIOSImeConfig.decodeKeyboardWithProblem(json: noCustomJson).config!
    let c2 = KeyTaoIOSImeConfig.decodeKeyboardWithProblem(json: noCustomJson).config!
    let eq = (c1 == c2)
    expect(
        eq && KeyTaoDecodeCounters.lazyLayerDecodes == 0,
        "R2-S1 KeyTaoLazyLayerStorage.== with empty customRows stays O(1) (eq=\(eq), lazyDecodes=\(KeyTaoDecodeCounters.lazyLayerDecodes))"
    )
}

// Small-3: KeyTaoIOSKeySoundPlayer releases old engine on corrupt WAV switch and detects nanosecond mtime changes
do {
    let soundsDir = userDataDir.appendingPathComponent("key-sounds", isDirectory: true)
    try! FileManager.default.createDirectory(at: soundsDir, withIntermediateDirectories: true)
    // Build minimal valid 16-bit PCM mono 44.1kHz WAV (0.01s = 441 samples)
    func makeWav(amplitude: Int16) -> Data {
        let sampleRate: UInt32 = 44100
        let samples: UInt32 = 441
        let dataBytes = samples * 2
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        d.append(contentsOf: "RIFF".utf8); u32(36 + dataBytes); d.append(contentsOf: "WAVE".utf8)
        d.append(contentsOf: "fmt ".utf8); u32(16); u16(1); u16(1); u32(sampleRate); u32(sampleRate * 2); u16(2); u16(16)
        d.append(contentsOf: "data".utf8); u32(dataBytes)
        for _ in 0..<samples { var s = amplitude.littleEndian; withUnsafeBytes(of: &s) { d.append(contentsOf: $0) } }
        return d
    }
    try! makeWav(amplitude: 1000).write(to: soundsDir.appendingPathComponent("good.wav"))
    try! Data(repeating: 0x55, count: 64).write(to: soundsDir.appendingPathComponent("corrupt.wav"))

    let player = KeyTaoIOSKeySoundPlayer()
    var cfg = baseConfig
    cfg.keySoundEnabled = true
    cfg.keySoundProfile = "custom"
    cfg.keySoundCustomStandard = "good.wav"
    player.update(userRoot: userDataDir, config: cfg, fullAccess: true)
    let playedGood = player.play(slot: .standard, volume: 0.5)

    // Switch to corrupt WAV profile -> old engine must be released and play() returns false once audioQueue processes it
    cfg.keySoundCustomStandard = "corrupt.wav"
    player.update(userRoot: userDataDir, config: cfg, fullAccess: true)
    var playedCorrupt = true
    for _ in 0..<75 {
        if !player.play(slot: .standard, volume: 0.5) {
            playedCorrupt = false
            break
        }
        usleep(20_000)
    }
    player.release()
    expect(
        playedGood && !playedCorrupt,
        "R2-S3 KeyTaoIOSKeySoundPlayer switches from valid to corrupt WAV cleanly (playedGood=\(playedGood), playedCorrupt=\(playedCorrupt))"
    )
}

print("\nREVIEW2 FAULT PROOFS SUMMARY: \(totalChecks) checks, \(totalFailures) failures")
if totalFailures > 0 {
    exit(1)
}
