import AppKit
import AudioToolbox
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

@_cdecl("keytao_voice_new")
func stubVoiceNew(_: UnsafePointer<CChar>?) -> UnsafeMutableRawPointer? { nil }

@_cdecl("keytao_voice_free")
func stubVoiceFree(_: UnsafeMutableRawPointer?) {}

@_cdecl("keytao_voice_toggle")
func stubVoiceToggle(_: UnsafeMutableRawPointer?) {}

@_cdecl("keytao_voice_push")
func stubVoicePush(_: UnsafeMutableRawPointer?, _: UnsafePointer<Int16>?, _: UInt) {}

@_cdecl("keytao_voice_cancel")
func stubVoiceCancel(_: UnsafeMutableRawPointer?) {}

@_cdecl("keytao_voice_view_json")
func stubVoiceViewJSON(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? { nil }

@_cdecl("keytao_voice_take_text")
func stubVoiceTakeText(_: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? { nil }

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

    // Server-backed recognizer (onDevice == false) ends like a pause at 55 s.
    _ = sm.toggle(recognizerAvailable: true, onDevice: false, now: 100.0)
    let id7 = sm.currentDictationID
    _ = sm.onPartialResult(id: id7, text: "持续说话", isFinal: false, now: 154.0)
    check(sm.view(now: 154.9).0.phase == .listening)
    let (vLimit, limitActions) = sm.view(now: 155.0)
    check(vLimit.phase == .converting)
    check(limitActions == [.endAudio(id: id7)])
    _ = sm.onPartialResult(id: id7, text: "持续说话到55秒", isFinal: true, now: 155.2)
    check(sm.takeText() == "持续说话到55秒")

    // On-device recognizer does NOT stop at 55 s while speech continues.
    _ = sm.toggle(recognizerAvailable: true, onDevice: true, now: 200.0)
    let id8 = sm.currentDictationID
    _ = sm.onPartialResult(id: id8, text: "本地一直说", isFinal: false, now: 254.5)
    check(sm.view(now: 255.5).0.phase == .listening)
    _ = sm.cancel()

    // Rule 9: mid-listening error with partial text delivers that text instead of Failed.
    _ = sm.toggle(recognizerAvailable: true, onDevice: false, now: 300.0)
    let id9 = sm.currentDictationID
    _ = sm.onPartialResult(id: id9, text: "第58秒的话", isFinal: false, now: 310.0)
    _ = sm.onRecognitionError(id: id9, isNoSpeechOrCancel: false, now: 311.0)
    check(sm.view(now: 311.0).0.phase == .hidden)
    check(sm.takeText() == "第58秒的话")

    // Rule 9 + 10: recorder error delivers partial text, or shows error when empty.
    _ = sm.toggle(recognizerAvailable: true, now: 400.0)
    let id10 = sm.currentDictationID
    _ = sm.onPartialResult(id: id10, text: "已有半句", isFinal: false, now: 401.0)
    let recErrWithText = sm.onRecorderError(hasInputDevice: true, now: 401.5)
    check(recErrWithText == [.cancelRecognition(id: id10)])
    check(sm.view(now: 401.5).0.phase == .hidden)
    check(sm.takeText() == "已有半句")

    _ = sm.toggle(recognizerAvailable: true, now: 410.0)
    let id11 = sm.currentDictationID
    let recErrEmpty = sm.onRecorderError(hasInputDevice: true, now: 411.0)
    check(recErrEmpty == [.cancelRecognition(id: id11)])
    check(sm.view(now: 411.0).0.phase == .failed)
    check(sm.takeText() == nil)
    sm.dismissError()

    // Rule 6: unconsumed completedText survives a quick new toggle().
    _ = sm.toggle(recognizerAvailable: true, now: 500.0)
    let id12 = sm.currentDictationID
    _ = sm.onPartialResult(id: id12, text: "第一段话", isFinal: true, now: 501.0)
    _ = sm.toggle(recognizerAvailable: true, now: 501.02)
    check(sm.takeText() == "第一段话", "quick re-toggle must not wipe unconsumed completedText")
    _ = sm.cancel()
}

// MARK: - 5. VoiceSessionPolicy (Rules 1-5: pure value API, strong owner, 300 ms unknown, swallowed keys)

func testSessionPolicy() {
    var policy = VoiceSessionPolicy()
    let clientA = NSObject()
    let clientB = NSObject()
    let ownerA = VoiceSessionPolicy.Owner(client: clientA, hostPID: 100)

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

    // Rule 5: Esc cancel + resetSession() MUST keep Esc in swallowedKeyCodes for repeats & keyUp.
    check(policy.handleKeyDown(
        keyCode: UInt16(kVK_Escape), isRepeat: false, isVoiceShortcut: false,
        isEscape: true, isSecureInput: false, voiceAvailable: true, activePhase: .listening
    ) == .cancelVoice)
    policy.resetSession()
    check(policy.handleKeyDown(
        keyCode: UInt16(kVK_Escape), isRepeat: true, isVoiceShortcut: false,
        isEscape: true, isSecureInput: false, voiceAvailable: true, activePhase: .hidden
    ) == .swallow, "held Esc repeat after cancel must be swallowed")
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

    // Rule 3: focus / client / PID / secure input change cancels immediately; nil client waits 300 ms.
    policy.setOwner(ownerA)
    check(policy.evaluateContext(
        now: 1.0, isActive: true, currentClient: clientA, currentHostPID: 100, isSecureInput: false
    ) == .valid)
    check(policy.evaluateContext(
        now: 1.1, isActive: false, currentClient: clientA, currentHostPID: 100, isSecureInput: false
    ) == .cancel)
    check(policy.evaluateContext(
        now: 1.2, isActive: true, currentClient: clientB, currentHostPID: 100, isSecureInput: false
    ) == .cancel)
    check(policy.evaluateContext(
        now: 1.3, isActive: true, currentClient: clientA, currentHostPID: 200, isSecureInput: false
    ) == .cancel)
    check(policy.evaluateContext(
        now: 1.4, isActive: true, currentClient: clientA, currentHostPID: 100, isSecureInput: true
    ) == .cancel)

    // Temporarily unknown client waits up to 300 ms, then cancels.
    check(policy.evaluateContext(
        now: 2.0, isActive: true, currentClient: nil, currentHostPID: 100, isSecureInput: false
    ) == .unknownFieldWait)
    check(policy.evaluateContext(
        now: 2.25, isActive: true, currentClient: nil, currentHostPID: 100, isSecureInput: false
    ) == .unknownFieldWait)
    check(policy.evaluateContext(
        now: 2.30, isActive: true, currentClient: nil, currentHostPID: 100, isSecureInput: false
    ) == .cancel)

    // Composition hides bar; starting shows loader bar; finished text uses two-step pure actions (Rule 1 & 2).
    check(!VoiceSessionPolicy.shouldShowBar(phase: .hidden, hasComposition: false))
    check(VoiceSessionPolicy.shouldShowBar(phase: .starting, hasComposition: false))
    check(!VoiceSessionPolicy.shouldShowBar(phase: .starting, hasComposition: true))
    check(!VoiceSessionPolicy.shouldShowBar(phase: .listening, hasComposition: true))
    check(VoiceSessionPolicy.shouldShowBar(phase: .listening, hasComposition: false))

    // Starting phase key handling: Esc cancels and is swallowed; secure input cancels; ordinary keys pass through.
    check(policy.handleKeyDown(
        keyCode: UInt16(kVK_Escape), isRepeat: false, isVoiceShortcut: false,
        isEscape: true, isSecureInput: false, voiceAvailable: true, activePhase: .starting
    ) == .cancelVoice)
    check(policy.handleKeyUp(keyCode: UInt16(kVK_Escape)), "Esc in starting must be swallowed")
    check(policy.handleKeyDown(
        keyCode: UInt16(kVK_ANSI_A), isRepeat: false, isVoiceShortcut: false,
        isEscape: false, isSecureInput: true, voiceAvailable: true, activePhase: .starting
    ) == .cancelVoice)
    check(policy.handleKeyDown(
        keyCode: UInt16(kVK_ANSI_A), isRepeat: false, isVoiceShortcut: false,
        isEscape: false, isSecureInput: false, voiceAvailable: true, activePhase: .starting
    ) == .passThrough)

    policy.enqueuePendingCommit(text: "语音文本", now: 100.0)
    check(policy.nextPendingCommitAction(now: 105.0, hasComposition: true, canWriteField: true) == .none)
    let action1 = policy.nextPendingCommitAction(now: 106.0, hasComposition: false, canWriteField: true)
    guard case let .writeText(pending1) = action1, pending1.text == "语音文本" else {
        fail("expected .writeText(语音文本), got \(action1)")
    }
    check(!policy.hasPendingCommit, "nextPendingCommitAction must take pendingCommit OUT before insertText")

    // Rule 1a + 1b: composition open 10 s -> commits composition alone; 10 s refusal retry starts at FIRST write try!
    policy.enqueuePendingCommit(text: "超时后重试", now: 200.0)
    check(policy.nextPendingCommitAction(now: 209.9, hasComposition: true, canWriteField: true) == .none)
    check(policy.nextPendingCommitAction(now: 210.0, hasComposition: true, canWriteField: true) == .commitComposition)
    check(policy.hasPendingCommit, "step (a) must not clear voice text")
    // Composition closed at 210.1 -> first write attempt starts 10 s refusal clock at 210.1!
    guard case let .writeText(try1) = policy.nextPendingCommitAction(now: 210.1, hasComposition: false, canWriteField: true),
          try1.text == "超时后重试" else {
        fail("expected first writeText try")
    }
    check(!policy.hasPendingCommit, "pendingCommit must be empty while write is in flight")
    check(policy.restoreRefusedPendingCommit(try1, now: 210.1), "first refusal after 10 s composition wait must be restored")
    check(policy.hasPendingCommit)
    guard case let .writeText(try2) = policy.nextPendingCommitAction(now: 219.9, hasComposition: false, canWriteField: true),
          try2.text == "超时后重试" else {
        fail("expected retry within 10 s")
    }
    check(policy.restoreRefusedPendingCommit(try2, now: 219.9))
    check(policy.hasPendingCommit)
    guard case let .writeText(try3) = policy.nextPendingCommitAction(now: 220.1, hasComposition: false, canWriteField: true),
          try3.text == "超时后重试" else {
        fail("expected final retry at 10 s")
    }
    check(!policy.restoreRefusedPendingCommit(try3, now: 220.1), "refused voice text must be dropped 10 s after FIRST write try")
    check(!policy.hasPendingCommit)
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

    // Hidden returns nil; starting renders loader icon with no text.
    check(VoiceBarLayoutEngine.layout(theme: light, phase: .hidden, text: "", measureText: measure) == nil)
    if let startingLayout = VoiceBarLayoutEngine.layout(theme: light, phase: .starting, text: "ignored", measureText: measure) {
        check(startingLayout.icon == .loader)
        check(startingLayout.text == nil)
        check(!startingLayout.showsLevelBars)
    } else {
        fail("starting phase must render loader bar")
    }
    check(VoiceBarErrorSpec.forPhase(.starting) == nil)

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

    // Real VoiceBarPanel offscreen render returns nil for hidden/starting and succeeds at 2x for all visible states.
    _ = NSApplication.shared
    let panel = VoiceBarPanel()
    check(panel.renderSnapshotImage(view: VoiceView(epoch: 0, dictation: 1, phase: .starting, text: "", level: 0), theme: light) != nil)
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

    // Fast-path check: changing a secondary theme attribute (cornerRadius/border/shadow/font family)
    // while .listening must NOT reuse stale chrome.
    var themeA = light
    themeA.panel.cornerRadius = 4.0
    themeA.panel.borderWidth = 0.5
    var themeB = light
    themeB.panel.cornerRadius = 18.0
    themeB.panel.borderWidth = 3.0
    let caret = NSRect(x: 200, y: 200, width: 2, height: 18)
    let listening1 = VoiceView(epoch: 10, dictation: 2, phase: .listening, text: "测试", level: 0.3)
    let listening2 = VoiceView(epoch: 11, dictation: 2, phase: .listening, text: "测试", level: 0.6)
    panel.update(view: listening1, theme: themeA, windowLevel: .popUpMenu, near: caret, reduceMotion: true)
    let radiusA = panel.contentView?.subviews.last?.layer?.cornerRadius ?? -1
    panel.update(view: listening2, theme: themeB, windowLevel: .popUpMenu, near: caret, reduceMotion: true)
    let radiusB = panel.contentView?.subviews.last?.layer?.cornerRadius ?? -1
    panel.hide(animated: false)
    check(abs(radiusA - 4.0) < 0.01 && abs(radiusB - 18.0) < 0.01,
          "secondary theme attribute change while listening must update panel chrome (radiusA=\(radiusA), radiusB=\(radiusB))")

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

// MARK: - 7. VoiceAudioRecorder (AudioQueue) tests with FakeAudioQueueDriver

final class FakeAudioQueueSession: AudioQueueSessionHandle {
    var startStatus: OSStatus = noErr
    var startCalls = 0
    var disposeCalls = 0
    var onDispose: (() -> Void)?

    let onBuffer: (UnsafeBufferPointer<Int16>) -> Void
    let onEnqueueError: (OSStatus) -> Void
    let onQueueStopped: () -> Void
    let onDefaultDeviceChanged: () -> Void

    init(
        startStatus: OSStatus = noErr,
        onBuffer: @escaping (UnsafeBufferPointer<Int16>) -> Void,
        onEnqueueError: @escaping (OSStatus) -> Void,
        onQueueStopped: @escaping () -> Void,
        onDefaultDeviceChanged: @escaping () -> Void
    ) {
        self.startStatus = startStatus
        self.onBuffer = onBuffer
        self.onEnqueueError = onEnqueueError
        self.onQueueStopped = onQueueStopped
        self.onDefaultDeviceChanged = onDefaultDeviceChanged
    }

    func start() -> OSStatus {
        startCalls += 1
        return startStatus
    }

    func stopAndDispose() {
        disposeCalls += 1
        onDispose?()
    }

    func emit(_ samples: [Int16]) {
        samples.withUnsafeBufferPointer { onBuffer($0) }
    }
}

final class FakeAudioQueueDriver: AudioQueueDriver {
    var hasDevice = true
    var createStatus: OSStatus = noErr
    var nextStartStatus: OSStatus = noErr
    var createdSessions: [FakeAudioQueueSession] = []
    var lastFormat: AudioStreamBasicDescription?
    var lastBufferByteSize: UInt32 = 0
    var lastBufferCount: Int = 0

    func hasDefaultInputDevice() -> Bool { hasDevice }

    func createInputQueue(
        format: AudioStreamBasicDescription,
        bufferByteSize: UInt32,
        bufferCount: Int,
        onBuffer: @escaping (UnsafeBufferPointer<Int16>) -> Void,
        onEnqueueError: @escaping (OSStatus) -> Void,
        onQueueStopped: @escaping () -> Void,
        onDefaultDeviceChanged: @escaping () -> Void
    ) -> (handle: AudioQueueSessionHandle?, status: OSStatus) {
        lastFormat = format
        lastBufferByteSize = bufferByteSize
        lastBufferCount = bufferCount
        guard createStatus == noErr else {
            return (nil, createStatus)
        }
        let session = FakeAudioQueueSession(
            startStatus: nextStartStatus,
            onBuffer: onBuffer,
            onEnqueueError: onEnqueueError,
            onQueueStopped: onQueueStopped,
            onDefaultDeviceChanged: onDefaultDeviceChanged
        )
        createdSessions.append(session)
        return (session, noErr)
    }
}

func testVoiceAudioRecorder() {
    var now: TimeInterval = 100.0
    let driver = FakeAudioQueueDriver()
    let audioQueue = DispatchQueue(label: "test.voice.audio.recorder")
    let recorder = VoiceAudioRecorder(
        driver: driver,
        clock: { now },
        dispatchCallback: { $0() },
        queue: audioQueue
    )

    // 1. Non-zero AudioQueueNewInput status -> .failed when device exists, .noMicrophone when absent.
    driver.createStatus = -50
    var startResult: VoiceAudioRecorder.StartResult?
    recorder.start(token: 1, now: now, onAudio: { _, _, _ in }, onEnded: { _, _ in }) { _, res in
        startResult = res
    }
    audioQueue.sync {}
    check(startResult == .failed, "non-zero create status must report .failed")

    driver.hasDevice = false
    startResult = nil
    recorder.start(token: 2, now: now, onAudio: { _, _, _ in }, onEnded: { _, _ in }) { _, res in
        startResult = res
    }
    audioQueue.sync {}
    check(startResult == .noMicrophone, "missing default input device must report .noMicrophone")

    // 2. Non-zero AudioQueueStart status disposes session cleanly and reports .failed.
    driver.hasDevice = true
    driver.createStatus = noErr
    driver.nextStartStatus = -66681
    startResult = nil
    recorder.start(token: 3, now: now, onAudio: { _, _, _ in }, onEnded: { _, _ in }) { _, res in
        startResult = res
    }
    audioQueue.sync {}
    check(startResult == .failed, "non-zero AudioQueueStart status must report .failed")
    check(driver.createdSessions.last?.disposeCalls == 1, "failed start must dispose AudioQueue")

    // 3. Normal 50 ms 16 kHz mono 16-bit buffer delivery, then enqueue error -> ends recording.
    driver.nextStartStatus = noErr
    var receivedSamples: [Int16] = []
    var receivedToken: UInt64 = 0
    var endedEvents: [(UInt64, VoiceRecorderEndReason)] = []
    recorder.start(
        token: 4,
        now: now,
        onAudio: { tok, buf, _ in
            receivedToken = tok
            receivedSamples.append(contentsOf: buf)
        },
        onEnded: { tok, reason in
            endedEvents.append((tok, reason))
        },
        completion: { _, res in
            startResult = res
        }
    )
    audioQueue.sync {}
    check(startResult == .started)
    check(driver.lastFormat?.mSampleRate == 16_000)
    check(driver.lastFormat?.mChannelsPerFrame == 1)
    check(driver.lastFormat?.mBitsPerChannel == 16)
    check(driver.lastBufferByteSize == 1600, "50 ms @ 16 kHz 16-bit mono = 1600 bytes")
    check(driver.lastBufferCount == 4)

    let session4 = driver.createdSessions.last!
    session4.emit([100, -200, 300])
    check(receivedToken == 4 && receivedSamples == [100, -200, 300])
    session4.onEnqueueError(-66632)
    audioQueue.sync {}
    check(session4.disposeCalls == 1, "enqueue error must dispose queue")
    check(endedEvents.count == 1 && endedEvents[0].0 == 4 && endedEvents[0].1 == .error(hasInputDevice: true))

    // 4. Stopped queue (kAudioQueueProperty_IsRunning == 0) ends recording with error.
    endedEvents.removeAll()
    recorder.start(token: 5, now: now, onAudio: { _, _, _ in }, onEnded: { tok, reason in
        endedEvents.append((tok, reason))
    }, completion: { _, _ in })
    audioQueue.sync {}
    let session5 = driver.createdSessions.last!
    session5.onQueueStopped()
    audioQueue.sync {}
    check(session5.disposeCalls == 1)
    check(endedEvents.count == 1 && endedEvents[0].0 == 5 && endedEvents[0].1 == .error(hasInputDevice: true))

    // 5. No buffer for 1 s ends recording with noDataTimeout (Rule 10).
    endedEvents.removeAll()
    now = 200.0
    recorder.start(token: 6, now: now, onAudio: { _, _, _ in }, onEnded: { tok, reason in
        endedEvents.append((tok, reason))
    }, completion: { _, _ in })
    audioQueue.sync {}
    let session6 = driver.createdSessions.last!
    now = 200.9
    recorder.tick(now: now)
    audioQueue.sync {}
    check(endedEvents.isEmpty, "must not time out before 1.0 s")
    now = 201.0
    recorder.tick(now: now)
    audioQueue.sync {}
    check(session6.disposeCalls == 1)
    check(endedEvents.count == 1 && endedEvents[0].0 == 6 && endedEvents[0].1 == .noDataTimeout(hasInputDevice: true))

    // 6. Default device change ends recording as deviceChanged with NO restart.
    endedEvents.removeAll()
    let sessionsBefore = driver.createdSessions.count
    recorder.start(token: 7, now: now, onAudio: { _, _, _ in }, onEnded: { tok, reason in
        endedEvents.append((tok, reason))
    }, completion: { _, _ in })
    audioQueue.sync {}
    check(driver.createdSessions.count == sessionsBefore + 1)
    let session7 = driver.createdSessions.last!
    session7.onDefaultDeviceChanged()
    audioQueue.sync {}
    check(session7.disposeCalls == 1)
    check(driver.createdSessions.count == sessionsBefore + 1, "device change must NOT restart queue")
    check(endedEvents.count == 1 && endedEvents[0].0 == 7 && endedEvents[0].1 == .deviceChanged(hasInputDevice: true))

    // 7. Stop is synchronous for "no more samples arrive" AND retains recorder strongly until disposed on audio queue!
    let dropDriver = FakeAudioQueueDriver()
    let dropQueueKey = DispatchSpecificKey<UInt8>()
    let dropQueue = DispatchQueue(label: "test.voice.audio.drop")
    dropQueue.setSpecific(key: dropQueueKey, value: 1)
    var ephemeral: VoiceAudioRecorder? = VoiceAudioRecorder(
        driver: dropDriver,
        clock: { now },
        dispatchCallback: { $0() },
        queue: dropQueue
    )
    weak let weakEphemeral = ephemeral
    var samplesAfterStop = 0
    ephemeral!.start(
        token: 8,
        now: now,
        onAudio: { _, _, _ in samplesAfterStop += 1 },
        onEnded: { _, _ in },
        completion: { _, _ in }
    )
    dropQueue.sync {}
    let session8 = dropDriver.createdSessions.last!
    let gate = DispatchSemaphore(value: 0)
    let disposedSem = DispatchSemaphore(value: 0)
    var disposedOnAudioQueue = false
    session8.onDispose = {
        disposedOnAudioQueue = (DispatchQueue.getSpecific(key: dropQueueKey) == 1)
        disposedSem.signal()
    }
    // Block dropQueue briefly so we can verify `ephemeral` stays retained until disposal finishes.
    dropQueue.async { _ = gate.wait(timeout: .now() + 2.0) }
    ephemeral!.stop(waitUntilDisposed: false)
    ephemeral = nil // Drop caller's strong reference immediately (Finding 6)!
    session8.emit([500, 600])
    check(samplesAfterStop == 0, "stop() must synchronously prevent any further samples from arriving")
    check(weakEphemeral != nil, "stop() must retain recorder strongly until AudioQueue disposal completes")
    gate.signal()
    check(disposedSem.wait(timeout: .now() + 2.0) == .success, "stop() must dispose AudioQueue")
    check(disposedOnAudioQueue, "AudioQueue disposal must happen on audio queue, not synchronously in deinit")
    check(session8.disposeCalls == 1)
}

// MARK: - 8. Engines & VoiceHelperLocator tests

final class FakeSpeechTaskHandle: SpeechRecognitionTaskHandle {
    let id: UInt64
    var appendedSamples: [Int16] = []
    var endAudioCalls = 0
    var cancelCalls = 0
    var onAppend: (([Int16]) -> Void)?
    var onEndAudio: (() -> Void)?
    let onResult: (UInt64, String, Bool) -> Void
    let onError: (UInt64, Bool) -> Void

    init(
        id: UInt64,
        onResult: @escaping (UInt64, String, Bool) -> Void,
        onError: @escaping (UInt64, Bool) -> Void
    ) {
        self.id = id
        self.onResult = onResult
        self.onError = onError
    }

    func append(samples: UnsafeBufferPointer<Int16>) {
        let copy = Array(samples)
        appendedSamples.append(contentsOf: copy)
        onAppend?(copy)
    }

    func endAudio() {
        endAudioCalls += 1
        onEndAudio?()
    }
    func cancel() { cancelCalls += 1 }
}

final class FakeSpeechRecognizerDriver: SpeechRecognizerDriver {
    var isAvailable = true
    var supportsOnDeviceRecognition = true
    var tasks: [FakeSpeechTaskHandle] = []

    func startTask(
        id: UInt64,
        onResult: @escaping (UInt64, String, Bool) -> Void,
        onError: @escaping (UInt64, Bool) -> Void
    ) -> SpeechRecognitionTaskHandle? {
        guard isAvailable else { return nil }
        let handle = FakeSpeechTaskHandle(id: id, onResult: onResult, onError: onError)
        tasks.append(handle)
        return handle
    }
}

final class FakeSenseVoiceFFI: SenseVoiceFFI {
    private struct WireView: Encodable {
        let epoch: UInt64
        let dictation: UInt64
        let phase: String
        let text: String
        let level: Float
        let active: Bool
    }

    var nextHandleRaw: Int = 1
    var createdPaths: [String] = []
    var freedCount = 0
    var toggleCount = 0
    var finishCount = 0
    var cancelCount = 0
    var viewJSONCalls = 0
    var pushedSamples: [Int16] = []
    var onPush: (([Int16]) -> Void)?
    var onFinish: (() -> Void)?
    /// Raw Rust-side phase (`.hidden` during `InternalStage::Starting`, paired with `isActive = true`).
    var rawPhase: String = "hidden"
    var isActive: Bool = false
    var epoch: UInt64 = 0
    var dictation: UInt64 = 0
    var text: String = ""
    var level: Float = 0
    var pendingText: String?
    /// If true, toggle from idle enters `no_model` instead of `Starting`.
    var missingModel = false

    func create(helperPath: String) -> UnsafeMutableRawPointer? {
        createdPaths.append(helperPath)
        let raw = UnsafeMutableRawPointer(bitPattern: nextHandleRaw)
        nextHandleRaw += 1
        return raw
    }

    func free(_ handle: UnsafeMutableRawPointer) { freedCount += 1 }

    func toggle(_ handle: UnsafeMutableRawPointer) {
        toggleCount += 1
        if rawPhase == "converting" {
            return
        }
        if rawPhase == "listening" {
            finishCount += 1
            rawPhase = "converting"
            level = 0
            epoch &+= 1
            onFinish?()
            return
        }
        if rawPhase == "hidden" && isActive {
            // Mirrors `Dictation::toggle` during `InternalStage::Starting`: cancels to Idle/Hidden.
            rawPhase = "hidden"
            isActive = false
            text = ""
            level = 0
            epoch &+= 1
            return
        }
        // Idle or Error -> start new dictation (or no_model).
        dictation &+= 1
        text = ""
        level = 0
        epoch &+= 1
        if missingModel {
            rawPhase = "no_model"
            isActive = true
        } else {
            // Mirrors real `keytao_voice::Dictation` InternalStage::Starting:
            // phase stays "hidden" while active == true until helper sends `ready`.
            rawPhase = "hidden"
            isActive = true
        }
    }

    func emitReady() {
        guard rawPhase == "hidden" && isActive else { return }
        rawPhase = "listening"
        epoch &+= 1
    }

    func emitUpdate(_ nextText: String, level nextLevel: Float = 0.5) {
        guard rawPhase == "listening" else { return }
        text = nextText
        level = nextLevel
    }

    func emitConverting(_ nextText: String? = nil) {
        guard rawPhase == "listening" else { return }
        if let nextText, !nextText.isEmpty {
            text = nextText
        }
        rawPhase = "converting"
        level = 0
        epoch &+= 1
    }

    func emitDone(_ finalText: String) {
        guard rawPhase == "listening" || rawPhase == "converting" else { return }
        if !finalText.isEmpty {
            pendingText = finalText
        }
        rawPhase = "hidden"
        isActive = false
        text = ""
        level = 0
        epoch &+= 1
    }

    func emitError(_ errorPhase: String = "failed") {
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            pendingText = text
            rawPhase = "hidden"
            isActive = false
            text = ""
            level = 0
            epoch &+= 1
            return
        }
        rawPhase = errorPhase
        isActive = true
        text = ""
        level = 0
        epoch &+= 1
    }

    func push(_ handle: UnsafeMutableRawPointer, samples: UnsafePointer<Int16>, count: Int) {
        let copy = Array(UnsafeBufferPointer(start: samples, count: count))
        pushedSamples.append(contentsOf: copy)
        onPush?(copy)
    }

    func cancel(_ handle: UnsafeMutableRawPointer) {
        cancelCount += 1
        rawPhase = "hidden"
        isActive = false
        text = ""
        level = 0
        epoch &+= 1
        pendingText = nil
    }

    func viewJSON(_ handle: UnsafeMutableRawPointer) -> String? {
        viewJSONCalls += 1
        let wire = WireView(
            epoch: epoch,
            dictation: dictation,
            phase: rawPhase,
            text: text,
            level: level,
            active: isActive
        )
        guard let data = try? JSONEncoder().encode(wire) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func takeText(_ handle: UnsafeMutableRawPointer) -> String? {
        let result = pendingText
        pendingText = nil
        return result
    }
}

func testEnginesAndHelperLocator() {
    // 1. VoiceHelperLocator path validation (Finding 12).
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("keytao-helper-loc-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    let exeFile = tmp.appendingPathComponent("keytao-voice")
    try! "#!/bin/sh\n".write(to: exeFile, atomically: true, encoding: .utf8)
    try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exeFile.path)

    // Relative override must be rejected even in DEBUG builds.
    check(VoiceHelperLocator.resolvedHelperPath(
        environment: ["KEYTAO_VOICE_HELPER_PATH": "keytao-voice"],
        bundleExecutableURL: tmp.appendingPathComponent("KeyTaoIME")
    ) == nil)
    check(VoiceHelperLocator.resolvedHelperPath(
        environment: ["KEYTAO_VOICE_HELPER_PATH": tmp.path],
        bundleExecutableURL: tmp.appendingPathComponent("KeyTaoIME")
    ) == nil, "directory path must be rejected")
    check(VoiceHelperLocator.resolvedHelperPath(
        environment: ["KEYTAO_VOICE_HELPER_PATH": exeFile.path],
        bundleExecutableURL: nil
    ) == exeFile.path, "existing absolute executable override must work in DEBUG")
    check(VoiceHelperLocator.resolvedHelperPath(
        environment: [:],
        bundleExecutableURL: tmp.appendingPathComponent("KeyTaoIME")
    ) == exeFile.path)

    // 2. SystemVoiceEngine with FakeSpeechRecognizerDriver (server 55 s cap, Rule 7 stale callback, Rule 9).
    var now: TimeInterval = 10.0
    let driver = FakeSpeechRecognizerDriver()
    driver.supportsOnDeviceRecognition = false
    let sysEngine = SystemVoiceEngine(driverFactory: { driver }, clock: { now })

    sysEngine.toggle(now: now)
    check(sysEngine.view(now: now).phase == .listening)
    let task1 = driver.tasks[0]
    let pcm: [Int16] = [10, 20, 30]
    pcm.withUnsafeBufferPointer { sysEngine.pushAudio(samples: $0, level: 0.5) }
    check(task1.appendedSamples == [10, 20, 30])

    task1.onResult(task1.id, "持续讲话", false)
    now = 65.0 // 55 s since start with supportsOnDeviceRecognition == false -> end like pause!
    check(sysEngine.view(now: now).phase == .converting)
    check(task1.endAudioCalls == 1)

    // Stale error/result from wrong ID is ignored (Rule 7).
    task1.onError(task1.id + 99, false)
    check(sysEngine.view(now: now).phase == .converting)

    // Error during converting with partial text delivers text (Rule 9).
    task1.onError(task1.id, false)
    check(sysEngine.view(now: now).phase == .hidden)
    check(sysEngine.takeText() == "持续讲话")

    // kAFAssistantErrorDomain code 203 is NOT classified as no-speech/cancel.
    check(!SystemSpeechRecognizerDriver.isNoSpeechOrCancellation(
        NSError(domain: "kAFAssistantErrorDomain", code: 203)
    ))
    check(SystemSpeechRecognizerDriver.isNoSpeechOrCancellation(
        NSError(domain: "kAFAssistantErrorDomain", code: 1110)
    ))

    // Defect D8: SystemVoiceEngine.handleDeviceChange transitions to converting (with text)
    // or noMicrophone (when input device disappeared with no text).
    now = 80.0
    sysEngine.toggle(now: now)
    let taskDev1 = driver.tasks.last!
    taskDev1.onResult(taskDev1.id, "设备切换前", false)
    sysEngine.handleDeviceChange(hasInputDevice: true, now: 81.0)
    check(sysEngine.view(now: 81.0).phase == .converting, "SystemVoiceEngine.handleDeviceChange must end like pause")
    check(taskDev1.endAudioCalls == 1)
    taskDev1.onResult(taskDev1.id, "设备切换前完整", true)
    check(sysEngine.takeText() == "设备切换前完整")

    now = 90.0
    sysEngine.toggle(now: now)
    let taskDev2 = driver.tasks.last!
    sysEngine.handleDeviceChange(hasInputDevice: false, now: 90.5)
    check(sysEngine.view(now: 90.5).phase == .noMicrophone, "SystemVoiceEngine.handleDeviceChange without mic & text must show noMicrophone")
    check(taskDev2.cancelCalls == 1)
    sysEngine.dismissError(now: 90.6)
    check(sysEngine.view(now: 90.6).phase == .hidden)

    // 3. SenseVoiceEngine with FakeSenseVoiceFFI (starting phase, device change, Rule 9 recorder error).
    let ffi = FakeSenseVoiceFFI()
    let svEngine = SenseVoiceEngine(
        helperPathProvider: { exeFile.path },
        ffi: ffi,
        clock: { now }
    )
    svEngine.toggle(now: now)
    check(svEngine.view(now: now).phase == .starting, "hidden + active=true must decode as .starting")
    check(svEngine.isActive && svEngine.isListening)
    pcm.withUnsafeBufferPointer { svEngine.pushAudio(samples: $0, level: 0.3) }
    check(ffi.pushedSamples == [10, 20, 30], "audio pushed during starting must reach FFI")

    // Device change during starting cancels helper cleanly.
    svEngine.handleDeviceChange(hasInputDevice: true, now: now)
    check(svEngine.view(now: now).phase == .hidden && !svEngine.isActive, "device change during starting must cancel helper")

    // Recorder error during starting cancels helper cleanly.
    svEngine.toggle(now: now)
    check(svEngine.view(now: now).phase == .starting)
    svEngine.handleRecorderError(hasInputDevice: true, now: now)
    check(svEngine.view(now: now).phase == .hidden && !svEngine.isActive, "recorder error during starting must cancel helper")

    // Device change during listening: with input device -> converting; without device & no text -> cancelled.
    svEngine.toggle(now: now)
    ffi.emitReady()
    check(svEngine.view(now: now).phase == .listening)
    svEngine.handleDeviceChange(hasInputDevice: true, now: now)
    check(svEngine.view(now: now).phase == .converting, "SenseVoice handleDeviceChange with mic must finish like pause")
    svEngine.cancel(now: now)

    svEngine.toggle(now: now)
    ffi.emitReady()
    svEngine.handleDeviceChange(hasInputDevice: false, now: now)
    check(svEngine.view(now: now).phase == .hidden, "SenseVoice handleDeviceChange without mic & text must cancel")

    // Recorder error during listening with text delivers text (Rule 9).
    svEngine.toggle(now: now)
    ffi.emitReady()
    ffi.emitUpdate("半句本地识别")
    svEngine.handleRecorderError(hasInputDevice: true, now: now)
    check(svEngine.takeText() == "半句本地识别", "SenseVoice recorder error must deliver recognized text")
    svEngine.shutdown()
    check(ffi.freedCount == 1)
}

// MARK: - 9. Full VoiceDictationCoordinator integration tests (with fakes + -enforce-exclusivity=checked)

final class FakePermissionChecker: VoicePermissionChecking {
    var decision: VoicePermissionDecision = .grant
    var calls = 0
    func checkAndRequest(for engine: KeyTaoVoiceEngine) -> VoicePermissionDecision {
        calls += 1
        return decision
    }
}

final class FakeSystemEventsObserver: VoiceSystemEventsObserving {
    var isObserving = false
    var startCount = 0
    var stopCount = 0
    private var handler: (() -> Void)?

    func startObserving(onCancelEvent: @escaping () -> Void) {
        isObserving = true
        startCount += 1
        handler = onCancelEvent
    }

    func stopObserving() {
        isObserving = false
        stopCount += 1
        handler = nil
    }

    func fireEvent() {
        handler?()
    }
}

final class FakeBarPanel: VoiceBarPresenting {
    var onButtonAction: ((VoiceBarButtonAction) -> Void)?
    var isVisible = false
    var lastView: VoiceView?
    var updateCount = 0
    var hideCount = 0
    var deferHideCompletion = false
    private var pendingHideCompletion: (() -> Void)?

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
        pendingHideCompletion = nil
    }

    func hide(animated: Bool, completion: (() -> Void)?) {
        hideCount += 1
        isVisible = false
        if animated && deferHideCompletion {
            pendingHideCompletion = completion
        } else {
            completion?()
        }
    }

    func finishFade() {
        let cb = pendingHideCompletion
        pendingHideCompletion = nil
        cb?()
    }
}

final class FakeAudioCapture: VoiceAudioCapturing {
    var hasDevice = true
    var activeToken: UInt64?
    var startCount = 0
    var stopCount = 0
    var syncDisposeCount = 0
    var lastStartedAt: TimeInterval = 0
    var lastAudioAt: TimeInterval = 0
    var onAudio: ((UInt64, UnsafeBufferPointer<Int16>, Float) -> Void)?
    var onEnded: ((UInt64, VoiceRecorderEndReason) -> Void)?
    var onCompletion: ((UInt64, VoiceAudioRecorder.StartResult) -> Void)?
    var onStop: (() -> Void)?
    var autoComplete: VoiceAudioRecorder.StartResult? = .started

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
        lastStartedAt = now
        lastAudioAt = now
        self.onAudio = onAudio
        self.onEnded = onEnded
        self.onCompletion = completion
        if let res = autoComplete {
            completion(token, res)
        }
    }

    func tick(now: TimeInterval) {
        if let tok = activeToken, now - lastAudioAt >= VoiceAudioRecorder.noBufferTimeoutSeconds {
            let cb = onEnded
            activeToken = nil
            cb?(tok, .noDataTimeout(hasInputDevice: hasDevice))
        }
    }

    func stop(waitUntilDisposed: Bool) {
        stopCount += 1
        if waitUntilDisposed {
            syncDisposeCount += 1
        }
        activeToken = nil
        onStop?()
    }

    func emitAudio(_ samples: [Int16], now: TimeInterval) {
        guard let tok = activeToken else { return }
        lastAudioAt = now
        samples.withUnsafeBufferPointer { onAudio?(tok, $0, 0.5) }
    }
}

