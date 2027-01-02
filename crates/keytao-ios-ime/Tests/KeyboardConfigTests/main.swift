import CoreText
import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

var failures: [String] = []
var checks = 0

func expect<T: Equatable>(_ actual: T, _ expected: T, _ message: String, line: Int = #line) {
    checks += 1
    if actual != expected {
        failures.append("line \(line): \(message) (expected \(expected), got \(actual))")
    }
}

func load(_ json: String) -> KeyTaoIOSImeConfig? {
    KeyTaoIOSImeConfig.loadIfAvailable(resolvedKeyboardJson: json, userConfigURL: nil)
}

// Decode: the new fields parse, unknown values fall back, and unknown keys never fail the file.
let full = load(#"""
{"id":"test.kb","variantId":"semicolon","builtIn":true,"adaptiveHeight":true,"maxKeyHeight":54,"hintAlign":"center","bottomHintAlign":"sideways",
 "rows":[[{"label":"q","accessibilityLabel":"あ行","hint":"1","bottomHint":"Q","gapLeft":0.5,"gapRight":5,"slots":{"centerLeft":"い","topCenter":"う","centerRight":"え","bottomCenter":"お"},"futureField":{"x":1}},{"label":"w","gapLeft":0,"gapRight":-2}]],
 "asciiRows":[[{"label":"a","bottomHint":"@","gapRight":1}],[{"label":"b"}]]}
"""#)
expect(full?.id, "test.kb", "a keyboard with the new fields still decodes")
expect(full?.variantId, "semicolon", "variantId decodes from resolved keyboard JSON")
expect(full?.builtIn, true, "builtIn decodes from resolved keyboard JSON")
expect(full?.adaptiveHeight, true, "adaptiveHeight decodes from resolved keyboard JSON")
expect(full?.rows.first?.first?.accessibilityLabel, "あ行", "accessibilityLabel decodes on a key")
expect(full?.rows.first?.first?.slots?.centerLeft, "い", "slots.centerLeft decodes on a key")
expect(full?.rows.first?.first?.slots?.centerRight, "え", "slots.centerRight decodes on a key")
expect(full?.rows.first?.first?.slots?.hasContent, true, "slots.hasContent accounts for centerLeft/centerRight")
expect(KeyTaoKeySlots(centerLeft: "い").hasContent, true, "centerLeft alone marks slots.hasContent true")
expect(KeyTaoKeySlots(centerRight: "え").hasContent, true, "centerRight alone marks slots.hasContent true")
expect(full?.maxKeyHeightDp, 54, "maxKeyHeight stays readable in keyboard files")
expect(full?.rows.first?.first?.bottomHint, "Q", "bottomHint is read on a Chinese key")
expect(full?.rows.first?.first?.gapLeft, 0.5, "gapLeft decodes on a Chinese key")
expect(full?.rows.first?.first?.gapRight, 3.0, "gapRight clamps to 3")
expect(full?.rows.first?.dropFirst().first?.gapLeft, nil as CGFloat?, "zero gapLeft drops to nil")
expect(full?.rows.first?.dropFirst().first?.gapRight, nil as CGFloat?, "negative gapRight drops to nil")
expect(full?.asciiRows.first?.first?.bottomHint, "@", "bottomHint is read on an English key")
expect(full?.asciiRows.first?.first?.gapRight, 1.0, "gapRight decodes on an English key")
expect(full?.rows.first?.first?.hint, "1", "hint keeps its meaning")
expect(full?.hintAlign, "center", "a known hintAlign is kept")
expect(full?.bottomHintAlign, "right", "an unknown bottomHintAlign means right")

let unknownTop = load(#"{"id":"test.kb","hintAlign":"middle","rows":[[{"label":"q"}]]}"#)
expect(unknownTop?.hintAlign, "left", "an unknown hintAlign means left")
expect(unknownTop?.bottomHintAlign, "right", "an absent bottomHintAlign means right")
expect(unknownTop?.rows.first?.first?.bottomHint, nil as String?, "an absent bottomHint stays nil")
expect(load(#"{"id":"test.kb","bottomHintAlign":"left","rows":[[{"label":"q"}]]}"#)?.bottomHintAlign, "left",
       "bottomHintAlign can move left")

if let full {
    let encodedData = try? JSONEncoder().encode(full)
    let decoded = encodedData.flatMap { try? JSONDecoder().decode(KeyTaoIOSImeConfig.self, from: $0) }
    expect(decoded?.variantId, "semicolon", "the config round trip keeps variantId")
    expect(decoded?.builtIn, true, "the config round trip keeps builtIn")
    expect(decoded?.adaptiveHeight, true, "the config round trip keeps adaptiveHeight")
    expect(decoded?.rows.first?.first?.accessibilityLabel, "あ行", "the config round trip keeps accessibilityLabel")
    expect(decoded?.rows.first?.first?.slots?.centerLeft, "い", "the config round trip keeps slots.centerLeft")
    expect(decoded?.rows.first?.first?.slots?.centerRight, "え", "the config round trip keeps slots.centerRight")
    expect(decoded?.hintAlign, "center", "the config round trip keeps hintAlign")
    expect(decoded?.bottomHintAlign, "right", "the config round trip keeps bottomHintAlign")
    expect(decoded?.rows.first?.first?.bottomHint, "Q", "the config round trip keeps bottomHint")
    expect(decoded?.rows.first?.first?.gapLeft, 0.5, "the config round trip keeps gapLeft")
    expect(decoded?.rows.first?.first?.gapRight, 3.0, "the config round trip keeps clamped gapRight")
    expect(decoded?.asciiRows.first?.first?.gapRight, 1.0, "the config round trip keeps asciiRows gapRight")
    let jsonObj = encodedData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    let encodedRow0 = (jsonObj?["rows"] as? [[[String: Any]]])?.first
    expect(encodedRow0?[1]["gapLeft"] == nil && encodedRow0?[1]["gapRight"] == nil, true, "zero gaps are not written")
}

// adaptiveHeight controls fittedToDefaultHeight without any hardcoded built-in ID list.
do {
    let customAdaptive = load(#"{"id":"user.custom_layout","builtIn":false,"adaptiveHeight":true,"height":310,"rows":[[{"label":"a"}],[{"label":"b"}],[{"label":"c"}],[{"label":"d"}]]}"#)!
    let customFixed = load(#"{"id":"user.custom_fixed","height":310,"rows":[[{"label":"a"}],[{"label":"b"}],[{"label":"c"}],[{"label":"d"}]]}"#)!
    let builtInDisabled = load(#"{"id":"keytao.qwerty26","builtIn":true,"adaptiveHeight":false,"height":310,"rows":[[{"label":"a"}],[{"label":"b"}],[{"label":"c"}],[{"label":"d"}]]}"#)!
    let newBuiltIn = load(#"{"id":"keytao.japanese","variantId":"main","builtIn":true,"height":310,"rows":[[{"label":"あ"}],[{"label":"た"}],[{"label":"ま"}],[{"label":"わ"}]]}"#)!

    expect(customAdaptive.adaptiveHeight, true, "explicit adaptiveHeight=true overrides builtIn=false")
    expect(customFixed.adaptiveHeight, false, "absent builtIn/adaptiveHeight defaults adaptiveHeight to false")
    expect(builtInDisabled.adaptiveHeight, false, "explicit adaptiveHeight=false overrides builtIn=true")
    expect(newBuiltIn.adaptiveHeight, true, "builtIn=true defaults adaptiveHeight to true for new built-ins")

    let phoneHeight: CGFloat = 844
    expect(customAdaptive.fittedToDefaultHeight(screenHeight: phoneHeight, wide: false).keyboardHeightDp != 310, true,
           "custom keyboard with adaptiveHeight=true adapts to screen height")
    expect(customFixed.fittedToDefaultHeight(screenHeight: phoneHeight, wide: false).keyboardHeightDp, 310,
           "custom keyboard with adaptiveHeight=false preserves authored height")
    expect(builtInDisabled.fittedToDefaultHeight(screenHeight: phoneHeight, wide: false).keyboardHeightDp, 310,
           "built-in id with adaptiveHeight=false preserves authored height (no hardcoded id switch)")
    expect(newBuiltIn.fittedToDefaultHeight(screenHeight: phoneHeight, wide: false).keyboardHeightDp != 310, true,
           "new built-in keytao.japanese adapts to screen height via adaptiveHeight")
}

// Compact landscape counts the taller of the Chinese and English letter layers.
func keyboard(rows: Int, asciiRows: Int) -> KeyTaoIOSImeConfig {
    let row = [KeyTaoKeySpec(label: "q")]
    return KeyTaoIOSImeConfig(
        keyboardHeightDp: 260, candidateBarHeightDp: 44, keyboardBottomInsetDp: 0,
        horizontalGapDp: 6, verticalGapDp: 8, outerInsetDp: 4, maxKeyHeightDp: 54,
        hapticsEnabled: false, hapticIntensity: 50, swipeThresholdDp: 34,
        rows: Array(repeating: row, count: rows), asciiRows: Array(repeating: row, count: asciiRows),
        numberRows: [], symbolRows: []
    )
}
let shortScreen: CGFloat = 320
let three = keyboard(rows: 3, asciiRows: 3).fittedToCompactLandscape(screenHeight: shortScreen)
let five = keyboard(rows: 5, asciiRows: 5).fittedToCompactLandscape(screenHeight: shortScreen)
let tallerEnglish = keyboard(rows: 3, asciiRows: 5).fittedToCompactLandscape(screenHeight: shortScreen)
let tallerChinese = keyboard(rows: 5, asciiRows: 3).fittedToCompactLandscape(screenHeight: shortScreen)
expect(three.keyboardHeightDp == five.keyboardHeightDp, false, "precondition: the row count matters on this screen")
expect(tallerEnglish.keyboardHeightDp, five.keyboardHeightDp, "a taller English layer sizes the landscape keyboard")
expect(tallerEnglish.verticalGapDp, five.verticalGapDp, "a taller English layer sets the landscape gaps")
expect(tallerChinese.keyboardHeightDp, five.keyboardHeightDp, "a taller Chinese layer still sizes it")

// Bundled keytao_ios_ime.json agrees on x/c/v edit longPress, symbols that type what the key shows, and alternates.
let bundledURL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .appendingPathComponent("Sources/KeyTaoIOSIME/Resources/keytao_ios_ime.json")
let bundledJson = try? String(contentsOf: bundledURL, encoding: .utf8)
let bundled = bundledJson.flatMap(load)
expect(bundled != nil, true, "bundled keytao_ios_ime.json decodes")
if let bundled {
    let keys = Dictionary(uniqueKeysWithValues: bundled.rows.flatMap { $0 }.map { ($0.label, $0) })
    let specs: [(String, String, String, String)] = [
        ("x", "✂", "cut", "/"),
        ("c", "❐", "copy", ":"),
        ("v", "▣", "paste", ";"),
    ]
    for (label, hint, verb, symbol) in specs {
        let key = keys[label]
        expect(key?.hint, hint, "bundled \(label) hint")
        expect(key?.longPress, KeyTaoKeyCommand.edit(verb), "bundled \(label) longPress")
        expect(key?.swipeUp, KeyTaoKeyCommand.input(symbol), "bundled \(label) swipeUp")
    }
    for (label, symbol) in [("a", "@"), ("s", "#"), ("d", "%"), ("f", "/"), ("g", ":"), ("h", "~"), ("z", "-")] {
        expect(keys[label]?.hint, symbol, "bundled \(label) hint")
        expect(keys[label]?.longPress, KeyTaoKeyCommand.directInput(symbol), "bundled \(label) longPress")
    }
    for (mode, choices) in [("zh", keys["a"]?.alternates), ("en", keys["a"]?.asciiAlternates)] {
        expect(choices?.prefix(2).map(\.label), ["@", "全选"], "bundled a \(mode) choices")
        expect(choices?.prefix(2).map(\.action), [KeyTaoKeyCommand.directInput("@"), KeyTaoKeyCommand.edit("selectAll")], "bundled a \(mode) commands")
    }
    expect(keys["c"]?.asciiAlternates?.first?.label, "复制", "bundled c first asciiAlternate label")
    expect(keys["c"]?.asciiAlternates?.first?.action, KeyTaoKeyCommand.edit("copy"), "bundled c first asciiAlternate action")
    expect(keys["c"]?.asciiAlternates?.dropFirst().first?.value, ":", "bundled c second asciiAlternate value")
}

// Section G: Edit hints ☑ ✂ ❐ ▣ (including VS15/VS16 and cut look-alikes ✁ ✄) use KeyTaoIcons.
for (raw, canonical) in [
    ("☑", "\u{2611}"),
    ("☑\u{FE0E}", "\u{2611}"),
    ("☑️", "\u{2611}"),
    ("✂", "\u{2702}"),
    ("✂\u{FE0E}", "\u{2702}"),
    ("✂️", "\u{2702}"),
    ("✁", "\u{2702}"),
    ("✄", "\u{2702}"),
    ("✄\u{FE0F}", "\u{2702}"),
    ("❐", "\u{2750}"),
    ("❐\u{FE0F}", "\u{2750}"),
    ("▣", "\u{25A3}"),
    ("▣\u{FE0F}", "\u{25A3}"),
] {
    expect(KeyTaoEditHintGlyphs.usesIconFont(raw), true, "edit hint \(raw) uses KeyTaoIcons")
    expect(KeyTaoEditHintGlyphs.iconGlyph(for: raw), canonical, "edit hint \(raw) normalizes to canonical icon glyph")
    expect(KeyTaoEditHintGlyphs.resolvedGlyph(for: raw, isHintOrSlot: true, isEditAction: false), canonical, "hint/slot path maps \(raw)")
    expect(KeyTaoEditHintGlyphs.resolvedGlyph(for: raw, isHintOrSlot: false, isEditAction: true), canonical, "edit-action label/bubble/popup path maps \(raw)")
    expect(KeyTaoEditHintGlyphs.resolvedGlyph(for: raw, isHintOrSlot: false, isEditAction: false), nil, "typed emoji/symbol entry \(raw) stays system font")
}
for hint in ["#", "1", "@", "全选", "复制", "剪切", "粘贴", ""] {
    expect(KeyTaoEditHintGlyphs.usesIconFont(hint), false, "plain hint \(hint) keeps text font")
    expect(KeyTaoEditHintGlyphs.resolvedGlyph(for: hint, isHintOrSlot: false, isEditAction: true), nil, "word \(hint) stays text even on edit action")
}
// Toolbar icons and names: one table for iPhone, Android and the App preview.
let toolbarIconsURL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .appendingPathComponent("keytao-theme/fixtures/toolbar_icons.json")
let toolbarIconRows = (try? JSONSerialization.jsonObject(with: Data(contentsOf: toolbarIconsURL))) as? [[Any]] ?? []
expect(toolbarIconRows.count > 40, true, "toolbar_icons.json is read")
var toolbarGlyphs: Set<String> = []
for row in toolbarIconRows {
    let type = row[0] as? String ?? "", value = row[1] as? String
    let glyph = (row[2] as? String).flatMap { UInt32($0, radix: 16) }.flatMap(UnicodeScalar.init).map { String(Character($0)) }
    let command = KeyTaoKeyCommand(type: type, value: value)
    let action = KeyTaoEditHintGlyphs.toolbarAction(command)
    expect(action?.glyph, glyph, "toolbar icon of \(type) \(value ?? "")")
    expect(action?.name, row[3] as? String, "toolbar name of \(type) \(value ?? "")")
    let face = KeyTaoEditHintGlyphs.toolbarFace(label: "", command: command)
    expect(face.glyph, glyph, "a button without words shows the icon of \(type) \(value ?? "")")
    if let glyph { toolbarGlyphs.insert(glyph) }
}
let lineStart = KeyTaoKeyCommand.edit("lineStart")
expect(KeyTaoEditHintGlyphs.toolbarFace(label: "行首", command: lineStart).glyph, "\u{ec89}", "the saved default name is no own label")
expect(KeyTaoEditHintGlyphs.toolbarFace(label: "快捷1", command: lineStart).glyph, "\u{ec89}", "the generated name is no own label")
expect(KeyTaoEditHintGlyphs.toolbarFace(label: "句首", command: lineStart).glyph, nil, "own words stay words")
expect(KeyTaoEditHintGlyphs.toolbarFace(label: "句首", command: lineStart).text, "句首", "own words are shown")
expect(KeyTaoEditHintGlyphs.toolbarFace(label: "✂\u{FE0F}", command: .edit("cut")).glyph, "\u{2702}", "a sign is drawn from the icon font")
expect(KeyTaoEditHintGlyphs.toolbarFace(label: "✂", command: .directInput("✂")).glyph, nil, "a typed sign stays text")
expect(KeyTaoEditHintGlyphs.toolbarFace(label: "", command: .directInput("老师您好呀")).text, "老师您好", "a typing button shows what it types")
let iconFontURL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .appendingPathComponent("Sources/KeyTaoIOSIME/Resources/keytao_icons.ttf")
let descriptors = (CTFontManagerCreateFontDescriptorsFromURL(iconFontURL as CFURL) as? [CTFontDescriptor]) ?? []
expect(descriptors.isEmpty, false, "keytao_icons.ttf loads font descriptor")
if let descriptor = descriptors.first {
    let ctFont = CTFontCreateWithFontDescriptor(descriptor, 12, nil)
    for (label, scalar) in [
        ("☑", 0x2611),
        ("✂", 0x2702),
        ("❐", 0x2750),
        ("▣", 0x25A3),
        ("clipboard-text", 0xF089),
        ("arrow-back-up", 0xEB77),
        ("arrow-forward-up", 0xEB78),
        ("alphabet-chinese", 0xF8C5),
        ("alphabet-latin", 0xF1E1),
        ("x", 0xEB55),
        ("chevron-left", 0xEA60),
        ("chevron-right", 0xEA61),
        ("chevron-down", 0xEA5F),
        ("chevron-up", 0xEA62),
        ("refresh", 0xEB13),
        ("arrow-right", 0xEA1F),
        ("world", 0xEB54),
        ("search", 0xEB1C),
        ("backspace", 0xEA2D),
        ("backspace-filled", 0xF7DC),
        ("corner-down-left", 0xEA7C),
        ("arrow-big-up", 0xEDDD),
        ("arrow-big-up-filled", 0xF6CF),
        ("arrow-big-up-lines", 0xEFEF),
        ("arrow-big-up-lines-filled", 0xF6D1),
        ("keyboard-hide", 0xEC7F),
        ("pin", 0xEC9C),
        ("eye-off", 0xECF0),
        ("trash", 0xEB41),
        ("pencil", 0xEB04),
        ("row-insert-bottom", 0xEED0),
    ] {
        var char = UniChar(scalar)
        var glyph: CGGlyph = 0
        let mapped = CTFontGetGlyphsForCharacters(ctFont, &char, &glyph, 1)
        expect(mapped && glyph != 0, true, "keytao_icons.ttf maps \(label)")
    }
    for glyph in toolbarGlyphs.sorted() {
        var char = glyph.utf16.first!
        var index: CGGlyph = 0
        expect(CTFontGetGlyphsForCharacters(ctFont, &char, &index, 1) && index != 0, true,
               "keytao_icons.ttf maps toolbar icon U+\(String(char, radix: 16))")
    }
    var plainChar = UniChar(0x0023)
    var plainGlyph: CGGlyph = 0
    expect(CTFontGetGlyphsForCharacters(ctFont, &plainChar, &plainGlyph, 1), false, "keytao_icons.ttf does not map #")
}

// Contract C review check (a): text or bool in gapLeft / gapRight drops only that value, never the key or whole keyboard.
do {
    let json = #"""
    {
      "rows": [[
        {"label": "a", "value": "a", "gapLeft": "wide", "gapRight": true},
        {"label": "b", "value": "b", "gapLeft": false, "gapRight": "1.5"},
        {"label": "c", "value": "c", "gapLeft": 0.5, "gapRight": 1.25}
      ]]
    }
    """#
    let decoded = try JSONDecoder().decode(KeyTaoIOSImeConfig.self, from: Data(json.utf8))
    expect(decoded.rows.count, 1, "keyboard with text/bool gapLeft/gapRight still decodes")
    expect(decoded.rows[0].map(\.label), ["a", "b", "c"], "no key is dropped when gapLeft/gapRight has text or bool")
    expect(decoded.rows[0][0].gapLeft, nil, "text gapLeft is dropped to nil")
    expect(decoded.rows[0][0].gapRight, nil, "bool true gapRight is dropped to nil")
    expect(decoded.rows[0][1].gapLeft, nil, "bool false gapLeft is dropped to nil")
    expect(decoded.rows[0][1].gapRight, nil, "numeric string gapRight is dropped to nil")
    expect(decoded.rows[0][2].gapLeft, 0.5, "valid numeric gapLeft survives alongside malformed keys")
    expect(decoded.rows[0][2].gapRight, 1.25, "valid numeric gapRight survives alongside malformed keys")
}

// Legacy saved configurations that still contain `hostMarkedText` must load cleanly.
do {
    let legacyConfigJson = #"{"id":"legacy.kb","candidateBarHeightDp":48,"hostMarkedText":false,"rows":[[{"label":"a"}]]}"#
    let legacyDirect = try? JSONDecoder().decode(KeyTaoIOSImeConfig.self, from: Data(legacyConfigJson.utf8))
    expect(legacyDirect?.id, "legacy.kb", "direct decode ignores legacy hostMarkedText=false")
    expect(legacyDirect?.candidateBarHeightDp, 48, "direct decode keeps sibling settings")

    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("keytao-legacy-cfg-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    let userFile = tmpDir.appendingPathComponent("ios_ime.json")
    try Data(#"{"hostMarkedText":true,"candidateBarHeightDp":42,"hapticsEnabled":false}"#.utf8).write(to: userFile)
    let loaded = KeyTaoIOSImeConfig.loadIfAvailable(
        resolvedKeyboardJson: #"{"id":"base.kb","rows":[[{"label":"q"}]]}"#,
        userConfigURL: userFile
    )
    expect(loaded?.id, "base.kb", "runtime settings file with legacy hostMarkedText=true loads cleanly")
    expect(loaded?.candidateBarHeightDp, 42, "runtime settings keep candidateBarHeightDp alongside legacy hostMarkedText")
    expect(loaded?.hapticsEnabled, false, "runtime settings keep hapticsEnabled alongside legacy hostMarkedText")
    expect(loaded?.embeddedComposition, false, "legacy hostMarkedText=true must keep embeddedComposition off")

    // Phone embeddedComposition: off by default, ignores theme.yaml, rejects unreadable values.
    expect(KeyTaoIOSImeConfig.fallback.embeddedComposition, false, "embeddedComposition defaults off")
    let themeFile = tmpDir.appendingPathComponent("theme.yaml")
    try Data("version: 2\nui:\n  embeddedComposition: true\n".utf8).write(to: themeFile)
    for raw in [
        #"{}"#,
        #"{"embeddedComposition":null,"candidateBarHeightDp":44}"#,
        #"{"embeddedComposition":"true","candidateBarHeightDp":44}"#,
        #"{"embeddedComposition":1,"candidateBarHeightDp":44}"#,
        #"{"embeddedComposition":[],"candidateBarHeightDp":44}"#,
        #"{"embeddedComposition":{},"candidateBarHeightDp":44}"#,
    ] {
        try Data(raw.utf8).write(to: userFile)
        let bad = KeyTaoIOSImeConfig.loadIfAvailable(
            resolvedKeyboardJson: #"{"id":"base.kb","rows":[[{"label":"q"}]]}"#,
            userConfigURL: userFile
        )
        expect(bad?.embeddedComposition, false, "unreadable embeddedComposition defaults off: \(raw)")
        if raw != #"{}"# {
            expect(bad?.candidateBarHeightDp, 44, "sibling setting survives unreadable embeddedComposition: \(raw)")
        }
    }
    for enabled in [true, false] {
        try Data(#"{"embeddedComposition":\#(enabled),"unknownKeep":{"x":1}}"#.utf8).write(to: userFile)
        let roundTrip = KeyTaoIOSImeConfig.loadIfAvailable(
            resolvedKeyboardJson: #"{"id":"base.kb","rows":[[{"label":"q"}]]}"#,
            userConfigURL: userFile
        )
        expect(roundTrip?.embeddedComposition, enabled, "runtime embeddedComposition=\(enabled) loads cleanly")
    }
}

// Section G: Config reload touch-reset rule (layout change clears touches; setting reload preserves them).
do {
    let base = KeyTaoIOSImeConfig.fallback

    var settingReload = base
    settingReload.hapticsEnabled.toggle()
    settingReload.keySoundEnabled.toggle()
    settingReload.keyHintVisible.toggle()
    settingReload.candidateFontScale = 1.2
    settingReload.swipeThresholdDp = 40
    expect(base.requiresTouchReset(for: settingReload), false, "setting-only reload must not clear active touches")

    var keyboardChange = base
    keyboardChange.id = "keytao.japanese"
    expect(base.requiresTouchReset(for: keyboardChange), true, "keyboard id change clears active touches")

    var variantChange = base
    variantChange.variantId = "semicolon"
    expect(base.requiresTouchReset(for: variantChange), true, "variant change clears active touches")

    var rowsChange = base
    rowsChange.rows[0][0].label = "X"
    expect(base.requiresTouchReset(for: rowsChange), true, "rows change clears active touches")

    var asciiRowsChange = base
    asciiRowsChange.asciiRows = [[KeyTaoKeySpec(label: "Q")]]
    expect(base.requiresTouchReset(for: asciiRowsChange), true, "asciiRows change clears active touches")

    var numberRowToggle = base
    numberRowToggle.numberRowEnabled.toggle()
    expect(base.requiresTouchReset(for: numberRowToggle), true, "numberRow toggle clears active touches")

    var heightScaleChange = base
    heightScaleChange.keyboardHeightScale = 115
    expect(base.requiresTouchReset(for: heightScaleChange), true, "keyboardHeightScale change clears active touches")
}

// Section G2: Four-way slot preview text applies only to real four-way flick keys.
do {
    let fourWay = KeyTaoKeySpec(
        label: "あ",
        value: "a",
        slots: KeyTaoKeySlots(topCenter: "う", centerLeft: "い", centerRight: "え", bottomCenter: "お"),
        swipeUp: KeyTaoKeyCommand(type: KeyTaoCommandType.rimeInput, value: "c", fallbackValue: nil),
        swipeDown: KeyTaoKeyCommand(type: KeyTaoCommandType.rimeInput, value: "e", fallbackValue: nil),
        swipeLeft: KeyTaoKeyCommand(type: KeyTaoCommandType.rimeInput, value: "b", fallbackValue: nil),
        swipeRight: KeyTaoKeyCommand(type: KeyTaoCommandType.rimeInput, value: "d", fallbackValue: nil)
    )
    expect(fourWay.fourWaySlotPreviewText(for: .left, english: false), "い", "4-way key previews left slot")
    expect(fourWay.fourWaySlotPreviewText(for: .up, english: false), "う", "4-way key previews up slot")
    expect(fourWay.fourWaySlotPreviewText(for: .right, english: false), "え", "4-way key previews right slot")
    expect(fourWay.fourWaySlotPreviewText(for: .down, english: false), "お", "4-way key previews down slot")
    expect(fourWay.fourWaySlotPreviewText(for: .up, english: true), nil, "4-way slot preview disabled in English mode")

    let verticalOnlyWithSlot = KeyTaoKeySpec(
        label: "q",
        value: "q",
        slots: KeyTaoKeySlots(topCenter: "注", bottomCenter: "底"),
        swipeUp: .input("1"),
        swipeDown: .input("!")
    )
    expect(verticalOnlyWithSlot.fourWaySlotPreviewText(for: .up, english: false), nil,
           "non-4-way key must not leak static topCenter slot into swipeUp preview")
    expect(verticalOnlyWithSlot.fourWaySlotPreviewText(for: .down, english: false), nil,
           "non-4-way key must not leak static bottomCenter slot into swipeDown preview")

    let horizontalWithoutSideSlots = KeyTaoKeySpec(
        label: "a",
        value: "a",
        slots: KeyTaoKeySlots(topCenter: "注"),
        swipeUp: .input("1"),
        swipeLeft: .input("2")
    )
    expect(horizontalWithoutSideSlots.fourWaySlotPreviewText(for: .up, english: false), nil,
           "key without side slots must not use topCenter slot for swipeUp preview")
}

// Section H: Guard against SF Symbols (`systemName:`) and system-font icon characters across iOS IME sources.
do {
    let sourcesDir = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Sources/KeyTaoIOSIME", isDirectory: true)
    let forbiddenChars: [Character] = ["×", "↻", "▾", "⌄", "⌃", "→", "🌐", "⌫", "↵", "↩", "⏎", "⇧", "⇪", "✎", "⊘"]

    func isAllowedIconLine(_ line: String, file: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("//") || trimmed.hasPrefix("///") { return true }
        if line.contains("fallback:") || line.contains("fallback)") || line.contains("iconFont == nil") { return true }
        // Text dimensions / scale multipliers stay text
        if line.contains("\\(entry.width)×\\(entry.height)") || line.contains("%.1f×") { return true }
        // Key spec metadata & key-sign matchers (rendered via Tabler icons in drawKey)
        if file == "KeyTaoIOSConfig.swift" && line.contains("KeyTaoKeySpec(") { return true }
        if file == "KeyTaoIOSKeyboardView.swift" {
            if line.contains("[\"↵\", \"↩\", \"⏎\"]") || line.contains("[\"⇧\", \"⇪\"]") || line.contains("label == \"⌫\"") { return true }
            if line.contains("return shiftState == .locked ? \"⇪\"") { return true }
            if line.contains("label: \"⌫\"") || line.contains("label: \"↵\"") || line.contains("label: \"🌐\"") { return true }
        }
        return false
    }

    func scanSourceViolations(in text: String, file: String) -> [String] {
        var violations: [String] = []
        for (idx, rawLine) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("//") || trimmed.hasPrefix("///") { continue }
            if line.contains("systemName:") {
                violations.append("\(file):\(idx + 1) uses systemName:")
            }
            if !isAllowedIconLine(line, file: file) {
                for ch in forbiddenChars where line.contains(ch) {
                    violations.append("\(file):\(idx + 1) uses system icon char '\(ch)'")
                }
            }
        }
        return violations
    }

    // Prove the guard catches synthetic violations
    expect(!scanSourceViolations(in: "let i = UIImage(systemName: \"xmark\")", file: "Test.swift").isEmpty, true, "guard catches systemName:")
    expect(!scanSourceViolations(in: "let t = \"中文 → 英文\"", file: "Test.swift").isEmpty, true, "guard catches raw arrow char")
    expect(!scanSourceViolations(in: "let b = \"译 ▾\"", file: "Test.swift").isEmpty, true, "guard catches raw chevron char")
    expect(scanSourceViolations(in: "let s = \"图片 \\(entry.width)×\\(entry.height)\"", file: "Test.swift").isEmpty, true, "guard allows dimension ×")

    let swiftFiles = (try FileManager.default.contentsOfDirectory(at: sourcesDir, includingPropertiesForKeys: nil))
        .filter { $0.pathExtension == "swift" }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
    var allViolations: [String] = []
    for url in swiftFiles {
        let content = try String(contentsOf: url, encoding: .utf8)
        allViolations.append(contentsOf: scanSourceViolations(in: content, file: url.lastPathComponent))
    }
    expect(allViolations, [], "iOS IME sources must not use SF Symbols or system icon characters")
}

// Edited keys: shared key_actions.json, generated edited_key_shapes.json, R3, R4, R5, C, D.
do {
    struct SharedTapCase: Decodable {
        let name: String
        let key: KeyTaoKeySpec
        let language: String
        let layer: String
        let expected: KeyTaoKeyCommand
    }
    struct SharedStackCase: Decodable {
        let name: String
        let item: KeyTaoKeyStackItem
        let language: String
        let layer: String
        let expected: KeyTaoKeyCommand
    }
    struct SharedAlternateCase: Decodable {
        let name: String
        let key: KeyTaoKeySpec
        let language: String
        let layer: String
        let expectedFirst: KeyTaoKeyCommand?
        let expectedCount: Int
    }
    struct SharedKeyActionsFixture: Decodable {
        let tapCases: [SharedTapCase]
        let stackCases: [SharedStackCase]
        let alternateCases: [SharedAlternateCase]
    }

    let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // KeyboardConfigTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // keytao-ios-ime
        .deletingLastPathComponent() // crates
        .deletingLastPathComponent() // repo root
    let keyActionsURL = repoRoot.appendingPathComponent("crates/keytao-theme/fixtures/key_actions.json")
    let keyActionsData = try Data(contentsOf: keyActionsURL)
    let fixture = try JSONDecoder().decode(SharedKeyActionsFixture.self, from: keyActionsData)
    expect(fixture.tapCases.count > 30, true, "key_actions.json tapCases loaded")

    func isSym(_ layer: String) -> Bool { layer == "symbols" || layer.hasPrefix("symbols_") }

    for tc in fixture.tapCases {
        let actual = keyTaoResolveTapCommand(tc.key, english: tc.language == "en", isSymbolLayer: isSym(tc.layer))
        expect(actual, tc.expected, "tapCase \(tc.name)")
    }
    for sc in fixture.stackCases {
        let actual = keyTaoResolveStackItemCommand(sc.item, english: sc.language == "en", isSymbolLayer: isSym(sc.layer))
        expect(actual, sc.expected, "stackCase \(sc.name)")
    }
    for ac in fixture.alternateCases {
        let actual = keyTaoResolveExplicitAlternates(ac.key, english: ac.language == "en", isSymbolLayer: isSym(ac.layer))
        expect(actual.count, ac.expectedCount, "altCase count \(ac.name)")
        expect(actual.first?.command, ac.expectedFirst, "altCase first \(ac.name)")
    }

    // Generated edited_key_shapes.json from KeyboardDraft across all built-in key shapes.
    struct EditedShapeExpected: Decodable {
        let tap: KeyTaoKeyCommand
        let longPress: KeyTaoKeyCommand?
        let swipeUp: KeyTaoKeyCommand?
        let swipeDown: KeyTaoKeyCommand?
        let swipeLeft: KeyTaoKeyCommand?
        let swipeRight: KeyTaoKeyCommand?
        let drawnLabel: String
        let alternatesCount: Int
        let firstAlternate: KeyTaoKeyCommand?
    }
    struct EditedShapeCase: Decodable {
        let name: String
        let language: String
        let layer: String
        let key: KeyTaoKeySpec
        let expected: EditedShapeExpected
    }
    struct EditedShapesFixture: Decodable {
        let cases: [EditedShapeCase]
    }
    let shapesURL = repoRoot.appendingPathComponent("crates/keytao-theme/fixtures/edited_key_shapes.json")
    let shapesData = try Data(contentsOf: shapesURL)
    let shapesFixture = try JSONDecoder().decode(EditedShapesFixture.self, from: shapesData)
    expect(shapesFixture.cases.count > 200, true, "edited_key_shapes.json loaded")

    for c in shapesFixture.cases {
        let english = c.language == "en"
        let sym = isSym(c.layer)
        let tap = keyTaoResolveTapCommand(c.key, english: english, isSymbolLayer: sym)
        expect(tap, c.expected.tap, "shape tap \(c.name)")

        let alts = keyTaoResolveExplicitAlternates(c.key, english: english, isSymbolLayer: sym)
        expect(alts.count, c.expected.alternatesCount, "shape altsCount \(c.name)")
        expect(alts.first?.command, c.expected.firstAlternate, "shape firstAlt \(c.name)")

        let isBackspace = tap.type == KeyTaoCommandType.backspace
        let effectiveLp: KeyTaoKeyCommand?
        if let first = alts.first {
            effectiveLp = first.command
        } else if english, let alp = c.key.asciiLongPress {
            effectiveLp = alp
        } else if let lp = c.key.longPress {
            effectiveLp = lp
        } else if !isBackspace, let hint = c.key.hint, hint.count == 1 {
            effectiveLp = .input(hint)
        } else {
            effectiveLp = nil
        }
        expect(effectiveLp, c.expected.longPress, "shape longPress \(c.name)")

        let actualSwipeUp: KeyTaoKeyCommand? = c.key.swipeUp ?? (isBackspace ? nil : (
            (english ? c.key.asciiLongPress : nil) ?? c.key.longPress ?? (c.key.hint?.count == 1 ? .input(c.key.hint!) : nil)
        ))
        expect(actualSwipeUp, c.expected.swipeUp, "shape swipeUp \(c.name)")
        expect(c.key.swipeDown, c.expected.swipeDown, "shape swipeDown \(c.name)")
        expect(c.key.swipeLeft, c.expected.swipeLeft, "shape swipeLeft \(c.name)")
        expect(c.key.swipeRight, c.expected.swipeRight, "shape swipeRight \(c.name)")

        let drawn = keyTaoDisplayLabel(
            c.key,
            command: tap,
            english: english,
            shiftState: .off,
            schemaName: "方案名",
            returnKeyLabel: "发送",
            categorizedSymbolKeyboard: false,
            emojiSearchEnglish: false,
            modeHintEnglishText: "En",
            modeHintChineseText: "中"
        )
        expect(drawn, c.expected.drawnLabel, "shape drawnLabel \(c.name)")
    }

    // R3: normalizeRows and normalizeNumberRows touch only unedited keys.
    let norm = load(#"""
    {
      "rows": [[
        {"label": "，", "value": "，"},
        {"label": "，", "value": ";"},
        {"label": "。", "value": "。", "action": {"type": "edit", "value": "paste"}}
      ]],
      "numberRows": [[
        {"label": "#+="},
        {"label": "#+=", "value": "custom"},
        {"label": "#+=", "action": {"type": "edit", "value": "copy"}}
      ]]
    }
    """#)!
    expect(norm.rows[0][0].asciiValue, ",", "R3 unedited ， gets asciiValue")
    expect(norm.rows[0][1].asciiValue, nil as String?, "R3 edited ， value keeps asciiValue nil")
    expect(norm.rows[0][2].asciiValue, nil as String?, "R3 edited 。 action keeps asciiValue nil")
    expect(norm.numberRows[0][0].action?.type, KeyTaoCommandType.keyboardMode, "R3 unedited #+= becomes keyboardMode")
    expect(norm.numberRows[0][1].action, nil as KeyTaoKeyCommand?, "R3 edited #+= value stays input")
    expect(norm.numberRows[0][2].action?.type, KeyTaoCommandType.edit, "R3 edited #+= action stays edit")

    // R4 & D: Space, Enter, Shift, Backspace display & icon rules; ABC stays ABC.
    func labelFor(
        _ key: KeyTaoKeySpec,
        english: Bool = false,
        shiftState: KeyTaoShiftState = .off
    ) -> String {
        keyTaoDisplayLabel(
            key,
            command: keyTaoResolveTapCommand(key, english: english, isSymbolLayer: false),
            english: english,
            shiftState: shiftState,
            schemaName: "键道6",
            returnKeyLabel: "发送",
            categorizedSymbolKeyboard: false,
            emojiSearchEnglish: false,
            modeHintEnglishText: "En",
            modeHintChineseText: "中"
        )
    }
    let spaceAct = KeyTaoKeyCommand(type: KeyTaoCommandType.space, value: nil, fallbackValue: nil)
    let enterAct = KeyTaoKeyCommand(type: KeyTaoCommandType.enter, value: nil, fallbackValue: nil)
    let shiftAct = KeyTaoKeyCommand(type: KeyTaoCommandType.shift, value: nil, fallbackValue: nil)
    let bsAct = KeyTaoKeyCommand(type: KeyTaoCommandType.backspace, value: nil, fallbackValue: nil)

    expect(labelFor(KeyTaoKeySpec(label: "空格", weight: 4.2, action: spaceAct)), "键道6", "R4 wide 空格 replaced")
    expect(labelFor(KeyTaoKeySpec(label: "", weight: 1.0, action: spaceAct)), "键道6", "R4 empty space replaced")
    expect(labelFor(KeyTaoKeySpec(label: "Space", weight: 1.0, action: spaceAct)), "键道6", "R4 Space replaced")
    expect(labelFor(KeyTaoKeySpec(label: "スペース", weight: 1.0, action: spaceAct)), "键道6", "R4 スペース replaced")
    expect(labelFor(KeyTaoKeySpec(label: "空白", weight: 3.0, action: spaceAct)), "键道6", "R4 wide 空白 replaced")
    expect(labelFor(KeyTaoKeySpec(label: "空白", weight: 0.72, action: spaceAct)), "空白", "R4 narrow 空白 stays 空白")
    expect(labelFor(KeyTaoKeySpec(label: "我的空格", weight: 4.2, action: spaceAct)), "我的空格", "R4 custom space label stays")

    for def in ["", "\u{21B5}", "\u{21A9}", "\u{23CE}", "换行", "回车", "确认", "Return", "Enter"] {
        expect(labelFor(KeyTaoKeySpec(label: def, action: enterAct)), "发送", "R4 default enter \(def) replaced")
    }
    expect(labelFor(KeyTaoKeySpec(label: "冲", action: enterAct)), "冲", "R4 custom enter label stays")

    let abcKey = KeyTaoKeySpec(label: "ABC", action: KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: "letters", fallbackValue: nil))
    expect(labelFor(abcKey), "ABC", "D: ABC targeting letters stays ABC")

    let shiftCustom = KeyTaoKeySpec(label: "大写", action: shiftAct)
    expect(keyTaoShouldUseShiftIcon(shiftCustom, label: "大写"), false, "R4 shift custom label shows text")
    expect(labelFor(shiftCustom, shiftState: .locked), "大写", "R4 shift custom label stays when locked")
    expect(keyTaoShouldUseShiftIcon(KeyTaoKeySpec(label: "", action: shiftAct), label: ""), true, "R4 shift empty label shows icon")
    expect(keyTaoShouldUseShiftIcon(KeyTaoKeySpec(label: "大写", icon: "filled", action: shiftAct), label: "大写"), true, "R4 shift explicit filled icon")
    expect(keyTaoShouldUseShiftIcon(KeyTaoKeySpec(label: "\u{21E7}", icon: "label", action: shiftAct), label: "\u{21E7}"), false, "R4 shift icon=label stays text")

    let bsCustom = KeyTaoKeySpec(label: "删", action: bsAct)
    expect(keyTaoShouldUseBackspaceIcon(bsCustom, label: "删"), false, "R4 backspace custom label shows text")
    expect(keyTaoShouldUseBackspaceIcon(KeyTaoKeySpec(label: "", action: bsAct), label: ""), true, "R4 backspace empty label shows icon")
    expect(keyTaoShouldUseBackspaceIcon(KeyTaoKeySpec(label: "删", icon: "outline", action: bsAct), label: "删"), true, "R4 backspace explicit outline icon")
    expect(keyTaoShouldUseBackspaceIcon(KeyTaoKeySpec(label: "\u{232B}", icon: "label", action: bsAct), label: "\u{232B}"), false, "R4 backspace icon=label stays text")

    // C: backspace longPress always activates when configured and ignores hint.
    let bsHintOnly = KeyTaoKeySpec(label: "\u{232B}", hint: "行", action: bsAct, swipeUp: .edit("clearAll"))
    expect(keyTaoHasConfiguredBackspaceLongPress(bsHintOnly, english: false), false, "C backspace hint does not activate longPress")
    expect(keyTaoResolveExplicitAlternates(bsHintOnly, english: false, isSymbolLayer: false).isEmpty, true, "C backspace hint produces no alternates")
    let bsWithLp = KeyTaoKeySpec(label: "\u{232B}", hint: "行", action: bsAct, swipeUp: .edit("clearAll"), longPress: .edit("clearAll"))
    expect(keyTaoHasConfiguredBackspaceLongPress(bsWithLp, english: false), true, "C backspace explicit longPress activates even if == swipeUp")

    // M1, M2, M4, M5, M8, Small 1, 2, 3, 5, 7 regression checks on iOS:
    expect(
        keyTaoNormalizeDispatchedCommand(.edit("clearAll"), isBackspaceKey: true),
        KeyTaoKeyCommand(type: KeyTaoCommandType.backspaceGesture, value: "deleteAll", fallbackValue: "1"),
        "M1: Backspace edit:clearAll normalizes to backspaceGesture deleteAll"
    )
    expect(
        keyTaoNormalizeDispatchedCommand(.edit("clearAll"), isBackspaceKey: false),
        .edit("clearAll"),
        "M1: non-Backspace edit:clearAll keeps edit:clearAll"
    )
    expect(
        keyTaoDisplayLabel(
            KeyTaoKeySpec(label: "发送", action: enterAct),
            command: enterAct,
            english: false,
            shiftState: .off,
            schemaName: "键道6",
            returnKeyLabel: "搜索",
            categorizedSymbolKeyboard: false,
            emojiSearchEnglish: false,
            modeHintEnglishText: "En",
            modeHintChineseText: "中"
        ),
        "搜索",
        "M2: Enter 发送 adopts field returnKeyLabel 搜索"
    )
    let enterSendForced = KeyTaoKeySpec(label: "发送", icon: "label", action: enterAct)
    expect(
        keyTaoDisplayLabel(
            enterSendForced,
            command: enterAct,
            english: false,
            shiftState: .off,
            schemaName: "键道6",
            returnKeyLabel: "搜索",
            categorizedSymbolKeyboard: false,
            emojiSearchEnglish: false,
            modeHintEnglishText: "En",
            modeHintChineseText: "中"
        ),
        "发送",
        "M2: Enter with icon=label keeps literal 发送"
    )
    expect(
        keyTaoAccessibilityLabel(
            enterSendForced,
            command: enterAct,
            displayLabel: "发送",
            english: false,
            shiftState: .off,
            temporaryEnglishActive: false,
            returnKeyLabel: "搜索"
        ),
        "发送",
        "M2/Small 5: Enter with icon=label uses text for VoiceOver"
    )
    let pickerCustom = KeyTaoKeySpec(label: "切", icon: "label", action: KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardPicker, value: nil, fallbackValue: nil))
    expect(keyTaoShowsCustomFunctionKeyText(pickerCustom, actionType: KeyTaoCommandType.keyboardPicker, rawLabel: "切"), true, "Small 2: keyboardPicker custom text")
    expect(
        keyTaoAccessibilityLabel(pickerCustom, command: pickerCustom.action!, displayLabel: "切", english: false, shiftState: .off, temporaryEnglishActive: false, returnKeyLabel: nil),
        "切",
        "Small 5: keyboardPicker custom accessibility label"
    )
    let dismissCustom = KeyTaoKeySpec(label: "藏", icon: "label", action: KeyTaoKeyCommand(type: KeyTaoCommandType.dismissKeyboard, value: nil, fallbackValue: nil))
    expect(keyTaoShowsCustomFunctionKeyText(dismissCustom, actionType: KeyTaoCommandType.dismissKeyboard, rawLabel: "藏"), true, "Small 2: dismissKeyboard custom text")
    let spaceCustom = KeyTaoKeySpec(label: "我的空格", weight: 4.0, action: spaceAct)
    expect(
        keyTaoAccessibilityLabel(spaceCustom, command: spaceAct, displayLabel: "我的空格", english: false, shiftState: .off, temporaryEnglishActive: false, returnKeyLabel: nil),
        "我的空格",
        "Small 5: custom Space label used for VoiceOver"
    )
    expect(
        keyTaoResolveExplicitAlternates(KeyTaoKeySpec(label: "a", value: "a", hint: "   "), english: false, isSymbolLayer: false).isEmpty,
        true,
        "M4: space-only hint counts as none"
    )
    let m5Sym = KeyTaoKeySpec(label: "，", value: "，", action: .directInput("！"), asciiValue: ",")
    expect(
        keyTaoResolveTapCommand(m5Sym, english: true, isSymbolLayer: true),
        .directInput(","),
        "M5: English symbol key prefers asciiValue over Chinese action"
    )
    let enOnlyLp = KeyTaoKeySpec(label: "a", value: "a", asciiLongPress: .input("@"))
    expect(keyTaoHasConfiguredLongPress(enOnlyLp, english: false), false, "M8: asciiLongPress ignored in Chinese")
    expect(keyTaoHasConfiguredLongPress(enOnlyLp, english: true), true, "M8: asciiLongPress active in English")
    let editedToPaste = KeyTaoKeySpec(label: "paste", value: "a", action: .edit("paste"))
    expect(
        keyTaoDisplayLabel(editedToPaste, command: .edit("paste"), english: false, shiftState: .once, schemaName: "键道6", returnKeyLabel: nil, categorizedSymbolKeyboard: false, emojiSearchEnglish: false, modeHintEnglishText: "En", modeHintChineseText: "中"),
        "paste",
        "Small 3: key edited to edit:paste does not uppercase under Shift"
    )
    let punctToA = KeyTaoKeySpec(label: "a", value: "，", action: .input("a"))
    expect(
        keyTaoDisplayLabel(punctToA, command: .input("a"), english: false, shiftState: .once, schemaName: "键道6", returnKeyLabel: nil, categorizedSymbolKeyboard: false, emojiSearchEnglish: false, modeHintEnglishText: "En", modeHintChineseText: "中"),
        "A",
        "Small 3: key edited to input(a) uppercases under Shift"
    )
    let bsSwipeKey = KeyTaoSwipeKey<KeyTaoKeyCommand>(swipeUp: nil, swipeDown: nil, swipeLeft: nil, swipeRight: nil, asciiLongPress: nil, longPress: .edit("paste"), hint: nil)
    expect(
        keyTaoSwipeCommand(.down, key: bsSwipeKey, english: false, flickKeysEnabled: true, tap: bsAct, isBackspace: true, input: KeyTaoKeyCommand.input),
        bsAct,
        "Small 7: Backspace swipeDown without swipeDown does not run longPress paste"
    )
}

// Permanent upgrade matrix (3.0.4 and alpha.1..alpha.4) + per-field damaged tests.
do {
    let candidates = [
        "../keytao-theme/testdata/upgrade-matrix.json.gz",
        "crates/keytao-theme/testdata/upgrade-matrix.json.gz",
        "../../crates/keytao-theme/testdata/upgrade-matrix.json.gz",
    ]
    guard let matrixPath = candidates.first(where: { FileManager.default.fileExists(atPath: $0) }) else {
        failures.append("upgrade-matrix.json.gz not found from \(FileManager.default.currentDirectoryPath)")
        exit(1)
    }
    let attrs = try FileManager.default.attributesOfItem(atPath: matrixPath)
    let gzSize = (attrs[.size] as? NSNumber)?.intValue ?? 0
    expect(gzSize <= 300 * 1024, true, "upgrade matrix compressed size <= 300 KB (got \(gzSize))")

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/gunzip")
    proc.arguments = ["-c", matrixPath]
    let pipe = Pipe()
    proc.standardOutput = pipe
    try proc.run()
    let rawData = pipe.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()
    expect(proc.terminationStatus, 0, "gunzip matrix exited 0")

    let matrix = try JSONSerialization.jsonObject(with: rawData) as! [String: Any]
    let entries = matrix["entries"] as! [[String: Any]]
    expect(entries.count, 5, "upgrade matrix has 5 versions (3.0.4 + alpha.1..alpha.4)")

    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("keytao-ios-upg-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    for entry in entries {
        let version = entry["version"] as! String
        let supportsGaps = entry["supportsGaps"] as? Bool ?? false
        let kbObj = entry["keyboard"] as! [String: Any]
        let oldTyped = kbObj["oldTyped"] as! [String: Any]
        let oldTypedData = try JSONSerialization.data(withJSONObject: oldTyped)
        let oldTypedJson = String(data: oldTypedData, encoding: .utf8)!
        let iosSettings = entry["iosSettings"] as! [String: Any]
        let iosSettingsURL = tempDir.appendingPathComponent("ios_ime_\(version).json")
        try JSONSerialization.data(withJSONObject: iosSettings).write(to: iosSettingsURL)

        let config = KeyTaoIOSImeConfig.load(resolvedKeyboardJson: oldTypedJson, userConfigURL: iosSettingsURL)
        expect(config.id, oldTyped["id"] as! String, "\(version) id")
        expect(config.name, oldTyped["name"] as! String, "\(version) name")
        expect(config.numberRow, oldTyped["numberRow"] as! String, "\(version) numberRow")
        expect(Int(config.keyboardHeightDp.rounded()), Int((oldTyped["height"] as! Double).rounded()), "\(version) height")
        expect(Int(config.candidateBarHeightDp.rounded()), Int((oldTyped["candidateBarHeight"] as! Double).rounded()), "\(version) candidateBarHeight")
        expect(Int(config.horizontalGapDp.rounded()), Int((oldTyped["horizontalGap"] as! Double).rounded()), "\(version) horizontalGap")
        expect(Int(config.verticalGapDp.rounded()), Int((oldTyped["verticalGap"] as! Double).rounded()), "\(version) verticalGap")
        expect(Int(config.outerInsetDp.rounded()), Int((oldTyped["outerInset"] as! Double).rounded()), "\(version) outerInset")
        expect(Int(config.maxKeyHeightDp.rounded()), Int((oldTyped["maxKeyHeight"] as! Double).rounded()), "\(version) maxKeyHeight")

        let expectedRows = oldTyped["rows"] as! [[[String: Any]]]
        let expectedFirst = expectedRows[0][0]
        let actualFirst = config.rows[0][0]
        expect(actualFirst.label, expectedFirst["label"] as! String, "\(version) letter label")
        expect(actualFirst.value, expectedFirst["value"] as? String, "\(version) letter value")
        expect(actualFirst.swipeUp?.value, "上", "\(version) swipeUp")
        expect(actualFirst.swipeDown?.value, "下", "\(version) swipeDown")
        expect(actualFirst.swipeLeft?.value, "左", "\(version) swipeLeft")
        expect(actualFirst.swipeRight?.value, "右", "\(version) swipeRight")
        expect(actualFirst.longPress?.value, "长", "\(version) longPress")
        expect(actualFirst.alternates?.map(\.label) ?? [], ["备1", "备2"], "\(version) alternates")
        if supportsGaps {
            expect(actualFirst.gapLeft, 0.25, "\(version) gapLeft")
            expect(actualFirst.gapRight, 0.5, "\(version) gapRight")
        }

        let stackKey = config.numberRows[0].first { !($0.stack?.isEmpty ?? true) }
        expect(stackKey?.stack?.first?.label, "±", "\(version) stack first")
        expect(config.numberRows[0].contains { $0.label == "壹" && $0.value == "壹" }, true, "\(version) number layer 壹")
        expect(config.symbolRows.flatMap { $0 }.contains { $0.label == "※" && $0.value == "※" }, true, "\(version) symbol layer ※")

        // iOS runtime settings survive.
        expect(config.hapticsEnabled, false, "\(version) hapticsEnabled")
        expect(config.hapticIntensity, 68, "\(version) hapticIntensity")
        expect(config.enterKeyBehavior, "newline", "\(version) enterKeyBehavior")
        expect(config.keyPreviewEnabled, false, "\(version) keyPreviewEnabled")
        expect(config.longPressDelayMs, 420, "\(version) longPressDelayMs")
        expect(config.keyboardHeightScale, 115, "\(version) keyboardHeightScale")
        expect(config.deleteSpeed, "fast", "\(version) deleteSpeed")
        expect(config.englishMode, "ascii", "\(version) englishMode")
        expect(config.backspaceGestureMode, "selectThenDelete", "\(version) backspaceGestureMode")
        expect(config.keySoundEnabled, true, "\(version) keySoundEnabled")
        expect(config.keySoundVolume, 55, "\(version) keySoundVolume")
        expect(config.keyHintVisible, false, "\(version) keyHintVisible")
        expect(config.mnemonicHintsEnabled, true, "\(version) mnemonicHintsEnabled")
        expect(config.flickKeysEnabled, false, "\(version) flickKeysEnabled")
        expect(config.numberRowEnabled, true, "\(version) numberRowEnabled")
        expect(config.doubleSpacePeriodEnabled, false, "\(version) doubleSpacePeriodEnabled")
        expect(config.symbolAutoReturn, true, "\(version) symbolAutoReturn")
        expect(config.phrases, ["短语-\(version)", "收到"], "\(version) phrases")
        expect(config.clipboardHistoryLimit, 80, "\(version) clipboardHistoryLimit")
        expect(config.clipboardSuggestionEnabled, false, "\(version) clipboardSuggestionEnabled")
    }

    // One damaged-field test per kind of field on iOS: only that field/key is lost, no bundle layer replaces anything.
    let baseObj: [String: Any] = [
        "id": "my.ios_dmg",
        "name": "苹果容错",
        "numberRow": "embedded",
        "height": 266,
        "candidateBarHeight": 56,
        "horizontalGap": 6,
        "verticalGap": 7,
        "outerInset": 9,
        "maxKeyHeight": 58,
        "rows": [[
            [
                "label": "甲",
                "value": "a",
                "weight": 1.5,
                "gapLeft": 0.5,
                "rowSpan": 2,
                "stackItemHeight": 42,
                "swipeUp": ["type": "input", "value": "上"],
                "longPress": ["type": "directInput", "value": "长"],
                "alternates": [["label": "备A", "value": "备A"]],
                "stack": [["label": "堆A", "value": "堆A"]],
                "slots": ["topLeft": "左"],
                "mnemonic": ["top": "助"],
            ] as [String: Any],
            ["label": "乙", "value": "b"],
        ]],
        "numberRows": [[["label": "壹", "value": "1"]]],
        "symbolRows": [[["label": "※", "value": "※"]]],
        "layers": ["custom_only": [[["label": "层", "value": "L"]]]],
    ]

    let damagedRuntimeURL = tempDir.appendingPathComponent("ios_ime_damaged.json")
    try Data(#"{"hapticIntensity": 77, "keyboardHeightScale": "bad", "longPressDelayMs": "bad"}"#.utf8).write(to: damagedRuntimeURL)

    // 42, the old default, was stored with every other setting: nobody chose it.
    let strengthURL = tempDir.appendingPathComponent("ios_ime_strength.json")
    let baseJson = String(data: try JSONSerialization.data(withJSONObject: baseObj), encoding: .utf8)!
    for (stored, strength) in [("{}", 60), (#"{"haptics":{"intensity":42}}"#, 60), (#"{"hapticIntensity":42}"#, 60),
                               (#"{"haptics":{"intensity":20}}"#, 20), (#"{"haptics":{"intensity":43}}"#, 43)] {
        try Data(stored.utf8).write(to: strengthURL)
        for layout in [baseJson, nil] {
            let config = KeyTaoIOSImeConfig.load(resolvedKeyboardJson: layout, userConfigURL: strengthURL)
            expect(config.hapticIntensity, strength, "vibration strength of \(stored)")
        }
    }

    let mutations: [(String, (inout [String: Any]) -> Void)] = [
        ("numberRow", { $0["numberRow"] = "always" }),
        ("height", { $0["height"] = "tall" }),
        ("floating", { $0["floating"] = "bad" }),
        ("phrases", { $0["phrases"] = "bad" }),
        ("toolbarButtons", { $0["toolbarButtons"] = [["bad": 1], ["id": "ai"]] }),
        ("key_weight", {
            var rows = $0["rows"] as! [[[String: Any]]]; rows[0][0]["weight"] = "wide"; $0["rows"] = rows
        }),
        ("key_gapLeft", {
            var rows = $0["rows"] as! [[[String: Any]]]; rows[0][0]["gapLeft"] = "bad"; $0["rows"] = rows
        }),
        ("key_rowSpan", {
            var rows = $0["rows"] as! [[[String: Any]]]; rows[0][0]["rowSpan"] = "two"; $0["rows"] = rows
        }),
        ("key_stackItemHeight", {
            var rows = $0["rows"] as! [[[String: Any]]]; rows[0][0]["stackItemHeight"] = "bad"; $0["rows"] = rows
        }),
        ("key_action", {
            var rows = $0["rows"] as! [[[String: Any]]]; rows[0][0]["action"] = 123; $0["rows"] = rows
        }),
        ("key_swipeUp", {
            var rows = $0["rows"] as! [[[String: Any]]]; rows[0][0]["swipeUp"] = [:]; $0["rows"] = rows
        }),
        ("key_longPress", {
            var rows = $0["rows"] as! [[[String: Any]]]; rows[0][0]["longPress"] = true; $0["rows"] = rows
        }),
        ("key_alternates", {
            var rows = $0["rows"] as! [[[String: Any]]]; rows[0][0]["alternates"] = [["bad": 1], ["label": "备A", "value": "备A"]]; $0["rows"] = rows
        }),
        ("key_stack", {
            var rows = $0["rows"] as! [[[String: Any]]]; rows[0][0]["stack"] = ["bad", ["label": "堆A", "value": "堆A"]]; $0["rows"] = rows
        }),
        ("key_slots", {
            var rows = $0["rows"] as! [[[String: Any]]]; rows[0][0]["slots"] = "bad"; $0["rows"] = rows
        }),
        ("key_mnemonic", {
            var rows = $0["rows"] as! [[[String: Any]]]; rows[0][0]["mnemonic"] = 42; $0["rows"] = rows
        }),
        ("bad_key_in_rows", {
            var rows = $0["rows"] as! [[Any]]; rows[0].append(["noLabel": 1]); $0["rows"] = rows
        }),
        ("bad_key_in_numberRows", {
            var rows = $0["numberRows"] as! [[Any]]; rows[0].append("bad-key"); $0["numberRows"] = rows
        }),
        ("bad_key_in_symbolRows", {
            var rows = $0["symbolRows"] as! [[Any]]; rows[0].append(123); $0["symbolRows"] = rows
        }),
        ("bad_key_in_layer", {
            $0["layers"] = ["custom_only": [[["label": "层", "value": "L"], ["bad": 1]]]]
        }),
    ]

    for (name, mutate) in mutations {
        var copy = baseObj
        mutate(&copy)
        let data = try JSONSerialization.data(withJSONObject: copy)
        let json = String(data: data, encoding: .utf8)!
        let parsed = KeyTaoIOSImeConfig.load(resolvedKeyboardJson: json, userConfigURL: damagedRuntimeURL)
        expect(parsed.id, "my.ios_dmg", "\(name) id")
        expect(parsed.rows[0][0].label, "甲", "\(name) first key")
        expect(parsed.rows[0][1].label, "乙", "\(name) second key")
        expect(parsed.numberRows[0][0].label, "壹", "\(name) numberRows")
        expect(parsed.symbolRows[0][0].label, "※", "\(name) symbolRows")
        expect(parsed.customRows["custom_only"]?[0][0].label, "层", "\(name) custom layer")
        expect(parsed.hapticIntensity, 77, "\(name) valid runtime setting survives bad sibling field")
        if name != "height" { expect(Int(parsed.keyboardHeightDp.rounded()), 266, "\(name) height") }
        if name != "numberRow" { expect(parsed.numberRow, "embedded", "\(name) numberRow") }
        if name != "key_swipeUp" { expect(parsed.rows[0][0].swipeUp?.value, "上", "\(name) swipeUp") }
        if name != "key_longPress" { expect(parsed.rows[0][0].longPress?.value, "长", "\(name) longPress") }
    }
}

// M8 + Small 1: omitted asciiRows uses config.rows across every layer function,
// and damaged sub-fields inside slots/mnemonic/action/keyGroups/phrases do not drop siblings.
do {
    let noAsciiJson = """
    {
      "id": "my.no_ascii",
      "name": "纯自定义",
      "rows": [[{"label": "自", "value": "z"}]],
      "numberRows": [[{"label": "壹", "value": "1"}]],
      "symbolRows": [[{"label": "※", "value": "※"}]]
    }
    """
    let cfg = KeyTaoIOSImeConfig.load(resolvedKeyboardJson: noAsciiJson, userConfigURL: nil)
    expect(cfg.rows(for: .letters, english: true).first?.first?.label, "自", "omitted asciiRows English mode uses config.rows")
    expect(cfg.asciiRows.first?.first?.label, "自", "omitted asciiRows populates config.asciiRows from rows")
    var direct = cfg
    direct.asciiRows = []
    expect(direct.rows(for: .letters, english: true).first?.first?.label, "自", "rows(for:english:) with empty asciiRows uses rows")

    let subfieldJson = """
    {
      "id": "my.subfields",
      "name": "子字段容错",
      "phrases": ["保留", 123],
      "keyGroups": {
        "g1": {
          "light": {"background": "#112233", "foreground": 999},
          "dark": {"background": "#445566"}
        },
        "bad": 42
      },
      "rows": [[{
        "label": "甲",
        "value": "a",
        "slots": {"topLeft": "左", "bottomCenter": 123},
        "mnemonic": {"top": "助", "bottomLines": 456},
        "action": {"type": "input", "value": "甲", "fallbackValue": 789}
      }]]
    }
    """
    let sub = KeyTaoIOSImeConfig.load(resolvedKeyboardJson: subfieldJson, userConfigURL: nil)
    let key = sub.rows[0][0]
    expect(key.slots?.topLeft, "左", "slots.topLeft survives damaged bottomCenter")
    expect(key.mnemonic?.top, "助", "mnemonic.top survives damaged bottomLines")
    expect(key.action?.type, "input", "action.type survives damaged fallbackValue")
    expect(key.action?.value, "甲", "action.value survives damaged fallbackValue")
    expect(sub.keyGroups["g1"]?.light?.background, "#112233", "keyGroups light.background survives damaged foreground")
    expect(sub.keyGroups["g1"]?.dark?.background, "#445566", "keyGroups dark survives damaged light.foreground")
    expect(sub.phrases, ["保留"], "phrases keeps valid item despite damaged sibling")

    let allBadPhrases = KeyTaoIOSImeConfig.load(
        resolvedKeyboardJson: """
        {"id":"my.badp","phrases":[42],"rows":[[{"label":"甲","value":"a"}]]}
        """,
        userConfigURL: nil
    )
    expect(allBadPhrases.phrases, KeyTaoIOSImeConfig.fallback.phrases, "all-invalid phrases falls back to default")

    let emptyPhrases = KeyTaoIOSImeConfig.load(
        resolvedKeyboardJson: """
        {"id":"my.emptyp","phrases":[],"rows":[[{"label":"甲","value":"a"}]]}
        """,
        userConfigURL: nil
    )
    expect(emptyPhrases.phrases, [], "explicit empty phrases stays empty")
}

if failures.isEmpty {
    print("keyboard config tests passed (\(checks) checks)")
} else {
    for failure in failures {
        FileHandle.standardError.write(Data("FAIL \(failure)\n".utf8))
    }
    exit(1)
}
