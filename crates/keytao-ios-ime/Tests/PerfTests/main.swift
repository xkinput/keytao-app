import Foundation
import UIKit
import CoreGraphics
import Darwin

@_silgen_name("kt_alloc_start") func kt_alloc_start()
@_silgen_name("kt_alloc_stop") func kt_alloc_stop()
@_silgen_name("kt_alloc_count") func kt_alloc_count() -> UInt64
@_silgen_name("kt_alloc_bytes") func kt_alloc_bytes() -> UInt64
@_silgen_name("kt_phys_footprint") func kt_phys_footprint() -> UInt64
@_silgen_name("kt_io_reset") func kt_io_reset()
@_silgen_name("kt_io_set_enabled") func kt_io_set_enabled(_ enabled: Bool)
@_silgen_name("kt_io_open_count") func kt_io_open_count() -> UInt64
@_silgen_name("kt_io_read_bytes") func kt_io_read_bytes() -> UInt64
@_silgen_name("kt_io_dup_opens") func kt_io_dup_opens() -> UInt64
@_silgen_name("kt_io_summary") func kt_io_summary() -> UnsafeMutablePointer<CChar>?

// MARK: - FFI Stubs with Realistic Data & Counters

final class PerfStubRuntime {
    static let shared = PerfStubRuntime()

    var themeJsonByScheme: [String: String] = [:]
    var keyboardJson: String = ""
    var currentState = KeyTaoImeState.empty
    var resolveThemeCalls = 0
    var resolveKeyboardCalls = 0
    var initCalls = 0
    var createSessionCalls = 0
    var processKeyCalls = 0
    var selectCandidateCalls = 0
    var onProcessKey: ((UInt32) -> KeyTaoImeState?)?
    var predictionCallback: (@convention(c) (UnsafeMutableRawPointer?) -> Void)?
    var predictionCallbackCtx: UnsafeMutableRawPointer?

    func resetCounters() {
        resolveThemeCalls = 0
        resolveKeyboardCalls = 0
        initCalls = 0
        createSessionCalls = 0
        processKeyCalls = 0
        selectCandidateCalls = 0
    }

    func encode(_ state: KeyTaoImeState) -> UnsafeMutablePointer<CChar>? {
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(state),
              let str = String(data: data, encoding: .utf8) else { return nil }
        return strdup(str)
    }
}

private final class RealResolveBridge {
    typealias ThemeFn = @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?
    typealias KeyboardFn = @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?
    typealias FreeFn = @convention(c) (UnsafeMutablePointer<CChar>?) -> Void

    static let shared: RealResolveBridge? = {
        guard let path = ProcessInfo.processInfo.environment["KEYTAO_REAL_RESOLVE_DYLIB"],
              !path.isEmpty,
              let handle = dlopen(path, RTLD_NOW),
              let tSym = dlsym(handle, "kt_real_resolve_theme_json_with_system_scheme"),
              let kSym = dlsym(handle, "kt_real_resolve_keyboard_json"),
              let fSym = dlsym(handle, "kt_real_free_string") else {
            return nil
        }
        return RealResolveBridge(
            resolveTheme: unsafeBitCast(tSym, to: ThemeFn.self),
            resolveKeyboard: unsafeBitCast(kSym, to: KeyboardFn.self),
            freeString: unsafeBitCast(fSym, to: FreeFn.self)
        )
    }()

    let resolveTheme: ThemeFn
    let resolveKeyboard: KeyboardFn
    let freeString: FreeFn

    init(resolveTheme: @escaping ThemeFn, resolveKeyboard: @escaping KeyboardFn, freeString: @escaping FreeFn) {
        self.resolveTheme = resolveTheme
        self.resolveKeyboard = resolveKeyboard
        self.freeString = freeString
    }
}

@_cdecl("keytao_resolve_theme_json_with_system_scheme")
func perf_resolve_theme(_ defaultPath: UnsafePointer<CChar>?, _ userPath: UnsafePointer<CChar>?, _ scheme: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    PerfStubRuntime.shared.resolveThemeCalls += 1
    if let real = RealResolveBridge.shared {
        guard let raw = real.resolveTheme(defaultPath, userPath, scheme) else { return nil }
        let copy = strdup(raw)
        real.freeString(raw)
        return copy
    }
    let key = scheme.map { String(cString: $0) } ?? "light"
    if let json = PerfStubRuntime.shared.themeJsonByScheme[key] ?? PerfStubRuntime.shared.themeJsonByScheme["light"] {
        return strdup(json)
    }
    return nil
}

@_cdecl("keytao_resolve_keyboard_json")
func perf_resolve_keyboard(_ defaultPath: UnsafePointer<CChar>?, _ userPath: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    PerfStubRuntime.shared.resolveKeyboardCalls += 1
    if let real = RealResolveBridge.shared {
        guard let raw = real.resolveKeyboard(defaultPath, userPath) else { return nil }
        let copy = strdup(raw)
        real.freeString(raw)
        return copy
    }
    let json = PerfStubRuntime.shared.keyboardJson
    return json.isEmpty ? nil : strdup(json)
}

@_cdecl("keytao_free_string")
func perf_free_string(_ p: UnsafeMutablePointer<CChar>?) { free(p) }

@_cdecl("keytao_utf16_offset_from_chars")
func perf_utf16(_: UnsafePointer<CChar>?, _ n: Int) -> Int { n }

@_cdecl("keytao_init")
func perf_init(_: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?) -> Bool {
    PerfStubRuntime.shared.initCalls += 1
    return true
}

@_cdecl("keytao_create_session")
func perf_create_session() -> UnsafeMutableRawPointer? {
    PerfStubRuntime.shared.createSessionCalls += 1
    return UnsafeMutableRawPointer(bitPattern: 0x1001)
}

@_cdecl("keytao_engine_capabilities")
func perf_engine_capabilities() -> UInt32 { 0xFFFF }

@_cdecl("keytao_session_capabilities")
func perf_session_capabilities(_: UnsafeMutableRawPointer?) -> UInt32 { 0xFFFF }

@_cdecl("keytao_text_to_keysym")
func perf_text_to_keysym(_ text: UnsafePointer<CChar>?) -> UInt32 {
    guard let text, let s = String(validatingUTF8: text), s.count == 1,
          let scalar = s.unicodeScalars.first, scalar.isASCII else { return 0 }
    return scalar.value
}

@_cdecl("keytao_schema_availability_json")
func perf_schema_availability(_: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    strdup(#"{"installed":true,"deployed":true,"deploying":false}"#)
}

@_cdecl("keytao_isolated_schema_state_at")
func perf_isolated_schema_state(_: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?) -> Int32 { 2 }

@_cdecl("keytao_engine_enabled_at")
func perf_engine_enabled_at(_: UnsafePointer<CChar>?) -> Bool { true }

@_cdecl("keytao_session_state_json")
func perf_session_state(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    PerfStubRuntime.shared.encode(PerfStubRuntime.shared.currentState)
}

@_cdecl("keytao_session_process_key_json")
func perf_session_process_key(_: UnsafeMutableRawPointer?, _ key: UInt32, _: UInt32) -> UnsafeMutablePointer<CChar>? {
    let rt = PerfStubRuntime.shared
    rt.processKeyCalls += 1
    if let custom = rt.onProcessKey?(key) {
        rt.currentState = custom.withoutTransientCommit()
        return rt.encode(custom)
    }
    var s = rt.currentState.withoutTransientCommit()
    s.accepted = true
    return rt.encode(s)
}

@_cdecl("keytao_session_select_candidate_json")
func perf_session_select_candidate(_: UnsafeMutableRawPointer?, _ index: UInt32) -> UnsafeMutablePointer<CChar>? {
    let rt = PerfStubRuntime.shared
    rt.selectCandidateCalls += 1
    var next = KeyTaoImeState.empty
    let idx = Int(index)
    if rt.currentState.candidates.indices.contains(idx) {
        next.committed = rt.currentState.candidates[idx].text
    }
    next.accepted = true
    rt.currentState = next.withoutTransientCommit()
    return rt.encode(next)
}

@_cdecl("keytao_session_clear_composition_json")
func perf_session_clear_comp(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    let rt = PerfStubRuntime.shared
    var next = KeyTaoImeState.empty
    next.asciiMode = rt.currentState.asciiMode
    next.schemaId = rt.currentState.schemaId
    rt.currentState = next
    return rt.encode(next)
}

@_cdecl("keytao_session_reset_json")
func perf_session_reset(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    perf_session_clear_comp(nil)
}

@_cdecl("keytao_session_set_ascii_mode_json")
func perf_session_set_ascii(_: UnsafeMutableRawPointer?, _ ascii: Bool) -> UnsafeMutablePointer<CChar>? {
    let rt = PerfStubRuntime.shared
    rt.currentState.asciiMode = ascii
    return rt.encode(rt.currentState)
}

@_cdecl("keytao_session_set_input_policy_json")
func perf_session_set_policy(_: UnsafeMutableRawPointer?, _: Bool, _: Bool) -> UnsafeMutablePointer<CChar>? {
    PerfStubRuntime.shared.encode(PerfStubRuntime.shared.currentState)
}

@_cdecl("keytao_session_raw_input")
func perf_session_raw_input(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    strdup(PerfStubRuntime.shared.currentState.preedit)
}

@_cdecl("keytao_set_prediction_callback")
func perf_set_pred_cb(_ cb: (@convention(c) (UnsafeMutableRawPointer?) -> Void)?, _ ctx: UnsafeMutableRawPointer?) {
    PerfStubRuntime.shared.predictionCallback = cb
    PerfStubRuntime.shared.predictionCallbackCtx = ctx
}

@_cdecl("keytao_session_candidates_json")
func perf_session_candidates(_: UnsafeMutableRawPointer?, _ limit: UInt32) -> UnsafeMutablePointer<CChar>? {
    let count = Int(min(limit, 96))
    let cands = (0..<count).map { i in
        KeyTaoCandidate(text: "候选词\(i + 1)", comment: "hx\(i % 9)", index: i)
    }
    guard let data = try? JSONEncoder().encode(cands),
          let str = String(data: data, encoding: .utf8) else { return nil }
    return strdup(str)
}

// MARK: - Helpers

let screenWidth: CGFloat = 440.0 // iPhone 16 Pro Max width in points
let screenScale: CGFloat = 3.0   // @3x Retina

func nowMs() -> Double {
    CFAbsoluteTimeGetCurrent() * 1000.0
}

func physMB() -> Double {
    Double(kt_phys_footprint()) / (1024.0 * 1024.0)
}

func percentile(_ sorted: [Double], _ p: Double) -> Double {
    guard !sorted.isEmpty else { return 0 }
    let idx = min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * p)))
    return sorted[idx]
}

