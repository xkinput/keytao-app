import CoreGraphics
import Foundation

private var failures = 0

private func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: UInt = #line) {
    if !condition() {
        failures += 1
        fputs("FAIL review_parity_proof.swift:\(line): \(message)\n", stderr)
    }
}

private func testCommonParityCases() {
    // C1: 方案库
    let fxkJson = #"{"word":"方案库","codes":["fxk","fxko","fxkoo","fxkooo"],"candidateOccupancy":[{"code":"fxk","occupants":[{"word":"复选框","weight":100}]},{"code":"fxko","occupants":[]},{"code":"fxkoo","occupants":[]},{"code":"fxkooo","occupants":[]}],"suggestion":"fxko"}"#
    let fxk = KeyTaoWordCodeSuggestResponse.parse(data: Data(fxkJson.utf8))!
    expect(fxk.preferredFreeCode == "fxko", "C1: preferredFreeCode == fxko")
    expect(fxk.orderedChips(for: "方案库").map(\.code) == ["fxko", "fxkoo", "fxkooo", "fxk"], "C1: chip order")

    // C2: 高铁站
    let gtzJson = #"{"word":"高铁站","codes":["gtq","gtqo","gtqoi","gtqoio"],"candidateOccupancy":[{"code":"gtq","occupants":[{"word":"高铁站","weight":100}]},{"code":"gtqo","occupants":[]},{"code":"gtqoi","occupants":[]},{"code":"gtqoio","occupants":[]}],"suggestion":"gtqo"}"#
    let gtz = KeyTaoWordCodeSuggestResponse.parse(data: Data(gtzJson.utf8))!
    expect(gtz.preferredFreeCode == "gtqo", "C2: preferredFreeCode == gtqo")
    expect(gtz.orderedChips(for: "高铁站").map(\.code) == ["gtq", "gtqo", "gtqoi", "gtqoio"], "C2: chip order")

    // C5 & C6: Swift lowercases & strips whitespace (passes on Swift, fails on Rust)
    let mixed = KeyTaoWordCodeSuggestResponse.parse(
        data: Data(#"{"codes":["FXK","fxko"],"candidateOccupancy":[{"code":"fxk","occupants":[{"word":"复选框"}]}],"suggestion":"FXKO"}"#.utf8)
    )!
    expect(mixed.preferredFreeCode == "fxko" && mixed.codes[0].takenBy == "复选框", "C5: Swift normalizes case")

    // C8/C9/C10: typed letter replaces, backspace removes, empty user code restores then backspace removes
    var m = KeyTaoWordCardModel()
    _ = m.open(hasFullAccess: true, hasAppGroup: true, packageKey: "keytao", schemaId: "keytao")
    _ = m.takePendingSuggestTrigger()
    m.insertText("方案库")
    let g = m.suggestGeneration
    _ = m.takePendingSuggestTrigger()
    _ = m.applySuggestResponse(fxk, forWord: "方案库", generation: g)
    m.selectField(.code)
    m.insertText("g")
    expect(m.code == "g" && !m.isCodeSuggestionSelected, "C8: typing replaces selected")
    _ = m.backspace()
    expect(m.code == "fxko" && m.isCodeSuggestionSelected, "C10: emptying user code restores suggestion")
    _ = m.backspace()
    expect(m.code == "" && !m.isCodeSuggestionSelected, "C9: backspace removes selected")

    // C11: fast typing word change clears old auto-filled code (passes on Swift, fails on Flutter/Android)
    var m2 = KeyTaoWordCardModel()
    _ = m2.open(hasFullAccess: true, hasAppGroup: true, packageKey: "keytao", schemaId: "keytao")
    _ = m2.takePendingSuggestTrigger()
    m2.insertText("方案")
    let g1 = m2.suggestGeneration
    _ = m2.takePendingSuggestTrigger()
    _ = m2.applySuggestResponse(
        KeyTaoWordCodeSuggestResponse(suggestion: "fa", codes: [KeyTaoWordCodeEntry(code: "fa")]),
        forWord: "方案",
        generation: g1
    )
    expect(m2.code == "fa", "C11 setup")
    m2.insertText("库")
    expect(m2.code == "", "C11: Swift clears stale auto-filled code on word change")
}

private func testProofS1_ChipOrderAgreesWithFlutterAndAndroidWhenSuggestionNotFirstFree() {
    // C3: codes = [a(甲), b, c], suggestion = c.
    // Flutter and Android promote preferred suggestion 'c' to front of free chips -> ["c", "b", "a"].
    // Swift leaves free codes in raw order -> ["b", "c", "a"].
    let resp = KeyTaoWordCodeSuggestResponse(
        suggestion: "c",
        codes: [
            KeyTaoWordCodeEntry(code: "a", takenBy: "甲"),
            KeyTaoWordCodeEntry(code: "b", takenBy: nil),
            KeyTaoWordCodeEntry(code: "c", takenBy: nil),
        ]
    )
    let ordered = resp.orderedChips(for: "测词").map(\.code)
    expect(
        ordered == ["c", "b", "a"],
        "PROOF S1 (C3): chip order disagrees with Flutter/Android: expected [\"c\", \"b\", \"a\"], got \(ordered)"
    )
}

private func testProofS2_EmptyCodesWithSuggestionMustNotAutoFill() {
    // C4: {"codes": [], "suggestion": "x"}
    // Rust/Flutter/Android return suggestion=nil and do not auto-fill when codes is empty.
    // Swift parses suggestion="x" and auto-fills code="x" with zero chips.
    let resp = KeyTaoWordCodeSuggestResponse.parse(data: Data(#"{"codes":[],"suggestion":"x"}"#.utf8))!
    expect(
        resp.preferredFreeCode == nil,
        "PROOF S2 (C4): empty codes must not produce preferredFreeCode, got \(String(describing: resp.preferredFreeCode))"
    )
}

private func testProofS3_HanDetectionIncludesU3007AndExtI() {
    // C7: Rust, Flutter, and Android all accept U+3007 (〇) and CJK Ext I (U+2EBF0).
    // Swift omits both ranges.
    expect(
        KeyTaoWordCodeSuggestRequest.isSuggestibleWord("〇"),
        "PROOF S3 (C7): U+3007 (〇) rejected by Swift but accepted by Rust/Flutter/Android"
    )
    expect(
        KeyTaoWordCodeSuggestRequest.isSuggestibleWord("\u{2EBF0}"),
        "PROOF S3 (C7): CJK Ext I (U+2EBF0) rejected by Swift but accepted by Rust/Flutter/Android"
    )
}

private func testProofS4_SchemeCheckFallbackRejectsThirdPartyKeytaoPrefix() {
    // C14: When packageKey is nil, third-party/market schema "keytao-market" must not match 键道6.
    expect(
        !KeyTaoWordCardModel.isKeytao6(packageKey: nil, schemaId: "keytao-market"),
        "PROOF S4 (C14): fallback hasPrefix(\"keytao-\") falsely accepts third-party schema 'keytao-market'"
    )
}

@main
struct ReviewParityProofMain {
    static func main() {
        testCommonParityCases()
        testProofS1_ChipOrderAgreesWithFlutterAndAndroidWhenSuggestionNotFirstFree()
        testProofS2_EmptyCodesWithSuggestionMustNotAutoFill()
        testProofS3_HanDetectionIncludesU3007AndExtI()
        testProofS4_SchemeCheckFallbackRejectsThirdPartyKeytaoPrefix()

        if failures == 0 {
            print("ReviewParityProof passed")
        } else {
            fputs("ReviewParityProof failed with \(failures) expected proof failure(s)\n", stderr)
            exit(1)
        }
    }
}
