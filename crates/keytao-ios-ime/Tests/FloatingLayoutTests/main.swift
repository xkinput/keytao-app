import Foundation

// Decode tests for the floating / one-handed keyboard scale contract.
//
// `keytao-theme::mobile_layout` is the single source of truth for the mobile
// layout: it defaults landscape to 0.62 and sanitises portrait to 0.70..1.0 and
// landscape to 0.45..1.0. iOS decodes the very JSON that layer emits through
// `keytao_resolve_keyboard_json`, so the two clamps have to agree or the same
// keyboard.yaml renders differently on iOS than on Android.
//
// Run with `crates/keytao-ios-ime/test-floating-layout.sh`; the file under test
// is UIKit-free on purpose so this builds and runs on the host toolchain.

var failures: [String] = []

func expect(_ condition: Bool, _ message: String, line: Int = #line) {
    if !condition {
        failures.append("line \(line): \(message)")
    }
}

func expectScale(_ actual: CGFloat, _ expected: CGFloat, _ message: String, line: Int = #line) {
    if abs(actual - expected) > 0.0001 {
        failures.append("line \(line): \(message) (expected \(expected), got \(actual))")
    }
}

func decodeFloating(_ json: String, line: Int = #line) -> KeyTaoFloatingKeyboardConfig? {
    guard let data = json.data(using: .utf8) else {
        failures.append("line \(line): payload is not utf8")
        return nil
    }
    do {
        return try JSONDecoder().decode(KeyTaoFloatingKeyboardConfig.self, from: data)
    } catch {
        failures.append("line \(line): decode failed: \(error)")
        return nil
    }
}

// The `floating` object exactly as `MobileFloatingLayout::default()` serialises
// it (camelCase, keytao-theme/src/mobile_layout.rs).
let sharedDefaultJson = """
{"margin":8.0,"portrait":{"enabled":false,"scale":0.88},"landscape":{"enabled":true,"scale":0.62}}
"""

if let config = decodeFloating(sharedDefaultJson) {
    expectScale(config.marginDp, 8, "shared default margin must survive decoding")
    expect(!config.portrait.enabled, "shared default portrait floating is off")
    expectScale(config.portrait.scale, 0.88, "shared default portrait scale must survive decoding")
    expect(config.landscape.enabled, "shared default landscape floating is on")
    expectScale(
        config.landscape.scale,
        0.62,
        "shared default landscape scale must not be raised to the portrait floor"
    )
    expectScale(config.profile(isLandscape: true).scale, 0.62, "profile(isLandscape: true) picks landscape")
    expectScale(config.profile(isLandscape: false).scale, 0.88, "profile(isLandscape: false) picks portrait")
}

// Same fixture as keytao-theme's own sanitize test: both orientations asking
// for 0.42 must land on their own floor, not on a shared one.
if let config = decodeFloating(
    """
    {"margin":40,"portrait":{"enabled":true,"scale":0.42},"landscape":{"enabled":false,"scale":0.42}}
    """
) {
    expectScale(config.marginDp, 24, "margin is clamped to 24 like the shared layer")
    expectScale(config.portrait.scale, 0.70, "portrait floor is 0.70")
    expectScale(config.landscape.scale, 0.45, "landscape floor is 0.45")
}

if let config = decodeFloating(
    """
    {"portrait":{"scale":1.4},"landscape":{"scale":0.5}}
    """
) {
    expectScale(config.portrait.scale, 1.0, "scales are capped at 1.0")
    expectScale(config.landscape.scale, 0.5, "a landscape scale between the two floors is kept")
}

// keyboard.yaml is allowed to spell the scale as a percentage.
if let config = decodeFloating(
    """
    {"portrait":{"scale":88},"landscape":{"scale":62}}
    """
) {
    expectScale(config.portrait.scale, 0.88, "percentage portrait scale is normalised")
    expectScale(config.landscape.scale, 0.62, "percentage landscape scale is normalised")
}

// Missing keys fall back to the shared-layer defaults, not to iOS-only ones.
if let config = decodeFloating("{}") {
    expectScale(config.portrait.scale, KeyTaoFloatingKeyboardConfig.defaultPortraitScale, "portrait default")
    expectScale(config.landscape.scale, KeyTaoFloatingKeyboardConfig.defaultLandscapeScale, "landscape default")
    expectScale(config.landscape.scale, 0.62, "landscape default matches MobileFloatingLayout::default()")
}

