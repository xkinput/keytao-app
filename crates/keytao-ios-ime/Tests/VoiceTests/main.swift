import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers
import CKeytaoCore

// MARK: - Minimal C FFI stubs for Catalyst test host

private var stubThemeJSON = ""
private var stubKeyboardJSON = ""

@_cdecl("keytao_resolve_theme_json_with_system_scheme")
func keytao_resolve_theme_json_with_system_scheme(_: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    strdup(stubThemeJSON)
}

@_cdecl("keytao_resolve_keyboard_json")
func keytao_resolve_keyboard_json(_: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    strdup(stubKeyboardJSON)
}

@_cdecl("keytao_free_string")
func keytao_free_string(_ ptr: UnsafeMutablePointer<CChar>?) {
    free(ptr)
}

@_cdecl("keytao_utf16_offset_from_chars")
func keytao_utf16_offset_from_chars(_ text: UnsafePointer<CChar>?, _ chars: UInt) -> UInt {
    guard let text else { return 0 }
    let s = String(cString: text)
    return UInt(String(s.prefix(Int(chars))).utf16.count)
}

// MARK: - Test harness

private var passed = 0
private var failed = 0

private func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
    if condition() {
        passed += 1
    } else {
        failed += 1
        fputs("FAIL [line \(line)]: \(message)\n", stderr)
    }
}

