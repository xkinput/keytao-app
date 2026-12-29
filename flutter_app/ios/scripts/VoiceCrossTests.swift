import Foundation

// Cross-side integration tests joining the real App-side `KeyTaoVoiceCore`
// and the real keyboard-side `KeyTaoVoiceSessionManager` on one shared folder.

private var passCount = 0
private var failCount = 0

private func check(_ cond: @autoclosure () -> Bool, _ label: String, line: Int = #line) {
    if cond() {
        passCount += 1
    } else {
        failCount += 1
        fputs("FAIL [line \(line)]: \(label)\n", stderr)
    }
}

private final class FakeClock {
    private let lock = NSLock()
    private var t: Double

    init(_ start: Double = 1_700_000_000.0) {
        self.t = start
    }

    func now() -> Double {
        lock.lock()
        defer { lock.unlock() }
        return t
    }

    func advance(by seconds: Double) {
        lock.lock()
        t += seconds
        lock.unlock()
    }
}

private final class FakeField: KeyTaoVoiceTextProxy {
    let documentId: UUID?
    var committed: String = ""
    var marked: String = ""
    var events: [String] = []

    init(documentId: UUID? = UUID()) {
        self.documentId = documentId
    }

    func setMarkedText(_ markedText: String, selectedRange: NSRange) {
        marked = markedText
        events.append("marked:\(markedText)")
    }

    func unmarkText() {
        if !marked.isEmpty {
            committed += marked
            marked = ""
        }
        events.append("unmark")
    }

    func insertText(_ text: String) {
        // UIKit UITextDocumentProxy: insertText replaces active marked text.
        marked = ""
        committed += text
        events.append("insert:\(text)")
    }

    var visibleText: String { committed + marked }
}

private final class FakeAudioCapture: KeyTaoVoiceAudioCapture {
    private let lock = NSLock()
    private var _running = false
    private var handler: ((UnsafePointer<Int16>, Int) -> Void)?
    var startCount = 0
    var stopCount = 0

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _running
    }

    func ensureRunning(onSamples: @escaping (UnsafePointer<Int16>, Int) -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        handler = onSamples
        if !_running {
            _running = true
            startCount += 1
        }
    }

    func stop(resetEngine: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if _running {
            _running = false
            stopCount += 1
        }
        handler = nil
    }

    func feed(samples: [Int16]) {
        lock.lock()
        let h = handler
        let running = _running
        lock.unlock()
        guard running, let h, !samples.isEmpty else { return }
        samples.withUnsafeBufferPointer { buf in
            if let base = buf.baseAddress {
                h(base, buf.count)
            }
        }
    }
}

private final class FakeRecognizer: KeyTaoVoiceRecognizer {
    private let lock = NSLock()
    private var _isOpen = false
    private var _loadedPath: String?
    private var _updateHandler: ((KeyTaoVoiceSpeechUpdate) -> Void)?
    private(set) var openCount = 0
    private(set) var closeCount = 0
    private(set) var maxConcurrentOpen = 0
    private var currentOpenCount = 0
    private(set) var pushedSamples: [Int16] = []
    private(set) var cancelCount = 0
    private(set) var finishCount = 0

    var nextFinishResult: String = "最终文本"
    var onOpenGate: (() -> Void)?
    var onFinishGate: (() -> Void)?

    var isOpen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isOpen
    }

    var loadedModelPath: String? {
        lock.lock()
        defer { lock.unlock() }
        return _loadedPath
    }

    func open(modelPath: String) throws {
        let gate: (() -> Void)?
        lock.lock()
        gate = onOpenGate
        lock.unlock()
        gate?()

        lock.lock()
        defer { lock.unlock() }
        if _isOpen && _loadedPath == modelPath { return }
        if _isOpen {
            currentOpenCount -= 1
        }
        _isOpen = true
        _loadedPath = modelPath
        openCount += 1
        currentOpenCount += 1
        if currentOpenCount > maxConcurrentOpen {
            maxConcurrentOpen = currentOpenCount
        }
    }

    func startSession(onUpdate: @escaping (KeyTaoVoiceSpeechUpdate) -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        guard _isOpen else {
            throw NSError(domain: "FakeRec", code: 1)
        }
        pushedSamples.removeAll()
        _updateHandler = onUpdate
    }

    func push(samples: UnsafePointer<Int16>, count: Int) {
        lock.lock()
        defer { lock.unlock() }
        pushedSamples.append(contentsOf: UnsafeBufferPointer(start: samples, count: count))
    }

    func emit(_ update: KeyTaoVoiceSpeechUpdate) {
        lock.lock()
        let h = _updateHandler
        lock.unlock()
        h?(update)
    }

    func finishSession() throws -> String {
        let gate: (() -> Void)?
        lock.lock()
        gate = onFinishGate
        lock.unlock()
        gate?()

        lock.lock()
        defer { lock.unlock() }
        finishCount += 1
        _updateHandler = nil
        return nextFinishResult
    }

    func cancelSession() {
        lock.lock()
        defer { lock.unlock() }
        cancelCount += 1
        _updateHandler = nil
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        if _isOpen {
            _isOpen = false
            _loadedPath = nil
            _updateHandler = nil
            currentOpenCount -= 1
            closeCount += 1
        }
    }
}

private final class FakeBackgroundTaskController {
    private let lock = NSLock()
    private(set) var beginCount = 0
    private(set) var endCount = 0
    private(set) var activeCount = 0
    private var activeExpire: (() -> Void)?
    private var activeEnded = false
    var onEndCheck: (() -> Void)?

    func begin(onExpire: @escaping () -> Void) -> () -> Void {
        lock.lock()
        beginCount += 1
        activeCount += 1
        activeExpire = onExpire
        activeEnded = false
        let token = beginCount
        lock.unlock()

        var ended = false
        let localLock = NSLock()
        return { [weak self] in
            localLock.lock()
            let shouldEnd = !ended
            ended = true
            localLock.unlock()
            guard shouldEnd, let self else { return }
            self.onEndCheck?()
            self.lock.lock()
            self.endCount += 1
            self.activeCount = max(0, self.activeCount - 1)
            if self.beginCount == token {
                self.activeEnded = true
                self.activeExpire = nil
            }
            self.lock.unlock()
        }
    }

    func triggerExpiration() {
        lock.lock()
        let expire = activeExpire
        lock.unlock()
        expire?()
    }
}

private final class RigBox {
    let rootDir: URL
    let voiceDir: URL
    let modelsRoot: URL
    let modelFile: URL
    let model: KeyTaoVoiceInstalledModel
    let clock: FakeClock
    let store: KeyTaoVoiceStore
    let audio: FakeAudioCapture
    let recognizer: FakeRecognizer
    let bgTasks: FakeBackgroundTaskController
    let bgQueue: DispatchQueue
    var enabled = true
    var permission: KeyTaoVoicePermission = .granted
    var appForeground = false
    var appActive = true
    var maintenanceNeeded = false
    var commandPollNeeded = false
    var overlayHistory: [KeyTaoVoiceOverlayState] = []
    var lastOverlay: KeyTaoVoiceOverlayState = .hidden
    var openedURLs: [URL] = []
    var deliverNotifications = false
    var core: KeyTaoVoiceCore!

    init(
        rootDir: URL,
        voiceDir: URL,
        modelsRoot: URL,
        modelFile: URL,
        model: KeyTaoVoiceInstalledModel,
        clock: FakeClock,
        store: KeyTaoVoiceStore,
        audio: FakeAudioCapture,
        recognizer: FakeRecognizer,
        bgTasks: FakeBackgroundTaskController,
        bgQueue: DispatchQueue
    ) {
        self.rootDir = rootDir
        self.voiceDir = voiceDir
        self.modelsRoot = modelsRoot
        self.modelFile = modelFile
        self.model = model
        self.clock = clock
        self.store = store
        self.audio = audio
        self.recognizer = recognizer
        self.bgTasks = bgTasks
        self.bgQueue = bgQueue

        self.core = KeyTaoVoiceCore(
            queue: DispatchQueue(label: "test.core.\(UUID().uuidString.prefix(6))"),
            store: store,
            modelsRoot: modelsRoot,
            recognizer: recognizer,
            audio: audio,
            now: { clock.now() },
            isEnabled: { [unowned self] in self.enabled },
            permissionProvider: { [unowned self] in self.permission },
            isAppForeground: { [unowned self] in self.appForeground },
            isAppActive: { [unowned self] in self.appActive },
            postStateNotification: {},
            onOverlayChange: { [unowned self] st in
                self.lastOverlay = st
                self.overlayHistory.append(st)
            },
            onMaintenanceNeededChange: { [unowned self] needed in
                self.maintenanceNeeded = needed
            },
            onCommandPollNeededChange: { [unowned self] needed in
                self.commandPollNeeded = needed
            },
            beginBackgroundTask: { [unowned self] onExpire in
                self.bgTasks.begin(onExpire: onExpire)
            },
            runBackground: { work in
                bgQueue.async(execute: work)
            }
        )
        self.core.startup(expectingDictateURL: false)
        drain()
    }

