import CoreGraphics
import Foundation

private var failures = 0

private func expect(_ condition: @autoclosure () -> Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
    if !condition() {
        failures += 1
        fputs("FAIL \(file):\(line): \(message)\n", stderr)
    }
}

private let sampleGaoTieZhanJson = """
{"word":"高铁站","type":"三字词","codes":["gtq","gtqo","gtqoi","gtqoio"],"altCodes":[],"candidateOccupancy":[{"code":"gtq","occupants":[{"word":"高铁站","weight":100}]},{"code":"gtqo","occupants":[]},{"code":"gtqoi","occupants":[]},{"code":"gtqoio","occupants":[]}],"suggestion":"gtqo","suggestionStatus":"available","wordExists":[{"code":"gtq","weight":100,"type":"Phrase"}],"extraUnknown":{"nested":[1,2,3]}}
"""

private let sampleFangAnKuJson = """
{"word":"方案库","type":"三字词","codes":["fxk","fxko","fxkoo","fxkooo"],"candidateOccupancy":[{"code":"fxk","occupants":[{"word":"复选框","weight":100}]},{"code":"fxko","occupants":[]},{"code":"fxkoo","occupants":[]},{"code":"fxkooo","occupants":[]}],"suggestion":"fxko","suggestionStatus":"available","wordExists":[]}
"""

private func testDenyWithoutFullAccessOrAppGroup() {
    var model = KeyTaoWordCardModel()

    let noFullAccess = model.open(hasFullAccess: false, hasAppGroup: true, packageKey: "builtin/keytao", schemaId: "keytao")
    expect(noFullAccess == .denied(KeyTaoWordCardModel.fullAccessQuickAddMessage), "quick add denied without full access")
    expect(!model.isOpen && model.cardHeight == 0 && !model.blocksHostDocument, "card stays closed without full access")
    expect(!model.codeSuggestEnabled && model.pendingSuggestTrigger == .none, "no suggest enabled or triggered without full access")

    let menuNoFullAccess = model.open(word: "高铁站", code: "gtz", hasFullAccess: false, hasAppGroup: true, fromCandidateMenu: true, packageKey: "keytao", schemaId: "keytao")
    expect(menuNoFullAccess == .denied(KeyTaoWordCardModel.fullAccessMenuMessage), "menu edit denied without full access")
    expect(!model.isOpen, "card stays closed on menu deny")

    let noAppGroup = model.open(hasFullAccess: true, hasAppGroup: false, packageKey: "keytao", schemaId: "keytao")
    expect(noAppGroup == .denied(KeyTaoWordCardModel.missingAppGroupMessage), "denied without App Group")
    expect(!model.isOpen && model.cardHeight == 0, "card stays closed without App Group")
}

private func testFieldRoutingPasteAndEnterOrder() {
    var model = KeyTaoWordCardModel()
    expect(model.open(hasFullAccess: true, hasAppGroup: true) == .opened, "card opens cleanly")
    expect(model.isOpen && model.blocksHostDocument, "open card blocks host document")
    expect(model.activeField == .word && model.usesNormalScheme, "initial focus on word uses normal scheme")
    expect(model.showsPasteButton, "paste button shown while word is empty")
    expect(model.cardHeight == KeyTaoWordCardModel.rowHeight, "card is one row high when non-keytao6")

    // Enter with empty word shows error, does not advance.
    expect(model.handleEnter() == .error("请输入词条"), "enter on empty word shows error")
    expect(model.errorMessage == "请输入词条", "error message recorded")
    expect(model.cardHeight == KeyTaoWordCardModel.rowHeight + KeyTaoWordCardModel.errorRowExtraHeight, "error line adds extra height")

    // Paste fills word, hides paste button, clears error.
    expect(model.pasteIntoWord("  高铁站\n"), "paste fills word")
    expect(model.word == "高铁站", "pasted word trimmed")
    expect(!model.showsPasteButton, "paste button hidden when word is nonempty")
    expect(model.errorMessage == nil, "error cleared on paste")

    // Backspace deletes from word.
    expect(model.backspace(), "backspace deletes last char")
    expect(model.word == "高铁", "word after backspace")
    model.insertText("站")
    expect(model.word == "高铁站", "insert committed char into word")

    // Enter on word moves focus to code (plain letters, no Rime scheme).
    expect(model.handleEnter() == .moveToCode, "enter on word moves to code")
    expect(model.activeField == .code && !model.usesNormalScheme, "code field uses plain letters")

    // Enter on empty code shows error.
    expect(model.handleEnter() == .error("请输入编码"), "enter on empty code shows error")

    // Typing into code lowercases and strips whitespace.
    model.insertText("GT Z\n")
    expect(model.code == "gtz", "code normalized to lowercase without whitespace")
    expect(model.errorMessage == nil, "typing clears error")

    // Enter on filled code submits.
    expect(model.handleEnter() == .submit(word: "高铁站", code: "gtz"), "enter on code submits")
}

