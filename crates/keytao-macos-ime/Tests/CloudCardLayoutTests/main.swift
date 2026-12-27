import CoreGraphics
import Foundation

let tabWidth: CGFloat = 43
let short = CloudCardLayout(widths: [49.2, 57, 51], maxWidth: 640, iconWidth: 14,
                            tabWidth: tabWidth, tabInHeader: true, rowHeight: 24)
precondition(short.rowCount == 1)
precondition(short.frames.map(\.width) == [50, 57, 51])
precondition(short.frames.map(\.minX) == [86, 142, 205])
precondition(short.size == CGSize(width: 266, height: 36))
precondition(short.tabOrigin == CGPoint(x: 30, y: short.topRowY))

let phraseWidths: [CGFloat] = [134.1, 146, 148.3, 172, 190]
let wrapped = CloudCardLayout(widths: phraseWidths, maxWidth: 640, iconWidth: 14,
                              tabWidth: tabWidth, tabInHeader: true, rowHeight: 24)
precondition(wrapped.rowCount == 2)
precondition(wrapped.frames.map(\.width) == [135, 146, 149, 172, 190])
precondition(wrapped.frames.map(\.minY) == [35, 35, 35, 6, 6])
precondition(wrapped.frames[3].minX == 10)
precondition(wrapped.frames.allSatisfy { $0.maxX <= wrapped.size.width - 10 })
precondition(wrapped.size == CGSize(width: 538, height: 65))

let narrow = CloudCardLayout(widths: [370, 420], maxWidth: 400, iconWidth: 14,
                             tabWidth: tabWidth, tabInHeader: true, rowHeight: 24)
precondition(narrow.rowCount == 3)
precondition(narrow.frames.map(\.minY) == [35, 6])
precondition(narrow.frames.map(\.width) == [370, 380])
precondition(narrow.size.width == 400)

let standalone = CloudCardLayout(widths: [49.2, 57, 51], maxWidth: 640, iconWidth: 14,
                                 tabWidth: tabWidth, tabInHeader: false, rowHeight: 24)
precondition(standalone.dividerX == 30)
precondition(standalone.frames.map(\.minX) == [37, 140, 203])
precondition(standalone.tabOrigin == CGPoint(x: 91, y: standalone.topRowY))

let standaloneNarrow = CloudCardLayout(widths: [420, 57], maxWidth: 400, iconWidth: 14,
                                       tabWidth: tabWidth, tabInHeader: false, rowHeight: 24)
let first = standaloneNarrow.frames[0]
precondition(first.minY < standaloneNarrow.topRowY)
precondition(standaloneNarrow.tabOrigin == CGPoint(x: first.maxX + 4, y: first.minY))
precondition(first.width == 333)

let correction = CloudCardLayout(widths: [100, 57], maxWidth: 400, iconWidth: 14,
                                 tabWidth: tabWidth, tabInHeader: false, tabBeforeFirst: true, rowHeight: 24)
precondition(correction.tabOrigin == CGPoint(x: 37, y: correction.topRowY))
precondition(correction.frames[0].minX == 84)
precondition(correction.frames[0].width == 100)

let correctionWrapped = CloudCardLayout(widths: [330, 57], maxWidth: 400, iconWidth: 14,
                                        tabWidth: tabWidth, tabInHeader: false, tabBeforeFirst: true, rowHeight: 24)
precondition(correctionWrapped.frames[0].width == 330)
precondition(correctionWrapped.tabOrigin == CGPoint(x: 10, y: correctionWrapped.frames[0].minY))

for layout in [short, wrapped, narrow, standalone, standaloneNarrow, correction, correctionWrapped] {
    guard let origin = layout.tabOrigin else { preconditionFailure("Tab badge should fit") }
    let badge = CGRect(origin: origin, size: CGSize(width: tabWidth, height: 24))
    precondition(badge.maxX <= layout.size.width - CloudCardLayout.padX)
    precondition(layout.frames.allSatisfy {
        !$0.intersects(badge) && $0.maxX <= layout.size.width - CloudCardLayout.padX
    })
}

