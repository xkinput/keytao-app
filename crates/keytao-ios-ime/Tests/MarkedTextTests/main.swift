import Foundation

// Drives the controller's real host-text, host-callback, composing-edit,
// voice-proxy, and backspace-gesture paths against fake hosts. Typing never
// calls setMarkedText; only committed words reach the host field via insertText.
struct HostModel {
    var name: String
    /// One batch per turn: inserts apply at endTurn().
    var batchesTurn = false
    /// Simulates a host that auto-capitalizes the first letter of a committed word.
    var autoCapitalizesFirstWord = false
    /// Simulates iOS Smart Dashes turning "--" into "—".
    var smartDashes = false
    /// Simulates hosts returning "" or nil for documentContextBeforeInput / AfterInput.
    var beforeContextOverride: String?? = nil
    var afterContextOverride: String?? = nil
}

let hostModels = [
    HostModel(name: "uikit"),
    HostModel(name: "batched-turn", batchesTurn: true),
    HostModel(name: "auto-capitalize", autoCapitalizesFirstWord: true),
    HostModel(name: "smart-dash", smartDashes: true),
    HostModel(name: "empty-context", beforeContextOverride: .some(""), afterContextOverride: .some("")),
    HostModel(name: "nil-context", beforeContextOverride: .some(nil), afterContextOverride: .some(nil)),
]

final class FakeTextDocumentProxy {
    let model: HostModel
    private(set) var text = ""
    private(set) var selection = NSRange(location: 0, length: 0)
    private(set) var markedRange: NSRange? = nil
    private(set) var setMarkedTextCalls = 0
    private(set) var unmarkTextCalls = 0
    private(set) var insertTextCalls = 0
    private(set) var lastMarkedText: String?
    private var batchUnmark = false
    private enum BatchOp { case insert(String), deleteBackward, adjustPosition(Int) }
    private var batchOps: [BatchOp] = []
    private var batchMark: (String, NSRange)?

    init(model: HostModel) { self.model = model }

    var documentContextBeforeInput: String? {
        if let override = model.beforeContextOverride { return override }
        guard selection.location > 0 else { return "" }
        return (text as NSString).substring(to: selection.location)
    }

    var documentContextAfterInput: String? {
        if let override = model.afterContextOverride { return override }
        let end = NSMaxRange(selection)
        let total = (text as NSString).length
        guard end < total else { return "" }
        return (text as NSString).substring(from: end)
    }

    var selectedText: String? {
        guard selection.length > 0 else { return nil }
        return (text as NSString).substring(with: selection)
    }

    func setContent(_ content: String, selection range: NSRange) {
        text = content
        selection = range
        markedRange = nil
    }

    func moveCaret(to utf16Offset: Int) {
        let clamped = max(0, min((text as NSString).length, utf16Offset))
        selection = NSRange(location: clamped, length: 0)
    }

    func adjustTextPosition(byCharacterOffset offset: Int) {
        if model.batchesTurn {
            batchOps.append(.adjustPosition(offset))
            return
        }
        moveCaret(to: selection.location + offset)
    }

    func setMarkedText(_ markedText: String, selectedRange: NSRange) {
        setMarkedTextCalls += 1
        lastMarkedText = markedText
        if model.batchesTurn {
            batchMark = (markedText, selectedRange)
            return
        }
        applyMark(markedText, selectedRange)
    }

    func unmarkText() {
        unmarkTextCalls += 1
        lastMarkedText = nil
        if model.batchesTurn {
            batchUnmark = true
            return
        }
        markedRange = nil
    }

    private func applyMark(_ markedText: String, _ selectedRange: NSRange) {
        let target = markedRange ?? selection
        replace(target, with: markedText)
        let utf16Len = markedText.utf16.count
        if utf16Len == 0 {
            markedRange = nil
            selection = NSRange(location: target.location, length: 0)
        } else {
            markedRange = NSRange(location: target.location, length: utf16Len)
            let loc = max(0, min(utf16Len, selectedRange.location))
            let len = max(0, min(utf16Len - loc, selectedRange.length))
            selection = NSRange(location: target.location + loc, length: len)
        }
    }

    func insertText(_ inserted: String) {
        insertTextCalls += 1
        if model.batchesTurn {
            batchOps.append(.insert(inserted))
            return
        }
        applyInsert(inserted)
    }

    func deleteBackward() {
        if model.batchesTurn {
            batchOps.append(.deleteBackward)
            return
        }
        applyDeleteBackward()
    }

    private func applyDeleteBackward() {
        if selection.length > 0 {
            replace(selection, with: "")
            selection = NSRange(location: selection.location, length: 0)
            return
        }
        guard selection.location > 0 else { return }
        let target = (text as NSString).rangeOfComposedCharacterSequence(at: selection.location - 1)
        replace(target, with: "")
        selection = NSRange(location: target.location, length: 0)
    }

    func endTurn() {
        if model.batchesTurn {
            if batchUnmark { markedRange = nil }
            for op in batchOps {
                switch op {
                case .insert(let inserted): applyInsert(inserted)
                case .deleteBackward: applyDeleteBackward()
                case .adjustPosition(let offset): moveCaret(to: selection.location + offset)
                }
            }
            if let (markedText, range) = batchMark { applyMark(markedText, range) }
            batchUnmark = false
            batchOps = []
            batchMark = nil
        }
    }

    private func applyInsert(_ rawInserted: String) {
        var inserted = rawInserted
        if model.autoCapitalizesFirstWord, selection.location == 0,
           let first = inserted.first, first.isASCII, first.isLowercase {
            inserted = first.uppercased() + inserted.dropFirst()
        }
        if model.smartDashes, inserted == "-", selection.length == 0, selection.location > 0 {
            let prevRange = NSRange(location: selection.location - 1, length: 1)
            if (text as NSString).substring(with: prevRange) == "-" {
                replace(prevRange, with: "—")
                selection = NSRange(location: prevRange.location + 1, length: 0)
                return
            }
        }
        replace(selection, with: inserted)
        markedRange = nil
        selection = NSRange(location: selection.location + inserted.utf16.count, length: 0)
    }

    private func replace(_ range: NSRange, with replacement: String) {
        text = (text as NSString).replacingCharacters(in: range, with: replacement)
    }

    /// "你好|": {} marks a selection, [] marks marked text, | marks the caret.
    var rendered: String {
        let ns = text as NSString
        var out = ""
        var index = 0
        while index <= ns.length {
            if let m = markedRange, m.length > 0, NSMaxRange(m) == index { out += "]" }
            if selection.length > 0, NSMaxRange(selection) == index { out += "}" }
            if selection.length == 0, selection.location == index { out += "|" }
            if selection.length > 0, selection.location == index { out += "{" }
            if let m = markedRange, m.length > 0, m.location == index { out += "[" }
            if index < ns.length {
                let r = ns.rangeOfComposedCharacterSequence(at: index)
                out += ns.substring(with: r)
                index = NSMaxRange(r)
            } else {
                break
            }
        }
        return out
    }
}

extension String {
    var takeIfNotEmpty: String? { isEmpty ? nil : self }
}

// Stubs for what controller methods touch besides the host text.
enum KeyTaoLog { static func now() -> TimeInterval { 0 } }
func keytao_log_keystroke(_ ms: Double) {}
struct HistogramStub { mutating func record(_ ms: Double) {} }
final class KeyboardViewStub {
    var isEmojiSearching = false
    var isPastingClipboardSuggestion = false
    var releaseChordTouchesCount = 0
    var resetNavigationCount = 0
    var lastBackspacePreview = ""
    func appendEmojiSearchText(_ text: String) -> Bool { false }
    func applyEmojiSearchReplacement(deleteBefore: Int, replaceOriginal: String?, committed: String) -> Bool { false }
    func deleteEmojiSearchText() -> Bool { false }
    func update(state: KeyTaoImeState) {}
    func updateInputModeSwitchKey(visible: Bool) {}
    func showSwitchHint(_ message: String) {}
    func showBackspaceDeletionPreview(_ text: String) { lastBackspacePreview = text }
    func clearClipboardSuggestion(consume: Bool = true) {}
    func releaseChordTouches() { releaseChordTouchesCount += 1 }
    func resetNavigation(forcedLayer: String?) { resetNavigationCount += 1 }
    func didCommitDirectInput() {}
    func setVoiceAnimationVisible(_ visible: Bool) {}
}
typealias KeyTaoIOSKeyboardView = KeyboardViewStub
struct AiPanelStub { func editorChanged() {} }
enum EditUndoKind { case insert, deleteBackward, deleteForward }
struct EditUndoEntry: Equatable { let kind: EditUndoKind; let text: String }
enum KeyTaoVoiceLeaveEvent { case hostWillResignActive, hostDidEnterBackground }
struct HostTraitsStub {
    var isSensitive = false
    var allowsVoiceInput = true
    var allowsEmbeddedComposition = true
    var forcedLayer: String? = nil
    init() {}
    init(proxy: FakeTextDocumentProxy) {}
}
struct BaseConfigStub {
    var embeddedComposition = false
}
typealias KeyTaoHostTraits = HostTraitsStub
struct VoiceManagerStub {
    var fieldChangedCount = 0
    mutating func handleFieldChanged(to document: UUID?, fieldAllowsVoice: Bool, proxy: Int) {
        fieldChangedCount += 1
    }
}
struct DoubleSpaceTrackerStub {
    var resetCount = 0
    mutating func reset() { resetCount += 1 }
}
struct ClipboardAccessPolicyStub { var canShowHistory = true }
struct EngineCapabilitiesStub {
    var candidateSelection = true
    var globalCandidateSelection = true
}
final class UIPasteboard {
    static let general = UIPasteboard()
    var string: String?
}

final class FakeEngine {
    var nativeReady = true
    var pendingState = KeyTaoImeState.empty
    var resetCount = 0
    var clearCompositionCount = 0
    var forgottenTexts: [String] = []
    var processedKeys: [UInt32] = []

    func state() -> KeyTaoImeState { pendingState }

    func reset() -> KeyTaoImeState {
        resetCount += 1
        pendingState = .empty
        return .empty
    }