private func testPrefilledEditAndCloseCleanup() {
    var model = KeyTaoWordCardModel()
    expect(model.open(word: "高铁站", code: "gtz", hasFullAccess: true, hasAppGroup: true, fromCandidateMenu: true) == .opened, "prefilled edit opens")
    expect(model.word == "高铁站" && model.code == "gtz", "prefilled word and code preserved")
    expect(model.activeField == .code, "prefilled card focuses code field")
    expect(!model.showsPasteButton, "prefilled word hides paste button")

    // Switching back to word and clicking Add still submits immediately.
    model.selectField(.word)
    expect(model.usesNormalScheme, "switching back to word restores normal scheme")
    expect(model.handleSubmitButton() == .submit(word: "高铁站", code: "gtz"), "add button submits when both fields valid")

    // Closing cleans up all state and restores height to 0.
    model.showError("词库正被其他程序使用，请稍后重试")
    model.close()
    expect(!model.isOpen && !model.blocksHostDocument, "close unlocks host document")
    expect(model.word.isEmpty && model.code.isEmpty && model.errorMessage == nil, "close leaves no text or error behind")
    expect(model.cardHeight == 0, "close restores height to 0")

    // Success message contract.
    expect(
        KeyTaoWordCardModel.successMessage(word: "高铁站", alreadyExists: false, coreMessage: nil) == "已添加「高铁站」，打开 KeyTao 后生效",
        "added message matches spec"
    )
    expect(
        KeyTaoWordCardModel.successMessage(word: "高铁站", alreadyExists: true, coreMessage: "「高铁站」(gtz) 已在用户词库中") == "「高铁站」(gtz) 已在用户词库中",
        "duplicate message preserves core message"
    )
}

