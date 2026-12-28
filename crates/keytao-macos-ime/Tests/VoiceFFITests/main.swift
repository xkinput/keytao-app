import AppKit
import AudioToolbox
import Carbon
import CKeytaoCore
import Darwin
import Foundation

// MARK: - Helpers

func fail(_ message: String, file: StaticString = #file, line: UInt = #line) -> Never {
    fputs("FAIL (\(file):\(line)): \(message)\n", stderr)
    exit(1)
}

func check(
    _ condition: @autoclosure () -> Bool,
    _ message: String = "assertion failed",
    file: StaticString = #file,
    line: UInt = #line
) {
    if !condition() {
        fail(message, file: file, line: line)
    }
}

func waitUntil(
    timeout: TimeInterval,
    step: TimeInterval = 0.015,
    poll: () -> Void = {},
    _ predicate: () -> Bool
) -> Bool {
    let deadline = ProcessInfo.processInfo.systemUptime + timeout
    while ProcessInfo.processInfo.systemUptime < deadline {
        poll()
        if predicate() {
            return true
        }
        Thread.sleep(forTimeInterval: step)
    }
    poll()
    return predicate()
}

// MARK: - Test Doubles (real LiveSenseVoiceFFI + real SenseVoiceEngine + real VoiceDictationCoordinator)

final class FakePermissionChecker: VoicePermissionChecking {
    var decision: VoicePermissionDecision = .grant
    func checkAndRequest(for engine: KeyTaoVoiceEngine) -> VoicePermissionDecision { decision }
}

final class FakeSystemEventsObserver: VoiceSystemEventsObserving {
    var isObserving = false
    private var handler: (() -> Void)?

    func startObserving(onCancelEvent: @escaping () -> Void) {
        isObserving = true
        handler = onCancelEvent
    }

    func stopObserving() {
        isObserving = false
        handler = nil
    }
}

final class FakeBarPanel: VoiceBarPresenting {
    var onButtonAction: ((VoiceBarButtonAction) -> Void)?
    var isVisible = false
    var lastView: VoiceView?
    var updateCount = 0
    var hideCount = 0

    func update(
        view: VoiceView,
        theme: ImeTheme,
        windowLevel: NSWindow.Level,
        near cursorRect: NSRect?,
        reduceMotion: Bool
    ) {
        updateCount += 1
        isVisible = true
        lastView = view
    }

    func hide(animated: Bool, completion: (() -> Void)?) {
        hideCount += 1
        isVisible = false
        completion?()
    }
}

final class FakeAudioCapture: VoiceAudioCapturing {
    var hasDevice = true
    var activeToken: UInt64?
    var startCount = 0
    var stopCount = 0
    var onAudio: ((UInt64, UnsafeBufferPointer<Int16>, Float) -> Void)?
    var onEnded: ((UInt64, VoiceRecorderEndReason) -> Void)?
    var onCompletion: ((UInt64, VoiceAudioRecorder.StartResult) -> Void)?

    func hasDefaultInputDevice() -> Bool { hasDevice }

    func start(
        token: UInt64,
        now: TimeInterval,
        onAudio: @escaping (UInt64, UnsafeBufferPointer<Int16>, Float) -> Void,
        onEnded: @escaping (UInt64, VoiceRecorderEndReason) -> Void,
        completion: @escaping (UInt64, VoiceAudioRecorder.StartResult) -> Void
    ) {
        startCount += 1
        activeToken = token
        self.onAudio = onAudio
        self.onEnded = onEnded
        self.onCompletion = completion
        completion(token, .started)
    }

    func tick(now: TimeInterval) {}

    func stop(waitUntilDisposed: Bool) {
        stopCount += 1
        activeToken = nil
    }

    func emitAudio(_ samples: [Int16], level: Float = 0.5) {
        guard let tok = activeToken else { return }
        samples.withUnsafeBufferPointer { onAudio?(tok, $0, level) }
    }
}

final class FakeTextClientController: VoiceTextClientController {
    var currentClient: AnyObject?
    var hostPID: Int32? = 4242
    var isActive = true
    var hasComposition = false
    var hasMarkedText = false
    var cursorRect: NSRect? = NSRect(x: 100, y: 100, width: 2, height: 18)

    var insertedTexts: [String] = []
    var onInsertText: ((String) -> Void)?

