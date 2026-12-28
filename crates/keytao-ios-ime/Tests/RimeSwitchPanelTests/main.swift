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

final class SpyDelegate: KeyTaoIOSKeyboardViewDelegate {
    var triggeredCommands: [KeyTaoKeyCommand] = []

    func keyboardViewWillEnterDirectInputPage(_ view: KeyTaoIOSKeyboardView) -> Bool { true }
    func keyboardViewWillBeginChord(_ view: KeyTaoIOSKeyboardView) -> Bool { false }
    func keyboardView(_ view: KeyTaoIOSKeyboardView, didTrigger command: KeyTaoKeyCommand) {
        triggeredCommands.append(command)
    }
    func keyboardView(_ view: KeyTaoIOSKeyboardView, didTriggerChordKey event: KeyTaoChordKeyEvent) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, didSelectCandidate index: Int, global: Bool) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, candidateIsUserPhrase index: Int) -> Bool { false }
    func candidateWordRequest(globalIndex: Int, word: String, schema: String) -> KeyTaoCandidateWordRequest? { nil }
    func performCandidateWordAction(globalIndex: Int, request: KeyTaoCandidateWordRequest, action: String) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, deleteCandidate index: Int) -> Bool { false }
    func keyboardView(_ view: KeyTaoIOSKeyboardView, requestExpandedCandidates completion: @escaping ([KeyTaoCandidate]) -> Void) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, requestClipboardHistory completion: @escaping ([ClipboardEntry]) -> Void) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, deleteClipboardEntry key: String, media: Bool) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, toggleClipboardPin key: String) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, commitEmojiSearchResult text: String) {}
    func keyboardViewEmojiSearchModeDidChange(_ view: KeyTaoIOSKeyboardView) {}
    func keyboardViewClearClipboardHistory(_ view: KeyTaoIOSKeyboardView) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, commitClipboardMedia key: String) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, previewSetting key: String, value: String) {}
    func keyboardView(_ view: KeyTaoIOSKeyboardView, persistSetting key: String, value: String) {}
    func keyboardViewCanUndo(_ view: KeyTaoIOSKeyboardView) -> Bool { false }
    func keyboardViewCanRedo(_ view: KeyTaoIOSKeyboardView) -> Bool { false }
    func keyboardViewNeedsFullAccessForHaptics(_ view: KeyTaoIOSKeyboardView) {}
    func keyboardViewDidDismissClipboardSuggestion(_ view: KeyTaoIOSKeyboardView) {}
}

let lightThemePath = CommandLine.arguments[1]
let kbJsonPath = CommandLine.arguments[2]
let theme = try JSONDecoder().decode(KeyTaoImeTheme.self, from: Data(contentsOf: URL(fileURLWithPath: lightThemePath)))
let tmpRoot = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("keytao-ios-switch-test-\(getpid())", isDirectory: true)
try? FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmpRoot) }

let engine = KeyTaoIOSEngine(userRoot: tmpRoot)
let config = KeyTaoIOSImeConfig.load(userConfigURL: URL(fileURLWithPath: kbJsonPath))

