import Foundation

// Drives the controller's real commit/preedit path (apply → insertHostText /
// updateHostMarkedText / clearHostMarkedText) against fake hosts. Each host
// models one way a UITextDocumentProxy has been seen or suspected to treat
// marked text; the document must read the same on all of them.
struct HostModel {
    var name: String
    /// setMarkedText("") is a no-op instead of removing the marked text.
    var ignoresEmptyMark = false
    /// insertText finalises marked text in place, then replaces the selection.
    var insertFinalisesMark = false
    /// Marked text set after an insertText in the same turn is finalised at the
    /// end of the turn, caret collapsed to the selection start (9f8d0b50).
    var finalisesMarkAfterInsert = false
    /// One batch per turn: the last setMarkedText wins and is applied after
    /// unmarkText and the inserted text.
    var batchesTurn = false
    /// setMarkedText and unmarkText do nothing (a host without marked text).
    var ignoresMarks = false
    /// setMarkedText("") finalises the marked text in place instead of removing it.
    var emptyFinalisesInPlace = false
}

let hostModels = [
    HostModel(name: "uikit"),
    HostModel(name: "insert-finalises", insertFinalisesMark: true),
    HostModel(name: "mark-after-insert-finalised", finalisesMarkAfterInsert: true),
    HostModel(name: "empty-mark-ignored", ignoresEmptyMark: true),
    HostModel(name: "empty-mark-ignored+insert-finalises", ignoresEmptyMark: true, insertFinalisesMark: true),
    HostModel(name: "batched-turn", batchesTurn: true),
    HostModel(name: "empty-mark-ignored+mark-after-insert-finalised", ignoresEmptyMark: true, finalisesMarkAfterInsert: true),
    HostModel(name: "batched-turn+mark-after-insert-finalised", finalisesMarkAfterInsert: true, batchesTurn: true),
    HostModel(name: "no-marked-text", ignoresMarks: true),
    // xplat's coalesced host: a turn applies unmarkText, then its inserts at the
    // selection, then only its last setMarkedText; "" finalises in place.
    HostModel(name: "coalesced", insertFinalisesMark: true, batchesTurn: true, emptyFinalisesInPlace: true),
]

final class FakeTextDocumentProxy {
    let model: HostModel
    private(set) var text = ""
    private(set) var marked: NSRange?
    private(set) var selection = NSRange(location: 0, length: 0)
    private var insertedThisTurn = false
    private var markedAfterInsert = false
    private var batchUnmark = false
    private var batchInserts: [String] = []
    private var batchMark: (String, NSRange)?

    init(model: HostModel) { self.model = model }

    func setMarkedText(_ markedText: String, selectedRange: NSRange) {
        if model.ignoresMarks { return }
        if model.batchesTurn { batchMark = (markedText, selectedRange); return }
        applyMark(markedText, selectedRange)
    }

    func unmarkText() {
        if model.ignoresMarks { return }
        if model.batchesTurn { batchUnmark = true; return }
        marked = nil
    }

    func insertText(_ inserted: String) {
        if model.batchesTurn { batchInserts.append(inserted); return }
        applyInsert(inserted)
    }

    /// Deletes the selection, else the character before the caret. Only modelled
    /// for hosts that apply calls at once.
    func deleteBackward() {
        precondition(!model.batchesTurn)
        let target = selection.length > 0 || selection.location == 0
            ? selection : NSRange(location: selection.location - 1, length: 1)
        replace(target, with: "")
        marked = nil
        selection = NSRange(location: target.location, length: 0)
    }

    func endTurn() {
        if model.batchesTurn {
            if batchUnmark { marked = nil }
            batchInserts.forEach(applyInsert)
            if let (markedText, range) = batchMark { applyMark(markedText, range) }
            batchUnmark = false
            batchInserts = []
            batchMark = nil
        }
        if model.finalisesMarkAfterInsert, markedAfterInsert, marked != nil {
            marked = nil
            selection = NSRange(location: selection.location, length: 0)
        }
        insertedThisTurn = false
        markedAfterInsert = false
    }