private func testParserAndUrlQualification() {
    // Saved real responses parse cleanly and ignore unknown fields.
    let gtz = KeyTaoWordCodeSuggestResponse.parse(data: Data(sampleGaoTieZhanJson.utf8))
    expect(gtz != nil, "parser handles real 高铁站 response")
    expect(gtz?.suggestion == "gtqo", "parser reads suggestion gtqo")
    expect(gtz?.codes.map(\.code) == ["gtq", "gtqo", "gtqoi", "gtqoio"], "parser reads all codes")
    expect(gtz?.codes.first?.takenBy == "高铁站", "parser maps first occupant word")
    expect(gtz?.codes[1].takenBy == nil, "empty occupants means free code")

    // Wrong types in individual entries must not lose the surviving valid entries.
    let damagedJson = """
    {
      "codes": ["FXK", 123, null, {"bad":true}, "fxko", "fxko", "  ", "fxkoo"],
      "candidateOccupancy": [
        "not-an-object",
        {"code": 999, "occupants": [{"word": "ignored"}]},
        {"code": "fxk", "occupants": [42, {"word": 7}, {"word": ""}, {"word": "复选框"}, {"word": "第二个词"}]},
        {"code": "fxko", "occupants": "wrong-type"}
      ],
      "suggestion": 404,
      "unknownField": [true, false]
    }
    """
    let damaged = KeyTaoWordCodeSuggestResponse.parse(data: Data(damagedJson.utf8))
    expect(damaged != nil, "parser tolerates damaged entries")
    expect(damaged?.codes.map(\.code) == ["fxk", "fxko", "fxkoo"], "damaged entries skipped without losing valid codes")
    expect(damaged?.codes[0].takenBy == "复选框", "first valid occupant word survives wrong-type siblings")
    expect(damaged?.codes[1].takenBy == nil, "wrong-type occupants treated as free")
    expect(damaged?.suggestion == nil, "wrong-type suggestion ignored")
    expect(damaged?.preferredFreeCode == "fxko", "missing/bad suggestion falls back to first free code")

    // Missing all fields parses as empty response without crashing.
    let emptyObj = KeyTaoWordCodeSuggestResponse.parse(data: Data("{}".utf8))
    expect(emptyObj == KeyTaoWordCodeSuggestResponse(suggestion: nil, codes: []), "empty JSON object yields empty response")

    // Non-object / invalid / oversized JSON rejected.
    expect(KeyTaoWordCodeSuggestResponse.parse(data: Data("[1,2,3]".utf8)) == nil, "JSON array rejected")
    expect(KeyTaoWordCodeSuggestResponse.parse(data: Data("{broken".utf8)) == nil, "malformed JSON rejected")
    let huge = Data(repeating: 0x20, count: KeyTaoWordCodeSuggestRequest.maxResponseBytes + 1)
    expect(KeyTaoWordCodeSuggestResponse.parse(data: huge) == nil, "oversized payload rejected")

    // URL qualification & encoding.
    let url = KeyTaoWordCodeSuggestRequest.url(for: "  高铁站 ")
    expect(url?.absoluteString == "https://keytao.rea.ink/api/phrases/infer?word=%E9%AB%98%E9%93%81%E7%AB%99", "URL trims and percent-encodes word")
    let specialUrl = KeyTaoWordCodeSuggestRequest.url(for: "A+词&B")
    expect(specialUrl?.absoluteString == "https://keytao.rea.ink/api/phrases/infer?word=A%2B%E8%AF%8D%26B", "URL percent-encodes + and &")
    expect(KeyTaoWordCodeSuggestRequest.url(for: "") == nil, "empty word makes no URL")
    expect(KeyTaoWordCodeSuggestRequest.url(for: "hello123") == nil, "ASCII-only word makes no URL")
    expect(KeyTaoWordCodeSuggestRequest.url(for: String(repeating: "高", count: 32)) != nil, "32 Han chars allowed")
    expect(KeyTaoWordCodeSuggestRequest.url(for: String(repeating: "高", count: 33)) == nil, "33 Han chars rejected")
}

