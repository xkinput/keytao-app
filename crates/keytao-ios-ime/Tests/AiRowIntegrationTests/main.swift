import Foundation
import UIKit

@_silgen_name("kt_alloc_start") func kt_alloc_start()
@_silgen_name("kt_alloc_stop") func kt_alloc_stop()
@_silgen_name("kt_alloc_count") func kt_alloc_count() -> UInt64
@_silgen_name("kt_alloc_bytes") func kt_alloc_bytes() -> UInt64

// MARK: - Controllable Rust FFI Stubs

final class StubRuntime {
    static let shared = StubRuntime()
    var initialized = true
    var currentState = KeyTaoImeState.empty
    var rawInputValue: String = ""
    var loadedPackageKey: String? = nil
    var listSwitcherPackagesCallCount = 0
    var asciiModeCalls: [Bool] = []
    var inputPolicyCalls: [(composing: Bool, learning: Bool)] = []
    var selectCandidateCalls: [Int] = []
    var processKeyCalls: [UInt32] = []
    var clearCompositionCalls = 0
    var clearPredictionContextCalls = 0
    var syncInputHabitsCalls = 0
    var markPredictionInUseCalls = 0
    var forgetHabitCalls: [String] = []
    var candidateWordRequest: KeyTaoCandidateWordRequest?
    var predictionCallback: (@convention(c) (UnsafeMutableRawPointer?) -> Void)?
    var predictionCallbackCtx: UnsafeMutableRawPointer?
    var customProviderInstalled = false
    var quickAddCalledOnMainThread: Bool?
    var quickAddCallCount = 0
    var quickAddDelayMs: UInt32 = 0
    var quickAddShouldFail = false
    var commitCompositionResult: String = ""
    var schemasJson: String? = nil
    var onProcessKey: ((UInt32) -> KeyTaoImeState?)?
    var onSelectCandidate: ((Int) -> KeyTaoImeState?)?

    func reset() {
        initialized = true
        currentState = .empty
        rawInputValue = ""
        loadedPackageKey = nil
        listSwitcherPackagesCallCount = 0
        asciiModeCalls = []
        inputPolicyCalls = []
        selectCandidateCalls = []
        processKeyCalls = []
        clearCompositionCalls = 0
        clearPredictionContextCalls = 0
        syncInputHabitsCalls = 0
        markPredictionInUseCalls = 0
        forgetHabitCalls = []
        candidateWordRequest = nil
        quickAddCallCount = 0
        quickAddDelayMs = 0
        quickAddShouldFail = false
        commitCompositionResult = ""
        schemasJson = nil
        onProcessKey = nil
        onSelectCandidate = nil
    }

    func encode(_ state: KeyTaoImeState) -> UnsafeMutablePointer<CChar>? {
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(state),
              let str = String(data: data, encoding: .utf8) else { return nil }
        return strdup(str)
    }

    func triggerPredictionCallback() {
        predictionCallback?(predictionCallbackCtx)
    }
}

@_cdecl("keytao_resolve_theme_json_with_system_scheme")
func stub_resolve_theme(_: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? { nil }

@_cdecl("keytao_resolve_keyboard_json")
func stub_resolve_keyboard(_: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? { nil }

@_cdecl("keytao_free_string")
func stub_free_string(_ p: UnsafeMutablePointer<CChar>?) { free(p) }

@_cdecl("keytao_utf16_offset_from_chars")
func stub_utf16(_: UnsafePointer<CChar>?, _ n: Int) -> Int { n }

@_cdecl("keytao_init")
func stub_init(_: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?) -> Bool {
    StubRuntime.shared.initialized
}

@_cdecl("keytao_create_session")
func stub_create_session() -> UnsafeMutableRawPointer? {
    StubRuntime.shared.initialized ? UnsafeMutableRawPointer(bitPattern: 0x1001) : nil
}

@_cdecl("keytao_engine_capabilities")
func stub_engine_capabilities() -> UInt32 { 0xFFFF }

@_cdecl("keytao_text_to_keysym")
func stub_text_to_keysym(_ text: UnsafePointer<CChar>?) -> UInt32 {
    guard let text, let s = String(validatingUTF8: text), s.count == 1,
          let scalar = s.unicodeScalars.first, scalar.isASCII else { return 0 }
    return scalar.value
}

@_cdecl("keytao_schema_availability_json")
func stub_schema_availability(_: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    strdup(#"{"installed":true,"deployed":true,"deploying":false}"#)
}

@_cdecl("keytao_isolated_schema_state_at")
func stub_isolated_schema_state(_: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?) -> Int32 {
    2
}

@_cdecl("keytao_session_state_json")
func stub_session_state(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    StubRuntime.shared.encode(StubRuntime.shared.currentState)
}

@_cdecl("keytao_session_process_key_json")
func stub_session_process_key(_: UnsafeMutableRawPointer?, _ key: UInt32, _: UInt32) -> UnsafeMutablePointer<CChar>? {
    let rt = StubRuntime.shared
    rt.processKeyCalls.append(key)
    if let custom = rt.onProcessKey?(key) {
        rt.currentState = custom.withoutTransientCommit()
        return rt.encode(custom)
    }
    // Simulate legacy core behavior: digits 1..9 (and 0 on 10-candidate schemas) commit unlabeled AI entries if prediction/cloudStart wasn't cleared!
    if (key >= 0x31 && key <= 0x39) || key == 0x30 {
        let d = key == 0x30 ? 9 : Int(key - 0x31)
        if rt.currentState.prediction, d < rt.currentState.candidates.count {
            var next = KeyTaoImeState.empty
            next.committed = rt.currentState.candidates[d].text
            next.accepted = true
            rt.currentState = next.withoutTransientCommit()
            return rt.encode(next)
        }
        if let start = rt.currentState.cloudStart, d >= start, d < rt.currentState.candidates.count {
            var next = KeyTaoImeState.empty
            next.committed = rt.currentState.candidates[d].text
            next.accepted = true
            rt.currentState = next.withoutTransientCommit()
            return rt.encode(next)
        }
    }
    var rejected = rt.currentState.withoutTransientCommit()
    rejected.accepted = false
    return rt.encode(rejected)
}

@_cdecl("keytao_session_select_candidate_json")
func stub_session_select_candidate(_: UnsafeMutableRawPointer?, _ index: UInt32) -> UnsafeMutablePointer<CChar>? {
    let rt = StubRuntime.shared
    rt.selectCandidateCalls.append(Int(index))
    if let custom = rt.onSelectCandidate?(Int(index)) {
        rt.currentState = custom.withoutTransientCommit()
        return rt.encode(custom)
    }
    var next = KeyTaoImeState.empty
    let idx = Int(index)
    if rt.currentState.candidates.indices.contains(idx) {
        let c = rt.currentState.candidates[idx]
        next.committed = c.text
        if let rep = c.replace {
            next.deleteBefore = c.deleteChars ?? rep.unicodeScalars.count
            next.replaceOriginal = rep
        }
    }
    next.accepted = true
    rt.currentState = next.withoutTransientCommit()
    return rt.encode(next)
}

@_cdecl("keytao_session_clear_composition_json")
func stub_session_clear_comp(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    let rt = StubRuntime.shared
    rt.clearCompositionCalls += 1
    var next = KeyTaoImeState.empty
    next.asciiMode = rt.currentState.asciiMode
    next.schemaId = rt.currentState.schemaId
    next.chordComposer = rt.currentState.chordComposer
    rt.currentState = next
    return rt.encode(next)
}

@_cdecl("keytao_session_reset_json")
func stub_session_reset(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    stub_session_clear_comp(nil)
}

@_cdecl("keytao_session_commit_composition_json")
func stub_session_commit_comp(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    let rt = StubRuntime.shared
    var next = KeyTaoImeState.empty
    next.asciiMode = rt.currentState.asciiMode
    next.schemaId = rt.currentState.schemaId
    next.chordComposer = rt.currentState.chordComposer
    next.committed = rt.commitCompositionResult
    rt.currentState = next.withoutTransientCommit()
    return rt.encode(next)
}

@_cdecl("keytao_session_list_schemas_json")
func stub_session_list_schemas(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    guard let json = StubRuntime.shared.schemasJson else { return nil }
    return strdup(json)
}

@_cdecl("keytao_session_select_schema_json")
func stub_session_select_schema(_: UnsafeMutableRawPointer?, _ schemaID: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    let rt = StubRuntime.shared
    let id = schemaID.map { String(cString: $0) } ?? ""
    var next = rt.currentState.withoutTransientCommit()
    next.schemaId = id
    next.accepted = true
    rt.currentState = next
    return rt.encode(next)
}

@_cdecl("keytao_session_set_ascii_mode_json")
func stub_session_set_ascii(_: UnsafeMutableRawPointer?, _ ascii: Bool) -> UnsafeMutablePointer<CChar>? {
    let rt = StubRuntime.shared
    rt.asciiModeCalls.append(ascii)
    rt.currentState.asciiMode = ascii
    return rt.encode(rt.currentState)
}

@_cdecl("keytao_session_set_input_policy_json")
func stub_session_set_policy(_: UnsafeMutableRawPointer?, _ composing: Bool, _ learning: Bool) -> UnsafeMutablePointer<CChar>? {
    StubRuntime.shared.inputPolicyCalls.append((composing: composing, learning: learning))
    return StubRuntime.shared.encode(StubRuntime.shared.currentState)
}

@_cdecl("keytao_session_raw_input")
func stub_session_raw_input(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    strdup(StubRuntime.shared.rawInputValue)
}

@_cdecl("keytao_session_loaded_package_key")
func stub_session_loaded_package_key(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    guard let key = StubRuntime.shared.loadedPackageKey else { return nil }
    return strdup(key)
}

@_cdecl("keytao_session_list_switcher_packages_json")
func stub_session_list_switcher_packages(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    StubRuntime.shared.listSwitcherPackagesCallCount += 1
    return nil
}

@_cdecl("keytao_engine_enabled_at")
func stub_engine_enabled_at(_: UnsafePointer<CChar>?) -> Bool { true }

@_cdecl("keytao_session_candidate_word_action_global_json")
func stub_candidate_word_req(_: UnsafeMutableRawPointer?, _: UInt) -> UnsafeMutablePointer<CChar>? {
    guard let req = StubRuntime.shared.candidateWordRequest,
          let data = try? JSONEncoder().encode(req),
          let str = String(data: data, encoding: .utf8) else { return nil }
    return strdup(str)
}

@_cdecl("keytao_quick_add_user_word_json")
func stub_quick_add(
    _: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?,
    _ word: UnsafePointer<CChar>?, _ code: UnsafePointer<CChar>?
) -> UnsafeMutablePointer<CChar>? {
    let rt = StubRuntime.shared
    if rt.quickAddDelayMs > 0 { usleep(rt.quickAddDelayMs * 1000) }
    rt.quickAddCalledOnMainThread = Thread.isMainThread
    rt.quickAddCallCount += 1
    let w = word.map { String(cString: $0) } ?? ""
    let c = code.map { String(cString: $0) } ?? ""
    if rt.quickAddShouldFail {
        return strdup("{\"ok\":false,\"error\":\"已存在\"}")
    }
    return strdup("{\"ok\":true,\"word\":\"\(w)\",\"code\":\"\(c)\",\"alreadyExists\":false,\"message\":\"已添加\",\"needsDeploy\":true}")
}

@_cdecl("keytao_clear_prediction_context")
func stub_clear_pred_ctx() {
    let rt = StubRuntime.shared
    rt.clearPredictionContextCalls += 1
    if rt.currentState.prediction {
        rt.currentState.prediction = false
        rt.currentState.predictionSource = nil
        rt.currentState.candidates = []
    }
    if let start = rt.currentState.cloudStart {
        rt.currentState.candidates = Array(rt.currentState.candidates.prefix(start))
        rt.currentState.cloudStart = nil
    }
}

@_cdecl("keytao_sync_input_habits")
func stub_sync_input_habits() {
    StubRuntime.shared.syncInputHabitsCalls += 1
}

@_cdecl("keytao_session_mark_prediction_in_use")
func stub_mark_prediction_in_use(_: UnsafeMutableRawPointer?) {
    StubRuntime.shared.markPredictionInUseCalls += 1
}

@_cdecl("keytao_session_forget_habit_suggestion_json")
func stub_forget_habit_suggestion(_: UnsafeMutableRawPointer?, _ text: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    let rt = StubRuntime.shared
    let word = text.map { String(cString: $0) } ?? ""
    rt.forgetHabitCalls.append(word)
    var next = rt.currentState
    next.candidates.removeAll { $0.text == word }
    if next.candidates.isEmpty {
        next.prediction = false
        next.predictionSource = nil
    }
    rt.currentState = next
    return rt.encode(next)
}

@_cdecl("keytao_set_prediction_callback")
func stub_set_pred_cb(_ cb: (@convention(c) (UnsafeMutableRawPointer?) -> Void)?, _ ctx: UnsafeMutableRawPointer?) {
    StubRuntime.shared.predictionCallback = cb
    StubRuntime.shared.predictionCallbackCtx = ctx
}

@_cdecl("keytao_set_custom_prediction_provider")
func stub_set_custom_pred(
    _ predict: (@convention(c) (UnsafePointer<CChar>?, UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>?)?,
    _: (@convention(c) (UnsafeMutablePointer<CChar>?) -> Void)?,
    _: UnsafeMutableRawPointer?
) {
    StubRuntime.shared.customProviderInstalled = (predict != nil)
}

// MARK: - Test Assertions & Mocks

private var failures = 0

private func expect(_ condition: @autoclosure () -> Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
    if !condition() {
        failures += 1
        fputs("FAIL \(file):\(line): \(message)\n", stderr)
    }
}

final class MockDocumentProxy: NSObject, UITextDocumentProxy {
    var mockDocId = UUID()
    var mockSecure = false
    var mockKeyboardType: UIKeyboardType = .default
    var mockBefore = ""
    var mockAfter = ""
    var mockSelected: String? = nil
    var insertedTexts: [String] = []
    var deleteBackwardCount = 0
    var setMarkedTextCalls: [String] = []
    var unmarkTextCount = 0
    var adjustOffsetCalls: [Int] = []

    var totalMutations: Int {
        insertedTexts.count + deleteBackwardCount + setMarkedTextCalls.count + unmarkTextCount + adjustOffsetCalls.count
    }

    func resetCounters() {
        insertedTexts = []
        deleteBackwardCount = 0
        setMarkedTextCalls = []
        unmarkTextCount = 0
        adjustOffsetCalls = []
    }

    var documentContextBeforeInput: String? { mockBefore }
    var documentContextAfterInput: String? { mockAfter }
    var selectedText: String? { mockSelected }
    var documentInputMode: UITextInputMode? { nil }
    var documentIdentifier: UUID { mockDocId }
    var hasText: Bool { !mockBefore.isEmpty }
    var isSecureTextEntry: Bool { get { mockSecure } set { mockSecure = newValue } }
    var keyboardType: UIKeyboardType { get { mockKeyboardType } set { mockKeyboardType = newValue } }

    func insertText(_ text: String) {
        insertedTexts.append(text)
        mockBefore.append(text)
    }
    func deleteBackward() {
        deleteBackwardCount += 1
        if !mockBefore.isEmpty { mockBefore.removeLast() }
    }
    func adjustTextPosition(byCharacterOffset offset: Int) { adjustOffsetCalls.append(offset) }
    func setMarkedText(_ markedText: String, selectedRange: NSRange) { setMarkedTextCalls.append(markedText) }
    func unmarkText() { unmarkTextCount += 1 }
}

final class TestKeyboardController: KeyTaoKeyboardViewController {
    var mockHasFullAccess = true
    let mockProxy = MockDocumentProxy()
    var recordedCandidateSelections: [(index: Int, global: Bool)] = []

    override var hasFullAccess: Bool { mockHasFullAccess }
    override var textDocumentProxy: UITextDocumentProxy { mockProxy }
    override func keyboardView(_ view: KeyTaoIOSKeyboardView, didSelectCandidate index: Int, global: Bool) {
        recordedCandidateSelections.append((index, global))
        super.keyboardView(view, didSelectCandidate: index, global: global)
    }
}

// MARK: - Helpers

let lightThemePath = CommandLine.arguments[1]
let kbJsonPath = CommandLine.arguments[2]
let theme = try JSONDecoder().decode(KeyTaoImeTheme.self, from: Data(contentsOf: URL(fileURLWithPath: lightThemePath)))
let config = try JSONDecoder().decode(KeyTaoIOSImeConfig.self, from: Data(contentsOf: URL(fileURLWithPath: kbJsonPath)))

let userRoot = URL(fileURLWithPath: ProcessInfo.processInfo.environment["KEYTAO_IOS_USER_DATA_DIR"] ?? NSTemporaryDirectory())
try? FileManager.default.createDirectory(at: userRoot, withIntermediateDirectories: true)
try? Data("config_version: '1'\n".utf8).write(to: userRoot.appendingPathComponent("default.yaml"))
KeyTaoIOSAppGroup.testOverride = KeyTaoIOSAppGroup(identifier: "group.ink.rea.keytao-app.test", container: userRoot.deletingLastPathComponent())

func makeTypingState(
    preedit: String = "sj",
    nativeTexts: [String] = ["时间", "事件", "世间", "实践", "十点", "三", "瞬间", "山间", "市价", "上街"],
    cloudTexts: [String] = [],
    canGoNext: Bool = false
) -> KeyTaoImeState {
    var cands = nativeTexts.enumerated().map { idx, t in
        KeyTaoCandidate(text: t, comment: nil, index: idx)
    }
    let panelCands = nativeTexts.enumerated().map { idx, t in
        KeyTaoPanelCandidate(index: idx, label: "\(idx + 1)", text: t, comment: nil, selected: idx == 0)
    }
    let cloudStart: Int? = cloudTexts.isEmpty ? nil : cands.count
    for (offset, t) in cloudTexts.enumerated() {
        cands.append(KeyTaoCandidate(text: t, comment: nil, index: nativeTexts.count + offset))
    }
    var st = KeyTaoImeState(
        preedit: preedit,
        cursor: preedit.count,
        selStart: 0,
        selEnd: 0,
        candidates: cands,
        highlightedCandidateIndex: 0,
        pageSize: nativeTexts.count,
        page: 0,
        isLastPage: !canGoNext,
        committed: "",
        selectKeys: "123456789",
        asciiMode: false,
        schemaId: "keytao",
        schemaName: "键道6",
        accepted: true,
        candidatePanel: KeyTaoPanelModel(
            preedit: preedit,
            candidates: panelCands,
            navigation: KeyTaoPanelNavigation(canGoPrevious: false, canGoNext: canGoNext)
        )
    )
    st.cloudStart = cloudStart
    return st
}

func makePostCommitState(texts: [String], firstReplace: String? = nil, predictionSource: String? = nil) -> KeyTaoImeState {
    let cands = texts.enumerated().map { idx, t in
        KeyTaoCandidate(
            text: t,
            comment: nil,
            index: idx,
            replace: idx == 0 ? firstReplace : nil,
            deleteChars: idx == 0 ? firstReplace?.unicodeScalars.count : nil
        )
    }
    var st = KeyTaoImeState.empty
    st.prediction = true
    st.predictionSource = predictionSource
    st.candidates = cands
    st.pageSize = cands.count
    st.schemaId = "keytao"
    return st
}

func makeKeyboardView(width: CGFloat = 411) -> KeyTaoIOSKeyboardView {
    let engine = KeyTaoIOSEngine()
    let view = KeyTaoIOSKeyboardView(engine: engine, config: config, theme: theme, state: .empty)
    view.frame = CGRect(x: 0, y: 0, width: width, height: config.candidateBarHeightDp + config.effectiveKeyboardHeightDp)
    view.layoutIfNeeded()
    return view
}

// MARK: - Test 1: Finger-lock through KeyTaoIOSKeyboardView

func test1_FingerLockThroughKeyboardView() {
    let view = makeKeyboardView(width: 411)
    let state = makeTypingState(preedit: "sj")
    view.update(state: state)

    let batchA = [
        KeyTaoCandidate(text: "时间还没定", comment: nil, index: 10),
        KeyTaoCandidate(text: "时间来得及", comment: nil, index: 11),
    ]
    let batchB = [
        KeyTaoCandidate(text: "完全不同的词", comment: nil, index: 10),
        KeyTaoCandidate(text: "另一个词", comment: nil, index: 11),
    ]

    var committed: [KeyTaoCandidate] = []
    view.onSelectCloudCandidate = { committed.append($0) }

    view.updateCloudPredictions(candidates: batchA, postCommit: false, loading: false, nowMs: 1000)
    view.layoutIfNeeded()
    expect(!view.candidateAiBarForTesting.isHidden, "T1: AI bar should be visible")
    expect(view.visibleCloudSuggestionTextsForTesting == ["时间还没定", "时间来得及"], "T1: initial visible suggestions")

    // Finger touches down on chip 0 ("时间还没定").
    view.simulateAiBarInteractionForTesting(true)
    // While finger is down, batchB arrives!
    view.updateCloudPredictions(candidates: batchB, postCommit: false, loading: false, nowMs: 1500)
    view.layoutIfNeeded()
    expect(!view.candidateAiBarForTesting.isHidden, "T1: bar must stay visible while finger down on swap")
    // Finger releases inside chip 0 (after grace window).
    let tapPt = CGPoint(x: view.candidateAiBarForTesting.frame.midX + 20, y: 20)
    view.simulateAiChipTapForTesting(index: 0, point: tapPt, downMs: 1500)
    view.simulateAiBarInteractionForTesting(false)
    expect(committed.last?.text == "时间还没定", "T1: finger tap must commit touched '时间还没定', got \(committed.last?.text ?? "nil")")

    // Now test empty list arriving while finger is down (both typing AND post-commit).
    committed.removeAll()
    view.update(state: .empty)
    view.updateCloudPredictions(candidates: batchA, postCommit: true, loading: false, nowMs: 2000)
    view.layoutIfNeeded()
    expect(!view.candidateAiBarForTesting.isHidden, "T1: post-commit AI bar visible")

    view.simulateAiBarInteractionForTesting(true)
    // Empty list arrives while finger is down!
    view.updateCloudPredictions(candidates: [], postCommit: false, loading: false, nowMs: 2400)
    view.layoutIfNeeded()
    expect(!view.candidateAiBarForTesting.isHidden, "T1: bar must NOT hide mid-touch when empty list arrives")
    view.simulateAiChipTapForTesting(index: 0, point: CGPoint(x: 100, y: 20), downMs: 2400)
    view.simulateAiBarInteractionForTesting(false)
    expect(committed.last?.text == "时间还没定", "T1: tap after empty list mid-touch must commit '时间还没定', got \(committed.last?.text ?? "nil")")
    expect(view.candidateAiBarForTesting.isHidden, "T1: bar hides after finger lifts on deferred empty list")
}

// MARK: - Test 2: Next candidate page button placement

func test2_NextPageButtonNotBuriedUnderAi() {
    let view = makeKeyboardView(width: 320)
    let state = makeTypingState(preedit: "sj", canGoNext: true)
    view.update(state: state)
    view.updateCloudPredictions(
        candidates: [
            KeyTaoCandidate(text: "时间还没定", comment: nil, index: 10),
            KeyTaoCandidate(text: "时间来得及", comment: nil, index: 11),
        ],
        postCommit: false,
        loading: false,
        nowMs: 1000
    )
    view.layoutIfNeeded()

    // Scroll candidates all the way to the right (shrinks AI to 40pt sparkle handle).
    view.scrollInlineCandidatesForTesting(to: 10_000)
    view.layoutIfNeeded()

    let aiFrame = view.candidateAiBarForTesting.frame
    let aiLayout = view.cloudAiRowLayoutForTesting
    let aiPanelMinX = aiFrame.minX + (aiLayout.showsSoftEdge ? KeyTaoIOSCloudBar.softEdgeWidth : 0)
    guard let nextFrame = view.nextCandidatePageButtonFrameForTesting else {
        expect(false, "T2: next page button must exist at max scroll")
        return
    }
    guard let lastCandFrame = view.lastInlineCandidateFrameForTesting else {
        expect(false, "T2: last candidate must exist at max scroll")
        return
    }
    expect(nextFrame.minX >= lastCandFrame.maxX - 0.5, "T2: next button (\(nextFrame.minX)) must sit directly after last candidate (\(lastCandFrame.maxX))")
    expect(nextFrame.minX <= lastCandFrame.maxX + 20, "T2: next button (\(nextFrame.minX)) must not have huge gap after last candidate (\(lastCandFrame.maxX))")
    expect(nextFrame.maxX <= aiPanelMinX + 0.5, "T2: next button maxX (\(nextFrame.maxX)) must stay left of collapsed AI panel (\(aiPanelMinX))")

    // Reopen AI overlay to 50% and scroll to max -> next button still clear of 50% overlay!
    view.setCloudAiRowDragRatioForTesting(1.0)
    view.endAiHandleDragForTesting(velocityX: -400)
    view.layoutIfNeeded()
    let openMaxScroll = max(0, view.candidateContentWidthForTesting - view.candidateViewportWidthForTesting)
    // Scroll without collapsing via internal offset check? Just check math at max scroll:
    let openAiFrame = view.candidateAiBarForTesting.frame
    let openAiLayout = view.cloudAiRowLayoutForTesting
    let openPanelMinX = openAiFrame.minX + (openAiLayout.showsSoftEdge ? KeyTaoIOSCloudBar.softEdgeWidth : 0)
    expect(openMaxScroll > 0, "T2: max scroll positive when overlay open")
    expect(openAiLayout.extraCandidateTrailingPadding >= openAiLayout.width - 0.5, "T2: extra trailing padding covers open overlay width")
    _ = openPanelMinX
}

// MARK: - Test 3, 4, 7, Startup Order, Digit Guard through KeyTaoKeyboardViewController

func drainMainQueue() {
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
}

func makeController() -> TestKeyboardController {
    StubRuntime.shared.reset()
    let vc = TestKeyboardController()
    _ = vc.view
    vc.view.frame = CGRect(x: 0, y: 0, width: 411, height: 300)
    vc.view.layoutIfNeeded()
    vc.viewWillAppear(false)
    drainMainQueue()
    vc.setInputAvailableForTesting(true)
    return vc
}

func test3_LanguageSwitchWorksInWordCard() {
    let vc = makeController()
    vc.openWordCardForTesting()
    expect(vc.isWordCardOpenForTesting, "T3: word card opened")
    StubRuntime.shared.asciiModeCalls.removeAll()

    vc.handleCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.mode, value: nil, fallbackValue: nil))
    expect(!StubRuntime.shared.asciiModeCalls.isEmpty, "T3: 中/英 must toggle language mode while word card is open")
}

func test4_WordCardSingleOwnerAndCollisions() {
    let vc = makeController()

    // 4a: Post-commit correction pending -> open word card -> press '1' and Tab -> must NOT drop or leak to App.
    let post = makePostCommitState(texts: ["时间还没定"], firstReplace: "时")
    StubRuntime.shared.currentState = post
    vc.setCurrentStateForTesting(post)
    vc.openWordCardForTesting()
    vc.mockProxy.resetCounters()
    StubRuntime.shared.selectCandidateCalls.removeAll()

    vc.handleCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.input, value: "1", fallbackValue: "1"))
    vc.handleCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.edit, value: "tab", fallbackValue: nil))
    expect(StubRuntime.shared.selectCandidateCalls.isEmpty, "T4a: '1' and Tab must not commit pending cloud correction while word card open")
    expect(vc.wordCardWordForTesting == "1", "T4a: '1' must enter word card, got '\(vc.wordCardWordForTesting)'")
    expect(vc.mockProxy.totalMutations == 0, "T4a: host proxy must have 0 mutations, got \(vc.mockProxy.totalMutations)")

    // 4b: ozz typed in open word card must change NOTHING in it (neither wipe nor append '添加自造词').
    vc.openWordCardForTesting(word: "高铁", code: "gt")
    vc.selectWordCardFieldForTesting(.word)
    let ozzState = makeTypingState(preedit: "ozz", nativeTexts: ["添加自造词"])
    StubRuntime.shared.currentState = ozzState
    StubRuntime.shared.rawInputValue = "ozz"
    vc.setCurrentStateForTesting(ozzState)
    vc.keyboardView(vc.keyboardViewForTesting()!, didSelectCandidate: 0, global: false)
    expect(vc.isWordCardOpenForTesting, "T4b: word card stays open after ozz candidate tap")
    expect(vc.wordCardWordForTesting == "高铁" && vc.wordCardCodeForTesting == "gt",
           "T4b: ozz tap must leave card untouched, got word='\(vc.wordCardWordForTesting)' code='\(vc.wordCardCodeForTesting)'")

    // Also ozz + Space while card open:
    StubRuntime.shared.currentState = ozzState
    StubRuntime.shared.rawInputValue = "ozz"
    vc.setCurrentStateForTesting(ozzState)
    vc.handleCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.space, value: nil, fallbackValue: nil))
    expect(vc.wordCardWordForTesting == "高铁" && vc.wordCardCodeForTesting == "gt",
           "T4b: ozz + Space must leave card untouched, got word='\(vc.wordCardWordForTesting)' code='\(vc.wordCardCodeForTesting)'")

    // 4b-2: Opening word card ends Emoji Search first.
    vc.openWordCardForTesting()
    vc.keyboardViewForTesting()!.beginSearch()
    expect(vc.keyboardViewForTesting()!.isEmojiSearching, "T4b: emoji search started")
    expect(!vc.isWordCardOpenForTesting, "T4c: opening search must close word card")
    vc.openWordCardForTesting()
    expect(vc.isWordCardOpenForTesting, "T4b: word card opened from search")
    expect(!vc.keyboardViewForTesting()!.isEmojiSearching, "T4b: opening word card must end emoji search first")

    // 4c: Stray voice/emoji/direct/backspace gestures while card is open never mutate host proxy.
    vc.mockProxy.resetCounters()
    vc.voiceSetMarkedTextForTesting("语音")
    vc.voiceInsertTextForTesting("语音结果")
    vc.handleCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.backspaceGesture, value: "select", fallbackValue: "2"))
    vc.handleCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.backspaceGesture, value: "deleteAll", fallbackValue: nil))
    vc.handleCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.directInput, value: "😊", fallbackValue: nil))
    expect(vc.mockProxy.totalMutations == 0, "T4c: nothing may reach host proxy while card is open, got \(vc.mockProxy.totalMutations)")
    expect(vc.wordCardWordForTesting.contains("😊"), "T4c: emoji goes into card")

    // Opening AI panel closes word card.
    vc.handleCommandForTesting(.panel("ai"))
    expect(!vc.isWordCardOpenForTesting, "T4c: opening AI panel must close word card")

    // 4d: Chord keys while 编码 is focused must not start chord or append U+FF08.
    vc.openWordCardForTesting(word: "高铁", code: "gt")
    expect(vc.wordCardActiveFieldForTesting == .code, "T4d: code field focused")
    var chordState = KeyTaoImeState.empty
    chordState.chordComposer = true
    StubRuntime.shared.currentState = chordState
    vc.setCurrentStateForTesting(chordState)
    let allowsChord = vc.keyboardViewWillBeginChord(vc.keyboardViewForTesting()!)
    expect(!allowsChord, "T4d: chord must be disabled while 编码 field is active")
    vc.keyboardView(vc.keyboardViewForTesting()!, didTriggerChordKey: KeyTaoChordKeyEvent(key: 0xff08, released: false))
    expect(!vc.wordCardCodeForTesting.contains("\u{ff08}"), "T4d: backspace keysym 0xff08 must not append fullwidth paren, got '\(vc.wordCardCodeForTesting)'")

    // Small 3: Field becomes sensitive or numeric without changing documentIdentifier -> card closes!
    vc.openWordCardForTesting(word: "测试", code: "cs")
    expect(vc.isWordCardOpenForTesting, "Small3: card open before traits change")
    vc.mockProxy.mockSecure = true
    vc.applyHostTraitsForTesting()
    expect(!vc.isWordCardOpenForTesting, "Small3: card must close when field becomes secure")

    vc.mockProxy.mockSecure = false
    vc.applyHostTraitsForTesting()
    vc.openWordCardForTesting(word: "测试", code: "cs")
    vc.mockProxy.mockKeyboardType = .numberPad
    vc.applyHostTraitsForTesting()
    expect(!vc.isWordCardOpenForTesting, "Small3: card must close when field becomes numeric")
}