final class PerfMockTextDocumentProxy: NSObject, UITextDocumentProxy {
    var mockDocId = UUID()
    var insertedTexts: [String] = []
    var documentContextBeforeInput: String? = ""
    var documentContextAfterInput: String? = nil
    var selectedText: String? = nil
    var documentInputMode: UITextInputMode? = nil
    var documentIdentifier: UUID { mockDocId }
    var hasText: Bool { !(documentContextBeforeInput?.isEmpty ?? true) }
    func adjustTextPosition(byCharacterOffset offset: Int) {}
    func setMarkedText(_ markedText: String, selectedRange: NSRange) {}
    func unmarkText() {}
    func insertText(_ text: String) { insertedTexts.append(text) }
    func deleteBackward() {}
}

final class PerfTestController: KeyTaoKeyboardViewController {
    let mockProxy = PerfMockTextDocumentProxy()
    var mockHasFullAccess = true
    override init(nibName nibNameOrNil: String?, bundle nibBundleOrNil: Bundle?) {
        super.init(nibName: nibNameOrNil, bundle: nibBundleOrNil)
        forcePortraitForTesting = true
    }
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        forcePortraitForTesting = true
    }
    override var textDocumentProxy: UITextDocumentProxy { mockProxy }
    override var hasFullAccess: Bool { mockHasFullAccess }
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

final class MotionTestDelegate: KeyTaoIOSKeyboardViewDelegate {
    func keyboardViewWillEnterDirectInputPage(_ view: KeyTaoIOSKeyboardView) -> Bool { true }
    func keyboardViewWillBeginChord(_ view: KeyTaoIOSKeyboardView) -> Bool { false }
    func keyboardView(_ view: KeyTaoIOSKeyboardView, didTrigger command: KeyTaoKeyCommand) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, didTriggerChordKey event: KeyTaoChordKeyEvent) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, didSelectCandidate index: Int, global: Bool) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, candidateIsUserPhrase index: Int) -> Bool { false }
    func candidateWordRequest(globalIndex: Int, word: String, schema: String) -> KeyTaoCandidateWordRequest? { nil }
    func performCandidateWordAction(globalIndex: Int, request: KeyTaoCandidateWordRequest, action: String) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, deleteCandidate index: Int) -> Bool { false }
    func keyboardView(_ view: KeyTaoIOSKeyboardView, requestExpandedCandidates completion: @escaping ([KeyTaoCandidate]) -> Void) {
        let items = (0..<96).map { KeyTaoCandidate(text: "候选词\($0 + 1)", comment: "hx\($0 % 9)", index: $0) }
        completion(items)
    }
    func keyboardView(_ view: KeyTaoIOSKeyboardView, requestClipboardHistory completion: @escaping ([ClipboardEntry]) -> Void) {
        let items = (0..<24).map { i in
            ClipboardEntry(key: "c\(i)", text: "剪贴板测试条目第 \(i) 条内容", pinned: i == 0, timestamp: 1700000000 + Double(i), preview: "剪贴板测试条目第 \(i) 条内容")
        }
        completion(items)
    }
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

func makeTypingState(preedit: String, count: Int = 9, withCloud: Bool = false) -> KeyTaoImeState {
    let words = ["时间", "事件", "世间", "实践", "世界", "视觉", "实际", "手机", "数据", "设计", "试驾", "试剂"]
    let native = (0..<count).map { i in
        KeyTaoCandidate(text: words[i % words.count] + (i >= words.count ? "\(i)" : ""), comment: preedit, index: i)
    }
    let cloud: [KeyTaoCandidate] = withCloud ? [
        KeyTaoCandidate(text: "时间还没定", comment: nil, index: count),
        KeyTaoCandidate(text: "时间来得及", comment: nil, index: count + 1),
        KeyTaoCandidate(text: "时间改到下午", comment: nil, index: count + 2),
    ] : []
    let all = native + cloud
    let panelCands = native.enumerated().map { idx, c in
        KeyTaoPanelCandidate(index: idx, label: "\(idx + 1)", text: c.text, comment: c.comment ?? "", selected: idx == 0)
    }
    var state = KeyTaoImeState(
        preedit: preedit,
        cursor: preedit.count,
        selStart: 0,
        selEnd: 0,
        candidates: all,
        highlightedCandidateIndex: 0,
        pageSize: count,
        page: 0,
        isLastPage: false,
        committed: "",
        selectKeys: "123456789",
        asciiMode: false,
        schemaId: "keytao",
        schemaName: "键道6",
        accepted: true,
        candidatePanel: KeyTaoPanelModel(
            preedit: preedit,
            candidates: panelCands,
            navigation: KeyTaoPanelNavigation(canGoPrevious: false, canGoNext: true)
        )
    )
    state.cloudStart = withCloud ? count : nil
    return state
}

/// Reusable scale-3 UIKit bitmap backing store matching a real iPhone screen's
/// BaseCTM, sRGB color space, and shadow coordinate system without allocating a
/// brand-new 4.75 MB backing bitmap on every frame.
final class BackingStore {
    let size: CGSize
    let scale: CGFloat
    let widthPx: Int
    let heightPx: Int
    let context: CGContext

