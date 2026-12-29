import Foundation
import Darwin

private var failures = 0
private var passed = 0

private func check(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
    if condition() {
        passed += 1
    } else {
        failures += 1
        fputs("FAIL [line \(line)]: \(message)\n", stderr)
    }
}

private final class FakeClock {
    var now: Double = 10_000.0
    func advance(_ seconds: Double) { now += seconds }
}

private final class FakeAudioCapture: KeyTaoVoiceAudioCapture {
    var isRunning = false
    var ensureRunningCalls = 0
    var stopCalls = 0
    var resetCalls = 0
    var failEnsureRunningCount = 0
    var onSamples: ((UnsafePointer<Int16>, Int) -> Void)?

    func ensureRunning(onSamples: @escaping (UnsafePointer<Int16>, Int) -> Void) throws {
        ensureRunningCalls += 1
        if failEnsureRunningCount > 0 {
            failEnsureRunningCount -= 1
            throw NSError(domain: "FakeAudioCapture", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "cannotStartRecording",
            ])
        }
        self.onSamples = onSamples
        isRunning = true
    }

    func simulateEngineStopped() {
        isRunning = false
        onSamples = nil
    }

    func stop(resetEngine: Bool) {
        stopCalls += 1
        if resetEngine { resetCalls += 1 }
        isRunning = false
        onSamples = nil
    }

    func emit(_ samples: [Int16]) {
        guard isRunning, let onSamples else { return }
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            onSamples(base, buf.count)
        }
    }
}

private final class FakeRecognizer: KeyTaoVoiceRecognizer {
    private let lock = NSLock()
    var isOpen: Bool {
        lock.lock(); defer { lock.unlock() }
        return _isOpen
    }
    var loadedModelPath: String? {
        lock.lock(); defer { lock.unlock() }
        return _loadedModelPath
    }

    private var _isOpen = false
    private var _loadedModelPath: String?
    private var _inFlightOpens = 0
    var maxConcurrentOpens = 0
    var liveOpenHandles = 0
    var openCalls: [String] = []
    var startCalls = 0
    var cancelCalls = 0
    var closeCalls = 0
    var pushedSampleCount = 0
    var pushedSamples: [Int16] = []
    var finishResult = "最终文本"
    var onUpdate: ((KeyTaoVoiceSpeechUpdate) -> Void)?
    var onOpenEntered: (() -> Void)?
    var openGate: DispatchSemaphore?
    var onFinishEntered: (() -> Void)?
    var finishGate: DispatchSemaphore?
    var onCancelCalled: (() -> Void)?

    func open(modelPath: String) throws {
        lock.lock()
        if _isOpen && _loadedModelPath == modelPath {
            lock.unlock()
            return
        }
        _inFlightOpens += 1
        if _inFlightOpens > maxConcurrentOpens {
            maxConcurrentOpens = _inFlightOpens
        }
        let hadOpen = _isOpen
        _isOpen = false
        _loadedModelPath = nil
        if hadOpen {
            liveOpenHandles -= 1
        }
        openCalls.append(modelPath)
        let entered = onOpenEntered
        let gate = openGate
        lock.unlock()

        entered?()
        gate?.wait()

        lock.lock()
        _inFlightOpens -= 1
        // Simulate real handle allocation: if two opens ran concurrently, the second overwrites
        // the first without freeing it, leaving liveOpenHandles > 1.
        liveOpenHandles += 1
        _isOpen = true
        _loadedModelPath = modelPath
        lock.unlock()
    }

    func startSession(onUpdate: @escaping (KeyTaoVoiceSpeechUpdate) -> Void) throws {
        lock.lock()
        guard _isOpen else {
            lock.unlock()
            throw NSError(domain: "FakeRecognizer", code: 1)
        }
        startCalls += 1
        self.onUpdate = onUpdate
        lock.unlock()
    }

    func push(samples: UnsafePointer<Int16>, count: Int) {
        lock.lock()
        pushedSampleCount += count
        if pushedSamples.count < 64 {
            let take = min(count, 64 - pushedSamples.count)
            pushedSamples.append(contentsOf: UnsafeBufferPointer(start: samples, count: take))
        }
        lock.unlock()
    }

    func finishSession() throws -> String {
        lock.lock()
        let result = finishResult
        let entered = onFinishEntered
        let gate = finishGate
        onUpdate = nil
        lock.unlock()

        entered?()
        gate?.wait()
        return result
    }

    func cancelSession() {
        lock.lock()
        cancelCalls += 1
        onUpdate = nil
        let cb = onCancelCalled
        lock.unlock()
        cb?()
    }

    func close() {
        lock.lock()
        if _isOpen {
            closeCalls += 1
            liveOpenHandles = max(0, liveOpenHandles - 1)
            _isOpen = false
            _loadedModelPath = nil
            onUpdate = nil
        }
        lock.unlock()
    }

    func emit(_ update: KeyTaoVoiceSpeechUpdate) {
        lock.lock()
        let cb = onUpdate
        lock.unlock()
        cb?(update)
    }
}

private final class TestHarness {
    let dir: URL
    let containerURL: URL
    let modelsRoot: URL
    let validModelURL: URL
    let store: KeyTaoVoiceStore
    let clock = FakeClock()
    let audio = FakeAudioCapture()
    let recognizer = FakeRecognizer()
    var enabled = true
    var permission: KeyTaoVoicePermission = .granted
    var foreground = true
    var active = true
    var stateNotifications = 0
    var overlayHistory: [KeyTaoVoiceOverlayState] = []
    var pendingBackground: [() -> Void] = []
    var autoRunBackground = true
    let core: KeyTaoVoiceCore

    init(_ name: String) {
        dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("keytao-voice-test-\(name)-\(UUID().uuidString)")
        containerURL = dir.appendingPathComponent("group", isDirectory: true)
        modelsRoot = containerURL.appendingPathComponent("speech-models", isDirectory: true)
        let modelDir = modelsRoot.appendingPathComponent("sensevoice-small/v1", isDirectory: true)
        try! FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        validModelURL = modelDir.appendingPathComponent("sensevoice-small-q8.gguf")
        try! Data("gguf".utf8).write(to: validModelURL)
        store = KeyTaoVoiceStore(baseURL: containerURL.appendingPathComponent("voice", isDirectory: true))

        var selfRef: TestHarness?
        let queue = DispatchQueue(label: "test.voice.\(name)")
        core = KeyTaoVoiceCore(
            queue: queue,
            store: store,
            modelsRoot: modelsRoot,
            recognizer: recognizer,
            audio: audio,
            now: { selfRef?.clock.now ?? 0 },
            isEnabled: { selfRef?.enabled ?? true },
            permissionProvider: { selfRef?.permission ?? .granted },
            isAppForeground: { selfRef?.foreground ?? false },
            isAppActive: { selfRef?.active ?? true },
            postStateNotification: { selfRef?.stateNotifications += 1 },
            onOverlayChange: { state in selfRef?.overlayHistory.append(state) },
            runBackground: { work in
                guard let h = selfRef else { return }
                if h.autoRunBackground {
                    work()
                } else {
                    h.pendingBackground.append(work)
                }
            }
        )
        selfRef = self
    }

    deinit {
        try? FileManager.default.removeItem(at: dir)
    }

    func drainQueue() {
        core.queue.sync {}
        core.queue.sync {}
    }

    func flushBackground() {
        while !pendingBackground.isEmpty {
            let jobs = pendingBackground
            pendingBackground.removeAll()
            for job in jobs {
                job()
            }
            drainQueue()
        }
    }

    func writeStartCommand(
        seq: UInt64,
        id: String,
        requestedAt: Double? = nil,
        noJump: Bool = false,
        modelPath: String? = nil,
        modelVersion: String? = "v1"
    ) {
        let cmd = KeyTaoVoiceCommand(
            seq: seq,
            kind: .start,
            dictationId: id,
            requestedAt: requestedAt ?? clock.now,
            keyboardInstanceId: "kb-1",
            noJump: noJump,
            modelPath: modelPath ?? validModelURL.path,
            modelVersion: modelVersion
        )
        try! store.writeCommand(cmd)
    }
}

// MARK: - Start contract tests

private func testURLRouting() {
    check(KeyTaoVoiceURL.isDictateURL(URL(string: "keytao://ime/dictate?id=abc")!), "dictate URL recognized")
    check(KeyTaoVoiceURL.dictationId(from: URL(string: "keytao://ime/dictate?id=abc")!) == "abc", "dictate id extracted")
    check(KeyTaoVoiceURL.isDictateURL(URL(string: "KEYTAO://IME/dictate?id=xyz")!), "case-insensitive scheme/host")
    check(!KeyTaoVoiceURL.isDictateURL(URL(string: "keytao://ime/settings")!), "other ime URL stays for Dart")
    check(!KeyTaoVoiceURL.isDictateURL(URL(string: "keytao://ime/deploy")!), "deploy URL stays for Dart")
    check(!KeyTaoVoiceURL.isDictateURL(URL(string: "https://example.com/dictate")!), "non-keytao scheme rejected")
}

private func testModelPathValidation() {
    let h = TestHarness("model-path")
    check(
        KeyTaoVoiceModelPathValidator.validatedModelPath(h.validModelURL.path, modelsRoot: h.modelsRoot) != nil,
        "valid model under speech-models accepted"
    )

    // Outside speech-models
    let outside = h.containerURL.appendingPathComponent("evil.gguf")
    try! Data("x".utf8).write(to: outside)
    check(
        KeyTaoVoiceModelPathValidator.validatedModelPath(outside.path, modelsRoot: h.modelsRoot) == nil,
        "model outside speech-models rejected"
    )

    // Traversal ..
    let traversal = h.modelsRoot.path + "/../evil.gguf"
    check(
        KeyTaoVoiceModelPathValidator.validatedModelPath(traversal, modelsRoot: h.modelsRoot) == nil,
        "dotdot traversal rejected"
    )

    // Directory instead of regular file
    check(
        KeyTaoVoiceModelPathValidator.validatedModelPath(h.validModelURL.deletingLastPathComponent().path, modelsRoot: h.modelsRoot) == nil,
        "directory path rejected"
    )

    // Symlink file inside speech-models
    let symFile = h.modelsRoot.appendingPathComponent("sensevoice-small/v1/link.gguf")
    try! FileManager.default.createSymbolicLink(at: symFile, withDestinationURL: h.validModelURL)
    check(
        KeyTaoVoiceModelPathValidator.validatedModelPath(symFile.path, modelsRoot: h.modelsRoot) == nil,
        "symlink model file rejected"
    )

    // Symlink parent dir inside speech-models
    let symDir = h.modelsRoot.appendingPathComponent("sensevoice-small/symlink-dir")
    try! FileManager.default.createSymbolicLink(at: symDir, withDestinationURL: h.validModelURL.deletingLastPathComponent())
    check(
        KeyTaoVoiceModelPathValidator.validatedModelPath(symDir.appendingPathComponent("sensevoice-small-q8.gguf").path, modelsRoot: h.modelsRoot) == nil,
        "symlink parent dir rejected"
    )
}

