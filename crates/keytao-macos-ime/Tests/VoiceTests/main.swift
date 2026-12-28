import AppKit
import Carbon
import CoreText
import Darwin
import Foundation

@_cdecl("keytao_resolve_renderer_theme_json_with_system_scheme")
func stubResolveRendererTheme(
    _: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?
) -> UnsafeMutablePointer<CChar>? { nil }

@_cdecl("keytao_free_string")
func stubFreeString(_ ptr: UnsafeMutablePointer<CChar>?) { free(ptr) }

@_cdecl("keytao_refresh_current_theme")
func stubRefreshTheme(_: UnsafePointer<CChar>?) -> Bool { false }

@_cdecl("keytao_set_theme_paths")
func stubSetThemePaths(_: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?) {}

@_cdecl("keytao_set_system_color_scheme")
func stubSetSystemColorScheme(_: UnsafePointer<CChar>?) {}

// MARK: - Helpers

func fail(_ message: String, file: StaticString = #file, line: UInt = #line) -> Never {
    fputs("FAIL (\(file):\(line)): \(message)\n", stderr)
    exit(1)
}

func check(_ condition: @autoclosure () -> Bool, _ message: String = "assertion failed", file: StaticString = #file, line: UInt = #line) {
    if !condition() {
        fail(message, file: file, line: line)
    }
}

func checkNear(_ a: CGFloat, _ b: CGFloat, eps: CGFloat = 0.01, _ message: String = "", file: StaticString = #file, line: UInt = #line) {
    if abs(a - b) > eps {
        fail("\(message) expected \(b), got \(a)", file: file, line: line)
    }
}

func keyEvent(
    isKeyDown: Bool = true,
    keyCode: Int,
    flags: NSEvent.ModifierFlags = [],
    characters: String? = nil,
    ignoring: String? = nil
) -> KeyTaoAiKeyEvent {
    KeyTaoAiKeyEvent(
        isKeyDown: isKeyDown,
        keyCode: UInt16(keyCode),
        modifierFlags: flags,
        characters: characters,
        charactersIgnoringModifiers: ignoring
    )
}

// MARK: - 1. Drift check against crates/keytao-theme/src/voice_bar.rs

