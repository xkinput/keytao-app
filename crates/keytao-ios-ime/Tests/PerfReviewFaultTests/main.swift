import CoreGraphics
import Darwin
import Foundation
import UIKit

@_silgen_name("kt_phys_footprint") func kt_phys_footprint() -> UInt64

// MARK: - Stub FFI Runtime

final class ReviewStubRuntime {
    static let shared = ReviewStubRuntime()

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
func rev_resolve_theme(_: UnsafePointer<CChar>?, _ userPath: UnsafePointer<CChar>?, _ scheme: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    ReviewStubRuntime.shared.resolveThemeCalls += 1
    let p = userPath.map { String(cString: $0) }
    let s = scheme.map { String(cString: $0) }
    guard let json = ReviewStubRuntime.shared.resolveThemeHandler?(p, s) else { return nil }
    return strdup(json)
}

@_cdecl("keytao_resolve_keyboard_json")
func rev_resolve_keyboard(_: UnsafePointer<CChar>?, _ userPath: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    ReviewStubRuntime.shared.resolveKeyboardCalls += 1
    let p = userPath.map { String(cString: $0) }
    guard let json = ReviewStubRuntime.shared.resolveKeyboardHandler?(p) else { return nil }
    return strdup(json)
}

@_cdecl("keytao_free_string") func rev_free_string(_ p: UnsafeMutablePointer<CChar>?) { free(p) }
@_cdecl("keytao_utf16_offset_from_chars") func rev_utf16(_: UnsafePointer<CChar>?, _ n: Int) -> Int { n }
@_cdecl("keytao_init") func rev_init(_: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?) -> Bool { true }
@_cdecl("keytao_create_session") func rev_create_session() -> UnsafeMutableRawPointer? { UnsafeMutableRawPointer(bitPattern: 0x2002) }
@_cdecl("keytao_engine_capabilities") func rev_engine_caps() -> UInt32 { 0xFFFF }
@_cdecl("keytao_session_capabilities") func rev_session_caps(_: UnsafeMutableRawPointer?) -> UInt32 { 0xFFFF }
@_cdecl("keytao_text_to_keysym") func rev_text_to_keysym(_ text: UnsafePointer<CChar>?) -> UInt32 {
    guard let text, let s = String(validatingUTF8: text), s.count == 1,
          let scalar = s.unicodeScalars.first, scalar.isASCII else { return 0 }
    return scalar.value
}
@_cdecl("keytao_schema_availability_json") func rev_schema_avail(_: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    strdup(#"{"installed":true,"deployed":true,"deploying":false}"#)
}
@_cdecl("keytao_isolated_schema_state_at") func rev_iso_state(_: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?) -> Int32 { 2 }
@_cdecl("keytao_engine_enabled_at") func rev_enabled_at(_: UnsafePointer<CChar>?) -> Bool { true }
@_cdecl("keytao_session_state_json") func rev_state(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    ReviewStubRuntime.shared.encode(ReviewStubRuntime.shared.currentState)
}
@_cdecl("keytao_session_process_key_json") func rev_process_key(_: UnsafeMutableRawPointer?, _: UInt32, _: UInt32) -> UnsafeMutablePointer<CChar>? {
    ReviewStubRuntime.shared.encode(ReviewStubRuntime.shared.currentState)
}
@_cdecl("keytao_session_select_candidate_json") func rev_select_cand(_: UnsafeMutableRawPointer?, _: UInt32) -> UnsafeMutablePointer<CChar>? {
    ReviewStubRuntime.shared.encode(ReviewStubRuntime.shared.currentState)
}
@_cdecl("keytao_session_clear_composition_json") func rev_clear_comp(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    ReviewStubRuntime.shared.currentState = .empty
    return ReviewStubRuntime.shared.encode(.empty)
}
@_cdecl("keytao_session_reset_json") func rev_reset(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    rev_clear_comp(nil)
}
@_cdecl("keytao_session_set_ascii_mode_json") func rev_set_ascii(_: UnsafeMutableRawPointer?, _ ascii: Bool) -> UnsafeMutablePointer<CChar>? {
    ReviewStubRuntime.shared.currentState.asciiMode = ascii
    return ReviewStubRuntime.shared.encode(ReviewStubRuntime.shared.currentState)
}
@_cdecl("keytao_session_set_input_policy_json") func rev_set_policy(_: UnsafeMutableRawPointer?, _: Bool, _: Bool) -> UnsafeMutablePointer<CChar>? {
    ReviewStubRuntime.shared.encode(ReviewStubRuntime.shared.currentState)
}
@_cdecl("keytao_session_raw_input") func rev_raw_input(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    strdup(ReviewStubRuntime.shared.currentState.preedit)
}
@_cdecl("keytao_session_candidates_json") func rev_candidates(_: UnsafeMutableRawPointer?, _ limit: UInt32) -> UnsafeMutablePointer<CChar>? {
    let count = Int(min(limit, 48))
    let cands = (0..<count).map { KeyTaoCandidate(text: "词\($0 + 1)", comment: "c\($0)", index: $0) }
    guard let data = try? JSONEncoder().encode(cands),
          let str = String(data: data, encoding: .utf8) else { return nil }
    return strdup(str)
}
@_cdecl("keytao_set_prediction_callback") func rev_pred_cb(_: (@convention(c) (UnsafeMutableRawPointer?) -> Void)?, _: UnsafeMutableRawPointer?) {}

// MARK: - Test Harness Utilities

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

struct SeededRNG {
    var state: UInt64
    init(seed: UInt64) { self.state = seed == 0 ? 1 : seed }
    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }
    mutating func int(in range: Range<Int>) -> Int {
        let span = UInt64(range.upperBound - range.lowerBound)
        return range.lowerBound + Int(next() % span)
    }
    mutating func bool() -> Bool { (next() & 1) == 1 }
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

struct PixelDiff {
    let diffPixels: Int
    let maxChannelDelta: Int
    let totalPixels: Int
    let worstInfo: String
}

func compareRGBA(_ a: Data, _ b: Data, widthPx: Int = 1320) -> PixelDiff {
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
                let dr = abs(Int(ap[i]) - Int(bp[i]))
                let dg = abs(Int(ap[i + 1]) - Int(bp[i + 1]))
                let db = abs(Int(ap[i + 2]) - Int(bp[i + 2]))
                let da = abs(Int(ap[i + 3]) - Int(bp[i + 3]))
                let d = max(max(dr, dg), max(db, da))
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
    let info = worstP >= 0 ? "px(\(worstP % max(1, widthPx)),\(worstP / max(1, widthPx))) cached=\(wa) ref=\(wb)" : "none"
    return PixelDiff(diffPixels: diffs, maxChannelDelta: maxDelta, totalPixels: count, worstInfo: info)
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

func renderReference(_ kbView: KeyTaoIOSKeyboardView) -> Data {
    let refStore = PixelBackingStore(size: kbView.bounds.size, scale: scale3x)
    KeyTaoIOSKeyboardView.bypassDrawCachesForTesting = true
    refStore.renderFull(kbView)
    KeyTaoIOSKeyboardView.bypassDrawCachesForTesting = false
    return refStore.rgbaBytes()
}

final class ReviewDelegate: KeyTaoIOSKeyboardViewDelegate {
    var canUndo = false
    var canRedo = false
    var expandedItems: [KeyTaoCandidate] = (0..<36).map { KeyTaoCandidate(text: "展开\($0 + 1)", comment: "z\($0)", index: $0) }
    var clipItems: [ClipboardEntry] = (0..<8).map { ClipboardEntry(key: "clip\($0)", text: "剪贴板\($0)", pinned: $0 == 0, timestamp: 1700000000 + Double($0)) }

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
        completion(expandedItems)
    }
    func keyboardView(_ view: KeyTaoIOSKeyboardView, requestClipboardHistory completion: @escaping ([ClipboardEntry]) -> Void) {
        completion(clipItems)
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
    func keyboardViewCanUndo(_ view: KeyTaoIOSKeyboardView) -> Bool { canUndo }
    func keyboardViewCanRedo(_ view: KeyTaoIOSKeyboardView) -> Bool { canRedo }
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
    var hasText: Bool { !(documentContextBeforeInput?.isEmpty ?? true) }
    func adjustTextPosition(byCharacterOffset offset: Int) {}
    func setMarkedText(_ markedText: String, selectedRange: NSRange) {}
    func unmarkText() {}
    func insertText(_ text: String) {}
    func deleteBackward() {}
}

final class ReviewController: KeyTaoKeyboardViewController {
    let mockProxy = MockProxy()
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
            UITraitCollection(displayScale: scale3x),
        ])
    }
}

func makeState(
    preedit: String,
    cursor: Int? = nil,
    count: Int = 6,
    highlighted: Int = 0,
    page: Int = 0,
    pageSize: Int = 6,
    asciiMode: Bool = false,
    chordComposer: Bool = false,
    schemaId: String = "keytao",
    schemaName: String = "键道6",
    canPrev: Bool = false,
    canNext: Bool = true,
    prediction: Bool = false,
    cloudWords: [String] = []
) -> KeyTaoImeState {
    let words = ["时间", "事件", "世界", "视觉", "实际", "手机", "数据", "设计", "试驾", "试剂", "测试候选词条一", "测试候选词条二"]
    let native = (0..<count).map { i in
        KeyTaoCandidate(text: words[(i + page) % words.count], comment: preedit.isEmpty ? nil : preedit, index: i)
    }
    let cloud = cloudWords.enumerated().map { idx, w in
        KeyTaoCandidate(text: w, comment: nil, index: (prediction ? 0 : count) + idx)
    }
    let panelCands = prediction ? [] : native.enumerated().map { idx, c in
        KeyTaoPanelCandidate(index: idx, label: "\(idx + 1)", text: c.text, comment: c.comment, selected: idx == highlighted)
    }
    var st = KeyTaoImeState(
        preedit: preedit,
        cursor: cursor ?? preedit.unicodeScalars.count,
        selStart: 0,
        selEnd: 0,
        candidates: prediction ? cloud : (native + cloud),
        highlightedCandidateIndex: highlighted,
        pageSize: pageSize,
        page: page,
        isLastPage: !canNext,
        committed: "",
        selectKeys: "123456789",
        asciiMode: asciiMode,
        chordComposer: chordComposer,
        schemaId: schemaId,
        schemaName: schemaName,
        accepted: true,
        candidatePanel: KeyTaoPanelModel(
            preedit: preedit.isEmpty ? nil : preedit,
            candidates: panelCands,
            navigation: KeyTaoPanelNavigation(canGoPrevious: canPrev, canGoNext: canNext)
        )
    )
    st.prediction = prediction
    st.cloudStart = (!prediction && !cloud.isEmpty) ? count : nil
    return st
}