    func clearComposition() -> KeyTaoImeState {
        clearCompositionCount += 1
        var out = pendingState
        out.prediction = false
        out.predictionSource = nil
        out.candidates = []
        out.preedit = ""
        pendingState = out
        return out
    }

    func forgetHabitSuggestion(_ text: String) -> KeyTaoImeState? {
        forgottenTexts.append(text)
        var out = pendingState
        out.candidates.removeAll { $0.text == text }
        if out.candidates.isEmpty {
            out.prediction = false
            out.predictionSource = nil
        }
        pendingState = out
        return out
    }

    func processKey(_ key: UInt32) -> KeyTaoImeState {
        processedKeys.append(key)
        if key == rimeKeyBackspace, !pendingState.preedit.isEmpty {
            pendingState.preedit.removeLast()
            pendingState.cursor = pendingState.preedit.unicodeScalars.count
            if pendingState.preedit.isEmpty { pendingState.candidates = [] }
            pendingState.accepted = true
            return pendingState
        }
        var next = pendingState
        next.accepted = true
        return next
    }

    func selectCandidate(_ index: Int) -> KeyTaoImeState {
        let word = index < pendingState.candidates.count ? pendingState.candidates[index].text : pendingState.preedit
        var out = KeyTaoImeState.empty
        out.committed = word
        out.accepted = true
        pendingState = .empty
        return out
    }

    func selectCandidateGlobal(_ index: Int) -> KeyTaoImeState { selectCandidate(index) }

    func commitComposition() -> KeyTaoImeState {
        let word = pendingState.preedit
        var out = KeyTaoImeState.empty
        out.committed = word
        out.accepted = true
        pendingState = .empty
        return out
    }

    func processEnter() -> KeyTaoImeState { commitComposition() }
}

final class MarkedTextHarness {
    let textDocumentProxy: FakeTextDocumentProxy
    var document: UUID? = UUID()
    var inputDocumentIdentifier: UUID?
    var pendingKeystrokeStarted: TimeInterval?
    var runtimeMetricsEnabled = false
    var applyHistogram = HistogramStub()
    var inputContextGeneration: UInt64 = 0
    var resettingInputContext = false
    var runtimeStarting = false
    var queuedCommands: [String] = []
    var currentState = KeyTaoImeState.empty
    var keyboardView: KeyboardViewStub? = KeyboardViewStub()
    var aiPanel: AiPanelStub? = AiPanelStub()
    var wordCardModel = KeyTaoWordCardModel()
    func closeWordCard(clearComposition: Bool = true) {
        _ = clearComposition
        wordCardModel.close()
    }
    func appendWordCardText(_ text: String) {
        wordCardModel.insertText(text)
    }
    func backspaceWordCard() {
        _ = wordCardModel.backspace()
    }
    var voiceManager: VoiceManagerStub? = VoiceManagerStub()
    var voiceProxyAdapter = 0
    var hostTraits = KeyTaoHostTraits()
    var engine = FakeEngine()
    var engineCapabilities = EngineCapabilitiesStub()
    var clipboardAccessPolicy = ClipboardAccessPolicyStub()
    var hasFullAccess = true
    var clipboardText: String? = nil
    var needsInputModeSwitchKey = false
    var backspaceGestureComposing = false
    var backspaceGestureRestoreStart = 0
    var backspaceSelectionSession: Int? = nil
    var backspaceSelectionActive: Bool {
        get { backspaceSelectionSession != nil }
        set { backspaceSelectionSession = newValue ? 1 : nil }
    }
    var baseKeyboardConfig: BaseConfigStub? = BaseConfigStub(embeddedComposition: false)
    var isVoiceDictationActive = false
    var editUndoStack: [EditUndoEntry] = []
    var editRedoStack: [EditUndoEntry] = []
    var backspaceRestoreStack: [String] = []
    var doubleSpacePeriodTracker = DoubleSpaceTrackerStub()
    var lastCommittedText: String?
    var markedTextOwnership = KeyTaoMarkedTextOwnership()
    var hostMarkedTextDeferred = false
    var hostInsertGeneration: UInt64 = 0
    var pendingHostInsert: (text: String, document: UUID)? = nil
    var hostClearPending = false
    var hostInsertSettling = false
    var pendingHostActions: [() -> Void] = []
    var replayingPendingHostAction = false
    var hostTextMutationDepth = 0
    var invalidateCloudCount = 0
    var discardPredictionAfterDeleteCount = 0
    var cancelBackspaceSelectionCount = 0
    var deleteSegmentCount = 0
    var lastMessage: String?

    init(model: HostModel, document: UUID? = UUID()) {
        self.document = document
        textDocumentProxy = FakeTextDocumentProxy(model: model)
        inputDocumentIdentifier = document
    }

    func updateCloudBar(isAsyncPredictionUpdate: Bool = false) {}
    func recordEditForUndo(_ kind: EditUndoKind, text: String) {
        editUndoStack.append(EditUndoEntry(kind: kind, text: text))
        editRedoStack.removeAll()
    }
    func invalidateCloudPredictionContext() { invalidateCloudCount += 1 }
    func discardPredictionAfterHostDelete() {
        guard !resettingInputContext, !currentState.hasComposition else { return }
        discardPredictionAfterDeleteCount += 1
    }
    func invalidatePredictionBeforeHostEdit() {
        guard !resettingInputContext, !currentState.hasComposition else { return }
        invalidateCloudPredictionContext()
    }
    var handwritingReplaceableText: String? = nil
    var handwritingReplaceContext: KeyTaoHandwritingReplaceContext? = nil
    var invalidateHandwritingReplaceCount = 0
    var resetHandwritingCount = 0
    func syncWordCardSuggestTrigger() {}
    func currentDocumentIdentifier() -> UUID? { document }
    func isOwnExtensionHost(_ notification: Notification) -> Bool { true }
    func performVoiceLeave(event: KeyTaoVoiceLeaveEvent, flushLog: Bool) {}
    func handleHandwritingHostLeave(event: KeyTaoVoiceLeaveEvent) {}
    func handleMemoryReminderHostLeave() {}
    func invalidateHandwritingReplace() {
        handwritingReplaceableText = nil
        handwritingReplaceContext = nil
        invalidateHandwritingReplaceCount += 1
    }
    func resetHandwritingForContextChange() {
        handwritingReplaceableText = nil
        handwritingReplaceContext = nil
        resetHandwritingCount += 1
    }
    func handwritingOverlaidState(from state: KeyTaoImeState) -> KeyTaoImeState { state }
    func closeAiPanel() {}
    func releaseMemoryIfNeeded() {}
    var resetClipboardStateCount = 0
    var refreshClipboardSuggestionBarCount = 0
    func resetClipboardState() { resetClipboardStateCount += 1 }
    func reloadIfNeeded() {}
    func applyHostTraits() {}
    func updateThemeForCurrentAppearance() {}
    func showMessage(_ msg: String) { lastMessage = msg }
    func showNotice(_ msg: String, duration: TimeInterval = 2.5) { lastMessage = msg }
    func currentClipboardText() -> String? { clipboardText }
    func checkClipboardChangeCount(automatic: Bool = false) {}
    func refreshClipboardSuggestionBar(now: TimeInterval = 0) { refreshClipboardSuggestionBarCount += 1 }
    func cancelBackspaceSelection() {
        if backspaceSelectionActive {
            backspaceSelectionActive = false
            cancelBackspaceSelectionCount += 1
        }
    }
    func updateBackspaceSelection(count: Int) { backspaceSelectionActive = true }
    func commitBackspaceSelection() { backspaceSelectionActive = false }
    func deleteTrailingSegmentBeforeCursorForRestore() { deleteSegmentCount += 1 }
    func restoreOneBackspaceText() -> Bool {
        guard let text = backspaceRestoreStack.popLast() else { return false }
        clearHostMarkedText()
        withHostTextMutation { textDocumentProxy.insertText(text) }
        return true
    }
    func deleteAllBeforeCursorForRestore() {}
    func restoreAllBackspaceText() {}
    func moveToLineBoundary(start: Bool) {}
    func moveCursor(lineOffset: Int) {}
    func forwardDelete() {}
    func copySelection(cut: Bool) {}

    func drainMainQueue() {
        _ = CFRunLoopRunInMode(.defaultMode, 0, true)
    }

    func applyOnly(_ committed: String, _ preedit: String, candidate: String = "候选") {
        var state = KeyTaoImeState.empty
        state.committed = committed
        state.preedit = preedit
        state.cursor = preedit.unicodeScalars.count
        state.selStart = 0
        state.selEnd = preedit.unicodeScalars.count
        state.accepted = true
        if !preedit.isEmpty { state.candidates = [KeyTaoCandidate(text: candidate, comment: nil)] }
        engine.pendingState = state.withoutTransientCommit()
        apply(state)
    }

    func endTurn() {
        for _ in 0..<64 {
            textDocumentProxy.endTurn()
            drainMainQueue()
            if !hostMarkedTextDeferred && !hasPendingHostCommit && pendingHostActions.isEmpty && hostTextMutationDepth == 0 {
                break
            }
        }
        textDocumentProxy.endTurn()
    }

    func key(committed: String = "", preedit: String, candidate: String = "候选") {
        applyOnly(committed, preedit, candidate: candidate)
        endTurn()
    }

    func type(_ code: String, candidate: String = "你好") {
        for end in code.indices { key(preedit: String(code[...end]), candidate: candidate) }
    }

    func deliverHostTextChange() {
        textWillChange(nil)
        textDidChange(nil)
    }

    func deliverHostSelectionChange() {
        selectionWillChange(nil)
        selectionDidChange(nil)
    }
}

var failures: [String] = []
var assertions = 0

func expect<T: Equatable>(_ scope: String, _ scenario: String, _ actual: T, _ expected: T) {
    assertions += 1
    if actual != expected {
        failures.append("\(scope): \(scenario): got \(actual) want \(expected)")
    }
}