// The persisted one-handed state runs through the same per-orientation floor,
// otherwise the store would silently widen a decoded landscape profile again.
let landscapeState = KeyTaoIOSKeyboardLayoutState(
    enabled: true,
    scale: 0.62,
    heightScale: 0.74,
    side: .right,
    orientation: .landscape
).normalized()
expectScale(landscapeState.scale, 0.62, "landscape layout state keeps 0.62")
expectScale(landscapeState.heightScale, 0.74, "landscape layout state keeps an independent height")

let landscapeTooSmall = KeyTaoIOSKeyboardLayoutState(
    enabled: true,
    scale: 0.20,
    heightScale: 0.20,
    side: .right,
    orientation: .landscape
).normalized()
expectScale(landscapeTooSmall.scale, 0.45, "landscape layout state floor is 0.45")
expectScale(
    landscapeTooSmall.heightScale,
    KeyTaoIOSKeyboardLayoutState.minimumHeightScale,
    "height uses its own floor"
)

let portraitState = KeyTaoIOSKeyboardLayoutState(
    enabled: true,
    scale: 0.62,
    heightScale: 1.25,
    side: .right,
    orientation: .portrait
).normalized()
expectScale(portraitState.scale, 0.70, "portrait layout state floor is 0.70")
expectScale(
    portraitState.heightScale,
    KeyTaoIOSKeyboardLayoutState.maximumHeightScale,
    "height uses its own ceiling"
)

let widestState = KeyTaoIOSKeyboardLayoutState(
    enabled: true,
    scale: 1.0,
    side: .right,
    orientation: .landscape
).normalized()
expectScale(
    widestState.scale,
    KeyTaoIOSKeyboardLayoutState.maximumScale,
    "the interactive resize stays below the screen edge"
)

let compactPortrait = KeyTaoIOSKeyboardSizing.defaultHeights(
    screenHeight: 667, candidateBarHeight: 50, rowCount: 4, verticalGap: 6, bottomInset: 0
)
expectScale(compactPortrait.keyboard + 50, 252, "SE3 portrait keeps more room for the host")
expect(
    (compactPortrait.keyboard - compactPortrait.verticalGap * 4) / 4 >= 44 - 0.0001,
    "SE3 letter rows keep at least a 44pt target"
)

let compactPortraitNumberRow = KeyTaoIOSKeyboardSizing.defaultHeights(
    screenHeight: 667, candidateBarHeight: 50, rowCount: 5, verticalGap: 6, bottomInset: 0
)
expectScale(compactPortraitNumberRow.keyboard, compactPortrait.keyboard, "SE3 number row shares the default height")
expectScale((compactPortraitNumberRow.keyboard - compactPortraitNumberRow.verticalGap * 5) / 5, 36, "five rows keep a 36pt target")

let tallPortrait = KeyTaoIOSKeyboardSizing.defaultHeights(
    screenHeight: 874, candidateBarHeight: 50, rowCount: 4, verticalGap: 6, bottomInset: 0
)
expectScale(tallPortrait.keyboard + 50, 280, "a taller phone uses the portrait ceiling")

let tablet = KeyTaoIOSKeyboardSizing.defaultHeights(
    screenHeight: 1194, wide: true, candidateBarHeight: 50, rowCount: 4, verticalGap: 6, bottomInset: 0
)
expectScale(tablet.keyboard + 50, 324, "a wide tablet uses the tablet ceiling")

let landscapeHeights = KeyTaoIOSKeyboardSizing.compactLandscapeHeights(
    screenHeight: 375, keyboardHeight: 266, candidateBarHeight: 52, rowCount: 4, verticalGap: 5
)
expectScale(landscapeHeights.keyboard + landscapeHeights.candidateBar, 206.25, "SE3 full keyboard uses 55% of the landscape screen")
let landscapeRowHeight = (landscapeHeights.keyboard - landscapeHeights.verticalGap * 4) / 4
expect(landscapeRowHeight >= 32, "SE3 letter rows remain tappable")
expect(landscapeHeights.candidateBar >= 32, "landscape toolbar remains tappable")

let numberRowHeights = KeyTaoIOSKeyboardSizing.compactLandscapeHeights(
    screenHeight: 375, keyboardHeight: 332.5, candidateBarHeight: 52, rowCount: 5, verticalGap: 5
)
expect(
    (numberRowHeights.keyboard - numberRowHeights.verticalGap * 5) / 5 >= 32 - 0.0001,
    "number row keeps at least the 32pt minimum"
)
expectScale(numberRowHeights.keyboard + numberRowHeights.candidateBar, 206.25, "SE3 number row respects the screen cap")

let alreadyShortHeights = KeyTaoIOSKeyboardSizing.compactLandscapeHeights(
    screenHeight: 375, keyboardHeight: 150, candidateBarHeight: 36, rowCount: 4, verticalGap: 4
)
expectScale(alreadyShortHeights.keyboard, 150, "already short keyboards keep their height")
expectScale(alreadyShortHeights.candidateBar, 36, "already short toolbars keep their height")