    static func make(_ name: String) -> RigBox {
        let rootDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("keytao-voice-cross-\(name)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let voiceDir = rootDir.appendingPathComponent("voice", isDirectory: true)
        let modelsRoot = rootDir.appendingPathComponent("speech-models", isDirectory: true)
        let verDir = modelsRoot.appendingPathComponent("sensevoice-small/v1", isDirectory: true)
        try! FileManager.default.createDirectory(at: voiceDir, withIntermediateDirectories: true)
        try! FileManager.default.createDirectory(at: verDir, withIntermediateDirectories: true)
        let modelFile = verDir.appendingPathComponent("sensevoice-small-q8.gguf")
        try! Data("fake-model".utf8).write(to: modelFile)
        return RigBox(
            rootDir: rootDir,
            voiceDir: voiceDir,
            modelsRoot: modelsRoot,
            modelFile: modelFile,
            model: KeyTaoVoiceInstalledModel(path: modelFile.path, version: "v1"),
            clock: FakeClock(),
            store: KeyTaoVoiceStore(baseURL: voiceDir),
            audio: FakeAudioCapture(),
            recognizer: FakeRecognizer(),
            bgTasks: FakeBackgroundTaskController(),
            bgQueue: DispatchQueue(label: "test.bg.\(name)")
        )
    }

    func makeKeyboard(
        instanceId: String = "kb-\(UUID().uuidString.prefix(6))",
        lease: KeyTaoVoiceLeaseCoordinator = KeyTaoVoiceLeaseCoordinator()
    ) -> KeyTaoVoiceSessionManager {
        let kbStore = KeyTaoVoiceStore(baseURL: voiceDir)
        return KeyTaoVoiceSessionManager(
            instanceId: instanceId,
            store: kbStore,
            lease: lease,
            nowProvider: { [clock] in clock.now() },
            postCommandNotification: { [weak self] in
                if self?.deliverNotifications == true {
                    self?.core.handleCommandNotification()
                }
            },
            openAppURL: { [weak self] url, completion in
                self?.openedURLs.append(url)
                completion(true)
            }
        )
    }

    func drain() {
        for _ in 0..<4 {
            core.queue.sync {}
            bgQueue.sync {}
            core.queue.sync {}
        }
    }

    func appTick() {
        core.tick()
        drain()
    }

    func cleanup() {
        core.handleWillTerminate()
        try? FileManager.default.removeItem(at: rootDir)
    }
}

// =========================================================================
// TEST 1: Full Journey (zero Darwin notifications, replaced KB process)
// =========================================================================
private func testFullJourneyNoNotifications() {
    let rig = RigBox.make("claim1")
    defer { rig.cleanup() }
    rig.deliverNotifications = false

    let fieldA = FakeField()
    let lease1 = KeyTaoVoiceLeaseCoordinator()
    let kb1 = rig.makeKeyboard(instanceId: "kb-proc1", lease: lease1)
    kb1.activate()

    let outcome1 = kb1.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d1")
    guard case .openedApp(let id1, let url1) = outcome1 else {
        check(false, "expected openedApp")
        return
    }
    check(id1 == "d1" && url1.absoluteString == "keytao://ime/dictate?id=d1", "first dictation jumps to App")
    check(rig.store.readBinding() == nil, "jump start removes any prior binding.json")

    kb1.deactivate()

    rig.appForeground = true
    rig.core.handleDictateURL(url1)
    rig.drain()
    check(rig.audio.isRunning && rig.recognizer.isOpen, "App started audio and opened recognizer")
    check(rig.commandPollNeeded, "100ms command polling enabled while dictation runs")

    for _ in 0..<13 {
        rig.clock.advance(by: 0.8)
        rig.appTick()
    }
    check(rig.store.readState()?.phase == .listening, "6s silence does NOT fire while App is foreground (10.4s)")

    rig.appForeground = false
    rig.core.handleDidEnterBackground()
    rig.drain()

    let lease2 = KeyTaoVoiceLeaseCoordinator()
    let kb2 = rig.makeKeyboard(instanceId: "kb-proc2", lease: lease2)
    _ = kb2.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    check(kb2.displayPhase == .listening, "replaced KB process adopts active jump dictation")
    check(rig.store.readBinding()?.dictationId == "d1" && rig.store.readBinding()?.document == fieldA.documentId?.uuidString,
          "jump takeover writes voice/binding.json")

    rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "今天", open: "天气", level: 0.5, heard: true, silenceMs: 0))
    rig.drain()
    _ = kb2.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    check(fieldA.marked == "今天天气" && fieldA.committed == "", "partial appears as marked text")

    rig.recognizer.nextFinishResult = "今天天气很好。"
    rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "今天", open: "天气很好", level: 0.0, heard: true, silenceMs: 2000))
    rig.drain()
    _ = kb2.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    _ = kb2.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    check(fieldA.committed == "今天天气很好。" && fieldA.marked == "", "final text committed exactly once")
    check(kb2.displayPhase == .idle && !rig.commandPollNeeded, "keyboard idle and 100ms command polling stops once dictation ends")

    rig.clock.advance(by: 0.8)
    rig.appTick()
    let scrubbed = rig.store.readState()
    check(scrubbed?.fixed == "" && scrubbed?.open == "", "state.json scrubbed after claim")

    rig.clock.advance(by: 0.2)
    let outcome2 = kb2.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d2")
    check(outcome2 == .startedNoJump(dictationId: "d2"), "second dictation starts without jump")
    check(rig.store.readBinding()?.dictationId == "d2" && rig.store.readBinding()?.document == fieldA.documentId?.uuidString,
          "no-jump start replaces binding.json")
    rig.clock.advance(by: 0.8)
    rig.appTick()
    _ = kb2.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    rig.recognizer.nextFinishResult = "第二句"
    rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "第二", open: "句", level: 0.4, heard: true, silenceMs: 0))
    rig.drain()
    _ = kb2.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    kb2.finishDictation()
    // Simulate 100ms command polling discovering finish WITHOUT waiting for 0.8s tick
    let seqBeforePoll = rig.store.readState()?.seq ?? 0
    rig.core.pollCommand()
    rig.drain()
    _ = kb2.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    check(fieldA.committed == "今天天气很好。第二句", "second dictation (no-jump, no notifications, 100ms pollCommand, tap Space) commits once")
    check((rig.store.readState()?.seq ?? 0) == seqBeforePoll + 1, "pollCommand triggers finish without extra heartbeat writes")

    rig.clock.advance(by: 61.0)
    rig.appTick()
    check(!rig.recognizer.isOpen && rig.audio.isRunning, "recognizer closes at 60s while warm audio stays alive")

    rig.clock.advance(by: 245.0)
    rig.appTick()
    check(!rig.audio.isRunning, "warm session stops at 300s")
    let outcome3 = kb2.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d3")
    if case .openedApp(let id3, _) = outcome3 {
        check(id3 == "d3" && rig.store.readBinding() == nil, "third dictation after warm expiry jumps again and removes binding.json")
    } else {
        check(false, "third dictation after warm expiry jumps again (got \(outcome3))")
    }
}

