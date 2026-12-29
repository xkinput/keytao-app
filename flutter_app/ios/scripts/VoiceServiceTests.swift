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
    var onSamples: ((UnsafePointer<Int16>, Int) -> Void)?

    func ensureRunning(onSamples: @escaping (UnsafePointer<Int16>, Int) -> Void) throws {
        ensureRunningCalls += 1
        self.onSamples = onSamples
        isRunning = true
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
    var openCalls: [String] = []
    var startCalls = 0
    var cancelCalls = 0
    var closeCalls = 0
    var pushedSampleCount = 0
    var pushedSamples: [Int16] = []
    var finishResult = "最终文本"
    var onUpdate: ((KeyTaoVoiceSpeechUpdate) -> Void)?

    func open(modelPath: String) throws {
        lock.lock()
        openCalls.append(modelPath)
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
        onUpdate = nil
        lock.unlock()
        return result
    }

    func cancelSession() {
        lock.lock()
        cancelCalls += 1
        onUpdate = nil
        lock.unlock()
    }

    func close() {
        lock.lock()
        if _isOpen {
            closeCalls += 1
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
        modelPath: String? = nil
    ) {
        let cmd = KeyTaoVoiceCommand(
            seq: seq,
            kind: .start,
            dictationId: id,
            requestedAt: requestedAt ?? clock.now,
            keyboardInstanceId: "kb-1",
            noJump: noJump,
            modelPath: modelPath ?? validModelURL.path,
            modelVersion: "v1"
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

    // 3. Screen locked while recording -> cancelled, no text, warm ended
    let h3 = TestHarness("lock-recording")
    h3.foreground = false
    h3.core.startup(expectingDictateURL: true)
    h3.writeStartCommand(seq: 1, id: "d-lock-rec")
    h3.core.handleDictateURL(URL(string: "keytao://ime/dictate?id=d-lock-rec")!)
    h3.drainQueue()
    h3.recognizer.emit(KeyTaoVoiceSpeechUpdate(fixed: "锁屏丢弃", open: "", level: 0.5, heard: true, silenceMs: 0))
    h3.drainQueue()
    h3.core.handleScreenLocked()
    h3.drainQueue()
    let stLockRec = h3.store.readState()
    check(stLockRec?.phase == .cancelled && stLockRec?.fixed == "" && stLockRec?.open == "", "screen lock while recording cancels with empty text")
    check(stLockRec?.sessionAlive == false && !h3.audio.isRunning, "screen lock while recording ends warm audio")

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