func makeView(
    config: KeyTaoIOSImeConfig,
    theme: KeyTaoImeTheme,
    delegate: ReviewDelegate,
    width: CGFloat = 440
) -> (UIView, KeyTaoIOSKeyboardView, PixelBackingStore) {
    let engine = KeyTaoIOSEngine()
    let kbView = KeyTaoIOSKeyboardView(engine: engine, config: config, theme: theme, state: .empty)
    kbView.delegate = delegate
    kbView.contentScaleFactor = scale3x
    let h = config.candidateBarHeightDp + config.effectiveKeyboardHeightDp
    let container = UIView(frame: CGRect(x: 0, y: 0, width: width, height: h))
    container.contentScaleFactor = scale3x
    kbView.frame = container.bounds
    container.addSubview(kbView)
    kbView.attachFeedbackOverlay(to: container)
    kbView.feedbackOverlayViewForTesting.contentScaleFactor = scale3x
    kbView.layoutIfNeeded()
    let store = PixelBackingStore(size: kbView.bounds.size, scale: scale3x)
    store.renderFull(kbView)
    return (container, kbView, store)
}

/// Full-decoder reference replicating integration/next before KeyTaoRawJsonLayerExtractor.
private struct RefAnyDecodable: Decodable {
    init(from decoder: Decoder) throws {
        if let container = try? decoder.singleValueContainer() {
            if container.decodeNil() { return }
            if (try? container.decode(Bool.self)) != nil { return }
            if (try? container.decode(Double.self)) != nil { return }
            if (try? container.decode(String.self)) != nil { return }
        }
        if var unkeyed = try? decoder.unkeyedContainer() {
            while !unkeyed.isAtEnd { _ = try? unkeyed.decode(RefAnyDecodable.self) }
            return
        }
        if let keyed = try? decoder.container(keyedBy: RefDynamicKey.self) {
            for key in keyed.allKeys { _ = try? keyed.decode(RefAnyDecodable.self, forKey: key) }
        }
    }
}
private struct RefDynamicKey: CodingKey {
    var stringValue: String
    var intValue: Int?
    init?(stringValue: String) { self.stringValue = stringValue; self.intValue = nil }
    init?(intValue: Int) { self.stringValue = "\(intValue)"; self.intValue = intValue }
}
private struct RefLossyArray<Element: Decodable>: Decodable {
    let elements: [Element]
    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var out: [Element] = []
        while !container.isAtEnd {
            if let item = try? container.decode(Element.self) {
                out.append(item)
            } else {
                _ = try? container.decode(RefAnyDecodable.self)
            }
        }
        self.elements = out
    }
}
private struct RefLossyKeyMatrix: Decodable {
    let rows: [[KeyTaoKeySpec]]
    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var result: [[KeyTaoKeySpec]] = []
        while !container.isAtEnd {
            if let row = try? container.decode(RefLossyArray<KeyTaoKeySpec>.self) {
                if !row.elements.isEmpty { result.append(row.elements) }
            } else {
                _ = try? container.decode(RefAnyDecodable.self)
            }
        }
        self.rows = result
    }
}
private struct RefLayerRows: Decodable {
    let rows: [[KeyTaoKeySpec]]
    enum CodingKeys: String, CodingKey { case rows }
    init(from decoder: Decoder) throws {
        if let matrix = try? RefLossyKeyMatrix(from: decoder) {
            self.rows = matrix.rows
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.rows = try container.decode(RefLossyKeyMatrix.self, forKey: .rows).rows
    }
}
private struct RefLossyLayerMap: Decodable {
    let layers: [String: [[KeyTaoKeySpec]]]
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: RefDynamicKey.self)
        var result: [String: [[KeyTaoKeySpec]]] = [:]
        for key in container.allKeys {
            if let layer = try? container.decode(RefLayerRows.self, forKey: key), !layer.rows.isEmpty {
                result[key.stringValue] = layer.rows
            }
        }
        self.layers = result
    }
}

func decodeKeyboardFullReference(json: String?) -> (config: KeyTaoIOSImeConfig?, hasProblem: Bool) {
    struct RefProblem: Decodable { var code: String?; var message: String? }
    struct RefKeyboard: Decodable {
        var id: String?
        var variantId: String?
        var name: String?
        var rows: [[KeyTaoKeySpec]]?
        var asciiRows: [[KeyTaoKeySpec]]?
        var numberRows: [[KeyTaoKeySpec]]?
        var symbolRows: [[KeyTaoKeySpec]]?
        var layers: [String: [[KeyTaoKeySpec]]]?
        var problem: RefProblem?

        enum CodingKeys: String, CodingKey {
            case id, variantId, name, rows, asciiRows, numberRows, symbolRows, layers, problem
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try? c.decodeIfPresent(String.self, forKey: .id)
            variantId = try? c.decodeIfPresent(String.self, forKey: .variantId)
            name = try? c.decodeIfPresent(String.self, forKey: .name)
            rows = (try? c.decodeIfPresent(RefLossyKeyMatrix.self, forKey: .rows))?.rows
            asciiRows = (try? c.decodeIfPresent(RefLossyKeyMatrix.self, forKey: .asciiRows))?.rows
            numberRows = (try? c.decodeIfPresent(RefLossyKeyMatrix.self, forKey: .numberRows))?.rows
            symbolRows = (try? c.decodeIfPresent(RefLossyKeyMatrix.self, forKey: .symbolRows))?.rows
            layers = (try? c.decodeIfPresent(RefLossyLayerMap.self, forKey: .layers))?.layers
            problem = try? c.decodeIfPresent(RefProblem.self, forKey: .problem)
        }
    }
    guard let json, let data = json.data(using: .utf8),
          let kb = try? JSONDecoder().decode(RefKeyboard.self, from: data) else {
        return (nil, false)
    }
    guard let rows = kb.rows, !rows.isEmpty else {
        return (nil, kb.problem != nil)
    }
    let fb = KeyTaoIOSImeConfig.fallback
    let cfg = KeyTaoIOSImeConfig(
        keyboardHeightDp: fb.keyboardHeightDp,
        candidateBarHeightDp: fb.candidateBarHeightDp,
        keyboardBottomInsetDp: fb.keyboardBottomInsetDp,
        horizontalGapDp: fb.horizontalGapDp,
        verticalGapDp: fb.verticalGapDp,
        outerInsetDp: fb.outerInsetDp,
        maxKeyHeightDp: fb.maxKeyHeightDp,
        hapticsEnabled: fb.hapticsEnabled,
        hapticIntensity: fb.hapticIntensity,
        swipeThresholdDp: fb.swipeThresholdDp,
        rows: rows,
        asciiRows: (kb.asciiRows?.isEmpty == false) ? kb.asciiRows! : rows,
        numberRows: kb.numberRows ?? [],
        symbolRows: kb.symbolRows ?? [],
        customRows: kb.layers ?? [:],
        id: kb.id ?? fb.id,
        variantId: kb.variantId,
        name: kb.name ?? fb.name
    )
    return (cfg, kb.problem != nil)
}

// MARK: - Main Entry

setbuf(stdout, nil)
let args = CommandLine.arguments
guard args.count >= 3 else {
    fputs("Usage: perf-review-fault-tests <fixtures-dir> <user-data-dir>\n", stderr)
    exit(1)
}
let fixturesDir = URL(fileURLWithPath: args[1])
let userDataDir = URL(fileURLWithPath: args[2])

let fm = FileManager.default
let themeFiles = ((try? fm.contentsOfDirectory(at: fixturesDir.appendingPathComponent("themes"), includingPropertiesForKeys: nil)) ?? [])
    .filter { $0.pathExtension == "json" }
    .sorted { $0.lastPathComponent < $1.lastPathComponent }
var themes: [(name: String, theme: KeyTaoImeTheme, json: String)] = []
for u in themeFiles {
    if let s = try? String(contentsOf: u, encoding: .utf8),
       let t = try? JSONDecoder().decode(KeyTaoImeTheme.self, from: Data(s.utf8)) {
        themes.append((u.deletingPathExtension().lastPathComponent, t, s))
    }
}
let kbFiles = ((try? fm.contentsOfDirectory(at: fixturesDir.appendingPathComponent("keyboards"), includingPropertiesForKeys: nil)) ?? [])
    .filter { $0.pathExtension == "json" }
    .sorted { $0.lastPathComponent < $1.lastPathComponent }