// MARK: - Test 5: Post-commit AI bar priority

func test5_PostCommitPriority() {
    let view = makeKeyboardView(width: 411)
    let afterBatch = [
        KeyTaoCandidate(text: "到了告诉你", comment: nil, index: 0),
        KeyTaoCandidate(text: "你来接我吗", comment: nil, index: 1),
    ]
    view.updateCloudPredictions(candidates: afterBatch, postCommit: true, loading: false, nowMs: 1000)
    view.layoutIfNeeded()
    expect(view.replacesToolbarWithCloudBar, "T5: post-commit replaces toolbar when idle")
    expect(!view.candidateAiBarForTesting.isHidden, "T5: post-commit AI bar visible")

    // 1. Status message takes priority, then AI comes back after dismiss.
    view.showSwitchHint("测试提示", duration: 10)
    view.layoutIfNeeded()
    expect(!view.replacesToolbarWithCloudBar, "T5: status message must take priority over post-commit AI")
    expect(view.candidateAiBarForTesting.isHidden, "T5: AI bar hidden during status message")
    view.update(state: .empty) // clears switchHint
    view.layoutIfNeeded()
    expect(view.replacesToolbarWithCloudBar && !view.candidateAiBarForTesting.isHidden, "T5: post-commit AI comes back after status message clears")

    // 2. Backspace preview takes priority, then AI comes back.
    view.showBackspaceDeletionPreview("删除的内容")
    view.layoutIfNeeded()
    expect(!view.replacesToolbarWithCloudBar && view.candidateAiBarForTesting.isHidden, "T5: backspace preview must take priority over post-commit AI")
    view.showBackspaceDeletionPreview("")
    view.layoutIfNeeded()
    expect(view.replacesToolbarWithCloudBar && !view.candidateAiBarForTesting.isHidden, "T5: post-commit AI comes back after backspace preview clears")

    // 3. A new clipboard copy ends an active post-commit AI row; it does NOT come back when cleared.
    view.update(clipboardFullAccess: true)
    view.update(clipboardSuggestion: "刚刚复制的文字", copiedAt: Date().timeIntervalSince1970)
    view.layoutIfNeeded()
    expect(!view.replacesToolbarWithCloudBar && view.candidateAiBarForTesting.isHidden, "T5: clipboard suggestion must take priority over post-commit AI")
    view.clearClipboardSuggestion(consume: false)
    view.layoutIfNeeded()
    expect(!view.replacesToolbarWithCloudBar && view.candidateAiBarForTesting.isHidden, "T5: post-commit AI must NOT come back after a new copy ended it")
}

// MARK: - Test 7: 编辑词条 vs 插入词条

func test7_CandidateMenuEditVsInsert() {
    let vc = makeController()
    let req = KeyTaoCandidateWordRequest(action: "", packageKey: "keytao", schema: "keytao", word: "高铁", code: "gt")
    StubRuntime.shared.candidateWordRequest = req
    var st = makeTypingState(preedit: "gt", nativeTexts: ["高铁"])
    st.schemaId = "keytao"
    StubRuntime.shared.currentState = st
    vc.setCurrentStateForTesting(st)

    // 插入词条 opens inline word card prefilled with code and empty word.
    vc.performCandidateWordAction(globalIndex: 0, request: req, action: "insert_code_word")
    expect(vc.isWordCardOpenForTesting, "T7: insert_code_word must open inline word card")
    expect(vc.wordCardWordForTesting == "" && vc.wordCardCodeForTesting == "gt", "T7: insert_code_word prefills code only")

    // Close card, then test 编辑词条 -> must NOT open inline word card; stages pending request for App.
    vc.openWordCardForTesting()
    vc.mockProxy.mockSecure = true
    vc.applyHostTraitsForTesting()
    vc.mockProxy.mockSecure = false
    vc.applyHostTraitsForTesting()
    StubRuntime.shared.candidateWordRequest = req
    StubRuntime.shared.currentState = st
    vc.setCurrentStateForTesting(st)
    // Remove any leftover pending action file before staging.
    let pendingFile = userRoot.appendingPathComponent(".keytao-pending-action.json")
    try? FileManager.default.removeItem(at: pendingFile)

    vc.performCandidateWordAction(globalIndex: 0, request: req, action: "edit_code_order")
    expect(!vc.isWordCardOpenForTesting, "T7: edit_code_order must NOT open inline word card (keeps App editor path)")
    expect(FileManager.default.fileExists(atPath: pendingFile.path), "T7: edit_code_order must stage .keytao-pending-action.json for App")
    try? FileManager.default.removeItem(at: pendingFile)

    // Small 5 (Swift): word card quick-add runs off the main thread.
    vc.openWordCardForTesting(word: "高铁站", code: "gtz")
    StubRuntime.shared.quickAddCalledOnMainThread = nil
    StubRuntime.shared.quickAddCallCount = 0
    vc.handleCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.enter, value: nil, fallbackValue: nil))
    for _ in 0..<20 where StubRuntime.shared.quickAddCallCount == 0 || vc.isWordCardOpenForTesting {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    expect(StubRuntime.shared.quickAddCallCount == 1, "Small5: quickAdd called once")
    expect(StubRuntime.shared.quickAddCalledOnMainThread == false, "Small5: quickAdd must run OFF main thread")
    expect(!vc.isWordCardOpenForTesting, "Small5: word card closes after async quickAdd succeeds")
}