final class FakeTextClientController: VoiceTextClientController {
    var currentClient: AnyObject?
    var currentClientProvider: (() -> AnyObject?)?
    var hostPID: Int32? = 4242
    var isActive = true
    var hasComposition = false
    var hasMarkedText = false
    var cursorRect: NSRect? = NSRect(x: 100, y: 100, width: 2, height: 18)

    var commitCompositionCount = 0
    var insertedTexts: [String] = []
    var lastInsertedClient: AnyObject?
    var refuseInsert = false
    var onCommitComposition: (() -> Void)?
    var onInsertText: ((String) -> Void)?
    var onRefusedInsertText: ((String) -> Void)?
    var onVoiceContextSnapshot: (() -> Void)?

    private func liveClient() -> AnyObject? {
        currentClientProvider?() ?? currentClient
    }

    func prepareForVoiceDictation(client: AnyObject) -> Bool {
        if hasComposition || hasMarkedText {
            commitCompositionForVoice(client: client)
        }
        guard isActive, !hasMarkedText, let live = liveClient() else { return false }
        return sameVoiceClient(client, live)
    }

    func commitCompositionForVoice(client: AnyObject) {
        commitCompositionCount += 1
        hasComposition = false
        hasMarkedText = false
        onCommitComposition?()
    }