var kbFixtures: [(name: String, json: String)] = []
for u in kbFiles {
    if let s = try? String(contentsOf: u, encoding: .utf8) {
        kbFixtures.append((u.deletingPathExtension().lastPathComponent, s))
    }
}
guard let qwertyJson = kbFixtures.first(where: { $0.name.contains("qwerty26") })?.json ?? kbFixtures.first?.json,
      let baseConfig = KeyTaoIOSImeConfig.decodeKeyboardWithProblem(json: qwertyJson).config,
      let peachTheme = themes.first(where: { $0.name == "keytao_peach-light" })?.theme ?? themes.first?.theme,
      let blankTheme = themes.first(where: { $0.name == "keytao_blank-light" })?.theme ?? themes.first?.theme else {
    fputs("Missing fixtures\n", stderr)
    exit(1)
}

if args.contains("--memory-50") {
    ReviewStubRuntime.shared.resolveThemeHandler = { _, _ in themes[0].json }
    ReviewStubRuntime.shared.resolveKeyboardHandler = { _ in qwertyJson }
    let startMB = Double(kt_phys_footprint()) / 1048576.0
    var peakMB = startMB
    var checkpoints: [String] = []
    for i in 1...50 {
        autoreleasepool {
            let vc = ReviewController()
            vc.loadViewIfNeeded()
            let kv = vc.keyboardViewForTesting()!
            let h = kv.currentConfig().candidateBarHeightDp + kv.currentConfig().effectiveKeyboardHeightDp
            vc.view.frame = CGRect(x: 0, y: 0, width: 440, height: h)
            vc.view.layoutIfNeeded()
            vc.viewWillAppear(false)
            vc.view.layoutIfNeeded()
            vc.viewDidAppear(false)
            let s = PixelBackingStore(size: kv.bounds.size, scale: scale3x)
            s.renderFull(kv)
            vc.viewWillDisappear(false)
            vc.viewDidDisappear(false)
        }
        let curMB = Double(kt_phys_footprint()) / 1048576.0
        if curMB > peakMB { peakMB = curMB }
        if i == 1 || i == 10 || i == 25 || i == 50 {
            checkpoints.append("open\(i)=\(String(format: "%.2f", curMB))MB")
        }
    }
    // Measure malloc_zone_pressure_relief right after 50 openings (realistic dirty heap)
    let t0 = CFAbsoluteTimeGetCurrent() * 1000.0
    malloc_zone_pressure_relief(nil, 0)
    let firstReliefMs = CFAbsoluteTimeGetCurrent() * 1000.0 - t0
    let afterReliefMB = Double(kt_phys_footprint()) / 1048576.0
    let reliefSamples: [Double] = (0..<20).map { _ in
        let s0 = CFAbsoluteTimeGetCurrent() * 1000.0
        malloc_zone_pressure_relief(nil, 0)
        return CFAbsoluteTimeGetCurrent() * 1000.0 - s0
    }.sorted()
    print("  CLEAN 50 OPENINGS phys_footprint: start=\(String(format: "%.2f", startMB))MB, \(checkpoints.joined(separator: ", ")), peak=\(String(format: "%.2f", peakMB))MB, afterRelief=\(String(format: "%.2f", afterReliefMB))MB")
    print(String(format: "  CLEAN malloc_zone_pressure_relief(nil, 0): first=%.3f ms, p50=%.3f ms, p95=%.3f ms, max=%.3f ms",
                 firstReliefMs, reliefSamples[reliefSamples.count / 2], reliefSamples[Int(Double(reliefSamples.count - 1) * 0.95)], reliefSamples.last ?? 0))
    exit(0)
}

print("Loaded \(themes.count) themes and \(kbFixtures.count) keyboard/variant fixtures.")

// ============================================================================
// GROUP 1: TOO LITTLE REDRAWN (Targeted + 1,200-step Randomized Pixel Diff)
// ============================================================================
print("\n--- GROUP 1: PARTIAL REDRAW & STALE PIXELS ---")

// F1.1: Moving state.cursor inside preedit must redraw the preedit caret
do {
    let delegate = ReviewDelegate()
    let (container, kbView, store) = makeView(config: baseConfig, theme: blankTheme, delegate: delegate)
    _ = container
    let st1 = makeState(preedit: "nihaoshijie", cursor: 11, count: 6)
    kbView.update(state: st1)
    kbView.layoutIfNeeded()
    store.renderFull(kbView)

    resetInvalidations(kbView)
    let st2 = makeState(preedit: "nihaoshijie", cursor: 2, count: 6)
    kbView.update(state: st2)
    flushPartialInvalidations(kbView: kbView, store: store)
    let diff = compareRGBA(store.rgbaBytes(), renderReference(kbView))
    expect(
        diff.maxChannelDelta <= 2,
        "F1.1 state.cursor move in preedit must redraw caret (diffPx=\(diff.diffPixels), maxDelta=\(diff.maxChannelDelta))"
    )
}

// F1.2: hasComposition flips Undo key availability when voice is unavailable
do {
    var undoCfg = baseConfig
    var rows = undoCfg.rows
    if rows.count > 2, !rows[2].isEmpty {
        // Place Undo key on row 2 (well below candidateBarDrawingBounds)
        rows[2][0] = KeyTaoKeySpec(label: "撤销", value: "undo", action: .edit("undo"))
        undoCfg.rows = rows
    }
    let delegate = ReviewDelegate()
    delegate.canUndo = false
    let (container, kbView, store) = makeView(config: undoCfg, theme: blankTheme, delegate: delegate)
    _ = container
    kbView.updateVoiceInput(featureAvailable: false, fieldAllowed: false, phase: .idle)
    // Start with the same schemaName already set (realistic idle state before typing)
    kbView.update(state: makeState(preedit: "", count: 0, schemaName: "键道6"))
    kbView.layoutIfNeeded()
    store.renderFull(kbView)

    resetInvalidations(kbView)
    // Now composition begins -> controller's keyboardViewCanUndo becomes true because currentState.hasComposition == true
    delegate.canUndo = true
    kbView.update(state: makeState(preedit: "ni", count: 4, schemaName: "键道6"))
    flushPartialInvalidations(kbView: kbView, store: store)
    let diff = compareRGBA(store.rgbaBytes(), renderReference(kbView))
    expect(
        diff.maxChannelDelta <= 2,
        "F1.2 Undo key on row 2 must brighten when hasComposition flips true without voice (diffPx=\(diff.diffPixels), maxDelta=\(diff.maxChannelDelta))"
    )
}

// F1.3: Inline candidate scroll invalidates only candidateBarHeightDp without shadow padding
do {
    var shadowTheme = peachTheme
    shadowTheme.mobile.keyboard.key.shadowBlur = 6
    shadowTheme.mobile.keyboard.key.shadowOffsetY = 5
    shadowTheme.mobile.keyboard.key.shadowColor = KeyTaoThemeColor(red: 0, green: 0, blue: 0, alpha: 220)
    shadowTheme.mobile.candidateBar.background = KeyTaoThemeColor(red: 0, green: 0, blue: 0, alpha: 0)
    let delegate = ReviewDelegate()
    let (container, kbView, store) = makeView(config: baseConfig, theme: shadowTheme, delegate: delegate)
    _ = container
    let st = makeState(preedit: "cs", count: 12, highlighted: 0)
    kbView.update(state: st)
    kbView.layoutIfNeeded()
    store.renderFull(kbView)

    resetInvalidations(kbView)
    kbView.scrollInlineCandidatesForTesting(to: 140)
    flushPartialInvalidations(kbView: kbView, store: store)
    let diff = compareRGBA(store.rgbaBytes(), renderReference(kbView), widthPx: store.widthPx)
    expect(
        diff.maxChannelDelta <= 2,
        "F1.3 inline candidate scroll must clear selected chip shadow below candidateBarHeightDp (diffPx=\(diff.diffPixels), maxDelta=\(diff.maxChannelDelta), \(diff.worstInfo))"
    )
}