func testRustConstantsMirror() {
    guard let rustPath = ProcessInfo.processInfo.environment["KEYTAO_VOICE_BAR_RS"],
          let source = try? String(contentsOfFile: rustPath, encoding: .utf8) else {
        fail("KEYTAO_VOICE_BAR_RS must point to crates/keytao-theme/src/voice_bar.rs")
    }

    func rustFloat(_ name: String) -> CGFloat {
        let pattern = #"pub const \#(name): f32 = (-?[0-9]+(?:\.[0-9]+)?);"#
            .replacingOccurrences(of: #"\#(name)"#, with: name)
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)),
              let range = Range(match.range(at: 1), in: source),
              let value = Double(source[range]) else {
            fail("Could not parse Rust f32 constant \(name) from voice_bar.rs")
        }
        return CGFloat(value)
    }

    func rustInt(_ name: String) -> Int {
        let pattern = "pub const \(name): usize = ([0-9]+);"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)),
              let range = Range(match.range(at: 1), in: source),
              let value = Int(source[range]) else {
            fail("Could not parse Rust usize constant \(name) from voice_bar.rs")
        }
        return value
    }

    func rustMillis(_ name: String) -> Int {
        let pattern = "pub const \(name): Duration = Duration::from_millis\\(([0-9]+)\\);"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)),
              let range = Range(match.range(at: 1), in: source),
              let value = Int(source[range]) else {
            fail("Could not parse Rust Duration constant \(name) from voice_bar.rs")
        }
        return value
    }

    func rustString(_ name: String) -> String {
        let pattern = "pub const \(name): &str = \"([^\"]+)\";"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)),
              let range = Range(match.range(at: 1), in: source) else {
            fail("Could not parse Rust &str constant \(name) from voice_bar.rs")
        }
        return String(source[range])
    }

    checkNear(VoiceBarMetrics.barHeight, rustFloat("BAR_HEIGHT"), "BAR_HEIGHT")
    checkNear(VoiceBarMetrics.barMaxWidth, rustFloat("BAR_MAX_WIDTH"), "BAR_MAX_WIDTH")
    checkNear(VoiceBarMetrics.barPaddingX, rustFloat("BAR_PADDING_X"), "BAR_PADDING_X")
    checkNear(VoiceBarMetrics.barItemGap, rustFloat("BAR_ITEM_GAP"), "BAR_ITEM_GAP")
    checkNear(VoiceBarMetrics.iconSize, rustFloat("ICON_SIZE"), "ICON_SIZE")
    checkNear(VoiceBarMetrics.iconViewBox, rustFloat("ICON_VIEWBOX"), "ICON_VIEWBOX")
    checkNear(VoiceBarMetrics.iconStrokeWidth, rustFloat("ICON_STROKE_WIDTH"), "ICON_STROKE_WIDTH")
    checkNear(VoiceBarMetrics.iconLevelGap, rustFloat("ICON_LEVEL_GAP"), "ICON_LEVEL_GAP")
    check(VoiceBarMetrics.levelBarCount == rustInt("LEVEL_BAR_COUNT"), "LEVEL_BAR_COUNT")
    checkNear(VoiceBarMetrics.levelBarWidth, rustFloat("LEVEL_BAR_WIDTH"), "LEVEL_BAR_WIDTH")
    checkNear(VoiceBarMetrics.levelBarGap, rustFloat("LEVEL_BAR_GAP"), "LEVEL_BAR_GAP")
    checkNear(VoiceBarMetrics.levelBarRadius, rustFloat("LEVEL_BAR_RADIUS"), "LEVEL_BAR_RADIUS")
    checkNear(VoiceBarMetrics.levelBarMinHeight, rustFloat("LEVEL_BAR_MIN_HEIGHT"), "LEVEL_BAR_MIN_HEIGHT")
    checkNear(VoiceBarMetrics.levelBarMaxHeight, rustFloat("LEVEL_BAR_MAX_HEIGHT"), "LEVEL_BAR_MAX_HEIGHT")
    checkNear(VoiceBarMetrics.levelBarReducedHeight, rustFloat("LEVEL_BAR_REDUCED_HEIGHT"), "LEVEL_BAR_REDUCED_HEIGHT")
    checkNear(VoiceBarMetrics.textFadeLeftWidth, rustFloat("TEXT_FADE_LEFT_WIDTH"), "TEXT_FADE_LEFT_WIDTH")
    checkNear(VoiceBarMetrics.buttonFontSize, rustFloat("BUTTON_FONT_SIZE"), "BUTTON_FONT_SIZE")
    checkNear(VoiceBarMetrics.buttonPaddingX, rustFloat("BUTTON_PADDING_X"), "BUTTON_PADDING_X")
    checkNear(VoiceBarMetrics.buttonPaddingY, rustFloat("BUTTON_PADDING_Y"), "BUTTON_PADDING_Y")
    checkNear(VoiceBarMetrics.buttonMarginRight, rustFloat("BUTTON_MARGIN_RIGHT"), "BUTTON_MARGIN_RIGHT")
    checkNear(VoiceBarMetrics.buttonRadiusFactor, rustFloat("BUTTON_RADIUS_FACTOR"), "BUTTON_RADIUS_FACTOR")
    checkNear(VoiceBarMetrics.caretGapY, rustFloat("CARET_GAP_Y"), "CARET_GAP_Y")
    checkNear(CGFloat(VoiceBarMetrics.spinnerPeriodSeconds), rustFloat("SPINNER_PERIOD_SECS"), "SPINNER_PERIOD_SECS")
    check(VoiceBarMetrics.fadeDurationMs == rustMillis("FADE_DURATION"), "FADE_DURATION")
    checkNear(VoiceBarMetrics.fadeSlidePx, rustFloat("FADE_SLIDE_PX"), "FADE_SLIDE_PX")
    check(VoiceBarMetrics.voiceModelDownloadURI == rustString("VOICE_MODEL_DOWNLOAD_URI"), "VOICE_MODEL_DOWNLOAD_URI")

    // Verify all 4 error phase labels and button titles exist verbatim in Rust source.
    for phase: VoicePhase in [.noPermission, .noModel, .noMicrophone, .failed] {
        guard let spec = VoiceBarErrorSpec.forPhase(phase) else {
            fail("Missing VoiceBarErrorSpec for \(phase)")
        }
        check(source.contains("\"\(spec.text)\""), "Rust voice_bar.rs missing error text \(spec.text)")
        if let btn = spec.buttonLabel {
            check(source.contains("\"\(btn)\""), "Rust voice_bar.rs missing button label \(btn)")
        }
    }
}

// MARK: - 2. Voice shortcut & engine setting

