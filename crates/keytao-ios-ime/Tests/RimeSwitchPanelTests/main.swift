import Foundation
import UIKit

@_cdecl("keytao_resolve_theme_json_with_system_scheme")
func stub_resolve_theme(
    _: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?
) -> UnsafeMutablePointer<CChar>? { nil }

@_cdecl("keytao_resolve_keyboard_json")
func stub_resolve_keyboard(_: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? { nil }

@_cdecl("keytao_free_string")
func stub_free_string(_: UnsafeMutablePointer<CChar>?) {}

@_cdecl("keytao_utf16_offset_from_chars")
func stub_utf16(_: UnsafePointer<CChar>?, _ n: Int) -> Int { n }

private func fail(_ message: String, file: StaticString = #file, line: UInt = #line) -> Never {
    fputs("FAIL (\(file):\(line)): \(message)\n", stderr)
    exit(1)
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
    if !condition() {
        fail(message, file: file, line: line)
    }
}

private func expectNear(_ actual: CGFloat, _ expected: CGFloat, tolerance: CGFloat = 0.5, _ message: String, file: StaticString = #file, line: UInt = #line) {
    if abs(actual - expected) > tolerance {
        fail("\(message) (expected \(expected), got \(actual))", file: file, line: line)
    }
}

final class SpyDelegate: KeyTaoIOSKeyboardViewDelegate {
    var triggeredCommands: [KeyTaoKeyCommand] = []
    var committedSearchResults: [String] = []
    var searchLanguageChanges: [(english: Bool, dropComposition: Bool)] = []
    var searchEndRestores: [Bool] = []
    var selectedCandidates: [(index: Int, global: Bool)] = []
    var persistedSettings: [(key: String, value: String)] = []
    var interactiveRectsUpdateFrames: [CGRect?] = []

    func keyboardViewWillEnterDirectInputPage(_ view: KeyTaoIOSKeyboardView) -> Bool { true }
    func keyboardViewWillBeginChord(_ view: KeyTaoIOSKeyboardView) -> Bool { false }
    func keyboardView(_ view: KeyTaoIOSKeyboardView, didTrigger command: KeyTaoKeyCommand) {
        triggeredCommands.append(command)
    }
    func keyboardView(_ view: KeyTaoIOSKeyboardView, didTriggerChordKey event: KeyTaoChordKeyEvent) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, didSelectCandidate index: Int, global: Bool) {
        selectedCandidates.append((index, global))
    }
    func keyboardView(_ view: KeyTaoIOSKeyboardView, candidateIsUserPhrase index: Int) -> Bool { false }
    func candidateWordRequest(globalIndex: Int, word: String, schema: String) -> KeyTaoCandidateWordRequest? { nil }
    func performCandidateWordAction(globalIndex: Int, request: KeyTaoCandidateWordRequest, action: String) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, deleteCandidate index: Int) -> Bool { false }
    func keyboardView(_ view: KeyTaoIOSKeyboardView, requestExpandedCandidates completion: @escaping ([KeyTaoCandidate]) -> Void) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, requestClipboardHistory completion: @escaping ([ClipboardEntry]) -> Void) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, deleteClipboardEntry key: String, media: Bool) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, toggleClipboardPin key: String) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, commitEmojiSearchResult text: String) {
        committedSearchResults.append(text)
    }
    func keyboardViewEmojiSearchModeDidChange(_ view: KeyTaoIOSKeyboardView) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, searchLanguageDidChange english: Bool, dropComposition: Bool) {
        searchLanguageChanges.append((english, dropComposition))
    }
    func keyboardView(_ view: KeyTaoIOSKeyboardView, searchDidEnd restoreEnglish: Bool) {
        searchEndRestores.append(restoreEnglish)
    }
    func keyboardViewClearClipboardHistory(_ view: KeyTaoIOSKeyboardView) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, commitClipboardMedia key: String) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, previewSetting key: String, value: String) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, persistSetting key: String, value: String) {
        persistedSettings.append((key: key, value: value))
    }
    func keyboardViewCanUndo(_ view: KeyTaoIOSKeyboardView) -> Bool { false }
    func keyboardViewCanRedo(_ view: KeyTaoIOSKeyboardView) -> Bool { false }
    func keyboardViewNeedsFullAccessForHaptics(_ view: KeyTaoIOSKeyboardView) {}
    func keyboardViewDidDismissClipboardSuggestion(_ view: KeyTaoIOSKeyboardView) {}
    func keyboardViewDidUpdateInteractiveRects(_ view: KeyTaoIOSKeyboardView) {
        interactiveRectsUpdateFrames.append(view.inputModeSwitchKeyFrame())
    }
}

let lightThemePath = CommandLine.arguments[1]
let kbJsonPath = CommandLine.arguments[2]
let theme = try JSONDecoder().decode(KeyTaoImeTheme.self, from: Data(contentsOf: URL(fileURLWithPath: lightThemePath)))
let tmpRoot = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("keytao-ios-switch-test-\(getpid())", isDirectory: true)
try? FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmpRoot) }

let engine = KeyTaoIOSEngine(userRoot: tmpRoot)
let config = KeyTaoIOSImeConfig.load(userConfigURL: URL(fileURLWithPath: kbJsonPath))