    func prepareForVoiceDictation(client: AnyObject) -> Bool {
        isActive && sameVoiceClient(client, currentClient) && !hasMarkedText
    }

    func commitCompositionForVoice(client: AnyObject) {
        hasComposition = false
        hasMarkedText = false
    }

    func insertVoiceText(
        _ text: String,
        into client: AnyObject,
        expectedClientID: (() -> String?)?
    ) -> Bool {
        insertedTexts.append(text)
        onInsertText?(text)
        return true
    }

    func voiceContextSnapshot(
        expectedClient: AnyObject,
        expectedClientID: (() -> String?)?
    ) -> VoiceContextSnapshot {
        VoiceContextSnapshot(
            client: currentClient,
            hostPID: hostPID,
            isActive: isActive,
            hasComposition: hasComposition,
            hasMarkedText: hasMarkedText,
            windowLevel: .popUpMenu,
            cursorRect: cursorRect
        )
    }
}

func makeVoiceShortcutKey() -> VoiceKeyEvent {
    VoiceKeyEvent(
        isKeyDown: true,
        keyCode: UInt16(kVK_ANSI_R),
        isARepeat: false,
        modifierFlags: [.control, .option],
        characters: "®",
        charactersIgnoringModifiers: "r"
    )
}

func makeEscKey(isRepeat: Bool = false) -> VoiceKeyEvent {
    VoiceKeyEvent(
        isKeyDown: true,
        keyCode: UInt16(kVK_Escape),
        isARepeat: isRepeat,
        modifierFlags: []
    )
}

func makeOrdinaryKey() -> VoiceKeyEvent {
    VoiceKeyEvent(
        isKeyDown: true,
        keyCode: UInt16(kVK_ANSI_A),
        isARepeat: false,
        modifierFlags: [],
        characters: "a",
        charactersIgnoringModifiers: "a"
    )
}

// MARK: - Temp Model & Fake Helper Builder

func writeFakeInstalledModel(modelsRoot: URL) {
    let modelID = "sensevoice-small"
    let verDirName = "2026-12-29-ffi-test"
    let fileName = "sensevoice-small-q8.gguf"
    let verDir = modelsRoot.appendingPathComponent(modelID).appendingPathComponent(verDirName)
    try! FileManager.default.createDirectory(at: verDir, withIntermediateDirectories: true)
    let payload = Data("fake-sensevoice-model".utf8)
    let modelFile = verDir.appendingPathComponent(fileName)
    try! payload.write(to: modelFile)

    let sha = String(repeating: "a", count: 64)
    let manifestJSON = """
    {"version":"\(verDirName)","dir":"\(verDirName)","fileName":"\(fileName)","size":\(payload.count),"sha256":"\(sha)","format":"sensevoice-small-1"}
    """
    let manifestFile = modelsRoot.appendingPathComponent(modelID).appendingPathComponent("installed.json")
    try! manifestJSON.write(to: manifestFile, atomically: true, encoding: .utf8)
}