func testShortcutsAndEngineSettings() {
    let defaults = KeyTaoAiShortcuts.defaults
    check(defaults.matchesVoice(keyEvent(keyCode: kVK_ANSI_R, flags: [.control, .option], ignoring: "®")))
    check(defaults.matchesVoice(keyEvent(keyCode: kVK_ANSI_R, flags: [.control, .option, .capsLock], ignoring: "R")))
    check(!defaults.matchesVoice(keyEvent(keyCode: kVK_ANSI_R, flags: [.control, .option, .shift], ignoring: "R")))
    check(!defaults.matchesVoice(keyEvent(isKeyDown: false, keyCode: kVK_ANSI_R, flags: [.control, .option], ignoring: "r")))

    let customJson = #"{"assistant":null,"liveTranslate":null,"livePolish":null,"voice":{"isDefault":false,"spec":"F9","display":"F9","key":65478,"modifiers":0}}"#
    let custom = KeyTaoAiShortcuts.decode(json: customJson)!
    let f9Char = String(UnicodeScalar(NSF9FunctionKey)!)
    check(custom.matchesVoice(keyEvent(keyCode: kVK_F9, flags: [.function], characters: f9Char, ignoring: f9Char)))
    check(!custom.matchesVoice(keyEvent(keyCode: kVK_ANSI_R, flags: [.control, .option], ignoring: "r")))

    let disabledJson = #"{"assistant":null,"liveTranslate":null,"livePolish":null,"voice":null}"#
    let disabled = KeyTaoAiShortcuts.decode(json: disabledJson)!
    check(!disabled.matchesVoice(keyEvent(keyCode: kVK_ANSI_R, flags: [.control, .option], ignoring: "r")))

    // Engine setting reading & defaults
    check(KeyTaoVoiceEngine.fromSetting(nil) == .system)
    check(KeyTaoVoiceEngine.fromSetting("") == .system)
    check(KeyTaoVoiceEngine.fromSetting("unknown") == .system)
    check(KeyTaoVoiceEngine.fromSetting("SYSTEM") == .system)
    check(KeyTaoVoiceEngine.fromSetting("  SenseVoice ") == .senseVoice)

    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("keytao-voice-engine-test-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    check(KeyTaoVoiceEngine.read(fromUserDir: tmpDir.path) == .system)
    let settingsURL = tmpDir.appendingPathComponent("keytao-ime.json")
    try! #"{"voiceEngine":"sensevoice"}"#.write(to: settingsURL, atomically: true, encoding: .utf8)
    check(KeyTaoVoiceEngine.read(fromUserDir: tmpDir.path) == .senseVoice)
    try! #"{"voiceEngine":"system"}"#.write(to: settingsURL, atomically: true, encoding: .utf8)
    check(KeyTaoVoiceEngine.read(fromUserDir: tmpDir.path) == .system)
}

// MARK: - 3. Permission policy

func testPermissions() {
    // System engine checks mic first, then speech recognition.
    check(VoicePermissionPolicy.evaluate(engine: .system, microphone: .notDetermined, speechRecognition: .notDetermined) == .requestMicrophone)
    check(VoicePermissionPolicy.evaluate(engine: .system, microphone: .denied, speechRecognition: .authorized) == .deny(.microphone))
    check(VoicePermissionPolicy.evaluate(engine: .system, microphone: .authorized, speechRecognition: .notDetermined) == .requestSpeechRecognition)
    check(VoicePermissionPolicy.evaluate(engine: .system, microphone: .authorized, speechRecognition: .denied) == .deny(.speechRecognition))
    check(VoicePermissionPolicy.evaluate(engine: .system, microphone: .authorized, speechRecognition: .authorized) == .grant)

    // SenseVoice engine checks ONLY microphone (never speech recognition).
    check(VoicePermissionPolicy.evaluate(engine: .senseVoice, microphone: .notDetermined, speechRecognition: .denied) == .requestMicrophone)
    check(VoicePermissionPolicy.evaluate(engine: .senseVoice, microphone: .denied, speechRecognition: .authorized) == .deny(.microphone))
    check(VoicePermissionPolicy.evaluate(engine: .senseVoice, microphone: .authorized, speechRecognition: .notDetermined) == .grant)
    check(VoicePermissionPolicy.evaluate(engine: .senseVoice, microphone: .authorized, speechRecognition: .denied) == .grant)

    check(VoicePermissionKind.microphone.systemSettingsURL.absoluteString.contains("Privacy_Microphone"))
    check(VoicePermissionKind.speechRecognition.systemSettingsURL.absoluteString.contains("Privacy_SpeechRecognition"))
}

// MARK: - 4. SystemVoiceStateMachine end rules & edge cases

func testSystemStateMachine() {
    var sm = SystemVoiceStateMachine()
    check(sm.view(now: 0).0.phase == .hidden)
    check(!sm.isActive)

    // Recognizer unavailable -> Failed, hides after 4 s.
    let unavail = sm.toggle(recognizerAvailable: false, now: 1.0)
    check(unavail.isEmpty)
    check(sm.view(now: 1.0).0.phase == .failed)
    check(sm.view(now: 4.9).0.phase == .failed)
    check(sm.view(now: 5.0).0.phase == .hidden)

    // Start -> partial updates -> 2 s pause -> endAudio -> Converting -> isFinal -> takeText once.
    let startActions = sm.toggle(recognizerAvailable: true, now: 10.0)
    let id1 = sm.currentDictationID
    check(startActions == [.startRecognition(id: id1)])
    check(sm.view(now: 10.0).0.phase == .listening)

    _ = sm.onPartialResult(id: id1, text: "我这边", isFinal: false, now: 10.5)
    check(sm.view(now: 12.0).0.phase == .listening) // 1.5 s after change: still listening
    _ = sm.onPartialResult(id: id1, text: "我这边大概七点", isFinal: false, now: 12.0)
    check(sm.view(now: 13.9).0.phase == .listening) // 1.9 s after last change: still listening
    let (vPause, pauseActions) = sm.view(now: 14.0) // 2.0 s after last change!
    check(vPause.phase == .converting)
    check(pauseActions == [.endAudio(id: id1)])

    // Toggle during Converting does nothing.
    check(sm.toggle(recognizerAvailable: true, now: 14.2).isEmpty)
    check(sm.view(now: 14.2).0.phase == .converting)

    // Stale older dictation ID is ignored.
    _ = sm.onPartialResult(id: id1 - 1, text: "stale", isFinal: true, now: 14.3)
    check(sm.view(now: 14.3).0.phase == .converting)

    // Final result arrives -> hidden, text handed out exactly once.
    _ = sm.onPartialResult(id: id1, text: "我这边大概七点到。", isFinal: true, now: 14.5)
    check(sm.view(now: 14.5).0.phase == .hidden)
    check(sm.takeText() == "我这边大概七点到。")
    check(sm.takeText() == nil, "takeText must return text once")

    // 6 s silence without text -> endAudio -> converting -> no-speech error -> hidden, no error bar, no text.
    _ = sm.toggle(recognizerAvailable: true, now: 20.0)
    let id2 = sm.currentDictationID
    check(sm.view(now: 25.9).0.phase == .listening)
    let (vSilence, silenceActions) = sm.view(now: 26.0)
    check(vSilence.phase == .converting)
    check(silenceActions == [.endAudio(id: id2)])
    _ = sm.onRecognitionError(id: id2, isNoSpeechOrCancel: true, now: 26.2)
    check(sm.view(now: 26.2).0.phase == .hidden)
    check(sm.takeText() == nil)

    // Converting 3 s timeout falls back to last partial text.
    _ = sm.toggle(recognizerAvailable: true, now: 30.0)
    let id3 = sm.currentDictationID
    _ = sm.onPartialResult(id: id3, text: "半截话", isFinal: false, now: 30.5)
    let toggleStop = sm.toggle(recognizerAvailable: true, now: 31.0)
    check(toggleStop == [.endAudio(id: id3)])
    check(sm.view(now: 33.9).0.phase == .converting)
    let (vTimeout, timeoutActions) = sm.view(now: 34.0)
    check(vTimeout.phase == .hidden)
    check(timeoutActions == [.cancelRecognition(id: id3)])
    check(sm.takeText() == "半截话")
    check(sm.takeText() == nil)

    // Cancel discards partial text and returns hidden.
    _ = sm.toggle(recognizerAvailable: true, now: 40.0)
    let id4 = sm.currentDictationID
    _ = sm.onPartialResult(id: id4, text: "丢弃", isFinal: false, now: 40.5)
    let cancelActions = sm.cancel()
    check(cancelActions == [.cancelRecognition(id: id4)])
    check(sm.view(now: 40.6).0.phase == .hidden)
    check(sm.takeText() == nil)

    // Device change: with text -> ends like a pause; without input device & no text -> NoMicrophone.
    _ = sm.toggle(recognizerAvailable: true, now: 50.0)
    let id5 = sm.currentDictationID
    _ = sm.onPartialResult(id: id5, text: "换设备", isFinal: false, now: 50.2)
    let devActions = sm.onDeviceChange(hasInputDevice: false, now: 50.5)
    check(devActions == [.endAudio(id: id5)])
    check(sm.view(now: 50.5).0.phase == .converting)
    _ = sm.cancel()

    _ = sm.toggle(recognizerAvailable: true, now: 60.0)
    let id6 = sm.currentDictationID
    let noMicActions = sm.onDeviceChange(hasInputDevice: false, now: 60.2)
    check(noMicActions == [.cancelRecognition(id: id6)])
    check(sm.view(now: 60.2).0.phase == .noMicrophone)
    sm.dismissError()
    check(sm.view(now: 60.3).0.phase == .hidden)
}

// MARK: - 5. VoiceSessionPolicy (Esc, password, focus, composition, helper missing, commit retry)

func testSessionPolicy() {
    var policy = VoiceSessionPolicy()
    let clientA = NSObject()
    let clientB = NSObject()
    let ownerA = VoiceSessionPolicy.Owner(clientID: ObjectIdentifier(clientA), hostPID: 100)

    // Missing helper -> voice does not exist -> shortcut passes through!
    check(policy.handleKeyDown(
        keyCode: UInt16(kVK_ANSI_R), isRepeat: false, isVoiceShortcut: true,
        isEscape: false, isSecureInput: false, voiceAvailable: false, activePhase: .hidden
    ) == .passThrough)
    check(!policy.handleKeyUp(keyCode: UInt16(kVK_ANSI_R)))

    // Password field -> shortcut does nothing!
    check(policy.handleKeyDown(
        keyCode: UInt16(kVK_ANSI_R), isRepeat: false, isVoiceShortcut: true,
        isEscape: false, isSecureInput: true, voiceAvailable: true, activePhase: .hidden
    ) == .passThrough)

    // Active dictation in password field -> cancels immediately!
    check(policy.handleKeyDown(
        keyCode: UInt16(kVK_ANSI_A), isRepeat: false, isVoiceShortcut: false,
        isEscape: false, isSecureInput: true, voiceAvailable: true, activePhase: .listening
    ) == .cancelVoice)

    // Voice shortcut press + repeat + release swallowed.
    check(policy.handleKeyDown(
        keyCode: UInt16(kVK_ANSI_R), isRepeat: false, isVoiceShortcut: true,
        isEscape: false, isSecureInput: false, voiceAvailable: true, activePhase: .hidden
    ) == .toggleVoice)
    check(policy.handleKeyDown(
        keyCode: UInt16(kVK_ANSI_R), isRepeat: true, isVoiceShortcut: true,
        isEscape: false, isSecureInput: false, voiceAvailable: true, activePhase: .listening
    ) == .swallow)
    check(policy.handleKeyUp(keyCode: UInt16(kVK_ANSI_R)), "voice shortcut keyUp must be swallowed")
    check(!policy.handleKeyUp(keyCode: UInt16(kVK_ANSI_R)), "subsequent unrelated keyUp not swallowed")

    // Esc during Listening/Converting cancels and swallows both press and release.
    check(policy.handleKeyDown(
        keyCode: UInt16(kVK_Escape), isRepeat: false, isVoiceShortcut: false,
        isEscape: true, isSecureInput: false, voiceAvailable: true, activePhase: .listening
    ) == .cancelVoice)
    check(policy.handleKeyUp(keyCode: UInt16(kVK_Escape)), "Esc keyUp after cancel must be swallowed")

    // Esc when hidden is untouched.
    check(policy.handleKeyDown(
        keyCode: UInt16(kVK_Escape), isRepeat: false, isVoiceShortcut: false,
        isEscape: true, isSecureInput: false, voiceAvailable: true, activePhase: .hidden
    ) == .passThrough)
    check(!policy.handleKeyUp(keyCode: UInt16(kVK_Escape)))

    // Esc or any key during error phase clears error and passes through.
    policy.setLocalError(.noModel, now: 10.0)
    check(policy.localError != nil)
    check(policy.handleKeyDown(
        keyCode: UInt16(kVK_Escape), isRepeat: false, isVoiceShortcut: false,
        isEscape: true, isSecureInput: false, voiceAvailable: true, activePhase: .noModel
    ) == .passThrough)
    check(policy.localError == nil)

    // Focus / client / PID change cancels session.
    policy.setOwner(ownerA)
    check(!policy.shouldCancelForContextChange(
        isActive: true, currentClientID: ObjectIdentifier(clientA), currentHostPID: 100, isSecureInput: false
    ))
    check(policy.shouldCancelForContextChange(
        isActive: false, currentClientID: ObjectIdentifier(clientA), currentHostPID: 100, isSecureInput: false
    ))
    check(policy.shouldCancelForContextChange(
        isActive: true, currentClientID: ObjectIdentifier(clientB), currentHostPID: 100, isSecureInput: false
    ))
    check(policy.shouldCancelForContextChange(
        isActive: true, currentClientID: ObjectIdentifier(clientA), currentHostPID: 200, isSecureInput: false
    ))
    check(policy.shouldCancelForContextChange(
        isActive: true, currentClientID: ObjectIdentifier(clientA), currentHostPID: 100, isSecureInput: true
    ))

    // Composition hides bar; finished text waits until composition closes.
    check(!VoiceSessionPolicy.shouldShowBar(phase: .listening, hasComposition: true))
    check(VoiceSessionPolicy.shouldShowBar(phase: .listening, hasComposition: false))

    policy.enqueuePendingCommit(text: "语音文本", now: 100.0)
    var committedComp = false
    var inserted: [String] = []
    _ = policy.processPendingCommit(
        now: 105.0,
        hasComposition: true,
        commitComposition: { committedComp = true },
        insertText: { inserted.append($0); return true }
    )
    check(!committedComp && inserted.isEmpty && policy.hasPendingCommit)

    // Composition closes at 106 s -> text written once immediately!
    let written = policy.processPendingCommit(
        now: 106.0,
        hasComposition: false,
        commitComposition: { committedComp = true },
        insertText: { inserted.append($0); return true }
    )
    check(written == "语音文本" && inserted == ["语音文本"] && !policy.hasPendingCommit)

    // Composition open > 10 s -> commits composition and writes text!
    policy.enqueuePendingCommit(text: "超时写入", now: 200.0)
    inserted.removeAll()
    committedComp = false
    _ = policy.processPendingCommit(
        now: 210.0,
        hasComposition: true,
        commitComposition: { committedComp = true },
        insertText: { inserted.append($0); return true }
    )
    check(committedComp && inserted == ["超时写入"] && !policy.hasPendingCommit)

    // Host refuses text -> retries up to 10 s, then drops.
    policy.enqueuePendingCommit(text: "重试文本", now: 300.0)
    var attempts = 0
    _ = policy.processPendingCommit(now: 302.0, hasComposition: false, commitComposition: {}, insertText: { _ in attempts += 1; return false })
    check(attempts == 1 && policy.hasPendingCommit)
    _ = policy.processPendingCommit(now: 305.0, hasComposition: false, commitComposition: {}, insertText: { _ in attempts += 1; return true })
    check(attempts == 2 && !policy.hasPendingCommit)

    policy.enqueuePendingCommit(text: "放弃文本", now: 400.0)
    _ = policy.processPendingCommit(now: 410.0, hasComposition: false, commitComposition: {}, insertText: { _ in false })
    check(!policy.hasPendingCommit, "refused text must be dropped after 10 s")
}

// MARK: - 6. Layout, placement, contrast, ink centering, and real rendering

func makeTheme(
    dark: Bool,
    cornerRadius: CGFloat = 15,
    backgroundImage: String? = nil,
    backgroundAlpha: Int = 255
) -> ImeTheme {
    var theme = ImeTheme.default
    theme.ui.effectiveColorScheme = dark ? .dark : .light
    theme.ui.colorScheme = dark ? .dark : .light
    theme.ui.accentColor = ThemeColor(red: 0, green: 122, blue: 255, alpha: 255)
    theme.panel.cornerRadius = cornerRadius
    theme.panel.borderWidth = 0.5
    theme.panel.material = .flat
    theme.panel.backgroundImage = backgroundImage
    theme.panel.backgroundGradient = nil
    theme.panel.highlightColor = nil
    theme.panel.shadow = true
    if dark {
        theme.panel.background = ThemeColor(red: 48, green: 48, blue: 48, alpha: backgroundAlpha)
        theme.panel.borderColor = ThemeColor(red: 5, green: 5, blue: 5, alpha: 255)
        theme.candidate.foreground = ThemeColor(red: 223, green: 223, blue: 223, alpha: 255)
        theme.panel.shadowStyle = ImeTheme.ShadowStyle(
            color: ThemeColor(red: 0, green: 0, blue: 0, alpha: 115),
            offsetY: 4, blurRadius: 16, margin: 22, contact: nil
        )
    } else {
        theme.panel.background = ThemeColor(red: 249, green: 249, blue: 249, alpha: backgroundAlpha)
        theme.panel.borderColor = ThemeColor(red: 177, green: 177, blue: 177, alpha: 255)
        theme.candidate.foreground = ThemeColor(red: 38, green: 38, blue: 38, alpha: 255)
        theme.panel.shadowStyle = ImeTheme.ShadowStyle(
            color: ThemeColor(red: 0, green: 0, blue: 0, alpha: 61),
            offsetY: 4, blurRadius: 16, margin: 22, contact: nil
        )
    }
    theme.font.size = 15
    theme.font.weight = .regular
    return theme
}

func testLayoutPlacementAndRendering() {
    let light = makeTheme(dark: false)
    let dark = makeTheme(dark: true)
    let bigCorner = makeTheme(dark: false, cornerRadius: 30)

    let measure: (String, CGFloat) -> NSSize = { text, size in
        VoiceBarLayoutEngine.measureSingleLineText(text, font: .systemFont(ofSize: size))
    }

    // Hidden returns nil.
    check(VoiceBarLayoutEngine.layout(theme: light, phase: .hidden, text: "", measureText: measure) == nil)

    // Corner radius clamped at half barHeight (19).
    let bigLayout = VoiceBarLayoutEngine.layout(theme: bigCorner, phase: .listening, text: "你好", measureText: measure)!
    checkNear(bigLayout.size.height, 38.0)
    checkNear(bigLayout.cornerRadius, 19.0, "cornerRadius must clamp to BAR_HEIGHT / 2")

    // Long text clamps to 420 and enables 26 px left fade.
    let longText = "对了，明天的会改到下午三点，地点不变，资料我晚上发到群里，记得提前看一下。"
    let longLayout = VoiceBarLayoutEngine.layout(theme: light, phase: .listening, text: longText, measureText: measure)!
    checkNear(longLayout.size.width, 420.0)
    check(longLayout.textOverflow)
    checkNear(longLayout.fadeLeftWidth, 26.0)

    // Short text has no fade.
    let shortLayout = VoiceBarLayoutEngine.layout(theme: light, phase: .listening, text: "你好", measureText: measure)!
    check(!shortLayout.textOverflow)
    checkNear(shortLayout.fadeLeftWidth, 0.0)
    check(shortLayout.size.width < 420.0)

    // Contrast guarantees >= 4.5:1 for text and button label.
    for theme in [light, dark] {
        let colors = VoiceBarLayoutEngine.resolveColors(theme: theme)
        check(VoiceBarLayoutEngine.contrastRatio(colors.effectiveBackground, colors.foreground) >= 4.5)
        check(VoiceBarLayoutEngine.contrastRatio(colors.buttonBackground, colors.buttonForeground) >= 4.5)
    }

    // Placement: 8 px below caret, flips above when near bottom, clamps X inside work area.
    let workArea = NSRect(x: 0, y: 0, width: 1440, height: 900)
    let barSize = NSSize(width: 200, height: 38)
    let pBelow = VoiceBarLayoutEngine.place(caret: NSRect(x: 300, y: 500, width: 2, height: 20), barSize: barSize, workArea: workArea)
    checkNear(pBelow.x, 300)
    checkNear(pBelow.y, 500 - 8 - 38)

    let pAbove = VoiceBarLayoutEngine.place(caret: NSRect(x: 300, y: 20, width: 2, height: 20), barSize: barSize, workArea: workArea)
    checkNear(pAbove.y, 40 + 8)

    let pClamped = VoiceBarLayoutEngine.place(caret: NSRect(x: 1380, y: 500, width: 2, height: 20), barSize: barSize, workArea: workArea)
    checkNear(pClamped.x, 1440 - 200)

    // Reduced motion level bar heights are constant 10 px.
    let reduced = VoiceBarLayoutEngine.levelBarHeights(level: 0.9, timeSeconds: 0.3, reduceMotion: true)
    check(reduced == [10, 10, 10, 10])

    // Ink centering places "中" ink midpoint at boxHeight / 2 (within 1 px rounding).
    let font = NSFont.systemFont(ofSize: 15)
    let baselineY = VoiceBarLayoutEngine.inkCenteredBaselineY(font: font, inHeight: 38)
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: "中", attributes: [.font: font]))
    let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
    let visualCenter = baselineY + ink.origin.y + ink.height * 0.5
    check(abs(visualCenter - 19.0) <= 1.0, "ink center \(visualCenter) should be near 19.0")

    // Real VoiceBarPanel offscreen render succeeds at 2x for all states.
    _ = NSApplication.shared
    let panel = VoiceBarPanel()
    let states: [VoiceView] = [
        VoiceView(epoch: 1, dictation: 1, phase: .listening, text: "", level: 0.5),
        VoiceView(epoch: 2, dictation: 1, phase: .listening, text: "我这边大概七点", level: 0.7),
        VoiceView(epoch: 3, dictation: 1, phase: .listening, text: longText, level: 0.8),
        VoiceView(epoch: 4, dictation: 1, phase: .converting, text: "我这边大概七点到", level: 0),
        VoiceView(epoch: 5, dictation: 1, phase: .noPermission, text: "", level: 0),
        VoiceView(epoch: 6, dictation: 1, phase: .noModel, text: "", level: 0),
        VoiceView(epoch: 7, dictation: 1, phase: .noMicrophone, text: "", level: 0),
        VoiceView(epoch: 8, dictation: 1, phase: .failed, text: "", level: 0),
    ]
    for state in states {
        let img = panel.renderSnapshotImage(view: state, theme: light, timeSeconds: 0.25, reduceMotion: false, scale: 2.0)
        check(img != nil && img!.width > 40 && img!.height > 60, "renderSnapshotImage failed for \(state.phase)")
    }

    // Optional: render full 2x contact sheet when requested by env var.
    if let outDir = ProcessInfo.processInfo.environment["KEYTAO_VOICE_CONTACT_SHEET_DIR"], !outDir.isEmpty {
        renderContactSheet(panel: panel, outputDir: outDir, states: states)
    }
}