    func insertVoiceText(
        _ text: String,
        into client: AnyObject,
        expectedClientID: (() -> String?)?
    ) -> Bool {
        if refuseInsert {
            onRefusedInsertText?(text)
            return false
        }
        insertedTexts.append(text)
        lastInsertedClient = client
        onInsertText?(text)
        return true
    }

    func voiceContextSnapshot(
        expectedClient: AnyObject,
        expectedClientID: (() -> String?)?
    ) -> VoiceContextSnapshot {
        onVoiceContextSnapshot?()
        let live = liveClient()
        let matched = sameVoiceClient(expectedClient, live, aIdentifier: expectedClientID) ? live : nil
        return VoiceContextSnapshot(
            client: live,
            hostPID: hostPID,
            isActive: isActive,
            hasComposition: hasComposition,
            hasMarkedText: hasMarkedText,
            windowLevel: .popUpMenu,
            cursorRect: matched != nil ? cursorRect : nil
        )
    }
}

func makeVoiceShortcutKey(isRepeat: Bool = false) -> VoiceKeyEvent {
    VoiceKeyEvent(
        isKeyDown: true,
        keyCode: UInt16(kVK_ANSI_R),
        isARepeat: isRepeat,
        modifierFlags: [.control, .option],
        characters: "®",
        charactersIgnoringModifiers: "r"
    )
}

func makeEscKey(isRepeat: Bool = false, modifiers: NSEvent.ModifierFlags = []) -> VoiceKeyEvent {
    VoiceKeyEvent(
        isKeyDown: true,
        keyCode: UInt16(kVK_Escape),
        isARepeat: isRepeat,
        modifierFlags: modifiers
    )
}