func writeFakeHelper(in dir: URL, name: String, mode: String, pidFile: URL? = nil) -> URL {
    let path = dir.appendingPathComponent(name)
    let pidLine: String
    if let pidFile {
        pidLine = """
        with open(\(String(reflecting: pidFile.path)), 'w') as pf:
            pf.write(str(os.getpid()))
        """
    } else {
        pidLine = ""
    }
    let script = """
    #!/usr/bin/env python3
    import json, os, struct, sys, time

    mode = \(String(reflecting: mode))
    \(pidLine)
    inp = sys.stdin.buffer
    out = sys.stdout.buffer

    def read_frame():
        hdr = inp.read(5)
        if len(hdr) < 5:
            return None
        ft, ln = struct.unpack('<BI', hdr)
        payload = inp.read(ln)
        if len(payload) < ln:
            return None
        return ft, payload

    def write_frame(ft, obj):
        raw = json.dumps(obj, ensure_ascii=False).encode('utf-8')
        out.write(struct.pack('<BI', ft, len(raw)) + raw)
        out.flush()

    audio_samples = 0
    active_id = 0

    while True:
        frame = read_frame()
        if frame is None:
            break
        ft, payload = frame
        if ft == 1:  # start
            msg = json.loads(payload.decode('utf-8'))
            active_id = msg['id']
            audio_samples = 0
            if mode == 'crash_on_start':
                sys.exit(1)
            if mode == 'no_ready':
                while True:
                    time.sleep(0.5)
            if mode == 'slow_ready':
                time.sleep(0.25)
                write_frame(0x11, {'id': active_id})
                write_frame(0x12, {'id': active_id, 'fixed': '慢启动就绪', 'open': '', 'level': 0.4, 'heard': True})
                continue
            if mode == 'error_after_words':
                write_frame(0x11, {'id': active_id})
                write_frame(0x12, {'id': active_id, 'fixed': '报错前已经', 'open': '说出的话', 'level': 0.6, 'heard': True})
                time.sleep(0.05)
                write_frame(0x15, {'id': active_id, 'code': 'failed'})
                active_id = 0
                continue
            if mode == 'crash_after_words':
                write_frame(0x11, {'id': active_id})
                write_frame(0x12, {'id': active_id, 'fixed': '崩溃前的', 'open': '文字', 'level': 0.6, 'heard': True})
                time.sleep(0.05)
                sys.exit(1)
            write_frame(0x11, {'id': active_id})
            write_frame(0x12, {'id': active_id, 'fixed': '你好', 'open': '', 'level': 0.5, 'heard': True})
        elif ft == 2:  # audio
            audio_samples += len(payload) // 2
            if active_id:
                write_frame(0x12, {'id': active_id, 'fixed': '你好', 'open': f'({audio_samples})', 'level': 0.7, 'heard': True})
        elif ft == 3:  # finish
            msg = json.loads(payload.decode('utf-8'))
            fid = msg['id']
            write_frame(0x13, {'id': fid, 'text': f'完整识别:{audio_samples}'})
            time.sleep(0.03)
            write_frame(0x14, {'id': fid, 'text': f'完整识别:{audio_samples}'})
            active_id = 0
        elif ft == 4:  # cancel
            active_id = 0
    """
    try! script.write(to: path, atomically: true, encoding: .utf8)
    try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path.path)
    return path
}

struct LiveHarness {
    let coordinator: VoiceDictationCoordinator
    let controller: FakeTextClientController
    let client: NSObject
    let recorder: FakeAudioCapture
    let sysEvents: FakeSystemEventsObserver
    var panels: [FakeBarPanel] { panelBox.panels }
    let panelBox: PanelBox

    final class PanelBox {
        var panels: [FakeBarPanel] = []
    }

    init(helperPath: String) {
        let perms = FakePermissionChecker()
        let sysEvents = FakeSystemEventsObserver()
        let recorder = FakeAudioCapture()
        let panelBox = PanelBox()
        let controller = FakeTextClientController()
        let client = NSObject()
        controller.currentClient = client

        self.controller = controller
        self.client = client
        self.recorder = recorder
        self.sysEvents = sysEvents
        self.panelBox = panelBox
        self.coordinator = VoiceDictationCoordinator(
            permissionChecker: perms,
            systemEvents: sysEvents,
            clock: { ProcessInfo.processInfo.systemUptime },
            isSecureInput: { false },
            frontmostHostPID: { 4242 },
            currentProcessPID: 1,
            shortcutsProvider: { .defaults },
            engineChoiceProvider: { _ in .senseVoice },
            helperAvailableProvider: { true },
            recorderFactory: { recorder },
            systemBackendFactory: { SystemVoiceEngine() },
            senseVoiceBackendFactory: {
                SenseVoiceEngine(
                    helperPathProvider: { helperPath },
                    ffi: LiveSenseVoiceFFI(),
                    clock: { ProcessInfo.processInfo.systemUptime }
                )
            },
            barPanelFactory: {
                let p = FakeBarPanel()
                panelBox.panels.append(p)
                return p
            },
            themeProvider: { ImeTheme.default },
            reduceMotionProvider: { true },
            openURL: { _ in },
            openAppAction: { _ in },
            autoScheduleTimer: false
        )
    }

    func pressShortcut() {
        check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client))
        check(coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R)))
    }

    func shutdown() {
        coordinator.cancelForShutdown()
    }
}

// MARK: - Live Real-FFI Test Cases