// MARK: - Startup Order & Password Field Toggle

func testStartupOrderAndPasswordToggle() {
    StubRuntime.shared.reset()
    let vc = TestKeyboardController()
    // 1. viewDidLoad (runtime starting asynchronously, not visible yet)
    _ = vc.view
    vc.view.frame = CGRect(x: 0, y: 0, width: 411, height: 300)
    vc.view.layoutIfNeeded()
    // 2. viewWillAppear
    vc.viewWillAppear(false)
    // 3. runtime ready (ensureReadyAsync finishes on main queue)
    drainMainQueue()
    // 4. host traits (normal field)
    vc.mockProxy.mockSecure = false
    vc.applyHostTraitsForTesting()
    // 5. a prediction arrives
    let typingWithAi = makeTypingState(preedit: "sj", cloudTexts: ["时间还没定", "时间来得及"])
    StubRuntime.shared.currentState = typingWithAi
    StubRuntime.shared.triggerPredictionCallback()
    drainMainQueue()
    vc.keyboardViewForTesting()?.layoutIfNeeded()
    expect(vc.keyboardViewForTesting()?.candidateAiBarForTesting.isHidden == false,
           "Startup: AI row must appear after viewDidLoad -> viewWillAppear -> ready -> traits -> prediction")

    // 6. change into password field -> AI row hides
    vc.mockProxy.mockSecure = true
    vc.applyHostTraitsForTesting()
    vc.keyboardViewForTesting()?.layoutIfNeeded()
    expect(vc.keyboardViewForTesting()?.candidateAiBarForTesting.isHidden == true,
           "Startup: AI row must hide in password field")

    // 7. change back to normal field -> prediction arrives -> AI row shows again
    vc.mockProxy.mockSecure = false
    vc.applyHostTraitsForTesting()
    StubRuntime.shared.currentState = typingWithAi
    StubRuntime.shared.triggerPredictionCallback()
    drainMainQueue()
    vc.keyboardViewForTesting()?.layoutIfNeeded()
    expect(vc.keyboardViewForTesting()?.candidateAiBarForTesting.isHidden == false,
           "Startup: AI row must reappear after leaving password field")
}

// MARK: - Digit Never Commits Unlabeled AI Entry

func testDigitNeverCommitsUnlabeledAi() {
    let vc = makeController()

    // Case 1: Post-commit AI with replace != nil -> pressing "1" must NOT commit AI entry!
    let post = makePostCommitState(texts: ["到了告诉你", "你来接我吗"], firstReplace: "到")
    StubRuntime.shared.currentState = post
    vc.setCurrentStateForTesting(post)
    vc.mockProxy.resetCounters()
    StubRuntime.shared.selectCandidateCalls.removeAll()
    vc.handleCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.input, value: "1", fallbackValue: "1"))
    expect(StubRuntime.shared.selectCandidateCalls.isEmpty, "Digit: '1' must not select post-commit AI candidate")
    expect(vc.mockProxy.insertedTexts == ["1"], "Digit: '1' must insert literal '1', got \(vc.mockProxy.insertedTexts)")

    // Case 2: Typing with 2 native candidates + 2 unlabeled AI candidates (cloudStart = 2) -> pressing "3" must NOT commit AI!
    let typing = makeTypingState(preedit: "sj", nativeTexts: ["时间", "事件"], cloudTexts: ["时间还没定", "时间来得及"])
    StubRuntime.shared.currentState = typing
    vc.setCurrentStateForTesting(typing)
    vc.mockProxy.resetCounters()
    vc.handleCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.input, value: "3", fallbackValue: "3"))
    expect(!vc.mockProxy.insertedTexts.contains("时间还没定"),
           "Digit: '3' must not commit unlabeled typing AI entry '时间还没定', inserted=\(vc.mockProxy.insertedTexts)")
}

// MARK: - Benchmark (Item 6)

func runPerfBenchmark() {
    let view = makeKeyboardView(width: 411)
    let state = makeTypingState(preedit: "sj", canGoNext: true)
    view.update(state: state)
    view.updateCloudPredictions(
        candidates: [
            KeyTaoCandidate(text: "时间还没定", comment: nil, index: 10),
            KeyTaoCandidate(text: "时间来得及", comment: nil, index: 11),
            KeyTaoCandidate(text: "时间改到下午", comment: nil, index: 12),
        ],
        postCommit: false,
        loading: false,
        nowMs: 1000
    )
    view.layoutIfNeeded()

    let renderer = UIGraphicsImageRenderer(size: CGSize(width: 411, height: config.candidateBarHeightDp))
    // Warm up caches and settle initial collapsed state for pure scroll frames.
    _ = renderer.image { ctx in
        view.layer.render(in: ctx.cgContext)
    }

    let frames = 120
    // Trigger initial collapse on first scroll frame, then measure 120 steady-state scroll frames.
    view.scrollInlineCandidatesForTesting(to: 1.0)
    view.layoutIfNeeded()
    view.resetPerfCountersForTesting()
    let scrollFullUpdatesBefore = view.candidateAiBarForTesting.fullUpdateCountForTesting
    let scrollChipAppliesBefore = view.candidateAiBarForTesting.chipApplyCountForTesting
    kt_alloc_start()
    let scrollStart = CFAbsoluteTimeGetCurrent()
    for i in 0..<frames {
        let offset = CGFloat(i % 60) * 3.0
        view.scrollInlineCandidatesForTesting(to: offset)
        view.layoutIfNeeded()
        _ = renderer.image { ctx in
            view.layer.render(in: ctx.cgContext)
        }
    }
    let scrollElapsedMs = (CFAbsoluteTimeGetCurrent() - scrollStart) * 1000.0
    kt_alloc_stop()
    let scrollAllocs = kt_alloc_count()
    let scrollBytes = kt_alloc_bytes()
    expect(view.keyboardLayoutRebuildCountForTesting == 0, "T6: scroll must not rebuild keyboard layout (\(view.keyboardLayoutRebuildCountForTesting))")
    expect(view.candidateMeasureCountForTesting == 0, "T6: scroll must not re-measure candidate texts (\(view.candidateMeasureCountForTesting))")
    expect(view.candidateAiBarForTesting.fullUpdateCountForTesting == scrollFullUpdatesBefore, "T6: scroll must not run full AI bar update")
    expect(view.candidateAiBarForTesting.chipApplyCountForTesting == scrollChipAppliesBefore, "T6: scroll must not update unchanged chips")

    // 2. Handle drag benchmark (120 steady-state drag frames)
    view.beginAiHandleDragForTesting(atX: 370)
    view.dragAiHandleForTesting(toX: 360)
    view.layoutIfNeeded()
    view.resetPerfCountersForTesting()
    let dragFullUpdatesBefore = view.candidateAiBarForTesting.fullUpdateCountForTesting
    let dragChipAppliesBefore = view.candidateAiBarForTesting.chipApplyCountForTesting
    kt_alloc_start()
    let dragStart = CFAbsoluteTimeGetCurrent()
    for i in 0..<frames {
        let x = 360.0 - CGFloat(i % 40) * 3.5
        view.dragAiHandleForTesting(toX: x)
        view.layoutIfNeeded()
        _ = renderer.image { ctx in
            view.layer.render(in: ctx.cgContext)
        }
    }
    let dragElapsedMs = (CFAbsoluteTimeGetCurrent() - dragStart) * 1000.0
    kt_alloc_stop()
    let dragAllocs = kt_alloc_count()
    let dragBytes = kt_alloc_bytes()
    expect(view.keyboardLayoutRebuildCountForTesting == 0, "T6: drag must not rebuild keyboard layout (\(view.keyboardLayoutRebuildCountForTesting))")
    expect(view.candidateMeasureCountForTesting == 0, "T6: drag must not re-measure candidate texts (\(view.candidateMeasureCountForTesting))")
    expect(view.candidateAiBarForTesting.fullUpdateCountForTesting == dragFullUpdatesBefore, "T6: drag must not run full AI bar update")
    expect(view.candidateAiBarForTesting.chipApplyCountForTesting == dragChipAppliesBefore, "T6: drag must not update unchanged chips")
    view.endAiHandleDragForTesting(velocityX: 0)

    // Also measure layout-only (without UIGraphicsImageRenderer bitmap copy) so frame-move overhead is visible separately.
    view.beginAiHandleDragForTesting(atX: 370)
    view.dragAiHandleForTesting(toX: 360)
    view.layoutIfNeeded()
    kt_alloc_start()
    let dragLayoutStart = CFAbsoluteTimeGetCurrent()
    for i in 0..<frames {
        let x = 360.0 - CGFloat(i % 40) * 3.5
        view.dragAiHandleForTesting(toX: x)
        view.layoutIfNeeded()
    }
    let dragLayoutMs = (CFAbsoluteTimeGetCurrent() - dragLayoutStart) * 1000.0
    kt_alloc_stop()
    let dragLayoutAllocs = kt_alloc_count()
    let dragLayoutBytes = kt_alloc_bytes()
    view.endAiHandleDragForTesting(velocityX: 0)

    print(String(format: "PERF scroll (with render): %.3f ms/frame, %llu allocs/frame, %llu bytes/frame (%d frames)",
                 scrollElapsedMs / Double(frames), scrollAllocs / UInt64(frames), scrollBytes / UInt64(frames), frames))
    print(String(format: "PERF drag   (with render): %.3f ms/frame, %llu allocs/frame, %llu bytes/frame (%d frames)",
                 dragElapsedMs / Double(frames), dragAllocs / UInt64(frames), dragBytes / UInt64(frames), frames))
    print(String(format: "PERF drag   (layout only): %.3f ms/frame, %llu allocs/frame, %llu bytes/frame (%d frames)",
                 dragLayoutMs / Double(frames), dragLayoutAllocs / UInt64(frames), dragLayoutBytes / UInt64(frames), frames))
}

// MARK: - Test 8: Unified Clipboard & AI Rules

func test8_ClipboardAndAiRules() {
    let vc = makeController()
    let kbView = vc.keyboardViewForTesting()!
    kbView.update(clipboardFullAccess: true)

    // 1. A new copy ends an active post-commit AI row and it never comes back.
    let post = makePostCommitState(texts: ["到了告诉你", "你来接我吗"])
    StubRuntime.shared.currentState = post
    vc.setCurrentStateForTesting(post)
    kbView.layoutIfNeeded()
    expect(kbView.replacesToolbarWithCloudBar && !kbView.candidateAiBarForTesting.isHidden,
           "T8: post-commit AI visible before copy")

    let now = Date().timeIntervalSince1970
    let items = [
        KeyTaoClipboardSuggestionItem(key: "第一条", text: "第一条", copiedAt: now),
        KeyTaoClipboardSuggestionItem(key: "第二条", text: "第二条", copiedAt: now - 1),
        KeyTaoClipboardSuggestionItem(key: "第三条", text: "第三条", copiedAt: now - 2),
    ]
    kbView.update(clipboardSuggestions: items)
    kbView.layoutIfNeeded()
    expect(kbView.candidateAiBarForTesting.isHidden && !kbView.replacesToolbarWithCloudBar,
           "T8: new copy must end active AI row")
    expect(kbView.visibleClipboardSuggestionTextsForTesting == ["第一条", "第二条", "第三条"],
           "T8: all 3 clipboard entries visible")

    // 2. While clipboard entries are present, arriving AI predictions must NOT show an AI row.
    StubRuntime.shared.currentState = post
    vc.refreshCloudPredictionForTesting()
    kbView.updateCloudPredictions(candidates: post.candidates, postCommit: true, loading: false, nowMs: 2000)
    kbView.layoutIfNeeded()
    expect(kbView.candidateAiBarForTesting.isHidden && !kbView.replacesToolbarWithCloudBar,
           "T8: no AI row may show while clipboard entries are present")

    // 3. Tapping one entry pastes it and keeps the remaining entries so user can paste several in a row.
    vc.mockProxy.resetCounters()
    let firstID = kbView.visibleClipboardSuggestionIDsForTesting[0]
    kbView.dispatchKeyCommandForTesting(.panel("pasteClipboardSuggestion:\(firstID)"))
    kbView.layoutIfNeeded()
    expect(vc.mockProxy.insertedTexts == ["第一条"], "T8: tapping first clipboard entry inserts '第一条'")
    expect(kbView.visibleClipboardSuggestionTextsForTesting == ["第二条", "第三条"],
           "T8: tapping one clipboard entry must keep the others, got \(kbView.visibleClipboardSuggestionTextsForTesting)")
    expect(kbView.candidateAiBarForTesting.isHidden, "T8: AI stays hidden while remaining clipboard entries are present")

    let secondID = kbView.visibleClipboardSuggestionIDsForTesting[0]
    kbView.dispatchKeyCommandForTesting(.panel("pasteClipboardSuggestion:\(secondID)"))
    kbView.layoutIfNeeded()
    expect(vc.mockProxy.insertedTexts == ["第一条", "第二条"], "T8: tapping second clipboard entry inserts '第二条'")
    expect(kbView.visibleClipboardSuggestionTextsForTesting == ["第三条"],
           "T8: third entry still stays for sequential paste")

    // 4a. Direct commit ("writes something else") clears remaining clipboard entries (and AI does not come back).
    vc.handleCommandForTesting(.directInput("！"))
    kbView.layoutIfNeeded()
    expect(kbView.visibleClipboardSuggestionTextsForTesting.isEmpty,
           "T8: direct commit must clear remaining clipboard entries")
    expect(kbView.candidateAiBarForTesting.isHidden && !kbView.replacesToolbarWithCloudBar,
           "T8: ended AI row must not come back after clipboard clears")

    // 4b. Composition clears remaining clipboard entries.
    kbView.update(clipboardSuggestions: [KeyTaoClipboardSuggestionItem(key: "待清空A", text: "待清空A", copiedAt: now)])
    kbView.layoutIfNeeded()
    expect(kbView.visibleClipboardSuggestionTextsForTesting == ["待清空A"], "T8: setup for composition clear")
    let typing = makeTypingState(preedit: "sj", nativeTexts: ["时间"])
    StubRuntime.shared.currentState = typing
    vc.applyStateForTesting(typing)
    kbView.layoutIfNeeded()
    expect(kbView.visibleClipboardSuggestionTextsForTesting.isEmpty,
           "T8: starting a composition must clear clipboard entries")
    vc.setCurrentStateForTesting(.empty)

    // 4c. Voice input clears remaining clipboard entries.
    kbView.update(clipboardSuggestions: [KeyTaoClipboardSuggestionItem(key: "待清空B", text: "待清空B", copiedAt: now)])
    kbView.layoutIfNeeded()
    kbView.updateVoiceInput(featureAvailable: true, fieldAllowed: true, phase: .listening)
    kbView.updateVoiceInput(featureAvailable: true, fieldAllowed: true, phase: .idle)
    kbView.layoutIfNeeded()
    expect(kbView.visibleClipboardSuggestionTextsForTesting.isEmpty,
           "T8: voice phase must clear clipboard entries so they do not return after voice ends")

    kbView.update(clipboardSuggestions: [KeyTaoClipboardSuggestionItem(key: "待清空C", text: "待清空C", copiedAt: now)])
    kbView.layoutIfNeeded()
    vc.voiceInsertTextForTesting("语音内容")
    kbView.layoutIfNeeded()
    expect(kbView.visibleClipboardSuggestionTextsForTesting.isEmpty,
           "T8: voice commit must clear clipboard entries")
}

// MARK: - Test 9 (Proof 1): Word-card save and transient notices do not freeze candidate bar

func test9_WordCardSaveAndTransientNoticesProof1() {
    let vc = makeController()
    let kbView = vc.keyboardViewForTesting()!

    // 1. Word card save via Enter uses auto-hiding notice, not permanent availabilityMessage.
    vc.openWordCardForTesting(word: "高铁站", code: "gtz")
    vc.handleCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.enter, value: nil, fallbackValue: nil))
    for _ in 0..<30 where vc.isWordCardOpenForTesting {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    expect(!vc.isWordCardOpenForTesting, "T9: word card closed after quick-add")

    let typing = makeTypingState(preedit: "sj", nativeTexts: ["时间", "事件", "世间", "实践"], cloudTexts: ["时间还没定"])
    StubRuntime.shared.currentState = typing
    vc.setCurrentStateForTesting(typing)
    kbView.layoutIfNeeded()
    expect(kbView.lastInlineCandidateFrameForTesting != nil,
           "T9 (P1): after saving a word, typing 'sj' must display inline candidates")
    expect(!kbView.candidateAiBarForTesting.isHidden,
           "T9 (P1): after saving a word, typing AI bar must be visible")

    // 2. Other transient notices (e.g. haptics without full access, AI in sensitive field) also clear on next state update.
    vc.keyboardViewNeedsFullAccessForHaptics(kbView)
    vc.setCurrentStateForTesting(typing)
    kbView.layoutIfNeeded()
    expect(kbView.lastInlineCandidateFrameForTesting != nil,
           "T9: transient notice from haptics must not freeze candidate bar")

    // 3. After toast expires (2.6s), post-commit AI bar must show cleanly.
    vc.openWordCardForTesting(word: "测试词", code: "csc")
    vc.handleCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.enter, value: nil, fallbackValue: nil))
    for _ in 0..<30 where vc.isWordCardOpenForTesting {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 2.6))
    let post = makePostCommitState(texts: ["到了告诉你"])
    StubRuntime.shared.currentState = post
    vc.setCurrentStateForTesting(post)
    kbView.layoutIfNeeded()
    expect(kbView.replacesToolbarWithCloudBar && !kbView.candidateAiBarForTesting.isHidden,
           "T9 (P1): after word-card notice auto-hides, post-commit AI bar must show")
}