print("Cloud card layout tests passed")

let tail = "格试🙂"
let tailRange = InlineCorrection.range(before: NSRange(location: 8, length: 0), length: tail.utf16.count)
precondition(tailRange == NSRange(location: 4, length: 4))
precondition(InlineCorrection.range(before: NSRange(location: NSNotFound, length: 0), length: 4) == nil)
precondition(InlineCorrection.range(before: NSRange(location: 8, length: 1), length: 4) == nil)
precondition(InlineCorrection.range(before: NSRange(location: 3, length: 0), length: 4) == nil)
precondition(InlineCorrection.matches(actual: nil, expected: tail))
precondition(InlineCorrection.matches(actual: "", expected: tail))
precondition(InlineCorrection.matches(actual: "\u{200B}", expected: tail))
precondition(InlineCorrection.matches(actual: tail, expected: tail))
precondition(InlineCorrection.matches(actual: tail + "\u{200B}", expected: tail))
precondition(!InlineCorrection.matches(actual: "格式🙂", expected: tail))

let atomic = InlineCorrection.atomicRange(before: NSRange(location: 8, length: 1), length: tail.utf16.count)
precondition(atomic?.verify == NSRange(location: 4, length: 4))
precondition(atomic?.replace == NSRange(location: 4, length: 5))
precondition(InlineCorrection.atomicRange(before: NSRange(location: NSNotFound, length: 0), length: 4) == nil)
precondition(InlineCorrection.atomicRange(before: NSRange(location: 3, length: 1), length: 4) == nil)

let shifted = InlineCorrection.resolveReplacement(
    verifyRange: NSRange(location: 5, length: 4),
    replaceRange: NSRange(location: 5, length: 4),
    expected: tail
) { range in
    if range == NSRange(location: 5, length: 4) { return "试🙂\u{200B}" }
    if range == NSRange(location: 4, length: 4) { return tail }
    return nil
}
precondition(shifted == NSRange(location: 4, length: 5))

let cjkPrefixDiff = InlineCorrection.diffPieces(replace: "才别字", text: "错别字")
precondition(cjkPrefixDiff == [.change(wrong: "才", fixed: "错", isWholeWord: false), .context("别字")])
let cjkSuffixDiff = InlineCorrection.diffPieces(replace: "权为", text: "权威")
precondition(cjkSuffixDiff == [.context("权"), .change(wrong: "为", fixed: "威", isWholeWord: false)])
let multiDiff = InlineCorrection.diffPieces(replace: "我门明天去吃反", text: "我们明天去吃饭")
precondition(multiDiff == [
    .context("我"),
    .change(wrong: "门", fixed: "们", isWholeWord: false),
    .context("明天去吃"),
    .change(wrong: "反", fixed: "饭", isWholeWord: false),
])
let englishDiff = InlineCorrection.diffPieces(replace: "documetn", text: "document")
precondition(englishDiff == [.change(wrong: "documetn", fixed: "document", isWholeWord: true)])
precondition(InlineCorrection.displayPieces(replace: "才误", text: "错误", replaceTail: "才误的词条") == [
    .change(wrong: "才", fixed: "错", isWholeWord: false),
    .context("误"),
])
precondition(InlineCorrection.displayPieces(replace: "才", text: "错", replaceTail: "才误的词条") == [
    .change(wrong: "才", fixed: "错", isWholeWord: true),
    .context("误的"),
])
precondition(InlineCorrection.displayPieces(replace: "才", text: "错", replaceTail: "才，词条") == [
    .change(wrong: "才", fixed: "错", isWholeWord: true),
])
precondition(InlineCorrection.estimatedAdvance(of: "才别字", lineHeight: 20) > 40)

