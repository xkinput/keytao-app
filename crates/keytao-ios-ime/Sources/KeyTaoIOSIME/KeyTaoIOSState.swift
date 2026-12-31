import Foundation
import UIKit

struct ClipboardEntry {
    var key: String
    var text: String? = nil
    var mime: String? = nil
    var name: String? = nil
    var size: Int = 0
    var width: Int = 0
    var height: Int = 0
    var thumb: UIImage? = nil
    var pinned: Bool = false
    var timestamp: TimeInterval = 0
    var preview: String = ""

    init(
        key: String,
        text: String? = nil,
        mime: String? = nil,
        name: String? = nil,
        size: Int = 0,
        width: Int = 0,
        height: Int = 0,
        thumb: UIImage? = nil,
        pinned: Bool = false,
        timestamp: TimeInterval = 0,
        preview: String? = nil
    ) {
        self.key = key
        self.text = text
        self.mime = mime
        self.name = name
        self.size = size
        self.width = width
        self.height = height
        self.thumb = thumb
        self.pinned = pinned
        self.timestamp = timestamp
        self.preview = preview ?? text.map { keyTaoBuildClipboardPreview($0) } ?? ""
    }
}

struct KeyTaoQuickAddWordResult: Decodable, Equatable {
    let ok: Bool
    let word: String?
    let code: String?
    let alreadyExists: Bool?
    let message: String?
    let needsDeploy: Bool?
    let error: String?
}

struct KeyTaoCandidateWordRequest: Codable, Equatable {
    var action: String
    let packageKey: String?
    let schema: String
    let word: String
    let code: String
}

public struct KeyTaoCandidate: Codable, Equatable {
    public var text: String
    public var comment: String?
    public var index: Int?
    public var replace: String?
    public var deleteChars: Int?
    public var replaceTail: String?

    enum CodingKeys: String, CodingKey {
        case text, comment, index, replace
        case deleteChars = "delete_chars"
        case replaceTail = "replace_tail"
    }

    public init(
        text: String,
        comment: String?,
        index: Int? = nil,
        replace: String? = nil,
        deleteChars: Int? = nil,
        replaceTail: String? = nil
    ) {
        self.text = text
        self.comment = comment
        self.index = index
        self.replace = replace
        self.deleteChars = deleteChars
        self.replaceTail = replaceTail
    }
}

public struct KeyTaoPanelCandidate: Codable, Equatable {
    public var index: Int
    public var label: String
    public var text: String
    public var comment: String?
    public var selected: Bool
    public var replace: String? = nil
    public var deleteChars: Int? = nil
    public var replaceTail: String? = nil
}

public struct KeyTaoPanelNavigation: Codable, Equatable {
    public var canGoPrevious: Bool
    public var canGoNext: Bool
}

public struct KeyTaoPanelModel: Codable, Equatable {
    public var preedit: String?
    public var candidates: [KeyTaoPanelCandidate]
    public var navigation: KeyTaoPanelNavigation

    public static let empty = KeyTaoPanelModel(
        preedit: nil,
        candidates: [],
        navigation: KeyTaoPanelNavigation(canGoPrevious: false, canGoNext: false)
    )
}

public struct KeyTaoImeState: Codable, Equatable {
    public var preedit: String
    /// Caret inside `preedit`, in Unicode scalars. Convert with
    /// `keytao_utf16_offset_from_chars` before handing it to UIKit.
    public var cursor: Int
    /// Converted/selected span inside `preedit`, also in Unicode scalars.
    public var selStart: Int
    public var selEnd: Int
    public var candidates: [KeyTaoCandidate]
    public var highlightedCandidateIndex: Int
    public var pageSize: Int
    public var page: Int
    public var isLastPage: Bool
    public var committed: String
    public var deleteBefore = 0
    public var replaceOriginal: String? = nil
    public var selectKeys: String
    public var asciiMode: Bool
    public var switchHint: String?
    public var chordComposer: Bool
    public var schemaId: String
    public var schemaName: String
    public var accepted: Bool
    public var candidatePanel: KeyTaoPanelModel
    public var prediction = false
    public var predictionSource: String? = nil
    public var predictionLoading = false
    public var cloudStart: Int?
    public var cloudFocused = false

    public var hasComposition: Bool {
        !prediction && (!preedit.isEmpty || !candidates.isEmpty || !candidatePanel.candidates.isEmpty)
    }

    var nativeCandidates: ArraySlice<KeyTaoCandidate> {
        candidates.prefix(prediction ? 0 : cloudStart ?? candidates.count)
    }

