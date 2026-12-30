import CoreGraphics
import Foundation

public enum KeyTaoWordCardField: Equatable {
    case word
    case code
}

public enum KeyTaoWordCardOpenOutcome: Equatable {
    case opened
    case denied(String)
}

public enum KeyTaoWordCardSubmitAction: Equatable {
    case moveToCode
    case submit(word: String, code: String)
    case error(String)
}

public struct KeyTaoWordCardModel: Equatable {
    public static let rowHeight: CGFloat = 46
    public static let errorRowExtraHeight: CGFloat = 20

    public static let fullAccessQuickAddMessage = "请开启键盘「允许完全访问」，或在 KeyTao 中添加自造词"
    public static let fullAccessMenuMessage = "请开启键盘「允许完全访问」以编辑词库"
    public static let missingAppGroupMessage = "签名缺少 App Group，请重新签名 KeyTao"

    public private(set) var isOpen: Bool = false
    public private(set) var activeField: KeyTaoWordCardField = .word
    public private(set) var word: String = ""
    public private(set) var code: String = ""
    public private(set) var errorMessage: String?

    public init() {}

    public var showsPasteButton: Bool {
        isOpen && word.isEmpty
    }

    /// Keys below type into 词条 through the normal Rime scheme, and into 编码 as plain letters.
    public var usesNormalScheme: Bool {
        isOpen && activeField == .word
    }

    /// While the card is open nothing may reach the host application behind the keyboard.
    public var blocksHostDocument: Bool {
        isOpen
    }

    public var cardHeight: CGFloat {
        guard isOpen else { return 0 }
        return Self.rowHeight + (errorMessage == nil ? 0 : Self.errorRowExtraHeight)
    }

    @discardableResult
    public mutating func open(
        word initialWord: String = "",
        code initialCode: String = "",
        hasFullAccess: Bool,
        hasAppGroup: Bool,
        fromCandidateMenu: Bool = false
    ) -> KeyTaoWordCardOpenOutcome {
        guard hasFullAccess else {
            return .denied(fromCandidateMenu ? Self.fullAccessMenuMessage : Self.fullAccessQuickAddMessage)
        }
        guard hasAppGroup else {
            return .denied(Self.missingAppGroupMessage)
        }
        let cleanedWord = Self.sanitizeWord(initialWord)
        let cleanedCode = Self.sanitizeCode(initialCode)
        isOpen = true
        word = cleanedWord
        code = cleanedCode
        activeField = cleanedWord.isEmpty ? .word : .code
        errorMessage = nil
        return .opened
    }

    public mutating func selectField(_ field: KeyTaoWordCardField) {
        guard isOpen else { return }
        activeField = field
        errorMessage = nil
    }

    public mutating func insertText(_ text: String) {
        guard isOpen else { return }
        errorMessage = nil
        switch activeField {
        case .word:
            let cleaned = Self.sanitizeWord(text)
            if !cleaned.isEmpty {
                word.append(cleaned)
            }
        case .code:
            let cleaned = Self.sanitizeCode(text)
            if !cleaned.isEmpty {
                code.append(cleaned)
            }
        }
    }

    @discardableResult
    public mutating func pasteIntoWord(_ text: String?) -> Bool {
        guard isOpen, let text else { return false }
        let cleaned = Self.sanitizeWord(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return false }
        errorMessage = nil
        word.append(cleaned)
        return true
    }

    @discardableResult
    public mutating func backspace() -> Bool {
        guard isOpen else { return false }
        errorMessage = nil
        switch activeField {
        case .word:
            guard !word.isEmpty else { return false }
            word.removeLast()
            return true
        case .code:
            guard !code.isEmpty else { return false }
            code.removeLast()
            return true
        }
    }

    public mutating func handleEnter() -> KeyTaoWordCardSubmitAction {
        guard isOpen else { return .error("") }
        switch activeField {
        case .word:
            let trimmedWord = word.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedWord.isEmpty {
                let msg = "请输入词条"
                errorMessage = msg
                return .error(msg)
            }
            activeField = .code
            errorMessage = nil
            return .moveToCode
        case .code:
            return validateForSubmit()
        }
    }

    public mutating func handleSubmitButton() -> KeyTaoWordCardSubmitAction {
        guard isOpen else { return .error("") }
        return validateForSubmit()
    }

    public mutating func showError(_ message: String) {
        guard isOpen else { return }
        errorMessage = message
    }

    public mutating func close() {
        isOpen = false
        activeField = .word
        word = ""
        code = ""
        errorMessage = nil
    }

    public static func successMessage(word: String, alreadyExists: Bool, coreMessage: String?) -> String {
        if alreadyExists {
            if let coreMessage, !coreMessage.isEmpty {
                return coreMessage
            }
            return "「\(word)」已在用户词库中"
        }
        return "已添加「\(word)」，打开 KeyTao 后生效"
    }

    private mutating func validateForSubmit() -> KeyTaoWordCardSubmitAction {
        let trimmedWord = word.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedWord.isEmpty {
            activeField = .word
            let msg = "请输入词条"
            errorMessage = msg
            return .error(msg)
        }
        let trimmedCode = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmedCode.isEmpty {
            activeField = .code
            let msg = "请输入编码"
            errorMessage = msg
            return .error(msg)
        }
        if trimmedCode.contains(where: \.isWhitespace) {
            activeField = .code
            let msg = "编码不能包含空格"
            errorMessage = msg
            return .error(msg)
        }
        errorMessage = nil
        return .submit(word: trimmedWord, code: trimmedCode)
    }

    private static func sanitizeWord(_ raw: String) -> String {
        raw.filter { $0 != "\t" && $0 != "\r" && $0 != "\n" }
    }

    private static func sanitizeCode(_ raw: String) -> String {
        raw.filter { !$0.isWhitespace && !$0.isNewline }.lowercased()
    }
}