    init(size: CGSize, scale: CGFloat = screenScale) {
        self.size = size
        self.scale = scale
        UIGraphicsBeginImageContextWithOptions(size, false, scale)
        let ctx = UIGraphicsGetCurrentContext()!
        UIGraphicsEndImageContext()
        // UIGraphicsEndImageContext pops the context, while ARC retains `ctx`!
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

    func renderLayer(_ view: UIView) {
        context.saveGState()
        context.clear(CGRect(origin: .zero, size: size))
        view.layer.render(in: context)
        context.restoreGState()
    }

    func rgbaBytes() -> Data {
        guard let ptr = context.data else { return Data() }
        return Data(bytes: ptr, count: context.bytesPerRow * heightPx)
    }
}

/// Computes the exact dirty rect(s) that UIKit would repaint for `view` and its feedback overlay,
/// and draws them into the backing stores. Returns painted area in pt².
func flushInvalidations(
    kbView: KeyTaoIOSKeyboardView,
    kbStore: BackingStore,
    overlayStore: BackingStore
) -> CGFloat {
    var area: CGFloat = 0
    if kbView.keyboardFullRedrawCountForTesting > 0 {
        let r = kbView.bounds
        kbStore.draw(kbView, rect: r)
        area += r.width * r.height
    } else if !kbView.keyboardInvalidatedRectsForTesting.isEmpty {
        var union = CGRect.null
        for r in kbView.keyboardInvalidatedRectsForTesting {
            let c = r.intersection(kbView.bounds)
            if !c.isNull, !c.isEmpty {
                union = union.isNull ? c : union.union(c)
            }
        }
        if !union.isNull, !union.isEmpty {
            kbStore.draw(kbView, rect: union)
            area += union.width * union.height
        }
    }

    let overlay = kbView.feedbackOverlayViewForTesting
    if !overlay.isHidden {
        if kbView.overlayFullRedrawCountForTesting > 0 {
            let r = overlay.bounds
            overlayStore.draw(overlay, rect: r)
            area += r.width * r.height
        } else if !kbView.overlayInvalidatedRectsForTesting.isEmpty {
            var union = CGRect.null
            for r in kbView.overlayInvalidatedRectsForTesting {
                let c = r.intersection(overlay.bounds)
                if !c.isNull, !c.isEmpty {
                    union = union.isNull ? c : union.union(c)
                }
            }
            if !union.isNull, !union.isEmpty {
                overlayStore.draw(overlay, rect: union)
                area += union.width * union.height
            }
        }
    }
    return area
}

func resetInvalidations(_ kbView: KeyTaoIOSKeyboardView) {
    kbView.recordInvalidationsForTesting = false
    kbView.recordInvalidationsForTesting = true
}

func makeRealisticUserData(at dir: URL) {
    let fm = FileManager.default
    try? fm.createDirectory(at: dir.appendingPathComponent("build"), withIntermediateDirectories: true)
    try? fm.createDirectory(at: dir.appendingPathComponent("clipboard"), withIntermediateDirectories: true)
    try? fm.createDirectory(at: dir.appendingPathComponent("fonts"), withIntermediateDirectories: true)
    try? "schema_list:\n  - schema: keytao\n".write(to: dir.appendingPathComponent("default.yaml"), atomically: true, encoding: .utf8)
    try? "{\"schemas\":[\"keytao\"]}".write(to: dir.appendingPathComponent("build/.keytao-deployed"), atomically: true, encoding: .utf8)
    let configJson = """
    {
      "haptics": { "enabled": true, "intensity": 60 },
      "keySoundEnabled": false,
      "keyPreviewEnabled": true,
      "keyHintVisible": true,
      "clipboardHistoryEnabled": true,
      "clipboardSuggestionEnabled": true,
      "embeddedComposition": false
    }
    """
    try? configJson.write(to: dir.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
    try? "version: 3\n".write(to: dir.appendingPathComponent("theme.yaml"), atomically: true, encoding: .utf8)
    try? "version: 1\n".write(to: dir.appendingPathComponent("keyboard.yaml"), atomically: true, encoding: .utf8)
    let clipRecords = (0..<20).map { i in
        "{\"key\":\"clip-\(i)\",\"text\":\"剪贴板历史条目测试内容第 \(i) 条\",\"pinned\":\(i == 0 ? "true" : "false"),\"timestamp\":1700000\(String(format: "%03d", i))}"
    }.joined(separator: ",")
    try? "[\(clipRecords)]".write(to: dir.appendingPathComponent("clipboard/history.json"), atomically: true, encoding: .utf8)
}

func loadFixtures(from dir: URL) -> (themes: [(name: String, json: String)], keyboardJson: String) {
    let fm = FileManager.default
    let themesDir = dir.appendingPathComponent("themes")
    let files = (try? fm.contentsOfDirectory(at: themesDir, includingPropertiesForKeys: nil)) ?? []
    var themes: [(String, String)] = []
    for url in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where url.pathExtension == "json" {
        if let str = try? String(contentsOf: url, encoding: .utf8) {
            themes.append((url.deletingPathExtension().lastPathComponent, str))
        }
    }
    let kbUrl = dir.appendingPathComponent("keyboards/keytao_qwerty26.json")
    let kbJson = (try? String(contentsOf: kbUrl, encoding: .utf8)) ?? ""
    return (themes, kbJson)
}

func drainRunLoop(seconds: Double) {
    RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
}

// MARK: - Part 1: Opening

func measureOpening(userDataDir: URL, defaultThemeLight: String, defaultThemeDark: String, keyboardJson: String) -> (PerfTestController, BackingStore, BackingStore) {
    PerfStubRuntime.shared.themeJsonByScheme = ["light": defaultThemeLight, "dark": defaultThemeDark]
    PerfStubRuntime.shared.keyboardJson = keyboardJson
    PerfStubRuntime.shared.currentState = .empty
    PerfStubRuntime.shared.resetCounters()

    // Measure individual decoding pieces in isolation first (cold)
    let tThemeStart = nowMs()
    let _ = try? JSONDecoder().decode(KeyTaoImeTheme.self, from: Data(defaultThemeLight.utf8))
    let themeDecodeMs = nowMs() - tThemeStart

    let tKbStart = nowMs()
    let _ = KeyTaoIOSImeConfig.load(resolvedKeyboardJson: keyboardJson, userConfigURL: userDataDir.appendingPathComponent("config.json"))
    let kbDecodeMs = nowMs() - tKbStart

    // Full first opening
    KeyTaoDecodeCounters.reset()
    KeyTaoImeState.decodeCountForTesting = 0
    kt_io_reset()
    kt_io_set_enabled(true)
    kt_alloc_start()
    let openStart = nowMs()

    let tInit0 = nowMs()
    let vc = PerfTestController()
    let initMs = nowMs() - tInit0

    let tLoad0 = nowMs()
    vc.loadViewIfNeeded()
    let viewDidLoadMs = nowMs() - tLoad0

    let tLayout0 = nowMs()
    let kbView = vc.keyboardViewForTesting()!
    let targetHeight = kbView.currentConfig().candidateBarHeightDp + kbView.currentConfig().effectiveKeyboardHeightDp
    vc.view.frame = CGRect(x: 0, y: 0, width: screenWidth, height: targetHeight)
    vc.view.setNeedsLayout()
    vc.view.layoutIfNeeded()
    let layoutMs = nowMs() - tLayout0

    let tAppear0 = nowMs()
    vc.viewWillAppear(false)
    vc.view.layoutIfNeeded()
    let viewWillAppearMs = nowMs() - tAppear0

    let tDidAppear0 = nowMs()
    vc.viewDidAppear(false)
    let viewDidAppearMs = nowMs() - tDidAppear0

    let kbStore = BackingStore(size: kbView.bounds.size, scale: screenScale)
    let overlayStore = BackingStore(size: kbView.bounds.size, scale: screenScale)
    let tDraw0 = nowMs()
    kbStore.draw(kbView, rect: kbView.bounds)
    let firstDrawMs = nowMs() - tDraw0

    let totalFirstOpenMs = nowMs() - openStart
    kt_alloc_stop()
    kt_io_set_enabled(false)

    let firstAllocs = kt_alloc_count()
    let firstAllocBytes = kt_alloc_bytes()
    let firstOpens = kt_io_open_count()
    let firstReadBytes = kt_io_read_bytes()
    let firstDupOpens = kt_io_dup_opens()
    let firstThemeCalls = PerfStubRuntime.shared.resolveThemeCalls
    let firstKbCalls = PerfStubRuntime.shared.resolveKeyboardCalls
    let firstDecodes = "kbHdr=\(KeyTaoDecodeCounters.keyboardHeaderDecodes),lazyLyr=\(KeyTaoDecodeCounters.lazyLayerDecodes),cfg=\(KeyTaoDecodeCounters.runtimeConfigDecodes),theme=\(KeyTaoDecodeCounters.themeDecodes),state=\(KeyTaoImeState.decodeCountForTesting)"
    let ioSummaryPtr = kt_io_summary()
    let ioSummary = ioSummaryPtr.map { String(cString: $0) } ?? ""
    if let ioSummaryPtr { free(ioSummaryPtr) }

    // Wait for async engine startup to finish
    let tEngine0 = nowMs()
    drainRunLoop(seconds: 0.05)
    let engineDrainMs = nowMs() - tEngine0

    // Measure 2nd opening (same VC: disappear -> appear -> draw)
    vc.viewWillDisappear(false)
    vc.viewDidDisappear(false)
    PerfStubRuntime.shared.resetCounters()
    kt_io_reset()
    kt_io_set_enabled(true)
    kt_alloc_start()
    let reopenStart = nowMs()
    vc.viewWillAppear(false)
    vc.view.layoutIfNeeded()
    vc.viewDidAppear(false)
    kbStore.draw(kbView, rect: kbView.bounds)
    let reopenSameVcMs = nowMs() - reopenStart
    kt_alloc_stop()
    kt_io_set_enabled(false)
    let reopenOpens = kt_io_open_count()
    let reopenReadBytes = kt_io_read_bytes()
    let reopenThemeCalls = PerfStubRuntime.shared.resolveThemeCalls
    let reopenKbCalls = PerfStubRuntime.shared.resolveKeyboardCalls
    let reopenAllocs = kt_alloc_count()

    // Measure 2nd opening (fresh VC in same process)
    PerfStubRuntime.shared.resetCounters()
    kt_io_reset()
    kt_io_set_enabled(true)
    kt_alloc_start()
    let freshStart = nowMs()
    let vc2 = PerfTestController()
    vc2.loadViewIfNeeded()
    let kbView2 = vc2.keyboardViewForTesting()!
    vc2.view.frame = CGRect(x: 0, y: 0, width: screenWidth, height: targetHeight)
    vc2.view.layoutIfNeeded()
    vc2.viewWillAppear(false)
    vc2.view.layoutIfNeeded()
    vc2.viewDidAppear(false)
    let store2 = BackingStore(size: kbView2.bounds.size, scale: screenScale)
    store2.draw(kbView2, rect: kbView2.bounds)
    let freshOpenMs = nowMs() - freshStart
    kt_alloc_stop()
    kt_io_set_enabled(false)
    let freshOpens = kt_io_open_count()
    let freshReadBytes = kt_io_read_bytes()
    let freshDupOpens = kt_io_dup_opens()
    let freshThemeCalls = PerfStubRuntime.shared.resolveThemeCalls
    let freshKbCalls = PerfStubRuntime.shared.resolveKeyboardCalls
    let freshAllocs = kt_alloc_count()
    vc2.viewWillDisappear(false)
    vc2.viewDidDisappear(false)

    print("=== 1. OPENING (440pt @3x) ===")
    print(String(format: "  isolated theme decode:  %.3f ms (%d bytes)", themeDecodeMs, defaultThemeLight.utf8.count))
    print(String(format: "  isolated kb+cfg decode: %.3f ms (%d bytes)", kbDecodeMs, keyboardJson.utf8.count))
    print(String(format: "  1st open total:         %.3f ms  (init=%.3f, viewDidLoad=%.3f, layout=%.3f, viewWillAppear=%.3f, viewDidAppear=%.3f, firstDraw=%.3f)",
                 totalFirstOpenMs, initMs, viewDidLoadMs, layoutMs, viewWillAppearMs, viewDidAppearMs, firstDrawMs))
    print(String(format: "  1st open I/O & FFI:     files=%llu, dup=%llu, bytes=%llu, themeFFI=%d, kbFFI=%d, allocs=%llu (%.2f MB) | decodes(%s)",
                 firstOpens, firstDupOpens, firstReadBytes, firstThemeCalls, firstKbCalls, firstAllocs, Double(firstAllocBytes) / 1048576.0, (firstDecodes as NSString).utf8String!))
    if !ioSummary.isEmpty {
        print("  1st open file detail:   \(ioSummary)")
    }
    print(String(format: "  2nd open (same VC):     %.3f ms  (files=%llu, bytes=%llu, themeFFI=%d, kbFFI=%d, allocs=%llu)",
                 reopenSameVcMs, reopenOpens, reopenReadBytes, reopenThemeCalls, reopenKbCalls, reopenAllocs))
    print(String(format: "  2nd open (fresh VC):    %.3f ms  (files=%llu, dup=%llu, bytes=%llu, themeFFI=%d, kbFFI=%d, allocs=%llu)",
                 freshOpenMs, freshOpens, freshDupOpens, freshReadBytes, freshThemeCalls, freshKbCalls, freshAllocs))
    print(String(format: "  engine async drain:     %.3f ms (initCalls=%d, sessionCalls=%d)",
                 engineDrainMs, PerfStubRuntime.shared.initCalls, PerfStubRuntime.shared.createSessionCalls))

    return (vc, kbStore, overlayStore)
}

// MARK: - Part 2: A Key (Touch Down & Touch Up -> Candidates)

func measureKeyStroke(vc: PerfTestController, kbStore: BackingStore, overlayStore: BackingStore) {
    let kbView = vc.keyboardViewForTesting()!
    kbView.layoutIfNeeded()
    kbStore.draw(kbView, rect: kbView.bounds)

    // Pick a sequence of letter key points across the keyboard (row 1 & row 2)
    let kbTop = kbView.currentConfig().candidateBarHeightDp
    let kbH = kbView.bounds.height - kbTop
    let row1Y = kbTop + kbH * 0.14
    let row2Y = kbTop + kbH * 0.39
    let keyPoints: [CGPoint] = [
        CGPoint(x: screenWidth * 0.15, y: row2Y), // s
        CGPoint(x: screenWidth * 0.65, y: row2Y), // j
        CGPoint(x: screenWidth * 0.25, y: row2Y), // d
        CGPoint(x: screenWidth * 0.45, y: row2Y), // g
        CGPoint(x: screenWidth * 0.35, y: row1Y), // r
        CGPoint(x: screenWidth * 0.55, y: row1Y), // y
    ]

    var preeditBuf = ""
    PerfStubRuntime.shared.onProcessKey = { key in
        let ch = String(UnicodeScalar(key) ?? "a")
        preeditBuf.append(ch)
        if preeditBuf.count > 4 { preeditBuf = ch }
        return makeTypingState(preedit: preeditBuf, count: 9)
    }

    // Warm up 5 keystrokes
    for i in 0..<5 {
        let pt = keyPoints[i % keyPoints.count]
        let tok = NSObject()
        let id = ObjectIdentifier(tok)
        kbView.touchDownForTesting(id: id, at: pt, timestamp: Double(i) * 0.2)
        kbView.touchUpForTesting(id: id, at: pt, timestamp: Double(i) * 0.2 + 0.04)
    }

    let iterations = 60
    var downTimes: [Double] = []
    var upTimes: [Double] = []
    var downAreas: [CGFloat] = []
    var upAreas: [CGFloat] = []
    var downAllocs: UInt64 = 0
    var upAllocs: UInt64 = 0
    var downAllocBytes: UInt64 = 0
    var upAllocBytes: UInt64 = 0
    var downRebuilds = 0
    var upRebuilds = 0
    var downCandMeasures = 0
    var upCandMeasures = 0
    var downFullRedraws = 0
    var upFullRedraws = 0
    var downTextMeasures = 0
    var upTextMeasures = 0

    kt_io_reset()
    kt_io_set_enabled(true)

    for i in 0..<iterations {
        let pt = keyPoints[i % keyPoints.count]
        let tok = NSObject()
        let id = ObjectIdentifier(tok)
        let ts = 10.0 + Double(i) * 0.2

        // Touch down -> pressed picture
        resetInvalidations(kbView)
        kbView.resetPerfCountersForTesting()
        let tmBeforeDown = KeyTaoIOSTextMetrics.uncachedMeasureCount + KeyTaoIOSTextMetrics.uncachedFittedFontCount
        kt_alloc_start()
        let t0 = nowMs()
        kbView.touchDownForTesting(id: id, at: pt, timestamp: ts)
        kbView.layoutIfNeeded()
        let areaDown = flushInvalidations(kbView: kbView, kbStore: kbStore, overlayStore: overlayStore)
        let dtDown = nowMs() - t0
        kt_alloc_stop()
        downTimes.append(dtDown)
        downAreas.append(areaDown)
        downAllocs += kt_alloc_count()
        downAllocBytes += kt_alloc_bytes()
        downRebuilds += kbView.keyboardLayoutRebuildCountForTesting
        downCandMeasures += kbView.candidateMeasureCountForTesting
        downFullRedraws += kbView.keyboardFullRedrawCountForTesting
        downTextMeasures += (KeyTaoIOSTextMetrics.uncachedMeasureCount + KeyTaoIOSTextMetrics.uncachedFittedFontCount) - tmBeforeDown

        // Touch up -> new candidates
        resetInvalidations(kbView)
        kbView.resetPerfCountersForTesting()
        let tmBeforeUp = KeyTaoIOSTextMetrics.uncachedMeasureCount + KeyTaoIOSTextMetrics.uncachedFittedFontCount
        kt_alloc_start()
        let t1 = nowMs()
        kbView.touchUpForTesting(id: id, at: pt, timestamp: ts + 0.04)
        kbView.layoutIfNeeded()
        let areaUp = flushInvalidations(kbView: kbView, kbStore: kbStore, overlayStore: overlayStore)
        let dtUp = nowMs() - t1
        kt_alloc_stop()
        upTimes.append(dtUp)
        upAreas.append(areaUp)
        upAllocs += kt_alloc_count()
        upAllocBytes += kt_alloc_bytes()
        upRebuilds += kbView.keyboardLayoutRebuildCountForTesting
        upCandMeasures += kbView.candidateMeasureCountForTesting
        upFullRedraws += kbView.keyboardFullRedrawCountForTesting
        upTextMeasures += (KeyTaoIOSTextMetrics.uncachedMeasureCount + KeyTaoIOSTextMetrics.uncachedFittedFontCount) - tmBeforeUp
    }
    kt_io_set_enabled(false)
    let keyOpens = kt_io_open_count()

    downTimes.sort()
    upTimes.sort()
    let fullArea = kbView.bounds.width * kbView.bounds.height
    let avgDownArea = downAreas.reduce(0, +) / CGFloat(iterations)
    let avgUpArea = upAreas.reduce(0, +) / CGFloat(iterations)

    print("=== 2. A KEY (60 keystrokes, \(Int(kbView.bounds.width))x\(Int(kbView.bounds.height))pt @3x, fullArea=\(Int(fullArea)) pt²) ===")
    print(String(format: "  touch down: p50=%.3f ms  p95=%.3f ms  max=%.3f ms | area=%.0f pt² (%.1f%%) | fullRedraws=%d/%d | rebuilds=%d | candMeas=%d | uncachedText=%d | allocs=%llu/key (%.1f KB)",
                 percentile(downTimes, 0.50), percentile(downTimes, 0.95), downTimes.last ?? 0,
                 avgDownArea, (avgDownArea / max(1, fullArea)) * 100.0,
                 downFullRedraws, iterations, downRebuilds, downCandMeasures, downTextMeasures,
                 downAllocs / UInt64(iterations), Double(downAllocBytes) / Double(iterations) / 1024.0))
    print(String(format: "  touch up:   p50=%.3f ms  p95=%.3f ms  max=%.3f ms | area=%.0f pt² (%.1f%%) | fullRedraws=%d/%d | rebuilds=%d | candMeas=%d | uncachedText=%d | allocs=%llu/key (%.1f KB)",
                 percentile(upTimes, 0.50), percentile(upTimes, 0.95), upTimes.last ?? 0,
                 avgUpArea, (avgUpArea / max(1, fullArea)) * 100.0,
                 upFullRedraws, iterations, upRebuilds, upCandMeasures, upTextMeasures,
                 upAllocs / UInt64(iterations), Double(upAllocBytes) / Double(iterations) / 1024.0))
    print(String(format: "  file opens during 60 keys: %llu", keyOpens))

    PerfStubRuntime.shared.onProcessKey = nil
    vc.setCurrentStateForTesting(.empty)
}

// MARK: - Part 3: Moving Things (All 13 Built-In Themes)

struct MotionResult {
    let avgMs: Double
    let p95Ms: Double
    let maxMs: Double
    let avgArea: Double
    let over83ms: Int
    let totalFrames: Int
}

func runMotionSuite(forTheme theme: KeyTaoImeTheme, config: KeyTaoIOSImeConfig, frames: Int = 20) -> [String: MotionResult] {
    let engine = KeyTaoIOSEngine()
    let delegate = MotionTestDelegate()
    let kbView = KeyTaoIOSKeyboardView(engine: engine, config: config, theme: theme, state: .empty)
    kbView.delegate = delegate
    kbView.contentScaleFactor = screenScale
    let totalHeight = config.candidateBarHeightDp + config.effectiveKeyboardHeightDp
    let container = UIView(frame: CGRect(x: 0, y: 0, width: screenWidth, height: totalHeight))
    container.contentScaleFactor = screenScale
    kbView.frame = container.bounds
    container.addSubview(kbView)
    kbView.attachFeedbackOverlay(to: container)
    kbView.feedbackOverlayViewForTesting.contentScaleFactor = screenScale
    kbView.layoutIfNeeded()

    let kbStore = BackingStore(size: kbView.bounds.size, scale: screenScale)
    let overlayStore = BackingStore(size: kbView.bounds.size, scale: screenScale)
    kbStore.draw(kbView, rect: kbView.bounds)

    var results: [String: MotionResult] = [:]

    func summarize(_ times: [Double], _ areas: [CGFloat]) -> MotionResult {
        let sorted = times.sorted()
        let avg = times.reduce(0, +) / Double(max(1, times.count))
        let avgArea = Double(areas.reduce(0, +)) / Double(max(1, areas.count))
        let over = times.filter { $0 > 8.3 }.count
        return MotionResult(avgMs: avg, p95Ms: percentile(sorted, 0.95), maxMs: sorted.last ?? 0,
                            avgArea: avgArea, over83ms: over, totalFrames: times.count)
    }

    // 3a. Candidate row horizontal scroll (24 longer candidates so content > 440pt)
    do {
        let longWords = (0..<24).map { i in
            KeyTaoCandidate(text: "测试候选词条\(i + 1)", comment: "cs\(i)", index: i)
        }
        let panelCands = longWords.enumerated().map { idx, c in
            KeyTaoPanelCandidate(index: idx, label: "\(idx + 1)", text: c.text, comment: c.comment ?? "", selected: idx == 0)
        }
        let st = KeyTaoImeState(
            preedit: "cshx", cursor: 4, selStart: 0, selEnd: 0,
            candidates: longWords, highlightedCandidateIndex: 0,
            pageSize: 24, page: 0, isLastPage: false, committed: "",
            selectKeys: "123456789", asciiMode: false,
            schemaId: "keytao", schemaName: "键道6", accepted: true,
            candidatePanel: KeyTaoPanelModel(
                preedit: "cshx", candidates: panelCands,
                navigation: KeyTaoPanelNavigation(canGoPrevious: false, canGoNext: true)
            )
        )
        kbView.update(state: st)
        kbView.layoutIfNeeded()
        kbStore.draw(kbView, rect: kbView.bounds)
        var times: [Double] = []
        var areas: [CGFloat] = []
        for i in 0..<frames {
            resetInvalidations(kbView)
            let t0 = nowMs()
            kbView.scrollInlineCandidatesForTesting(to: CGFloat(i + 1) * 18.0)
            kbView.layoutIfNeeded()
            let area = flushInvalidations(kbView: kbView, kbStore: kbStore, overlayStore: overlayStore)
            times.append(nowMs() - t0)
            areas.append(area)
        }
        results["cand_row"] = summarize(times, areas)
    }

    // 3b. Expanded candidates vertical scroll (96 items)
    do {
        let st = makeTypingState(preedit: "sj", count: 24, withCloud: false)
        kbView.update(state: st)
        kbView.layoutIfNeeded()
        let expandPt = CGPoint(x: screenWidth - 62, y: config.candidateBarHeightDp * 0.5)
        kbView.tapForTesting(at: expandPt, timestamp: 1.0)
        drainRunLoop(seconds: 0.08) // allow expandedCandidateLoadDelayMs (40ms) to populate 96 candidates
        kbView.layoutIfNeeded()
        kbStore.draw(kbView, rect: kbView.bounds)
        let panelMidY = config.candidateBarHeightDp + (kbView.bounds.height - config.candidateBarHeightDp) * 0.65
        let tok = NSObject()
        let id = ObjectIdentifier(tok)
        kbView.touchDownForTesting(id: id, at: CGPoint(x: screenWidth * 0.5, y: panelMidY), timestamp: 2.0)
        var times: [Double] = []
        var areas: [CGFloat] = []
        for i in 0..<frames {
            resetInvalidations(kbView)
            let t0 = nowMs()
            let dy = CGFloat(i + 1) * 14.0
            kbView.touchMoveForTesting(id: id, at: CGPoint(x: screenWidth * 0.5, y: panelMidY - dy))
            kbView.layoutIfNeeded()
            let area = flushInvalidations(kbView: kbView, kbStore: kbStore, overlayStore: overlayStore)
            times.append(nowMs() - t0)
            areas.append(area)
        }
        kbView.touchUpForTesting(id: id, at: CGPoint(x: screenWidth * 0.5, y: panelMidY - CGFloat(frames) * 14.0), timestamp: 2.5)
        kbView.update(state: .empty)
        results["expanded_cand"] = summarize(times, areas)
    }

    // 3c. Emoji page vertical scroll (drag past threshold so vertical scroll moves)
    do {
        kbView.dispatchKeyCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: "symbols_emoji_face"))
        kbView.layoutIfNeeded()
        kbStore.draw(kbView, rect: kbView.bounds)
        let startY = kbView.bounds.height * 0.65
        let tok = NSObject()
        let id = ObjectIdentifier(tok)
        kbView.touchDownForTesting(id: id, at: CGPoint(x: screenWidth * 0.5, y: startY), timestamp: 3.0)
        // Cross initial drag threshold
        kbView.touchMoveForTesting(id: id, at: CGPoint(x: screenWidth * 0.5, y: startY - 24))
        var times: [Double] = []
        var areas: [CGFloat] = []
        for i in 0..<frames {
            resetInvalidations(kbView)
            let t0 = nowMs()
            let dy = 24.0 + CGFloat(i + 1) * 12.0
            kbView.touchMoveForTesting(id: id, at: CGPoint(x: screenWidth * 0.5, y: startY - dy))
            kbView.layoutIfNeeded()
            let area = flushInvalidations(kbView: kbView, kbStore: kbStore, overlayStore: overlayStore)
            times.append(nowMs() - t0)
            areas.append(area)
        }
        kbView.touchUpForTesting(id: id, at: CGPoint(x: screenWidth * 0.5, y: startY - 24.0 - CGFloat(frames) * 12.0), timestamp: 3.5)
        results["emoji_scroll"] = summarize(times, areas)
    }

