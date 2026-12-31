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

public struct KeyTaoWordCodeEntry: Equatable {
    public let code: String
    public let takenBy: String?

    public init(code: String, takenBy: String? = nil) {
        self.code = code
        self.takenBy = takenBy
    }
}

public struct KeyTaoWordCodeSuggestResponse: Equatable {
    public let suggestion: String?
    public let codes: [KeyTaoWordCodeEntry]

    public init(suggestion: String?, codes: [KeyTaoWordCodeEntry]) {
        self.codes = codes
        if codes.isEmpty {
            self.suggestion = nil
        } else if let suggestion, !suggestion.isEmpty {
            self.suggestion = suggestion
        } else {
            self.suggestion = codes.first(where: { $0.takenBy == nil })?.code
        }
    }

    /// Defensively parse `GET /api/phrases/infer?word=...`.
    /// Reads only `codes`, `candidateOccupancy[].code`, `candidateOccupancy[].occupants[].word`,
    /// and `suggestion`. Missing or unknown fields are ignored, and a wrong type in one entry
    /// does not discard the remaining entries.
    public static func parse(data: Data) -> KeyTaoWordCodeSuggestResponse? {
        guard !data.isEmpty, data.count <= KeyTaoWordCodeSuggestRequest.maxResponseBytes else {
            return nil
        }
        guard let object = try? JSONSerialization.jsonObject(with: data, options: []),
              let root = object as? [String: Any] else {
            return nil
        }

        var occupancyByCode: [String: String] = [:]
        if let rawOccupancy = root["candidateOccupancy"] as? [Any] {
            for item in rawOccupancy {
                guard let dict = item as? [String: Any],
                      let rawCode = dict["code"] as? String,
                      let code = KeyTaoWordCardModel.normalizeApiCode(rawCode) else {
                    continue
                }
                guard let rawOccupants = dict["occupants"] as? [Any] else { continue }
                for occupant in rawOccupants {
                    guard let occupantDict = occupant as? [String: Any],
                          let rawWord = occupantDict["word"] as? String else {
                        continue
                    }
                    let word = rawWord.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !word.isEmpty {
                        if occupancyByCode[code] == nil {
                            occupancyByCode[code] = word
                        }
                        break
                    }
                }
            }
        }

        var entries: [KeyTaoWordCodeEntry] = []
        var seen = Set<String>()
        if let rawCodes = root["codes"] as? [Any] {
            entries.reserveCapacity(rawCodes.count)
            for item in rawCodes {
                guard let rawCode = item as? String,
                      let code = KeyTaoWordCardModel.normalizeApiCode(rawCode),
                      seen.insert(code).inserted else { continue }
                entries.append(KeyTaoWordCodeEntry(code: code, takenBy: occupancyByCode[code]))
            }
        }

        if entries.isEmpty {
            return KeyTaoWordCodeSuggestResponse(suggestion: nil, codes: [])
        }

        var suggestion: String? = nil
        if let rawSuggestion = root["suggestion"] as? String,
           let cleaned = KeyTaoWordCardModel.normalizeApiCode(rawSuggestion),
           occupancyByCode[cleaned] == nil {
            suggestion = cleaned
        }

        let resolvedSuggestion = suggestion ?? entries.first(where: { $0.takenBy == nil })?.code

        return KeyTaoWordCodeSuggestResponse(suggestion: resolvedSuggestion, codes: entries)
    }

