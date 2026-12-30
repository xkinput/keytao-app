import Cocoa
import InputMethodKit
import Carbon
import CKeytaoCore

final class FakeTextClient: NSObject, IMKTextInput {
    let id: Int
    var inserted: [String] = []
    var marked = ""
    var onInsert: (() -> Void)?

    init(id: Int) {
        self.id = id
        super.init()
    }

    func insertText(_ string: Any!, replacementRange: NSRange) {
        if let s = string as? String {
            inserted.append(s)
        } else if let attr = string as? NSAttributedString {
            inserted.append(attr.string)
        }
        onInsert?()
    }

    func setMarkedText(_ string: Any!, selectionRange: NSRange, replacementRange: NSRange) {
        if let s = string as? String {
            marked = s
        } else if let attr = string as? NSAttributedString {
            marked = attr.string
        } else {
            marked = ""
        }
    }

    func selectedRange() -> NSRange { NSRange(location: 0, length: 0) }
    func markedRange() -> NSRange {
        marked.isEmpty
            ? NSRange(location: NSNotFound, length: 0)
            : NSRange(location: 0, length: marked.utf16.count)
    }
    func attributedSubstring(from range: NSRange) -> NSAttributedString! { nil }
    func length() -> Int { 0 }
    func characterIndex(
        for point: NSPoint,
        tracking mappingMode: IMKLocationToOffsetMappingMode,
        inMarkedRange: UnsafeMutablePointer<ObjCBool>!
    ) -> Int { 0 }
    func attributes(
        forCharacterIndex index: Int,
        lineHeightRectangle lineRect: UnsafeMutablePointer<NSRect>!
    ) -> [AnyHashable: Any]! {
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        lineRect.pointee = NSRect(x: screen.minX + 200, y: screen.minY + 400, width: 2, height: 20)
        return [:]
    }
    func validAttributesForMarkedText() -> [Any]! { [] }
    func overrideKeyboard(withKeyboardNamed keyboardUniqueName: String!) {}
    func selectMode(_ modeIdentifier: String!) {}
    func supportsUnicode() -> Bool { true }
    func bundleIdentifier() -> String! { "ink.rea.test.client.\(id)" }
    func windowLevel() -> CGWindowLevel { 0 }
    func supportsProperty(_ property: TSMDocumentPropertyTag) -> Bool { false }
    func uniqueClientIdentifierString() -> String! { "test-client-\(id)" }
    func string(from range: NSRange, actualRange: NSRangePointer!) -> String! { "" }
    func firstRect(forCharacterRange aRange: NSRange, actualRange: NSRangePointer!) -> NSRect {
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return NSRect(x: screen.minX + 200, y: screen.minY + 400, width: 2, height: 20)
    }
}

func makeKeyDown(_ ch: String, keyCode: UInt16) -> NSEvent {
    NSEvent.keyEvent(
        with: .keyDown,
        location: .zero,
        modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: 0,
        context: nil,
        characters: ch,
        charactersIgnoringModifiers: ch,
        isARepeat: false,
        keyCode: keyCode
    )!
}

func pump(_ seconds: TimeInterval) {
    RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

if CommandLine.arguments.dropFirst().first == "--deploy" {
    keytao_run_deploy_child_main()
    exit(0)
}

let userDir = ProcessInfo.processInfo.environment["KEYTAO_RIME_USER_DATA_DIR"]!
let sharedDir = ProcessInfo.processInfo.environment["KEYTAO_RIME_SHARED_DATA_DIR"]!
guard keytao_init(userDir, sharedDir) else {
    fputs("FAIL: keytao_init failed\n", stderr)
    exit(1)
}
KeyTaoRuntime.shared.start()
pump(0.1)

var keepAlive: [(KeyTaoInputController, FakeTextClient)] = []

func cycleFiveOtherDocuments(startID: Int) {
    for i in startID..<(startID + 5) {
        let client = FakeTextClient(id: i)
        let ctrl = KeyTaoInputController(server: nil, delegate: nil, client: nil)!
        ctrl.activateServer(client)
        _ = ctrl.handle(makeKeyDown("f", keyCode: 3), client: client)
        ctrl.deactivateServer(client)
        keepAlive.append((ctrl, client))
    }
    pump(0.25)
}

// Control: a normally deactivated controller is evicted after 5 newer inactive
// controllers, so its Rime session (and commit_history for `z`) is released.
let normalClient = FakeTextClient(id: 1)
let normalCtrl = KeyTaoInputController(server: nil, delegate: nil, client: nil)!
normalCtrl.activateServer(normalClient)
_ = normalCtrl.handle(makeKeyDown("f", keyCode: 3), client: normalClient)
normalCtrl.deactivateServer(normalClient)
keepAlive.append((normalCtrl, normalClient))

cycleFiveOtherDocuments(startID: 10)

normalClient.inserted.removeAll()
normalCtrl.activateServer(normalClient)
_ = normalCtrl.handle(makeKeyDown("z", keyCode: 6), client: normalClient)
_ = normalCtrl.handle(makeKeyDown(" ", keyCode: 49), client: normalClient)
let controlResult = normalClient.inserted.joined()
normalCtrl.deactivateServer(normalClient)
guard controlResult == "中文" else {
    fputs("FAIL: control eviction check expected '中文', got '\(controlResult)'\n", stderr)
    exit(1)
}

// Fault: when a host's `insertText` synchronously re-enters `commitComposition`
// during `deactivateServer`, `inputContextGeneration` advances and `deactivateServer`
// returns early BEFORE `retainInactiveSessionOrEvictOldest()`, leaking the
// deactivated controller's session outside the 4-slot LRU indefinitely.
let reentrantClient = FakeTextClient(id: 2)
let reentrantCtrl = KeyTaoInputController(server: nil, delegate: nil, client: nil)!
reentrantCtrl.activateServer(reentrantClient)
_ = reentrantCtrl.handle(makeKeyDown("f", keyCode: 3), client: reentrantClient)
var reentered = false
reentrantClient.onInsert = { [weak reentrantCtrl, weak reentrantClient] in
    guard !reentered, let reentrantCtrl, let reentrantClient else { return }
    reentered = true
    reentrantCtrl.commitComposition(reentrantClient)
}
reentrantCtrl.deactivateServer(reentrantClient)
reentrantClient.onInsert = nil
keepAlive.append((reentrantCtrl, reentrantClient))

guard reentered else {
    fputs("FAIL: test setup did not trigger reentrant commitComposition\n", stderr)
    exit(1)
}

cycleFiveOtherDocuments(startID: 20)

reentrantClient.inserted.removeAll()
reentrantCtrl.activateServer(reentrantClient)
_ = reentrantCtrl.handle(makeKeyDown("z", keyCode: 6), client: reentrantClient)
_ = reentrantCtrl.handle(makeKeyDown(" ", keyCode: 49), client: reentrantClient)
let reentrantResult = reentrantClient.inserted.joined()
reentrantCtrl.deactivateServer(reentrantClient)

guard reentrantResult == "中文" else {
    fputs(
        "FAIL: controller deactivated with reentrant commitComposition leaked its Rime session outside the 4-slot LRU (expected evicted '中文', got retained session history '\(reentrantResult)')\n",
        stderr
    )
    exit(1)
}

print("session eviction reentrant tests passed")
withExtendedLifetime(keepAlive) {}
