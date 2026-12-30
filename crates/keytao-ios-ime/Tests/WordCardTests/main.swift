import CoreGraphics
import Foundation

private var failures = 0

private func expect(_ condition: @autoclosure () -> Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
    if !condition() {
        failures += 1
        fputs("FAIL \(file):\(line): \(message)\n", stderr)
    }
}

private func testDenyWithoutFullAccessOrAppGroup() {
    var model = KeyTaoWordCardModel()

    let noFullAccess = model.open(hasFullAccess: false, hasAppGroup: true)
    expect(noFullAccess == .denied(KeyTaoWordCardModel.fullAccessQuickAddMessage), "quick add denied without full access")
    expect(!model.isOpen && model.cardHeight == 0 && !model.blocksHostDocument, "card stays closed without full access")

    let menuNoFullAccess = model.open(word: "高铁站", code: "gtz", hasFullAccess: false, hasAppGroup: true, fromCandidateMenu: true)
    expect(menuNoFullAccess == .denied(KeyTaoWordCardModel.fullAccessMenuMessage), "menu edit denied without full access")
    expect(!model.isOpen, "card stays closed on menu deny")

    let noAppGroup = model.open(hasFullAccess: true, hasAppGroup: false)
    expect(noAppGroup == .denied(KeyTaoWordCardModel.missingAppGroupMessage), "denied without App Group")
    expect(!model.isOpen && model.cardHeight == 0, "card stays closed without App Group")
}

private func testFieldRoutingPasteAndEnterOrder() {
    var model = KeyTaoWordCardModel()
    expect(model.open(hasFullAccess: true, hasAppGroup: true) == .opened, "card opens cleanly")
    expect(model.isOpen && model.blocksHostDocument, "open card blocks host document")
    expect(model.activeField == .word && model.usesNormalScheme, "initial focus on word uses normal scheme")
    expect(model.showsPasteButton, "paste button shown while word is empty")
    expect(model.cardHeight == KeyTaoWordCardModel.rowHeight, "card is one row high")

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

testDenyWithoutFullAccessOrAppGroup()
testFieldRoutingPasteAndEnterOrder()
testPrefilledEditAndCloseCleanup()

if failures == 0 {
    print("WordCardTests passed")
} else {
    fputs("WordCardTests failed with \(failures) failure(s)\n", stderr)
    exit(1)
}