// =========================================================================
// FINDING 1: Cross-process field ownership via voice/binding.json
// =========================================================================
private func testCrossProcessFieldOwnership() {
    // 1A: No-jump dictation started in Field A, then Process 2 appears in Field B
    do {
        let rig = RigBox.make("bug1a-nojump-cross-process")
        defer { rig.cleanup() }
        rig.deliverNotifications = true

        let fieldA = FakeField()
        let fieldB = FakeField()

        let kb1 = rig.makeKeyboard(instanceId: "kb-proc1", lease: KeyTaoVoiceLeaseCoordinator())
        kb1.activate()
        let r0 = kb1.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "warm0")
        if case .openedApp(_, let u) = r0 { rig.core.handleDictateURL(u); rig.drain() }
        rig.recognizer.nextFinishResult = "热身"
        rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "热身", open: "", level: 0.5, heard: true, silenceMs: 2000))
        rig.drain()
        _ = kb1.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        rig.clock.advance(by: 0.8); rig.appTick()

        let r1 = kb1.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "nojump-A")
        check(r1 == .startedNoJump(dictationId: "nojump-A"), "1a setup: no-jump started in Field A")
        rig.drain()
        rig.recognizer.nextFinishResult = "机密笔记"
        rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "机密笔记", open: "", level: 0.5, heard: true, silenceMs: 2000))
        rig.drain()

        kb1.deactivate()
        let kb2 = rig.makeKeyboard(instanceId: "kb-proc2", lease: KeyTaoVoiceLeaseCoordinator())
        _ = kb2.syncOnAppear(proxy: fieldB, currentDocument: fieldB.documentId, fieldAllowsVoice: true)
        check(fieldB.committed == "" && fieldB.marked == "", "1A: no-jump dictation from Field A must not write into Field B after process replacement")
        rig.clock.advance(by: 0.8); rig.appTick()
        check(rig.store.readState()?.fixed == "", "1A: rejected dictation is claimed and scrubbed from state.json")
    }

    // 1B: Jump dictation already taken over by Field A, then Process 2 appears in Field B within 60s
    do {
        let rig = RigBox.make("bug1b-jump-bound-cross-process")
        defer { rig.cleanup() }
        rig.deliverNotifications = true

        let fieldA = FakeField()
        let fieldB = FakeField()

        let kb1 = rig.makeKeyboard(instanceId: "kb-proc1", lease: KeyTaoVoiceLeaseCoordinator())
        kb1.activate()
        let r0 = kb1.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "jump-A")
        if case .openedApp(_, let u) = r0 { rig.core.handleDictateURL(u); rig.drain() }
        rig.appForeground = false
        rig.core.handleDidEnterBackground(); rig.drain()

        _ = kb1.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "给A的文字", open: "", level: 0.5, heard: true, silenceMs: 0))
        rig.drain()
        _ = kb1.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        check(fieldA.marked == "给A的文字", "1b setup: Field A adopted jump dictation")

        kb1.deactivate()
        rig.recognizer.nextFinishResult = "给A的文字。"
        rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "给A的文字", open: "", level: 0.0, heard: true, silenceMs: 2000))
        rig.drain()

        let kb2 = rig.makeKeyboard(instanceId: "kb-proc2", lease: KeyTaoVoiceLeaseCoordinator())
        _ = kb2.syncOnAppear(proxy: fieldB, currentDocument: fieldB.documentId, fieldAllowsVoice: true)
        check(fieldB.committed == "" && fieldB.marked == "", "1B: jump dictation already bound to Field A must not write into Field B after process replacement")
    }

    // 1C: Process replaced in the SAME field continues smoothly using binding.json
    do {
        let rig = RigBox.make("bug1c-same-field-cross-process")
        defer { rig.cleanup() }
        rig.deliverNotifications = true

        let fieldA = FakeField()
        let kb1 = rig.makeKeyboard(instanceId: "kb-proc1", lease: KeyTaoVoiceLeaseCoordinator())
        kb1.activate()
        let r0 = kb1.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "jump-same")
        if case .openedApp(_, let u) = r0 { rig.core.handleDictateURL(u); rig.drain() }
        rig.appForeground = false; rig.core.handleDidEnterBackground(); rig.drain()
        _ = kb1.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "同框继续", open: "", level: 0.5, heard: true, silenceMs: 0))
        rig.drain()
        _ = kb1.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        kb1.deactivate()

        rig.recognizer.nextFinishResult = "同框继续完成"
        rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "同框继续", open: "完成", level: 0.0, heard: true, silenceMs: 2000))
        rig.drain()

        let kb2 = rig.makeKeyboard(instanceId: "kb-proc2", lease: KeyTaoVoiceLeaseCoordinator())
        _ = kb2.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        check(fieldA.committed == "同框继续完成" && fieldA.marked == "", "1C: replaced process on same field reads binding.json and commits once")
    }

    // 1D: No binding.json on disk -> no-jump command, other id, or missing command all reject as otherField
    do {
        let rig = RigBox.make("bug1d-no-binding-strict")
        defer { rig.cleanup() }
        let fieldB = FakeField()

        // Case i: no-jump command on disk, binding removed
        try! rig.store.writeCommand(KeyTaoVoiceCommand(
            seq: 1, kind: .start, dictationId: "d-nj", requestedAt: rig.clock.now(),
            keyboardInstanceId: "kb-1", noJump: true, modelPath: rig.model.path, modelVersion: rig.model.version
        ))
        rig.store.removeBinding()
        try! rig.store.writeState(KeyTaoVoiceState(
            seq: 2, dictationId: "d-nj", phase: .listening, fixed: "无绑定免跳转", open: "",
            sessionAlive: true, heartbeat: rig.clock.now(), updatedAt: rig.clock.now()
        ))
        let kbA = rig.makeKeyboard(instanceId: "kb-a", lease: KeyTaoVoiceLeaseCoordinator())
        let sumA = kbA.syncOnAppear(proxy: fieldB, currentDocument: fieldB.documentId, fieldAllowsVoice: true)
        check(sumA?.didRejectOtherField == true && fieldB.visibleText == "" && rig.store.readCommand()?.kind == .cancel,
              "1D-i: no binding + noJump command rejects as otherField and sends cancel")

        // Case ii: missing command on disk, no binding
        try? FileManager.default.removeItem(at: rig.store.commandURL)
        rig.store.removeBinding()
        try! rig.store.writeState(KeyTaoVoiceState(
            seq: 3, dictationId: "d-nocmd", phase: .finished, fixed: "无命令", open: "",
            sessionAlive: false, heartbeat: 0, updatedAt: rig.clock.now()
        ))
        let kbB = rig.makeKeyboard(instanceId: "kb-b", lease: KeyTaoVoiceLeaseCoordinator())
        let sumB = kbB.syncOnAppear(proxy: fieldB, currentDocument: fieldB.documentId, fieldAllowsVoice: true)
        check(sumB?.didRejectOtherField == true && fieldB.visibleText == "",
              "1D-ii: no binding + no command rejects as otherField and writes nothing")

        // Case iii: binding.json with document=null encodes JSON null and rejects non-nil document
        try! rig.store.writeBinding(KeyTaoVoiceBinding(dictationId: "d-null", document: nil, writtenAt: rig.clock.now()))
        let rawBindingJSON = try! String(contentsOf: rig.store.bindingURL, encoding: .utf8)
        check(rawBindingJSON.contains("\"document\":null"), "1D-iii: binding.json encodes nil document as JSON null")
        try! rig.store.writeState(KeyTaoVoiceState(
            seq: 4, dictationId: "d-null", phase: .finished, fixed: "空文档绑定", open: "",
            sessionAlive: false, heartbeat: 0, updatedAt: rig.clock.now()
        ))
        let kbC = rig.makeKeyboard(instanceId: "kb-c", lease: KeyTaoVoiceLeaseCoordinator())
        let sumC = kbC.syncOnAppear(proxy: fieldB, currentDocument: fieldB.documentId, fieldAllowsVoice: true)
        check(sumC?.didRejectOtherField == true && fieldB.visibleText == "",
              "1D-iii: binding with document=null rejects non-nil document in new process")
    }
}