private func testURLStartAgeAndCommandMatch() {
    let h = TestHarness("url-start-validation")
    h.core.startup(expectingDictateURL: true)

    // Stale command (> 30s old) rejected
    h.writeStartCommand(seq: 1, id: "d-stale", requestedAt: h.clock.now - 31.0)
    h.core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-stale")!)
    h.drainQueue()
    check(!h.audio.isRunning, "command older than 30s does not start recording")

    // Mismatched id rejected
    h.writeStartCommand(seq: 2, id: "d-other", requestedAt: h.clock.now)
    h.core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-wrong")!)
    h.drainQueue()
    check(!h.audio.isRunning, "mismatched command id does not start recording")

    // Valid command accepted
    h.writeStartCommand(seq: 3, id: "d-ok", requestedAt: h.clock.now - 5.0)
    h.core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-ok")!)
    h.drainQueue()
    let st = h.store.readState()
    check(h.audio.isRunning, "valid URL start starts recording")
    check(st?.phase == .listening && st?.dictationId == "d-ok", "state becomes listening for d-ok")
    check(h.stateNotifications > 0, "Darwin state notification posted")
}

private func testRecordImmediatelyWhileModelLoadsAnd30sCap() {
    let h = TestHarness("async-load-buffer")
    h.autoRunBackground = false
    h.core.startup(expectingDictateURL: true)
    h.writeStartCommand(seq: 1, id: "d-buf")
    h.core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-buf")!)
    h.drainQueue()

    check(h.audio.isRunning, "recording starts immediately before model finishes loading")
    check(!h.recognizer.isOpen, "recognizer has not finished opening yet")
    check(h.store.readState()?.phase == .listening, "listening state published immediately")

    // Push 35 seconds of audio while model is loading (exceeds 30s cap of 480,000 samples).
    let chunk = [Int16](repeating: 42, count: 16_000)
    for _ in 0..<35 {
        h.audio.emit(chunk)
    }
    check(h.recognizer.pushedSampleCount == 0, "samples buffered, not yet pushed before model ready")

    h.flushBackground()
    check(h.recognizer.isOpen, "recognizer opened after background load")
    check(h.recognizer.startCalls == 1, "recognizer session started")
    check(
        h.recognizer.pushedSampleCount == KeyTaoVoiceAudioBridge.maxBufferedSamples,
        "buffered sound capped at 30s (480,000 samples), got \(h.recognizer.pushedSampleCount)"
    )

    // Subsequent audio streams directly
    h.audio.emit([1, 2, 3, 4])
    check(
        h.recognizer.pushedSampleCount == KeyTaoVoiceAudioBridge.maxBufferedSamples + 4,
        "live audio streams directly after buffer flush"
    )
}

private func testNoJumpStartAndPermissionDenied() {
    let h = TestHarness("nojump-and-perm")
    h.core.startup()
    h.drainQueue()

    // noJump without warm session -> needsApp
    h.writeStartCommand(seq: 1, id: "d-cold", noJump: true)
    h.core.handleCommandNotification()
    h.drainQueue()
    check(!h.audio.isRunning, "noJump without warm session cannot start audio")
    check(h.store.readState()?.phase == .needsApp, "noJump without warm session publishes needsApp")

    // Permission denied on URL start
    h.permission = .denied
    h.writeStartCommand(seq: 2, id: "d-denied", noJump: false)
    h.core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-denied")!)
    h.drainQueue()
    check(!h.audio.isRunning, "denied mic permission does not start recording")
    check(h.core.overlayState().kind == .permissionDenied, "overlay shows permissionDenied screen")
    check(h.store.readState()?.phase == .needsApp, "denied mic publishes needsApp")
}

// MARK: - End contract tests

private func testPause2sAndNoSpeech6sAfterJump() {
    let h = TestHarness("end-timers")
    h.foreground = true
    h.core.startup(expectingDictateURL: true)
    h.writeStartCommand(seq: 1, id: "d-jump")
    h.core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-jump")!)
    h.drainQueue()

    // While App stays in foreground after a jump, 6s without speech MUST NOT fire!
    h.clock.advance(15.0)
    h.core.tick()
    h.drainQueue()
    check(h.store.readState()?.phase == .listening, "after jump, 6s no-speech does not start while App is foreground")

    // App leaves foreground -> 6s countdown begins now
    h.foreground = false
    h.core.handleDidEnterBackground()
    h.drainQueue()
    h.clock.advance(5.0)
    h.core.tick()
    h.drainQueue()
    check(h.store.readState()?.phase == .listening, "5s after leaving foreground still listening")

    h.clock.advance(1.5)
    h.core.tick()
    h.drainQueue()
    let stNoSpeech = h.store.readState()
    check(stNoSpeech?.phase == .finished && stNoSpeech?.fixed == "" && stNoSpeech?.open == "", "6s without speech after leaving foreground finishes empty")
    check(stNoSpeech?.sessionAlive == true && stNoSpeech?.warmExpiresAt != nil, "warm session stays alive after 6s no-speech")

    // Next dictation via noJump while warm: 2s pause after speech finishes with final text
    h.recognizer.finishResult = "你好世界"
    h.writeStartCommand(seq: 2, id: "d-pause", noJump: true)
    h.core.handleCommandNotification()
    h.drainQueue()
    check(h.store.readState()?.phase == .listening && h.store.readState()?.dictationId == "d-pause", "noJump starts d-pause")

    h.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "你好", open: "世界", level: 0.6, heard: true, silenceMs: 500))
    h.drainQueue()
    check(h.store.readState()?.phase == .listening && h.store.readState()?.combinedText == "你好世界", "live text published while listening")

    h.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "你好", open: "世界", level: 0.02, heard: true, silenceMs: 2000))
    h.drainQueue()
    let stDone = h.store.readState()
    check(stDone?.phase == .finished && stDone?.fixed == "你好世界" && stDone?.open == "", "2s pause finishes with fixed text and empty open")
    check(stDone?.sessionAlive == true, "warm session stays alive after 2s pause finish")
}

private func testFinishCommandCancelAndMax5Min() {
    let h = TestHarness("finish-cancel-5m")
    h.foreground = false
    h.core.startup(expectingDictateURL: true)

    // Explicit finish command
    h.recognizer.finishResult = "手动结束"
    h.writeStartCommand(seq: 1, id: "d-fin")
    h.core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-fin")!)
    h.drainQueue()

    // Wrong dictationId finish is ignored
    try! h.store.writeCommand(KeyTaoVoiceCommand(seq: 2, kind: .finish, dictationId: "wrong-id", requestedAt: h.clock.now, keyboardInstanceId: "kb-1", noJump: true))
    h.core.handleCommandNotification()
    h.drainQueue()
    check(h.store.readState()?.phase == .listening, "finish for wrong dictationId is ignored")

    // Matching finish works
    try! h.store.writeCommand(KeyTaoVoiceCommand(seq: 3, kind: .finish, dictationId: "d-fin", requestedAt: h.clock.now, keyboardInstanceId: "kb-1", noJump: true))
    h.core.handleCommandNotification()
    h.drainQueue()
    check(h.store.readState()?.phase == .finished && h.store.readState()?.fixed == "手动结束" && h.store.readState()?.open == "", "finish command ends dictation with final text")

    // Cancel command drops all text
    h.writeStartCommand(seq: 4, id: "d-cancel", noJump: true)
    h.core.handleCommandNotification()
    h.drainQueue()
    h.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "不要了", open: "", level: 0.4, heard: true, silenceMs: 100))
    h.drainQueue()
    try! h.store.writeCommand(KeyTaoVoiceCommand(seq: 5, kind: .cancel, dictationId: "d-cancel", requestedAt: h.clock.now, keyboardInstanceId: "kb-1", noJump: true))
    h.core.handleCommandNotification()
    h.drainQueue()
    let stCancel = h.store.readState()
    check(stCancel?.phase == .cancelled && stCancel?.fixed == "" && stCancel?.open == "", "cancel clears text and publishes cancelled")
    check(h.recognizer.cancelCalls >= 1, "cancel invokes recognizer.cancelSession")

    // 5 minutes max dictation ends automatically even while speaking
    h.recognizer.finishResult = "五分钟上限"
    h.writeStartCommand(seq: 6, id: "d-5m", noJump: true)
    h.core.handleCommandNotification()
    h.drainQueue()
    h.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "一直在说", open: "", level: 0.5, heard: true, silenceMs: 100))
    h.drainQueue()
    h.clock.advance(300.0)
    h.core.tick()
    h.drainQueue()
    let st5m = h.store.readState()
    check(st5m?.phase == .finished && st5m?.fixed == "五分钟上限" && st5m?.open == "", "5 minute max dictation finishes with final text")
}

private func testInterruptionRouteLossAndScreenLock() {
    // 1. Interruption while listening -> interrupted with words so far, warm ended
    let h1 = TestHarness("interruption")
    h1.foreground = false
    h1.core.startup(expectingDictateURL: true)
    h1.recognizer.finishResult = "来电话前说的"
    h1.writeStartCommand(seq: 1, id: "d-int")
    h1.core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-int")!)
    h1.drainQueue()
    h1.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "来电话", open: "前说的", level: 0.5, heard: true, silenceMs: 100))
    h1.drainQueue()
    h1.core.handleAudioInterruptionBegan()
    h1.drainQueue()
    let stInt = h1.store.readState()
    check(stInt?.phase == .interrupted && stInt?.fixed == "来电话前说的" && stInt?.open == "", "interruption publishes interrupted with words so far")
    check(stInt?.sessionAlive == false && !h1.audio.isRunning, "interruption ends warm audio session")

    // 2. Route loss -> interrupted with words so far
    let h2 = TestHarness("route-loss")
    h2.foreground = false
    h2.core.startup(expectingDictateURL: true)
    h2.recognizer.finishResult = "拔耳机前"
    h2.writeStartCommand(seq: 1, id: "d-route")
    h2.core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-route")!)
    h2.drainQueue()
    h2.core.handleAudioRouteLost()
    h2.drainQueue()
    check(h2.store.readState()?.phase == .interrupted && h2.store.readState()?.fixed == "拔耳机前", "lost route publishes interrupted with words so far")
    check(!h2.audio.isRunning, "lost route stops audio")

    // 2b. Media services reset -> resets audio engine and publishes interrupted with words so far
    let h2b = TestHarness("media-reset")
    h2b.foreground = false
    h2b.core.startup(expectingDictateURL: true)
    h2b.recognizer.finishResult = "媒体服务重置前"
    h2b.writeStartCommand(seq: 1, id: "d-media")
    h2b.core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-media")!)
    h2b.drainQueue()
    h2b.core.handleMediaServicesReset()
    h2b.drainQueue()
    check(h2b.store.readState()?.phase == .interrupted && h2b.store.readState()?.fixed == "媒体服务重置前", "media reset publishes interrupted with words so far")
    check(!h2b.audio.isRunning && h2b.audio.resetCalls == 1, "media reset stops and resets audio engine")

    // 3. Amendment 4: Screen locked while recording -> stop mic immediately and finish with sound so far (not warm)
    let h3 = TestHarness("lock-recording")
    h3.foreground = false
    h3.core.startup(expectingDictateURL: true)
    h3.recognizer.finishResult = "锁屏前的话"
    h3.writeStartCommand(seq: 1, id: "d-lock-rec")
    h3.core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-lock-rec")!)
    h3.drainQueue()
    h3.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "锁屏前", open: "的话", level: 0.5, heard: true, silenceMs: 0))
    h3.drainQueue()
    h3.core.handleScreenLocked()
    h3.drainQueue()
    let stLockRec = h3.store.readState()
    check(stLockRec?.phase == .finished && stLockRec?.fixed == "锁屏前的话" && stLockRec?.open == "" && stLockRec?.reason == "screen_locked", "screen lock while recording finishes with sound so far")
    check(stLockRec?.sessionAlive == false && stLockRec?.audioReady == false && !h3.audio.isRunning, "screen lock while recording stops mic and ends warm audio")

    // 4. Screen locked while converting -> STILL finishes with final text, warm ended!
    let h4 = TestHarness("lock-converting")
    h4.foreground = false
    h4.core.startup(expectingDictateURL: true)
    h4.recognizer.finishResult = "转换中锁屏仍完成"
    h4.writeStartCommand(seq: 1, id: "d-lock-conv")
    h4.core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-lock-conv")!)
    h4.drainQueue()
    // Pause background execution so finishSession stays in-flight (converting state)
    h4.autoRunBackground = false
    try! h4.store.writeCommand(KeyTaoVoiceCommand(seq: 2, kind: .finish, dictationId: "d-lock-conv", requestedAt: h4.clock.now, keyboardInstanceId: "kb-1", noJump: true))
    h4.core.handleCommandNotification()
    h4.drainQueue()
    check(h4.core.statusSnapshot().recording == true, "converting still counts as active recording/converting")

    // Lock screen while finishSession is still running
    h4.core.handleScreenLocked()
    h4.drainQueue()
    check(!h4.audio.isRunning, "screen lock while converting stops audio immediately")
    check(h4.recognizer.cancelCalls == 0, "screen lock while converting does NOT cancel recognizer")

    // Now finishSession completes
    h4.flushBackground()
    let stLockConv = h4.store.readState()
    check(stLockConv?.phase == .finished && stLockConv?.fixed == "转换中锁屏仍完成" && stLockConv?.open == "", "screen lock while converting still finishes with final text")
    check(stLockConv?.sessionAlive == false && stLockConv?.warmExpiresAt == nil, "warm session ended after lock-during-converting")
}