func testNormalDictationAndReentrantRetoggle(tmpDir: URL) {
    let helper = writeFakeHelper(in: tmpDir, name: "helper-normal.py", mode: "normal")
    let h = LiveHarness(helperPath: helper.path)
    defer { h.shutdown() }

    // 1. Shortcut -> starting -> ready -> push audio -> shortcut -> converting -> done -> insertText!
    h.pressShortcut()
    check(h.coordinator.isRecordingAudio, "normal: recording must stay active immediately after toggle")
    check(h.sysEvents.isObserving, "normal: system observers must stay active immediately after toggle")
    check(h.coordinator.isHandlingSession, "normal: session must stay active during starting")

    let reachedListening = waitUntil(timeout: 3.0, poll: { h.coordinator.pollTick() }) {
        h.panels.last?.lastView?.phase == .listening && h.panels.last?.isVisible == true
    }
    check(reachedListening, "normal: helper must reach listening and show bar")
    check(h.coordinator.isRecordingAudio, "normal: recorder must still be active in listening")

    // Push PCM samples and wait for helper echo in live bar text.
    h.recorder.emitAudio([Int16](repeating: 400, count: 320))
    h.recorder.emitAudio([Int16](repeating: -400, count: 480))
    let sawSamples = waitUntil(timeout: 3.0, poll: { h.coordinator.pollTick() }) {
        h.panels.last?.lastView?.text == "你好(800)"
    }
    check(sawSamples, "normal: audio samples pushed via real FFI must reach helper")

    // Press shortcut again -> bar shows converting immediately while recorder drains 150 ms tail,
    // stops within 250 ms, then finish -> done -> text inserted ONCE!
    let stopPress1At = ProcessInfo.processInfo.systemUptime
    let stopsBefore1 = h.recorder.stopCount
    h.pressShortcut()
    check(h.panels.last?.lastView?.phase == .converting,
          "normal: bar must show converting immediately at the 2nd press")
    check(h.coordinator.isRecordingAudio,
          "normal: recorder must keep running during the 150 ms tail")
    let micClosed1 = waitUntil(timeout: 0.25, step: 0.01, poll: { h.coordinator.pollTick() }) {
        !h.coordinator.isRecordingAudio
    }
    let closeElapsed1 = ProcessInfo.processInfo.systemUptime - stopPress1At
    check(micClosed1 && closeElapsed1 <= 0.25 && h.recorder.stopCount == stopsBefore1 + 1,
          "normal: mic must close at most 250 ms after 2nd press (elapsed=\(Int(closeElapsed1 * 1000))ms)")
    let inserted = waitUntil(timeout: 3.0, poll: { h.coordinator.pollTick() }) {
        !h.controller.insertedTexts.isEmpty && !h.coordinator.isHandlingSession
    }
    check(inserted, "normal: finished text must be inserted and session must end")
    check(h.controller.insertedTexts == ["完整识别:800"],
          "normal: expected [完整识别:800], got \(h.controller.insertedTexts)")
    check(!h.sysEvents.isObserving && !h.coordinator.isRecordingAudio && !h.coordinator.hasBarPanelAllocated)

    // 2. Reentrant host during quick second shortcut against REAL FFI writes ONCE!
    h.controller.insertedTexts.removeAll()
    h.pressShortcut()
    check(waitUntil(timeout: 3.0, poll: { h.coordinator.pollTick() }) {
        h.panels.last?.lastView?.phase == .listening
    })
    h.recorder.emitAudio([Int16](repeating: 200, count: 160))
    check(waitUntil(timeout: 3.0, poll: { h.coordinator.pollTick() }) {
        h.panels.last?.lastView?.text == "你好(160)"
    })
    // Trigger finish: bar enters converting immediately while tail drains, mic stops <= 250 ms,
    // then wait with a time limit (no pollTick) for helper Done to sit in Dictation.take_text()
    // and be drained by the next shortcut with a reentrant host callback.
    let stopPress2At = ProcessInfo.processInfo.systemUptime
    let stopsBefore2 = h.recorder.stopCount
    h.pressShortcut()
    check(h.panels.last?.lastView?.phase == .converting,
          "normal: bar must show converting immediately at 2nd press")
    check(h.coordinator.isRecordingAudio,
          "normal: recorder must keep running during the 150 ms tail")
    let micClosed2 = waitUntil(timeout: 0.25, step: 0.01, poll: { h.coordinator.pollTick() }) {
        !h.coordinator.isRecordingAudio
    }
    let closeElapsed2 = ProcessInfo.processInfo.systemUptime - stopPress2At
    check(micClosed2 && closeElapsed2 <= 0.25 && h.recorder.stopCount == stopsBefore2 + 1,
          "normal: mic must close at most 250 ms after 2nd press (elapsed=\(Int(closeElapsed2 * 1000))ms)")
    check(h.controller.insertedTexts.isEmpty,
          "normal: finished text must not have been drained before reentrant shortcut")
    h.controller.onInsertText = { _ in
        h.coordinator.notifyCompositionChanged(controller: h.controller)
    }
    let retoggled = waitUntil(timeout: 3.0, step: 0.015, poll: { h.pressShortcut() }) {
        !h.controller.insertedTexts.isEmpty && h.coordinator.isRecordingAudio
    }
    h.controller.onInsertText = nil
    check(retoggled, "normal: reentrant quick second shortcut must drain text and start Dictation 2")
    check(h.controller.insertedTexts == ["完整识别:160"],
          "normal: reentrant quick second shortcut must write ONCE, got \(h.controller.insertedTexts)")
    check(h.coordinator.isRecordingAudio && h.coordinator.isHandlingSession,
          "normal: second dictation must start cleanly")
    // Cancel second dictation cleanly and verify ordinary idle key passes through.
    check(h.coordinator.handleKeyDown(makeEscKey(), controller: h.controller, client: h.client))
    check(h.coordinator.handleKeyUp(keyCode: UInt16(kVK_Escape)))
    check(!h.coordinator.isHandlingSession)
    check(!h.coordinator.handleKeyDown(makeOrdinaryKey(), controller: h.controller, client: h.client))
    print("  ok: normal + reentrant quick retoggle")
}