for model in hostModels {
    let scope = model.name

    // 1. Typing never calls setMarkedText; only committed words enter the text field.
    let topCommit = MarkedTextHarness(model: model)
    topCommit.type("nkhz")
    expect(scope, "nkhz stays out of host field", topCommit.textDocumentProxy.rendered, "|")
    expect(scope, "nkhz never marks host field", topCommit.textDocumentProxy.setMarkedTextCalls, 0)
    expect(scope, "nkhz stays in candidate bar state", topCommit.currentState.preedit, "nkhz")

    // 2. 顶功: commits "你好" and opens "w"; double late host callbacks keep "w" and candidates.
    topCommit.key(committed: "你好", preedit: "w", candidate: "我")
    expect(scope, "顶功 inserts only committed word", topCommit.textDocumentProxy.rendered, "你好|")
    expect(scope, "顶功 keeps new code in state", topCommit.currentState.preedit, "w")
    expect(scope, "顶功 never calls setMarkedText", topCommit.textDocumentProxy.setMarkedTextCalls, 0)
    topCommit.deliverHostSelectionChange()
    topCommit.deliverHostTextChange()
    // Double callbacks (Review Finding #2): second selection + second text callbacks still keep "w".
    topCommit.deliverHostSelectionChange()
    topCommit.deliverHostTextChange()
    expect(scope, "double late callbacks preserve open code", topCommit.currentState.preedit, "w")
    expect(scope, "double late callbacks preserve candidates", topCommit.currentState.candidates.map(\.text), ["我"])
    expect(scope, "double late callbacks never call engine.reset", topCommit.engine.resetCount, 0)

    // 3. Real tap elsewhere while a code is open: keeps code/candidates/queued/chords,
    // clears caret-bound caches, and chosen word goes where the caret moved.
    topCommit.queuedCommands = ["queued-key"]
    topCommit.editUndoStack = [EditUndoEntry(kind: .insert, text: "你好")]
    topCommit.editRedoStack = [EditUndoEntry(kind: .insert, text: "旧")]
    topCommit.backspaceRestoreStack = ["好"]
    topCommit.lastCommittedText = "你好"
    topCommit.backspaceSelectionActive = true
    let prevCloudCount = topCommit.invalidateCloudCount
    let prevDoubleSpaceCount = topCommit.doubleSpacePeriodTracker.resetCount
    topCommit.textDocumentProxy.moveCaret(to: 1)
    topCommit.deliverHostSelectionChange()
    expect(scope, "real tap while composing keeps open code", topCommit.currentState.preedit, "w")
    expect(scope, "real tap while composing keeps candidates", topCommit.currentState.candidates.map(\.text), ["我"])
    expect(scope, "real tap while composing keeps queued keys", topCommit.queuedCommands, ["queued-key"])
    expect(scope, "real tap while composing keeps held chords", topCommit.keyboardView?.releaseChordTouchesCount, 0)
    expect(scope, "real tap clears undo stack", topCommit.editUndoStack.isEmpty, true)
    expect(scope, "real tap clears redo stack", topCommit.editRedoStack.isEmpty, true)
    expect(scope, "real tap clears backspace restore stack", topCommit.backspaceRestoreStack.isEmpty, true)
    expect(scope, "real tap keeps the text to repeat", topCommit.lastCommittedText, "你好")
    expect(scope, "real tap resets double-space tracker", topCommit.doubleSpacePeriodTracker.resetCount > prevDoubleSpaceCount, true)
    expect(scope, "real tap clears cloud prediction context", topCommit.invalidateCloudCount > prevCloudCount, true)
    expect(scope, "real tap cancels open backspace selection", topCommit.backspaceSelectionActive, false)
    topCommit.key(committed: "我", preedit: "")
    expect(scope, "choosing word after real tap inserts at new caret", topCommit.textDocumentProxy.rendered, "你我|好")

    // 4. Two quick commits before echoes arrive: distinct words AND repeated words ("哈" + "哈").
    let fast = MarkedTextHarness(model: model)
    fast.type("nkhz")
    fast.applyOnly("你好", "w", candidate: "我")
    fast.applyOnly("我们", "a", candidate: "啊")
    fast.endTurn()
    fast.deliverHostTextChange()
    fast.deliverHostSelectionChange()
    expect(scope, "two quick distinct commits insert cleanly", fast.textDocumentProxy.rendered, "你好我们|")
    expect(scope, "two quick distinct commits keep latest code", fast.currentState.preedit, "a")

    let repeated = MarkedTextHarness(model: model)
    repeated.applyOnly("哈", "a", candidate: "啊")
    repeated.applyOnly("哈", "b", candidate: "不")
    repeated.endTurn()
    repeated.deliverHostTextChange()
    repeated.deliverHostTextChange()
    repeated.deliverHostSelectionChange()
    expect(scope, "two quick repeated commits insert cleanly", repeated.textDocumentProxy.rendered, "哈哈|")
    expect(scope, "two quick repeated commits keep latest code", repeated.currentState.preedit, "b")
    expect(scope, "two quick repeated commits never call setMarkedText", repeated.textDocumentProxy.setMarkedTextCalls, 0)

    // 5. Selected text stays untouched while typing a code, replaced only when a word is chosen.
    let selectionHost = MarkedTextHarness(model: model)
    selectionHost.textDocumentProxy.setContent("今天世界明天", selection: NSRange(location: 2, length: 2))
    selectionHost.type("nkhz")
    expect(scope, "typing code keeps selected text intact", selectionHost.textDocumentProxy.rendered, "今天{世界}明天")
    expect(scope, "typing code over selection makes zero inserts", selectionHost.textDocumentProxy.insertTextCalls, 0)
    expect(scope, "typing code over selection makes zero marks", selectionHost.textDocumentProxy.setMarkedTextCalls, 0)
    selectionHost.key(committed: "你好", preedit: "")
    expect(scope, "choosing a word replaces the selection", selectionHost.textDocumentProxy.rendered, "今天你好|明天")

    // 6. Field switch drops the half-typed code, queued keys and held chords, leaving nothing in host.
    let switchHost = MarkedTextHarness(model: model)
    switchHost.type("nkhz")
    switchHost.queuedCommands = ["stale"]
    switchHost.document = UUID()
    switchHost.deliverHostSelectionChange()
    expect(scope, "field switch drops open code", switchHost.currentState.preedit, "")
    expect(scope, "field switch drops queued keys", switchHost.queuedCommands.isEmpty, true)
    expect(scope, "field switch releases held chords", switchHost.keyboardView?.releaseChordTouchesCount, 1)
    expect(scope, "field switch leaves no letters in host", switchHost.textDocumentProxy.rendered, "|")

    // 7. Voice text followed by a key: late echo after main-queue turn still keeps the new code.
    let voiceHost = MarkedTextHarness(model: model)
    voiceHost.voiceInsertText("今天天气很好")
    voiceHost.editUndoStack = [EditUndoEntry(kind: .insert, text: "今天天气很好")]
    // Same-turn echo while hostTextMutationDepth > 0 is ignored (withHostTextMutation restored to 01041ccf).
    voiceHost.deliverHostTextChange()
    expect(scope, "same-turn voice echo keeps undo stack", voiceHost.editUndoStack, [EditUndoEntry(kind: .insert, text: "今天天气很好")])
    voiceHost.key(preedit: "w", candidate: "我")
    // Late XPC echo after main-queue turn (hostTextMutationDepth == 0) still keeps "w".
    expect(scope, "hostTextMutationDepth returns to 0 after turn", voiceHost.hostTextMutationDepth, 0)
    voiceHost.deliverHostTextChange()
    voiceHost.deliverHostSelectionChange()
    expect(scope, "late voice echo keeps newly typed code", voiceHost.currentState.preedit, "w")
    expect(scope, "late voice echo keeps candidates", voiceHost.currentState.candidates.map(\.text), ["我"])
}

// Smart dash (Review Finding #5): host rewrites "--" to "—" during 顶功; open code survives.
do {
    let model = HostModel(name: "smart-dash-seq", smartDashes: true)
    let dash = MarkedTextHarness(model: model)
    dash.textDocumentProxy.setContent("hello-", selection: NSRange(location: 6, length: 0))
    dash.key(committed: "-", preedit: "w", candidate: "我")
    dash.deliverHostTextChange()
    dash.deliverHostSelectionChange()
    expect("smart-dash", "host converts -- to em-dash", dash.textDocumentProxy.rendered, "hello—|")
    expect("smart-dash", "smart dash echo keeps open code", dash.currentState.preedit, "w")
}

// Voice marked text cleared by key tap -> late echo keeps the newly opened code.
do {
    let voiceCancel = MarkedTextHarness(model: HostModel(name: "voice-cancel"))
    voiceCancel.voiceSetMarkedText("语音预览", selectedRange: NSRange(location: 4, length: 0))
    voiceCancel.voiceSetMarkedText("", selectedRange: NSRange(location: 0, length: 0))
    voiceCancel.voiceUnmarkText()
    voiceCancel.key(preedit: "q", candidate: "去")
    voiceCancel.deliverHostTextChange()
    voiceCancel.deliverHostSelectionChange()
    expect("voice-cancel", "late echo from clearing voice marked text keeps q", voiceCancel.currentState.preedit, "q")
}

