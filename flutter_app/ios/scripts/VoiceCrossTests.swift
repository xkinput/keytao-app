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
    private(set) var startCount = 0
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
        startCount += 1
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
    private var tasks: [(onExpire: () -> Void, finish: () -> Void)] = []
    private var activeIndex: Int?
    var onEndCheck: (() -> Void)?

    func begin(onExpire: @escaping () -> Void) -> () -> Void {
        var ended = false
        let localLock = NSLock()
        var taskIndex = 0
        let finish: () -> Void = { [weak self] in
            localLock.lock()
            let shouldEnd = !ended
            ended = true
            localLock.unlock()
            guard shouldEnd, let self else { return }
            self.onEndCheck?()
            self.lock.lock()
            self.endCount += 1
            self.activeCount = max(0, self.activeCount - 1)
            if self.activeIndex == taskIndex {
                self.activeIndex = nil
            }
            self.lock.unlock()
        }

        lock.lock()
        taskIndex = tasks.count
        beginCount += 1
        activeCount += 1
        tasks.append((onExpire: onExpire, finish: finish))
        activeIndex = taskIndex
        lock.unlock()

        return finish
    }

    func triggerExpiration() {
        lock.lock()
        let entry = activeIndex.map { tasks[$0] }
        lock.unlock()
        guard let entry else { return }
        entry.onExpire()
        entry.finish()
    }

    func triggerExpiration(at index: Int) {
        lock.lock()
        let entry = (index >= 0 && index < tasks.count) ? tasks[index] : nil
        lock.unlock()
        guard let entry else { return }
        entry.onExpire()
        entry.finish()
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
    var audioRoute = "in:MicrophoneBuiltIn,out:Speaker"
    var diagnostics: [KeyTaoVoiceEndDiagnostic] = []
    let userRoot: URL
    let logWriter: KeyTaoVoiceRuntimeLogWriter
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
        self.userRoot = rootDir.appendingPathComponent("keytao", isDirectory: true)
        self.logWriter = KeyTaoVoiceRuntimeLogWriter(userRoot: self.userRoot)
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
            },
            audioRouteProvider: { [unowned self] in self.audioRoute },
            onDictationEnded: { [unowned self] diag in
                self.diagnostics.append(diag)
                self.logWriter.writeDictationEnd(diag)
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
            sessionAlive: true, audioReady: true, heartbeat: rig.clock.now(), updatedAt: rig.clock.now()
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
    rig.recognizer.nextFinishResult = "锁屏前的话"
    rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "锁屏前的话", open: "", level: 0.4, heard: true, silenceMs: 0))
    rig.drain()
    _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    rig.core.handleScreenLocked()
    rig.drain()
    _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    check(fieldA.committed == "锁屏前的话" && fieldA.marked == "" && !rig.audio.isRunning, "Amendment 4: lock while recording finishes with words so far and ends warm")
    fieldA.committed = ""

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
            case (.pause2s, _), (.keyboardFinish, _), (.overlayFinish, _), (.maxDuration5m, _), (.interruption, _), (.lockRecording, _), (.lockConverting, _):
                expectedA = "完整一句"
            case (.bgTaskExpired, _):
                expectedA = "半句"
            case (.appKilled, .onScreen), (.appKilled, .hidden):
                expectedA = "半句"
            case (.appKilled, .replacedProcess):
                expectedA = ""
            case (.noSpeech6s, _), (.keyboardCancel, _), (.overlayCancel, _), (.switchOff, _), (.modelRemoved, _):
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

// =========================================================================
// ROUND 2 REPAIR 1: audioReady + waiting start ignores other ids
// =========================================================================
private func testStartWithoutRunningAudioAndWaitingStartGuard() {
    // 1A: Field A converting without warm sound (interrupted) -> Field B must jump,
    // and polling while waiting for d2's first state must not cancel d1 or overwrite start(d2).
    do {
        let rig = RigBox.make("r2-1a-conv-no-warm-fieldB")
        defer { rig.cleanup() }
        rig.deliverNotifications = false

        let finishEntered = DispatchSemaphore(value: 0)
        let allowFinishReturn = DispatchSemaphore(value: 0)
        let fieldA = FakeField()
        let fieldB = FakeField()
        let kb1 = rig.makeKeyboard(instanceId: "kb-A", lease: KeyTaoVoiceLeaseCoordinator())
        kb1.activate()

        let r1 = kb1.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d1-conv")
        if case .openedApp(_, let u) = r1 { rig.core.handleDictateURL(u); rig.drain() }
        rig.appForeground = false; rig.core.handleDidEnterBackground(); rig.drain()
        _ = kb1.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "甲话", open: "", level: 0.5, heard: true, silenceMs: 0))
        rig.drain()
        _ = kb1.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)

        rig.recognizer.onFinishGate = { finishEntered.signal(); allowFinishReturn.wait() }
        rig.core.handleAudioInterruptionBegan()
        finishEntered.wait()
        rig.core.queue.sync {}
        rig.clock.advance(by: 0.8); rig.core.tick(); rig.core.queue.sync {}
        let convState = rig.store.readState()
        check(!rig.audio.isRunning
              && convState?.isSessionFresh(now: rig.clock.now()) == true
              && convState?.audioReady == false,
              "R2-1A setup: converting without warm sound keeps fresh heartbeat with audioReady=false")

        // Verify decoding a state.json without audioReady gives audioReady == false
        let legacyRaw = #"{"seq":1,"dictationId":"d","phase":"idle","fixed":"","open":"","level":0,"heard":false,"silenceMs":0,"sessionAlive":true,"heartbeat":1,"updatedAt":1}"#
        let decodedLegacy = try? JSONDecoder().decode(KeyTaoVoiceState.self, from: Data(legacyRaw.utf8))
        check(decodedLegacy?.audioReady == false, "R2-1A: missing audioReady field decodes as false")

        let kb2 = rig.makeKeyboard(instanceId: "kb-B", lease: KeyTaoVoiceLeaseCoordinator())
        kb2.activate()
        let r2 = kb2.startDictation(model: rig.model, currentDocument: fieldB.documentId, dictationId: "d2-fieldB")
        if case .openedApp(let id2, let url2) = r2 {
            check(id2 == "d2-fieldB", "R2-1A: Field B jumps when converting has no running audio")
            // Poll while state.json still holds d1-conv -> must not clobber start(d2-fieldB) with cancel(d1-conv)
            _ = kb2.syncFromStore(proxy: fieldB, currentDocument: fieldB.documentId, fieldAllowsVoice: true)
            let cmd = rig.store.readCommand()
            check(cmd?.kind == .start && cmd?.dictationId == "d2-fieldB" && cmd?.noJump == false,
                  "R2-1A: waiting jump ignores other id without overwriting command.json (got \(String(describing: cmd?.kind)) \(cmd?.dictationId ?? ""))")
            check(!rig.store.isCommitted(dictationId: "d1-conv"),
                  "R2-1A: waiting jump does not claim other id")

            rig.recognizer.onFinishGate = nil
            allowFinishReturn.signal()
            rig.appForeground = true
            rig.core.handleDictateURL(url2)
            rig.drain()
            rig.appForeground = false; rig.core.handleDidEnterBackground(); rig.drain()
            _ = kb2.syncOnAppear(proxy: fieldB, currentDocument: fieldB.documentId, fieldAllowsVoice: true)
            rig.recognizer.nextFinishResult = "乙框成功"
            rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "乙框成功", open: "", level: 0.4, heard: true, silenceMs: 2000))
            rig.drain()
            _ = kb2.syncFromStore(proxy: fieldB, currentDocument: fieldB.documentId, fieldAllowsVoice: true)
            check(fieldB.committed == "乙框成功", "R2-1A: Field B jump dictation commits text cleanly")
        } else {
            allowFinishReturn.signal()
            rig.drain()
            check(false, "R2-1A: expected openedApp when audio is not running (got \(r2))")
        }
    }

    // 1B: Same-field cancel + immediate start while converting without warm sound -> must jump
    do {
        let rig = RigBox.make("r2-1b-cancel-restart-no-warm")
        defer { rig.cleanup() }
        rig.deliverNotifications = false

        let finishEntered = DispatchSemaphore(value: 0)
        let allowFinishReturn = DispatchSemaphore(value: 0)
        let fieldA = FakeField()
        let kb = rig.makeKeyboard(instanceId: "kb-same", lease: KeyTaoVoiceLeaseCoordinator())
        kb.activate()

        let r1 = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d1-same")
        if case .openedApp(_, let u) = r1 { rig.core.handleDictateURL(u); rig.drain() }
        rig.appForeground = false; rig.core.handleDidEnterBackground(); rig.drain()
        _ = kb.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "旧词", open: "", level: 0.4, heard: true, silenceMs: 0))
        rig.drain()
        _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)

        rig.recognizer.onFinishGate = { finishEntered.signal(); allowFinishReturn.wait() }
        rig.core.handleAudioInterruptionBegan()
        finishEntered.wait()
        rig.core.queue.sync {}
        rig.clock.advance(by: 0.8); rig.core.tick(); rig.core.queue.sync {}

        kb.cancelDictation(proxy: fieldA, clearProxyMarkedText: true)
        check(fieldA.marked == "", "R2-1B: own prior dictation cleared from field before new start")
        let r2 = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d2-same")
        if case .openedApp(let id2, let url2) = r2 {
            check(id2 == "d2-same", "R2-1B: cancel + immediate start without warm sound jumps")
            rig.recognizer.onFinishGate = nil
            allowFinishReturn.signal()
            rig.appForeground = true
            rig.core.handleDictateURL(url2)
            rig.drain()
            rig.appForeground = false; rig.core.handleDidEnterBackground(); rig.drain()
            _ = kb.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
            rig.recognizer.nextFinishResult = "重来成功"
            rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "重来成功", open: "", level: 0.4, heard: true, silenceMs: 2000))
            rig.drain()
            _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
            check(fieldA.committed == "重来成功" && fieldA.marked == "", "R2-1B: restarted dictation commits cleanly")
        } else {
            allowFinishReturn.signal()
            rig.drain()
            check(false, "R2-1B: expected openedApp after cancel without warm sound (got \(r2))")
        }
    }

    // 1C: Two keyboard instances: inst2 starts no-jump while inst1 dictates (warm audio running).
    // Polling state(d1) during no-jump grace must not send cancel(d1) or reset displayPhase!
    do {
        let rig = RigBox.make("r2-1c-two-instances-grace")
        defer { rig.cleanup() }
        rig.deliverNotifications = false

        let sharedLease = KeyTaoVoiceLeaseCoordinator()
        let fieldA = FakeField()
        let fieldB = FakeField()
        let kb1 = rig.makeKeyboard(instanceId: "kb-inst1", lease: sharedLease)
        let kb2 = rig.makeKeyboard(instanceId: "kb-inst2", lease: sharedLease)
        kb1.activate()

        let r1 = kb1.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d1-inst")
        if case .openedApp(_, let u) = r1 { rig.core.handleDictateURL(u); rig.drain() }
        rig.appForeground = false; rig.core.handleDidEnterBackground(); rig.drain()
        _ = kb1.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "实例一", open: "", level: 0.4, heard: true, silenceMs: 0))
        rig.drain()
        _ = kb1.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        check(fieldA.marked == "实例一", "R2-1C setup: inst1 dictating d1-inst in Field A")

        let r2 = kb2.startDictation(model: rig.model, currentDocument: fieldB.documentId, dictationId: "d2-inst")
        check(r2 == .startedNoJump(dictationId: "d2-inst"), "R2-1C: inst2 starts no-jump while warm audio runs")

        // Before App polls start(d2-inst), inst2 polls state.json which still has d1-inst!
        _ = kb2.syncFromStore(proxy: fieldB, currentDocument: fieldB.documentId, fieldAllowsVoice: true)
        let cmdAfterPoll = rig.store.readCommand()
        check(cmdAfterPoll?.kind == .start && cmdAfterPoll?.dictationId == "d2-inst",
              "R2-1C: inst2 waiting no-jump does not overwrite start(d2-inst) with cancel(d1-inst) (got \(String(describing: cmdAfterPoll?.kind)) \(cmdAfterPoll?.dictationId ?? ""))")
        check(kb2.displayPhase == .listening && kb2.isPolling && !rig.store.isCommitted(dictationId: "d1-inst"),
              "R2-1C: inst2 stays listening/polling and does not claim d1-inst")

        // App's 100ms command poll picks up start(d2-inst)
        rig.core.pollCommand()
        rig.drain()
        _ = kb2.syncFromStore(proxy: fieldB, currentDocument: fieldB.documentId, fieldAllowsVoice: true)
        rig.recognizer.nextFinishResult = "实例二接棒"
        rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "实例二接棒", open: "", level: 0.4, heard: true, silenceMs: 2000))
        rig.drain()
        _ = kb2.syncFromStore(proxy: fieldB, currentDocument: fieldB.documentId, fieldAllowsVoice: true)
        check(fieldB.committed == "实例二接棒" && fieldA.committed == "",
              "R2-1C: inst2 dictation commits in Field B cleanly")
    }

    // 1D: Waiting no-jump start still falls back to jump after 1.5s while state.json holds another id
    do {
        let rig = RigBox.make("r2-1d-grace-fallback-other-id")
        defer { rig.cleanup() }
        rig.deliverNotifications = false

        let fieldA = FakeField()
        let fieldB = FakeField()
        let kb1 = rig.makeKeyboard(instanceId: "kb-1", lease: KeyTaoVoiceLeaseCoordinator())
        kb1.activate()
        let r1 = kb1.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d1-hang")
        if case .openedApp(_, let u) = r1 { rig.core.handleDictateURL(u); rig.drain() }
        _ = kb1.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)

        let kb2 = rig.makeKeyboard(instanceId: "kb-2", lease: KeyTaoVoiceLeaseCoordinator())
        kb2.activate()
        let r2 = kb2.startDictation(model: rig.model, currentDocument: fieldB.documentId, dictationId: "d2-fb")
        check(r2 == .startedNoJump(dictationId: "d2-fb"), "R2-1D setup: starts no-jump")

        // App never polls command; 1.5s passes while state.json still holds d1-hang
        rig.clock.advance(by: 0.5)
        _ = kb2.syncFromStore(proxy: fieldB, currentDocument: fieldB.documentId, fieldAllowsVoice: true)
        check(kb2.displayPhase == .listening && rig.openedURLs.count == 1, "R2-1D: still waiting at 0.5s")

        rig.clock.advance(by: 1.0)
        _ = kb2.syncFromStore(proxy: fieldB, currentDocument: fieldB.documentId, fieldAllowsVoice: true)
        check(rig.openedURLs.last == KeyTaoVoiceSessionManager.dictateURL(for: "d2-fb")
              && rig.store.readCommand()?.kind == .start
              && rig.store.readCommand()?.dictationId == "d2-fb"
              && rig.store.readCommand()?.noJump == false,
              "R2-1D: waiting no-jump still falls back to jump after 1.5s")
    }
}