private func testRule1_DebounceImmediateAutoFillSelectReplaceDeleteSubmit() {
    var model = KeyTaoWordCardModel()
    expect(
        model.open(hasFullAccess: true, hasAppGroup: true, packageKey: "builtin/keytao", schemaId: "keytao") == .opened,
        "Rule 1: opens for keytao6"
    )
    expect(model.takePendingSuggestTrigger() == .cancel, "Rule 1: empty word on open does not fetch")

    // Typing word schedules 400 ms debounced request.
    model.insertText("方案库")
    let trigger = model.takePendingSuggestTrigger()
    expect(
        trigger == .fetch(word: "方案库", generation: model.suggestGeneration, delayMs: 400),
        "Rule 1: typing word requests after 400 ms, got \(trigger)"
    )

    // First free code is auto-filled and selected; 添加 takes it immediately.
    let resp = KeyTaoWordCodeSuggestResponse.parse(data: Data(sampleFangAnKuJson.utf8))!
    expect(model.applySuggestResponse(resp, forWord: "方案库", generation: model.suggestGeneration), "Rule 1: applies response")
    expect(model.code == "fxko", "Rule 1: auto-fills suggestion fxko")
    expect(model.isCodeSuggestionSelected, "Rule 1: auto-filled suggestion is selected")
    expect(model.handleSubmitButton() == .submit(word: "方案库", code: "fxko"), "Rule 1: 添加 takes auto-filled suggestion")

    // Typing into code replaces the selected suggestion.
    model.selectField(.code)
    expect(model.isCodeSuggestionSelected, "Rule 1: focusing code preserves selection before typing")
    model.insertText("g")
    expect(model.code == "g", "Rule 1: typing replaces selected suggestion, got '\(model.code)'")
    expect(!model.isCodeSuggestionSelected && model.isCodeUserEdited, "Rule 1: typing turns code into user-edited")

    // Backspace on selected suggestion removes it completely.
    var model2 = KeyTaoWordCardModel()
    _ = model2.open(word: "高铁站", code: "", hasFullAccess: true, hasAppGroup: true, packageKey: "keytao", schemaId: "keytao-dz")
    let immediateTrigger = model2.takePendingSuggestTrigger()
    expect(
        immediateTrigger == .fetch(word: "高铁站", generation: model2.suggestGeneration, delayMs: 0),
        "Rule 1: prefilled word on open requests immediately (0 ms), got \(immediateTrigger)"
    )
    let gtzResp = KeyTaoWordCodeSuggestResponse.parse(data: Data(sampleGaoTieZhanJson.utf8))!
    expect(model2.applySuggestResponse(gtzResp, forWord: "高铁站", generation: model2.suggestGeneration), "Rule 1: applies immediate response")
    expect(model2.code == "gtqo" && model2.isCodeSuggestionSelected, "Rule 1: prefilled open fills gtqo selected")
    expect(model2.backspace(), "Rule 1: backspace handles selected suggestion")
    expect(model2.code.isEmpty && !model2.isCodeSuggestionSelected, "Rule 1: backspace removes selected suggestion cleanly")

    // Fallback to first free code when suggestion is absent; no auto-fill when all codes taken.
    var model3 = KeyTaoWordCardModel()
    _ = model3.open(word: "方案库", code: "", hasFullAccess: true, hasAppGroup: true, packageKey: "keytao", schemaId: "keytao")
    _ = model3.takePendingSuggestTrigger()
    let noSuggestionResp = KeyTaoWordCodeSuggestResponse(
        suggestion: nil,
        codes: [
            KeyTaoWordCodeEntry(code: "fxk", takenBy: "复选框"),
            KeyTaoWordCodeEntry(code: "fxko", takenBy: nil),
            KeyTaoWordCodeEntry(code: "fxkoo", takenBy: nil),
        ]
    )
    expect(model3.applySuggestResponse(noSuggestionResp, forWord: "方案库", generation: model3.suggestGeneration), "Rule 1: applies fallback response")
    expect(model3.code == "fxko" && model3.isCodeSuggestionSelected, "Rule 1: falls back to first free code fxko")

    var model4 = KeyTaoWordCardModel()
    _ = model4.open(word: "方案库", code: "", hasFullAccess: true, hasAppGroup: true, packageKey: "keytao", schemaId: "keytao")
    _ = model4.takePendingSuggestTrigger()
    let allTakenResp = KeyTaoWordCodeSuggestResponse(
        suggestion: nil,
        codes: [
            KeyTaoWordCodeEntry(code: "fxk", takenBy: "复选框"),
            KeyTaoWordCodeEntry(code: "fxko", takenBy: "其他词"),
        ]
    )
    expect(model4.applySuggestResponse(allTakenResp, forWord: "方案库", generation: model4.suggestGeneration), "Rule 1: applies all-taken response")
    expect(model4.code.isEmpty && !model4.isCodeSuggestionSelected, "Rule 1: does not auto-fill when no code is free")
    expect(model4.suggestedCodes.count == 2, "Rule 1: still shows taken chips when no code is free")
}