// MARK: - Test 10 (Proof 2): cachedInlineCandidateMetrics invalidates on all width/label inputs

func test10_InlineCandidateMetricsCacheProof2() {
    var themeA = theme
    themeA.mobile.candidateBar.showComment = true
    themeA.mobile.candidateBar.commentPosition = "inline"
    themeA.mobile.candidateBar.paddingX = 18
    themeA.mobile.candidateBar.inlineGap = 10
    themeA.mobile.candidateBar.labelSuffix = "."

    var themeB = theme
    themeB.mobile.candidateBar.showComment = false
    themeB.mobile.candidateBar.commentPosition = "inline"
    themeB.mobile.candidateBar.paddingX = 2
    themeB.mobile.candidateBar.inlineGap = 2
    themeB.mobile.candidateBar.labelSuffix = ""

    let texts = ["时间", "事件", "世间", "实践"]
    let cands = texts.enumerated().map { KeyTaoCandidate(text: $1, comment: "sj", index: $0) }
    let panelCands = texts.enumerated().map {
        KeyTaoPanelCandidate(index: $0, label: "\($0 + 1)", text: $1, comment: "sj", selected: $0 == 0)
    }
    var state = KeyTaoImeState(
        preedit: "sj", cursor: 2, selStart: 0, selEnd: 0,
        candidates: cands, highlightedCandidateIndex: 0,
        pageSize: 4, page: 0, isLastPage: true, committed: "",
        selectKeys: "123456789", asciiMode: false,
        schemaId: "keytao", schemaName: "键道6", accepted: true,
        candidatePanel: KeyTaoPanelModel(
            preedit: "sj", candidates: panelCands,
            navigation: KeyTaoPanelNavigation(canGoPrevious: false, canGoNext: false)
        )
    )
    state.cloudStart = nil

    let engine = KeyTaoIOSEngine()
    let switchedView = KeyTaoIOSKeyboardView(engine: engine, config: config, theme: themeA, state: state)
    switchedView.frame = CGRect(x: 0, y: 0, width: 411, height: config.candidateBarHeightDp + config.effectiveKeyboardHeightDp)
    switchedView.layoutIfNeeded()
    let widthA = switchedView.candidateContentWidthForTesting
    let measuresBefore = switchedView.candidateMeasureCountForTesting
    expect(switchedView.inlineCandidateLabelsForTesting == ["1.", "2.", "3.", "4."],
           "T10 (P2): Theme A labels should have '.' suffix, got \(switchedView.inlineCandidateLabelsForTesting)")

    switchedView.update(theme: themeB)
    switchedView.layoutIfNeeded()
    let switchedWidthB = switchedView.candidateContentWidthForTesting
    let measuresAfter = switchedView.candidateMeasureCountForTesting

    let freshViewB = KeyTaoIOSKeyboardView(engine: engine, config: config, theme: themeB, state: state)
    freshViewB.frame = CGRect(x: 0, y: 0, width: 411, height: config.candidateBarHeightDp + config.effectiveKeyboardHeightDp)
    freshViewB.layoutIfNeeded()
    let freshWidthB = freshViewB.candidateContentWidthForTesting

    expect(abs(widthA - freshWidthB) > 20, "T10 (P2): Theme A and Theme B widths must differ")
    expect(measuresAfter > measuresBefore,
           "T10 (P2): theme change must re-measure inline candidates (before=\(measuresBefore), after=\(measuresAfter))")
    expect(abs(switchedWidthB - freshWidthB) < 0.5,
           "T10 (P2): switched width (\(switchedWidthB)) must match fresh Theme B width (\(freshWidthB))")
    expect(switchedView.inlineCandidateLabelsForTesting == ["1", "2", "3", "4"],
           "T10 (P2): Theme B labels must drop '.' suffix, got \(switchedView.inlineCandidateLabelsForTesting)")
}

// MARK: - Test 11: Gate Recovery, Edited Keys & Async Quick-Add Concurrency

func test11_GateRecoveryAndAsyncQuickAdd() {
    let vc = makeController()

    vc.openWordCardForTesting(word: "测试", code: "cs")
    vc.viewWillDisappear(false)
    vc.viewWillAppear(false)
    expect(!vc.isWordCardOpenForTesting, "T11: viewWillDisappear/viewWillAppear closes word card")
    vc.mockProxy.resetCounters()
    vc.handleCommandForTesting(.directInput("ok"))
    drainMainQueue()
    expect(vc.mockProxy.insertedTexts == ["ok"], "T11: host writes recover after hide/show")

    vc.openWordCardForTesting(word: "测试", code: "cs")
    vc.mockProxy.mockDocId = UUID()
    vc.textWillChange(nil)
    expect(!vc.isWordCardOpenForTesting, "T11: field change closes word card")

    vc.openWordCardForTesting(word: "测试", code: "cs")
    vc.didReceiveMemoryWarning()
    expect(!vc.isWordCardOpenForTesting, "T11: didReceiveMemoryWarning closes word card")

    // Double submit + hide mid-add
    vc.openWordCardForTesting(word: "异步词", code: "ybc")
    StubRuntime.shared.quickAddCallCount = 0
    StubRuntime.shared.quickAddDelayMs = 80
    vc.handleCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.enter, value: nil, fallbackValue: nil))
    vc.handleCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.enter, value: nil, fallbackValue: nil))
    vc.viewWillDisappear(false)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
    expect(StubRuntime.shared.quickAddCallCount == 1,
           "T11: double-tap submit must dispatch only once (\(StubRuntime.shared.quickAddCallCount))")
    expect(!vc.isWordCardOpenForTesting, "T11: word card stays closed after hide mid-add")
}

// MARK: - Test 12: Small 1 to Small 5

func test12_Small1To5Regressions() {
    let vc = makeController()
    let kbView = vc.keyboardViewForTesting()!

    // Small 1: Edited key with .panel("addWord") through KeyTaoIOSKeyboardView opens word card.
    expect(!vc.isWordCardOpenForTesting, "Small1 setup: card closed")
    kbView.dispatchKeyCommandForTesting(.panel("addWord"))
    expect(vc.isWordCardOpenForTesting, "Small1: .panel('addWord') dispatched through KeyTaoIOSKeyboardView must open word card")

    // Small 2: rimeInput(",", fallbackValue: "，") in 编码 appends ASCII ',' instead of fullwidth '，'.
    vc.openWordCardForTesting(word: "测试", code: "cs")
    expect(vc.wordCardActiveFieldForTesting == .code, "Small2 setup: code field focused")
    vc.handleCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.rimeInput, value: ",", fallbackValue: "，"))
    expect(vc.wordCardCodeForTesting == "cs,",
           "Small2: rimeInput comma in 编码 must append ASCII ',', got '\(vc.wordCardCodeForTesting)'")
    vc.handleCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.input, value: ";", fallbackValue: "；"))
    expect(vc.wordCardCodeForTesting == "cs,;",
           "Small2: input semicolon in 编码 must append ASCII ';', got '\(vc.wordCardCodeForTesting)'")
    vc.viewWillDisappear(false)
    vc.viewWillAppear(false)

    // Small 3: Multi-char rimeInput starting with digit AND digit '0' on 10-candidate schema never commit unlabeled AI.
    let vc3 = makeController()
    let tenCandidates = (0..<10).map { "词\($0)" }
    var post10 = makePostCommitState(texts: tenCandidates)
    post10.selectKeys = "1234567890"
    StubRuntime.shared.currentState = post10
    vc3.setCurrentStateForTesting(post10)
    vc3.mockProxy.resetCounters()
    vc3.handleCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.input, value: "0", fallbackValue: "0"))
    expect(!vc3.mockProxy.insertedTexts.contains("词9"),
           "Small3: digit '0' on 10-candidate schema must NOT commit unlabeled AI '词9', got \(vc3.mockProxy.insertedTexts)")
    expect(vc3.mockProxy.insertedTexts == ["0"],
           "Small3: digit '0' must insert literal '0', got \(vc3.mockProxy.insertedTexts)")

    let typingWithAi = makeTypingState(preedit: "sj", nativeTexts: ["时间", "事件"], cloudTexts: ["时间还没定"])
    StubRuntime.shared.currentState = typingWithAi
    vc3.setCurrentStateForTesting(typingWithAi)
    vc3.mockProxy.resetCounters()
    vc3.handleCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.rimeInput, value: "3a", fallbackValue: "3a"))
    expect(!vc3.mockProxy.insertedTexts.contains("时间还没定"),
           "Small3: multi-char rimeInput '3a' must NOT commit unlabeled AI '时间还没定', got \(vc3.mockProxy.insertedTexts)")

    // Small 4: Finger-locked inline correction (replace != nil) when liveCloud swapped to batchB clears batchB.
    let vc4 = makeController()
    let kbView4 = vc4.keyboardViewForTesting()!
    vc4.mockProxy.mockBefore = "时"
    vc4.mockProxy.resetCounters()
    let batchA = makePostCommitState(texts: ["时间还没定"], firstReplace: "时")
    let batchB = makePostCommitState(texts: ["完全不同的新批次"])
    StubRuntime.shared.currentState = batchA
    vc4.setCurrentStateForTesting(batchA)
    kbView4.layoutIfNeeded()
    kbView4.simulateAiBarInteractionForTesting(true)
    // Live engine swaps to batchB mid-touch!
    StubRuntime.shared.currentState = batchB
    vc4.setCurrentStateForTesting(batchB)
    kbView4.layoutIfNeeded()
    kbView4.simulateAiChipTapForTesting(index: 0, point: CGPoint(x: 100, y: 20), downMs: 1500)
    kbView4.simulateAiBarInteractionForTesting(false)
    kbView4.layoutIfNeeded()
    expect(vc4.mockProxy.mockBefore == "时间还没定",
           "Small4: finger-locked inline correction commits touched '时间还没定', got '\(vc4.mockProxy.mockBefore)'")
    expect(!kbView4.replacesToolbarWithCloudBar && kbView4.candidateAiBarForTesting.isHidden,
           "Small4: batchB must NOT remain visible after committing finger-locked inline correction")

    // Small 5: Dynamic Type preferredContentSizeCategory change while word card is open refreshes wordCardView immediately.
    let vc5 = makeController()
    vc5.openWordCardForTesting(word: "字体", code: "zt")
    let parentVC = UIViewController()
    parentVC.addChild(vc5)
    parentVC.view.addSubview(vc5.view)
    vc5.didMove(toParent: parentVC)
    parentVC.setOverrideTraitCollection(UITraitCollection(preferredContentSizeCategory: .medium), forChild: vc5)
    let updatesBefore = vc5.wordCardUpdateCountForTesting
    let prev = vc5.traitCollection
    parentVC.setOverrideTraitCollection(UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraLarge), forChild: vc5)
    vc5.traitCollectionDidChange(prev)
    let updatesAfter = vc5.wordCardUpdateCountForTesting
    expect(updatesAfter > updatesBefore,
           "Small5: Dynamic Type change while word card open must immediately refresh wordCardView (before=\(updatesBefore), after=\(updatesAfter))")
    vc5.willMove(toParent: nil)
    vc5.view.removeFromSuperview()
    vc5.removeFromParent()
}

func test13_WordCardFinishesEmbeddedHostText() {
    func pump() { for _ in 0..<12 { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) } }
    let vc = makeController()
    vc.setEmbeddedCompositionForTesting(true, config: config)
    vc.applyHostTraitsForTesting()
    let typing = makeTypingState(preedit: "ni", nativeTexts: ["你"])

    // The code shown inside the field must leave it before the card locks the document.
    StubRuntime.shared.currentState = typing
    vc.applyStateForTesting(typing)
    pump()
    expect(vc.mockProxy.setMarkedTextCalls.last == "ni", "T13: code is shown inside the field, got \(vc.mockProxy.setMarkedTextCalls)")
    vc.openWordCardForTesting(word: "你", code: "ni")
    pump()
    expect(vc.isWordCardOpenForTesting, "T13: card opens once the field is clean")
    expect(vc.mockProxy.setMarkedTextCalls.last == "" && vc.mockProxy.unmarkTextCount > 0,
           "T13: no code may stay in the field, got \(vc.mockProxy.setMarkedTextCalls)")

    // Committed text that has not reached the field yet must not be lost.
    let vc2 = makeController()
    vc2.setEmbeddedCompositionForTesting(true, config: config)
    vc2.applyHostTraitsForTesting()
    StubRuntime.shared.currentState = typing
    vc2.applyStateForTesting(typing)
    pump()
    vc2.insertHostTextForTesting("你好")
    vc2.openWordCardForTesting()
    pump()
    expect(vc2.mockProxy.insertedTexts == ["你好"], "T13: committed text reaches the field, got \(vc2.mockProxy.insertedTexts)")
    expect(vc2.isWordCardOpenForTesting && vc2.wordCardWordForTesting.isEmpty, "T13: card opens empty afterwards")
}

