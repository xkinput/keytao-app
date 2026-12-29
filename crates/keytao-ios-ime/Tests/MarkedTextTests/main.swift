import Foundation

// Drives the controller's real host-text write and change-notification path
// (apply -> insertHostText / handleHostWillChange / handleHostDidChange) against
// fake hosts. Typing never calls setMarkedText; only committed words reach the
// host field via insertText.
struct HostModel {
    var name: String
    /// One batch per turn: inserts apply at endTurn().
    var batchesTurn = false
    /// Simulates a host that auto-capitalizes the first letter of a committed word.
    var autoCapitalizesFirstWord = false
}

let hostModels = [
    HostModel(name: "uikit"),
    HostModel(name: "batched-turn", batchesTurn: true),
    HostModel(name: "auto-capitalize", autoCapitalizesFirstWord: true),
]

final class FakeTextDocumentProxy {
    let model: HostModel
    private(set) var text = ""
    private(set) var selection = NSRange(location: 0, length: 0)
    private(set) var setMarkedTextCalls = 0
    private(set) var unmarkTextCalls = 0
    private(set) var insertTextCalls = 0
    private var batchInserts: [String] = []

    init(model: HostModel) { self.model = model }

    var documentContextBeforeInput: String? {
        guard selection.location > 0 else { return "" }
        return (text as NSString).substring(to: selection.location)
    }

    var documentContextAfterInput: String? {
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
    }

    func moveCaret(to utf16Offset: Int) {
        let clamped = max(0, min((text as NSString).length, utf16Offset))
        selection = NSRange(location: clamped, length: 0)
    }

    func setMarkedText(_ markedText: String, selectedRange: NSRange) {
        setMarkedTextCalls += 1
    }

    func unmarkText() {
        unmarkTextCalls += 1
    }

    func insertText(_ inserted: String) {
        insertTextCalls += 1
        if model.batchesTurn {
            batchInserts.append(inserted)
            return
        }
        applyInsert(inserted)
    }

    func deleteBackward() {
        precondition(!model.batchesTurn)
        let target = selection.length > 0 || selection.location == 0
            ? selection : NSRange(location: selection.location - 1, length: 1)
        replace(target, with: "")
        selection = NSRange(location: target.location, length: 0)
    }

    func endTurn() {
        if model.batchesTurn {
            batchInserts.forEach(applyInsert)
            batchInserts = []
        }
    }

    private func applyInsert(_ rawInserted: String) {
        var inserted = rawInserted
        if model.autoCapitalizesFirstWord, selection.location == 0, let first = inserted.first, first.isASCII, first.isLowercase {
            inserted = first.uppercased() + inserted.dropFirst()
        }
        replace(selection, with: inserted)
        selection = NSRange(location: selection.location + inserted.utf16.count, length: 0)
    }

    private func replace(_ range: NSRange, with replacement: String) {
        text = (text as NSString).replacingCharacters(in: range, with: replacement)
    }

    /// "你好|": {} marks a selection, | marks the caret.
    var rendered: String {
        let units = Array(text.utf16)
        var out = ""
        for index in 0...units.count {
            if selection.length > 0, NSMaxRange(selection) == index { out += "}" }
            if selection.length == 0, selection.location == index { out += "|" }
            if selection.length > 0, selection.location == index { out += "{" }
            if index < units.count { out += String(utf16CodeUnits: [units[index]], count: 1) }
        }
        return out
    }
}

// Stubs for what apply() and host-change handlers touch besides the host text.
enum KeyTaoLog { static func now() -> TimeInterval { 0 } }
func keytao_log_keystroke(_ ms: Double) {}
struct HistogramStub { mutating func record(_ ms: Double) {} }
final class KeyboardViewStub {
    var isEmojiSearching = false
    func appendEmojiSearchText(_ text: String) -> Bool { false }
    func applyEmojiSearchReplacement(deleteBefore: Int, replaceOriginal: String?, committed: String) -> Bool { false }
    func update(state: KeyTaoImeState) {}
    func showSwitchHint(_ message: String) {}
}
struct AiPanelStub { func editorChanged() {} }
enum UndoEditKindStub { case insert, delete }
struct BackspaceSelectionSessionStub {}