private func makeTempDir(_ label: String) -> URL {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("keytao-ios-voice-test-\(label)-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

// MARK: - Fake UITextDocumentProxy, Fake Store, Fake Clock

private enum ProxyCall: Equatable {
    case setMarkedText(String, NSRange)
    case unmarkText
    case insertText(String)
}

private final class FakeTextDocumentProxy: KeyTaoVoiceTextProxy {
    private(set) var committedText: String = ""
    private(set) var markedText: String? = nil
    private(set) var calls: [ProxyCall] = []

    var renderedDocument: String {
        committedText + (markedText ?? "")
    }

    func setMarkedText(_ markedText: String, selectedRange: NSRange) {
        calls.append(.setMarkedText(markedText, selectedRange))
        self.markedText = markedText
    }

    func unmarkText() {
        calls.append(.unmarkText)
        if let marked = markedText {
            committedText += marked
            markedText = nil
        }
    }

    func insertText(_ text: String) {
        calls.append(.insertText(text))
        markedText = nil
        committedText += text
    }
}

private final class FakeClock {
    var now: Double
    init(_ start: Double = 1_000.0) { self.now = start }
    func advance(by seconds: Double) { now += seconds }
}

private final class FakeVoiceStore: KeyTaoVoiceStoreAccess {
    var state: KeyTaoVoiceState?
    var command: KeyTaoVoiceCommand?
    var binding: KeyTaoVoiceBinding?
    var writtenCommands: [KeyTaoVoiceCommand] = []
    var claimedIds: [String: Double] = [:]
    private(set) var stateReadCount = 0
    private(set) var commandReadCount = 0

    func readState() -> KeyTaoVoiceState? {
        stateReadCount += 1
        return state
    }

    func readCommand() -> KeyTaoVoiceCommand? {
        commandReadCount += 1
        return command
    }

    func writeCommand(_ command: KeyTaoVoiceCommand) throws {
        self.command = command
        writtenCommands.append(command)
    }

    func readBinding() -> KeyTaoVoiceBinding? {
        binding
    }

    func writeBinding(_ binding: KeyTaoVoiceBinding) throws {
        self.binding = binding
    }

    func removeBinding() {
        binding = nil
    }

    func nextSeededCommandSeq() -> UInt64 {
        (command?.seq ?? 0) + 1
    }

    func claimCommit(dictationId: String, now: Double) -> Bool {
        guard !dictationId.isEmpty else { return false }
        if claimedIds[dictationId] != nil {
            return false
        }
        claimedIds[dictationId] = now
        return true
    }

    func isCommitted(dictationId: String) -> Bool {
        guard !dictationId.isEmpty else { return false }
        return claimedIds[dictationId] != nil
    }

    func resetReadCounts() {
        stateReadCount = 0
        commandReadCount = 0
    }
}

private let sampleModel = KeyTaoVoiceInstalledModel(
    path: "/var/mobile/Containers/Shared/AppGroup/TEST/speech-models/sensevoice-small/2026-12-29/sensevoice-small-q8.gguf",
    version: "2026-12-29"
)

// MARK: - 1. Text Rules Tests

private func testAdoptRunningAndFinishedReplacesOldTextWithoutDoubling() {
    let store = FakeVoiceStore()
    let lease = KeyTaoVoiceLeaseCoordinator()
    let clock = FakeClock(2_000)
    let docA = UUID()
    let proxy = FakeTextDocumentProxy()

    // Old instance marks "你好" in docA, then gets deactivated/killed.
    lease.activate(instanceId: "kb-old")
    lease.bindNoJump(dictationId: "d-run", documentId: docA)
    let oldSync = KeyTaoVoiceDictationSynchronizer(
        instanceId: "kb-old", store: store, lease: lease, nowProvider: { clock.now }
    )
    let r0 = oldSync.apply(
        state: KeyTaoVoiceState(seq: 1, dictationId: "d-run", phase: .listening, fixed: "你好", open: "", sessionAlive: true, heartbeat: clock.now, updatedAt: clock.now),
        proxy: proxy,
        currentDocument: docA
    )
    expect(r0.didSetMarked && proxy.renderedDocument == "你好", "old instance marked 你好")
    lease.deactivate(instanceId: "kb-old")

    // New keyboard instance appears on the same docA and adopts running dictation.
    lease.activate(instanceId: "kb-new")
    let newSync = KeyTaoVoiceDictationSynchronizer(
        instanceId: "kb-new", store: store, lease: lease, nowProvider: { clock.now }
    )
    clock.advance(by: 1)
    let r1 = newSync.apply(
        state: KeyTaoVoiceState(seq: 2, dictationId: "d-run", phase: .listening, fixed: "你好", open: "世界", sessionAlive: true, heartbeat: clock.now, updatedAt: clock.now),
        proxy: proxy,
        currentDocument: docA
    )
    expect(r1.adoptedNewDictation && r1.didSetMarked, "new instance adopted running dictation")
    expect(proxy.renderedDocument == "你好世界", "old marked text replaced without doubling, got '\(proxy.renderedDocument)'")

    clock.advance(by: 1)
    let r2 = newSync.apply(
        state: KeyTaoVoiceState(seq: 3, dictationId: "d-run", phase: .finished, fixed: "你好世界", open: "", updatedAt: clock.now),
        proxy: proxy,
        currentDocument: docA
    )
    expect(r2.didCommit && proxy.committedText == "你好世界" && proxy.markedText == nil, "adopted running dictation committed once")

    // Second scenario: new instance appears AFTER jump and dictation is already `.finished`,
    // while prior instance left residual marked text in the proxy.
    let proxy2 = FakeTextDocumentProxy()
    proxy2.setMarkedText("残余", selectedRange: NSRange(location: 2, length: 0))
    let docB = UUID()
    let jumpLease = KeyTaoVoiceLeaseCoordinator()
    let jumpStart = clock.now
    store.command = KeyTaoVoiceCommand(
        seq: 1, kind: .start, dictationId: "d-jump-fin", requestedAt: jumpStart,
        keyboardInstanceId: "kb-pre-jump", noJump: false, modelPath: sampleModel.path, modelVersion: sampleModel.version
    )
    clock.advance(by: 8)
    jumpLease.activate(instanceId: "kb-post-jump")
    let postSync = KeyTaoVoiceDictationSynchronizer(
        instanceId: "kb-post-jump", store: store, lease: jumpLease, nowProvider: { clock.now }
    )
    let r3 = postSync.apply(
        state: KeyTaoVoiceState(seq: 10, dictationId: "d-jump-fin", phase: .finished, fixed: "跳转后结果", open: "", updatedAt: clock.now - 1),
        proxy: proxy2,
        currentDocument: docB
    )
    expect(r3.didCommit && proxy2.committedText == "跳转后结果" && proxy2.markedText == nil,
           "new instance adopted finished dictation after jump and replaced residual marked text, got '\(proxy2.renderedDocument)'")
}

private func testSingleInsertAndClaimCommitAcrossProcesses() {
    let dir = makeTempDir("claim-commit")
    defer { try? FileManager.default.removeItem(at: dir) }

    // Use real file-backed KeyTaoVoiceStore to exercise flock + claims.json too.
    let realStore = KeyTaoVoiceStore(baseURL: dir)
    let doc = UUID()
    let clock = FakeClock(3_000)

    let lease1 = KeyTaoVoiceLeaseCoordinator()
    let lease2 = KeyTaoVoiceLeaseCoordinator()
    lease1.activate(instanceId: "proc-1")
    lease2.activate(instanceId: "proc-2")

    let sync1 = KeyTaoVoiceDictationSynchronizer(instanceId: "proc-1", store: realStore, lease: lease1, nowProvider: { clock.now })
    let sync2 = KeyTaoVoiceDictationSynchronizer(instanceId: "proc-2", store: realStore, lease: lease2, nowProvider: { clock.now })
    let proxy = FakeTextDocumentProxy()

    try! realStore.writeBinding(KeyTaoVoiceBinding(dictationId: "d-once", document: doc.uuidString, writtenAt: clock.now))
    let fin = KeyTaoVoiceState(seq: 5, dictationId: "d-once", phase: .finished, fixed: "只插入一次", open: "", updatedAt: clock.now)
    let a = sync1.apply(state: fin, proxy: proxy, currentDocument: doc)
    let b = sync2.apply(state: fin, proxy: proxy, currentDocument: doc)
    let c = sync1.apply(state: KeyTaoVoiceState(seq: 6, dictationId: "d-once", phase: .finished, fixed: "只插入一次", open: "", updatedAt: clock.now), proxy: proxy, currentDocument: doc)

    expect(a.didCommit && !b.didCommit && !c.didCommit, "claimCommit ensures single insert across instances and repeats")
    expect(b.ignoredReason == "already_committed" && c.ignoredReason == "already_committed", "duplicate callers see already_committed")
    expect(proxy.committedText == "只插入一次", "document contains strictly one copy, got '\(proxy.committedText)'")
}

private func testTwoLiveInstancesNeverDuplicate() {
    let store = FakeVoiceStore()
    let sharedLease = KeyTaoVoiceLeaseCoordinator()
    let clock = FakeClock(4_000)
    let doc = UUID()
    let proxy = FakeTextDocumentProxy()

    let kbA = KeyTaoVoiceDictationSynchronizer(instanceId: "kb-A", store: store, lease: sharedLease, nowProvider: { clock.now })
    let kbB = KeyTaoVoiceDictationSynchronizer(instanceId: "kb-B", store: store, lease: sharedLease, nowProvider: { clock.now })

    sharedLease.activate(instanceId: "kb-A")
    sharedLease.activate(instanceId: "kb-B")
    sharedLease.bindNoJump(dictationId: "d-two", documentId: doc, startedAt: clock.now)

    let live = KeyTaoVoiceState(seq: 1, dictationId: "d-two", phase: .listening, fixed: "双实例", open: "测试", sessionAlive: true, heartbeat: clock.now, updatedAt: clock.now)
    let rA = kbA.apply(state: live, proxy: proxy, currentDocument: doc)
    let rB = kbB.apply(state: live, proxy: proxy, currentDocument: doc)
    expect(rA.ignoredReason == "inactive_instance", "inactive live instance A blocked during listening")
    expect(rB.didSetMarked && proxy.renderedDocument == "双实例测试", "active instance B updates marked text")

    let done = KeyTaoVoiceState(seq: 2, dictationId: "d-two", phase: .finished, fixed: "双实例完成", open: "", updatedAt: clock.now + 1)
    let fA = kbA.apply(state: done, proxy: proxy, currentDocument: doc)
    let fB = kbB.apply(state: done, proxy: proxy, currentDocument: doc)
    expect(fA.ignoredReason == "inactive_instance" && fB.didCommit, "only active live instance commits")
    expect(proxy.committedText == "双实例完成", "single copy in proxy")
}

private func testOtherFieldAndJumpWindowDocumentIdentifierRules() {
    // 1. No-jump dictation belongs to its starting documentIdentifier; another field cancels and writes nothing.
    do {
        let store = FakeVoiceStore()
        let lease = KeyTaoVoiceLeaseCoordinator()
        let clock = FakeClock(5_000)
        let docA = UUID()
        let docB = UUID()
        let proxyA = FakeTextDocumentProxy()
        let proxyB = FakeTextDocumentProxy()

        store.state = KeyTaoVoiceState(seq: 1, dictationId: "old", phase: .idle, sessionAlive: true, audioReady: true, heartbeat: clock.now - 0.5, updatedAt: clock.now - 0.5)
        var notifCount = 0
        let mgr = KeyTaoVoiceSessionManager(
            instanceId: "kb-field",
            store: store,
            lease: lease,
            nowProvider: { clock.now },
            postCommandNotification: { notifCount += 1 },
            openAppURL: { _, cb in cb(true) }
        )
        let outcome = mgr.startDictation(model: sampleModel, currentDocument: docA, dictationId: "d-docA")
        expect(outcome == .startedNoJump(dictationId: "d-docA"), "started no-jump in docA")

        // Listening update in docA succeeds.
        store.state = KeyTaoVoiceState(seq: 2, dictationId: "d-docA", phase: .listening, fixed: "原输入框", open: "", sessionAlive: true, heartbeat: clock.now, updatedAt: clock.now)
        let s1 = mgr.syncFromStore(proxy: proxyA, currentDocument: docA, fieldAllowsVoice: true)
        expect(s1?.didSetMarked == true && proxyA.renderedDocument == "原输入框", "writes marked text in docA")

        // User switches to docB -> handleFieldChanged cancels without touching proxyB.
        mgr.handleFieldChanged(to: docB, fieldAllowsVoice: true, proxy: proxyB)
        expect(proxyB.calls.isEmpty, "switching to docB does not touch proxyB")
        expect(store.writtenCommands.last?.kind == .cancel && store.writtenCommands.last?.dictationId == "d-docA", "switching field sends cancel command")
        expect(mgr.displayPhase == .idle, "display phase returns to idle after field switch")

        // Even if a late finished arrives while in docB, nothing is written to docB.
        store.state = KeyTaoVoiceState(seq: 3, dictationId: "d-docA", phase: .finished, fixed: "不应落到B", open: "", updatedAt: clock.now + 1)
        _ = mgr.syncFromStore(proxy: proxyB, currentDocument: docB, fieldAllowsVoice: true)
        expect(proxyB.renderedDocument == "" && proxyB.calls.isEmpty, "late finished after field switch writes nothing to docB")
        expect(notifCount >= 2, "start and cancel posted notifications")
    }

    // 2. Direct state arrival on a different field also cancels and writes nothing there.
    do {
        let store = FakeVoiceStore()
        let lease = KeyTaoVoiceLeaseCoordinator()
        let clock = FakeClock(5_500)
        let docA = UUID()
        let docB = UUID()
        let proxyB = FakeTextDocumentProxy()

        lease.bindNoJump(dictationId: "d-other-sync", documentId: docA)
        let mgr = KeyTaoVoiceSessionManager(
            instanceId: "kb-other",
            store: store,
            lease: lease,
            nowProvider: { clock.now },
            postCommandNotification: {},
            openAppURL: { _, cb in cb(true) }
        )
        mgr.activate()
        store.state = KeyTaoVoiceState(seq: 2, dictationId: "d-other-sync", phase: .listening, fixed: "别的框", open: "", sessionAlive: true, heartbeat: clock.now, updatedAt: clock.now)
        let summary = mgr.syncFromStore(proxy: proxyB, currentDocument: docB, fieldAllowsVoice: true)
        expect(summary?.didRejectOtherField == true && summary?.ignoredReason == "other_field", "apply rejects other field")
        expect(proxyB.calls.isEmpty, "other field proxy untouched")
        expect(store.writtenCommands.last?.kind == .cancel, "other field sends cancel to App")
    }

    // 3. After a jump: first field within 60 s takes it over, then another field ends it.
    do {
        let store = FakeVoiceStore()
        let lease = KeyTaoVoiceLeaseCoordinator()
        let clock = FakeClock(6_000)
        let doc1 = UUID()
        let doc2 = UUID()
        let proxy1 = FakeTextDocumentProxy()
        let proxy2 = FakeTextDocumentProxy()

        store.command = KeyTaoVoiceCommand(
            seq: 1, kind: .start, dictationId: "d-jump-takeover", requestedAt: clock.now,
            keyboardInstanceId: "kb-0", noJump: false, modelPath: sampleModel.path, modelVersion: sampleModel.version
        )
        clock.advance(by: 25) // within 60 s

        let mgr = KeyTaoVoiceSessionManager(
            instanceId: "kb-1",
            store: store,
            lease: lease,
            nowProvider: { clock.now },
            postCommandNotification: {},
            openAppURL: { _, cb in cb(true) }
        )
        store.state = KeyTaoVoiceState(seq: 4, dictationId: "d-jump-takeover", phase: .listening, fixed: "第一栏接管", open: "", sessionAlive: true, heartbeat: clock.now, updatedAt: clock.now)
        let taken = mgr.syncOnAppear(proxy: proxy1, currentDocument: doc1, fieldAllowsVoice: true)
        expect(taken?.didSetMarked == true && proxy1.renderedDocument == "第一栏接管", "first field within 60 s takes over jump dictation")

        // Moving to doc2 now rejects and cancels!
        store.state = KeyTaoVoiceState(seq: 5, dictationId: "d-jump-takeover", phase: .listening, fixed: "第一栏接管第二句", open: "", sessionAlive: true, heartbeat: clock.now + 1, updatedAt: clock.now + 1)
        let rejected = mgr.syncFromStore(proxy: proxy2, currentDocument: doc2, fieldAllowsVoice: true)
        expect(rejected?.didRejectOtherField == true && proxy2.calls.isEmpty, "second field after jump takeover is rejected and untouched")
        expect(store.writtenCommands.last?.kind == .cancel, "second field after jump takeover cancels dictation")
    }

    // 4. After a jump, appearing AFTER 60 s does NOT take over the dictation.
    do {
        let store = FakeVoiceStore()
        let lease = KeyTaoVoiceLeaseCoordinator()
        let clock = FakeClock(7_000)
        let docLate = UUID()
        let proxyLate = FakeTextDocumentProxy()

        store.command = KeyTaoVoiceCommand(
            seq: 1, kind: .start, dictationId: "d-jump-late", requestedAt: clock.now,
            keyboardInstanceId: "kb-0", noJump: false, modelPath: sampleModel.path, modelVersion: sampleModel.version
        )
        clock.advance(by: 61) // > 60 s!

        let mgr = KeyTaoVoiceSessionManager(
            instanceId: "kb-late",
            store: store,
            lease: lease,
            nowProvider: { clock.now },
            postCommandNotification: {},
            openAppURL: { _, cb in cb(true) }
        )
        store.state = KeyTaoVoiceState(seq: 2, dictationId: "d-jump-late", phase: .finished, fixed: "太晚了", open: "", updatedAt: clock.now - 10)
        let res = mgr.syncOnAppear(proxy: proxyLate, currentDocument: docLate, fieldAllowsVoice: true)
        expect(res?.ignoredReason == "jump_window_expired" && proxyLate.calls.isEmpty, "appearing > 60 s after jump does not adopt or insert")
    }

    // 5. Secure / number pad field never adopts or receives text.
    do {
        let store = FakeVoiceStore()
        let lease = KeyTaoVoiceLeaseCoordinator()
        let clock = FakeClock(7_500)
        let docPwd = UUID()
        let proxyPwd = FakeTextDocumentProxy()
        let mgr = KeyTaoVoiceSessionManager(
            instanceId: "kb-pwd",
            store: store,
            lease: lease,
            nowProvider: { clock.now },
            postCommandNotification: {},
            openAppURL: { _, cb in cb(true) }
        )
        store.state = KeyTaoVoiceState(seq: 2, dictationId: "d-pwd", phase: .listening, fixed: "密码框不应写", open: "", sessionAlive: true, heartbeat: clock.now, updatedAt: clock.now)
        let res = mgr.syncOnAppear(proxy: proxyPwd, currentDocument: docPwd, fieldAllowsVoice: false)
        expect(res?.ignoredReason == "field_disallowed" && proxyPwd.calls.isEmpty, "disallowed field never receives voice text")
    }
}

private func testStaleFinishAndCancelAndLostNotification() {
    // Stale finish (> 120 s) dropped; fresh unclaimed finish (<= 120 s) committed.
    do {
        let store = FakeVoiceStore()
        let lease = KeyTaoVoiceLeaseCoordinator()
        let clock = FakeClock(8_000)
        let doc = UUID()
        let proxy = FakeTextDocumentProxy()
        lease.activate(instanceId: "kb-stale")
        lease.bindNoJump(dictationId: "d-stale", documentId: doc, startedAt: clock.now - 121)
        lease.bindNoJump(dictationId: "d-fresh", documentId: doc, startedAt: clock.now - 60)
        let sync = KeyTaoVoiceDictationSynchronizer(instanceId: "kb-stale", store: store, lease: lease, nowProvider: { clock.now })

        let stale = KeyTaoVoiceState(seq: 1, dictationId: "d-stale", phase: .finished, fixed: "过期的词", open: "", updatedAt: clock.now - 121)
        let rStale = sync.apply(state: stale, proxy: proxy, currentDocument: doc)
        expect(!rStale.didCommit && rStale.ignoredReason == "stale_unclaimed_finish" && proxy.renderedDocument == "",
               "unclaimed finish older than 120 s is dropped")

        let fresh = KeyTaoVoiceState(seq: 2, dictationId: "d-fresh", phase: .finished, fixed: "还来得及", open: "", updatedAt: clock.now - 60)
        let rFresh = sync.apply(state: fresh, proxy: proxy, currentDocument: doc)
        expect(rFresh.didCommit && proxy.committedText == "还来得及", "unclaimed finish within 120 s is adopted and committed")
    }

    // Cancel locally clears text and beats late finish; server cancel clears residual marked text.
    do {
        let store = FakeVoiceStore()
        let lease = KeyTaoVoiceLeaseCoordinator()
        let clock = FakeClock(8_500)
        let doc = UUID()
        let proxy = FakeTextDocumentProxy()

        let mgr = KeyTaoVoiceSessionManager(
            instanceId: "kb-cancel",
            store: store,
            lease: lease,
            nowProvider: { clock.now },
            postCommandNotification: {},
            openAppURL: { _, cb in cb(true) }
        )
        mgr.activate()
        lease.bindNoJump(dictationId: "d-c1", documentId: doc, startedAt: clock.now)
        store.state = KeyTaoVoiceState(seq: 1, dictationId: "d-c1", phase: .listening, fixed: "取消我", open: "吧", sessionAlive: true, heartbeat: clock.now, updatedAt: clock.now)
        _ = mgr.syncFromStore(proxy: proxy, currentDocument: doc, fieldAllowsVoice: true)
        expect(proxy.renderedDocument == "取消我吧", "marked before cancel")

        mgr.cancelDictation(proxy: proxy)
        expect(proxy.renderedDocument == "", "local cancel clears marked text")
        expect(store.writtenCommands.last?.kind == .cancel, "local cancel writes cancel command")

        // Racing late finished must not commit!
        store.state = KeyTaoVoiceState(seq: 2, dictationId: "d-c1", phase: .finished, fixed: "取消我吧", open: "", updatedAt: clock.now + 1)
        let late = mgr.syncFromStore(proxy: proxy, currentDocument: doc, fieldAllowsVoice: true)
        expect(late?.didCommit != true && proxy.renderedDocument == "", "late finish after cancel is ignored")

        // Server-driven cancel clears residual marked text from a prior instance in the same field.
        let proxy2 = FakeTextDocumentProxy()
        proxy2.setMarkedText("旧实例残留", selectedRange: NSRange(location: 5, length: 0))
        lease.bindNoJump(dictationId: "d-c2", documentId: doc, startedAt: clock.now + 2)
        store.state = KeyTaoVoiceState(seq: 3, dictationId: "d-c2", phase: .cancelled, fixed: "", open: "", updatedAt: clock.now + 2)
        let sc = mgr.syncFromStore(proxy: proxy2, currentDocument: doc, fieldAllowsVoice: true)
        expect(sc?.didCancelClear == true && proxy2.renderedDocument == "", "server cancel clears residual marked text")
    }

    // Lost notification: zero notifications arrive; 100 ms polling drives live text, converting, finish, and stops polling.
    do {
        let store = FakeVoiceStore()
        let lease = KeyTaoVoiceLeaseCoordinator()
        let clock = FakeClock(9_000)
        let doc = UUID()
        let proxy = FakeTextDocumentProxy()
        var committedTexts: [String] = []

        store.state = KeyTaoVoiceState(seq: 1, dictationId: "prev", phase: .idle, sessionAlive: true, audioReady: true, heartbeat: clock.now - 0.3, updatedAt: clock.now - 0.3)
        let mgr = KeyTaoVoiceSessionManager(
            instanceId: "kb-poll",
            store: store,
            lease: lease,
            nowProvider: { clock.now },
            postCommandNotification: {},
            openAppURL: { _, cb in cb(true) }
        )
        mgr.onCommittedText = { committedTexts.append($0) }

        // On appear with idle state: reads state once and does NOT poll!
        _ = mgr.syncOnAppear(proxy: proxy, currentDocument: doc, fieldAllowsVoice: true)
        expect(store.stateReadCount == 1 && !mgr.isPolling, "idle appear reads state once and does not poll")

        // Start no-jump dictation -> polling starts.
        _ = mgr.startDictation(model: sampleModel, currentDocument: doc, dictationId: "d-lost-notif")
        expect(mgr.isPolling && mgr.displayPhase == .listening, "polling starts when dictation starts")

        // App updates state without sending any notification; poll tick picks it up.
        clock.advance(by: 0.1)
        store.state = KeyTaoVoiceState(seq: 2, dictationId: "d-lost-notif", phase: .listening, fixed: "丢通知", open: "也能出字", level: 0.65, sessionAlive: true, heartbeat: clock.now, updatedAt: clock.now)
        _ = mgr.syncFromStore(proxy: proxy, currentDocument: doc, fieldAllowsVoice: true)
        expect(proxy.renderedDocument == "丢通知也能出字", "polling delivers live text even when Darwin notification is lost")

        // User taps space to finish -> converting state persists even if one more listening poll arrives.
        mgr.finishDictation()
        expect(mgr.displayPhase == .converting && mgr.isPolling, "finish enters converting and keeps polling")
        clock.advance(by: 0.1)
        store.state = KeyTaoVoiceState(seq: 3, dictationId: "d-lost-notif", phase: .listening, fixed: "丢通知也能出字", open: "", level: 0.1, sessionAlive: true, heartbeat: clock.now, updatedAt: clock.now)
        _ = mgr.syncFromStore(proxy: proxy, currentDocument: doc, fieldAllowsVoice: true)
        expect(mgr.displayPhase == .converting, "in-flight listening state does not revert converting UI back to listening")

        // App writes finished without notification -> poll tick commits once and stops polling.
        clock.advance(by: 0.1)
        store.state = KeyTaoVoiceState(seq: 4, dictationId: "d-lost-notif", phase: .finished, fixed: "丢通知也能出字。", open: "", sessionAlive: true, heartbeat: clock.now, updatedAt: clock.now)
        _ = mgr.syncFromStore(proxy: proxy, currentDocument: doc, fieldAllowsVoice: true)
        expect(proxy.committedText == "丢通知也能出字。" && proxy.markedText == nil, "poll commits final text")
        expect(committedTexts == ["丢通知也能出字。"], "onCommittedText fired once")
        expect(mgr.displayPhase == .idle && !mgr.isPolling, "polling stops once dictation finishes")
    }
}

// MARK: - 2. Start Rules (Fresh / Stale / Dead) & 1.5 s Fallback

private func testStartFreshStaleDeadAnd1500msFallback() {
    // Fresh session -> noJump = true, no App open; listening arrives before 1.5 s -> never jumps.
    do {
        let store = FakeVoiceStore()
        let lease = KeyTaoVoiceLeaseCoordinator()
        let clock = FakeClock(10_000)
        let doc = UUID()
        let proxy = FakeTextDocumentProxy()
        var openedURLs: [URL] = []

        store.state = KeyTaoVoiceState(seq: 1, dictationId: "", phase: .idle, sessionAlive: true, audioReady: true, heartbeat: clock.now - 1.0, updatedAt: clock.now - 1.0)
        let mgr = KeyTaoVoiceSessionManager(
            instanceId: "kb-fresh",
            store: store,
            lease: lease,
            nowProvider: { clock.now },
            postCommandNotification: {},
            openAppURL: { url, cb in openedURLs.append(url); cb(true) }
        )

        let outcome = mgr.startDictation(model: sampleModel, currentDocument: doc, dictationId: "d-fresh")
        expect(outcome == .startedNoJump(dictationId: "d-fresh"), "fresh session starts without jump")
        expect(openedURLs.isEmpty, "fresh session does not open App")
        expect(store.command?.noJump == true && store.command?.modelPath == sampleModel.path && store.command?.modelVersion == sampleModel.version,
               "start command carries noJump=true and modelPath/modelVersion")

        // Listening arrives at 0.4 s.
        clock.advance(by: 0.4)
        store.state = KeyTaoVoiceState(seq: 2, dictationId: "d-fresh", phase: .listening, fixed: "好", open: "", sessionAlive: true, heartbeat: clock.now, updatedAt: clock.now)
        _ = mgr.syncFromStore(proxy: proxy, currentDocument: doc, fieldAllowsVoice: true)

        // Advance past 1.5 s: fallback must NOT fire!
        clock.advance(by: 2.0)
        let didFallback = mgr.checkNoJumpFallbackIfDue()
        expect(!didFallback && openedURLs.isEmpty, "once listening arrives, 1.5 s fallback never opens App")
    }

    // Stale session (heartbeat 2.5 s old) -> noJump = false, opens keytao://ime/dictate?id=<id>.
    do {
        let store = FakeVoiceStore()
        let lease = KeyTaoVoiceLeaseCoordinator()
        let clock = FakeClock(11_000)
        let doc = UUID()
        var openedURLs: [URL] = []

        // Fresh heartbeat with audioReady=false (e.g. converting without warm sound) -> must jump!
        let legacyJSON = #"{"seq":1,"dictationId":"old","phase":"listening","fixed":"","open":"","level":0,"heard":false,"silenceMs":0,"sessionAlive":true,"heartbeat":11000,"updatedAt":11000}"#
        let decodedLegacy = try? JSONDecoder().decode(KeyTaoVoiceState.self, from: Data(legacyJSON.utf8))
        expect(decodedLegacy?.audioReady == false, "decoding state JSON without audioReady gives false")
        store.state = decodedLegacy
        let legacyMgr = KeyTaoVoiceSessionManager(
            instanceId: "kb-no-audio",
            store: store,
            lease: KeyTaoVoiceLeaseCoordinator(),
            nowProvider: { clock.now },
            postCommandNotification: {},
            openAppURL: { url, cb in openedURLs.append(url); cb(true) }
        )
        let legacyOutcome = legacyMgr.startDictation(model: sampleModel, currentDocument: doc, dictationId: "d-no-audio")
        let expectedLegacyURL = URL(string: "keytao://ime/dictate?id=d-no-audio")!
        expect(legacyOutcome == .openedApp(dictationId: "d-no-audio", url: expectedLegacyURL),
               "fresh state with audioReady=false jumps instead of starting no-jump")
        openedURLs.removeAll()

        store.state = KeyTaoVoiceState(seq: 1, dictationId: "", phase: .idle, sessionAlive: true, audioReady: true, heartbeat: clock.now - 2.5, updatedAt: clock.now - 2.5)
        let mgr = KeyTaoVoiceSessionManager(
            instanceId: "kb-stale-sess",
            store: store,
            lease: lease,
            nowProvider: { clock.now },
            postCommandNotification: {},
            openAppURL: { url, cb in openedURLs.append(url); cb(true) }
        )
        let outcome = mgr.startDictation(model: sampleModel, currentDocument: doc, dictationId: "d-stale-sess")
        let expectedURL = URL(string: "keytao://ime/dictate?id=d-stale-sess")!
        expect(outcome == .openedApp(dictationId: "d-stale-sess", url: expectedURL), "stale session opens App with dictate URL")
        expect(openedURLs == [expectedURL], "URL matches keytao://ime/dictate?id=<id>")
        expect(store.command?.noJump == false && store.command?.modelPath == sampleModel.path, "stale session writes noJump=false with model")
        expect(mgr.isPolling, "post-jump 60 s polling active")
    }

    // Dead session (sessionAlive == false or state == nil) -> noJump = false, opens App; failure reports "无法打开 KeyTao".
    do {
        let store = FakeVoiceStore()
        let lease = KeyTaoVoiceLeaseCoordinator()
        let clock = FakeClock(12_000)
        let doc = UUID()
        var openedURLs: [URL] = []
        var failureMessages: [String] = []

        store.state = KeyTaoVoiceState(seq: 1, dictationId: "", phase: .needsApp, sessionAlive: false, heartbeat: 0, updatedAt: clock.now - 5)
        let mgr = KeyTaoVoiceSessionManager(
            instanceId: "kb-dead",
            store: store,
            lease: lease,
            nowProvider: { clock.now },
            postCommandNotification: {},
            openAppURL: { url, cb in openedURLs.append(url); cb(false) }
        )
        mgr.onOpenAppFailed = { failureMessages.append($0) }
        let outcome = mgr.startDictation(model: sampleModel, currentDocument: doc, dictationId: "d-dead")
        expect(outcome == .failedToOpenApp(dictationId: "d-dead"), "dead session returns failedToOpenApp when openURL fails")
        expect(openedURLs.count == 1 && mgr.displayPhase == .idle && !mgr.isPolling, "failed open returns to idle and stops polling")
        expect(failureMessages == ["无法打开 KeyTao"], "open failure message is 无法打开 KeyTao")
    }

    // 1.5 s fallback: fresh session does NOT respond with listening for this id -> opens App at 1.5 s.
    do {
        let store = FakeVoiceStore()
        let lease = KeyTaoVoiceLeaseCoordinator()
        let clock = FakeClock(13_000)
        let doc = UUID()
        let proxy = FakeTextDocumentProxy()
        var openedURLs: [URL] = []

        store.state = KeyTaoVoiceState(seq: 1, dictationId: "old", phase: .idle, sessionAlive: true, audioReady: true, heartbeat: clock.now - 0.4, updatedAt: clock.now - 0.4)
        let mgr = KeyTaoVoiceSessionManager(
            instanceId: "kb-fallback",
            store: store,
            lease: lease,
            nowProvider: { clock.now },
            postCommandNotification: {},
            openAppURL: { url, cb in openedURLs.append(url); cb(true) }
        )
        _ = mgr.startDictation(model: sampleModel, currentDocument: doc, dictationId: "d-fb")
        expect(openedURLs.isEmpty && mgr.displayPhase == .listening, "initially no-jump listening")

        // At 1.4 s: still waiting, no jump yet.
        clock.advance(by: 1.4)
        expect(!mgr.checkNoJumpFallbackIfDue() && openedURLs.isEmpty, "before 1.5 s does not jump")

        // At 1.5 s: still no listening for d-fb -> upgrades to jump and opens App!
        clock.advance(by: 0.1)
        let jumped = mgr.checkNoJumpFallbackIfDue()
        let expectedURL = URL(string: "keytao://ime/dictate?id=d-fb")!
        expect(jumped && openedURLs == [expectedURL], "at 1.5 s without listening, opens App with same dictationId")
        expect(store.command?.kind == .start && store.command?.noJump == false && store.command?.dictationId == "d-fb",
               "fallback rewrites command.json with noJump=false")
        expect(mgr.isPolling, "post-fallback jump keeps 60 s polling active")

        // After 60 s with no state, polling stops automatically.
        clock.advance(by: 60.5)
        _ = mgr.syncFromStore(proxy: proxy, currentDocument: doc, fieldAllowsVoice: true)
        expect(!mgr.isPolling, "post-jump polling stops after 60 s")
    }

    // 1.5 s fallback cancelled if user cancels before 1.5 s.
    do {
        let store = FakeVoiceStore()
        let lease = KeyTaoVoiceLeaseCoordinator()
        let clock = FakeClock(14_000)
        let doc = UUID()
        let proxy = FakeTextDocumentProxy()
        var openedURLs: [URL] = []

        store.state = KeyTaoVoiceState(seq: 1, dictationId: "", phase: .idle, sessionAlive: true, audioReady: true, heartbeat: clock.now - 0.2, updatedAt: clock.now - 0.2)
        let mgr = KeyTaoVoiceSessionManager(
            instanceId: "kb-fb-cancel",
            store: store,
            lease: lease,
            nowProvider: { clock.now },
            postCommandNotification: {},
            openAppURL: { url, cb in openedURLs.append(url); cb(true) }
        )
        _ = mgr.startDictation(model: sampleModel, currentDocument: doc, dictationId: "d-fb-c")
        clock.advance(by: 0.5)
        mgr.cancelDictation(proxy: proxy)
        clock.advance(by: 2.0)
        expect(!mgr.checkNoJumpFallbackIfDue() && openedURLs.isEmpty, "cancelled no-jump never fires 1.5 s fallback")
    }
}

// MARK: - 3. Conditions Table ("Offered")

private func testConditionsTable() {
    let base = KeyTaoVoiceOfferInputs(
        switchEnabled: true,
        modelInstalled: true,
        hasFullAccess: true,
        hasAppGroup: true,
        hasComposition: false,
        searchActive: false,
        spaceHasConfiguredLongPress: false,
        isSecureField: false,
        isNumberOrPhonePad: false
    )
    expect(base.isOffered, "all 9 conditions met -> offered")

    let singleFlipCases: [(String, (inout KeyTaoVoiceOfferInputs) -> Void)] = [
        ("switch off", { $0.switchEnabled = false }),
        ("no model", { $0.modelInstalled = false }),
        ("no full access", { $0.hasFullAccess = false }),
        ("no app group", { $0.hasAppGroup = false }),
        ("has composition", { $0.hasComposition = true }),
        ("search active", { $0.searchActive = true }),
        ("space has configured long press", { $0.spaceHasConfiguredLongPress = true }),
        ("secure field", { $0.isSecureField = true }),
        ("number/phone pad", { $0.isNumberOrPhonePad = true }),
    ]
    for (name, mutate) in singleFlipCases {
        var copy = base
        mutate(&copy)
        expect(!copy.isOffered, "condition '\(name)' must disable offered")
    }

    // UserDefaults missing = on, false = off, true = on.
    let suite = "ink.rea.keytao.voice-test.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    expect(KeyTaoVoiceSettings.isEnabled(in: defaults), "missing voiceInputEnabled defaults to on")
    defaults.set(false, forKey: KeyTaoVoiceConstants.enabledKey)
    expect(!KeyTaoVoiceSettings.isEnabled(in: defaults), "explicit false disables voice")
    defaults.set(true, forKey: KeyTaoVoiceConstants.enabledKey)
    expect(KeyTaoVoiceSettings.isEnabled(in: defaults), "explicit true enables voice")

    // Host traits: secure and number/phone pads disallow voice; regular text allows voice.
    let textTraits = KeyTaoHostTraits(returnKeyType: .default, keyboardType: .default, autocapitalizationType: .sentences, isSecureTextEntry: false)
    expect(textTraits.allowsVoiceInput, "default text field allows voice")
    let secureTraits = KeyTaoHostTraits(returnKeyType: .default, keyboardType: .default, autocapitalizationType: .none, isSecureTextEntry: true)
    expect(!secureTraits.allowsVoiceInput, "secure field disallows voice")
    for pad: UIKeyboardType in [.numberPad, .decimalPad, .phonePad, .asciiCapableNumberPad] {
        let padTraits = KeyTaoHostTraits(returnKeyType: .default, keyboardType: pad, autocapitalizationType: .none, isSecureTextEntry: false)
        expect(!padTraits.allowsVoiceInput, "keyboardType \(pad.rawValue) disallows voice")
    }

    // Space key configured long press detection.
    let spaceCmd = KeyTaoKeyCommand(type: KeyTaoCommandType.space)
    let resetCmd = KeyTaoKeyCommand(type: KeyTaoCommandType.reset)
    let plainSpace = KeyTaoKeySpec(label: "空格", action: spaceCmd, swipeDown: resetCmd)
    expect(!KeyTaoIOSKeyboardView.spaceKeyHasConfiguredLongPress(plainSpace), "plain space with swipeDown has no configured long press")
    let lpSpace = KeyTaoKeySpec(label: "空格", action: spaceCmd, longPress: .input("x"))
    expect(KeyTaoIOSKeyboardView.spaceKeyHasConfiguredLongPress(lpSpace), "space with longPress detected")
    let asciiLpSpace = KeyTaoKeySpec(label: "空格", action: spaceCmd, asciiLongPress: .input("x"))
    expect(!KeyTaoIOSKeyboardView.spaceKeyHasConfiguredLongPress(asciiLpSpace, english: false), "space with asciiLongPress does not suppress voice in Chinese")
    expect(KeyTaoIOSKeyboardView.spaceKeyHasConfiguredLongPress(asciiLpSpace, english: true), "space with asciiLongPress detected in English")
    let hintSpace = KeyTaoKeySpec(label: "空格", hint: "?", action: spaceCmd)
    expect(KeyTaoIOSKeyboardView.spaceKeyHasConfiguredLongPress(hintSpace), "space with hint detected")
    let altSpace = KeyTaoKeySpec(label: "空格", action: spaceCmd, alternates: [KeyTaoKeyAlternate(label: "a", value: "a")])
    expect(KeyTaoIOSKeyboardView.spaceKeyHasConfiguredLongPress(altSpace), "space with alternates detected")
}

// MARK: - 4. Real KeyTaoIOSKeyboardView Finger Rules, Accessibility, Height & Rendering

private final class VoiceKeyboardDelegateSpy: KeyTaoIOSKeyboardViewDelegate {
    var triggeredCommands: [KeyTaoKeyCommand] = []
    var userInteractions = 0
    var voiceRequests = 0
    var voiceRequestShouldSucceed = true
    var voiceFinishes = 0
    var voiceCancels = 0

    func keyboardViewWillEnterDirectInputPage(_ view: KeyTaoIOSKeyboardView) -> Bool { false }
    func keyboardViewWillBeginChord(_ view: KeyTaoIOSKeyboardView) -> Bool { false }
    func keyboardView(_ view: KeyTaoIOSKeyboardView, didTrigger command: KeyTaoKeyCommand) { triggeredCommands.append(command) }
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

    func keyboardViewDidUserInteract(_ view: KeyTaoIOSKeyboardView) {
        userInteractions += 1
    }

    func keyboardViewDidRequestVoiceInput(_ view: KeyTaoIOSKeyboardView) -> Bool {
        voiceRequests += 1
        return voiceRequestShouldSucceed
    }

    func keyboardViewDidRequestVoiceFinish(_ view: KeyTaoIOSKeyboardView) {
        voiceFinishes += 1
    }

    func keyboardViewDidRequestVoiceCancel(_ view: KeyTaoIOSKeyboardView) {
        voiceCancels += 1
    }
}

private func renderPixels(_ view: KeyTaoIOSKeyboardView, scale: CGFloat = 1.0) -> (width: Int, height: Int, bytes: [UInt8]) {
    let width = Int((view.bounds.width * scale).rounded())
    let height = Int((view.bounds.height * scale).rounded())
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    let space = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    let ctx = CGContext(
        data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: space, bitmapInfo: bitmapInfo
    )!
    ctx.translateBy(x: 0, y: CGFloat(height))
    ctx.scaleBy(x: scale, y: -scale)
    UIGraphicsPushContext(ctx)
    view.draw(view.bounds)
    if !view.voiceBarWaveView.isHidden {
        ctx.saveGState()
        ctx.translateBy(x: view.voiceBarWaveView.frame.origin.x, y: view.voiceBarWaveView.frame.origin.y)
        view.voiceBarWaveView.draw(view.voiceBarWaveView.bounds)
        ctx.restoreGState()
    }
    UIGraphicsPopContext()
    return (width, height, bytes)
}

private func savePNG(width: Int, height: Int, bytes: [UInt8], to url: URL) {
    var copy = bytes
    let space = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    let ctx = CGContext(
        data: &copy, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: space, bitmapInfo: bitmapInfo
    )!
    let image = ctx.makeImage()!
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    CGImageDestinationFinalize(dest)
}

private func accessibilityElement(in view: KeyTaoIOSKeyboardView, matching pred: (UIAccessibilityElement) -> Bool) -> UIAccessibilityElement? {
    (view.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }.first(where: pred)
}

private func testSpaceKeyFingerRulesVoiceOverAndDrawing(theme: KeyTaoImeTheme, baseConfig: KeyTaoIOSImeConfig) {
    var cfg = baseConfig
    cfg.longPressDelayMs = 60
    let engine = KeyTaoIOSEngine()
    let view = KeyTaoIOSKeyboardView(engine: engine, config: cfg, theme: theme, state: .empty)
    let delegate = VoiceKeyboardDelegateSpy()
    view.delegate = delegate
    view.frame = CGRect(x: 0, y: 0, width: 390, height: cfg.candidateBarHeightDp + cfg.keyboardHeightDp)
    view.layoutSubviews()

    let baseHeight = view.intrinsicContentSize.height
    let baseBarHeight = view.voiceBarRect().height
    view.updateVoiceInput(featureAvailable: true, fieldAllowed: true, phase: .idle)
    view.layoutSubviews()

    guard let spaceElem = accessibilityElement(in: view, matching: { $0.accessibilityIdentifier == "keytao-key-space" }) else {
        expect(false, "space key accessibility element must exist")
        return
    }
    let spaceCenter = CGPoint(x: spaceElem.accessibilityFrameInContainerSpace.midX, y: spaceElem.accessibilityFrameInContainerSpace.midY)

    // VoiceOver action 「语音输入」 present when offered and triggers voice request.
    let voiceAction = spaceElem.accessibilityCustomActions?.first { $0.name == "语音输入" }
    expect(voiceAction != nil, "VoiceOver custom action 「语音输入」 exists on space key when offered")
    if let voiceAction {
        let ok = voiceAction.actionHandler?(voiceAction) ?? false
        expect(ok && delegate.voiceRequests == 1, "activating VoiceOver action 「语音输入」 requests voice input")
    }
    delegate.voiceRequests = 0

    // 1. Short tap on space -> inserts space, never triggers voice.
    view.tapForTesting(at: spaceCenter, timestamp: 1.0)
    expect(delegate.triggeredCommands.last?.type == KeyTaoCommandType.space && delegate.voiceRequests == 0,
           "short tap on space dispatches space, not voice")
    delegate.triggeredCommands.removeAll()

    // 2. Long press on space (hold >= longPressDelayMs without moving) -> triggers voice, lift does NOT insert space.
    do {
        let tok = NSObject()
        let id = ObjectIdentifier(tok)
        view.touchDownForTesting(id: id, at: spaceCenter, timestamp: 2.0)
        RunLoop.main.run(until: Date().addingTimeInterval(0.11))
        expect(delegate.voiceRequests == 1, "holding space key for longPressDelayMs requests voice input")
        view.touchUpForTesting(id: id, at: spaceCenter, timestamp: 2.15)
        expect(delegate.triggeredCommands.isEmpty, "lifting after voice long press does not dispatch space")
    }
    delegate.voiceRequests = 0
    delegate.triggeredCommands.removeAll()

    // 3. Cursor drag wins as soon as finger moves horizontally -> cancels voice long press!
    do {
        let tok = NSObject()
        let id = ObjectIdentifier(tok)
        view.touchDownForTesting(id: id, at: spaceCenter, timestamp: 3.0)
        view.touchMoveForTesting(id: id, at: CGPoint(x: spaceCenter.x + KeyTaoIMEInteractionTuning.cursorGestureActivation + 18, y: spaceCenter.y))
        RunLoop.main.run(until: Date().addingTimeInterval(0.11))
        view.touchUpForTesting(id: id, at: CGPoint(x: spaceCenter.x + KeyTaoIMEInteractionTuning.cursorGestureActivation + 18, y: spaceCenter.y), timestamp: 3.15)
        expect(delegate.voiceRequests == 0, "horizontal drag on space cancels voice long press")
        expect(delegate.triggeredCommands.contains { $0.type == KeyTaoCommandType.edit && $0.value == "cursorRight" },
               "cursor drag wins and emits cursorRight")
    }
    delegate.triggeredCommands.removeAll()

    // 4. Swipe down on space before longPressDelayMs -> cancels voice long press and executes swipeDown (.reset).
    do {
        let tok = NSObject()
        let id = ObjectIdentifier(tok)
        let swipeEnd = CGPoint(x: spaceCenter.x, y: spaceCenter.y + cfg.swipeThresholdDp + 8)
        view.touchDownForTesting(id: id, at: spaceCenter, timestamp: 4.0)
        view.touchMoveForTesting(id: id, at: swipeEnd)
        RunLoop.main.run(until: Date().addingTimeInterval(0.11))
        view.touchUpForTesting(id: id, at: swipeEnd, timestamp: 4.15)
        expect(delegate.voiceRequests == 0, "swipe down on space cancels voice long press")
        expect(delegate.triggeredCommands.contains { $0.type == KeyTaoCommandType.reset },
               "swipe down on space still executes configured swipeDown (reset)")
    }
    delegate.triggeredCommands.removeAll()

    // 5. While listening: tap on space finishes (no space inserted); tap on cross cancels; tap on letter cancels via onUserInteraction!
    view.updateVoiceInput(featureAvailable: true, fieldAllowed: true, phase: .listening)
    view.layoutSubviews()
    expect(view.intrinsicContentSize.height == baseHeight && view.voiceBarRect().height == baseBarHeight,
           "keyboard height unchanged while listening")

    view.tapForTesting(at: spaceCenter, timestamp: 5.0)
    expect(delegate.voiceFinishes == 1 && delegate.triggeredCommands.isEmpty,
           "tapping space while listening requests finish without inserting space")

    // Tap on voice bar waveform area also finishes.
    let barBody = CGPoint(x: view.voiceBarRect().minX + 60, y: view.voiceBarRect().midY)
    view.tapForTesting(at: barBody, timestamp: 5.5)
    expect(delegate.voiceFinishes == 2, "tapping voice bar waveform while listening requests finish")

    // Tap on cross cancels.
    let closeCenter = CGPoint(x: view.voiceCloseRect().midX, y: view.voiceCloseRect().midY)
    view.tapForTesting(at: closeCenter, timestamp: 6.0)
    expect(delegate.voiceCancels == 1, "tapping cross on voice bar requests cancel")

    // Tap on another key ('q') while listening calls onUserInteraction and still dispatches the key.
    if let qElem = accessibilityElement(in: view, matching: { $0.accessibilityLabel == "q" }) {
        let qCenter = CGPoint(x: qElem.accessibilityFrameInContainerSpace.midX, y: qElem.accessibilityFrameInContainerSpace.midY)
        view.tapForTesting(at: qCenter, timestamp: 6.5)
        expect(delegate.userInteractions >= 1, "tapping another key while listening fires onUserInteraction")
        expect(delegate.triggeredCommands.contains { $0.value == "q" }, "other key still dispatches after ending dictation")
    } else {
        expect(false, "letter q element must exist")
    }
    delegate.triggeredCommands.removeAll()

    // Converting state: height unchanged; cross cancels; open failure resets key to rest & shows hint.
    view.updateVoiceInput(featureAvailable: true, fieldAllowed: true, phase: .converting)
    view.layoutSubviews()
    expect(view.intrinsicContentSize.height == baseHeight && view.voiceBarRect().height == baseBarHeight,
           "keyboard height unchanged while converting")
    view.tapForTesting(at: closeCenter, timestamp: 7.0)
    expect(delegate.voiceCancels == 2, "tapping cross while converting requests cancel")

    // Open-App failure resets key back to rest and shows "无法打开 KeyTao" hint.
    view.resetSpaceKeyAfterVoiceOpenFailure("无法打开 KeyTao")
    view.layoutSubviews()
    expect(view.voiceDisplayPhase == .idle && !view.hasActiveKeyTouchForTesting, "open failure resets space key to rest")

    // When NOT offered (featureAvailable = false), VoiceOver action disappears and microphone icon is not drawn.
    view.updateVoiceInput(featureAvailable: false, fieldAllowed: true, phase: .idle)
    view.layoutSubviews()
    let spaceOff = accessibilityElement(in: view, matching: { $0.accessibilityIdentifier == "keytao-key-space" })
    let actionWhenOff = spaceOff?.accessibilityCustomActions?.first { $0.name == "语音输入" }
    expect(actionWhenOff == nil, "VoiceOver 「语音输入」 action absent when not offered")

    // Pixel proof: space key right side differs when offered (mic icon) vs not offered,
    // and voice bar listening vs converting vs high-level waveform all draw visibly distinct pixels.
    let imgOff = renderPixels(view)
    view.updateVoiceInput(featureAvailable: true, fieldAllowed: true, phase: .idle)
    view.layoutSubviews()
    let imgOn = renderPixels(view)
    expect(imgOff.bytes != imgOn.bytes, "microphone icon visibly drawn on space key only when offered")

    view.setVoiceDisplayForTesting(phase: .listening, levels: Array(repeating: 0.0, count: 24))
    view.layoutSubviews()
    let imgQuiet = renderPixels(view)

    view.setVoiceDisplayForTesting(phase: .listening, levels: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0.2, 0.4, 0.7, 0.95, 0.85, 0.6, 0.9, 0.75, 0.5, 0.8, 0.4, 0.2])
    view.layoutSubviews()
    let imgWave = renderPixels(view)
    expect(imgQuiet.bytes != imgWave.bytes, "waveform bars grow visibly from level")

    view.setVoiceDisplayForTesting(phase: .converting, spinnerAngle: -.pi / 2)
    view.layoutSubviews()
    let imgConv = renderPixels(view)
    expect(imgConv.bytes != imgWave.bytes && imgConv.bytes != imgQuiet.bytes, "converting spinner renders distinctly from waveform")

    // Proof: level updates mark ONLY the isolated voice bar subview dirty, never KeyTaoIOSKeyboardView!
    var sampleIdx = 0
    view.voiceLiveLevelProvider = {
        sampleIdx += 1
        return (level: sampleIdx % 2 == 0 ? 0.85 : 0.15, timestamp: Double(sampleIdx) * 0.025)
    }
    view.updateVoiceInput(featureAvailable: true, fieldAllowed: true, phase: .listening)
    view.layoutSubviews()
    _ = renderPixels(view)
    view.layer.displayIfNeeded()
    view.voiceBarWaveView.layer.displayIfNeeded()
    expect(!view.layer.needsDisplay(), "keyboard view clean before level updates")
    for _ in 0..<20 {
        view.voiceBarWaveView.advanceFrameForTesting(dt: 1.0 / 60.0)
    }
    expect(!view.layer.needsDisplay(), "level updates must NEVER mark KeyTaoIOSKeyboardView dirty")
    expect(view.voiceBarWaveView.layer.needsDisplay(), "level updates mark only the isolated voiceBarWaveView dirty")
    view.voiceLiveLevelProvider = nil
    view.updateVoiceInput(featureAvailable: true, fieldAllowed: true, phase: .idle)
    expect(view.voiceBarWaveView.isHidden && !view.voiceBarWaveView.isAnimating,
           "voice bar subview hides and stops animating when idle")

    // Verify floating, one-handed, landscape, and iPad widths keep bar height invariant and non-overlapping.
    for size in [CGSize(width: 310, height: 260), CGSize(width: 660, height: 220), CGSize(width: 820, height: 320)] {
        view.frame = CGRect(origin: .zero, size: size)
        view.layoutSubviews()
        let bar = view.voiceBarRect()
        let close = view.voiceCloseRect()
        expect(bar.width == size.width && close.maxX <= bar.maxX && close.minX >= bar.minX,
               "voice bar and close button stay inside bounds for width \(size.width)")
    }
}

// MARK: - 5. Amendment 1 & Review Repairs (Dead App Heartbeat, Late documentIdentifier, Cancel-by-Typing Order)

private func testDeadAppHeartbeatEndsListeningAndConverting() {
    // 1. Live listening -> App dies (heartbeat freezes, seq freezes) -> after 2 s commits words so far once, hides bar, stops polling.
    do {
        let store = FakeVoiceStore()
        let lease = KeyTaoVoiceLeaseCoordinator()
        let clock = FakeClock(20_000)
        let doc = UUID()
        let proxy = FakeTextDocumentProxy()
        var committed: [String] = []

        store.state = KeyTaoVoiceState(seq: 1, dictationId: "", phase: .idle, sessionAlive: true, audioReady: true, heartbeat: clock.now - 0.3, updatedAt: clock.now - 0.3)
        let mgr = KeyTaoVoiceSessionManager(
            instanceId: "kb-dead-listen",
            store: store,
            lease: lease,
            nowProvider: { clock.now },
            postCommandNotification: {},
            openAppURL: { _, cb in cb(true) }
        )
        mgr.onCommittedText = { committed.append($0) }
        _ = mgr.startDictation(model: sampleModel, currentDocument: doc, dictationId: "d-dead-listen")

        // App responds alive with partial text.
        clock.advance(by: 0.3)
        store.state = KeyTaoVoiceState(seq: 2, dictationId: "d-dead-listen", phase: .listening, fixed: "半句话", open: "还没说完", level: 0.4, sessionAlive: true, heartbeat: clock.now, updatedAt: clock.now)
        _ = mgr.syncFromStore(proxy: proxy, currentDocument: doc, fieldAllowsVoice: true)
        expect(proxy.renderedDocument == "半句话还没说完" && mgr.displayPhase == .listening && mgr.isPolling,
               "live listening marks text and polls")

        // Still fresh at +1.5 s.
        clock.advance(by: 1.5)
        _ = mgr.syncFromStore(proxy: proxy, currentDocument: doc, fieldAllowsVoice: true)
        expect(mgr.displayPhase == .listening && mgr.isPolling && proxy.committedText.isEmpty,
               "still alive at 1.5 s heartbeat age")

        // App crashed: seq and heartbeat never change; at +2.1 s total heartbeat age -> ends like interrupted!
        clock.advance(by: 0.6)
        _ = mgr.syncFromStore(proxy: proxy, currentDocument: doc, fieldAllowsVoice: true)
        expect(proxy.committedText == "半句话还没说完" && proxy.markedText == nil,
               "dead App while listening commits words so far once, got '\(proxy.renderedDocument)'")
        expect(committed == ["半句话还没说完"], "onCommittedText fired once on dead listening")
        expect(mgr.displayPhase == .idle && !mgr.isPolling, "bar dismissed and polling stopped after App died while listening")
        expect(store.isCommitted(dictationId: "d-dead-listen"), "dead dictation claimed in store")

        // Next keyboard appearance sees the same dead state -> does not re-adopt or double-insert.
        let mgr2 = KeyTaoVoiceSessionManager(
            instanceId: "kb-dead-listen-2",
            store: store,
            lease: KeyTaoVoiceLeaseCoordinator(),
            nowProvider: { clock.now + 5 },
            postCommandNotification: {},
            openAppURL: { _, cb in cb(true) }
        )
        _ = mgr2.syncOnAppear(proxy: proxy, currentDocument: doc, fieldAllowsVoice: true)
        expect(proxy.committedText == "半句话还没说完" && mgr2.displayPhase == .idle && !mgr2.isPolling,
               "next appearance ignores already-claimed dead dictation")
    }

    // 2. Converting phase: App dies after finish (heartbeat stops updating, seq frozen) -> commits words so far, ends converting, stops polling.
    do {
        let store = FakeVoiceStore()
        let lease = KeyTaoVoiceLeaseCoordinator()
        let clock = FakeClock(21_000)
        let doc = UUID()
        let proxy = FakeTextDocumentProxy()

        store.state = KeyTaoVoiceState(seq: 1, dictationId: "", phase: .idle, sessionAlive: true, audioReady: true, heartbeat: clock.now - 0.2, updatedAt: clock.now - 0.2)
        let mgr = KeyTaoVoiceSessionManager(
            instanceId: "kb-dead-conv",
            store: store,
            lease: lease,
            nowProvider: { clock.now },
            postCommandNotification: {},
            openAppURL: { _, cb in cb(true) }
        )
        _ = mgr.startDictation(model: sampleModel, currentDocument: doc, dictationId: "d-dead-conv")

        clock.advance(by: 0.2)
        store.state = KeyTaoVoiceState(seq: 2, dictationId: "d-dead-conv", phase: .listening, fixed: "收尾前的话", open: "", level: 0.5, sessionAlive: true, heartbeat: clock.now, updatedAt: clock.now)
        _ = mgr.syncFromStore(proxy: proxy, currentDocument: doc, fieldAllowsVoice: true)

        mgr.finishDictation()
        expect(mgr.displayPhase == .converting && mgr.isPolling, "entered converting phase")

        // Heartbeat continues while converting (0.8 s later): stays converting.
        clock.advance(by: 0.8)
        store.state = KeyTaoVoiceState(seq: 3, dictationId: "d-dead-conv", phase: .listening, fixed: "收尾前的话", open: "", level: 0, sessionAlive: true, heartbeat: clock.now, updatedAt: clock.now)
        _ = mgr.syncFromStore(proxy: proxy, currentDocument: doc, fieldAllowsVoice: true)
        expect(mgr.displayPhase == .converting && mgr.isPolling, "converting continues while heartbeat stays fresh")

        // Now App crashes while converting; 2.1 s pass with frozen state -> ends converting, commits words so far, stops polling.
        clock.advance(by: 2.1)
        _ = mgr.syncFromStore(proxy: proxy, currentDocument: doc, fieldAllowsVoice: true)
        expect(proxy.committedText == "收尾前的话" && proxy.markedText == nil,
               "dead App while converting commits words so far, got '\(proxy.renderedDocument)'")
        expect(mgr.displayPhase == .idle && !mgr.isPolling, "converting bar dismissed and polling stopped after App died")
    }

    // 3. Keyboard appears and finds an old dead listening state it NEVER saw alive -> claims it, writes NOTHING.
    do {
        let store = FakeVoiceStore()
        let lease = KeyTaoVoiceLeaseCoordinator()
        let clock = FakeClock(22_000)
        let doc = UUID()
        let proxy = FakeTextDocumentProxy()

        store.state = KeyTaoVoiceState(
            seq: 9, dictationId: "d-unseen-dead", phase: .listening,
            fixed: "崩溃前别人说的", open: "", sessionAlive: true,
            heartbeat: clock.now - 10.0, updatedAt: clock.now - 10.0
        )
        let mgr = KeyTaoVoiceSessionManager(
            instanceId: "kb-unseen",
            store: store,
            lease: lease,
            nowProvider: { clock.now },
            postCommandNotification: {},
            openAppURL: { _, cb in cb(true) }
        )
        _ = mgr.syncOnAppear(proxy: proxy, currentDocument: doc, fieldAllowsVoice: true)
        expect(store.isCommitted(dictationId: "d-unseen-dead"), "unseen dead listening state is claimed")
        expect(proxy.calls.isEmpty && proxy.renderedDocument == "", "unseen dead listening state writes nothing")
        expect(mgr.displayPhase == .idle && !mgr.isPolling, "unseen dead listening state leaves bar hidden and polling off")
    }

    // 4. Within 1.5 s after start, a missing heartbeat does not kill the dictation prematurely.
    do {
        let store = FakeVoiceStore()
        let lease = KeyTaoVoiceLeaseCoordinator()
        let clock = FakeClock(23_000)
        let doc = UUID()
        let proxy = FakeTextDocumentProxy()

        store.state = KeyTaoVoiceState(seq: 1, dictationId: "", phase: .idle, sessionAlive: true, audioReady: true, heartbeat: clock.now - 0.2, updatedAt: clock.now - 0.2)
        let mgr = KeyTaoVoiceSessionManager(
            instanceId: "kb-grace",
            store: store,
            lease: lease,
            nowProvider: { clock.now },
            postCommandNotification: {},
            openAppURL: { _, cb in cb(true) }
        )
        _ = mgr.startDictation(model: sampleModel, currentDocument: doc, dictationId: "d-grace")

        clock.advance(by: 0.5)
        // App wrote initial listening state before heartbeat populated (heartbeat=0) within 1.5 s grace window.
        store.state = KeyTaoVoiceState(seq: 2, dictationId: "d-grace", phase: .listening, fixed: "", open: "", sessionAlive: false, heartbeat: 0, updatedAt: clock.now)
        _ = mgr.syncFromStore(proxy: proxy, currentDocument: doc, fieldAllowsVoice: true)
        expect(!store.isCommitted(dictationId: "d-grace") && mgr.displayPhase == .listening,
               "missing heartbeat within 1.5 s after start does not prematurely kill dictation")
    }
}

private func testJumpAndNilDocumentIdentifierLateBindingAndRebindWindow() {
    // 1. Jump dictation: appears with nil documentIdentifier -> works while nil, then upgrades to first real UUID without cancelling!
    do {
        let store = FakeVoiceStore()
        let lease = KeyTaoVoiceLeaseCoordinator()
        let clock = FakeClock(30_000)
        let proxy = FakeTextDocumentProxy()

        store.command = KeyTaoVoiceCommand(
            seq: 1, kind: .start, dictationId: "d-jump-nil", requestedAt: clock.now,
            keyboardInstanceId: "kb-0", noJump: false, modelPath: sampleModel.path, modelVersion: sampleModel.version
        )
        clock.advance(by: 5)

        let mgr = KeyTaoVoiceSessionManager(
            instanceId: "kb-jump-nil",
            store: store,
            lease: lease,
            nowProvider: { clock.now },
            postCommandNotification: {},
            openAppURL: { _, cb in cb(true) }
        )
        store.state = KeyTaoVoiceState(seq: 2, dictationId: "d-jump-nil", phase: .listening, fixed: "", open: "", sessionAlive: true, heartbeat: clock.now, updatedAt: clock.now)
        _ = mgr.syncOnAppear(proxy: proxy, currentDocument: nil, fieldAllowsVoice: true)
        expect(mgr.displayPhase == .listening, "jump dictation adopted when documentIdentifier is initially nil")

        // Real documentIdentifier arrives 0.8 s later -> replaces nil binding instead of cancelling!
        let docReal = UUID()
        clock.advance(by: 0.8)
        mgr.handleFieldChanged(to: docReal, fieldAllowsVoice: true, proxy: proxy)
        expect(mgr.displayPhase == .listening, "nil binding upgraded to first real documentIdentifier without cancelling")
        store.state = KeyTaoVoiceState(seq: 3, dictationId: "d-jump-nil", phase: .listening, fixed: "已绑定", open: "", sessionAlive: true, heartbeat: clock.now, updatedAt: clock.now)
        let s = mgr.syncFromStore(proxy: proxy, currentDocument: docReal, fieldAllowsVoice: true)
        expect(s?.didSetMarked == true && proxy.renderedDocument == "已绑定", "dictation writes into upgraded real document")

        // Subsequent switch to a different real document cancels!
        let docOther = UUID()
        let proxyOther = FakeTextDocumentProxy()
        mgr.handleFieldChanged(to: docOther, fieldAllowsVoice: true, proxy: proxyOther)
        expect(mgr.displayPhase == .idle && proxyOther.calls.isEmpty, "switching away from real bound document cancels without touching other field")
    }

    // 2. Host that NEVER gives a documentIdentifier (nil throughout) keeps working cleanly.
    do {
        let store = FakeVoiceStore()
        let lease = KeyTaoVoiceLeaseCoordinator()
        let clock = FakeClock(31_000)
        let proxy = FakeTextDocumentProxy()

        store.command = KeyTaoVoiceCommand(
            seq: 1, kind: .start, dictationId: "d-always-nil", requestedAt: clock.now,
            keyboardInstanceId: "kb-0", noJump: false, modelPath: sampleModel.path, modelVersion: sampleModel.version
        )
        clock.advance(by: 3)
        let mgr = KeyTaoVoiceSessionManager(
            instanceId: "kb-always-nil",
            store: store,
            lease: lease,
            nowProvider: { clock.now },
            postCommandNotification: {},
            openAppURL: { _, cb in cb(true) }
        )
        store.state = KeyTaoVoiceState(seq: 2, dictationId: "d-always-nil", phase: .listening, fixed: "无ID宿主", open: "", sessionAlive: true, heartbeat: clock.now, updatedAt: clock.now)
        _ = mgr.syncOnAppear(proxy: proxy, currentDocument: nil, fieldAllowsVoice: true)
        expect(proxy.renderedDocument == "无ID宿主", "nil-only host marks text")
        clock.advance(by: 1)
        store.state = KeyTaoVoiceState(seq: 3, dictationId: "d-always-nil", phase: .finished, fixed: "无ID宿主完成", open: "", sessionAlive: true, heartbeat: clock.now, updatedAt: clock.now)
        _ = mgr.syncFromStore(proxy: proxy, currentDocument: nil, fieldAllowsVoice: true)
        expect(proxy.committedText == "无ID宿主完成" && proxy.markedText == nil, "nil-only host commits cleanly")
    }

    // 3. Second documentIdentifier change within 0.5 s after appear BEFORE any text was written -> rebinds instead of cancelling!
    //    Once text IS written (even within 0.5 s) OR after 0.5 s -> cancels instead of rebinding!
    do {
        let store = FakeVoiceStore()
        let lease = KeyTaoVoiceLeaseCoordinator()
        let clock = FakeClock(32_000)
        let docFormer = UUID()
        let docActual = UUID()
        let docThird = UUID()
        let proxy = FakeTextDocumentProxy()
        let proxyThird = FakeTextDocumentProxy()

        store.command = KeyTaoVoiceCommand(
            seq: 1, kind: .start, dictationId: "d-rebind", requestedAt: clock.now,
            keyboardInstanceId: "kb-0", noJump: false, modelPath: sampleModel.path, modelVersion: sampleModel.version
        )
        clock.advance(by: 4)
        let mgr = KeyTaoVoiceSessionManager(
            instanceId: "kb-rebind",
            store: store,
            lease: lease,
            nowProvider: { clock.now },
            postCommandNotification: {},
            openAppURL: { _, cb in cb(true) }
        )
        // Appears while proxy still reports former document, before any text arrived.
        store.state = KeyTaoVoiceState(seq: 2, dictationId: "d-rebind", phase: .listening, fixed: "", open: "", sessionAlive: true, heartbeat: clock.now, updatedAt: clock.now)
        _ = mgr.syncOnAppear(proxy: proxy, currentDocument: docFormer, fieldAllowsVoice: true)
        expect(mgr.displayPhase == .listening, "adopted on appear with former doc")

        // 0.2 s later (within 0.5 s, before any text written), real docActual arrives -> rebinds!
        clock.advance(by: 0.2)
        mgr.handleFieldChanged(to: docActual, fieldAllowsVoice: true, proxy: proxy)
        expect(mgr.displayPhase == .listening && store.writtenCommands.isEmpty,
               "change within 0.5 s before any text was written rebinds instead of cancelling")

        // Text now arrives and writes into docActual.
        clock.advance(by: 0.1)
        store.state = KeyTaoVoiceState(seq: 3, dictationId: "d-rebind", phase: .listening, fixed: "已经出字", open: "", sessionAlive: true, heartbeat: clock.now, updatedAt: clock.now)
        let s = mgr.syncFromStore(proxy: proxy, currentDocument: docActual, fieldAllowsVoice: true)
        expect(s?.didSetMarked == true && proxy.renderedDocument == "已经出字", "text written to rebound docActual")

        // Still within 0.5 s (0.35 s since appear), but text WAS already written -> switching to docThird MUST cancel!
        clock.advance(by: 0.05)
        mgr.handleFieldChanged(to: docThird, fieldAllowsVoice: true, proxy: proxyThird)
        expect(mgr.displayPhase == .idle && store.writtenCommands.last?.kind == .cancel && proxyThird.calls.isEmpty,
               "after text was written, field change even within 0.5 s cancels and writes nothing to new field")
    }

    // 4. Change AFTER 0.5 s (even before text was written) MUST cancel!
    do {
        let store = FakeVoiceStore()
        let lease = KeyTaoVoiceLeaseCoordinator()
        let clock = FakeClock(33_000)
        let doc1 = UUID()
        let doc2 = UUID()
        let proxy1 = FakeTextDocumentProxy()
        let proxy2 = FakeTextDocumentProxy()

        store.command = KeyTaoVoiceCommand(
            seq: 1, kind: .start, dictationId: "d-after-half", requestedAt: clock.now,
            keyboardInstanceId: "kb-0", noJump: false, modelPath: sampleModel.path, modelVersion: sampleModel.version
        )
        clock.advance(by: 4)
        let mgr = KeyTaoVoiceSessionManager(
            instanceId: "kb-after-half",
            store: store,
            lease: lease,
            nowProvider: { clock.now },
            postCommandNotification: {},
            openAppURL: { _, cb in cb(true) }
        )
        store.state = KeyTaoVoiceState(seq: 2, dictationId: "d-after-half", phase: .listening, fixed: "", open: "", sessionAlive: true, heartbeat: clock.now, updatedAt: clock.now)
        _ = mgr.syncOnAppear(proxy: proxy1, currentDocument: doc1, fieldAllowsVoice: true)

        clock.advance(by: 0.6) // > 0.5 s
        mgr.handleFieldChanged(to: doc2, fieldAllowsVoice: true, proxy: proxy2)
        expect(mgr.displayPhase == .idle && store.writtenCommands.last?.kind == .cancel && proxy2.calls.isEmpty,
               "field change after 0.5 s cancels even if no text was written yet")
    }

    // 5. No-jump dictation that started with nil documentIdentifier follows the same late-bind & 0.5 s rebind rules.
    do {
        let store = FakeVoiceStore()
        let lease = KeyTaoVoiceLeaseCoordinator()
        let clock = FakeClock(34_000)
        let doc1 = UUID()
        let doc2 = UUID()
        let proxy = FakeTextDocumentProxy()

        store.state = KeyTaoVoiceState(seq: 1, dictationId: "", phase: .idle, sessionAlive: true, audioReady: true, heartbeat: clock.now - 0.2, updatedAt: clock.now - 0.2)
        let mgr = KeyTaoVoiceSessionManager(
            instanceId: "kb-nojump-nil",
            store: store,
            lease: lease,
            nowProvider: { clock.now },
            postCommandNotification: {},
            openAppURL: { _, cb in cb(true) }
        )
        _ = mgr.startDictation(model: sampleModel, currentDocument: nil, dictationId: "d-nj-nil")
        // First real id arrives at +0.1 s -> replaces nil.
        clock.advance(by: 0.1)
        mgr.handleFieldChanged(to: doc1, fieldAllowsVoice: true, proxy: proxy)
        expect(mgr.displayPhase == .listening, "no-jump started with nil upgrades to doc1")
        // Second change within 0.5 s before any text -> rebinds to doc2!
        clock.advance(by: 0.15)
        mgr.handleFieldChanged(to: doc2, fieldAllowsVoice: true, proxy: proxy)
        expect(mgr.displayPhase == .listening, "no-jump started with nil rebinds within 0.5 s before text")
        store.state = KeyTaoVoiceState(seq: 2, dictationId: "d-nj-nil", phase: .listening, fixed: "免跳转出字", open: "", sessionAlive: true, heartbeat: clock.now, updatedAt: clock.now)
        let s = mgr.syncFromStore(proxy: proxy, currentDocument: doc2, fieldAllowsVoice: true)
        expect(s?.didSetMarked == true && proxy.renderedDocument == "免跳转出字", "no-jump writes to rebound doc2")
    }
}

private func testTypingKeyWhileVoiceMarkedTextClearsVoiceBeforeRime(theme: KeyTaoImeTheme, baseConfig: KeyTaoIOSImeConfig) {
    final class OrderedProxy: KeyTaoVoiceTextProxy {
        var events: [String] = []
        private(set) var markedText: String? = nil
        private(set) var committedText: String = ""
        private(set) var rimePreedit: String = ""
        var rimeComposing = false
        var voiceActiveProvider: () -> Bool = { false }
        var overlapDetected = false

        private func checkInvariant() {
            if voiceActiveProvider() && rimeComposing {
                overlapDetected = true
            }
        }

        func setMarkedText(_ markedText: String, selectedRange: NSRange) {
            checkInvariant()
            events.append("proxy:setMarked(\(markedText))")
            self.markedText = markedText
        }

        func unmarkText() {
            checkInvariant()
            events.append("proxy:unmark")
            if let marked = markedText {
                committedText += marked
                markedText = nil
            }
        }

        func insertText(_ text: String) {
            checkInvariant()
            events.append("proxy:insert(\(text))")
            markedText = nil
            committedText += text
        }

        func rimeSetPreedit(_ preedit: String) {
            rimeComposing = !preedit.isEmpty
            rimePreedit = preedit
            checkInvariant()
            events.append("rime:preedit(\(preedit))")
        }
    }

    final class CoexistenceDelegate: KeyTaoIOSKeyboardViewDelegate {
        let proxy: OrderedProxy
        let voiceManager: KeyTaoVoiceSessionManager
        var events: [String] { proxy.events }

        init(proxy: OrderedProxy, voiceManager: KeyTaoVoiceSessionManager) {
            self.proxy = proxy
            self.voiceManager = voiceManager
        }

        private func cancelVoiceOnUserInteraction() {
            guard voiceManager.isActive else { return }
            proxy.events.append("controller:cancelVoice")
            voiceManager.cancelDictation(proxy: proxy, clearProxyMarkedText: true)
        }

        func keyboardViewDidUserInteract(_ view: KeyTaoIOSKeyboardView) {
            cancelVoiceOnUserInteraction()
        }

        func keyboardView(_ view: KeyTaoIOSKeyboardView, didTrigger command: KeyTaoKeyCommand) {
            if voiceManager.isActive {
                proxy.events.append("controller:lateCancelInCommand")
                cancelVoiceOnUserInteraction()
            }
            if command.type == KeyTaoCommandType.input, let val = command.value {
                proxy.events.append("rime:key(\(val))")
                proxy.rimeSetPreedit(val)
            }
        }

        func keyboardViewWillEnterDirectInputPage(_ view: KeyTaoIOSKeyboardView) -> Bool { false }
        func keyboardViewWillBeginChord(_ view: KeyTaoIOSKeyboardView) -> Bool { false }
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

    let store = FakeVoiceStore()
    let lease = KeyTaoVoiceLeaseCoordinator()
    let clock = FakeClock(40_000)
    let doc = UUID()
    let proxy = OrderedProxy()

    store.state = KeyTaoVoiceState(seq: 1, dictationId: "", phase: .idle, sessionAlive: true, audioReady: true, heartbeat: clock.now - 0.2, updatedAt: clock.now - 0.2)
    let mgr = KeyTaoVoiceSessionManager(
        instanceId: "kb-coexist",
        store: store,
        lease: lease,
        nowProvider: { clock.now },
        postCommandNotification: {},
        openAppURL: { _, cb in cb(true) }
    )
    proxy.voiceActiveProvider = { mgr.isActive }

    let engine = KeyTaoIOSEngine()
    let view = KeyTaoIOSKeyboardView(engine: engine, config: baseConfig, theme: theme, state: .empty)
    let delegate = CoexistenceDelegate(proxy: proxy, voiceManager: mgr)
    view.delegate = delegate
    mgr.onDisplayStateChanged = { phase, _ in
        view.updateVoiceInput(featureAvailable: true, fieldAllowed: true, phase: phase)
    }
    view.frame = CGRect(x: 0, y: 0, width: 390, height: baseConfig.candidateBarHeightDp + baseConfig.keyboardHeightDp)
    view.layoutSubviews()

    // Start dictation and put voice marked text on screen.
    _ = mgr.startDictation(model: sampleModel, currentDocument: doc, dictationId: "d-type-cancel")
    clock.advance(by: 0.2)
    store.state = KeyTaoVoiceState(seq: 2, dictationId: "d-type-cancel", phase: .listening, fixed: "语音预览", open: "", sessionAlive: true, heartbeat: clock.now, updatedAt: clock.now)
    _ = mgr.syncFromStore(proxy: proxy, currentDocument: doc, fieldAllowsVoice: true)
    expect(proxy.markedText == "语音预览" && view.voiceDisplayPhase == .listening, "voice marked text visible before typing")
    proxy.events.removeAll()

    // Tap letter 'q' on the real keyboard view while voice marked text is on screen.
    guard let qElem = accessibilityElement(in: view, matching: { $0.accessibilityLabel == "q" }) else {
        expect(false, "letter q element must exist")
        return
    }
    let qCenter = CGPoint(x: qElem.accessibilityFrameInContainerSpace.midX, y: qElem.accessibilityFrameInContainerSpace.midY)
    view.tapForTesting(at: qCenter, timestamp: 10.0)

    expect(!proxy.overlapDetected, "voice marked text and Rime composition never overlap")
    expect(proxy.events == [
        "controller:cancelVoice",
        "proxy:setMarked()",
        "proxy:unmark",
        "rime:key(q)",
        "rime:preedit(q)",
    ], "exact order: clear voice marked text first, then key reaches Rime without marking host, got \(proxy.events)")
    expect(proxy.committedText == "" && proxy.markedText == nil && proxy.rimePreedit == "q", "voice marked text cleared and Rime preedit stays in candidate bar")
    expect(store.writtenCommands.last?.kind == .cancel && !mgr.isActive, "voice dictation cancelled and inactive")
}

// MARK: - Optional Screenshot Renderer (--render-shots <manifest-json> <out-dir>)

private struct ShotSpec: Decodable {
    let name: String
    let themeJsonPath: String
    let backgroundDir: String
    let phase: String // "listening", "with-text", "converting"
    let text: String?
}

private func drawPreviewFrame(keyboard: KeyTaoIOSKeyboardView, text: String?, dark: Bool, outURL: URL) {
    let scale: CGFloat = 2.0
    let kbW = keyboard.bounds.width
    let kbH = keyboard.bounds.height
    let fieldH: CGFloat = text != nil ? 46 : 0
    let totalH = fieldH + kbH
    let pxW = Int((kbW * scale).rounded())
    let pxH = Int((totalH * scale).rounded())

    var bytes = [UInt8](repeating: 0, count: pxW * pxH * 4)
    let space = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    let ctx = CGContext(
        data: &bytes, width: pxW, height: pxH, bitsPerComponent: 8, bytesPerRow: pxW * 4,
        space: space, bitmapInfo: bitmapInfo
    )!
    ctx.translateBy(x: 0, y: CGFloat(pxH))
    ctx.scaleBy(x: scale, y: -scale)

    UIGraphicsPushContext(ctx)
    // Optional realistic host input strip showing live voice marked text above the keyboard.
    if let text {
        let stripBg = dark
            ? UIColor(red: 28/255, green: 28/255, blue: 30/255, alpha: 1)
            : UIColor(red: 242/255, green: 242/255, blue: 247/255, alpha: 1)
        stripBg.setFill()
        UIBezierPath(rect: CGRect(x: 0, y: 0, width: kbW, height: fieldH)).fill()

        let pillBg = dark
            ? UIColor(red: 44/255, green: 44/255, blue: 46/255, alpha: 1)
            : UIColor.white
        let pillRect = CGRect(x: 12, y: 7, width: kbW - 24, height: fieldH - 14)
        pillBg.setFill()
        UIBezierPath(roundedRect: pillRect, cornerRadius: 16).fill()

        let textColor = dark ? UIColor.white : UIColor(red: 24/255, green: 24/255, blue: 28/255, alpha: 1)
        let markColor = dark
            ? UIColor(red: 100/255, green: 168/255, blue: 1, alpha: 0.24)
            : UIColor(red: 0, green: 122/255, blue: 1, alpha: 0.14)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 15, weight: .regular),
            .foregroundColor: textColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .backgroundColor: markColor,
        ]
        let nsText = NSAttributedString(string: text, attributes: attrs)
        let textSize = nsText.size()
        nsText.draw(at: CGPoint(x: pillRect.minX + 14, y: pillRect.midY - textSize.height / 2))
    }

    ctx.saveGState()
    ctx.translateBy(x: 0, y: fieldH)
    keyboard.draw(keyboard.bounds)
    ctx.restoreGState()
    UIGraphicsPopContext()

    savePNG(width: pxW, height: pxH, bytes: bytes, to: outURL)
}