// F1.4: invalidateEditAvailabilityIfNeeded misses asciiAction edit key and leaves VoiceOver traits stale
do {
    var cfg = baseConfig
    var rows = cfg.rows
    if !rows.isEmpty, rows[0].count >= 2 {
        // Key 0: standard edit action (check accessibilityElementsDirty)
        rows[0][0] = KeyTaoKeySpec(label: "撤销", value: "undo", action: .edit("undo"))
        // Key 1: asciiAction-only edit key (active in English mode)
        rows[0][1] = KeyTaoKeySpec(label: "q", value: "q", action: .input("q"), asciiAction: .edit("undo"))
        cfg.rows = rows
    }
    let delegate = ReviewDelegate()
    delegate.canUndo = false
    let (container, kbView, _) = makeView(config: cfg, theme: blankTheme, delegate: delegate)
    _ = container
    // Populate accessibilityElements cache while undo is disabled
    let beforeEls = (kbView.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
    let beforeUndo = beforeEls.first(where: { $0.accessibilityIdentifier == "keytao-key-edit-undo" })
    let beforeUndoDisabled = beforeUndo?.accessibilityTraits.contains(.notEnabled) ?? false
    delegate.canUndo = true
    kbView.invalidateEditAvailabilityIfNeeded()
    let afterEls = (kbView.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
    let afterUndo = afterEls.first(where: { $0.accessibilityIdentifier == "keytao-key-edit-undo" })
    let afterUndoDisabled = afterUndo?.accessibilityTraits.contains(.notEnabled) ?? true
    expect(
        beforeUndo != nil && beforeUndoDisabled && !afterUndoDisabled,
        "F1.4a invalidateEditAvailabilityIfNeeded must mark accessibilityElementsDirty so .notEnabled clears (found=\(beforeUndo != nil), before=\(beforeUndoDisabled), after=\(afterUndoDisabled))"
    )

    // Now test asciiAction-only edit key in English mode
    var asciiOnlyCfg = baseConfig
    var aRows = asciiOnlyCfg.rows
    aRows[0][0] = KeyTaoKeySpec(label: "q", value: "q", action: .input("q"), asciiAction: .edit("undo"))
    asciiOnlyCfg.rows = aRows
    asciiOnlyCfg.asciiRows = aRows
    let delegate2 = ReviewDelegate()
    delegate2.canUndo = false
    let (c2, kb2, _) = makeView(config: asciiOnlyCfg, theme: blankTheme, delegate: delegate2)
    _ = c2
    kb2.update(state: makeState(preedit: "", count: 0, asciiMode: true))
    resetInvalidations(kb2)
    delegate2.canUndo = true
    kb2.invalidateEditAvailabilityIfNeeded()
    expect(
        kb2.keyboardFullRedrawCountForTesting > 0 || !kb2.keyboardInvalidatedRectsForTesting.isEmpty,
        "F1.4b invalidateEditAvailabilityIfNeeded must redraw asciiAction edit key in English mode"
    )
}

// F1.5: Inline candidate scroll must refresh accessibilityElements
do {
    let delegate = ReviewDelegate()
    let (container, kbView, _) = makeView(config: baseConfig, theme: blankTheme, delegate: delegate)
    _ = container
    kbView.update(state: makeState(preedit: "cs", count: 12))
    kbView.layoutIfNeeded()
    let beforeFrames = (kbView.accessibilityElements ?? [])
        .compactMap { $0 as? UIAccessibilityElement }
        .filter { $0.accessibilityIdentifier == "keytao-candidate-0" }
        .map(\.accessibilityFrameInContainerSpace)
    kbView.scrollInlineCandidatesForTesting(to: 160)
    let afterFrames = (kbView.accessibilityElements ?? [])
        .compactMap { $0 as? UIAccessibilityElement }
        .filter { $0.accessibilityIdentifier == "keytao-candidate-0" }
        .map(\.accessibilityFrameInContainerSpace)
    expect(
        !beforeFrames.isEmpty && beforeFrames != afterFrames,
        "F1.5 inline candidate scroll must mark accessibilityElementsDirty (before=\(beforeFrames), after=\(afterFrames))"
    )
}

// F1.6: 1,200-step randomized differential pixel test (accumulated partial redraws vs fresh uncached reference)
do {
    let seed: UInt64 = 0x5EED2026
    var rng = SeededRNG(seed: seed)
    let delegate = ReviewDelegate()
    var activeThemeName = themes[0].name
    var activeTheme = themes[0].theme
    var activeConfig = baseConfig
    // Include an edit:undo key on row 2 so composition/undo interactions are covered in the fuzz too
    var rows = activeConfig.rows
    if rows.count > 2, !rows[2].isEmpty {
        rows[2][0] = KeyTaoKeySpec(label: "撤销", value: "undo", action: .edit("undo"))
        activeConfig.rows = rows
    }
    var (container, kbView, store) = makeView(config: activeConfig, theme: activeTheme, delegate: delegate)
    // The moving AI icon would differ between two pictures taken at different moments.
    KeyTaoIOSKeyboardView.sparklePhaseForTesting = 0.25
    defer { KeyTaoIOSKeyboardView.sparklePhaseForTesting = nil }
    let totalSteps = 1200
    var failedSteps = 0
    var firstFailureSummary: String?
    var failureReasons: [String: Int] = [:]
    var sampleDiagnostics: [String] = []

    let sampleStates: [() -> (String, KeyTaoImeState)] = [
        { ("state_empty", .empty) },
        { ("state_typing_short", makeState(preedit: "sj", cursor: 2, count: 6, highlighted: 0)) },
        { ("state_typing_cursor_mid", makeState(preedit: "nihaoshijie", cursor: 3, count: 6, highlighted: 0)) },
        { ("state_typing_cursor_end", makeState(preedit: "nihaoshijie", cursor: 11, count: 6, highlighted: 0)) },
        { ("state_typing_hl2", makeState(preedit: "sj", cursor: 2, count: 6, highlighted: 2)) },
        { ("state_typing_page1", makeState(preedit: "sj", cursor: 2, count: 6, highlighted: 0, page: 1, canPrev: true, canNext: true)) },
        { ("state_ascii", makeState(preedit: "", count: 0, asciiMode: true)) },
        { ("state_temp_en", makeState(preedit: "Hello", cursor: 5, count: 2, asciiMode: false)) },
        { ("state_chord", makeState(preedit: "ab", cursor: 2, count: 4, chordComposer: true)) },
        { ("state_schema_b", makeState(preedit: "", count: 0, schemaId: "luna", schemaName: "明月")) },
        { ("state_post_habit", makeState(preedit: "", count: 0, prediction: true, cloudWords: ["你好", "谢谢", "明天见"])) },
    ]
    var curState = KeyTaoImeState.empty

    for step in 0..<totalSteps {
        resetInvalidations(kbView)
        let op = rng.int(in: 0..<24)
        var actionName = ""
        switch op {
        case 0...3:
            let pick = sampleStates[rng.int(in: 0..<sampleStates.count)]()
            actionName = pick.0
            curState = pick.1
            delegate.canUndo = curState.hasComposition || rng.bool()
            kbView.update(state: curState)
        case 4:
            actionName = "shift_tap"
            kbView.dispatchKeyCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.shift, value: nil, fallbackValue: nil))
        case 5:
            let layers = ["letters", "numbers", "symbols", "symbols_emoji_face"]
            let l = layers[rng.int(in: 0..<layers.count)]
            actionName = "layer_\(l)"
            kbView.dispatchKeyCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: l, fallbackValue: nil))
        case 6:
            let picked = themes[rng.int(in: 0..<themes.count)]
            actionName = "theme_\(picked.name)"
            activeThemeName = picked.name
            activeTheme = picked.theme
            kbView.update(theme: activeTheme)
        case 7:
            actionName = "config_adjust"
            var next = activeConfig
            next.candidateFontScale = rng.bool() ? 1.0 : 1.15
            next.keyHintVisible = rng.bool()
            next.mnemonicHintsEnabled = rng.bool()
            activeConfig = next
            kbView.update(config: activeConfig)
        case 8:
            actionName = "scroll_inline_candidates"
            kbView.scrollInlineCandidatesForTesting(to: CGFloat(rng.int(in: 0..<180)))
        case 9:
            actionName = "toggle_expanded"
            kbView.tapForTesting(at: CGPoint(x: kbView.bounds.width - 62, y: activeConfig.candidateBarHeightDp * 0.5), timestamp: Double(step) + 1)
        case 10:
            actionName = "ai_row_typing"
            let cands = [KeyTaoCandidate(text: "补全一", comment: nil, index: 6), KeyTaoCandidate(text: "补全二", comment: nil, index: 7)]
            kbView.updateCloudPredictions(candidates: cands, postCommit: false, loading: rng.bool(), predictionSource: "ai", nowMs: Int64(step) * 500 + 1000)
        case 11:
            actionName = "ai_row_habit"
            let cands = [KeyTaoCandidate(text: "习惯一", comment: nil, index: 0), KeyTaoCandidate(text: "习惯二", comment: nil, index: 1)]
            kbView.updateCloudPredictions(candidates: cands, postCommit: true, loading: false, predictionSource: "habit", nowMs: Int64(step) * 500 + 1000)
        case 12:
            actionName = "habit_menu"
            kbView.presentHabitSuggestionMenuForTesting("习惯一")
        case 13:
            actionName = "clipboard_suggestion"
            if rng.bool() {
                kbView.update(clipboardSuggestions: [KeyTaoClipboardSuggestionItem(key: "k\(step)", text: "粘贴内容\(step)", copiedAt: 1000)])
            } else {
                kbView.update(clipboardSuggestions: [])
            }
        case 14:
            let phases: [KeyTaoVoiceDisplayPhase] = [.idle, .listening, .converting]
            let ph = phases[rng.int(in: 0..<phases.count)]
            actionName = "voice_\(ph)"
            kbView.updateVoiceInput(featureAvailable: rng.bool(), fieldAllowed: rng.bool(), phase: ph)
        case 15:
            actionName = "host_traits_private"
            let secure = rng.bool()
            kbView.update(hostTraits: KeyTaoHostTraits(
                returnKeyType: secure ? .go : .default,
                keyboardType: secure ? .asciiCapable : .default,
                autocapitalizationType: .none,
                isSecureTextEntry: secure
            ))
        case 16:
            actionName = "rime_options"
            kbView.update(rimeOptions: KeyTaoRimeOptionsState(
                schemas: [KeyTaoRimeSchema(id: "keytao", name: "键道6")],
                currentSchema: KeyTaoRimeSchema(id: "keytao", name: "键道6"),
                englishSchemaID: "easy_en",
                switches: [],
                options: ["ascii_mode": rng.bool()],
                packages: []
            ))
        case 17:
            actionName = "memory_warning_release_caches"
            kbView.releaseCaches(redraw: true)
        case 18:
            actionName = "disappear_reappear"
            kbView.releaseTransientCachesOnDisappear()
            kbView.setNeedsDisplay()
        case 19:
            actionName = "size_change"
            let newW: CGFloat = rng.bool() ? 440 : 390
            let newH = activeConfig.candidateBarHeightDp + activeConfig.effectiveKeyboardHeightDp
            container.frame = CGRect(x: 0, y: 0, width: newW, height: newH)
            kbView.frame = container.bounds
            kbView.layoutIfNeeded()
            store = PixelBackingStore(size: kbView.bounds.size, scale: scale3x)
            store.renderFull(kbView)
            continue
        case 20:
            actionName = "edit_availability_flip"
            delegate.canUndo.toggle()
            kbView.invalidateEditAvailabilityIfNeeded()
        case 21:
            actionName = "switch_hint"
            kbView.showSwitchHint("已切换", duration: 2.0)
        case 22:
            actionName = "backspace_preview"
            if rng.bool() {
                kbView.showBackspaceDeletionPreview("删除的文字", pendingSelection: false)
            } else {
                kbView.showBackspaceDeletionPreview("", pendingSelection: false)
            }
        default:
            actionName = "key_tap_clean"
            let pt = CGPoint(x: kbView.bounds.width * 0.45, y: activeConfig.candidateBarHeightDp + 40)
            let tok = NSObject()
            let id = ObjectIdentifier(tok)
            kbView.touchDownForTesting(id: id, at: pt, timestamp: Double(step) + 0.1)
            kbView.touchUpForTesting(id: id, at: pt, timestamp: Double(step) + 0.15)
            kbView.clearActiveTouches()
            kbView.cancelPressEffects()
        }

        // Flush accumulated partial redraws and settle animations
        kbView.layoutIfNeeded()
        flushPartialInvalidations(kbView: kbView, store: store)

        // Compare accumulated backing store vs uncached reference from scratch
        let diff: PixelDiff = autoreleasepool {
            compareRGBA(store.rgbaBytes(), renderReference(kbView), widthPx: store.widthPx)
        }
        if diff.maxChannelDelta > 2 {
            failedSteps += 1
            failureReasons[actionName, default: 0] += 1
            let line = "step=\(step) op=\(actionName) theme=\(activeThemeName) canUndo=\(delegate.canUndo) diffPx=\(diff.diffPixels) maxDelta=\(diff.maxChannelDelta) \(diff.worstInfo)"
            if firstFailureSummary == nil {
                firstFailureSummary = line
            }
            if sampleDiagnostics.count < 10 {
                sampleDiagnostics.append(line)
            }
            // Re-sync backing store after recording so subsequent steps test independently
            store.renderFull(kbView)
        }
    }
    print("  F1.6 fuzz summary (seed=0x\(String(seed, radix: 16)), steps=\(totalSteps)): failedSteps=\(failedSteps), first=\(firstFailureSummary ?? "none")")
    for d in sampleDiagnostics {
        print("    F1.6 sample: \(d)")
    }
    if !failureReasons.isEmpty {
        let top = failureReasons.sorted { $0.value > $1.value }.prefix(10).map { "\($0.key)=\($0.value)" }.joined(separator: ", ")
        print("  F1.6 failure breakdown: \(top)")
    }
    expect(failedSteps == 0, "F1.6 1200-step partial-redraw pixel fuzz (seed=0x\(String(seed, radix: 16))) must have 0 steps >2/channel (failed=\(failedSteps))")
}