// Embedded mode ON: field shows marked text AND candidate bar state keeps preedit at top-left.
for model in hostModels {
    let scope = "embedded-\(model.name)"

    // 1. Typing shows code in both field (marked text) and top-left preedit state.
    let emb = MarkedTextHarness(model: model)
    emb.baseKeyboardConfig = BaseConfigStub(embeddedComposition: true)
    emb.type("nkhz")
    expect(scope, "embedded mode writes marked text to field", emb.textDocumentProxy.rendered, "[nkhz]|")
    expect(scope, "embedded mode keeps preedit for top-left bar", emb.currentState.preedit, "nkhz")
    expect(scope, "embedded mode claims markedTextOwnership", emb.markedTextOwnership.text, "nkhz")

    // 2. Commit replaces code cleanly (no duplicate, nothing lost), and 顶功 marks next code.
    emb.key(committed: "你好", preedit: "w", candidate: "我")
    expect(scope, "顶功 commit replaces code and marks next letter", emb.textDocumentProxy.rendered, "你好[w]|")
    expect(scope, "顶功 keeps next letter in top-left bar", emb.currentState.preedit, "w")
    emb.key(committed: "我", preedit: "")
    expect(scope, "final commit replaces marked code cleanly", emb.textDocumentProxy.rendered, "你好我|")
    expect(scope, "after commit ownership text is empty", emb.markedTextOwnership.text, "")

    // 3. Last letter deleted leaves an empty field with no leftover.
    let del = MarkedTextHarness(model: model)
    del.baseKeyboardConfig = BaseConfigStub(embeddedComposition: true)
    del.type("a")
    expect(scope, "single letter marked in field", del.textDocumentProxy.rendered, "[a]|")
    del.handleBackspace()
    del.endTurn()
    expect(scope, "deleting last letter leaves empty field", del.textDocumentProxy.rendered, "|")
    expect(scope, "deleting last letter clears preedit", del.currentState.preedit, "")
    expect(scope, "deleting last letter clears marked range", del.textDocumentProxy.markedRange, nil)

    // 4. Tap into text during open code drops code with nothing left in field.
    let tap = MarkedTextHarness(model: model)
    tap.baseKeyboardConfig = BaseConfigStub(embeddedComposition: true)
    tap.textDocumentProxy.setContent("你好", selection: NSRange(location: 2, length: 0))
    tap.type("ab")
    expect(scope, "code marked after existing text", tap.textDocumentProxy.rendered, "你好[ab]|")
    tap.deliverHostSelectionChange()
    tap.endTurn()
    expect(scope, "tap elsewhere removes marked code from field", tap.textDocumentProxy.rendered, "你好|")
    expect(scope, "tap elsewhere clears open preedit", tap.currentState.preedit, "")

    // 5. Hiding keyboard / switching field leaves no code in field.
    let hide = MarkedTextHarness(model: model)
    hide.baseKeyboardConfig = BaseConfigStub(embeddedComposition: true)
    hide.type("xy")
    hide.resetInputContextCaches(resetNavigation: true)
    hide.endTurn()
    expect(scope, "hiding keyboard removes marked code from field", hide.textDocumentProxy.rendered, "|")
    expect(scope, "hiding keyboard clears preedit", hide.currentState.preedit, "")

    // 6. Toggling embedded mode on/off while a code is open moves it cleanly.
    let toggle = MarkedTextHarness(model: model)
    toggle.baseKeyboardConfig = BaseConfigStub(embeddedComposition: false)
    toggle.type("ni")
    expect(scope, "mode off keeps code out of field", toggle.textDocumentProxy.rendered, "|")
    expect(scope, "mode off shows code in top-left", toggle.currentState.preedit, "ni")
    toggle.baseKeyboardConfig = BaseConfigStub(embeddedComposition: true)
    toggle.updateHostMarkedText()
    toggle.endTurn()
    expect(scope, "toggling on writes open code into field", toggle.textDocumentProxy.rendered, "[ni]|")
    expect(scope, "toggling on keeps code in top-left", toggle.currentState.preedit, "ni")
    toggle.baseKeyboardConfig = BaseConfigStub(embeddedComposition: false)
    toggle.updateHostMarkedText()
    toggle.endTurn()
    expect(scope, "toggling off removes open code from field", toggle.textDocumentProxy.rendered, "|")
    expect(scope, "toggling off keeps code in top-left", toggle.currentState.preedit, "ni")

    // 7. Password / URL / email / number fields and nil-doc fields never receive marked text.
    let restricted = MarkedTextHarness(model: model)
    restricted.baseKeyboardConfig = BaseConfigStub(embeddedComposition: true)
    restricted.hostTraits.allowsEmbeddedComposition = false
    restricted.type("abc")
    expect(scope, "restricted field never marks host text", restricted.textDocumentProxy.rendered, "|")
    expect(scope, "restricted field makes zero setMarkedText calls", restricted.textDocumentProxy.setMarkedTextCalls, 0)
    expect(scope, "restricted field keeps code in top-left", restricted.currentState.preedit, "abc")

    let nilDocEmb = MarkedTextHarness(model: model, document: nil)
    nilDocEmb.baseKeyboardConfig = BaseConfigStub(embeddedComposition: true)
    nilDocEmb.type("abc")
    expect(scope, "nil-document field never marks host text", nilDocEmb.textDocumentProxy.setMarkedTextCalls, 0)
    expect(scope, "nil-document field keeps code in top-left", nilDocEmb.currentState.preedit, "abc")

    // 8. Voice and backspace selection ownership stay protected.
    let voiceGuard = MarkedTextHarness(model: model)
    voiceGuard.baseKeyboardConfig = BaseConfigStub(embeddedComposition: true)
    voiceGuard.isVoiceDictationActive = true
    voiceGuard.voiceSetMarkedText("语音", selectedRange: NSRange(location: 2, length: 0))
    voiceGuard.endTurn()
    voiceGuard.updateHostMarkedText()
    voiceGuard.endTurn()
    expect(scope, "updateHostMarkedText never clears active voice marked text", voiceGuard.textDocumentProxy.rendered, "[语音]|")

    let bsGuard = MarkedTextHarness(model: model)
    bsGuard.baseKeyboardConfig = BaseConfigStub(embeddedComposition: true)
    bsGuard.backspaceSelectionSession = 1
    bsGuard.markedTextOwnership.claim(bsGuard.document)
    bsGuard.textDocumentProxy.setMarkedText("删", selectedRange: NSRange(location: 0, length: 1))
    bsGuard.endTurn()
    bsGuard.updateHostMarkedText()
    bsGuard.endTurn()
    expect(scope, "updateHostMarkedText never clears backspace selection marked text", bsGuard.textDocumentProxy.markedRange != nil, true)
}

// Embedded mode AI inline correction (delete_before): flushes pending commit and replaces cleanly.
do {
    let ai = MarkedTextHarness(model: HostModel(name: "embedded-ai"))
    ai.baseKeyboardConfig = BaseConfigStub(embeddedComposition: true)
    ai.type("nkhz", candidate: "你好")
    ai.key(committed: "你好", preedit: "")
    var corr = KeyTaoImeState.empty
    corr.deleteBefore = 2
    corr.replaceOriginal = "你好"
    corr.committed = "您好"
    corr.accepted = true
    ai.apply(corr)
    ai.endTurn()
    expect("embedded-ai", "AI delete_before replaces committed word without leftover", ai.textDocumentProxy.rendered, "您好|")
}

// No document identifier (nil): same-field callback keeps code; keyboard close/show drops code and writes nothing.
do {
    let nilDoc = MarkedTextHarness(model: HostModel(name: "nil-doc"), document: nil)
    nilDoc.type("nkhz")
    nilDoc.deliverHostSelectionChange()
    expect("nil-doc", "same-field callback with nil documentIdentifier keeps open code", nilDoc.currentState.preedit, "nkhz")
    // viewWillDisappear / viewWillAppear both call resetInputContextCaches(resetNavigation: true).
    nilDoc.resetInputContextCaches(resetNavigation: true)
    expect("nil-doc", "closing/showing keyboard drops open code even with nil identifier", nilDoc.currentState.preedit, "")
    expect("nil-doc", "dropping code on nil-identifier host writes nothing to field", nilDoc.textDocumentProxy.rendered, "|")
}

// Point 3: No code open, same field — exact 01041ccf behaviour.
do {
    let idle = MarkedTextHarness(model: HostModel(name: "idle"))
    idle.key(committed: "你好", preedit: "")
    idle.lastCommittedText = "你好"
    // didChange alone does not wipe undo or lastCommittedText when no code is open.
    idle.selectionDidChange(nil)
    idle.textDidChange(nil)
    expect("idle", "didChange alone without composition keeps undo stack as at 01041ccf", idle.editUndoStack, [EditUndoEntry(kind: .insert, text: "你好")])
    expect("idle", "didChange alone without composition keeps lastCommittedText", idle.lastCommittedText, "你好")
    // willChange without composition runs full same-field reset as at 01041ccf.
    idle.selectionWillChange(nil)
    expect("idle", "willChange without composition clears undo stack", idle.editUndoStack.isEmpty, true)
    expect("idle", "willChange in the same field keeps the text to repeat", idle.lastCommittedText, "你好")
    expect("idle", "willChange without composition releases held chords", idle.keyboardView?.releaseChordTouchesCount, 1)
}

// Point 5 (Review Finding #7): paste, pasteText, tab, insertPair, repeatCommit, redo while composing.
do {
    let edit = MarkedTextHarness(model: HostModel(name: "edit-composing"))
    edit.clipboardText = "剪贴板"
    edit.type("nkhz", candidate: "你好")
    edit.handleEditAction("paste", value: nil)
    edit.endTurn()
    expect("edit-composing", "paste while composing commits open code then pastes", edit.textDocumentProxy.rendered, "你好剪贴板|")
    expect("edit-composing", "paste clears open code", edit.currentState.preedit, "")

    edit.type("w", candidate: "我")
    edit.handleEditAction("pasteText", value: "文本")
    edit.endTurn()
    expect("edit-composing", "pasteText while composing commits then inserts", edit.textDocumentProxy.rendered, "你好剪贴板我文本|")

    edit.type("a", candidate: "啊")
    edit.handleEditAction("tab", value: nil)
    edit.endTurn()
    expect("edit-composing", "tab while composing commits then inserts tab", edit.textDocumentProxy.rendered, "你好剪贴板我文本啊\t|")

    edit.type("b", candidate: "吧")
    edit.handleEditAction("insertPair", value: "()")
    edit.endTurn()
    expect("edit-composing", "insertPair while composing commits, inserts pair, moves caret inside", edit.textDocumentProxy.rendered, "你好剪贴板我文本啊\t吧(|)")

    edit.lastCommittedText = "复读"
    edit.type("c", candidate: "才")
    edit.handleEditAction("repeatCommit", value: nil)
    edit.endTurn()
    expect("edit-composing", "repeatCommit while composing commits then repeats previous text", edit.textDocumentProxy.rendered, "你好剪贴板我文本啊\t吧(才复读|)")

    edit.editRedoStack = [EditUndoEntry(kind: .insert, text: "旧")]
    let beforeRedoRender = edit.textDocumentProxy.rendered
    edit.type("d", candidate: "的")
    edit.handleEditAction("redo", value: nil)
    expect("edit-composing", "redo while composing does nothing (matches Android)", edit.currentState.preedit, "d")
    expect("edit-composing", "redo while composing keeps redo stack intact", edit.editRedoStack, [EditUndoEntry(kind: .insert, text: "旧")])
    expect("edit-composing", "redo while composing leaves host untouched", edit.textDocumentProxy.rendered, beforeRedoRender)
    edit.apply(edit.engine.reset())
    edit.endTurn()

    // Composing-only actions still operate on composition without mutating host text.
    let beforeRender = edit.textDocumentProxy.rendered
    edit.type("xy", candidate: "协议")
    edit.handleEditAction("cursorLeft", value: nil)
    expect("edit-composing", "cursorLeft while composing sends rimeKeyLeft", edit.engine.processedKeys.last, rimeKeyLeft)
    expect("edit-composing", "cursorLeft while composing leaves host untouched", edit.textDocumentProxy.rendered, beforeRender)
    edit.handleEditAction("copy", value: nil)
    expect("edit-composing", "copy while composing copies open code", UIPasteboard.general.string, "xy")
    edit.handleEditAction("cut", value: nil)
    expect("edit-composing", "cut while composing clears open code", edit.currentState.preedit, "")
    expect("edit-composing", "cut while composing leaves host untouched", edit.textDocumentProxy.rendered, beforeRender)
}