func testSlowReadyLifecycle(tmpDir: URL) {
    let helper = writeFakeHelper(in: tmpDir, name: "helper-slow-ready.py", mode: "slow_ready")
    let h = LiveHarness(helperPath: helper.path)
    defer { h.shutdown() }

    // 1. During slow `ready` (~250 ms): recording, observers, owner stay; NO bar; audio pushed early reaches helper.
    h.pressShortcut()
    for _ in 0..<3 {
        h.coordinator.pollTick()
        check(h.coordinator.isRecordingAudio, "slow_ready: recording must stay active before ready")
        check(h.sysEvents.isObserving, "slow_ready: observers must stay active before ready")
        check(h.coordinator.isHandlingSession, "slow_ready: session must stay active before ready")
        check(h.panels.isEmpty, "slow_ready: no bar may be shown before ready")
        Thread.sleep(forTimeInterval: 0.03)
    }
    h.recorder.emitAudio([Int16](repeating: 300, count: 240))

    let becameListening = waitUntil(timeout: 3.0, poll: { h.coordinator.pollTick() }) {
        h.panels.last?.lastView?.phase == .listening && h.panels.last?.isVisible == true
    }
    check(becameListening, "slow_ready: must transition from starting to listening when ready arrives")
    let receivedEarlyAudio = waitUntil(timeout: 3.0, poll: { h.coordinator.pollTick() }) {
        h.panels.last?.lastView?.text == "你好(240)"
    }
    check(receivedEarlyAudio, "slow_ready: audio pushed during starting must be delivered after ready")
    h.pressShortcut()
    check(waitUntil(timeout: 3.0, poll: { h.coordinator.pollTick() }) {
        h.controller.insertedTexts == ["完整识别:240"] && !h.coordinator.isHandlingSession
    })

    // 2. Esc during `starting` cancels and is swallowed (plus repeat + keyUp).
    h.controller.insertedTexts.removeAll()
    h.pressShortcut()
    check(h.coordinator.isRecordingAudio && h.coordinator.isHandlingSession)
    check(h.coordinator.handleKeyDown(makeEscKey(), controller: h.controller, client: h.client))
    check(!h.coordinator.isRecordingAudio && !h.coordinator.isHandlingSession && !h.sysEvents.isObserving,
          "slow_ready: Esc during starting must cancel immediately")
    check(h.coordinator.handleKeyDown(makeEscKey(isRepeat: true), controller: h.controller, client: h.client))
    check(h.coordinator.handleKeyUp(keyCode: UInt16(kVK_Escape)))
    Thread.sleep(forTimeInterval: 0.35)
    check(!h.coordinator.isHandlingSession && h.controller.insertedTexts.isEmpty)

    // 3. Shortcut again during `starting` ends it cleanly.
    h.pressShortcut()
    check(h.coordinator.isRecordingAudio && h.coordinator.isHandlingSession)
    h.pressShortcut()
    check(!h.coordinator.isRecordingAudio && !h.coordinator.isHandlingSession && !h.sysEvents.isObserving,
          "slow_ready: second shortcut during starting must cancel cleanly")
    Thread.sleep(forTimeInterval: 0.35)
    check(!h.coordinator.isHandlingSession && h.controller.insertedTexts.isEmpty)

    // 4. Recorder error during `starting` cancels helper & shows failed error.
    h.pressShortcut()
    check(h.coordinator.isRecordingAudio && h.coordinator.isHandlingSession)
    h.recorder.onEnded?(h.recorder.activeToken!, .error(hasInputDevice: true))
    check(!h.coordinator.isRecordingAudio && !h.sysEvents.isObserving)
    check(h.panels.last?.lastView?.phase == .failed, "slow_ready: recorder error in starting must show .failed")
    Thread.sleep(forTimeInterval: 0.35)
    h.coordinator.pollTick()
    check(h.panels.last?.lastView?.phase == .failed, "slow_ready: cancelled helper must NOT resurrect listening")
    check(!h.coordinator.handleKeyDown(makeOrdinaryKey(), controller: h.controller, client: h.client))
    check(!h.coordinator.isHandlingSession)

    // 5. Device removal during `starting` cancels helper & shows noMicrophone error.
    h.pressShortcut()
    h.recorder.onEnded?(h.recorder.activeToken!, .deviceChanged(hasInputDevice: false))
    check(!h.coordinator.isRecordingAudio && !h.sysEvents.isObserving)
    check(h.panels.last?.lastView?.phase == .noMicrophone, "slow_ready: device loss in starting must show .noMicrophone")
    check(!h.coordinator.handleKeyDown(makeOrdinaryKey(), controller: h.controller, client: h.client))
    check(!h.coordinator.isHandlingSession)
    print("  ok: slow_ready (starting, Esc, retoggle, recorder error, device change)")
}