// =========================================================================
// ROUND 2 REPAIR 2: document: null on disk and a new keyboard process
// =========================================================================
private func testNullDocumentBindingInNewProcess() {
    // 2A: Jump within 60s, Process 1 wrote binding(document: null), Process 2 appears with settled docA -> binds & commits
    do {
        let rig = RigBox.make("r2-2a-jump-null-then-docA")
        defer { rig.cleanup() }
        rig.deliverNotifications = false

        let docA = UUID()
        let fieldA = FakeField(documentId: docA)
        let fieldB = FakeField(documentId: UUID())
        let kb1 = rig.makeKeyboard(instanceId: "kb-p1", lease: KeyTaoVoiceLeaseCoordinator())
        kb1.activate()

        let r = kb1.startDictation(model: rig.model, currentDocument: nil, dictationId: "d-null-jumpA")
        guard case .openedApp(_, let url) = r else { check(false, "R2-2A setup: expected jump"); return }
        rig.appForeground = true; rig.core.handleDictateURL(url); rig.drain()
        rig.appForeground = false; rig.core.handleDidEnterBackground(); rig.drain()

        // Process 1 appears while documentIdentifier is still nil -> writes binding.json(document: null)
        _ = kb1.syncOnAppear(proxy: FakeField(documentId: nil), currentDocument: nil, fieldAllowsVoice: true)
        check(rig.store.readBinding()?.dictationId == "d-null-jumpA" && rig.store.readBinding()?.document == nil,
              "R2-2A setup: binding.json written with document: null")
        kb1.deactivate()

        rig.recognizer.nextFinishResult = "跳转空转真新进程"
        rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "跳转空转真新进程", open: "", level: 0.4, heard: true, silenceMs: 2000))
        rig.drain()

        // Process 2 appears in the same field, now with settled docA
        let kb2 = rig.makeKeyboard(instanceId: "kb-p2", lease: KeyTaoVoiceLeaseCoordinator())
        _ = kb2.syncOnAppear(proxy: fieldA, currentDocument: docA, fieldAllowsVoice: true)
        check(fieldA.committed == "跳转空转真新进程",
              "R2-2A: Process 2 with settled docA adopts jump dictation whose disk binding had document: null (got '\(fieldA.committed)')")
        check(rig.store.readBinding()?.document == docA.uuidString,
              "R2-2A: binding.json upgraded to docA on disk")

        // Process 3 in Field B must still reject once bound to docA
        let kb3 = rig.makeKeyboard(instanceId: "kb-p3", lease: KeyTaoVoiceLeaseCoordinator())
        _ = kb3.syncOnAppear(proxy: fieldB, currentDocument: fieldB.documentId, fieldAllowsVoice: true)
        check(fieldB.visibleText == "", "R2-2A: Field B still gets nothing")
    }

    // 2B: Jump within 60s, Process 1 wrote document: null, Process 2 appears STILL nil -> upgrades nil->docA and rebinds within 0.5s
    do {
        let rig = RigBox.make("r2-2b-jump-null-still-nil-upgrade-rebind")
        defer { rig.cleanup() }
        rig.deliverNotifications = false

        let docA = UUID()
        let docA2 = UUID()
        let fieldA = FakeField(documentId: docA2)
        let kb1 = rig.makeKeyboard(instanceId: "kb-p1", lease: KeyTaoVoiceLeaseCoordinator())
        kb1.activate()

        let r = kb1.startDictation(model: rig.model, currentDocument: nil, dictationId: "d-null-jumpB")
        guard case .openedApp(_, let url) = r else { check(false, "R2-2B setup: expected jump"); return }
        rig.appForeground = true; rig.core.handleDictateURL(url); rig.drain()
        rig.appForeground = false; rig.core.handleDidEnterBackground(); rig.drain()

        _ = kb1.syncOnAppear(proxy: FakeField(documentId: nil), currentDocument: nil, fieldAllowsVoice: true)
        kb1.deactivate()

        // Process 2 appears while documentIdentifier is STILL nil
        let kb2 = rig.makeKeyboard(instanceId: "kb-p2", lease: KeyTaoVoiceLeaseCoordinator())
        _ = kb2.syncOnAppear(proxy: fieldA, currentDocument: nil, fieldAllowsVoice: true)
        check(kb2.displayPhase == .listening, "R2-2B: Process 2 adopts while still nil")

        // +0.1s: documentIdentifier upgrades nil -> docA
        rig.clock.advance(by: 0.1)
        kb2.handleFieldChanged(to: docA, fieldAllowsVoice: true, proxy: fieldA)
        check(kb2.displayPhase == .listening && rig.store.readBinding()?.document == docA.uuidString,
              "R2-2B: nil upgrades to first real docA and persists binding.json")

        // +0.2s (total 0.3s <= 0.5s, before any text written): rebinds docA -> docA2
        rig.clock.advance(by: 0.2)
        kb2.handleFieldChanged(to: docA2, fieldAllowsVoice: true, proxy: fieldA)
        check(kb2.displayPhase == .listening && rig.store.readBinding()?.document == docA2.uuidString,
              "R2-2B: rebinds within 0.5s window to docA2 and persists binding.json")

        rig.recognizer.nextFinishResult = "空升级再重绑"
        rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "空升级再重绑", open: "", level: 0.4, heard: true, silenceMs: 2000))
        rig.drain()
        _ = kb2.syncFromStore(proxy: fieldA, currentDocument: docA2, fieldAllowsVoice: true)
        check(fieldA.committed == "空升级再重绑", "R2-2B: commits text after nil->docA->docA2 upgrade/rebind")
    }

    // 2C: Jump older than 60s with document: null -> real doc is otherField, nil against nil goes on
    do {
        let rig = RigBox.make("r2-2c-jump-expired-null")
        defer { rig.cleanup() }
        let docA = UUID()
        let fieldA = FakeField(documentId: docA)
        let fieldNil = FakeField(documentId: nil)

        try! rig.store.writeCommand(KeyTaoVoiceCommand(
            seq: 1, kind: .start, dictationId: "d-old-jump-real", requestedAt: rig.clock.now() - 65,
            keyboardInstanceId: "kb-1", noJump: false, modelPath: rig.model.path, modelVersion: rig.model.version
        ))
        try! rig.store.writeBinding(KeyTaoVoiceBinding(dictationId: "d-old-jump-real", document: nil, writtenAt: rig.clock.now() - 60))
        try! rig.store.writeState(KeyTaoVoiceState(
            seq: 2, dictationId: "d-old-jump-real", phase: .finished, fixed: "超时不可升", open: "",
            sessionAlive: false, heartbeat: 0, updatedAt: rig.clock.now()
        ))
        let kbReal = rig.makeKeyboard(instanceId: "kb-real", lease: KeyTaoVoiceLeaseCoordinator())
        let sumReal = kbReal.syncOnAppear(proxy: fieldA, currentDocument: docA, fieldAllowsVoice: true)
        check(sumReal?.didRejectOtherField == true && fieldA.visibleText == "",
              "R2-2C: >60s jump with document:null rejects real docA as otherField")

        try! rig.store.writeCommand(KeyTaoVoiceCommand(
            seq: 3, kind: .start, dictationId: "d-old-jump-nil", requestedAt: rig.clock.now() - 65,
            keyboardInstanceId: "kb-1", noJump: false, modelPath: rig.model.path, modelVersion: rig.model.version
        ))
        try! rig.store.writeBinding(KeyTaoVoiceBinding(dictationId: "d-old-jump-nil", document: nil, writtenAt: rig.clock.now() - 60))
        try! rig.store.writeState(KeyTaoVoiceState(
            seq: 4, dictationId: "d-old-jump-nil", phase: .finished, fixed: "超时空对空", open: "",
            sessionAlive: false, heartbeat: 0, updatedAt: rig.clock.now()
        ))
        let kbNil = rig.makeKeyboard(instanceId: "kb-nil", lease: KeyTaoVoiceLeaseCoordinator())
        _ = kbNil.syncOnAppear(proxy: fieldNil, currentDocument: nil, fieldAllowsVoice: true)
        check(fieldNil.committed == "超时空对空", "R2-2C: >60s jump with document:null still allows nil against nil")
    }

    // 2D: No-jump with document: null in new process -> real doc is otherField, nil against nil goes on (and never upgrades)
    do {
        let rig = RigBox.make("r2-2d-nojump-null")
        defer { rig.cleanup() }
        let docA = UUID()
        let fieldA = FakeField(documentId: docA)
        let fieldNil = FakeField(documentId: nil)

        try! rig.store.writeCommand(KeyTaoVoiceCommand(
            seq: 1, kind: .start, dictationId: "d-nj-null-real", requestedAt: rig.clock.now(),
            keyboardInstanceId: "kb-1", noJump: true, modelPath: rig.model.path, modelVersion: rig.model.version
        ))
        try! rig.store.writeBinding(KeyTaoVoiceBinding(dictationId: "d-nj-null-real", document: nil, writtenAt: rig.clock.now()))
        try! rig.store.writeState(KeyTaoVoiceState(
            seq: 2, dictationId: "d-nj-null-real", phase: .finished, fixed: "免跳不可升", open: "",
            sessionAlive: false, heartbeat: 0, updatedAt: rig.clock.now()
        ))
        let kbReal = rig.makeKeyboard(instanceId: "kb-nj-real", lease: KeyTaoVoiceLeaseCoordinator())
        let sumReal = kbReal.syncOnAppear(proxy: fieldA, currentDocument: docA, fieldAllowsVoice: true)
        check(sumReal?.didRejectOtherField == true && fieldA.visibleText == "",
              "R2-2D: no-jump with document:null rejects real docA as otherField in new process")

        try! rig.store.writeCommand(KeyTaoVoiceCommand(
            seq: 3, kind: .start, dictationId: "d-nj-null-nil", requestedAt: rig.clock.now(),
            keyboardInstanceId: "kb-1", noJump: true, modelPath: rig.model.path, modelVersion: rig.model.version
        ))
        try! rig.store.writeBinding(KeyTaoVoiceBinding(dictationId: "d-nj-null-nil", document: nil, writtenAt: rig.clock.now()))
        try! rig.store.writeState(KeyTaoVoiceState(
            seq: 4, dictationId: "d-nj-null-nil", phase: .listening, fixed: "免跳空对空", open: "",
            sessionAlive: true, heartbeat: rig.clock.now(), updatedAt: rig.clock.now()
        ))
        let kbNil = rig.makeKeyboard(instanceId: "kb-nj-nil", lease: KeyTaoVoiceLeaseCoordinator())
        _ = kbNil.syncOnAppear(proxy: fieldNil, currentDocument: nil, fieldAllowsVoice: true)
        check(fieldNil.marked == "免跳空对空" && kbNil.displayPhase == .listening,
              "R2-2D: no-jump with document:null allows nil against nil in new process")

        // Later becoming a real doc in this new process must reject (not upgrade)
        kbNil.handleFieldChanged(to: docA, fieldAllowsVoice: true, proxy: fieldA)
        check(kbNil.displayPhase == .idle && fieldA.visibleText == "",
              "R2-2D: no-jump null->real in new process cancels as otherField")
    }
}

