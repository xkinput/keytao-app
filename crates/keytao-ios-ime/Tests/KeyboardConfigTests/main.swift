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
{"id":"test.kb","maxKeyHeight":54,"hintAlign":"center","bottomHintAlign":"sideways",
 "rows":[[{"label":"q","hint":"1","bottomHint":"Q","gapLeft":0.5,"gapRight":5,"futureField":{"x":1}},{"label":"w","gapLeft":0,"gapRight":-2}]],
 "asciiRows":[[{"label":"a","bottomHint":"@","gapRight":1}],[{"label":"b"}]]}
"""#)
expect(full?.id, "test.kb", "a keyboard with the new fields still decodes")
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

// Bundled keytao_ios_ime.json agrees on a/x/c/v edit longPress, symbol swipeUp, and English alternates.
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
        ("a", "☑", "selectAll", "@"),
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
    expect(keys["a"]?.asciiAlternates?.first?.label, "全选", "bundled a first asciiAlternate label")
    expect(keys["a"]?.asciiAlternates?.first?.action, KeyTaoKeyCommand.edit("selectAll"), "bundled a first asciiAlternate action")
    expect(keys["a"]?.asciiAlternates?.dropFirst().first?.value, "@", "bundled a second asciiAlternate value")
    expect(keys["c"]?.asciiAlternates?.first?.label, "复制", "bundled c first asciiAlternate label")
    expect(keys["c"]?.asciiAlternates?.first?.action, KeyTaoKeyCommand.edit("copy"), "bundled c first asciiAlternate action")
    expect(keys["c"]?.asciiAlternates?.dropFirst().first?.value, ":", "bundled c second asciiAlternate value")
}

// Edit hints ☑ ✂ ❐ ▣ use KeyTaoIcons and map to real glyphs in keytao_icons.ttf.
for hint in ["☑", "✂", "❐", "▣"] {
    expect(KeyTaoEditHintGlyphs.usesIconFont(hint), true, "edit hint \(hint) uses KeyTaoIcons")
}
for hint in ["#", "1", "@", "全选", ""] {
    expect(KeyTaoEditHintGlyphs.usesIconFont(hint), false, "plain hint \(hint) keeps text font")
}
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
        ("alphabet-chinese", 0xF8C5),
        ("alphabet-latin", 0xF1E1),
    ] {
        var char = UniChar(scalar)
        var glyph: CGGlyph = 0
        let mapped = CTFontGetGlyphsForCharacters(ctFont, &char, &glyph, 1)
        expect(mapped && glyph != 0, true, "keytao_icons.ttf maps \(label)")
    }
    var plainChar = UniChar(0x0023)
    var plainGlyph: CGGlyph = 0
    expect(CTFontGetGlyphsForCharacters(ctFont, &plainChar, &plainGlyph, 1), false, "keytao_icons.ttf does not map #")
}

if failures.isEmpty {
    print("keyboard config tests passed (\(checks) checks)")
} else {
    for failure in failures {
        FileHandle.standardError.write(Data("FAIL \(failure)\n".utf8))
    }
    exit(1)
}