// =========================================================================
// 1. Contract A on real KeyTaoIOSKeyboardView: heights 160, 238, 280, 340, 420
//    x 3, 4, 5 rows x row gaps 0, 6, 20; candidates & split rows.
// =========================================================================
do {
    let baseRows = KeyTaoIOSImeConfig.fallback.rows
    let numberRow = "1234567890".map { KeyTaoKeySpec(label: String($0), value: String($0)) }
    let rowSets: [(Int, [[KeyTaoKeySpec]])] = [
        (3, [baseRows[0], baseRows[1], baseRows[3]]),
        (4, baseRows),
        (5, [numberRow] + baseRows),
    ]
    for (rowCount, rows) in rowSets {
        for h in [160, 238, 280, 340, 420] as [CGFloat] {
            for gap in [0, 6, 20] as [CGFloat] {
                var cfg = config
                cfg.rows = rows
                cfg.keyboardHeightDp = h
                cfg.candidateBarHeightDp = 50
                cfg.verticalGapDp = gap
                let kb = KeyTaoIOSKeyboardView(engine: engine, config: cfg, theme: theme, state: .empty)
                kb.frame = CGRect(x: 0, y: 0, width: 390, height: h + 50)
                kb.layoutSubviews()
                let elems = (kb.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
                let keyFrames = elems
                    .filter { $0.accessibilityTraits.contains(.keyboardKey) }
                    .map(\.accessibilityFrameInContainerSpace)
                let iy = min(max(theme.mobile.keyboard.keyInsetY ?? 0, 0), 4)
                let expected = KeyTaoIOSKeyboardSizing.rowLayout(
                    availableHeight: h,
                    rowCount: rowCount,
                    verticalGap: gap,
                    barHeight: 50,
                    keyInsetY: iy
                )
                let distinctYs = Array(Set(keyFrames.map { ($0.minY * 100).rounded() / 100 })).sorted()
                expect(distinctYs.count == rowCount, "expected \(rowCount) rows for H=\(h) G=\(gap), got \(distinctYs.count)")
                expectNear(distinctYs[0] - 50, expected.startOffset, "row 0 startOffset for H=\(h) R=\(rowCount) G=\(gap)")
                for r in 0..<rowCount {
                    let rowFrame = keyFrames.first { abs($0.minY - distinctYs[r]) < 0.5 }!
                    expectNear(rowFrame.height, expected.rowHeight, "row \(r) height for H=\(h) R=\(rowCount) G=\(gap)")
                    if r > 0 {
                        let prevFrame = keyFrames.first { abs($0.minY - distinctYs[r - 1]) < 0.5 }!
                        expectNear(rowFrame.minY - prevFrame.maxY, expected.verticalGap, "row gap for H=\(h) R=\(rowCount) G=\(gap)")
                    }
                }
                let bottomMaxY = keyFrames.map(\.maxY).max() ?? 0
                expectNear((h + 50) - bottomMaxY, expected.verticalGap, "bottom gap equals row gap for H=\(h) R=\(rowCount) G=\(gap)")
            }
        }
    }

    // Candidate bar item frames without preedit match barGeometry (bar - 2 * inset, centred).
    var candCfg = config
    candCfg.keyboardHeightDp = 280
    candCfg.candidateBarHeightDp = 50
    candCfg.verticalGapDp = 6
    let singleLineState = KeyTaoImeState(
        preedit: "", cursor: 0, selStart: 0, selEnd: 0,
        candidates: [KeyTaoCandidate(text: "你", comment: nil), KeyTaoCandidate(text: "拟", comment: nil)],
        highlightedCandidateIndex: 0, pageSize: 5, page: 0, isLastPage: true,
        committed: "", selectKeys: "", asciiMode: false, schemaName: "键道6", accepted: true,
        candidatePanel: KeyTaoPanelModel(
            preedit: nil,
            candidates: [
                KeyTaoPanelCandidate(index: 0, label: "1", text: "你", comment: nil, selected: true),
                KeyTaoPanelCandidate(index: 1, label: "2", text: "拟", comment: nil, selected: false),
            ],
            navigation: KeyTaoPanelNavigation(canGoPrevious: false, canGoNext: false)
        )
    )
    let singleLineView = KeyTaoIOSKeyboardView(engine: engine, config: candCfg, theme: theme, state: singleLineState)
    singleLineView.frame = CGRect(x: 0, y: 0, width: 390, height: 330)
    singleLineView.layoutSubviews()
    let singleElems = (singleLineView.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
    let singleCand = singleElems.first { $0.accessibilityLabel == "你" }!
    let singleFirstKey = singleElems.first { $0.accessibilityTraits.contains(.keyboardKey) && $0.accessibilityLabel == "q" }!
    expectNear(singleCand.accessibilityFrameInContainerSpace.height, 38, "single-line candidate height = bar - 2*inset = 38")
    expectNear(singleCand.accessibilityFrameInContainerSpace.minY, 6, "single-line candidate centred at inset 6")
    expectNear(singleFirstKey.accessibilityFrameInContainerSpace.minY - singleCand.accessibilityFrameInContainerSpace.maxY, 6, "gap below single-line candidate equals row gap 6")

    // With an active code, the bar uses the two-line layout without moving the keyboard rows.
    let candState = KeyTaoImeState(
        preedit: "ni", cursor: 2, selStart: 0, selEnd: 0,
        candidates: [KeyTaoCandidate(text: "你", comment: nil), KeyTaoCandidate(text: "拟", comment: nil)],
        highlightedCandidateIndex: 0, pageSize: 5, page: 0, isLastPage: true,
        committed: "", selectKeys: "", asciiMode: false, schemaName: "键道6", accepted: true,
        candidatePanel: KeyTaoPanelModel(
            preedit: "ni",
            candidates: [
                KeyTaoPanelCandidate(index: 0, label: "1", text: "你", comment: nil, selected: true),
                KeyTaoPanelCandidate(index: 1, label: "2", text: "拟", comment: nil, selected: false),
            ],
            navigation: KeyTaoPanelNavigation(canGoPrevious: false, canGoNext: false)
        )
    )
    let candView = KeyTaoIOSKeyboardView(engine: engine, config: candCfg, theme: theme, state: candState)
    candView.frame = CGRect(x: 0, y: 0, width: 390, height: 330)
    candView.layoutSubviews()
    let candElems = (candView.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
    let preeditElem = candElems.first { $0.accessibilityIdentifier == "keytao-preedit" }
    expect(preeditElem?.accessibilityLabel == "ni", "VoiceOver exposes active preedit code")
    let firstCand = candElems.first { $0.accessibilityLabel == "你" }!
    let firstKey = candElems.first { $0.accessibilityTraits.contains(.keyboardKey) && $0.accessibilityLabel == "q" }!
    let twoLine = KeyTaoCandidateBarTwoLineLayout.compute(barHeight: 50, fontScale: 1.0)
    expectNear(preeditElem!.accessibilityFrameInContainerSpace.minY, twoLine.preeditTop, "preedit sits at top of candidate bar")
    expectNear(preeditElem!.accessibilityFrameInContainerSpace.height, twoLine.preeditHeight, "preedit line height is 14pt on 50pt bar")
    expectNear(firstCand.accessibilityFrameInContainerSpace.minY, twoLine.candidateTop, "candidate sits below preedit")
    expectNear(firstCand.accessibilityFrameInContainerSpace.height, twoLine.candidateHeight, "candidate line height is 30pt on 50pt bar")
    expect(preeditElem!.accessibilityFrameInContainerSpace.maxY < firstCand.accessibilityFrameInContainerSpace.minY, "preedit and candidate never overlap")
    expectNear(firstKey.accessibilityFrameInContainerSpace.minY, singleFirstKey.accessibilityFrameInContainerSpace.minY, "keyboard rows do not jump when code appears")

    // Code with no candidates keeps the code at its place and leaves the rest empty (no toolbar).
    let noCandState = KeyTaoImeState(
        preedit: "zzzz", cursor: 4, selStart: 0, selEnd: 0,
        candidates: [], highlightedCandidateIndex: 0, pageSize: 5, page: 0, isLastPage: true,
        committed: "", selectKeys: "", asciiMode: false, schemaName: "键道6", accepted: true,
        candidatePanel: KeyTaoPanelModel(
            preedit: "zzzz",
            candidates: [],
            navigation: KeyTaoPanelNavigation(canGoPrevious: false, canGoNext: false)
        )
    )
    let noCandView = KeyTaoIOSKeyboardView(engine: engine, config: candCfg, theme: theme, state: noCandState)
    noCandView.frame = CGRect(x: 0, y: 0, width: 390, height: 330)
    noCandView.layoutSubviews()
    let noCandElems = (noCandView.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
    let noCandPreedit = noCandElems.first { $0.accessibilityIdentifier == "keytao-preedit" }
    expect(noCandPreedit?.accessibilityLabel == "zzzz", "code without candidates stays exposed to VoiceOver")
    expectNear(noCandPreedit!.accessibilityFrameInContainerSpace.minY, preeditElem!.accessibilityFrameInContainerSpace.minY, "code without candidates keeps exact top y")
    expectNear(noCandPreedit!.accessibilityFrameInContainerSpace.minX, preeditElem!.accessibilityFrameInContainerSpace.minX, "code without candidates keeps exact left x")
    expect(!noCandElems.contains { ($0.accessibilityIdentifier ?? "").hasPrefix("keytao-toolbar-") }, "code without candidates hides idle toolbar")

    // Package switcher never duplicates a preedit line.
    var pkgState = candState
    pkgState.schemaId = ".keytao_packages"
    let pkgView = KeyTaoIOSKeyboardView(engine: engine, config: candCfg, theme: theme, state: pkgState)
    pkgView.frame = CGRect(x: 0, y: 0, width: 390, height: 330)
    pkgView.layoutSubviews()
    let pkgElems = (pkgView.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
    expect(!pkgElems.contains { $0.accessibilityIdentifier == "keytao-preedit" }, "package switcher does not show inline preedit")

    // Split layout uses the exact same even row stack.
    let splitView = KeyTaoIOSKeyboardView(engine: engine, config: candCfg, theme: theme, state: .empty)
    splitView.updateLayoutPresentation(KeyTaoIOSKeyboardLayoutPresentation(mode: .split, alternativeMode: .split, side: .right))
    splitView.frame = CGRect(x: 0, y: 0, width: 700, height: 330)
    splitView.layoutSubviews()
    let splitKeys = (splitView.accessibilityElements ?? [])
        .compactMap { $0 as? UIAccessibilityElement }
        .filter { $0.accessibilityTraits.contains(.keyboardKey) }
    let splitQ = splitKeys.first { $0.accessibilityLabel == "q" }!.accessibilityFrameInContainerSpace
    let splitA = splitKeys.first { $0.accessibilityLabel == "a" }!.accessibilityFrameInContainerSpace
    expectNear(splitQ.minY, 50, "split row 0 starts at bar bottom")
    expectNear(splitQ.height, 64, "split row height = (280 - 24)/4 = 64")
    expectNear(splitA.minY - splitQ.maxY, 6, "split row gap stays 6")
}

// =========================================================================
// 2. Contract C on real KeyTaoIOSKeyboardView: blank beside a key (gapLeft/gapRight)
// =========================================================================
do {
    let baseRows = KeyTaoIOSImeConfig.fallback.rows
    for hg in [0, 4] as [CGFloat] {
        var gapRows = baseRows
        // 9-key row 1 with blank of 1 after the 5th key ("g").
        gapRows[1][4].gapRight = 1
        var gapCfg = config
        gapCfg.rows = gapRows
        gapCfg.horizontalGapDp = hg
        gapCfg.verticalGapDp = 6
        gapCfg.keyboardHeightDp = 238
        gapCfg.candidateBarHeightDp = 50
        let v = KeyTaoIOSKeyboardView(engine: engine, config: gapCfg, theme: theme, state: .empty)
        v.frame = CGRect(x: 0, y: 0, width: 390, height: 288)
        v.layoutSubviews()
        let keys = (v.accessibilityElements ?? [])
            .compactMap { $0 as? UIAccessibilityElement }
            .filter { $0.accessibilityTraits.contains(.keyboardKey) }
        func keyRect(_ label: String) -> CGRect {
            keys.first { $0.accessibilityLabel == label }!.accessibilityFrameInContainerSpace
        }
        let q = keyRect("q")
        let p = keyRect("p")
        let a = keyRect("a")
        let g = keyRect("g")
        let h = keyRect("h")
        let l = keyRect("l")
        expectNear(a.width, q.width, "9-key row keys keep exact 10-key width (hg=\(hg))")
        expectNear(g.width, q.width, "key with gapRight keeps its drawn width (hg=\(hg))")
        expectNear(h.minX - g.maxX, q.width + hg, "blank of 1 between g and h equals 1 key width + column gap (hg=\(hg))")
        let row0Span = p.maxX - q.minX
        let row1Span = l.maxX - a.minX
        expectNear(row1Span, row0Span - hg, "9-key row with blank of 1 matches 10-key row width modulo 1 column gap (hg=\(hg))")
        // Touch inside the blank goes to the nearer key, never a dead zone.
        let blankLeft = CGPoint(x: g.maxX + (h.minX - g.maxX) * 0.25, y: g.midY)
        let blankRight = CGPoint(x: g.maxX + (h.minX - g.maxX) * 0.75, y: g.midY)
        expect(v.hitKeyLabel(at: blankLeft) == "g", "left half of blank hits g (hg=\(hg))")
        expect(v.hitKeyLabel(at: blankRight) == "h", "right half of blank hits h (hg=\(hg))")
    }
}

// =========================================================================
// 3. Contract B: decoding title & toggle, older-core fallback, ordering,
//    two-column toggles, fixed-width title column choices, wrapped fallback,
//    and clipped panel edge.
// =========================================================================

// Older-core JSON (no title, no toggle) + new-core JSON (with title and toggle).
let mixedSwitchJson = """
[
  {"name":"ascii_mode","options":[],"states":["中文","英文"],"title":"中英文","toggle":false},
  {"name":"emoji","options":[],"states":["表情关","表情开"],"reset":1,"title":"表情","toggle":true},
  {"name":"legacy_toggle","options":[],"states":["旧关","旧开"]},
  {"options":["","opt_b","opt_c"],"states":["忽略","乙","丙"]}
]
""".data(using: .utf8)!
let decodedSwitches = try JSONDecoder().decode([KeyTaoRimeSchemaSwitch].self, from: mixedSwitchJson)
expect(decodedSwitches[0].title == "中英文" && decodedSwitches[0].toggle == false, "decodes title and toggle=false")
expect(decodedSwitches[1].title == "表情" && decodedSwitches[1].toggle == true, "decodes title and toggle=true")
expect(decodedSwitches[2].title == nil && decodedSwitches[2].toggle == nil, "older core JSON without title/toggle decodes as nil")
expect(decodedSwitches[3].options == ["", "opt_b", "opt_c"], "JSON decoding keeps empty option slots")
expect(decodedSwitches[3].optionNames == ["opt_b", "opt_c"], "optionNames omits blank slots")

let fallbackResolved = KeyTaoRimeSwitchPanel.resolveEntries(
    switches: decodedSwitches,
    options: ["emoji": true, "legacy_toggle": false, "opt_c": true],
    hideAsciiMode: false
)
expect(fallbackResolved.count == 4, "all 4 visible switches resolved")
if case let .toggle(title, opt, _, enabled) = fallbackResolved[0] {
    expect(title == "表情" && opt == "emoji" && enabled == true, "toggles come first with core title")
} else { fail("entry 0 must be toggle 表情") }
if case let .toggle(title, opt, _, enabled) = fallbackResolved[1] {
    expect(title == "旧开" && opt == "legacy_toggle" && enabled == false, "older-core toggle falls back to second state")
} else { fail("entry 1 must be legacy toggle") }
if case let .choiceGroup(title, opts, _) = fallbackResolved[2] {
    expect(title == "中英文" && opts.map(\.label) == ["中文", "英文"], "boolean choice with toggle=false resolves as choice group")
} else { fail("entry 2 must be choice group 中英文") }
if case let .choiceGroup(title, opts, _) = fallbackResolved[3] {
    expect(title == "乙 / 丙" && opts.map(\.label) == ["乙", "丙"] && opts[1].selected, "older-core choice falls back to ' / ' joined states")
} else { fail("entry 3 must be legacy choice group") }

// Full Wanxiang-style panel test on real KeyTaoIOSKeyboardView.
let switches: [KeyTaoRimeSchemaSwitch] = [
    KeyTaoRimeSchemaSwitch(name: "ascii_mode", options: [], states: ["中文", "英文"], reset: nil, title: "中英文", toggle: false),
    KeyTaoRimeSchemaSwitch(name: "hidden_flag", options: [], states: [], reset: 1),
    KeyTaoRimeSchemaSwitch(name: "emoji", options: [], states: ["💀", "😄", "多余"], reset: 1, title: "表情", toggle: true),
    KeyTaoRimeSchemaSwitch(name: "one_state", options: [], states: ["仅一态"], reset: nil),
    KeyTaoRimeSchemaSwitch(name: nil, options: ["user_predict_off", "user_predict_reorder", "user_predict_post"], states: ["关闭预测", "上下文调频", "弹出预测"], reset: nil, title: "输入预测", toggle: false),
    KeyTaoRimeSchemaSwitch(name: nil, options: ["raw_input", "tone_display", "full_pinyin"], states: ["原编码", "有声调", "无声调"], reset: nil, title: "编码显示", toggle: false),
    KeyTaoRimeSchemaSwitch(name: nil, options: ["s2s", "s2t", "s2hk", "s2tw"], states: ["简体", "通繁", "港繁"], reset: nil, title: "简繁", toggle: false),
    KeyTaoRimeSchemaSwitch(name: nil, options: ["gap_a", "gap_b", "gap_c"], states: ["", "乙", "丙"], reset: nil),
    KeyTaoRimeSchemaSwitch(name: nil, options: ["only_a", "hidden_b"], states: ["仅此项"], reset: nil, title: "单项", toggle: false),
    KeyTaoRimeSchemaSwitch(name: "ascii_punct", options: [], states: ["中标", "英标"], reset: nil, title: "标点", toggle: false),
    KeyTaoRimeSchemaSwitch(name: "english", options: [], states: ["英文关", "英文开"], reset: nil, title: "英文候选", toggle: true),
]
let optionsMap: [String: Bool] = [
    "ascii_mode": false,
    "hidden_flag": true,
    "emoji": true,
    "user_predict_off": false,
    "user_predict_reorder": true,
    "user_predict_post": false,
    "raw_input": false,
    "tone_display": false,
    "full_pinyin": false,
    "s2s": false,
    "s2t": true,
    "s2hk": false,
    "s2tw": false,
    "gap_a": false,
    "gap_b": false,
    "gap_c": true,
    "only_a": false,
    "hidden_b": false,
    "ascii_punct": false,
    "english": true,
]

let rimeOptions = KeyTaoRimeOptionsState(
    schemas: [KeyTaoRimeSchema(id: "wanxiang", name: "万象拼音")],
    currentSchema: KeyTaoRimeSchema(id: "wanxiang", name: "万象拼音"),
    englishSchemaID: nil,
    switches: switches,
    options: optionsMap,
    packages: [],
    keyboards: [],
    themes: []
)

let spy = SpyDelegate()
let view = KeyTaoIOSKeyboardView(engine: engine, config: config, theme: theme, state: .empty)
view.delegate = spy
view.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
view.layoutSubviews()
let initialElems = (view.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
guard let rimeBtn = initialElems.first(where: { ($0.accessibilityIdentifier ?? "").contains("rime") || $0.accessibilityLabel == "Rime" }) else {
    fail("could not locate rime toolbar button")
}
expect(rimeBtn.accessibilityActivate(), "activate rime panel button")
view.update(rimeOptions: rimeOptions)
view.layoutSubviews()
expect(view.isRimeMenuOpen, "rime menu must be open")

let elems = (view.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
func elem(_ label: String) -> UIAccessibilityElement? {
    elems.first { $0.accessibilityLabel == label }
}

// Hidden unlabelled switch must not be shown; no 未选择 / 切换 / ON / OFF text.
expect(elems.allSatisfy { !($0.accessibilityLabel ?? "").contains("hidden_flag") }, "unlabelled switch must be hidden")
expect(elems.allSatisfy { !($0.accessibilityLabel ?? "").contains("未选择") }, "must not show 未选择")
expect(elems.allSatisfy { !($0.accessibilityLabel ?? "").contains("切换") }, "must not show 切换")
expect(elems.allSatisfy {
    let label = $0.accessibilityLabel ?? ""
    return !label.contains("ON") && !label.contains("OFF")
}, "toggles must not contain ON/OFF text")

// Toggles appear first in two columns, with title only and 开/关 accessibilityValue.
let emojiToggle = elem("表情")!
let oneStateToggle = elem("仅一态")!
let englishToggle = elem("英文候选")!
expect(emojiToggle.accessibilityTraits.contains(.selected) && emojiToggle.accessibilityValue == "开", "enabled toggle reports selected and 开")
expect(!oneStateToggle.accessibilityTraits.contains(.selected) && oneStateToggle.accessibilityValue == "关", "disabled single-state toggle reports 关")
expect(abs(emojiToggle.accessibilityFrameInContainerSpace.minY - oneStateToggle.accessibilityFrameInContainerSpace.minY) < 1, "first two toggles stand in two columns")
expect(oneStateToggle.accessibilityFrameInContainerSpace.minX > emojiToggle.accessibilityFrameInContainerSpace.maxX, "second toggle is in column 2")
expect(englishToggle.accessibilityFrameInContainerSpace.minY > emojiToggle.accessibilityFrameInContainerSpace.maxY, "third toggle wraps to next toggle row")

// Choice titles appear after all toggles, share a fixed left column <= 30% width.
let titleZhEn = elem("中英文")!
let titlePredict = elem("输入预测")!
let titleRaw = elem("编码显示")!
let titleS2S = elem("简繁")!
let titleFallback = elem("乙 / 丙")!
expect(titleZhEn.accessibilityFrameInContainerSpace.minY > englishToggle.accessibilityFrameInContainerSpace.maxY, "choices follow all toggles")
expectNear(titleZhEn.accessibilityFrameInContainerSpace.minX, titlePredict.accessibilityFrameInContainerSpace.minX, "choice titles align in left column")
expectNear(titleZhEn.accessibilityFrameInContainerSpace.width, titlePredict.accessibilityFrameInContainerSpace.width, "choice titles share fixed column width")
expect(titlePredict.accessibilityFrameInContainerSpace.width <= (390 - 21) * 0.30 + 0.5, "title column width <= 30% of panel width")
expect(titleFallback.accessibilityTraits == .staticText, "choice title is exposed as staticText")

// Every labelled option of every choice group is a separate VoiceOver button with correct selected trait.
for label in ["中文", "英文", "关闭预测", "上下文调频", "弹出预测", "原编码", "有声调", "无声调", "简体", "通繁", "港繁", "乙", "丙", "仅此项", "中标", "英标"] {
    expect(elem(label) != nil, "expected choice option element '\(label)'")
}
// Unlabelled s2tw and gap_a are omitted.
expect(elem("s2tw") == nil && elem("gap_a") == nil, "unlabelled choice options must be omitted")

// Selected traits match librime (none on -> index 0 selected: 中文, 原编码, 仅此项, 中标).
expect(elem("中文")!.accessibilityTraits.contains(.selected), "中文 must be selected")
expect(!elem("英文")!.accessibilityTraits.contains(.selected), "英文 must not be selected")
expect(elem("上下文调频")!.accessibilityTraits.contains(.selected), "上下文调频 must be selected")
expect(!elem("关闭预测")!.accessibilityTraits.contains(.selected), "关闭预测 must not be selected")
expect(elem("原编码")!.accessibilityTraits.contains(.selected), "原编码 must default to selected when none is on")
expect(!elem("有声调")!.accessibilityTraits.contains(.selected), "有声调 must not be selected")
expect(elem("通繁")!.accessibilityTraits.contains(.selected), "通繁 must be selected")
expect(elem("丙")!.accessibilityTraits.contains(.selected), "丙 must be selected (positional alignment preserved)")
expect(elem("仅此项")!.accessibilityTraits.contains(.selected), "single labelled option must be selected")

// Single-line segmented choices stand to the right of their title on one row, and next choice starts on a new line.
let predict0 = elem("关闭预测")!.accessibilityFrameInContainerSpace
let predict2 = elem("弹出预测")!.accessibilityFrameInContainerSpace
let raw0 = elem("原编码")!.accessibilityFrameInContainerSpace
let s2s0 = elem("简体")!.accessibilityFrameInContainerSpace
expect(abs(predict0.minY - predict2.minY) < 1, "predict group fits on one row at 390pt")
expect(predict0.minX > titlePredict.accessibilityFrameInContainerSpace.maxX, "choices sit to the right of title column")
expect(raw0.minY > predict0.maxY, "next choice group starts on a new line")
expectNear(raw0.minX, predict0.minX, "segmented tracks align vertically across choice rows")
expect(s2s0.minY > raw0.maxY, "s2s group starts on a new line")
expect(titleS2S.accessibilityFrameInContainerSpace.minY > titleRaw.accessibilityFrameInContainerSpace.maxY, "choice titles advance per row")

// Tapping a boolean choice option dispatches rimeOption true/false.
spy.triggeredCommands.removeAll()
expect(elem("英文")!.accessibilityActivate(), "activate 英文")
expect(
    spy.triggeredCommands.last == KeyTaoKeyCommand(type: KeyTaoCommandType.rimeOption, value: "ascii_mode", fallbackValue: "true"),
    "activating 英文 dispatches ascii_mode=true, got \(String(describing: spy.triggeredCommands.last))"
)

// Tapping a radio option dispatches rimeOption carrying ALL raw options (including unlabelled s2tw).
spy.triggeredCommands.removeAll()
expect(elem("港繁")!.accessibilityActivate(), "activate 港繁")
guard let cmd = spy.triggeredCommands.last else {
    fail("activating 港繁 must dispatch command")
}
expect(cmd.type == KeyTaoCommandType.rimeOption && cmd.value == "s2hk", "expected rimeOption s2hk, got \(cmd)")
let fallback = cmd.fallbackValue ?? ""
expect(fallback.contains("s2s") && fallback.contains("s2t") && fallback.contains("s2hk") && fallback.contains("s2tw"),
       "radio command must carry all raw group options including unlabelled s2tw, got '\(fallback)'")

let updates = KeyTaoRimeSwitchPanel.buildRadioOptionUpdates(
    selectedOption: "s2hk",
    allGroupOptions: KeyTaoRimeSwitchPanel.decodeRadioGroupAction(fallback)!
)
expect(updates.count == 4, "all 4 options updated")
expect(updates.filter { $0.1 }.map(\.0) == ["s2hk"], "exactly one option enabled")
expect(Set(updates.filter { !$0.1 }.map(\.0)) == Set(["s2s", "s2t", "s2tw"]), "all other options disabled including unlabelled s2tw")

// Long labels wrap onto multiple rows with the title placed ABOVE them.
let longLabels = ["关闭辅助码提示", "仅首字显示辅助码提示", "全词显示辅助码与声调提示"]
let longLayout = KeyTaoRimeSwitchPanel.layoutChoiceGroup(
    labels: longLabels,
    availableWidth: 369,
    titleColumnWidth: 60,
    gap: 7,
    measureSegmentText: { CGFloat($0.count) * 13 },
    measureWrappedText: { CGFloat($0.count) * 14 }
)
expect(longLayout.wrapped && longLayout.trackRect == nil, "long labels fall back to wrapped layout")
expect(longLayout.cells.count == 3 && longLayout.cells[2].top > longLayout.cells[0].top, "long labels wrap onto new row")
expect(longLayout.cells[0].top >= longLayout.titleRect.maxY, "title sits above wrapped choices")
for (idx, cell) in longLayout.cells.enumerated() {
    expect(cell.width >= CGFloat(longLabels[idx].count) * 14 + KeyTaoRimeSwitchPanel.radioHorizontalChrome - 0.5, "cell \(idx) must not cut label")
}

// Chinese switch snapshot covers radio groups and unlabelled hidden switches.
let snap = keyTaoChineseSwitchSnapshot(
    names: switches.flatMap(\.optionNames),
    optionValue: { optionsMap[$0] == true }
)
expect(snap["ascii_mode"] == nil, "ascii_mode excluded from snapshot")
expect(snap["hidden_flag"] == true, "hidden unlabelled switch preserved in snapshot")
expect(snap["s2t"] == true && snap["s2tw"] == false, "radio options preserved in snapshot")

// Clipped panel edge: at 390x300, rows straddling keyboardBottom() (300) must have
// VoiceOver and touch frames cut at keyboardBottom() and top, never extending past 300.
view.frame = CGRect(x: 0, y: 0, width: 390, height: 300)
view.layoutSubviews()
let compactElems = (view.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
let panelLabels: Set<String> = [
    "表情", "仅一态", "英文候选", "中英文", "中文", "英文",
    "输入预测", "关闭预测", "上下文调频", "弹出预测",
    "编码显示", "原编码", "有声调", "无声调",
    "简繁", "简体", "通繁", "港繁",
]
let panelElems = compactElems.filter { panelLabels.contains($0.accessibilityLabel ?? "") }
expect(!panelElems.isEmpty, "expected visible panel elements at 390x300")
for element in panelElems {
    let frame = element.accessibilityFrameInContainerSpace
    expect(frame.minY >= config.candidateBarHeightDp - 0.5,
           "VoiceOver frame for '\(element.accessibilityLabel ?? "")' extended above panel top: \(frame)")
    expect(frame.maxY <= 300.0 + 0.5,
           "VoiceOver frame for '\(element.accessibilityLabel ?? "")' extended past keyboardBottom (300): \(frame)")
}
let straddling = panelElems.first {
    $0.accessibilityTraits.contains(.button)
        && abs($0.accessibilityFrameInContainerSpace.maxY - 300.0) < 0.5
}
expect(straddling != nil, "expected a button straddling keyboardBottom (300)")
if let straddling {
    let f = straddling.accessibilityFrameInContainerSpace
    // Touch below keyboardBottom() must not reach the clipped-out lower portion of the cell.
    expect(!view.beginAuxiliaryTouch(at: CGPoint(x: f.midX, y: 310)),
           "touch below keyboardBottom must be ignored")
    // Touch inside the visible upper portion above keyboardBottom() still hits the panel.
    expect(view.beginAuxiliaryTouch(at: CGPoint(x: f.midX, y: min(f.midY, 295))),
           "touch inside visible clipped rect must still hit panel")
}

// =========================================================================
// 4. Language toolbar key: single current-state character, icon width,
//    no selected state, VoiceOver label/hint, and unclipped emoji button.
// =========================================================================
do {
    var cfg = config
    cfg.keyboardHeightDp = 238
    cfg.candidateBarHeightDp = 50
    cfg.verticalGapDp = 6
    var zhState = KeyTaoImeState.empty
    zhState.asciiMode = false
    let kb = KeyTaoIOSKeyboardView(engine: engine, config: cfg, theme: theme, state: zhState)
    kb.frame = CGRect(x: 0, y: 0, width: 390, height: 288)
    kb.layoutSubviews()
    let zhElems = (kb.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
    guard let rimeBtn = zhElems.first(where: { $0.accessibilityLabel == "Rime" }),
          let langZh = zhElems.first(where: { $0.accessibilityLabel == "中文" }),
          let emojiBtn = zhElems.first(where: { $0.accessibilityLabel == "Emoji" }) else {
        fail("expected Rime, 中文, and Emoji toolbar buttons in Chinese mode")
    }
    expect(langZh.accessibilityHint == "点按切换到英文", "Chinese mode language hint must prompt switch to English")
    expect(!langZh.accessibilityTraits.contains(.selected), "language toggle must not have selected look in Chinese mode")
    expectNear(langZh.accessibilityFrameInContainerSpace.width, rimeBtn.accessibilityFrameInContainerSpace.width,
               "language key must have the same width as other toolbar icon keys")
    expectNear(emojiBtn.accessibilityFrameInContainerSpace.width, rimeBtn.accessibilityFrameInContainerSpace.width,
               "emoji key must not be cut off at 390pt")

    var enState = KeyTaoImeState.empty
    enState.asciiMode = true
    kb.update(state: enState)
    kb.layoutSubviews()
    let enElems = (kb.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
    guard let langEn = enElems.first(where: { $0.accessibilityLabel == "英文" }) else {
        fail("expected 英文 toolbar button in English mode")
    }
    expect(langEn.accessibilityHint == "点按切换到中文", "English mode language hint must prompt switch to Chinese")
    expect(!langEn.accessibilityTraits.contains(.selected), "language toggle must not have selected look in English mode")
    expectNear(langEn.accessibilityFrameInContainerSpace.width, rimeBtn.accessibilityFrameInContainerSpace.width,
               "English language key must have the same width as other toolbar icon keys")
    expect(enElems.allSatisfy { ($0.accessibilityLabel ?? "") != "En" }, "En must not appear on language toolbar button")

    // Mode key inside keyboard layout also exposes 中文/英文 + switch hint.
    var modeRows = KeyTaoIOSImeConfig.fallback.rows
    modeRows[3][0] = KeyTaoKeySpec(
        label: "",
        weight: 1.05,
        action: KeyTaoKeyCommand(type: KeyTaoCommandType.mode, value: nil, fallbackValue: nil)
    )
    var modeCfg = cfg
    modeCfg.rows = modeRows
    modeCfg.asciiRows = modeRows
    let modeKb = KeyTaoIOSKeyboardView(engine: engine, config: modeCfg, theme: theme, state: zhState)
    modeKb.frame = CGRect(x: 0, y: 0, width: 390, height: 288)
    modeKb.layoutSubviews()
    let modeZhKey = (modeKb.accessibilityElements ?? [])
        .compactMap { $0 as? UIAccessibilityElement }
        .first { $0.accessibilityTraits.contains(.keyboardKey) && $0.accessibilityLabel == "中文" }
    expect(modeZhKey?.accessibilityHint == "点按切换到英文", "layout mode key reports 中文 and switch hint")
    modeKb.update(state: enState)
    modeKb.layoutSubviews()
    let modeEnKey = (modeKb.accessibilityElements ?? [])
        .compactMap { $0 as? UIAccessibilityElement }
        .first { $0.accessibilityTraits.contains(.keyboardKey) && $0.accessibilityLabel == "英文" }
    expect(modeEnKey?.accessibilityHint == "点按切换到中文", "layout mode key reports 英文 and switch hint in English mode")

    // Review check (b): unlabelled mode key with value "chinese" / "english" shows its own fixed value
    // regardless of current state; only without a value follows the current state.
    var fixedModeRows = KeyTaoIOSImeConfig.fallback.rows
    fixedModeRows[3][0] = KeyTaoKeySpec(
        label: "",
        weight: 1.0,
        action: KeyTaoKeyCommand(type: KeyTaoCommandType.mode, value: "chinese", fallbackValue: nil)
    )
    fixedModeRows[3][1] = KeyTaoKeySpec(
        label: "",
        weight: 1.0,
        action: KeyTaoKeyCommand(type: KeyTaoCommandType.mode, value: "english", fallbackValue: nil)
    )
    var fixedModeCfg = cfg
    fixedModeCfg.rows = fixedModeRows
    fixedModeCfg.asciiRows = fixedModeRows
    let fixedModeKb = KeyTaoIOSKeyboardView(engine: engine, config: fixedModeCfg, theme: theme, state: zhState)
    fixedModeKb.frame = CGRect(x: 0, y: 0, width: 390, height: 288)
    fixedModeKb.layoutSubviews()
    for stateInMode in [zhState, enState] {
        fixedModeKb.update(state: stateInMode)
        fixedModeKb.layoutSubviews()
        let elems = (fixedModeKb.accessibilityElements ?? [])
            .compactMap { $0 as? UIAccessibilityElement }
            .filter { $0.accessibilityTraits.contains(.keyboardKey) }
        let zhFixed = elems.first { $0.accessibilityLabel == "中文" }
        let enFixed = elems.first { $0.accessibilityLabel == "英文" }
        expect(zhFixed != nil && zhFixed?.accessibilityHint == nil,
               "fixed chinese mode key keeps 中文 label (no toggle hint) in asciiMode=\(stateInMode.asciiMode)")
        expect(enFixed != nil && enFixed?.accessibilityHint == nil,
               "fixed english mode key keeps 英文 label (no toggle hint) in asciiMode=\(stateInMode.asciiMode)")
    }
}

// =========================================================================
// 5. Step 2: unified emoji & symbol browse page + unified search on real view
// =========================================================================
do {
    KeyTaoIOSKeywordStore.shared.overrideForTesting(
        emoji: [
            "😂": ["笑哭", "smile", "laugh"],
            "😀": ["笑脸", "smile", "grin"],
            "⭐": ["星星", "星", "star"],
        ],
        symbol: [
            "→": ["右箭头", "箭头", "arrow"],
            "★": ["星号", "星", "star"],
            "☺": ["笑脸符号", "smile"],
        ]
    )

    func kbMode(_ value: String) -> KeyTaoKeyCommand {
        KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: value, fallbackValue: nil)
    }

    var cfg = config
    cfg.keyboardHeightDp = 238
    cfg.candidateBarHeightDp = 50
    cfg.verticalGapDp = 6
    cfg.horizontalGapDp = 4
    cfg.symbolRows = [
        [
            KeyTaoKeySpec(label: "中文", action: kbMode("symbols")),
            KeyTaoKeySpec(label: "英文", action: kbMode("symbols_en")),
            KeyTaoKeySpec(label: "颜文", action: kbMode("symbols_kaomoji")),
            KeyTaoKeySpec(label: "Emoji", action: kbMode("emoji:last")),
        ],
        [
            KeyTaoKeySpec(label: "→", value: "→", action: .directInput("→")),
            KeyTaoKeySpec(label: "", value: "", action: .directInput("")),
            KeyTaoKeySpec(label: "★", value: "★", action: .directInput("★")),
            KeyTaoKeySpec(label: "☺", value: "☺", action: .directInput("☺")),
        ],
        [
            KeyTaoKeySpec(label: "返回", action: kbMode("back")),
        ],
    ]
    cfg.customRows["symbols_kaomoji"] = [
        cfg.symbolRows[0],
        [
            KeyTaoKeySpec(label: "(^_^)", value: "(^_^)", action: .directInput("(^_^)")),
            KeyTaoKeySpec(label: "ʕ•ᴥ•ʔ", value: "ʕ•ᴥ•ʔ", action: .directInput("ʕ•ᴥ•ʔ")),
        ],
        cfg.symbolRows[2],
    ]
    cfg.customRows["symbols_emoji_face"] = [
        [
            KeyTaoKeySpec(label: "最近", action: kbMode("symbols_emoji_recent")),
            KeyTaoKeySpec(label: "表情", action: kbMode("symbols_emoji_face")),
            KeyTaoKeySpec(label: "手势", action: kbMode("symbols_emoji_hand")),
        ],
        [
            KeyTaoKeySpec(label: "😂", value: "😂", action: .directInput("😂")),
            KeyTaoKeySpec(label: "😀", value: "😀", action: .directInput("😀")),
            KeyTaoKeySpec(label: "⭐", value: "⭐", action: .directInput("⭐")),
        ],
        [KeyTaoKeySpec(label: "返回", action: kbMode("back"))],
    ]
    cfg.customRows["symbols_emoji_hand"] = [
        cfg.customRows["symbols_emoji_face"]![0],
        [KeyTaoKeySpec(label: "👍", value: "👍", action: .directInput("👍"))],
        cfg.customRows["symbols_emoji_face"]![2],
    ]

    let spy = SpyDelegate()
    var zhState = KeyTaoImeState.empty
    zhState.asciiMode = false
    let kb = KeyTaoIOSKeyboardView(engine: engine, config: cfg, theme: theme, state: zhState)
    kb.delegate = spy
    kb.frame = CGRect(x: 0, y: 0, width: 390, height: 288)
    kb.setRecentCharactersForTesting(emojis: ["😂"], symbols: ["→"])

    // Open emoji page via legacy symbols_emoji_recent -> redirects to symbols_emoji_face, no "最近" tab
    kb.setLayer("symbols_emoji_recent")
    kb.layoutSubviews()
    let emojiElems = (kb.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
    expect(emojiElems.allSatisfy { $0.accessibilityLabel != "最近" }, "separate 最近 tab must be removed")
    let faceTab = emojiElems.first { $0.accessibilityLabel == "表情" && $0.accessibilityFrameInContainerSpace.minY < 50 }
    expect(faceTab?.accessibilityTraits.contains(.selected) == true, "active emoji tab reports selected")
    let emojiSeg = emojiElems.first { $0.accessibilityLabel == "表情" && $0.accessibilityFrameInContainerSpace.minY > 200 }
    let symSeg = emojiElems.first { $0.accessibilityLabel == "符号" && $0.accessibilityFrameInContainerSpace.minY > 200 }
    expect(emojiSeg?.accessibilityTraits.contains(.selected) == true, "表情 segment reports selected on emoji page")
    expect(symSeg?.accessibilityTraits.contains(.selected) == false, "符号 segment not selected on emoji page")
    let smileCell = emojiElems.first { $0.accessibilityLabel == "笑哭" }
    expect(smileCell != nil, "emoji cell exposes first keyword as VoiceOver label")

    // Switch to symbols page -> Emoji tab filtered out since footer has segment, kaomoji uses 4 wide cols
    kb.setLayer("symbols")
    kb.layoutSubviews()
    let symElems = (kb.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
    expect(symElems.allSatisfy { $0.accessibilityLabel != "Emoji" }, "Emoji tab removed from symbol header when segment exists")
    let arrowCell = symElems.first { $0.accessibilityLabel == "右箭头" }
    expect(arrowCell != nil, "symbol cell exposes first keyword as VoiceOver label")
    let symFooterSeg = symElems.first { $0.accessibilityLabel == "符号" && $0.accessibilityFrameInContainerSpace.minY > 200 }
    expect(symFooterSeg?.accessibilityTraits.contains(.selected) == true, "符号 segment reports selected on symbol page")

    kb.setLayer("symbols_kaomoji")
    kb.layoutSubviews()
    let kaoElems = (kb.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
    let kaoCell = kaoElems.first { $0.accessibilityLabel == "(^_^)" }
    expect(kaoCell != nil, "kaomoji cell visible")
    if let kaoCell {
        expectNear(kaoCell.accessibilityFrameInContainerSpace.width, (390 - 12) / 4.0, "kaomoji cell uses 4-column width")
    }

    // Open unified search from symbols_kaomoji
    kb.beginSearch()
    kb.frame = CGRect(x: 0, y: 0, width: 390, height: 288 + kb.emojiSearchExtraHeight)
    kb.layoutSubviews()
    expect(kb.isEmojiSearching, "search is active")
    expect(!kb.isSearchEnglish, "search starts in keyboard Chinese mode")
    let searchEmptyElems = (kb.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
    let searchField = searchEmptyElems.first { $0.accessibilityTraits.contains(.searchField) }
    expect(searchField != nil, "search field exposes .searchField trait")

    // Toggle language during Chinese composition -> drops composition, keeps query, switches to English
    _ = kb.appendEmojiSearchText("星")
    var composing = zhState
    composing.preedit = "xing"
    composing.candidatePanel.preedit = "xing"
    composing.candidatePanel.candidates = [
        KeyTaoPanelCandidate(index: 0, label: "1", text: "星", comment: nil, selected: true),
        KeyTaoPanelCandidate(index: 1, label: "2", text: "行", comment: nil, selected: false),
    ]
    kb.update(state: composing)
    kb.layoutSubviews()
    kb.toggleSearchLanguage()
    expect(kb.isSearchEnglish, "search toggled to English")
    expect(kb.searchQueryText == "星", "toggling search language keeps existing query")
    expect(spy.searchLanguageChanges.last?.english == true && spy.searchLanguageChanges.last?.dropComposition == true,
           "toggling language with open composition drops preedit")

    // Search English "smile" -> finds both emoji and symbol results; tapping commits and keeps search open
    kb.update(state: zhState)
    kb.setSearchQueryForTesting("smile")
    kb.layoutSubviews()
    let smileSearchElems = (kb.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
    expect(smileSearchElems.contains(where: { $0.accessibilityLabel == "笑哭" }), "English query finds matching emoji")
    expect(smileSearchElems.contains(where: { $0.accessibilityLabel == "笑脸符号" }), "English query finds matching symbol")
    if let symResult = smileSearchElems.first(where: { $0.accessibilityLabel == "笑脸符号" }) {
        expect(symResult.accessibilityActivate(), "tapping search result activates")
        expect(spy.committedSearchResults == ["☺"], "search result commits to host app")
        expect(kb.isEmojiSearching, "search stays open after tapping result")
        expect(kb.currentRecentSymbols.first == "☺", "tapped symbol recorded at front of recent symbols")
    }

    // End search -> restores origin layer and restores original Chinese keyboard mode
    kb.endSearch()
    expect(!kb.isEmojiSearching, "endSearch closes search")
    expect(spy.searchEndRestores.last == false, "endSearch restores original Chinese keyboard mode")
    let restoredElems = (kb.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
    expect(restoredElems.contains(where: { $0.accessibilityLabel == "(^_^)" }), "endSearch returns to origin kaomoji tab")

    // Plain tabless symbol layer stays ordinary Contract A rows with toolbar
    var plainCfg = config
    plainCfg.symbolRows = [
        [KeyTaoKeySpec(label: "【", value: "【"), KeyTaoKeySpec(label: "】", value: "】")],
        [KeyTaoKeySpec(label: "，", value: "，"), KeyTaoKeySpec(label: "。", value: "。")],
        [KeyTaoKeySpec(label: "返回", action: kbMode("back"))],
    ]
    let plainKb = KeyTaoIOSKeyboardView(engine: engine, config: plainCfg, theme: theme, state: zhState)
    plainKb.frame = CGRect(x: 0, y: 0, width: 390, height: 288)
    plainKb.setLayer("symbols")
    plainKb.layoutSubviews()
    let plainElems = (plainKb.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
    expect(plainElems.contains(where: { $0.accessibilityLabel == "Rime" }), "plain tabless symbol layer keeps toolbar under Contract A")
}

// =========================================================================
// 6. Section G: Edit actions use Tabler icon font across all draw paths
//    and toolbar buttons; emoji/symbol typed entries and words stay text.
// =========================================================================
do {
    let baseFont = UIFont.systemFont(ofSize: 18)
    // Hint path with VS16 emoji variation selector (✂️) and cut look-alikes (✁, ✄)
    for raw in ["✂️", "✂\u{FE0E}", "✁", "✄", "☑️", "❐", "▣"] {
        let resolvedHint = KeyTaoIOSKeyboardView.resolvedEditTextAndFont(
            raw,
            baseFont: baseFont,
            isHintOrSlot: true,
            isEditAction: false
        )
        expect(resolvedHint.font.fontName == "KeyTaoIcons", "hint '\(raw)' must resolve to KeyTaoIcons font")
        expect(!resolvedHint.text.unicodeScalars.contains { $0.value == 0xFE0F || $0.value == 0xFE0E },
               "hint '\(raw)' must strip variation selector to avoid emoji fallback")

        // Press bubble / long-press popup / edit key label path
        let resolvedEdit = KeyTaoIOSKeyboardView.resolvedEditTextAndFont(
            raw,
            baseFont: baseFont,
            isHintOrSlot: false,
            isEditAction: true
        )
        expect(resolvedEdit.font.fontName == "KeyTaoIcons", "edit bubble/popup '\(raw)' must resolve to KeyTaoIcons font")
        if raw.contains("✂") || raw == "✁" || raw == "✄" {
            expect(resolvedEdit.text == "\u{2702}", "cut sign '\(raw)' must normalize to U+2702")
        }

        // Typed emoji/symbol entry path (NOT hint/slot, NOT edit action) stays system font
        let typedEntry = KeyTaoIOSKeyboardView.resolvedEditTextAndFont(
            raw,
            baseFont: baseFont,
            isHintOrSlot: false,
            isEditAction: false
        )
        expect(typedEntry.font.fontName != "KeyTaoIcons", "typed entry '\(raw)' must keep system font")
        expect(typedEntry.text == raw, "typed entry '\(raw)' must preserve original text")
    }

    // Rule 4: words stay words even on edit actions
    for word in ["全选", "复制", "剪切", "粘贴"] {
        let resolved = KeyTaoIOSKeyboardView.resolvedEditTextAndFont(
            word,
            baseFont: baseFont,
            isHintOrSlot: false,
            isEditAction: true
        )
        expect(resolved.font.fontName != "KeyTaoIcons", "edit word '\(word)' must keep text font")
        expect(resolved.text == word, "edit word '\(word)' must stay intact")
    }

    // Rule 3: toolbar buttons show icons with icon width & Chinese VoiceOver labels; only the
    // user's own words stay words. The default toolbar has no 加词; it is offered in the App.
    var tbCfg = config
    tbCfg.keyboardHeightDp = 238
    tbCfg.candidateBarHeightDp = 50
    tbCfg.toolbarButtons = [
        KeyTaoToolbarButtonSpec(id: "tb_undo", label: "", action: .edit("undo")),
        KeyTaoToolbarButtonSpec(id: "tb_redo", label: "", action: .edit("redo")),
        KeyTaoToolbarButtonSpec(id: "tb_selectAll", label: "", action: .edit("selectAll")),
        KeyTaoToolbarButtonSpec(id: "tb_copy", label: "", action: .edit("copy")),
        KeyTaoToolbarButtonSpec(id: "tb_cut", label: "", action: .edit("cut")),
        KeyTaoToolbarButtonSpec(id: "tb_paste", label: "", action: .edit("paste")),
    ]
    let tbKb = KeyTaoIOSKeyboardView(engine: engine, config: tbCfg, theme: theme, state: .empty)
    tbKb.frame = CGRect(x: 0, y: 0, width: 390, height: 288)
    tbKb.layoutSubviews()
    let tbElems = (tbKb.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
    let expectedLabels = ["撤销", "重做", "全选", "复制", "剪切", "粘贴"]
    var widths: [CGFloat] = []
    for label in expectedLabels {
        guard let btn = tbElems.first(where: { $0.accessibilityLabel == label && $0.accessibilityFrameInContainerSpace.minY < 50 }) else {
            fail("expected toolbar edit button with VoiceOver label '\(label)'")
        }
        widths.append(btn.accessibilityFrameInContainerSpace.width)
    }
    for w in widths {
        expectNear(w, widths[0], "all six edit toolbar icon buttons must share the same icon key width")
    }

    // A new 加词, and names older versions saved as labels.
    tbCfg.toolbarButtons = [
        KeyTaoToolbarButtonSpec(id: "add_word", action: KeyTaoKeyCommand(type: KeyTaoCommandType.openPage, value: "add-word")),
        KeyTaoToolbarButtonSpec(id: "line_start", label: "行首", action: .edit("lineStart")),
        KeyTaoToolbarButtonSpec(id: "phrases", label: "短语", action: .panel("phrases")),
        KeyTaoToolbarButtonSpec(id: "dismiss", label: "收起", action: KeyTaoKeyCommand(type: KeyTaoCommandType.dismissKeyboard)),
    ]
    let namedKb = KeyTaoIOSKeyboardView(engine: engine, config: tbCfg, theme: theme, state: .empty)
    namedKb.frame = CGRect(x: 0, y: 0, width: 390, height: 288)
    namedKb.layoutSubviews()
    let namedElems = (namedKb.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
    for label in ["加词", "行首", "短语", "收起"] {
        guard let btn = namedElems.first(where: { $0.accessibilityLabel == label && $0.accessibilityFrameInContainerSpace.minY < 50 }) else {
            fail("expected toolbar button with VoiceOver label '\(label)'")
        }
        expectNear(btn.accessibilityFrameInContainerSpace.width, 46, "'\(label)' is an icon button")
    }

    // Own label keeps its word (wider than icon button), on a built-in button too.
    var customLabelCfg = config
    customLabelCfg.toolbarButtons = [
        KeyTaoToolbarButtonSpec(id: "tb_undo", label: "", action: .edit("undo")),
        KeyTaoToolbarButtonSpec(id: "tb_custom_paste", label: "自定粘贴", action: .edit("paste")),
        KeyTaoToolbarButtonSpec(id: "clipboard", label: "我的剪贴板"),
    ]
    let customKb = KeyTaoIOSKeyboardView(engine: engine, config: customLabelCfg, theme: theme, state: .empty)
    customKb.frame = CGRect(x: 0, y: 0, width: 390, height: 288)
    customKb.layoutSubviews()
    let customElems = (customKb.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
    guard let undoBtn = customElems.first(where: { $0.accessibilityLabel == "撤销" }),
          let ownLabelBtn = customElems.first(where: { $0.accessibilityLabel == "自定粘贴" }),
          let ownBuiltInBtn = customElems.first(where: { $0.accessibilityLabel == "我的剪贴板" }) else {
        fail("expected undo, custom paste, and renamed clipboard toolbar buttons")
    }
    expect(ownLabelBtn.accessibilityFrameInContainerSpace.width > undoBtn.accessibilityFrameInContainerSpace.width + 5,
           "button with own label must keep its word width instead of collapsing to icon width")
    expect(ownBuiltInBtn.accessibilityFrameInContainerSpace.width > undoBtn.accessibilityFrameInContainerSpace.width + 5,
           "built-in button with own label shows the words")

    var defaultBarCfg = config
    defaultBarCfg.toolbarButtons = []
    let defaultKb = KeyTaoIOSKeyboardView(engine: engine, config: defaultBarCfg, theme: theme, state: .empty)
    defaultKb.frame = CGRect(x: 0, y: 0, width: 390, height: 288)
    defaultKb.layoutSubviews()
    let defaultNames = (defaultKb.accessibilityElements ?? []).compactMap { ($0 as? UIAccessibilityElement)?.accessibilityLabel }
    expect(defaultNames.contains("剪贴板") && !defaultNames.contains("加词"), "the default toolbar has no 加词, got \(defaultNames.prefix(12))")
}

// =========================================================================
// 7. Review round 1 (1): Taps between keys, blanks, outer margins, startOffset,
//    and browse-grid margins/divider all commit; sliding away cancels.
// =========================================================================
do {
    var gapRows = KeyTaoIOSImeConfig.fallback.rows
    gapRows[1][4].gapRight = 1.0
    var cfg = config
    cfg.rows = gapRows
    cfg.horizontalGapDp = 6
    cfg.verticalGapDp = 20
    cfg.outerInsetDp = 10
    cfg.keyboardHeightDp = 280
    cfg.candidateBarHeightDp = 50
    let spy = SpyDelegate()
    let kb = KeyTaoIOSKeyboardView(engine: engine, config: cfg, theme: theme, state: .empty)
    kb.delegate = spy
    kb.frame = CGRect(x: 0, y: 0, width: 390, height: 330)
    kb.layoutSubviews()
    let keys = (kb.accessibilityElements ?? [])
        .compactMap { $0 as? UIAccessibilityElement }
        .filter { $0.accessibilityTraits.contains(.keyboardKey) }
    func rect(_ label: String) -> CGRect {
        keys.first { $0.accessibilityLabel == label }!.accessibilityFrameInContainerSpace
    }
    let q = rect("q")
    let w = rect("w")
    let p = rect("p")
    let a = rect("a")
    let g = rect("g")
    let h = rect("h")

    var ts: TimeInterval = 10.0
    func tapAt(_ pt: CGPoint) -> String? {
        spy.triggeredCommands.removeAll()
        ts += 1.0
        kb.tapForTesting(at: pt, timestamp: ts)
        return spy.triggeredCommands.last?.value
    }

    // Column gap between q and w
    expect(tapAt(CGPoint(x: q.maxX + 1.5, y: q.midY)) == "q", "tap in left half of column gap commits q")
    expect(tapAt(CGPoint(x: w.minX - 1.5, y: q.midY)) == "w", "tap in right half of column gap commits w")
    // Row gap between q and a
    expect(tapAt(CGPoint(x: q.midX, y: q.maxY + 3)) == "q", "tap in top half of row gap commits q")
    expect(tapAt(CGPoint(x: a.midX, y: a.minY - 3)) == "a", "tap in bottom half of row gap commits a")
    // Outer margins (left of q, right of p)
    expect(tapAt(CGPoint(x: 2, y: q.midY)) == "q", "tap in left outer margin commits q")
    expect(tapAt(CGPoint(x: 388, y: p.midY)) == "p", "tap in right outer margin commits p")
    // startOffset above row 0 when G=20 (q.minY > 50)
    expect(q.minY > 55, "G=20 has positive startOffset above row 0")
    expect(tapAt(CGPoint(x: q.midX, y: 52)) == "q", "tap in startOffset above row 0 commits q")
    // gapRight blank between g and h (wider than slop)
    let blankLeft = CGPoint(x: g.maxX + (h.minX - g.maxX) * 0.25, y: g.midY)
    let blankRight = CGPoint(x: g.maxX + (h.minX - g.maxX) * 0.75, y: g.midY)
    expect(tapAt(blankLeft) == "g", "tap in left half of gapRight blank commits g")
    expect(tapAt(blankRight) == "h", "tap in right half of gapRight blank commits h")

    // Sliding off the keyboard cancels
    spy.triggeredCommands.removeAll()
    ts += 1.0
    let slideTok = NSObject()
    let slideID = ObjectIdentifier(slideTok)
    kb.touchDownForTesting(id: slideID, at: CGPoint(x: q.midX, y: q.midY), timestamp: ts)
    kb.touchMoveForTesting(id: slideID, at: CGPoint(x: -40, y: q.midY))
    kb.touchUpForTesting(id: slideID, at: CGPoint(x: -40, y: q.midY), timestamp: ts + 0.05)
    expect(spy.triggeredCommands.isEmpty, "sliding left off keyboard must cancel tap")

    // Browse page grid: outer margin and divider margin taps commit nearest browse cell
    func kbMode(_ value: String) -> KeyTaoKeyCommand {
        KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: value, fallbackValue: nil)
    }
    let emojiHeader = [
        KeyTaoKeySpec(label: "表情", action: kbMode("symbols_emoji_face")),
        KeyTaoKeySpec(label: "手势", action: kbMode("symbols_emoji_hand")),
        KeyTaoKeySpec(label: "动物", action: kbMode("symbols_emoji_animal")),
        KeyTaoKeySpec(label: "食物", action: kbMode("symbols_emoji_food")),
    ]
    let manyEmojis = (0..<48).map { i in
        let e = ["😀", "😂", "😎", "❤️", "🔥", "⭐", "🎉", "🐱"][i % 8]
        return KeyTaoKeySpec(label: e, value: e, action: .directInput(e))
    }
    var browseCfg = config
    browseCfg.keyboardHeightDp = 238
    browseCfg.candidateBarHeightDp = 50
    browseCfg.verticalGapDp = 6
    browseCfg.outerInsetDp = 12
    browseCfg.customRows["symbols_emoji_face"] = [emojiHeader, manyEmojis, [KeyTaoKeySpec(label: "返回", action: kbMode("back"))]]
    browseCfg.customRows["symbols_emoji_hand"] = [emojiHeader, [KeyTaoKeySpec(label: "👍", value: "👍", action: .directInput("👍"))], [KeyTaoKeySpec(label: "返回", action: kbMode("back"))]]
    browseCfg.customRows["symbols_emoji_animal"] = [emojiHeader, [KeyTaoKeySpec(label: "🐱", value: "🐱", action: .directInput("🐱"))], [KeyTaoKeySpec(label: "返回", action: kbMode("back"))]]
    browseCfg.customRows["symbols_emoji_food"] = [emojiHeader, [KeyTaoKeySpec(label: "🍎", value: "🍎", action: .directInput("🍎"))], [KeyTaoKeySpec(label: "返回", action: kbMode("back"))]]
    let browseSpy = SpyDelegate()
    let browseKb = KeyTaoIOSKeyboardView(engine: engine, config: browseCfg, theme: theme, state: .empty)
    browseKb.delegate = browseSpy
    browseKb.setRecentCharactersForTesting(emojis: ["😀", "😎"], symbols: [])
    browseKb.frame = CGRect(x: 0, y: 0, width: 390, height: 288)
    browseKb.setLayer("symbols_emoji_face")
    browseKb.layoutSubviews()
    let browseElems = (browseKb.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
    let bodyCells = browseElems.filter { $0.accessibilityFrameInContainerSpace.minY >= 50 && $0.accessibilityFrameInContainerSpace.maxY <= 232 }
    expect(!bodyCells.isEmpty, "browse page must expose body cells")
    let firstCell = bodyCells[0]
    browseSpy.triggeredCommands.removeAll()
    browseKb.tapForTesting(at: CGPoint(x: 2, y: firstCell.accessibilityFrameInContainerSpace.midY), timestamp: 20.0)
    expect(!browseSpy.triggeredCommands.isEmpty, "tap in browse-grid outer left margin must commit nearest cell")
    // Divider sits between recent row (y=70..112) and main grid (y=121..); tap right on divider y=116
    browseSpy.triggeredCommands.removeAll()
    browseKb.tapForTesting(at: CGPoint(x: 50, y: firstCell.accessibilityFrameInContainerSpace.maxY + 4), timestamp: 21.0)
    expect(!browseSpy.triggeredCommands.isEmpty, "tap on browse-grid divider margin must commit nearest cell")

    // Review round 1 (2): Browse page header taps above/below middle tab go to that tab, never Back/Search
    let tabElems = browseElems
        .filter { $0.accessibilityFrameInContainerSpace.minY < 50 && $0.accessibilityLabel != "返回" && $0.accessibilityLabel != "搜索" }
        .sorted { $0.accessibilityFrameInContainerSpace.minX < $1.accessibilityFrameInContainerSpace.minX }
    expect(tabElems.count >= 3, "emoji browse page has at least 3 visible tabs")
    let middleTab = tabElems[tabElems.count / 2]
    let midX = middleTab.accessibilityFrameInContainerSpace.midX
    let belowMidTab = CGPoint(x: midX, y: middleTab.accessibilityFrameInContainerSpace.maxY + 3)
    let aboveMidTab = CGPoint(x: midX, y: max(1, middleTab.accessibilityFrameInContainerSpace.minY - 3))
    expect(browseKb.hitKeyLabel(at: belowMidTab) == middleTab.accessibilityLabel,
           "tap below middle tab must hit that tab, got \(browseKb.hitKeyLabel(at: belowMidTab) ?? "nil")")
    expect(browseKb.hitKeyLabel(at: aboveMidTab) == middleTab.accessibilityLabel,
           "tap above middle tab must hit that tab, got \(browseKb.hitKeyLabel(at: aboveMidTab) ?? "nil")")
    // Actually tapping below the middle tab switches to it instead of closing page or opening search
    browseKb.tapForTesting(at: belowMidTab, timestamp: 22.0)
    expect(!browseKb.isEmojiSearching, "tapping below middle tab must not open Search")
    expect(browseKb.hitKeyLabel(at: CGPoint(x: 20, y: 25)) == "返回", "tapping below middle tab must not close browse page")
}

// =========================================================================
// 8. Review round 1 (3): Unified Search has zero dead bands at any G (0..20)
//    and barHeight (36, 50).
// =========================================================================
do {
    func kbMode(_ value: String) -> KeyTaoKeyCommand {
        KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: value, fallbackValue: nil)
    }
    for barH in [36, 50] as [CGFloat] {
        for gap in [0, 6, 12, 20] as [CGFloat] {
            var sCfg = config
            sCfg.candidateBarHeightDp = barH
            sCfg.verticalGapDp = gap
            sCfg.outerInsetDp = 8
            sCfg.keyboardHeightDp = 238
            sCfg.customRows["symbols_emoji_face"] = [
                [KeyTaoKeySpec(label: "表情", action: kbMode("symbols_emoji_face")),
                 KeyTaoKeySpec(label: "手势", action: kbMode("symbols_emoji_hand"))],
                [KeyTaoKeySpec(label: "😀", value: "😀", action: .directInput("😀"))],
                [KeyTaoKeySpec(label: "返回", action: kbMode("back"))],
            ]
            let spy = SpyDelegate()
            let kb = KeyTaoIOSKeyboardView(engine: engine, config: sCfg, theme: theme, state: .empty)
            kb.delegate = spy
            kb.setRecentCharactersForTesting(emojis: ["😀", "😂", "❤️", "🔥", "⭐", "🐱", "🐶", "🎉"], symbols: ["→", "★"])
            kb.frame = CGRect(x: 0, y: 0, width: 390, height: 238 + barH + 44 + gap)
            kb.setLayer("symbols_emoji_face")
            kb.beginSearch()
            kb.layoutSubviews()

            let iy = min(max(theme.mobile.keyboard.keyInsetY ?? 0, 0), 4)
            let rowLayout = KeyTaoIOSKeyboardSizing.rowLayout(
                availableHeight: 238,
                rowCount: sCfg.rows.count,
                verticalGap: gap,
                barHeight: barH,
                includeStartOffset: false,
                keyInsetY: iy
            )
            let row1 = KeyTaoIOSKeyboardSizing.barGeometry(barHeight: barH, verticalGap: rowLayout.verticalGap, keyInsetY: iy)
            let row1H = max(30, row1.itemHeight)
            let row1Top = max(0, min(row1.itemTop, (barH - row1H) / 2))
            let row1Bottom = row1Top + row1H
            let row2Top = max(barH, row1Bottom + gap)
            let row2Bottom = row2Top + 44
            let row1Mid = (row1Bottom + row2Top) / 2
            let row2Mid = (row2Bottom + row2Bottom + gap) / 2

            // Exhaustive vertical sweep across Row 2 + Letters: zero dead bands
            for y in stride(from: row1Mid + 0.5, to: kb.bounds.height - 0.5, by: 1.5) {
                for x in [2.0, 100.0, 388.0] as [CGFloat] {
                    expect(kb.hitKeyLabel(at: CGPoint(x: x, y: y)) != nil,
                           "search point (\(x), \(y)) must not be a dead zone (bar=\(barH) G=\(gap))")
                }
            }
            // Row 2 band: side margins + above/below half gaps hit a search result
            for pt in [
                CGPoint(x: 2, y: row2Top + 22),
                CGPoint(x: 388, y: row2Top + 22),
                CGPoint(x: 100, y: row1Mid + 0.5),
                CGPoint(x: 100, y: row2Mid - 0.5),
            ] {
                let hit = kb.hitKeyLabel(at: pt)
                expect(hit != nil && ["😀", "😂", "❤️", "🔥", "⭐", "🐱", "🐶", "🎉", "→", "★"].contains(hit!),
                       "search row 2 point \(pt) must hit a search result, got \(hit ?? "nil") (bar=\(barH) G=\(gap))")
            }
            // Letters band: half gap directly above letter row 0 hits a letter key
            let aboveLetters = CGPoint(x: 50, y: row2Mid + 0.5)
            expect(kb.hitKeyLabel(at: aboveLetters) != nil,
                   "search half-gap above letters \(aboveLetters) must hit letter key (bar=\(barH) G=\(gap))")
            // Row 1 band: tapping above Back button (y=1) or in upper half-gap below Back closes search
            let backGapPt = CGPoint(x: 15, y: max(1, row1Mid - 0.5))
            kb.tapForTesting(at: backGapPt, timestamp: 30.0 + Double(gap))
            expect(!kb.isEmojiSearching,
                   "tapping upper half-gap below Back (\(backGapPt)) must activate Back (bar=\(barH) G=\(gap))")
        }
    }
}

// =========================================================================
// 9. Review round 1 (4): Keyword store is lazy (0 work on normal typing),
//    typing before load finishes populates results on completion, and
//    releaseCaches / hiding frees everything; open page reloads on use.
// =========================================================================
do {
    KeyTaoIOSKeywordStore.shared.release()
    var loaderCalls = 0
    let gate = DispatchSemaphore(value: 0)
    KeyTaoIOSKeywordStore.shared.loaderOverrideForTesting = {
        loaderCalls += 1
        gate.wait()
        return KeyTaoIOSKeywordStore.Snapshot(
            baseEmojiIndex: KeyTaoCharacterSearchIndex(orderedEntries: [("🐱", ["猫", "cat"]), ("⭐", ["星星", "star"])]),
            baseSymbolIndex: KeyTaoCharacterSearchIndex(orderedEntries: [("→", ["箭头", "arrow"])])
        )
    }
    defer {
        KeyTaoIOSKeywordStore.shared.loaderOverrideForTesting = nil
        KeyTaoIOSKeywordStore.shared.release()
    }

    func kbMode(_ value: String) -> KeyTaoKeyCommand {
        KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: value, fallbackValue: nil)
    }
    var memCfg = config
    memCfg.customRows["symbols_emoji_face"] = [
        [KeyTaoKeySpec(label: "表情", action: kbMode("symbols_emoji_face")),
         KeyTaoKeySpec(label: "手势", action: kbMode("symbols_emoji_hand"))],
        [KeyTaoKeySpec(label: "😀", value: "😀", action: .directInput("😀"))],
        [KeyTaoKeySpec(label: "返回", action: kbMode("back"))],
    ]
    let spy = SpyDelegate()
    let kb = KeyTaoIOSKeyboardView(engine: engine, config: memCfg, theme: theme, state: .empty)
    kb.delegate = spy
    kb.frame = CGRect(x: 0, y: 0, width: 390, height: 288)
    kb.layoutSubviews()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    expect(!KeyTaoIOSKeywordStore.shared.isLoaded && !KeyTaoIOSKeywordStore.shared.isLoading && loaderCalls == 0,
           "normal typing on letters must not load keyword store")

    // Open search and type before background load finishes
    kb.setLayer("symbols_emoji_face")
    kb.beginSearch()
    kb.setSearchQueryForTesting("猫")
    kb.layoutSubviews()
    expect(KeyTaoIOSKeywordStore.shared.isLoading, "opening emoji/search triggers background keyword load")

    // Unblock background load and pump main runloop -> results appear automatically
    gate.signal()
    let deadline = Date(timeIntervalSinceNow: 2.0)
    while !KeyTaoIOSKeywordStore.shared.isLoaded && Date() < deadline {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
    }
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    expect(KeyTaoIOSKeywordStore.shared.isLoaded, "keyword store finished loading in background")
    let elemsAfterLoad = (kb.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
    expect(elemsAfterLoad.contains(where: { $0.accessibilityLabel == "猫" }),
           "typing before keywords loaded must populate search result as soon as load finishes")

    // Memory warning (releaseCaches) frees everything
    kb.releaseCaches()
    expect(!KeyTaoIOSKeywordStore.shared.isLoaded, "releaseCaches must free keyword store")

    // Open search page reloads on next search update
    gate.signal()
    kb.setSearchQueryForTesting("star")
    let deadline2 = Date(timeIntervalSinceNow: 2.0)
    while !KeyTaoIOSKeywordStore.shared.isLoaded && Date() < deadline2 {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
    }
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    expect(KeyTaoIOSKeywordStore.shared.isLoaded, "open search page must reload keywords after memory warning")
    let elemsReloaded = (kb.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
    expect(elemsReloaded.contains(where: { $0.accessibilityLabel == "星星" }),
           "reloaded search must find matching result")

    // Hiding keyboard (releaseKeywordCaches) frees everything
    kb.releaseKeywordCaches()
    expect(!KeyTaoIOSKeywordStore.shared.isLoaded, "releaseKeywordCaches must free keyword store")
}

// =========================================================================
// 10. Review round 1 (5, 6, 7, 8):
//     (5) Layout mode key during Search toggles search language like Row 1
//     (6) Host text gate during Search: tapped result reaches fake proxy once;
//         deleteBefore inline correction, 顶功, edit actions, line break,
//         marked text, cursor slide never touch fake proxy
//     (7) Return in Search without composition does nothing (no \n in query)
//     (8) Controller sets learningEnabled=false on bypassesRime/sensitive fields
// =========================================================================
do {
    final class RecordingTextDocumentProxy: NSObject, UITextDocumentProxy {
        var documentContextBeforeInput: String? = "原文吃反"
        var documentContextAfterInput: String? = "后文"
        var selectedText: String? = nil
        var documentInputMode: UITextInputMode? = nil
        var documentIdentifier: UUID = UUID()
        var hasText: Bool { !(documentContextBeforeInput ?? "").isEmpty }
        var keyboardType: UIKeyboardType = .default
        var returnKeyType: UIReturnKeyType = .default
        var autocapitalizationType: UITextAutocapitalizationType = .sentences
        var isSecureTextEntry: Bool = false

        var insertedTexts: [String] = []
        var deleteBackwardCount = 0
        var markedCalls: [(String?, NSRange)] = []
        var unmarkCount = 0
        var adjustOffsets: [Int] = []

        var mutationCount: Int {
            insertedTexts.count + deleteBackwardCount + markedCalls.count + unmarkCount + adjustOffsets.count
        }

        func resetLog() {
            insertedTexts.removeAll()
            deleteBackwardCount = 0
            markedCalls.removeAll()
            unmarkCount = 0
            adjustOffsets.removeAll()
        }

        func insertText(_ text: String) {
            insertedTexts.append(text)
            documentContextBeforeInput = (documentContextBeforeInput ?? "") + text
        }

        func deleteBackward() {
            deleteBackwardCount += 1
            if var before = documentContextBeforeInput, !before.isEmpty {
                before.removeLast()
                documentContextBeforeInput = before
            }
        }

        func setMarkedText(_ markedText: String, selectedRange: NSRange) {
            markedCalls.append((markedText, selectedRange))
        }

        func unmarkText() {
            unmarkCount += 1
        }

        func adjustTextPosition(byCharacterOffset offset: Int) {
            adjustOffsets.append(offset)
        }
    }

    final class TestController: KeyTaoKeyboardViewController {
        let fakeProxy: RecordingTextDocumentProxy
        init(proxy: RecordingTextDocumentProxy) {
            self.fakeProxy = proxy
            super.init(nibName: nil, bundle: nil)
        }
        required init?(coder: NSCoder) { fatalError() }
        override var textDocumentProxy: UITextDocumentProxy { fakeProxy }
    }

    func kbMode(_ value: String) -> KeyTaoKeyCommand {
        KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: value, fallbackValue: nil)
    }

    // (5) Layout mode key during Search toggles search language identically to Row 1
    var modeRows = KeyTaoIOSImeConfig.fallback.rows
    modeRows[3][0] = KeyTaoKeySpec(
        label: "中/英",
        weight: 1.0,
        action: KeyTaoKeyCommand(type: KeyTaoCommandType.mode, value: "toggle", fallbackValue: nil)
    )
    var searchCfg = config
    searchCfg.rows = modeRows
    searchCfg.asciiRows = modeRows
    searchCfg.customRows["symbols_emoji_face"] = [
        [KeyTaoKeySpec(label: "表情", action: kbMode("symbols_emoji_face")),
         KeyTaoKeySpec(label: "手势", action: kbMode("symbols_emoji_hand"))],
        [KeyTaoKeySpec(label: "😀", value: "😀", action: .directInput("😀"))],
        [KeyTaoKeySpec(label: "返回", action: kbMode("back"))],
    ]

    let spy = SpyDelegate()
    var zhState = KeyTaoImeState.empty
    zhState.asciiMode = false
    let modeKb = KeyTaoIOSKeyboardView(engine: engine, config: searchCfg, theme: theme, state: zhState)
    modeKb.delegate = spy
    modeKb.frame = CGRect(x: 0, y: 0, width: 390, height: 338)
    modeKb.setLayer("symbols_emoji_face")
    modeKb.beginSearch()
    modeKb.layoutSubviews()
    expect(!modeKb.isSearchEnglish, "search starts in Chinese")
    let modeElem = (modeKb.accessibilityElements ?? [])
        .compactMap { $0 as? UIAccessibilityElement }
        .first { $0.accessibilityTraits.contains(.keyboardKey) && $0.accessibilityLabel == "中文" }!
    spy.triggeredCommands.removeAll()
    spy.searchLanguageChanges.removeAll()
    modeKb.tapForTesting(at: CGPoint(x: modeElem.accessibilityFrameInContainerSpace.midX,
                                     y: modeElem.accessibilityFrameInContainerSpace.midY), timestamp: 50.0)
    expect(modeKb.isSearchEnglish, "tapping layout mode key during search must switch searchSession to English")
    expect(spy.searchLanguageChanges.count == 1 && spy.searchLanguageChanges[0].english == true,
           "layout mode key during search must emit searchLanguageDidChange like Row 1 button")
    expect(!spy.triggeredCommands.contains(where: { $0.type == KeyTaoCommandType.mode }),
           "layout mode key during search must not forward raw mode command to controller handleMode")

    // (6 & 7) Real controller + FakeTextDocumentProxy during Unified Search
    let fakeProxy = RecordingTextDocumentProxy()
    let controller = TestController(proxy: fakeProxy)
    let kb = KeyTaoIOSKeyboardView(engine: engine, config: searchCfg, theme: theme, state: zhState)
    kb.frame = CGRect(x: 0, y: 0, width: 390, height: 338)
    controller.installKeyboardViewForTesting(kb)
    kb.setLayer("symbols_emoji_face")
    kb.beginSearch()
    kb.setSearchQueryForTesting("吃反")
    kb.layoutSubviews()
    fakeProxy.resetLog()

    // (6a) Inline correction with deleteBefore > 0 + replaceOriginal updates query, leaves proxy untouched
    var correctionState = KeyTaoImeState.empty
    correctionState.committed = "吃饭"
    correctionState.deleteBefore = 2
    correctionState.replaceOriginal = "吃反"
    controller.applyStateForTesting(correctionState)
    expect(fakeProxy.mutationCount == 0,
           "inline correction with deleteBefore during search must not touch host proxy (mutations=\(fakeProxy.mutationCount))")
    expect(kb.searchQueryText == "吃饭",
           "inline correction with deleteBefore during search must update query to 吃饭, got '\(kb.searchQueryText)'")

    // (6b) 顶功 state (committed + new preedit) appends to query, leaves proxy untouched (no marked text)
    var dinggongState = KeyTaoImeState.empty
    dinggongState.committed = "猫"
    dinggongState.preedit = "mi"
    dinggongState.cursor = 2
    controller.applyStateForTesting(dinggongState)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    expect(fakeProxy.mutationCount == 0,
           "顶功 commit + preedit during search must not touch host proxy (mutations=\(fakeProxy.mutationCount))")
    expect(kb.searchQueryText == "吃饭猫",
           "顶功 commit during search must append to query, got '\(kb.searchQueryText)'")

    // Clear composition before testing Return without composition & edit actions
    controller.setCurrentStateForTesting(.empty)
    fakeProxy.resetLog()

    // (7) Return in Search without composition does nothing (no newline in query, proxy untouched)
    let beforeEnterQuery = kb.searchQueryText
    controller.handleCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.enter, value: nil, fallbackValue: nil))
    expect(kb.searchQueryText == beforeEnterQuery,
           "Return in search without composition must not append newline to query (got '\(kb.searchQueryText)')")
    expect(fakeProxy.mutationCount == 0,
           "Return in search without composition must not touch host proxy")

    // (6c) Edit actions & cursor slide during Search never touch host proxy
    for verb in ["cursorLeft", "cursorRight", "cursorUp", "cursorDown", "lineStart", "lineEnd",
                 "forwardDelete", "deleteWord", "undo", "redo", "cut", "copy", "tab", "insertPair"] {
        controller.handleCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.edit, value: verb, fallbackValue: "()"))
    }
    controller.handleCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.backspaceGesture, value: "deleteAll", fallbackValue: nil))
    expect(fakeProxy.mutationCount == 0,
           "edit actions and cursor slide during search must leave host proxy untouched (mutations=\(fakeProxy.mutationCount))")

    // (6d) Tapped search RESULT reaches the fake proxy EXACTLY ONCE and keeps search open!
    controller.keyboardView(kb, commitEmojiSearchResult: "🐱")
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
    expect(fakeProxy.insertedTexts == ["🐱"],
           "tapped search result must arrive in host proxy exactly once, got \(fakeProxy.insertedTexts)")
    expect(fakeProxy.deleteBackwardCount == 0 && fakeProxy.markedCalls.isEmpty && fakeProxy.unmarkCount == 0 && fakeProxy.adjustOffsets.isEmpty,
           "tapped search result must only insert the result into host proxy")
    expect(kb.isEmojiSearching, "tapping a search result must keep search open")

    // (8) Controller sets learningEnabled=false on bypassesRime fields (e.g. numberPad, non-sensitive)
    kb.endSearch()
    kb.setRecentCharactersForTesting(emojis: [], symbols: [])
    fakeProxy.isSecureTextEntry = false
    fakeProxy.keyboardType = .numberPad
    controller.applyHostTraitsForTesting()
    expect(!kb.learningEnabled, "controller must disable learningEnabled on bypassesRime field (.numberPad)")
    // Typing an emoji / symbol when learningEnabled is false must not store recents
    kb.setLayer("symbols_emoji_face")
    kb.beginSearch()
    let beforeRecents = kb.currentRecentEmojis
    kb.setSearchQueryForTesting("")
    // Simulate tapping search result through view command dispatch (rememberEmoji)
    kb.setRecentCharactersForTesting(emojis: [], symbols: [])
    kb.tapForTesting(at: CGPoint(x: 50, y: 120), timestamp: 60.0)
    expect(kb.currentRecentEmojis == beforeRecents && kb.currentRecentEmojis.isEmpty,
           "no recent emoji stored when learningEnabled is false")
    // Returning to normal field re-enables learningEnabled
    fakeProxy.keyboardType = .default
    controller.applyHostTraitsForTesting()
    expect(kb.learningEnabled, "controller must re-enable learningEnabled on normal text field")
}

// =========================================================================
// 11. Review round 1 (9): AI panel disabled buttons use alpha=1 and >= 4.5:1
//     text contrast in both light and dark themes.
// =========================================================================
do {
    let darkThemePath = lightThemePath.replacingOccurrences(of: "default-ios-light.json", with: "default-ios-dark.json")
    let darkTheme = try JSONDecoder().decode(KeyTaoImeTheme.self, from: Data(contentsOf: URL(fileURLWithPath: darkThemePath)))
    func findButtons(in view: UIView) -> [UIButton] {
        var result: [UIButton] = []
        if let b = view as? UIButton { result.append(b) }
        for sub in view.subviews { result.append(contentsOf: findButtons(in: sub)) }
        return result
    }
    func rgbaOf(_ color: UIColor) -> KeyTaoRgba {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        return KeyTaoRgba(
            red: Int(max(0, min(255, (r * 255).rounded()))),
            green: Int(max(0, min(255, (g * 255).rounded()))),
            blue: Int(max(0, min(255, (b * 255).rounded()))),
            alpha: Int(max(0, min(255, (a * 255).rounded())))
        )
    }
    MainActor.assumeIsolated {
        for (name, t) in [("light", theme), ("dark", darkTheme)] {
            let panel = KeyTaoIOSAiPanel(
                theme: t,
                capture: { nil },
                write: { _, _, _ in false },
                hasFullAccess: { true },
                modeChanged: {},
                openSubscription: { _ in },
                close: {}
            )
            panel.frame = CGRect(x: 0, y: 0, width: 390, height: 288)
            panel.setPreviewStateForTesting(sourceText: "今天天气不错", resultText: nil, statusText: "请求失败")
            panel.layoutIfNeeded()
            let disabledButtons = findButtons(in: panel).filter { !$0.isEnabled }
            expect(disabledButtons.count >= 3, "AI error panel (\(name)) must have disabled action buttons")
            let panelBg = rgbaOf(panel.backgroundColor ?? .black)
            for btn in disabledButtons {
                expect(btn.alpha == 1.0, "AI disabled button '\(btn.configuration?.title ?? "")' (\(name)) must keep alpha=1.0, got \(btn.alpha)")
                let bgColor = btn.configuration?.background.backgroundColor ?? btn.configuration?.baseBackgroundColor ?? .clear
                let effectiveBg = KeyTaoColorMath.compositeOver(rgbaOf(bgColor), background: panelBg)
                var attrs = AttributeContainer()
                if let transformer = btn.configuration?.titleTextAttributesTransformer {
                    attrs = transformer.transform(attrs)
                }
                let fgColor = attrs.foregroundColor ?? btn.configuration?.baseForegroundColor ?? .clear
                let effectiveFg = KeyTaoColorMath.compositeOver(rgbaOf(fgColor), background: effectiveBg)
                let ratio = KeyTaoColorMath.contrastRatio(effectiveFg, effectiveBg)
                expect(ratio >= 4.5,
                       "AI disabled button '\(btn.configuration?.title ?? "")' (\(name)) contrast must be >= 4.5:1, got \(String(format: "%.2f", ratio)):1")
            }
        }
    }
}

// =========================================================================
// 12. Review round 1 (10): Glass behind searchFieldRect (not Back),
//     press-fx edit glyphs use the key's edit icon, unused helper removed.
// =========================================================================
do {
    func kbMode(_ value: String) -> KeyTaoKeyCommand {
        KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: value, fallbackValue: nil)
    }
    var cfg = config
    cfg.customRows["symbols_emoji_face"] = [
        [KeyTaoKeySpec(label: "表情", action: kbMode("symbols_emoji_face")),
         KeyTaoKeySpec(label: "手势", action: kbMode("symbols_emoji_hand"))],
        [KeyTaoKeySpec(label: "😀", value: "😀", action: .directInput("😀"))],
        [KeyTaoKeySpec(label: "返回", action: kbMode("back"))],
    ]
    let spy = SpyDelegate()
    let kb = KeyTaoIOSKeyboardView(engine: engine, config: cfg, theme: theme, state: .empty)
    kb.delegate = spy
    kb.frame = CGRect(x: 0, y: 0, width: 390, height: 338)
    kb.setLayer("symbols_emoji_face")
    kb.beginSearch()
    kb.layoutSubviews()
    let specs = kb.toolbarGlassSpecs()
    expect(specs.contains(where: { $0.isSearchField && $0.frame.width > 100 }),
           "unified search must place glass behind searchFieldRect")
    expect(!specs.contains(where: { !$0.isSearchField && $0.frame.minX < 20 }),
           "unified search must not place glass behind borderless Back icon")

    // Press effects for edit keys use the same icon glyph as the key
    for (verb, expected) in [("selectAll", "\u{2611}"), ("copy", "\u{2750}"), ("cut", "\u{2702}"), ("paste", "\u{25A3}")] {
        let resolved = KeyTaoIOSKeyboardView.pressFxGlyphValue(for: .edit(verb))
        expect(resolved?.value == expected && resolved?.isEditAction == true,
               "press-fx for edit(\(verb)) must resolve to '\(expected)', got \(String(describing: resolved))")
    }
}

// =========================================================================
// 13. Amendment 10: signs that a key types stay text; otherwise become icons
//     only when the key has a command that types nothing.
// =========================================================================
do {
    let baseFont = UIFont.systemFont(ofSize: 16)

    // 1. Key 'x' with long press cut and hint '✂' -> icon
    let xCutKey = KeyTaoKeySpec(
        label: "x",
        value: "x",
        hint: "✂",
        longPress: .edit("cut")
    )
    let xCutRes = KeyTaoIOSKeyboardView.resolvedKeyTextAndFont("✂", on: xCutKey, baseFont: baseFont)
    expect(xCutRes.font.fontName == "KeyTaoIcons" && xCutRes.text == "\u{2702}",
           "key x with long press cut and hint ✂ must draw as icon")

    // 2. Hint '✂' and a swipe that types '✂' (or '✂️') -> text
    let swipeCutTextKey = KeyTaoKeySpec(
        label: "x",
        value: "x",
        hint: "✂",
        swipeUp: .directInput("✂️"),
        longPress: .edit("cut")
    )
    let swipeCutRes = KeyTaoIOSKeyboardView.resolvedKeyTextAndFont("✂", on: swipeCutTextKey, baseFont: baseFont)
    expect(swipeCutRes.font.fontName != "KeyTaoIcons" && swipeCutRes.text == "✂",
           "hint ✂ with a swipe that types ✂️ must stay text")

    // 3. Hint '×' or '→' typed by a swipe on a key with an edit long press -> text
    for sign in ["×", "→"] {
        let keyWithEditAndSwipe = KeyTaoKeySpec(
            label: "a",
            value: "a",
            hint: sign,
            swipeUp: .directInput(sign),
            longPress: .edit("selectAll")
        )
        let res = KeyTaoIOSKeyboardView.resolvedKeyTextAndFont(sign, on: keyWithEditAndSwipe, baseFont: baseFont)
        expect(res.font.fontName != "KeyTaoIcons" && res.text == sign,
               "hint '\(sign)' typed by a swipe on a key with edit long press must stay text")
    }

    // 4. Hint '🌐' on a key with nextInputMethod -> icon
    let globeHintKey = KeyTaoKeySpec(
        label: "中",
        action: KeyTaoKeyCommand(type: KeyTaoCommandType.mode, value: "toggle", fallbackValue: nil),
        longPress: KeyTaoKeyCommand(type: KeyTaoCommandType.nextInputMethod, value: nil, fallbackValue: nil)
    )
    let globeRes = KeyTaoIOSKeyboardView.resolvedKeyTextAndFont("🌐", on: globeHintKey, baseFont: baseFont)
    expect(globeRes.font.fontName == "KeyTaoIcons" && globeRes.text == KeyTaoTablerIcons.world,
           "hint 🌐 on a key with nextInputMethod must draw as world icon")

    // 5. Plain typing key (no non-typing command) with hint '×' -> text
    let plainHintKey = KeyTaoKeySpec(label: "a", value: "a", hint: "×")
    let plainRes = KeyTaoIOSKeyboardView.resolvedKeyTextAndFont("×", on: plainHintKey, baseFont: baseFont)
    expect(plainRes.font.fontName != "KeyTaoIcons" && plainRes.text == "×",
           "hint × on a key with no non-typing command must stay text")

    // 6. English variant (asciiLongPress) typing '✂' keeps '✂' as text
    let asciiVariantKey = KeyTaoKeySpec(
        label: "x",
        value: "x",
        hint: "✂",
        longPress: .edit("cut"),
        asciiLongPress: .input("✂")
    )
    let asciiRes = KeyTaoIOSKeyboardView.resolvedKeyTextAndFont("✂", on: asciiVariantKey, baseFont: baseFont)
    expect(asciiRes.font.fontName != "KeyTaoIcons",
           "when English variant command types ✂, hint ✂ must stay text")

    // 7. Alternate typing '✂' keeps '✂' as text
    let altVariantKey = KeyTaoKeySpec(
        label: "x",
        value: "x",
        hint: "✂",
        longPress: .edit("cut"),
        alternates: [KeyTaoKeyAlternate(label: "✂", value: "✂")]
    )
    let altRes = KeyTaoIOSKeyboardView.resolvedKeyTextAndFont("✂", on: altVariantKey, baseFont: baseFont)
    expect(altRes.font.fontName != "KeyTaoIcons",
           "when an alternate types ✂, hint ✂ must stay text")
}

// =========================================================================
// 14. Review round 2 (1): Bounded cell hit areas in Unified Search Row 2
//     and Browse Body (one result, two results, last incomplete row of a
//     short category, landscape 844 pt, tap 4 pt above 'p', between two
//     cells, drag from an empty place).
// =========================================================================
do {
    func kbMode(_ value: String) -> KeyTaoKeyCommand {
        KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: value, fallbackValue: nil)
    }
    KeyTaoIOSKeywordStore.shared.overrideForTesting(
        emoji: ["☕": ["咖啡", "cof", "coffee"], "⚰️": ["棺材", "cof", "coffin"]],
        symbol: ["→": ["箭头", "arr", "cof"]]
    )
    defer { KeyTaoIOSKeywordStore.shared.release() }

    let emojiHeader = [
        KeyTaoKeySpec(label: "表情", action: kbMode("symbols_emoji_face")),
        KeyTaoKeySpec(label: "手势", action: kbMode("symbols_emoji_hand")),
        KeyTaoKeySpec(label: "动物", action: kbMode("symbols_emoji_animal")),
        KeyTaoKeySpec(label: "食物", action: kbMode("symbols_emoji_food")),
    ]
    let shortTen = ["😀", "😂", "😎", "❤️", "🔥", "⭐", "🎉", "🐱", "🐶", "🍎"].map {
        KeyTaoKeySpec(label: $0, value: $0, action: .directInput($0))
    }
    let longFifty = (0..<50).map { i in
        let e = ["😀", "😂", "😎", "❤️", "🔥", "⭐", "🎉", "🐱", "🐶", "🍎"][i % 10]
        return KeyTaoKeySpec(label: e, value: e, action: .directInput(e))
    }

    func makeCfg(gap: CGFloat = 6, outerInset: CGFloat = 6) -> KeyTaoIOSImeConfig {
        var cfg = config
        cfg.candidateBarHeightDp = 50
        cfg.keyboardHeightDp = 238
        cfg.verticalGapDp = gap
        cfg.outerInsetDp = outerInset
        cfg.customRows["symbols_emoji_face"] = [emojiHeader, shortTen, [KeyTaoKeySpec(label: "返回", action: kbMode("back"))]]
        cfg.customRows["symbols_emoji_hand"] = [emojiHeader, longFifty, [KeyTaoKeySpec(label: "返回", action: kbMode("back"))]]
        cfg.customRows["symbols_emoji_animal"] = [emojiHeader, [KeyTaoKeySpec(label: "🐱", value: "🐱", action: .directInput("🐱"))], [KeyTaoKeySpec(label: "返回", action: kbMode("back"))]]
        cfg.customRows["symbols_emoji_food"] = [emojiHeader, [KeyTaoKeySpec(label: "🍎", value: "🍎", action: .directInput("🍎"))], [KeyTaoKeySpec(label: "返回", action: kbMode("back"))]]
        return cfg
    }

    func keyRect(_ kb: KeyTaoIOSKeyboardView, label: String) -> CGRect {
        let elems = (kb.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
        guard let elem = elems.first(where: { $0.accessibilityLabel == label }) else {
            fail("missing accessibility element '\(label)'")
        }
        return elem.accessibilityFrameInContainerSpace
    }

    // (14a) One result ('咖啡' -> ☕) on portrait 390 pt + tap 300 pt right + tap 4 pt above 'p'
    do {
        let spy = SpyDelegate()
        let kb = KeyTaoIOSKeyboardView(engine: engine, config: makeCfg(gap: 6, outerInset: 6), theme: theme, state: .empty)
        kb.delegate = spy
        kb.frame = CGRect(x: 0, y: 0, width: 390, height: 238 + 50 + 44 + 6)
        kb.setLayer("symbols_emoji_face")
        kb.beginSearch()
        kb.setSearchQueryForTesting("咖啡")
        kb.layoutSubviews()

        let pRect = keyRect(kb, label: "p")
        // Inside ☕ and left outer edge belong to ☕
        expect(kb.hitKeyLabel(at: CGPoint(x: 24, y: 72)) == "☕", "inside sole result hits ☕")
        expect(kb.hitKeyLabel(at: CGPoint(x: 2, y: 72)) == "☕", "left outer edge of sole result hits ☕")

        // 300 pt to the right is empty: no hit, no press state, no commit
        let farRight = CGPoint(x: 350, y: 72)
        expect(kb.hitKeyLabel(at: farRight) == nil,
               "one result: tap 300 pt right must be empty, got \(kb.hitKeyLabel(at: farRight) ?? "nil")")
        spy.committedSearchResults.removeAll()
        spy.triggeredCommands.removeAll()
        let emptyTok = NSObject()
        let emptyID = ObjectIdentifier(emptyTok)
        kb.touchDownForTesting(id: emptyID, at: farRight, timestamp: 100.0)
        expect(!kb.hasActiveKeyTouchForTesting, "empty result row touch down must not activate press state or feedback")
        kb.touchUpForTesting(id: emptyID, at: farRight, timestamp: 100.05)
        expect(spy.committedSearchResults.isEmpty && spy.triggeredCommands.isEmpty,
               "one result: tapping empty right space must not write text")

        // Tap 4 pt above 'p' (G=6, half row gap = 3 pt): must NOT write ☕ (empty)
        let fourAboveP = CGPoint(x: pRect.midX, y: pRect.minY - 4)
        expect(kb.hitKeyLabel(at: fourAboveP) == nil,
               "one result (G=6): tap 4 pt above p must not hit ☕, got \(kb.hitKeyLabel(at: fourAboveP) ?? "nil")")
        spy.committedSearchResults.removeAll()
        spy.triggeredCommands.removeAll()
        kb.tapForTesting(at: fourAboveP, timestamp: 101.0)
        expect(spy.committedSearchResults.isEmpty && spy.triggeredCommands.isEmpty,
               "one result (G=6): tapping 4 pt above p must not commit ☕")

        // Tap within half the row gap above 'p' (2 pt above p <= 3 pt) belongs to 'p'
        let twoAboveP = CGPoint(x: pRect.midX, y: pRect.minY - 2)
        expect(kb.hitKeyLabel(at: twoAboveP) == "p",
               "empty result row within half row gap of p must hit p, got \(kb.hitKeyLabel(at: twoAboveP) ?? "nil")")
    }

    // (14a2) G=12 (half row gap = 6 pt): tap 4 pt above 'p' is within half the row gap -> belongs to 'p'
    do {
        let spy = SpyDelegate()
        let kb = KeyTaoIOSKeyboardView(engine: engine, config: makeCfg(gap: 12, outerInset: 6), theme: theme, state: .empty)
        kb.delegate = spy
        kb.frame = CGRect(x: 0, y: 0, width: 390, height: 238 + 50 + 44 + 12)
        kb.setLayer("symbols_emoji_face")
        kb.beginSearch()
        kb.setSearchQueryForTesting("咖啡")
        kb.layoutSubviews()

        let pRect = keyRect(kb, label: "p")
        let fourAboveP = CGPoint(x: pRect.midX, y: pRect.minY - 4)
        expect(kb.hitKeyLabel(at: fourAboveP) == "p",
               "one result (G=12): tap 4 pt above p (within half row gap 6 pt) must hit p, got \(kb.hitKeyLabel(at: fourAboveP) ?? "nil")")
        let eightAboveP = CGPoint(x: pRect.midX, y: pRect.minY - 8)
        expect(kb.hitKeyLabel(at: eightAboveP) == nil,
               "one result (G=12): tap 8 pt above p (outside half row gap) must be empty, got \(kb.hitKeyLabel(at: eightAboveP) ?? "nil")")
    }

    // (14b) Two results + between two cells (adjacent and across 13pt emoji/symbol divider)
    do {
        KeyTaoIOSKeywordStore.shared.overrideForTesting(
            emoji: ["☕": ["cof"], "⚰️": ["cof"]],
            symbol: [:]
        )
        let spy = SpyDelegate()
        let kb = KeyTaoIOSKeyboardView(engine: engine, config: makeCfg(gap: 6, outerInset: 6), theme: theme, state: .empty)
        kb.delegate = spy
        kb.frame = CGRect(x: 0, y: 0, width: 390, height: 238 + 50 + 44 + 6)
        kb.setLayer("symbols_emoji_face")
        kb.beginSearch()
        kb.setSearchQueryForTesting("cof")
        kb.layoutSubviews()

        let cols = KeyTaoBrowseGridLayout.regularColumns(bodyWidth: 390 - 12)
        let cellW = (390 - 12) / CGFloat(cols)
        let seamX = 6 + cellW
        // Between two adjacent results: zero dead point
        for dx in [-0.5, 0.0, 0.5] as [CGFloat] {
            let hit = kb.hitKeyLabel(at: CGPoint(x: seamX + dx, y: 72))
            expect(hit == "☕" || hit == "⚰️", "between two adjacent results must have no dead point, got \(hit ?? "nil")")
        }
        // Empty right side beyond two results
        let rightOfTwo = CGPoint(x: 6 + cellW * 2 + 24, y: 72)
        expect(kb.hitKeyLabel(at: rightOfTwo) == nil,
               "two results: empty space to the right must be empty, got \(kb.hitKeyLabel(at: rightOfTwo) ?? "nil")")
        spy.committedSearchResults.removeAll()
        kb.tapForTesting(at: rightOfTwo, timestamp: 102.0)
        expect(spy.committedSearchResults.isEmpty, "two results: tapping empty right space must not commit")

        // Across 13pt divider between emoji and symbol results: zero dead point
        KeyTaoIOSKeywordStore.shared.overrideForTesting(
            emoji: ["☕": ["divq"]],
            symbol: ["→": ["divq"]]
        )
        let divKb = KeyTaoIOSKeyboardView(engine: engine, config: makeCfg(gap: 6, outerInset: 6), theme: theme, state: .empty)
        divKb.delegate = spy
        divKb.frame = CGRect(x: 0, y: 0, width: 390, height: 238 + 50 + 44 + 6)
        divKb.setLayer("symbols_emoji_face")
        divKb.beginSearch()
        divKb.setSearchQueryForTesting("divq")
        divKb.layoutSubviews()
        let emojiEndX = 6 + cellW
        for x in stride(from: emojiEndX, through: emojiEndX + 13, by: 0.5) {
            let hit = divKb.hitKeyLabel(at: CGPoint(x: x, y: 72))
            expect(hit == "☕" || hit == "→",
                   "divider between emoji and symbol at x=\(x) must have no dead point, got \(hit ?? "nil")")
        }
        expect(divKb.hitKeyLabel(at: CGPoint(x: 350, y: 72)) == nil,
               "empty space right of emoji+symbol results must be empty")
    }

    // (14c) Landscape 844 pt (sparse search result + tap 4 pt above 'p')
    do {
        KeyTaoIOSKeywordStore.shared.overrideForTesting(
            emoji: ["☕": ["咖啡"]],
            symbol: [:]
        )
        let spy = SpyDelegate()
        let kb = KeyTaoIOSKeyboardView(engine: engine, config: makeCfg(gap: 6, outerInset: 6), theme: theme, state: .empty)
        kb.delegate = spy
        kb.frame = CGRect(x: 0, y: 0, width: 844, height: 238 + 50 + 44 + 6)
        kb.setLayer("symbols_emoji_face")
        kb.beginSearch()
        kb.setSearchQueryForTesting("咖啡")
        kb.layoutSubviews()

        let pRect = keyRect(kb, label: "p")
        expect(kb.hitKeyLabel(at: CGPoint(x: 2, y: 72)) == "☕", "landscape 844: left outer edge hits ☕")
        expect(kb.hitKeyLabel(at: CGPoint(x: 750, y: 72)) == nil,
               "landscape 844: tap 700 pt right of sole result must be empty, got \(kb.hitKeyLabel(at: CGPoint(x: 750, y: 72)) ?? "nil")")
        expect(kb.hitKeyLabel(at: CGPoint(x: 840, y: 72)) == nil,
               "landscape 844: right outer edge of sparse result row must be empty")
        expect(kb.hitKeyLabel(at: CGPoint(x: pRect.midX, y: pRect.minY - 4)) == nil,
               "landscape 844 (G=6): tap 4 pt above p must not hit ☕")
        expect(kb.hitKeyLabel(at: CGPoint(x: pRect.midX, y: pRect.minY - 2)) == "p",
               "landscape 844 (G=6): tap within half row gap above p must hit p")
        spy.committedSearchResults.removeAll()
        kb.tapForTesting(at: CGPoint(x: 750, y: 72), timestamp: 103.0)
        expect(spy.committedSearchResults.isEmpty, "landscape 844: empty result row tap must not commit")
    }

    // (14d) Last incomplete row of a short browse category (portrait 390 pt + landscape 844 pt)
    //       + between two browse cells + drag from an empty place still scrolls
    do {
        let spy = SpyDelegate()
        let kb = KeyTaoIOSKeyboardView(engine: engine, config: makeCfg(gap: 6, outerInset: 12), theme: theme, state: .empty)
        kb.delegate = spy
        kb.setRecentCharactersForTesting(emojis: ["😀", "😎"], symbols: [])
        kb.frame = CGRect(x: 0, y: 0, width: 390, height: 288)
        kb.setLayer("symbols_emoji_face")
        kb.layoutSubviews()

        let elems = (kb.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
        let bodyCells = elems.filter { $0.accessibilityFrameInContainerSpace.minY >= 50 && $0.accessibilityFrameInContainerSpace.maxY <= 232 }
        let recentRowY = bodyCells.map { $0.accessibilityFrameInContainerSpace.minY }.min()!
        let mainRow0Y = bodyCells.map { $0.accessibilityFrameInContainerSpace.minY }.filter { $0 > recentRowY + 5 }.min()!
        let mainRow1Y = bodyCells.map { $0.accessibilityFrameInContainerSpace.minY }.filter { $0 > mainRow0Y + 5 }.min()!
        let row0Cells = bodyCells.filter { abs($0.accessibilityFrameInContainerSpace.minY - mainRow0Y) < 1 }
            .sorted { $0.accessibilityFrameInContainerSpace.minX < $1.accessibilityFrameInContainerSpace.minX }
        let row1Cells = bodyCells.filter { abs($0.accessibilityFrameInContainerSpace.minY - mainRow1Y) < 1 }
            .sorted { $0.accessibilityFrameInContainerSpace.minX < $1.accessibilityFrameInContainerSpace.minX }
        expect(row0Cells.count == 8 && row1Cells.count == 2, "short category has full row 0 (8) and incomplete row 1 (2)")

        // Between two adjacent cells horizontally and vertically: zero dead points
        let c0 = row0Cells[0].accessibilityFrameInContainerSpace
        for dx in [-0.5, 0.0, 0.5] as [CGFloat] {
            expect(kb.hitKeyLabel(at: CGPoint(x: c0.maxX + dx, y: c0.midY)) != nil,
                   "between two horizontal browse cells must not be a dead point")
        }
        for dy in [-0.5, 0.0, 0.5] as [CGFloat] {
            expect(kb.hitKeyLabel(at: CGPoint(x: c0.midX, y: c0.maxY + dy)) != nil,
                   "between two vertical browse cells must not be a dead point")
        }
        // Across the 9pt Recent/Main divider: zero dead points
        let recentCell0 = bodyCells.first { abs($0.accessibilityFrameInContainerSpace.minY - recentRowY) < 1 }!.accessibilityFrameInContainerSpace
        for y in stride(from: recentCell0.maxY, through: mainRow0Y, by: 0.5) {
            expect(kb.hitKeyLabel(at: CGPoint(x: recentCell0.midX, y: y)) != nil,
                   "recent/main divider at y=\(y) must have no dead point")
        }
        // Outer edges next to populated cells belong to those cells
        expect(kb.hitKeyLabel(at: CGPoint(x: 2, y: c0.midY)) != nil, "left outer edge of browse row hits cell 0")
        expect(kb.hitKeyLabel(at: CGPoint(x: 388, y: c0.midY)) != nil, "right outer edge of full browse row hits last cell")

        // Empty space to the right of incomplete row 1 and below row 1 must be empty
        let lastRow1Cell = row1Cells.last!.accessibilityFrameInContainerSpace
        let rightOfIncomplete = CGPoint(x: 350, y: lastRow1Cell.midY)
        let rightEdgeOfIncomplete = CGPoint(x: 388, y: lastRow1Cell.midY)
        let belowShortCategory = CGPoint(x: 350, y: min(228, lastRow1Cell.maxY + 24))
        expect(kb.hitKeyLabel(at: rightOfIncomplete) == nil,
               "incomplete browse row: empty right space must be empty, got \(kb.hitKeyLabel(at: rightOfIncomplete) ?? "nil")")
        expect(kb.hitKeyLabel(at: rightEdgeOfIncomplete) == nil,
               "incomplete browse row: right outer edge with no cell must be empty, got \(kb.hitKeyLabel(at: rightEdgeOfIncomplete) ?? "nil")")
        expect(kb.hitKeyLabel(at: belowShortCategory) == nil,
               "short browse category: empty space below last row must be empty, got \(kb.hitKeyLabel(at: belowShortCategory) ?? "nil")")
        spy.triggeredCommands.removeAll()
        kb.tapForTesting(at: rightOfIncomplete, timestamp: 104.0)
        kb.tapForTesting(at: belowShortCategory, timestamp: 105.0)
        expect(spy.triggeredCommands.isEmpty, "tapping empty space in browse body must not commit any cell")

        // Landscape 844 pt short category: 10 items on 14 cols -> single incomplete row
        kb.frame = CGRect(x: 0, y: 0, width: 844, height: 288)
        kb.layoutSubviews()
        expect(kb.hitKeyLabel(at: CGPoint(x: 780, y: mainRow0Y + 20)) == nil,
               "landscape 844 browse incomplete row: empty right space must be empty")
        expect(kb.hitKeyLabel(at: CGPoint(x: 400, y: 210)) == nil,
               "landscape 844 short browse category: empty space below last row must be empty")

        // Drag starting on an empty place in a scrollable browse category still scrolls and commits nothing
        kb.frame = CGRect(x: 0, y: 0, width: 390, height: 288)
        kb.setLayer("symbols_emoji_hand") // 50 items (scrollable) + 2 recents (cols 2..7 of recent row are empty)
        kb.layoutSubviews()
        let elemsBefore = (kb.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
        let bodyBefore = elemsBefore.filter { $0.accessibilityFrameInContainerSpace.minY >= 50 && $0.accessibilityFrameInContainerSpace.maxY <= 232 }
        let firstRecentYBefore = bodyBefore.map { $0.accessibilityFrameInContainerSpace.minY }.min()!
        let emptyScrollStart = CGPoint(x: 350, y: firstRecentYBefore + 20)
        expect(kb.hitKeyLabel(at: emptyScrollStart) == nil,
               "empty right side of incomplete recent row in scrollable category must be empty before drag")
        spy.triggeredCommands.removeAll()
        let dragTok = NSObject()
        let dragID = ObjectIdentifier(dragTok)
        kb.touchDownForTesting(id: dragID, at: emptyScrollStart, timestamp: 110.0)
        kb.touchMoveForTesting(id: dragID, at: CGPoint(x: 350, y: emptyScrollStart.y - 45))
        kb.touchUpForTesting(id: dragID, at: CGPoint(x: 350, y: emptyScrollStart.y - 45), timestamp: 110.1)
        kb.layoutSubviews()
        let elemsAfter = (kb.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
        let bodyAfter = elemsAfter.filter { $0.accessibilityFrameInContainerSpace.minY >= 50 && $0.accessibilityFrameInContainerSpace.maxY <= 232 }
        let minYAfter = bodyAfter.map { $0.accessibilityFrameInContainerSpace.minY }.min()!
        expect(minYAfter < firstRecentYBefore - 10 || bodyAfter.count != bodyBefore.count,
               "dragging from an empty place in scrollable browse body must still scroll")
        expect(spy.triggeredCommands.isEmpty,
               "dragging from an empty place in browse body must not commit any cell")
    }
}

// =========================================================================
// 15. Review round 2 (2): AI panel unselected segment text has >= 4.5:1
//     contrast over its real ground across themes (including frosted-glass-dark).
// =========================================================================
do {
    let fixturesDir = URL(fileURLWithPath: lightThemePath).deletingLastPathComponent()
    let fixtureNames = [
        "default-ios-light.json",
        "default-ios-dark.json",
        "default-light.json",
        "default-dark.json",
        "standard-light.json",
        "standard-dark.json",
    ]
    var themesToTest: [(String, KeyTaoImeTheme)] = []
    for name in fixtureNames {
        let data = try Data(contentsOf: fixturesDir.appendingPathComponent(name))
        themesToTest.append((name, try JSONDecoder().decode(KeyTaoImeTheme.self, from: data)))
    }
    // Synthetic frosted-glass-dark matching presets/frosted-glass.yaml dark
    var frostedDark = themesToTest.first(where: { $0.0 == "default-ios-dark.json" })!.1
    frostedDark.mobile.isDark = true
    frostedDark.mobile.keyboard.background = KeyTaoThemeColor(red: 0x19, green: 0x2A, blue: 0x38, alpha: 0xE8)
    frostedDark.mobile.keyboard.pageBackground = KeyTaoThemeColor(red: 0x24, green: 0x36, blue: 0x45, alpha: 0xFF)
    frostedDark.mobile.keyboard.key.background = KeyTaoThemeColor(red: 0xE1, green: 0xF1, blue: 0xFF, alpha: 0x24)
    frostedDark.mobile.keyboard.toolbar.buttonBackground = KeyTaoThemeColor(red: 0xE1, green: 0xF1, blue: 0xFF, alpha: 0x26)
    frostedDark.mobile.keyboard.toolbar.foreground = KeyTaoThemeColor(red: 0xF1, green: 0xF8, blue: 0xFE, alpha: 0xFF)
    frostedDark.mobile.candidateBar.foreground = KeyTaoThemeColor(red: 0xF1, green: 0xF8, blue: 0xFE, alpha: 0xFF)
    frostedDark.mobile.candidateBar.commentColor = KeyTaoThemeColor(red: 0xCC, green: 0xDC, blue: 0xE9, alpha: 0xFF)
    themesToTest.append(("frosted-glass-dark", frostedDark))

    func findButtons(in view: UIView) -> [UIButton] {
        var result: [UIButton] = []
        if let b = view as? UIButton { result.append(b) }
        for sub in view.subviews { result.append(contentsOf: findButtons(in: sub)) }
        return result
    }
    func rgbaOf(_ color: UIColor) -> KeyTaoRgba {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        return KeyTaoRgba(
            red: Int(max(0, min(255, (r * 255).rounded()))),
            green: Int(max(0, min(255, (g * 255).rounded()))),
            blue: Int(max(0, min(255, (b * 255).rounded()))),
            alpha: Int(max(0, min(255, (a * 255).rounded())))
        )
    }

    MainActor.assumeIsolated {
        for (name, t) in themesToTest {
            let panel = KeyTaoIOSAiPanel(
                theme: t,
                capture: { nil },
                write: { _, _, _ in false },
                hasFullAccess: { true },
                modeChanged: {},
                openSubscription: { _ in },
                close: {}
            )
            panel.frame = CGRect(x: 0, y: 0, width: 390, height: 288)
            panel.setPreviewStateForTesting(sourceText: "今天天气不错", resultText: nil, statusText: "", translates: true)
            panel.layoutIfNeeded()
            let panelBg = rgbaOf(panel.backgroundColor ?? .black)
            let buttons = findButtons(in: panel)
            guard let unselectedSeg = buttons.first(where: { $0.configuration?.title == "润色" }),
                  let trackView = unselectedSeg.superview?.superview else {
                fail("AI panel (\(name)) must contain unselected segment '润色' inside track")
            }
            let trackBg = KeyTaoColorMath.compositeOver(rgbaOf(trackView.backgroundColor ?? .clear), background: panelBg)
            var attrs = AttributeContainer()
            if let transformer = unselectedSeg.configuration?.titleTextAttributesTransformer {
                attrs = transformer.transform(attrs)
            }
            let fgColor = attrs.foregroundColor ?? unselectedSeg.configuration?.baseForegroundColor ?? .clear
            let effectiveFg = KeyTaoColorMath.compositeOver(rgbaOf(fgColor), background: trackBg)
            let ratio = KeyTaoColorMath.contrastRatio(effectiveFg, trackBg)
            expect(ratio >= 4.5,
                   "AI unselected segment '润色' (\(name)) contrast over track must be >= 4.5:1, got \(String(format: "%.2f", ratio)):1")
        }
    }
}

// =========================================================================
// Theme list categories: 纯色 + 定制, legacy image/diy/missing land in 定制.
// =========================================================================
do {
    let rawThemesJson = """
    [
      {"id":"keytao.blank","name":"留白","category":"solid","current":false,"builtIn":true},
      {"id":"keytao.peach","name":"蜜桃","category":"solid","current":false,"builtIn":true},
      {"id":"keytao.liquid-glass","name":"液态玻璃","category":"custom","current":true,"builtIn":true},
      {"id":"keytao.flow","name":"流光","category":"custom","current":false,"builtIn":true},
      {"id":"old.img","name":"旧图","category":"image","current":false,"builtIn":true},
      {"id":"old.diy","name":"旧自制","category":"diy","current":false,"builtIn":false},
      {"id":"old.none","name":"旧无类","current":false,"builtIn":true}
    ]
    """.data(using: .utf8)!
    let decoded = try JSONDecoder().decode([KeyTaoThemeOption].self, from: rawThemesJson)
    expect(decoded.map(\.category) == ["solid", "solid", "custom", "custom", "custom", "custom", "custom"],
           "non-solid and legacy categories must normalize to custom, got \(decoded.map(\.category))")

    let view = KeyTaoIOSKeyboardView(engine: engine, config: config, theme: theme, state: .empty)
    view.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
    view.layoutSubviews()
    let initialElems = (view.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
    guard let rimeBtn = initialElems.first(where: { ($0.accessibilityIdentifier ?? "").contains("rime") || $0.accessibilityLabel == "Rime" }) else {
        fail("could not locate rime toolbar button for theme list test")
    }
    expect(rimeBtn.accessibilityActivate(), "activate rime panel for theme list test")
    let optionsWithThemes = KeyTaoRimeOptionsState(
        schemas: [KeyTaoRimeSchema(id: "keytao", name: "键道6")],
        currentSchema: KeyTaoRimeSchema(id: "keytao", name: "键道6"),
        englishSchemaID: nil,
        switches: [],
        options: [:],
        packages: [],
        keyboards: [],
        themes: decoded
    )
    view.update(rimeOptions: optionsWithThemes)
    view.layoutSubviews()
    let elems = (view.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
    let labels = elems.compactMap(\.accessibilityLabel)
    let expectedOrder = ["留白", "蜜桃", "液态玻璃", "流光", "旧图", "旧自制", "旧无类"]
    let presentOrder = labels.filter { expectedOrder.contains($0) }
    expect(presentOrder == expectedOrder, "theme items must keep section & delivered order, got \(presentOrder)")
    func frameOf(_ name: String) -> CGRect {
        elems.first { $0.accessibilityLabel == name }!.accessibilityFrameInContainerSpace
    }
    let fBlank = frameOf("留白")
    let fPeach = frameOf("蜜桃")
    let fGlass = frameOf("液态玻璃")
    let fFlow = frameOf("流光")
    let fOldImg = frameOf("旧图")
    let fOldDiy = frameOf("旧自制")
    let fOldNone = frameOf("旧无类")
    expect(abs(fBlank.minY - fPeach.minY) < 1, "纯色 themes share the first section row")
    expect(fGlass.minY - fPeach.maxY > 25, "定制 section header separates 纯色 and 定制")
    expect(abs(fGlass.minY - fFlow.minY) < 1, "custom built-ins share the first 定制 row")
    expect(fOldImg.minY - fGlass.maxY < 15 && abs(fOldImg.minY - fOldDiy.minY) < 1,
           "legacy image/diy themes stay directly inside 定制 with no extra section header")
    expect(fOldNone.minY - fOldImg.maxY < 15, "legacy missing-category theme stays directly inside 定制")
}

// =========================================================================
// Missing wallpaper fallback, round-corner hint inset (spec 407), and
// pressed toolbar button contrast (ridge light).
// =========================================================================
do {
    func renderPixels(_ view: KeyTaoIOSKeyboardView) -> (width: Int, height: Int, bytes: [UInt8]) {
        let width = Int(view.bounds.width.rounded())
        let height = Int(view.bounds.height.rounded())
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let space = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = CGContext(
            data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: space, bitmapInfo: bitmapInfo
        )!
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(ctx)
        view.draw(view.bounds)
        UIGraphicsPopContext()
        return (width, height, bytes)
    }

    func pixel(_ img: (width: Int, height: Int, bytes: [UInt8]), x: Int, y: Int) -> (r: Int, g: Int, b: Int, a: Int) {
        let i = (y * img.width + x) * 4
        return (Int(img.bytes[i]), Int(img.bytes[i + 1]), Int(img.bytes[i + 2]), Int(img.bytes[i + 3]))
    }

    // Item 2: missing picture file falls back to theme's plain background, never empty/black.
    var missingBgTheme = theme
    missingBgTheme.mobile.candidateBar.material = nil
    missingBgTheme.mobile.keyboard.backgroundImage = "ridge-day"
    missingBgTheme.mobile.keyboard.backgroundGradient = nil
    missingBgTheme.mobile.keyboard.background = KeyTaoThemeColor(red: 0xEF, green: 0xE9, blue: 0xDB, alpha: 0xFF)
    let missingView = KeyTaoIOSKeyboardView(engine: engine, config: config, theme: missingBgTheme, state: .empty)
    missingView.frame = CGRect(x: 0, y: 0, width: 390, height: 288)
    missingView.layoutSubviews()
    let missingImg = renderPixels(missingView)
    let bgPx = pixel(missingImg, x: 2, y: 285)
    expect(abs(bgPx.r - 0xEF) <= 2 && abs(bgPx.g - 0xE9) <= 2 && abs(bgPx.b - 0xDB) <= 2 && bgPx.a == 255,
           "missing wallpaper must draw plain background #EFE9DB, got rgba(\(bgPx.r),\(bgPx.g),\(bgPx.b),\(bgPx.a))")

    // Item 5: round-corner hint inset x = 5 + e*0.45, y = 3 + e*0.18 with e = max(0, min(r, w/2) - 8).
    var capsuleTheme = theme
    capsuleTheme.mobile.candidateBar.material = nil
    capsuleTheme.mobile.keyboard.backgroundImage = nil
    capsuleTheme.mobile.keyboard.backgroundGradient = nil
    capsuleTheme.mobile.keyboard.background = KeyTaoThemeColor(red: 0xFF, green: 0xFF, blue: 0xFF, alpha: 0xFF)
    capsuleTheme.mobile.keyboard.key.cornerRadius = 24
    capsuleTheme.mobile.keyboard.key.background = KeyTaoThemeColor(red: 0xFF, green: 0xFF, blue: 0xFF, alpha: 0xFF)
    capsuleTheme.mobile.keyboard.key.foreground = KeyTaoThemeColor(red: 0xFF, green: 0xFF, blue: 0xFF, alpha: 0xFF)
    capsuleTheme.mobile.keyboard.key.borderWidth = 0
    capsuleTheme.mobile.keyboard.key.shadowColor = KeyTaoThemeColor(red: 0, green: 0, blue: 0, alpha: 0)
    capsuleTheme.mobile.keyboard.key.hintForeground = KeyTaoThemeColor(red: 0xFF, green: 0x00, blue: 0x00, alpha: 0xFF)
    capsuleTheme.mobile.keyboard.key.swipeHintForeground = KeyTaoThemeColor(red: 0xFF, green: 0x00, blue: 0x00, alpha: 0xFF)
    capsuleTheme.mobile.keyboard.keyTypes["character"] = nil
    capsuleTheme.mobile.keyboard.keyInsetX = 0
    capsuleTheme.mobile.keyboard.keyInsetY = 0
    var hintCfg = config
    hintCfg.keyHintVisible = true
    hintCfg.hintAlign = "left"
    hintCfg.bottomHintAlign = "right"
    hintCfg.rows = [[KeyTaoKeySpec(label: "a", value: "a", hint: "■", bottomHint: "■")]] + Array(KeyTaoIOSImeConfig.fallback.rows.dropFirst())
    // Make row 0 have 10 equal keys so keyWidth ~ 35pt -> e = min(24, 17.5) - 8 = 9.5 -> hintX ~ 9.275, hintY ~ 4.71
    hintCfg.rows[0] = (0..<10).map { i in KeyTaoKeySpec(label: "a", value: "a\(i)", hint: "■", bottomHint: "■") }
    let hintView = KeyTaoIOSKeyboardView(engine: engine, config: hintCfg, theme: capsuleTheme, state: .empty)
    hintView.frame = CGRect(x: 0, y: 0, width: 390, height: 288)
    hintView.layoutSubviews()
    let hintElems = (hintView.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
    let firstKeyFrame = hintElems.first { $0.accessibilityTraits.contains(.keyboardKey) }!.accessibilityFrameInContainerSpace
    let hintImg = renderPixels(hintView)
    var minRedDx = Int.max
    var minRedDy = Int.max
    var maxRedDx = -1
    let kx0 = Int(firstKeyFrame.minX.rounded())
    let ky0 = Int(firstKeyFrame.minY.rounded())
    let kw = Int(firstKeyFrame.width.rounded())
    let kh = Int(firstKeyFrame.height.rounded())
    for dy in 0..<(kh / 2) {
        for dx in 0..<(kw / 2) {
            let p = pixel(hintImg, x: kx0 + dx, y: ky0 + dy)
            if p.r > 200 && p.g < 100 && p.b < 100 {
                minRedDx = min(minRedDx, dx)
                minRedDy = min(minRedDy, dy)
            }
        }
    }
    for dy in (kh / 2)..<kh {
        for dx in (kw / 2)..<kw {
            let p = pixel(hintImg, x: kx0 + dx, y: ky0 + dy)
            if p.r > 200 && p.g < 100 && p.b < 100 {
                maxRedDx = max(maxRedDx, dx)
            }
        }
    }
    let expectedExtra = max(0, min(24, firstKeyFrame.width / 2) - 8)
    let expectedX = 5 + expectedExtra * 0.45
    let expectedY = 3 + expectedExtra * 0.18
    expect(minRedDx != Int.max && CGFloat(minRedDx) >= expectedX - 1.5,
           "capsule top-left hint must start around x=\(expectedX), got minRedDx=\(minRedDx)")
    expect(minRedDy != Int.max && CGFloat(minRedDy) >= expectedY - 1.5,
           "capsule top-left hint must start around y=\(expectedY), got minRedDy=\(minRedDy)")
    let rightMargin = firstKeyFrame.width - CGFloat(maxRedDx + 1)
    expect(maxRedDx >= 0 && rightMargin >= expectedX - 2.0,
           "capsule bottom-right hint must mirror right inset ~\(expectedX), got rightMargin=\(rightMargin)")

    // Item 6: pressed toolbar button keeps readable foreground on ridge light pressedBackground.
    var ridgeToolbarTheme = theme
    ridgeToolbarTheme.mobile.candidateBar.material = nil
    ridgeToolbarTheme.mobile.keyboard.backgroundImage = nil
    ridgeToolbarTheme.mobile.keyboard.backgroundGradient = nil
    ridgeToolbarTheme.mobile.keyboard.background = KeyTaoThemeColor(red: 0xEF, green: 0xE9, blue: 0xDB, alpha: 0xFF)
    ridgeToolbarTheme.mobile.keyboard.toolbar.background = KeyTaoThemeColor(red: 0, green: 0, blue: 0, alpha: 0)
    ridgeToolbarTheme.mobile.keyboard.toolbar.foreground = KeyTaoThemeColor(red: 0x2F, green: 0x2A, blue: 0x25, alpha: 0xFF)
    ridgeToolbarTheme.mobile.keyboard.toolbar.selectedForeground = KeyTaoThemeColor(red: 0xFB, green: 0xF4, blue: 0xE6, alpha: 0xFF)
    ridgeToolbarTheme.mobile.keyboard.toolbar.buttonBackground = KeyTaoThemeColor(red: 0xFB, green: 0xF7, blue: 0xEC, alpha: 0x59)
    ridgeToolbarTheme.mobile.keyboard.toolbar.activeBackground = KeyTaoThemeColor(red: 0xFB, green: 0xF7, blue: 0xEC, alpha: 0x59)
    ridgeToolbarTheme.mobile.keyboard.toolbar.selectedBackground = KeyTaoThemeColor(red: 0xA9, green: 0x2C, blue: 0x1D, alpha: 0xFF)
    ridgeToolbarTheme.mobile.keyboard.toolbar.pressedBackground = KeyTaoThemeColor(red: 0xFB, green: 0xF7, blue: 0xEC, alpha: 0xCC)
    let tbView = KeyTaoIOSKeyboardView(engine: engine, config: config, theme: ridgeToolbarTheme, state: .empty)
    tbView.frame = CGRect(x: 0, y: 0, width: 390, height: 288)
    tbView.layoutSubviews()
    let tbElems = (tbView.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
    let rimeToolbarBtn = tbElems.first { $0.accessibilityLabel == "Rime" }!
    let btnFrame = rimeToolbarBtn.accessibilityFrameInContainerSpace
    expect(tbView.beginAuxiliaryTouch(at: CGPoint(x: btnFrame.midX, y: btnFrame.midY)), "press Rime toolbar button")
    let tbImg = renderPixels(tbView)
    var darkSignPixels = 0
    for y in Int(btnFrame.minY + 4)..<Int(btnFrame.maxY - 4) {
        for x in Int(btnFrame.minX + 4)..<Int(btnFrame.maxX - 4) {
            let p = pixel(tbImg, x: x, y: y)
            if p.r < 110 && p.g < 110 && p.b < 110 { darkSignPixels += 1 }
        }
    }
    expect(darkSignPixels > 10,
           "pressed toolbar button on ridge light must draw dark readable sign (#2F2A25), got darkSignPixels=\(darkSignPixels)")
}

// =========================================================================
// 12. Floating-code iOS: full-height candidate touch area + Trap 4 guard
// =========================================================================
do {
    // Full-height candidate touch area: tapping y=2 (top of candidate bar, over preedit)
    // still selects the candidate underneath it.
    let spy = SpyDelegate()
    var cfg = config
    cfg.keyboardHeightDp = 260
    cfg.candidateBarHeightDp = 50
    let state = KeyTaoImeState(
        preedit: "jin tian", cursor: 8, selStart: 0, selEnd: 8,
        candidates: [KeyTaoCandidate(text: "今天", comment: nil), KeyTaoCandidate(text: "进", comment: nil)],
        highlightedCandidateIndex: 0, pageSize: 5, page: 0, isLastPage: true,
        committed: "", selectKeys: "", asciiMode: false, schemaName: "拼音", accepted: true,
        candidatePanel: KeyTaoPanelModel(
            preedit: "jin tian",
            candidates: [
                KeyTaoPanelCandidate(index: 0, label: "1", text: "今天", comment: nil, selected: true),
                KeyTaoPanelCandidate(index: 1, label: "2", text: "进", comment: nil, selected: false),
            ],
            navigation: KeyTaoPanelNavigation(canGoPrevious: false, canGoNext: false)
        )
    )
    let kb = KeyTaoIOSKeyboardView(engine: engine, config: cfg, theme: theme, state: state)
    kb.delegate = spy
    kb.frame = CGRect(x: 0, y: 0, width: 390, height: 310)
    kb.layoutSubviews()
    let elems = (kb.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
    let cand0 = elems.first { $0.accessibilityIdentifier == "keytao-candidate-0" }!
    let topTap = CGPoint(x: cand0.accessibilityFrameInContainerSpace.midX, y: 2)
    expect(kb.beginAuxiliaryTouch(at: topTap), "tap at y=2 over preedit starts candidate touch")
    kb.finishCandidateOrPanelTouch(at: topTap)
    expect(spy.selectedCandidates.count == 1 && spy.selectedCandidates[0].index == 0,
           "tapping y=2 over preedit selects candidate 0 (full-height hit area)")

    // Trap 4: while a code is open, backspace gestures, cursor/selection, undo, copy/cut/paste
    // edit or stay inside the code and NEVER delete, insert, mark, or move host text.
    final class Trap4Proxy: NSObject, UITextDocumentProxy {
        var documentContextBeforeInput: String? = "保留原文"
        var documentContextAfterInput: String? = "后续"
        var selectedText: String? = "选区"
        var documentInputMode: UITextInputMode? = nil
        var documentIdentifier: UUID = UUID()
        var hasText: Bool { true }
        var mutations = 0
        func adjustTextPosition(byCharacterOffset offset: Int) { mutations += 1 }
        func insertText(_ text: String) { mutations += 1 }
        func deleteBackward() { mutations += 1 }
        func setMarkedText(_ markedText: String, selectedRange: NSRange) { mutations += 1 }
        func unmarkText() { mutations += 1 }
    }
    final class Trap4VC: KeyTaoKeyboardViewController {
        let fakeProxy = Trap4Proxy()
        override var textDocumentProxy: UITextDocumentProxy { fakeProxy }
        override var hasFullAccess: Bool { false }
    }
    let vc = Trap4VC()
    vc.installKeyboardViewForTesting(kb)
    vc.setCurrentStateForTesting(state)
    vc.handleCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.backspaceGesture, value: "begin", fallbackValue: nil))
    vc.handleCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.backspaceGesture, value: "delete", fallbackValue: nil))
    vc.setCurrentStateForTesting(state)
    vc.handleCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.backspaceGesture, value: "deleteSegment", fallbackValue: nil))
    vc.setCurrentStateForTesting(state)
    vc.handleCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.backspaceGesture, value: "deleteAll", fallbackValue: nil))
    vc.setCurrentStateForTesting(state)
    vc.handleCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.backspaceGesture, value: "select", fallbackValue: "3"))
    vc.handleCommandForTesting(KeyTaoKeyCommand(type: KeyTaoCommandType.backspaceGesture, value: "commitSelection", fallbackValue: nil))
    vc.setCurrentStateForTesting(state)
    for editAction in ["cursorLeft", "cursorRight", "lineStart", "lineEnd", "forwardDelete", "deleteWord", "undo", "copy", "cut"] {
        vc.setCurrentStateForTesting(state)
        vc.handleCommandForTesting(KeyTaoKeyCommand.edit(editAction, fallbackValue: "剪贴板文本"))
    }
    expect(vc.fakeProxy.mutations == 0,
           "Trap 4: composing-only backspace gestures, cursor/delete, undo and copy/cut never mutate host text (got \(vc.fakeProxy.mutations))")
}

// =========================================================================
// Keyboard variants & new keyboards (Part 5 iOS):
// 1. Panel entries, store order, exact recommendation (no word search),
//    <name> 变体 directly below active row (left col & right col), commands,
//    panel stays open.
// 2. Trailing rowSpan=2 on Japanese 12-key (iPhone, iPad, with globe key).
// 3. Japanese 12-key flick direction, diagonal main direction, short slip,
//    preview bubble shows kana, long-press 5 alternates, two-thumb rollover,
//    26-key '-' -> rimeInput('-'), English mode returns to chosen variant.
// 4. Every key code & accessibilityLabel of 注音, 笔画, 日语 12/26 verified
//    against the YAML and resolved golden layouts, plus old IDs upgrade.
// =========================================================================
do {
    let listJson = #"""
    [
      {"id":"keytao.qwerty26","name":"标准 26 键","current":false,"recommendedSchemas":["rime_ice","wanxiang","luna_pinyin"],"variants":[]},
      {"id":"keytao.keytao26","name":"键道6","current":true,"recommendedSchemas":["keytao","xmjd6"],"variants":[
        {"id":"keytao.keytao26#main","name":"26 键","current":false,"recommendedSchemas":["keytao","xmjd6"]},
        {"id":"keytao.keytao26#semicolon","name":"分号键盘","current":true,"recommendedSchemas":["keytao","xmjd6"]}
      ]},
      {"id":"keytao.keydo30","name":"Colemak DH","current":false,"recommendedSchemas":["keydo"],"variants":[]},
      {"id":"keytao.pinyin9","name":"T9 键盘","current":false,"recommendedSchemas":["keytao_pinyin_t9","t9"],"variants":[]},
      {"id":"keytao.lssp_3x5","name":"李氏三拼","current":false,"recommendedSchemas":["triple_pinyin_lssp"],"variants":[
        {"id":"keytao.lssp_3x5#main","name":"3×5","current":false,"recommendedSchemas":["triple_pinyin_lssp"]},
        {"id":"keytao.lssp_3x5#4x4","name":"4×4","current":false,"recommendedSchemas":["triple_pinyin_lssp"]}
      ]},
      {"id":"keytao.bopomofo","name":"注音","current":false,"recommendedSchemas":["bopomofo","bopomofo_tw"],"variants":[]},
      {"id":"keytao.stroke","name":"笔画","current":false,"recommendedSchemas":["stroke","rime_frost_stroke_t9"],"variants":[]},
      {"id":"keytao.handwriting","name":"手写","current":false,"recommendedSchemas":[],"variants":[]},
      {"id":"keytao.japanese","name":"日语","current":false,"recommendedSchemas":["kagiroi_flick","kagiroi","jaroomaji"],"variants":[
        {"id":"keytao.japanese#main","name":"12 键","current":false,"recommendedSchemas":["kagiroi_flick"]},
        {"id":"keytao.japanese#romaji","name":"26 键","current":false,"recommendedSchemas":["kagiroi","jaroomaji"]}
      ]}
    ]
    """#

    // 1a. Store order and exact case-insensitive recommendation (no substring word search!).
    let forKeytao = KeyTaoIOSEngine.parseKeyboardOptions(json: listJson, recommendedFor: "KEYTAO")
    expect(forKeytao.map(\.id) == [
        "keytao.qwerty26", "keytao.keytao26", "keytao.keydo30", "keytao.pinyin9",
        "keytao.lssp_3x5", "keytao.bopomofo", "keytao.stroke", "keytao.handwriting", "keytao.japanese",
    ], "keyboard list keeps exact store order")
    expect(forKeytao.filter(\.recommended).map(\.id) == ["keytao.keytao26"], "exact case-insensitive match for KEYTAO")

    for fakeSchema in ["my_custom_pinyin", "some_shuangpin", "wanxiang_fork", "rime_ice_custom", "rime_frost_unknown"] {
        let parsed = KeyTaoIOSEngine.parseKeyboardOptions(json: listJson, recommendedFor: fakeSchema)
        expect(parsed.allSatisfy { !$0.recommended }, "word-search fallback must be gone for '\(fakeSchema)'")
    }

    // 1b. Tap target on another keyboard: recommended variant (# form) vs last-used (plain id).
    let forKagiroi = KeyTaoIOSEngine.parseKeyboardOptions(json: listJson, recommendedFor: "kagiroi")
    let jpKagiroi = forKagiroi.first { $0.id == "keytao.japanese" }!
    expect(jpKagiroi.recommended, "日语 recommended for kagiroi")
    expect(!jpKagiroi.variants[0].recommended && jpKagiroi.variants[1].recommended, "only 26 键 variant recommended for kagiroi")
    expect(jpKagiroi.selectionTargetID == "keytao.japanese#romaji",
           "tapping 日语 under kagiroi applies recommended #romaji variant, got \(jpKagiroi.selectionTargetID)")

    let forFlick = KeyTaoIOSEngine.parseKeyboardOptions(json: listJson, recommendedFor: "kagiroi_flick")
    let jpFlick = forFlick.first { $0.id == "keytao.japanese" }!
    expect(jpFlick.selectionTargetID == "keytao.japanese#main",
           "tapping 日语 under kagiroi_flick applies recommended #main variant, got \(jpFlick.selectionTargetID)")

    let jpForKeytao = forKeytao.first { $0.id == "keytao.japanese" }!
    expect(jpForKeytao.selectionTargetID == "keytao.japanese",
           "tapping 日语 with no matching variant applies plain id (last used), got \(jpForKeytao.selectionTargetID)")

    // When all variants of another keyboard match (keytao matches both 26 键 & 分号键盘), plain id preserves last-used variant.
    let keytaoNotActiveJson = listJson
        .replacingOccurrences(of: #"{"id":"keytao.qwerty26","name":"标准 26 键","current":false"#,
                              with: #"{"id":"keytao.qwerty26","name":"标准 26 键","current":true"#)
        .replacingOccurrences(of: #"{"id":"keytao.keytao26","name":"键道6","current":true"#,
                              with: #"{"id":"keytao.keytao26","name":"键道6","current":false"#)
    let ktForKeytao = KeyTaoIOSEngine.parseKeyboardOptions(json: keytaoNotActiveJson, recommendedFor: "keytao")
        .first { $0.id == "keytao.keytao26" }!
    expect(ktForKeytao.selectionTargetID == "keytao.keytao26",
           "when all variants of 键道6 match keytao, tapping 键道6 uses plain id to preserve last used variant")

    // Theoretical note 3: 3-variant keyboard where 2 variants fit active schema restores last-used matching variant.
    let threeVariantJson = #"""
    [
      {"id":"custom.tri","name":"三变体","current":false,"recommendedSchemas":["s1","s2"],
       "previewLayoutJson":"{\"id\":\"custom.tri\",\"variantId\":\"v2\"}",
       "variants":[
        {"id":"custom.tri#main","name":"主","current":false,"recommendedSchemas":["s1"]},
        {"id":"custom.tri#v2","name":"二","current":false,"recommendedSchemas":["s1"]},
        {"id":"custom.tri#v3","name":"三","current":false,"recommendedSchemas":["s2"]}
      ]},
      {"id":"custom.tri_other","name":"三变体他","current":false,"recommendedSchemas":["s1","s2"],
       "previewLayoutJson":"{\"id\":\"custom.tri_other\",\"variantId\":\"v3\"}",
       "variants":[
        {"id":"custom.tri_other#main","name":"主","current":false,"recommendedSchemas":["s1"]},
        {"id":"custom.tri_other#v2","name":"二","current":false,"recommendedSchemas":["s1"]},
        {"id":"custom.tri_other#v3","name":"三","current":false,"recommendedSchemas":["s2"]}
      ]}
    ]
    """#
    let triParsed = KeyTaoIOSEngine.parseKeyboardOptions(json: threeVariantJson, recommendedFor: "s1")
    expect(triParsed[0].lastVariantId == "v2", "parses lastVariantId from previewLayoutJson")
    expect(triParsed[0].selectionTargetID == "custom.tri",
           "when last used variant (v2) fits active schema s1, tile uses plain id to restore v2, got \(triParsed[0].selectionTargetID)")
    expect(triParsed[1].selectionTargetID == "custom.tri_other#main",
           "when last used variant (v3) does not fit active schema s1, tile selects first matching variant #main, got \(triParsed[1].selectionTargetID)")

    // 1c. Real KeyTaoIOSKeyboardView panel: <name> 变体 directly below active keyboard's row (right col & left col).
    func openOptionsPanel(keyboards: [KeyTaoKeyboardOption]) -> (KeyTaoIOSKeyboardView, SpyDelegate, [UIAccessibilityElement]) {
        let spy = SpyDelegate()
        let v = KeyTaoIOSKeyboardView(engine: engine, config: config, theme: theme, state: .empty)
        v.delegate = spy
        v.frame = CGRect(x: 0, y: 0, width: 390, height: 640)
        v.layoutSubviews()
        let rimeBtn = (v.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
            .first { ($0.accessibilityIdentifier ?? "").contains("rime") || $0.accessibilityLabel == "Rime" }!
        expect(rimeBtn.accessibilityActivate(), "open 选项 panel")
        v.update(rimeOptions: KeyTaoRimeOptionsState(
            schemas: [], currentSchema: nil, englishSchemaID: nil,
            switches: [], options: [:], packages: [],
            keyboards: keyboards, themes: []
        ))
        v.layoutSubviews()
        let els = (v.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
        return (v, spy, els)
    }

    // Active in right column (index 1: 键道6) -> 键道6 变体 directly under row 0 (标准 26 键 / 键道6) and above row 1 (Colemak DH / 九键拼音).
    do {
        let (v, spy, els) = openOptionsPanel(keyboards: forKeytao)
        func el(_ label: String) -> UIAccessibilityElement? {
            els.first { $0.accessibilityLabel == label }
        }
        let qwertyTile = el("标准 26 键")!
        let keytaoTile = el("键道6，推荐")!
        let varTitle = el("键道6 变体")!
        let var26 = el("键道6 变体，26 键")!
        let varSemi = el("键道6 变体，分号键盘")!
        let colemakTile = el("Colemak DH")!
        expect(!els.contains(where: { $0.accessibilityTraits.contains(.keyboardKey) }),
               "hidden keys must not appear in accessibilityElements while options panel is open")
        expect(keytaoTile.accessibilityTraits.contains(.selected), "active 键道6 tile is selected")
        expect(abs(qwertyTile.accessibilityFrameInContainerSpace.minY - keytaoTile.accessibilityFrameInContainerSpace.minY) < 1,
               "标准 26 键 and 键道6 share row 0")
        expect(varTitle.accessibilityFrameInContainerSpace.minY > keytaoTile.accessibilityFrameInContainerSpace.maxY,
               "键道6 变体 sits directly below row 0")
        expect(colemakTile.accessibilityFrameInContainerSpace.minY > varTitle.accessibilityFrameInContainerSpace.maxY,
               "Colemak DH sits below 键道6 变体")
        expect(abs(var26.accessibilityFrameInContainerSpace.minY - varSemi.accessibilityFrameInContainerSpace.minY) < 1,
               "26 键 and 分号键盘 sit side-by-side in one segmented bar")
        expect(!var26.accessibilityTraits.contains(.selected) && varSemi.accessibilityTraits.contains(.selected),
               "分号键盘 is the active variant")

        // Tap 26 键 variant -> switches at once via persistSetting("keyboardProfile", "keytao.keytao26#main") & panel stays open!
        expect(var26.accessibilityActivate(), "activate 26 键 variant")
        expect(spy.persistedSettings.last?.key == "keyboardProfile" && spy.persistedSettings.last?.value == "keytao.keytao26#main",
               "tapping 26 键 sends keyboardProfile=keytao.keytao26#main, got \(String(describing: spy.persistedSettings.last))")
        expect(v.isRimeMenuOpen, "options panel stays open after variant tap")

        // Tap another keyboard (日语 under kagiroi -> #romaji) -> panel stays open!
        v.update(rimeOptions: KeyTaoRimeOptionsState(
            schemas: [], currentSchema: nil, englishSchemaID: nil,
            switches: [], options: [:], packages: [],
            keyboards: forKagiroi, themes: []
        ))
        v.layoutSubviews()
        let jpTile = (v.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
            .first { $0.accessibilityLabel == "日语，推荐" }!
        expect(jpTile.accessibilityActivate(), "activate 日语 tile")
        expect(spy.persistedSettings.last?.key == "keyboardProfile" && spy.persistedSettings.last?.value == "keytao.japanese#romaji",
               "tapping 日语 under kagiroi sends keytao.japanese#romaji, got \(String(describing: spy.persistedSettings.last))")
        expect(v.isRimeMenuOpen, "options panel stays open after keyboard tap")
    }

    // Active in left column (index 4: 李氏三拼) -> row 2 still keeps 李氏三拼 + 注音 together, then 李氏三拼 变体 below row 2 and above row 3 (笔画).
    do {
        var leftActive = forKeytao
        leftActive[1].current = false
        leftActive[1].variants[1].current = false
        leftActive[4].current = true
        leftActive[4].variants[0].current = true
        let (_, _, els) = openOptionsPanel(keyboards: leftActive)
        let lsspTile = els.first { $0.accessibilityLabel == "李氏三拼" }!
        let bopoTile = els.first { $0.accessibilityLabel == "注音" }!
        let varTitle = els.first { $0.accessibilityLabel == "李氏三拼 变体" }!
        let var3x5 = els.first { $0.accessibilityLabel == "李氏三拼 变体，3×5" }!
        let var4x4 = els.first { $0.accessibilityLabel == "李氏三拼 变体，4×4" }!
        let strokeTile = els.first { $0.accessibilityLabel == "笔画" }!
        expect(abs(lsspTile.accessibilityFrameInContainerSpace.minY - bopoTile.accessibilityFrameInContainerSpace.minY) < 1,
               "李氏三拼 (col 0) and 注音 (col 1) stay on the same row")
        expect(varTitle.accessibilityFrameInContainerSpace.minY > bopoTile.accessibilityFrameInContainerSpace.maxY,
               "李氏三拼 变体 sits directly below the row containing 李氏三拼")
        expect(strokeTile.accessibilityFrameInContainerSpace.minY > varTitle.accessibilityFrameInContainerSpace.maxY,
               "笔画 row follows below 李氏三拼 变体")
        expect(var3x5.accessibilityTraits.contains(.selected) && !var4x4.accessibilityTraits.contains(.selected),
               "3×5 selected in 李氏三拼 变体")
    }

    // 2–4. Load real golden layouts (from Rust keytao-theme) and verify geometry, flicks, YAML codes, and legacy upgrades.
    if CommandLine.arguments.count >= 5 {
        let goldenPath = CommandLine.arguments[3]
        let keyboardsDir = URL(fileURLWithPath: CommandLine.arguments[4], isDirectory: true)
        let goldenText = try String(contentsOfFile: goldenPath, encoding: .utf8)
        var golden: [String: String] = [:]
        for line in goldenText.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = line.split(separator: "\t", maxSplits: 1)
            if parts.count == 2 {
                golden[String(parts[0])] = String(parts[1])
            }
        }

        let bopoCfg = KeyTaoIOSImeConfig.loadIfAvailable(resolvedKeyboardJson: golden["keytao.bopomofo ime"]!, userConfigURL: nil)!
        let strokeCfg = KeyTaoIOSImeConfig.loadIfAvailable(resolvedKeyboardJson: golden["keytao.stroke ime"]!, userConfigURL: nil)!
        let pinyin9Cfg = KeyTaoIOSImeConfig.loadIfAvailable(resolvedKeyboardJson: golden["keytao.pinyin9 ime"]!, userConfigURL: nil)!
        let jp12Cfg = KeyTaoIOSImeConfig.loadIfAvailable(resolvedKeyboardJson: golden["keytao.japanese#main ime"]!, userConfigURL: nil)!
        let jp26Cfg = KeyTaoIOSImeConfig.loadIfAvailable(resolvedKeyboardJson: golden["keytao.japanese#romaji ime"]!, userConfigURL: nil)!
        let ktSemiCfg = KeyTaoIOSImeConfig.loadIfAvailable(resolvedKeyboardJson: golden["keytao.keytao26#semicolon ime"]!, userConfigURL: nil)!
        let lssp4x4Cfg = KeyTaoIOSImeConfig.loadIfAvailable(resolvedKeyboardJson: golden["keytao.lssp_3x5#4x4 ime"]!, userConfigURL: nil)!

        // Legacy/upgrade checks: keytao30 -> keytao26#semicolon, lssp_4x4 -> lssp_3x5#4x4.
        expect(ktSemiCfg.id == "keytao.keytao26" && ktSemiCfg.variantId == "semicolon" && ktSemiCfg.builtIn && ktSemiCfg.adaptiveHeight,
               "upgraded keytao.keytao30 resolves as keytao.keytao26#semicolon with adaptiveHeight=true")
        expect(ktSemiCfg.rows[1].contains { $0.label == ";" }, "semicolon variant preserves ';' key on row 1")
        expect(lssp4x4Cfg.id == "keytao.lssp_3x5" && lssp4x4Cfg.variantId == "4x4" && lssp4x4Cfg.builtIn && lssp4x4Cfg.adaptiveHeight,
               "upgraded keytao.lssp_4x4 resolves as keytao.lssp_3x5#4x4 with adaptiveHeight=true")
        expect(lssp4x4Cfg.rows[0].first?.rowSpan == 3, "lssp 4x4 preserves leading rowSpan=3 symbol column")

        // New built-ins carry builtIn=true and adaptiveHeight=true.
        expect(bopoCfg.builtIn && bopoCfg.adaptiveHeight,
               "bopomofo carries builtIn and adaptiveHeight")
        expect(strokeCfg.builtIn && strokeCfg.adaptiveHeight, "stroke carries builtIn and adaptiveHeight")
        expect(jp12Cfg.builtIn && jp12Cfg.adaptiveHeight && jp12Cfg.variantId == "main", "japanese 12-key metadata")
        expect(jp26Cfg.builtIn && jp26Cfg.adaptiveHeight && jp26Cfg.variantId == "romaji", "japanese 26-key metadata")

        // Trailing rowSpan=2 on Japanese 12-key: iPhone (390pt), iPad (768pt), and with globe key visible!
        for (width, showGlobe, desc) in [
            (CGFloat(390), false, "iPhone without globe"),
            (CGFloat(390), true, "iPhone with globe"),
            (CGFloat(768), false, "iPad without globe"),
            (CGFloat(768), true, "iPad with globe"),
        ] {
            let v = KeyTaoIOSKeyboardView(engine: engine, config: jp12Cfg, theme: theme, state: .empty)
            v.updateInputModeSwitchKey(visible: showGlobe)
            v.frame = CGRect(x: 0, y: 0, width: width, height: jp12Cfg.keyboardHeightDp + jp12Cfg.candidateBarHeightDp)
            v.layoutSubviews()
            let keyElems = (v.accessibilityElements ?? [])
                .compactMap { $0 as? UIAccessibilityElement }
                .filter { $0.accessibilityTraits.contains(.keyboardKey) }
            let enter = keyElems.first { $0.accessibilityLabel == "换行" }!.accessibilityFrameInContainerSpace
            let row2Left = keyElems.first { $0.accessibilityLabel == "切换英文" }!.accessibilityFrameInContainerSpace
            let row2Ma = keyElems.first { $0.accessibilityLabel == "ま行" }!.accessibilityFrameInContainerSpace
            let row2Ya = keyElems.first { $0.accessibilityLabel == "や行" }!.accessibilityFrameInContainerSpace
            let row2Ra = keyElems.first { $0.accessibilityLabel == "ら行" }!.accessibilityFrameInContainerSpace
            let row3Dakuten = keyElems.first { $0.accessibilityLabel == "浊音、半浊音、小假名" }!.accessibilityFrameInContainerSpace
            let row3Wa = keyElems.first { $0.accessibilityLabel == "わ行" }!.accessibilityFrameInContainerSpace
            let row3Punct = keyElems.first { $0.accessibilityLabel == "顿号和标点" }!.accessibilityFrameInContainerSpace
            let row3Emoji = keyElems.first { $0.accessibilityLabel == "表情" }!.accessibilityFrameInContainerSpace

            expectNear(enter.minY, row2Left.minY, "[\(desc)] Enter top aligns with row 2")
            expectNear(enter.maxY, row3Punct.maxY, "[\(desc)] Enter bottom aligns with row 3")
            expect(enter.height > row2Left.height * 1.9, "[\(desc)] Enter spans 2 rows vertically")
            expect(row3Punct.maxX < enter.minX - 1, "[\(desc)] row 3 rightmost key does not overlap Enter")
            // The three kana keys keep their exact columns with or without the globe key!
            expectNear(row3Dakuten.minX, row2Ma.minX, "[\(desc)] ゛゜小 aligns with ま行")
            expectNear(row3Dakuten.width, row2Ma.width, "[\(desc)] ゛゜小 keeps width of ま行")
            expectNear(row3Wa.minX, row2Ya.minX, "[\(desc)] わ aligns with や行")
            expectNear(row3Wa.width, row2Ya.width, "[\(desc)] わ keeps width of や行")
            expectNear(row3Punct.minX, row2Ra.minX, "[\(desc)] 、 aligns with ら行")
            expectNear(row3Punct.width, row2Ra.width, "[\(desc)] 、 keeps width of ら行")
            if showGlobe {
                guard let globeElem = keyElems.first(where: { $0.accessibilityIdentifier == "keytao-key-keyboardpicker" }) else {
                    fail("[\(desc)] expected globe key")
                }
                expect(globeElem.accessibilityLabel == "切换键盘", "[\(desc)] globe key accessibilityLabel must be 切换键盘")
                let globe = globeElem.accessibilityFrameInContainerSpace
                expectNear(globe.minX, row2Left.minX, "[\(desc)] globe left edge aligns with 英")
                expectNear(row3Emoji.maxX, row2Left.maxX, "[\(desc)] globe+emoji right edge aligns with 英")
                expect(globe.maxX < row3Emoji.minX - 0.5, "[\(desc)] globe and emoji have a clean gap")
            } else {
                expectNear(row3Emoji.minX, row2Left.minX, "[\(desc)] row 3 col 0 aligns under row 2 col 0")
                expectNear(row3Emoji.width, row2Left.width, "[\(desc)] row 3 col 0 matches width of row 2 col 0")
            }
            // No two keys in the entire layout may overlap!
            for i in 0..<keyElems.count {
                for j in (i + 1)..<keyElems.count {
                    let a = keyElems[i].accessibilityFrameInContainerSpace.insetBy(dx: 0.5, dy: 0.5)
                    let b = keyElems[j].accessibilityFrameInContainerSpace.insetBy(dx: 0.5, dy: 0.5)
                    expect(!a.intersects(b),
                           "[\(desc)] keys '\(keyElems[i].accessibilityLabel ?? "")' and '\(keyElems[j].accessibilityLabel ?? "")' overlap: \(a) vs \(b)")
                }
            }
        }

        // Japanese 12-key flick direction, diagonal main direction, short slip, preview bubble, long-press 5 alternates, two-thumb rollover.
        do {
            let spy = SpyDelegate()
            let v = KeyTaoIOSKeyboardView(engine: engine, config: jp12Cfg, theme: theme, state: .empty)
            v.delegate = spy
            v.frame = CGRect(x: 0, y: 0, width: 390, height: jp12Cfg.keyboardHeightDp + jp12Cfg.candidateBarHeightDp)
            v.layoutSubviews()
            let keyElems = (v.accessibilityElements ?? [])
                .compactMap { $0 as? UIAccessibilityElement }
                .filter { $0.accessibilityTraits.contains(.keyboardKey) }
            func centerOf(_ a11yLabel: String) -> CGPoint {
                let r = keyElems.first { $0.accessibilityLabel == a11yLabel }!.accessibilityFrameInContainerSpace
                return CGPoint(x: r.midX, y: r.midY)
            }
            let aRect = keyElems.first { $0.accessibilityLabel == "あ行" }!.accessibilityFrameInContainerSpace
            let aCenter = CGPoint(x: aRect.midX, y: aRect.midY)
            let kaCenter = centerOf("か行")

            func flick(_ start: CGPoint, dx: CGFloat, dy: CGFloat, expectedPreview: String, expectedCode: String, desc: String) {
                spy.triggeredCommands.removeAll()
                let tok = NSObject()
                let id = ObjectIdentifier(tok)
                v.touchDownForTesting(id: id, at: start, timestamp: 1.0)
                if dx != 0 || dy != 0 {
                    v.touchMoveForTesting(id: id, at: CGPoint(x: start.x + dx, y: start.y + dy))
                }
                let preview = v.previewTextForTesting(id: id)
                expect(preview == expectedPreview, "[\(desc)] preview expected '\(expectedPreview)', got '\(preview ?? "nil")'")
                v.touchUpForTesting(id: id, at: CGPoint(x: start.x + dx, y: start.y + dy), timestamp: 1.05)
                expect(spy.triggeredCommands.last == KeyTaoKeyCommand(type: KeyTaoCommandType.rimeInput, value: expectedCode, fallbackValue: expectedCode == "a" ? "a" : nil),
                       "[\(desc)] expected rimeInput(\(expectedCode)), got \(String(describing: spy.triggeredCommands.last))")
            }

            flick(aCenter, dx: 0, dy: 0, expectedPreview: "あ", expectedCode: "a", desc: "tap あ")
            flick(aCenter, dx: -42, dy: 0, expectedPreview: "い", expectedCode: "b", desc: "left い")
            flick(aCenter, dx: 0, dy: -42, expectedPreview: "う", expectedCode: "c", desc: "up う")
            flick(aCenter, dx: 42, dy: 0, expectedPreview: "え", expectedCode: "d", desc: "right え")
            flick(aCenter, dx: 0, dy: 42, expectedPreview: "お", expectedCode: "e", desc: "down お")
            // Diagonal: main direction wins
            flick(aCenter, dx: -46, dy: -36, expectedPreview: "い", expectedCode: "b", desc: "diagonal left>up -> い")
            flick(aCenter, dx: -36, dy: -46, expectedPreview: "う", expectedCode: "c", desc: "diagonal up>left -> う")
            // Short slip even starting near the left edge of the key stays a tap (never dropped)
            let aNearLeftEdge = CGPoint(x: aRect.minX + 3, y: aRect.midY)
            flick(aNearLeftEdge, dx: -16, dy: 6, expectedPreview: "あ", expectedCode: "a", desc: "short slip across left edge stays tap")

            // Long press shows all 5 kana alternates and commits the dragged selection
            spy.triggeredCommands.removeAll()
            let lpTok = NSObject()
            let lpId = ObjectIdentifier(lpTok)
            v.touchDownForTesting(id: lpId, at: aCenter, timestamp: 2.0)
            v.triggerLongPressForTesting(id: lpId)
            expect(v.alternateLabelsForTesting(id: lpId) == ["あ", "い", "う", "え", "お"],
                   "long press on あ exposes all 5 kana alternates, got \(String(describing: v.alternateLabelsForTesting(id: lpId)))")
            v.touchUpForTesting(id: lpId, at: aCenter, timestamp: 2.4)
            expect(spy.triggeredCommands.last?.type == KeyTaoCommandType.rimeInput && spy.triggeredCommands.last?.value == "a",
                   "releasing long-press alternate panel commits selected kana")

            // Two-thumb fast overlapping typing loses nothing (both release orders + tap+flick)
            spy.triggeredCommands.removeAll()
            let t1 = NSObject(); let id1 = ObjectIdentifier(t1)
            let t2 = NSObject(); let id2 = ObjectIdentifier(t2)
            v.touchDownForTesting(id: id1, at: aCenter, timestamp: 3.0)
            v.touchDownForTesting(id: id2, at: kaCenter, timestamp: 3.02)
            v.touchMoveForTesting(id: id1, at: CGPoint(x: aCenter.x - 42, y: aCenter.y))
            v.touchUpForTesting(id: id1, at: CGPoint(x: aCenter.x - 42, y: aCenter.y), timestamp: 3.05)
            v.touchMoveForTesting(id: id2, at: CGPoint(x: kaCenter.x, y: kaCenter.y + 42))
            v.touchUpForTesting(id: id2, at: CGPoint(x: kaCenter.x, y: kaCenter.y + 42), timestamp: 3.08)
            expect(spy.triggeredCommands.map(\.value) == ["b", "k"],
                   "two-thumb rollover commits both flicks (い then こ), got \(spy.triggeredCommands)")

            // Reverse release order: second thumb lifts before first thumb
            spy.triggeredCommands.removeAll()
            let r1 = NSObject(); let rid1 = ObjectIdentifier(r1)
            let r2 = NSObject(); let rid2 = ObjectIdentifier(r2)
            v.touchDownForTesting(id: rid1, at: aCenter, timestamp: 3.2)
            v.touchDownForTesting(id: rid2, at: kaCenter, timestamp: 3.22)
            v.touchMoveForTesting(id: rid2, at: CGPoint(x: kaCenter.x, y: kaCenter.y - 44))
            v.touchUpForTesting(id: rid2, at: CGPoint(x: kaCenter.x, y: kaCenter.y - 44), timestamp: 3.25)
            v.touchMoveForTesting(id: rid1, at: CGPoint(x: aCenter.x + 44, y: aCenter.y))
            v.touchUpForTesting(id: rid1, at: CGPoint(x: aCenter.x + 44, y: aCenter.y), timestamp: 3.28)
            expect(spy.triggeredCommands.map(\.value) == ["i", "d"],
                   "two-thumb reverse release commits く then え, got \(spy.triggeredCommands)")

            // Two-thumb tap + flick
            spy.triggeredCommands.removeAll()
            let saCenter = centerOf("さ行")
            let tf1 = NSObject(); let tfid1 = ObjectIdentifier(tf1)
            let tf2 = NSObject(); let tfid2 = ObjectIdentifier(tf2)
            v.touchDownForTesting(id: tfid1, at: aCenter, timestamp: 3.4)
            v.touchDownForTesting(id: tfid2, at: saCenter, timestamp: 3.41)
            v.touchUpForTesting(id: tfid1, at: aCenter, timestamp: 3.43)
            v.touchMoveForTesting(id: tfid2, at: CGPoint(x: saCenter.x - 42, y: saCenter.y))
            v.touchUpForTesting(id: tfid2, at: CGPoint(x: saCenter.x - 42, y: saCenter.y), timestamp: 3.46)
            expect(spy.triggeredCommands.map(\.value) == ["a", "m"],
                   "two-thumb tap+flick commits あ then し, got \(spy.triggeredCommands)")

            // Swipe that starts on one key and ends on another key belongs to the origin key (no retarget on 12-key)
            let taCenter = centerOf("た行")
            let maCenter = centerOf("ま行")
            func crossKeySwipe(_ start: CGPoint, _ end: CGPoint, expectedCode: String, desc: String) {
                spy.triggeredCommands.removeAll()
                let tok = NSObject()
                let id = ObjectIdentifier(tok)
                v.touchDownForTesting(id: id, at: start, timestamp: 3.5)
                v.touchMoveForTesting(id: id, at: end)
                v.touchUpForTesting(id: id, at: end, timestamp: 3.55)
                expect(spy.triggeredCommands.last == KeyTaoKeyCommand(type: KeyTaoCommandType.rimeInput, value: expectedCode, fallbackValue: nil),
                       "[\(desc)] expected rimeInput(\(expectedCode)), got \(String(describing: spy.triggeredCommands.last))")
            }
            crossKeySwipe(aCenter, kaCenter, expectedCode: "d", desc: "swipe あ -> か commits え")
            crossKeySwipe(aCenter, saCenter, expectedCode: "d", desc: "swipe あ -> さ commits え")
            crossKeySwipe(aCenter, taCenter, expectedCode: "e", desc: "swipe あ -> た commits お")
            crossKeySwipe(aCenter, maCenter, expectedCode: "e", desc: "swipe あ -> ま commits お")
            crossKeySwipe(taCenter, aCenter, expectedCode: "s", desc: "swipe た -> あ commits つ")
            crossKeySwipe(kaCenter, aCenter, expectedCode: "g", desc: "swipe か -> あ commits き")

            // Swipe that turns mid-gesture updates preview and commits final direction (or returns to tap)
            do {
                spy.triggeredCommands.removeAll()
                let tok = NSObject(); let id = ObjectIdentifier(tok)
                v.touchDownForTesting(id: id, at: aCenter, timestamp: 3.6)
                v.touchMoveForTesting(id: id, at: CGPoint(x: aCenter.x - 46, y: aCenter.y))
                expect(v.previewTextForTesting(id: id) == "い", "turn step 1: left previews い")
                v.touchMoveForTesting(id: id, at: CGPoint(x: aCenter.x - 10, y: aCenter.y - 48))
                expect(v.previewTextForTesting(id: id) == "う", "turn step 2: curve up previews う")
                v.touchMoveForTesting(id: id, at: CGPoint(x: aCenter.x + 48, y: aCenter.y - 10))
                expect(v.previewTextForTesting(id: id) == "え", "turn step 3: turn right previews え")
                v.touchUpForTesting(id: id, at: CGPoint(x: aCenter.x + 48, y: aCenter.y - 10), timestamp: 3.68)
                expect(spy.triggeredCommands.last?.value == "d", "turning swipe commits final direction え (d)")

                spy.triggeredCommands.removeAll()
                let tok2 = NSObject(); let id2 = ObjectIdentifier(tok2)
                v.touchDownForTesting(id: id2, at: aCenter, timestamp: 3.7)
                v.touchMoveForTesting(id: id2, at: CGPoint(x: aCenter.x, y: aCenter.y + 46))
                expect(v.previewTextForTesting(id: id2) == "お", "turn-back step 1: down previews お")
                v.touchMoveForTesting(id: id2, at: CGPoint(x: aCenter.x + 4, y: aCenter.y - 3))
                expect(v.previewTextForTesting(id: id2) == "あ", "turn-back step 2: return to center previews あ")
                v.touchUpForTesting(id: id2, at: CGPoint(x: aCenter.x + 4, y: aCenter.y - 3), timestamp: 3.75)
                expect(spy.triggeredCommands.last?.value == "a", "turning back to center commits tap あ (a)")
            }

            // A slip of a few points in any direction stays a tap (both from center and near edges)
            for (dx, dy) in [(4, 0), (-5, 0), (0, 6), (0, -6), (8, -8), (-10, 9)] as [(CGFloat, CGFloat)] {
                flick(aCenter, dx: dx, dy: dy, expectedPreview: "あ", expectedCode: "a",
                      desc: "small slip (\(dx),\(dy)) stays tap")
            }
            let aNearRightEdge = CGPoint(x: aRect.maxX - 3, y: aRect.midY)
            flick(aNearRightEdge, dx: 14, dy: -5, expectedPreview: "あ", expectedCode: "a",
                  desc: "short slip across right edge stays tap")

            // Cancelled touches: mid-tap, mid-flick, open alternate panel, and cancelling one of two thumbs
            do {
                spy.triggeredCommands.removeAll()
                let c1 = NSObject(); let cid1 = ObjectIdentifier(c1)
                v.touchDownForTesting(id: cid1, at: aCenter, timestamp: 3.8)
                v.touchCancelForTesting(id: cid1)
                expect(spy.triggeredCommands.isEmpty && !v.hasActiveKeyTouchForTesting,
                       "cancelled tap commits nothing and clears active touch")
                expect(v.feedbackOverlayViewForTesting.isHidden, "cancelled tap hides preview overlay")

                let c2 = NSObject(); let cid2 = ObjectIdentifier(c2)
                v.touchDownForTesting(id: cid2, at: aCenter, timestamp: 3.82)
                v.touchMoveForTesting(id: cid2, at: CGPoint(x: aCenter.x - 46, y: aCenter.y))
                expect(v.previewTextForTesting(id: cid2) == "い", "flick active before cancel")
                v.touchCancelForTesting(id: cid2)
                expect(spy.triggeredCommands.isEmpty && !v.hasActiveKeyTouchForTesting,
                       "cancelled flick commits nothing and clears active touch")
                expect(v.feedbackOverlayViewForTesting.isHidden, "cancelled flick hides preview overlay")

                let c3 = NSObject(); let cid3 = ObjectIdentifier(c3)
                v.touchDownForTesting(id: cid3, at: aCenter, timestamp: 3.84)
                v.triggerLongPressForTesting(id: cid3)
                expect(v.alternatePanelRectForTesting(id: cid3) != nil, "alternate panel open before cancel")
                v.touchCancelForTesting(id: cid3)
                expect(spy.triggeredCommands.isEmpty && !v.hasActiveKeyTouchForTesting,
                       "cancelled long-press panel commits nothing")
                expect(v.feedbackOverlayViewForTesting.isHidden, "cancelled long-press panel hides overlay")

                // Cancel thumb 1 while thumb 2 keeps typing
                let ct1 = NSObject(); let ctid1 = ObjectIdentifier(ct1)
                let ct2 = NSObject(); let ctid2 = ObjectIdentifier(ct2)
                v.touchDownForTesting(id: ctid1, at: aCenter, timestamp: 3.86)
                v.touchDownForTesting(id: ctid2, at: kaCenter, timestamp: 3.87)
                v.touchCancelForTesting(id: ctid1)
                v.touchMoveForTesting(id: ctid2, at: CGPoint(x: kaCenter.x, y: kaCenter.y - 44))
                v.touchUpForTesting(id: ctid2, at: CGPoint(x: kaCenter.x, y: kaCenter.y - 44), timestamp: 3.90)
                expect(spy.triggeredCommands.map(\.value) == ["i"],
                       "cancelling thumb 1 leaves thumb 2 intact to commit く (i), got \(spy.triggeredCommands)")
            }

            // Overlay z-order & tap ownership: long-press panel and preview bubble cover dismissKeyboardButton
            // AND left-edge toolbar buttons; a tap on that place belongs to the panel.
            do {
                spy.triggeredCommands.removeAll()
                let ov = KeyTaoIOSKeyboardView(engine: engine, config: jp12Cfg, theme: theme, state: .empty)
                ov.delegate = spy
                ov.frame = CGRect(x: 0, y: 0, width: 390, height: jp12Cfg.keyboardHeightDp + jp12Cfg.candidateBarHeightDp)
                ov.layoutSubviews()
                let ovElems = (ov.accessibilityElements ?? [])
                    .compactMap { $0 as? UIAccessibilityElement }
                    .filter { $0.accessibilityTraits.contains(.keyboardKey) }
                let ovARect = ovElems.first { $0.accessibilityLabel == "あ行" }!.accessibilityFrameInContainerSpace
                let ovSaRect = ovElems.first { $0.accessibilityLabel == "さ行" }!.accessibilityFrameInContainerSpace

                let lp = NSObject(); let lpID = ObjectIdentifier(lp)
                ov.touchDownForTesting(id: lpID, at: CGPoint(x: ovARect.midX, y: ovARect.midY), timestamp: 4.1)
                ov.triggerLongPressForTesting(id: lpID)
                guard let panelRect = ov.alternatePanelRectForTesting(id: lpID) else {
                    fail("expected open alternate panel for あ")
                }
                let overlayIdx = ov.subviews.firstIndex(of: ov.feedbackOverlayViewForTesting)!
                let dismissIdx = ov.subviews.firstIndex(of: ov.dismissKeyboardButtonForTesting)!
                expect(overlayIdx > dismissIdx && !ov.feedbackOverlayViewForTesting.isHidden,
                       "feedback overlay sits above dismissKeyboardButton and is visible")
                let dismissFrame = ov.dismissKeyboardButtonForTesting.frame
                expect(panelRect.intersects(dismissFrame),
                       "5-kana panel overlaps right-edge dismiss button (\(panelRect) vs \(dismissFrame))")
                let rightOverlap = panelRect.intersection(dismissFrame)
                let rightTap = CGPoint(x: rightOverlap.midX, y: rightOverlap.midY)
                expect(ov.hitTest(rightTap, with: nil) === ov,
                       "hitTest on panel over dismiss button must return keyboard view, not dismissKeyboardButton")
                ov.tapForTesting(at: rightTap, timestamp: 4.2)
                expect(spy.triggeredCommands.last?.type == KeyTaoCommandType.rimeInput && spy.triggeredCommands.last?.value == "e",
                       "tapping お over dismiss button commits お (e), got \(String(describing: spy.triggeredCommands.last))")
                expect(!spy.triggeredCommands.contains { $0.type == KeyTaoCommandType.dismissKeyboard },
                       "tapping panel over dismiss button must NOT dismiss keyboard")
                expect(ov.feedbackOverlayViewForTesting.isHidden, "tapping panel closes overlay")
                // Lifting original finger after panel tap must not double-commit
                let countAfterTap = spy.triggeredCommands.count
                ov.touchUpForTesting(id: lpID, at: CGPoint(x: ovARect.midX, y: ovARect.midY), timestamp: 4.3)
                expect(spy.triggeredCommands.count == countAfterTap,
                       "lifting original long-press finger after panel tap must not double-commit")

                // Left-edge overlap: tapping あ over left toolbar button (⊞ Rime) commits あ and does NOT open Rime panel
                spy.triggeredCommands.removeAll()
                let lpLeft = NSObject(); let lpLeftID = ObjectIdentifier(lpLeft)
                ov.touchDownForTesting(id: lpLeftID, at: CGPoint(x: ovARect.midX, y: ovARect.midY), timestamp: 4.4)
                ov.triggerLongPressForTesting(id: lpLeftID)
                let leftPanelRect = ov.alternatePanelRectForTesting(id: lpLeftID)!
                let leftTap = CGPoint(x: leftPanelRect.minX + 12, y: leftPanelRect.midY)
                expect(ov.hitTest(leftTap, with: nil) === ov, "hitTest on panel at left edge returns keyboard view")
                ov.tapForTesting(at: leftTap, timestamp: 4.5)
                expect(spy.triggeredCommands.last?.type == KeyTaoCommandType.rimeInput && spy.triggeredCommands.last?.value == "a",
                       "tapping あ over left toolbar button commits あ (a), got \(String(describing: spy.triggeredCommands.last))")
                expect(!ov.isRimeMenuOpen, "tapping panel at left edge must NOT open Rime panel")
                ov.touchUpForTesting(id: lpLeftID, at: CGPoint(x: ovARect.midX, y: ovARect.midY), timestamp: 4.6)

                // Preview bubble also renders in topmost feedback overlay above dismissKeyboardButton
                let prevTok = NSObject(); let prevID = ObjectIdentifier(prevTok)
                ov.touchDownForTesting(id: prevID, at: CGPoint(x: ovSaRect.midX, y: ovSaRect.midY), timestamp: 4.7)
                expect(ov.previewRectForTesting(id: prevID) != nil && !ov.feedbackOverlayViewForTesting.isHidden,
                       "preview bubble renders in topmost feedback overlay")
                ov.touchUpForTesting(id: prevID, at: CGPoint(x: ovSaRect.midX, y: ovSaRect.midY), timestamp: 4.75)
                expect(ov.feedbackOverlayViewForTesting.isHidden, "preview bubble hides overlay on release")

                // Hosted inside KeyTaoResizableKeyboardContainerView with a sibling (cloudBar): overlay stays on top & hitTest returns keyboard view
                let host = KeyTaoResizableKeyboardContainerView(frame: CGRect(x: 0, y: 0, width: 390, height: ov.frame.height))
                let siblingBar = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 50))
                host.addSubview(ov)
                host.addSubview(siblingBar)
                ov.attachFeedbackOverlay(to: host)
                host.hitTestOverride = { [weak ov, weak host] pt in
                    guard let ov, let host else { return nil }
                    let local = ov.convert(pt, from: host)
                    return ov.openAlternatePanelContains(local) ? ov : nil
                }
                let lpHost = NSObject(); let lpHostID = ObjectIdentifier(lpHost)
                ov.touchDownForTesting(id: lpHostID, at: CGPoint(x: ovARect.midX, y: ovARect.midY), timestamp: 4.8)
                ov.triggerLongPressForTesting(id: lpHostID)
                let hostOverlayIdx = host.subviews.firstIndex(of: ov.feedbackOverlayViewForTesting)!
                let siblingIdx = host.subviews.firstIndex(of: siblingBar)!
                expect(hostOverlayIdx > siblingIdx, "host-attached feedback overlay sits above sibling cloudBar")
                expect(host.hitTest(rightTap, with: nil) === ov, "host hitTest over open panel returns keyboard view, not sibling cloudBar")
                ov.touchCancelForTesting(id: lpHostID)
            }

            // Function key colors from shared theme functionCommands: 重输 (stroke & pinyin9) and globe (🌐)
            do {
                let funcBg = theme.mobile.keyboard.keyTypes["function"]?.background ?? theme.mobile.keyboard.key.background
                let charBg = theme.mobile.keyboard.keyTypes["character"]?.background ?? theme.mobile.keyboard.key.background
                expect(funcBg != charBg, "test theme must distinguish function and character key backgrounds")

                for (cfg, sampleChar, name) in [
                    (strokeCfg, "一", "stroke"),
                    (pinyin9Cfg, "ABC", "pinyin9"),
                ] {
                    let kv = KeyTaoIOSKeyboardView(engine: engine, config: cfg, theme: theme, state: .empty)
                    kv.frame = CGRect(x: 0, y: 0, width: 390, height: cfg.keyboardHeightDp + cfg.candidateBarHeightDp)
                    kv.layoutSubviews()
                    let resetBg = kv.resolvedKeyBackgroundForTesting(label: "重输")
                    let bsBg = kv.resolvedKeyBackgroundForTesting(label: "⌫")
                    let letterBg = kv.resolvedKeyBackgroundForTesting(label: sampleChar)
                    expect(resetBg == funcBg && resetBg == bsBg,
                           "[\(name)] 重输 must have function key background (got \(String(describing: resetBg)), expected \(funcBg))")
                    expect(resetBg != letterBg, "[\(name)] 重输 must differ from letter key \(sampleChar)")
                }

                let globeView = KeyTaoIOSKeyboardView(engine: engine, config: jp12Cfg, theme: theme, state: .empty)
                globeView.updateInputModeSwitchKey(visible: true)
                globeView.frame = CGRect(x: 0, y: 0, width: 390, height: jp12Cfg.keyboardHeightDp + jp12Cfg.candidateBarHeightDp)
                globeView.layoutSubviews()
                let globeBg = globeView.resolvedKeyBackgroundForTesting(label: "🌐")
                let emojiBg = globeView.resolvedKeyBackgroundForTesting(label: "☺")
                let kanaBg = globeView.resolvedKeyBackgroundForTesting(label: "あ")
                expect(globeBg == funcBg && globeBg == emojiBg,
                       "globe key 🌐 must have function key background (got \(String(describing: globeBg)), expected \(funcBg))")
                expect(globeBg != kanaBg, "globe key 🌐 must differ from kana key あ")
            }

            // Backspace, space, enter keys dispatch expected commands
            for (a11y, expectedType) in [("删除", KeyTaoCommandType.backspace), ("空格", KeyTaoCommandType.space), ("换行", KeyTaoCommandType.enter)] {
                spy.triggeredCommands.removeAll()
                let pt = centerOf(a11y)
                v.tapForTesting(at: pt, timestamp: 4.0)
                expect(spy.triggeredCommands.contains { $0.type == expectedType },
                       "tapping \(a11y) dispatches \(expectedType), got \(spy.triggeredCommands)")
            }

            // English mode shows standard 26 keys and turning it off returns to Japanese 12-key
            var enState = KeyTaoImeState.empty
            enState.asciiMode = true
            v.update(state: enState)
            v.layoutSubviews()
            let enKeyLabels = Set((v.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
                .filter { $0.accessibilityTraits.contains(.keyboardKey) }.compactMap(\.accessibilityLabel))
            expect(enKeyLabels.contains("q") && enKeyLabels.contains("p") && !enKeyLabels.contains("あ行"),
                   "English mode shows standard 26 keys")
            enState.asciiMode = false
            v.update(state: enState)
            v.layoutSubviews()
            let backLabels = Set((v.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
                .filter { $0.accessibilityTraits.contains(.keyboardKey) }.compactMap(\.accessibilityLabel))
            expect(backLabels.contains("あ行") && backLabels.contains("顿号和标点"),
                   "leaving English mode returns to Japanese 12-key variant")
        }

        // Japanese 26-key: '-' gives ー (rimeInput("-")) in Japanese mode; sideways slide retargets between letters.
        do {
            let spy = SpyDelegate()
            let v = KeyTaoIOSKeyboardView(engine: engine, config: jp26Cfg, theme: theme, state: .empty)
            v.delegate = spy
            v.frame = CGRect(x: 0, y: 0, width: 390, height: jp26Cfg.keyboardHeightDp + jp26Cfg.candidateBarHeightDp)
            v.layoutSubviews()
            let jp26Elems = (v.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
                .filter { $0.accessibilityTraits.contains(.keyboardKey) }
            let dashElem = jp26Elems.first { $0.accessibilityLabel == "长音符号" }!
            let dashCenter = CGPoint(x: dashElem.accessibilityFrameInContainerSpace.midX, y: dashElem.accessibilityFrameInContainerSpace.midY)
            v.tapForTesting(at: dashCenter, timestamp: 5.0)
            expect(spy.triggeredCommands.last == KeyTaoKeyCommand(type: KeyTaoCommandType.rimeInput, value: "-", fallbackValue: "-"),
                   "26-key ー dispatches rimeInput('-') in Japanese mode, got \(String(describing: spy.triggeredCommands.last))")

            // On 26-key (non-4-way), sliding sideways from 'a' onto 's' retargets to 's'
            spy.triggeredCommands.removeAll()
            let aKeyRect = jp26Elems.first { $0.accessibilityLabel == "a" }!.accessibilityFrameInContainerSpace
            let sKeyRect = jp26Elems.first { $0.accessibilityLabel == "s" }!.accessibilityFrameInContainerSpace
            let tok = NSObject(); let id = ObjectIdentifier(tok)
            v.touchDownForTesting(id: id, at: CGPoint(x: aKeyRect.midX, y: aKeyRect.midY), timestamp: 5.1)
            v.touchMoveForTesting(id: id, at: CGPoint(x: sKeyRect.midX, y: sKeyRect.midY))
            v.touchUpForTesting(id: id, at: CGPoint(x: sKeyRect.midX, y: sKeyRect.midY), timestamp: 5.15)
            expect(spy.triggeredCommands.last?.value == "s",
                   "26-key sideways slide from a onto s retargets to s, got \(String(describing: spy.triggeredCommands.last))")
        }

        // Verify EVERY key code & accessibilityLabel of 注音, 笔画, 日语 (12-key & 26-key) against the YAML files!
        func verifyYamlCodes(yamlFile: String, cfg: KeyTaoIOSImeConfig, variantSection: Bool = false) throws {
            let raw = try String(contentsOf: keyboardsDir.appendingPathComponent(yamlFile), encoding: .utf8)
            let slice: String
            if let range = raw.range(of: "\nvariants:") {
                slice = variantSection ? String(raw[range.upperBound...]) : String(raw[..<range.lowerBound])
            } else {
                slice = raw
            }
            // Extract every inline key object `{ label: ... }` line from the YAML rows section.
            let lines = slice.split(separator: "\n").map(String.init).filter { $0.contains("{ label:") }
            let flatKeys = cfg.rows.flatMap { $0 }
            expect(lines.count == flatKeys.count,
                   "\(yamlFile) (variant=\(variantSection)) key count mismatch: YAML \(lines.count) vs decoded \(flatKeys.count)")
            func firstMatch(_ pattern: String, in line: String) -> String? {
                guard let regex = try? NSRegularExpression(pattern: pattern),
                      let m = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                      let r = Range(m.range(at: 1), in: line) else { return nil }
                return String(line[r]).replacingOccurrences(of: "\\\"", with: "\"")
            }
            for (idx, line) in lines.enumerated() {
                let k = flatKeys[idx]
                if let expectedLabel = firstMatch(#"\{ label: "((?:[^"\\]|\\.)*)""#, in: line) {
                    expect(k.label == expectedLabel, "\(yamlFile)[\(idx)] label expected '\(expectedLabel)', got '\(k.label)'")
                }
                if let expectedA11y = firstMatch(#"accessibilityLabel: "((?:[^"\\]|\\.)*)""#, in: line) {
                    expect(k.accessibilityLabel == expectedA11y,
                           "\(yamlFile)[\(idx)] accessibilityLabel expected '\(expectedA11y)', got '\(k.accessibilityLabel ?? "nil")'")
                }
                if let expectedRime = firstMatch(#"(?<!alternates.*)\brimeValue: "((?:[^"\\]|\\.)*)""#, in: line) {
                    expect(k.rimeValue == expectedRime,
                           "\(yamlFile)[\(idx)] (\(k.label)) rimeValue expected '\(expectedRime)', got '\(k.rimeValue ?? "nil")'")
                }
                for (dirName, actualCmd) in [
                    ("swipeLeft", k.swipeLeft),
                    ("swipeUp", k.swipeUp),
                    ("swipeRight", k.swipeRight),
                    ("swipeDown", k.swipeDown),
                ] {
                    if let expectedVal = firstMatch(dirName + #": \{ type: [a-zA-Z]+, value: "((?:[^"\\]|\\.)*)""#, in: line) {
                        expect(actualCmd?.value == expectedVal,
                               "\(yamlFile)[\(idx)] (\(k.label)) \(dirName) expected '\(expectedVal)', got '\(actualCmd?.value ?? "nil")'")
                    }
                }
            }
            // Verify VoiceOver exposes every authored accessibilityLabel on the rendered view.
            let v = KeyTaoIOSKeyboardView(engine: engine, config: cfg, theme: theme, state: .empty)
            v.frame = CGRect(x: 0, y: 0, width: 390, height: cfg.keyboardHeightDp + cfg.candidateBarHeightDp)
            v.layoutSubviews()
            let voLabels = Set((v.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
                .filter { $0.accessibilityTraits.contains(.keyboardKey) }.compactMap(\.accessibilityLabel))
            for k in flatKeys {
                if let a11y = k.accessibilityLabel, !a11y.isEmpty {
                    expect(voLabels.contains(a11y),
                           "\(yamlFile) VoiceOver missing accessibilityLabel '\(a11y)' for key '\(k.label)'")
                }
            }
        }

        try verifyYamlCodes(yamlFile: "bopomofo.yaml", cfg: bopoCfg)
        try verifyYamlCodes(yamlFile: "stroke.yaml", cfg: strokeCfg)
        try verifyYamlCodes(yamlFile: "japanese.yaml", cfg: jp12Cfg, variantSection: false)
        try verifyYamlCodes(yamlFile: "japanese.yaml", cfg: jp26Cfg, variantSection: true)

        // Fault 3: view notifies controller after every rebuild of key rects (mode, layer, panel, keyboard change).
        do {
            let spy = SpyDelegate()
            var enState = KeyTaoImeState.empty
            enState.asciiMode = true
            let zhState = KeyTaoImeState.empty
            var testJp12 = jp12Cfg
            testJp12.customRows["symbols_emoji_face"] = [
                [
                    KeyTaoKeySpec(label: "表情", action: KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: "symbols_emoji_face", fallbackValue: nil)),
                    KeyTaoKeySpec(label: "手势", action: KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: "symbols_emoji_hand", fallbackValue: nil)),
                ],
                [KeyTaoKeySpec(label: "😀", value: "😀", action: .directInput("😀"))],
                [KeyTaoKeySpec(label: "返回", action: KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: "back", fallbackValue: nil))],
            ]
            let v = KeyTaoIOSKeyboardView(engine: engine, config: testJp12, theme: theme, state: enState)
            v.delegate = spy
            v.updateInputModeSwitchKey(visible: true)
            v.frame = CGRect(x: 0, y: 0, width: 390, height: testJp12.keyboardHeightDp + testJp12.candidateBarHeightDp)
            v.layoutSubviews()
            guard let enGlobe = spy.interactiveRectsUpdateFrames.last ?? nil else {
                fail("expected globe frame notification on English 26-key")
            }

            // Mode switch: English 26-key -> Japanese 12-key narrows the globe key.
            spy.interactiveRectsUpdateFrames.removeAll()
            v.update(state: zhState)
            expect(!spy.interactiveRectsUpdateFrames.isEmpty, "mode change notifies controller")
            guard let jp12Globe = spy.interactiveRectsUpdateFrames.last ?? nil else {
                fail("expected narrowed globe frame on Japanese 12-key")
            }
            expect(jp12Globe.width < enGlobe.width - 5, "Japanese 12-key globe (\(jp12Globe.width)) is narrower than English 26-key (\(enGlobe.width))")

            // Panel open hides globe; switching keyboard while panel is open keeps it hidden; closing restores it.
            let rimeBtn = (v.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
                .first { ($0.accessibilityIdentifier ?? "").contains("rime") || $0.accessibilityLabel == "Rime" }!
            spy.interactiveRectsUpdateFrames.removeAll()
            expect(rimeBtn.accessibilityActivate(), "open options panel")
            expect(!spy.interactiveRectsUpdateFrames.isEmpty && (spy.interactiveRectsUpdateFrames.last ?? nil) == nil,
                   "opening options panel hides globe overlay")
            spy.interactiveRectsUpdateFrames.removeAll()
            v.update(config: jp26Cfg)
            expect(!spy.interactiveRectsUpdateFrames.isEmpty && (spy.interactiveRectsUpdateFrames.last ?? nil) == nil,
                   "keyboard switch while panel is open keeps globe overlay hidden")
            let closeRimeBtn = (v.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }
                .first { ($0.accessibilityIdentifier ?? "").contains("rime") || $0.accessibilityLabel == "Rime" }!
            spy.interactiveRectsUpdateFrames.removeAll()
            expect(closeRimeBtn.accessibilityActivate(), "close options panel")
            expect(!spy.interactiveRectsUpdateFrames.isEmpty && (spy.interactiveRectsUpdateFrames.last ?? nil) != nil,
                   "closing options panel restores globe overlay frame")

            // Layer change: emoji browse page has no globe key.
            v.update(config: testJp12)
            spy.interactiveRectsUpdateFrames.removeAll()
            v.setLayer("symbols_emoji_face")
            expect(!spy.interactiveRectsUpdateFrames.isEmpty && (spy.interactiveRectsUpdateFrames.last ?? nil) == nil,
                   "emoji page hides globe overlay")
            spy.interactiveRectsUpdateFrames.removeAll()
            v.setLayer("letters")
            expect(!spy.interactiveRectsUpdateFrames.isEmpty && (spy.interactiveRectsUpdateFrames.last ?? nil) == jp12Globe,
                   "returning to letters restores Japanese 12-key globe frame")
        }

        // Fault 4: 4-way flick keys expose UIAccessibilityCustomActions typing via the flick path.
        do {
            let spy = SpyDelegate()
            let v = KeyTaoIOSKeyboardView(engine: engine, config: jp12Cfg, theme: theme, state: .empty)
            v.delegate = spy
            v.frame = CGRect(x: 0, y: 0, width: 390, height: jp12Cfg.keyboardHeightDp + jp12Cfg.candidateBarHeightDp)
            v.layoutSubviews()
            let keyElems = (v.accessibilityElements ?? [])
                .compactMap { $0 as? UIAccessibilityElement }
                .filter { $0.accessibilityTraits.contains(.keyboardKey) }
            let aElem = keyElems.first { $0.accessibilityLabel == "あ行" }!
            let actions = aElem.accessibilityCustomActions ?? []
            expect(actions.map(\.name) == ["い", "う", "え", "お"],
                   "あ行 exposes 4 flick custom actions in L/U/R/D order, got \(actions.map(\.name))")
            for (action, expectedCode) in zip(actions, ["b", "c", "d", "e"]) {
                spy.triggeredCommands.removeAll()
                expect(action.actionHandler?(action) == true, "custom action '\(action.name)' activates")
                expect(spy.triggeredCommands.last == KeyTaoKeyCommand(type: KeyTaoCommandType.rimeInput, value: expectedCode, fallbackValue: nil),
                       "custom action '\(action.name)' dispatches rimeInput(\(expectedCode)), got \(String(describing: spy.triggeredCommands.last))")
            }
            // Non-4-way key (浊音、半浊音、小假名) has no flick custom actions.
            let dakutenElem = keyElems.first { $0.accessibilityLabel == "浊音、半浊音、小假名" }!
            expect((dakutenElem.accessibilityCustomActions ?? []).isEmpty, "non-4-way key has no flick custom actions")
        }

        // Fault 5: overlay redraws only dirty union rects, keyboard view never mirrors setNeedsDisplay(_:)
        // or invalidates bubble rects, and fittedFont is cached across frames.
        do {
            for (width, height, device) in [(CGFloat(393), CGFloat(288), "iPhone"), (CGFloat(1024), CGFloat(330), "iPad")] {
                let spy = SpyDelegate()
                var cfg = config
                cfg.keyboardHeightDp = height - 50
                cfg.candidateBarHeightDp = 50
                cfg.keyPreviewEnabled = true
                let v = KeyTaoIOSKeyboardView(engine: engine, config: cfg, theme: theme, state: .empty)
                v.delegate = spy
                v.frame = CGRect(x: 0, y: 0, width: width, height: height)
                v.layoutSubviews()
                let keys = (v.accessibilityElements ?? [])
                    .compactMap { $0 as? UIAccessibilityElement }
                    .filter { $0.accessibilityTraits.contains(.keyboardKey) }
                let aRect = keys.first { $0.accessibilityLabel == "a" }!.accessibilityFrameInContainerSpace
                let kRect = keys.first { $0.accessibilityLabel == "k" }!.accessibilityFrameInContainerSpace

                v.recordInvalidationsForTesting = true
                // Mirrored setNeedsDisplay(_:) on keyboard view must NOT touch overlay.
                v.setNeedsDisplay(CGRect(x: 0, y: 0, width: 120, height: 40))
                expect(v.overlayInvalidatedRectsForTesting.isEmpty && v.overlayFullRedrawCountForTesting == 0,
                       "[\(device)] setNeedsDisplay(_:) on keyboard view must not mirror into overlay")

                // Single key tap: zero full redraws; keyboard invalidates key only; overlay invalidates bubble only.
                v.recordInvalidationsForTesting = true
                let t1 = NSObject(); let id1 = ObjectIdentifier(t1)
                v.touchDownForTesting(id: id1, at: CGPoint(x: aRect.midX, y: aRect.midY), timestamp: 1.0)
                let bubbleRect = v.previewRectForTesting(id: id1)!
                let kbDownArea = v.keyboardInvalidatedRectsForTesting.reduce(CGFloat(0)) { $0 + $1.width * $1.height }
                let ovDownArea = v.overlayInvalidatedRectsForTesting.reduce(CGFloat(0)) { $0 + $1.width * $1.height }
                expect(v.overlayFullRedrawCountForTesting == 0 && v.keyboardFullRedrawCountForTesting == 0,
                       "[\(device)] key DOWN triggers zero full-view redraws")
                expect(v.keyboardInvalidatedRectsForTesting.allSatisfy { $0.minY >= aRect.minY - 12 },
                       "[\(device)] keyboard view does not invalidate the bubble rect above key 'a'")
                expect(!v.overlayInvalidatedRectsForTesting.isEmpty && v.overlayInvalidatedRectsForTesting.allSatisfy { $0.contains(bubbleRect) && $0.width * $0.height < 12000 },
                       "[\(device)] overlay DOWN invalidates only bubble bounds (got \(v.overlayInvalidatedRectsForTesting))")
                expect(kbDownArea > 0 && ovDownArea > 0 && kbDownArea + ovDownArea < width * height * 0.1,
                       "[\(device)] combined key+overlay DOWN area stays well below full-view redraw")

                v.touchUpForTesting(id: id1, at: CGPoint(x: aRect.midX, y: aRect.midY), timestamp: 1.05)
                expect(v.overlayFullRedrawCountForTesting == 0 && v.keyboardFullRedrawCountForTesting == 0,
                       "[\(device)] key UP triggers zero full-view redraws")
                expect(v.feedbackOverlayViewForTesting.isHidden, "[\(device)] overlay hides on release")

                // Two-thumb rollover: release of thumb 1 while thumb 2 is held never full-redraws overlay.
                v.recordInvalidationsForTesting = true
                let r1 = NSObject(); let rid1 = ObjectIdentifier(r1)
                let r2 = NSObject(); let rid2 = ObjectIdentifier(r2)
                v.touchDownForTesting(id: rid1, at: CGPoint(x: aRect.midX, y: aRect.midY), timestamp: 2.0)
                v.touchDownForTesting(id: rid2, at: CGPoint(x: kRect.midX, y: kRect.midY), timestamp: 2.02)
                v.touchUpForTesting(id: rid1, at: CGPoint(x: aRect.midX, y: aRect.midY), timestamp: 2.05)
                v.touchUpForTesting(id: rid2, at: CGPoint(x: kRect.midX, y: kRect.midY), timestamp: 2.08)
                expect(v.overlayFullRedrawCountForTesting == 0,
                       "[\(device)] two-thumb rollover triggers zero full-view overlay redraws")
            }

            // fittedFont caches by (text, font, width, height) so repeated preview draws do 0 re-measurements.
            let sampleFont = UIFont.systemFont(ofSize: 24, weight: .regular)
            let sampleRect = CGRect(x: 0, y: 0, width: 42, height: 52)
            _ = KeyTaoIOSTextMetrics.fittedFont("゛゜小", font: sampleFont, in: sampleRect)
            let countAfterFirst = KeyTaoIOSTextMetrics.uncachedFittedFontCount
            for _ in 0..<20 {
                _ = KeyTaoIOSTextMetrics.fittedFont("゛゜小", font: sampleFont, in: sampleRect)
            }
            expect(KeyTaoIOSTextMetrics.uncachedFittedFontCount == countAfterFirst,
                   "fittedFont cache must prevent re-measuring on repeated frames")
        }

        // Fault 7: keyboard, variant or row change clears active touches/preview/panel;
        // a setting-only config reload preserves active typing touches.
        do {
            let v = KeyTaoIOSKeyboardView(engine: engine, config: jp12Cfg, theme: theme, state: .empty)
            v.frame = CGRect(x: 0, y: 0, width: 390, height: jp12Cfg.keyboardHeightDp + jp12Cfg.candidateBarHeightDp)
            v.layoutSubviews()
            let aRect = (v.accessibilityElements ?? [])
                .compactMap { $0 as? UIAccessibilityElement }
                .first { $0.accessibilityTraits.contains(.keyboardKey) && $0.accessibilityLabel == "あ行" }!
                .accessibilityFrameInContainerSpace
            let aCenter = CGPoint(x: aRect.midX, y: aRect.midY)

            // Setting-only reload preserves held preview touch.
            let tKeep = NSObject(); let keepID = ObjectIdentifier(tKeep)
            v.touchDownForTesting(id: keepID, at: aCenter, timestamp: 1.0)
            expect(v.hasActiveKeyTouchForTesting && !v.feedbackOverlayViewForTesting.isHidden, "preview active before setting reload")
            var settingsOnly = jp12Cfg
            settingsOnly.hapticsEnabled.toggle()
            settingsOnly.keyHintVisible.toggle()
            v.update(config: settingsOnly)
            expect(v.hasActiveKeyTouchForTesting && v.previewTextForTesting(id: keepID) == "あ" && !v.feedbackOverlayViewForTesting.isHidden,
                   "setting-only config reload must keep active touch and preview alive")

            // Variant switch at same keyboardHeightScale clears active touch and hides preview overlay.
            v.update(config: jp26Cfg)
            expect(!v.hasActiveKeyTouchForTesting && v.feedbackOverlayViewForTesting.isHidden,
                   "variant switch at same keyboardHeightScale must clear active touch and hide overlay")

            // Keyboard switch clears open long-press alternate panel too.
            v.update(config: jp12Cfg)
            v.layoutSubviews()
            let tPanel = NSObject(); let panelID = ObjectIdentifier(tPanel)
            v.touchDownForTesting(id: panelID, at: aCenter, timestamp: 2.0)
            v.triggerLongPressForTesting(id: panelID)
            expect(v.alternatePanelRectForTesting(id: panelID) != nil && !v.feedbackOverlayViewForTesting.isHidden,
                   "long-press panel open before keyboard switch")
            v.update(config: strokeCfg)
            expect(!v.hasActiveKeyTouchForTesting && v.alternatePanelRectForTesting(id: panelID) == nil && v.feedbackOverlayViewForTesting.isHidden,
                   "keyboard switch must clear open alternate panel and hide overlay")
        }

        // Fault 9: group: tone falls back to theme function key colors only when keyGroups.tone is absent.
        do {
            let funcBg = theme.mobile.keyboard.keyTypes["function"]?.background ?? theme.mobile.keyboard.key.background
            var noToneGroupCfg = bopoCfg
            noToneGroupCfg.keyGroups.removeValue(forKey: "tone")
            let vDefault = KeyTaoIOSKeyboardView(engine: engine, config: noToneGroupCfg, theme: theme, state: .empty)
            vDefault.frame = CGRect(x: 0, y: 0, width: 390, height: noToneGroupCfg.keyboardHeightDp + noToneGroupCfg.candidateBarHeightDp)
            vDefault.layoutSubviews()
            expect(vDefault.resolvedKeyBackgroundForTesting(label: "ˇ") == funcBg,
                   "group: tone without keyGroups.tone takes theme function key background")

            var customToneCfg = noToneGroupCfg
            let customToneBg = KeyTaoThemeColor.from(hex: "#FDE68A")!
            customToneCfg.keyGroups["tone"] = KeyTaoKeyGroup(
                light: KeyTaoKeyGroupStyle(background: "#FDE68A", foreground: nil, hintForeground: nil, borderColor: nil),
                dark: nil
            )
            let vCustom = KeyTaoIOSKeyboardView(engine: engine, config: customToneCfg, theme: theme, state: .empty)
            vCustom.frame = CGRect(x: 0, y: 0, width: 390, height: customToneCfg.keyboardHeightDp + customToneCfg.candidateBarHeightDp)
            vCustom.layoutSubviews()
            expect(vCustom.resolvedKeyBackgroundForTesting(label: "ˇ") == customToneBg,
                   "group: tone honors keyboard-defined keyGroups.tone colors")
        }

        // Theoretical note 2: non-4-way key with static topCenter slot does not use it for swipeUp preview.
        do {
            var customSlotCfg = config
            customSlotCfg.rows = [[
                KeyTaoKeySpec(
                    label: "q",
                    value: "q",
                    slots: KeyTaoKeySlots(topCenter: "注"),
                    action: .input("q"),
                    swipeUp: .input("1")
                ),
            ]]
            let vSlot = KeyTaoIOSKeyboardView(engine: engine, config: customSlotCfg, theme: theme, state: .empty)
            vSlot.frame = CGRect(x: 0, y: 0, width: 390, height: customSlotCfg.keyboardHeightDp + customSlotCfg.candidateBarHeightDp)
            vSlot.layoutSubviews()
            let qRect = (vSlot.accessibilityElements ?? [])
                .compactMap { $0 as? UIAccessibilityElement }
                .first { $0.accessibilityTraits.contains(.keyboardKey) && $0.accessibilityLabel == "q" }!
                .accessibilityFrameInContainerSpace
            let tok = NSObject(); let id = ObjectIdentifier(tok)
            vSlot.touchDownForTesting(id: id, at: CGPoint(x: qRect.midX, y: qRect.midY), timestamp: 1.0)
            vSlot.touchMoveForTesting(id: id, at: CGPoint(x: qRect.midX, y: qRect.midY - 48))
            expect(vSlot.previewTextForTesting(id: id) == "1",
                   "non-4-way swipeUp previews command value '1', not static topCenter slot '注' (got \(String(describing: vSlot.previewTextForTesting(id: id))))")
            vSlot.touchCancelForTesting(id: id)
        }
    }
}

print("PASS: RimeSwitchPanelTests")