// =========================================================================
// ROUND 2 REPAIR 3 (NIT): Stale bg task expiry must not end new dictation's task
// =========================================================================
private func testStaleBackgroundTaskExpiryDoesNotEndNewTask() {
    let rig = RigBox.make("r2-3-stale-bg-expiry")
    defer { rig.cleanup() }
    rig.deliverNotifications = true

    let finishEntered1 = DispatchSemaphore(value: 0)
    let allowFinish1 = DispatchSemaphore(value: 0)
    let fieldA = FakeField()
    let kb = rig.makeKeyboard(instanceId: "kb-1", lease: KeyTaoVoiceLeaseCoordinator())
    kb.activate()

    let r1 = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d1-bg")
    if case .openedApp(_, let u) = r1 { rig.core.handleDictateURL(u); rig.drain() }
    rig.appForeground = false; rig.core.handleDidEnterBackground(); rig.drain()
    _ = kb.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "第一句", open: "", level: 0.4, heard: true, silenceMs: 0))
    rig.drain()

    rig.recognizer.onFinishGate = { finishEntered1.signal(); allowFinish1.wait() }
    kb.finishDictation()
    finishEntered1.wait()
    rig.core.queue.sync {}
    check(rig.bgTasks.beginCount == 1 && rig.bgTasks.activeCount == 1, "R2-3 setup: d1 bg task #0 active")

    // Cancel d1 and start d2, then finish d2 so bg task #1 is active
    kb.cancelDictation(proxy: fieldA, clearProxyMarkedText: true)
    rig.core.queue.sync {}
    rig.recognizer.onFinishGate = nil
    allowFinish1.signal()
    rig.drain()
    check(rig.bgTasks.endCount == 1 && rig.bgTasks.activeCount == 0, "R2-3 setup: d1 bg task #0 ended")

    let r2 = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d2-bg")
    check(r2 == .startedNoJump(dictationId: "d2-bg"), "R2-3 setup: d2 started no-jump")
    rig.drain()
    _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "第二句", open: "", level: 0.4, heard: true, silenceMs: 0))
    rig.drain()

    let finishEntered2 = DispatchSemaphore(value: 0)
    let allowFinish2 = DispatchSemaphore(value: 0)
    rig.recognizer.nextFinishResult = "第二句完整"
    rig.recognizer.onFinishGate = { finishEntered2.signal(); allowFinish2.wait() }
    kb.finishDictation()
    finishEntered2.wait()
    rig.core.queue.sync {}
    check(rig.bgTasks.beginCount == 2 && rig.bgTasks.activeCount == 1 && rig.bgTasks.endCount == 1,
          "R2-3 setup: d2 bg task #1 active")

    // Late expiration callback from old d1 (task #0) arrives while d2 is converting!
    rig.bgTasks.triggerExpiration(at: 0)
    check(rig.bgTasks.activeCount == 1 && rig.bgTasks.endCount == 1,
          "R2-3: stale expiry of d1 must not end d2's active bg task (active=\(rig.bgTasks.activeCount) end=\(rig.bgTasks.endCount))")
    check(rig.store.readState()?.phase == .listening && rig.store.readState()?.dictationId == "d2-bg",
          "R2-3: d2 stays converting undisturbed")

    allowFinish2.signal()
    rig.drain()
    _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    check(fieldA.committed == "第二句完整" && rig.bgTasks.activeCount == 0 && rig.bgTasks.endCount == 2,
          "R2-3: d2 finishes cleanly and ends its own bg task")
}

// =========================================================================
// UNCAUGHT FAULTS REGRESSION SUITE: F1, F2, F3, F4, F7
// =========================================================================

// F1: binding.json must be persisted when field rebinds within 0.5 s
private func testFaultF1RebindWithinHalfSecondPersistsBinding() {
    let rig = RigBox.make("fault-f1-rebind-persist")
    defer { rig.cleanup() }
    rig.deliverNotifications = false

    let docTemp = UUID()
    let docReal = UUID()
    let fieldTemp = FakeField(documentId: docTemp)
    let fieldReal = FakeField(documentId: docReal)

    let kb1 = rig.makeKeyboard(instanceId: "kb-f1-p1", lease: KeyTaoVoiceLeaseCoordinator())
    kb1.activate()
    let r = kb1.startDictation(model: rig.model, currentDocument: docTemp, dictationId: "d-f1")
    guard case .openedApp(_, let url) = r else { check(false, "F1 setup: expected jump"); return }
    rig.appForeground = true; rig.core.handleDictateURL(url); rig.drain()
    rig.appForeground = false; rig.core.handleDidEnterBackground(); rig.drain()

    // Process 1 binds to temporary docTemp before any speech arrives
    _ = kb1.syncOnAppear(proxy: fieldTemp, currentDocument: docTemp, fieldAllowsVoice: true)
    check(rig.store.readBinding()?.document == docTemp.uuidString, "F1 setup: bound to docTemp")

    // Within 0.5 s before any text is written, field settles to docReal
    rig.clock.advance(by: 0.2)
    kb1.handleFieldChanged(to: docReal, fieldAllowsVoice: true, proxy: fieldReal)
    check(rig.store.readBinding()?.document == docReal.uuidString,
          "F1: binding.json updated on disk to docReal after 0.5s rebind (got \(rig.store.readBinding()?.document ?? "nil"))")

    // Process replacement: Process 2 appears in docReal and must adopt & commit final text
    kb1.deactivate()
    rig.recognizer.nextFinishResult = "重绑已落盘"
    rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "重绑已落盘", open: "", level: 0.4, heard: true, silenceMs: 2000))
    rig.drain()

    let kb2 = rig.makeKeyboard(instanceId: "kb-f1-p2", lease: KeyTaoVoiceLeaseCoordinator())
    _ = kb2.syncOnAppear(proxy: fieldReal, currentDocument: docReal, fieldAllowsVoice: true)
    check(fieldReal.committed == "重绑已落盘", "F1: new process commits text using persisted rebound binding.json")
}