// ============================================================================
// GROUP 2: DRAW & TEXT CACHE STALENESS / ARTIFACTS
// ============================================================================
print("\n--- GROUP 2: DRAW & TEXT CACHES ---")

// F2.1: browseCellImageCache crops wide emoji-layer glyphs to 38x38pt
do {
    var emojiCfg = baseConfig
    let tabRow = [
        KeyTaoKeySpec(label: "表情", value: "symbols_emoji_face", action: KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: "symbols_emoji_face", fallbackValue: nil)),
        KeyTaoKeySpec(label: "手势", value: "symbols_emoji_hand", action: KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: "symbols_emoji_hand", fallbackValue: nil)),
    ]
    // Wide non-wideBrowseCell item in emoji layer (e.g. 2 emojis or wide kaomoji <= 3 chars)
    let bodyRow = [
        KeyTaoKeySpec(label: "😀😀", value: "😀😀", action: KeyTaoKeyCommand(type: KeyTaoCommandType.directInput, value: "😀😀", fallbackValue: nil)),
        KeyTaoKeySpec(label: "🎉🎊", value: "🎉🎊", action: KeyTaoKeyCommand(type: KeyTaoCommandType.directInput, value: "🎉🎊", fallbackValue: nil)),
    ]
    let footerRow = [KeyTaoKeySpec(label: "ABC", value: "letters", action: KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: "letters", fallbackValue: nil))]
    var cust = emojiCfg.customRows
    cust["symbols_emoji_face"] = [tabRow, bodyRow, footerRow]
    emojiCfg.customRows = cust

    let delegate = ReviewDelegate()
    let (container, kbView, store) = makeView(config: emojiCfg, theme: blankTheme, delegate: delegate)
    _ = container
    kbView.dispatchKeyCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: "symbols_emoji_face", fallbackValue: nil))
    kbView.layoutIfNeeded()
    KeyTaoIOSKeyboardView.bypassDrawCachesForTesting = false
    store.renderFull(kbView)
    let diff = compareRGBA(store.rgbaBytes(), renderReference(kbView))
    expect(
        diff.maxChannelDelta <= 2,
        "F2.1 browseCellImageCache must not clip wide glyphs >38pt in emoji layer (diffPx=\(diff.diffPixels), maxDelta=\(diff.maxChannelDelta))"
    )
}

// F2.2: keySurfaceCache group-opacity mismatch on dimmed unsupported edit keys (alpha=0.38)
do {
    var editCfg = baseConfig
    var rows = editCfg.rows
    rows[0][0] = KeyTaoKeySpec(label: "撤销", value: "undo", action: .edit("undo"))
    editCfg.rows = rows
    var strongShadowTheme = peachTheme
    strongShadowTheme.mobile.keyboard.key.shadowBlur = 5
    strongShadowTheme.mobile.keyboard.key.shadowOffsetY = 4
    strongShadowTheme.mobile.keyboard.key.shadowColor = KeyTaoThemeColor(red: 0, green: 0, blue: 0, alpha: 240)
    strongShadowTheme.mobile.keyboard.key.borderWidth = 2
    strongShadowTheme.mobile.keyboard.key.borderColor = KeyTaoThemeColor(red: 0, green: 0, blue: 0, alpha: 255)
    let delegate = ReviewDelegate()
    delegate.canUndo = false
    let (container, kbView, store) = makeView(config: editCfg, theme: strongShadowTheme, delegate: delegate)
    _ = container
    KeyTaoIOSKeyboardView.bypassDrawCachesForTesting = false
    store.renderFull(kbView)
    let diff = compareRGBA(store.rgbaBytes(), renderReference(kbView))
    expect(
        diff.maxChannelDelta <= 2,
        "F2.2 keySurfaceCache on alpha=0.38 unsupported edit key must match uncached draw (diffPx=\(diff.diffPixels), maxDelta=\(diff.maxChannelDelta), \(diff.worstInfo))"
    )
}

// F2.3: KeyTaoIOSTextMetrics lineCache must preserve color space (sRGB vs P3), font descriptors, and clear on theme change
do {
    KeyTaoIOSTextMetrics.clearCaches()
    let fReg = UIFont.systemFont(ofSize: 18, weight: .regular)
    let fBold = UIFont.systemFont(ofSize: 18, weight: .bold)
    print("  F2.3 info: systemFont regular='\(fReg.fontName)' bold='\(fBold.fontName)'")
    let srgbRed = UIColor(red: 1.0, green: 0.0, blue: 0.0, alpha: 1.0)
    let p3Red = UIColor(displayP3Red: 1.0, green: 0.0, blue: 0.0, alpha: 1.0)
    let box = CGRect(x: 0, y: 0, width: 120, height: 32)
    UIGraphicsBeginImageContextWithOptions(box.size, false, 3.0)
    let beforeP3 = KeyTaoIOSTextMetrics.uncachedLineCreateCount
    _ = KeyTaoIOSTextMetrics.drawText("测", in: box, color: srgbRed, font: fReg, alignment: .center)
    _ = KeyTaoIOSTextMetrics.drawText("测", in: box, color: p3Red, font: fReg, alignment: .center)
    let afterP3 = KeyTaoIOSTextMetrics.uncachedLineCreateCount
    UIGraphicsEndImageContext()
    expect(
        afterP3 - beforeP3 == 2,
        "F2.3a lineCache must not collide Display P3 and sRGB colors (misses=\(afterP3 - beforeP3))"
    )
    // Two fonts with identical fontName can still differ if a variable font or symbolic trait/descriptor differs
    let desc1 = fReg.fontDescriptor
    let desc2 = desc1.addingAttributes([.featureSettings: [[UIFontDescriptor.FeatureKey.type: kNumberSpacingType, .selector: kMonospacedNumbersSelector]]])
    let fProp = UIFont(descriptor: desc1, size: 18)
    let fMono = UIFont(descriptor: desc2, size: 18)
    if fProp.fontName == fMono.fontName {
        KeyTaoIOSTextMetrics.clearCaches()
        let w1 = KeyTaoIOSTextMetrics.measureWidth("11111", font: fProp)
        let w2 = KeyTaoIOSTextMetrics.measureWidth("11111", font: fMono)
        let line1 = CTLineCreateWithAttributedString(NSAttributedString(string: "11111", attributes: [.font: fMono]))
        let realW2 = CGFloat(CTLineGetTypographicBounds(line1, nil, nil, nil))
        if abs(realW2 - w1) > 0.5 {
            expect(
                abs(w2 - realW2) < 0.1,
                "F2.3b measureWidth must not collide fonts with same fontName but different descriptors (got=\(w2), real=\(realW2))"
            )
            UIGraphicsBeginImageContextWithOptions(box.size, false, 3.0)
            let beforeDesc = KeyTaoIOSTextMetrics.uncachedLineCreateCount
            _ = KeyTaoIOSTextMetrics.drawText("11111", in: box, color: srgbRed, font: fProp, alignment: .center)
            _ = KeyTaoIOSTextMetrics.drawText("11111", in: box, color: srgbRed, font: fMono, alignment: .center)
            let afterDesc = KeyTaoIOSTextMetrics.uncachedLineCreateCount
            UIGraphicsEndImageContext()
            expect(
                afterDesc - beforeDesc == 2,
                "F2.3c lineCache must not collide fonts with same fontName but different descriptors (misses=\(afterDesc - beforeDesc))"
            )
        }
    }
}

