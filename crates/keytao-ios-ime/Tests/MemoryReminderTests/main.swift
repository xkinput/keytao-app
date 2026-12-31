import Darwin
import Foundation
import UIKit

private var passed = 0
private var failed = 0

private func expect(_ condition: @autoclosure () -> Bool, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
    if condition() {
        passed += 1
    } else {
        failed += 1
        fputs("FAIL (\(file):\(line)): \(message)\n", stderr)
    }
}

private func makeTempDir(_ name: String) -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("keytao-mem-test-\(name)-\(getpid())-\(UUID().uuidString)", isDirectory: true)
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private final class SpyDelegate: KeyTaoIOSKeyboardViewDelegate {
    var loginTaps = 0
    func keyboardViewWillEnterDirectInputPage(_ view: KeyTaoIOSKeyboardView) -> Bool { false }
    func keyboardViewWillBeginChord(_ view: KeyTaoIOSKeyboardView) -> Bool { false }
    func keyboardView(_ view: KeyTaoIOSKeyboardView, didTrigger command: KeyTaoKeyCommand) {}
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
    func keyboardView(_ view: KeyTaoIOSKeyboardView, shouldInterceptHandwritingKeyCommand command: KeyTaoKeyCommand) -> Bool { false }
    func keyboardViewDidTapHandwritingDownloadButton(_ view: KeyTaoIOSKeyboardView) {}
    func keyboardViewDidTapMemoryReminderLogin(_ view: KeyTaoIOSKeyboardView) { loginTaps += 1 }
}