// F2: 1.5 s fallback from no-jump to jump must remove the old binding.json
private func testFaultF2Fallback1500msRemovesOldBinding() {
    let rig = RigBox.make("fault-f2-fallback-remove-binding")
    defer { rig.cleanup() }
    rig.deliverNotifications = false

    let fieldA = FakeField()
    let fieldB = FakeField()

    try! rig.store.writeState(KeyTaoVoiceState(
        seq: 1, dictationId: "", phase: .idle, fixed: "", open: "",
        sessionAlive: true, audioReady: true, heartbeat: rig.clock.now(), updatedAt: rig.clock.now()
    ))

    let kb1 = rig.makeKeyboard(instanceId: "kb-f2-p1", lease: KeyTaoVoiceLeaseCoordinator())
    kb1.activate()
    let r = kb1.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d-f2")
    check(r == .startedNoJump(dictationId: "d-f2"), "F2 setup: starts no-jump")
    check(rig.store.readBinding()?.dictationId == "d-f2" && rig.store.readBinding()?.document == fieldA.documentId?.uuidString,
          "F2 setup: no-jump wrote binding.json for fieldA")

    // 1.5 s passes with no listening state -> falls back to jump and must remove binding.json
    rig.clock.advance(by: 1.5)
    let fellBack = kb1.checkNoJumpFallbackIfDue()
    check(fellBack, "F2: fallback triggered at 1.5s")
    check(rig.store.readBinding() == nil, "F2: 1.5s fallback removes old binding.json")

    // After fallback jump, Process 2 in Field B (first field within 60s) can take over the jump dictation
    kb1.deactivate()
    rig.appForeground = true
    rig.core.handleDictateURL(rig.openedURLs.last!)
    rig.drain()
    rig.appForeground = false; rig.core.handleDidEnterBackground(); rig.drain()
    rig.recognizer.nextFinishResult = "回退后新框接管"
    rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "回退后新框接管", open: "", level: 0.4, heard: true, silenceMs: 2000))
    rig.drain()

    let kb2 = rig.makeKeyboard(instanceId: "kb-f2-p2", lease: KeyTaoVoiceLeaseCoordinator())
    _ = kb2.syncOnAppear(proxy: fieldB, currentDocument: fieldB.documentId, fieldAllowsVoice: true)
    check(fieldB.committed == "回退后新框接管", "F2: jump takeover after 1.5s fallback succeeds without stale binding")
}

// F3: Starting a new dictation while an old one is converting must end the old background task
private func testFaultF3NewDictationEndsOldConvertingBgTask() {
    let rig = RigBox.make("fault-f3-supersede-bg-task")
    defer { rig.cleanup() }
    rig.deliverNotifications = true

    let finishEntered = DispatchSemaphore(value: 0)
    let allowFinish = DispatchSemaphore(value: 0)
    let fieldA = FakeField()
    let fieldB = FakeField()

    let kb1 = rig.makeKeyboard(instanceId: "kb-f3-1", lease: KeyTaoVoiceLeaseCoordinator())
    kb1.activate()
    let r1 = kb1.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d1-f3")
    if case .openedApp(_, let u) = r1 { rig.core.handleDictateURL(u); rig.drain() }
    rig.appForeground = false; rig.core.handleDidEnterBackground(); rig.drain()
    _ = kb1.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "旧句", open: "", level: 0.4, heard: true, silenceMs: 0))
    rig.drain()

    rig.recognizer.onFinishGate = { finishEntered.signal(); allowFinish.wait() }
    kb1.finishDictation()
    finishEntered.wait()
    rig.core.queue.sync {}
    check(rig.bgTasks.beginCount == 1 && rig.bgTasks.activeCount == 1 && rig.bgTasks.endCount == 0,
          "F3 setup: d1 converting holds bg task")

    // Start d2 directly while d1 is still converting (without cancelling d1 first)
    let kb2 = rig.makeKeyboard(instanceId: "kb-f3-2", lease: KeyTaoVoiceLeaseCoordinator())
    kb2.activate()
    let r2 = kb2.startDictation(model: rig.model, currentDocument: fieldB.documentId, dictationId: "d2-f3")
    check(r2 == .startedNoJump(dictationId: "d2-f3"), "F3 setup: d2 starts no-jump while d1 converts with warm sound")
    rig.core.queue.sync {}
    check(rig.bgTasks.activeCount == 0 && rig.bgTasks.endCount == 1,
          "F3: new dictation immediately ends superseded converting dictation's bg task (active=\(rig.bgTasks.activeCount) end=\(rig.bgTasks.endCount))")

    rig.recognizer.onFinishGate = nil
    allowFinish.signal()
    rig.drain()
}

// F4: runSyncOnQueue called when already executing on core.queue must not deadlock/trap
private func testFaultF4RunSyncOnQueueFromCoreQueue() {
    let rig = RigBox.make("fault-f4-reentrant-queue")
    defer { rig.cleanup() }
    rig.deliverNotifications = true

    let finishEntered = DispatchSemaphore(value: 0)
    let allowFinish = DispatchSemaphore(value: 0)
    let fieldA = FakeField()

    let kb = rig.makeKeyboard(instanceId: "kb-f4", lease: KeyTaoVoiceLeaseCoordinator())
    kb.activate()
    let r = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d-f4")
    if case .openedApp(_, let u) = r { rig.core.handleDictateURL(u); rig.drain() }
    rig.appForeground = false; rig.core.handleDidEnterBackground(); rig.drain()
    _ = kb.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "同队列过期", open: "", level: 0.4, heard: true, silenceMs: 0))
    rig.drain()

    rig.recognizer.onFinishGate = { finishEntered.signal(); allowFinish.wait() }
    kb.finishDictation()
    finishEntered.wait()
    rig.core.queue.sync {}
    check(rig.bgTasks.activeCount == 1, "F4 setup: bg task active")

    // Invoke bg task expiration FROM core.queue itself -> hits runSyncOnQueue reentrantly
    rig.core.queue.sync {
        rig.bgTasks.triggerExpiration()
    }
    let st = rig.store.readState()
    check(st?.phase == .interrupted && st?.fixed == "同队列过期" && rig.bgTasks.activeCount == 0,
          "F4: expiration invoked on core.queue completes reentrantly without deadlock/trap")

    rig.recognizer.onFinishGate = nil
    allowFinish.signal()
    rig.drain()
}

// F7: Screen lock while converting during model load must keep buffered pre-finish sound
private func testFaultF7LockWhileConvertingDuringModelLoadKeepsBufferedSound() {
    let rig = RigBox.make("fault-f7-lock-converting-keeps-buffer")
    defer { rig.cleanup() }
    rig.deliverNotifications = true

    let openEntered = DispatchSemaphore(value: 0)
    let allowOpen = DispatchSemaphore(value: 0)
    rig.recognizer.onOpenGate = { openEntered.signal(); allowOpen.wait() }
    rig.recognizer.nextFinishResult = "锁屏保留缓存"

    let fieldA = FakeField()
    let kb = rig.makeKeyboard(instanceId: "kb-f7", lease: KeyTaoVoiceLeaseCoordinator())
    kb.activate()
    let r = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d-f7")
    if case .openedApp(_, let u) = r { rig.core.handleDictateURL(u) }
    openEntered.wait()
    rig.core.queue.sync {}
    _ = kb.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)

    // Capture audio before finish while model is still loading
    rig.audio.feed(samples: Array(repeating: Int16(77), count: 120))
    kb.finishDictation()
    rig.core.queue.sync {}

    // Screen locks while converting BEFORE model finishes loading
    rig.core.handleScreenLocked()
    rig.core.queue.sync {}
    check(!rig.audio.isRunning, "F7 setup: screen lock stops warm audio")

    // Model finishes loading -> must still transcribe the 120 kept samples!
    rig.recognizer.onOpenGate = nil
    allowOpen.signal()
    rig.drain()

    let keptCount = rig.recognizer.pushedSamples.filter { $0 == 77 }.count
    check(keptCount == 120 && rig.recognizer.finishCount == 1,
          "F7: lock while converting preserves buffered pre-finish audio (kept=\(keptCount), finishCount=\(rig.recognizer.finishCount))")
    _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    check(fieldA.committed == "锁屏保留缓存", "F7: buffered audio transcribed and committed after lock during model load")
}