    // 3d. Symbol page vertical scroll
    do {
        kbView.dispatchKeyCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: "symbols"))
        kbView.layoutIfNeeded()
        kbStore.draw(kbView, rect: kbView.bounds)
        let startY = kbView.bounds.height * 0.65
        let tok = NSObject()
        let id = ObjectIdentifier(tok)
        kbView.touchDownForTesting(id: id, at: CGPoint(x: screenWidth * 0.5, y: startY), timestamp: 4.0)
        kbView.touchMoveForTesting(id: id, at: CGPoint(x: screenWidth * 0.5, y: startY - 24))
        var times: [Double] = []
        var areas: [CGFloat] = []
        for i in 0..<frames {
            resetInvalidations(kbView)
            let t0 = nowMs()
            let dy = 24.0 + CGFloat(i + 1) * 10.0
            kbView.touchMoveForTesting(id: id, at: CGPoint(x: screenWidth * 0.5, y: startY - dy))
            kbView.layoutIfNeeded()
            let area = flushInvalidations(kbView: kbView, kbStore: kbStore, overlayStore: overlayStore)
            times.append(nowMs() - t0)
            areas.append(area)
        }
        kbView.touchUpForTesting(id: id, at: CGPoint(x: screenWidth * 0.5, y: startY - 24.0 - CGFloat(frames) * 10.0), timestamp: 4.5)
        results["symbol_scroll"] = summarize(times, areas)
    }

    // 3e. Page switch (letters <-> numbers <-> symbols <-> emoji)
    do {
        let pages = ["letters", "numbers", "symbols", "symbols_emoji_face"]
        var times: [Double] = []
        var areas: [CGFloat] = []
        for i in 0..<frames {
            resetInvalidations(kbView)
            let t0 = nowMs()
            kbView.dispatchKeyCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: pages[i % pages.count]))
            kbView.layoutIfNeeded()
            let area = flushInvalidations(kbView: kbView, kbStore: kbStore, overlayStore: overlayStore)
            times.append(nowMs() - t0)
            areas.append(area)
        }
        kbView.dispatchKeyCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: "letters"))
        kbView.layoutIfNeeded()
        results["page_switch"] = summarize(times, areas)
    }

    // 3f. Key preview (sliding across keys A -> L)
    do {
        kbView.update(state: .empty)
        kbView.layoutIfNeeded()
        kbStore.draw(kbView, rect: kbView.bounds)
        let row2Y = config.candidateBarHeightDp + (kbView.bounds.height - config.candidateBarHeightDp) * 0.39
        let tok = NSObject()
        let id = ObjectIdentifier(tok)
        kbView.touchDownForTesting(id: id, at: CGPoint(x: 40, y: row2Y), timestamp: 6.0)
        var times: [Double] = []
        var areas: [CGFloat] = []
        for i in 0..<frames {
            resetInvalidations(kbView)
            let t0 = nowMs()
            let x = 40.0 + CGFloat(i % 10) * 36.0
            kbView.touchMoveForTesting(id: id, at: CGPoint(x: x, y: row2Y))
            kbView.layoutIfNeeded()
            let area = flushInvalidations(kbView: kbView, kbStore: kbStore, overlayStore: overlayStore)
            times.append(nowMs() - t0)
            areas.append(area)
        }
        kbView.touchCancelForTesting(id: id)
        results["key_preview"] = summarize(times, areas)
    }

    // 3g. AI row handle drag + render
    do {
        let st = makeTypingState(preedit: "sj", count: 8, withCloud: true)
        kbView.update(state: st)
        kbView.updateCloudPredictions(
            candidates: Array(st.candidates.suffix(3)),
            postCommit: false, loading: false, nowMs: 1000
        )
        kbView.layoutIfNeeded()
        kbView.beginAiHandleDragForTesting(atX: 370)
        kbView.dragAiHandleForTesting(toX: 350)
        kbView.layoutIfNeeded()
        var times: [Double] = []
        var areas: [CGFloat] = []
        for i in 0..<frames {
            resetInvalidations(kbView)
            let t0 = nowMs()
            let x = 350.0 - CGFloat(i % 18) * 8.0
            kbView.dragAiHandleForTesting(toX: x)
            kbView.layoutIfNeeded()
            let area = flushInvalidations(kbView: kbView, kbStore: kbStore, overlayStore: overlayStore)
            // Also render the AI bar UIView itself into its small rect
            let aiFrame = kbView.candidateAiBarForTesting.frame
            if !aiFrame.isEmpty {
                kbView.candidateAiBarForTesting.layer.render(in: kbStore.context)
            }
            times.append(nowMs() - t0)
            areas.append(area + aiFrame.width * aiFrame.height)
        }
        kbView.endAiHandleDragForTesting(velocityX: 0)
        results["ai_row"] = summarize(times, areas)
    }

    // 3h. Voice wave animation
    do {
        kbView.setVoiceDisplayForTesting(phase: .listening, levels: [0.2, 0.5, 0.8, 0.4, 0.7, 0.9, 0.3, 0.6])
        kbView.layoutIfNeeded()
        let wave = kbView.voiceBarWaveView
        let waveStore = BackingStore(size: max(wave.bounds.size, CGSize(width: screenWidth, height: config.candidateBarHeightDp)), scale: screenScale)
        var times: [Double] = []
        var areas: [CGFloat] = []
        for i in 0..<frames {
            let t0 = nowMs()
            wave.setTestingState(
                phase: .listening,
                accentColor: .systemBlue,
                closeMinX: screenWidth - 44,
                levels: (0..<12).map { j in CGFloat((i + j) % 10) / 10.0 },
                spinnerAngle: nil
            )
            wave.advanceFrameForTesting(dt: 1.0 / 120.0)
            waveStore.draw(wave, rect: wave.bounds)
            times.append(nowMs() - t0)
            areas.append(wave.bounds.width * wave.bounds.height)
        }
        kbView.updateVoiceInput(featureAvailable: false, fieldAllowed: true, phase: .idle)
        results["voice_wave"] = summarize(times, areas)
    }

    return results
}