private func testFormattingAndController() {
    expect(KeyTaoMemoryReminder.message(forStep: 500) == "已记住 500 条，还没有同步", "500 text")
    expect(KeyTaoMemoryReminder.message(forStep: 2_000) == "已记住 2,000 条，还没有同步", "2000 text")
    expect(KeyTaoMemoryReminder.message(forStep: 10_000) == "已记住 10,000 条，还没有同步", "10000 text")

    // Field types
    expect(isNormalTextFieldForMemoryReminder(isSecureTextEntry: false, keyboardType: .default, textContentType: nil), "normal text allowed")
    expect(!isNormalTextFieldForMemoryReminder(isSecureTextEntry: true, keyboardType: .default, textContentType: nil), "password blocked")
    for pad: UIKeyboardType in [.numberPad, .decimalPad, .phonePad, .asciiCapableNumberPad] {
        expect(!isNormalTextFieldForMemoryReminder(isSecureTextEntry: false, keyboardType: pad, textContentType: nil), "pad \(pad.rawValue) blocked")
    }
    for privateType: UITextContentType in [.password, .newPassword, .oneTimeCode, .creditCardNumber] {
        expect(!isNormalTextFieldForMemoryReminder(isSecureTextEntry: false, keyboardType: .default, textContentType: privateType), "private contentType blocked")
    }

    // Controller state machine
    var pendingTimer: (() -> Void)?
    var scheduledDelay: TimeInterval?
    var committed: [Int] = []
    var logins = 0
    let ctrl = KeyTaoMemoryReminderController(
        scheduleOneSecondTimer: { delay, action in scheduledDelay = delay; pendingTimer = action },
        cancelOneSecondTimer: { pendingTimer = nil },
        onDisplayChanged: { _ in },
        onCommitShown: { committed.append($0) },
        onOpenLogin: { logins += 1 }
    )

    // Competing strip blocks entire opening until next opening
    ctrl.onOpeningStarted()
    expect(ctrl.beginBackgroundCheck(canShow: false) == nil, "competing strip blocks check")
    expect(ctrl.beginBackgroundCheck(canShow: true) == nil, "waits for next opening even if competing strip clears")

    // First key before 1s hides and does not commit
    ctrl.onOpeningStarted()
    let g2 = ctrl.beginBackgroundCheck(canShow: true)!
    ctrl.onBackgroundCheckResult(generation: g2, step: 500, canShow: true)
    expect(ctrl.activeStep == 500, "shown step 500")
    expect(scheduledDelay == 1.0, "1s timer scheduled")
    ctrl.onKeyPressed()
    expect(ctrl.activeStep == nil, "hidden on first key")
    expect(pendingTimer == nil, "1s timer cancelled on key")
    expect(committed.isEmpty, "not committed before 1s")

    // Hide before 1s hides and does not commit
    ctrl.onOpeningStarted()
    let g3 = ctrl.beginBackgroundCheck(canShow: true)!
    ctrl.onBackgroundCheckResult(generation: g3, step: 500, canShow: true)
    ctrl.onKeyboardHidden()
    expect(ctrl.activeStep == nil && pendingTimer == nil && committed.isEmpty, "hide before 1s does not commit")

    // Visible for 1s commits shownKeyboard once and stays visible until key
    ctrl.onOpeningStarted()
    let g4 = ctrl.beginBackgroundCheck(canShow: true)!
    ctrl.onBackgroundCheckResult(generation: g4, step: 500, canShow: true)
    pendingTimer?()
    expect(committed == [500], "committed step 500 after 1s")
    expect(ctrl.activeStep == 500, "remains visible after 1s until user acts")
    ctrl.onKeyPressed()
    expect(ctrl.activeStep == nil, "dismissed by key after 1s")

    // Tap 登录同步 hides and opens login
    ctrl.onOpeningStarted()
    let g5 = ctrl.beginBackgroundCheck(canShow: true)!
    ctrl.onBackgroundCheckResult(generation: g5, step: 2_000, canShow: true)
    ctrl.onLoginTapped()
    expect(ctrl.activeStep == nil && logins == 1, "login tap hides and opens App login")

    // Key pressed while background check in flight discards result
    ctrl.onOpeningStarted()
    let g6 = ctrl.beginBackgroundCheck(canShow: true)!
    ctrl.onKeyPressed()
    ctrl.onBackgroundCheckResult(generation: g6, step: 2_000, canShow: true)
    expect(ctrl.activeStep == nil, "key during check discards reminder")

    // Competing strip arrives while background check in flight discards result
    ctrl.onOpeningStarted()
    let g7 = ctrl.beginBackgroundCheck(canShow: true)!
    ctrl.onBackgroundCheckResult(generation: g7, step: 2_000, canShow: false)
    expect(ctrl.activeStep == nil, "competing strip during check discards reminder")
}

private func renderViewToRGBA(_ view: KeyTaoIOSKeyboardView, scale: CGFloat = 2.0) -> (UIImage, Data) {
    let fmt = UIGraphicsImageRendererFormat()
    fmt.scale = scale
    fmt.opaque = false
    let img = UIGraphicsImageRenderer(size: view.bounds.size, format: fmt).image { ctx in
        view.layer.render(in: ctx.cgContext)
    }
    let cg = img.cgImage!
    let w = cg.width, h = cg.height
    var bytes = Data(count: w * h * 4)
    bytes.withUnsafeMutableBytes { ptr in
        let cs = CGColorSpaceCreateDeviceRGB()
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = CGContext(data: ptr.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs, bitmapInfo: info)!
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
    }
    return (img, bytes)
}

