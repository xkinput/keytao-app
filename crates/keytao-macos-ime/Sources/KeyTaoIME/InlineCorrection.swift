import Foundation

enum InlineCorrection {
    private static let placeholderScalar = "\u{200B}"

    static let backspaceHostFrameworkMarkers: [String] = [
        "Electron Framework.framework",
        "Chromium Embedded Framework.framework",
        "Google Chrome Framework.framework",
        "Microsoft Edge Framework.framework",
        "Brave Browser Framework.framework",
        "Arc Framework.framework",
        "Vivaldi Framework.framework",
        "QtCore.framework",
        "QtGui.framework",
        "QtWidgets.framework",
        "FlutterMacOS.framework",
        "libQt6Core.dylib",
        "libQt5Core.dylib",
    ]

    private static let backspaceHostBundleTokens: [String] = [
        "chrome", "chromium", "electron", "vscode", "cursor", "slack",
        "discord", "notion", "brave", "edge", "vivaldi", "arc",
        "upcomputer", "todesktop", "lark", "feishu",
        "com.tencent.xinwechat", "com.tencent.wechat", "com.tencent.qq",
        "com.tencent.wework", "com.tencent.meeting",
        "com.tdesktop.telegram", "ru.keepcoder.telegram",
        "com.alibaba.dingtalk", "com.dingtalk",
        "com.jetbrains.", "dev.zed.", "dev.warp.",
        "com.googlecode.iterm2", "com.apple.terminal",
        "com.mitchellh.ghostty", "net.kovidgoyal.kitty",
        "org.alacritty", "com.github.wez.wezterm",
        "com.wpsoffice", "com.kingsoft.wpsoffice",
    ]

    private static let terminalHostBundleTokens: [String] = [
        "com.googlecode.iterm2", "com.apple.terminal",
        "com.mitchellh.ghostty", "net.kovidgoyal.kitty",
        "org.alacritty", "com.github.wez.wezterm",
        "dev.warp.",
    ]

    static func isTerminalHost(bundleID: String?) -> Bool {
        guard let bundleID, !bundleID.isEmpty else { return false }
        let lower = bundleID.lowercased()
        return terminalHostBundleTokens.contains { lower.contains($0) }
    }

    struct MinimalDelta: Equatable {
        let prefixUtf16Count: Int
        let deleteOriginal: String
        let insertText: String

        var deleteCharCount: Int { deleteOriginal.count }
        var deleteUtf16Count: Int { deleteOriginal.utf16.count }
    }

    /// Trims the longest shared grapheme-cluster prefix between `original` and
    /// `committed` so hosts delete and re-insert only the differing suffix
    /// (e.g. "我要去吃反" -> "我要去吃饭" deletes 1 char "反" and inserts "饭")
    /// while callers still verify the full `original` before mutating.
    static func minimalReplacement(original: String, committed: String) -> MinimalDelta {
        var origIdx = original.startIndex
        var commIdx = committed.startIndex
        while origIdx < original.endIndex && commIdx < committed.endIndex
                && original[origIdx] == committed[commIdx] {
            origIdx = original.index(after: origIdx)
            commIdx = committed.index(after: commIdx)
        }
        let prefixUtf16 = original[..<origIdx].utf16.count
        return MinimalDelta(
            prefixUtf16Count: prefixUtf16,
            deleteOriginal: String(original[origIdx...]),
            insertText: String(committed[commIdx...])
        )
    }

    /// Hosts whose `NSTextInputClient.insertText(_:replacementRange:)` ignores or
    /// mis-handles a non-NSNotFound replacement range (Chromium/Electron, Qt such as
    /// macOS WeChat 4.x / Telegram, Flutter, JetBrains, terminals) and must use
    /// Backspace + plain insertText instead.
    static func requiresBackspaceReplacement(bundleID: String?) -> Bool {
        guard let bundleID, !bundleID.isEmpty else { return false }
        let lower = bundleID.lowercased()
        return backspaceHostBundleTokens.contains { lower.contains($0) }
    }