// MARK: - After the end, warm expiry, 60s recognizer close, early warm end, privacy scrub

private func testWarmDropsAudioRecognizer60sCloseAnd5mExpiry() {
    let h = TestHarness("after-end")
    h.foreground = false
    h.core.startup(expectingDictateURL: true)
    h.recognizer.finishResult = "第一句"
    h.writeStartCommand(seq: 1, id: "d-1")
    h.core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-1")!)
    h.drainQueue()
    try! h.store.writeCommand(KeyTaoVoiceCommand(seq: 2, kind: .finish, dictationId: "d-1", requestedAt: h.clock.now, keyboardInstanceId: "kb-1", noJump: true))
    h.core.handleCommandNotification()
    h.drainQueue()

    // While warm idle, incoming audio buffers are dropped immediately
    let beforeIdleSamples = h.recognizer.pushedSampleCount
    h.audio.emit([Int16](repeating: 100, count: 1600))
    check(h.recognizer.pushedSampleCount == beforeIdleSamples, "warm idle drops audio buffers immediately without touching recognizer")

    // After 59s recognizer still open; at 60s recognizer closed while audio stays warm
    h.clock.advance(59.0)
    h.core.tick()
    h.drainQueue()
    check(h.recognizer.isOpen, "recognizer still open at 59s")

    h.clock.advance(1.5)
    h.core.tick()
    h.drainQueue()
    check(!h.recognizer.isOpen, "recognizer closed after 60s idle")
    check(h.audio.isRunning && h.store.readState()?.sessionAlive == true, "warm audio session still alive after 60s recognizer close")

    // Next noJump start reopens recognizer!
    h.recognizer.finishResult = "第二句"
    h.writeStartCommand(seq: 3, id: "d-2", noJump: true)
    h.core.handleCommandNotification()
    h.drainQueue()
    check(h.recognizer.isOpen && h.recognizer.openCalls.count == 2, "recognizer reopened at next start")
    try! h.store.writeCommand(KeyTaoVoiceCommand(seq: 4, kind: .finish, dictationId: "d-2", requestedAt: h.clock.now, keyboardInstanceId: "kb-1", noJump: true))
    h.core.handleCommandNotification()
    h.drainQueue()

    // Warm session expires at 300s (5 minutes)
    h.clock.advance(300.0)
    h.core.tick()
    h.drainQueue()
    check(!h.audio.isRunning, "warm audio stopped at 5 minutes")
    check(h.store.readState()?.sessionAlive == false && h.store.readState()?.phase == .needsApp, "state becomes needsApp at 5 min warm expiry")
}

private func testEarlyWarmEndsMemoryWarningAndOverlayDismiss() {
    // 1. Switch off in settings ends warm early
    let h1 = TestHarness("early-switch-off")
    h1.core.startup(expectingDictateURL: true)
    h1.writeStartCommand(seq: 1, id: "d-sw")
    h1.core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-sw")!)
    h1.drainQueue()
    try! h1.store.writeCommand(KeyTaoVoiceCommand(seq: 2, kind: .finish, dictationId: "d-sw", requestedAt: h1.clock.now, keyboardInstanceId: "kb-1", noJump: true))
    h1.core.handleCommandNotification()
    h1.drainQueue()
    check(h1.audio.isRunning, "warm running before switch off")
    h1.enabled = false
    h1.core.handleEnabledChanged(false)
    h1.drainQueue()
    check(!h1.audio.isRunning && h1.store.readState()?.sessionAlive == false, "switch off ends warm session early")

    // 2. Model removed on disk ends warm early and closes recognizer
    let h2 = TestHarness("early-model-removed")
    h2.core.startup(expectingDictateURL: true)
    h2.writeStartCommand(seq: 1, id: "d-rm")
    h2.core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-rm")!)
    h2.drainQueue()
    try! h2.store.writeCommand(KeyTaoVoiceCommand(seq: 2, kind: .finish, dictationId: "d-rm", requestedAt: h2.clock.now, keyboardInstanceId: "kb-1", noJump: true))
    h2.core.handleCommandNotification()
    h2.drainQueue()
    try! FileManager.default.removeItem(at: h2.validModelURL)
    h2.core.tick()
    h2.drainQueue()
    check(!h2.audio.isRunning && !h2.recognizer.isOpen, "model removal ends warm session and closes recognizer")

    // 3. endWarmSession in App ends warm early and closes recognizer immediately (before file removal)
    let h3 = TestHarness("early-end-warm")
    h3.core.startup(expectingDictateURL: true)
    h3.writeStartCommand(seq: 1, id: "d-end")
    h3.core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-end")!)
    h3.drainQueue()
    try! h3.store.writeCommand(KeyTaoVoiceCommand(seq: 2, kind: .finish, dictationId: "d-end", requestedAt: h3.clock.now, keyboardInstanceId: "kb-1", noJump: true))
    h3.core.handleCommandNotification()
    h3.drainQueue()
    h3.core.handleEndWarmSession()
    h3.drainQueue()
    check(!h3.audio.isRunning && !h3.recognizer.isOpen && h3.core.statusSnapshot().warmUntil == nil, "endWarmSession stops audio, closes recognizer, clears warmUntil")

    // 4. Lock while warm idle ends warm early; memory warning while idle closes recognizer; foreground without dictation hides overlay
    let h4 = TestHarness("early-lock-mem-overlay")
    h4.foreground = true
    h4.core.startup(expectingDictateURL: true)
    h4.writeStartCommand(seq: 1, id: "d-ov")
    h4.core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-ov")!)
    h4.drainQueue()
    check(h4.core.overlayState().kind == .listening, "overlay visible while listening")
    h4.foreground = false
    h4.core.handleDidEnterBackground()
    h4.drainQueue()
    try! h4.store.writeCommand(KeyTaoVoiceCommand(seq: 2, kind: .finish, dictationId: "d-ov", requestedAt: h4.clock.now, keyboardInstanceId: "kb-1", noJump: true))
    h4.core.handleCommandNotification()
    h4.drainQueue()
    h4.core.handleMemoryWarning()
    h4.drainQueue()
    check(!h4.recognizer.isOpen, "memory warning while idle closes recognizer")
    h4.foreground = true
    h4.core.handleWillEnterForeground()
    h4.drainQueue()
    check(h4.core.overlayState().kind == .hidden, "overlay hides when App returns to foreground without running dictation")
    h4.core.handleScreenLocked()
    h4.drainQueue()
    check(!h4.audio.isRunning && h4.store.readState()?.sessionAlive == false, "lock while warm idle ends warm session")

    // 5. applicationWillTerminate cleans up everything
    let h5 = TestHarness("terminate")
    h5.core.startup(expectingDictateURL: true)
    h5.writeStartCommand(seq: 1, id: "d-term")
    h5.core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-term")!)
    h5.drainQueue()
    h5.core.handleWillTerminate()
    check(!h5.audio.isRunning && !h5.recognizer.isOpen && h5.store.readState()?.sessionAlive == false, "willTerminate stops audio, closes recognizer, marks session not alive")
}

private func testPrivacyScrubOnClaim120sAndStartup() {
    // 1. Scrubbed once claimed by keyboard
    let h1 = TestHarness("privacy-claim")
    h1.core.startup(expectingDictateURL: true)
    h1.recognizer.finishResult = "私密内容"
    h1.writeStartCommand(seq: 1, id: "d-priv-1")
    h1.core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-priv-1")!)
    h1.drainQueue()
    try! h1.store.writeCommand(KeyTaoVoiceCommand(seq: 2, kind: .finish, dictationId: "d-priv-1", requestedAt: h1.clock.now, keyboardInstanceId: "kb-1", noJump: true))
    h1.core.handleCommandNotification()
    h1.drainQueue()
    check(h1.store.readState()?.fixed == "私密内容", "text present before claim")

    _ = h1.store.claimCommit(dictationId: "d-priv-1", now: h1.clock.now)
    h1.core.tick()
    h1.drainQueue()
    check(h1.store.readState()?.fixed == "" && h1.store.readState()?.open == "", "state.json scrubbed empty after keyboard claims text")

    // 2. Scrubbed after 120s if unclaimed
    let h2 = TestHarness("privacy-120s")
    h2.core.startup(expectingDictateURL: true)
    h2.recognizer.finishResult = "未取走的文本"
    h2.writeStartCommand(seq: 1, id: "d-priv-2")
    h2.core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-priv-2")!)
    h2.drainQueue()
    try! h2.store.writeCommand(KeyTaoVoiceCommand(seq: 2, kind: .finish, dictationId: "d-priv-2", requestedAt: h2.clock.now, keyboardInstanceId: "kb-1", noJump: true))
    h2.core.handleCommandNotification()
    h2.drainQueue()
    h2.clock.advance(120.5)
    h2.core.tick()
    h2.drainQueue()
    check(h2.store.readState()?.fixed == "" && h2.store.readState()?.open == "", "state.json scrubbed empty after 120s unclaimed")

    // 3. Scrubbed at next App startup
    let h3 = TestHarness("privacy-startup")
    try! h3.store.writeState(KeyTaoVoiceState(seq: 5, dictationId: "d-old", phase: .finished, fixed: "上次残留", open: "", sessionAlive: true, heartbeat: 100, updatedAt: 100))
    h3.core.startup(expectingDictateURL: false)
    h3.drainQueue()
    let stAfterStart = h3.store.readState()
    check(stAfterStart?.fixed == "" && stAfterStart?.open == "" && stAfterStart?.sessionAlive == false, "stale state.json text scrubbed at next App startup")
}

// MARK: - Regression tests for review repairs (points 1, 5, 7)