// 重复上次上屏 repeats what was really committed last, whatever way it took.
do {
    let host = MarkedTextHarness(model: HostModel(name: "repeat-commit"))
    host.key(committed: "你好", preedit: "")
    host.handleEditAction("repeatCommit", value: nil)
    host.endTurn()
    expect("repeat-commit", "repeats a word of the scheme", host.textDocumentProxy.rendered, "你好你好|")

    host.commitDirect("1")
    host.type("w", candidate: "我")
    _ = host.commitPendingComposition()
    host.endTurn()
    host.handleEditAction("repeatCommit", value: nil)
    host.endTurn()
    expect("repeat-commit", "a word replaces the character before it", host.textDocumentProxy.rendered, "你好你好1我我|")

    _ = host.insertHostText("\n")
    expect("repeat-commit", "a line break is not a commit to repeat", host.lastCommittedText, "我")
    host.textDocumentProxy.moveCaret(to: 0)
    host.deliverHostSelectionChange()
    expect("repeat-commit", "a tap elsewhere keeps the text", host.lastCommittedText, "我")

    host.resetInputContextCaches(resetNavigation: true)
    expect("repeat-commit", "another field forgets it", host.lastCommittedText, nil)
    host.hostTraits.isSensitive = true
    host.key(committed: "密", preedit: "")
    expect("repeat-commit", "a sensitive field remembers nothing", host.lastCommittedText, nil)
}

// Point 6 (Review Finding #6): backspaceGestureComposing ends cleanly on "end" and on host deletion.
do {
    let bs = MarkedTextHarness(model: HostModel(name: "backspace-gesture"))
    bs.textDocumentProxy.setContent("你好", selection: NSRange(location: 2, length: 0))
    bs.handleBackspaceGesture("begin", count: 1)
    bs.handleBackspace()
    bs.handleBackspace()
    bs.handleBackspaceGesture("end", count: 1)
    expect("backspace-gesture", "deleted text captured in restore stack", bs.backspaceRestoreStack, ["好", "你"])

    // Open "a", tap Backspace to clear "a" (begin + backspace + end), then tap restore banner.
    bs.type("a", candidate: "啊")
    bs.handleBackspaceGesture("begin", count: 1)
    bs.handleBackspace()
    bs.handleBackspaceGesture("end", count: 1)
    expect("backspace-gesture", "code cleared by Backspace", bs.currentState.preedit, "")
    expect("backspace-gesture", "backspaceGestureComposing cleared on end", bs.backspaceGestureComposing, false)
    bs.handleBackspaceGesture("restoreGesture", count: 1)
    expect("backspace-gesture", "restore banner restores deleted text after composing Backspace tap", bs.textDocumentProxy.rendered, "你好|")

    // Hold Backspace from open "ab" into committed text, then cross into deleteSegment.
    bs.type("ab", candidate: "啊吧")
    bs.handleBackspaceGesture("begin", count: 1)
    bs.handleBackspace() // deletes "b"
    bs.handleBackspace() // deletes "a"
    bs.handleBackspace() // spills into committed "好" -> clears backspaceGestureComposing
    bs.handleBackspaceGesture("deleteSegment", count: 1)
    bs.handleBackspaceGesture("end", count: 1)
    expect("backspace-gesture", "hold-to-delete crossing into deleteSegment does not stall", bs.deleteSegmentCount, 1)
    expect("backspace-gesture", "host Backspace discards held-back habit pair instead of finalizing it", bs.discardPredictionAfterDeleteCount >= 4 && bs.invalidateCloudCount == 0, true)

    // Input habits: closing the suggestion row with × must only remove the row
    // and must NOT call invalidateCloudPredictionContext (which breaks the habit chain).
    do {
        let h = MarkedTextHarness(model: HostModel(name: "habit-dismiss"))
        var st = KeyTaoImeState.empty
        st.candidates = [
            KeyTaoCandidate(text: "下午", comment: nil, index: 0),
            KeyTaoCandidate(text: "开会", comment: nil, index: 1),
        ]
        st.prediction = true
        st.predictionSource = "habit"
        h.currentState = st
        h.dismissCloudPrediction()
        expect("habit-dismiss", "dismiss removes the post-commit suggestion row", h.currentState.prediction, false)
        expect("habit-dismiss", "dismiss clears visible suggestions", h.currentState.candidates.isEmpty, true)
        expect("habit-dismiss", "dismiss does NOT break the habit chain via invalidateCloudPredictionContext", h.invalidateCloudCount, 0)
    }

    // Input habits: forgetting one suggestion calls engine.forgetHabitSuggestion and shows returned state.
    do {
        let h = MarkedTextHarness(model: HostModel(name: "habit-forget"))
        var st = KeyTaoImeState.empty
        st.candidates = [
            KeyTaoCandidate(text: "下午", comment: nil, index: 0),
            KeyTaoCandidate(text: "开会", comment: nil, index: 1),
        ]
        st.prediction = true
        st.predictionSource = "habit"
        h.engine.pendingState = st
        h.currentState = st
        h.forgetHabitSuggestion("下午")
        expect("habit-forget", "engine received forgotten suggestion text", h.engine.forgottenTexts, ["下午"])
        expect("habit-forget", "returned state replaces visible suggestions", h.currentState.candidates.map(\.text), ["开会"])
        expect("habit-forget", "row stays visible with remaining habits", h.currentState.prediction, true)
        expect("habit-forget", "forget does not invalidate prediction context", h.invalidateCloudCount, 0)
    }

    // M10: Cursor tap in the same document must not reset clipboard state (preserving in-flight
    // multi-image capture and visible suggestion bar), while switching documents resets clipboard state.
    let clipHost = MarkedTextHarness(model: HostModel(name: "clipboard-selection"))
    clipHost.selectionWillChange(nil)
    clipHost.selectionDidChange(nil)
    expect("clipboard-selection", "same-document selectionWillChange preserves clipboard state", clipHost.resetClipboardStateCount, 0)
    expect("clipboard-selection", "selectionDidChange refreshes clipboard suggestion bar", clipHost.refreshClipboardSuggestionBarCount, 1)
    clipHost.textWillChange(nil)
    expect("clipboard-selection", "same-document textWillChange preserves clipboard state", clipHost.resetClipboardStateCount, 0)
    clipHost.document = UUID()
    clipHost.selectionWillChange(nil)
    expect("clipboard-selection", "document change resets clipboard state", clipHost.resetClipboardStateCount, 1)
}