func testCoordinatorIntegration() {
    var now: TimeInterval = 1000.0
    var secureInput = false
    var secureInputQueryCount = 0
    var frontPID: Int32? = 4242
    var engineChoice: KeyTaoVoiceEngine = .system
    var helperAvailable = true

    let perms = FakePermissionChecker()
    let sysEvents = FakeSystemEventsObserver()
    let recorder = FakeAudioCapture()
    let speechDriver = FakeSpeechRecognizerDriver()
    let senseFFI = FakeSenseVoiceFFI()
    var createdPanels: [FakeBarPanel] = []
    var openedURLs: [URL] = []
    var openedAppURLs: [URL] = []
    var recorderCreated = false
    var backendCreated = false

    let coordinator = VoiceDictationCoordinator(
        permissionChecker: perms,
        systemEvents: sysEvents,
        clock: { now },
        isSecureInput: {
            secureInputQueryCount += 1
            return secureInput
        },
        frontmostHostPID: { frontPID },
        currentProcessPID: 1,
        shortcutsProvider: { .defaults },
        engineChoiceProvider: { _ in engineChoice },
        helperAvailableProvider: { helperAvailable },
        recorderFactory: {
            recorderCreated = true
            return recorder
        },
        systemBackendFactory: {
            backendCreated = true
            return SystemVoiceEngine(driverFactory: { speechDriver }, clock: { now })
        },
        senseVoiceBackendFactory: {
            backendCreated = true
            return SenseVoiceEngine(helperPathProvider: { "/fake/keytao-voice" }, ffi: senseFFI, clock: { now })
        },
        barPanelFactory: {
            let p = FakeBarPanel()
            createdPanels.append(p)
            return p
        },
        themeProvider: { makeTheme(dark: false) },
        reduceMotionProvider: { false },
        openURL: { openedURLs.append($0) },
        openAppAction: { openedAppURLs.append($0) },
        autoScheduleTimer: false
    )

    let controller = FakeTextClientController()
    let client1 = NSObject()
    controller.currentClient = client1

    // 1. Fast path for ordinary keys when idle: never calls IsSecureEventInputEnabled(),
    //    never creates recorder, backend, panel, or system event observers (Finding 15).
    let ordinaryKey = VoiceKeyEvent(keyCode: UInt16(kVK_ANSI_A), characters: "a", charactersIgnoringModifiers: "a")
    check(!coordinator.handleKeyDown(ordinaryKey, controller: controller, client: client1))
    check(secureInputQueryCount == 0, "idle ordinary key must not call IsSecureEventInputEnabled()")
    check(!recorderCreated && !backendCreated && createdPanels.isEmpty && !sysEvents.isObserving)

    // 2. Permission prompt clears swallowed keys so keyUp is never stuck (Finding 15).
    perms.decision = .requestMicrophone
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    check(!coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R)), "permission prompt must clear swallowed keys")
    check(!coordinator.isHandlingSession)
    perms.decision = .grant

    // 3. Exclusivity + 10 s composition rule (Finding 1, Rule 1a + 1b):
    //    Start dictation, open composition while listening, finish speech, wait 10 s.
    //    commitCompositionForVoice synchronously calls coordinator.notifyCompositionChanged ->
    //    MUST NOT crash under -enforce-exclusivity=checked, and writes text ONCE!
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    check(coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R)))
    check(coordinator.isRecordingAudio && sysEvents.isObserving)
    let task1 = speechDriver.tasks.last!
    let panel1 = createdPanels.last!
    panel1.deferHideCompletion = true
    check(panel1.isVisible)

    // Finding 16: bar hidden when hasMarkedText && !hasComposition.
    controller.hasMarkedText = true
    controller.hasComposition = false
    coordinator.pollTick()
    check(!panel1.isVisible, "bar must hide when hasMarkedText is true")
    controller.hasMarkedText = false
    coordinator.pollTick()
    check(panel1.isVisible)

    // Open composition while listening, finish speech -> waits 10 s.
    controller.hasComposition = true
    coordinator.pollTick()
    check(!panel1.isVisible)
    now = 1001.0
    task1.onResult(task1.id, "十秒后写入", true)
    coordinator.pollTick()
    check(!coordinator.isRecordingAudio, "mic must close once listening ends")
    check(controller.insertedTexts.isEmpty, "text must wait while composition is open")
    check(coordinator.hasBarPanelAllocated, "panel stays allocated until fade finishes")
    panel1.finishFade()
    check(!coordinator.hasBarPanelAllocated, "Finding 14: barPanel must be released after fade")

    controller.onCommitComposition = {
        // Reentrant IMKit callback during commitComposition (used to SIGABRT on exclusivity)!
        coordinator.notifyCompositionChanged(controller: controller)
    }
    now = 1010.9
    coordinator.pollTick()
    check(controller.commitCompositionCount == 0 && controller.insertedTexts.isEmpty)

    now = 1011.0 // 10.0 s elapsed!
    coordinator.pollTick()
    check(controller.commitCompositionCount == 1, "composition must be committed at 10 s")
    check(controller.insertedTexts == ["十秒后写入"], "voice text must be written exactly once after composition commit")
    check(!coordinator.isHandlingSession)
    controller.onCommitComposition = nil

    // 4. Rule 1b: 10 s refusal retry window starts at FIRST try of step (b), not text arrival!
    now = 1100.0
    controller.insertedTexts.removeAll()
    controller.commitCompositionCount = 0
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    let taskRefuse = speechDriver.tasks.last!
    controller.hasComposition = true
    controller.refuseInsert = true
    now = 1101.0
    taskRefuse.onResult(taskRefuse.id, "延迟重试", true)
    coordinator.pollTick()
    now = 1111.0 // 10 s composition wait -> commits composition alone (step a)
    coordinator.pollTick()
    check(controller.commitCompositionCount == 1 && controller.insertedTexts.isEmpty)
    // Next tick (step b first attempt at 1111.05): refused, MUST keep retrying for 10 s!
    now = 1111.05
    coordinator.pollTick()
    check(coordinator.isHandlingSession, "first refusal after 10 s comp wait must not drop text")
    now = 1120.5 // 9.45 s after first write attempt -> still retrying!
    controller.refuseInsert = false
    coordinator.pollTick()
    check(controller.insertedTexts == ["延迟重试"], "text must still succeed within 10 s of first write attempt")

    // 5. Reentrant client during insertText (Finding 2, Rule 2): written ONCE!
    now = 1200.0
    controller.insertedTexts.removeAll()
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    let taskReent = speechDriver.tasks.last!
    controller.onInsertText = { _ in
        // Simulate Electron/Chromium synchronously invalidating / notifying during insertText.
        coordinator.notifyCompositionChanged(controller: controller)
    }
    now = 1201.0
    taskReent.onResult(taskReent.id, "只写一次", true)
    for step in 0..<5 {
        now = 1201.0 + Double(step) * 0.05
        coordinator.pollTick()
    }
    check(controller.insertedTexts == ["只写一次"], "reentrant insertText must write exactly once")
    controller.onInsertText = nil

    // 6. Esc key-up, Esc repeats, and modified Esc (Finding 8, Rule 5).
    now = 1300.0
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    // Cmd+Esc during listening must NOT cancel (Rule 5: Esc without modifiers).
    check(!coordinator.handleKeyDown(makeEscKey(modifiers: [.command]), controller: controller, client: client1))
    check(coordinator.isRecordingAudio, "modified Esc must not cancel dictation")
    // Plain Esc cancels and swallows repeats + key-up!
    check(coordinator.handleKeyDown(makeEscKey(), controller: controller, client: client1))
    check(!coordinator.isRecordingAudio && !coordinator.isHandlingSession)
    check(coordinator.handleKeyDown(makeEscKey(isRepeat: true), controller: controller, client: client1),
          "held Esc repeat after cancel must be swallowed")
    check(coordinator.handleKeyUp(keyCode: UInt16(kVK_Escape)), "Esc keyUp after cancel must be swallowed")
    check(!coordinator.handleKeyDown(makeEscKey(), controller: controller, client: client1),
          "Esc when idle must pass through")

    // Focus loss clears swallowed keys even when !isHandlingSession (Rule 5).
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    check(coordinator.handleKeyDown(makeEscKey(), controller: controller, client: client1))
    coordinator.cancelForDeactivate(controller: controller)
    check(!coordinator.handleKeyUp(keyCode: UInt16(kVK_Escape)),
          "deactivate must clear swallowed keys even when session already ended")

    // 7. Quick second shortcut before pollTick drains takeText (Finding 9, Rule 6) on BOTH engines.
    now = 1400.0
    controller.insertedTexts.removeAll()
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    let taskQ1 = speechDriver.tasks.last!
    now = 1401.0
    taskQ1.onResult(taskQ1.id, "第一句未取", true)
    // User presses shortcut again at 1401.02 BEFORE any pollTick()!
    now = 1401.02
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    check(controller.insertedTexts == ["第一句未取"], "quick second shortcut must write Dictation 1 text first")
    check(coordinator.isRecordingAudio, "Dictation 2 must start cleanly after writing Dictation 1")
    coordinator.cancelForDeactivate(controller: controller)

    // Same quick-second-shortcut test on SenseVoice (starting phase + ready + done + quick re-toggle).
    engineChoice = .senseVoice
    now = 1420.0
    controller.insertedTexts.removeAll()
    let panelsBeforeSV = createdPanels.count
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    // In `.starting`: recording, observers, session stay; loader bar is shown immediately!
    check(coordinator.isRecordingAudio && sysEvents.isObserving && coordinator.isHandlingSession,
          "SenseVoice starting phase must keep recording, observers, and session active")
    check(createdPanels.count == panelsBeforeSV + 1 && createdPanels.last?.isVisible == true,
          "SenseVoice starting phase must show loader bar immediately")
    // Poll ticks during starting must NOT tear down recording/session.
    now = 1420.1
    coordinator.pollTick()
    check(coordinator.isRecordingAudio && sysEvents.isObserving && coordinator.isHandlingSession)
    check(createdPanels.count == panelsBeforeSV + 1 && createdPanels.last?.isVisible == true)
    // Helper sends ready -> bar updates in place to listening!
    senseFFI.emitReady()
    senseFFI.emitUpdate("本地识别中")
    now = 1420.2
    coordinator.pollTick()
    check(createdPanels.count == panelsBeforeSV + 1 && createdPanels.last?.isVisible == true)
    senseFFI.emitDone("本地第一句未取")
    // Press shortcut again BEFORE pollTick drains takeText, WITH reentrant insertText (Round 2 Blocking #2)!
    controller.onInsertText = { _ in
        coordinator.notifyCompositionChanged(controller: controller)
    }
    now = 1421.02
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    controller.onInsertText = nil
    check(controller.insertedTexts == ["本地第一句未取"],
          "reentrant quick second shortcut must write text ONCE, never twice")
    check(coordinator.isRecordingAudio && coordinator.isHandlingSession,
          "Dictation 2 must be starting cleanly after writing Dictation 1")
    // Esc during `.starting` cancels and is swallowed!
    check(coordinator.handleKeyDown(makeEscKey(), controller: controller, client: client1))
    check(!coordinator.isRecordingAudio && !coordinator.isHandlingSession && !sysEvents.isObserving)
    check(coordinator.handleKeyDown(makeEscKey(isRepeat: true), controller: controller, client: client1))
    check(coordinator.handleKeyUp(keyCode: UInt16(kVK_Escape)))

    // Shortcut again during `.starting` ends it cleanly!
    now = 1430.0
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    check(coordinator.isRecordingAudio && coordinator.isHandlingSession)
    now = 1430.05
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    check(!coordinator.isRecordingAudio && !coordinator.isHandlingSession && !sysEvents.isObserving,
          "second shortcut during starting must cancel cleanly")

    // Recorder error & device change during `.starting` cancel helper and show error (Round 2 Finding #1).
    now = 1440.0
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    recorder.onEnded?(recorder.activeToken!, .error(hasInputDevice: true))
    check(!coordinator.isRecordingAudio && !senseFFI.isActive, "recorder error during starting must cancel helper")
    check(createdPanels.last?.lastView?.phase == .failed)
    coordinator.cancelForDeactivate(controller: controller)

    now = 1445.0
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    recorder.onEnded?(recorder.activeToken!, .deviceChanged(hasInputDevice: false))
    check(!coordinator.isRecordingAudio && !senseFFI.isActive, "device removal during starting must cancel helper")
    check(createdPanels.last?.lastView?.phase == .noMicrophone)
    coordinator.cancelForDeactivate(controller: controller)

    // Requirement 4: ZERO FFI calls on ordinary keys & notifications when idle AFTER SenseVoice use!
    let ffiViewsBeforeIdleKeys = senseFFI.viewJSONCalls
    for _ in 0..<25 {
        check(!coordinator.handleKeyDown(ordinaryKey, controller: controller, client: client1))
    }
    coordinator.notifyFocusOrClientChanged(controller: controller, client: client1, isActive: true)
    coordinator.notifyCompositionChanged(controller: controller)
    check(senseFFI.viewJSONCalls == ffiViewsBeforeIdleKeys,
          "idle ordinary keys and notifications must NEVER call FFI viewJSON after SenseVoice use")

    // Reentrant toggle() on System engine too + definite refusal restore preserving writeFirstAttemptAt!
    engineChoice = .system
    now = 1450.0
    controller.insertedTexts.removeAll()
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    let taskReentToggle = speechDriver.tasks.last!
    taskReentToggle.onResult(taskReentToggle.id, "重入快捷键只写一次", true)
    controller.onInsertText = { _ in
        coordinator.notifyCompositionChanged(controller: controller)
    }
    now = 1451.0
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    controller.onInsertText = nil
    check(controller.insertedTexts == ["重入快捷键只写一次"],
          "reentrant toggle() insertVoiceText must write ONCE, never twice")
    coordinator.cancelForDeactivate(controller: controller)

    // Definite refusal during toggle() puts text back with its timestamp and retries on pollTick!
    now = 1460.0
    controller.insertedTexts.removeAll()
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    let taskRefuseToggle = speechDriver.tasks.last!
    taskRefuseToggle.onResult(taskRefuseToggle.id, "拒绝后放回", true)
    controller.refuseInsert = true
    now = 1461.0
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    check(controller.insertedTexts.isEmpty && coordinator.isHandlingSession,
          "definite refusal during toggle must restore pending text and not start next dictation")
    now = 1470.5 // 9.5 s after first attempt at 1461.0 -> still retrying
    controller.refuseInsert = false
    coordinator.pollTick()
    check(controller.insertedTexts == ["拒绝后放回"], "restored pending text must retry and succeed within 10 s")
    check(!coordinator.isHandlingSession)

    // 8. Stale recorder callback from Dictation 1 ignored during Dictation 2 (Finding 7, Rule 7).
    now = 1500.0
    recorder.autoComplete = nil // manually deliver callbacks
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    let staleToken = recorder.activeToken!
    let staleEnded = recorder.onEnded!
    let staleCompletion = recorder.onCompletion!
    // Cancel Dictation 1 and start Dictation 2.
    _ = coordinator.handleKeyDown(makeEscKey(), controller: controller, client: client1)
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_Escape))
    now = 1501.0
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    let activeToken2 = recorder.activeToken!
    recorder.onCompletion?(activeToken2, .started)
    // Now fire stale callbacks from Dictation 1!
    staleEnded(staleToken, .error(hasInputDevice: true))
    staleCompletion(staleToken, .failed)
    check(coordinator.isRecordingAudio, "stale callback from Dictation 1 must not clobber Dictation 2")
    recorder.autoComplete = .started
    coordinator.cancelForDeactivate(controller: controller)

    // 8b. Defect D2: late callback after stopAudioCapture WITHOUT starting a new dictation is ignored!
    now = 1520.0
    controller.insertedTexts.removeAll()
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    let taskD2 = speechDriver.tasks.last!
    let tokenD2 = recorder.activeToken!
    let lateEndedD2 = recorder.onEnded!
    let lateCompletionD2 = recorder.onCompletion!
    taskD2.onResult(taskD2.id, "转换中忽略迟到回调", false)
    recorder.emitAudio([1, 2], now: 1520.8)
    // Press shortcut again -> bar shows converting immediately, recorder drains 150 ms tail,
    // then stops (bumping token) and calls endAudio.
    now = 1521.0
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    check(coordinator.isRecordingAudio && createdPanels.last?.lastView?.phase == .converting)
    now = 1521.15
    coordinator.pollTick()
    check(!coordinator.isRecordingAudio)
    // Fire late callbacks using the pre-stop token WITHOUT starting a new dictation!
    lateEndedD2(tokenD2, .error(hasInputDevice: false))
    lateCompletionD2(tokenD2, .noMicrophone)
    // Converting must NOT be clobbered by stale callbacks; final text still delivers!
    taskD2.onResult(taskD2.id, "转换中忽略迟到回调", true)
    coordinator.pollTick()
    check(controller.insertedTexts == ["转换中忽略迟到回调"],
          "Defect D2: late recorder callback after stopAudioCapture must be ignored")
    check(!coordinator.isHandlingSession)

    // Also verify after Esc cancel (without starting a new dictation) a late callback is dropped
    // immediately at the token check with zero backend/recorder/poll side effects (Defect D2).
    engineChoice = .senseVoice
    now = 1530.0
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    let tokenD2Esc = recorder.activeToken!
    let lateEndedD2Esc = recorder.onEnded!
    let lateCompletionD2Esc = recorder.onCompletion!
    check(coordinator.handleKeyDown(makeEscKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_Escape))
    let stopCountAfterEsc = recorder.stopCount
    let ffiViewsAfterEsc = senseFFI.viewJSONCalls
    let ffiCancelsAfterEsc = senseFFI.cancelCount
    lateEndedD2Esc(tokenD2Esc, .error(hasInputDevice: false))
    lateCompletionD2Esc(tokenD2Esc, .failed)
    check(recorder.stopCount == stopCountAfterEsc
          && senseFFI.viewJSONCalls == ffiViewsAfterEsc
          && senseFFI.cancelCount == ffiCancelsAfterEsc,
          "Defect D2: late callback after stopAudioCapture must be dropped by captureToken with zero side effects")
    engineChoice = .system

    // 8c. Defect D4: notifyFocusOrClientChanged cancels on controller/client/isActive change & clears swallowed keys!
    now = 1540.0
    let otherController = FakeTextClientController()
    let otherClient = NSObject()
    otherController.currentClient = otherClient
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    check(coordinator.isRecordingAudio && coordinator.isHandlingSession)
    coordinator.notifyFocusOrClientChanged(controller: otherController, client: otherClient, isActive: true)
    check(!coordinator.isRecordingAudio && !coordinator.isHandlingSession,
          "Defect D4: switching controller via notifyFocusOrClientChanged must cancel dictation")

    // Different client on SAME controller cancels immediately.
    now = 1545.0
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    coordinator.notifyFocusOrClientChanged(controller: controller, client: otherClient, isActive: true)
    check(!coordinator.isRecordingAudio && !coordinator.isHandlingSession,
          "Defect D4: switching client on same controller via notifyFocusOrClientChanged must cancel")

    // isActive == false cancels and clears swallowed keys.
    now = 1550.0
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    // Keep shortcut key swallowed (no keyUp yet), then notify focus lost!
    coordinator.notifyFocusOrClientChanged(controller: controller, client: client1, isActive: false)
    check(!coordinator.isRecordingAudio && !coordinator.isHandlingSession)
    check(!coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R)),
          "Defect D4: notifyFocusOrClientChanged(isActive: false) must clear swallowed keys")

    // 8d. Defect D8: coordinator device change on BOTH System and SenseVoice engines!
    now = 1560.0
    controller.insertedTexts.removeAll()
    engineChoice = .system
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    let taskD8 = speechDriver.tasks.last!
    taskD8.onResult(taskD8.id, "系统切设备", false)
    recorder.onEnded?(recorder.activeToken!, .deviceChanged(hasInputDevice: true))
    check(!coordinator.isRecordingAudio && taskD8.endAudioCalls == 1,
          "Defect D8: System device change must endAudio and enter converting")
    check(createdPanels.last?.lastView?.phase == .converting)
    taskD8.onResult(taskD8.id, "系统切设备完成", true)
    coordinator.pollTick()
    check(controller.insertedTexts == ["系统切设备完成"])

    // SenseVoice device change while listening (with mic -> converting -> done).
    now = 1570.0
    controller.insertedTexts.removeAll()
    engineChoice = .senseVoice
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    senseFFI.emitReady()
    coordinator.pollTick()
    recorder.onEnded?(recorder.activeToken!, .deviceChanged(hasInputDevice: true))
    check(!coordinator.isRecordingAudio && createdPanels.last?.lastView?.phase == .converting,
          "SenseVoice device change with mic must enter converting")
    senseFFI.emitDone("本地切设备完成")
    coordinator.pollTick()
    check(controller.insertedTexts == ["本地切设备完成"])
    engineChoice = .system

    // 8e. dismissErrorNow via ordinary key on both local error and backend error!
    now = 1580.0
    perms.decision = .deny(.microphone)
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    check(createdPanels.last?.lastView?.phase == .noPermission && coordinator.isHandlingSession)
    check(!coordinator.handleKeyDown(ordinaryKey, controller: controller, client: client1),
          "ordinary key during error must pass through while dismissing error")
    check(!coordinator.isHandlingSession && createdPanels.last?.isVisible == false,
          "dismissErrorNow must hide bar and end session")
    perms.decision = .grant

    // Backend error (no_model) dismissed by ordinary key, followed by zero FFI calls while idle!
    now = 1585.0
    engineChoice = .senseVoice
    senseFFI.missingModel = true
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    check(createdPanels.last?.lastView?.phase == .noModel && coordinator.isHandlingSession)
    check(!coordinator.handleKeyDown(ordinaryKey, controller: controller, client: client1))
    check(!coordinator.isHandlingSession)
    let viewsAfterDismiss = senseFFI.viewJSONCalls
    check(!coordinator.handleKeyDown(ordinaryKey, controller: controller, client: client1))
    check(senseFFI.viewJSONCalls == viewsAfterDismiss, "after dismissErrorNow, idle keys must not call FFI")
    senseFFI.missingModel = false
    engineChoice = .system

    // 8f. Both bar buttons: openSettings (mic & speech) and openModelDownload!
    now = 1590.0
    openedURLs.removeAll()
    openedAppURLs.removeAll()
    perms.decision = .deny(.microphone)
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    createdPanels.last?.onButtonAction?(.openSettings)
    check(openedURLs.count == 1 && openedURLs[0].absoluteString.contains("Privacy_Microphone"),
          "openSettings button must open Privacy_Microphone URL for mic denial")
    check(!coordinator.isHandlingSession)

    perms.decision = .deny(.speechRecognition)
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    createdPanels.last?.onButtonAction?(.openSettings)
    check(openedURLs.count == 2 && openedURLs[1].absoluteString.contains("Privacy_SpeechRecognition"),
          "openSettings button must open Privacy_SpeechRecognition URL for speech denial")
    check(!coordinator.isHandlingSession)
    perms.decision = .grant

    engineChoice = .senseVoice
    senseFFI.missingModel = true
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    createdPanels.last?.onButtonAction?(.openModelDownload)
    check(openedAppURLs.count == 1 && openedAppURLs[0].absoluteString == VoiceBarMetrics.voiceModelDownloadURI,
          "openModelDownload button must open keytao://ime/voice")
    check(!coordinator.isHandlingSession)
    senseFFI.missingModel = false
    engineChoice = .system

    // 9. Sleep, screen lock, fast user switching (Finding 4, Rule 10).
    for i in 0..<3 {
        now = 1600.0 + Double(i) * 10.0
        check(!sysEvents.isObserving)
        check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
        _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
        check(sysEvents.isObserving && coordinator.isRecordingAudio)
        sysEvents.fireEvent()
        check(!coordinator.isRecordingAudio && !coordinator.isHandlingSession && !sysEvents.isObserving)
    }

    // 10. Recorder error and 1 s no-data timeout (Findings 3 & 5, Rules 9 & 10).
    now = 1700.0
    controller.insertedTexts.removeAll()
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    let taskErr1 = speechDriver.tasks.last!
    taskErr1.onResult(taskErr1.id, "出错前的字", false)
    recorder.onEnded?(recorder.activeToken!, .error(hasInputDevice: true))
    check(controller.insertedTexts == ["出错前的字"], "recorder error with text must deliver text (Rule 9)")
    check(!coordinator.isRecordingAudio)

    now = 1710.0
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    // Advance 1.0 s with zero audio buffers -> 1 s no-data watchdog fires!
    now = 1711.0
    coordinator.pollTick()
    check(!coordinator.isRecordingAudio, "1 s without audio buffer must close mic (Rule 10)")
    check(createdPanels.last?.lastView?.phase == .failed, "1 s no-data without text shows failed error")
    coordinator.cancelForDeactivate(controller: controller)

    // 11. Strong client retention (no ABA reuse), 300 ms unknown-field timeout, unknown caret OK (Finding 11, Rule 3).
    now = 1800.0
    weak var weakEphemeralClient: NSObject?
    do {
        let tempClient = NSObject()
        weakEphemeralClient = tempClient
        controller.currentClient = tempClient
        check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: tempClient))
        _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
        controller.currentClient = nil // Field becomes temporarily unknown!
    }
    check(weakEphemeralClient != nil, "coordinator must retain ownerClient strongly while dictating")

    // Unknown caret place does NOT cancel!
    controller.currentClient = weakEphemeralClient
    controller.cursorRect = nil
    now = 1800.1
    coordinator.pollTick()
    check(coordinator.isRecordingAudio, "unknown caret rect must NOT cancel")

    // Unknown field (client == nil) writes nothing and cancels at 300 ms.
    controller.currentClient = nil
    now = 1800.2
    coordinator.pollTick()
    check(coordinator.isRecordingAudio, "unknown field < 300 ms must wait")
    now = 1800.45
    coordinator.pollTick()
    check(coordinator.isRecordingAudio, "unknown field at 250 ms must still wait")
    now = 1800.51 // >= 0.3 s since 1800.2 -> cancel!
    coordinator.pollTick()
    check(!coordinator.isRecordingAudio && !coordinator.isHandlingSession, "unknown field >= 300 ms must cancel")
    check(weakEphemeralClient == nil, "ownerClient must be released after dictation ends")
    controller.currentClient = client1
    controller.cursorRect = NSRect(x: 100, y: 100, width: 2, height: 18)

    // 12. Fresh password check directly before write (Rule 4).
    now = 1900.0
    controller.insertedTexts.removeAll()
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    let taskPwd = speechDriver.tasks.last!
    taskPwd.onResult(taskPwd.id, "绝不写入密码框", true)
    secureInput = true
    coordinator.pollTick()
    check(controller.insertedTexts.isEmpty, "must never write text when secure input turned on")
    check(!coordinator.isHandlingSession)
    secureInput = false

    // 12b. Host app PID change cancels immediately (Rule 3).
    now = 1950.0
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    check(coordinator.isRecordingAudio)
    frontPID = 9999
    controller.hostPID = 9999
    coordinator.pollTick()
    check(!coordinator.isRecordingAudio && !coordinator.isHandlingSession, "host PID change must cancel")
    frontPID = 4242
    controller.hostPID = 4242

    // 13. Quit while listening (Finding 6, Rule 10).
    now = 2000.0
    let syncDisposeBefore = recorder.syncDisposeCount
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    check(coordinator.isRecordingAudio && sysEvents.isObserving && coordinator.hasBarPanelAllocated)
    coordinator.cancelForShutdown()
    check(!coordinator.isRecordingAudio)
    check(recorder.syncDisposeCount == syncDisposeBefore + 1, "quit while listening must synchronously dispose AudioQueue")
    check(!sysEvents.isObserving)
    check(!coordinator.hasBarPanelAllocated, "quit must release barPanel immediately")
    check(!coordinator.isHandlingSession)

    // Keep unused local vars satisfied.
    engineChoice = .senseVoice
    helperAvailable = false
    check(!coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client1))
}

// MARK: - Repair 3 Regression Tests (Findings 1-5)

/// Proxy client where every instance is a distinct object, `isEqual:` compares `tag`,
/// and `uniqueClientIdentifierString()` counts cross-process IPC queries.
final class EqualProxyClient: NSObject {
    let tag: String
    let idCounter: Box<Int>

    final class Box<T> {
        var value: T
        init(_ value: T) { self.value = value }
    }

    init(tag: String, idCounter: Box<Int>) {
        self.tag = tag
        self.idCounter = idCounter
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? EqualProxyClient else { return false }
        return tag == other.tag
    }

    @objc func uniqueClientIdentifierString() -> String {
        idCounter.value += 1
        return "eq-\(tag)"
    }
}

/// Proxy client where every instance is a distinct object, `isEqual:` is always `false`
/// for distinct instances, and only `uniqueClientIdentifierString()` identifies the field.
final class IdentifierOnlyProxyClient: NSObject {
    let identifier: String
    var instanceIDCalls = 0
    let totalIDCalls: EqualProxyClient.Box<Int>

    init(identifier: String, totalIDCalls: EqualProxyClient.Box<Int>) {
        self.identifier = identifier
        self.totalIDCalls = totalIDCalls
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? AnyObject else { return false }
        return self === other
    }

    @objc func uniqueClientIdentifierString() -> String {
        instanceIDCalls += 1
        totalIDCalls.value += 1
        return identifier
    }
}

