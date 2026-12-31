import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

// Pure touch-policy coverage; UIKit dispatch is typechecked separately.
var failures: [String] = []
var assertions = 0

func expect(_ condition: Bool, _ message: String, line: Int = #line) {
    assertions += 1
    if !condition {
        failures.append("line \(line): \(message)")
    }
}

let firstTouch = NSObject()
let secondTouch = NSObject()
let firstIdentifier = ObjectIdentifier(firstTouch)
let secondIdentifier = ObjectIdentifier(secondTouch)
struct TestTouchState {
    var key: String
    var currentLocation: Int
}

var activeTouches = KeyTaoTouchRolloverStateMachine<TestTouchState>()
var output: [String] = []

activeTouches.begin(TestTouchState(key: "A", currentLocation: 0), for: firstIdentifier)
activeTouches.begin(TestTouchState(key: "B", currentLocation: 0), for: secondIdentifier)
activeTouches.move(secondIdentifier) { $0.currentLocation = 1 }
output += activeTouches.finish(firstIdentifier) { $0.key }
output += activeTouches.finish(secondIdentifier) { $0.key }

expect(output == ["A", "B"], "A down, B down, A up, B up must commit A then B")
expect(activeTouches.isEmpty, "all ended touches must be removed independently")

func chordEvents(_ sequence: [(Int, String?)]) -> [KeyTaoChordKeyEvent] {
    var touches = KeyTaoChordTouchStateMachine<Int>()
    return sequence.compactMap { identifier, text in
        if let text {
            return touches.begin(identifier, text: text, enabled: true)
        }
        return touches.end(identifier)
    }
}

func chordEvent(_ key: UInt32, released: Bool = false) -> KeyTaoChordKeyEvent {
    KeyTaoChordKeyEvent(key: key, released: released)
}

expect(
    chordEvents([(0, "d"), (1, "k"), (0, nil), (1, nil)]) == [
        chordEvent(100), chordEvent(107), chordEvent(100, released: true), chordEvent(107, released: true),
    ],
    "overlapping pointers must send both presses before either release"
)
expect(
    chordEvents([(0, "d"), (1, "f"), (1, nil), (0, nil)]) == [
        chordEvent(100), chordEvent(102), chordEvent(102, released: true), chordEvent(100, released: true),
    ],
    "release order must follow the fingers, not press order"
)
expect(
    chordEvents([(0, "d"), (1, "j"), (2, "k"), (0, nil), (1, nil), (2, nil)]) == [
        chordEvent(100), chordEvent(106), chordEvent(107), chordEvent(100, released: true),
        chordEvent(106, released: true), chordEvent(107, released: true),
    ],
    "three simultaneous fingers must press every key before releasing"
)
expect(
    chordEvents([(0, "d"), (1, "j"), (0, nil), (2, "k"), (1, nil), (2, nil)]) == [
        chordEvent(100), chordEvent(106), chordEvent(100, released: true), chordEvent(107),
        chordEvent(106, released: true), chordEvent(107, released: true),
    ],
    "three-key rollover must retain j while d lifts and k presses"
)

var chordTouches = KeyTaoChordTouchStateMachine<Int>()
expect(chordTouches.begin(0, text: "d", enabled: true) == chordEvent(100), "touch down must press immediately")
expect(chordTouches.contains(0), "held chord touches must bypass move and long-press handling")
expect(chordTouches.end(0) == chordEvent(100, released: true), "cancel must release the original key")
expect(chordTouches.end(0) == nil, "cancel followed by touch up must not release twice")
expect(!chordTouches.contains(0), "cancel must remove the held touch")

_ = chordTouches.begin(0, text: "d", enabled: true)
_ = chordTouches.begin(1, text: "k", enabled: true)
expect(Set(chordTouches.identifiers) == [0, 1], "context resets must identify only held chord touches")
expect(chordTouches.end(0) == chordEvent(100, released: true), "one lift must leave the other pointer held")
expect(chordTouches.releaseAll() == [chordEvent(107, released: true)], "hide must release remaining pointers")
expect(chordTouches.releaseAll().isEmpty, "hide must drain held keys before callbacks can reenter")
expect(chordTouches.end(1) == nil, "touch up after hide must not repeat a release")

_ = chordTouches.begin(0, text: "d", enabled: true)
_ = chordTouches.begin(1, text: "k", enabled: true)
expect(
    chordTouches.releaseAll().sorted { $0.key < $1.key } == [chordEvent(100, released: true), chordEvent(107, released: true)],
    "hide must release every still-held key"
)
expect(chordTouches.begin(0, text: "d", enabled: false) == nil, "non-chord and ASCII modes must retain tap behavior")
expect(chordTouches.end(0) == nil, "ordinary tap must not synthesize a release")
for text in ["", "dk", "中", "é", "\n"] {
    expect(chordTouches.begin(0, text: text, enabled: true) == nil, "only one ASCII character can start a chord touch")
}
_ = chordTouches.begin(0, text: "d", enabled: true)
expect(chordTouches.begin(0, text: "k", enabled: true) == nil, "a tracked pointer cannot be pressed twice")
expect(chordTouches.begin(1, text: "k", enabled: false) == nil, "a later mode change must block new chord touches")
expect(chordTouches.end(0) == chordEvent(100, released: true), "mode changes must still release the originally pressed key")
expect(chordEvent(100).modifiers == 0, "press modifiers must be unchanged")
expect(chordEvent(100, released: true).modifiers == 1 << 30, "release modifiers must preserve RIME_RELEASE_MASK")