private func testSerialRecognizerQueueNoDoubleOpenAndCloseWhileLoading() {
    // 1a. Start A (loading), cancel A, start B at once -> only 1 open recognizer, no concurrent open.
    do {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("keytao-voice-serial-1a-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let container = dir.appendingPathComponent("group", isDirectory: true)
        let modelsRoot = container.appendingPathComponent("speech-models", isDirectory: true)
        let modelDir = modelsRoot.appendingPathComponent("sensevoice-small/v1", isDirectory: true)
        try! FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        let modelURL = modelDir.appendingPathComponent("sensevoice-small-q8.gguf")
        try! Data("gguf".utf8).write(to: modelURL)
        let store = KeyTaoVoiceStore(baseURL: container.appendingPathComponent("voice", isDirectory: true))
        let clock = FakeClock()
        let audio = FakeAudioCapture()
        let rec = FakeRecognizer()
        let openEntered = DispatchSemaphore(value: 0)
        let openGate = DispatchSemaphore(value: 0)
        rec.onOpenEntered = { openEntered.signal() }
        rec.openGate = openGate

        // Use default runBackground to test KeyTaoVoiceCore's own queue.
        let core = KeyTaoVoiceCore(
            queue: DispatchQueue(label: "test.voice.serial.1a"),
            store: store,
            modelsRoot: modelsRoot,
            recognizer: rec,
            audio: audio,
            now: { clock.now }
        )
        core.startup(expectingDictateURL: true)
        try! store.writeCommand(KeyTaoVoiceCommand(
            seq: 1, kind: .start, dictationId: "d-a", requestedAt: clock.now,
            keyboardInstanceId: "kb-1", noJump: false, modelPath: modelURL.path, modelVersion: "v1"
        ))
        core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-a")!)
        check(openEntered.wait(timeout: .now() + 2.0) == .success, "1a: first open entered")

        // Cancel A and immediately start B while A is still loading.
        try! store.writeCommand(KeyTaoVoiceCommand(
            seq: 2, kind: .cancel, dictationId: "d-a", requestedAt: clock.now,
            keyboardInstanceId: "kb-1", noJump: true
        ))
        core.handleCommandNotification()
        try! store.writeCommand(KeyTaoVoiceCommand(
            seq: 3, kind: .start, dictationId: "d-b", requestedAt: clock.now,
            keyboardInstanceId: "kb-1", noJump: true, modelPath: modelURL.path, modelVersion: "v1"
        ))
        core.handleCommandNotification()
        core.queue.sync {}

        // Give any concurrent queue a brief window to race if broken.
        Thread.sleep(forTimeInterval: 0.05)
        rec.openGate = nil
        openGate.signal()
        // Release a second waiter just in case broken code ran concurrently so the test does not hang.
        openGate.signal()

        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline && rec.startCalls == 0 {
            Thread.sleep(forTimeInterval: 0.01)
            core.queue.sync {}
        }
        core.queue.sync {}
        check(rec.maxConcurrentOpens == 1, "1a: open calls never run concurrently (got \(rec.maxConcurrentOpens))")
        check(rec.openCalls.count == 1, "1a: second open of same path returns at once (got \(rec.openCalls.count) opens)")
        check(rec.liveOpenHandles == 1, "1a: exactly 1 open recognizer after start, cancel, start (got \(rec.liveOpenHandles))")
        check(rec.startCalls == 1 && store.readState()?.dictationId == "d-b", "1a: dictation B started cleanly")
    }

    // 1b. Start A, close while loading (endWarmSession) -> 0 open recognizers after load completes.
    do {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("keytao-voice-serial-1b-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let container = dir.appendingPathComponent("group", isDirectory: true)
        let modelsRoot = container.appendingPathComponent("speech-models", isDirectory: true)
        let modelDir = modelsRoot.appendingPathComponent("sensevoice-small/v1", isDirectory: true)
        try! FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        let modelURL = modelDir.appendingPathComponent("sensevoice-small-q8.gguf")
        try! Data("gguf".utf8).write(to: modelURL)
        let store = KeyTaoVoiceStore(baseURL: container.appendingPathComponent("voice", isDirectory: true))
        let clock = FakeClock()
        let audio = FakeAudioCapture()
        let rec = FakeRecognizer()
        let openEntered = DispatchSemaphore(value: 0)
        let openGate = DispatchSemaphore(value: 0)
        rec.onOpenEntered = { openEntered.signal() }
        rec.openGate = openGate

        let core = KeyTaoVoiceCore(
            queue: DispatchQueue(label: "test.voice.serial.1b"),
            store: store,
            modelsRoot: modelsRoot,
            recognizer: rec,
            audio: audio,
            now: { clock.now }
        )
        core.startup(expectingDictateURL: true)
        try! store.writeCommand(KeyTaoVoiceCommand(
            seq: 1, kind: .start, dictationId: "d-close", requestedAt: clock.now,
            keyboardInstanceId: "kb-1", noJump: false, modelPath: modelURL.path, modelVersion: "v1"
        ))
        core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-close")!)
        check(openEntered.wait(timeout: .now() + 2.0) == .success, "1b: open entered")

        core.handleEndWarmSession()
        core.queue.sync {}
        rec.openGate = nil
        openGate.signal()

        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline && (rec.isOpen || rec.closeCalls == 0) {
            Thread.sleep(forTimeInterval: 0.01)
            core.queue.sync {}
        }
        core.queue.sync {}
        check(!rec.isOpen && rec.liveOpenHandles == 0, "1b: close while loading leaves 0 open recognizers (live=\(rec.liveOpenHandles))")
    }

    // 1c. Start A, cancel A, memory warning while loading -> 0 open recognizers.
    do {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("keytao-voice-serial-1c-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let container = dir.appendingPathComponent("group", isDirectory: true)
        let modelsRoot = container.appendingPathComponent("speech-models", isDirectory: true)
        let modelDir = modelsRoot.appendingPathComponent("sensevoice-small/v1", isDirectory: true)
        try! FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        let modelURL = modelDir.appendingPathComponent("sensevoice-small-q8.gguf")
        try! Data("gguf".utf8).write(to: modelURL)
        let store = KeyTaoVoiceStore(baseURL: container.appendingPathComponent("voice", isDirectory: true))
        let clock = FakeClock()
        let audio = FakeAudioCapture()
        let rec = FakeRecognizer()
        let openEntered = DispatchSemaphore(value: 0)
        let openGate = DispatchSemaphore(value: 0)
        rec.onOpenEntered = { openEntered.signal() }
        rec.openGate = openGate

        let core = KeyTaoVoiceCore(
            queue: DispatchQueue(label: "test.voice.serial.1c"),
            store: store,
            modelsRoot: modelsRoot,
            recognizer: rec,
            audio: audio,
            now: { clock.now }
        )
        core.startup(expectingDictateURL: true)
        try! store.writeCommand(KeyTaoVoiceCommand(
            seq: 1, kind: .start, dictationId: "d-mem", requestedAt: clock.now,
            keyboardInstanceId: "kb-1", noJump: false, modelPath: modelURL.path, modelVersion: "v1"
        ))
        core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-mem")!)
        check(openEntered.wait(timeout: .now() + 2.0) == .success, "1c: open entered")

        try! store.writeCommand(KeyTaoVoiceCommand(
            seq: 2, kind: .cancel, dictationId: "d-mem", requestedAt: clock.now,
            keyboardInstanceId: "kb-1", noJump: true
        ))
        core.handleCommandNotification()
        core.handleMemoryWarning()
        core.queue.sync {}
        rec.openGate = nil
        openGate.signal()

        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline && (rec.isOpen || rec.closeCalls == 0) {
            Thread.sleep(forTimeInterval: 0.01)
            core.queue.sync {}
        }
        core.queue.sync {}
        check(!rec.isOpen && rec.liveOpenHandles == 0, "1c: memory warning while loading leaves 0 open recognizers (live=\(rec.liveOpenHandles))")
    }

    // 1d. cancelSession runs immediately while finishSession is still waiting on the serial queue.
    do {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("keytao-voice-serial-1d-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let container = dir.appendingPathComponent("group", isDirectory: true)
        let modelsRoot = container.appendingPathComponent("speech-models", isDirectory: true)
        let modelDir = modelsRoot.appendingPathComponent("sensevoice-small/v1", isDirectory: true)
        try! FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        let modelURL = modelDir.appendingPathComponent("sensevoice-small-q8.gguf")
        try! Data("gguf".utf8).write(to: modelURL)
        let store = KeyTaoVoiceStore(baseURL: container.appendingPathComponent("voice", isDirectory: true))
        let clock = FakeClock()
        let audio = FakeAudioCapture()
        let rec = FakeRecognizer()
        let finishEntered = DispatchSemaphore(value: 0)
        let finishGate = DispatchSemaphore(value: 0)
        let cancelCalled = DispatchSemaphore(value: 0)
        rec.onFinishEntered = { finishEntered.signal() }
        rec.finishGate = finishGate
        rec.onCancelCalled = { cancelCalled.signal() }

        let core = KeyTaoVoiceCore(
            queue: DispatchQueue(label: "test.voice.serial.1d"),
            store: store,
            modelsRoot: modelsRoot,
            recognizer: rec,
            audio: audio,
            now: { clock.now }
        )
        core.startup(expectingDictateURL: true)
        try! store.writeCommand(KeyTaoVoiceCommand(
            seq: 1, kind: .start, dictationId: "d-fin-cancel", requestedAt: clock.now,
            keyboardInstanceId: "kb-1", noJump: false, modelPath: modelURL.path, modelVersion: "v1"
        ))
        core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-fin-cancel")!)
        let openDeadline = Date().addingTimeInterval(2.0)
        while Date() < openDeadline && rec.startCalls == 0 {
            Thread.sleep(forTimeInterval: 0.01)
            core.queue.sync {}
        }

        try! store.writeCommand(KeyTaoVoiceCommand(
            seq: 2, kind: .finish, dictationId: "d-fin-cancel", requestedAt: clock.now,
            keyboardInstanceId: "kb-1", noJump: true
        ))
        core.handleCommandNotification()
        check(finishEntered.wait(timeout: .now() + 2.0) == .success, "1d: finishSession entered")

        try! store.writeCommand(KeyTaoVoiceCommand(
            seq: 3, kind: .cancel, dictationId: "d-fin-cancel", requestedAt: clock.now,
            keyboardInstanceId: "kb-1", noJump: true
        ))
        core.handleCommandNotification()
        check(cancelCalled.wait(timeout: .now() + 1.0) == .success, "1d: cancelSession fired immediately while finishSession waits")
        core.queue.sync {}
        check(store.readState()?.phase == .cancelled, "1d: cancelled state published immediately while finish waits")
        finishGate.signal()
    }
}

private func testRouteAndConfigurationChangeRestartWithoutLoop() {
    // 4a. Route change while engine is still running -> nothing happens, dictation continues.
    let h1 = TestHarness("route-still-running")
    h1.foreground = false
    h1.core.startup(expectingDictateURL: true)
    h1.writeStartCommand(seq: 1, id: "d-r1")
    h1.core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-r1")!)
    h1.drainQueue()
    let callsBefore = h1.audio.ensureRunningCalls
    h1.core.handleAudioRouteChange()
    h1.drainQueue()
    check(h1.audio.ensureRunningCalls == callsBefore, "4a: route change while running does not restart engine")
    check(h1.store.readState()?.phase == .listening && h1.audio.isRunning, "4a: dictation stays listening")

    // 4b. Engine stopped + config/route change -> restarts once with new tap, dictation continues; capped at 3 restarts.
    let h2 = TestHarness("route-restart-cap")
    h2.foreground = false
    h2.core.startup(expectingDictateURL: true)
    h2.recognizer.finishResult = "重启上限前的文本"
    h2.writeStartCommand(seq: 1, id: "d-r2")
    h2.core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-r2")!)
    h2.drainQueue()
    let initialCalls = h2.audio.ensureRunningCalls

    for attempt in 1...3 {
        h2.audio.simulateEngineStopped()
        if attempt % 2 == 1 {
            h2.core.handleAudioConfigurationChange()
        } else {
            h2.core.handleAudioRouteChange()
        }
        h2.drainQueue()
        check(h2.audio.isRunning, "4b: restart #\(attempt) brings engine back up")
        check(h2.audio.ensureRunningCalls == initialCalls + attempt, "4b: exactly one restart for event #\(attempt)")
        check(h2.store.readState()?.phase == .listening && h2.store.readState()?.dictationId == "d-r2", "4b: same dictation continues after restart #\(attempt)")
        let pushedBefore = h2.recognizer.pushedSampleCount
        h2.audio.emit([10, 20, 30, 40])
        check(h2.recognizer.pushedSampleCount == pushedBefore + 4, "4b: new tap streams samples after restart #\(attempt)")
    }

    // 4th stopped-engine event in the same dictation must NOT restart (no loop) -> route_change.
    h2.audio.simulateEngineStopped()
    h2.core.handleAudioConfigurationChange()
    h2.drainQueue()
    check(h2.audio.ensureRunningCalls == initialCalls + 3, "4b: no 4th restart in same dictation")
    check(h2.store.readState()?.phase == .interrupted && h2.store.readState()?.reason == "route_change", "4b: 4th stop publishes route_change interrupted")

    // 4c. Engine stopped + restart fails -> publishes route_change interrupted with words so far.
    let h3 = TestHarness("route-restart-fail")
    h3.foreground = false
    h3.core.startup(expectingDictateURL: true)
    h3.recognizer.finishResult = "重启失败前说的"
    h3.writeStartCommand(seq: 1, id: "d-r3")
    h3.core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-r3")!)
    h3.drainQueue()
    h3.audio.simulateEngineStopped()
    h3.audio.failEnsureRunningCount = 1
    h3.core.handleAudioRouteChange()
    h3.drainQueue()
    let st3 = h3.store.readState()
    check(st3?.phase == .interrupted && st3?.reason == "route_change" && st3?.fixed == "重启失败前说的", "4c: failed restart falls back to route_change with words so far")
}

private func testDeferredAudioStartBeforeAppActive() {
    // 6a. Cold start while not active: first audio start fails -> screen stays, no audio_start_failed yet;
    //     sceneWillEnterForeground keeps screen; sceneDidBecomeActive retries once and succeeds.
    let h1 = TestHarness("defer-active-ok")
    h1.foreground = true
    h1.active = false
    h1.audio.failEnsureRunningCount = 1
    h1.core.startup(expectingDictateURL: true)
    h1.writeStartCommand(seq: 1, id: "d-act-ok")
    h1.core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-act-ok")!)
    h1.drainQueue()
    check(h1.store.readState()?.reason != "audio_start_failed", "6a: audio_start_failed not published before app becomes active")
    check(h1.core.overlayState().kind == .listening, "6a: overlay stays visible while waiting for active")

    h1.core.handleWillEnterForeground()
    h1.drainQueue()
    check(h1.core.overlayState().kind == .listening, "6a: willEnterForeground keeps overlay visible while waiting for active")

    h1.active = true
    h1.core.handleDidBecomeActive()
    h1.drainQueue()
    let st1 = h1.store.readState()
    check(h1.audio.isRunning && st1?.phase == .listening && st1?.dictationId == "d-act-ok", "6a: second try on didBecomeActive starts same dictation")
    check(h1.audio.ensureRunningCalls == 2, "6a: ensureRunning tried twice total")

    // 6b. Second try on didBecomeActive also fails -> publishes audio_start_failed and hides overlay.
    let h2 = TestHarness("defer-active-fail2")
    h2.foreground = true
    h2.active = false
    h2.audio.failEnsureRunningCount = 2
    h2.core.startup(expectingDictateURL: true)
    h2.writeStartCommand(seq: 1, id: "d-act-f2")
    h2.core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-act-f2")!)
    h2.drainQueue()
    check(h2.store.readState()?.reason != "audio_start_failed", "6b: not failed yet on first try")

    h2.active = true
    h2.core.handleDidBecomeActive()
    h2.drainQueue()
    let st2 = h2.store.readState()
    check(st2?.phase == .needsApp && st2?.reason == "audio_start_failed" && st2?.dictationId == "d-act-f2", "6b: second try failure publishes audio_start_failed")
    check(h2.core.overlayState().kind == .hidden, "6b: overlay hidden after second try fails")

    // 6c. App never becomes active within 3s -> publishes audio_start_failed and hides overlay.
    let h3 = TestHarness("defer-active-timeout")
    h3.foreground = true
    h3.active = false
    h3.audio.failEnsureRunningCount = 1
    h3.core.startup(expectingDictateURL: true)
    h3.writeStartCommand(seq: 1, id: "d-act-to")
    h3.core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-act-to")!)
    h3.drainQueue()
    h3.clock.advance(2.5)
    h3.core.tick()
    h3.drainQueue()
    check(h3.store.readState()?.reason != "audio_start_failed", "6c: still waiting at 2.5s")
    check(h3.core.overlayState().kind == .listening, "6c: overlay stays at 2.5s")

    h3.clock.advance(0.6)
    h3.core.tick()
    h3.drainQueue()
    let st3 = h3.store.readState()
    check(st3?.phase == .needsApp && st3?.reason == "audio_start_failed" && st3?.dictationId == "d-act-to", "6c: 3s without active publishes audio_start_failed")
    check(h3.core.overlayState().kind == .hidden, "6c: overlay hidden after 3s timeout")

    // 6d. Command becomes older than 30s before didBecomeActive -> not started, publishes audio_start_failed.
    let h4 = TestHarness("defer-active-stale")
    h4.foreground = true
    h4.active = false
    h4.audio.failEnsureRunningCount = 1
    h4.core.startup(expectingDictateURL: true)
    h4.writeStartCommand(seq: 1, id: "d-act-stale", requestedAt: h4.clock.now - 29.0)
    h4.core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-act-stale")!)
    h4.drainQueue()
    h4.clock.advance(1.5)
    h4.active = true
    h4.core.handleDidBecomeActive()
    h4.drainQueue()
    check(!h4.audio.isRunning && h4.audio.ensureRunningCalls == 1, "6d: command >30s old is not retried at didBecomeActive")
    check(h4.store.readState()?.phase == .needsApp && h4.store.readState()?.reason == "audio_start_failed", "6d: expired deferred start publishes audio_start_failed")
    check(h4.core.overlayState().kind == .hidden, "6d: overlay hidden for expired deferred start")
}

private func testColdStartPermissionDeniedStaysUntilBackgroundReturn() {
    let h = TestHarness("cold-perm-denied")
    h.permission = .denied
    h.foreground = true
    h.core.startup(expectingDictateURL: true)
    h.writeStartCommand(seq: 1, id: "d-denied-cold")
    h.core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-denied-cold")!)
    h.drainQueue()
    check(h.core.overlayState().kind == .permissionDenied, "5: permissionDenied shown at cold start")

    // sceneWillEnterForeground of the SAME cold start must NOT hide the permission screen.
    h.core.handleWillEnterForeground()
    h.drainQueue()
    check(h.core.overlayState().kind == .permissionDenied, "5: same cold start willEnterForeground keeps permissionDenied visible")

    // Only after the App actually goes to background and comes back does it hide.
    h.foreground = false
    h.core.handleDidEnterBackground()
    h.drainQueue()
    h.foreground = true
    h.core.handleWillEnterForeground()
    h.drainQueue()
    check(h.core.overlayState().kind == .hidden, "5: returning from background hides permissionDenied")
}

private func testHeartbeatContinuesWhileConverting() {
    let h = TestHarness("converting-heartbeat")
    h.foreground = false
    h.core.startup(expectingDictateURL: true)
    h.recognizer.finishResult = "最终识别文本"
    h.writeStartCommand(seq: 1, id: "d-conv-hb")
    h.core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-conv-hb")!)
    h.drainQueue()

    h.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "前半句", open: "后半句", level: 0.4, heard: true, silenceMs: 200))
    h.drainQueue()

    // Pause background so finishSession stays in-flight (converting state) for > 2s.
    h.autoRunBackground = false
    try! h.store.writeCommand(KeyTaoVoiceCommand(
        seq: 2, kind: .finish, dictationId: "d-conv-hb", requestedAt: h.clock.now,
        keyboardInstanceId: "kb-1", noJump: true
    ))
    h.core.handleCommandNotification()
    h.drainQueue()

    let seqBefore = h.store.readState()?.seq ?? 0
    h.clock.advance(2.5)
    h.core.tick()
    h.drainQueue()

    let stMid = h.store.readState()
    check(stMid?.isSessionFresh(now: h.clock.now) == true, "7: heartbeat stays fresh during >2s converting")
    check(stMid?.phase == .listening, "7: converting heartbeat keeps phase listening")
    check(stMid?.fixed == "前半句" && stMid?.open == "后半句", "7: converting heartbeat keeps last words")
    check(stMid?.seq == seqBefore, "7: converting heartbeat does not bump seq")

    // Final completion bumps seq and publishes finished.
    h.flushBackground()
    let stEnd = h.store.readState()
    check(stEnd?.phase == .finished && stEnd?.fixed == "最终识别文本" && stEnd?.open == "", "7: final finished state published after converting")
    check((stEnd?.seq ?? 0) == seqBefore + 1, "7: final finished state bumps seq")
}

// MARK: - Real SenseVoice recognizer test on macOS with zh.wav

private func readWavPCM16(_ path: String) -> [Int16] {
    let data = try! Data(contentsOf: URL(fileURLWithPath: path))
    // Standard 44-byte RIFF PCM header; scan for "data" chunk safely.
    var offset = 12
    while offset + 8 <= data.count {
        let id = String(decoding: data[offset..<(offset + 4)], as: UTF8.self)
        let size = Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self) })
        offset += 8
        if id == "data" {
            let byteCount = min(size, data.count - offset)
            let sampleCount = byteCount / 2
            var out = [Int16](repeating: 0, count: sampleCount)
            _ = out.withUnsafeMutableBytes { dst in
                data.copyBytes(to: dst, from: offset..<(offset + sampleCount * 2))
            }
            return out
        }
        offset += size + (size % 2)
    }
    fatalError("WAV data chunk not found in \(path)")
}

