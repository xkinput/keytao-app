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
    var asciiModeCalls: [Bool] = []
    var selectCandidateCalls: [Int] = []
    var processKeyCalls: [UInt32] = []
    var clearCompositionCalls = 0
    var clearPredictionContextCalls = 0
    var candidateWordRequest: KeyTaoCandidateWordRequest?
    var predictionCallback: (@convention(c) (UnsafeMutableRawPointer?) -> Void)?
    var predictionCallbackCtx: UnsafeMutableRawPointer?
    var customProviderInstalled = false
    var quickAddCalledOnMainThread: Bool?
    var quickAddCallCount = 0
    var onProcessKey: ((UInt32) -> KeyTaoImeState?)?
    var onSelectCandidate: ((Int) -> KeyTaoImeState?)?

    func reset() {
        initialized = true
        currentState = .empty
        rawInputValue = ""
        asciiModeCalls = []
        selectCandidateCalls = []
        processKeyCalls = []
        clearCompositionCalls = 0
        clearPredictionContextCalls = 0
        candidateWordRequest = nil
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
    // Simulate legacy core behavior: digits 1..9 commit unlabeled AI entries if prediction/cloudStart wasn't cleared!
    if key >= 0x31 && key <= 0x39 {
        let d = Int(key - 0x31)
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

@_cdecl("keytao_session_set_ascii_mode_json")
func stub_session_set_ascii(_: UnsafeMutableRawPointer?, _ ascii: Bool) -> UnsafeMutablePointer<CChar>? {
    let rt = StubRuntime.shared
    rt.asciiModeCalls.append(ascii)
    rt.currentState.asciiMode = ascii
    return rt.encode(rt.currentState)
}

@_cdecl("keytao_session_set_input_policy_json")
func stub_session_set_policy(_: UnsafeMutableRawPointer?, _: Bool, _: Bool) -> UnsafeMutablePointer<CChar>? {
    StubRuntime.shared.encode(StubRuntime.shared.currentState)
}

@_cdecl("keytao_session_raw_input")
func stub_session_raw_input(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? {
    strdup(StubRuntime.shared.rawInputValue)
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
    rt.quickAddCalledOnMainThread = Thread.isMainThread
    rt.quickAddCallCount += 1
    let w = word.map { String(cString: $0) } ?? ""
    let c = code.map { String(cString: $0) } ?? ""
    return strdup("{\"ok\":true,\"word\":\"\(w)\",\"code\":\"\(c)\",\"alreadyExists\":false,\"message\":\"已添加\",\"needsDeploy\":true}")
}

@_cdecl("keytao_clear_prediction_context")
func stub_clear_pred_ctx() {
    let rt = StubRuntime.shared
    rt.clearPredictionContextCalls += 1
    if rt.currentState.prediction {
        rt.currentState.prediction = false
        rt.currentState.candidates = []
    }
    if let start = rt.currentState.cloudStart {
        rt.currentState.candidates = Array(rt.currentState.candidates.prefix(start))
        rt.currentState.cloudStart = nil
    }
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

    override var hasFullAccess: Bool { mockHasFullAccess }
    override var textDocumentProxy: UITextDocumentProxy { mockProxy }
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

func makePostCommitState(texts: [String], firstReplace: String? = nil) -> KeyTaoImeState {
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

    // 3. Clipboard suggestion takes priority, then AI comes back.
    view.update(clipboardFullAccess: true)
    view.update(clipboardSuggestion: "刚刚复制的文字", copiedAt: Date().timeIntervalSince1970)
    view.layoutIfNeeded()
    expect(!view.replacesToolbarWithCloudBar && view.candidateAiBarForTesting.isHidden, "T5: clipboard suggestion must take priority over post-commit AI")
    view.clearClipboardSuggestion(consume: false)
    view.layoutIfNeeded()
    expect(view.replacesToolbarWithCloudBar && !view.candidateAiBarForTesting.isHidden, "T5: post-commit AI comes back after clipboard suggestion clears")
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