// =========================================================================
// FINDING 2: Missed terminal state (idle / needsApp / another dictation id)
// =========================================================================
private func testMissedTerminalStateClearsMarkedAndActive() {
    // 2A: Cancelled dictation overwritten by 0.8s warm heartbeat (.idle) clears marked text and isActive
    do {
        let rig = RigBox.make("bug2a-cancel-heartbeat-stuck-marked")
        defer { rig.cleanup() }
        rig.deliverNotifications = false

        let fieldA = FakeField()
        let kb = rig.makeKeyboard(instanceId: "kb-1", lease: KeyTaoVoiceLeaseCoordinator())
        kb.activate()

        let r0 = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d-cancel")
        if case .openedApp(_, let u) = r0 { rig.core.handleDictateURL(u); rig.drain() }
        rig.appForeground = false; rig.core.handleDidEnterBackground(); rig.drain()

        _ = kb.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "不该留下的话", open: "", level: 0.5, heard: true, silenceMs: 0))
        rig.drain()
        _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        check(fieldA.marked == "不该留下的话", "2a setup: marked text present in field")

        rig.core.handleUserCancelFromOverlay()
        rig.drain()
        rig.clock.advance(by: 0.8)
        rig.appTick()

        _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        check(fieldA.marked == "" && !kb.isActive && kb.displayPhase == .idle && rig.store.isCommitted(dictationId: "d-cancel"),
              "2A: cancelled dictation overwritten by 0.8s warm heartbeat clears marked text, claims id, and resets isActive")
    }

    // 2B: State carries another dictation id -> clears prior marked text in own field, claims prior id
    do {
        let rig = RigBox.make("bug2b-other-dictation-id")
        defer { rig.cleanup() }
        rig.deliverNotifications = false

        let fieldA = FakeField()
        let kb = rig.makeKeyboard(instanceId: "kb-1", lease: KeyTaoVoiceLeaseCoordinator())
        kb.activate()

        let r0 = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d-first")
        if case .openedApp(_, let u) = r0 { rig.core.handleDictateURL(u); rig.drain() }
        rig.appForeground = false; rig.core.handleDidEnterBackground(); rig.drain()
        _ = kb.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "旧听写残留", open: "", level: 0.5, heard: true, silenceMs: 0))
        rig.drain()
        _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        check(fieldA.marked == "旧听写残留", "2b setup: marked text from d-first")

        // Store jumps straight to another dictation id (e.g. needsApp or another field's dictation)
        try! rig.store.writeState(KeyTaoVoiceState(
            seq: 99, dictationId: "d-other", phase: .listening, fixed: "别的听写", open: "",
            sessionAlive: true, heartbeat: rig.clock.now(), updatedAt: rig.clock.now()
        ))
        _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        check(fieldA.marked == "" && !kb.isActive && kb.displayPhase == .idle && rig.store.isCommitted(dictationId: "d-first"),
              "2B: another dictation id ends prior seen-alive dictation, clears its marked text, and claims it")
    }

    // 2C: Seen alive in Field A, then state is .idle while polling in Field B -> clears tracking only, leaves Field B untouched
    do {
        let rig = RigBox.make("bug2c-missed-terminal-other-field")
        defer { rig.cleanup() }
        let fieldA = FakeField()
        let fieldB = FakeField()
        let kb = rig.makeKeyboard(instanceId: "kb-1", lease: KeyTaoVoiceLeaseCoordinator())
        kb.activate()

        let r0 = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d-mf")
        if case .openedApp(_, let u) = r0 { rig.core.handleDictateURL(u); rig.drain() }
        rig.appForeground = false; rig.core.handleDidEnterBackground(); rig.drain()
        _ = kb.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "A的话", open: "", level: 0.5, heard: true, silenceMs: 0))
        rig.drain()
        _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)

        rig.core.handleUserCancelFromOverlay(); rig.drain()
        rig.clock.advance(by: 0.8); rig.appTick()

        _ = kb.syncFromStore(proxy: fieldB, currentDocument: fieldB.documentId, fieldAllowsVoice: true)
        check(fieldB.events.isEmpty && !kb.isActive && kb.displayPhase == .idle && rig.store.isCommitted(dictationId: "d-mf"),
              "2C: missed terminal in another field clears tracking only without touching Field B")
    }

    // 2D: Waiting for first answer (no-jump grace / jump before first listening) is NOT killed by .idle
    do {
        let rig = RigBox.make("bug2d-grace-preserved")
        defer { rig.cleanup() }
        rig.deliverNotifications = false

        let fieldA = FakeField()
        let kb = rig.makeKeyboard(instanceId: "kb-1", lease: KeyTaoVoiceLeaseCoordinator())
        kb.activate()
        let r0 = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d-warm")
        if case .openedApp(_, let u) = r0 { rig.core.handleDictateURL(u); rig.drain() }
        rig.recognizer.nextFinishResult = "热身"
        rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "热身", open: "", level: 0.5, heard: true, silenceMs: 2000))
        rig.drain()
        _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        rig.clock.advance(by: 0.8); rig.appTick() // state.json is now .idle

        let r1 = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d-nj-wait")
        check(r1 == .startedNoJump(dictationId: "d-nj-wait"), "2d setup: no-jump waiting")
        // Poll while state.json is still .idle (before App saw start command)
        _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        check(kb.displayPhase == .listening && kb.isActive && !rig.store.isCommitted(dictationId: "d-nj-wait"),
              "2D: no-jump waiting for first answer is not killed by .idle state")
    }
}

// =========================================================================
// FINDING 3: Voice switched off or model gone while marked text is in field
// =========================================================================
private func testDeactivatedVoiceClearsMarkedText() {
    // 3A: Direct deactivate() followed by cancelDictation still clears marked text (lease gone first)
    do {
        let rig = RigBox.make("bug3a-deactivated-cancel-keeps-marked")
        defer { rig.cleanup() }
        rig.deliverNotifications = true

        let fieldA = FakeField()
        let kb = rig.makeKeyboard(instanceId: "kb-1", lease: KeyTaoVoiceLeaseCoordinator())
        kb.activate()

        let r0 = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d-off")
        if case .openedApp(_, let u) = r0 { rig.core.handleDictateURL(u); rig.drain() }
        rig.appForeground = false; rig.core.handleDidEnterBackground(); rig.drain()
        _ = kb.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "关闭开关前的话", open: "", level: 0.5, heard: true, silenceMs: 0))
        rig.drain()
        _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        check(fieldA.marked == "关闭开关前的话", "3a setup: marked text in proxy")

        kb.deactivate()
        kb.cancelDictation(proxy: fieldA, clearProxyMarkedText: true)
        check(fieldA.marked == "" && !kb.isActive, "3A: cancelLocally clears marked text even after deactivate()")
    }

    // 3B: cancelForFeatureUnavailable at viewDidAppear clears marked text in own field, tracking only in other field
    do {
        let rig = RigBox.make("bug3b-feature-unavailable-own-and-other")
        defer { rig.cleanup() }
        rig.deliverNotifications = true

        let fieldA = FakeField()
        let fieldB = FakeField()
        let kb = rig.makeKeyboard(instanceId: "kb-1", lease: KeyTaoVoiceLeaseCoordinator())
        kb.activate()

        // Own field
        let r0 = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d-off-own")
        if case .openedApp(_, let u) = r0 { rig.core.handleDictateURL(u); rig.drain() }
        rig.appForeground = false; rig.core.handleDidEnterBackground(); rig.drain()
        _ = kb.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "删模型前", open: "", level: 0.5, heard: true, silenceMs: 0))
        rig.drain()
        _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        kb.deactivate() // viewWillDisappear / refreshVoiceFeatureOnAppear
        kb.cancelForFeatureUnavailable(proxy: fieldA, currentDocument: fieldA.documentId) // viewDidAppear in Field A
        check(fieldA.marked == "" && !kb.isActive && rig.store.isCommitted(dictationId: "d-off-own"),
              "3B-own: cancelForFeatureUnavailable clears marked text in own field")

        // Other field
        let r1 = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d-off-other")
        if case .openedApp(_, let u) = r1 { rig.core.handleDictateURL(u); rig.drain() }
        else { rig.drain() }
        _ = kb.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "切框后删模型", open: "", level: 0.5, heard: true, silenceMs: 0))
        rig.drain()
        _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        kb.deactivate()
        kb.cancelForFeatureUnavailable(proxy: fieldB, currentDocument: fieldB.documentId) // viewDidAppear in Field B
        check(fieldB.events.isEmpty && !kb.isActive && rig.store.isCommitted(dictationId: "d-off-other"),
              "3B-other: cancelForFeatureUnavailable clears tracking only without touching Field B")
    }
}