    private func applyMark(_ markedText: String, _ selectedRange: NSRange) {
        if markedText.isEmpty && model.ignoresEmptyMark { return }
        if markedText.isEmpty && model.emptyFinalisesInPlace { marked = nil; return }
        let target = marked ?? selection
        replace(target, with: markedText)
        let length = markedText.utf16.count
        marked = length == 0 ? nil : NSRange(location: target.location, length: length)
        let start = min(selectedRange.location, length)
        selection = NSRange(location: target.location + start, length: min(selectedRange.length, length - start))
        if insertedThisTurn { markedAfterInsert = true }
    }

    private func applyInsert(_ inserted: String) {
        if model.insertFinalisesMark { marked = nil }
        let target = marked ?? selection
        replace(target, with: inserted)
        marked = nil
        selection = NSRange(location: target.location + inserted.utf16.count, length: 0)
        insertedThisTurn = true
    }

    private func replace(_ range: NSRange, with replacement: String) {
        text = (text as NSString).replacingCharacters(in: range, with: replacement)
    }

    /// "你好[w]|": [] marks the marked text, {} a selection, | the caret.
    var rendered: String {
        let units = Array(text.utf16)
        var out = ""
        for index in 0...units.count {
            if selection.length > 0, NSMaxRange(selection) == index { out += "}" }
            if let marked, marked.length > 0, NSMaxRange(marked) == index { out += "]" }
            if selection.length == 0, selection.location == index { out += "|" }
            if let marked, marked.location == index, marked.length > 0 { out += "[" }
            if selection.length > 0, selection.location == index { out += "{" }
            if index < units.count { out += String(utf16CodeUnits: [units[index]], count: 1) }
        }
        return out
    }
}

// Stubs for what apply() touches besides the host text.
enum KeyTaoLog { static func now() -> TimeInterval { 0 } }
func keytao_log_keystroke(_ ms: Double) {}
struct HistogramStub { mutating func record(_ ms: Double) {} }
struct ConfigStub { var hostMarkedTextEnabled = true }
final class KeyboardViewStub {
    var isEmojiSearching = false
    func appendEmojiSearchText(_ text: String) -> Bool { false }
    func applyEmojiSearchReplacement(deleteBefore: Int, replaceOriginal: String?, committed: String) -> Bool { false }
    func update(state: KeyTaoImeState) {}
    func showSwitchHint(_ message: String) {}
}

struct AiPanelStub {
    func editorChanged() {}
}
enum UndoEditKindStub { case insert, delete }

final class MarkedTextHarness {
    let textDocumentProxy: FakeTextDocumentProxy
    var document = UUID()
    var pendingKeystrokeStarted: TimeInterval?
    var isVoiceDictationActive = false
    var runtimeMetricsEnabled = false
    var applyHistogram = HistogramStub()
    var inputContextGeneration: UInt64 = 0
    var currentState = KeyTaoImeState.empty
    var keyboardView: KeyboardViewStub? = KeyboardViewStub()
    var aiPanel: AiPanelStub? = AiPanelStub()
    func updateCloudBar() {}
    func recordEditForUndo(_ kind: UndoEditKindStub, text: String) {}
    func applyInlineCorrection(_ state: KeyTaoImeState) -> Bool { false }
    func invalidateCloudPredictionContext() {}
    var baseKeyboardConfig: ConfigStub?
    var backspaceRestoreStack: [String] = []
    var markedTextOwnership = KeyTaoMarkedTextOwnership()
    var hostMarkedTextDeferred = false
    var hostInsertGeneration: UInt64 = 0
    var pendingHostInsert: (text: String, document: UUID)?
    var hostTextMutationDepth = 0

    init(model: HostModel) { textDocumentProxy = FakeTextDocumentProxy(model: model) }

    func currentDocumentIdentifier() -> UUID? { document }