func makeRepair3Harness(
    autoScheduleTimer: Bool = false
) -> (
    coordinator: VoiceDictationCoordinator,
    controller: FakeTextClientController,
    perms: FakePermissionChecker,
    sysEvents: FakeSystemEventsObserver,
    recorder: FakeAudioCapture,
    speechDriver: FakeSpeechRecognizerDriver,
    senseFFI: FakeSenseVoiceFFI,
    panels: () -> [FakeBarPanel],
    setNow: (TimeInterval) -> Void,
    setEngine: (KeyTaoVoiceEngine) -> Void,
    setHelperAvailable: (Bool) -> Void,
    setFrontPID: (Int32?) -> Void
) {
    var now: TimeInterval = 5000.0
    var engineChoice: KeyTaoVoiceEngine = .system
    var helperAvailable = true
    var frontPID: Int32? = 4242

    let perms = FakePermissionChecker()
    let sysEvents = FakeSystemEventsObserver()
    let recorder = FakeAudioCapture()
    let speechDriver = FakeSpeechRecognizerDriver()
    let senseFFI = FakeSenseVoiceFFI()
    var createdPanels: [FakeBarPanel] = []
    let controller = FakeTextClientController()

    let coordinator = VoiceDictationCoordinator(
        permissionChecker: perms,
        systemEvents: sysEvents,
        clock: { now },
        isSecureInput: { false },
        frontmostHostPID: { frontPID },
        currentProcessPID: 100,
        shortcutsProvider: { .defaults },
        engineChoiceProvider: { _ in engineChoice },
        helperAvailableProvider: { helperAvailable },
        recorderFactory: { recorder },
        systemBackendFactory: { SystemVoiceEngine(driverFactory: { speechDriver }, clock: { now }) },
        senseVoiceBackendFactory: { SenseVoiceEngine(helperPathProvider: { "/tmp/fake-helper" }, ffi: senseFFI, clock: { now }) },
        barPanelFactory: {
            let panel = FakeBarPanel()
            createdPanels.append(panel)
            return panel
        },
        themeProvider: { makeTheme(dark: false) },
        reduceMotionProvider: { true },
        openURL: { _ in },
        openAppAction: { _ in },
        autoScheduleTimer: autoScheduleTimer
    )

    return (
        coordinator,
        controller,
        perms,
        sysEvents,
        recorder,
        speechDriver,
        senseFFI,
        { createdPanels },
        { now = $0 },
        { engineChoice = $0 },
        { helperAvailable = $0 },
        { frontPID = $0 }
    )
}

func testRepair3_1_SameVoiceClientProxies() {
    let h = makeRepair3Harness()
    let coordinator = h.coordinator
    let controller = h.controller

    // 1a. Fresh proxy at every call, equal by `isEqual:`.
    let eqIDCounter = EqualProxyClient.Box(0)
    var latestEqProxy: EqualProxyClient?
    controller.currentClientProvider = {
        let p = EqualProxyClient(tag: "field-A", idCounter: eqIDCounter)
        latestEqProxy = p
        return p
    }
    let startEqProxy = EqualProxyClient(tag: "field-A", idCounter: eqIDCounter)
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: startEqProxy),
          "R3-1a: shortcut must start dictation even when live client is a fresh isEqual proxy")
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    check(coordinator.isRecordingAudio && coordinator.isHandlingSession,
          "R3-1a: dictation must be recording after fresh isEqual proxy start")

    // Poll multiple times with fresh proxies + simulate updatePredictionClient notification.
    for step in 1...4 {
        h.setNow(5000.0 + Double(step) * 0.05)
        coordinator.notifyFocusOrClientChanged(
            controller: controller,
            client: EqualProxyClient(tag: "field-A", idCounter: eqIDCounter),
            isActive: true
        )
        coordinator.pollTick()
        check(coordinator.isRecordingAudio && coordinator.isHandlingSession,
              "R3-1a: fresh isEqual proxy must survive poll and focus notification")
    }
    check(eqIDCounter.value == 0,
          "R3-1a: uniqueClientIdentifierString must NOT be called when isEqual: matches (got \(eqIDCounter.value))")

    let taskEq = h.speechDriver.tasks.last!
    taskEq.onResult(taskEq.id, "代理相等写入", true)
    h.setNow(5000.5)
    coordinator.pollTick()
    check(controller.insertedTexts == ["代理相等写入"],
          "R3-1a: finished text must be written via fresh isEqual proxy")
    check(controller.lastInsertedClient !== startEqProxy && controller.lastInsertedClient === latestEqProxy,
          "R3-1a: text must be written into the LIVE proxy now, not the kept initial proxy")
    check(eqIDCounter.value == 0, "R3-1a: still 0 uniqueClientIdentifierString calls for isEqual proxies")
    check(!coordinator.isHandlingSession)

    // 1b. Fresh proxy at every call, equal ONLY by `uniqueClientIdentifierString()`.
    controller.insertedTexts.removeAll()
    let idOnlyTotal = EqualProxyClient.Box(0)
    var latestIDProxy: IdentifierOnlyProxyClient?
    controller.currentClientProvider = {
        let p = IdentifierOnlyProxyClient(identifier: "doc-42", totalIDCalls: idOnlyTotal)
        latestIDProxy = p
        return p
    }
    let startIDProxy = IdentifierOnlyProxyClient(identifier: "doc-42", totalIDCalls: idOnlyTotal)
    h.setNow(5010.0)
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: startIDProxy),
          "R3-1b: shortcut must start dictation when live client matches only by uniqueClientIdentifierString")
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    check(coordinator.isRecordingAudio && coordinator.isHandlingSession,
          "R3-1b: dictation must be recording with identifier-only proxies")

    var ownerCallsAfterFirstPoll = 0
    for step in 1...5 {
        h.setNow(5010.0 + Double(step) * 0.05)
        coordinator.notifyFocusOrClientChanged(
            controller: controller,
            client: IdentifierOnlyProxyClient(identifier: "doc-42", totalIDCalls: idOnlyTotal),
            isActive: true
        )
        coordinator.pollTick()
        if step == 1 {
            ownerCallsAfterFirstPoll = startIDProxy.instanceIDCalls
        }
        check(coordinator.isRecordingAudio && coordinator.isHandlingSession,
              "R3-1b: identifier-only fresh proxy must survive poll and focus notification")
    }
    check(startIDProxy.instanceIDCalls == ownerCallsAfterFirstPoll,
          "R3-1b: owner uniqueClientIdentifierString must be cached across polls (\(ownerCallsAfterFirstPoll) -> \(startIDProxy.instanceIDCalls))")
    let taskID = h.speechDriver.tasks.last!
    taskID.onResult(taskID.id, "仅靠标识写入", true)
    h.setNow(5011.0)
    coordinator.pollTick()
    check(controller.insertedTexts == ["仅靠标识写入"],
          "R3-1b: finished text must be written for identifier-only proxies")
    check(controller.lastInsertedClient !== startIDProxy && controller.lastInsertedClient === latestIDProxy,
          "R3-1b: text must be written into the LIVE proxy now, not the kept one")
    check(startIDProxy.instanceIDCalls <= 2,
          "R3-1b: owner client's uniqueClientIdentifierString must be cached, not queried per poll (got \(startIDProxy.instanceIDCalls))")
    check(!coordinator.isHandlingSession)

    // Idle keys & focus notifications must NEVER query uniqueClientIdentifierString().
    let idCallsWhenIdle = idOnlyTotal.value
    let ordinaryKey = VoiceKeyEvent(keyCode: UInt16(kVK_ANSI_A), characters: "a", charactersIgnoringModifiers: "a")
    for _ in 0..<10 {
        check(!coordinator.handleKeyDown(
            ordinaryKey,
            controller: controller,
            client: IdentifierOnlyProxyClient(identifier: "doc-42", totalIDCalls: idOnlyTotal)
        ))
        coordinator.notifyFocusOrClientChanged(
            controller: controller,
            client: IdentifierOnlyProxyClient(identifier: "doc-42", totalIDCalls: idOnlyTotal),
            isActive: true
        )
    }
    check(idOnlyTotal.value == idCallsWhenIdle,
          "R3-1b: idle keys and idle focus updates must NEVER call uniqueClientIdentifierString()")

    // 1c. Same identifier + ANOTHER controller object = different field (must cancel!).
    h.setNow(5020.0)
    let otherController = FakeTextClientController()
    otherController.currentClientProvider = {
        IdentifierOnlyProxyClient(identifier: "doc-42", totalIDCalls: idOnlyTotal)
    }
    let ownerStart = IdentifierOnlyProxyClient(identifier: "doc-42", totalIDCalls: idOnlyTotal)
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: ownerStart))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    check(coordinator.isRecordingAudio && coordinator.isHandlingSession)
    coordinator.notifyFocusOrClientChanged(
        controller: otherController,
        client: IdentifierOnlyProxyClient(identifier: "doc-42", totalIDCalls: idOnlyTotal),
        isActive: true
    )
    check(!coordinator.isRecordingAudio && !coordinator.isHandlingSession,
          "R3-1c: same identifier on a different controller object must cancel dictation")

    // Empty identifier must NOT match two distinct objects.
    h.setNow(5030.0)
    let emptyA = IdentifierOnlyProxyClient(identifier: "", totalIDCalls: idOnlyTotal)
    let emptyB = IdentifierOnlyProxyClient(identifier: "", totalIDCalls: idOnlyTotal)
    controller.currentClientProvider = { emptyA }
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: emptyA))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    check(coordinator.isRecordingAudio)
    controller.currentClientProvider = { emptyB }
    h.setNow(5030.1)
    coordinator.pollTick()
    check(!coordinator.isRecordingAudio && !coordinator.isHandlingSession,
          "R3-1c: empty uniqueClientIdentifierString must never match a distinct object")

    // Pure Swift objects and ObjC proxies that raise NSException inside isEqual:/uniqueClientIdentifierString().
    final class PureSwiftClient {}
    let swiftA = PureSwiftClient()
    let swiftB = PureSwiftClient()
    check(sameVoiceClient(swiftA, swiftA), "R3-1d: pure Swift object must match itself")
    check(!sameVoiceClient(swiftA, swiftB), "R3-1d: distinct pure Swift objects must not match")

    final class ThrowingProxyClient: NSObject {
        override func isEqual(_ object: Any?) -> Bool {
            NSException(name: NSExceptionName("NSObjectInaccessibleException"), reason: "dead", userInfo: nil).raise()
            return false
        }
        @objc func uniqueClientIdentifierString() -> String {
            NSException(name: NSExceptionName("NSObjectInaccessibleException"), reason: "dead", userInfo: nil).raise()
            return "never"
        }
    }
    let throwingA = ThrowingProxyClient()
    let throwingB = ThrowingProxyClient()
    check(sameVoiceClient(throwingA, throwingA), "R3-1d: pointer identity short-circuits before throwing isEqual:")
    check(!sameVoiceClient(throwingA, throwingB), "R3-1d: NSException in isEqual:/uniqueClientIdentifierString must return false cleanly")
}

func testRepair3_2_ObjCExceptionRecovery() {
    let h = makeRepair3Harness()
    let coordinator = h.coordinator
    let controller = h.controller
    let client = NSObject()
    controller.currentClient = client

    // 2a. Real NSException raised during insertVoiceText (simulating IMKTextInput.insertText IPC failure).
    h.setNow(5100.0)
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    let task1 = h.speechDriver.tasks.last!
    task1.onResult(task1.id, "可能已写入", true)
    controller.onInsertText = { _ in
        NSException(
            name: NSExceptionName("NSObjectInaccessibleException"),
            reason: "host XPC died during insertText",
            userInfo: nil
        ).raise()
    }
    h.setNow(5100.5)
    coordinator.pollTick()
    controller.onInsertText = nil
    check(!coordinator.isHandlingSession && !coordinator.isRecordingAudio,
          "R3-2a: NSException during insertVoiceText must not wedge isWritingPendingCommit or isInPollTick")

    // Text that may have been written counts as written (must NOT retry on next dictation).
    controller.insertedTexts.removeAll()
    h.setNow(5101.0)
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    check(coordinator.isRecordingAudio && coordinator.isHandlingSession,
          "R3-2a: new dictation after NSException must start cleanly")
    let task2 = h.speechDriver.tasks.last!
    task2.onResult(task2.id, "异常后恢复", true)
    h.setNow(5101.5)
    coordinator.pollTick()
    check(controller.insertedTexts == ["异常后恢复"],
          "R3-2a: polling and text insertion must recover completely after NSException")
    check(!coordinator.isHandlingSession && !coordinator.isRecordingAudio)

    // 2b. Real NSException raised during voiceContextSnapshot (simulating selectedRange/attributes failure)
    // while recording -> must close mic immediately (< 1 s) and not stick isInPollTick.
    h.setNow(5110.0)
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    check(coordinator.isRecordingAudio)
    let stopsBefore = h.recorder.stopCount
    controller.onVoiceContextSnapshot = {
        NSException(
            name: NSExceptionName("NSPortTimeoutException"),
            reason: "host timed out in attributes/selectedRange",
            userInfo: nil
        ).raise()
    }
    h.setNow(5110.1)
    coordinator.pollTick()
    controller.onVoiceContextSnapshot = nil
    check(!coordinator.isRecordingAudio && h.recorder.stopCount > stopsBefore,
          "R3-2b: NSException in context query must close microphone immediately")
    check(!coordinator.isHandlingSession, "R3-2b: session must not be stuck after context NSException")

    // Subsequent dictation still polls and writes normally.
    controller.insertedTexts.removeAll()
    h.setNow(5112.0)
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    let task3 = h.speechDriver.tasks.last!
    task3.onResult(task3.id, "快照异常后恢复", true)
    h.setNow(5112.5)
    coordinator.pollTick()
    check(controller.insertedTexts == ["快照异常后恢复"])

    // 2c. Real NSException during commitCompositionForVoice (setMarkedText) after 10 s open composition.
    h.setNow(5120.0)
    controller.hasComposition = true
    controller.hasMarkedText = true
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    // Reopen composition while dictating.
    controller.hasComposition = true
    controller.hasMarkedText = true
    let task4 = h.speechDriver.tasks.last!
    task4.onResult(task4.id, "组合异常", true)
    h.setNow(5120.5)
    coordinator.pollTick()
    controller.onCommitComposition = {
        NSException(
            name: NSExceptionName("NSObjectInaccessibleException"),
            reason: "setMarkedText raised",
            userInfo: nil
        ).raise()
    }
    h.setNow(5130.6) // >= 10 s waiting on composition
    coordinator.pollTick()
    controller.onCommitComposition = nil
    controller.hasComposition = false
    controller.hasMarkedText = false
    check(!coordinator.isHandlingSession && !coordinator.isRecordingAudio,
          "R3-2c: NSException in commitCompositionForVoice must not wedge coordinator")

    // 2d. Normal nested case (host calls back into coordinator during insertVoiceText) still writes once.
    controller.insertedTexts.removeAll()
    h.setNow(5140.0)
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    let task5 = h.speechDriver.tasks.last!
    task5.onResult(task5.id, "正常重入只写一次", true)
    var nestedCalls = 0
    controller.onInsertText = { _ in
        guard nestedCalls < 2 else { return }
        nestedCalls += 1
        coordinator.notifyCompositionChanged(controller: controller)
        coordinator.pollTick()
    }
    h.setNow(5140.5)
    coordinator.pollTick()
    controller.onInsertText = nil
    check(controller.insertedTexts == ["正常重入只写一次"],
          "R3-2d: normal nested callback during insertText must still write exactly once")
}

func testRepair3_3_RefusedTextSessionIsolation() {
    let h = makeRepair3Harness()
    let coordinator = h.coordinator
    let controller = h.controller
    let client = NSObject()
    controller.currentClient = client

    // Dictation #1 finishes "已取消旧句". During refused insertVoiceText, a nested cancelAll +
    // new Dictation #2 starts in the EXACT SAME field (same controller, client, PID).
    h.setNow(5200.0)
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    let task1 = h.speechDriver.tasks.last!
    task1.onResult(task1.id, "已取消旧句", true)

    controller.refuseInsert = true
    var restartedInsideRefusal = false
    controller.onRefusedInsertText = { _ in
        guard !restartedInsideRefusal else { return }
        restartedInsideRefusal = true
        coordinator.cancelForDeactivate(controller: controller)
        controller.refuseInsert = false
        h.setNow(5200.6)
        _ = coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client)
        _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    }
    h.setNow(5200.5)
    coordinator.pollTick()
    controller.onRefusedInsertText = nil
    check(restartedInsideRefusal, "R3-3: setup must have restarted Dictation #2 during refusal")

    // Next poll tick must NOT write Dictation #1's cancelled text into Dictation #2!
    h.setNow(5200.7)
    coordinator.pollTick()
    check(controller.insertedTexts.isEmpty,
          "R3-3: refused text from Dictation #1 must NEVER leak into Dictation #2 (got \(controller.insertedTexts))")
    check(coordinator.isRecordingAudio, "R3-3: Dictation #2 must remain recording")

    // Dictation #2 finishes with its own text -> only Dictation #2's text is written.
    let task2 = h.speechDriver.tasks.last!
    task2.onResult(task2.id, "新会话文本", true)
    h.setNow(5201.0)
    coordinator.pollTick()
    check(controller.insertedTexts == ["新会话文本"],
          "R3-3: only Dictation #2 text should be written (got \(controller.insertedTexts))")

    // Also verify direct VoiceSessionPolicy.Owner sessionID isolation (catches M7).
    var directPolicy = VoiceSessionPolicy()
    let directClient = NSObject()
    directPolicy.setOwner(VoiceSessionPolicy.Owner(client: directClient, hostPID: 4242, sessionID: 1))
    directPolicy.enqueuePendingCommit(text: "会话1旧句", now: 10.0)
    guard case let .writeText(takenPending) = directPolicy.nextPendingCommitAction(
        now: 10.1,
        hasComposition: false,
        canWriteField: true
    ) else {
        fail("R3-3: expected .writeText for session 1")
    }
    directPolicy.resetSession()
    check(!directPolicy.restoreRefusedPendingCommit(takenPending, now: 10.2),
          "R3-3: refused text must not restore into a cancelled session")
    directPolicy.setOwner(VoiceSessionPolicy.Owner(client: directClient, hostPID: 4242, sessionID: 2))
    check(!directPolicy.restoreRefusedPendingCommit(takenPending, now: 10.2),
          "R3-3: refused text from session 1 must not restore into session 2 in the same field")
    check(!directPolicy.hasPendingCommit)
}