#if KEYTAO_HAVE_NATIVE_SPEECH
private func testRealSenseVoiceWithZhWav() {
    guard let speechDir = ProcessInfo.processInfo.environment["KEYTAO_TEST_SPEECH_DIR"],
          !speechDir.isEmpty else {
        fputs("INFO: skipping real SenseVoice test (KEYTAO_TEST_SPEECH_DIR not set)\n", stderr)
        return
    }
    let wavPath = (speechDir as NSString).appendingPathComponent("zh.wav")
    let modelPath = (speechDir as NSString).appendingPathComponent("sensevoice-small-q8.gguf")
    let samples = readWavPCM16(wavPath)
    check(samples.count > 16_000, "zh.wav loaded (\(samples.count) samples)")

    let tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("keytao-voice-real-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tempDir) }
    try! FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

    let store = KeyTaoVoiceStore(baseURL: tempDir.appendingPathComponent("voice", isDirectory: true))
    let clock = FakeClock()
    let audio = FakeAudioCapture()
    let recognizer = KeyTaoNativeSpeechRecognizer()

    let core = KeyTaoVoiceCore(
        queue: DispatchQueue(label: "test.voice.real"),
        store: store,
        modelsRoot: URL(fileURLWithPath: speechDir, isDirectory: true),
        recognizer: recognizer,
        audio: audio,
        now: { clock.now },
        isEnabled: { true },
        permissionProvider: { .granted },
        isAppForeground: { false },
        postStateNotification: {},
        onOverlayChange: { _ in },
        runBackground: { work in work() }
    )
    core.startup(expectingDictateURL: true)

    let cmd1 = KeyTaoVoiceCommand(
        seq: 1,
        kind: .start,
        dictationId: "real-1",
        requestedAt: clock.now,
        keyboardInstanceId: "kb-real",
        noJump: false,
        modelPath: modelPath,
        modelVersion: "test"
    )
    try! store.writeCommand(cmd1)
    core.handleDictateURL(URL(string: "keytao://ime/dictate?id=real-1")!)
    core.queue.sync {}
    check(recognizer.isOpen, "real SenseVoice recognizer opened")

    // Stream zh.wav in 100ms chunks (1600 samples) with short sleeps so worker emits live updates before end.
    var sawLiveTextBeforeEnd = false
    let step = 1600
    var idx = 0
    while idx < samples.count {
        let end = min(idx + step, samples.count)
        audio.emit(Array(samples[idx..<end]))
        idx = end
        Thread.sleep(forTimeInterval: 0.03)
        core.queue.sync {}
        if let st = store.readState(), st.phase == .listening, !st.combinedText.isEmpty {
            sawLiveTextBeforeEnd = true
        }
    }
    // Feed trailing silence so 2s pause or live pass produces live text if still catching up
    let silence = [Int16](repeating: 0, count: 1600)
    for _ in 0..<25 {
        core.queue.sync {}
        if let st = store.readState() {
            if st.phase == .listening && !st.combinedText.isEmpty {
                sawLiveTextBeforeEnd = true
            }
            if st.phase == .finished {
                break
            }
        }
        audio.emit(silence)
        Thread.sleep(forTimeInterval: 0.05)
    }

    // If still listening, send explicit finish
    core.queue.sync {}
    if store.readState()?.phase == .listening {
        try! store.writeCommand(KeyTaoVoiceCommand(
            seq: 2, kind: .finish, dictationId: "real-1",
            requestedAt: clock.now, keyboardInstanceId: "kb-real", noJump: true
        ))
        core.handleCommandNotification()
        core.queue.sync {}
    }

    let finalState = store.readState()
    check(sawLiveTextBeforeEnd, "real SenseVoice produced live text before dictation ended")
    check(finalState?.phase == .finished && finalState?.open == "", "real SenseVoice finished cleanly")
    let text = finalState?.fixed ?? ""
    check(text.contains("9") || text.contains("九") || text.contains("早上") || text.contains("下午"), "real SenseVoice final text matches zh.wav (got: '\(text)')")
    check(text.contains("早上") && text.contains("下午"), "real SenseVoice recognized 早上 and 下午 in zh.wav (got: '\(text)')")

    // Advance 60s -> recognizer closes while warm audio remains alive
    clock.advance(61.0)
    core.tick()
    core.queue.sync {}
    check(!recognizer.isOpen, "real SenseVoice recognizer closed after 60s idle")
    check(audio.isRunning, "warm audio remains alive after 60s recognizer close")

    // Reopen via noJump while warm and transcribe zh.wav again!
    let cmd2 = KeyTaoVoiceCommand(
        seq: 3, kind: .start, dictationId: "real-2",
        requestedAt: clock.now, keyboardInstanceId: "kb-real", noJump: true,
        modelPath: modelPath, modelVersion: "test"
    )
    try! store.writeCommand(cmd2)
    core.handleCommandNotification()
    core.queue.sync {}
    check(recognizer.isOpen, "real SenseVoice recognizer reopened on second dictation")

    idx = 0
    while idx < samples.count {
        let end = min(idx + step, samples.count)
        audio.emit(Array(samples[idx..<end]))
        idx = end
        Thread.sleep(forTimeInterval: 0.015)
    }
    try! store.writeCommand(KeyTaoVoiceCommand(
        seq: 4, kind: .finish, dictationId: "real-2",
        requestedAt: clock.now, keyboardInstanceId: "kb-real", noJump: true
    ))
    core.handleCommandNotification()
    core.queue.sync {}
    core.queue.sync {}
    let text2 = store.readState()?.fixed ?? ""
    check(store.readState()?.phase == .finished && text2.contains("早上") && text2.contains("下午"), "reopened real SenseVoice recognized zh.wav (got: '\(text2)')")

    core.handleEndWarmSession()
    core.queue.sync {}
    check(!recognizer.isOpen && !audio.isRunning, "cleanup closes real recognizer and stops audio")
    print("REAL SENSEVOICE zh.wav PASS: first='\(text)' second='\(text2)'")
}
#else
private func testRealSenseVoiceWithZhWav() {}
#endif

private func testDiagnosticsLogAndLevelStats() {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("keytao-voice-diag-\(UUID().uuidString)", isDirectory: true)
    let userRoot = dir.appendingPathComponent("keytao", isDirectory: true)
    let modelsRoot = dir.appendingPathComponent("speech-models", isDirectory: true)
    let verDir = modelsRoot.appendingPathComponent("sensevoice-small/v1", isDirectory: true)
    try! FileManager.default.createDirectory(at: verDir, withIntermediateDirectories: true)
    let modelURL = verDir.appendingPathComponent("sensevoice-small-q8.gguf")
    try! Data("gguf".utf8).write(to: modelURL)
    defer { try? FileManager.default.removeItem(at: dir) }

    let store = KeyTaoVoiceStore(baseURL: dir.appendingPathComponent("voice", isDirectory: true))
    let clock = FakeClock()
    let audio = FakeAudioCapture()
    let recognizer = FakeRecognizer()
    let logWriter = KeyTaoVoiceRuntimeLogWriter(userRoot: userRoot)
    var route = "in:MicrophoneBuiltIn,out:Speaker"
    var emitted: [KeyTaoVoiceEndDiagnostic] = []

    let core = KeyTaoVoiceCore(
        queue: DispatchQueue(label: "test.voice.diag"),
        store: store,
        modelsRoot: modelsRoot,
        recognizer: recognizer,
        audio: audio,
        now: { clock.now },
        isAppForeground: { false },
        runBackground: { work in work() },
        audioRouteProvider: { route },
        onDictationEnded: { diag in
            emitted.append(diag)
            logWriter.writeDictationEnd(diag)
        }
    )
    core.startup(expectingDictateURL: true)
    core.queue.sync {}

    recognizer.finishResult = "秘密语音正文"
    try! store.writeCommand(KeyTaoVoiceCommand(
        seq: 1, kind: .start, dictationId: "secret-dict-id-42", requestedAt: clock.now,
        keyboardInstanceId: "kb-diag", noJump: false, modelPath: modelURL.path, modelVersion: "v1"
    ))
    core.handleDictateURL(URL(string: "keytao://ime/dictate?id=secret-dict-id-42")!)
    core.queue.sync {}
    core.queue.sync {}

    // Sample outside 3s window (should be excluded)
    recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "早", open: "", level: 0.99, heard: true, silenceMs: 0))
    core.queue.sync {}
    clock.advance(4.0)

    // Samples inside the last 3s window: [0.10, 0.30, 0.80] -> min=0.10, median=0.30, max=0.80
    recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "秘密", open: "语音", level: 0.10, heard: true, silenceMs: 200))
    core.queue.sync {}
    clock.advance(0.5)
    recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "秘密", open: "语音正", level: 0.80, heard: true, silenceMs: 450))
    core.queue.sync {}
    clock.advance(0.5)
    recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "秘密语音", open: "正文", level: 0.30, heard: true, silenceMs: 900))
    core.queue.sync {}

    // Lock screen: route captured BEFORE audio teardown, 3s window ends at lock time
    core.handleScreenLocked()
    core.queue.sync {}
    core.queue.sync {}
    route = "in:none,out:none"

    check(emitted.count == 1, "exactly one end diagnostic emitted")
    if let d = emitted.first {
        check(d.phase == .finished && d.reason == "screen_locked", "diagnostic phase/reason match lock finish")
        check(d.heard == true && d.lastSilenceMs == 900, "diagnostic heard and lastSilenceMs match")
        check(abs(d.seconds - 5.0) < 0.01, "diagnostic seconds=\(d.seconds) expected 5.0")
        check(d.level3sCount == 3, "diagnostic 3s window excluded old sample (count=\(d.level3sCount))")
        check(d.level3sMin == 0.10 && d.level3sMedian == 0.30 && d.level3sMax == 0.80,
              "diagnostic min/median/max match (got \(String(describing: d.level3sMin))/\(String(describing: d.level3sMedian))/\(String(describing: d.level3sMax)))")
        check(d.audioRoute == "in:MicrophoneBuiltIn,out:Speaker", "diagnostic captured active audio route before teardown")
    }

    let rawLog = (try? String(contentsOf: logWriter.logFileURL, encoding: .utf8)) ?? ""
    check(!rawLog.isEmpty, "runtime log file written at keytao-ios-voice.log")
    check(!rawLog.contains("秘密语音正文") && !rawLog.contains("secret-dict-id-42") && !rawLog.contains(modelURL.path),
          "runtime log contains no recognized words, dictation IDs, or model paths")
    if let firstLine = rawLog.split(separator: "\n").first,
       let obj = try? JSONSerialization.jsonObject(with: Data(firstLine.utf8)) as? [String: Any] {
        check(obj["ev"] as? String == "voice_end" && obj["reason"] as? String == "screen_locked",
              "JSONL line parses with expected ev and reason")
        check(obj["route"] as? String == "in:MicrophoneBuiltIn,out:Speaker",
              "JSONL line contains generic route port types")
    } else {
        check(false, "runtime log line must be valid JSON")
    }

    // Disabling runtime-log.json suppresses further log writes
    try! Data("{\"enabled\":false,\"level\":\"info\"}".utf8)
        .write(to: userRoot.appendingPathComponent("runtime-log.json"))
    let sizeBefore = (try? Data(contentsOf: logWriter.logFileURL).count) ?? 0
    logWriter.writeDictationEnd(emitted[0])
    let sizeAfter = (try? Data(contentsOf: logWriter.logFileURL).count) ?? 0
    check(sizeBefore == sizeAfter, "runtime-log.json enabled=false suppresses voice diagnostics writes")
}