    /// Order chips matching the Rust reference:
    /// 1. Codes already occupied by the same word (`已收录`)
    /// 2. Free codes, with `suggestion` promoted to the front
    /// 3. Codes occupied by other words (in API order)
    public func orderedChips(for word: String) -> [KeyTaoWordCodeChip] {
        let trimmedWord = word.trimmingCharacters(in: .whitespacesAndNewlines)
        var sameWord: [KeyTaoWordCodeChip] = []
        var free: [KeyTaoWordCodeChip] = []
        var takenOther: [KeyTaoWordCodeChip] = []
        for entry in codes {
            if let takenBy = entry.takenBy {
                if !trimmedWord.isEmpty && takenBy == trimmedWord {
                    sameWord.append(KeyTaoWordCodeChip(code: entry.code, takenBy: takenBy, isSameWord: true))
                } else {
                    takenOther.append(KeyTaoWordCodeChip(code: entry.code, takenBy: takenBy, isSameWord: false))
                }
            } else {
                free.append(KeyTaoWordCodeChip(code: entry.code, takenBy: nil, isSameWord: false))
            }
        }
        if let preferred = codes.isEmpty ? nil : suggestion,
           let idx = free.firstIndex(where: { $0.code == preferred }),
           idx > 0 {
            let chosen = free.remove(at: idx)
            free.insert(chosen, at: 0)
        }
        return sameWord + free + takenOther
    }
}

public struct KeyTaoWordCodeChip: Equatable {
    public let code: String
    public let takenBy: String?
    public let isSameWord: Bool

    public init(code: String, takenBy: String? = nil, isSameWord: Bool = false) {
        self.code = code
        self.takenBy = takenBy
        self.isSameWord = isSameWord
    }

    public var isTaken: Bool { takenBy != nil }

    public var badgeText: String? {
        guard let takenBy else { return nil }
        return isSameWord ? "已收录" : takenBy
    }
}

public enum KeyTaoWordCardSuggestTrigger: Equatable {
    case none
    case cancel
    case fetch(word: String, generation: UInt64, delayMs: Int)
}

public enum KeyTaoWordCodeSuggestRequest {
    public static let host = "keytao.rea.ink"
    public static let path = "/api/phrases/infer"
    public static let timeoutSeconds: TimeInterval = 4.0
    public static let maxResponseBytes: Int = 64 * 1024
    public static let debounceMs: Int = 400
    public static let maxWordLength: Int = 32

    public static func isSuggestibleWord(_ word: String) -> Bool {
        let trimmed = word.trimmingCharacters(in: .whitespacesAndNewlines)
        let count = trimmed.unicodeScalars.count
        guard count >= 1, count <= maxWordLength else { return false }
        return trimmed.unicodeScalars.contains(where: isHanScalar)
    }

    public static func url(for word: String) -> URL? {
        let trimmed = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isSuggestibleWord(trimmed) else { return nil }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        guard let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: allowed) else {
            return nil
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = path
        components.percentEncodedQuery = "word=\(encoded)"
        return components.url
    }

    public static func isHanScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3007, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF,
             0x20000...0x2A6DF, 0x2A700...0x2B73F, 0x2B740...0x2B81F, 0x2B820...0x2CEAF,
             0x2CEB0...0x2EBEF, 0x2EBF0...0x2EE5F, 0x2F800...0x2FA1F, 0x30000...0x323AF:
            return true
        default:
            return false
        }
    }
}

public struct KeyTaoWordCardModel: Equatable {
    public static let rowHeight: CGFloat = 46
    public static let suggestRowHeight: CGFloat = 40
    public static let errorRowExtraHeight: CGFloat = 20
    public static let suggestDebounceMs: Int = KeyTaoWordCodeSuggestRequest.debounceMs
    private static let maxInCardCacheEntries: Int = 32

    public static let fullAccessQuickAddMessage = "请开启键盘「允许完全访问」，或在 KeyTao 中添加自造词"
    public static let fullAccessMenuMessage = "请开启键盘「允许完全访问」以编辑词库"
    public static let missingAppGroupMessage = "签名缺少 App Group，请重新签名 KeyTao"

    public private(set) var isOpen: Bool = false
    public private(set) var activeField: KeyTaoWordCardField = .word
    public private(set) var word: String = ""
    public private(set) var code: String = ""
    public private(set) var errorMessage: String?