// =========================================================================
// WALKTHROUGH SCENARIOS WITH BOTH REAL SIDES
// =========================================================================
private func testWalkthroughScenariosBothRealSides() {
    // W1: Start in field B while field A still converts WITH warm sound
    do {
        let rig = RigBox.make("w1-fieldB-while-fieldA-converts-warm")
        defer { rig.cleanup() }
        rig.deliverNotifications = false

        let finishEntered = DispatchSemaphore(value: 0)
        let allowFinish = DispatchSemaphore(value: 0)
        let fieldA = FakeField()
        let fieldB = FakeField()
        let kb1 = rig.makeKeyboard(instanceId: "kb-w1-A", lease: KeyTaoVoiceLeaseCoordinator())
        kb1.activate()

        let r1 = kb1.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "w1-d1")
        if case .openedApp(_, let u) = r1 { rig.core.handleDictateURL(u); rig.drain() }
        rig.appForeground = false; rig.core.handleDidEnterBackground(); rig.drain()
        _ = kb1.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "甲框转换中", open: "", level: 0.4, heard: true, silenceMs: 0))
        rig.drain()
        _ = kb1.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)

        rig.recognizer.onFinishGate = { finishEntered.signal(); allowFinish.wait() }
        kb1.finishDictation()
        rig.core.pollCommand()
        finishEntered.wait()
        rig.core.queue.sync {}
        check(rig.audio.isRunning && rig.store.readState()?.audioReady == true, "W1-warm setup: audioReady=true while converting warm")

        let kb2 = rig.makeKeyboard(instanceId: "kb-w1-B", lease: KeyTaoVoiceLeaseCoordinator())
        kb2.activate()
        let r2 = kb2.startDictation(model: rig.model, currentDocument: fieldB.documentId, dictationId: "w1-d2")
        check(r2 == .startedNoJump(dictationId: "w1-d2"), "W1-warm: Field B starts no-jump while Field A converts warm")
        _ = kb2.syncFromStore(proxy: fieldB, currentDocument: fieldB.documentId, fieldAllowsVoice: true)
        check(rig.store.readCommand()?.kind == .start && rig.store.readCommand()?.dictationId == "w1-d2" && kb2.displayPhase == .listening,
              "W1-warm: waiting start in Field B ignores d1")

        rig.core.pollCommand()
        rig.core.queue.sync {}
        check(rig.bgTasks.activeCount == 0 && rig.bgTasks.endCount == 1, "W1-warm: d2 ended d1's converting bg task")
        rig.recognizer.onFinishGate = nil
        allowFinish.signal()
        rig.drain()

        _ = kb2.syncFromStore(proxy: fieldB, currentDocument: fieldB.documentId, fieldAllowsVoice: true)
        rig.recognizer.nextFinishResult = "乙框免跳成功"
        rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "乙框免跳成功", open: "", level: 0.4, heard: true, silenceMs: 2000))
        rig.drain()
        _ = kb2.syncFromStore(proxy: fieldB, currentDocument: fieldB.documentId, fieldAllowsVoice: true)
        check(fieldB.committed == "乙框免跳成功" && fieldA.committed == "", "W1-warm: Field B commits d2; Field A receives nothing")
    }

    // W2: Cancel and at once a new start in the same field (warm sound running)
    do {
        let rig = RigBox.make("w2-cancel-immediate-start-warm")
        defer { rig.cleanup() }
        rig.deliverNotifications = false

        let fieldA = FakeField()
        let kb = rig.makeKeyboard(instanceId: "kb-w2", lease: KeyTaoVoiceLeaseCoordinator())
        kb.activate()

        let r1 = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "w2-d1")
        if case .openedApp(_, let u) = r1 { rig.core.handleDictateURL(u); rig.drain() }
        rig.appForeground = false; rig.core.handleDidEnterBackground(); rig.drain()
        _ = kb.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "要取消的词", open: "", level: 0.4, heard: true, silenceMs: 0))
        rig.drain()
        _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)

        kb.cancelDictation(proxy: fieldA, clearProxyMarkedText: true)
        let r2 = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "w2-d2")
        check(fieldA.marked == "" && r2 == .startedNoJump(dictationId: "w2-d2"),
              "W2-warm: cancel clears field and immediate start takes no-jump")
        _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        check(rig.store.readCommand()?.kind == .start && rig.store.readCommand()?.dictationId == "w2-d2" && kb.displayPhase == .listening,
              "W2-warm: waiting start ignores old d1 state")

        rig.core.pollCommand()
        rig.drain()
        _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        rig.recognizer.nextFinishResult = "取消后立刻重说"
        rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "取消后立刻重说", open: "", level: 0.4, heard: true, silenceMs: 2000))
        rig.drain()
        _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        check(fieldA.committed == "取消后立刻重说" && fieldA.marked == "", "W2-warm: commits only the new dictation")
    }

    // W4: Start -> finish within 1 s, App warm (with notification, after 0.8s tick, and before 0.8s tick when notification lost)
    do {
        let rig = RigBox.make("w4-start-finish-within-1s-warm")
        defer { rig.cleanup() }
        rig.deliverNotifications = true

        let fieldA = FakeField()
        let kb = rig.makeKeyboard(instanceId: "kb-w4", lease: KeyTaoVoiceLeaseCoordinator())
        kb.activate()

        // Warm up App
        let r0 = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "w4-warm")
        if case .openedApp(_, let u) = r0 { rig.core.handleDictateURL(u); rig.drain() }
        rig.appForeground = false; rig.core.handleDidEnterBackground(); rig.drain()
        _ = kb.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        rig.recognizer.nextFinishResult = "热"
        rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "热", open: "", level: 0.4, heard: true, silenceMs: 2000))
        rig.drain()
        _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        rig.clock.advance(by: 0.8); rig.appTick()
        fieldA.committed = ""

        // W4a: Notification delivered, start -> finish in 0.4 s
        let r1 = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "w4-fast-notif")
        check(r1 == .startedNoJump(dictationId: "w4-fast-notif"), "W4a: starts no-jump warm")
        rig.drain()
        _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        rig.clock.advance(by: 0.4)
        rig.recognizer.nextFinishResult = "快说一秒内"
        kb.finishDictation()
        rig.drain()
        _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        check(fieldA.committed == "快说一秒内" && kb.displayPhase == .idle && rig.audio.isRunning,
              "W4a: start->finish in 0.4s with notification commits cleanly and stays warm")

        // W4b: Notification lost, App 0.8s tick sees start, finish at 0.9s
        rig.deliverNotifications = false
        rig.clock.advance(by: 0.8); rig.appTick()
        fieldA.committed = ""
        let r2 = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "w4-fast-tick")
        check(r2 == .startedNoJump(dictationId: "w4-fast-tick"), "W4b: starts no-jump warm")
        rig.clock.advance(by: 0.8); rig.appTick()
        rig.clock.advance(by: 0.1)
        rig.recognizer.nextFinishResult = "丢通知零点九秒"
        kb.finishDictation()
        rig.core.pollCommand(); rig.drain()
        _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        check(fieldA.committed == "丢通知零点九秒" && kb.displayPhase == .idle && rig.audio.isRunning,
              "W4b: start->finish at 0.9s without notification (after 0.8s tick) commits cleanly")

        // W4c: Notification lost AND finish at 0.5s BEFORE 0.8s App tick (finish overwrites unread start in single-slot command file)
        rig.clock.advance(by: 0.8); rig.appTick()
        fieldA.committed = ""
        let r3 = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "w4-before-tick")
        check(r3 == .startedNoJump(dictationId: "w4-before-tick"), "W4c: starts no-jump warm")
        rig.clock.advance(by: 0.5)
        kb.finishDictation()
        check(kb.displayPhase == .converting, "W4c: keyboard enters converting")
        rig.clock.advance(by: 0.3); rig.appTick()
        _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        check(fieldA.committed == "" && kb.displayPhase == .idle && !kb.isActive && rig.audio.isRunning,
              "W4c: finish before App read start exits converting cleanly to idle without hanging, warm stays alive")
    }
}

// =========================================================================
// AMENDMENT 4: Lock & Leave Scenarios (both real sides) + Fault Injections F8–F13
// =========================================================================

private func startWarmDictationWithMarkedText(
    rig: RigBox,
    kb: KeyTaoVoiceSessionManager,
    field: FakeField,
    dictationId: String,
    fixed: String,
    open: String = ""
) {
    let start = kb.startDictation(model: rig.model, currentDocument: field.documentId, dictationId: dictationId)
    if case .openedApp(_, let u) = start {
        rig.appForeground = true
        rig.core.handleDictateURL(u)
        rig.drain()
        rig.appForeground = false
        rig.core.handleDidEnterBackground()
        rig.drain()
        _ = kb.syncOnAppear(proxy: field, currentDocument: field.documentId, fieldAllowsVoice: true)
    } else {
        rig.core.pollCommand()
        rig.drain()
        _ = kb.syncFromStore(proxy: field, currentDocument: field.documentId, fieldAllowsVoice: true)
    }
    if !fixed.isEmpty || !open.isEmpty {
        rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: fixed, open: open, level: 0.45, heard: true, silenceMs: 120))
        rig.drain()
        _ = kb.syncFromStore(proxy: field, currentDocument: field.documentId, fieldAllowsVoice: true)
    }
}