// Embedded repair proofs across EVERY host model (Points 3, 4, 6 & Small #2).
for model in hostModels {
    let scope = "repair-\(model.name)"
    let hasBeforeContext = model.beforeContextOverride == nil

    // Proof 1: edit: insertPair while composing (every host model, embedded ON).
    do {
        let h = MarkedTextHarness(model: model)
        h.baseKeyboardConfig = BaseConfigStub(embeddedComposition: true)
        h.type("ni", candidate: "你好")
        h.handleEditAction("insertPair", value: "()")
        h.endTurn()
        expect(scope, "insertPair while composing lands cleanly", h.textDocumentProxy.rendered, "你好(|)")
    }

    // Proof 2: keyboardViewWillEnterDirectInputPage (+ immediate direct input in same turn).
    do {
        let h = MarkedTextHarness(model: model)
        h.baseKeyboardConfig = BaseConfigStub(embeddedComposition: true)
        h.type("ni", candidate: "你好")
        let ok = h.keyboardViewWillEnterDirectInputPage(h.keyboardView!)
        expect(scope, "direct-input page change returns true", ok, true)
        h.endTurn()
        expect(scope, "direct-input page change commits cleanly", h.textDocumentProxy.rendered, "你好|")

        // Also immediate directInput in the same turn as page change.
        let h2 = MarkedTextHarness(model: model)
        h2.baseKeyboardConfig = BaseConfigStub(embeddedComposition: true)
        h2.type("ni", candidate: "你好")
        _ = h2.keyboardViewWillEnterDirectInputPage(h2.keyboardView!)
        h2.commitDirect("1")
        h2.endTurn()
        expect(scope, "direct-input page change + immediate digit in same turn", h2.textDocumentProxy.rendered, "你好1|")
    }

    // Proof 3: fast Backspace immediately after commit (same turn, before flush).
    do {
        let h = MarkedTextHarness(model: model)
        h.baseKeyboardConfig = BaseConfigStub(embeddedComposition: true)
        h.type("ni", candidate: "你好")
        h.applyOnly("你好", "")
        h.handleBackspace()
        h.endTurn()
        expect(scope, "fast backspace after commit deletes committed char", h.textDocumentProxy.rendered, "你|")
        if hasBeforeContext {
            expect(scope, "fast backspace after commit records committed char in restore stack", h.backspaceRestoreStack.joined(), "好")
        }
    }

    // Proof 4: fast Undo immediately after commit (same turn).
    if hasBeforeContext {
        let h = MarkedTextHarness(model: model)
        h.baseKeyboardConfig = BaseConfigStub(embeddedComposition: true)
        h.type("ni", candidate: "你好")
        h.applyOnly("你好", "")
        h.handleEditAction("undo", value: nil)
        h.endTurn()
        expect(scope, "fast undo after commit undoes committed word", h.textDocumentProxy.rendered, "|")
    }

    // Proof 5: fast cursorLeft (+ paste in same turn) immediately after commit.
    do {
        let h = MarkedTextHarness(model: model)
        h.baseKeyboardConfig = BaseConfigStub(embeddedComposition: true)
        h.type("ni", candidate: "你好")
        h.applyOnly("你好", "")
        h.handleEditAction("cursorLeft", value: nil)
        h.endTurn()
        expect(scope, "fast cursorLeft after commit moves inside committed word", h.textDocumentProxy.rendered, "你|好")

        let h2 = MarkedTextHarness(model: model)
        h2.baseKeyboardConfig = BaseConfigStub(embeddedComposition: true)
        h2.clipboardText = "贴"
        h2.type("ni", candidate: "你好")
        h2.applyOnly("你好", "")
        h2.handleEditAction("cursorLeft", value: nil)
        h2.handleEditAction("paste", value: nil)
        h2.endTurn()
        expect(scope, "fast cursorLeft then paste preserves FIFO order", h2.textDocumentProxy.rendered, "你贴|好")
    }

    // Proof 6: edit: redo while composing does nothing (every host model, embedded ON).
    do {
        let h = MarkedTextHarness(model: model)
        h.baseKeyboardConfig = BaseConfigStub(embeddedComposition: true)
        h.editRedoStack = [EditUndoEntry(kind: .insert, text: "旧")]
        h.type("ni", candidate: "你好")
        h.handleEditAction("redo", value: nil)
        h.endTurn()
        expect(scope, "redo while composing does nothing in embedded mode", h.textDocumentProxy.rendered, "[ni]|")
        expect(scope, "redo while composing preserves preedit", h.currentState.preedit, "ni")
    }

    // Proof 6b: fast redo right after commit (not composing) waits and runs in order.
    do {
        let h = MarkedTextHarness(model: model)
        h.baseKeyboardConfig = BaseConfigStub(embeddedComposition: true)
        h.type("ni", candidate: "你好")
        h.applyOnly("你好", "")
        h.editRedoStack = [EditUndoEntry(kind: .insert, text: "旧")]
        h.handleEditAction("redo", value: nil)
        h.endTurn()
        expect(scope, "fast redo after commit runs in order after commit", h.textDocumentProxy.rendered, "你好旧|")
    }

    // Proof 6c: clearHostMarkedText (last letter backspaced) + immediate directInput in same turn.
    do {
        let h = MarkedTextHarness(model: model)
        h.baseKeyboardConfig = BaseConfigStub(embeddedComposition: true)
        h.type("a", candidate: "啊")
        h.handleBackspace()
        h.commitDirect("X")
        h.endTurn()
        expect(scope, "backspace last letter + immediate directInput leaves no raw code", h.textDocumentProxy.rendered, "X|")
    }

    // Proof 7 (updated per contract): field switch within pending commit turn writes NOTHING to new field.
    do {
        let h = MarkedTextHarness(model: model)
        h.baseKeyboardConfig = BaseConfigStub(embeddedComposition: true)
        h.type("ni", candidate: "你好")
        h.applyOnly("你好", "")
        // Field switches to doc2 before Turn 2 drains:
        h.document = UUID()
        let insertsBeforeSwitch = h.textDocumentProxy.insertTextCalls
        let marksBeforeSwitch = h.textDocumentProxy.setMarkedTextCalls
        h.selectionWillChange(nil)
        h.endTurn()
        expect(scope, "field switch in pending turn never inserts into new field", h.textDocumentProxy.insertTextCalls, insertsBeforeSwitch)
        expect(scope, "field switch in pending turn never marks new field", h.textDocumentProxy.setMarkedTextCalls, marksBeforeSwitch)
    }

    // Point 6: background clears embedded marked text; short interruption (willResignActive) keeps it.
    do {
        let hOn = MarkedTextHarness(model: model)
        hOn.baseKeyboardConfig = BaseConfigStub(embeddedComposition: true)
        hOn.type("ni", candidate: "你好")
        hOn.handleExtensionHostLeave(Notification(name: Notification.Name("resign")), event: .hostWillResignActive)
        hOn.endTurn()
        expect(scope, "willResignActive keeps embedded marked text", hOn.textDocumentProxy.rendered, "[ni]|")
        expect(scope, "willResignActive keeps preedit", hOn.currentState.preedit, "ni")

        hOn.handleExtensionHostLeave(Notification(name: Notification.Name("bg")), event: .hostDidEnterBackground)
        hOn.endTurn()
        expect(scope, "didEnterBackground clears embedded marked text", hOn.textDocumentProxy.rendered, "|")
        expect(scope, "didEnterBackground clears preedit", hOn.currentState.preedit, "")
        expect(scope, "didEnterBackground preserves clipboard", hOn.resetClipboardStateCount, 0)

        let hOff = MarkedTextHarness(model: model)
        hOff.baseKeyboardConfig = BaseConfigStub(embeddedComposition: false)
        hOff.type("ni", candidate: "你好")
        hOff.handleExtensionHostLeave(Notification(name: Notification.Name("bg")), event: .hostDidEnterBackground)
        hOff.endTurn()
        expect(scope, "mode off didEnterBackground keeps pre-branch behavior", hOff.currentState.preedit, "ni")
    }

    // Small #2: mode-off backspace select-then-delete calls unmarkText synchronously (no extra async turn).
    do {
        let hOff = MarkedTextHarness(model: model)
        hOff.baseKeyboardConfig = BaseConfigStub(embeddedComposition: false)
        hOff.markedTextOwnership.claim(hOff.document) // empty text = backspace selection
        hOff.textDocumentProxy.setMarkedText("删", selectedRange: NSRange(location: 0, length: 1))
        hOff.endTurn()
        let unmarksBefore = hOff.textDocumentProxy.unmarkTextCalls
        hOff.clearHostMarkedText()
        expect(scope, "mode-off backspace selection clear unmarks synchronously", hOff.textDocumentProxy.unmarkTextCalls, unmarksBefore + 1)
        expect(scope, "mode-off backspace selection clear does not set hostClearPending", hOff.hostClearPending, false)
    }

    // Deferred host action gate (covers AI panel / voice start while commit pending).
    do {
        let h = MarkedTextHarness(model: model)
        h.baseKeyboardConfig = BaseConfigStub(embeddedComposition: true)
        h.type("ni", candidate: "你好")
        h.applyOnly("你好", "")
        var capturedBefore = ""
        let deferred = h.deferHostActionIfPending {
            capturedBefore = h.textDocumentProxy.text
        }
        expect(scope, "AI/voice action defers while commit pending", deferred, true)
        h.endTurn()
        expect(scope, "deferred AI/voice action observes settled committed text", capturedBefore, "你好")
    }
}

// Seeded deterministic random walk across EVERY host model, with switch ON and OFF.
struct SplitMix64 {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func nextInt(_ upperBound: Int) -> Int {
        Int(next() % UInt64(upperBound))
    }
}

struct ReferenceEditorModel {
    let hostModel: HostModel
    var text = ""
    var caret = 0
    var preedit = ""
    var candidate = ""
    var embedded: Bool
    var undoStack: [EditUndoEntry] = []
    var redoStack: [EditUndoEntry] = []
    var restoreStack: [String] = []

    var hasBeforeContext: Bool { hostModel.beforeContextOverride == nil }

    mutating func insert(_ raw: String, recordUndo: Bool = true) {
        var inserted = raw
        if hostModel.autoCapitalizesFirstWord, caret == 0,
           let first = inserted.first, first.isASCII, first.isLowercase {
            inserted = first.uppercased() + inserted.dropFirst()
        }
        if recordUndo {
            restoreStack.removeAll()
            undoStack.append(EditUndoEntry(kind: .insert, text: raw))
            redoStack.removeAll()
        }
        if hostModel.smartDashes, inserted == "-", caret > 0 {
            let prevRange = NSRange(location: caret - 1, length: 1)
            if (text as NSString).substring(with: prevRange) == "-" {
                text = (text as NSString).replacingCharacters(in: prevRange, with: "—")
                return
            }
        }
        text = (text as NSString).replacingCharacters(in: NSRange(location: caret, length: 0), with: inserted)
        caret += inserted.utf16.count
    }

    mutating func deleteBackward(recordUndo: Bool = true) {
        guard caret > 0 else { return }
        let before = (text as NSString).substring(to: caret)
        let deleted = String(before.last!)
        let range = NSRange(location: caret - deleted.utf16.count, length: deleted.utf16.count)
        text = (text as NSString).replacingCharacters(in: range, with: "")
        caret = range.location
        if recordUndo && hasBeforeContext {
            restoreStack.append(deleted)
            undoStack.append(EditUndoEntry(kind: .deleteBackward, text: deleted))
            redoStack.removeAll()
        }
    }

    mutating func moveCaret(_ delta: Int) {
        caret = max(0, min((text as NSString).length, caret + delta))
    }

    mutating func commitPreedit() {
        guard !preedit.isEmpty else { return }
        let word = candidate.isEmpty ? preedit : candidate
        preedit = ""
        candidate = ""
        insert(word)
    }