private func testViewPriorityHeightPixelEqualityAndThemes() {
    let testRoot = makeTempDir("view-root")
    defer { try? FileManager.default.removeItem(at: testRoot) }
    let engine = KeyTaoIOSEngine(userRoot: testRoot)
    let config = KeyTaoIOSImeConfig.load(resolvedKeyboardJson: nil, userConfigURL: nil)
    let view = KeyTaoIOSKeyboardView(engine: engine, config: config, theme: .fallback, state: .empty)
    let spy = SpyDelegate()
    view.delegate = spy
    let heightBefore = config.candidateBarHeightDp + config.keyboardHeightDp
    view.frame = CGRect(x: 0, y: 0, width: 390, height: heightBefore)
    view.layoutIfNeeded()

    // Baseline render without reminder
    let (_, baselinePixels) = renderViewToRGBA(view)

    // Show reminder -> keyboard height does NOT grow
    view.update(memoryReminderStep: 500)
    view.layoutIfNeeded()
    let heightWithReminder = config.candidateBarHeightDp + config.keyboardHeightDp
    expect(abs(heightWithReminder - heightBefore) < 0.01 && abs(view.bounds.height - heightBefore) < 0.01, "keyboard does not grow when reminder shows")
    expect(view.isShowingMemoryReminderForTesting, "view shows memory reminder")
    let actionRect = view.memoryReminderActionRectForTesting
    expect(actionRect != nil && actionRect!.width >= 44, "action rect exists and >= 44pt wide")
    if let rect = actionRect {
        let tapPt = CGPoint(x: rect.midX, y: rect.midY)
        expect(view.beginAuxiliaryTouch(at: tapPt), "beginAuxiliaryTouch hits 登录同步")
        view.finishCandidateOrPanelTouch(at: tapPt)
        expect(spy.loginTaps == 1, "tapping 登录同步 triggers delegate")
    }

    // Competing strips take priority over memory reminder
    view.updateVoiceInput(featureAvailable: true, fieldAllowed: true, phase: .listening)
    expect(!view.isShowingMemoryReminderForTesting, "voice bar overrides memory reminder")
    view.updateVoiceInput(featureAvailable: true, fieldAllowed: true, phase: .idle)
    expect(view.isShowingMemoryReminderForTesting, "reminder returns when view-only voice cleared")

    // Dismiss reminder -> pixel-equal to baseline (nothing drawn when hidden)
    view.update(memoryReminderStep: nil)
    view.layoutIfNeeded()
    let (_, afterClearPixels) = renderViewToRGBA(view)
    expect(baselinePixels == afterClearPixels, "keyboard without reminder is pixel-equal to baseline")

    // Check contrast on all theme JSONs passed on CLI (all 13 themes day & night) + optional screenshots
    let shotsDir = ProcessInfo.processInfo.environment["KEYTAO_MEMORY_STRIP_SHOTS_DIR"]
    let shotNames: Set<String> = [
        "keytao.blank-light", "keytao.blank-dark",
        "keytao.flow-light", "keytao.flow-dark",
        "keytao.keycap-light", "keytao.keycap-dark",
        "keytao.macos-light", "keytao.macos-dark",
    ]
    let args = Array(CommandLine.arguments.dropFirst())
    var themesChecked = 0
    for path in args {
        guard let json = try? String(contentsOfFile: path, encoding: .utf8),
              let theme = KeyTaoIOSThemeResolver.decode(json: json) else {
            expect(false, "failed to decode theme fixture \(path)")
            continue
        }
        themesChecked += 1
        let colors = resolveMemoryStripColors(theme: theme)
        let textRatio = KeyTaoColorMath.contrastRatio(colors.textColor, colors.surfaceBackground)
        let actionRatio = KeyTaoColorMath.contrastRatio(colors.actionTextColor, colors.surfaceBackground)
        let iconRatio = KeyTaoColorMath.contrastRatio(colors.iconColor, colors.surfaceBackground)
        let pressedRatio = KeyTaoColorMath.contrastRatio(colors.actionPressedTextColor, colors.actionPressedBackground)
        let stem = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        expect(textRatio >= 4.5, "\(stem) text contrast \(textRatio) >= 4.5")
        expect(actionRatio >= 4.5, "\(stem) action contrast \(actionRatio) >= 4.5")
        expect(iconRatio >= 3.0, "\(stem) icon contrast \(iconRatio) >= 3.0")
        expect(pressedRatio >= 4.5, "\(stem) pressed action contrast \(pressedRatio) >= 4.5")

        if let shotsDir, shotNames.contains(stem) {
            let shotView = KeyTaoIOSKeyboardView(engine: engine, config: config, theme: theme, state: .empty)
            let h = config.candidateBarHeightDp + config.keyboardHeightDp
            shotView.frame = CGRect(x: 0, y: 0, width: 390, height: h)
            shotView.update(memoryReminderStep: 500)
            shotView.layoutIfNeeded()
            let (img, _) = renderViewToRGBA(shotView, scale: 2.0)
            let outURL = URL(fileURLWithPath: shotsDir).appendingPathComponent("ios-\(stem).png")
            if let png = img.pngData() {
                try? FileManager.default.createDirectory(atPath: shotsDir, withIntermediateDirectories: true)
                try? png.write(to: outURL)
            }
        }
    }
    if !args.isEmpty {
        expect(themesChecked == args.count, "checked all \(args.count) theme variants")
    }
}