private func testTinyAsrPathValidationVersionReloadAndWarmLanguageChange() {
    let h = TestHarness("tinyasr-version-and-warm")
    h.core.startup(expectingDictateURL: true)

    let tinyDir = h.modelsRoot.appendingPathComponent("tinyasr", isDirectory: true)
    let v1Dir = tinyDir.appendingPathComponent("1111222233334444", isDirectory: true)
    let v2Dir = tinyDir.appendingPathComponent("5555666677778888", isDirectory: true)
    try! FileManager.default.createDirectory(at: v1Dir, withIntermediateDirectories: true)
    try! FileManager.default.createDirectory(at: v2Dir, withIntermediateDirectories: true)
    let v1Config = v1Dir.appendingPathComponent("tinyasr.json")
    let v2Config = v2Dir.appendingPathComponent("tinyasr.json")
    try! Data("{\"format\":\"tinyasr-config-1\",\"languages\":[],\"lid\":\"\",\"vad\":\"\"}".utf8).write(to: v1Config)
    try! Data("{\"format\":\"tinyasr-config-1\",\"languages\":[],\"lid\":\"l\",\"vad\":\"v\"}".utf8).write(to: v2Config)

    let manifestURL = tinyDir.appendingPathComponent("installed.json")
    func writeTinyManifest(version: String) {
        let json = "{\"version\":\"\(version)\",\"dir\":\"\(version)\",\"fileName\":\"tinyasr.json\"}"
        try! Data(json.utf8).write(to: manifestURL)
    }
    writeTinyManifest(version: "1111222233334444")

    // 1. Path validator accepts tinyasr.json regular file and rejects internal/escaping symlinks.
    let validatedV1 = KeyTaoVoiceModelPathValidator.validatedModelPath(v1Config.path, modelsRoot: h.modelsRoot)
    check(validatedV1 != nil, "TinyASR config path accepted")
    let internalSymlink = v1Dir.appendingPathComponent("link.json")
    try! FileManager.default.createSymbolicLink(at: internalSymlink, withDestinationURL: h.validModelURL)
    check(KeyTaoVoiceModelPathValidator.validatedModelPath(internalSymlink.path, modelsRoot: h.modelsRoot) == nil,
          "symlink inside speech-models rejected for TinyASR")

    // 2. App may write tinyasr/last-language without disturbing config validation.
    let lastLangURL = tinyDir.appendingPathComponent("last-language")
    try! Data("zh".utf8).write(to: lastLangURL)
    check((try? String(contentsOf: lastLangURL, encoding: .utf8)) == "zh", "App can write tinyasr/last-language")
    check(KeyTaoVoiceModelPathValidator.validatedModelPath(v1Config.path, modelsRoot: h.modelsRoot) == validatedV1,
          "last-language does not disturb config path check")

    // 3. First dictation on TinyASR v1 (jump) -> opens once.
    h.writeStartCommand(seq: 1, id: "t-1", noJump: false, modelPath: v1Config.path, modelVersion: "1111222233334444")
    h.core.handleDictateURL(URL(string: "keytao://ime/dictate?id=t-1")!)
    h.drainQueue()
    check(h.recognizer.openCalls.count == 1 && h.recognizer.closeCalls == 0,
          "TinyASR cold start opens once (opens=\(h.recognizer.openCalls.count))")
    try! h.store.writeCommand(KeyTaoVoiceCommand(
        seq: 2, kind: .finish, dictationId: "t-1", requestedAt: h.clock.now, keyboardInstanceId: "kb-1", noJump: true
    ))
    h.core.handleCommandNotification()
    h.drainQueue()
    check(h.audio.isRunning && h.recognizer.isOpen, "TinyASR keeps warm audio and recognizer open after finish")

    // 4. Warm start with SAME path & version -> reuses kept recognizer (0 close, 0 new open).
    h.clock.advance(5)
    h.writeStartCommand(seq: 3, id: "t-2", noJump: true, modelPath: v1Config.path, modelVersion: "1111222233334444")
    h.core.handleCommandNotification()
    h.drainQueue()
    check(h.recognizer.openCalls.count == 1 && h.recognizer.closeCalls == 0,
          "same path+version warm start reuses recognizer (opens=\(h.recognizer.openCalls.count), closes=\(h.recognizer.closeCalls))")
    try! h.store.writeCommand(KeyTaoVoiceCommand(
        seq: 4, kind: .finish, dictationId: "t-2", requestedAt: h.clock.now, keyboardInstanceId: "kb-1", noJump: true
    ))
    h.core.handleCommandNotification()
    h.drainQueue()

    // 5. Changed version on the SAME path in a running warm service -> closes kept recognizer and opens new one ONCE.
    h.clock.advance(5)
    h.writeStartCommand(seq: 5, id: "t-3", noJump: true, modelPath: v1Config.path, modelVersion: "same-path-v2")
    h.core.handleCommandNotification()
    h.drainQueue()
    check(h.recognizer.closeCalls == 1 && h.recognizer.openCalls.count == 2 && h.recognizer.liveOpenHandles == 1,
          "changed version on same path closes kept recognizer and opens once (closes=\(h.recognizer.closeCalls), opens=\(h.recognizer.openCalls.count))")
    try! h.store.writeCommand(KeyTaoVoiceCommand(
        seq: 6, kind: .finish, dictationId: "t-3", requestedAt: h.clock.now, keyboardInstanceId: "kb-1", noJump: true
    ))
    h.core.handleCommandNotification()
    h.drainQueue()

    // 6. Language change updates installed.json to v2 and prunes v1 dir on disk while warm session is running.
    writeTinyManifest(version: "5555666677778888")
    try! FileManager.default.removeItem(at: v1Dir)
    h.clock.advance(1)
    h.core.tick()
    h.drainQueue()
    check(h.audio.isRunning && h.store.readState()?.sessionAlive == true && h.store.readState()?.audioReady == true,
          "language change replacing config dir keeps warm audio session alive")
    check(!h.recognizer.isOpen && h.recognizer.closeCalls == 2,
          "stale recognizer closed once replaced config dir was pruned (closes=\(h.recognizer.closeCalls))")

    // 7. First dictation after language change starts warm no-jump and opens v2 ONCE (never twice).
    h.clock.advance(1)
    h.writeStartCommand(seq: 7, id: "t-4", noJump: true, modelPath: v2Config.path, modelVersion: "5555666677778888")
    h.core.handleCommandNotification()
    h.drainQueue()
    check(h.recognizer.openCalls.count == 3 && h.recognizer.openCalls.last?.hasSuffix("/5555666677778888/tinyasr.json") == true,
          "first dictation after language change opens v2 exactly once (opens=\(h.recognizer.openCalls.count))")
    check(h.recognizer.startCalls == 4, "engine started once for t-4 (startCalls=\(h.recognizer.startCalls))")
    try! h.store.writeCommand(KeyTaoVoiceCommand(
        seq: 8, kind: .finish, dictationId: "t-4", requestedAt: h.clock.now, keyboardInstanceId: "kb-1", noJump: true
    ))
    h.core.handleCommandNotification()
    h.drainQueue()

    // 8. Removing TinyASR completely (no languages enabled -> installed.json and v2 removed) ends warm session.
    try! FileManager.default.removeItem(at: manifestURL)
    try! FileManager.default.removeItem(at: v2Dir)
    h.clock.advance(1)
    h.core.tick()
    h.drainQueue()
    check(!h.audio.isRunning && !h.recognizer.isOpen && h.store.readState()?.reason == "model_removed",
          "removing TinyASR completely ends warm session with model_removed")
}