    mutating func performUndo() {
        if let entry = undoStack.popLast() {
            switch entry.kind {
            case .insert:
                let before = hasBeforeContext ? (text as NSString).substring(to: caret) : (hostModel.beforeContextOverride ?? "") ?? ""
                if before.hasSuffix(entry.text) {
                    for _ in 0..<entry.text.count { deleteBackward(recordUndo: false) }
                    redoStack.append(entry)
                    return
                } else {
                    undoStack.removeAll()
                    redoStack.removeAll()
                }
            case .deleteBackward:
                insert(entry.text, recordUndo: false)
                if restoreStack.last == entry.text { _ = restoreStack.popLast() }
                redoStack.append(entry)
                return
            case .deleteForward:
                break
            }
        }
        if let restored = restoreStack.popLast() {
            insert(restored, recordUndo: false)
        }
    }

    mutating func performRedo() {
        guard let entry = redoStack.popLast() else { return }
        switch entry.kind {
        case .insert:
            insert(entry.text, recordUndo: false)
            undoStack.append(entry)
        case .deleteBackward:
            let before = hasBeforeContext ? (text as NSString).substring(to: caret) : (hostModel.beforeContextOverride ?? "") ?? ""
            if before.hasSuffix(entry.text) {
                for _ in 0..<entry.text.count { deleteBackward(recordUndo: false) }
                undoStack.append(entry)
            }
        case .deleteForward:
            break
        }
    }

    var expectedRendered: String {
        let prefix = (text as NSString).substring(to: caret)
        let suffix = (text as NSString).substring(from: caret)
        if embedded && !preedit.isEmpty {
            return "\(prefix)[\(preedit)]|\(suffix)"
        }
        return "\(prefix)|\(suffix)"
    }
}

let walkSyllables: [(String, String)] = [
    ("n", "你"), ("ni", "你好"), ("w", "我"), ("wo", "我们"), ("h", "好"), ("a", "啊"), ("b", "吧"),
]

for model in hostModels {
    // Test three regimes per host model: fixed OFF, fixed ON, and live toggling ON <-> OFF.
    for (regime, initialEmbedded, allowToggle) in [
        ("off", false, false),
        ("on", true, false),
        ("toggle", true, true),
    ] {
        var rng = SplitMix64(state: UInt64(model.name.utf8.reduce(0) { $0 &* 31 &+ Int($1) }) ^ UInt64(regime.utf8.reduce(0) { $0 &* 131 &+ Int($1) }))
        let h = MarkedTextHarness(model: model)
        h.baseKeyboardConfig = BaseConfigStub(embeddedComposition: initialEmbedded)
        h.clipboardText = "贴"
        var ref = ReferenceEditorModel(hostModel: model, embedded: initialEmbedded)
        let scope = "walk-\(model.name)-\(regime)"

        for step in 0..<120 {
            let op = rng.nextInt(allowToggle ? 15 : 14)
            let mappedOp = (!allowToggle && op >= 12) ? op + 1 : op
            let settleAfter = rng.nextInt(3) == 0 // ~2/3 commands run back-to-back in the same turn!
            switch mappedOp {
            case 0, 1: // type letter (extends or starts preedit)
                if ref.preedit.count < 2 {
                    let nextCode = ref.preedit.isEmpty ? ["n", "w", "h", "a", "b"][rng.nextInt(5)] : (ref.preedit == "n" ? "ni" : (ref.preedit == "w" ? "wo" : ref.preedit + "a"))
                    let cand = walkSyllables.first(where: { $0.0 == nextCode })?.1 ?? "词"
                    ref.preedit = nextCode
                    ref.candidate = cand
                    h.applyOnly("", nextCode, candidate: cand)
                }
            case 2: // commit current composition
                if !ref.preedit.isEmpty {
                    let word = ref.candidate
                    ref.commitPreedit()
                    h.applyOnly(word, "")
                }
            case 3: // 顶功 (commit + open next letter)
                if !ref.preedit.isEmpty {
                    let word = ref.candidate
                    ref.commitPreedit()
                    let nextLetter = ["w", "a", "b"][rng.nextInt(3)]
                    let nextCand = walkSyllables.first(where: { $0.0 == nextLetter })?.1 ?? "我"
                    ref.preedit = nextLetter
                    ref.candidate = nextCand
                    h.applyOnly(word, nextLetter, candidate: nextCand)
                }
            case 4, 5: // backspace
                if !ref.preedit.isEmpty {
                    ref.preedit.removeLast()
                    if ref.preedit.isEmpty { ref.candidate = "" }
                } else {
                    if model.batchesTurn && !ref.embedded { h.endTurn() }
                    ref.deleteBackward()
                }
                h.handleBackspace()
            case 6: // undo
                if !ref.preedit.isEmpty {
                    ref.preedit = ""
                    ref.candidate = ""
                } else {
                    if model.batchesTurn && !ref.embedded { h.endTurn() }
                    ref.performUndo()
                }
                h.handleEditAction("undo", value: nil)
            case 7: // redo (no-op while composing)
                if ref.preedit.isEmpty {
                    if model.batchesTurn && !ref.embedded { h.endTurn() }
                    ref.performRedo()
                }
                h.handleEditAction("redo", value: nil)
            case 8: // cursorLeft / cursorRight
                let left = rng.nextInt(2) == 0
                if ref.preedit.isEmpty {
                    ref.moveCaret(left ? -1 : 1)
                }
                h.handleEditAction(left ? "cursorLeft" : "cursorRight", value: nil)
            case 9: // insertPair
                ref.commitPreedit()
                ref.insert("()")
                ref.moveCaret(-1)
                h.handleEditAction("insertPair", value: "()")
            case 10: // paste
                ref.commitPreedit()
                ref.insert("贴")
                h.handleEditAction("paste", value: nil)
            case 11: // page change + direct input
                ref.commitPreedit()
                let digit = ["1", "2", "-"][rng.nextInt(3)]
                ref.insert(digit)
                _ = h.keyboardViewWillEnterDirectInputPage(h.keyboardView!)
                h.commitDirect(digit)
            case 12: // live toggle embedded mode (after settling so UI toggle doesn't race mid-turn)
                h.endTurn()
                ref.embedded.toggle()
                h.baseKeyboardConfig = BaseConfigStub(embeddedComposition: ref.embedded)
                h.updateHostMarkedText()
            case 13: // external tap (after settling)
                h.endTurn()
                let len = (ref.text as NSString).length
                let target = len > 0 ? rng.nextInt(len + 1) : 0
                if ref.embedded && !ref.preedit.isEmpty {
                    // External tap clears embedded marked text and moves caret to tapped offset.
                    ref.preedit = ""
                    ref.candidate = ""
                    ref.undoStack.removeAll()
                    ref.redoStack.removeAll()
                    ref.restoreStack.removeAll()
                    h.deliverHostSelectionChange()
                    h.endTurn()
                    ref.caret = target
                    h.textDocumentProxy.moveCaret(to: target)
                } else {
                    ref.caret = target
                    ref.undoStack.removeAll()
                    ref.redoStack.removeAll()
                    ref.restoreStack.removeAll()
                    h.textDocumentProxy.moveCaret(to: target)
                    h.deliverHostSelectionChange()
                }
            default: // background leave or short interruption (after settling)
                h.endTurn()
                if rng.nextInt(2) == 0 {
                    h.handleExtensionHostLeave(Notification(name: Notification.Name("resign")), event: .hostWillResignActive)
                } else {
                    if ref.embedded && !ref.preedit.isEmpty {
                        ref.preedit = ""
                        ref.candidate = ""
                        ref.undoStack.removeAll()
                        ref.redoStack.removeAll()
                        ref.restoreStack.removeAll()
                    }
                    h.handleExtensionHostLeave(Notification(name: Notification.Name("bg")), event: .hostDidEnterBackground)
                }
            }
            if settleAfter {
                h.endTurn()
                expect(scope, "step \(step) rendered matches reference", h.textDocumentProxy.rendered, ref.expectedRendered)
                expect(scope, "step \(step) preedit matches reference", h.currentState.preedit, ref.preedit)
            }
        }
        // Final settle + clear any open composition -> field holds EXACTLY ref.text with no marked text!
        h.endTurn()
        expect(scope, "final rendered before clear", h.textDocumentProxy.rendered, ref.expectedRendered)
        if !ref.preedit.isEmpty {
            ref.commitPreedit()
            h.applyOnly(h.currentState.candidates.first?.text ?? h.currentState.preedit, "")
            h.endTurn()
        }
        expect(scope, "final text matches simple reference model", h.textDocumentProxy.text, ref.text)
        expect(scope, "final rendered matches simple reference model", h.textDocumentProxy.rendered, ref.expectedRendered)
        expect(scope, "final markedRange is nil", h.textDocumentProxy.markedRange, nil)
    }
}