private func runRenderShots(manifestPath: String, outDir: String, baseConfig: KeyTaoIOSImeConfig) {
    let data = try! Data(contentsOf: URL(fileURLWithPath: manifestPath))
    let specs = try! JSONDecoder().decode([ShotSpec].self, from: data)
    let outURL = URL(fileURLWithPath: outDir, isDirectory: true)
    try? FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

    let engine = KeyTaoIOSEngine()
    for spec in specs {
        let themeData = try! Data(contentsOf: URL(fileURLWithPath: spec.themeJsonPath))
        var theme = try! JSONDecoder().decode(KeyTaoImeTheme.self, from: themeData)
        // Clear UIVisualEffectView material only for offscreen headless CGContext rendering
        // so the theme's resolved translucent surface/gradient paints into the bitmap.
        if theme.mobile.candidateBar.material != nil {
            theme.mobile.candidateBar.material = nil
        }
        let view = KeyTaoIOSKeyboardView(engine: engine, config: baseConfig, theme: theme, state: .empty)
        view.frame = CGRect(x: 0, y: 0, width: 390, height: baseConfig.candidateBarHeightDp + baseConfig.keyboardHeightDp)
        view.layoutSubviews()

        switch spec.phase {
        case "listening":
            view.setVoiceDisplayForTesting(
                phase: .listening,
                levels: [0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.05, 0.12, 0.08, 0.15, 0.10, 0.06, 0.04, 0.0]
            )
        case "with-text":
            view.setVoiceDisplayForTesting(
                phase: .listening,
                levels: [0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.18, 0.45, 0.82, 0.60, 0.95, 0.72, 0.40, 0.88, 0.65, 0.35, 0.50, 0.22]
            )
        case "converting":
            view.setVoiceDisplayForTesting(phase: .converting, spinnerAngle: -.pi / 3)
        default:
            break
        }
        view.layoutSubviews()
        let isDark = theme.ui.effectiveColorScheme == "dark"
        drawPreviewFrame(
            keyboard: view,
            text: spec.text,
            dark: isDark,
            outURL: outURL.appendingPathComponent("keyboard-\(spec.name).png")
        )
    }
    print("Rendered \(specs.count) voice keyboard screenshots to \(outDir)")
}