let shortNumberRowHeights = KeyTaoIOSKeyboardSizing.compactLandscapeHeights(
    screenHeight: 375, keyboardHeight: 170, candidateBarHeight: 36, rowCount: 5, verticalGap: 5
)
expectScale((shortNumberRowHeights.keyboard - shortNumberRowHeights.verticalGap * 5) / 5, 32, "small height settings cannot squeeze number keys below 32pt")

let largeGapHeights = KeyTaoIOSKeyboardSizing.compactLandscapeHeights(
    screenHeight: 375, keyboardHeight: 160, candidateBarHeight: 36, rowCount: 6, verticalGap: 24
)
expectScale(largeGapHeights.keyboard + largeGapHeights.candidateBar, 228, "large gaps cannot inflate the keyboard beyond the tappable row minimum")
expectScale(largeGapHeights.verticalGap, 0, "large gaps yield to tappable keys")

// Contract A: even row stack and bar item geometry across heights, row counts, and row gaps.
for height in [160, 238, 280, 340, 420] as [CGFloat] {
    for rowCount in [3, 4, 5] {
        for gap in [0, 6, 20] as [CGFloat] {
            let barHeight: CGFloat = 50
            let layout = KeyTaoIOSKeyboardSizing.rowLayout(
                availableHeight: height,
                rowCount: rowCount,
                verticalGap: gap,
                barHeight: barHeight
            )
            let bar = KeyTaoIOSKeyboardSizing.barGeometry(barHeight: barHeight, verticalGap: layout.verticalGap)
            expectScale(layout.barInset, bar.inset, "barInset matches barGeometry for H=\(height) R=\(rowCount) G=\(gap)")
            expectScale(bar.itemHeight, barHeight - 2 * bar.inset, "bar item height for H=\(height) R=\(rowCount) G=\(gap)")
            expectScale(bar.itemTop, bar.inset, "bar item centred for H=\(height) R=\(rowCount) G=\(gap)")
            let sum = layout.startOffset + CGFloat(rowCount) * layout.rowHeight + CGFloat(rowCount) * layout.verticalGap
            expectScale(sum, height, "row stack fits exactly for H=\(height) R=\(rowCount) G=\(gap)")
            let spaceBelowBar = (barHeight - (bar.itemTop + bar.itemHeight)) + layout.startOffset
            if layout.verticalGap >= bar.inset {
                expectScale(spaceBelowBar, layout.verticalGap, "gap below bar equals row gap for H=\(height) R=\(rowCount) G=\(gap)")
            } else {
                expectScale(spaceBelowBar, bar.inset, "small gap keeps minimum bar inset for H=\(height) R=\(rowCount) G=\(gap)")
                expectScale(layout.startOffset, 0, "small gap starts row 0 at bar bottom for H=\(height) R=\(rowCount) G=\(gap)")
            }
        }
    }
}

// Contract A exact examples ("Little room" and uncapped tall heights).
let tight4 = KeyTaoIOSKeyboardSizing.rowLayout(availableHeight: 160, rowCount: 4, verticalGap: 6, barHeight: 50)
expectScale(tight4.verticalGap, 4, "160 with 4 rows and G=6 shrinks gap to 4")
expectScale(tight4.rowHeight, 36, "160 with 4 rows and G=6 keeps 36pt rows")
expectScale(tight4.startOffset, 0, "160 with 4 rows and G=6 has startOffset 0")

let tight5 = KeyTaoIOSKeyboardSizing.rowLayout(availableHeight: 160, rowCount: 5, verticalGap: 6, barHeight: 50)
expectScale(tight5.verticalGap, 2, "160 with 5 rows and G=6 shrinks gap to 2")
expectScale(tight5.rowHeight, 30, "160 with 5 rows and G=6 shares room at 30pt")

let tightLargeGap5 = KeyTaoIOSKeyboardSizing.rowLayout(availableHeight: 238, rowCount: 5, verticalGap: 20, barHeight: 50)
expectScale(tightLargeGap5.verticalGap, 11.6, "238 with 5 rows and G=20 shrinks gap to 11.6")
expectScale(tightLargeGap5.startOffset, 1.6, "238 with 5 rows and G=20 starts at 1.6")
expectScale(tightLargeGap5.rowHeight, 35.68, "238 with 5 rows and G=20 gives 35.68pt rows")

let tall4 = KeyTaoIOSKeyboardSizing.rowLayout(availableHeight: 420, rowCount: 4, verticalGap: 6, barHeight: 50)
expectScale(tall4.verticalGap, 6, "420 keeps configured gap 6")
expectScale(tall4.rowHeight, 99, "420 grows rows evenly without 54pt cap")