private func testRule2_ChipOrderBadgesAndTapSelection() {
    // 方案库: free codes first (fxko, fxkoo, fxkooo), then taken-by-other (fxk 复选框).
    var model = KeyTaoWordCardModel()
    _ = model.open(word: "方案库", code: "", hasFullAccess: true, hasAppGroup: true, packageKey: "keytao", schemaId: "keytao")
    _ = model.takePendingSuggestTrigger()
    let fxkResp = KeyTaoWordCodeSuggestResponse.parse(data: Data(sampleFangAnKuJson.utf8))!
    _ = model.applySuggestResponse(fxkResp, forWord: "方案库", generation: model.suggestGeneration)
    expect(
        model.suggestedCodes.map(\.code) == ["fxko", "fxkoo", "fxkooo", "fxk"],
        "Rule 2: 方案库 chip order puts free codes before taken-by-other, got \(model.suggestedCodes.map(\.code))"
    )
    expect(model.suggestedCodes.last?.badgeText == "复选框", "Rule 2: taken chip shows occupant word '复选框'")
    expect(model.suggestedCodes.last?.isSameWord == false, "Rule 2: different occupant is not same word")

    // Tap another free chip -> puts code into field, focuses code, clears selection highlight.
    expect(model.selectSuggestedCode("fxkoo"), "Rule 2: tap free chip succeeds")
    expect(model.code == "fxkoo" && model.activeField == .code && !model.isCodeSuggestionSelected, "Rule 2: tapping chip selects fxkoo")

    // Tap taken chip -> allowed in Rime!
    expect(model.selectSuggestedCode("fxk"), "Rule 2: tap taken chip succeeds")
    expect(model.code == "fxk" && model.activeField == .code, "Rule 2: taken code can be chosen")

    // 高铁站: same-word chip first (gtq 已收录), then free codes (gtqo, gtqoi, gtqoio).
    var model2 = KeyTaoWordCardModel()
    _ = model2.open(word: "高铁站", code: "", hasFullAccess: true, hasAppGroup: true, packageKey: "keytao", schemaId: "keytao")
    _ = model2.takePendingSuggestTrigger()
    let gtzResp = KeyTaoWordCodeSuggestResponse.parse(data: Data(sampleGaoTieZhanJson.utf8))!
    _ = model2.applySuggestResponse(gtzResp, forWord: "高铁站", generation: model2.suggestGeneration)
    expect(
        model2.suggestedCodes.map(\.code) == ["gtq", "gtqo", "gtqoi", "gtqoio"],
        "Rule 2: 高铁站 chip order puts same-word 已收录 first, got \(model2.suggestedCodes.map(\.code))"
    )
    expect(model2.suggestedCodes[0].isSameWord && model2.suggestedCodes[0].badgeText == "已收录", "Rule 2: same-word chip shows '已收录'")
    expect(model2.code == "gtqo", "Rule 2: first free code gtqo chosen while gtq 已收录 is first chip")
}