func testLiveAudioLevelsFlowWhileDecodeBlocks() {
    let h = TestHarness("live-level")
    h.writeStartCommand(seq: 1, id: "d-live-level", noJump: false)
    h.core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-live-level")!)
    h.drainQueue()
    check(h.recognizer.startCalls == 1, "live-level dictation started recognizer")

    // Feed 15 audio chunks (~30 ms apart) while recognizer emits ZERO updates (blocked decode).
    var readLevels: [Float] = []
    var lastTs: Double = -1
    for i in 0..<15 {
        let amp: Int16 = (i % 2 == 0) ? 12_000 : 1_500
        h.audio.emit(Array(repeating: amp, count: 320))
        h.clock.advance(0.03)
        if let sample = h.store.readLiveLevel(dictationId: "d-live-level", now: h.clock.now),
           sample.timestamp != lastTs {
            lastTs = sample.timestamp
            readLevels.append(sample.level)
        }
        Thread.sleep(forTimeInterval: 0.028)
    }
    check(readLevels.count >= 10,
          "live audio levels flow directly to store while decode blocks (got \(readLevels.count))")
    check(readLevels.contains(where: { $0 > 0.25 }) && readLevels.contains(where: { $0 < 0.08 }),
          "live audio levels reflect actual recorded amplitude changes (\(readLevels))")

    // Feed quiet audio (~0.03 RMS), then emit a recognizer update with bogus level 0.99 -> must NOT overwrite audio level!
    Thread.sleep(forTimeInterval: 0.03)
    h.audio.emit(Array(repeating: Int16(1_000), count: 320))
    h.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "测试", open: "", level: 0.99, heard: true, silenceMs: 0))
    h.drainQueue()
    let publishedLevel = h.store.readState()?.level ?? 1.0
    check(publishedLevel < 0.15,
          "state.level uses recorded audio RMS instead of recognizer update.level (got \(publishedLevel))")

    // After finish, live level is cleared.
    try! h.store.writeCommand(KeyTaoVoiceCommand(
        seq: 2, kind: .finish, dictationId: "d-live-level", requestedAt: h.clock.now, keyboardInstanceId: "kb-1", noJump: true
    ))
    h.core.handleCommandNotification()
    h.drainQueue()
    check(h.store.readLiveLevel(dictationId: "d-live-level", now: h.clock.now) == nil,
          "live level is cleared when recording ends")
}

private func testAudioLevelOverlayRaceNeverReopensDismissedOverlay() {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("keytao-voice-overlay-race-\(UUID().uuidString)", isDirectory: true)
    let modelsRoot = dir.appendingPathComponent("speech-models", isDirectory: true)
    let verDir = modelsRoot.appendingPathComponent("sensevoice-small/v1", isDirectory: true)
    try! FileManager.default.createDirectory(at: verDir, withIntermediateDirectories: true)
    let modelURL = verDir.appendingPathComponent("sensevoice-small-q8.gguf")
    try! Data("gguf".utf8).write(to: modelURL)
    defer { try? FileManager.default.removeItem(at: dir) }

    let store = KeyTaoVoiceStore(baseURL: dir.appendingPathComponent("voice", isDirectory: true))
    let clock = FakeClock()
    let audio = FakeAudioCapture()
    let recognizer = FakeRecognizer()
    let coreQueue = DispatchQueue(label: "test.voice.overlay.race")
    let queueKey = DispatchSpecificKey<UInt8>()
    coreQueue.setSpecific(key: queueKey, value: 1)

    let stateLock = NSLock()
    var overlayHistory: [KeyTaoVoiceOverlayState] = []
    var overlayLevelsDuringListening: [Float] = []
    var overlayLevelsAfterCancel = 0
    var cancelledFlag = false
    var offQueueOverlayCalls = 0
    let enteredOffQueueOverlay = DispatchSemaphore(value: 0)
    let allowOffQueueOverlayResume = DispatchSemaphore(value: 0)
    let enteredLevelCallback = DispatchSemaphore(value: 0)
    var armHook = false

    let core = KeyTaoVoiceCore(
        queue: coreQueue,
        store: store,
        modelsRoot: modelsRoot,
        recognizer: recognizer,
        audio: audio,
        now: { clock.now },
        isAppForeground: { true },
        onOverlayChange: { state in
            let onCoreQueue = (DispatchQueue.getSpecific(key: queueKey) != nil)
            if !onCoreQueue {
                stateLock.lock()
                offQueueOverlayCalls += 1
                let shouldPause = armHook
                armHook = false
                stateLock.unlock()
                if shouldPause {
                    enteredOffQueueOverlay.signal()
                    _ = allowOffQueueOverlayResume.wait(timeout: .now() + 0.5)
                }
            }
            stateLock.lock()
            overlayHistory.append(state)
            stateLock.unlock()
        },
        onOverlayLevelChange: { level in
            stateLock.lock()
            let wasCancelled = cancelledFlag
            if wasCancelled {
                overlayLevelsAfterCancel += 1
            } else {
                overlayLevelsDuringListening.append(level)
            }
            stateLock.unlock()
            enteredLevelCallback.signal()
            Thread.sleep(forTimeInterval: 0.03)
        },
        runBackground: { work in work() }
    )

    try! store.writeCommand(KeyTaoVoiceCommand(
        seq: 1, kind: .start, dictationId: "d-overlay-race", requestedAt: clock.now,
        keyboardInstanceId: "kb-race", noJump: false, modelPath: modelURL.path, modelVersion: "v1"
    ))
    core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-overlay-race")!)
    coreQueue.sync {}
    coreQueue.sync {}

    stateLock.lock()
    armHook = true
    stateLock.unlock()

    let audioDone = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
        audio.emit(Array(repeating: Int16(12_000), count: 320))
        audioDone.signal()
    }

    _ = enteredLevelCallback.wait(timeout: .now() + 0.5)
    let hitOffQueue = (enteredOffQueueOverlay.wait(timeout: .now() + 0.02) == .success)
    core.handleUserCancelFromOverlay()
    coreQueue.sync {}
    coreQueue.sync {}
    stateLock.lock()
    cancelledFlag = true
    stateLock.unlock()
    if hitOffQueue {
        allowOffQueueOverlayResume.signal()
    }
    _ = audioDone.wait(timeout: .now() + 1.0)
    Thread.sleep(forTimeInterval: 0.06)

    stateLock.lock()
    let finalKind = overlayHistory.last?.kind
    let offQueueCount = offQueueOverlayCalls
    let levelsBeforeCancel = overlayLevelsDuringListening
    let levelsAfterCancel = overlayLevelsAfterCancel
    stateLock.unlock()

    check(offQueueCount == 0,
          "live audio level must never invoke onOverlayChange off core queue (count=\(offQueueCount))")
    check(finalKind == .hidden,
          "dismissed overlay must stay hidden after concurrent audio level (final=\(String(describing: finalKind)))")
    check(levelsBeforeCancel.contains(where: { $0 > 0.25 }),
          "dedicated onOverlayLevelChange receives live audio level while listening (\(levelsBeforeCancel))")
    check(levelsAfterCancel == 0,
          "no stale onOverlayLevelChange callback may fire after cancel returns (got \(levelsAfterCancel))")
}