// ============================================================================
// GROUP 3: OLD SETTINGS / STALE PROCESS CACHE
// ============================================================================
print("\n--- GROUP 3: PROCESS CACHE & SETTINGS INVALIDATION ---")

// Helper to set exact mtime on a file
func setMtime(_ url: URL, sec: Int, nsec: Int = 0) {
    var times = [timespec(tv_sec: sec, tv_nsec: nsec), timespec(tv_sec: sec, tv_nsec: nsec)]
    url.path.withCString { _ = utimensat(AT_FDCWD, $0, &times, 0) }
}

// F3.1 & F3.2: Same size + same mtime (in-place or atomic rename with preserved mtime) returns stale config & theme
do {
    let testRoot = userDataDir
    try? fm.createDirectory(at: testRoot, withIntermediateDirectories: true)
    try? fm.createDirectory(at: testRoot.appendingPathComponent("keyboards"), withIntermediateDirectories: true)
    try? fm.createDirectory(at: testRoot.appendingPathComponent("themes"), withIntermediateDirectories: true)
    let kbYaml = testRoot.appendingPathComponent("keyboard.yaml")
    let cfgJson = testRoot.appendingPathComponent("ios_ime.json")
    let themeYaml = testRoot.appendingPathComponent("theme.yaml")

    // Write initial files (exact same byte length!)
    let kbV1 = "active: kb_aaa\n"
    let kbV2 = "active: kb_bbb\n"
    let cfgA = "{\"keyHintVisible\": true}\n"
    let cfgB = "{\"keyHintVisible\":false}\n"

    try! kbV1.write(to: kbYaml, atomically: true, encoding: .utf8)
    try! cfgA.write(to: cfgJson, atomically: true, encoding: .utf8)
    setMtime(kbYaml, sec: 1700000100, nsec: 0)
    setMtime(cfgJson, sec: 1700000100, nsec: 0)

    ReviewStubRuntime.shared.resolveKeyboardHandler = { path in
        guard let path, let content = try? String(contentsOfFile: path, encoding: .utf8) else { return qwertyJson }
        if content.contains("kb_bbb") {
            return qwertyJson.replacingOccurrences(of: "\"keytao.qwerty26\"", with: "\"user.kb_bbb\"")
        }
        return qwertyJson.replacingOccurrences(of: "\"keytao.qwerty26\"", with: "\"user.kb_aaa\"")
    }

    let eng1 = KeyTaoIOSEngine(userRoot: testRoot)
    let c1 = eng1.loadConfig()
    expect(c1.id == "user.kb_aaa" && c1.keyHintVisible == true, "F3.1 setup initial load (id=\(c1.id), hint=\(c1.keyHintVisible))")

    // Atomic rename with new inode, SAME size, SAME mtime (backup restore / sync / same-second write)
    let tmpKb = testRoot.appendingPathComponent("keyboard.yaml.tmp")
    let tmpCfg = testRoot.appendingPathComponent("config.json.tmp")
    try! kbV2.write(to: tmpKb, atomically: false, encoding: .utf8)
    try! cfgB.write(to: tmpCfg, atomically: false, encoding: .utf8)
    setMtime(tmpKb, sec: 1700000100, nsec: 0)
    setMtime(tmpCfg, sec: 1700000100, nsec: 0)
    _ = rename(tmpKb.path, kbYaml.path)
    _ = rename(tmpCfg.path, cfgJson.path)

    // Fresh VC / fresh engine in same process!
    let eng2 = KeyTaoIOSEngine(userRoot: testRoot)
    let c2 = eng2.loadConfig()
    expect(
        c2.id == "user.kb_bbb" && c2.keyHintVisible == false,
        "F3.1/F3.2 atomic rename with same size & mtime must invalidate processCache (got id=\(c2.id), keyHintVisible=\(c2.keyHintVisible))"
    )

    // F3.3: Library entry keyboards/user.kb_bbb.json changed while keyboard.yaml stays untouched!
    let libFile = testRoot.appendingPathComponent("keyboards/user.kb_bbb.json")
    try! "v1".write(to: libFile, atomically: true, encoding: .utf8)
    ReviewStubRuntime.shared.resolveKeyboardHandler = { _ in
        let marker = (try? String(contentsOf: libFile, encoding: .utf8)) ?? "v1"
        return qwertyJson.replacingOccurrences(of: "\"keytao.qwerty26\"", with: "\"user.kb_\(marker)\"")
    }
    let eng3 = KeyTaoIOSEngine(userRoot: testRoot)
    let c3 = eng3.loadConfig()
    expect(c3.id == "user.kb_v1", "F3.3 setup initial library load (id=\(c3.id))")

    // Edit the library file in keyboards/ WITHOUT touching keyboard.yaml!
    try! "v2_edited_in_app".write(to: libFile, atomically: true, encoding: .utf8)
    let eng4 = KeyTaoIOSEngine(userRoot: testRoot)
    let c4 = eng4.loadConfig()
    expect(
        c4.id == "user.kb_v2_edited_in_app",
        "F3.3 editing keyboards/<id>.json while keyboard.yaml is unchanged must invalidate processCache (got id=\(c4.id))"
    )

    // Same for themes/<id>.json while theme.yaml is unchanged!
    let themeLibFile = testRoot.appendingPathComponent("themes/user.custom.json")
    try! "active: user.custom\n".write(to: themeYaml, atomically: true, encoding: .utf8)
    try! "light".write(to: themeLibFile, atomically: true, encoding: .utf8)
    let themeJsonA = themes[0].json
    let themeJsonB = themes.last!.json
    ReviewStubRuntime.shared.resolveThemeHandler = { _, _ in
        let marker = (try? String(contentsOf: themeLibFile, encoding: .utf8)) ?? "light"
        return marker == "edited" ? themeJsonB : themeJsonA
    }
    let engT1 = KeyTaoIOSEngine(userRoot: testRoot)
    let (t1, _) = engT1.resolveTheme(systemColorScheme: .light)
    try! "edited".write(to: themeLibFile, atomically: true, encoding: .utf8)
    let engT2 = KeyTaoIOSEngine(userRoot: testRoot)
    let (t2, _) = engT2.resolveTheme(systemColorScheme: .light)
    expect(
        t1.mobile.keyboard.background != t2.mobile.keyboard.background,
        "F3.3b editing themes/<id>.json while theme.yaml is unchanged must invalidate theme processCache (t1=\(t1.mobile.keyboard.background), t2=\(t2.mobile.keyboard.background))"
    )

    // F3.4: Damaged/missing library entry returns fallback with `problem`, gets cached in processCache, then repaired!
    let missingLib = testRoot.appendingPathComponent("keyboards/user.missing.json")
    try? fm.removeItem(at: missingLib)
    try! "active: user.missing\n".write(to: kbYaml, atomically: true, encoding: .utf8)
    ReviewStubRuntime.shared.resolveKeyboardHandler = { _ in
        if fm.fileExists(atPath: missingLib.path) {
            return qwertyJson.replacingOccurrences(of: "\"keytao.qwerty26\"", with: "\"user.repaired\"")
        }
        // Fallback response with `problem` object (exactly what Rust returns for missing/broken keyboard)
        return qwertyJson.replacingOccurrences(
            of: "\"id\":",
            with: "\"problem\":{\"code\":\"missing_keyboard\",\"message\":\"not found\"},\"id\":"
        )
    }
    let engD1 = KeyTaoIOSEngine(userRoot: testRoot)
    let cd1 = engD1.loadConfig()
    expect(cd1.id == "keytao.qwerty26", "F3.4 setup fallback load (id=\(cd1.id))")
    // Now repair the missing library file without touching keyboard.yaml
    try! "repaired".write(to: missingLib, atomically: true, encoding: .utf8)
    let engD2 = KeyTaoIOSEngine(userRoot: testRoot)
    let cd2 = engD2.loadConfig()
    expect(
        cd2.id == "user.repaired",
        "F3.4 fallback keyboard with problem must not be cached permanently after library entry is repaired (got id=\(cd2.id))"
    )

    // F3.5: In-place modification of a font file inside fonts/ does not change directory mtime
    let fontsDir = testRoot.appendingPathComponent("fonts", isDirectory: true)
    try? fm.createDirectory(at: fontsDir, withIntermediateDirectories: true)
    let fontFile = fontsDir.appendingPathComponent("custom.ttf")
    try! Data("AAAA".utf8).write(to: fontFile)
    let stampBefore = KeyTaoIOSImportedFontRegistry.directoryMtimeSignature(at: fontsDir.path)
    // Modify existing font file in-place (truncate + write without unlink/rename)
    let fh = try! FileHandle(forWritingTo: fontFile)
    fh.truncateFile(atOffset: 0)
    fh.write(Data("BBBBBBBB".utf8))
    fh.closeFile()
    let stampAfter = KeyTaoIOSImportedFontRegistry.directoryMtimeSignature(at: fontsDir.path)
    expect(
        stampBefore != stampAfter,
        "F3.5 in-place modification of font file inside fonts/ must change font signature (before=\(stampBefore), after=\(stampAfter))"
    )
}

// ============================================================================
// GROUP 4: LAZY JSON SLICING DIFFERENTIAL & 2,000-MUTATION FUZZ
// ============================================================================
print("\n--- GROUP 4: LAZY JSON SLICING DIFFERENTIAL ---")