private func testAmendment4LockAndLeaveScenarios() {
    // A4-1: Lock while recording WITH underlined text — App-only lock notification (keyboard got no leave event)
    do {
        let rig = RigBox.make("a4-1-lock-app-only-with-marked")
        defer { rig.cleanup() }
        rig.deliverNotifications = true

        let fieldA = FakeField()
        let kb = rig.makeKeyboard(instanceId: "kb-a4-1", lease: KeyTaoVoiceLeaseCoordinator())
        kb.activate()
        rig.recognizer.nextFinishResult = "锁屏前的完整话"
        startWarmDictationWithMarkedText(rig: rig, kb: kb, field: fieldA, dictationId: "a4-d1", fixed: "锁屏前的", open: "话")
        check(fieldA.marked == "锁屏前的话" && fieldA.committed == "", "A4-1 setup: marked text visible")

        rig.core.handleScreenLocked()
        rig.drain()
        check(!rig.audio.isRunning && rig.bgTasks.activeCount == 0 && rig.bgTasks.beginCount >= 1,
              "A4-1: App stopped mic, ran bg task, and ended it")
        let st = rig.store.readState()
        check(st?.phase == .finished && st?.fixed == "锁屏前的完整话" && st?.sessionAlive == false && st?.audioReady == false,
              "A4-1: App published finished with words and ended warm")

        // Back in same field
        let appear = kb.syncOnAppearWithDiagnostics(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        check(fieldA.committed == "锁屏前的完整话" && fieldA.marked == "" && appear.fieldStatus == .same,
              "A4-1: words arrive once in same field without doubling")
    }

    // A4-2: Lock/leave WITH underlined text — keyboard-only leave through EACH event (viewWillDisappear, WillResignActive, DidEnterBackground)
    for event in [KeyTaoVoiceLeaveEvent.viewWillDisappear, .hostWillResignActive, .hostDidEnterBackground] {
        let rig = RigBox.make("a4-2-kb-only-\(event.rawValue)")
        defer { rig.cleanup() }
        rig.deliverNotifications = true

        let fieldA = FakeField()
        let kb = rig.makeKeyboard(instanceId: "kb-a4-2", lease: KeyTaoVoiceLeaseCoordinator())
        kb.activate()
        startWarmDictationWithMarkedText(rig: rig, kb: kb, field: fieldA, dictationId: "a4-d2-\(event.rawValue)", fixed: "已经看到", open: "的字")

        let eventsBefore = fieldA.events.count
        let leave = kb.handleLeave(event: event, proxy: fieldA, currentDocument: fieldA.documentId)
        rig.drain()

        let leaveEvents = Array(fieldA.events.dropFirst(eventsBefore))
        check(leave.hadMarkedText && leave.committed && leave.phaseBefore == .listening,
              "A4-2[\(event.rawValue)]: leave committed marked text")
        check(leaveEvents == ["unmark"],
              "A4-2[\(event.rawValue)]: left text standing via unmarkText only (got \(leaveEvents))")
        check(fieldA.committed == "已经看到的字" && fieldA.marked == "",
              "A4-2[\(event.rawValue)]: text stays as normal text")
        check(rig.store.isCommitted(dictationId: "a4-d2-\(event.rawValue)"),
              "A4-2[\(event.rawValue)]: committed recorded on disk")
        check(!rig.core.statusSnapshot().recording && rig.audio.isRunning,
              "A4-2[\(event.rawValue)]: App processed cancel and stayed warm (no phone lock)")

        // Second dictation afterwards starts no-jump cleanly!
        let r2 = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "a4-d2-next-\(event.rawValue)")
        check(r2 == .startedNoJump(dictationId: "a4-d2-next-\(event.rawValue)"),
              "A4-2[\(event.rawValue)]: second dictation after non-lock leave starts no-jump")
        rig.drain()
        _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        rig.recognizer.nextFinishResult = "第二句"
        rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "第二句", open: "", level: 0.4, heard: true, silenceMs: 2000))
        rig.drain()
        _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        check(fieldA.committed == "已经看到的字第二句",
              "A4-2[\(event.rawValue)]: second dictation appends cleanly (got '\(fieldA.committed)')")
    }

    // A4-3: Lock in BOTH App and keyboard — keyboard first, then App
    do {
        let rig = RigBox.make("a4-3-both-kb-then-app")
        defer { rig.cleanup() }
        rig.deliverNotifications = true

        let fieldA = FakeField()
        let kb = rig.makeKeyboard(instanceId: "kb-a4-3", lease: KeyTaoVoiceLeaseCoordinator())
        kb.activate()
        rig.recognizer.nextFinishResult = "两边都收到锁屏"
        startWarmDictationWithMarkedText(rig: rig, kb: kb, field: fieldA, dictationId: "a4-d3", fixed: "两边都收到", open: "")

        let leave = kb.handleLeave(event: .hostWillResignActive, proxy: fieldA, currentDocument: fieldA.documentId)
        kb.deactivate()
        rig.core.handleScreenLocked()
        rig.drain()
        check(leave.committed && !rig.audio.isRunning && !rig.core.statusSnapshot().recording,
              "A4-3: keyboard committed on leave and App stopped mic after lock")
        check(fieldA.committed == "两边都收到" && fieldA.marked == "", "A4-3: text standing once")

        // Return to same field
        _ = kb.syncOnAppearWithDiagnostics(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        check(fieldA.committed == "两边都收到" && fieldA.marked == "", "A4-3: no doubling on return")

        // Second dictation after lock must jump because warm ended
        let r2 = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "a4-d3-next")
        if case .openedApp(_, let u) = r2 {
            rig.appForeground = true; rig.core.handleDictateURL(u); rig.drain()
            rig.appForeground = false; rig.core.handleDidEnterBackground(); rig.drain()
            _ = kb.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
            rig.recognizer.nextFinishResult = "解锁后第二句"
            rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "解锁后第二句", open: "", level: 0.4, heard: true, silenceMs: 2000))
            rig.drain()
            _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
            check(fieldA.committed == "两边都收到解锁后第二句", "A4-3: second dictation after lock succeeds via jump")
        } else {
            check(false, "A4-3: second dictation after lock must open App (no warm audio)")
        }
    }

    // A4-4: Lock in BOTH App and keyboard — App first (finishes), then keyboard leaves before seeing finished
    do {
        let rig = RigBox.make("a4-4-both-app-then-kb")
        defer { rig.cleanup() }
        rig.deliverNotifications = false

        let fieldA = FakeField()
        let kb = rig.makeKeyboard(instanceId: "kb-a4-4", lease: KeyTaoVoiceLeaseCoordinator())
        kb.activate()
        rig.recognizer.nextFinishResult = "先锁App后离键盘"
        startWarmDictationWithMarkedText(rig: rig, kb: kb, field: fieldA, dictationId: "a4-d4", fixed: "先锁App", open: "")

        // App locks and publishes finished BEFORE keyboard syncs
        rig.core.handleScreenLocked()
        rig.drain()
        check(rig.store.readState()?.phase == .finished && !rig.audio.isRunning, "A4-4 setup: App finished on lock")

        // Keyboard leaves while still holding marked text
        let leave = kb.handleLeave(event: .viewWillDisappear, proxy: fieldA, currentDocument: fieldA.documentId)
        kb.deactivate()
        rig.core.pollCommand()
        rig.drain()
        check(leave.committed && fieldA.committed == "先锁App" && fieldA.marked == "",
              "A4-4: keyboard left marked text standing via unmarkText")

        // On return (same process and new process): late finished state is ignored -> no doubling!
        _ = kb.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        let kbNew = rig.makeKeyboard(instanceId: "kb-a4-4-new", lease: KeyTaoVoiceLeaseCoordinator())
        _ = kbNew.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        check(fieldA.committed == "先锁App" && fieldA.marked == "",
              "A4-4: late finished ignored in both same and new process (got '\(fieldA.visibleText)')")
    }

    // A4-5: Lock WITHOUT underlined text yet -> back in same field (same process & new process) vs another field
    do {
        // 5a: same field, same process
        let rig = RigBox.make("a4-5a-no-marked-same-field")
        defer { rig.cleanup() }
        rig.deliverNotifications = false

        let fieldA = FakeField()
        let kb = rig.makeKeyboard(instanceId: "kb-a4-5a", lease: KeyTaoVoiceLeaseCoordinator())
        kb.activate()
        rig.recognizer.nextFinishResult = "还没下划线就锁屏"
        startWarmDictationWithMarkedText(rig: rig, kb: kb, field: fieldA, dictationId: "a4-d5a", fixed: "")

        // Keyboard leaves with NO underlined text -> must NOT cancel, must NOT claim
        let leave = kb.handleLeave(event: .viewWillDisappear, proxy: fieldA, currentDocument: fieldA.documentId)
        kb.deactivate()
        check(!leave.hadMarkedText && !leave.committed && !rig.store.isCommitted(dictationId: "a4-d5a"),
              "A4-5a: leave without marked text does not cancel or claim")

        // App locks and finishes with the sound so far
        rig.core.handleScreenLocked()
        rig.drain()
        check(rig.store.readState()?.phase == .finished && rig.store.readState()?.fixed == "还没下划线就锁屏" && !rig.audio.isRunning,
              "A4-5a: App finished on lock and stopped mic")

        // Return to same field -> words arrive once!
        let ret = kb.syncOnAppearWithDiagnostics(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        check(fieldA.committed == "还没下划线就锁屏" && ret.fieldStatus == .same,
              "A4-5a: late final text arrives once in same field")
    }

    do {
        // 5b: no underlined text -> new keyboard process on same field vs another field
        let rig = RigBox.make("a4-5b-no-marked-new-proc-and-other")
        defer { rig.cleanup() }
        rig.deliverNotifications = false

        let fieldA = FakeField()
        let fieldB = FakeField()
        let kb1 = rig.makeKeyboard(instanceId: "kb-a4-5b-1", lease: KeyTaoVoiceLeaseCoordinator())
        kb1.activate()
        rig.recognizer.nextFinishResult = "新进程回原框"
        startWarmDictationWithMarkedText(rig: rig, kb: kb1, field: fieldA, dictationId: "a4-d5b", fixed: "")
        _ = kb1.handleLeave(event: .hostDidEnterBackground, proxy: fieldA, currentDocument: fieldA.documentId)
        kb1.deactivate()

        rig.core.handleScreenLocked()
        rig.drain()

        // New process opens in field B first -> must write NOTHING to field B!
        let kbOther = rig.makeKeyboard(instanceId: "kb-a4-5b-other", lease: KeyTaoVoiceLeaseCoordinator())
        let retOther = kbOther.syncOnAppearWithDiagnostics(proxy: fieldB, currentDocument: fieldB.documentId, fieldAllowsVoice: true)
        check(fieldB.visibleText == "" && retOther.fieldStatus == .other,
              "A4-5b: another field gets nothing and logs other")

        // Separate run: new process returns directly to same field A -> words arrive once!
        let rig2 = RigBox.make("a4-5c-no-marked-new-proc-same")
        defer { rig2.cleanup() }
        let fieldA2 = FakeField()
        let kbOld = rig2.makeKeyboard(instanceId: "kb-old", lease: KeyTaoVoiceLeaseCoordinator())
        kbOld.activate()
        rig2.recognizer.nextFinishResult = "重启键盘后到达"
        startWarmDictationWithMarkedText(rig: rig2, kb: kbOld, field: fieldA2, dictationId: "a4-d5c", fixed: "")
        _ = kbOld.handleLeave(event: .viewWillDisappear, proxy: fieldA2, currentDocument: fieldA2.documentId)
        kbOld.deactivate()
        rig2.core.handleScreenLocked()
        rig2.drain()

        let kbNew = rig2.makeKeyboard(instanceId: "kb-new", lease: KeyTaoVoiceLeaseCoordinator())
        let retSame = kbNew.syncOnAppearWithDiagnostics(proxy: fieldA2, currentDocument: fieldA2.documentId, fieldAllowsVoice: true)
        check(fieldA2.committed == "重启键盘后到达" && retSame.fieldStatus == .same,
              "A4-5c: new keyboard process on same field receives finished words once")
    }

    // A4-6: Jump to the App — all three leave events fire, MUST NOT end the dictation!
    do {
        let rig = RigBox.make("a4-6-jump-leaves-do-not-cancel")
        defer { rig.cleanup() }
        rig.deliverNotifications = true

        let fieldA = FakeField()
        let kb = rig.makeKeyboard(instanceId: "kb-a4-6", lease: KeyTaoVoiceLeaseCoordinator())
        kb.activate()
        let start = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "a4-d6-jump")
        guard case .openedApp(_, let url) = start else {
            check(false, "A4-6: expected jump openApp")
            return
        }

        // All three leave events fire as host goes background to open KeyTao App
        let l1 = kb.handleLeave(event: .hostWillResignActive, proxy: fieldA, currentDocument: fieldA.documentId)
        let l2 = kb.handleLeave(event: .hostDidEnterBackground, proxy: fieldA, currentDocument: fieldA.documentId)
        let l3 = kb.handleLeave(event: .viewWillDisappear, proxy: fieldA, currentDocument: fieldA.documentId)
        kb.deactivate()
        check(!l1.committed && !l2.committed && !l3.committed, "A4-6: none of the leave events cancel jump")

        rig.appForeground = true
        rig.core.handleDictateURL(url)
        rig.drain()
        check(rig.core.statusSnapshot().recording && rig.audio.isRunning, "A4-6: App is actively recording after jump")

        rig.appForeground = false
        rig.core.handleDidEnterBackground()
        rig.drain()

        // User returns to Field A -> dictation works end-to-end
        _ = kb.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        rig.recognizer.nextFinishResult = "跳转回来正常说话"
        rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "跳转回来", open: "正常说话", level: 0.5, heard: true, silenceMs: 2000))
        rig.drain()
        _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        check(fieldA.committed == "跳转回来正常说话" && fieldA.marked == "", "A4-6: jump dictation completes cleanly")
    }

    // A4-7: Dictation finishes while warm idle, then phone locks BEFORE keyboard returns -> unclaimed text preserved!
    do {
        let rig = RigBox.make("a4-7-finished-just-before-lock")
        defer { rig.cleanup() }
        rig.deliverNotifications = false

        let fieldA = FakeField()
        let kb = rig.makeKeyboard(instanceId: "kb-a4-7", lease: KeyTaoVoiceLeaseCoordinator())
        kb.activate()
        rig.recognizer.nextFinishResult = "刚说完就锁屏"
        startWarmDictationWithMarkedText(rig: rig, kb: kb, field: fieldA, dictationId: "a4-d7", fixed: "")
        _ = kb.handleLeave(event: .viewWillDisappear, proxy: fieldA, currentDocument: fieldA.documentId)
        kb.deactivate()

        // App finishes via 2s pause while keyboard is away (now warm idle with unclaimed terminalText)
        rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "刚说完就锁屏", open: "", level: 0.3, heard: true, silenceMs: 2000))
        rig.drain()
        check(rig.audio.isRunning && rig.store.readState()?.phase == .finished, "A4-7 setup: finished and warm")

        // Phone locks before keyboard returns -> stops mic, preserves unclaimed finished text!
        rig.core.handleScreenLocked()
        rig.drain()
        let stAfterLock = rig.store.readState()
        check(!rig.audio.isRunning && stAfterLock?.sessionAlive == false && stAfterLock?.phase == .finished && stAfterLock?.fixed == "刚说完就锁屏",
              "A4-7: lock while warm idle stops mic without wiping unclaimed finished words")

        _ = kb.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
        check(fieldA.committed == "刚说完就锁屏", "A4-7: unclaimed finished words arrive once on return")
    }
}