func test14_InputHabitsFullFlowAndMemory() {
    // 1. Backup exclusion on App Group userRoot and .keytao-input-habits file.
    do {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("keytao-habits-backup-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let habitsFile = tmpDir.appendingPathComponent(".keytao-input-habits")
        try? Data("v1\n".utf8).write(to: habitsFile)
        KeyTaoIOSAppGroup.excludeInputHabitsFromBackup(at: tmpDir)
        let dirExcluded = (try? tmpDir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup) ?? false
        let fileExcluded = (try? habitsFile.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup) ?? false
        expect(!dirExcluded, "T14: userRoot holds the user's own files and must stay in the backup")
        expect(fileExcluded, "T14: .keytao-input-habits file must have isExcludedFromBackup = true")
    }

    // 2. Works identically without Full Access / without AI login (set before viewWillAppear).
    do {
        StubRuntime.shared.reset()
        let noAccessVc = TestKeyboardController()
        noAccessVc.mockHasFullAccess = false
        _ = noAccessVc.view
        noAccessVc.view.frame = CGRect(x: 0, y: 0, width: 411, height: 300)
        noAccessVc.view.layoutIfNeeded()
        noAccessVc.viewWillAppear(false)
        drainMainQueue()
        noAccessVc.setInputAvailableForTesting(true)
        let noAccessKb = noAccessVc.keyboardViewForTesting()!
        let noAccessBar = noAccessKb.candidateAiBarForTesting
        let habitNoAccess = makePostCommitState(texts: ["下午", "开会"], predictionSource: "habit")
        StubRuntime.shared.currentState = habitNoAccess
        noAccessVc.applyStateForTesting(habitNoAccess)
        noAccessKb.layoutIfNeeded()
        expect(!noAccessBar.isHidden, "T14: habit row must show even when hasFullAccess is false (no AI login)")
        expect(noAccessBar.usesHabitSparkleColorForTesting, "T14: habit row without Full Access uses soft grey sparkle (#8B93A1)")
        expect(KeyTaoIOSCloudBar.habitSparkleColor == KeyTaoRgba(red: 0x8B, green: 0x93, blue: 0xA1, alpha: 0xFF), "T14: iOS habit sparkle grey equals #8B93A1")
        expect(noAccessKb.visibleCloudSuggestionTextsForTesting == ["下午", "开会"], "T14: habit items visible without Full Access")
    }

    // 3. Keyboard show syncs habits off key path; key press never calls sync.
    let vc = makeController()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))
    let syncAfterShow = StubRuntime.shared.syncInputHabitsCalls
    expect(syncAfterShow >= 1, "T14: viewWillAppear must call keytao_sync_input_habits, got \(syncAfterShow)")

    let kbView = vc.keyboardViewForTesting()!
    let aiBar = kbView.candidateAiBarForTesting

    let habitPost = makePostCommitState(
        texts: ["下午", "开会", "见", "明天再说", "大概三点"],
        predictionSource: "habit"
    )
    StubRuntime.shared.currentState = habitPost
    vc.applyStateForTesting(habitPost)
    kbView.layoutIfNeeded()
    expect(!aiBar.isHidden, "T14: habit row visible after commit")
    expect(aiBar.usesHabitSparkleColorForTesting, "T14: prediction_source == habit must use soft grey sparkle")
    expect(kbView.visibleCloudSuggestionTextsForTesting == ["下午", "开会", "见", "明天再说", "大概三点"], "T14: habit suggestions visible")
    expect(StubRuntime.shared.syncInputHabitsCalls == syncAfterShow, "T14: committing/typing must not call keytao_sync_input_habits")

    // 4. Async AI arrival: exactly ONE update on cloud bar, ZERO full keyboard redraws, scroll resets to start.
    aiBar.setScrollOffsetForTesting(48)
    expect(aiBar.scrollContentOffsetXForTesting > 0, "T14: pre-condition scroll offset > 0")
    kbView.recordInvalidationsForTesting = true
    let updatesBeforeAi = aiBar.fullUpdateCountForTesting
    let mixedPost = makePostCommitState(
        texts: ["下午三点", "开会", "都可以", "明天再说"],
        predictionSource: "mixed"
    )
    StubRuntime.shared.currentState = mixedPost
    StubRuntime.shared.triggerPredictionCallback()
    drainMainQueue()
    expect(aiBar.fullUpdateCountForTesting == updatesBeforeAi + 1, "T14: AI arrival must redraw row exactly once, got delta \(aiBar.fullUpdateCountForTesting - updatesBeforeAi)")
    expect(kbView.keyboardFullRedrawCountForTesting == 0, "T14: AI arrival must not trigger extra full keyboard redraws, got \(kbView.keyboardFullRedrawCountForTesting)")
    expect(aiBar.scrollContentOffsetXForTesting == 0, "T14: AI arrival resets scroll position to start, got \(aiBar.scrollContentOffsetXForTesting)")
    expect(!aiBar.usesHabitSparkleColorForTesting, "T14: mixed source switches sparkle to AI theme colour")
    kbView.recordInvalidationsForTesting = false

    // 5. Touch down calls markPredictionInUse and stops later async AI swap.
    StubRuntime.shared.currentState = habitPost
    vc.applyStateForTesting(habitPost)
    kbView.layoutIfNeeded()
    let updatesBeforeTouch = aiBar.fullUpdateCountForTesting
    kbView.markCloudRowTouchedForTesting()
    expect(StubRuntime.shared.markPredictionInUseCalls == 1, "T14: first touch down calls keytao_session_mark_prediction_in_use")
    StubRuntime.shared.currentState = mixedPost
    StubRuntime.shared.triggerPredictionCallback()
    drainMainQueue()
    expect(aiBar.fullUpdateCountForTesting == updatesBeforeTouch, "T14: touched row must not be swapped or redrawn on AI arrival")
    expect(aiBar.usesHabitSparkleColorForTesting, "T14: touched habit row keeps soft grey sparkle")
    expect(kbView.visibleCloudSuggestionTextsForTesting == ["下午", "开会", "见", "明天再说", "大概三点"], "T14: touched habit row keeps original items")

    // 6. Tap commits suggestion and immediately shows next habit suggestions.
    var nextCommitState = makePostCommitState(texts: ["三点", "见"], predictionSource: "habit")
    nextCommitState.committed = "下午"
    nextCommitState.accepted = true
    StubRuntime.shared.currentState = habitPost
    StubRuntime.shared.onSelectCandidate = { _ in nextCommitState }
    vc.mockProxy.resetCounters()
    kbView.onSelectCloudCandidate?(habitPost.candidates[0])
    kbView.layoutIfNeeded()
    expect(vc.mockProxy.insertedTexts == ["下午"], "T14: tap commits suggestion text")
    expect(kbView.visibleCloudSuggestionTextsForTesting == ["三点", "见"], "T14: tap shows next habit suggestions at once")
    expect(aiBar.usesHabitSparkleColorForTesting, "T14: next habit suggestions keep soft grey sparkle")
    StubRuntime.shared.onSelectCandidate = nil

    // 7. Long press opens forget menu (hiding row & releasing hidden memory), forgetting updates state.
    kbView.presentHabitSuggestionMenuForTesting("三点")
    kbView.layoutIfNeeded()
    expect(aiBar.isHidden, "T14: habit forget menu hides cloud bar")
    expect(aiBar.retainedChipCountForTesting == 0 && !aiBar.hasRetainedPanelPathForTesting,
           "T14: hidden cloud bar retains zero chips and zero CGPath")
    kbView.onForgetHabitSuggestion?("三点")
    kbView.layoutIfNeeded()
    expect(StubRuntime.shared.forgetHabitCalls == ["三点"], "T14: forget calls keytao_session_forget_habit_suggestion_json")
    expect(kbView.visibleCloudSuggestionTextsForTesting == ["见"], "T14: returned state after forget is shown")
    expect(!aiBar.isHidden, "T14: remaining suggestions show again after forget")

    // 8. Dismissal with × removes row, releases hidden memory, and does NOT call keytao_clear_prediction_context.
    StubRuntime.shared.clearPredictionContextCalls = 0
    StubRuntime.shared.clearCompositionCalls = 0
    kbView.onDismissCloudPrediction?()
    kbView.layoutIfNeeded()
    expect(StubRuntime.shared.clearPredictionContextCalls == 0, "T14: dismiss must not break habit chain via keytao_clear_prediction_context")
    expect(StubRuntime.shared.clearCompositionCalls == 1, "T14: dismiss removes overlay via clearComposition")
    expect(aiBar.isHidden, "T14: row is hidden after dismiss")
    expect(aiBar.retainedChipCountForTesting == 0 && !aiBar.hasRetainedPanelPathForTesting,
           "T14: dismissed row keeps zero layout or picture resources in memory")

    // 9. Private field and English mode suppress the row.
    StubRuntime.shared.currentState = habitPost
    vc.mockProxy.mockSecure = true
    vc.applyHostTraitsForTesting()
    vc.applyStateForTesting(habitPost)
    kbView.layoutIfNeeded()
    expect(aiBar.isHidden, "T14: private/secure field hides habit row")
    vc.mockProxy.mockSecure = false
    vc.applyHostTraitsForTesting()

    var englishHabit = habitPost
    englishHabit.asciiMode = true
    StubRuntime.shared.currentState = englishHabit
    vc.applyStateForTesting(englishHabit)
    kbView.layoutIfNeeded()
    expect(aiBar.isHidden, "T14: English mode hides habit row")

    // 9b. Verify iOS habitSparkleColor matches keytao-theme HABIT_SPARKLE_COLOR (#8B93A1).
    let themeAiCardUrl = URL(fileURLWithPath: lightThemePath)
        .deletingLastPathComponent() // fixtures
        .deletingLastPathComponent() // tests
        .deletingLastPathComponent() // keytao-theme
        .appendingPathComponent("src/ai_card.rs")
    if let themeSrc = try? String(contentsOf: themeAiCardUrl, encoding: .utf8) {
        let pattern = #"HABIT_SPARKLE_COLOR:\s*RgbaColor\s*=\s*RgbaColor\s*\{\s*red:\s*0x([0-9A-Fa-f]{2}),\s*green:\s*0x([0-9A-Fa-f]{2}),\s*blue:\s*0x([0-9A-Fa-f]{2}),\s*alpha:\s*0x([0-9A-Fa-f]{2}),?\s*\}"#
        let regex = try? NSRegularExpression(pattern: pattern)
        let nsRange = NSRange(themeSrc.startIndex..<themeSrc.endIndex, in: themeSrc)
        let match = regex?.firstMatch(in: themeSrc, range: nsRange)
        expect(match != nil, "T14: found HABIT_SPARKLE_COLOR in keytao-theme/src/ai_card.rs")
        if let match {
            func hexByte(_ group: Int) -> Int {
                let r = Range(match.range(at: group), in: themeSrc)!
                return Int(themeSrc[r], radix: 16)!
            }
            let c = KeyTaoIOSCloudBar.habitSparkleColor
            expect(
                Int(c.red) == hexByte(1) &&
                Int(c.green) == hexByte(2) &&
                Int(c.blue) == hexByte(3) &&
                Int(c.alpha) == hexByte(4),
                "T14: iOS habitSparkleColor must match keytao-theme HABIT_SPARKLE_COLOR"
            )
        }
    } else {
        expect(false, "T14: could not read \(themeAiCardUrl.path)")
    }

    // 10. Optional visual snapshot export for habit-still (#8B93A1 grey) vs ai-still (theme blue).
    if let shotsDir = ProcessInfo.processInfo.environment["KEYTAO_HABIT_PANEL_SHOTS"], !shotsDir.isEmpty {
        try? FileManager.default.createDirectory(atPath: shotsDir, withIntermediateDirectories: true)
        func snapshotBar(_ state: KeyTaoImeState, fileName: String, bg: UIColor) {
            StubRuntime.shared.currentState = state
            vc.applyStateForTesting(state)
            kbView.layoutIfNeeded()
            aiBar.layoutIfNeeded()
            let size = aiBar.bounds.size
            guard size.width > 0 && size.height > 0 else { return }
            let format = UIGraphicsImageRendererFormat()
            format.scale = 2.0
            let renderer = UIGraphicsImageRenderer(size: size, format: format)
            let img = renderer.image { ctx in
                bg.setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                aiBar.layer.render(in: ctx.cgContext)
            }
            if let data = img.pngData() {
                let path = (shotsDir as NSString).appendingPathComponent(fileName)
                try? data.write(to: URL(fileURLWithPath: path))
            }
        }
        let habitRow = makePostCommitState(texts: ["下午", "开会", "见"], predictionSource: "habit")
        var habitLoadingRow = habitRow
        habitLoadingRow.predictionLoading = true
        let aiRow = makePostCommitState(texts: ["下午", "开会", "见"], predictionSource: "ai")
        let mixedRow = makePostCommitState(texts: ["下午", "开会", "见"], predictionSource: "mixed")
        snapshotBar(habitRow, fileName: "ios-row-habit-still-light.png", bg: UIColor(white: 0.94, alpha: 1.0))
        snapshotBar(habitLoadingRow, fileName: "ios-row-habit-loading-light.png", bg: UIColor(white: 0.94, alpha: 1.0))
        snapshotBar(aiRow, fileName: "ios-row-ai-still-light.png", bg: UIColor(white: 0.94, alpha: 1.0))
        snapshotBar(mixedRow, fileName: "ios-row-mixed-still-light.png", bg: UIColor(white: 0.94, alpha: 1.0))

        let darkThemeUrl = URL(fileURLWithPath: lightThemePath)
            .deletingLastPathComponent()
            .appendingPathComponent("default-ios-dark.json")
        if let darkData = try? Data(contentsOf: darkThemeUrl),
           let darkTheme = try? JSONDecoder().decode(KeyTaoImeTheme.self, from: darkData) {
            kbView.update(theme: darkTheme)
            snapshotBar(habitRow, fileName: "ios-row-habit-still-dark.png", bg: UIColor(white: 0.14, alpha: 1.0))
            snapshotBar(habitLoadingRow, fileName: "ios-row-habit-loading-dark.png", bg: UIColor(white: 0.14, alpha: 1.0))
            snapshotBar(aiRow, fileName: "ios-row-ai-still-dark.png", bg: UIColor(white: 0.14, alpha: 1.0))
            snapshotBar(mixedRow, fileName: "ios-row-mixed-still-dark.png", bg: UIColor(white: 0.14, alpha: 1.0))
            kbView.update(theme: theme)
        }
    }
}

// MARK: - Test 15: Word Card Code Suggest Controller Wiring

func test15_WordCardCodeSuggestWiring() {
    let vc = makeController()
    var fetchedWords: [String] = []
    var cancelCount = 0
    var pendingCompletion: ((KeyTaoWordCodeSuggestResponse?) -> Void)?

    vc.wordCardSuggestDebounceMsOverrideForTesting = 20
    vc.wordCardSuggestFetcherForTesting = { word, completion in
        fetchedWords.append(word)
        pendingCompletion = completion
        return {
            cancelCount += 1
        }
    }

    let fxkResponse = KeyTaoWordCodeSuggestResponse(
        suggestion: "fxko",
        codes: [
            KeyTaoWordCodeEntry(code: "fxk", takenBy: "复选框"),
            KeyTaoWordCodeEntry(code: "fxko", takenBy: nil),
            KeyTaoWordCodeEntry(code: "fxkoo", takenBy: nil),
        ]
    )

    // 1. Non-keytao6 scheme: no request, no chip row slot.
    var nonKeytaoState = KeyTaoImeState.empty
    nonKeytaoState.schemaId = "wanxiang"
    StubRuntime.shared.currentState = nonKeytaoState
    vc.setCurrentStateForTesting(nonKeytaoState)
    vc.openWordCardForTesting(word: "方案库", code: "", packageKey: "wanxiang")
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    expect(fetchedWords.isEmpty, "T15: non-keytao6 must make zero suggest requests, got \(fetchedWords)")
    expect(!vc.wordCardShowsSuggestRowSlotForTesting, "T15: non-keytao6 must not reserve chip row slot")
    vc.viewWillDisappear(false)
    vc.viewWillAppear(false)

    // 2. 键道6 with prefilled word opens using in-memory loadedPackageKey (no disk scan via listSwitcherPackages).
    var keytaoState = KeyTaoImeState.empty
    keytaoState.schemaId = "keytao"
    StubRuntime.shared.currentState = keytaoState
    StubRuntime.shared.loadedPackageKey = "builtin/keytao"
    StubRuntime.shared.listSwitcherPackagesCallCount = 0
    vc.setCurrentStateForTesting(keytaoState)
    vc.openWordCardForTesting(word: "方案库", code: "", packageKey: nil)
    expect(
        StubRuntime.shared.listSwitcherPackagesCallCount == 0,
        "T15: opening word card must not scan disk via listSwitcherPackages"
    )
    expect(vc.wordCardShowsSuggestRowSlotForTesting, "T15: keytao6 reserves chip row slot")
    expect(fetchedWords == ["方案库"], "T15: prefilled word fetches immediately, got \(fetchedWords)")
    pendingCompletion?(fxkResponse)
    expect(vc.wordCardCodeForTesting == "fxko", "T15: auto-fills first free code fxko")
    expect(vc.wordCardIsCodeSuggestionSelectedForTesting, "T15: auto-filled suggestion is selected")
    expect(vc.wordCardSuggestedCodesForTesting.map(\.code) == ["fxko", "fxkoo", "fxk"], "T15: chips ordered free-first then taken")

    // 3. Tapping a chip puts its code in field (including taken code).
    vc.selectWordCardSuggestedCodeForTesting("fxk")
    expect(vc.wordCardCodeForTesting == "fxk", "T15: tapping taken chip sets code to fxk")
    expect(!vc.wordCardIsCodeSuggestionSelectedForTesting, "T15: chip tap clears auto-selected mark")

    // 4. Deleting user-chosen code to empty restores suggestion.
    vc.handleCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.backspace, value: nil, fallbackValue: nil))
    vc.handleCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.backspace, value: nil, fallbackValue: nil))
    vc.handleCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.backspace, value: nil, fallbackValue: nil))
    expect(vc.wordCardCodeForTesting == "fxko" && vc.wordCardIsCodeSuggestionSelectedForTesting,
           "T15: emptying code restores suggestion fxko, got '\(vc.wordCardCodeForTesting)'")

    // 5. Typing replaces selected suggestion.
    vc.handleCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.input, value: "z", fallbackValue: "z"))
    expect(vc.wordCardCodeForTesting == "z" && !vc.wordCardIsCodeSuggestionSelectedForTesting,
           "T15: typing replaces selected suggestion with 'z', got '\(vc.wordCardCodeForTesting)'")

    // 6. Changing word debounces and in-card cache serves same word again without refetch.
    vc.selectWordCardFieldForTesting(.word)
    vc.handleCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.backspace, value: nil, fallbackValue: nil)) // 方案
    expect(fetchedWords.count == 1, "T15: word change waits for debounce before fetching")
    vc.insertHostTextForTesting("库") // back to 方案库 (cached!)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    expect(fetchedWords.count == 1, "T15: returning to cached word 方案库 must not refetch, got \(fetchedWords)")
    expect(vc.wordCardCodeForTesting == "z", "T15: user-typed 'z' still preserved when cache restores chips")
    expect(vc.wordCardSuggestedCodesForTesting.map(\.code) == ["fxko", "fxkoo", "fxk"], "T15: cached chips restored")

    // 7. New uncached word triggers debounced fetch, and viewWillDisappear cancels in-flight request!
    vc.insertHostTextForTesting("房") // 方案库房
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    expect(fetchedWords == ["方案库", "方案库房"], "T15: debounced fetch fires for 方案库房, got \(fetchedWords)")
    let cancelsBeforeHide = cancelCount
    let staleCompletion = pendingCompletion
    vc.viewWillDisappear(false)
    expect(cancelCount > cancelsBeforeHide, "T15: viewWillDisappear must cancel in-flight suggest request")
    expect(!vc.isWordCardOpenForTesting, "T15: viewWillDisappear closes word card")
    staleCompletion?(fxkResponse)
    expect(!vc.isWordCardOpenForTesting && vc.wordCardCodeForTesting.isEmpty, "T15: late callback after hide is ignored")
    vc.viewWillAppear(false)

    // 8. Private field blocks card & sends zero requests.
    let countBeforePrivate = fetchedWords.count
    vc.mockProxy.mockSecure = true
    vc.applyHostTraitsForTesting()
    vc.openWordCardForTesting(word: "高铁站", code: "", packageKey: "builtin/keytao")
    expect(!vc.isWordCardOpenForTesting, "T15: private field blocks word card")
    expect(fetchedWords.count == countBeforePrivate, "T15: private field makes zero suggest requests")
    vc.mockProxy.mockSecure = false
    vc.applyHostTraitsForTesting()

    // 9. M4 + MF4: Submit cancels pending suggest timer / in-flight fetch, ignores late completion while saving,
    //    and failed save reschedules suggestions for the current word.
    StubRuntime.shared.quickAddDelayMs = 80
    StubRuntime.shared.quickAddShouldFail = true
    fetchedWords.removeAll()
    vc.openWordCardForTesting(word: "方案库", code: "fa", packageKey: "builtin/keytao")
    expect(
        StubRuntime.shared.inputPolicyCalls.last?.learning == false,
        "T15/MF6: opening word card must disable learning so card typing is not recorded as host habit/context"
    )
    let cancelsBeforeSubmit = cancelCount
    let inFlightCompletion = pendingCompletion
    vc.handleCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.enter, value: nil, fallbackValue: nil))
    expect(cancelCount > cancelsBeforeSubmit, "T15/M4: submit must cancel in-flight suggest request")
    inFlightCompletion?(fxkResponse)
    expect(vc.wordCardCodeForTesting == "fa", "T15/M4: late suggestion during save must not mutate code")
    expect(vc.wordCardSuggestedCodesForTesting.isEmpty, "T15/M4: late suggestion during save must not mutate chips")
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.18))
    expect(fetchedWords.count == 2 && fetchedWords.last == "方案库", "T15/MF4: failed save must reschedule suggestions for 方案库, got \(fetchedWords)")
    StubRuntime.shared.quickAddDelayMs = 0
    StubRuntime.shared.quickAddShouldFail = false

    // 10. MF6: Tapping 添加 while composing in 词条 commits into word field and keeps card open;
    //     0-candidate keeps raw letters visible and saves nothing.
    vc.selectWordCardFieldForTesting(.word)
    let savesBeforeZeroCand = StubRuntime.shared.quickAddCallCount
    var zeroCand = KeyTaoImeState.empty
    zeroCand.schemaId = "keytao"
    zeroCand.preedit = "zzzz"
    StubRuntime.shared.currentState = zeroCand
    vc.setCurrentStateForTesting(zeroCand)
    vc.submitWordCardFromButtonForTesting()
    expect(vc.isWordCardOpenForTesting, "T15/MF6: 0-candidate submit keeps card open")
    expect(StubRuntime.shared.quickAddCallCount == savesBeforeZeroCand, "T15/MF6: 0-candidate submit saves nothing")

    var composingCand = makeTypingState(preedit: "ku", nativeTexts: ["库"])
    composingCand.schemaId = "keytao"
    StubRuntime.shared.currentState = composingCand
    StubRuntime.shared.commitCompositionResult = "库"
    vc.setCurrentStateForTesting(composingCand)
    vc.submitWordCardFromButtonForTesting()
    expect(vc.isWordCardOpenForTesting, "T15/MF6: composing submit keeps card open after committing candidate")
    expect(vc.wordCardWordForTesting == "方案库库", "T15/MF6: candidate committed into word field, got '\(vc.wordCardWordForTesting)'")
    expect(StubRuntime.shared.quickAddCallCount == savesBeforeZeroCand, "T15/MF6: first tap only commits, saving needs next tap")

    // 11. MF7: Switching to easy_en closes word card and restores learning policy.
    StubRuntime.shared.schemasJson = #"[{"id":"keytao","name":"键道6"},{"id":"easy_en","name":"Easy English"}]"#
    vc.handleCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.rimeSchema, value: "easy_en", fallbackValue: nil))
    expect(!vc.isWordCardOpenForTesting, "T15/MF7: switching to easy_en must close word card")
    expect(
        StubRuntime.shared.inputPolicyCalls.last?.learning == true,
        "T15/MF6: closing word card must restore host learning policy"
    )
    StubRuntime.shared.schemasJson = nil
}