// =========================================================================
// FINDING 4: Finish while model loads drops post-finish audio
// =========================================================================
private func testFinishWhileModelLoadsDropsPostFinishAudio() {
    let rig = RigBox.make("bug4-audio-recorded-after-finish")
    defer { rig.cleanup() }
    rig.deliverNotifications = true

    let openEntered = DispatchSemaphore(value: 0)
    let allowOpenFinish = DispatchSemaphore(value: 0)
    rig.recognizer.onOpenGate = {
        openEntered.signal()
        allowOpenFinish.wait()
    }

    let fieldA = FakeField()
    let kb = rig.makeKeyboard(instanceId: "kb-1", lease: KeyTaoVoiceLeaseCoordinator())
    kb.activate()

    let r0 = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d-load")
    if case .openedApp(_, let u) = r0 { rig.core.handleDictateURL(u) }
    openEntered.wait()
    rig.core.queue.sync {}
    _ = kb.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)

    rig.audio.feed(samples: Array(repeating: Int16(111), count: 100))

    kb.finishDictation()
    rig.core.queue.sync {}
    check(kb.displayPhase == .converting, "4 setup: keyboard in converting state")
    check(rig.bgTasks.activeCount == 1, "4+5: background task held while finishing during model load")

    rig.audio.feed(samples: Array(repeating: Int16(999), count: 200))

    allowOpenFinish.signal()
    rig.drain()

    let preFinishSamples = rig.recognizer.pushedSamples.filter { $0 == 111 }.count
    let postFinishSamples = rig.recognizer.pushedSamples.filter { $0 == 999 }.count
    check(preFinishSamples == 100 && postFinishSamples == 0,
          "4: pre-finish samples kept (100) and post-finish samples dropped (0)")
    check(rig.bgTasks.activeCount == 0 && rig.bgTasks.endCount == 1,
          "4+5: background task ended after converting finishes")
}

// =========================================================================
// FINDING 5: Converting heartbeat after interruption or lock + Background task
// =========================================================================
private func testConvertingHeartbeatAfterInterruptionAndLock() {
    // 5A: Interruption during listening -> converting heartbeat stays alive > 2s, real warm stays false, bg task held & ended after write
    do {
        let rig = RigBox.make("bug5a-interruption-converting-heartbeat")
        defer { rig.cleanup() }
        rig.deliverNotifications = true

        let finishEntered = DispatchSemaphore(value: 0)
        let allowFinishReturn = DispatchSemaphore(value: 0)
        rig.recognizer.nextFinishResult = "今天去超市买菜"
        var finalStateWrittenBeforeBgEnd = false
        rig.bgTasks.onEndCheck = { [weak rig] in
            if let st = rig?.store.readState(), st.phase == .interrupted && st.fixed == "今天去超市买菜" {
                finalStateWrittenBeforeBgEnd = true
            }
        }

        let fieldA = FakeField()
        let kb = rig.makeKeyboard(instanceId: "kb-1", lease: KeyTaoVoiceLeaseCoordinator())
        kb.activate()

        let r0 = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d-int")
        if case .openedApp(_, let u) = r0 { rig.core.handleDictateURL(u); rig.drain() }
        rig.appForeground = false; rig.core.handleDidEnterBackground(); rig.drain()

        _ = kb.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "今天去", open: "", level: 0.5, heard: true, silenceMs: 0))
        rig.drain()
        _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        check(fieldA.marked == "今天去", "5a setup: partial text in field")

        rig.recognizer.onFinishGate = {
            finishEntered.signal()
            allowFinishReturn.wait()
        }

        rig.clock.advance(by: 0.7)
        rig.core.handleAudioInterruptionBegan()
        finishEntered.wait()
        rig.core.queue.sync {}
        check(rig.bgTasks.activeCount == 1, "5A: background task started on converting")
        check(rig.core.statusSnapshot().warmUntil == nil, "5A: real warm state is nil after interruption")

        rig.clock.advance(by: 0.8)
        rig.core.tick()
        rig.core.queue.sync {}
        rig.clock.advance(by: 0.8)
        rig.core.tick()
        rig.core.queue.sync {}
        let midState = rig.store.readState()
        check(midState?.sessionAlive == true && midState?.isSessionFresh(now: rig.clock.now()) == true && midState?.warmExpiresAt == nil,
              "5A: published converting state counts as alive with fresh heartbeat while warmExpiresAt stays nil")

        _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)

        rig.clock.advance(by: 0.1)
        allowFinishReturn.signal()
        rig.drain()
        let finalState = rig.store.readState()
        check(finalState?.phase == .interrupted && finalState?.sessionAlive == false && finalState?.warmExpiresAt == nil,
              "5A: final interrupted state carries real sessionAlive=false")
        check(rig.bgTasks.activeCount == 0 && rig.bgTasks.endCount == 1 && finalStateWrittenBeforeBgEnd,
              "5A: background task ended after final state written")

        _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        check(fieldA.committed == "今天去超市买菜", "5A: converting heartbeat continues during interruption finish so final decoded words are not lost")
    }

    // 5B: Lock while converting -> converting heartbeat stays alive > 2s
    do {
        let rig = RigBox.make("bug5b-lock-while-converting")
        defer { rig.cleanup() }
        rig.deliverNotifications = true

        let finishEntered = DispatchSemaphore(value: 0)
        let allowFinishReturn = DispatchSemaphore(value: 0)
        rig.recognizer.nextFinishResult = "锁屏前的完整句子"

        let fieldA = FakeField()
        let kb = rig.makeKeyboard(instanceId: "kb-1", lease: KeyTaoVoiceLeaseCoordinator())
        kb.activate()

        let r0 = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d-lock-conv")
        if case .openedApp(_, let u) = r0 { rig.core.handleDictateURL(u); rig.drain() }
        rig.appForeground = false; rig.core.handleDidEnterBackground(); rig.drain()
        _ = kb.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "锁屏前", open: "", level: 0.5, heard: true, silenceMs: 0))
        rig.drain()
        _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)

        rig.recognizer.onFinishGate = {
            finishEntered.signal()
            allowFinishReturn.wait()
        }
        kb.finishDictation()
        finishEntered.wait()
        rig.core.queue.sync {}

        rig.clock.advance(by: 0.7)
        rig.core.handleScreenLocked()
        rig.core.queue.sync {}
        rig.clock.advance(by: 1.6)
        rig.core.tick()
        rig.core.queue.sync {}
        _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)

        allowFinishReturn.signal()
        rig.drain()
        _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        check(fieldA.committed == "锁屏前的完整句子" && !rig.audio.isRunning && rig.bgTasks.activeCount == 0,
              "5B: lock while converting keeps heartbeat alive until finish completes and ends bg task")
    }

    // 5C: Background task expiration while converting -> publishes words so far as interrupted and ends bg task
    do {
        let rig = RigBox.make("bug5c-bg-task-expiration")
        defer { rig.cleanup() }
        rig.deliverNotifications = true

        let finishEntered = DispatchSemaphore(value: 0)
        let allowFinishReturn = DispatchSemaphore(value: 0)
        rig.recognizer.nextFinishResult = "太慢没来得及"

        let fieldA = FakeField()
        let kb = rig.makeKeyboard(instanceId: "kb-1", lease: KeyTaoVoiceLeaseCoordinator())
        kb.activate()

        let r0 = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d-bg-exp")
        if case .openedApp(_, let u) = r0 { rig.core.handleDictateURL(u); rig.drain() }
        rig.appForeground = false; rig.core.handleDidEnterBackground(); rig.drain()
        _ = kb.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "挂起前", open: "的词", level: 0.5, heard: true, silenceMs: 0))
        rig.drain()
        _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)

        rig.recognizer.onFinishGate = {
            finishEntered.signal()
            allowFinishReturn.wait()
        }
        kb.finishDictation()
        finishEntered.wait()
        rig.core.queue.sync {}
        check(rig.bgTasks.activeCount == 1, "5C setup: bg task active during converting")

        // iOS fires expiration handler before suspension
        rig.bgTasks.triggerExpiration()
        let stExp = rig.store.readState()
        check(stExp?.phase == .interrupted && stExp?.fixed == "挂起前的词" && stExp?.open == "" && stExp?.sessionAlive == false,
              "5C: bg task expiration publishes words so far as interrupted")
        check(rig.bgTasks.activeCount == 0 && rig.bgTasks.endCount == 1,
              "5C: bg task ended in expiration handler")

        // Keyboard commits words so far once; late finishSession completion is ignored
        _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        allowFinishReturn.signal()
        rig.drain()
        _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        check(fieldA.committed == "挂起前的词" && fieldA.marked == "",
              "5C: words so far committed once and late finishSession result ignored")
    }
}