func max(_ a: CGSize, _ b: CGSize) -> CGSize {
    CGSize(width: max(a.width, b.width), height: max(a.height, b.height))
}

func measureAllThemesMotion(themes: [(name: String, json: String)], config: KeyTaoIOSImeConfig) {
    print("=== 3. MOVING THINGS (13 built-in themes light+dark, 440pt @3x) ===")
    let scenarios = ["cand_row", "expanded_cand", "emoji_scroll", "symbol_scroll", "page_switch", "key_preview", "ai_row", "voice_wave"]
    var aggTimes: [String: [Double]] = [:]
    var aggAreas: [String: [Double]] = [:]
    var aggOver: [String: Int] = [:]
    var aggTotal: [String: Int] = [:]
    var themeScores: [(name: String, avgMs: Double, maxMs: Double, over83: Int)] = []

    for (name, json) in themes {
        guard let theme = try? JSONDecoder().decode(KeyTaoImeTheme.self, from: Data(json.utf8)) else { continue }
        let res = runMotionSuite(forTheme: theme, config: config, frames: 20)
        var sumAvg = 0.0
        var worstMax = 0.0
        var totalOver = 0
        for sc in scenarios {
            if let r = res[sc] {
                aggTimes[sc, default: []].append(r.avgMs)
                aggAreas[sc, default: []].append(r.avgArea)
                aggOver[sc, default: 0] += r.over83ms
                aggTotal[sc, default: 0] += r.totalFrames
                sumAvg += r.avgMs
                worstMax = max(worstMax, r.maxMs)
                totalOver += r.over83ms
            }
        }
        themeScores.append((name, sumAvg / Double(scenarios.count), worstMax, totalOver))
    }

    for sc in scenarios {
        let avgs = aggTimes[sc] ?? []
        let areas = aggAreas[sc] ?? []
        let meanAvg = avgs.reduce(0, +) / Double(max(1, avgs.count))
        let maxAvg = avgs.max() ?? 0
        let meanArea = areas.reduce(0, +) / Double(max(1, areas.count))
        let over = aggOver[sc] ?? 0
        let total = aggTotal[sc] ?? 0
        print(String(format: "  %-14s avg=%.3f ms  worstThemeAvg=%.3f ms  area=%.0f pt²  >8.3ms=%d/%d",
                     (sc as NSString).utf8String!, meanAvg, maxAvg, meanArea, over, total))
    }

    themeScores.sort { $0.avgMs > $1.avgMs }
    print("  Heaviest 4 themes (across all motion scenarios):")
    for t in themeScores.prefix(4) {
        print(String(format: "    %-28s avg=%.3f ms  max=%.3f ms  >8.3ms=%d",
                     (t.name as NSString).utf8String!, t.avgMs, t.maxMs, t.over83))
    }
    print("  Lightest 2 themes:")
    for t in themeScores.suffix(2) {
        print(String(format: "    %-28s avg=%.3f ms  max=%.3f ms  >8.3ms=%d",
                     (t.name as NSString).utf8String!, t.avgMs, t.maxMs, t.over83))
    }
}