let idleCloud = KeyTaoImeState.decode(json: #"{"prediction":true,"candidates":[{"text":"next"}]}"#)!
precondition(!idleCloud.hasComposition && idleCloud.nativeCandidates.isEmpty)
precondition(idleCloud.cloudCandidates.map(\.index) == [0])

let fusedCloud = KeyTaoImeState.decode(json: """
    {"preedit":"ab","cloud_start":1,"cloud_focused":true,
     "candidates":[{"text":"local"},{"text":"cloud"}],
     "candidatePanel":{"candidates":[
        {"index":0,"label":"1","text":"local","selected":false},
        {"index":1,"label":"2","text":"cloud","selected":true}],
        "navigation":{"canGoPrevious":false,"canGoNext":false}}}
    """)!
precondition(fusedCloud.hasComposition && fusedCloud.cloudFocused)
precondition(fusedCloud.nativeCandidates.map(\.text) == ["local"])
precondition(fusedCloud.candidatePanel.candidates.map(\.text) == ["local"])
precondition(fusedCloud.cloudCandidates.map(\.index) == [1])

// Handwriting Must-Fix 5: late XPC echoes after auto-commit / replace keep .replaceable alive,
// while cursor movement, selection, external edit, or field switch invalidate/reset immediately.
for model in hostModels {
    let scope = "hw-late-echo-\(model.name)"
    let h = MarkedTextHarness(model: model)
    h.textDocumentProxy.setContent("谢谢，", selection: NSRange(location: 3, length: 0))
    h.commitHandwritingText("明天见")
    h.handwritingReplaceableText = "明天见"
    // Finish turn so hostTextMutationDepth returns to 0 (simulating late XPC echo).
    h.endTurn()
    expect(scope, "hostTextMutationDepth returns to 0 before late echo", h.hostTextMutationDepth, 0)
    h.deliverHostTextChange()
    h.deliverHostSelectionChange()
    if model.beforeContextOverride == .some("") {
        // A host that always reports empty context cannot verify the committed suffix;
        // invalidating .replaceable matches applyInlineCorrection's safety check.
        expect(scope, "empty-context host safely invalidates replaceable", h.handwritingReplaceableText, nil)
        continue
    }
    expect(scope, "late XPC echo after commit keeps replaceable text", h.handwritingReplaceableText, "明天见")
    expect(scope, "late XPC echo after commit does not invalidate replace", h.invalidateHandwritingReplaceCount, 0)

    // Replace candidate 1 with candidate 2 -> late XPC echo still keeps replaceable alive.
    if model.beforeContextOverride == .some(nil) {
        // Nil-context host: callbacks do not invalidate early, but candidate tap must leave field
        // untouched and end the replace state.
        let beforeTap = h.textDocumentProxy.rendered
        h.replaceHandwritingText(previousText: "明天见", deleteChars: 3, deleteUtf16: 3, text: "明天見")
        h.endTurn()
        expect(scope, "nil-context host tap leaves field unchanged", h.textDocumentProxy.rendered, beforeTap)
        expect(scope, "nil-context host tap ends replace state", h.handwritingReplaceableText, nil)
        expect(scope, "nil-context host tap increments invalidate count", h.invalidateHandwritingReplaceCount, 1)
        continue
    }
    h.replaceHandwritingText(previousText: "明天见", deleteChars: 3, deleteUtf16: 3, text: "明天見")
    h.handwritingReplaceableText = "明天見"
    h.endTurn()
    h.deliverHostTextChange()
    h.deliverHostSelectionChange()
    expect(scope, "late XPC echo after replace keeps replaceable text", h.handwritingReplaceableText, "明天見")
    expect(scope, "late XPC echo after replace does not invalidate replace", h.invalidateHandwritingReplaceCount, 0)
    if model.beforeContextOverride == nil {
        expect(scope, "host text replaced cleanly", h.textDocumentProxy.rendered, "谢谢，明天見|")

        // Second consecutive replace updates remembered context cleanly.
        h.replaceHandwritingText(previousText: "明天見", deleteChars: 3, deleteUtf16: 3, text: "明夭见")
        h.endTurn()
        h.deliverHostTextChange()
        h.deliverHostSelectionChange()
        expect(scope, "second consecutive replace updates field", h.textDocumentProxy.rendered, "谢谢，明夭见|")
        expect(scope, "second consecutive replace keeps replaceable alive", h.handwritingReplaceableText, "明夭见")

        // Moving caret away diverges context -> invalidates replace on selectionDidChange.
        h.textDocumentProxy.moveCaret(to: 2)
        h.deliverHostSelectionChange()
        expect(scope, "cursor move invalidates replaceable", h.handwritingReplaceableText, nil)
        expect(scope, "cursor move increments invalidate count", h.invalidateHandwritingReplaceCount, 1)

        // External text edit by host App invalidates replace on textDidChange.
        h.textDocumentProxy.setContent("谢谢，明天見!", selection: NSRange(location: 7, length: 0))
        h.handwritingReplaceableText = "明天見"
        h.deliverHostTextChange()
        expect(scope, "external text change invalidates replaceable", h.handwritingReplaceableText, nil)

        // Text selection invalidates replace on selectionDidChange.
        h.textDocumentProxy.setContent("谢谢，明天見", selection: NSRange(location: 3, length: 3))
        h.handwritingReplaceableText = "明天見"
        h.deliverHostSelectionChange()
        expect(scope, "selection invalidates replaceable", h.handwritingReplaceableText, nil)
    }

    // Field switch resets handwriting session immediately.
    h.handwritingReplaceableText = "明天見"
    h.document = UUID()
    h.deliverHostSelectionChange()
    expect(scope, "field switch resets handwriting", h.resetHandwritingCount >= 1, true)
    expect(scope, "field switch clears replaceable text", h.handwritingReplaceableText, nil)
}

// Handwriting Repair-2 Item 2: foreign changes, identical left/right text, nil-before,
// mid-field multi-tap, and AI applyInlineCorrection preservation.
do {
    let scope = "hw-repair2-foreign"
    // Identical left/right text ("好好|" -> move left -> "好|好") must invalidate.
    let h1 = MarkedTextHarness(model: HostModel(name: "uikit"))
    h1.textDocumentProxy.setContent("好", selection: NSRange(location: 1, length: 0))
    h1.commitHandwritingText("好")
    h1.handwritingReplaceableText = "好"
    h1.endTurn()
    h1.textDocumentProxy.moveCaret(to: 1)
    h1.deliverHostSelectionChange()
    expect(scope, "identical left/right cursor move invalidates", h1.handwritingReplaceableText, nil)

    // Foreign text after cursor ("明天见|" -> "明天见|世界") must invalidate.
    let h2 = MarkedTextHarness(model: HostModel(name: "uikit"))
    h2.commitHandwritingText("明天见")
    h2.handwritingReplaceableText = "明天见"
    h2.endTurn()
    h2.textDocumentProxy.setContent("明天见世界", selection: NSRange(location: 3, length: 0))
    h2.deliverHostTextChange()
    expect(scope, "foreign text after cursor invalidates", h2.handwritingReplaceableText, nil)

    // Foreign text before committed suffix ("我好|" -> "你好|") must invalidate.
    let h3 = MarkedTextHarness(model: HostModel(name: "uikit"))
    h3.textDocumentProxy.setContent("我", selection: NSRange(location: 1, length: 0))
    h3.commitHandwritingText("好")
    h3.handwritingReplaceableText = "好"
    h3.endTurn()
    h3.textDocumentProxy.setContent("你好", selection: NSRange(location: 2, length: 0))
    h3.deliverHostTextChange()
    expect(scope, "foreign text before suffix invalidates", h3.handwritingReplaceableText, nil)

    // Mid-field multi-tap replacement with surrogate pairs & ZWJ emoji preserves text after cursor.
    let h4 = MarkedTextHarness(model: HostModel(name: "uikit"))
    h4.textDocumentProxy.setContent("前 后", selection: NSRange(location: 1, length: 0))
    h4.commitHandwritingText("𠀀")
    h4.handwritingReplaceableText = "𠀀"
    h4.endTurn()
    h4.replaceHandwritingText(previousText: "𠀀", deleteChars: 1, deleteUtf16: 2, text: "👨‍👩‍👧‍👦")
    h4.endTurn()
    expect(scope, "mid-field replace surrogate with ZWJ", h4.textDocumentProxy.rendered, "前👨‍👩‍👧‍👦| 后")
    h4.replaceHandwritingText(previousText: "👨‍👩‍👧‍👦", deleteChars: 7, deleteUtf16: 11, text: "明天见")
    h4.endTurn()
    expect(scope, "mid-field second replace keeps after text", h4.textDocumentProxy.rendered, "前明天见| 后")

    // Direct context unit checks: window truncation/expansion & nil-before behavior.
    let ctx = KeyTaoHandwritingReplaceContext.afterCommit(before: "前面", after: "后面文本", committedText: "好")
    expect(scope, "before suffix window match covering committed", ctx.matchesForReplace(before: "好", after: "后面", selectedText: nil, previousText: "好"), true)
    expect(scope, "before empty string does not match", ctx.matchesForReplace(before: "", after: "后面", selectedText: nil, previousText: "好"), false)
    expect(scope, "before nil does not match on replace", ctx.matchesForReplace(before: nil, after: "后面", selectedText: nil, previousText: "好"), false)
    expect(scope, "nil in callback ends nothing when after nil", ctx.clearlyDivergedInCallback(before: nil, after: nil, selectedText: nil), false)
    let ctxEnd = KeyTaoHandwritingReplaceContext.afterCommit(before: nil, after: nil, committedText: "明天见")
    expect(scope, "cursor moved to 0 (before nil, after non-empty) diverges in callback", ctxEnd.clearlyDivergedInCallback(before: nil, after: "明天见", selectedText: nil), true)

    // Non-handwriting caller (AI inline correction) keeps its behavior on nil-context host.
    let hAI = MarkedTextHarness(model: HostModel(name: "nil-context", beforeContextOverride: .some(nil), afterContextOverride: .some(nil)))
    hAI.textDocumentProxy.setContent("ab", selection: NSRange(location: 2, length: 0))
    var aiState = KeyTaoImeState.empty
    aiState.replaceOriginal = "ab"
    aiState.deleteBefore = 2
    aiState.committed = "ac"
    let aiOK = hAI.applyInlineCorrection(aiState)
    hAI.endTurn()
    expect(scope, "AI applyInlineCorrection keeps nil-context behavior", aiOK && hAI.textDocumentProxy.rendered == "ac|", true)
}

// Handwriting Must-Fix 6: replaceHandwritingText replaces trailing text in Word Card without doubling.
do {
    let h = MarkedTextHarness(model: HostModel(name: "word-card-hw-replace"))
    _ = h.wordCardModel.open(word: "", code: "", hasFullAccess: true, hasAppGroup: true)
    h.commitHandwritingText("明天见")
    expect("hw-word-card", "commit appends to word card", h.wordCardModel.word, "明天见")
    h.replaceHandwritingText(previousText: "明天见", deleteChars: 3, deleteUtf16: 3, text: "明天見")
    expect("hw-word-card", "replace updates word card without doubling", h.wordCardModel.word, "明天見")
    h.replaceHandwritingText(previousText: "明天見", deleteChars: 3, deleteUtf16: 3, text: "明夭见")
    expect("hw-word-card", "second replace updates word card cleanly", h.wordCardModel.word, "明夭见")
    expect("hw-word-card", "word card blocks host document writes", h.textDocumentProxy.rendered, "|")
}

if failures.isEmpty {
    print("marked text tests passed (\(assertions) assertions, \(hostModels.count) host models)")
} else {
    failures.forEach { print("FAIL \($0)") }
    print("\(failures.count) of \(assertions) assertions failed")
    exit(1)
}