    var cloudCandidates: [KeyTaoCandidate] {
        guard let start = prediction ? 0 : cloudStart,
              candidates.indices.contains(start) else { return [] }
        return candidates[start...].enumerated().map { offset, candidate in
            var item = candidate
            item.comment = nil
            item.index = start + offset
            return item
        }
    }

    var isPackageSwitcher: Bool {
        schemaId == ".keytao_packages"
    }

    var hasVisiblePrediction: Bool {
        prediction || predictionLoading
    }

    public func withoutTransientCommit() -> KeyTaoImeState {
        var next = self
        next.committed = ""
        next.deleteBefore = 0
        next.replaceOriginal = nil
        next.accepted = false
        next.switchHint = nil
        return next
    }

    public static let empty = KeyTaoImeState(
        preedit: "",
        cursor: 0,
        selStart: 0,
        selEnd: 0,
        candidates: [],
        highlightedCandidateIndex: 0,
        pageSize: 0,
        page: 0,
        isLastPage: true,
        committed: "",
        selectKeys: "",
        asciiMode: false,
        schemaName: "",
        accepted: false,
        candidatePanel: .empty
    )

    public enum CodingKeys: String, CodingKey {
        case preedit
        case cursor
        case selStart
        case selEnd
        case candidates
        case highlightedCandidateIndex
        case pageSize
        case page
        case isLastPage
        case committed
        case deleteBefore = "delete_before"
        case replaceOriginal = "replace_original"
        case selectKeys
        case asciiMode
        case switchHint
        case chordComposer
        case schemaId
        case schemaName
        case accepted
        case candidatePanel
        case prediction
        case predictionSource = "prediction_source"
        case predictionLoading = "prediction_loading"
        case cloudStart = "cloud_start"
        case cloudFocused = "cloud_focused"
    }

    // Decoded field by field so that a runtime that adds or drops a key in the
    // shared state JSON degrades that one field instead of failing the whole
    // decode, which would leave the keyboard without any state at all.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let empty = Self.empty
        preedit = Self.field(container, .preedit, empty.preedit)
        cursor = Self.field(container, .cursor, empty.cursor)
        selStart = Self.field(container, .selStart, empty.selStart)
        selEnd = Self.field(container, .selEnd, empty.selEnd)
        candidates = Self.field(container, .candidates, empty.candidates)
        highlightedCandidateIndex = Self.field(container, .highlightedCandidateIndex, empty.highlightedCandidateIndex)
        pageSize = Self.field(container, .pageSize, empty.pageSize)
        page = Self.field(container, .page, empty.page)
        isLastPage = Self.field(container, .isLastPage, empty.isLastPage)
        committed = Self.field(container, .committed, empty.committed)
        deleteBefore = Self.field(container, .deleteBefore, 0)
        replaceOriginal = Self.field(container, .replaceOriginal, nil)
        selectKeys = Self.field(container, .selectKeys, empty.selectKeys)
        asciiMode = Self.field(container, .asciiMode, empty.asciiMode)
        switchHint = Self.field(container, .switchHint, empty.switchHint)
        chordComposer = Self.field(container, .chordComposer, empty.chordComposer)
        schemaId = Self.field(container, .schemaId, empty.schemaId)
        schemaName = Self.field(container, .schemaName, empty.schemaName)
        accepted = Self.field(container, .accepted, empty.accepted)
        candidatePanel = Self.field(container, .candidatePanel, empty.candidatePanel)
        prediction = Self.field(container, .prediction, false)
        predictionSource = Self.field(container, .predictionSource, nil)
        predictionLoading = Self.field(container, .predictionLoading, false)
        cloudStart = (try? container.decodeIfPresent(Int.self, forKey: .cloudStart))
            .flatMap { $0 >= 0 && $0 < candidates.count ? $0 : nil }
        cloudFocused = Self.field(container, .cloudFocused, false)
        if prediction {
            candidatePanel = .empty
        } else if let cloudStart {
            candidatePanel.candidates.removeAll { $0.index >= cloudStart }
        }
    }

    private static func field<Value: Decodable>(
        _ container: KeyedDecodingContainer<CodingKeys>,
        _ key: CodingKeys,
        _ fallback: Value
    ) -> Value {
        ((try? container.decodeIfPresent(Value.self, forKey: key)) ?? nil) ?? fallback
    }

    public init(
        preedit: String,
        cursor: Int,
        selStart: Int,
        selEnd: Int,
        candidates: [KeyTaoCandidate],
        highlightedCandidateIndex: Int,
        pageSize: Int,
        page: Int,
        isLastPage: Bool,
        committed: String,
        selectKeys: String,
        asciiMode: Bool,
        switchHint: String? = nil,
        chordComposer: Bool = false,
        schemaId: String = "",
        schemaName: String,
        accepted: Bool,
        candidatePanel: KeyTaoPanelModel
    ) {
        self.preedit = preedit
        self.cursor = cursor
        self.selStart = selStart
        self.selEnd = selEnd
        self.candidates = candidates
        self.highlightedCandidateIndex = highlightedCandidateIndex
        self.pageSize = pageSize
        self.page = page
        self.isLastPage = isLastPage
        self.committed = committed
        self.selectKeys = selectKeys
        self.asciiMode = asciiMode
        self.switchHint = switchHint
        self.chordComposer = chordComposer
        self.schemaId = schemaId
        self.schemaName = schemaName
        self.accepted = accepted
        self.candidatePanel = candidatePanel
    }
}