private func testRule3_UserTypedCodeNeverOverwrittenAndEmptyRestoresSuggestion() {
    var model = KeyTaoWordCardModel()
    _ = model.open(hasFullAccess: true, hasAppGroup: true, packageKey: "builtin/keytao", schemaId: "keytao")
    _ = model.takePendingSuggestTrigger()

    // User types word, switches to code, types their own code BEFORE answer arrives.
    model.insertText("方案库")
    let gen = model.suggestGeneration
    _ = model.takePendingSuggestTrigger()
    model.selectField(.code)
    model.insertText("fx")
    expect(model.code == "fx" && model.isCodeUserEdited, "Rule 3: user typed 'fx'")

    // Answer arrives -> NEVER overwrites 'fx', chips STILL show!
    let fxkResp = KeyTaoWordCodeSuggestResponse.parse(data: Data(sampleFangAnKuJson.utf8))!
    expect(model.applySuggestResponse(fxkResp, forWord: "方案库", generation: gen), "Rule 3: response still applied")
    expect(model.code == "fx", "Rule 3: user-typed 'fx' must NOT be overwritten, got '\(model.code)'")
    expect(!model.isCodeSuggestionSelected, "Rule 3: user-typed code is not marked as auto-selected")
    expect(model.suggestedCodes.map(\.code) == ["fxko", "fxkoo", "fxkooo", "fxk"], "Rule 3: chips still show")

    // Emptying the code field gives the suggestion back!
    expect(model.backspace(), "Rule 3: delete 'x'")
    expect(model.code == "f" && model.isCodeUserEdited, "Rule 3: non-empty user code still protected")
    expect(model.backspace(), "Rule 3: delete 'f' -> empties code field")
    expect(model.code == "fxko", "Rule 3: emptying code field restores suggestion 'fxko', got '\(model.code)'")
    expect(model.isCodeSuggestionSelected && !model.isCodeUserEdited, "Rule 3: restored suggestion is selected")

    // Prefilled code on open is also protected until emptied.
    var prefilled = KeyTaoWordCardModel()
    _ = prefilled.open(word: "", code: "mycd", hasFullAccess: true, hasAppGroup: true, packageKey: "keytao", schemaId: "keytao")
    _ = prefilled.takePendingSuggestTrigger()
    prefilled.insertText("方案库")
    let preGen = prefilled.suggestGeneration
    _ = prefilled.takePendingSuggestTrigger()
    _ = prefilled.applySuggestResponse(fxkResp, forWord: "方案库", generation: preGen)
    expect(prefilled.code == "mycd", "Rule 3: prefilled code is never overwritten by arrival")
    expect(prefilled.suggestedCodes.count == 4, "Rule 3: chips still show for prefilled code")
}

private func testRule4_OnlyKeytao6PackageGetsSuggestAndSpace() {
    // 键道6 package and schemas.
    for (pkg, schema) in [
        ("builtin/keytao", "keytao"),
        ("keytao", "keytao-dz"),
        ("builtin/keytao", "keytao-bj"),
        ("keytao", "keytao-yjl"),
        ("builtin/keytao", "keytao-custom"),
        (nil as String?, "keytao"),
        (nil as String?, "keytao-dz"),
        (nil as String?, "keytao-bj"),
        (nil as String?, "keytao-yjl"),
    ] {
        expect(KeyTaoWordCardModel.isKeytao6(packageKey: pkg, schemaId: schema), "Rule 4: (\(pkg ?? "nil"), \(schema)) must be keytao6")
    }

    // Non-键道6 packages and schemas.
    for (pkg, schema) in [
        ("wanxiang", "wanxiang"),
        ("txjx", "txjx"),
        ("xmjd", "xmjd6"),
        ("keydo", "keydo"),
        ("rime_ice", "rime_ice"),
        ("builtin/keytao", "easy_en"),
        ("easy_en", "easy_en"),
        (nil as String?, "wanxiang"),
        (nil as String?, "keydo"),
        (nil as String?, ""),
        (nil as String?, nil as String?),
    ] {
        expect(!KeyTaoWordCardModel.isKeytao6(packageKey: pkg, schemaId: schema), "Rule 4: (\(pkg ?? "nil"), \(schema ?? "nil")) must NOT be keytao6")
    }

    // Non-keytao6 card: no request, no row, no empty space.
    var other = KeyTaoWordCardModel()
    _ = other.open(word: "高铁站", code: "", hasFullAccess: true, hasAppGroup: true, packageKey: "wanxiang", schemaId: "wanxiang")
    expect(!other.codeSuggestEnabled, "Rule 4: non-keytao6 disables suggest")
    expect(!other.showsSuggestRowSlot, "Rule 4: non-keytao6 reserves no chip row")
    expect(other.cardHeight == KeyTaoWordCardModel.rowHeight, "Rule 4: non-keytao6 adds zero empty height")
    expect(other.takePendingSuggestTrigger() == .cancel, "Rule 4: non-keytao6 does not fetch on open")
    other.selectField(.word)
    other.insertText("台")
    expect(other.takePendingSuggestTrigger() == .none, "Rule 4: non-keytao6 does not fetch on edit")
}