final class MarkedTextHarness {
    let textDocumentProxy: FakeTextDocumentProxy
    var document = UUID()
    var inputDocumentIdentifier: UUID?
    var now: TimeInterval = 100.0
    var pendingKeystrokeStarted: TimeInterval?
    var runtimeMetricsEnabled = false
    var applyHistogram = HistogramStub()
    var inputContextGeneration: UInt64 = 0
    var currentState = KeyTaoImeState.empty
    var keyboardView: KeyboardViewStub? = KeyboardViewStub()
    var aiPanel: AiPanelStub? = AiPanelStub()
    var backspaceSelectionSession: BackspaceSelectionSessionStub?
    var editUndoStack: [String] = []
    var backspaceRestoreStack: [String] = []
    var markedTextOwnership = KeyTaoMarkedTextOwnership()
    var hostMutationTracker = KeyTaoHostMutationTracker()
    var hostTextMutationDepth = 0
    private(set) var resetCount = 0

    init(model: HostModel) {
        textDocumentProxy = FakeTextDocumentProxy(model: model)
        inputDocumentIdentifier = document
    }

    func updateCloudBar() {}
    func recordEditForUndo(_ kind: UndoEditKindStub, text: String) { editUndoStack.append(text) }
    func applyInlineCorrection(_ state: KeyTaoImeState) -> Bool { false }
    func invalidateCloudPredictionContext() {}
    func currentDocumentIdentifier() -> UUID? { document }
    func currentHostMutationTime() -> TimeInterval { now }

    func resetInputContextCaches(resetNavigation: Bool = false) {
        resetCount += 1
        inputContextGeneration &+= 1
        inputDocumentIdentifier = currentDocumentIdentifier()
        hostMutationTracker.reset()
        backspaceRestoreStack.removeAll()
        editUndoStack.removeAll()
        currentState = KeyTaoImeState.empty
    }

    func applyOnly(_ committed: String, _ preedit: String) {
        var state = KeyTaoImeState.empty
        state.committed = committed
        state.preedit = preedit
        state.cursor = preedit.unicodeScalars.count
        state.selStart = 0
        state.selEnd = preedit.unicodeScalars.count
        state.accepted = true
        if !preedit.isEmpty { state.candidates = [KeyTaoCandidate(text: "候选", comment: nil)] }
        apply(state)
    }

    func endTurn() { textDocumentProxy.endTurn() }

    func key(committed: String = "", preedit: String) {
        applyOnly(committed, preedit)
        endTurn()
    }

    func type(_ code: String) {
        for end in code.indices { key(preedit: String(code[...end])) }
    }

    func deliverHostChange(kind: KeyTaoHostChangeKind) {
        handleHostWillChange(kind: kind)
        _ = handleHostDidChange(kind: kind)
    }
}

var failures: [String] = []
var assertions = 0

func expect<T: Equatable>(_ model: HostModel, _ scenario: String, _ actual: T, _ expected: T) {
    assertions += 1
    if actual != expected {
        failures.append("\(model.name): \(scenario): got \(actual) want \(expected)")
    }
}