    /// Applies one engine result without ending the host turn.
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

    /// One main-queue hop: a run loop pass runs what was queued before it and the
    /// host turn ends. Assumes one hop puts calls in a later host turn (device-only).
    func pass() -> Bool {
        let handled = CFRunLoopRunInMode(.defaultMode, 0, true) == .handledSource
        endTurn()
        return handled
    }

    func drain() { while pass() {} }

    /// Keys handled in one turn (one key, or a fast rollover / cold-start replay):
    /// the engine results are applied synchronously, the host ends the turn, then
    /// each main-queue hop they started runs in a turn of its own.
    func keys(_ results: [(committed: String, preedit: String)]) {
        results.forEach { applyOnly($0.committed, $0.preedit) }
        endTurn()
        drain()
    }

    func key(committed: String = "", preedit: String) {
        keys([(committed, preedit)])
    }

    func type(_ code: String) {
        for end in code.indices { key(preedit: String(code[...end])) }
    }
}

// The turn model needs one run loop pass to run only what was queued before it.
var probe: [Int] = []
DispatchQueue.main.async { probe.append(1); DispatchQueue.main.async { probe.append(2) } }
_ = CFRunLoopRunInMode(.defaultMode, 0, true)
guard probe == [1] else {
    print("marked text harness premise broken: one run loop pass ran \(probe)")
    exit(1)
}
while CFRunLoopRunInMode(.defaultMode, 0, true) == .handledSource {}

var failures: [String] = []
var assertions = 0

func expect(_ model: HostModel, _ scenario: String, _ actual: String, _ expected: String) {
    assertions += 1
    if actual != expected {
        failures.append("\(model.name): \(scenario): got \(actual) want \(expected)")
    }
}