extension KeyTaoImeState {
    public static var decodeCountForTesting: Int = 0

    static func decode(json: String?) -> KeyTaoImeState? {
        guard let json, let data = json.data(using: .utf8) else {
            return nil
        }
        decodeCountForTesting += 1
        return try? JSONDecoder().decode(KeyTaoImeState.self, from: data)
    }
}

/// Snapshot of the host field immediately after a handwriting commit or replacement.
/// Used to distinguish late host echoes of our own edit from foreign cursor moves or edits.
public struct KeyTaoHandwritingReplaceContext: Equatable {
    public let committedText: String
    public let expectedBefore: String
    public let expectedAfter: String

    public init(committedText: String, expectedBefore: String, expectedAfter: String) {
        self.committedText = committedText
        self.expectedBefore = expectedBefore
        self.expectedAfter = expectedAfter
    }

    public static func afterCommit(
        before: String?,
        after: String?,
        committedText: String
    ) -> KeyTaoHandwritingReplaceContext {
        KeyTaoHandwritingReplaceContext(
            committedText: committedText,
            expectedBefore: (before ?? "") + committedText,
            expectedAfter: after ?? ""
        )
    }

    /// Strict field check when the user taps another candidate (the only moment text is deleted).
    public func matchesForReplace(
        before: String?,
        after: String?,
        selectedText: String?,
        previousText: String
    ) -> Bool {
        guard selectedText?.isEmpty != false else { return false }
        guard let actualBefore = before else { return false }
        let targetText = previousText.isEmpty ? committedText : previousText
        guard !targetText.isEmpty else { return false }
        guard Self.beforeMatches(actual: actualBefore, expected: expectedBefore, committedText: targetText) else {
            return false
        }
        return Self.afterMatches(actual: after ?? "", expected: expectedAfter)
    }

    /// Early invalidation check in `textDidChange` / `selectionDidChange`.
    /// Ends replace state only on a clear difference; `nil` means "not known yet" and ends nothing.
    public func clearlyDivergedInCallback(
        before: String?,
        after: String?,
        selectedText: String?
    ) -> Bool {
        if selectedText?.isEmpty == false {
            return true
        }
        if let actualBefore = before {
            if !Self.beforeMatches(actual: actualBefore, expected: expectedBefore, committedText: committedText) {
                return true
            }
            if let actualAfter = after {
                if !Self.afterMatches(actual: actualAfter, expected: expectedAfter) {
                    return true
                }
            } else if !expectedAfter.isEmpty {
                return true
            }
        } else if let actualAfter = after {
            if !Self.afterMatches(actual: actualAfter, expected: expectedAfter) {
                return true
            }
        }
        return false
    }

    public func updatedAfterReplace(
        previousText: String,
        replacement: String
    ) -> KeyTaoHandwritingReplaceContext {
        let baseBefore: String
        if !previousText.isEmpty, expectedBefore.hasSuffix(previousText) {
            baseBefore = String(expectedBefore.dropLast(previousText.count)) + replacement
        } else {
            baseBefore = replacement
        }
        return KeyTaoHandwritingReplaceContext(
            committedText: replacement,
            expectedBefore: baseBefore,
            expectedAfter: expectedAfter
        )
    }

    private static func beforeMatches(actual: String, expected: String, committedText: String) -> Bool {
        guard !committedText.isEmpty else { return false }
        let suffixOverlap = expected.hasSuffix(actual) || actual.hasSuffix(expected)
        guard suffixOverlap else { return false }
        return actual.hasSuffix(committedText) && expected.hasSuffix(committedText)
    }

    private static func afterMatches(actual: String, expected: String) -> Bool {
        if actual == expected {
            return true
        }
        guard !actual.isEmpty && !expected.isEmpty else {
            return false
        }
        return actual.hasPrefix(expected) || expected.hasPrefix(actual)
    }
}