// MARK: - Part 4: Memory

func measureMemory(defaultThemeLight: String, defaultThemeDark: String, keyboardJson: String) {
    PerfStubRuntime.shared.themeJsonByScheme = ["light": defaultThemeLight, "dark": defaultThemeDark]
    PerfStubRuntime.shared.keyboardJson = keyboardJson
    PerfStubRuntime.shared.currentState = .empty

    var peak = physMB()
    func sample() -> Double {
        let m = physMB()
        if m > peak { peak = m }
        return m
    }

    let vc = PerfTestController()
    vc.loadViewIfNeeded()
    let kbView = vc.keyboardViewForTesting()!
    let h = kbView.currentConfig().candidateBarHeightDp + kbView.currentConfig().effectiveKeyboardHeightDp
    vc.view.frame = CGRect(x: 0, y: 0, width: screenWidth, height: h)
    vc.view.layoutIfNeeded()
    vc.viewWillAppear(false)
    vc.view.layoutIfNeeded()
    vc.viewDidAppear(false)
    let store = BackingStore(size: kbView.bounds.size, scale: screenScale)
    store.draw(kbView, rect: kbView.bounds)
    let memFirst = sample()

    // 500 keys
    var pbuf = ""
    PerfStubRuntime.shared.onProcessKey = { key in
        pbuf.append(String(UnicodeScalar(key) ?? "a"))
        if pbuf.count > 4 { pbuf = "a" }
        return makeTypingState(preedit: pbuf, count: 9)
    }
    let row2Y = kbView.currentConfig().candidateBarHeightDp + (kbView.bounds.height - kbView.currentConfig().candidateBarHeightDp) * 0.39
    for i in 0..<500 {
        autoreleasepool {
            let pt = CGPoint(x: 40 + CGFloat(i % 9) * 40, y: row2Y)
            kbView.tapForTesting(at: pt, timestamp: 100.0 + Double(i) * 0.05)
            if i % 5 == 0 {
                store.draw(kbView, rect: kbView.bounds)
            }
        }
    }
    PerfStubRuntime.shared.onProcessKey = nil
    let memAfter500Keys = sample()

    // Emoji, symbol, clipboard, voice pages (with delegate so pages actually open)
    let memDelegate = MotionTestDelegate()
    kbView.delegate = memDelegate
    for page in ["symbols_emoji_face", "symbols_emoji_hand", "symbols", "symbols_math"] {
        autoreleasepool {
            kbView.dispatchKeyCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: page))
            kbView.layoutIfNeeded()
            store.draw(kbView, rect: kbView.bounds)
        }
    }
    autoreleasepool {
        kbView.dispatchKeyCommandForTesting(.panel("clipboard"))
        kbView.layoutIfNeeded()
        store.draw(kbView, rect: kbView.bounds)
        kbView.setVoiceDisplayForTesting(phase: .listening, levels: [0.3, 0.7, 0.5])
        kbView.layoutIfNeeded()
        store.draw(kbView, rect: kbView.bounds)
        kbView.updateVoiceInput(featureAvailable: false, fieldAllowed: true, phase: .idle)
        kbView.dispatchKeyCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: "letters"))
    }
    kbView.delegate = vc
    let memAfterPages = sample()

    // Populate warm caches right before testing didReceiveMemoryWarning
    kbView.delegate = memDelegate
    for page in ["letters", "numbers", "symbols_emoji_face", "symbols_emoji_hand"] {
        autoreleasepool {
            kbView.dispatchKeyCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: page))
            kbView.layoutIfNeeded()
            store.draw(kbView, rect: kbView.bounds)
        }
    }
    kbView.delegate = vc
    let cachedBeforeWarn = kbView.cachedDrawObjectCountForTesting
    let memBeforeWarn = physMB()
    vc.didReceiveMemoryWarning()
    drainRunLoop(seconds: 0.05)
    let memAfterWarn = physMB()
    let cachedAfterWarn = kbView.cachedDrawObjectCountForTesting

    // 10 openings (create, appear, draw, disappear, release)
    for _ in 0..<10 {
        autoreleasepool {
            let v = PerfTestController()
            v.loadViewIfNeeded()
            let kv = v.keyboardViewForTesting()!
            v.view.frame = CGRect(x: 0, y: 0, width: screenWidth, height: h)
            v.view.layoutIfNeeded()
            v.viewWillAppear(false)
            v.view.layoutIfNeeded()
            v.viewDidAppear(false)
            let s = BackingStore(size: kv.bounds.size, scale: screenScale)
            s.draw(kv, rect: kv.bounds)
            _ = sample()
            v.viewWillDisappear(false)
            v.viewDidDisappear(false)
        }
    }
    let memAfter10Opens = sample()

    vc.viewWillDisappear(false)
    vc.viewDidDisappear(false)

    print("=== 4. MEMORY (phys_footprint MB) ===")
    print(String(format: "  first picture:          %.2f MB", memFirst))
    print(String(format: "  after 500 keys:         %.2f MB", memAfter500Keys))
    print(String(format: "  after emoji/clip/voice: %.2f MB", memAfterPages))
    print(String(format: "  after 10 openings:      %.2f MB", memAfter10Opens))
    print(String(format: "  peak footprint:         %.2f MB", peak))
    print(String(format: "  didReceiveMemoryWarn:   %.2f MB -> %.2f MB (reclaimed %.2f MB, cachedDrawObjs %d -> %d)",
                 memBeforeWarn, memAfterWarn, memBeforeWarn - memAfterWarn, cachedBeforeWarn, cachedAfterWarn))
}