// =========================================================================
// FINDING 6: The same link twice (+ 1.5s fallback still works)
// =========================================================================
private func testReplayedDictateURLNeverRestartsRecording() {
    // 6A: Replayed URL after completion/lock in same process -> refused, nothing recorded, overlay hidden
    do {
        let rig = RigBox.make("bug6a-replayed-url-same-process")
        defer { rig.cleanup() }
        rig.deliverNotifications = true

        let fieldA = FakeField()
        let kb = rig.makeKeyboard(instanceId: "kb-1", lease: KeyTaoVoiceLeaseCoordinator())
        kb.activate()

        let r0 = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d-once")
        guard case .openedApp(_, let url) = r0 else {
            check(false, "expected openedApp")
            return
        }
        rig.appForeground = true
        rig.core.handleDictateURL(url)
        rig.drain()

        // Duplicate delivery WHILE running -> keeps going without restarting, shows overlay
        let startsBeforeDup = rig.audio.startCount
        rig.overlayHistory.removeAll()
        rig.core.handleDictateURL(url)
        rig.drain()
        check(rig.audio.startCount == startsBeforeDup && rig.lastOverlay.kind == .listening,
              "6A-running: duplicate link while running keeps going and shows screen without restarting")

        rig.recognizer.nextFinishResult = "你好"
        rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "你好", open: "", level: 0.5, heard: true, silenceMs: 2000))
        rig.drain()
        _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        rig.core.handleScreenLocked()
        rig.drain()
        check(!rig.audio.isRunning, "6a setup: audio stopped after screen lock")

        rig.clock.advance(by: 5.0)
        rig.core.handleDictateURL(url)
        rig.drain()
        check(!rig.audio.isRunning && rig.lastOverlay.kind == .hidden,
              "6A: replayed old dictate URL in same process refuses recording and hides screen")
    }

    // 6B: New App process after former process left state.json in listening/finished/cancelled/interrupted OR claimed
    for phase in [KeyTaoVoicePhase.listening, .finished, .cancelled, .interrupted] {
        let rig = RigBox.make("bug6b-former-\(phase.rawValue)")
        defer { rig.cleanup() }

        let id = "d-former-\(phase.rawValue)"
        try! rig.store.writeCommand(KeyTaoVoiceCommand(
            seq: 1, kind: .start, dictationId: id, requestedAt: rig.clock.now(),
            keyboardInstanceId: "kb-1", noJump: false, modelPath: rig.model.path, modelVersion: rig.model.version
        ))
        try! rig.store.writeState(KeyTaoVoiceState(
            seq: 2, dictationId: id, phase: phase, fixed: phase == .finished ? "旧话" : "", open: "",
            sessionAlive: false, heartbeat: 0, updatedAt: rig.clock.now()
        ))

        var overlay: KeyTaoVoiceOverlayState = .hidden
        let core2 = KeyTaoVoiceCore(
            queue: DispatchQueue(label: "test.core.6b.\(phase.rawValue)"),
            store: rig.store,
            modelsRoot: rig.modelsRoot,
            recognizer: rig.recognizer,
            audio: rig.audio,
            now: { rig.clock.now() },
            onOverlayChange: { overlay = $0 }
        )
        core2.startup(expectingDictateURL: true)
        core2.handleDictateURL(KeyTaoVoiceSessionManager.dictateURL(for: id))
        core2.queue.sync {}
        check(!rig.audio.isRunning && overlay.kind == .hidden,
              "6B: former process \(phase.rawValue) refuses replayed id and hides screen")
        check((rig.store.readState()?.fixed ?? "").isEmpty,
              "6B: stale words scrubbed on refused former \(phase.rawValue)")
    }

    // 6C: Claimed id in new App process (even when state.json is idle) -> refused
    do {
        let rig = RigBox.make("bug6c-claimed-id")
        defer { rig.cleanup() }
        let id = "d-claimed"
        try! rig.store.writeCommand(KeyTaoVoiceCommand(
            seq: 1, kind: .start, dictationId: id, requestedAt: rig.clock.now(),
            keyboardInstanceId: "kb-1", noJump: false, modelPath: rig.model.path, modelVersion: rig.model.version
        ))
        _ = rig.store.claimCommit(dictationId: id, now: rig.clock.now())
        var overlay: KeyTaoVoiceOverlayState = .hidden
        let core2 = KeyTaoVoiceCore(
            queue: DispatchQueue(label: "test.core.6c"),
            store: rig.store,
            modelsRoot: rig.modelsRoot,
            recognizer: rig.recognizer,
            audio: rig.audio,
            now: { rig.clock.now() },
            onOverlayChange: { overlay = $0 }
        )
        core2.startup(expectingDictateURL: true)
        core2.handleDictateURL(KeyTaoVoiceSessionManager.dictateURL(for: id))
        core2.queue.sync {}
        check(!rig.audio.isRunning && overlay.kind == .hidden,
              "6C: claimed id refuses replayed link and hides screen")
    }

    // 6D: needsApp for this id DOES NOT count -> 1.5s fallback still works!
    do {
        let rig = RigBox.make("bug6d-1500ms-fallback-works")
        defer { rig.cleanup() }
        rig.deliverNotifications = true

        let fieldA = FakeField()
        let kb = rig.makeKeyboard(instanceId: "kb-1", lease: KeyTaoVoiceLeaseCoordinator())
        kb.activate()

        // Seed fresh-looking state while App audio is actually stopped
        try! rig.store.writeState(KeyTaoVoiceState(
            seq: 1, dictationId: "", phase: .idle, fixed: "", open: "",
            sessionAlive: true, heartbeat: rig.clock.now(), updatedAt: rig.clock.now()
        ))

        let r0 = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d-fb-1500")
        check(r0 == .startedNoJump(dictationId: "d-fb-1500"), "6D setup: starts no-jump")
        rig.drain()
        check(rig.store.readState()?.phase == .needsApp && rig.store.readState()?.dictationId == "d-fb-1500",
              "6D setup: App published needsApp for d-fb-1500")

        // 1.5 s passes -> keyboard falls back to opening App with the SAME id
        rig.clock.advance(by: 1.5)
        let fellBack = kb.checkNoJumpFallbackIfDue()
        check(fellBack && rig.openedURLs.last == KeyTaoVoiceSessionManager.dictateURL(for: "d-fb-1500"),
              "6D: 1.5s fallback opens App with same id")
        rig.appForeground = true
        rig.core.handleDictateURL(rig.openedURLs.last!)
        rig.drain()
        check(rig.audio.isRunning && rig.store.readState()?.phase == .listening && rig.store.readState()?.dictationId == "d-fb-1500",
              "6D: needsApp does NOT block 1.5s fallback from starting recording")
    }
}

// =========================================================================
// NITS: Switch-off closes recognizer & stops timer; privacy scrub on every exit
// =========================================================================
private func testSwitchOffAndPrivacyScrub() {
    do {
        let rig = RigBox.make("bug5-switch-off-leaks-recognizer")
        defer { rig.cleanup() }
        rig.deliverNotifications = true

        let fieldA = FakeField()
        let kb = rig.makeKeyboard(instanceId: "kb-1", lease: KeyTaoVoiceLeaseCoordinator())
        kb.activate()

        let r0 = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d-sw")
        if case .openedApp(_, let u) = r0 { rig.core.handleDictateURL(u); rig.drain() }
        rig.recognizer.nextFinishResult = "测试"
        rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "测试", open: "", level: 0.5, heard: true, silenceMs: 2000))
        rig.drain()
        _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        check(rig.recognizer.isOpen, "nit1 setup: recognizer is open")

        rig.enabled = false
        rig.core.handleEnabledChanged(false)
        rig.drain()

        for _ in 0..<10 {
            rig.clock.advance(by: 30.0)
            rig.appTick()
        }
        check(!rig.recognizer.isOpen && !rig.maintenanceNeeded && !rig.commandPollNeeded,
              "nit1: turning voice off closes recognizer and stops timers")
    }

    do {
        let rig = RigBox.make("bug7a-privacy-disabled-after-interrupted")
        defer { rig.cleanup() }
        rig.deliverNotifications = true

        let fieldA = FakeField()
        let kb = rig.makeKeyboard(instanceId: "kb-1", lease: KeyTaoVoiceLeaseCoordinator())
        kb.activate()

        let r0 = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d-priv")
        if case .openedApp(_, let u) = r0 { rig.core.handleDictateURL(u); rig.drain() }
        rig.recognizer.nextFinishResult = "绝密信息"
        rig.core.handleAudioInterruptionBegan()
        rig.drain()
        check(rig.store.readState()?.fixed == "绝密信息", "nit2a setup: state.json holds unclaimed interrupted text")

        rig.enabled = false
        rig.core.handleEnabledChanged(false)
        rig.drain()
        let leftover = rig.store.readState()?.fixed ?? ""
        check(leftover.isEmpty && !rig.maintenanceNeeded, "nit2a: state.json immediately scrubbed when voice is disabled")
    }

    do {
        let rig = RigBox.make("bug7b-privacy-cold-launch-bogus-url")
        defer { rig.cleanup() }

        try! rig.store.writeState(KeyTaoVoiceState(
            seq: 5, dictationId: "old", phase: .finished, fixed: "上次残留的话", open: "",
            sessionAlive: false, heartbeat: 0, updatedAt: rig.clock.now() - 10
        ))

        let core2 = KeyTaoVoiceCore(
            queue: DispatchQueue(label: "test.core.cold"),
            store: rig.store,
            modelsRoot: rig.modelsRoot,
            recognizer: rig.recognizer,
            audio: rig.audio,
            now: { rig.clock.now() }
        )
        core2.startup(expectingDictateURL: true)
        core2.handleDictateURL(URL(string: "keytao://ime/dictate?id=bogus")!)
        core2.queue.sync {}
        let leftover = rig.store.readState()?.fixed ?? ""
        check(leftover.isEmpty, "nit2b: cold launch with invalid dictate URL scrubs stale state.json words")
    }
}