for model in hostModels {
    // 1. Typing never calls setMarkedText; only committed words enter the text field.
    let topCommit = MarkedTextHarness(model: model)
    topCommit.type("nkhz")
    expect(model, "nkhz stays out of host field", topCommit.textDocumentProxy.rendered, "|")
    expect(model, "nkhz never marks host field", topCommit.textDocumentProxy.setMarkedTextCalls, 0)
    expect(model, "nkhz stays in candidate bar state", topCommit.currentState.preedit, "nkhz")

    // 2. 顶功: commits "你好" and starts "w" in the same key press; late host reports keep "w".
    topCommit.key(committed: "你好", preedit: "w")
    expect(model, "顶功 inserts only committed word", topCommit.textDocumentProxy.rendered, "你好|")
    expect(model, "顶功 keeps new code in state", topCommit.currentState.preedit, "w")
    expect(model, "顶功 never calls setMarkedText", topCommit.textDocumentProxy.setMarkedTextCalls, 0)

    topCommit.now += 0.05
    topCommit.deliverHostChange(kind: .selection)
    topCommit.now += 0.01
    topCommit.deliverHostChange(kind: .text)
    expect(model, "late selection+text echo from 顶功 preserves w", topCommit.currentState.preedit, "w")
    expect(model, "late echo triggers no reset", topCommit.resetCount, 0)

    // 3. Real tap elsewhere in the same field drops the half-typed code, leaving no letters behind.
    topCommit.now += 0.2
    topCommit.textDocumentProxy.moveCaret(to: 1)
    topCommit.deliverHostChange(kind: .selection)
    expect(model, "real tap elsewhere drops open code", topCommit.currentState.preedit, "")
    expect(model, "dropped code leaves no letters in host", topCommit.textDocumentProxy.rendered, "你|好")

    // 4. Fast consecutive 顶功 commits with coalesced late host echo.
    let fast = MarkedTextHarness(model: model)
    fast.type("nkhz")
    fast.applyOnly("你好", "w")
    fast.now += 0.01
    fast.applyOnly("我们", "a")
    fast.endTurn()
    fast.now += 0.04
    fast.deliverHostChange(kind: .text)
    fast.now += 0.01
    fast.deliverHostChange(kind: .selection)
    expect(model, "fast consecutive 顶功 commits text cleanly", fast.textDocumentProxy.rendered, "你好我们|")
    expect(model, "fast consecutive 顶功 preserves latest code", fast.currentState.preedit, "a")
    expect(model, "fast consecutive 顶功 never calls setMarkedText", fast.textDocumentProxy.setMarkedTextCalls, 0)

    // 5. Trap 3: selected text is untouched while typing a code, replaced only when a word is chosen.
    let selectionHost = MarkedTextHarness(model: model)
    selectionHost.textDocumentProxy.setContent("今天世界明天", selection: NSRange(location: 2, length: 2))
    selectionHost.type("nkhz")
    expect(model, "typing code keeps selected text intact", selectionHost.textDocumentProxy.rendered, "今天{世界}明天")
    expect(model, "typing code over selection makes zero inserts", selectionHost.textDocumentProxy.insertTextCalls, 0)
    expect(model, "typing code over selection makes zero marks", selectionHost.textDocumentProxy.setMarkedTextCalls, 0)
    selectionHost.key(committed: "你好", preedit: "")
    expect(model, "choosing a word replaces the selection", selectionHost.textDocumentProxy.rendered, "今天你好|明天")

    // 6. Field switch drops the half-typed code immediately, leaving nothing behind.
    let switchHost = MarkedTextHarness(model: model)
    switchHost.type("nkhz")
    switchHost.document = UUID()
    switchHost.deliverHostChange(kind: .selection)
    expect(model, "field switch drops open code", switchHost.currentState.preedit, "")
    expect(model, "field switch leaves no letters in host", switchHost.textDocumentProxy.rendered, "|")

    // 7. Trap 5: host auto-capitalizing a committed word still matches our echo and keeps the next 顶功 code.
    let capHost = MarkedTextHarness(model: model)
    capHost.type("hl")
    capHost.key(committed: "hello", preedit: "w")
    capHost.now += 0.04
    capHost.deliverHostChange(kind: .text)
    capHost.now += 0.01
    capHost.deliverHostChange(kind: .selection)
    expect(model, "host autocapitalization echo keeps next code", capHost.currentState.preedit, "w")
    expect(model, "host autocapitalization never marks", capHost.textDocumentProxy.setMarkedTextCalls, 0)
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

if failures.isEmpty {
    print("marked text tests passed (\(assertions) assertions, \(hostModels.count) host models)")
} else {
    failures.forEach { print("FAIL \($0)") }
    print("\(failures.count) of \(assertions) assertions failed")
    exit(1)
}