// MARK: - Main

let args = CommandLine.arguments
guard args.count >= 3 else {
    fputs("Usage: voice-tests <theme.json> <keyboard.json> [--render-shots <manifest.json> <out-dir>]\n", stderr)
    exit(2)
}

stubThemeJSON = try! String(contentsOfFile: args[1], encoding: .utf8)
stubKeyboardJSON = try! String(contentsOfFile: args[2], encoding: .utf8)

let theme = try! JSONDecoder().decode(KeyTaoImeTheme.self, from: stubThemeJSON.data(using: .utf8)!)
let config = try! JSONDecoder().decode(KeyTaoIOSImeConfig.self, from: stubKeyboardJSON.data(using: .utf8)!)

if args.count >= 6 && args[3] == "--render-shots" {
    runRenderShots(manifestPath: args[4], outDir: args[5], baseConfig: config)
    exit(0)
}

private func testLeaveEventsAndReturnDiagnostics() {
    // 1. Each leave event commits own underlined text via unmarkText() only, claims on disk, sends cancel;
    // subsequent leave events are no-ops.
    for event in [KeyTaoVoiceLeaveEvent.viewWillDisappear, .hostWillResignActive, .hostDidEnterBackground] {
        let store = FakeVoiceStore()
        let lease = KeyTaoVoiceLeaseCoordinator()
        let clock = FakeClock(50_000)
        let docA = UUID()
        let proxy = FakeTextDocumentProxy()

        store.state = KeyTaoVoiceState(
            seq: 1, dictationId: "", phase: .idle,
            sessionAlive: true, audioReady: true, heartbeat: clock.now, updatedAt: clock.now
        )
        let mgr = KeyTaoVoiceSessionManager(
            instanceId: "kb-leave-\(event.rawValue)",
            store: store,
            lease: lease,
            nowProvider: { clock.now },
            postCommandNotification: {},
            openAppURL: { _, done in done(true) }
        )
        let start = mgr.startDictation(model: sampleModel, currentDocument: docA, dictationId: "d-\(event.rawValue)")
        expect(start == .startedNoJump(dictationId: "d-\(event.rawValue)"), "\(event.rawValue): started no-jump")

        store.state = KeyTaoVoiceState(
            seq: 2, dictationId: "d-\(event.rawValue)", phase: .listening,
            fixed: "锁屏前", open: "的词", level: 0.4, heard: true,
            sessionAlive: true, audioReady: true, heartbeat: clock.now, updatedAt: clock.now
        )
        _ = mgr.syncFromStore(proxy: proxy, currentDocument: docA, fieldAllowsVoice: true)
        expect(proxy.markedText == "锁屏前的词" && proxy.committedText == "", "\(event.rawValue): marked text in proxy")

        let callsBefore = proxy.calls.count
        let cmdsBefore = store.writtenCommands.count
        let r1 = mgr.handleLeave(event: event, proxy: proxy, currentDocument: docA)
        expect(r1.hadMarkedText && r1.committed && r1.phaseBefore == .listening,
               "\(event.rawValue): leave reported hadMarkedText and committed")
        expect(proxy.committedText == "锁屏前的词" && proxy.markedText == nil,
               "\(event.rawValue): underlined text left standing as normal text")
        let leaveCalls = Array(proxy.calls.dropFirst(callsBefore))
        expect(leaveCalls == [.unmarkText],
               "\(event.rawValue): used unmarkText only, never erase+reinsert (got \(leaveCalls))")
        expect(store.isCommitted(dictationId: "d-\(event.rawValue)"),
               "\(event.rawValue): recorded commit in claims store")
        expect(store.writtenCommands.count == cmdsBefore + 1 && store.writtenCommands.last?.kind == .cancel,
               "\(event.rawValue): sent cancel command")
        expect(mgr.displayPhase == .idle && !mgr.isActive, "\(event.rawValue): keyboard returned to idle")

        // Second leave event immediately afterward must be a no-op
        let r2 = mgr.handleLeave(event: .viewWillDisappear, proxy: proxy, currentDocument: docA)
        expect(!r2.hadMarkedText && !r2.committed, "\(event.rawValue): repeated leave is no-op")
        expect(proxy.calls.count == callsBefore + 1 && store.writtenCommands.count == cmdsBefore + 1,
               "\(event.rawValue): no extra proxy or command calls on second leave")

        // Late finished state for the same id is ignored completely
        store.state = KeyTaoVoiceState(
            seq: 3, dictationId: "d-\(event.rawValue)", phase: .finished,
            fixed: "锁屏前的词加尾巴", open: "", updatedAt: clock.now
        )
        let late = mgr.syncFromStore(proxy: proxy, currentDocument: docA, fieldAllowsVoice: true)
        expect(late?.ignoredReason == "already_committed" && proxy.committedText == "锁屏前的词",
               "\(event.rawValue): late finished state ignored without doubling")
    }

    // 2. Leave with NO underlined text yet (jump or before speech) does nothing and leaves dictation running
    do {
        let store = FakeVoiceStore()
        let lease = KeyTaoVoiceLeaseCoordinator()
        let clock = FakeClock(51_000)
        let docA = UUID()
        let proxy = FakeTextDocumentProxy()

        let mgr = KeyTaoVoiceSessionManager(
            instanceId: "kb-leave-jump",
            store: store,
            lease: lease,
            nowProvider: { clock.now },
            postCommandNotification: {},
            openAppURL: { _, done in done(true) }
        )
        _ = mgr.startDictation(model: sampleModel, currentDocument: docA, dictationId: "d-jump-leave")
        let cmdsBefore = store.writtenCommands.count
        let res = mgr.handleLeave(event: .hostWillResignActive, proxy: proxy, currentDocument: docA)
        expect(!res.hadMarkedText && !res.committed, "jump leave without marked text does not commit")
        expect(store.writtenCommands.count == cmdsBefore && !store.isCommitted(dictationId: "d-jump-leave"),
               "jump leave sends no cancel and does not claim commit")
        expect(proxy.calls.isEmpty, "jump leave does not touch proxy")
    }

    // 3. syncOnAppearWithDiagnostics classifies same / other / none
    do {
        let store = FakeVoiceStore()
        let lease = KeyTaoVoiceLeaseCoordinator()
        let clock = FakeClock(52_000)
        let docA = UUID()
        let docB = UUID()
        let proxyA = FakeTextDocumentProxy()
        let proxyB = FakeTextDocumentProxy()

        let mgr = KeyTaoVoiceSessionManager(
            instanceId: "kb-ret",
            store: store,
            lease: lease,
            nowProvider: { clock.now },
            postCommandNotification: {},
            openAppURL: { _, done in done(true) }
        )

        // Idle store -> none
        let noneRes = mgr.syncOnAppearWithDiagnostics(proxy: proxyA, currentDocument: docA, fieldAllowsVoice: true)
        expect(noneRes.fieldStatus == .none, "return with idle store classifies as none")

        // Finished dictation bound to docA -> same on docA, other on docB
        store.binding = KeyTaoVoiceBinding(dictationId: "d-ret-1", document: docA.uuidString, writtenAt: clock.now)
        store.state = KeyTaoVoiceState(
            seq: 5, dictationId: "d-ret-1", phase: .finished,
            fixed: "回来后的词", open: "", updatedAt: clock.now
        )
        let otherRes = mgr.syncOnAppearWithDiagnostics(proxy: proxyB, currentDocument: docB, fieldAllowsVoice: true)
        expect(otherRes.fieldStatus == .other && proxyB.renderedDocument == "",
               "return on docB classifies as other and writes nothing")

        let store2 = FakeVoiceStore()
        let lease2 = KeyTaoVoiceLeaseCoordinator()
        let mgr2 = KeyTaoVoiceSessionManager(
            instanceId: "kb-ret-2",
            store: store2,
            lease: lease2,
            nowProvider: { clock.now },
            postCommandNotification: {},
            openAppURL: { _, done in done(true) }
        )
        store2.binding = KeyTaoVoiceBinding(dictationId: "d-ret-2", document: docA.uuidString, writtenAt: clock.now)
        store2.state = KeyTaoVoiceState(
            seq: 5, dictationId: "d-ret-2", phase: .finished,
            fixed: "回来后的词", open: "", updatedAt: clock.now
        )
        let sameRes = mgr2.syncOnAppearWithDiagnostics(proxy: proxyA, currentDocument: docA, fieldAllowsVoice: true)
        expect(sameRes.fieldStatus == .same && proxyA.committedText == "回来后的词",
               "return on docA classifies as same and commits once")
    }
}