// =========================================================================
// Contract Ends & Safety Extras
// =========================================================================
private func testContractEndsAndSafetyExtras() {
    let rig = RigBox.make("claim2-5-6-extras")
    defer { rig.cleanup() }
    rig.deliverNotifications = true

    let outside = rig.rootDir.appendingPathComponent("outside.gguf")
    try! Data("evil".utf8).write(to: outside)
    let symFile = rig.modelsRoot.appendingPathComponent("link.gguf")
    try! FileManager.default.createSymbolicLink(at: symFile, withDestinationURL: outside)
    let symDir = rig.modelsRoot.appendingPathComponent("linkdir")
    try! FileManager.default.createSymbolicLink(at: symDir, withDestinationURL: rig.rootDir)
    let siblingDir = rig.rootDir.appendingPathComponent("speech-models-evil", isDirectory: true)
    try! FileManager.default.createDirectory(at: siblingDir, withIntermediateDirectories: true)
    let siblingFile = siblingDir.appendingPathComponent("evil.gguf")
    try! Data("evil".utf8).write(to: siblingFile)

    check(KeyTaoVoiceModelPathValidator.validatedModelPath(rig.modelFile.path, modelsRoot: rig.modelsRoot) != nil, "valid modelPath accepted")
    check(KeyTaoVoiceModelPathValidator.validatedModelPath(outside.path, modelsRoot: rig.modelsRoot) == nil, "outside modelPath rejected")
    check(KeyTaoVoiceModelPathValidator.validatedModelPath(rig.modelsRoot.path + "/../outside.gguf", modelsRoot: rig.modelsRoot) == nil, ".. traversal rejected")
    check(KeyTaoVoiceModelPathValidator.validatedModelPath(symFile.path, modelsRoot: rig.modelsRoot) == nil, "symlink file rejected")
    check(KeyTaoVoiceModelPathValidator.validatedModelPath(symDir.path + "/outside.gguf", modelsRoot: rig.modelsRoot) == nil, "symlink dir rejected")
    check(KeyTaoVoiceModelPathValidator.validatedModelPath(siblingFile.path, modelsRoot: rig.modelsRoot) == nil, "sibling prefix rejected")

    let fieldA = FakeField()
    let kb = rig.makeKeyboard(instanceId: "kb-1", lease: KeyTaoVoiceLeaseCoordinator())
    kb.activate()
    let r1 = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d-lock")
    if case .openedApp(_, let u) = r1 { rig.core.handleDictateURL(u); rig.drain() }
    _ = kb.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "锁屏前的话", open: "", level: 0.4, heard: true, silenceMs: 0))
    rig.drain()
    _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    rig.core.handleScreenLocked()
    rig.drain()
    _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    check(fieldA.visibleText == "" && !rig.audio.isRunning, "lock while recording cancels with no text and ends warm")

    let r2 = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d-5m")
    if case .openedApp(_, let u) = r2 { rig.core.handleDictateURL(u); rig.drain() }
    _ = kb.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    rig.recognizer.nextFinishResult = "五分钟上限"
    rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "五分钟", open: "", level: 0.4, heard: true, silenceMs: 0))
    rig.drain()
    rig.clock.advance(by: 300.0)
    rig.appTick()
    _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    check(fieldA.committed == "五分钟上限", "5-minute max duration finishes and commits text")

    let r6s = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d-6s")
    if case .startedNoJump = r6s { rig.drain() }
    _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    rig.clock.advance(by: 6.1)
    rig.appTick()
    _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    check(fieldA.committed == "五分钟上限" && fieldA.marked == "" && kb.displayPhase == .idle && rig.audio.isRunning, "6s silence ends cleanly with no text and keeps warm")

    let rKill = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d-kill")
    if case .startedNoJump = rKill { rig.drain() }
    _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "断连前的话", open: "", level: 0.3, heard: true, silenceMs: 0))
    rig.drain()
    _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    rig.clock.advance(by: 2.5)
    _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    check(fieldA.committed == "五分钟上限断连前的话" && kb.displayPhase == .idle, "App killed after seen alive commits partial once")

    let endDone = DispatchSemaphore(value: 0)
    rig.core.handleEndWarmSession { endDone.signal() }
    _ = endDone.wait(timeout: .now() + 2.0)
    check(!rig.recognizer.isOpen && !rig.audio.isRunning, "handleEndWarmSession closes recognizer and stops warm before file removal")

    let r3 = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d-term")
    if case .openedApp(_, let u) = r3 { rig.core.handleDictateURL(u); rig.drain() }
    let tapQueue = DispatchQueue(label: "test.tap", attributes: .concurrent)
    let group = DispatchGroup()
    for _ in 0..<20 {
        group.enter()
        tapQueue.async {
            rig.audio.feed(samples: Array(repeating: Int16(42), count: 320))
            group.leave()
        }
    }
    rig.core.handleWillTerminate()
    group.wait()
    check(!rig.recognizer.isOpen && !rig.audio.isRunning && rig.recognizer.maxConcurrentOpen <= 1, "handleWillTerminate closes recognizer/audio without deadlock and <=1 model open")
}

// =========================================================================
// NEIGHBOR MATRIX: Every dictation end x Every keyboard state
// Invariants: text once in right field or nowhere, no marked text left,
// no recording running, state.json without words at the end.
// =========================================================================
private enum MatrixEnd: String, CaseIterable {
    case pause2s
    case noSpeech6s
    case keyboardFinish
    case overlayFinish
    case maxDuration5m
    case keyboardCancel
    case overlayCancel
    case interruption
    case lockRecording
    case lockConverting
    case bgTaskExpired
    case switchOff
    case modelRemoved
    case appKilled
}

private enum MatrixKeyboardState: String, CaseIterable {
    case onScreen
    case hidden
    case replacedProcess
    case otherField
}