for model in hostModels {
    let marks = !model.ignoresMarks

    // 顶功: the fifth letter commits the first candidate and starts a new code.
    let topCommit = MarkedTextHarness(model: model)
    topCommit.type("nkhz")
    expect(model, "nkhz typed", topCommit.textDocumentProxy.rendered, marks ? "[nkhz]|" : "|")
    topCommit.key(committed: "你好", preedit: "w")
    expect(model, "nkhz then w (顶功)", topCommit.textDocumentProxy.rendered, marks ? "你好[w]|" : "你好|")
    topCommit.key(preedit: "wx")
    expect(model, "then x", topCommit.textDocumentProxy.rendered, marks ? "你好[wx]|" : "你好|")
    topCommit.key(preedit: "wxyz")
    topCommit.key(committed: "我们", preedit: "a")
    expect(model, "second 顶功", topCommit.textDocumentProxy.rendered, marks ? "你好我们[a]|" : "你好我们|")

    let rollover = MarkedTextHarness(model: model)
    rollover.type("nkhz")
    rollover.keys([("你好", "w"), ("", "wx")])
    expect(model, "w and x in one turn", rollover.textDocumentProxy.rendered, marks ? "你好[wx]|" : "你好|")

    // Space: a commit with nothing composed after it.
    let space = MarkedTextHarness(model: model)
    space.type("nkhz")
    space.key(committed: "你好", preedit: "")
    expect(model, "nkhz then space", space.textDocumentProxy.rendered, "你好|")

    // Backspace over the only code letter: the composition ends without a commit.
    // Only the empty setMarkedText can remove it there, so hosts that drop it are skipped.
    if !model.ignoresEmptyMark && !model.batchesTurn {
        let erase = MarkedTextHarness(model: model)
        erase.type("n")
        erase.key(preedit: "")
        expect(model, "n then backspace", erase.textDocumentProxy.rendered, "|")
    }

    // Several keys in one host turn (rollover or cold-start replay).
    let x1 = MarkedTextHarness(model: model)
    x1.type("nkh")
    x1.keys([("", "nkhz"), ("你好", "w")])
    expect(model, "X1 z and w in one turn", x1.textDocumentProxy.rendered, marks ? "你好[w]|" : "你好|")

    let x2 = MarkedTextHarness(model: model)
    x2.type("nkhz")
    x2.keys([("你好", ""), ("", "w")])
    expect(model, "X2 space then w in one turn", x2.textDocumentProxy.rendered, marks ? "你好[w]|" : "你好|")

    let x3 = MarkedTextHarness(model: model)
    x3.type("nkhz")
    x3.keys([("你好", "w"), ("", "")])
    expect(model, "X3 顶功 then backspace in one turn", x3.textDocumentProxy.rendered, "你好|")

    let x4 = MarkedTextHarness(model: model)
    x4.type("nkhz")
    x4.keys([("你好", "w"), ("我", "a")])
    expect(model, "X4 two 顶功 in one turn", x4.textDocumentProxy.rendered, marks ? "你好我[a]|" : "你好我|")

    // The input context changes before the deferred work runs.
    let x5 = MarkedTextHarness(model: model)
    x5.type("nkhz")
    x5.applyOnly("你好", "w")
    x5.inputContextGeneration &+= 1
    x5.currentState = KeyTaoImeState.empty
    x5.endTurn()
    x5.drain()
    expect(model, "X5 context change before deferred mark: no stale w", x5.textDocumentProxy.rendered, "你好|")
    x5.key(preedit: "a")
    expect(model, "X5 then typing in the new context marks", x5.textDocumentProxy.rendered, marks ? "你好[a]|" : "你好|")
    let x5Idle = !x5.hostMarkedTextDeferred && x5.pendingHostInsert == nil
    expect(model, "X5 deferred work settled", x5Idle ? "idle" : "stuck", "idle")

    // X6: a second 顶功 key in the next turn, before the first one's queued work runs.
    let x6 = MarkedTextHarness(model: model)
    x6.type("nkhz")
    x6.applyOnly("你好", "w")
    x6.endTurn()
    x6.applyOnly("我", "a")
    x6.drain()
    expect(model, "X6 second 顶功 before the deferred work", x6.textDocumentProxy.rendered, marks ? "你好我[a]|" : "你好我|")

    // X6b: the second 顶功 key lands one hop later, in the turn the deferred mark runs in.
    let x6b = MarkedTextHarness(model: model)
    x6b.type("nkhz")
    x6b.applyOnly("你好", "w")
    x6b.endTurn()
    _ = x6b.pass()
    x6b.applyOnly("我", "a")
    x6b.drain()
    expect(model, "X6b second 顶功 before the deferred mark", x6b.textDocumentProxy.rendered, marks ? "你好我[a]|" : "你好我|")

    // X9: ⌫ with no composition left, in the same turn as a commit: the commit goes first.
    if !model.batchesTurn {
        let x9 = MarkedTextHarness(model: model)
        x9.type("nkhz")
        x9.applyOnly("你好", "")
        x9.withHostTextMutation { x9.textDocumentProxy.deleteBackward() }
        x9.endTurn()
        x9.drain()
        expect(model, "X9 space then ⌫ in one turn", x9.textDocumentProxy.rendered, "你|")
    }

    // X10: the proxy's document changes after a 顶功 key, before the deferred work runs and before any reset.
    let x10 = MarkedTextHarness(model: model)
    x10.type("nkhz")
    x10.applyOnly("你好", "w")
    x10.endTurn()
    x10.document = UUID()
    x10.drain()
    let x10Claimed = x10.markedTextOwnership.belongs(to: x10.document)
    expect(model, "X10 document switch before the deferred work: new document not marked", x10Claimed ? "claimed" : "free", "free")

    let x8 = MarkedTextHarness(model: model)
    x8.type("nkhz")
    x8.key(committed: "你好", preedit: "w")
    x8.type("wxyz")
    x8.key(committed: "我们", preedit: "a")
    x8.key(preedit: "ab")
    x8.key(committed: "啊", preedit: "")
    expect(model, "X8 chain then space", x8.textDocumentProxy.rendered, "你好我们啊|")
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