// MARK: - Part 5: Nothing Happens (Idle)

func measureIdle(defaultThemeLight: String, defaultThemeDark: String, keyboardJson: String) {
    PerfStubRuntime.shared.themeJsonByScheme = ["light": defaultThemeLight, "dark": defaultThemeDark]
    PerfStubRuntime.shared.keyboardJson = keyboardJson
    PerfStubRuntime.shared.currentState = .empty

    let vc = PerfTestController()
    vc.loadViewIfNeeded()
    let kbView = vc.keyboardViewForTesting()!
    let h = kbView.currentConfig().candidateBarHeightDp + kbView.currentConfig().effectiveKeyboardHeightDp
    vc.view.frame = CGRect(x: 0, y: 0, width: screenWidth, height: h)
    vc.view.layoutIfNeeded()
    vc.viewWillAppear(false)
    vc.view.layoutIfNeeded()
    vc.viewDidAppear(false)
    drainRunLoop(seconds: 0.25)

    resetInvalidations(kbView)
    kbView.resetPerfCountersForTesting()
    kt_io_reset()
    kt_io_set_enabled(true)
    drainRunLoop(seconds: 1.5)
    kt_io_set_enabled(false)

    let fullRedraws = kbView.keyboardFullRedrawCountForTesting
    let partialRedraws = kbView.keyboardInvalidatedRectsForTesting.count
    let overlayRedraws = kbView.overlayFullRedrawCountForTesting + kbView.overlayInvalidatedRectsForTesting.count
    let rebuilds = kbView.keyboardLayoutRebuildCountForTesting
    let idleOpens = kt_io_open_count()
    let voiceAnimating = kbView.voiceBarWaveView.isAnimating

    vc.viewWillDisappear(false)
    vc.viewDidDisappear(false)

    print("=== 5. NOTHING HAPPENS (1.5s idle while open) ===")
    print("  fullRedraws=\(fullRedraws), partialRedraws=\(partialRedraws), overlayRedraws=\(overlayRedraws), layoutRebuilds=\(rebuilds), voiceWaveAnimating=\(voiceAnimating), fileOpens=\(idleOpens)")
}

// MARK: - Golden Pixel Capture / Verify

func renderComposite(_ container: UIView, size: CGSize) -> Data {
    let store = BackingStore(size: size, scale: screenScale)
    store.renderLayer(container)
    return store.rgbaBytes()
}

func runPixelEquivalenceCheck(themes: [(name: String, json: String)], config: KeyTaoIOSImeConfig) {
    var checked = 0
    var diffScenes = 0
    var maxDeltaOverall = 0
    var totalDiffPixels = 0

    for (name, json) in themes {
        guard let theme = try? JSONDecoder().decode(KeyTaoImeTheme.self, from: Data(json.utf8)) else { continue }
        let totalHeight = config.candidateBarHeightDp + config.effectiveKeyboardHeightDp

        func makeView() -> (UIView, KeyTaoIOSKeyboardView, MotionTestDelegate) {
            let engine = KeyTaoIOSEngine()
            let delegate = MotionTestDelegate()
            let kbView = KeyTaoIOSKeyboardView(engine: engine, config: config, theme: theme, state: .empty)
            kbView.delegate = delegate
            kbView.contentScaleFactor = screenScale
            let container = UIView(frame: CGRect(x: 0, y: 0, width: screenWidth, height: totalHeight))
            container.contentScaleFactor = screenScale
            kbView.frame = container.bounds
            container.addSubview(kbView)
            kbView.attachFeedbackOverlay(to: container)
            kbView.feedbackOverlayViewForTesting.contentScaleFactor = screenScale
            kbView.layoutIfNeeded()
            return (container, kbView, delegate)
        }

        func compareScene(_ sceneName: String, setup: (KeyTaoIOSKeyboardView) -> Void) {
            let (cRef, vRef, dRef) = makeView()
            let (cOpt, vOpt, dOpt) = makeView()
            _ = (dRef, dOpt)
            setup(vRef)
            vRef.layoutIfNeeded()
            setup(vOpt)
            vOpt.layoutIfNeeded()

            KeyTaoIOSKeyboardView.bypassDrawCachesForTesting = true
            let ref = renderComposite(cRef, size: cRef.bounds.size)
            KeyTaoIOSKeyboardView.bypassDrawCachesForTesting = false
            // Warm + draw once to exercise cached path
            _ = renderComposite(cOpt, size: cOpt.bounds.size)
            let actual = renderComposite(cOpt, size: cOpt.bounds.size)

            checked += 1
            if actual != ref {
                let count = min(actual.count, ref.count) / 4
                var diffs = 0
                var maxDelta = 0
                var over2 = 0
                actual.withUnsafeBytes { ab in
                    ref.withUnsafeBytes { eb in
                        let ap = ab.bindMemory(to: UInt8.self)
                        let ep = eb.bindMemory(to: UInt8.self)
                        for p in 0..<count {
                            let i = p * 4
                            let dr = abs(Int(ap[i]) - Int(ep[i]))
                            let dg = abs(Int(ap[i+1]) - Int(ep[i+1]))
                            let db = abs(Int(ap[i+2]) - Int(ep[i+2]))
                            let da = abs(Int(ap[i+3]) - Int(ep[i+3]))
                            let d = max(max(dr, dg), max(db, da))
                            if d > 0 {
                                diffs += 1
                                if d > maxDelta { maxDelta = d }
                                if d > 2 { over2 += 1 }
                            }
                        }
                    }
                }
                diffScenes += 1
                totalDiffPixels += diffs
                if maxDelta > maxDeltaOverall { maxDeltaOverall = maxDelta }
                print("  PIXEL_DIFF \(name)__\(sceneName): \(diffs)/\(count) px differ (gt2=\(over2)), maxChannelDelta=\(maxDelta)")
            }
        }

        compareScene("letters_rest") { _ in }
        compareScene("letters_pressed") { $0.simulateKeyPressForTesting(label: "s", openAlternates: false) }
        compareScene("candidates") { $0.update(state: makeTypingState(preedit: "sj", count: 9)) }
        compareScene("expanded") { v in
            v.update(state: makeTypingState(preedit: "sj", count: 9))
            v.layoutIfNeeded()
            v.tapForTesting(at: CGPoint(x: screenWidth - 62, y: config.candidateBarHeightDp * 0.5), timestamp: 1.0)
            drainRunLoop(seconds: 0.06)
        }
        compareScene("emoji") { v in
            v.dispatchKeyCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: "symbols_emoji_face"))
        }
        compareScene("symbols") { v in
            v.dispatchKeyCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: "symbols"))
        }
    }

    print("PIXEL_EQUIVALENCE checked \(checked) scenes: diffScenes=\(diffScenes), totalDiffPixels=\(totalDiffPixels), maxChannelDelta=\(maxDeltaOverall)")
}