func writeDemoBackgroundImage(to url: URL, dark: Bool) {
    let w = 420, h = 120
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx
    let cg = ctx.cgContext
    let colors: [CGColor] = dark
        ? [
            NSColor(srgbRed: 0.11, green: 0.15, blue: 0.24, alpha: 1).cgColor,
            NSColor(srgbRed: 0.16, green: 0.14, blue: 0.27, alpha: 1).cgColor,
            NSColor(srgbRed: 0.10, green: 0.20, blue: 0.24, alpha: 1).cgColor,
        ]
        : [
            NSColor(srgbRed: 0.78, green: 0.86, blue: 0.96, alpha: 1).cgColor,
            NSColor(srgbRed: 0.90, green: 0.84, blue: 0.95, alpha: 1).cgColor,
            NSColor(srgbRed: 0.80, green: 0.92, blue: 0.91, alpha: 1).cgColor,
        ]
    let grad = CGGradient(
        colorsSpace: ThemeColor.srgbColorSpace,
        colors: colors as CFArray,
        locations: [0, 0.5, 1]
    )!
    cg.drawLinearGradient(grad, start: CGPoint(x: 0, y: 0), end: CGPoint(x: w, y: h), options: [])
    // Soft mountain ridge silhouette so image texture is unmistakable behind text.
    let ridgeColor = dark
        ? NSColor(srgbRed: 0.36, green: 0.56, blue: 0.84, alpha: 0.30).cgColor
        : NSColor(srgbRed: 0.36, green: 0.52, blue: 0.74, alpha: 0.28).cgColor
    cg.setFillColor(ridgeColor)
    let ridge = CGMutablePath()
    ridge.move(to: CGPoint(x: 0, y: 0))
    ridge.addLine(to: CGPoint(x: 0, y: 45))
    ridge.addCurve(to: CGPoint(x: 220, y: 65), control1: CGPoint(x: 80, y: 95), control2: CGPoint(x: 150, y: 30))
    ridge.addCurve(to: CGPoint(x: 420, y: 40), control1: CGPoint(x: 290, y: 95), control2: CGPoint(x: 360, y: 55))
    ridge.addLine(to: CGPoint(x: 420, y: 0))
    ridge.closeSubpath()
    cg.addPath(ridge)
    cg.fillPath()
    NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!.write(to: url)
}