func testNoReadyTimeout(tmpDir: URL) {
    let pidFile = tmpDir.appendingPathComponent("no-ready.pid")
    let helper = writeFakeHelper(in: tmpDir, name: "helper-no-ready.py", mode: "no_ready", pidFile: pidFile)
    let h = LiveHarness(helperPath: helper.path)
    defer { h.shutdown() }

    h.pressShortcut()
    // Stay in starting with no bar well before the 10 s START_TIMEOUT.
    Thread.sleep(forTimeInterval: 0.25)
    h.coordinator.pollTick()
    check(h.coordinator.isRecordingAudio && h.sysEvents.isObserving && h.coordinator.isHandlingSession,
          "no_ready: must remain recording during starting before timeout")
    check(h.panels.isEmpty, "no_ready: no bar before timeout")

    // Wait for real keytao-voice START_TIMEOUT (10 s) -> transitions to .failed and kills helper.
    let timedOut = waitUntil(timeout: 12.5, step: 0.05, poll: { h.coordinator.pollTick() }) {
        h.panels.last?.lastView?.phase == .failed
    }
    check(timedOut, "no_ready: real keytao-voice START_TIMEOUT must transition to .failed")
    check(!h.coordinator.isRecordingAudio && !h.sysEvents.isObserving,
          "no_ready: timeout must close mic and system observers")
    check(h.controller.insertedTexts.isEmpty)

    if let pidStr = try? String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
       let pid = pid_t(pidStr) {
        let reaped = waitUntil(timeout: 2.0) { kill(pid, 0) != 0 && errno == ESRCH }
        check(reaped, "no_ready: timed-out helper process \(pid) must be killed")
    }
    check(!h.coordinator.handleKeyDown(makeOrdinaryKey(), controller: h.controller, client: h.client))
    check(!h.coordinator.isHandlingSession)
    print("  ok: no_ready (10 s START_TIMEOUT -> failed + helper killed)")
}

func testHelperCrash(tmpDir: URL) {
    let helper = writeFakeHelper(in: tmpDir, name: "helper-crash.py", mode: "crash_on_start")
    let h = LiveHarness(helperPath: helper.path)
    defer { h.shutdown() }

    h.pressShortcut()
    let failed = waitUntil(timeout: 3.0, poll: { h.coordinator.pollTick() }) {
        h.panels.last?.lastView?.phase == .failed
    }
    check(failed, "crash: crashing helper must transition to .failed")
    check(!h.coordinator.isRecordingAudio && !h.sysEvents.isObserving)
    check(h.controller.insertedTexts.isEmpty)
    check(!h.coordinator.handleKeyDown(makeOrdinaryKey(), controller: h.controller, client: h.client))
    check(!h.coordinator.isHandlingSession)
    print("  ok: crash_on_start -> failed")
}