private func testRule5_ErrorOfflineEmptyNoJumpAndLandscapeYieldsFirst() {
    var model = KeyTaoWordCardModel()
    _ = model.open(hasFullAccess: true, hasAppGroup: true, packageKey: "builtin/keytao", schemaId: "keytao")
    let expectedHeight = KeyTaoWordCardModel.rowHeight + KeyTaoWordCardModel.suggestRowHeight
    expect(model.showsSuggestRowSlot, "Rule 5: reserves chip row slot while keytao6 active")
    expect(model.cardHeight == expectedHeight, "Rule 5: initial height includes one chip row")
    expect(!model.showsSuggestChips, "Rule 5: no chips visible before arrival")

    model.insertText("方案库")
    let gen = model.suggestGeneration
    _ = model.takePendingSuggestTrigger()
    expect(model.cardHeight == expectedHeight, "Rule 5: height unchanged while loading")

    // Offline / timeout / error: no error text, no chips, height unchanged.
    model.applySuggestFailure(forWord: "方案库", generation: gen)
    expect(model.errorMessage == nil, "Rule 5: network error shows no error text")
    expect(model.suggestedCodes.isEmpty && !model.showsSuggestChips, "Rule 5: chips absent on error")
    expect(model.cardHeight == expectedHeight, "Rule 5: height does not jump on error")

    // Empty codes response: no chips, no error text, height unchanged.
    let emptyResp = KeyTaoWordCodeSuggestResponse(suggestion: nil, codes: [])
    _ = model.applySuggestResponse(emptyResp, forWord: "方案库", generation: gen)
    expect(model.errorMessage == nil && model.suggestedCodes.isEmpty, "Rule 5: empty codes shows nothing")
    expect(model.cardHeight == expectedHeight, "Rule 5: height does not jump on empty codes")

    // Populated response: height still identical!
    let fxkResp = KeyTaoWordCodeSuggestResponse.parse(data: Data(sampleFangAnKuJson.utf8))!
    _ = model.applySuggestResponse(fxkResp, forWord: "方案库", generation: gen)
    expect(model.showsSuggestChips, "Rule 5: chips shown after valid response")
    expect(model.cardHeight == expectedHeight, "Rule 5: height does not jump when chips appear")

    // Small iPhone landscape height limit: chip row gives way first!
    model.setMaxCardHeight(60)
    expect(!model.showsSuggestRowSlot && !model.showsSuggestChips, "Rule 5/iPhone: chip row gives way first when maxCardHeight is tight")
    expect(model.cardHeight == KeyTaoWordCardModel.rowHeight, "Rule 5/iPhone: card shrinks to single fields row in compact landscape")
    expect(model.code == "fxko", "Rule 5/iPhone: auto-filled code stays intact even when chip row gives way")
}