func runGolden(mode: String, dir: URL, themes: [(name: String, json: String)], config: KeyTaoIOSImeConfig) {
    let fm = FileManager.default
    if mode == "save" {
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    var checked = 0
    var diffFiles = 0
    var totalDiffPixels = 0

    for (name, json) in themes {
        guard let theme = try? JSONDecoder().decode(KeyTaoImeTheme.self, from: Data(json.utf8)) else { continue }
        let engine = KeyTaoIOSEngine()
        let kbView = KeyTaoIOSKeyboardView(engine: engine, config: config, theme: theme, state: .empty)
        let totalHeight = config.candidateBarHeightDp + config.effectiveKeyboardHeightDp
        let container = UIView(frame: CGRect(x: 0, y: 0, width: screenWidth, height: totalHeight))
        kbView.frame = container.bounds
        container.addSubview(kbView)
        kbView.attachFeedbackOverlay(to: container)
        kbView.layoutIfNeeded()

        func checkScene(_ sceneName: String) {
            let file = dir.appendingPathComponent("\(name)__\(sceneName).rgba.zlib")
            let actual = renderComposite(container, size: container.bounds.size)
            checked += 1
            if mode == "save" {
                if let compressed = try? (actual as NSData).compressed(using: .zlib) {
                    try? (compressed as Data).write(to: file)
                }
            } else {
                guard let compressed = try? Data(contentsOf: file),
                      let expected = try? (compressed as NSData).decompressed(using: .zlib) as Data else {
                    print("  MISSING golden: \(file.lastPathComponent)")
                    diffFiles += 1
                    return
                }
                if actual != expected {
                    let count = min(actual.count, expected.count) / 4
                    var diffs = 0
                    var maxDelta = 0
                    var minX = Int.max, minY = Int.max, maxX = -1, maxY = -1
                    let wPx = Int(ceil(container.bounds.width * screenScale))
                    actual.withUnsafeBytes { ab in
                        expected.withUnsafeBytes { eb in
                            let ap = ab.bindMemory(to: UInt8.self)
                            let ep = eb.bindMemory(to: UInt8.self)
                            for p in 0..<count {
                                let i = p * 4
                                let dr = abs(Int(ap[i]) - Int(ep[i]))
                                let dg = abs(Int(ap[i+1]) - Int(ep[i+1]))
                                let db = abs(Int(ap[i+2]) - Int(ep[i+2]))
                                let da = abs(Int(ap[i+3]) - Int(ep[i+3]))
                                let d = max(max(dr, dg), max(db, da))
                                if d > 0 {
                                    diffs += 1
                                    if d > maxDelta { maxDelta = d }
                                    let x = p % wPx
                                    let y = p / wPx
                                    if x < minX { minX = x }
                                    if x > maxX { maxX = x }
                                    if y < minY { minY = y }
                                    if y > maxY { maxY = y }
                                }
                            }
                        }
                    }
                    diffFiles += 1
                    totalDiffPixels += diffs
                    print("  DIFF \(name)__\(sceneName): \(diffs)/\(count) pixels differ, maxChannelDelta=\(maxDelta) bbox=(\(minX),\(minY))-(\(maxX),\(maxY))")
                }
            }
        }

        // 1. Letters at rest
        checkScene("letters_rest")

        // 2. Letters with key pressed + preview
        kbView.simulateKeyPressForTesting(label: "s", openAlternates: false)
        kbView.layoutIfNeeded()
        checkScene("letters_pressed")
        kbView.clearActiveTouches()
        kbView.cancelPressEffects()

        // 3. Typing with candidates
        kbView.update(state: makeTypingState(preedit: "sj", count: 9))
        kbView.layoutIfNeeded()
        checkScene("candidates")

        // 4. Expanded candidates
        let delegate = MotionTestDelegate()
        kbView.delegate = delegate
        kbView.tapForTesting(at: CGPoint(x: screenWidth - 62, y: config.candidateBarHeightDp * 0.5), timestamp: 1.0)
        drainRunLoop(seconds: 0.06)
        kbView.layoutIfNeeded()
        checkScene("expanded")
        kbView.delegate = nil

        // 5. Emoji page
        kbView.update(state: .empty)
        kbView.dispatchKeyCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: "symbols_emoji_face"))
        kbView.layoutIfNeeded()
        checkScene("emoji")

        // 6. Symbol page
        kbView.dispatchKeyCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: "symbols"))
        kbView.layoutIfNeeded()
        checkScene("symbols")
    }

    if mode == "save" {
        print("GOLDEN saved \(checked) scenes to \(dir.path)")
    } else {
        print("GOLDEN verified \(checked) scenes: diffFiles=\(diffFiles), totalDiffPixels=\(totalDiffPixels)")
        if diffFiles > 0 {
            exit(2)
        }
    }
}

// MARK: - Main

let args = CommandLine.arguments
guard args.count >= 2 else {
    fputs("Usage: perf-tests <fixtures-dir> [--save-golden <dir> | --verify-golden <dir>]\n", stderr)
    exit(1)
}
let fixturesDir = URL(fileURLWithPath: args[1])
let (themes, keyboardJson) = loadFixtures(from: fixturesDir)
guard !themes.isEmpty, !keyboardJson.isEmpty else {
    fputs("Failed to load fixtures from \(fixturesDir.path)\n", stderr)
    exit(1)
}

let userDataDir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["KEYTAO_IOS_USER_DATA_DIR"] ?? NSTemporaryDirectory())
makeRealisticUserData(at: userDataDir)

let defaultLight = themes.first(where: { $0.name == "keytao_liquid-glass-light" })?.json ?? themes[0].json
let defaultDark = themes.first(where: { $0.name == "keytao_liquid-glass-dark" })?.json ?? themes[0].json
let config = KeyTaoIOSImeConfig.load(resolvedKeyboardJson: keyboardJson, userConfigURL: userDataDir.appendingPathComponent("config.json"))

if args.contains("--verify-pixels") {
    runPixelEquivalenceCheck(themes: themes, config: config)
    exit(0)
}
if let idx = args.firstIndex(of: "--save-golden"), idx + 1 < args.count {
    runGolden(mode: "save", dir: URL(fileURLWithPath: args[idx + 1]), themes: themes, config: config)
    exit(0)
}
if let idx = args.firstIndex(of: "--verify-golden"), idx + 1 < args.count {
    runGolden(mode: "verify", dir: URL(fileURLWithPath: args[idx + 1]), themes: themes, config: config)
    exit(0)
}
if args.contains("--memory-only") {
    measureMemory(defaultThemeLight: defaultLight, defaultThemeDark: defaultDark, keyboardJson: keyboardJson)
    exit(0)
}

let (vc, kbStore, overlayStore) = measureOpening(
    userDataDir: userDataDir,
    defaultThemeLight: defaultLight,
    defaultThemeDark: defaultDark,
    keyboardJson: keyboardJson
)
measureKeyStroke(vc: vc, kbStore: kbStore, overlayStore: overlayStore)
vc.viewWillDisappear(false)
vc.viewDidDisappear(false)
measureAllThemesMotion(themes: themes, config: config)
measureIdle(defaultThemeLight: defaultLight, defaultThemeDark: defaultDark, keyboardJson: keyboardJson)