private final class MockReminderDocumentProxy: NSObject, UITextDocumentProxy {
    var mockDocId = UUID()
    var mockSecure = false
    var mockKeyboardType: UIKeyboardType = .default
    var mockContentType: UITextContentType? = nil

    var documentContextBeforeInput: String? { nil }
    var documentContextAfterInput: String? { nil }
    var selectedText: String? { nil }
    var documentInputMode: UITextInputMode? { nil }
    var documentIdentifier: UUID { mockDocId }
    var hasText: Bool { false }
    var isSecureTextEntry: Bool { get { mockSecure } set { mockSecure = newValue } }
    var keyboardType: UIKeyboardType { get { mockKeyboardType } set { mockKeyboardType = newValue } }
    var textContentType: UITextContentType! { get { mockContentType } set { mockContentType = newValue } }

    func insertText(_ text: String) {}
    func deleteBackward() {}
    func adjustTextPosition(byCharacterOffset offset: Int) {}
    func setMarkedText(_ markedText: String, selectedRange: NSRange) {}
    func unmarkText() {}
}

private final class TestReminderKeyboardController: KeyTaoKeyboardViewController {
    let mockProxy = MockReminderDocumentProxy()
    override var hasFullAccess: Bool { true }
    override var textDocumentProxy: UITextDocumentProxy { mockProxy }
}

private func testFocusMoveToPrivateFieldWithoutClosingKeyboard() {
    let testRoot = makeTempDir("vc-root")
    defer { try? FileManager.default.removeItem(at: testRoot) }
    KeyTaoIOSAppGroup.testOverride = KeyTaoIOSAppGroup(
        identifier: "group.ink.rea.keytao-app.test",
        container: testRoot
    )
    defer { KeyTaoIOSAppGroup.testOverride = nil }

    let scenarios: [(String, (MockReminderDocumentProxy) -> Void)] = [
        ("password", { $0.mockSecure = true }),
        ("oneTimeCode", { $0.mockContentType = .oneTimeCode }),
        ("numberPad", { $0.mockKeyboardType = .numberPad }),
    ]
    for (name, configure) in scenarios {
        let vc = TestReminderKeyboardController()
        vc.presentMemoryReminderForTesting(step: 500)
        expect(vc.memoryReminderActiveStepForTesting == 500, "\(name): reminder visible before focus move")
        expect(vc.hasPendingMemoryReminderTimerForTesting, "\(name): 1s timer armed before focus move")

        vc.mockProxy.mockDocId = UUID()
        configure(vc.mockProxy)
        vc.textDidChange(nil)

        expect(vc.memoryReminderActiveStepForTesting == nil, "\(name): reminder disappears when focus moves without closing keyboard")
        expect(!vc.hasPendingMemoryReminderTimerForTesting, "\(name): 1s timer cancelled so reminder is not counted as shown")
    }
}

testFormattingAndController()
testViewPriorityHeightPixelEqualityAndThemes()
testFocusMoveToPrivateFieldWithoutClosingKeyboard()

print("MemoryReminderTests: \(passed) passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)