private func testAudioLevelWriteAfterClearRaceNeverRepopulatesLevelBin() {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("keytao-voice-clear-race-\(UUID().uuidString)", isDirectory: true)
    let modelsRoot = dir.appendingPathComponent("speech-models", isDirectory: true)
    let verDir = modelsRoot.appendingPathComponent("sensevoice-small/v1", isDirectory: true)
    try! FileManager.default.createDirectory(at: verDir, withIntermediateDirectories: true)
    let modelURL = verDir.appendingPathComponent("sensevoice-small-q8.gguf")
    try! Data("gguf".utf8).write(to: modelURL)
    defer { try? FileManager.default.removeItem(at: dir) }

    let store = KeyTaoVoiceStore(baseURL: dir.appendingPathComponent("voice", isDirectory: true))
    let clock = FakeClock()
    let audio = FakeAudioCapture()
    let recognizer = FakeRecognizer()
    let coreQueue = DispatchQueue(label: "test.voice.clear.race")
    let queueKey = DispatchSpecificKey<UInt8>()
    coreQueue.setSpecific(key: queueKey, value: 1)

    let hookLock = NSLock()
    var armNowDelay = false
    let enteredOffQueueNow = DispatchSemaphore(value: 0)

    let core = KeyTaoVoiceCore(
        queue: coreQueue,
        store: store,
        modelsRoot: modelsRoot,
        recognizer: recognizer,
        audio: audio,
        now: {
            let onCoreQueue = (DispatchQueue.getSpecific(key: queueKey) != nil)
            if !onCoreQueue {
                hookLock.lock()
                let shouldDelay = armNowDelay
                armNowDelay = false
                hookLock.unlock()
                if shouldDelay {
                    enteredOffQueueNow.signal()
                    Thread.sleep(forTimeInterval: 0.08)
                }
            }
            return clock.now
        },
        isAppForeground: { true },
        runBackground: { work in work() }
    )

    try! store.writeCommand(KeyTaoVoiceCommand(
        seq: 1, kind: .start, dictationId: "d-clear-race", requestedAt: clock.now,
        keyboardInstanceId: "kb-race", noJump: false, modelPath: modelURL.path, modelVersion: "v1"
    ))
    core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-clear-race")!)
    coreQueue.sync {}
    coreQueue.sync {}

    hookLock.lock()
    armNowDelay = true
    hookLock.unlock()

    let emitElapsedLock = NSLock()
    var emitDurationMs: Double = -1
    let audioDone = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
        let t0 = DispatchTime.now().uptimeNanoseconds
        audio.emit(Array(repeating: Int16(12_000), count: 320))
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds &- t0) / 1_000_000.0
        emitElapsedLock.lock()
        emitDurationMs = elapsed
        emitElapsedLock.unlock()
        audioDone.signal()
    }

    check(enteredOffQueueNow.wait(timeout: .now() + 1.0) == .success,
          "live audio level write entered off core queue")

    // Cancel while the level write is in flight.
    core.handleUserCancelFromOverlay()
    coreQueue.sync {}
    coreQueue.sync {}

    let rightAfterCancel = store.readLiveLevel(dictationId: "d-clear-race", now: clock.now)
    _ = audioDone.wait(timeout: .now() + 1.0)
    Thread.sleep(forTimeInterval: 0.12)
    let afterStaleWindow = store.readLiveLevel(dictationId: "d-clear-race", now: clock.now)

    emitElapsedLock.lock()
    let audioThreadMs = emitDurationMs
    emitElapsedLock.unlock()

    check(audioThreadMs >= 0 && audioThreadMs < 35.0,
          "audio callback must not block on level file write (took \(audioThreadMs) ms)")
    check(rightAfterCancel == nil,
          "level.bin must be empty right after cancel (got \(String(describing: rightAfterCancel)))")
    check(afterStaleWindow == nil,
          "stale audio write must never repopulate level.bin after cancel (got \(String(describing: afterStaleWindow)))")
}

private func testLiveLevelStoreRecoversAfterUnlinkRecreateAndClearsWithoutPriorWrite() {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("keytao-voice-store-level-\(UUID().uuidString)", isDirectory: true)
    let voiceDir = dir.appendingPathComponent("voice", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let now: Double = 20_000.0
    let writer = KeyTaoVoiceStore(baseURL: voiceDir)
    let reader = KeyTaoVoiceStore(baseURL: voiceDir)

    writer.writeLiveLevel(dictationId: "d-1", level: 0.42, now: now)
    let initial = reader.readLiveLevel(dictationId: "d-1", now: now)
    check(initial != nil && abs(initial!.level - 0.42) < 0.001,
          "initial level.bin write/read works (got \(String(describing: initial)))")

    // Unlink and recreate level.bin externally; next dictation must reopen both writer and reader.
    try! FileManager.default.removeItem(at: writer.levelURL)
    try! Data().write(to: writer.levelURL)

    // Old writer writing a new dictation must write to the recreated file, visible to a fresh reader.
    writer.writeLiveLevel(dictationId: "d-2", level: 0.65, now: now + 0.1)
    let freshReader1 = KeyTaoVoiceStore(baseURL: voiceDir)
    let freshReadAfterRecreate = freshReader1.readLiveLevel(dictationId: "d-2", now: now + 0.1)
    check(freshReadAfterRecreate != nil && abs(freshReadAfterRecreate!.level - 0.65) < 0.001,
          "old writer recovers after level.bin unlink and recreate (got \(String(describing: freshReadAfterRecreate)))")

    // Old reader reading a new dictation must reopen and read the recreated file.
    let oldReaderAfterRecreate = reader.readLiveLevel(dictationId: "d-2", now: now + 0.1)
    check(oldReaderAfterRecreate != nil && abs(oldReaderAfterRecreate!.level - 0.65) < 0.001,
          "old reader recovers after level.bin unlink and recreate (got \(String(describing: oldReaderAfterRecreate)))")

    // Truncating level.bin causes a short pread -> reader closes fd and recovers when replaced.
    try! Data().write(to: writer.levelURL)
    check(reader.readLiveLevel(dictationId: "d-2", now: now + 0.15) == nil,
          "truncated level.bin returns nil and drops cached reader fd")
    try! FileManager.default.removeItem(at: writer.levelURL)
    let writerFresh = KeyTaoVoiceStore(baseURL: voiceDir)
    writerFresh.writeLiveLevel(dictationId: "d-2", level: 0.51, now: now + 0.2)
    let afterShortRead = reader.readLiveLevel(dictationId: "d-2", now: now + 0.2)
    check(afterShortRead != nil && abs(afterShortRead!.level - 0.51) < 0.001,
          "reader reopens after short pread (got \(String(describing: afterShortRead)))")

    // Clear without prior write on a fresh store must zero existing level.bin.
    writerFresh.writeLiveLevel(dictationId: "d-3", level: 0.88, now: now + 0.25)
    let freshCleaner = KeyTaoVoiceStore(baseURL: voiceDir)
    freshCleaner.clearLiveLevel()
    let freshReader2 = KeyTaoVoiceStore(baseURL: voiceDir)
    check(freshReader2.readLiveLevel(dictationId: "d-3", now: now + 0.25) == nil,
          "clearLiveLevel clears level.bin even without a prior write on this store")

    // App startup must clear stale level.bin left by a previous process.
    writerFresh.writeLiveLevel(dictationId: "d-4", level: 0.77, now: now + 0.3)
    let modelsRoot = dir.appendingPathComponent("speech-models", isDirectory: true)
    try! FileManager.default.createDirectory(at: modelsRoot, withIntermediateDirectories: true)
    let startupStore = KeyTaoVoiceStore(baseURL: voiceDir)
    let startupCore = KeyTaoVoiceCore(
        queue: DispatchQueue(label: "test.voice.startup.clear"),
        store: startupStore,
        modelsRoot: modelsRoot,
        recognizer: FakeRecognizer(),
        audio: FakeAudioCapture(),
        now: { now + 0.3 },
        runBackground: { work in work() }
    )
    startupCore.startup(expectingDictateURL: false)
    startupCore.queue.sync {}
    let freshReader3 = KeyTaoVoiceStore(baseURL: voiceDir)
    check(freshReader3.readLiveLevel(dictationId: "d-4", now: now + 0.3) == nil,
          "App startup clears stale level.bin without prior write")
}

@main
struct VoiceServiceTestRunner {
    static func main() {
        testURLRouting()
        testModelPathValidation()
        testURLStartAgeAndCommandMatch()
        testRecordImmediatelyWhileModelLoadsAnd30sCap()
        testNoJumpStartAndPermissionDenied()
        testPause2sAndNoSpeech6sAfterJump()
        testFinishCommandCancelAndMax5Min()
        testInterruptionRouteLossAndScreenLock()
        testWarmDropsAudioRecognizer60sCloseAnd5mExpiry()
        testEarlyWarmEndsMemoryWarningAndOverlayDismiss()
        testPrivacyScrubOnClaim120sAndStartup()
        testSerialRecognizerQueueNoDoubleOpenAndCloseWhileLoading()
        testRouteAndConfigurationChangeRestartWithoutLoop()
        testDeferredAudioStartBeforeAppActive()
        testColdStartPermissionDeniedStaysUntilBackgroundReturn()
        testHeartbeatContinuesWhileConverting()
        testDiagnosticsLogAndLevelStats()
        testTinyAsrPathValidationVersionReloadAndWarmLanguageChange()
        testLiveAudioLevelsFlowWhileDecodeBlocks()
        testAudioLevelOverlayRaceNeverReopensDismissedOverlay()
        testAudioLevelWriteAfterClearRaceNeverRepopulatesLevelBin()
        testLiveLevelStoreRecoversAfterUnlinkRecreateAndClearsWithoutPriorWrite()
        testRealSenseVoiceWithZhWav()

        if failures == 0 {
            print("ALL VOICE SERVICE TESTS PASSED (\(passed) assertions)")
            exit(0)
        } else {
            fputs("VOICE SERVICE TESTS FAILED (\(failures) failed, \(passed) passed)\n", stderr)
            exit(1)
        }
    }
}