let switches: [KeyTaoRimeSchemaSwitch] = [
    KeyTaoRimeSchemaSwitch(name: "ascii_mode", options: [], states: ["中文", "英文"], reset: nil),
    KeyTaoRimeSchemaSwitch(name: "hidden_flag", options: [], states: [], reset: 1),
    KeyTaoRimeSchemaSwitch(name: "emoji", options: [], states: ["💀", "😄", "多余"], reset: 1),
    KeyTaoRimeSchemaSwitch(name: "one_state", options: [], states: ["仅一态"], reset: nil),
    KeyTaoRimeSchemaSwitch(name: nil, options: ["user_predict_off", "user_predict_reorder", "user_predict_post"], states: ["关闭预测", "上下文调频", "弹出预测"], reset: nil),
    KeyTaoRimeSchemaSwitch(name: nil, options: ["raw_input", "tone_display", "full_pinyin"], states: ["原编码", "有声调", "无声调"], reset: nil),
    KeyTaoRimeSchemaSwitch(name: nil, options: ["s2s", "s2t", "s2hk", "s2tw"], states: ["简体", "通繁", "港繁"], reset: nil),
    KeyTaoRimeSchemaSwitch(name: nil, options: ["gap_a", "gap_b", "gap_c"], states: ["", "乙", "丙"], reset: nil),
    KeyTaoRimeSchemaSwitch(name: nil, options: ["only_a", "hidden_b"], states: ["仅此项"], reset: nil),
    KeyTaoRimeSchemaSwitch(name: "ascii_punct", options: [], states: ["中文标点", "英文标点"], reset: nil),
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

// Hidden unlabelled switch must not be shown; no 未选择 / 切换 text.
expect(elems.allSatisfy { !($0.accessibilityLabel ?? "").contains("hidden_flag") }, "unlabelled switch must be hidden")
expect(elems.allSatisfy { !($0.accessibilityLabel ?? "").contains("未选择") }, "must not show 未选择")
expect(elems.allSatisfy { !($0.accessibilityLabel ?? "").contains("切换") }, "must not show 切换")

// Every labelled option of every radio group is a separate VoiceOver button with correct selected trait.
for label in ["关闭预测", "上下文调频", "弹出预测", "原编码", "有声调", "无声调", "简体", "通繁", "港繁", "乙", "丙", "仅此项"] {
    expect(elem(label) != nil, "expected radio option element '\(label)'")
}
// Unlabelled s2tw and gap_a are omitted.
expect(elem("s2tw") == nil && elem("gap_a") == nil, "unlabelled radio options must be omitted")

// Selected traits match librime (none on -> index 0 selected: 原编码, 仅此项).
expect(elem("上下文调频")!.accessibilityTraits.contains(.selected), "上下文调频 must be selected")
expect(!elem("关闭预测")!.accessibilityTraits.contains(.selected), "关闭预测 must not be selected")
expect(elem("原编码")!.accessibilityTraits.contains(.selected), "原编码 must default to selected when none is on")
expect(!elem("有声调")!.accessibilityTraits.contains(.selected), "有声调 must not be selected")
expect(elem("通繁")!.accessibilityTraits.contains(.selected), "通繁 must be selected")
expect(elem("丙")!.accessibilityTraits.contains(.selected), "丙 must be selected (positional alignment preserved)")
expect(elem("仅此项")!.accessibilityTraits.contains(.selected), "single labelled radio option must be selected")

// Radio groups start on their own line and next entries start on a new line.
let predict0 = elem("关闭预测")!.accessibilityFrameInContainerSpace
let predict2 = elem("弹出预测")!.accessibilityFrameInContainerSpace
let raw0 = elem("原编码")!.accessibilityFrameInContainerSpace
let s2s0 = elem("简体")!.accessibilityFrameInContainerSpace
expect(abs(predict0.minY - predict2.minY) < 1, "predict group fits on one row at 390pt")
expect(raw0.minY > predict0.maxY, "next radio group starts on a new line")
expect(abs(raw0.minX - predict0.minX) < 1, "radio group starts at left edge")
expect(s2s0.minY > raw0.maxY, "s2s group starts on a new line")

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

// Decoding JSON preserves empty positions, and buildRadioOptionUpdates turns off every other option.
let json = """
[{"options":["","opt_b","opt_c"],"states":["忽略","乙","丙"]}]
""".data(using: .utf8)!
let decodedSwitches = try JSONDecoder().decode([KeyTaoRimeSchemaSwitch].self, from: json)
expect(decodedSwitches[0].options == ["", "opt_b", "opt_c"], "JSON decoding must keep empty option slots")
expect(decodedSwitches[0].optionNames == ["opt_b", "opt_c"], "optionNames must omit blank slots")

let updates = KeyTaoRimeSwitchPanel.buildRadioOptionUpdates(
    selectedOption: "s2hk",
    allGroupOptions: KeyTaoRimeSwitchPanel.decodeRadioGroupAction(fallback)!
)
expect(updates.count == 4, "all 4 options updated")
expect(updates.filter { $0.1 }.map(\.0) == ["s2hk"], "exactly one option enabled")
expect(Set(updates.filter { !$0.1 }.map(\.0)) == Set(["s2s", "s2t", "s2tw"]), "all other options disabled including unlabelled s2tw")

// Long labels wrap onto multiple rows instead of squeezing narrower than their natural width.
let longLabels = ["关闭辅助码提示", "仅首字显示辅助码提示", "全词显示辅助码与声调提示"]
let longCells = KeyTaoRimeSwitchPanel.layoutRadioGroupCells(
    labels: longLabels,
    availableWidth: 369,
    gap: 7,
    rowHeight: 44,
    horizontalChrome: 36,
    minCellWidth: 56,
    measureText: { CGFloat($0.count) * 14 }
)
expect(longCells.count == 3 && longCells[2].top > longCells[0].top, "long labels wrap onto new row")
for (idx, cell) in longCells.enumerated() {
    expect(cell.width >= CGFloat(longLabels[idx].count) * 14 + 36 - 0.5, "cell \(idx) must not cut label")
}

// Single-state toggle is shown (matching librime has_state_label(option, 0)).
expect(elems.contains { ($0.accessibilityLabel ?? "").contains("仅一态") }, "single-state toggle must be shown")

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
let panelElems = compactElems.filter { elem in
    let label = elem.accessibilityLabel ?? ""
    return ["关闭预测", "上下文调频", "弹出预测", "原编码", "有声调", "无声调", "简体", "通繁", "港繁", "乙", "丙", "仅此项"].contains(label)
}
expect(!panelElems.isEmpty, "expected visible panel elements at 390x300")
for element in panelElems {
    let frame = element.accessibilityFrameInContainerSpace
    expect(frame.minY >= config.candidateBarHeightDp - 0.5,
           "VoiceOver frame for '\(element.accessibilityLabel ?? "")' extended above panel top: \(frame)")
    expect(frame.maxY <= 300.0 + 0.5,
           "VoiceOver frame for '\(element.accessibilityLabel ?? "")' extended past keyboardBottom (300): \(frame)")
}
let straddling = panelElems.first { $0.accessibilityLabel == "关闭预测" }!
expect(abs(straddling.accessibilityFrameInContainerSpace.maxY - 300.0) < 0.5,
       "straddling cell must be clipped flush to keyboardBottom (300): \(straddling.accessibilityFrameInContainerSpace)")
// Touch below keyboardBottom() must not reach the clipped-out lower portion of the cell.
expect(!view.beginAuxiliaryTouch(at: CGPoint(x: straddling.accessibilityFrameInContainerSpace.midX, y: 310)),
       "touch below keyboardBottom must be ignored")
// Touch inside the visible upper portion above keyboardBottom() still hits the panel.
expect(view.beginAuxiliaryTouch(at: CGPoint(x: straddling.accessibilityFrameInContainerSpace.midX, y: 290)),
       "touch inside visible clipped rect must still hit panel")

print("PASS: RimeSwitchPanelTests")