func testRepair3_4_ReentrantNewDictationAfterWrite() {
    let h = makeRepair3Harness()
    let coordinator = h.coordinator
    let controller = h.controller
    let client = NSObject()
    controller.currentClient = client

    // 4a. Reentrant voice shortcut inside insertVoiceText during pollTick() starts Dictation #2.
    h.setNow(5300.0)
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    let task1 = h.speechDriver.tasks.last!
    task1.onResult(task1.id, "句1", true)

    var triggered4a = false
    controller.onInsertText = { _ in
        guard !triggered4a else { return }
        triggered4a = true
        h.setNow(5300.55)
        _ = coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client)
        _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    }
    h.setNow(5300.5)
    coordinator.pollTick()
    controller.onInsertText = nil
    check(controller.insertedTexts == ["句1"], "R3-4a: Dictation #1 text must be written once")
    check(h.speechDriver.tasks.count == 2, "R3-4a: Dictation #2 must have started")
    check(coordinator.isRecordingAudio && coordinator.isHandlingSession,
          "R3-4a: outer pollTick must NOT tear down Dictation #2 started inside insertVoiceText")
    check(h.speechDriver.tasks.last!.cancelCalls == 0 && h.speechDriver.tasks.last!.endAudioCalls == 0,
          "R3-4a: Dictation #2 speech task must remain untouched")
    coordinator.cancelForDeactivate(controller: controller)

    // 4b. Reentrant voice shortcut inside insertVoiceText during outer toggle() starts Dictation #2.
    controller.insertedTexts.removeAll()
    h.setNow(5310.0)
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    let task3 = h.speechDriver.tasks.last!
    task3.onResult(task3.id, "句2", true)

    let tasksBefore4b = h.speechDriver.tasks.count
    var triggered4b = false
    controller.onInsertText = { _ in
        guard !triggered4b else { return }
        triggered4b = true
        h.setNow(5310.55)
        _ = coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client)
        _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    }
    h.setNow(5310.5)
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    controller.onInsertText = nil
    check(controller.insertedTexts == ["句2"], "R3-4b: Dictation #1 text must be written once")
    check(h.speechDriver.tasks.count == tasksBefore4b + 1, "R3-4b: Dictation #2 must have started")
    check(coordinator.isRecordingAudio && coordinator.isHandlingSession,
          "R3-4b: outer toggle() must NOT stop Dictation #2 started inside insertVoiceText")
    check(h.speechDriver.tasks.last!.endAudioCalls == 0 && h.speechDriver.tasks.last!.cancelCalls == 0,
          "R3-4b: Dictation #2 task must not receive endAudio/cancel from outer toggle()")
    coordinator.cancelForDeactivate(controller: controller)
}

func testRepair3_5_ErrorBarPermissionAndEngineSwitch() {
    let h = makeRepair3Harness(autoScheduleTimer: true)
    let coordinator = h.coordinator
    let controller = h.controller
    let client = NSObject()
    controller.currentClient = client

    // 5a. While an error bar is showing (e.g. senseVoice no_model), switch to system whose
    // speech permission is `.notDetermined`, press shortcut -> bar hidden and polling ends immediately!
    h.setEngine(.senseVoice)
    h.senseFFI.missingModel = true
    h.setNow(5400.0)
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    check(h.panels().last?.isVisible == true
          && coordinator.hasBarPanelAllocated
          && coordinator.isPolling
          && coordinator.isHandlingSession,
          "R3-5a: error bar and polling must be active before engine switch")

    h.setEngine(.system)
    h.perms.decision = .requestSpeechRecognition
    h.setNow(5400.5)
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client))
    check(h.panels().last?.isVisible == false,
          "R3-5a: error bar must be hidden immediately in permission request path")
    check(!coordinator.hasBarPanelAllocated,
          "R3-5a: bar panel must be released in permission request path")
    check(!coordinator.isPolling,
          "R3-5a: polling must stop immediately in permission request path")
    check(!coordinator.isHandlingSession,
          "R3-5a: session must end in permission request path")
    h.senseFFI.missingModel = false
    h.perms.decision = .grant

    // 5b. System dictation is listening; user switches to senseVoice when helper is missing;
    // pressing the shortcut must STILL stop the active system dictation!
    h.setEngine(.system)
    h.setNow(5410.0)
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client))
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    check(coordinator.isRecordingAudio && coordinator.isHandlingSession)
    let activeSysTask = h.speechDriver.tasks.last!

    h.setEngine(.senseVoice)
    h.setHelperAvailable(false)
    h.recorder.emitAudio([1, 2], now: 5410.8)
    h.setNow(5411.0)
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client),
          "R3-5b: shortcut during active system dictation must be consumed even when switched engine helper is missing")
    _ = coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R))
    check(coordinator.isRecordingAudio && h.panels().last?.lastView?.phase == .converting && activeSysTask.endAudioCalls == 0,
          "R3-5b: shortcut must enter converting immediately and keep recording for the 150 ms tail")
    h.setNow(5411.15)
    coordinator.pollTick()
    check(!coordinator.isRecordingAudio && activeSysTask.endAudioCalls == 1,
          "R3-5b: shortcut must stop the running system dictation after the 150 ms tail")
    activeSysTask.onResult(activeSysTask.id, "切引擎仍正常结束", true)
    h.setNow(5411.2)
    coordinator.pollTick()
    check(controller.insertedTexts == ["切引擎仍正常结束"])
    check(!coordinator.isHandlingSession)

    // Once idle with missing helper, shortcut passes through to host program.
    check(!coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client),
          "R3-5b: when idle and new engine helper is missing, shortcut must pass through")
}

// MARK: - Manual Stop Tail (150 ms) Tests