func renderContactSheet(panel: VoiceBarPanel, outputDir: String, states: [VoiceView]) {
    let dirURL = URL(fileURLWithPath: outputDir, isDirectory: true)
    try! FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

    // Create temporary light/dark background PNGs inside ImeThemeManager's temp theme directory.
    let bgDir = ImeThemeManager.shared.backgroundsDirectory
    try! FileManager.default.createDirectory(at: bgDir, withIntermediateDirectories: true)
    let lightImgID = "ink-mist"
    let darkImgID = "tidal-blue"
    writeDemoBackgroundImage(to: bgDir.appendingPathComponent("\(lightImgID).png"), dark: false)
    writeDemoBackgroundImage(to: bgDir.appendingPathComponent("\(darkImgID).png"), dark: true)

    let stateLabels = [
        "1. 听（无字）",
        "2. 听（短字）",
        "3. 听（长字左淡出）",
        "4. 转换中",
        "5. 无权限",
        "6. 无模型",
        "7. 无麦克风",
        "8. 识别失败",
    ]

    let themes: [(String, Bool, ImeTheme)] = [
        ("macOS 默认 · 浅色", false, makeTheme(dark: false, cornerRadius: 15)),
        ("macOS 默认 · 深色", true, makeTheme(dark: true, cornerRadius: 15)),
        ("背景图主题 · 浅色", false, makeTheme(dark: false, cornerRadius: 14, backgroundImage: lightImgID, backgroundAlpha: 225)),
        ("背景图主题 · 深色", true, makeTheme(dark: true, cornerRadius: 14, backgroundImage: darkImgID, backgroundAlpha: 225)),
        ("大圆角主题 · 浅色", false, makeTheme(dark: false, cornerRadius: 28)),
        ("大圆角主题 · 深色", true, makeTheme(dark: true, cornerRadius: 28)),
    ]

    // Contact sheet at most 1600 px wide (2x Retina = 800 pt logical width).
    // Row layout keeps every pill at exact 1:1 scale (long text gets its own full row).
    let scale: CGFloat = 2.0
    let sheetLogicalW: CGFloat = 800
    let marginX: CGFloat = 16
    let innerW: CGFloat = sheetLogicalW - marginX * 2 - 24
    let halfColW: CGFloat = (innerW - 12) * 0.5
    let rowH: CGFloat = 96
    let sectionHeaderH: CGFloat = 34
    let sectionGap: CGFloat = 14
    let rowGroups: [[Int]] = [[0, 1], [2], [3, 4], [5, 6], [7]]
    let sectionH = sectionHeaderH + CGFloat(rowGroups.count) * rowH + 10
    let totalLogicalH = 24 + CGFloat(themes.count) * (sectionH + sectionGap)

    let pixelW = Int(sheetLogicalW * scale)
    let pixelH = Int(totalLogicalH * scale)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixelW, pixelsHigh: pixelH,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    ) else {
        fail("Failed to create contact sheet bitmap")
    }
    rep.size = NSSize(width: sheetLogicalW, height: totalLogicalH)

    NSGraphicsContext.saveGraphicsState()
    let nsCtx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = nsCtx
    let cg = nsCtx.cgContext

    cg.setFillColor(NSColor(srgbRed: 0.93, green: 0.94, blue: 0.96, alpha: 1).cgColor)
    cg.fill(CGRect(x: 0, y: 0, width: sheetLogicalW, height: totalLogicalH))

    var cursorTop = totalLogicalH - 12
    for (title, isDark, theme) in themes {
        let cardBottom = cursorTop - sectionH
        let cardRect = CGRect(x: marginX, y: cardBottom, width: sheetLogicalW - marginX * 2, height: sectionH)
        let cardBg = isDark
            ? NSColor(srgbRed: 0.09, green: 0.10, blue: 0.13, alpha: 1)
            : NSColor(srgbRed: 0.91, green: 0.93, blue: 0.96, alpha: 1)
        cg.setFillColor(cardBg.cgColor)
        cg.addPath(CGPath(roundedRect: cardRect, cornerWidth: 12, cornerHeight: 12, transform: nil))
        cg.fillPath()

        let titleColor = isDark ? NSColor(white: 0.92, alpha: 1) : NSColor(white: 0.14, alpha: 1)
        let titleAttr = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: titleColor,
        ])
        let titleLine = CTLineCreateWithAttributedString(titleAttr)
        cg.textMatrix = .identity
        cg.textPosition = CGPoint(x: cardRect.minX + 14, y: cardRect.maxY - 22)
        CTLineDraw(titleLine, cg)

        let labelColor = isDark ? NSColor(white: 0.70, alpha: 1) : NSColor(white: 0.35, alpha: 1)
        let labelFont = NSFont.systemFont(ofSize: 11)

        for (rowIdx, indices) in rowGroups.enumerated() {
            let cellTop = cardRect.maxY - sectionHeaderH - CGFloat(rowIdx) * rowH
            for (slotIdx, stateIdx) in indices.enumerated() {
                let cellX = cardRect.minX + 12 + CGFloat(slotIdx) * (halfColW + 12)
                let lblLine = CTLineCreateWithAttributedString(NSAttributedString(
                    string: stateLabels[stateIdx],
                    attributes: [.font: labelFont, .foregroundColor: labelColor]
                ))
                cg.textMatrix = .identity
                cg.textPosition = CGPoint(x: cellX + 4, y: cellTop - 13)
                CTLineDraw(lblLine, cg)

                if let snap = panel.renderSnapshotImage(view: states[stateIdx], theme: theme, timeSeconds: 0.22, reduceMotion: false, scale: scale) {
                    let snapW = CGFloat(snap.width) / scale
                    let snapH = CGFloat(snap.height) / scale
                    let drawRect = CGRect(
                        x: cellX + 4,
                        y: cellTop - 14 - snapH,
                        width: snapW,
                        height: snapH
                    )
                    cg.draw(snap, in: drawRect)
                }
            }
        }
        cursorTop = cardBottom - sectionGap
    }
    NSGraphicsContext.restoreGraphicsState()

    let outFile = dirURL.appendingPathComponent("contact-sheet.png")
    try! rep.representation(using: .png, properties: [:])!.write(to: outFile)
    print("Wrote contact sheet: \(outFile.path) (\(pixelW)x\(pixelH))")
}

// MARK: - Main

testRustConstantsMirror()
testShortcutsAndEngineSettings()
testPermissions()
testSystemStateMachine()
testSessionPolicy()
testLayoutPlacementAndRendering()
print("macOS voice tests passed")