    public private(set) var codeSuggestEnabled: Bool = false
    public private(set) var isSubmitting: Bool = false
    public private(set) var isCodeSuggestionSelected: Bool = false
    public private(set) var isCodeUserEdited: Bool = false
    public private(set) var suggestedCodes: [KeyTaoWordCodeChip] = []
    public private(set) var suggestGeneration: UInt64 = 0
    public private(set) var maxCardHeight: CGFloat? = nil
    public private(set) var pendingSuggestTrigger: KeyTaoWordCardSuggestTrigger = .none

    private var lastSuggestWord: String = ""
    private var currentPreferredSuggestion: String? = nil
    private var suggestCache: [String: KeyTaoWordCodeSuggestResponse] = [:]
    private var suggestCacheOrder: [String] = []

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

    /// Reserve the height of one chip row while 键道6 is active, unless limited height
    /// (such as a small iPhone in landscape) forces the chip row to give way first.
    public var showsSuggestRowSlot: Bool {
        guard isOpen, codeSuggestEnabled else { return false }
        if let maxCardHeight {
            let errorExtra: CGFloat = errorMessage == nil ? 0 : Self.errorRowExtraHeight
            return maxCardHeight >= Self.rowHeight + Self.suggestRowHeight + errorExtra
        }
        return true
    }

    public var showsSuggestChips: Bool {
        showsSuggestRowSlot && !suggestedCodes.isEmpty
    }

    public var cardHeight: CGFloat {
        guard isOpen else { return 0 }
        return Self.rowHeight
            + (showsSuggestRowSlot ? Self.suggestRowHeight : 0)
            + (errorMessage == nil ? 0 : Self.errorRowExtraHeight)
    }