func testManualStopTail() {
    var now: TimeInterval = 6000.0
    var secureInput = false
    var frontPID: Int32? = 4242
    var engineChoice: KeyTaoVoiceEngine = .system

    let perms = FakePermissionChecker()
    let sysEvents = FakeSystemEventsObserver()
    let recorder = FakeAudioCapture()
    let speechDriver = FakeSpeechRecognizerDriver()
    let senseFFI = FakeSenseVoiceFFI()
    var createdPanels: [FakeBarPanel] = []
    let controller = FakeTextClientController()
    let client = NSObject()
    controller.currentClient = client

    let coordinator = VoiceDictationCoordinator(
        permissionChecker: perms,
        systemEvents: sysEvents,
        clock: { now },
        isSecureInput: { secureInput },
        frontmostHostPID: { frontPID },
        currentProcessPID: 100,
        shortcutsProvider: { .defaults },
        engineChoiceProvider: { _ in engineChoice },
        helperAvailableProvider: { true },
        recorderFactory: { recorder },
        systemBackendFactory: { SystemVoiceEngine(driverFactory: { speechDriver }, clock: { now }) },
        senseVoiceBackendFactory: { SenseVoiceEngine(helperPathProvider: { "/tmp/fake-helper" }, ffi: senseFFI, clock: { now }) },
        barPanelFactory: {
            let panel = FakeBarPanel()
            createdPanels.append(panel)
            return panel
        },
        themeProvider: { makeTheme(dark: false) },
        reduceMotionProvider: { true },
        openURL: { _ in },
        openAppAction: { _ in },
        autoScheduleTimer: false
    )

    // 1. System recognizer: numbered samples during 150 ms tail arrive in order before stop -> endAudio once;
    //    bar shows converting immediately at the press; 2 s auto-pause does NOT cut the tail short.
    var events: [String] = []
    recorder.onStop = { events.append("recorder_stop") }
    now = 6000.0
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client))
    check(coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R)))
    let sysTask1 = speechDriver.tasks.last!
    sysTask1.onAppend = { batch in events.append("sys_samples:\(batch)") }
    sysTask1.onEndAudio = { events.append("sys_end_audio") }

    // Emit pre-press numbered samples and a partial at t=6000.05; press stop at t=6002.00 (1.95 s later).
    now = 6000.05
    recorder.emitAudio([1, 2, 3], now: now)
    sysTask1.onResult(sysTask1.id, "你好", false)
    now = 6000.90
    recorder.emitAudio([4, 5, 6], now: now)
    now = 6001.80
    recorder.emitAudio([7, 8, 9], now: now)
    coordinator.pollTick()
    check(createdPanels.last?.lastView?.phase == .listening)

    // Second press at t=6002.00 (only 50 ms before the 2 s auto-pause would expire).
    now = 6002.00
    let stopsBeforeSys = recorder.stopCount
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client))
    check(coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R)))
    check(createdPanels.last?.lastView?.phase == .converting,
          "tail-sys: bar must show converting immediately at the 2nd press")
    check(createdPanels.last?.lastView?.text == "你好",
          "tail-sys: bar must keep current text at the 2nd press")
    check(coordinator.isRecordingAudio && recorder.stopCount == stopsBeforeSys,
          "tail-sys: recorder must keep running during the 150 ms tail")
    check(sysTask1.endAudioCalls == 0,
          "tail-sys: endAudio must NOT be called before the 150 ms tail finishes")

    // Tail buffers at +50 ms, +100 ms, +140 ms must all reach the recognizer in order.
    now = 6002.05
    recorder.emitAudio([10, 11, 12], now: now)
    coordinator.pollTick()
    check(coordinator.isRecordingAudio && sysTask1.endAudioCalls == 0,
          "tail-sys: recorder must still run at +50 ms (and 2 s auto-pause must not preempt tail)")

    now = 6002.10
    recorder.emitAudio([13, 14, 15], now: now)
    coordinator.pollTick()
    check(coordinator.isRecordingAudio && sysTask1.endAudioCalls == 0,
          "tail-sys: recorder must still run at +100 ms")

    now = 6002.14
    recorder.emitAudio([16, 17, 18], now: now)
    coordinator.pollTick()
    check(coordinator.isRecordingAudio && sysTask1.endAudioCalls == 0,
          "tail-sys: recorder must still run at +140 ms")

    // At +150 ms: recorder stops first, then endAudio runs once; samples after stop are dropped.
    now = 6002.15
    coordinator.pollTick()
    check(!coordinator.isRecordingAudio && recorder.stopCount == stopsBeforeSys + 1,
          "tail-sys: recorder must stop at +150 ms")
    check(sysTask1.endAudioCalls == 1,
          "tail-sys: endAudio must be called exactly once at +150 ms")
    recorder.emitAudio([99, 100], now: 6002.16)
    check(sysTask1.appendedSamples == Array(Int16(1)...Int16(18)),
          "tail-sys: expected numbered samples 1...18 in order, got \(sysTask1.appendedSamples)")
    check(events == [
        "sys_samples:[1, 2, 3]",
        "sys_samples:[4, 5, 6]",
        "sys_samples:[7, 8, 9]",
        "sys_samples:[10, 11, 12]",
        "sys_samples:[13, 14, 15]",
        "sys_samples:[16, 17, 18]",
        "recorder_stop",
        "sys_end_audio",
    ], "tail-sys: exact order must be samples -> recorder_stop -> endAudio, got \(events)")
    check(createdPanels.last?.lastView?.phase == .converting,
          "tail-sys: bar must remain in converting after tail ends")

    // Extra poll ticks do NOT call endAudio a second time.
    now = 6002.25
    coordinator.pollTick()
    check(sysTask1.endAudioCalls == 1)

    sysTask1.onResult(sysTask1.id, "你好呀", true)
    now = 6002.30
    coordinator.pollTick()
    check(controller.insertedTexts == ["你好呀"])
    check(!coordinator.isHandlingSession && !coordinator.isPolling)

    // 2. SenseVoice recognizer: numbered samples during 150 ms tail arrive in order before stop -> Finish once;
    //    bar shows converting immediately at the press.
    engineChoice = .senseVoice
    controller.insertedTexts.removeAll()
    senseFFI.pushedSamples.removeAll()
    events.removeAll()
    senseFFI.onPush = { batch in events.append("sv_samples:\(batch)") }
    senseFFI.onFinish = { events.append("sv_finish") }

    now = 6010.0
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client))
    check(coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R)))
    senseFFI.emitReady()
    senseFFI.emitUpdate("本地识别")
    coordinator.pollTick()
    check(createdPanels.last?.lastView?.phase == .listening)

    recorder.emitAudio([101, 102, 103], now: 6010.10)
    recorder.emitAudio([104, 105, 106], now: 6010.20)

    now = 6010.50
    let stopsBeforeSV = recorder.stopCount
    let finishesBeforeSV = senseFFI.finishCount
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client))
    check(coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R)))
    check(createdPanels.last?.lastView?.phase == .converting,
          "tail-sv: bar must show converting immediately at the 2nd press")
    check(createdPanels.last?.lastView?.text == "本地识别")
    check(coordinator.isRecordingAudio && recorder.stopCount == stopsBeforeSV,
          "tail-sv: recorder must keep running during the 150 ms tail")
    check(senseFFI.finishCount == finishesBeforeSV,
          "tail-sv: Finish must NOT be sent before the 150 ms tail finishes")

    now = 6010.55
    recorder.emitAudio([107, 108, 109], now: now)
    coordinator.pollTick()
    check(coordinator.isRecordingAudio && senseFFI.finishCount == finishesBeforeSV)

    now = 6010.60
    recorder.emitAudio([110, 111, 112], now: now)
    senseFFI.emitUpdate("本地识别尾音")
    coordinator.pollTick()
    check(coordinator.isRecordingAudio && senseFFI.finishCount == finishesBeforeSV)
    check(createdPanels.last?.lastView?.phase == .converting && createdPanels.last?.lastView?.text == "本地识别尾音",
          "tail-sv: bar must stay converting while reflecting updated text during tail")

    now = 6010.64
    recorder.emitAudio([113, 114, 115], now: now)
    coordinator.pollTick()
    check(coordinator.isRecordingAudio && senseFFI.finishCount == finishesBeforeSV)

    now = 6010.65
    coordinator.pollTick()
    check(!coordinator.isRecordingAudio && recorder.stopCount == stopsBeforeSV + 1,
          "tail-sv: recorder must stop at +150 ms")
    check(senseFFI.finishCount == finishesBeforeSV + 1,
          "tail-sv: Finish must be sent exactly once at +150 ms")
    recorder.emitAudio([999, 1000], now: 6010.66)
    check(senseFFI.pushedSamples == Array(Int16(101)...Int16(115)),
          "tail-sv: expected numbered samples 101...115 in order, got \(senseFFI.pushedSamples)")
    check(events == [
        "sv_samples:[101, 102, 103]",
        "sv_samples:[104, 105, 106]",
        "sv_samples:[107, 108, 109]",
        "sv_samples:[110, 111, 112]",
        "sv_samples:[113, 114, 115]",
        "recorder_stop",
        "sv_finish",
    ], "tail-sv: exact order must be samples -> recorder_stop -> finish, got \(events)")

    senseFFI.emitDone("本地识别尾音。")
    now = 6010.75
    coordinator.pollTick()
    check(controller.insertedTexts == ["本地识别尾音。"])
    check(!coordinator.isHandlingSession && !coordinator.isPolling)
    senseFFI.onPush = nil
    senseFFI.onFinish = nil
    recorder.onStop = nil

    // 3. Third press during the tail does nothing new (both System and SenseVoice).
    for mode: KeyTaoVoiceEngine in [.system, .senseVoice] {
        engineChoice = mode
        controller.insertedTexts.removeAll()
        senseFFI.pushedSamples.removeAll()
        now = mode == .system ? 6020.0 : 6030.0
        check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client))
        check(coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R)))
        if mode == .senseVoice {
            senseFFI.emitReady()
            coordinator.pollTick()
        }
        let sysTask = speechDriver.tasks.last
        let finishesBefore = senseFFI.finishCount
        let stopsBefore = recorder.stopCount
        recorder.emitAudio([1, 2], now: now + 0.1)

        // 2nd press starts 150 ms tail.
        let tPress = now + 0.5
        now = tPress
        check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client))
        check(coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R)))
        check(coordinator.isRecordingAudio && createdPanels.last?.lastView?.phase == .converting)

        // 3rd press at +60 ms is swallowed and does nothing new.
        now = tPress + 0.06
        check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client),
              "tail-3rd(\(mode)): 3rd press must be swallowed")
        check(coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R)),
              "tail-3rd(\(mode)): 3rd press keyUp must be swallowed")
        check(coordinator.isRecordingAudio && recorder.stopCount == stopsBefore,
              "tail-3rd(\(mode)): 3rd press must not stop recorder early")
        if mode == .system {
            check(sysTask!.endAudioCalls == 0, "tail-3rd(system): 3rd press must not call endAudio early")
        } else {
            check(senseFFI.finishCount == finishesBefore, "tail-3rd(senseVoice): 3rd press must not send Finish early")
        }

        // Tail sample at +100 ms still arrives!
        now = tPress + 0.10
        recorder.emitAudio([3, 4], now: now)
        coordinator.pollTick()
        check(coordinator.isRecordingAudio)

        // Tail still expires at original tPress + 150 ms (NOT extended by 3rd press).
        now = tPress + 0.15
        coordinator.pollTick()
        check(!coordinator.isRecordingAudio && recorder.stopCount == stopsBefore + 1,
              "tail-3rd(\(mode)): tail must finish at original +150 ms, not extended by 3rd press")
        if mode == .system {
            check(sysTask!.endAudioCalls == 1)
            check(sysTask!.appendedSamples == [1, 2, 3, 4])
            sysTask!.onResult(sysTask!.id, "第三次按键无副作用", true)
        } else {
            check(senseFFI.finishCount == finishesBefore + 1)
            check(senseFFI.pushedSamples == [1, 2, 3, 4])
            senseFFI.emitDone("第三次按键无副作用")
        }
        now = tPress + 0.25
        coordinator.pollTick()
        check(controller.insertedTexts == ["第三次按键无副作用"])
        check(!coordinator.isHandlingSession)
    }

    // 4. Cancel during the tail (Esc, focus change, password field, sleep/lock, another app)
    //    ends tail at once without text, and a press after that starts cleanly.
    enum TailCancelKind: CaseIterable {
        case escape
        case focusChangeNotify
        case focusChangePoll
        case passwordKeyDown
        case passwordPoll
        case sleepOrLock
        case anotherApp
    }

    engineChoice = .system
    for (idx, kind) in TailCancelKind.allCases.enumerated() {
        controller.insertedTexts.removeAll()
        controller.currentClient = client
        controller.isActive = true
        controller.hostPID = 4242
        frontPID = 4242
        secureInput = false

        now = 6100.0 + Double(idx) * 10.0
        check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client))
        check(coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R)))
        let task = speechDriver.tasks.last!
        task.onResult(task.id, "不应写入", false)
        recorder.emitAudio([1, 2], now: now + 0.1)

        // 2nd press starts 150 ms tail.
        let tPress = now + 0.5
        now = tPress
        check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client))
        check(coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R)))
        check(coordinator.isRecordingAudio && createdPanels.last?.lastView?.phase == .converting)

        now = tPress + 0.05
        switch kind {
        case .escape:
            check(coordinator.handleKeyDown(makeEscKey(), controller: controller, client: client))
            check(coordinator.handleKeyDown(makeEscKey(isRepeat: true), controller: controller, client: client))
            check(coordinator.handleKeyUp(keyCode: UInt16(kVK_Escape)))
        case .focusChangeNotify:
            let otherClient = NSObject()
            coordinator.notifyFocusOrClientChanged(controller: controller, client: otherClient, isActive: true)
        case .focusChangePoll:
            controller.currentClient = NSObject()
            coordinator.pollTick()
            controller.currentClient = client
        case .passwordKeyDown:
            secureInput = true
            check(!coordinator.handleKeyDown(
                VoiceKeyEvent(keyCode: UInt16(kVK_ANSI_A), characters: "a", charactersIgnoringModifiers: "a"),
                controller: controller,
                client: client
            ))
            secureInput = false
        case .passwordPoll:
            secureInput = true
            coordinator.pollTick()
            secureInput = false
        case .sleepOrLock:
            sysEvents.fireEvent()
        case .anotherApp:
            frontPID = 9999
            controller.hostPID = 9999
            coordinator.pollTick()
            frontPID = 4242
            controller.hostPID = 4242
        }

        check(!coordinator.isRecordingAudio && !coordinator.isHandlingSession && !sysEvents.isObserving,
              "tail-cancel(\(kind)): must end tail at once")
        check(task.endAudioCalls == 0 && task.cancelCalls == 1,
              "tail-cancel(\(kind)): must cancel backend without calling endAudio")
        // Late samples and advancing past +150 ms do nothing and write nothing.
        recorder.emitAudio([50, 51], now: tPress + 0.08)
        now = tPress + 0.20
        task.onResult(task.id, "迟到文本", true)
        check(controller.insertedTexts.isEmpty, "tail-cancel(\(kind)): must write no text")

        // A press right after cancel starts a fresh dictation cleanly!
        now = tPress + 0.25
        check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client))
        check(coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R)))
        check(coordinator.isRecordingAudio && coordinator.isHandlingSession,
              "tail-cancel(\(kind)): press after cancel must start a fresh dictation")
        coordinator.cancelForDeactivate(controller: controller)
    }

    // Also verify Esc and focus change during tail on SenseVoice (no Finish sent, no text written).
    engineChoice = .senseVoice
    for cancelByEsc in [true, false] {
        controller.insertedTexts.removeAll()
        now = cancelByEsc ? 6200.0 : 6210.0
        check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client))
        check(coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R)))
        senseFFI.emitReady()
        senseFFI.emitUpdate("本地取消前")
        coordinator.pollTick()
        let finishesBefore = senseFFI.finishCount
        let cancelsBefore = senseFFI.cancelCount
        now += 0.5
        check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client))
        check(coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R)))
        check(coordinator.isRecordingAudio && createdPanels.last?.lastView?.phase == .converting)

        now += 0.05
        if cancelByEsc {
            check(coordinator.handleKeyDown(makeEscKey(), controller: controller, client: client))
            check(coordinator.handleKeyUp(keyCode: UInt16(kVK_Escape)))
        } else {
            coordinator.notifyFocusOrClientChanged(controller: controller, client: NSObject(), isActive: true)
        }
        check(!coordinator.isRecordingAudio && !coordinator.isHandlingSession)
        check(senseFFI.finishCount == finishesBefore && senseFFI.cancelCount == cancelsBefore + 1,
              "tail-cancel-sv: must cancel without sending Finish")
        check(controller.insertedTexts.isEmpty)
    }

    // 5. Automatic ends (2 s pause, 6 s silence, 55 s server limit, SenseVoice auto-end) need NO tail.
    engineChoice = .system
    // 5a. 2 s pause after text.
    now = 6300.0
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client))
    check(coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R)))
    let autoTask2s = speechDriver.tasks.last!
    autoTask2s.onResult(autoTask2s.id, "两秒停顿", false)
    now = 6301.9
    recorder.emitAudio([1], now: now)
    coordinator.pollTick()
    check(coordinator.isRecordingAudio && autoTask2s.endAudioCalls == 0)
    now = 6302.0
    coordinator.pollTick()
    check(!coordinator.isRecordingAudio && autoTask2s.endAudioCalls == 1,
          "auto-end 2s: must stop recorder and call endAudio immediately with no tail")
    coordinator.cancelForDeactivate(controller: controller)

    // 5b. 6 s silence without text.
    now = 6310.0
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client))
    check(coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R)))
    let autoTask6s = speechDriver.tasks.last!
    for s in 1...5 {
        now = 6310.0 + Double(s) * 0.9
        recorder.emitAudio([0], now: now)
        coordinator.pollTick()
    }
    now = 6315.4
    recorder.emitAudio([0], now: now)
    now = 6316.0
    coordinator.pollTick()
    check(!coordinator.isRecordingAudio && autoTask6s.endAudioCalls == 1,
          "auto-end 6s: must stop recorder and call endAudio immediately with no tail")
    coordinator.cancelForDeactivate(controller: controller)

    // 5c. 55 s server limit (onDevice == false).
    speechDriver.supportsOnDeviceRecognition = false
    now = 6400.0
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client))
    check(coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R)))
    let autoTask55s = speechDriver.tasks.last!
    now = 6454.5
    autoTask55s.onResult(autoTask55s.id, "五十五秒", false)
    recorder.emitAudio([1], now: now)
    coordinator.pollTick()
    check(coordinator.isRecordingAudio && autoTask55s.endAudioCalls == 0)
    now = 6455.0
    coordinator.pollTick()
    check(!coordinator.isRecordingAudio && autoTask55s.endAudioCalls == 1,
          "auto-end 55s: must stop recorder and call endAudio immediately with no tail")
    coordinator.cancelForDeactivate(controller: controller)
    speechDriver.supportsOnDeviceRecognition = true

    // 5d. SenseVoice automatic end (helper sends Converting for 2 s pause / 6 s silence / 5 min cap).
    engineChoice = .senseVoice
    now = 6500.0
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client))
    check(coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R)))
    senseFFI.emitReady()
    coordinator.pollTick()
    check(coordinator.isRecordingAudio)
    let finishesBeforeAutoSV = senseFFI.finishCount
    senseFFI.emitConverting("自动结束")
    now = 6500.1
    coordinator.pollTick()
    check(!coordinator.isRecordingAudio && senseFFI.finishCount == finishesBeforeAutoSV,
          "auto-end sv: must close mic immediately with no tail and no extra Finish")
    coordinator.cancelForDeactivate(controller: controller)

    // 6. Real VoiceAudioRecorder + FakeAudioQueueDriver + real timer/RunLoop:
    //    numbered samples emitted from audio thread during 150 ms tail arrive in order before
    //    endAudio, mic closes <= 250 ms after press without blocking main thread, and no timer stays when idle.
    let realDriver = FakeAudioQueueDriver()
    let realAudioQueue = DispatchQueue(label: "test.voice.tail.realtime")
    let realSpeechDriver = FakeSpeechRecognizerDriver()
    let realPerms = FakePermissionChecker()
    let realSysEvents = FakeSystemEventsObserver()
    let realController = FakeTextClientController()
    let realClient = NSObject()
    realController.currentClient = realClient
    var realPanels: [FakeBarPanel] = []

    let realCoordinator = VoiceDictationCoordinator(
        permissionChecker: realPerms,
        systemEvents: realSysEvents,
        clock: { ProcessInfo.processInfo.systemUptime },
        isSecureInput: { false },
        frontmostHostPID: { 4242 },
        currentProcessPID: 100,
        shortcutsProvider: { .defaults },
        engineChoiceProvider: { _ in .system },
        helperAvailableProvider: { true },
        recorderFactory: {
            VoiceAudioRecorder(
                driver: realDriver,
                clock: { ProcessInfo.processInfo.systemUptime },
                dispatchCallback: { block in DispatchQueue.main.async(execute: block) },
                queue: realAudioQueue
            )
        },
        systemBackendFactory: {
            SystemVoiceEngine(
                driverFactory: { realSpeechDriver },
                clock: { ProcessInfo.processInfo.systemUptime }
            )
        },
        senseVoiceBackendFactory: {
            SenseVoiceEngine(helperPathProvider: { nil }, ffi: FakeSenseVoiceFFI())
        },
        barPanelFactory: {
            let p = FakeBarPanel()
            realPanels.append(p)
            return p
        },
        themeProvider: { makeTheme(dark: false) },
        reduceMotionProvider: { true },
        openURL: { _ in },
        openAppAction: { _ in },
        autoScheduleTimer: true
    )

    check(realCoordinator.handleKeyDown(makeVoiceShortcutKey(), controller: realController, client: realClient))
    check(realCoordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R)))
    realAudioQueue.sync {}
    let aqSession = realDriver.createdSessions.last!
    let rtTask = realSpeechDriver.tasks.last!

    let disposeLock = NSLock()
    var disposedAt: TimeInterval?
    aqSession.onDispose = {
        disposeLock.lock()
        disposedAt = ProcessInfo.processInfo.systemUptime
        disposeLock.unlock()
    }

    aqSession.emit([1, 2, 3, 4])
    rtTask.onResult(rtTask.id, "实测尾音", false)

    let pressAt = ProcessInfo.processInfo.systemUptime
    check(realCoordinator.handleKeyDown(makeVoiceShortcutKey(), controller: realController, client: realClient))
    let pressReturnDuration = ProcessInfo.processInfo.systemUptime - pressAt
    check(pressReturnDuration < 0.05, "tail-rt: 2nd press must not block main thread (took \(pressReturnDuration)s)")
    check(realCoordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R)))
    check(realPanels.last?.lastView?.phase == .converting, "tail-rt: bar must show converting immediately")
    check(realCoordinator.isRecordingAudio && rtTask.endAudioCalls == 0)

    // Emit tail buffers from a background queue at ~40 ms and ~100 ms after press,
    // mimicking real AudioQueue 50 ms callbacks.
    let bgEmitter = DispatchQueue(label: "test.voice.tail.bg-emit")
    bgEmitter.asyncAfter(deadline: .now() + 0.04) {
        aqSession.emit([5, 6, 7, 8])
    }
    bgEmitter.asyncAfter(deadline: .now() + 0.10) {
        aqSession.emit([9, 10, 11, 12])
    }

    let deadline = pressAt + 0.40
    while ProcessInfo.processInfo.systemUptime < deadline {
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005))
        disposeLock.lock()
        let done = disposedAt != nil && rtTask.endAudioCalls == 1
        disposeLock.unlock()
        if done { break }
    }

    disposeLock.lock()
    let capturedDisposeAt = disposedAt
    disposeLock.unlock()
    check(capturedDisposeAt != nil, "tail-rt: AudioQueue must be stopped and disposed")
    let closeDelay = capturedDisposeAt! - pressAt
    check(closeDelay >= 0.14 && closeDelay <= 0.25,
          "tail-rt: mic must close after 150 ms tail and <= 250 ms after press (got \(Int(closeDelay * 1000)) ms)")
    check(!realCoordinator.isRecordingAudio && rtTask.endAudioCalls == 1)
    check(rtTask.appendedSamples == Array(Int16(1)...Int16(12)),
          "tail-rt: all numbered tail samples must reach recognizer in order, got \(rtTask.appendedSamples)")

    rtTask.onResult(rtTask.id, "实测尾音完整", true)
    realCoordinator.pollTick()
    check(realController.insertedTexts == ["实测尾音完整"])
    check(!realCoordinator.isHandlingSession && !realCoordinator.isPolling,
          "tail-rt: no polling timer may remain when idle")
    realCoordinator.cancelForShutdown()
}

func testTinyAsrMacEngineSelectionMissingModelAndTakeover() {
    // 1. KeyTaoVoiceEngine parsing, isOffline, missingModelText, and unknown -> .system.
    check(KeyTaoVoiceEngine.fromSetting(nil) == .system)
    check(KeyTaoVoiceEngine.fromSetting("") == .system)
    check(KeyTaoVoiceEngine.fromSetting("system") == .system)
    check(KeyTaoVoiceEngine.fromSetting("sensevoice") == .senseVoice)
    check(KeyTaoVoiceEngine.fromSetting("tinyasr") == .tinyasr)
    check(KeyTaoVoiceEngine.fromSetting("  TinyASR  ") == .tinyasr)
    check(KeyTaoVoiceEngine.fromSetting("nonsense-engine") == .system)

    check(!KeyTaoVoiceEngine.system.isOffline)
    check(KeyTaoVoiceEngine.senseVoice.isOffline)
    check(KeyTaoVoiceEngine.tinyasr.isOffline)
    check(KeyTaoVoiceEngine.system.missingModelText == nil)
    check(KeyTaoVoiceEngine.senseVoice.missingModelText == "还没有 SenseVoice 模型")
    check(KeyTaoVoiceEngine.tinyasr.missingModelText == "还没有 TinyASR 模型")

    // 2. Permissions: TinyASR needs mic only (not SFSpeechRecognizer permission).
    check(
        VoicePermissionPolicy.evaluate(
            engine: .tinyasr,
            microphone: .authorized,
            speechRecognition: .denied
        ) == .grant
    )
    check(
        VoicePermissionPolicy.evaluate(
            engine: .tinyasr,
            microphone: .denied,
            speechRecognition: .authorized
        ) == .deny(.microphone)
    )

    // 3. KeyTaoVoiceEngineStore.refresh picks up missing / sensevoice / tinyasr / nonsense changes
    //    between dictations without restarting the input method.
    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("keytao-tinyasr-engine-store-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    let settingsURL = tmpDir.appendingPathComponent("keytao-ime.json")

    check(KeyTaoVoiceEngineStore.shared.refresh(userDir: tmpDir.path) == .system)
    try! #"{"voiceEngine":"tinyasr"}"#.write(to: settingsURL, atomically: true, encoding: .utf8)
    check(KeyTaoVoiceEngineStore.shared.refresh(userDir: tmpDir.path) == .tinyasr)
    try! #"{"voiceEngine":"sensevoice"}"#.write(to: settingsURL, atomically: true, encoding: .utf8)
    check(KeyTaoVoiceEngineStore.shared.refresh(userDir: tmpDir.path) == .senseVoice)
    try! #"{"voiceEngine":"boguss!"}"#.write(to: settingsURL, atomically: true, encoding: .utf8)
    check(KeyTaoVoiceEngineStore.shared.refresh(userDir: tmpDir.path) == .system)
    try! #"{"voiceEngine":"tinyasr"}"#.write(to: settingsURL, atomically: true, encoding: .utf8)
    check(KeyTaoVoiceEngineStore.shared.refresh(userDir: tmpDir.path) == .tinyasr)

    // 4. VoiceBarLayoutEngine renders engine-named missing-model text and keeps fallback when empty.
    let theme = ImeTheme.default
    let measure: (String, CGFloat) -> NSSize = { text, size in
        NSSize(width: CGFloat(text.count) * size * 0.6, height: size)
    }
    let layoutTiny = VoiceBarLayoutEngine.layout(
        theme: theme,
        phase: .noModel,
        text: "还没有 TinyASR 模型",
        measureText: measure
    )!
    check(layoutTiny.text == "还没有 TinyASR 模型")
    check(layoutTiny.icon == .download)
    check(layoutTiny.buttonLabel == "去下载")
    check(layoutTiny.buttonAction == .openModelDownload)

    let layoutFallback = VoiceBarLayoutEngine.layout(
        theme: theme,
        phase: .noModel,
        text: "",
        measureText: measure
    )!
    check(layoutFallback.text == "还没有语音模型")

    // 5. Coordinator: .tinyasr uses offline engine, honors helper availability, shows engine name
    //    on missing model, switches cleanly between .system / .senseVoice / .tinyasr, and supports
    //    takeover text replacement.
    var now: TimeInterval = 7000.0
    var engineChoice: KeyTaoVoiceEngine = .tinyasr
    var helperInstalled = false
    let perms = FakePermissionChecker()
    let sysEvents = FakeSystemEventsObserver()
    let recorder = FakeAudioCapture()
    let speechDriver = FakeSpeechRecognizerDriver()
    let offlineFFI = FakeSenseVoiceFFI()
    var panels: [FakeBarPanel] = []
    let controller = FakeTextClientController()
    let client = NSObject()
    controller.currentClient = client

    let coordinator = VoiceDictationCoordinator(
        permissionChecker: perms,
        systemEvents: sysEvents,
        clock: { now },
        isSecureInput: { false },
        frontmostHostPID: { 4242 },
        currentProcessPID: 1,
        shortcutsProvider: { .defaults },
        engineChoiceProvider: { _ in engineChoice },
        helperAvailableProvider: { helperInstalled },
        recorderFactory: { recorder },
        systemBackendFactory: {
            SystemVoiceEngine(driverFactory: { speechDriver }, clock: { now })
        },
        senseVoiceBackendFactory: {
            SenseVoiceEngine(
                helperPathProvider: { helperInstalled ? "/tmp/fake-keytao-voice" : nil },
                ffi: offlineFFI,
                clock: { now }
            )
        },
        barPanelFactory: {
            let p = FakeBarPanel()
            panels.append(p)
            return p
        },
        themeProvider: { ImeTheme.default },
        reduceMotionProvider: { true },
        openURL: { _ in },
        openAppAction: { _ in },
        autoScheduleTimer: false
    )
    defer { coordinator.cancelForShutdown() }

    // 5a. TinyASR with missing helper -> shortcut passes through untouched.
    let ordinaryKey = VoiceKeyEvent(
        isKeyDown: true,
        keyCode: UInt16(kVK_ANSI_A),
        isARepeat: false,
        modifierFlags: [],
        characters: "a",
        charactersIgnoringModifiers: "a"
    )
    check(!coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client))
    check(!coordinator.isHandlingSession)

    // 5b. Helper present, TinyASR model missing -> NoModel bar with "还没有 TinyASR 模型", no mic.
    helperInstalled = true
    offlineFFI.missingModel = true
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client))
    check(coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R)))
    check(recorder.startCount == 0)
    check(panels.last?.lastView?.phase == .noModel)
    check(panels.last?.lastView?.text == "还没有 TinyASR 模型")
    check(!coordinator.handleKeyDown(ordinaryKey, controller: controller, client: client))
    check(!coordinator.isHandlingSession)

    // 5c. Switch to SenseVoice with missing model -> NoModel bar with "还没有 SenseVoice 模型".
    engineChoice = .senseVoice
    now += 1.0
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client))
    check(coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R)))
    check(panels.last?.lastView?.phase == .noModel)
    check(panels.last?.lastView?.text == "还没有 SenseVoice 模型")
    check(!coordinator.handleKeyDown(ordinaryKey, controller: controller, client: client))

    // 5d. Switch to TinyASR with model installed -> offline backend starts and handles takeover
    //     text replacement (shorter replacement text in bar, final replacement inserted once).
    engineChoice = .tinyasr
    offlineFFI.missingModel = false
    now += 1.0
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client))
    check(coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R)))
    check(speechDriver.tasks.isEmpty, "TinyASR must route to offline backend, not system")
    offlineFFI.emitReady()
    offlineFFI.emitUpdate("旧语言识别内容", level: 0.6)
    coordinator.pollTick()
    check(panels.last?.lastView?.phase == .listening)
    check(panels.last?.lastView?.text == "旧语言识别内容")
    // Takeover replaces previously displayed text with shorter text.
    offlineFFI.emitUpdate("hi", level: 0.4)
    coordinator.pollTick()
    check(panels.last?.lastView?.text == "hi")
    offlineFFI.emitDone("hello world")
    coordinator.pollTick()
    check(controller.insertedTexts == ["hello world"])
    check(!coordinator.isHandlingSession)

    // 5e. Switch to .system between dictations -> system recognizer runs next dictation.
    engineChoice = .system
    now += 1.0
    check(coordinator.handleKeyDown(makeVoiceShortcutKey(), controller: controller, client: client))
    check(coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R)))
    check(speechDriver.tasks.count == 1, "switching back to .system must use system backend")
    speechDriver.tasks.last?.onResult(speechDriver.tasks.last!.id, "系统听写", true)
    coordinator.pollTick()
    check(controller.insertedTexts == ["hello world", "系统听写"])
    check(!coordinator.isHandlingSession)

    print("  ok: TinyASR macOS engine selection, missing model text, switch & takeover")
}