/// A tap on a suggestion ends the touch on the old list: the next own words show at once
/// and the AI answer for them still arrives, exactly as on a PC.
func test16_ChipTapKeepsNextListAndAi() {
    let vc = makeController()
    let kbView = vc.keyboardViewForTesting()!
    vc.beginAppearanceTransition(true, animated: false)
    vc.endAppearanceTransition()
    let first = makePostCommitState(texts: ["下午", "开会"], predictionSource: "habit")
    StubRuntime.shared.currentState = first
    vc.applyStateForTesting(first)
    kbView.layoutIfNeeded()
    var next = makePostCommitState(texts: ["三点", "见"], predictionSource: "habit")
    next.committed = "下午"
    next.accepted = true
    StubRuntime.shared.onSelectCandidate = { _ in next }
    defer { StubRuntime.shared.onSelectCandidate = nil }
    vc.mockProxy.resetCounters()
    expect(kbView.candidateAiBarForTesting.tapChipForTesting(at: 0), "T16: suggestion chip exists and taps")
    kbView.layoutIfNeeded()
    expect(vc.mockProxy.insertedTexts == ["下午"], "T16: tap commits, got \(vc.mockProxy.insertedTexts)")
    expect(kbView.visibleCloudSuggestionTextsForTesting == ["三点", "见"],
           "T16: tap shows the next own words, got \(kbView.visibleCloudSuggestionTextsForTesting)")

    StubRuntime.shared.currentState = makePostCommitState(texts: ["三点半", "三点", "见"], predictionSource: "mixed")
    StubRuntime.shared.triggerPredictionCallback()
    drainMainQueue()
    expect(kbView.visibleCloudSuggestionTextsForTesting == ["三点半", "三点", "见"],
           "T16: AI supplements the next own words, got \(kbView.visibleCloudSuggestionTextsForTesting)")
}

/// The AI icon moves from the first moment AI works, with or without a list, as on a PC.
func test17_AiIconMovesWhileAiWorksWithoutList() {
    let vc = makeController()
    let kbView = vc.keyboardViewForTesting()!
    vc.beginAppearanceTransition(true, animated: false)
    vc.endAppearanceTransition()
    let bar = kbView.candidateAiBarForTesting

    // After a commit without own words the toolbar stays and its AI icon moves.
    let idle = KeyTaoImeState.empty
    StubRuntime.shared.currentState = idle
    vc.applyStateForTesting(idle)
    kbView.layoutIfNeeded()
    expect(!kbView.isAiWorkingForTesting, "T17: icon rests while AI does nothing")
    var loading = idle
    loading.predictionLoading = true
    StubRuntime.shared.currentState = loading
    StubRuntime.shared.triggerPredictionCallback()
    drainMainQueue()
    kbView.layoutIfNeeded()
    expect(kbView.isAiWorkingForTesting && bar.isHidden, "T17: toolbar AI icon moves while AI works after a commit")
    StubRuntime.shared.currentState = idle
    StubRuntime.shared.triggerPredictionCallback()
    drainMainQueue()
    expect(!kbView.isAiWorkingForTesting, "T17: icon rests when AI ends without an answer")

    // While typing, the sparkle waits where the answer will open and lets taps through.
    let typing = makeTypingState(preedit: "sj")
    StubRuntime.shared.currentState = typing
    vc.applyStateForTesting(typing)
    kbView.layoutIfNeeded()
    expect(bar.isHidden, "T17: nothing covers the candidates before AI works")
    var typingLoading = typing
    typingLoading.predictionLoading = true
    StubRuntime.shared.currentState = typingLoading
    StubRuntime.shared.triggerPredictionCallback()
    drainMainQueue()
    kbView.layoutIfNeeded()
    expect(!bar.isHidden && kbView.cloudAiRowLayoutForTesting.shouldPulseSparkle, "T17: moving sparkle shows while typing")
    expect(!bar.isUserInteractionEnabled, "T17: taps reach the candidates below the waiting sparkle")
    expect(bar.sparkleColorForTesting == kbView.toolbarAiColorForTesting, "T17: the sparkle keeps the theme colour")
    StubRuntime.shared.currentState = typing
    StubRuntime.shared.triggerPredictionCallback()
    drainMainQueue()
    kbView.layoutIfNeeded()
    expect(bar.isHidden, "T17: sparkle leaves when AI ends without an answer")
}

/// MF1: VoiceOver must not reach or activate the waiting sparkle; candidates below stay reachable.
func test18_WaitingSparkleHiddenFromVoiceOver() {
    let view = makeKeyboardView(width: 411)
    let delegate = TestKeyboardController()
    view.delegate = delegate
    let bar = view.candidateAiBarForTesting

    var typingLoading = makeTypingState(
        preedit: "sj",
        nativeTexts: ["时间", "事件", "世间", "实践", "实际", "设计", "手机", "数据"]
    )
    typingLoading.predictionLoading = true
    view.update(state: typingLoading)
    view.updateCloudPredictions(candidates: [], postCommit: false, loading: true, nowMs: 100)
    view.layoutIfNeeded()
    expect(!bar.isHidden && view.cloudAiRowLayoutForTesting.shouldPulseSparkle, "T18/MF1: waiting sparkle visible")

    let a11yElements = (view.accessibilityElements as? [NSObject]) ?? []
    let hasAiHandle = a11yElements.contains {
        ($0 as? UIView)?.accessibilityIdentifier == "keytao-cloud-handle"
            || ($0 as? UIAccessibilityIdentification)?.accessibilityIdentifier == "keytao-cloud-handle"
            || $0.accessibilityLabel == "AI 联想"
    }
    expect(!hasAiHandle, "T18/MF1: waiting sparkle must not appear in keyboard accessibilityElements")
    expect(bar.accessibleChildren().isEmpty, "T18/MF1: waiting cloud bar must expose zero accessibleChildren")

    expect(!bar.accessibilityActivateHandleForTesting(), "T18/MF1: waiting sparkle must not activate via VoiceOver")
    expect(delegate.recordedCandidateSelections.isEmpty, "T18/MF1: activating waiting handle must not select anything")

    let candidateElements = a11yElements.filter {
        (($0 as? UIAccessibilityIdentification)?.accessibilityIdentifier ?? "").hasPrefix("keytao-candidate-")
    }
    expect(candidateElements.count >= 4, "T18/MF1: candidates stay reachable in VoiceOver, got \(candidateElements.count)")
    if let lastCand = candidateElements.last {
        expect(lastCand.accessibilityActivate(), "T18/MF1: candidate under waiting sparkle remains activatable")
        expect(delegate.recordedCandidateSelections.count == 1,
               "T18/MF1: activating candidate selects it, got \(delegate.recordedCandidateSelections)")
    }

    // Once real AI suggestions arrive, the handle becomes reachable again.
    let arrived = makeTypingState(
        preedit: "sj",
        nativeTexts: ["时间", "事件", "世间", "实践"],
        cloudTexts: ["时间还没定"]
    )
    view.update(state: arrived)
    view.updateCloudPredictions(candidates: arrived.cloudCandidates, postCommit: false, loading: false, nowMs: 200)
    view.layoutIfNeeded()
    let arrivedElements = (view.accessibilityElements as? [NSObject]) ?? []
    let hasHandleAfter = arrivedElements.contains {
        (($0 as? UIView)?.accessibilityIdentifier == "keytao-cloud-handle"
            || ($0 as? UIAccessibilityIdentification)?.accessibilityIdentifier == "keytao-cloud-handle")
            && $0.accessibilityLabel == "AI 联想"
    }
    expect(hasHandleAfter, "T18/MF1: AI handle becomes reachable once suggestions arrive")
}

/// MF2: Tapping a post-commit suggestion chip while the list is still gliding must not lock the next list.
func test19_ChipTapWhileGlidingDoesNotLockNextList() {
    let vc = makeController()
    let kbView = vc.keyboardViewForTesting()!
    vc.beginAppearanceTransition(true, animated: false)
    vc.endAppearanceTransition()
    let bar = kbView.candidateAiBarForTesting

    let first = makePostCommitState(
        texts: ["下午", "开会", "讨论", "项目", "进度", "安排", "计划", "总结"],
        predictionSource: "habit"
    )
    StubRuntime.shared.currentState = first
    vc.applyStateForTesting(first)
    kbView.layoutIfNeeded()

    var next = makePostCommitState(texts: ["三点", "见"], predictionSource: "habit")
    next.committed = "下午"
    next.accepted = true
    StubRuntime.shared.onSelectCandidate = { _ in
        StubRuntime.shared.currentState = next
        return next
    }
    defer { StubRuntime.shared.onSelectCandidate = nil }

    bar.simulateScrollGlideForTesting()
    expect(bar.tapChipForTesting(at: 0), "T19/MF2: chip tap while gliding succeeds")
    kbView.layoutIfNeeded()
    expect(kbView.visibleCloudSuggestionTextsForTesting == ["三点", "见"],
           "T19/MF2: next own-word list shows, got \(kbView.visibleCloudSuggestionTextsForTesting)")

    StubRuntime.shared.currentState = makePostCommitState(texts: ["三点半", "三点", "见"], predictionSource: "mixed")
    StubRuntime.shared.triggerPredictionCallback()
    drainMainQueue()
    kbView.layoutIfNeeded()
    expect(kbView.visibleCloudSuggestionTextsForTesting == ["三点半", "三点", "见"],
           "T19/MF2: AI answer supplements next list after gliding tap, got \(kbView.visibleCloudSuggestionTextsForTesting)")

    // The same list again: nothing is rebuilt, and the AI answer must still get in.
    bar.simulateScrollGlideForTesting()
    next = makePostCommitState(texts: ["三点半", "三点", "见"], predictionSource: "mixed")
    next.committed = "三点半"
    next.accepted = true
    expect(bar.tapChipForTesting(at: 0), "T19: chip tap on the same list succeeds")
    StubRuntime.shared.currentState = makePostCommitState(texts: ["开会", "三点半"], predictionSource: "mixed")
    StubRuntime.shared.triggerPredictionCallback()
    drainMainQueue()
    kbView.layoutIfNeeded()
    expect(kbView.visibleCloudSuggestionTextsForTesting == ["开会", "三点半"],
           "T19: AI answer gets in after an identical list, got \(kbView.visibleCloudSuggestionTextsForTesting)")
}

/// A dismissed or cleared list must not come back after a panel closes, even when it was still gliding.
func test23_DismissedGlidingListStaysAwayAfterPanel() {
    for viaDismiss in [true, false] {
        let vc = makeController()
        let kbView = vc.keyboardViewForTesting()!
        kbView.update(clipboardFullAccess: true)
        vc.beginAppearanceTransition(true, animated: false)
        vc.endAppearanceTransition()
        let list = makePostCommitState(
            texts: ["下午", "开会", "讨论", "项目", "进度", "安排", "计划", "总结"],
            predictionSource: "habit"
        )
        StubRuntime.shared.currentState = list
        vc.applyStateForTesting(list)
        kbView.layoutIfNeeded()
        expect(kbView.visibleCloudSuggestionTextsForTesting.count == 8, "T23: list shows before the glide")

        kbView.candidateAiBarForTesting.simulateScrollGlideForTesting()
        if viaDismiss {
            StubRuntime.shared.currentState = KeyTaoImeState.empty
            kbView.candidateAiBarForTesting.tapDismissForTesting()
            kbView.layoutIfNeeded()
            expect(kbView.visibleCloudSuggestionTextsForTesting.isEmpty,
                   "T23: ✕ removes a gliding list at once, got \(kbView.visibleCloudSuggestionTextsForTesting)")
        }
        kbView.dispatchKeyCommandForTesting(.panel("clipboard"))
        kbView.layoutIfNeeded()
        StubRuntime.shared.currentState = KeyTaoImeState.empty
        StubRuntime.shared.triggerPredictionCallback()
        drainMainQueue()
        kbView.dispatchKeyCommandForTesting(.panel("close"))
        kbView.layoutIfNeeded()
        expect(kbView.visibleCloudSuggestionTextsForTesting.isEmpty,
               "T23: old list stays away after the panel (✕ \(viaDismiss)), got \(kbView.visibleCloudSuggestionTextsForTesting)")
    }
}