private func testEndByKeyboardStateMatrix() {
    for endKind in MatrixEnd.allCases {
        for kbState in MatrixKeyboardState.allCases {
            let label = "matrix[\(endKind.rawValue) x \(kbState.rawValue)]"
            let rig = RigBox.make("mx-\(endKind.rawValue)-\(kbState.rawValue)")
            defer { rig.cleanup() }
            rig.deliverNotifications = false

            let fieldA = FakeField()
            let fieldB = FakeField()
            let kb1 = rig.makeKeyboard(instanceId: "kb1", lease: KeyTaoVoiceLeaseCoordinator())
            kb1.activate()

            let id = "mx-\(endKind.rawValue)-\(kbState.rawValue)"
            let start = kb1.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: id)
            guard case .openedApp(_, let url) = start else {
                check(false, "\(label): expected openedApp")
                continue
            }
            rig.appForeground = true
            rig.core.handleDictateURL(url)
            rig.drain()
            rig.appForeground = false
            rig.core.handleDidEnterBackground()
            rig.drain()

            // Field A adopts the dictation.
            _ = kb1.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)

            let emitsInitialSpeech = (endKind != .noSpeech6s)
            if emitsInitialSpeech {
                rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "半句", open: "", level: 0.4, heard: true, silenceMs: 0))
                rig.drain()
                _ = kb1.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
            }
            rig.recognizer.nextFinishResult = "完整一句"

            // Keyboard-initiated ends happen on screen before any hide/switch.
            if kbState != .onScreen && endKind != .keyboardFinish && endKind != .keyboardCancel {
                kb1.deactivate()
                if kbState == .otherField || (kbState == .replacedProcess && (endKind == .switchOff || endKind == .modelRemoved || endKind == .appKilled)) {
                    fieldA.marked = ""
                }
            }

            // Trigger the end on the App / keyboard side.
            switch endKind {
            case .pause2s:
                rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "半句", open: "", level: 0.0, heard: true, silenceMs: 2000))
                rig.drain()

            case .noSpeech6s:
                rig.clock.advance(by: 6.1)
                rig.appTick()

            case .keyboardFinish:
                kb1.finishDictation()
                if kbState != .onScreen {
                    kb1.deactivate()
                    if kbState == .otherField {
                        fieldA.marked = ""
                    }
                }
                rig.core.pollCommand()
                rig.drain()

            case .overlayFinish:
                rig.core.handleUserFinishFromOverlay()
                rig.drain()

            case .maxDuration5m:
                rig.clock.advance(by: 300.0)
                rig.appTick()

            case .keyboardCancel:
                kb1.cancelDictation(proxy: fieldA, clearProxyMarkedText: true)
                if kbState != .onScreen {
                    kb1.deactivate()
                }
                rig.core.pollCommand()
                rig.drain()

            case .overlayCancel:
                rig.core.handleUserCancelFromOverlay()
                rig.drain()
                // Advance one warm heartbeat while hidden so missed-terminal path is also exercised.
                if kbState == .hidden {
                    rig.clock.advance(by: 0.8)
                    rig.appTick()
                }

            case .interruption:
                rig.core.handleAudioInterruptionBegan()
                rig.drain()

            case .lockRecording:
                rig.core.handleScreenLocked()
                rig.drain()

            case .lockConverting:
                let entered = DispatchSemaphore(value: 0)
                let release = DispatchSemaphore(value: 0)
                rig.recognizer.onFinishGate = { entered.signal(); release.wait() }
                rig.core.handleUserFinishFromOverlay()
                entered.wait()
                rig.core.queue.sync {}
                rig.core.handleScreenLocked()
                rig.core.queue.sync {}
                rig.clock.advance(by: 1.5)
                rig.core.tick()
                rig.core.queue.sync {}
                release.signal()
                rig.drain()

            case .bgTaskExpired:
                let entered = DispatchSemaphore(value: 0)
                let release = DispatchSemaphore(value: 0)
                rig.recognizer.onFinishGate = { entered.signal(); release.wait() }
                rig.core.handleUserFinishFromOverlay()
                entered.wait()
                rig.core.queue.sync {}
                rig.bgTasks.triggerExpiration()
                release.signal()
                rig.drain()

            case .switchOff:
                rig.enabled = false
                rig.core.handleEnabledChanged(false)
                rig.drain()

            case .modelRemoved:
                let done = DispatchSemaphore(value: 0)
                rig.core.handleEndWarmSession { done.signal() }
                _ = done.wait(timeout: .now() + 2.0)

            case .appKilled:
                // App stops emitting heartbeats; keyboard timeout fires after 2 s.
                rig.clock.advance(by: 2.5)
            }

            // Now let the keyboard observe the end in its target state.
            let activeKB: KeyTaoVoiceSessionManager
            let featureGone = (endKind == .switchOff || endKind == .modelRemoved)
            switch kbState {
            case .onScreen:
                activeKB = kb1
                if featureGone {
                    kb1.cancelForFeatureUnavailable(proxy: fieldA, currentDocument: fieldA.documentId)
                } else {
                    _ = kb1.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
                    _ = kb1.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
                }

            case .hidden:
                activeKB = kb1
                if featureGone {
                    kb1.cancelForFeatureUnavailable(proxy: fieldA, currentDocument: fieldA.documentId)
                } else {
                    _ = kb1.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
                    _ = kb1.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
                }

            case .replacedProcess:
                let kb2 = rig.makeKeyboard(instanceId: "kb2", lease: KeyTaoVoiceLeaseCoordinator())
                activeKB = kb2
                if featureGone {
                    kb2.cancelForFeatureUnavailable(proxy: fieldA, currentDocument: fieldA.documentId)
                } else {
                    _ = kb2.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
                    _ = kb2.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
                }

            case .otherField:
                let kb2 = rig.makeKeyboard(instanceId: "kb2", lease: KeyTaoVoiceLeaseCoordinator())
                activeKB = kb2
                if featureGone {
                    kb2.cancelForFeatureUnavailable(proxy: fieldB, currentDocument: fieldB.documentId)
                } else {
                    _ = kb2.syncOnAppear(proxy: fieldB, currentDocument: fieldB.documentId, fieldAllowsVoice: true)
                    _ = kb2.syncFromStore(proxy: fieldB, currentDocument: fieldB.documentId, fieldAllowsVoice: true)
                }
            }

            // Scrub state.json via App maintenance tick (or next App startup after appKilled).
            if endKind == .appKilled {
                let restarted = KeyTaoVoiceCore(
                    queue: DispatchQueue(label: "test.restart.\(endKind.rawValue).\(kbState.rawValue)"),
                    store: rig.store,
                    modelsRoot: rig.modelsRoot,
                    recognizer: FakeRecognizer(),
                    audio: FakeAudioCapture(),
                    now: { rig.clock.now() }
                )
                restarted.startup(expectingDictateURL: false)
                restarted.queue.sync {}
            } else {
                rig.clock.advance(by: 0.8)
                rig.appTick()
            }

            // Expected text in Field A and Field B.
            let expectedA: String
            switch (endKind, kbState) {
            case (_, .otherField):
                expectedA = ""
            case (.pause2s, _), (.keyboardFinish, _), (.overlayFinish, _), (.maxDuration5m, _), (.interruption, _), (.lockConverting, _):
                expectedA = "完整一句"
            case (.bgTaskExpired, _):
                expectedA = "半句"
            case (.appKilled, .onScreen), (.appKilled, .hidden):
                expectedA = "半句"
            case (.appKilled, .replacedProcess):
                expectedA = ""
            case (.noSpeech6s, _), (.keyboardCancel, _), (.overlayCancel, _), (.lockRecording, _), (.switchOff, _), (.modelRemoved, _):
                expectedA = ""
            }

            check(fieldA.committed == expectedA,
                  "\(label): fieldA.committed='\(fieldA.committed)' expected='\(expectedA)'")
            check(fieldB.committed == "" && fieldB.marked == "",
                  "\(label): fieldB must stay empty (got '\(fieldB.visibleText)')")
            check(fieldA.marked == "",
                  "\(label): no marked text left in fieldA (got '\(fieldA.marked)')")
            check(!activeKB.isActive && activeKB.displayPhase == .idle,
                  "\(label): keyboard idle and inactive")
            if endKind != .appKilled {
                check(!rig.core.statusSnapshot().recording && rig.bgTasks.activeCount == 0,
                      "\(label): no active recording or leaked bg task")
            }
            let finalSt = rig.store.readState()
            check((finalSt?.fixed ?? "").isEmpty && (finalSt?.open ?? "").isEmpty,
                  "\(label): state.json has no leftover words (got fixed='\(finalSt?.fixed ?? "")' open='\(finalSt?.open ?? "")')")
        }
    }
}

@main
struct VoiceCrossTestRunner {
    static func main() {
        testFullJourneyNoNotifications()
        testCrossProcessFieldOwnership()
        testMissedTerminalStateClearsMarkedAndActive()
        testDeactivatedVoiceClearsMarkedText()
        testFinishWhileModelLoadsDropsPostFinishAudio()
        testConvertingHeartbeatAfterInterruptionAndLock()
        testReplayedDictateURLNeverRestartsRecording()
        testSwitchOffAndPrivacyScrub()
        testContractEndsAndSafetyExtras()
        testEndByKeyboardStateMatrix()

        if failCount == 0 {
            print("ALL VOICE CROSS TESTS PASSED (\(passCount) assertions)")
            exit(0)
        } else {
            fputs("VOICE CROSS TESTS FAILED (\(failCount) failed, \(passCount) passed)\n", stderr)
            exit(1)
        }
    }
}