    public var canSubmit: Bool {
        isOpen
            && !word.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static let officialKeytaoSchemas: Set<String> = ["keytao", "keytao-dz", "keytao-bj", "keytao-yjl"]

    public static func isKeytao6(packageKey: String?, schemaId: String?) -> Bool {
        let pkg = packageKey?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let schema = schemaId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return (pkg == "keytao" || pkg == "builtin/keytao") && officialKeytaoSchemas.contains(schema)
    }

    @discardableResult
    public mutating func open(
        word initialWord: String = "",
        code initialCode: String = "",
        hasFullAccess: Bool,
        hasAppGroup: Bool,
        fromCandidateMenu: Bool = false,
        packageKey: String? = nil,
        schemaId: String? = nil,
        maxCardHeight: CGFloat? = nil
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

        codeSuggestEnabled = hasFullAccess && Self.isKeytao6(packageKey: packageKey, schemaId: schemaId)
        isSubmitting = false
        self.maxCardHeight = maxCardHeight
        isCodeUserEdited = !cleanedCode.isEmpty
        isCodeSuggestionSelected = false
        suggestedCodes = []
        currentPreferredSuggestion = nil
        suggestCache.removeAll(keepingCapacity: false)
        suggestCacheOrder.removeAll(keepingCapacity: false)
        scheduleSuggestForCurrentWord(immediate: true)
        return .opened
    }

    public mutating func setMaxCardHeight(_ maxHeight: CGFloat?) {
        maxCardHeight = maxHeight
    }

    public mutating func takePendingSuggestTrigger() -> KeyTaoWordCardSuggestTrigger {
        let trigger = pendingSuggestTrigger
        pendingSuggestTrigger = .none
        return trigger
    }

    public mutating func selectField(_ field: KeyTaoWordCardField) {
        guard isOpen else { return }
        activeField = field
        errorMessage = nil
    }

    public mutating func insertText(_ text: String) {
        guard isOpen, !isSubmitting else { return }
        errorMessage = nil
        switch activeField {
        case .word:
            let cleaned = Self.sanitizeWord(text)
            if !cleaned.isEmpty {
                word.append(cleaned)
                handleWordDidChange()
            }
        case .code:
            let cleaned = Self.sanitizeCode(text)
            if !cleaned.isEmpty {
                if isCodeSuggestionSelected {
                    code = cleaned
                    isCodeSuggestionSelected = false
                } else {
                    code.append(cleaned)
                }
                isCodeUserEdited = true
            }
        }
    }

    @discardableResult
    public mutating func replaceTrailingText(
        _ previousText: String,
        deleteChars: Int,
        with replacement: String
    ) -> Bool {
        guard isOpen, !isSubmitting else { return false }
        errorMessage = nil
        switch activeField {
        case .word:
            let cleanedReplacement = Self.sanitizeWord(replacement)
            guard !cleanedReplacement.isEmpty else { return false }
            let cleanedPrevious = Self.sanitizeWord(previousText)
            if !cleanedPrevious.isEmpty {
                guard word.hasSuffix(cleanedPrevious) else { return false }
                word.removeLast(cleanedPrevious.count)
            } else if deleteChars > 0 {
                word.removeLast(min(deleteChars, word.count))
            }
            word.append(cleanedReplacement)
            handleWordDidChange()
            return true
        case .code:
            let cleanedReplacement = Self.sanitizeCode(replacement)
            guard !cleanedReplacement.isEmpty else { return false }
            let cleanedPrevious = Self.sanitizeCode(previousText)
            if !cleanedPrevious.isEmpty {
                guard code.hasSuffix(cleanedPrevious) else { return false }
                code.removeLast(cleanedPrevious.count)
            } else if deleteChars > 0 {
                code.removeLast(min(deleteChars, code.count))
            }
            code.append(cleanedReplacement)
            isCodeSuggestionSelected = false
            isCodeUserEdited = true
            return true
        }
    }

    @discardableResult
    public mutating func pasteIntoWord(_ text: String?) -> Bool {
        guard isOpen, !isSubmitting, let text else { return false }
        let cleaned = Self.sanitizeWord(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return false }
        errorMessage = nil
        word.append(cleaned)
        handleWordDidChange()
        return true
    }

    @discardableResult
    public mutating func backspace() -> Bool {
        guard isOpen, !isSubmitting else { return false }
        errorMessage = nil
        switch activeField {
        case .word:
            guard !word.isEmpty else { return false }
            word.removeLast()
            handleWordDidChange()
            return true
        case .code:
            guard !code.isEmpty else { return false }
            if isCodeSuggestionSelected {
                code = ""
                isCodeSuggestionSelected = false
                isCodeUserEdited = false
                return true
            }
            let wasUserEdited = isCodeUserEdited
            code.removeLast()
            if code.isEmpty {
                isCodeUserEdited = false
                if wasUserEdited, let preferred = currentPreferredSuggestion, !preferred.isEmpty {
                    code = preferred
                    isCodeSuggestionSelected = true
                }
            }
            return true
        }
    }

    @discardableResult
    public mutating func selectSuggestedCode(_ suggestedCode: String) -> Bool {
        guard isOpen, !isSubmitting else { return false }
        let cleaned = Self.sanitizeCode(suggestedCode)
        guard !cleaned.isEmpty else { return false }
        errorMessage = nil
        code = cleaned
        activeField = .code
        isCodeSuggestionSelected = false
        isCodeUserEdited = true
        return true
    }

    public mutating func beginSubmit() {
        guard isOpen else { return }
        isSubmitting = true
        suggestGeneration &+= 1
        pendingSuggestTrigger = .cancel
    }

    public mutating func endSubmitFailed() {
        isSubmitting = false
        if codeSuggestEnabled && suggestedCodes.isEmpty {
            scheduleSuggestForCurrentWord(immediate: false)
        }
    }

    @discardableResult
    public mutating func applySuggestResponse(
        _ response: KeyTaoWordCodeSuggestResponse,
        forWord responseWord: String,
        generation: UInt64
    ) -> Bool {
        guard isOpen, codeSuggestEnabled, !isSubmitting else { return false }
        let trimmedResponseWord = responseWord.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentTrimmedWord = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard generation == suggestGeneration, trimmedResponseWord == currentTrimmedWord else {
            return false
        }
        cacheSuggestResponse(response, forWord: trimmedResponseWord)
        applyResolvedSuggestion(response, forWord: trimmedResponseWord)
        return true
    }

    public mutating func applySuggestFailure(forWord responseWord: String, generation: UInt64) {
        guard isOpen, codeSuggestEnabled, !isSubmitting else { return }
        let trimmedResponseWord = responseWord.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentTrimmedWord = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard generation == suggestGeneration, trimmedResponseWord == currentTrimmedWord else {
            return
        }
        suggestedCodes = []
        currentPreferredSuggestion = nil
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
        codeSuggestEnabled = false
        isSubmitting = false
        isCodeSuggestionSelected = false
        isCodeUserEdited = false
        suggestedCodes = []
        currentPreferredSuggestion = nil
        lastSuggestWord = ""
        maxCardHeight = nil
        suggestCache.removeAll(keepingCapacity: false)
        suggestCacheOrder.removeAll(keepingCapacity: false)
        suggestGeneration &+= 1
        pendingSuggestTrigger = .cancel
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

    private mutating func handleWordDidChange() {
        let trimmedWord = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedWord != lastSuggestWord else { return }
        lastSuggestWord = trimmedWord
        guard codeSuggestEnabled else { return }
        scheduleSuggestForCurrentWord(immediate: false)
    }

    private mutating func scheduleSuggestForCurrentWord(immediate: Bool) {
        let trimmedWord = word.trimmingCharacters(in: .whitespacesAndNewlines)
        lastSuggestWord = trimmedWord
        guard codeSuggestEnabled else {
            suggestGeneration &+= 1
            pendingSuggestTrigger = .cancel
            return
        }

        suggestGeneration &+= 1
        if isCodeSuggestionSelected {
            code = ""
            isCodeSuggestionSelected = false
        }

        if let cached = suggestCache[trimmedWord] {
            applyResolvedSuggestion(cached, forWord: trimmedWord)
            pendingSuggestTrigger = .cancel
            return
        }

        suggestedCodes = []
        currentPreferredSuggestion = nil
        if KeyTaoWordCodeSuggestRequest.isSuggestibleWord(trimmedWord) {
            pendingSuggestTrigger = .fetch(
                word: trimmedWord,
                generation: suggestGeneration,
                delayMs: immediate ? 0 : Self.suggestDebounceMs
            )
        } else {
            pendingSuggestTrigger = .cancel
        }
    }

    private mutating func applyResolvedSuggestion(
        _ response: KeyTaoWordCodeSuggestResponse,
        forWord trimmedWord: String
    ) {
        suggestedCodes = response.orderedChips(for: trimmedWord)
        let preferred = response.codes.isEmpty ? nil : response.suggestion
        currentPreferredSuggestion = preferred
        if !isCodeUserEdited {
            if let preferred, !preferred.isEmpty {
                code = preferred
                isCodeSuggestionSelected = true
            } else if isCodeSuggestionSelected {
                code = ""
                isCodeSuggestionSelected = false
            }
        }
    }

    private mutating func cacheSuggestResponse(
        _ response: KeyTaoWordCodeSuggestResponse,
        forWord word: String
    ) {
        if suggestCache[word] == nil {
            suggestCacheOrder.append(word)
            if suggestCacheOrder.count > Self.maxInCardCacheEntries {
                let oldest = suggestCacheOrder.removeFirst()
                suggestCache.removeValue(forKey: oldest)
            }
        }
        suggestCache[word] = response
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

    static func sanitizeWord(_ raw: String) -> String {
        raw.filter { $0 != "\t" && $0 != "\r" && $0 != "\n" }
    }

    static func sanitizeCode(_ raw: String) -> String {
        raw.filter { !$0.isWhitespace && !$0.isNewline }.lowercased()
    }

    /// Normalizes a code from the suggestion API matching Rust `normalize_code`:
    /// trims whitespace, lowercases ASCII, and drops empty codes or any code
    /// containing whitespace or non-ASCII-graphic scalars.
    static func normalizeApiCode(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        for scalar in trimmed.unicodeScalars {
            if scalar.value < 0x21 || scalar.value > 0x7E {
                return nil
            }
        }
        return trimmed.lowercased()
    }
}