    static func backspaceInsertDelay(deleteCount: Int) -> TimeInterval {
        max(0.025, min(0.100, 0.015 + Double(max(deleteCount, 0)) * 0.005))
    }

    /// Decides how Escape should behave while the AI polish/translate panel is open:
    /// active composition / marked text goes to the IME, a visible prediction or
    /// candidate popup is dismissed first, and only a subsequent non-repeat Escape
    /// closes the AI panel itself.
    enum AiPanelEscapeAction: Equatable {
        case forwardToIme
        case dismissImePopup
        case dismissPanel
        case ignore
    }

    static func aiPanelEscapeAction(
        hasComposition: Bool,
        hasVisibleImePopup: Bool,
        hasExternalMarkedText: Bool,
        isRepeat: Bool
    ) -> AiPanelEscapeAction {
        if hasComposition {
            return .forwardToIme
        }
        if hasVisibleImePopup {
            return isRepeat ? .ignore : .dismissImePopup
        }
        if hasExternalMarkedText {
            return .forwardToIme
        }
        return isRepeat ? .ignore : .dismissPanel
    }

    /// Detects the exact runtime signature of a host that ignored `replacementRange`
    /// and appended `insertedUtf16Length` code units after `replaceRange`.
    static func didReplacementAppend(
        replaceRange: NSRange,
        insertedUtf16Length: Int,
        selectionAfter: NSRange
    ) -> Bool {
        guard replaceRange.location != NSNotFound,
              replaceRange.length > 0,
              insertedUtf16Length > 0,
              selectionAfter.location != NSNotFound,
              selectionAfter.length == 0 else { return false }
        return selectionAfter.location == replaceRange.location + replaceRange.length + insertedUtf16Length
    }

    enum DiffPiece: Equatable {
        case context(String)
        case change(wrong: String, fixed: String, isWholeWord: Bool)
    }

    /// Computes multi-span character-level diff pieces for CJK phrases/clauses
    /// (e.g. "我门明天去吃反" -> "我们明天去吃饭" becomes
    /// `context("我"), change("门","们"), context("明天去吃"), change("反","饭")`),
    /// while keeping pure ASCII English words whole-word for readability.
    static func diffPieces(replace: String, text: String) -> [DiffPiece] {
        let hasCjk = replace.unicodeScalars.contains(where: isCjkScalar)
            || text.unicodeScalars.contains(where: isCjkScalar)
        guard hasCjk else {
            return [.change(wrong: replace, fixed: text, isWholeWord: true)]
        }
        let a = Array(replace)
        let b = Array(text)
        let m = a.count
        let n = b.count
        guard m > 0, n > 0, m <= 40, n <= 40 else {
            return [.change(wrong: replace, fixed: text, isWholeWord: true)]
        }

        // Standard DP LCS table on Unicode characters (tiny: <= 40x40).
        var dp = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)
        for i in stride(from: m - 1, through: 0, by: -1) {
            for j in stride(from: n - 1, through: 0, by: -1) {
                if a[i] == b[j] {
                    dp[i][j] = dp[i + 1][j + 1] + 1
                } else {
                    dp[i][j] = max(dp[i + 1][j], dp[i][j + 1])
                }
            }
        }
        if dp[0][0] == 0 {
            return [.change(wrong: replace, fixed: text, isWholeWord: true)]
        }

        var pieces: [DiffPiece] = []
        var i = 0
        var j = 0
        var ctxBuf = ""
        var wrongBuf = ""
        var fixedBuf = ""

        func flushContext() {
            if !ctxBuf.isEmpty {
                pieces.append(.context(ctxBuf))
                ctxBuf = ""
            }
        }
        func flushChange() {
            if !wrongBuf.isEmpty || !fixedBuf.isEmpty {
                pieces.append(.change(wrong: wrongBuf, fixed: fixedBuf, isWholeWord: false))
                wrongBuf = ""
                fixedBuf = ""
            }
        }