// =========================================================================
// FAULT INJECTIONS F8–F13 (Amendment 4)
// =========================================================================

private func testFaultF8TripleSequentialLeaveOnlyFirstActs() {
    let rig = RigBox.make("fault-f8-triple-leave")
    defer { rig.cleanup() }
    rig.deliverNotifications = true

    let fieldA = FakeField()
    let kb = rig.makeKeyboard(instanceId: "kb-f8", lease: KeyTaoVoiceLeaseCoordinator())
    kb.activate()
    startWarmDictationWithMarkedText(rig: rig, kb: kb, field: fieldA, dictationId: "d-f8", fixed: "三重离开事件", open: "")

    let eventsBefore = fieldA.events.count
    let r1 = kb.handleLeave(event: .hostWillResignActive, proxy: fieldA, currentDocument: fieldA.documentId)
    let cmdSeqAfter1 = rig.store.readCommand()?.seq ?? 0
    let r2 = kb.handleLeave(event: .hostDidEnterBackground, proxy: fieldA, currentDocument: fieldA.documentId)
    let r3 = kb.handleLeave(event: .viewWillDisappear, proxy: fieldA, currentDocument: fieldA.documentId)
    let cmdSeqAfter3 = rig.store.readCommand()?.seq ?? 0
    rig.drain()

    let leaveProxyCalls = Array(fieldA.events.dropFirst(eventsBefore))
    check(r1.hadMarkedText && r1.committed && !r2.hadMarkedText && !r2.committed && !r3.hadMarkedText && !r3.committed,
          "F8: only first leave event acts across WillResignActive -> DidEnterBackground -> viewWillDisappear")
    check(leaveProxyCalls == ["unmark"] && cmdSeqAfter1 == cmdSeqAfter3,
          "F8: unmarkText and cancel command emitted strictly once")
    check(fieldA.committed == "三重离开事件" && fieldA.marked == "", "F8: text kept once")
}

private func testFaultF9ProcessKilledWhileLockedWithLateFinalNoDoubling() {
    let rig = RigBox.make("fault-f9-killed-process-late-final")
    defer { rig.cleanup() }
    rig.deliverNotifications = false

    let fieldA = FakeField()
    let kb1 = rig.makeKeyboard(instanceId: "kb-f9-old", lease: KeyTaoVoiceLeaseCoordinator())
    kb1.activate()
    rig.recognizer.nextFinishResult = "旧进程已保留的文本加尾巴"
    startWarmDictationWithMarkedText(rig: rig, kb: kb1, field: fieldA, dictationId: "d-f9", fixed: "旧进程已保留的文本", open: "")

    // Old keyboard commits via unmarkText on leave (host keeps text as normal text)
    let leave = kb1.handleLeave(event: .hostWillResignActive, proxy: fieldA, currentDocument: fieldA.documentId)
    check(leave.committed && fieldA.committed == "旧进程已保留的文本" && fieldA.marked == "",
          "F9 setup: host holds normal text after leave")

    // Fault: App misses cancel and receives handleScreenLocked first, publishing late finished state
    rig.core.handleScreenLocked()
    rig.drain()
    check(rig.store.readState()?.phase == .finished && rig.store.readState()?.fixed == "旧进程已保留的文本加尾巴",
          "F9 setup: App published late final text while locked")

    // Old keyboard process is terminated while locked; fresh process kb2 starts on unlock in same field
    let kb2 = rig.makeKeyboard(instanceId: "kb-f9-new", lease: KeyTaoVoiceLeaseCoordinator())
    let ret = kb2.syncOnAppearWithDiagnostics(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    check(fieldA.committed == "旧进程已保留的文本" && fieldA.marked == "",
          "F9: new keyboard process does NOT double text already kept by host (got '\(fieldA.visibleText)')")
    check(ret.summary?.ignoredReason == "already_committed" && ret.fieldStatus == .same,
          "F9: disk claims.json caught duplicate commit and reported same field")

    // App tick scrubs state.json cleanly
    rig.clock.advance(by: 0.8)
    rig.appTick()
    check((rig.store.readState()?.fixed ?? "").isEmpty, "F9: state.json scrubbed after committed check")
}

private func testFaultF10LeaveAfterDocumentSwitchedDoesNotTouchOtherField() {
    let rig = RigBox.make("fault-f10-wrong-field-leave")
    defer { rig.cleanup() }
    rig.deliverNotifications = true

    let fieldA = FakeField()
    let fieldB = FakeField()
    let kb = rig.makeKeyboard(instanceId: "kb-f10", lease: KeyTaoVoiceLeaseCoordinator())
    kb.activate()
    startWarmDictationWithMarkedText(rig: rig, kb: kb, field: fieldA, dictationId: "d-f10", fixed: "属于甲框", open: "")

    // Fault: host already swapped documentIdentifier to fieldB when leave fires
    let leave = kb.handleLeave(event: .viewWillDisappear, proxy: fieldB, currentDocument: fieldB.documentId)
    check(!leave.hadMarkedText && !leave.committed && fieldB.events.isEmpty && fieldB.visibleText == "",
          "F10: wrong-field leave refuses to touch fieldB proxy")
}

private func testFaultF11BgTaskExpiryDuringLockFinalRecognition() {
    let rig = RigBox.make("fault-f11-bg-expiry-on-lock")
    defer { rig.cleanup() }
    rig.deliverNotifications = false

    let finishEntered = DispatchSemaphore(value: 0)
    let allowFinish = DispatchSemaphore(value: 0)
    rig.recognizer.nextFinishResult = "超时后才返回的文本"

    let fieldA = FakeField()
    let kb = rig.makeKeyboard(instanceId: "kb-f11", lease: KeyTaoVoiceLeaseCoordinator())
    kb.activate()
    startWarmDictationWithMarkedText(rig: rig, kb: kb, field: fieldA, dictationId: "d-f11", fixed: "锁屏转换", open: "中超时")
    // Simulate App-only lock where keyboard didn't get leave event
    kb.deactivate()

    rig.recognizer.onFinishGate = {
        finishEntered.signal()
        allowFinish.wait()
    }
    rig.core.handleScreenLocked()
    finishEntered.wait()
    rig.core.queue.sync {}
    check(!rig.audio.isRunning && rig.bgTasks.activeCount == 1,
          "F11 setup: mic stopped and bg task held during lock-triggered recognition")

    // Fault: iOS expires background task before finishSession returns
    rig.bgTasks.triggerExpiration()
    let stExp = rig.store.readState()
    check(stExp?.phase == .interrupted && stExp?.fixed == "锁屏转换中超时" && stExp?.sessionAlive == false,
          "F11: bg expiry publishes words so far as interrupted")
    check(rig.bgTasks.activeCount == 0 && rig.diagnostics.last?.reason == "bg_task_expired",
          "F11: bg task ended and diagnostic emitted with bg_task_expired")

    allowFinish.signal()
    rig.drain()
    _ = kb.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    check(fieldA.committed == "锁屏转换中超时" && fieldA.marked == "",
          "F11: words so far committed once and late finishSession result ignored")
}

private func testFaultF12LockDuringLoadingAndRecordingPreservesBufferedAudio() {
    let rig = RigBox.make("fault-f12-lock-loading-preserves-buffer")
    defer { rig.cleanup() }
    rig.deliverNotifications = false

    let openEntered = DispatchSemaphore(value: 0)
    let allowOpen = DispatchSemaphore(value: 0)
    rig.recognizer.onOpenGate = { openEntered.signal(); allowOpen.wait() }
    rig.recognizer.nextFinishResult = "加载期锁屏保留录音"

    let fieldA = FakeField()
    let kb = rig.makeKeyboard(instanceId: "kb-f12", lease: KeyTaoVoiceLeaseCoordinator())
    kb.activate()
    let start = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "d-f12")
    if case .openedApp(_, let u) = start { rig.core.handleDictateURL(u) }
    openEntered.wait()
    rig.core.queue.sync {}
    rig.appForeground = false
    rig.core.handleDidEnterBackground()
    rig.core.queue.sync {}
    _ = kb.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)

    // User speaks while model is still loading (no underlined text yet)
    rig.audio.feed(samples: Array(repeating: Int16(55), count: 160))
    _ = kb.handleLeave(event: .viewWillDisappear, proxy: fieldA, currentDocument: fieldA.documentId)
    kb.deactivate()

    // Fault: phone locks while still in .loadingAndRecording
    rig.core.handleScreenLocked()
    rig.core.queue.sync {}
    check(!rig.audio.isRunning && rig.bgTasks.activeCount == 1,
          "F12: mic stopped immediately and bg task started during load+convert")

    // Model finishes loading -> must transcribe buffered 160 samples and publish finished!
    rig.recognizer.onOpenGate = nil
    allowOpen.signal()
    rig.drain()
    let kept = rig.recognizer.pushedSamples.filter { $0 == 55 }.count
    let st = rig.store.readState()
    check(kept == 160 && st?.phase == .finished && st?.fixed == "加载期锁屏保留录音" && st?.reason == "screen_locked" && rig.bgTasks.activeCount == 0,
          "F12: buffered audio preserved and transcribed after lock during model load (kept=\(kept))")

    _ = kb.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    check(fieldA.committed == "加载期锁屏保留录音", "F12: words arrive once on return to same field")
}