expect(KeyTaoImeState.empty.chordComposer == false, "default state must preserve ordinary tap behavior")
expect(KeyTaoImeState.decode(json: "{}")?.chordComposer == false, "older state JSON must default chord mode off")
expect(KeyTaoImeState.decode(json: #"{"chordComposer":true}"#)?.chordComposer == true, "state JSON must enable chord mode")
expect(KeyTaoImeState.decode(json: #"{"chordComposer":false}"#)?.chordComposer == false, "state JSON must disable chord mode")

do {
    let correctionJson = #"""
    {
      "candidates": [
        {"text":"吃饭","comment":"ai","replace":"吃反","delete_chars":2,"replace_tail":"吃反"},
        {"text":"了","comment":null}
      ],
      "prediction": true,
      "cloud_start": 0
    }
    """#
    let decoded = KeyTaoImeState.decode(json: correctionJson)
    let cloud = decoded?.cloudCandidates ?? []
    expect(cloud.count == 2, "cloudCandidates must decode all post-commit candidates")
    expect(cloud.first?.text == "吃饭", "cloudCandidates must preserve candidate text")
    expect(cloud.first?.replace == "吃反", "cloudCandidates must preserve correction replace target")
    expect(cloud.first?.deleteChars == 2, "cloudCandidates must preserve correction delete_chars")
    expect(cloud.first?.replaceTail == "吃反", "cloudCandidates must preserve correction replace_tail")
    expect(cloud.first?.index == 0 && cloud.first?.comment == nil, "cloudCandidates must keep index and omit comment")
}

struct TouchKeySpec {
    var command: KeyTaoKeyCommand
    var stack: [Int]? = nil
    var hasCustomBackspaceLongPress = false
}
typealias KeyTaoKeySpec = TouchKeySpec
func keyTaoIsTextCommandType(_ type: String) -> Bool {
    type == KeyTaoCommandType.input || type == KeyTaoCommandType.directInput || type == KeyTaoCommandType.rimeInput
}
func keyTaoApplyShift(_ command: KeyTaoKeyCommand, shiftActive: Bool, chordComposer: Bool) -> KeyTaoKeyCommand {
    guard shiftActive,
          command.type == KeyTaoCommandType.input || (chordComposer && command.type == KeyTaoCommandType.rimeInput),
          let value = command.value, value.count == 1,
          let s = value.unicodeScalars.first,
          (s.value >= 0x41 && s.value <= 0x5A) || (s.value >= 0x61 && s.value <= 0x7A) else {
        return command
    }
    var out = command
    out.value = value.uppercased()
    if chordComposer, command.type == KeyTaoCommandType.rimeInput,
       let fb = command.fallbackValue, fb.count == 1,
       let fs = fb.unicodeScalars.first,
       (fs.value >= 0x41 && fs.value <= 0x5A) || (fs.value >= 0x61 && fs.value <= 0x7A) {
        out.fallbackValue = fb.uppercased()
    }
    return out
}
func keyTaoHasConfiguredBackspaceLongPress(_ key: KeyTaoKeySpec, english: Bool) -> Bool {
    key.hasCustomBackspaceLongPress
}
func keyTaoNormalizeDispatchedCommand(_ command: KeyTaoKeyCommand, isBackspaceKey: Bool) -> KeyTaoKeyCommand {
    if isBackspaceKey, command.type == KeyTaoCommandType.edit, command.value == "clearAll" {
        return KeyTaoKeyCommand(type: KeyTaoCommandType.backspaceGesture, value: "deleteAll", fallbackValue: "1")
    }
    return command
}
struct KeyRect {
    var spec: TouchKeySpec
    var rect = CGRect(x: 0, y: 0, width: 40, height: 40)
}
struct ActiveTouch {
    var key: KeyRect
    var keyIndex: Int
    var originKey: KeyRect
    var originKeyIndex: Int
    var touchStart: CGPoint
    var currentTouchPoint: CGPoint
    var touchStartUptime: TimeInterval
    var longPressConsumed: Bool
    var backspaceGestureUnits: Int
    var pressedStackIndex: Int?
    var stackDrag: KeyTaoSymbolStackDrag? = nil
    var cursorGesture: KeyTaoCursorGestureTracker?
    var backspaceGestureConsumed = false
    var backspaceGestureBegan = false
    var alternatePanel: AlternatePanel? = nil
}
struct AlternateOption {
    var label: String
    var command: KeyTaoKeyCommand
}
struct AlternatePanel {
    var options: [AlternateOption]
    var rect: CGRect
    var selectionRect: CGRect
    var selectedIndex: Int?
}
enum UIAccessibility { static var isReduceMotionEnabled = false }
final class CADisplayLink: NSObject {
    var timestamp: CFTimeInterval = 0
    init(target: Any, selector: Selector) {}
    func add(to runLoop: RunLoop, forMode mode: RunLoop.Mode) {}
    func invalidate() {}
}
struct HarnessConfig { var swipeThresholdDp: CGFloat = 34 }
struct HarnessTheme {
    struct Mobile {
        struct Keyboard { let resolvedKeyPressDuration = KeyTaoMotion.keyPressDuration }
        let keyboard = Keyboard()
    }
    let mobile = Mobile()
}
enum TouchNavigationDestination { case reset(String?) }
final class TouchDelegate {
    var events: [KeyTaoChordKeyEvent] = []
    var commands: [KeyTaoKeyCommand] = []
    func keyboardViewWillBeginChord(_ view: KeyTaoIOSKeyboardView) -> Bool { true }
    func keyboardView(_ view: KeyTaoIOSKeyboardView, didTriggerChordKey event: KeyTaoChordKeyEvent) { events.append(event) }
    func keyboardView(_ view: KeyTaoIOSKeyboardView, didTrigger command: KeyTaoKeyCommand) { commands.append(command) }
}
final class KeyTaoIOSKeyboardView: NSObject {
    var state = KeyTaoImeState.empty
    var shiftState = KeyTaoShiftState.off
    var hostTraits = ChordGateHostTraits()
    var wordCardModel = KeyTaoWordCardModel()
    var englishSchemaID: String?
    var currentRimeSchemaID: String?
    var isEmojiSearching = false
    var isSearchEnglish = false
    var activeTouches = KeyTaoTouchRolloverStateMachine<ActiveTouch>()
    var chordTouches = KeyTaoChordTouchStateMachine<ObjectIdentifier>()
    var pointerSlotsByTouchIdentifier: [ObjectIdentifier: Int] = [:]
    var candidateGestureTouchIdentifier: ObjectIdentifier?
    var longPressPending: Set<ObjectIdentifier> = []
    var delegate: TouchDelegate? = TouchDelegate()
    var pressedToolbar: Int?
    var stackOffsets: [Int: CGFloat] = [:]
    var hasActiveComposition = false
    var config = HarnessConfig()
    let theme = HarnessTheme()
    let keyHitLayout = KeyTaoImmediateHitLayout<KeyRect>()
    var keyRects: [KeyRect] {
        get { keyHitLayout.items }
        set { keyHitLayout.rebuild(newValue) }
    }
    var keyPressAnimations: [Int: KeyPressAnimationState] = [:]
    var keyPressDisplayLink: CADisplayLink?
    var keyPressLastTimestamp: CFTimeInterval = 0
    var accessibilityElementsDirty = false
    var dispatched: [KeyTaoKeyCommand] = []
    func setNeedsDisplay() {}
    func setNeedsDisplay(_ rect: CGRect) {}
    func layoutKeyGlass() {}
    func keyDrawingBounds(_ rect: CGRect) -> CGRect { rect }
    func bubbleDrawingBounds(_ rect: CGRect) -> CGRect { rect }
    func keyPreviewRect(for key: KeyRect) -> CGRect { key.rect }
    func previewText(for touch: ActiveTouch) -> String? { nil }
    func invalidateKeyTouchFeedback(_ touch: ActiveTouch) {}
    func updateAlternateSelection(identifier: ObjectIdentifier, at point: CGPoint) {}
    func alternateIndex(in panel: inout AlternatePanel, at point: CGPoint) -> Int? { nil }
    func handleBackspaceDrag(identifier: ObjectIdentifier, at point: CGPoint) -> Bool { false }
    func handleBackspaceRelease(for touch: ActiveTouch, at point: CGPoint) -> Bool { false }
    func handleSpaceCursorDrag(identifier: ObjectIdentifier, at point: CGPoint) -> Bool { false }
    func backspaceGestureMode() -> KeyTaoBackspaceGestureMode { .immediate }
    func settleBackspaceDeletionPreview() {}
    func isVisibleKey(_ key: KeyRect, at point: CGPoint) -> Bool { true }
    func canRetargetKey(_ key: KeyRect) -> Bool { true }
    func hitKeyIndex(at point: CGPoint) -> Int? {
        guard point.x >= 0, point.y >= 0, point.x <= 200, point.y <= 180 else { return nil }
        if let exact = keyHitLayout.firstIndex(where: { $0.rect.contains(point) }) {
            return exact
        }
        var best: (index: Int, distSq: CGFloat)?
        for (index, key) in keyRects.enumerated() {
            let dx = max(key.rect.minX - point.x, max(0, point.x - key.rect.maxX))
            let dy = max(key.rect.minY - point.y, max(0, point.y - key.rect.maxY))
            let distSq = dx * dx + dy * dy
            if best == nil || distSq < best!.distSq {
                best = (index, distSq)
            }
        }
        return best?.index
    }
    func activateStackItem(_ item: Int) {}
    func isConfirmationCommand(_ command: KeyTaoKeyCommand) -> Bool { false }
    func performSelectionFeedback(playSound: Bool) {}
    func performMediumFeedback(playSound: Bool) {}
    func dispatchKeyCommand(_ command: KeyTaoKeyCommand) { dispatched.append(command) }
    func recordRuntimeDisplayFrame(_ timestamp: CFTimeInterval, previous: CFTimeInterval) {}
    func invalidateLayoutAndDisplay() {}
    func update(state: KeyTaoImeState) { self.state = state }
    func resolveCommand(_ key: TouchKeySpec, deltaX: CGFloat = 0, deltaY: CGFloat, rect: CGRect? = nil, releaseY: CGFloat? = nil) -> KeyTaoKeyCommand? { applyShift(key.command) }
    func horizontalSwipeEnabled(_ key: TouchKeySpec) -> Bool { false }
    func actionForMode(_ key: TouchKeySpec) -> KeyTaoKeyCommand { key.command }
    func isBackspaceKey(_ key: TouchKeySpec) -> Bool { key.command.type == KeyTaoCommandType.backspace }
    func isSpaceKey(_ key: TouchKeySpec) -> Bool { false }
    func usesSelectionBackspaceGesture() -> Bool { false }
    func stackIndex(in rect: CGRect, count: Int, y: CGFloat) -> Int { 0 }
    func stackLayout(_ key: KeyRect) -> KeyTaoSymbolStackLayout {
        KeyTaoSymbolStackLayout(height: key.rect.height, count: key.spec.stack?.count ?? 0, requested: nil, gap: 0)
    }
    func soundSlot(for key: TouchKeySpec) -> Int { 0 }
    func performPressFeedback(slot: Int = 0) {}
    func backspaceGestureCommand(_ action: String, count: Int = 1) -> KeyTaoKeyCommand { .input(action) }
    func scheduleBackspaceRepeat(for identifier: ObjectIdentifier) {}
    func scheduleLongPressIfNeeded(for identifier: ObjectIdentifier) { longPressPending.insert(identifier) }
    func stopLongPressAndRepeat(for identifier: ObjectIdentifier) { longPressPending.remove(identifier) }
    func resetKeyboardScroll() {}
    func clearClipboardSuggestion(consume: Bool = true) {}
    func clearActiveTouches() {
        _ = activeTouches.removeAll()
        _ = chordTouches.releaseAll()
        pointerSlotsByTouchIdentifier.removeAll()
        candidateGestureTouchIdentifier = nil
        longPressPending.removeAll()
    }
    func lift(_ identifier: ObjectIdentifier) -> String? {
        guard let touch = activeTouches.finish(identifier, resolving: { $0 }).first else { return nil }
        if let event = chordTouches.end(identifier) {
            delegate?.keyboardView(self, didTriggerChordKey: event)
            return nil
        }
        let command = applyShift(touch.key.spec.command)
        clearOneShotShift(after: command)
        return command.value
    }
}
struct ContextEngine {
    var nativeReady = true
    func reset() -> KeyTaoImeState { .empty }
}
struct ContextResetTracker {
    var resetCount = 0
    mutating func reset() { resetCount += 1 }
}
struct KeyTaoHostTraits {
    var forcedLayer: String? = nil
    init(proxy: Int) {}
}
final class ContextResetHarness {
    var keyboardView: KeyTaoIOSKeyboardView?
    var resettingInputContext = false
    var inputContextGeneration: UInt64 = 0
    var inputDocumentIdentifier: UUID?
    var queuedCommands: [Int] = []
    var pendingHostActions: [() -> Void] = []
    var hostClearPending = false
    var hostInsertSettling = false
    var pendingHostInsert: (text: String, document: UUID)? = nil
    var backspaceGestureComposing = false
    var backspaceRestoreStack: [Int] = []
    var editUndoStack: [Int] = []
    var editRedoStack: [Int] = []
    func closeAiPanel() {}
    func closeWordCard(clearComposition: Bool = true) {}
    func resetHandwritingForContextChange() {}
    var doubleSpacePeriodTracker = ContextResetTracker()
    var lastCommittedText: String?
    var textDocumentProxy = 0
    var engine = ContextEngine()
    var currentState = KeyTaoImeState.empty
    var cancelBackspaceSelectionCount = 0
    var invalidateCloudCount = 0
    func releaseMemoryIfNeeded() {}
    func currentDocumentIdentifier() -> UUID? { nil }
    func cancelBackspaceSelection() { cancelBackspaceSelectionCount += 1 }
    func resetClipboardState() {}
    func scheduleHostMarkedText(in context: (generation: UInt64, document: UUID?)? = nil) {}
    func flushPendingHostInsert(allowDuringSearch: Bool = false) {}
    func clearHostMarkedText() {}
    func invalidateCloudPredictionContext() { invalidateCloudCount += 1 }
    func updateKeyboardState() { keyboardView?.update(state: currentState) }
}

expect(KeyTaoIOSAiSource.latestSentence("上一句。  这一句！  ") == "这一句！  ", "AI replacement must keep exact suffix")
expect(KeyTaoIOSAiSource.latestSentence("First.\n👩‍💻 ok?") == "👩‍💻 ok?", "AI replacement must keep grapheme clusters")
expect(KeyTaoIOSAiSource.latestSentence("\n  ").isEmpty, "AI must skip whitespace-only input")

for resetNavigation in [false, true] {
    let view = KeyTaoIOSKeyboardView()
    let reset = ContextResetHarness()
    reset.keyboardView = view
    view.beginKeyTouch(identifier: firstIdentifier, key: KeyRect(spec: TouchKeySpec(command: .input("a"))), keyIndex: 0, point: .zero)
    view.pointerSlotsByTouchIdentifier[firstIdentifier] = 0
    view.candidateGestureTouchIdentifier = secondIdentifier
    reset.resetInputContextCaches(resetNavigation: resetNavigation)
    expect(view.activeTouches[firstIdentifier] != nil, "host change must preserve a held ordinary key, including document changes")
    expect(view.longPressPending.contains(firstIdentifier), "host change must preserve the ordinary key's long-press timer")
    expect(view.pointerSlotsByTouchIdentifier[firstIdentifier] == 0, "host change must preserve ordinary bounce pointer slots")
    expect(view.candidateGestureTouchIdentifier == secondIdentifier, "host change must preserve candidate gesture ownership")
    expect(view.lift(firstIdentifier) == "a", "ordinary letter held across a host change must still commit on lift")
}

let resetChordView = KeyTaoIOSKeyboardView()
let resetChord = ContextResetHarness()
resetChord.keyboardView = resetChordView
resetChordView.state.chordComposer = true
resetChordView.beginKeyTouch(identifier: firstIdentifier, key: KeyRect(spec: TouchKeySpec(command: .input("d"))), keyIndex: 0, point: .zero)
resetChord.resetInputContextCaches(resetNavigation: true)
expect(resetChordView.delegate?.events == [chordEvent(100), chordEvent(100, released: true)], "context reset must still release every held chord key")
expect(resetChordView.lift(firstIdentifier) == nil, "context reset must not emit a cancelled chord as a tap")

// Same-field host callback while a code is open preserves held chords, queued keys,
// open code and candidates, while clearing caret-bound caches.
do {
    let view = KeyTaoIOSKeyboardView()
    let reset = ContextResetHarness()
    reset.keyboardView = view
    view.state.chordComposer = true
    var composing = KeyTaoImeState.empty
    composing.preedit = "w"
    composing.candidates = [KeyTaoCandidate(text: "我", comment: nil)]
    reset.currentState = composing
    reset.queuedCommands = [1, 2]
    reset.editUndoStack = [10]
    reset.editRedoStack = [20]
    reset.backspaceRestoreStack = [30]
    reset.lastCommittedText = "你好"
    view.beginKeyTouch(identifier: firstIdentifier, key: KeyRect(spec: TouchKeySpec(command: .input("d"))), keyIndex: 0, point: .zero)
    reset.resetInputContextCaches(resetNavigation: false, preserveComposition: true)
    expect(reset.currentState.preedit == "w", "same-field callback keeps open code")
    expect(reset.currentState.candidates.map(\.text) == ["我"], "same-field callback keeps candidates")
    expect(reset.queuedCommands == [1, 2], "same-field callback keeps queued key presses")
    expect(view.delegate?.events == [chordEvent(100)], "same-field callback keeps held chord keys pressed")
    expect(reset.editUndoStack.isEmpty && reset.editRedoStack.isEmpty, "same-field callback clears undo and redo stacks")
    expect(reset.backspaceRestoreStack.isEmpty, "same-field callback clears backspace restore stack")
    expect(reset.lastCommittedText == "你好", "same-field callback keeps the text to repeat")
    expect(reset.doubleSpacePeriodTracker.resetCount == 1, "same-field callback resets double-space tracker")
    expect(reset.invalidateCloudCount == 1, "same-field callback clears cloud prediction context")
    expect(reset.cancelBackspaceSelectionCount == 1, "same-field callback cancels open backspace selection")
    expect(view.lift(firstIdentifier) == nil, "held chord still finishes as a chord release on lift")
    expect(view.delegate?.events == [chordEvent(100), chordEvent(100, released: true)], "held chord releases normally after same-field callback")
}

// Immediate-mode Backspace touch sends "end" on release and on cancel so backspaceGestureComposing never sticks.
do {
    let view = KeyTaoIOSKeyboardView()
    let bsKey = KeyRect(spec: TouchKeySpec(command: KeyTaoKeyCommand(type: KeyTaoCommandType.backspace, value: nil, fallbackValue: nil)))
    view.beginKeyTouch(identifier: firstIdentifier, key: bsKey, keyIndex: 0, point: .zero)
    view.finishKeyTouch(identifier: firstIdentifier, point: .zero)
    expect(view.delegate?.commands.last?.value == "end", "immediate-mode Backspace release must end the backspace gesture")

    view.delegate?.commands.removeAll()
    view.beginKeyTouch(identifier: secondIdentifier, key: bsKey, keyIndex: 0, point: .zero)
    view.cancelActiveTouch(secondIdentifier)
    expect(view.delegate?.commands.last?.value == "end", "immediate-mode Backspace cancel must end the backspace gesture")
}

for type in [KeyTaoCommandType.input, KeyTaoCommandType.rimeInput] {
    for shift in [KeyTaoShiftState.once, .locked] {
        let view = KeyTaoIOSKeyboardView()
        view.state.chordComposer = true
        view.shiftState = shift
        let key = KeyRect(spec: TouchKeySpec(command: KeyTaoKeyCommand(type: type, value: "d", fallbackValue: nil)))
        view.beginKeyTouch(identifier: firstIdentifier, key: key, keyIndex: 0, point: .zero)
        expect(view.delegate?.events.isEmpty == true, "shifted letters must use the normal path because chord_composer rejects uppercase")
        expect(view.lift(firstIdentifier) == "D", "shifted chord-schema letters must preserve uppercase normal input")
        expect(view.shiftState == (shift == .once ? .off : .locked), "one-shot shift must clear and caps lock must remain")
        if shift == .once {
            view.beginKeyTouch(identifier: secondIdentifier, key: key, keyIndex: 0, point: .zero)
            expect(view.delegate?.events == [chordEvent(100)], "the letter after one-shot shift must resume lowercase chord input")
            _ = view.lift(secondIdentifier)
            expect(view.delegate?.events.last == chordEvent(100, released: true), "the resumed lowercase chord must release normally")
        }
    }
}

let englishTouchView = KeyTaoIOSKeyboardView()
englishTouchView.state.chordComposer = true
englishTouchView.state.asciiMode = true
englishTouchView.beginKeyTouch(identifier: firstIdentifier, key: KeyRect(spec: TouchKeySpec(command: .input("d"))), keyIndex: 0, point: .zero)
expect(englishTouchView.delegate?.events.isEmpty == true, "English input must keep chord-schema letters on the normal touch path")
expect(englishTouchView.lift(firstIdentifier) == "d", "an English chord-schema tap must still type its letter")

let shiftFallbackView = KeyTaoIOSKeyboardView()
shiftFallbackView.state.chordComposer = true
shiftFallbackView.shiftState = .once
let rimeLetter = KeyTaoKeyCommand(type: KeyTaoCommandType.rimeInput, value: "d", fallbackValue: "d")
expect(shiftFallbackView.applyShift(rimeLetter).fallbackValue == "D", "rejected shifted Rime letters must preserve uppercase fallback")
let rimeMappedLetter = KeyTaoKeyCommand(type: KeyTaoCommandType.rimeInput, value: "d", fallbackValue: "中")
expect(shiftFallbackView.applyShift(rimeMappedLetter).fallbackValue == "中", "Shift must preserve a declared non-Latin fallback")
shiftFallbackView.state.chordComposer = false
expect(shiftFallbackView.applyShift(rimeLetter) == rimeLetter, "non-chord Rime-input Shift behavior must remain unchanged")
shiftFallbackView.clearOneShotShift(after: rimeLetter)
expect(shiftFallbackView.shiftState == .once, "non-chord Rime-input commands must retain the existing Shift policy")

struct ChordGateEngine { var nativeReady = true }
struct ChordGateHostTraits { var bypassesRime = false }
final class ChordGateHarness {
    var inputAvailable = true
    var engine = ChordGateEngine()
    var runtimeStarting = false
    var currentState = KeyTaoImeState.empty
    var hostTraits = ChordGateHostTraits()
    var wordCardModel = KeyTaoWordCardModel()
    var englishSchemaID: String?
    var currentRimeSchemaID: String?
    var onRefresh: () -> Void = {}
    func refreshInputDocumentIfNeeded() -> Bool {
        onRefresh()
        return false
    }
    func handleVoiceUserInteraction() {}
}

let gate = ChordGateHarness()
gate.currentState.chordComposer = true
_ = chordTouches.begin(0, text: "d", enabled: true)
gate.onRefresh = { _ = chordTouches.releaseAll() }
expect(gate.keyboardViewWillBeginChord(KeyTaoIOSKeyboardView()), "a refreshed ready document must accept its first down")
expect(!chordTouches.contains(0), "refresh must release the old document's held keys before the new down")
expect(chordTouches.begin(1, text: "k", enabled: true) == chordEvent(107), "the new document's first press must survive refresh")
expect(chordTouches.end(1) == chordEvent(107, released: true), "the new document's first press must still have a release")
gate.onRefresh = {}
gate.inputAvailable = false
expect(!gate.keyboardViewWillBeginChord(KeyTaoIOSKeyboardView()), "unavailable input must retain the ordinary tap recovery path")
gate.inputAvailable = true
gate.engine.nativeReady = false
expect(!gate.keyboardViewWillBeginChord(KeyTaoIOSKeyboardView()), "a reclaimed runtime must not receive a chord press")
gate.engine.nativeReady = true
gate.runtimeStarting = true
expect(!gate.keyboardViewWillBeginChord(KeyTaoIOSKeyboardView()), "startup must retain ordinary tap queuing")
gate.runtimeStarting = false
gate.currentState.asciiMode = true
expect(!gate.keyboardViewWillBeginChord(KeyTaoIOSKeyboardView()), "refreshed ASCII mode must retain ordinary taps")
gate.currentState.asciiMode = false
gate.englishSchemaID = "english"
gate.currentState.schemaId = "english"
expect(!gate.keyboardViewWillBeginChord(KeyTaoIOSKeyboardView()), "an English schema must retain ordinary taps")
gate.currentState.schemaId = ""
gate.currentRimeSchemaID = "english"
expect(!gate.keyboardViewWillBeginChord(KeyTaoIOSKeyboardView()), "the cached English schema must retain ordinary taps during an empty state")
gate.currentRimeSchemaID = "chinese"
expect(gate.keyboardViewWillBeginChord(KeyTaoIOSKeyboardView()), "the Chinese chord schema must accept presses after leaving English")
gate.currentState.chordComposer = false
expect(!gate.keyboardViewWillBeginChord(KeyTaoIOSKeyboardView()), "a refreshed non-chord schema must retain ordinary taps")
gate.currentState.chordComposer = true
gate.hostTraits.bypassesRime = true
expect(!gate.keyboardViewWillBeginChord(KeyTaoIOSKeyboardView()), "a refreshed direct-input host must retain ordinary taps")


// Press-state release: whatever drawKeyboard would draw pressed must be cleared once every finger is up.
func pressKey(_ label: String, _ x: CGFloat, _ y: CGFloat, type: String = KeyTaoCommandType.input, stack: [Int]? = nil) -> KeyRect {
    KeyRect(spec: TouchKeySpec(command: KeyTaoKeyCommand(type: type, value: label, fallbackValue: nil), stack: stack),
            rect: CGRect(x: x, y: y, width: 40, height: 46))
}
let pressLayout = [
    pressKey("q", 0, 0), pressKey("w", 44, 0), pressKey("e", 88, 0),
    pressKey("a", 0, 56), pressKey("s", 44, 56), pressKey("d", 88, 56),
    pressKey("shift", 0, 112, type: KeyTaoCommandType.shift), pressKey("z", 44, 112),
    pressKey("enter", 88, 112, type: KeyTaoCommandType.enter), pressKey("stack", 132, 56, stack: [1, 2, 3]),
]
var pressClock: CFTimeInterval = 1_000
func pumpPress(_ view: KeyTaoIOSKeyboardView, frames: Int) {
    for _ in 0..<frames {
        guard let link = view.keyPressDisplayLink else { return }
        pressClock += 1.0 / 60
        link.timestamp = pressClock
        view.stepKeyPressAnimations(link)
    }
}
func drawnPressed(_ view: KeyTaoIOSKeyboardView) -> [String] {
    view.keyRects.indices.filter { index in
        view.keyPressProgress(for: index, pressed: view.activeTouchState(forKeyAt: index, in: view.activeTouches.values).pressed) > 0
    }.map { view.keyRects[$0].spec.command.value ?? "?" }
}
enum PressStep {
    case down(NSObject, CGFloat, CGFloat)
    case move(NSObject, CGFloat, CGFloat)
    case up(NSObject, CGFloat, CGFloat)
    case cancel(NSObject)
    case threshold(CGFloat)
    case layout([KeyRect])
}
func runPress(_ steps: [PressStep], framesBetween: Int) -> [String] {
    let view = KeyTaoIOSKeyboardView()
    view.keyRects = pressLayout
    for step in steps {
        switch step {
        case let .down(touch, x, y):
            let point = CGPoint(x: x, y: y)
            if let index = view.keyHitLayout.firstIndex(where: { $0.rect.contains(point) }) {
                view.beginKeyTouch(identifier: ObjectIdentifier(touch), key: view.keyRects[index], keyIndex: index, point: point)
            }
        case let .move(touch, x, y):
            view.updateKeyTouchMove(identifier: ObjectIdentifier(touch), point: CGPoint(x: x, y: y))
        case let .up(touch, x, y):
            view.finishKeyTouch(identifier: ObjectIdentifier(touch), point: CGPoint(x: x, y: y))
        case let .cancel(touch):
            view.cancelActiveTouch(ObjectIdentifier(touch))
        case let .threshold(value):
            view.config.swipeThresholdDp = value
        case let .layout(keys):
            view.keyRects = keys
        }
        pumpPress(view, frames: framesBetween)
    }
    pumpPress(view, frames: 600)
    expect(view.keyPressDisplayLink == nil, "press animation link must stop once every key settles")
    return drawnPressed(view)
}
let finger1 = NSObject()
let finger2 = NSObject()
let pressScenarios: [(String, [PressStep])] = [
    ("letter slides into empty space", [.down(finger1, 108, 79), .move(finger1, 180, 79), .move(finger1, 220, 79), .up(finger1, 220, 79)]),
    ("letter slides onto the next letter", [.down(finger1, 20, 79), .move(finger1, 50, 79), .move(finger1, 64, 79), .up(finger1, 64, 79)]),
    ("letter slides above the keyboard", [.down(finger1, 20, 79), .move(finger1, 20, 30), .move(finger1, 20, -200), .up(finger1, 20, -200)]),
    ("letter slides left off the keyboard", [.down(finger1, 20, 79), .move(finger1, -60, 79), .up(finger1, -60, 79)]),
    ("letter slides below the keyboard", [.down(finger1, 64, 135), .move(finger1, 64, 300), .up(finger1, 64, 300)]),
    ("letter slides up into the row above and beyond the swipe threshold",
     [.down(finger1, 20, 58), .move(finger1, 20, 40), .move(finger1, 20, 10), .up(finger1, 20, 10)]),
    ("letter retargets sideways then drifts past the swipe threshold",
     [.down(finger1, 20, 79), .move(finger1, 64, 79), .move(finger1, 64, 40), .up(finger1, 64, 40)]),
    ("small swipe threshold: sideways slide with vertical drift",
     [.threshold(12), .down(finger1, 20, 79), .move(finger1, 64, 79), .move(finger1, 64, 92), .up(finger1, 64, 92)]),
    ("retarget then threshold revert then cancel",
     [.down(finger1, 20, 79), .move(finger1, 64, 79), .move(finger1, 64, 40), .cancel(finger1)]),
    ("function key slides off sideways onto a letter", [.down(finger1, 20, 135), .move(finger1, 64, 135), .up(finger1, 64, 135)]),
    ("function key slides above the keyboard", [.down(finger1, 108, 135), .move(finger1, 108, -100), .up(finger1, 108, -100)]),
    ("stack key drags off", [.down(finger1, 152, 79), .move(finger1, 152, 200), .move(finger1, 220, 79), .up(finger1, 220, 79)]),
    ("rollover: second finger holds the retarget key, first lifts last",
     [.down(finger2, 64, 79), .down(finger1, 20, 79), .move(finger1, 64, 79), .move(finger1, 64, 40),
      .up(finger2, 64, 79), .up(finger1, 64, 40)]),
    ("rollover: first finger slides off and lifts before the second",
     [.down(finger1, 20, 79), .down(finger2, 64, 79), .move(finger1, -60, 79), .up(finger1, -60, 79), .up(finger2, 64, 79)]),
    ("rollover: first finger retargets, reverts and lifts while the second holds",
     [.down(finger2, 108, 79), .down(finger1, 20, 79), .move(finger1, 64, 79), .move(finger1, 64, 40),
      .up(finger1, 64, 40), .up(finger2, 108, 79)]),
]
for reduceMotion in [false, true] {
    UIAccessibility.isReduceMotionEnabled = reduceMotion
    for framesBetween in [0, 1, 100] {
        for (name, steps) in pressScenarios {
            let stuck = runPress(steps, framesBetween: framesBetween)
            expect(stuck.isEmpty, "\(name) (reduceMotion=\(reduceMotion), frames=\(framesBetween)): still drawn pressed \(stuck)")
        }
    }
}
UIAccessibility.isReduceMotionEnabled = false
let stuckAfterLayoutShrink = runPress([
    .down(finger1, 64, 135), .layout(Array(pressLayout.prefix(6))), .up(finger1, 64, 135),
    .layout(pressLayout), // Restore the layout to expose a stale press at the old index.
], framesBetween: 100)
expect(stuckAfterLayoutShrink.isEmpty, "H3: key released outside the shorter layout is still drawn pressed \(stuckAfterLayoutShrink)")

// Tapping in a column gap or row gap commits the pressed key; sliding far off cancels.
do {
    let view = KeyTaoIOSKeyboardView()
    view.keyRects = pressLayout
    let gapPoint = CGPoint(x: 41.5, y: 20) // between q (0..40) and w (44..84), nearer q
    let tok = NSObject()
    let id = ObjectIdentifier(tok)
    if let idx = view.hitKeyIndex(at: gapPoint) {
        view.beginKeyTouch(identifier: id, key: view.keyRects[idx], keyIndex: idx, point: gapPoint)
        view.finishKeyTouch(identifier: id, point: gapPoint)
    }
    expect(view.dispatched.last?.value == "q", "gap tap between q and w must commit q")

    view.dispatched.removeAll()
    let tok2 = NSObject()
    let id2 = ObjectIdentifier(tok2)
    view.beginKeyTouch(identifier: id2, key: view.keyRects[6], keyIndex: 6, point: CGPoint(x: 20, y: 135))
    view.updateKeyTouchMove(identifier: id2, point: CGPoint(x: 64, y: 135))
    view.finishKeyTouch(identifier: id2, point: CGPoint(x: 64, y: 135))
    expect(view.dispatched.isEmpty, "function key sliding sideways onto another key must still cancel")
}

if failures.isEmpty {
    print("touch rollover tests passed (\(assertions) assertions)")
} else {
    for failure in failures {
        FileHandle.standardError.write(Data("FAIL \(failure)\n".utf8))
    }
    exit(1)
}