// MARK: - Input Menu Toggle & Availability Tests

func testMenuClickOnlyReachesTheFocusedField() {
    func accepts(_ focus: Bool, owns: Bool, _ client: String?, _ host: String?) -> Bool {
        VoiceSessionPolicy.acceptsMenuClick(
            controllerHasFocus: focus,
            ownsSession: owns,
            clientBundle: client,
            hostBundle: host
        )
    }
    precondition(accepts(true, owns: false, "app.a", "app.a"))
    precondition(accepts(true, owns: true, "app.a", "app.b"), "an own dictation can always be ended")
    precondition(!accepts(true, owns: false, "app.a", "app.b"), "no start in a background program")
    precondition(!accepts(true, owns: false, nil, nil))
    precondition(!accepts(false, owns: false, "app.a", "app.a"), "no start without the focus")
    precondition(!accepts(false, owns: true, "app.a", "app.a"))
}

func testMenuToggleAndAvailability() {
    var now: TimeInterval = 7000.0
    var secureInput = false
    var secureQueries = 0
    let frontPID: Int32? = 4242
    var engineChoice: KeyTaoVoiceEngine = .system
    var engineRefreshFlags: [Bool] = []
    var helperAvailable = true
    var shortcuts = KeyTaoAiShortcuts.defaults

    let perms = FakePermissionChecker()
    let sysEvents = FakeSystemEventsObserver()
    let recorder = FakeAudioCapture()
    let speechDriver = FakeSpeechRecognizerDriver()
    let senseFFI = FakeSenseVoiceFFI()
    var createdPanels: [FakeBarPanel] = []
    var recorderCreated = false
    var systemBackendCreated = false
    var offlineBackendCreated = false

    let coordinator = VoiceDictationCoordinator(
        permissionChecker: perms,
        systemEvents: sysEvents,
        clock: { now },
        isSecureInput: {
            secureQueries += 1
            return secureInput
        },
        frontmostHostPID: { frontPID },
        currentProcessPID: 100,
        shortcutsProvider: { shortcuts },
        engineChoiceProvider: { refreshFromDisk in
            engineRefreshFlags.append(refreshFromDisk)
            return engineChoice
        },
        helperAvailableProvider: { helperAvailable },
        recorderFactory: {
            recorderCreated = true
            return recorder
        },
        systemBackendFactory: {
            systemBackendCreated = true
            return SystemVoiceEngine(driverFactory: { speechDriver }, clock: { now })
        },
        senseVoiceBackendFactory: {
            offlineBackendCreated = true
            return SenseVoiceEngine(helperPathProvider: { "/tmp/fake-helper" }, ffi: senseFFI, clock: { now })
        },
        barPanelFactory: {
            let panel = FakeBarPanel()
            createdPanels.append(panel)
            return panel
        },
        themeProvider: { makeTheme(dark: false) },
        reduceMotionProvider: { true },
        openURL: { _ in },
        openAppAction: { _ in },
        autoScheduleTimer: false
    )

    let controller = FakeTextClientController()
    let client = NSObject()
    controller.currentClient = client

    // 1. Availability check: missing offline helper hides menu entry for offline engines only,
    //    refreshes engine choice, and never allocates audio/backend/panel.
    helperAvailable = false
    engineChoice = .senseVoice
    check(!coordinator.isVoiceMenuEntryAvailable(),
          "menu entry must be omitted when SenseVoice is selected and helper is missing")
    check(engineRefreshFlags.last == true,
          "menu availability check must refresh engine choice")
    engineChoice = .tinyasr
    check(!coordinator.isVoiceMenuEntryAvailable(),
          "menu entry must be omitted when TinyASR is selected and helper is missing")
    engineChoice = .system
    check(coordinator.isVoiceMenuEntryAvailable(),
          "menu entry must stay available for system speech even when offline helper is missing")
    check(!recorderCreated && !systemBackendCreated && !offlineBackendCreated && createdPanels.isEmpty,
          "menu availability check must not allocate recorder, backend, or panel")

    // 2. Clicking without a client does nothing and swallows no keys.
    check(!coordinator.handleMenuToggle(controller: controller, client: nil),
          "menu click without a client must be a no-op")
    check(!coordinator.isHandlingSession && !recorderCreated && !systemBackendCreated && createdPanels.isEmpty)
    check(!coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R)),
          "menu click must not mark any key as swallowed")

    // 3. Clicking in a password field when idle does nothing and swallows no keys.
    secureInput = true
    let queriesBeforeSecure = secureQueries
    check(!coordinator.handleMenuToggle(controller: controller, client: client),
          "menu click in password field must do nothing")
    check(secureQueries > queriesBeforeSecure,
          "menu click must ask secure input state freshly")
    check(!coordinator.isHandlingSession && !recorderCreated && !systemBackendCreated && createdPanels.isEmpty)
    check(perms.calls == 0, "menu click in password field must not request permissions")
    check(!coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R)))
    secureInput = false

    // 4. Clicking when voice shortcut is turned off (voice == nil) still starts dictation,
    //    commits open composition first, marks NO key swallowed, and clicking again while
    //    listening ends via the 150 ms manual-stop tail and writes the final text.
    shortcuts = KeyTaoAiShortcuts.decode(
        json: #"{"assistant":null,"liveTranslate":null,"livePolish":null,"voice":null}"#
    )!
    controller.hasComposition = true
    check(coordinator.handleMenuToggle(controller: controller, client: client),
          "menu click must start dictation even when voice shortcut is turned off")
    check(controller.commitCompositionCount == 1 && !controller.hasComposition,
          "menu click must commit open composition before starting dictation")
    check(coordinator.isRecordingAudio && coordinator.isHandlingSession && sysEvents.isObserving)
    check(!coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R)),
          "menu click must not swallow voice shortcut keyUp")
    check(!coordinator.handleKeyUp(keyCode: UInt16(kVK_Escape)),
          "menu click must not swallow Esc keyUp")
    let task1 = speechDriver.tasks.last!

    // Opening the menu while listening keeps the dictation alive (availability + poll tick).
    check(coordinator.isVoiceMenuEntryAvailable())
    recorder.emitAudio([10, 20], now: 7000.5)
    now = 7000.6
    coordinator.pollTick()
    check(coordinator.isRecordingAudio && coordinator.isHandlingSession && task1.endAudioCalls == 0,
          "checking menu availability / polling while menu opens must not end dictation")

    // Clicking the menu entry while listening ends dictation through the same manual-stop tail.
    now = 7001.0
    check(coordinator.handleMenuToggle(controller: controller, client: client),
          "menu click while listening must trigger stop")
    check(!coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R)),
          "menu stop must not swallow any key")
    check(coordinator.isRecordingAudio && createdPanels.last?.lastView?.phase == .converting && task1.endAudioCalls == 0,
          "menu click while listening must enter converting and keep 150 ms stop tail")
    now = 7001.15
    coordinator.pollTick()
    check(!coordinator.isRecordingAudio && task1.endAudioCalls == 1,
          "menu stop must close audio and endAudio after 150 ms tail")
    task1.onResult(task1.id, "菜单结束听写", true)
    now = 7001.2
    coordinator.pollTick()
    check(controller.insertedTexts == ["菜单结束听写"])
    check(!coordinator.isHandlingSession)

    // 5. Clicking in a password field while listening cancels the active dictation immediately.
    now = 7010.0
    check(coordinator.handleMenuToggle(controller: controller, client: client))
    check(coordinator.isRecordingAudio && coordinator.isHandlingSession)
    secureInput = true
    now = 7010.5
    check(!coordinator.handleMenuToggle(controller: controller, client: client),
          "menu click in password field during active dictation must cancel")
    check(!coordinator.isRecordingAudio && !coordinator.isHandlingSession)
    check(createdPanels.last?.isVisible == false)
    check(!coordinator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R)))
    secureInput = false

    // 6. Engine changed in the App just before clicking the menu:
    //    switch to TinyASR (with helper present) -> refreshes engine and starts offline helper.
    helperAvailable = true
    engineChoice = .tinyasr
    engineRefreshFlags.removeAll()
    now = 7020.0
    check(coordinator.handleMenuToggle(controller: controller, client: client))
    check(engineRefreshFlags.contains(true),
          "menu click must refresh voice engine from disk")
    check(offlineBackendCreated && senseFFI.toggleCount == 1,
          "engine switched to TinyASR before menu click must invoke offline helper")
    senseFFI.emitReady()
    senseFFI.emitUpdate("刚切引擎")
    now = 7020.5
    coordinator.pollTick()
    check(coordinator.isRecordingAudio)
    // Click menu again to stop offline dictation cleanly.
    now = 7021.0
    check(coordinator.handleMenuToggle(controller: controller, client: client))
    now = 7021.15
    coordinator.pollTick()
    check(!coordinator.isRecordingAudio && senseFFI.toggleCount == 2)
    senseFFI.emitDone("刚切引擎")
    now = 7021.2
    coordinator.pollTick()
    check(controller.insertedTexts == ["菜单结束听写", "刚切引擎"])
    check(!coordinator.isHandlingSession)

    // 7. While listening on system, user switches engine to SenseVoice whose helper is missing:
    //    menu entry stays available so user can end the running dictation, then hides once idle.
    engineChoice = .system
    now = 7030.0
    check(coordinator.handleMenuToggle(controller: controller, client: client))
    check(coordinator.isRecordingAudio)
    let task2 = speechDriver.tasks.last!
    engineChoice = .senseVoice
    helperAvailable = false
    check(coordinator.isVoiceMenuEntryAvailable(),
          "menu entry must remain available while a dictation is running even if switched engine helper is missing")
    now = 7031.0
    check(coordinator.handleMenuToggle(controller: controller, client: client))
    now = 7031.15
    coordinator.pollTick()
    check(!coordinator.isRecordingAudio && task2.endAudioCalls == 1)
    task2.onResult(task2.id, "切离线缺助手仍可结束", true)
    now = 7031.2
    coordinator.pollTick()
    check(controller.insertedTexts == ["菜单结束听写", "刚切引擎", "切离线缺助手仍可结束"])
    check(!coordinator.isHandlingSession)
    check(!coordinator.isVoiceMenuEntryAvailable(),
          "once idle with missing helper, menu entry must be omitted")
    check(!coordinator.handleMenuToggle(controller: controller, client: client),
          "clicking menu when idle and offline helper is missing must do nothing")

    // 8. Menu clicked while error bar shows (same behavior as shortcut):
    // 8a. Error bar (.noModel on SenseVoice) -> switch to system (.requestSpeechRecognition) ->
    //     hides & releases bar immediately and requests permission.
    helperAvailable = true
    engineChoice = .senseVoice
    senseFFI.missingModel = true
    now = 7040.0
    check(coordinator.handleMenuToggle(controller: controller, client: client))
    check(createdPanels.last?.isVisible == true && createdPanels.last?.lastView?.phase == .noModel)
    engineChoice = .system
    perms.decision = .requestSpeechRecognition
    now = 7040.5
    check(coordinator.handleMenuToggle(controller: controller, client: client))
    check(createdPanels.last?.isVisible == false,
          "error bar must hide immediately when menu triggers permission request")
    check(!coordinator.hasBarPanelAllocated && !coordinator.isHandlingSession)
    perms.decision = .grant

    // 8b. Error bar (.noModel on SenseVoice) -> switch to system (.grant) ->
    //     clears error and starts system dictation.
    engineChoice = .senseVoice
    now = 7050.0
    check(coordinator.handleMenuToggle(controller: controller, client: client))
    check(createdPanels.last?.isVisible == true && createdPanels.last?.lastView?.phase == .noModel)
    engineChoice = .system
    now = 7050.5
    check(coordinator.handleMenuToggle(controller: controller, client: client))
    check(coordinator.isRecordingAudio && createdPanels.last?.lastView?.phase == .listening,
          "menu click while error bar shows must clear error and start dictation like shortcut")
    coordinator.cancelForDeactivate(controller: controller)
    check(!coordinator.isHandlingSession)
    senseFFI.missingModel = false

    // 8c. Error bar (.noMicrophone on system) -> switch to SenseVoice with missing helper ->
    //     menu click dismisses the error bar cleanly without starting dictation.
    engineChoice = .system
    recorder.hasDevice = false
    now = 7060.0
    check(coordinator.handleMenuToggle(controller: controller, client: client))
    check(createdPanels.last?.isVisible == true && createdPanels.last?.lastView?.phase == .noMicrophone)
    engineChoice = .senseVoice
    helperAvailable = false
    now = 7060.5
    check(!coordinator.handleMenuToggle(controller: controller, client: client))
    check(createdPanels.last?.isVisible == false && !coordinator.isHandlingSession,
          "menu click while error bar shows and voice became unavailable must dismiss error bar")
    recorder.hasDevice = true

    print("  ok: input menu toggle, availability, error bar, password field & engine switch")
}

// MARK: - Main

testRustConstantsMirror()
testShortcutsAndEngineSettings()
testPermissions()
testSystemStateMachine()
testSessionPolicy()
testVoiceAudioRecorder()
testEnginesAndHelperLocator()
testCoordinatorIntegration()
testRepair3_1_SameVoiceClientProxies()
testRepair3_2_ObjCExceptionRecovery()
testRepair3_3_RefusedTextSessionIsolation()
testRepair3_4_ReentrantNewDictationAfterWrite()
testRepair3_5_ErrorBarPermissionAndEngineSwitch()
testManualStopTail()
testTinyAsrMacEngineSelectionMissingModelAndTakeover()
testMenuClickOnlyReachesTheFocusedField()
testMenuToggleAndAvailability()
testLayoutPlacementAndRendering()
print("macOS voice tests passed")