let zeroGap4 = KeyTaoIOSKeyboardSizing.rowLayout(availableHeight: 160, rowCount: 5, verticalGap: 0, barHeight: 50)
expectScale(zeroGap4.verticalGap, 0, "configured gap 0 is never inflated to 2")
expectScale(zeroGap4.rowHeight, 32, "160 with 5 rows and G=0 gives 32pt rows")

// Direct assertion of barGeometry with theme keyInsetY (catches forcing iy=0 in barGeometry).
let iosBarDefault = KeyTaoIOSKeyboardSizing.barGeometry(barHeight: 50, verticalGap: 6, keyInsetY: 2.5)
expectScale(iosBarDefault.inset, 8.5, "barGeometry(50, G=6, iy=2.5) inset must be 8.5")
expectScale(iosBarDefault.itemTop, 8.5, "barGeometry(50, G=6, iy=2.5) itemTop must be 8.5")
expectScale(iosBarDefault.itemHeight, 33.0, "barGeometry(50, G=6, iy=2.5) itemHeight must be 33.0")

let androidBarDefault = KeyTaoIOSKeyboardSizing.barGeometry(barHeight: 50, verticalGap: 6, keyInsetY: 1.5)
expectScale(androidBarDefault.inset, 7.5, "barGeometry(50, G=6, iy=1.5) inset must be 7.5")
expectScale(androidBarDefault.itemTop, 7.5, "barGeometry(50, G=6, iy=1.5) itemTop must be 7.5")
expectScale(androidBarDefault.itemHeight, 35.0, "barGeometry(50, G=6, iy=1.5) itemHeight must be 35.0")

let clampedBarInset = KeyTaoIOSKeyboardSizing.barGeometry(barHeight: 50, verticalGap: 20, keyInsetY: 2.5)
expectScale(clampedBarInset.inset, 10.0, "barGeometry(50, G=20, iy=2.5) inset must clamp at 10.0")
expectScale(clampedBarInset.itemHeight, 30.0, "barGeometry(50, G=20, iy=2.5) itemHeight must stay 30.0")

// Contract A with vertical key inset iy: visible gap (bar -> row 0) vs (row -> row) differs by at most 1 dp
// for iOS (2.5) and Android (1.5) themes, G 6 and 20, 4 and 5 rows, heights 160 / 238 / 340.
for iy in [2.5, 1.5] as [CGFloat] {
    for g in [6, 20] as [CGFloat] {
        for rows in [4, 5] {
            for h in [160, 238, 340] as [CGFloat] {
                let layout = KeyTaoIOSKeyboardSizing.rowLayout(
                    availableHeight: h,
                    rowCount: rows,
                    verticalGap: g,
                    barHeight: 50,
                    keyInsetY: iy
                )
                let bar = KeyTaoIOSKeyboardSizing.barGeometry(
                    barHeight: 50,
                    verticalGap: layout.verticalGap,
                    keyInsetY: iy
                )
                let expectedInset = min(10.0, max(4.0, layout.verticalGap + iy))
                expectScale(bar.inset, expectedInset, "barGeometry inset must include iy=\(iy) for G=\(g) rows=\(rows) H=\(h)")
                expectScale(bar.inset, layout.barInset, "barGeometry inset must match rowLayout barInset for iy=\(iy) G=\(g) rows=\(rows) H=\(h)")
                let visibleBarToFirst = (50 + layout.startOffset + iy) - (bar.itemTop + bar.itemHeight)
                let visibleRowToRow = layout.verticalGap + 2 * iy
                let diff = abs(visibleBarToFirst - visibleRowToRow)
                expect(
                    diff <= 1.0 + 0.001,
                    "visible gaps differ by \(diff) > 1 dp for iy=\(iy) G=\(g) rows=\(rows) H=\(h)"
                )
                let total = layout.startOffset + CGFloat(rows) * layout.rowHeight + CGFloat(rows) * layout.verticalGap
                expectScale(total, h, "total fits height for iy=\(iy) G=\(g) rows=\(rows) H=\(h)")
            }
        }
    }
}