// 4a. All built-in keyboards & variants must match full decoder 100%
do {
    var kbMismatches = 0
    for (name, json) in kbFixtures {
        let lazyRes = KeyTaoIOSImeConfig.decodeKeyboardWithProblem(json: json)
        let refRes = decodeKeyboardFullReference(json: json)
        let samePresence = (lazyRes.config != nil) == (refRes.config != nil)
        var sameContent = samePresence
        if let lc = lazyRes.config, let rc = refRes.config {
            let sameRows = lc.rows == rc.rows
                && lc.asciiRows == rc.asciiRows
                && lc.numberRows == rc.numberRows
                && lc.symbolRows == rc.symbolRows
                && lc.customRows == rc.customRows
                && Set(lc.customLayerKeys) == Set(rc.customRows.keys)
            sameContent = sameRows
        }
        if !sameContent {
            kbMismatches += 1
            print("  MISMATCH built-in \(name)")
        }
    }
    expect(kbMismatches == 0, "F4.0 all \(kbFixtures.count) built-in keyboards & variants match full decoder (mismatches=\(kbMismatches))")
}

// 4b. Targeted edge cases that break KeyTaoRawJsonLayerExtractor vs full JSONDecoder
do {
    let validMin = #"{"id":"t","rows":[[{"label":"a","value":"a"}]]}"#
    let cases: [(name: String, json: String)] = [
        ("corrupt_numberRows_syntax", #"{"id":"t","rows":[[{"label":"a"}]],"numberRows":[[{"label":"1"} broken]]}"#),
        ("mismatched_brackets_in_symbolRows", #"{"id":"t","rows":[[{"label":"a"}]],"symbolRows":[[{"label":"!"})]}"#),
        ("trailing_garbage_after_root", validMin + " GARBAGE_BYTES"),
        ("trailing_comma_top_level", #"{"id":"t","rows":[[{"label":"a"}]],}"#),
        ("trailing_comma_in_layers", #"{"id":"t","rows":[[{"label":"a"}]],"layers":{"x":[[{"label":"1"}]],}}"#),
        ("dup_numberRows_null_override", #"{"id":"t","rows":[[{"label":"a"}]],"numberRows":[[{"label":"1"}]],"numberRows":null}"#),
        ("dup_layers_null_override", #"{"id":"t","rows":[[{"label":"a"}]],"layers":{"foo":[[{"label":"1"}]]},"layers":null}"#),
        ("dup_layer_key_empty_override", #"{"id":"t","rows":[[{"label":"a"}]],"layers":{"foo":[[{"label":"1"}]],"foo":[]}}"#),
        ("corrupt_layers_object", #"{"id":"t","rows":[[{"label":"a"}]],"layers":{"foo":[[{"label":"1"}]] broken}}"#),
        ("empty_after_norm_layer_hasLayer", #"{"id":"t","rows":[[{"label":"a"}]],"layers":{"symbols_emoji_fake":[[]]}}"#),
        ("object_rows_layer_form", #"{"id":"t","rows":[[{"label":"a"}]],"layers":{"user_obj":{"rows":[[{"label":"★","value":"★"}]]}}}"#),
        ("unicode_escape_numberRows_key", #"{"id":"t","rows":[[{"label":"a"}]],"\u006eumberRows":[[{"label":"9"}]]}"#),
        ("deep_nesting_600_in_numberRows", #"{"id":"t","rows":[[{"label":"a"}]],"numberRows":"# + String(repeating: "[", count: 600) + String(repeating: "]", count: 600) + "}"),
    ]
    for (name, json) in cases {
        let lazyRes = KeyTaoIOSImeConfig.decodeKeyboardWithProblem(json: json)
        let refRes = decodeKeyboardFullReference(json: json)
        var match = (lazyRes.config != nil) == (refRes.config != nil)
        if let lc = lazyRes.config, let rc = refRes.config {
            // Check hasLayer & customLayerKeys BEFORE forcing decode!
            let keysBefore = Set(lc.customLayerKeys)
            let refKeys = Set(rc.customRows.keys)
            let hasEmojiMatch = keysBefore == refKeys
                && lc.hasLayer(KeyTaoKeyboardLayer("symbols_emoji_fake")) == (rc.customRows["symbols_emoji_fake"] != nil)
            match = hasEmojiMatch
                && lc.numberRows == rc.numberRows
                && lc.symbolRows == rc.symbolRows
                && lc.customRows == rc.customRows
        }
        expect(match, "F4.1 edge case '\(name)' lazy matches full decoder (lazyNil=\(lazyRes.config == nil), refNil=\(refRes.config == nil))")
    }
}

// 4c. 2,000 mutated JSON files differential fuzz
do {
    var rng = SeededRNG(seed: 0x4A504E2000)
    let baseTemplates = [
        #"{"id":"m","rows":[[{"label":"a","value":"a","hint":"\"{\\\"x\\\":1}\""}]],"numberRows":[[{"label":"1","value":"1"}]],"symbolRows":[[{"label":"!","value":"!"}]],"layers":{"custom1":[[{"label":"@","value":"@"}]],"symbols_emoji_face":[[{"label":"😀","value":"😀"}]]}}"#,
        qwertyJson,
    ]
    var mismatches = 0
    var sampleMismatch: String?
    for i in 0..<2000 {
        let base = baseTemplates[i % 2 == 0 ? 0 : 1]
        var mutated = base
        let kind = rng.int(in: 0..<12)
        switch kind {
        case 0: // Truncate at random byte
            let cut = rng.int(in: 1..<max(2, min(base.utf8.count, 5000)))
            mutated = String(decoding: Data(base.utf8.prefix(cut)), as: UTF8.self)
        case 1: // Append trailing garbage
            mutated = base + " trailing"
        case 2: // Insert trailing comma before closing brace
            if let lastBrace = base.lastIndex(of: "}") {
                mutated.insert(",", at: lastBrace)
            }
        case 3: // Corrupt syntax inside numberRows
            mutated = base.replacingOccurrences(of: "\"numberRows\":[", with: "\"numberRows\":[BROKEN ")
        case 4: // Duplicate numberRows overridden with null
            if let lastBrace = base.lastIndex(of: "}") {
                mutated.insert(contentsOf: ",\"numberRows\":null", at: lastBrace)
            }
        case 5: // Duplicate layers overridden with null
            if let lastBrace = base.lastIndex(of: "}") {
                mutated.insert(contentsOf: ",\"layers\":null", at: lastBrace)
            }
        case 6: // Insert non-empty raw layer that normalizes to empty
            if let lastBrace = base.lastIndex(of: "}") {
                mutated.insert(contentsOf: ",\"layers\":{\"symbols_emoji_empty\":[[]]}", at: lastBrace)
            }
        case 7: // Replace label with escaped quotes & braces & unicode
            mutated = base.replacingOccurrences(of: "\"label\":\"a\"", with: "\"label\":\"\\\"{}\\\\\\u0041[]\"")
        case 8: // Unknown fields + null + number as string
            if let lastBrace = base.lastIndex(of: "}") {
                mutated.insert(contentsOf: ",\"unknownField\":{\"nested\":[1,\"2\",null,true]},\"height\":\"240\"", at: lastBrace)
            }
        case 9: // Corrupt layers object
            mutated = base.replacingOccurrences(of: "\"layers\":{", with: "\"layers\":{BAD:1,")
        case 10: // Random single-byte flip in a small copy
            var bytes = Array(baseTemplates[0].utf8)
            let idx = rng.int(in: 0..<bytes.count)
            bytes[idx] = UInt8(rng.int(in: 32..<126))
            mutated = String(decoding: bytes, as: UTF8.self)
        default: // Valid variant with extra custom layer
            if let lastBrace = base.lastIndex(of: "}") {
                mutated.insert(contentsOf: ",\"layers\":{\"user_extra\":[[{" + "\"label\":\"★\",\"value\":\"★\"" + "}]]}", at: lastBrace)
            }
        }

        let lazyRes = KeyTaoIOSImeConfig.decodeKeyboardWithProblem(json: mutated)
        let refRes = decodeKeyboardFullReference(json: mutated)
        var ok = (lazyRes.config != nil) == (refRes.config != nil)
        if let lc = lazyRes.config, let rc = refRes.config {
            let keysBefore = Set(lc.customLayerKeys)
            ok = keysBefore == Set(rc.customRows.keys)
                && lc.numberRows == rc.numberRows
                && lc.symbolRows == rc.symbolRows
                && lc.customRows == rc.customRows
        }
        if !ok {
            mismatches += 1
            if sampleMismatch == nil {
                sampleMismatch = "iter=\(i) kind=\(kind) lazyNil=\(lazyRes.config == nil) refNil=\(refRes.config == nil)"
            }
        }
    }
    print("  F4.2 2000-mutation fuzz: mismatches=\(mismatches)/2000 (first: \(sampleMismatch ?? "none"))")
    expect(mismatches == 0, "F4.2 2000 mutated JSON files must match full decoder (mismatches=\(mismatches))")
}

// ============================================================================
// GROUP 5 & 6: OPENING, MEMORY WARNING, 50 OPENINGS, malloc_zone_pressure_relief
// ============================================================================
print("\n--- GROUP 5 & 6: OPENING, MEMORY WARNING & 50 OPENINGS ---")

// F6.1: didReceiveMemoryWarning while visible permanently loses keyGradients on themes without backgroundGradient
do {
    var gradKeyTheme = blankTheme
    gradKeyTheme.mobile.keyboard.backgroundGradient = nil
    gradKeyTheme.mobile.keyboard.key.backgroundGradient = [
        KeyTaoThemeColor(red: 255, green: 60, blue: 60, alpha: 255),
        KeyTaoThemeColor(red: 40, green: 40, blue: 220, alpha: 255),
    ]
    gradKeyTheme.mobile.keyboard.key.background = KeyTaoThemeColor(red: 20, green: 200, blue: 20, alpha: 255)
    let delegate = ReviewDelegate()
    let (container, kbView, store) = makeView(config: baseConfig, theme: gradKeyTheme, delegate: delegate)
    _ = container
    store.renderFull(kbView)
    let before = store.rgbaBytes()

    kbView.releaseCaches(redraw: true)
    store.renderFull(kbView)
    let after = store.rgbaBytes()
    let diff = compareRGBA(before, after)
    expect(
        diff.maxChannelDelta <= 2,
        "F6.1 releaseCaches(redraw: true) must preserve keyGradients when backgroundGradient is nil (diffPx=\(diff.diffPixels), maxDelta=\(diff.maxChannelDelta))"
    )
}

// F6.2: didReceiveMemoryWarning while expanded candidate list is open keeps shown items, rects, accessibility, and pixels consistent
do {
    let delegate = ReviewDelegate()
    let (container, kbView, store) = makeView(config: baseConfig, theme: blankTheme, delegate: delegate)
    _ = container
    kbView.update(state: makeState(preedit: "sj", count: 6))
    kbView.layoutIfNeeded()
    kbView.tapForTesting(at: CGPoint(x: kbView.bounds.width - 62, y: baseConfig.candidateBarHeightDp * 0.5), timestamp: 1.0)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    kbView.layoutIfNeeded()
    let elsBefore = (kbView.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }.count
    store.renderFull(kbView)
    let before = store.rgbaBytes()

    resetInvalidations(kbView)
    kbView.releaseCaches(redraw: true)
    flushPartialInvalidations(kbView: kbView, store: store)
    let elsAfter = (kbView.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }.count
    let diff = compareRGBA(store.rgbaBytes(), renderReference(kbView))
    let beforeDiff = compareRGBA(before, store.rgbaBytes())
    expect(
        elsBefore > 0 && elsAfter == elsBefore && diff.maxChannelDelta <= 2 && beforeDiff.maxChannelDelta <= 2,
        "F6.2 releaseCaches(redraw: true) while expanded panel open must keep shown expanded candidates, touch areas & accessibility (elsBefore=\(elsBefore), elsAfter=\(elsAfter), maxDelta=\(diff.maxChannelDelta))"
    )
}

// F6.4: didReceiveMemoryWarning during voice input preserves voice UI
do {
    let delegate = ReviewDelegate()
    let (container, kbView, store) = makeView(config: baseConfig, theme: blankTheme, delegate: delegate)
    _ = container
    kbView.setVoiceDisplayForTesting(phase: .listening, levels: [0.3, 0.7, 0.5])
    kbView.layoutIfNeeded()
    store.renderFull(kbView)
    resetInvalidations(kbView)
    kbView.releaseCaches(redraw: true)
    flushPartialInvalidations(kbView: kbView, store: store)
    let diff = compareRGBA(store.rgbaBytes(), renderReference(kbView))
    expect(
        !kbView.voiceBarWaveView.isHidden && diff.maxChannelDelta <= 2,
        "F6.4 releaseCaches(redraw: true) during voice input must preserve voice UI (hidden=\(kbView.voiceBarWaveView.isHidden), maxDelta=\(diff.maxChannelDelta))"
    )
}

// F6.3: didReceiveMemoryWarning while a key is pressed wipes feedbackOverlayView.layer.contents without resetting feedbackOverlayState
do {
    let delegate = ReviewDelegate()
    let (container, kbView, _) = makeView(config: baseConfig, theme: blankTheme, delegate: delegate)
    _ = container
    kbView.simulateKeyPressForTesting(label: "s", openAlternates: false)
    kbView.layoutIfNeeded()
    let overlay = kbView.feedbackOverlayViewForTesting
    let overlayStore = PixelBackingStore(size: overlay.bounds.size, scale: scale3x)
    // Simulate UIKit having drawn the overlay once so feedbackOverlayState records currentRect
    overlayStore.draw(overlay, rect: overlay.bounds)
    resetInvalidations(kbView)
    kbView.releaseCaches(redraw: true)
    // releaseCaches set overlay.layer.contents = nil, so overlay MUST be invalidated to redraw!
    let overlayRedrawn = kbView.overlayFullRedrawCountForTesting > 0 || !kbView.overlayInvalidatedRectsForTesting.isEmpty
    expect(
        overlayRedrawn,
        "F6.3 releaseCaches(redraw: true) while key is pressed must invalidate feedbackOverlayView after clearing layer.contents (full=\(kbView.overlayFullRedrawCountForTesting), partial=\(kbView.overlayInvalidatedRectsForTesting.count))"
    )
}

// F5.1 & F7.1: Custom key sound player dead after didReceiveMemoryWarning + reopen, and first key loses custom sound
do {
    let soundRoot = userDataDir.appendingPathComponent("sound_test", isDirectory: true)
    let soundsDir = soundRoot.appendingPathComponent("key-sounds", isDirectory: true)
    try? fm.createDirectory(at: soundsDir, withIntermediateDirectories: true)
    // Write a minimal valid 44-byte header + 1600 samples PCM WAV file
    func makeMinimalWav() -> Data {
        let sampleRate: UInt32 = 44100
        let numSamples: UInt32 = 441 // 10ms
        let dataSize: UInt32 = numSamples * 2
        let riffSize: UInt32 = 36 + dataSize
        var d = Data()
        func appendLE<T: FixedWidthInteger>(_ v: T) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        }
        d.append(contentsOf: "RIFF".utf8); appendLE(riffSize)
        d.append(contentsOf: "WAVE".utf8)
        d.append(contentsOf: "fmt ".utf8); appendLE(UInt32(16)); appendLE(UInt16(1)); appendLE(UInt16(1))
        appendLE(sampleRate); appendLE(sampleRate * 2); appendLE(UInt16(2)); appendLE(UInt16(16))
        d.append(contentsOf: "data".utf8); appendLE(dataSize)
        for _ in 0..<numSamples { appendLE(Int16(1000)) }
        return d
    }
    let wavUrl = soundsDir.appendingPathComponent("builtin-mechanical_blue-standard.wav")
    try! makeMinimalWav().write(to: wavUrl)

    var soundCfg = baseConfig
    soundCfg.keySoundEnabled = true
    soundCfg.keySoundProfile = "mechanical_blue"
    soundCfg.keySoundVolume = 80

    let player = KeyTaoIOSKeySoundPlayer()
    player.update(userRoot: soundRoot, config: soundCfg, fullAccess: true)
    // F7.1: Immediately tapping first key before audioQueue finishes decoding loses custom sound!
    let immediatePlayed = player.play(slot: .standard, volume: 0.8)
    expect(
        immediatePlayed,
        "F7.1 immediate play() right after update() before audioQueue completes (immediatePlayed=\(immediatePlayed))"
    )
    player.release()

    // F5.1: Controller viewWillAppear skips applyKeyboardPresentation after didReceiveMemoryWarning
    // leaving customKeySoundPlayer permanently released even when config is unchanged!
    let vcSoundDir = userDataDir.appendingPathComponent("key-sounds", isDirectory: true)
    try? fm.createDirectory(at: vcSoundDir, withIntermediateDirectories: true)
    try! makeMinimalWav().write(to: vcSoundDir.appendingPathComponent("builtin-mechanical_blue-standard.wav"))
    let cfgWithSound = """
    {"keySoundEnabled":true,"keySoundProfile":"mechanical_blue","keySoundVolume":80}
    """
    try! cfgWithSound.write(to: userDataDir.appendingPathComponent("ios_ime.json"), atomically: true, encoding: .utf8)
    ReviewStubRuntime.shared.resolveThemeHandler = { _, _ in themes[0].json }
    ReviewStubRuntime.shared.resolveKeyboardHandler = { _ in qwertyJson }
    let vc = ReviewController()
    vc.loadViewIfNeeded()
    let kv = vc.keyboardViewForTesting()!
    let h = kv.currentConfig().candidateBarHeightDp + kv.currentConfig().effectiveKeyboardHeightDp
    vc.view.frame = CGRect(x: 0, y: 0, width: 440, height: h)
    vc.view.layoutIfNeeded()
    vc.viewWillAppear(false)
    vc.view.layoutIfNeeded()
    vc.viewDidAppear(false)
    // Wait for audioQueue to finish initial load
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
    // Now disappear + memory warning (which calls customKeySoundPlayer.release())
    vc.viewWillDisappear(false)
    vc.viewDidDisappear(false)
    vc.didReceiveMemoryWarning()
    // Reopen with unchanged config: viewWillAppear skips applyKeyboardPresentation!
    vc.viewWillAppear(false)
    vc.view.layoutIfNeeded()
    vc.viewDidAppear(false)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
    // Note: without exposing private customKeySoundPlayer, check via warmUp / releaseCaches count
    // Instead, check whether baseKeyboardConfig was retained & applyKeyboardPresentation skipped reload:
    // Verify using KeyTaoIOSKeySoundPlayer lifecycle directly: after release(), warmUp() does NOT reload!
    let player2 = KeyTaoIOSKeySoundPlayer()
    player2.update(userRoot: userDataDir, config: soundCfg, fullAccess: true)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
    player2.release()
    player2.warmUp()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
    let playedAfterWarnAndWarmUp = player2.play(slot: .standard, volume: 0.8)
    expect(
        playedAfterWarnAndWarmUp,
        "F5.1 after didReceiveMemoryWarning calls release(), warmUp() alone (when viewWillAppear skips applyKeyboardPresentation) cannot restore custom key sounds (played=\(playedAfterWarnAndWarmUp))"
    )
    vc.viewWillDisappear(false)
    vc.viewDidDisappear(false)
}

print("\nSUMMARY: \(totalChecks) checks, \(totalFailures) failures")
if totalFailures > 0 {
    exit(1)
}