private func testRule6_StaleDropInCardMemoryCacheAndClearOnClose() {
    var model = KeyTaoWordCardModel()
    _ = model.open(hasFullAccess: true, hasAppGroup: true, packageKey: "builtin/keytao", schemaId: "keytao")
    _ = model.takePendingSuggestTrigger()

    // Word A = 方案
    model.insertText("方案")
    let genA = model.suggestGeneration
    expect(model.takePendingSuggestTrigger() == .fetch(word: "方案", generation: genA, delayMs: 400), "Rule 6: fetches 方案")

    // User keeps typing -> Word B = 方案库
    model.insertText("库")
    let genB = model.suggestGeneration
    expect(genB != genA, "Rule 6: generation advances on word change")
    expect(model.takePendingSuggestTrigger() == .fetch(word: "方案库", generation: genB, delayMs: 400), "Rule 6: fetches 方案库")

    // Late answer for Word A arrives -> MUST be dropped!
    let lateResp = KeyTaoWordCodeSuggestResponse(suggestion: "fa", codes: [KeyTaoWordCodeEntry(code: "fa", takenBy: nil)])
    expect(!model.applySuggestResponse(lateResp, forWord: "方案", generation: genA), "Rule 6: late answer for old word dropped")
    expect(model.code.isEmpty && model.suggestedCodes.isEmpty, "Rule 6: dropped late answer mutates nothing")

    // Answer for Word B arrives -> accepted and cached in card memory.
    let fxkResp = KeyTaoWordCodeSuggestResponse.parse(data: Data(sampleFangAnKuJson.utf8))!
    expect(model.applySuggestResponse(fxkResp, forWord: "方案库", generation: genB), "Rule 6: current word response accepted")
    expect(model.code == "fxko" && model.suggestedCodes.count == 4, "Rule 6: Word B applied")

    // User edits word to 方案 (backspace '库'), clears old suggestion -> then re-types '库' -> served from memory!
    expect(model.backspace(), "Rule 6: backspace to 方案")
    expect(model.code.isEmpty && model.suggestedCodes.isEmpty, "Rule 6: changing word clears old auto-selected code and chips")
    let genA2 = model.suggestGeneration
    expect(model.takePendingSuggestTrigger() == .fetch(word: "方案", generation: genA2, delayMs: 400), "Rule 6: uncached 方案 schedules fetch")

    model.insertText("库")
    expect(model.takePendingSuggestTrigger() == .cancel, "Rule 6: same word 方案库 answered from memory without network fetch")
    expect(model.code == "fxko" && model.isCodeSuggestionSelected, "Rule 6: cached suggestion restored immediately")
    expect(model.suggestedCodes.map(\.code) == ["fxko", "fxkoo", "fxkooo", "fxk"], "Rule 6: cached chips restored immediately")

    // Close card -> cache MUST NOT outlive the card!
    model.close()
    _ = model.takePendingSuggestTrigger()
    _ = model.open(word: "方案库", code: "", hasFullAccess: true, hasAppGroup: true, packageKey: "builtin/keytao", schemaId: "keytao")
    expect(
        model.takePendingSuggestTrigger() == .fetch(word: "方案库", generation: model.suggestGeneration, delayMs: 0),
        "Rule 6: cache does not survive card close; reopening fetches fresh"
    )
    expect(model.code.isEmpty && model.suggestedCodes.isEmpty, "Rule 6: reopened card starts clean")
}

testDenyWithoutFullAccessOrAppGroup()
testFieldRoutingPasteAndEnterOrder()
testPrefilledEditAndCloseCleanup()
testParserAndUrlQualification()
testRule1_DebounceImmediateAutoFillSelectReplaceDeleteSubmit()
testRule2_ChipOrderBadgesAndTapSelection()
testRule3_UserTypedCodeNeverOverwrittenAndEmptyRestoresSuggestion()
testRule4_OnlyKeytao6PackageGetsSuggestAndSpace()
testRule5_ErrorOfflineEmptyNoJumpAndLandscapeYieldsFirst()
testRule6_StaleDropInCardMemoryCacheAndClearOnClose()

if failures == 0 {
    print("WordCardTests passed")
} else {
    fputs("WordCardTests failed with \(failures) failure(s)\n", stderr)
    exit(1)
}