// Contract C: sanitized key gaps and place width.
expect(KeyTaoIOSKeyboardSizing.sanitizedKeyGap(nil) == nil, "nil gap stays nil")
expect(KeyTaoIOSKeyboardSizing.sanitizedKeyGap(0) == nil, "zero gap drops to nil")
expect(KeyTaoIOSKeyboardSizing.sanitizedKeyGap(-1) == nil, "negative gap drops to nil")
expect(KeyTaoIOSKeyboardSizing.sanitizedKeyGap(.nan) == nil, "NaN gap drops to nil")
expect(KeyTaoIOSKeyboardSizing.sanitizedKeyGap(.infinity) == nil, "infinite gap drops to nil")
expectScale(KeyTaoIOSKeyboardSizing.sanitizedKeyGap(1.25) ?? 0, 1.25, "valid gap survives")
expectScale(KeyTaoIOSKeyboardSizing.sanitizedKeyGap(5.0) ?? 0, 3.0, "gap clamps at 3")

let tenKeyRow = Array(repeating: KeyTaoIOSKeySlot(weight: 1), count: 10)
var nineKeyRowWithBlank = Array(repeating: KeyTaoIOSKeySlot(weight: 1), count: 9)
nineKeyRowWithBlank[4] = KeyTaoIOSKeySlot(weight: 1, gapRight: 1)
expectScale(
    nineKeyRowWithBlank.reduce(0) { $0 + $1.placeWeight },
    tenKeyRow.reduce(0) { $0 + $1.placeWeight },
    "9-key row with a blank of 1 has the same place weight as a 10-key row"
)