for host in [
    "com.tencent.xinWeChat",
    "com.tdesktop.Telegram",
    "com.tencent.qq",
    "com.jetbrains.intellij",
    "com.googlecode.iterm2",
    "computer.up.upcomputer",
    "com.google.Chrome",
] {
    precondition(InlineCorrection.requiresBackspaceReplacement(bundleID: host), "Expected backspace host: \(host)")
}
for native in ["com.apple.Notes", "com.apple.TextEdit", "com.apple.Safari", "com.apple.dt.Xcode", nil, ""] {
    precondition(!InlineCorrection.requiresBackspaceReplacement(bundleID: native), "Expected native host: \(native ?? "nil")")
}
precondition(InlineCorrection.backspaceHostFrameworkMarkers.contains("QtCore.framework"))
precondition(InlineCorrection.backspaceHostFrameworkMarkers.contains("FlutterMacOS.framework"))
precondition(InlineCorrection.backspaceInsertDelay(deleteCount: 2) == 0.025)
precondition(abs(InlineCorrection.backspaceInsertDelay(deleteCount: 6) - 0.045) < 0.0001)
precondition(InlineCorrection.backspaceInsertDelay(deleteCount: 24) == 0.100)
precondition(InlineCorrection.didReplacementAppend(
    replaceRange: NSRange(location: 3, length: 5),
    insertedUtf16Length: 5,
    selectionAfter: NSRange(location: 13, length: 0)
))
precondition(!InlineCorrection.didReplacementAppend(
    replaceRange: NSRange(location: 3, length: 5),
    insertedUtf16Length: 5,
    selectionAfter: NSRange(location: 8, length: 0)
))
precondition(InlineCorrection.aiPanelEscapeAction(
    hasComposition: true, hasVisibleImePopup: true, hasExternalMarkedText: true, isRepeat: false
) == .forwardToIme)
precondition(InlineCorrection.aiPanelEscapeAction(
    hasComposition: false, hasVisibleImePopup: true, hasExternalMarkedText: true, isRepeat: false
) == .dismissImePopup)
precondition(InlineCorrection.aiPanelEscapeAction(
    hasComposition: false, hasVisibleImePopup: true, hasExternalMarkedText: true, isRepeat: true
) == .ignore)
precondition(InlineCorrection.aiPanelEscapeAction(
    hasComposition: false, hasVisibleImePopup: false, hasExternalMarkedText: true, isRepeat: false
) == .forwardToIme)
precondition(InlineCorrection.aiPanelEscapeAction(
    hasComposition: false, hasVisibleImePopup: false, hasExternalMarkedText: false, isRepeat: false
) == .dismissPanel)
precondition(InlineCorrection.aiPanelEscapeAction(
    hasComposition: false, hasVisibleImePopup: false, hasExternalMarkedText: false, isRepeat: true
) == .ignore)
precondition(InlineCorrection.isTerminalHost(bundleID: "com.googlecode.iterm2"))
precondition(InlineCorrection.isTerminalHost(bundleID: "com.apple.Terminal"))
precondition(InlineCorrection.isTerminalHost(bundleID: "com.mitchellh.ghostty"))
precondition(!InlineCorrection.isTerminalHost(bundleID: "com.tencent.xinWeChat"))
precondition(!InlineCorrection.isTerminalHost(bundleID: "ink.rea.keytao-app"))

let minimalCjk = InlineCorrection.minimalReplacement(original: "我要去吃反", committed: "我要去吃饭")
precondition(minimalCjk.prefixUtf16Count == 4)
precondition(minimalCjk.deleteOriginal == "反")
precondition(minimalCjk.insertText == "饭")
precondition(minimalCjk.deleteCharCount == 1)

let minimalMid = InlineCorrection.minimalReplacement(original: "我门明天去吃反", committed: "我们明天去吃饭")
precondition(minimalMid.prefixUtf16Count == 1)
precondition(minimalMid.deleteOriginal == "门明天去吃反")
precondition(minimalMid.insertText == "们明天去吃饭")

let minimalAppend = InlineCorrection.minimalReplacement(original: "hello", committed: "hello!")
precondition(minimalAppend.deleteCharCount == 0 && minimalAppend.insertText == "!")

print("Inline correction range tests passed")