private func testTinyAsrModelDecodeAndCommandVersionForwarding() {
    let dir = makeTempDir("tinyasr-kb")
    defer { try? FileManager.default.removeItem(at: dir) }
    let modelsRoot = dir.appendingPathComponent("speech-models", isDirectory: true)
    let tinyDir = modelsRoot.appendingPathComponent("tinyasr", isDirectory: true)
    let v1Dir = tinyDir.appendingPathComponent("0123456789abcdef", isDirectory: true)
    let v2Dir = tinyDir.appendingPathComponent("fedcba9876543210", isDirectory: true)
    try! FileManager.default.createDirectory(at: v1Dir, withIntermediateDirectories: true)
    try! FileManager.default.createDirectory(at: v2Dir, withIntermediateDirectories: true)
    let v1Path = v1Dir.appendingPathComponent("tinyasr.json").path
    let v2Path = v2Dir.appendingPathComponent("tinyasr.json").path

    let jsonV1 = "{\"path\":\"\(v1Path)\",\"version\":\"0123456789abcdef\"}"
    let decodedV1 = KeyTaoVoiceInstalledModel.decode(json: jsonV1)
    expect(decodedV1 == KeyTaoVoiceInstalledModel(path: v1Path, version: "0123456789abcdef"),
           "TinyASR installed model JSON decodes path and version")
    expect(KeyTaoVoiceInstalledModel.decode(json: "{\"path\":\"\(v1Path)\",\"version\":\"  \"}") == nil,
           "blank version rejected")
    expect(KeyTaoVoiceInstalledModel.decode(json: nil) == nil, "nil JSON rejected")

    let store = FakeVoiceStore()
    let lease = KeyTaoVoiceLeaseCoordinator()
    let clock = FakeClock(60_000)
    let docA = UUID()
    let mgr = KeyTaoVoiceSessionManager(
        instanceId: "kb-tinyasr",
        store: store,
        lease: lease,
        nowProvider: { clock.now },
        postCommandNotification: {},
        openAppURL: { _, done in done(true) }
    )

    // Jump start carries TinyASR v1 path and version.
    let out1 = mgr.startDictation(model: decodedV1!, currentDocument: docA, dictationId: "d-t1")
    if case .openedApp(let id, _) = out1 {
        expect(id == "d-t1", "cold start opens App for TinyASR")
    } else {
        expect(false, "cold start should open App")
    }
    expect(store.command?.modelPath == v1Path && store.command?.modelVersion == "0123456789abcdef",
           "jump command carries TinyASR v1 path and version")

    // Warm no-jump start after language change carries TinyASR v2 path and version.
    store.state = KeyTaoVoiceState(
        seq: 2, dictationId: "", phase: .idle,
        sessionAlive: true, audioReady: true, heartbeat: clock.now, updatedAt: clock.now
    )
    let modelV2 = KeyTaoVoiceInstalledModel(path: v2Path, version: "fedcba9876543210")
    let out2 = mgr.startDictation(model: modelV2, currentDocument: docA, dictationId: "d-t2")
    expect(out2 == .startedNoJump(dictationId: "d-t2"), "warm start stays no-jump after language change")
    expect(store.command?.modelPath == v2Path && store.command?.modelVersion == "fedcba9876543210",
           "no-jump command carries updated TinyASR v2 path and version")
    expect(!FileManager.default.fileExists(atPath: tinyDir.appendingPathComponent("last-language").path),
           "keyboard never writes tinyasr/last-language")
}