#if canImport(UIKit)
// Include KeyTaoIOSConfig.swift and its dependencies when running on iOS.
do {
    let decoder = JSONDecoder()
    let legacy = try decoder.decode(KeyTaoIOSImeConfig.self, from: Data("{}".utf8))
    expect(!legacy.mnemonicHintsEnabled, "legacy config keeps mnemonic hints off")
    expect(!KeyTaoIOSImeConfig.fallback.mnemonicHintsEnabled, "mnemonic hints default to off")
    expect(!legacy.symbolAutoReturn, "symbol auto return defaults to off")
    expect(legacy.phrases == ["谢谢", "好的", "收到", "稍等", "我在路上"], "phrases have shared defaults")
    expect(legacy.clipboardHistoryEnabled && legacy.clipboardSuggestionEnabled, "clipboard recording and suggestions default to on")
    expect(legacy.clipboardHistoryLimit == 50 && legacy.clipboardSuggestionTimeoutSec == 30, "clipboard counts and timeouts have shared defaults")
    expect(legacy.clipboardReturnAfterPaste && legacy.clipboardHideSensitive, "clipboard return and sensitive-field protection default to on")
    for (input, limit, timeout) in [
        ("-100", 10, 5), ("500", 200, 120), ("50.0", 50, 50), ("1e100", 200, 120),
        ("true", 50, 30), ("null", 50, 30), ("{}", 50, 30), ("50.5", 50, 30), ("\"50\"", 50, 30),
    ] {
        let config = try decoder.decode(KeyTaoIOSImeConfig.self, from: Data("""
        {"clipboardHistoryLimit":\(input),"clipboardSuggestionTimeoutSec":\(input)}
        """.utf8))
        expect(config.clipboardHistoryLimit == limit, "clipboard limit validates and clamps \(input)")
        expect(config.clipboardSuggestionTimeoutSec == timeout, "clipboard timeout validates and clamps \(input)")
    }
    let malformedClipboardJSON = """
    {"clipboardHistoryEnabled":"false","clipboardHistoryLimit":"125",
     "clipboardSuggestionEnabled":0,"clipboardSuggestionTimeoutSec":12.5,
     "clipboardReturnAfterPaste":{},"clipboardHideSensitive":null}
    """
    let malformedClipboard = try decoder.decode(KeyTaoIOSImeConfig.self, from: Data(malformedClipboardJSON.utf8))
    expect(malformedClipboard.clipboardHistoryEnabled && malformedClipboard.clipboardSuggestionEnabled, "unknown clipboard switches use defaults")
    expect(malformedClipboard.clipboardHistoryLimit == 50 && malformedClipboard.clipboardSuggestionTimeoutSec == 30, "unknown clipboard numbers use defaults")
    expect(malformedClipboard.clipboardReturnAfterPaste && malformedClipboard.clipboardHideSensitive, "unknown clipboard protection fails closed")
    let navigation = try decoder.decode(KeyTaoIOSImeConfig.self, from: Data("""
    {"rows":[[
      {"label":"返回","action":{"type":"keyboardMode","value":"back"}},
      {"label":"符号","action":{"type":"keyboardMode","value":"symbols:last"}},
      {"label":"Emoji","action":{"type":"keyboardMode","value":"emoji:last"}},
      {"label":"短语","action":{"type":"panel","value":"phrases"}},
      {"label":"剪贴板","action":{"type":"panel","value":"clipboard"}}
    ]],"layers":{"symbols_emoji_face":[[{"label":"😀","value":"😀"}]]}}
    """.utf8))
    expect(navigation.rows[0].compactMap { $0.action?.value } == ["back", "symbols:last", "emoji:last", "phrases", "clipboard"], "shared command markers survive decoding")
    expect(navigation.normalizedLayer("symbols:last").id == "symbols", "last symbols has a compatible initial target")
    expect(navigation.normalizedLayer("emoji:last").id == "symbols_emoji_face", "last emoji has a compatible initial target")
    expect(navigation.normalizedLayer("back").id == "letters", "back preserves the old return target until navigation owns the origin")
    expect(navigation.normalizedLayer("unknown:last").id == "letters", "unknown targets safely fall back")
    let malformed = try decoder.decode(KeyTaoIOSImeConfig.self, from: Data("""
    {"symbolAutoReturn":{},"phrases":[42]}
    """.utf8))
    expect(!malformed.symbolAutoReturn && malformed.phrases == legacy.phrases, "malformed keyboard settings retain defaults")
    let configURL = FileManager.default.temporaryDirectory.appendingPathComponent("mnemonic-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: configURL) }
    for enabled in [true, false] {
        var config = legacy
        config.mnemonicHintsEnabled = enabled
        config.symbolAutoReturn = enabled
        config.phrases = enabled ? ["自定义", "收到"] : []
        config.clipboardHistoryEnabled = enabled
        config.clipboardHistoryLimit = 125
        config.clipboardSuggestionEnabled = enabled
        config.clipboardSuggestionTimeoutSec = 75
        config.clipboardReturnAfterPaste = enabled
        config.clipboardHideSensitive = enabled
        let data = try JSONEncoder().encode(config)
        let decoded = try decoder.decode(KeyTaoIOSImeConfig.self, from: data)
        expect(decoded.mnemonicHintsEnabled == enabled, "mnemonic hints survive a config round trip")
        expect(decoded.symbolAutoReturn == enabled, "symbol auto return survives a config round trip")
        expect(decoded.phrases == config.phrases, "phrases preserve order and intentional empty lists")
        expect(decoded.clipboardHistoryEnabled == enabled && decoded.clipboardSuggestionEnabled == enabled, "clipboard switches preserve explicit values")
        expect(decoded.clipboardHistoryLimit == 125 && decoded.clipboardSuggestionTimeoutSec == 75, "clipboard numbers survive a round trip")
        expect(decoded.clipboardReturnAfterPaste == enabled && decoded.clipboardHideSensitive == enabled, "clipboard protection preserves explicit false")
        try data.write(to: configURL, options: .atomic)
        let loaded = KeyTaoIOSImeConfig.load(resolvedKeyboardJson: "{}", userConfigURL: configURL)
        expect(loaded.mnemonicHintsEnabled == enabled, "runtime settings override the resolved layout default")
        expect(loaded.symbolAutoReturn == enabled && loaded.phrases == config.phrases, "shared runtime settings override layout defaults")
        expect(loaded.clipboardHistoryEnabled == enabled && loaded.clipboardSuggestionEnabled == enabled, "runtime clipboard switches override defaults")
        expect(loaded.clipboardHistoryLimit == 125 && loaded.clipboardSuggestionTimeoutSec == 75, "runtime clipboard numbers override defaults")
        expect(loaded.clipboardReturnAfterPaste == enabled && loaded.clipboardHideSensitive == enabled, "runtime clipboard protection preserves explicit values")
    }
    let clipboardKeyboardJSON = """
    {"clipboardHistoryEnabled":false,"clipboardHistoryLimit":125,
     "clipboardSuggestionEnabled":false,"clipboardSuggestionTimeoutSec":75,
     "clipboardReturnAfterPaste":false,"clipboardHideSensitive":false}
    """
    try Data("{}".utf8).write(to: configURL, options: .atomic)
    let partialClipboard = KeyTaoIOSImeConfig.load(resolvedKeyboardJson: clipboardKeyboardJSON, userConfigURL: configURL)
    expect(!partialClipboard.clipboardHistoryEnabled && !partialClipboard.clipboardSuggestionEnabled, "missing runtime switches preserve resolved preferences")
    expect(partialClipboard.clipboardHistoryLimit == 125 && partialClipboard.clipboardSuggestionTimeoutSec == 75, "missing runtime numbers preserve resolved preferences")
    expect(!partialClipboard.clipboardReturnAfterPaste && !partialClipboard.clipboardHideSensitive, "missing runtime protection preserves explicit false")
    try Data(malformedClipboardJSON.utf8).write(to: configURL, options: .atomic)
    let invalidClipboard = KeyTaoIOSImeConfig.load(resolvedKeyboardJson: clipboardKeyboardJSON, userConfigURL: configURL)
    expect(invalidClipboard.clipboardHistoryEnabled && invalidClipboard.clipboardSuggestionEnabled, "invalid runtime switches use shared defaults")
    expect(invalidClipboard.clipboardHistoryLimit == 50 && invalidClipboard.clipboardSuggestionTimeoutSec == 30, "invalid runtime numbers use shared defaults")
    expect(invalidClipboard.clipboardReturnAfterPaste && invalidClipboard.clipboardHideSensitive, "invalid runtime sensitive protection fails closed")
    let keyboard = KeyTaoIOSImeConfig.load(resolvedKeyboardJson: """
    {"symbolAutoReturn":true,"phrases":["自定义"]}
    """, userConfigURL: nil)
    expect(keyboard.symbolAutoReturn && keyboard.phrases == ["自定义"], "resolved keyboard settings survive the shared parser")
    let malformedLayout = KeyTaoIOSImeConfig.load(resolvedKeyboardJson: """
    {"height":310,"rows":[[{"label":"custom","value":"c"}]],"symbolAutoReturn":{},"phrases":[42]}
    """, userConfigURL: nil)
    expect(malformedLayout.keyboardHeightDp == 310 && malformedLayout.rows[0][0].label == "custom", "malformed new preferences preserve valid resolved layout fields")
    expect(!malformedLayout.symbolAutoReturn && malformedLayout.phrases == legacy.phrases, "malformed resolved preferences individually fall back")
    try Data("""
    {"hapticsEnabled":false,"symbolAutoReturn":{},"phrases":[42]}
    """.utf8).write(to: configURL, options: .atomic)
    let malformedRuntime = KeyTaoIOSImeConfig.load(resolvedKeyboardJson: """
    {"height":310,"rows":[[{"label":"custom","value":"c"}]],"symbolAutoReturn":true,"phrases":["保留"]}
    """, userConfigURL: configURL)
    expect(!malformedRuntime.hapticsEnabled, "malformed new preferences preserve valid existing runtime settings")
    expect(malformedRuntime.symbolAutoReturn && malformedRuntime.phrases == ["保留"], "malformed runtime preferences retain resolved values")
    expect(malformedRuntime.keyboardHeightDp == 310 && malformedRuntime.rows[0][0].label == "custom", "malformed runtime preferences preserve layout rows")
    for (stored, height) in [(238, 320), (239, 239)] {
        try Data("{\"keyboardHeightDp\":\(stored)}".utf8).write(to: configURL, options: .atomic)
        let own = KeyTaoIOSImeConfig.load(resolvedKeyboardJson: #"{"id":"my.layout","height":320}"#, userConfigURL: configURL)
        expect(own.keyboardHeightDp == CGFloat(height) && own.hasCustomKeyboardHeight == (stored == 239),
               "an own keyboard keeps its height next to the stored standard one, not next to a set one (\(stored))")
    }
    try Data("""
    {"symbolAutoReturn":true,"phrases":[42]}
    """.utf8).write(to: configURL, options: .atomic)
    let partialRuntime = KeyTaoIOSImeConfig.load(resolvedKeyboardJson: "{}", userConfigURL: configURL)
    expect(partialRuntime.symbolAutoReturn && partialRuntime.phrases == legacy.phrases, "one malformed preference does not discard another valid preference")
} catch {
    failures.append("keyboard config round trip failed: \(error)")
}
#else
print("keyboard command/settings round trips require UIKit; skipped on the host")
#endif

if failures.isEmpty {
    // Tall handwriting pad sizing rules (361 Rule 1, Common Rule 3, 361 Rule 4)
    let standard = KeyTaoHandwritingTallPadSizing.calculate(
        screenHeight: 844,
        normalKeyboardHeight: 229,
        candidateBarHeight: 50,
        topInset: 0,
        floatingVerticalMargin: 0,
        normalPadWidth: 315,
        normalPadHeight: 176,
        isPadFloating: false
    )
    expect(standard.canUseTallMode, "390x844 portrait enables tall handwriting pad")
    expectScale(standard.targetPadHeight, 340, "176 normal pad grows to 340 in tall mode")
    expectScale(standard.extraHeight, 164, "176 -> 340 adds exact 164 pt")
    expect(229 + 50 + standard.extraHeight <= 844 * 0.62 + 0.001, "total stays <= 62% of screen")
    expect(844 - (229 + 50 + standard.extraHeight) >= 200 - 0.001, "leaves >= 200 pt for App")

    let smallPortrait = KeyTaoHandwritingTallPadSizing.calculate(
        screenHeight: 568,
        normalKeyboardHeight: 190,
        candidateBarHeight: 50,
        topInset: 0,
        floatingVerticalMargin: 0,
        normalPadWidth: 255,
        normalPadHeight: 140,
        isPadFloating: false
    )
    expect(smallPortrait.canUseTallMode, "320x568 small portrait still wins >= 40 pt")
    expect(190 + 50 + smallPortrait.extraHeight <= 568 * 0.62 + 0.001, "small portrait capped at 62% of screen")
    expect(568 - (190 + 50 + smallPortrait.extraHeight) >= 200 - 0.001, "small portrait leaves >= 200 pt for App")

    let smallLandscape = KeyTaoHandwritingTallPadSizing.calculate(
        screenHeight: 320,
        normalKeyboardHeight: 140,
        candidateBarHeight: 36,
        topInset: 0,
        floatingVerticalMargin: 0,
        normalPadWidth: 460,
        normalPadHeight: 105,
        isPadFloating: false
    )
    expect(!smallLandscape.canUseTallMode && smallLandscape.extraHeight == 0, "small phone landscape disables tall mode")

    let bigLandscape = KeyTaoHandwritingTallPadSizing.calculate(
        screenHeight: 430,
        normalKeyboardHeight: 190,
        candidateBarHeight: 46,
        topInset: 0,
        floatingVerticalMargin: 0,
        normalPadWidth: 700,
        normalPadHeight: 140,
        isPadFloating: false
    )
    expect(!bigLandscape.canUseTallMode && bigLandscape.extraHeight == 0, "430 pt landscape leaves < 40 pt gain after 200 pt App floor")

    // Exact 39 pt vs 40 pt gain boundary
    let gain39 = KeyTaoHandwritingTallPadSizing.calculate(
        screenHeight: 500,
        normalKeyboardHeight: 211,
        candidateBarHeight: 50,
        topInset: 0,
        floatingVerticalMargin: 0,
        normalPadWidth: 260,
        normalPadHeight: 150,
        isPadFloating: false
    ) // maxKeyboardTotal = min(310, 300) = 300; normalTotal = 261; maxGain = 39 < 40
    expect(!gain39.canUseTallMode && gain39.extraHeight == 0, "39 pt gain is rejected (< 40 pt)")

    let gain40 = KeyTaoHandwritingTallPadSizing.calculate(
        screenHeight: 500,
        normalKeyboardHeight: 210,
        candidateBarHeight: 50,
        topInset: 0,
        floatingVerticalMargin: 0,
        normalPadWidth: 260,
        normalPadHeight: 150,
        isPadFloating: false
    ) // maxGain = 40 >= 40
    expect(gain40.canUseTallMode && gain40.extraHeight == 40, "40 pt gain is accepted")

    // Minimum pad dimensions 120 x 100
    let narrowPad = KeyTaoHandwritingTallPadSizing.calculate(
        screenHeight: 844, normalKeyboardHeight: 229, candidateBarHeight: 50, topInset: 0,
        floatingVerticalMargin: 0, normalPadWidth: 119, normalPadHeight: 176, isPadFloating: false
    )
    expect(!narrowPad.canUseTallMode, "pad narrower than 120 disables tall mode")
    let shortPad = KeyTaoHandwritingTallPadSizing.calculate(
        screenHeight: 844, normalKeyboardHeight: 229, candidateBarHeight: 50, topInset: 0,
        floatingVerticalMargin: 0, normalPadWidth: 300, normalPadHeight: 99, isPadFloating: false
    )
    expect(!shortPad.canUseTallMode, "pad shorter than 100 disables tall mode")

    // iPad docked vs floating
    let ipadDocked = KeyTaoHandwritingTallPadSizing.calculate(
        screenHeight: 1024, normalKeyboardHeight: 256, candidateBarHeight: 50, topInset: 0,
        floatingVerticalMargin: 0, normalPadWidth: 620, normalPadHeight: 189, isPadFloating: false
    )
    expect(ipadDocked.canUseTallMode && ipadDocked.extraHeight >= 150, "iPad docked allows tall mode")
    let ipadFloating = KeyTaoHandwritingTallPadSizing.calculate(
        screenHeight: 1024, normalKeyboardHeight: 256, candidateBarHeight: 50, topInset: 0,
        floatingVerticalMargin: 0, normalPadWidth: 255, normalPadHeight: 176, isPadFloating: true
    )
    expect(!ipadFloating.canUseTallMode && ipadFloating.extraHeight == 0, "iPad floating forbids tall mode")
}

if failures.isEmpty {
    print("floating layout decode tests passed")
} else {
    for failure in failures {
        FileHandle.standardError.write(Data("FAIL \(failure)\n".utf8))
    }
    exit(1)
}