        while i < m || j < n {
            if i < m && j < n && a[i] == b[j] {
                flushChange()
                ctxBuf.append(a[i])
                i += 1
                j += 1
            } else if i < m && (j == n || dp[i + 1][j] >= dp[i][j + 1]) {
                flushContext()
                wrongBuf.append(a[i])
                i += 1
            } else {
                flushContext()
                fixedBuf.append(b[j])
                j += 1
            }
        }
        flushChange()
        flushContext()
        return pieces.isEmpty ? [.change(wrong: replace, fixed: text, isWholeWord: true)] : pieces
    }

    /// Builds display diff pieces for the correction pill. When the model returns a
    /// bare replacement with no unchanged context characters (e.g. "才" -> "错"),
    /// appends up to 2 trailing context characters from `replaceTail` (stopping at
    /// whitespace or punctuation) so the user can tell which word is being fixed.
    static func displayPieces(replace: String, text: String, replaceTail: String?) -> [DiffPiece] {
        var pieces = diffPieces(replace: replace, text: text)
        let hasContext = pieces.contains {
            if case .context = $0 { return true }
            return false
        }
        guard !hasContext, let tail = replaceTail, tail.hasPrefix(replace) else {
            return pieces
        }
        let suffix = tail.dropFirst(replace.count)
        let stopScalars = CharacterSet.whitespacesAndNewlines
            .union(.punctuationCharacters)
            .union(.symbols)
        var extra = ""
        for ch in suffix {
            if extra.count >= 2 { break }
            if ch.unicodeScalars.allSatisfy({ stopScalars.contains($0) }) { break }
            extra.append(ch)
        }
        if !extra.isEmpty {
            pieces.append(.context(extra))
        }
        return pieces
    }

    static func estimatedAdvance(of text: String, lineHeight: CGFloat) -> CGFloat {
        let base = max(12, min(lineHeight, 36))
        var total: CGFloat = 0
        for scalar in text.unicodeScalars {
            total += isCjkScalar(scalar) ? base * 0.90 : base * 0.52
        }
        return total
    }

    private static func isCjkScalar(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x2FA1F,
             0x3000...0x303F, 0xFF00...0xFFEF:
            return true
        default:
            return false
        }
    }

    static func range(before selection: NSRange, length: Int) -> NSRange? {
        guard selection.location != NSNotFound, selection.length == 0,
              length > 0, selection.location >= length else { return nil }
        return NSRange(location: selection.location - length, length: length)
    }

    static func atomicRange(before marked: NSRange, length: Int) -> (verify: NSRange, replace: NSRange)? {
        guard marked.location != NSNotFound, length > 0, marked.location >= length else { return nil }
        let start = marked.location - length
        return (
            verify: NSRange(location: start, length: length),
            replace: NSRange(location: start, length: length + marked.length)
        )
    }

    static func matches(actual: String?, expected: String?) -> Bool {
        guard let actual, let expected else { return true }
        let cleaned = actual.replacingOccurrences(of: placeholderScalar, with: "")
        guard !cleaned.isEmpty else { return true }
        return cleaned.utf16.elementsEqual(expected.utf16)
    }

    static func resolveReplacement(
        verifyRange: NSRange,
        replaceRange: NSRange,
        expected: String?,
        read: (NSRange) -> String?
    ) -> NSRange? {
        let actual = read(verifyRange)
        if matches(actual: actual, expected: expected) {
            return replaceRange
        }
        if let actual, actual.contains(placeholderScalar), verifyRange.location >= 1 {
            let shiftedVerify = NSRange(location: verifyRange.location - 1, length: verifyRange.length)
            if matches(actual: read(shiftedVerify), expected: expected) {
                return NSRange(location: replaceRange.location - 1, length: replaceRange.length + 1)
            }
        }
        return nil
    }
}