/// MF4: Icon stops when AI stops (and late answers show) regardless of which panel was open meanwhile,
/// and the display link runs only while a moving AI mark is actually on screen.
func test20_AiIconStopsAndLateAnswerShowsAcrossAllPanels() {
    let vc = makeController()
    let kbView = vc.keyboardViewForTesting()!
    kbView.update(clipboardFullAccess: true)
    vc.beginAppearanceTransition(true, animated: false)
    vc.endAppearanceTransition()

    func startPostCommitLoading() {
        let idle = KeyTaoImeState.empty
        StubRuntime.shared.currentState = idle
        vc.applyStateForTesting(idle)
        var loading = idle
        loading.predictionLoading = true
        StubRuntime.shared.currentState = loading
        StubRuntime.shared.triggerPredictionCallback()
        drainMainQueue()
        kbView.layoutIfNeeded()
        expect(kbView.isAiWorkingForTesting && kbView.shouldRunAiSparkleDisplayLinkForTesting,
               "T20/MF4: setup post-commit toolbar loading active")
    }

    // 1. Word card: AI stops while open -> icon rests after close; late answer while open -> shows after close.
    startPostCommitLoading()
    vc.openWordCardForTesting()
    kbView.layoutIfNeeded()
    expect(!kbView.isAiWorkingForTesting && !kbView.shouldRunAiSparkleDisplayLinkForTesting,
           "T20/MF4: word card suppresses loading and display link")
    StubRuntime.shared.currentState = KeyTaoImeState.empty
    StubRuntime.shared.triggerPredictionCallback()
    drainMainQueue()
    vc.closeWordCardForTesting()
    kbView.layoutIfNeeded()
    expect(!kbView.isAiWorkingForTesting, "T20/MF4: word card close does not revive stopped AI")

    startPostCommitLoading()
    vc.openWordCardForTesting()
    let latePost = makePostCommitState(texts: ["晚点说", "好的"], predictionSource: "ai")
    StubRuntime.shared.currentState = latePost
    StubRuntime.shared.triggerPredictionCallback()
    drainMainQueue()
    vc.closeWordCardForTesting()
    kbView.layoutIfNeeded()
    expect(kbView.visibleCloudSuggestionTextsForTesting == ["晚点说", "好的"],
           "T20/MF4: late answer shows after word card closes, got \(kbView.visibleCloudSuggestionTextsForTesting)")

    // 2. AI panel: AI stops while open -> rests; late answer -> shows.
    startPostCommitLoading()
    vc.openAiPanelForTesting()
    kbView.layoutIfNeeded()
    expect(!kbView.isAiWorkingForTesting, "T20/MF4: AI panel suppresses toolbar prediction loading")
    StubRuntime.shared.currentState = KeyTaoImeState.empty
    StubRuntime.shared.triggerPredictionCallback()
    drainMainQueue()
    vc.closeAiPanelForTesting()
    kbView.layoutIfNeeded()
    expect(!kbView.isAiWorkingForTesting, "T20/MF4: AI panel close does not revive stopped AI")

    startPostCommitLoading()
    vc.openAiPanelForTesting()
    StubRuntime.shared.currentState = latePost
    StubRuntime.shared.triggerPredictionCallback()
    drainMainQueue()
    vc.closeAiPanelForTesting()
    kbView.layoutIfNeeded()
    expect(kbView.visibleCloudSuggestionTextsForTesting == ["晚点说", "好的"],
           "T20/MF4: late answer shows after AI panel closes, got \(kbView.visibleCloudSuggestionTextsForTesting)")

    // 3. Function panel: display link stops while open; AI stops -> rests; late answer -> shows.
    startPostCommitLoading()
    kbView.dispatchKeyCommandForTesting(.panel("clipboard"))
    kbView.layoutIfNeeded()
    expect(!kbView.shouldRunAiSparkleDisplayLinkForTesting,
           "T20/MF4: function panel stops display link")
    StubRuntime.shared.currentState = KeyTaoImeState.empty
    StubRuntime.shared.triggerPredictionCallback()
    drainMainQueue()
    kbView.dispatchKeyCommandForTesting(.panel("close"))
    kbView.layoutIfNeeded()
    expect(!kbView.isAiWorkingForTesting && !kbView.shouldRunAiSparkleDisplayLinkForTesting,
           "T20/MF4: function panel close does not revive stopped AI")

    startPostCommitLoading()
    kbView.dispatchKeyCommandForTesting(.panel("clipboard"))
    kbView.layoutIfNeeded()
    StubRuntime.shared.currentState = latePost
    StubRuntime.shared.triggerPredictionCallback()
    drainMainQueue()
    kbView.dispatchKeyCommandForTesting(.panel("close"))
    kbView.layoutIfNeeded()
    expect(kbView.visibleCloudSuggestionTextsForTesting == ["晚点说", "好的"],
           "T20/MF4: late answer shows after function panel closes, got \(kbView.visibleCloudSuggestionTextsForTesting)")

    // 4. Expanded candidate list: display link stops while open; AI stops -> waiting sparkle gone; late answer -> shows.
    let typing = makeTypingState(preedit: "sj", nativeTexts: ["时间", "事件", "世间", "实践"])
    var typingLoading = typing
    typingLoading.predictionLoading = true
    StubRuntime.shared.currentState = typingLoading
    vc.applyStateForTesting(typingLoading)
    kbView.layoutIfNeeded()
    expect(kbView.shouldRunAiSparkleDisplayLinkForTesting, "T20/MF4: typing waiting sparkle runs display link")
    kbView.toggleCandidatePanelForTesting()
    kbView.layoutIfNeeded()
    expect(!kbView.shouldRunAiSparkleDisplayLinkForTesting, "T20/MF4: expanded list stops display link")
    StubRuntime.shared.currentState = typing
    StubRuntime.shared.triggerPredictionCallback()
    drainMainQueue()
    kbView.toggleCandidatePanelForTesting()
    kbView.layoutIfNeeded()
    expect(!kbView.isAiWorkingForTesting && kbView.candidateAiBarForTesting.isHidden,
           "T20/MF4: expanded list close does not revive stopped waiting sparkle")

    StubRuntime.shared.currentState = typingLoading
    vc.applyStateForTesting(typingLoading)
    kbView.layoutIfNeeded()
    kbView.toggleCandidatePanelForTesting()
    kbView.layoutIfNeeded()
    let lateTyping = makeTypingState(preedit: "sj", nativeTexts: ["时间", "事件", "世间", "实践"], cloudTexts: ["时间还没定"])
    StubRuntime.shared.currentState = lateTyping
    StubRuntime.shared.triggerPredictionCallback()
    drainMainQueue()
    kbView.toggleCandidatePanelForTesting()
    kbView.layoutIfNeeded()
    expect(kbView.visibleCloudSuggestionTextsForTesting == ["时间还没定"],
           "T20/MF4: late typing answer shows after expanded list closes, got \(kbView.visibleCloudSuggestionTextsForTesting)")

    // 5. Candidate menu: display link stops while open; AI stops -> rests; late answer -> shows.
    StubRuntime.shared.currentState = typingLoading
    vc.applyStateForTesting(typingLoading)
    kbView.layoutIfNeeded()
    kbView.presentCandidateMenuForTesting(word: "时间", code: "sj")
    kbView.layoutIfNeeded()
    expect(!kbView.shouldRunAiSparkleDisplayLinkForTesting, "T20/MF4: candidate menu stops display link")
    StubRuntime.shared.currentState = typing
    StubRuntime.shared.triggerPredictionCallback()
    drainMainQueue()
    kbView.closeCandidateMenuForTesting()
    kbView.layoutIfNeeded()
    expect(!kbView.isAiWorkingForTesting && kbView.candidateAiBarForTesting.isHidden,
           "T20/MF4: candidate menu close does not revive stopped AI")

    StubRuntime.shared.currentState = typingLoading
    vc.applyStateForTesting(typingLoading)
    kbView.layoutIfNeeded()
    kbView.presentCandidateMenuForTesting(word: "时间", code: "sj")
    kbView.layoutIfNeeded()
    StubRuntime.shared.currentState = lateTyping
    StubRuntime.shared.triggerPredictionCallback()
    drainMainQueue()
    kbView.closeCandidateMenuForTesting()
    kbView.layoutIfNeeded()
    expect(kbView.visibleCloudSuggestionTextsForTesting == ["时间还没定"],
           "T20/MF4: late typing answer shows after candidate menu closes, got \(kbView.visibleCloudSuggestionTextsForTesting)")

    // 6. Clipboard strip: suppresses loading and display link immediately, and stays stopped after dismiss.
    startPostCommitLoading()
    let now = Date().timeIntervalSince1970
    kbView.update(clipboardSuggestions: [KeyTaoClipboardSuggestionItem(key: "剪贴板", text: "剪贴板", copiedAt: now)])
    kbView.layoutIfNeeded()
    expect(!kbView.isAiWorkingForTesting && !kbView.shouldRunAiSparkleDisplayLinkForTesting,
           "T20/MF4: clipboard strip stops toolbar loading and display link")
    StubRuntime.shared.currentState = KeyTaoImeState.empty
    kbView.clearClipboardSuggestion(consume: false)
    kbView.layoutIfNeeded()
    expect(!kbView.isAiWorkingForTesting && !kbView.shouldRunAiSparkleDisplayLinkForTesting,
           "T20/MF4: clearing clipboard strip does not revive stopped AI")

    // 7. Voice: display link stops while listening; AI stops -> rests; late answer -> shows.
    startPostCommitLoading()
    kbView.updateVoiceInput(featureAvailable: true, fieldAllowed: true, phase: .listening)
    kbView.layoutIfNeeded()
    expect(!kbView.shouldRunAiSparkleDisplayLinkForTesting, "T20/MF4: voice listening stops display link")
    StubRuntime.shared.currentState = KeyTaoImeState.empty
    StubRuntime.shared.triggerPredictionCallback()
    drainMainQueue()
    kbView.updateVoiceInput(featureAvailable: true, fieldAllowed: true, phase: .idle)
    kbView.layoutIfNeeded()
    expect(!kbView.isAiWorkingForTesting, "T20/MF4: voice close does not revive stopped AI")

    startPostCommitLoading()
    kbView.updateVoiceInput(featureAvailable: true, fieldAllowed: true, phase: .listening)
    kbView.layoutIfNeeded()
    StubRuntime.shared.currentState = latePost
    StubRuntime.shared.triggerPredictionCallback()
    drainMainQueue()
    kbView.updateVoiceInput(featureAvailable: true, fieldAllowed: true, phase: .idle)
    kbView.layoutIfNeeded()
    expect(kbView.visibleCloudSuggestionTextsForTesting == ["晚点说", "好的"],
           "T20/MF4: late answer shows after voice closes, got \(kbView.visibleCloudSuggestionTextsForTesting)")

    // 8. Display link only runs when a moving .ai toolbar button is actually visible (not removed or scrolled off-screen).
    startPostCommitLoading()
    var noAiConfig = kbView.currentConfig()
    noAiConfig.toolbarButtons = ["rime", "clipboard", "emoji", "layout"].map { KeyTaoToolbarButtonSpec(id: $0) }
    kbView.update(config: noAiConfig)
    kbView.layoutIfNeeded()
    expect(!kbView.shouldRunAiSparkleDisplayLinkForTesting,
           "T20/MF4: display link must not run when .ai button is removed from toolbar")

    var wideToolbarConfig = kbView.currentConfig()
    wideToolbarConfig.toolbarButtons = ["rime", "language", "editor", "clipboard", "emoji", "phrases", "layout", "line_start", "line_end", "ai"]
        .map { KeyTaoToolbarButtonSpec(id: $0, action: $0.hasPrefix("line_") ? .edit("lineStart") : nil) }
    kbView.update(config: wideToolbarConfig)
    kbView.layoutIfNeeded()
    kbView.scrollToolbarForTesting(to: 0)
    let aiHiddenAtZero = !kbView.shouldRunAiSparkleDisplayLinkForTesting
    kbView.scrollToolbarForTesting(to: 1000)
    let aiVisibleAtEnd = kbView.shouldRunAiSparkleDisplayLinkForTesting
    expect(aiHiddenAtZero && aiVisibleAtEnd,
           "T20/MF4: display link tracks whether .ai toolbar button is scrolled into view (at0=\(!aiHiddenAtZero), atEnd=\(aiVisibleAtEnd))")
}

/// S1: Toolbar sparkle ticks invalidate only the .ai button rect, and a chip tap drops the extra full invalidation.
func test21_ToolbarSparkleRedrawsOnlyButtonAndChipTapSkipsExtraInvalidation() {
    let vc = makeController()
    let kbView = vc.keyboardViewForTesting()!
    vc.beginAppearanceTransition(true, animated: false)
    vc.endAppearanceTransition()

    // Part A: toolbar .ai animation tick invalidates only the .ai button rect, not the full bar.
    var loading = KeyTaoImeState.empty
    loading.predictionLoading = true
    StubRuntime.shared.currentState = loading
    vc.applyStateForTesting(loading)
    kbView.layoutIfNeeded()

    kbView.recordInvalidationsForTesting = false
    kbView.recordInvalidationsForTesting = true
    kbView.tickAiSparkleAnimationForTesting()
    let fullRedraws = kbView.keyboardFullRedrawCountForTesting
    let rects = kbView.keyboardInvalidatedRectsForTesting
    kbView.recordInvalidationsForTesting = false
    expect(fullRedraws == 0, "T21/S1: toolbar sparkle tick must not trigger full redraw, got \(fullRedraws)")
    expect(rects.count == 1, "T21/S1: toolbar sparkle tick must invalidate one rect, got \(rects.count)")
    if let rect = rects.first {
        expect(rect.width > 0 && rect.width < kbView.bounds.width * 0.4,
               "T21/S1: toolbar sparkle tick must redraw only the .ai button rect (width=\(rect.width), bar=\(kbView.bounds.width))")
    }

    // Part B: tapping a post-commit chip does not add a trailing full invalidation from onTouchStateChanged(false).
    let first = makePostCommitState(texts: ["下午", "开会"], predictionSource: "habit")
    StubRuntime.shared.currentState = first
    vc.applyStateForTesting(first)
    kbView.layoutIfNeeded()
    var next = makePostCommitState(texts: ["三点", "见"], predictionSource: "habit")
    next.committed = "下午"
    next.accepted = true
    StubRuntime.shared.onSelectCandidate = { _ in
        StubRuntime.shared.currentState = next
        return next
    }
    defer { StubRuntime.shared.onSelectCandidate = nil }

    kbView.recordInvalidationsForTesting = false
    kbView.recordInvalidationsForTesting = true
    expect(kbView.candidateAiBarForTesting.tapChipForTesting(at: 0), "T21/S1: chip tap executes")
    let tapFullRedraws = kbView.keyboardFullRedrawCountForTesting
    kbView.recordInvalidationsForTesting = false
    expect(tapFullRedraws == 0,
           "T21/S1: chip tap must not trigger needless trailing full invalidation, got \(tapFullRedraws)")
}

/// S2: While waiting, preedit is shortened no more than the sparkle needs, and no trailing padding jumps scroll.
func test22_WaitingSparkleNoPreeditShrinkOrScrollJump() {
    let view = makeKeyboardView(width: 411)

    // Part A: short candidate (free room) -> the sparkle waits where the answer opens and the code stays whole.
    let freeRoomTyping = makeTypingState(preedit: "abcdefghij", nativeTexts: ["词"])
    view.update(state: freeRoomTyping)
    view.updateCloudPredictions(candidates: [], postCommit: false, loading: true, nowMs: 150)
    view.layoutIfNeeded()
    let waitingLayout = view.cloudAiRowLayoutForTesting
    expect(waitingLayout.isVisible && waitingLayout.placement == .freeRoom && !waitingLayout.showsChips,
           "T22/S2: freeRoom waiting active")
    expect(waitingLayout.width == waitingLayout.openWidth, "T22/S2: sparkle waits where the answer opens")
    expect(view.inlinePreeditRectForTesting.width >= view.inlinePreeditTextWidthForTesting,
           "T22/S2: the code is not cut while AI works")

    // Part B: long candidate list scrolled to end -> no trailing padding added/dropped, scroll does not jump.
    let longList = makeTypingState(
        preedit: "sj",
        nativeTexts: ["时间", "事件", "世间", "实践", "实际", "设计", "手机", "数据", "世界", "世纪", "视觉", "时机"]
    )
    view.update(state: longList)
    view.updateCloudPredictions(candidates: [], postCommit: false, loading: true, nowMs: 200)
    view.layoutIfNeeded()
    expect(view.cloudAiRowLayoutForTesting.extraCandidateTrailingPadding == 0,
           "T22/S2: waiting layout adds zero trailing padding, got \(view.cloudAiRowLayoutForTesting.extraCandidateTrailingPadding)")
    view.scrollInlineCandidatesForTesting(to: 10_000)
    view.layoutIfNeeded()
    let scrollWhileWaiting = view.candidateScrollXForTesting
    expect(scrollWhileWaiting > 0, "T22/S2: scrolled to end of long candidate list")

    view.updateCloudPredictions(candidates: [], postCommit: false, loading: false, nowMs: 300)
    view.layoutIfNeeded()
    let scrollAfterEnd = view.candidateScrollXForTesting
    expect(abs(scrollAfterEnd - scrollWhileWaiting) < 0.5,
           "T22/S2: scroll must not jump when waiting ends without answer (\(scrollWhileWaiting) -> \(scrollAfterEnd))")
}

/// Task 359: Real view touch/swipe sequences for widening the AI area on iPhone (overlay + free room + fling + screenshots).
func test24_AiAreaSwipeGrowAndScreenshots() {
    let candidates = ["时间", "事件", "世间", "实践", "十点", "瞬间", "山间", "市价"]
    let aiAnswers = ["时间还没定", "时间来得及", "时间改到下午", "时间太赶了"]

    func makeTypingAiState(native: [String], ai: [String]) -> (KeyTaoImeState, [KeyTaoCandidate]) {
        let st = makeTypingState(preedit: "sj", nativeTexts: native)
        let cloud = ai.enumerated().map {
            KeyTaoCandidate(text: $0.element, comment: nil, index: native.count + $0.offset)
        }
        return (st, cloud)
    }

    // 1. Overlay mode: real swipe left -> 1:1 widen then scroll, 0 full updates/chip rebuilds during drag,
    //    release glides to widest + fling keeps scroll speed; tap widened chip commits AI; tap cand 0 commits cand 0;
    //    tap ✦ shrinks straight to collapsed and next tap opens to open (50%).
    do {
        let view = makeKeyboardView(width: 390)
        var selectedAi: String?
        view.onSelectCloudCandidate = { selectedAi = $0.text }

        let (st, cloud) = makeTypingAiState(native: candidates, ai: aiAnswers)
        view.update(state: st)
        view.updateCloudPredictions(candidates: cloud, postCommit: false, loading: false, nowMs: 1000)
        view.layoutIfNeeded()

        let bar = view.candidateAiBarForTesting
        let openLayout = view.cloudAiRowLayoutForTesting
        expect(openLayout.placement == .overlay && !openLayout.isWidened, "T24: starts at overlay open")
        expect(openLayout.widestWidth > openLayout.openWidth + 20,
               "T24: widest (\(openLayout.widestWidth)) must exceed open (\(openLayout.openWidth)) for long AI answers")
        let openTrailing = openLayout.extraCandidateTrailingPadding
        let openFrameW = bar.frame.width - KeyTaoIOSCloudBar.softEdgeWidth
        expect(abs(openFrameW - openLayout.openWidth) < 1.0, "T24: bar width matches openWidth")

        // Drag left 40pt (mid-drag) — zero full updates and zero chip re-applies!
        let updatesBefore = bar.fullUpdateCountForTesting
        let chipsBefore = bar.chipApplyCountForTesting
        let dragStartX: CGFloat = 330
        view.beginAiAreaDragForTesting(atX: dragStartX)
        view.dragAiAreaForTesting(toX: dragStartX - 40)
        view.layoutIfNeeded()

        let midLayout = view.cloudAiRowLayoutForTesting
        expect(abs(midLayout.width - (openLayout.openWidth + 40)) < 1.0,
               "T24: left edge follows finger 1:1 (actual=\(midLayout.width), expected=\(openLayout.openWidth + 40))")
        expect(abs(bar.scrollContentOffsetXForTesting) < 0.5, "T24: scroll stays 0 while widening")
        expect(abs(midLayout.extraCandidateTrailingPadding - openTrailing) < 0.5,
               "T24/R5: candidates trailing padding unchanged during widen")
        expect(bar.fullUpdateCountForTesting == updatesBefore, "T24/R8: drag does not run full bar update")
        expect(bar.chipApplyCountForTesting == chipsBefore, "T24/R8: drag does not re-apply chips")

        // Drag further left past widest -> enters scroll cleanly!
        let room = openLayout.widestWidth - openLayout.openWidth
        view.dragAiAreaForTesting(toX: dragStartX - room - 35)
        view.layoutIfNeeded()
        let scrolledLayout = view.cloudAiRowLayoutForTesting
        expect(abs(scrolledLayout.width - openLayout.widestWidth) < 1.0, "T24: caps at widest")
        expect(abs(bar.scrollContentOffsetXForTesting - 35) < 1.5,
               "T24: overflow beyond widest scrolls 1:1 (actual=\(bar.scrollContentOffsetXForTesting))")

        // Release with leftward fling -> glides to widest & fling advances scroll, then stops cleanly!
        let endRes = view.endAiAreaDragForTesting(velocityX: -900)
        view.layoutIfNeeded()
        expect(endRes?.targetWidened == true, "T24: release settles at widest")
        expect(bar.isScrollFlingActiveForTesting, "T24/R3: leftward fling activates scroll deceleration")
        let offsetBeforeFling = bar.scrollContentOffsetXForTesting
        for _ in 0..<120 {
            if !bar.isScrollFlingActiveForTesting { break }
            bar.stepScrollFlingForTesting(dt: 1.0 / 60.0)
        }
        expect(bar.scrollContentOffsetXForTesting > offsetBeforeFling + 5,
               "T24/R3: fling advanced scroll (\(offsetBeforeFling) -> \(bar.scrollContentOffsetXForTesting))")
        expect(!bar.isScrollFlingActiveForTesting, "T24/R8: fling display link stops when done")

        // Refresh with same answers keeps widest width!
        view.updateCloudPredictions(candidates: cloud, postCommit: false, loading: false, nowMs: 1500)
        view.layoutIfNeeded()
        expect(view.cloudAiRowLayoutForTesting.isWidened, "T24/R4: same-answers refresh keeps widest")

        // Tap chip 2 (visible inside the widened scrolled area) -> commits AI!
        selectedAi = nil
        expect(bar.tapChipForTesting(at: 2), "T24/R6: tap visible chip after fling scroll")
        expect(selectedAi == aiAnswers[2], "T24/R6: widened scrolled chip commits AI suggestion")

        // Also test tapping chip 0 directly inside the newly widened part (at scroll 0)!
        bar.setScrollOffsetForTesting(0)
        selectedAi = nil
        expect(bar.tapChipForTesting(at: 0), "T24/R6: tap chip 0 in widened part")
        expect(selectedAi == aiAnswers[0], "T24/R6: widened chip 0 commits AI suggestion")

        // Tap candidate 0 on the left of widened area -> passes through AI bar!
        let cand0Rect = view.firstInlineCandidateFrameForTesting
        expect(cand0Rect != nil, "T24/R6: first candidate rect exists")
        if let r = cand0Rect {
            let aiPanelLeft = bar.frame.minX + KeyTaoIOSCloudBar.softEdgeWidth
            expect(r.maxX <= aiPanelLeft + 1.0, "T24/R1: first candidate is never covered by widened panel (r.maxX=\(r.maxX), aiLeft=\(aiPanelLeft))")
            let candTapPt = CGPoint(x: r.midX, y: r.midY)
            expect(bar.hitTest(bar.convert(candTapPt, from: view), with: nil) == nil,
                   "T24/R6: first candidate tap passes through AI bar")
        }

        // Tap ✦ while widened in overlay -> shrinks straight to collapsed ✦, scroll resets to 0; next tap opens to open!
        expect(bar.accessibilityActivateHandleForTesting(), "T24/R4: tap sparkle while widened")
        view.layoutIfNeeded()
        expect(view.cloudAiRowLayoutForTesting.isCollapsed && bar.scrollContentOffsetXForTesting == 0,
               "T24/R4: overlay tap sparkle shrinks straight to collapsed and resets scroll")
        expect(bar.accessibilityActivateHandleForTesting(), "T24/R4: next tap opens to open")
        view.layoutIfNeeded()
        expect(!view.cloudAiRowLayoutForTesting.isCollapsed && !view.cloudAiRowLayoutForTesting.isWidened,
               "T24/R4: reopened at open (50%), not widest")

        // Drag right from widened at scroll 0 -> glides back to open!
        view.beginAiAreaDragForTesting(atX: 330)
        view.dragAiAreaForTesting(toX: 280)
        _ = view.endAiAreaDragForTesting(velocityX: 0)
        view.layoutIfNeeded()
        expect(view.cloudAiRowLayoutForTesting.isWidened, "T24: widened again")
        view.beginAiAreaDragForTesting(atX: 220)
        view.dragAiAreaForTesting(toX: 270)
        _ = view.endAiAreaDragForTesting(velocityX: 0)
        view.layoutIfNeeded()
        expect(!view.cloudAiRowLayoutForTesting.isWidened, "T24/R3: rightward swipe at scroll 0 returns to open")
    }

    // 2. Free room mode: widens into candidate 2 -> gets overlay panel look (showsSoftEdge == true),
    //    trailing padding stays 0, tap ✦ returns to open (showsSoftEdge == false).
    do {
        let view = makeKeyboardView(width: 430)
        let (st, cloud) = makeTypingAiState(native: ["时间", "事件"], ai: aiAnswers)
        view.update(state: st)
        view.updateCloudPredictions(candidates: cloud, postCommit: false, loading: false, nowMs: 1000)
        view.layoutIfNeeded()

        let openFree = view.cloudAiRowLayoutForTesting
        expect(openFree.placement == .freeRoom && !openFree.showsSoftEdge && openFree.extraCandidateTrailingPadding == 0,
               "T24/R5: freeRoom starts without soft edge")
        expect(openFree.widestWidth > openFree.openWidth + 10,
               "T24/R5: freeRoom can widen over candidate 2 (open=\(openFree.openWidth), widest=\(openFree.widestWidth))")

        view.beginAiAreaDragForTesting(atX: 360)
        view.dragAiAreaForTesting(toX: 310)
        view.layoutIfNeeded()
        let midFree = view.cloudAiRowLayoutForTesting
        expect(midFree.placement == .freeRoom && midFree.showsSoftEdge && midFree.extraCandidateTrailingPadding == 0,
               "T24/R5: widened freeRoom gets overlay panel look with 0 trailing padding")
        _ = view.endAiAreaDragForTesting(velocityX: 0)
        view.layoutIfNeeded()
        expect(view.cloudAiRowLayoutForTesting.isWidened && view.cloudAiRowLayoutForTesting.showsSoftEdge,
               "T24/R5: freeRoom settles at widest with panel look")

        expect(view.candidateAiBarForTesting.accessibilityActivateHandleForTesting(), "T24/R4: tap sparkle in widened freeRoom")
        view.layoutIfNeeded()
        let backFree = view.cloudAiRowLayoutForTesting
        expect(!backFree.isCollapsed && !backFree.isWidened && !backFree.showsSoftEdge,
               "T24/R4/R5: freeRoom tap sparkle returns to open without panel look")
    }

    // 3. Optional visual snapshot export: half / mid drag / widest in light & dark themes at 360pt and 430pt.
    if let shotsDir = ProcessInfo.processInfo.environment["KEYTAO_AI_SWIPE_GROW_SHOTS"], !shotsDir.isEmpty {
        try? FileManager.default.createDirectory(atPath: shotsDir, withIntermediateDirectories: true)
        let darkThemeUrl = URL(fileURLWithPath: lightThemePath)
            .deletingLastPathComponent()
            .appendingPathComponent("default-ios-dark.json")
        let darkTheme: KeyTaoImeTheme? = (try? Data(contentsOf: darkThemeUrl))
            .flatMap { try? JSONDecoder().decode(KeyTaoImeTheme.self, from: $0) }
        let themePairs: [(String, KeyTaoImeTheme)] = [("light", theme)] + (darkTheme.map { [("dark", $0)] } ?? [])

        for (themeName, activeTheme) in themePairs {
            for widthPt in [CGFloat(360), CGFloat(430)] {
                let view = makeKeyboardView(width: widthPt)
                view.update(theme: activeTheme)
                let (st, cloud) = makeTypingAiState(native: candidates, ai: aiAnswers)
                view.update(state: st)
                view.updateCloudPredictions(candidates: cloud, postCommit: false, loading: false, nowMs: 1000)
                view.layoutIfNeeded()

                func capture(_ label: String) {
                    view.layoutIfNeeded()
                    view.candidateAiBarForTesting.layoutIfNeeded()
                    let barH = min(view.bounds.height, 120)
                    let size = CGSize(width: widthPt, height: barH)
                    let fmt = UIGraphicsImageRendererFormat()
                    fmt.scale = 2.0
                    let img = UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
                        view.layer.render(in: ctx.cgContext)
                    }
                    if let png = img.pngData() {
                        let name = "ios-\(themeName)-\(Int(widthPt))-\(label).png"
                        try? png.write(to: URL(fileURLWithPath: (shotsDir as NSString).appendingPathComponent(name)))
                    }
                }

                // 1) half (open)
                capture("half")

                // 2) mid drag
                let openW = view.cloudAiRowLayoutForTesting.openWidth
                let widestW = view.cloudAiRowLayoutForTesting.widestWidth
                let midDelta = max(12, (widestW - openW) * 0.5)
                view.beginAiAreaDragForTesting(atX: widthPt - 40)
                view.dragAiAreaForTesting(toX: widthPt - 40 - midDelta)
                capture("mid")

                // 3) widest (after release)
                _ = view.endAiAreaDragForTesting(velocityX: 0)
                capture("widest")
            }
        }
    }
}