func testErrorAndCrashAfterWords(tmpDir: URL) {
    // 1. Explicit helper error frame after partial words -> delivers words as text!
    let errHelper = writeFakeHelper(in: tmpDir, name: "helper-err-words.py", mode: "error_after_words")
    let h1 = LiveHarness(helperPath: errHelper.path)
    defer { h1.shutdown() }

    h1.pressShortcut()
    let delivered1 = waitUntil(timeout: 3.0, poll: { h1.coordinator.pollTick() }) {
        !h1.controller.insertedTexts.isEmpty && !h1.coordinator.isHandlingSession
    }
    check(delivered1, "error_after_words: must deliver recognized words on error")
    check(h1.controller.insertedTexts == ["报错前已经说出的话"],
          "error_after_words: expected [报错前已经说出的话], got \(h1.controller.insertedTexts)")
    check(!h1.coordinator.isRecordingAudio && !h1.sysEvents.isObserving)

    // 2. Helper crash after partial words -> delivers words as text!
    let crashHelper = writeFakeHelper(in: tmpDir, name: "helper-crash-words.py", mode: "crash_after_words")
    let h2 = LiveHarness(helperPath: crashHelper.path)
    defer { h2.shutdown() }

    h2.pressShortcut()
    let delivered2 = waitUntil(timeout: 3.0, poll: { h2.coordinator.pollTick() }) {
        !h2.controller.insertedTexts.isEmpty && !h2.coordinator.isHandlingSession
    }
    check(delivered2, "crash_after_words: must deliver recognized words when helper crashes")
    check(h2.controller.insertedTexts == ["崩溃前的文字"],
          "crash_after_words: expected [崩溃前的文字], got \(h2.controller.insertedTexts)")
    check(!h2.coordinator.isRecordingAudio && !h2.sysEvents.isObserving)
    print("  ok: error_after_words + crash_after_words -> words delivered")
}

func testNoModelDoesNotTouchMic(tmpDir: URL) {
    let emptyModels = tmpDir.appendingPathComponent("empty-models")
    try! FileManager.default.createDirectory(at: emptyModels, withIntermediateDirectories: true)
    setenv("KEYTAO_SPEECH_MODELS_DIR", emptyModels.path, 1)

    let helper = writeFakeHelper(in: tmpDir, name: "helper-nomodel.py", mode: "normal")
    let h = LiveHarness(helperPath: helper.path)
    defer { h.shutdown() }

    h.pressShortcut()
    check(h.recorder.startCount == 0, "no_model: must not start audio capture when model is missing")
    check(!h.coordinator.isRecordingAudio && !h.sysEvents.isObserving)
    check(h.panels.last?.lastView?.phase == .noModel && h.panels.last?.isVisible == true)
    check(!h.coordinator.handleKeyDown(makeOrdinaryKey(), controller: h.controller, client: h.client))
    check(!h.coordinator.isHandlingSession)
    print("  ok: no_model -> no mic, shows bar, dismissed by ordinary key")
}

// MARK: - Main

let tmpDir = FileManager.default.temporaryDirectory
    .appendingPathComponent("keytao-voice-live-ffi-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmpDir) }

let modelsRoot = tmpDir.appendingPathComponent("models")
try! FileManager.default.createDirectory(at: modelsRoot, withIntermediateDirectories: true)
writeFakeInstalledModel(modelsRoot: modelsRoot)
setenv("KEYTAO_SPEECH_MODELS_DIR", modelsRoot.path, 1)

print("Running macOS voice live FFI tests against real keytao-core-ffi...")
testNormalDictationAndReentrantRetoggle(tmpDir: tmpDir)
testSlowReadyLifecycle(tmpDir: tmpDir)
testHelperCrash(tmpDir: tmpDir)
testErrorAndCrashAfterWords(tmpDir: tmpDir)
testNoReadyTimeout(tmpDir: tmpDir)
testNoModelDoesNotTouchMic(tmpDir: tmpDir)
print("macOS voice live FFI tests passed")