private func testVoiceBarWaveRetainCycleSingleSourceVisibilityAndReduceMotion(
    theme: KeyTaoImeTheme,
    baseConfig: KeyTaoIOSImeConfig
) {
    // 1. Finding 2: loud old state.json + silent level.bin -> silent bars (single source = level.bin).
    do {
        let dir = makeTempDir("single-source")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = KeyTaoVoiceStore(baseURL: dir)
        let lease = KeyTaoVoiceLeaseCoordinator()
        let clock = FakeClock(70_000)
        let doc = UUID()
        let proxy = FakeTextDocumentProxy()
        var displayChanges = 0

        try! store.writeState(KeyTaoVoiceState(
            seq: 1, dictationId: "", phase: .idle,
            sessionAlive: true, audioReady: true, heartbeat: clock.now, updatedAt: clock.now
        ))
        let mgr = KeyTaoVoiceSessionManager(
            instanceId: "kb-single-source",
            store: store,
            lease: lease,
            nowProvider: { clock.now },
            postCommandNotification: {},
            openAppURL: { _, done in done(true) }
        )
        let view = KeyTaoIOSKeyboardView(engine: KeyTaoIOSEngine(), config: baseConfig, theme: theme, state: .empty)
        view.frame = CGRect(x: 0, y: 0, width: 390, height: baseConfig.candidateBarHeightDp + baseConfig.keyboardHeightDp)
        view.voiceLiveLevelProvider = { [weak mgr] in mgr?.readLiveLevelSample() }
        mgr.onDisplayStateChanged = { phase, _ in
            displayChanges += 1
            view.updateVoiceInput(featureAvailable: true, fieldAllowed: true, phase: phase)
        }
        mgr.onActiveChanged = { active in
            view.setVoiceAnimationVisible(active)
        }

        _ = mgr.startDictation(model: sampleModel, currentDocument: doc, dictationId: "d-ss")
        view.layoutSubviews()
        let countAfterStart = displayChanges

        // Write loud old state.json (level = 0.95) and silent level.bin (level = 0.0).
        clock.advance(by: 0.1)
        try! store.writeState(KeyTaoVoiceState(
            seq: 2, dictationId: "d-ss", phase: .listening, fixed: "", open: "",
            level: 0.95, sessionAlive: true, heartbeat: clock.now, updatedAt: clock.now
        ))
        store.writeLiveLevel(dictationId: "d-ss", level: 0.0, now: clock.now)
        _ = mgr.syncFromStore(proxy: proxy, currentDocument: doc, fieldAllowsVoice: true)
        expect(displayChanges == countAfterStart,
               "loud state.json level must not re-trigger display state updates while listening")
        for step in 0..<24 {
            clock.advance(by: 0.025)
            store.writeLiveLevel(dictationId: "d-ss", level: 0.0, now: clock.now)
            if step % 6 == 0 {
                _ = mgr.syncFromStore(proxy: proxy, currentDocument: doc, fieldAllowsVoice: true)
            }
            view.voiceBarWaveView.advanceFrameForTesting(dt: 1.0 / 60.0)
        }
        let maxSilent = view.voiceBarWaveView.displayedLevelSnapshot.max() ?? -1
        expect(maxSilent == 0, "loud old state.json + silent level.bin must give silent bars (max=\(maxSilent))")

        // Now write loud level.bin -> bars rise cleanly.
        for _ in 0..<12 {
            clock.advance(by: 0.025)
            store.writeLiveLevel(dictationId: "d-ss", level: 0.6, now: clock.now)
            view.voiceBarWaveView.advanceFrameForTesting(dt: 1.0 / 60.0)
        }
        let maxLoud = view.voiceBarWaveView.displayedLevelSnapshot.max() ?? 0
        expect(maxLoud > 0.5, "loud level.bin drives wave bars visibly (max=\(maxLoud))")
    }

    // 2. Finding 4: CADisplayLink holds KeyTaoVoiceBarWaveView weakly (no retain cycle).
    weak var weakWave: KeyTaoVoiceBarWaveView?
    autoreleasepool {
        let wave = KeyTaoVoiceBarWaveView(frame: CGRect(x: 0, y: 0, width: 390, height: 44))
        wave.isAttachedToWindowProvider = { true }
        wave.reduceMotionProvider = { false }
        wave.configure(phase: .listening, accentColor: .systemBlue, closeMinX: 340)
        expect(wave.isAnimating, "display link starts when attached, visible, and listening")
        weakWave = wave
    }
    expect(weakWave == nil, "CADisplayLink must hold KeyTaoVoiceBarWaveView weakly so it deallocates without retain cycle")

    // 3. Finding 4: stops on disappear/deactivate even if window persists, restarts only when visible & listening.
    do {
        let store = FakeVoiceStore()
        let lease = KeyTaoVoiceLeaseCoordinator()
        let clock = FakeClock(71_000)
        let doc = UUID()
        store.state = KeyTaoVoiceState(seq: 1, dictationId: "", phase: .idle, sessionAlive: true, audioReady: true, heartbeat: clock.now, updatedAt: clock.now)
        let mgr = KeyTaoVoiceSessionManager(
            instanceId: "kb-vis",
            store: store,
            lease: lease,
            nowProvider: { clock.now },
            postCommandNotification: {},
            openAppURL: { _, done in done(true) }
        )
        let wave = KeyTaoVoiceBarWaveView(frame: CGRect(x: 0, y: 0, width: 390, height: 44))
        wave.isAttachedToWindowProvider = { true }
        wave.reduceMotionProvider = { false }
        mgr.onDisplayStateChanged = { phase, _ in
            wave.configure(phase: phase, accentColor: .systemBlue, closeMinX: 340)
        }
        mgr.onActiveChanged = { active in
            wave.setHostVisible(active)
        }

        _ = mgr.startDictation(model: sampleModel, currentDocument: doc, dictationId: "d-vis")
        expect(wave.isAnimating, "animating while visible and listening")

        // Deactivate (like viewWillDisappear before any marked text arrives) while window stays attached.
        mgr.deactivate()
        expect(!wave.isAnimating, "display link stops on deactivate even while phase stays .listening")

        // Re-appear while still listening -> resumes.
        mgr.activate()
        expect(wave.isAnimating, "display link restarts when visible again and listening")

        // End dictation -> stops; toggling visible while idle does NOT restart.
        wave.configure(phase: .idle, accentColor: .systemBlue, closeMinX: 340)
        expect(!wave.isAnimating, "display link stops when idle")
        wave.setHostVisible(false)
        wave.setHostVisible(true)
        expect(!wave.isAnimating, "display link stays stopped when visible and idle")
    }

    // 4. Finding 4: Reduce Motion stands still like on Mac, including mid-dictation toggles.
    do {
        var reduceMotion = false
        var sampleTs = 0.0
        var sampleLevel: Float = 0.8
        let view = KeyTaoIOSKeyboardView(engine: KeyTaoIOSEngine(), config: baseConfig, theme: theme, state: .empty)
        view.frame = CGRect(x: 0, y: 0, width: 390, height: baseConfig.candidateBarHeightDp + baseConfig.keyboardHeightDp)
        let wave = view.voiceBarWaveView
        wave.isAttachedToWindowProvider = { true }
        wave.reduceMotionProvider = { reduceMotion }
        view.voiceLiveLevelProvider = {
            sampleTs += 0.025
            return (level: sampleLevel, timestamp: sampleTs)
        }
        view.updateVoiceInput(featureAvailable: true, fieldAllowed: true, phase: .listening)
        view.layoutSubviews()
        expect(wave.isAnimating, "animates normally when Reduce Motion is off")

        // Enable Reduce Motion mid-dictation -> display link stops immediately and bars stand still.
        reduceMotion = true
        wave.handleReduceMotionDidChange()
        expect(!wave.isAnimating, "Reduce Motion turned on mid-dictation stops display link immediately")
        let imgQuietRM = renderPixels(view)
        sampleLevel = 0.0
        wave.advanceFrameForTesting(dt: 1.0 / 60.0)
        let imgAfterTickRM = renderPixels(view)
        expect(imgQuietRM.bytes == imgAfterTickRM.bytes,
               "bars stand completely still under Reduce Motion despite live level changes")

        // Disable Reduce Motion mid-dictation -> display link resumes.
        reduceMotion = false
        wave.handleReduceMotionDidChange()
        expect(wave.isAnimating, "Reduce Motion turned off mid-dictation resumes display link")
    }
}

testAdoptRunningAndFinishedReplacesOldTextWithoutDoubling()
testSingleInsertAndClaimCommitAcrossProcesses()
testTwoLiveInstancesNeverDuplicate()
testOtherFieldAndJumpWindowDocumentIdentifierRules()
testStaleFinishAndCancelAndLostNotification()
testStartFreshStaleDeadAnd1500msFallback()
testConditionsTable()
testSpaceKeyFingerRulesVoiceOverAndDrawing(theme: theme, baseConfig: config)
testDeadAppHeartbeatEndsListeningAndConverting()
testJumpAndNilDocumentIdentifierLateBindingAndRebindWindow()
testTypingKeyWhileVoiceMarkedTextClearsVoiceBeforeRime(theme: theme, baseConfig: config)
testLeaveEventsAndReturnDiagnostics()
testTinyAsrModelDecodeAndCommandVersionForwarding()
testVoiceBarWaveRetainCycleSingleSourceVisibilityAndReduceMotion(theme: theme, baseConfig: config)

if failed > 0 {
    fputs("FAILED: \(failed) failed, \(passed) passed\n", stderr)
    exit(1)
}
print("PASS: VoiceTests (\(passed) assertions)")