func test25_AiSwipeGrowReviewFindingsMF2MF3MF4AndSmall() {
    let candidates = ["时间", "事件", "世间", "实践", "十点", "瞬间", "山间", "市价"]
    let aiAnswers = ["时间还没定", "时间来得及", "时间改到下午", "时间太赶了", "时间再确认一下"]

    func makeTypingAiState(native: [String], ai: [String], preedit: String = "sj") -> (KeyTaoImeState, [KeyTaoCandidate]) {
        let st = makeTypingState(preedit: preedit, nativeTexts: native)
        let cloud = ai.enumerated().map {
            KeyTaoCandidate(text: $0.element, comment: nil, index: native.count + $0.offset)
        }
        return (st, cloud)
    }

    // 1. MF2: Touch during CADisplayLink scroll fling only brakes the fling; never commits the flying chip.
    do {
        let view = makeKeyboardView(width: 390)
        var selectedAi: String?
        view.onSelectCloudCandidate = { selectedAi = $0.text }
        let (st, cloud) = makeTypingAiState(native: candidates, ai: aiAnswers)
        view.update(state: st)
        view.updateCloudPredictions(candidates: cloud, postCommit: false, loading: false, nowMs: 1000)
        view.layoutIfNeeded()
        let bar = view.candidateAiBarForTesting

        // Start a leftward fling.
        view.beginAiAreaDragForTesting(atX: 340)
        view.dragAiAreaForTesting(toX: 200)
        _ = view.endAiAreaDragForTesting(velocityX: -1200)
        view.layoutIfNeeded()
        bar.stepScrollFlingForTesting(dt: 1.0 / 60.0)
        bar.stepScrollFlingForTesting(dt: 1.0 / 60.0)
        expect(bar.isScrollFlingActiveForTesting && bar.scrollContentOffsetXForTesting > 5,
               "MF2: fling active before braking tap")

        // Hit-test inside chips area while flinging -> brakes fling, does NOT return a chip button, does NOT commit.
        let chipPt = CGPoint(x: bar.bounds.width * 0.65, y: bar.bounds.midY)
        let hit = bar.hitTest(chipPt, with: nil)
        expect(hit === bar, "MF2: braking hitTest must be absorbed by bar, not returned to chip button")
        expect(!bar.isScrollFlingActiveForTesting, "MF2: braking hitTest must stop scroll fling")
        _ = bar.tapChipForTesting(at: 1)
        expect(selectedAi == nil, "MF2: braking touch must NOT commit flying chip, got \(String(describing: selectedAi))")

        // Next tap (after fling stopped) commits normally.
        expect(bar.tapChipForTesting(at: 1), "MF2: tap after fling stopped")
        expect(selectedAi == aiAnswers[1], "MF2: normal tap after braking commits expected chip")
    }

    // 2. MF3: CADisplayLink must not strongly retain KeyTaoIOSCloudBar and must stop on clearActiveTouches,
    //    didMoveToWindow(nil), and hide.
    do {
        let view = makeKeyboardView(width: 390)
        let (st, cloud) = makeTypingAiState(native: candidates, ai: aiAnswers)
        view.update(state: st)
        view.updateCloudPredictions(candidates: cloud, postCommit: false, loading: false, nowMs: 1000)
        view.layoutIfNeeded()
        let bar = view.candidateAiBarForTesting

        func startFling() {
            view.beginAiAreaDragForTesting(atX: 340)
            view.dragAiAreaForTesting(toX: 200)
            _ = view.endAiAreaDragForTesting(velocityX: -1200)
            view.layoutIfNeeded()
            expect(bar.isScrollFlingActiveForTesting, "MF3: fling started")
        }

        // (a) clearActiveTouches stops fling.
        startFling()
        view.clearActiveTouches()
        expect(!bar.isScrollFlingActiveForTesting, "MF3: clearActiveTouches must stop scroll fling")

        // (b) didMoveToWindow(nil) stops fling.
        startFling()
        bar.didMoveToWindow()
        expect(!bar.isScrollFlingActiveForTesting, "MF3: didMoveToWindow(nil) must stop scroll fling")

        // (c) hiding bar stops fling.
        startFling()
        bar.isHidden = true
        expect(!bar.isScrollFlingActiveForTesting, "MF3: hiding bar must stop scroll fling")
        bar.isHidden = false

        // (d) Weak lifetime: CADisplayLink must not retain KeyTaoIOSCloudBar strongly.
        weak var weakBar: KeyTaoIOSCloudBar?
        autoreleasepool {
            let tempView = makeKeyboardView(width: 390)
            tempView.update(state: st)
            tempView.updateCloudPredictions(candidates: cloud, postCommit: false, loading: false, nowMs: 1000)
            tempView.layoutIfNeeded()
            let tempBar = tempView.candidateAiBarForTesting
            weakBar = tempBar
            tempView.beginAiAreaDragForTesting(atX: 340)
            tempView.dragAiAreaForTesting(toX: 200)
            _ = tempView.endAiAreaDragForTesting(velocityX: -1200)
            tempView.layoutIfNeeded()
            expect(tempBar.isScrollFlingActiveForTesting, "MF3: tempBar fling active before release")
        }
        expect(weakBar == nil, "MF3: CADisplayLink must not strongly retain KeyTaoIOSCloudBar after owner deallocates")
    }

    // 3. MF4: Dragging ✦ handle back to open after scrolling resets UIScrollView.contentOffset.x to 0.
    do {
        let view = makeKeyboardView(width: 430)
        let (st, cloud) = makeTypingAiState(native: ["时间", "事件"], ai: aiAnswers)
        view.update(state: st)
        view.updateCloudPredictions(candidates: cloud, postCommit: false, loading: false, nowMs: 1000)
        view.layoutIfNeeded()
        let bar = view.candidateAiBarForTesting

        // Widen and scroll past 0.
        view.beginAiAreaDragForTesting(atX: 380)
        view.dragAiAreaForTesting(toX: 160)
        _ = view.endAiAreaDragForTesting(velocityX: 0)
        view.layoutIfNeeded()
        expect(view.cloudAiRowLayoutForTesting.isWidened && bar.scrollContentOffsetXForTesting > 20,
               "MF4: setup widened and scrolled (offset=\(bar.scrollContentOffsetXForTesting))")

        // Drag handle right back to open.
        view.beginAiHandleDragForTesting(atX: 120)
        view.dragAiHandleForTesting(toX: 140)
        view.endAiHandleDragForTesting(velocityX: 500)
        view.layoutIfNeeded()
        let after = view.cloudAiRowLayoutForTesting
        expect(!after.isWidened && !after.isCollapsed, "MF4: handle drag returns freeRoom to open")
        expect(abs(bar.scrollContentOffsetXForTesting) < 0.5,
               "MF4: handle drag back to open must reset scrollContentOffsetX to 0, got \(bar.scrollContentOffsetXForTesting)")
    }

    // 4. Small 1 & Small 3: Zero-layout pure scroll moves & trailingFadeLayer updates during/after fling.
    do {
        let view = makeKeyboardView(width: 390)
        let (st, cloud) = makeTypingAiState(native: candidates, ai: aiAnswers)
        view.update(state: st)
        view.updateCloudPredictions(candidates: cloud, postCommit: false, loading: false, nowMs: 1000)
        view.layoutIfNeeded()
        let bar = view.candidateAiBarForTesting

        // Widen to widest first.
        view.beginAiAreaDragForTesting(atX: 340)
        view.dragAiAreaForTesting(toX: 180)
        _ = view.endAiAreaDragForTesting(velocityX: 0)
        view.layoutIfNeeded()
        bar.setScrollOffsetForTesting(0)
        bar.layoutIfNeeded()
        expect(!bar.isTrailingFadeHiddenForTesting, "S3: trailing fade visible before scrolling to end")

        // Pure scroll moves at widest should do no candidate-bar layout allocations.
        view.beginAiAreaDragForTesting(atX: 300)
        view.dragAiAreaForTesting(toX: 290) // pass dragSlop into scroll
        kt_alloc_start()
        for i in 1...20 {
            view.dragAiAreaForTesting(toX: 290 - CGFloat(i) * 3)
        }
        kt_alloc_stop()
        let pureScrollAllocs = kt_alloc_count()
        _ = view.endAiAreaDragForTesting(velocityX: -2400)
        expect(pureScrollAllocs < 300,
               "S1: pure scroll moves at widest must avoid candidate layout allocations (got \(pureScrollAllocs) allocs over 20 moves)")

        // Step fling to the very end -> trailingFadeLayer must hide without needing an extra layoutSubviews pass.
        for _ in 0..<240 {
            if !bar.isScrollFlingActiveForTesting { break }
            bar.stepScrollFlingForTesting(dt: 1.0 / 60.0)
        }
        expect(!bar.isScrollFlingActiveForTesting, "S3: fling finished at end")
        expect(bar.isTrailingFadeHiddenForTesting, "S3: trailing fade must hide once fling reaches end of chips")
    }

    // 5. Small 7: 300ms grace window passes touches through hitTest, and unwidened freeRoom handle is non-interactive.
    do {
        let view = makeKeyboardView(width: 390)
        let (st, cloud) = makeTypingAiState(native: candidates, ai: aiAnswers)
        view.update(state: st)
        let liveNowMs = Int64((ProcessInfo.processInfo.systemUptime * 1000.0).rounded())
        view.updateCloudPredictions(candidates: cloud, postCommit: false, loading: false, nowMs: liveNowMs)
        view.layoutIfNeeded()
        let bar = view.candidateAiBarForTesting
        let chipPt = CGPoint(x: bar.bounds.width * 0.65, y: bar.bounds.midY)
        expect(bar.hitTest(chipPt, with: nil) == nil,
               "S7: overlay hitTest within 300ms grace window must pass through to candidates")

        let freeView = makeKeyboardView(width: 430)
        let (freeSt, freeCloud) = makeTypingAiState(native: ["时间", "事件"], ai: aiAnswers)
        freeView.update(state: freeSt)
        freeView.updateCloudPredictions(candidates: freeCloud, postCommit: false, loading: false, nowMs: 1000)
        freeView.layoutIfNeeded()
        expect(!freeView.candidateAiBarForTesting.accessibilityActivateHandleForTesting(),
               "S7: unwidened freeRoom handle must not be interactive/collapsible")
        expect(!freeView.cloudAiRowLayoutForTesting.isCollapsed,
               "S7: unwidened freeRoom must not collapse")
    }
}

let benchOnly = CommandLine.arguments.contains("--bench")
if benchOnly {
    runPerfBenchmark()
} else {
    test1_FingerLockThroughKeyboardView()
    test2_NextPageButtonNotBuriedUnderAi()
    test3_LanguageSwitchWorksInWordCard()
    test4_WordCardSingleOwnerAndCollisions()
    test5_PostCommitPriority()
    test7_CandidateMenuEditVsInsert()
    test8_ClipboardAndAiRules()
    test9_WordCardSaveAndTransientNoticesProof1()
    test10_InlineCandidateMetricsCacheProof2()
    test11_GateRecoveryAndAsyncQuickAdd()
    test12_Small1To5Regressions()
    test13_WordCardFinishesEmbeddedHostText()
    test14_InputHabitsFullFlowAndMemory()
    test15_WordCardCodeSuggestWiring()
    test16_ChipTapKeepsNextListAndAi()
    test17_AiIconMovesWhileAiWorksWithoutList()
    test18_WaitingSparkleHiddenFromVoiceOver()
    test19_ChipTapWhileGlidingDoesNotLockNextList()
    test20_AiIconStopsAndLateAnswerShowsAcrossAllPanels()
    test21_ToolbarSparkleRedrawsOnlyButtonAndChipTapSkipsExtraInvalidation()
    test22_WaitingSparkleNoPreeditShrinkOrScrollJump()
    test23_DismissedGlidingListStaysAwayAfterPanel()
    test24_AiAreaSwipeGrowAndScreenshots()
    test25_AiSwipeGrowReviewFindingsMF2MF3MF4AndSmall()
    testStartupOrderAndPasswordToggle()
    testDigitNeverCommitsUnlabeledAi()
    runPerfBenchmark()
    if failures == 0 {
        print("AiRowIntegrationTests passed")
    } else {
        fputs("AiRowIntegrationTests failed with \(failures) failure(s)\n", stderr)
        exit(1)
    }
}