private func testFaultF13DiagnosticsPrivacyAndLogToggle() {
    let rig = RigBox.make("fault-f13-diagnostics-privacy")
    defer { rig.cleanup() }
    rig.deliverNotifications = true
    rig.audioRoute = "in:HeadsetMic,out:Headphones"

    let fieldA = FakeField()
    let kb = rig.makeKeyboard(instanceId: "kb-f13", lease: KeyTaoVoiceLeaseCoordinator())
    kb.activate()
    rig.recognizer.nextFinishResult = "机密口令12345"
    startWarmDictationWithMarkedText(rig: rig, kb: kb, field: fieldA, dictationId: "secret-dict-id-999", fixed: "")

    rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "机密", open: "口令", level: 0.15, heard: true, silenceMs: 100))
    rig.drain()
    rig.clock.advance(by: 0.4)
    rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "机密口令", open: "12345", level: 0.75, heard: true, silenceMs: 650))
    rig.drain()
    rig.clock.advance(by: 0.4)
    rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "机密口令", open: "12345", level: 0.45, heard: true, silenceMs: 1100))
    rig.drain()

    rig.core.handleScreenLocked()
    rig.drain()

    let logText = (try? String(contentsOf: rig.logWriter.logFileURL, encoding: .utf8)) ?? ""
    check(!logText.isEmpty, "F13: keytao-ios-voice.log written")
    check(!logText.contains("机密口令12345") && !logText.contains("机密") && !logText.contains("secret-dict-id-999") && !logText.contains(rig.model.path),
          "F13: diagnostics log leaks NO words, dictation IDs, or model paths")
    if let line = logText.split(separator: "\n").last,
       let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] {
        check(obj["reason"] as? String == "screen_locked"
              && obj["heard"] as? Bool == true
              && (obj["last_silence_ms"] as? Int) == 1100
              && obj["route"] as? String == "in:HeadsetMic,out:Headphones"
              && (obj["level_3s_count"] as? Int) == 3,
              "F13: JSONL diagnostic line carries reason, heard, last_silence_ms, level stats, and generic route")
    } else {
        check(false, "F13: diagnostics log must be valid JSONL")
    }
}

private func testTinyAsrLanguageChangeWarmStartAndEngineSwitch() {
    let rig = RigBox.make("tinyasr-warm-language-change")
    defer { rig.cleanup() }
    rig.deliverNotifications = true

    let tinyDir = rig.modelsRoot.appendingPathComponent("tinyasr", isDirectory: true)
    let v1Dir = tinyDir.appendingPathComponent("aaaa1111bbbb2222", isDirectory: true)
    let v2Dir = tinyDir.appendingPathComponent("cccc3333dddd4444", isDirectory: true)
    try! FileManager.default.createDirectory(at: v1Dir, withIntermediateDirectories: true)
    try! FileManager.default.createDirectory(at: v2Dir, withIntermediateDirectories: true)
    let v1File = v1Dir.appendingPathComponent("tinyasr.json")
    let v2File = v2Dir.appendingPathComponent("tinyasr.json")
    try! Data("{\"format\":\"tinyasr-config-1\",\"languages\":[],\"lid\":\"\",\"vad\":\"\"}".utf8).write(to: v1File)
    try! Data("{\"format\":\"tinyasr-config-1\",\"languages\":[],\"lid\":\"l\",\"vad\":\"v\"}".utf8).write(to: v2File)
    let manifestURL = tinyDir.appendingPathComponent("installed.json")
    try! Data("{\"version\":\"aaaa1111bbbb2222\",\"dir\":\"aaaa1111bbbb2222\",\"fileName\":\"tinyasr.json\"}".utf8)
        .write(to: manifestURL)

    let tinyV1 = KeyTaoVoiceInstalledModel(path: v1File.path, version: "aaaa1111bbbb2222")
    let tinyV2 = KeyTaoVoiceInstalledModel(path: v2File.path, version: "cccc3333dddd4444")

    let fieldA = FakeField()
    let kb = rig.makeKeyboard(instanceId: "kb-tiny", lease: KeyTaoVoiceLeaseCoordinator())
    kb.activate()

    // 1. Cold start on TinyASR v1 via App jump.
    let s1 = kb.startDictation(model: tinyV1, currentDocument: fieldA.documentId, dictationId: "tiny-d1")
    if case .openedApp(_, let url) = s1 {
        rig.appForeground = true
        rig.core.handleDictateURL(url)
        rig.drain()
        rig.appForeground = false
        rig.core.handleDidEnterBackground()
        rig.drain()
    } else {
        check(false, "TinyASR first dictation should open App")
    }
    _ = kb.syncOnAppear(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    rig.recognizer.nextFinishResult = "中文一"
    rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "中文一", open: "", level: 0.4, heard: true, silenceMs: 2000))
    rig.drain()
    _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    check(fieldA.committed == "中文一" && rig.recognizer.openCount == 1 && rig.audio.isRunning,
          "TinyASR d1 committed and kept warm (opens=\(rig.recognizer.openCount))")

    // 2. Warm no-jump dictation on same TinyASR v1 -> 0 extra opens.
    rig.clock.advance(by: 0.8); rig.appTick()
    fieldA.committed = ""
    let s2 = kb.startDictation(model: tinyV1, currentDocument: fieldA.documentId, dictationId: "tiny-d2")
    check(s2 == .startedNoJump(dictationId: "tiny-d2"), "TinyASR d2 uses warm no-jump")
    rig.drain()
    _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    rig.recognizer.nextFinishResult = "中文二"
    rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "中文二", open: "", level: 0.4, heard: true, silenceMs: 2000))
    rig.drain()
    _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    check(fieldA.committed == "中文二" && rig.recognizer.openCount == 1,
          "TinyASR d2 reused warm handle without reopening (opens=\(rig.recognizer.openCount))")

    // 3. User changes TinyASR languages: installed.json updates to v2 and v1 dir is pruned.
    try! Data("{\"version\":\"cccc3333dddd4444\",\"dir\":\"cccc3333dddd4444\",\"fileName\":\"tinyasr.json\"}".utf8)
        .write(to: manifestURL)
    try! FileManager.default.removeItem(at: v1Dir)
    rig.clock.advance(by: 0.8); rig.appTick()
    check(rig.audio.isRunning && rig.store.readState()?.audioReady == true,
          "warm audio survives TinyASR language change")

    // 4. First dictation after language change starts warm no-jump and opens v2 ONCE (never twice).
    fieldA.committed = ""
    let s3 = kb.startDictation(model: tinyV2, currentDocument: fieldA.documentId, dictationId: "tiny-d3")
    check(s3 == .startedNoJump(dictationId: "tiny-d3"),
          "first dictation after language change still starts warm no-jump")
    rig.drain()
    _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    rig.recognizer.nextFinishResult = "English three"
    rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "English three", open: "", level: 0.4, heard: true, silenceMs: 2000))
    rig.drain()
    _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    check(fieldA.committed == "English three" && rig.recognizer.openCount == 2 && rig.recognizer.startCount == 3,
          "language change opened v2 once and started engine once (opens=\(rig.recognizer.openCount), starts=\(rig.recognizer.startCount))")

    // 5. Switch engine on warm service from TinyASR v2 to SenseVoice -> warm no-jump, opens SenseVoice ONCE.
    rig.clock.advance(by: 0.8); rig.appTick()
    fieldA.committed = ""
    let s4 = kb.startDictation(model: rig.model, currentDocument: fieldA.documentId, dictationId: "sv-d4")
    check(s4 == .startedNoJump(dictationId: "sv-d4"), "engine switch to SenseVoice stays warm no-jump")
    rig.drain()
    _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    rig.recognizer.nextFinishResult = "切回 SenseVoice"
    rig.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "切回 SenseVoice", open: "", level: 0.4, heard: true, silenceMs: 2000))
    rig.drain()
    _ = kb.syncFromStore(proxy: fieldA, currentDocument: fieldA.documentId, fieldAllowsVoice: true)
    check(fieldA.committed == "切回 SenseVoice" && rig.recognizer.openCount == 3 && rig.recognizer.startCount == 4,
          "engine switch closed TinyASR and opened SenseVoice once (opens=\(rig.recognizer.openCount), starts=\(rig.recognizer.startCount))")
    check(!FileManager.default.fileExists(atPath: tinyDir.appendingPathComponent("last-language").path),
          "keyboard never wrote tinyasr/last-language")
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
        testStartWithoutRunningAudioAndWaitingStartGuard()
        testNullDocumentBindingInNewProcess()
        testStaleBackgroundTaskExpiryDoesNotEndNewTask()
        testFaultF1RebindWithinHalfSecondPersistsBinding()
        testFaultF2Fallback1500msRemovesOldBinding()
        testFaultF3NewDictationEndsOldConvertingBgTask()
        testFaultF4RunSyncOnQueueFromCoreQueue()
        testFaultF7LockWhileConvertingDuringModelLoadKeepsBufferedSound()
        testWalkthroughScenariosBothRealSides()
        testAmendment4LockAndLeaveScenarios()
        testFaultF8TripleSequentialLeaveOnlyFirstActs()
        testFaultF9ProcessKilledWhileLockedWithLateFinalNoDoubling()
        testFaultF10LeaveAfterDocumentSwitchedDoesNotTouchOtherField()
        testFaultF11BgTaskExpiryDuringLockFinalRecognition()
        testFaultF12LockDuringLoadingAndRecordingPreservesBufferedAudio()
        testFaultF13DiagnosticsPrivacyAndLogToggle()
        testTinyAsrLanguageChangeWarmStartAndEngineSwitch()

        if failCount == 0 {
            print("ALL VOICE CROSS TESTS PASSED (\(passCount) assertions)")
            exit(0)
        } else {
            fputs("VOICE CROSS TESTS FAILED (\(failCount) failed, \(passCount) passed)\n", stderr)
            exit(1)
        }
    }
}
