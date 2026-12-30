import Foundation
import CKeytaoCore

/// One candidate as keytao-theme already laid it out: label, text and comment
/// are decided by the shared UI model, never by the AppKit renderer.
struct KeyTaoPanelCandidate: Decodable {
    var index: Int
    var label: String
    var text: String
    var comment: String?
    var selected: Bool
    var replace: String? = nil
    var deleteChars: Int? = nil
    var replaceTail: String? = nil
}

struct KeyTaoPanelNavigation: Decodable {
    var canGoPrevious: Bool
    var canGoNext: Bool

    static let empty = KeyTaoPanelNavigation(canGoPrevious: false, canGoNext: false)
}

struct KeyTaoPanelModel: Decodable {
    var preedit: String?
    var preeditCaretRange: NSRange? = nil
    var isPackageSwitcher: Bool = false
    var isPrediction: Bool = false
    var predictionSource: String? = nil
    var isPredictionLoading: Bool = false
    var cloudStart: Int? = nil
    var cloudFocused: Bool = false

    var isUnfocusedHabitPrediction: Bool {
        isPrediction && predictionSource == "habit" && !cloudFocused
    }
    var schemaID: String = ""
    var orientation: CandidatePanelOrientation
    var candidates: [KeyTaoPanelCandidate]
    var navigation: KeyTaoPanelNavigation

    enum CodingKeys: String, CodingKey {
        case preedit, orientation, candidates, navigation
    }

    static let empty = KeyTaoPanelModel(
        preedit: nil,
        orientation: .vertical,
        candidates: [],
        navigation: .empty
    )
}

struct KeyTaoModeHintModel: Decodable {
    var asciiMode: Bool
    var text: String

    static let empty = KeyTaoModeHintModel(asciiMode: false, text: "")
}

/// The shared IME state as keytao-core-ffi serializes it.
///
/// macOS reads the JSON flavour rather than the flat C struct so that the
/// candidate panel and the mode hint come from keytao-theme's models instead of
/// being recomputed here.
struct KeyTaoImeState: Decodable {
    var preedit: String
    var commitPreview: String
    /// Caret inside `preedit`, counted in Unicode scalars. Map it with
    /// `keytao_utf16_offset_from_chars` before handing it to IMKit.
    var cursor: Int
    /// Converted/selected span inside `preedit`, also in Unicode scalars.
    var selStart: Int
    var selEnd: Int
    var committed: String
    var deleteBefore = 0
    var replaceOriginal: String? = nil
    var asciiMode: Bool
    var englishMode: Bool
    var chordComposer: Bool
    var schemaId: String
    var accepted: Bool
    var candidatePanel: KeyTaoPanelModel
    var modeHint: KeyTaoModeHintModel
    var switchHint: String? = nil
    var prediction = false
    var predictionSource: String? = nil
    var predictionLoading = false
    var cloudStart: Int? = nil
    var cloudFocused: Bool = false

    var hasComposition: Bool {
        !prediction && (!preedit.isEmpty || !candidatePanel.candidates.isEmpty)
    }

    var hasPredictionCandidates: Bool {
        prediction && !candidatePanel.candidates.isEmpty
    }

    var isUnfocusedHabitPrediction: Bool {
        prediction && predictionSource == "habit" && !cloudFocused
    }

    var isPackageSwitcher: Bool {
        schemaId == ".keytao_packages"
    }

    static let empty = KeyTaoImeState(
        preedit: "",
        commitPreview: "",
        cursor: 0,
        selStart: 0,
        selEnd: 0,
        committed: "",
        asciiMode: false,
        englishMode: false,
        chordComposer: false,
        schemaId: "",
        accepted: false,
        candidatePanel: .empty,
        modeHint: .empty
    )

    enum CodingKeys: String, CodingKey {
        case preedit
        case commitPreview
        case cursor
        case selStart
        case selEnd
        case committed
        case deleteBefore = "delete_before"
        case replaceOriginal = "replace_original"
        case asciiMode
        case englishMode
        case chordComposer
        case schemaId
        case accepted
        case candidatePanel
        case modeHint
        case switchHint
        case prediction
        case predictionSource = "prediction_source"
        case predictionLoading = "prediction_loading"
        case cloudStart = "cloud_start"
        case cloudFocused = "cloud_focused"
        case selectKeys
    }

    // Decoded field by field so that a runtime which adds or drops a key
    // degrades that one field instead of failing the whole decode, which would
    // leave the controller without any state at all.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let empty = Self.empty
        preedit = Self.decode(container, .preedit, empty.preedit)
        commitPreview = Self.decode(container, .commitPreview, empty.commitPreview)
        cursor = Self.decode(container, .cursor, empty.cursor)
        selStart = Self.decode(container, .selStart, empty.selStart)
        selEnd = Self.decode(container, .selEnd, empty.selEnd)
        committed = Self.decode(container, .committed, empty.committed)
        deleteBefore = Self.decode(container, .deleteBefore, 0)
        replaceOriginal = Self.decode(container, .replaceOriginal, nil)
        asciiMode = Self.decode(container, .asciiMode, empty.asciiMode)
        englishMode = Self.decode(container, .englishMode, asciiMode)
        chordComposer = Self.decode(container, .chordComposer, empty.chordComposer)
        schemaId = Self.decode(container, .schemaId, empty.schemaId)
        accepted = Self.decode(container, .accepted, empty.accepted)
        candidatePanel = Self.decode(container, .candidatePanel, empty.candidatePanel)
        modeHint = Self.decode(container, .modeHint, empty.modeHint)
        switchHint = Self.decode(container, .switchHint, empty.switchHint)
        prediction = Self.decode(container, .prediction, empty.prediction)
        predictionSource = Self.decode(container, .predictionSource, empty.predictionSource)
        predictionLoading = Self.decode(container, .predictionLoading, empty.predictionLoading)
        cloudStart = Self.decode(container, .cloudStart, empty.cloudStart)
        cloudFocused = Self.decode(container, .cloudFocused, empty.cloudFocused)

        let selectKeys = Self.decode(container, .selectKeys, "")
        let labelCount = selectKeys.isEmpty && !prediction ? 10 : selectKeys.unicodeScalars.count
        for index in candidatePanel.candidates.indices where candidatePanel.candidates[index].index >= labelCount {
            candidatePanel.candidates[index].label = ""
        }
    }

    init(
        preedit: String,
        commitPreview: String,
        cursor: Int,
        selStart: Int,
        selEnd: Int,
        committed: String,
        asciiMode: Bool,
        englishMode: Bool,
        chordComposer: Bool,
        schemaId: String = "",
        accepted: Bool,
        candidatePanel: KeyTaoPanelModel,
        modeHint: KeyTaoModeHintModel
    ) {
        self.preedit = preedit
        self.commitPreview = commitPreview
        self.cursor = cursor
        self.selStart = selStart
        self.selEnd = selEnd
        self.committed = committed
        self.asciiMode = asciiMode
        self.englishMode = englishMode
        self.chordComposer = chordComposer
        self.schemaId = schemaId
        self.accepted = accepted
        self.candidatePanel = candidatePanel
        self.modeHint = modeHint
    }

    private static func decode<Value: Decodable>(
        _ container: KeyedDecodingContainer<CodingKeys>,
        _ key: CodingKeys,
        _ fallback: Value
    ) -> Value {
        ((try? container.decodeIfPresent(Value.self, forKey: key)) ?? nil) ?? fallback
    }

    private static let decoder = JSONDecoder()

    /// Decodes a string keytao-core-ffi handed over and frees it.
    static func consuming(_ json: UnsafeMutablePointer<CChar>?) -> KeyTaoImeState? {
        guard let json else { return nil }
        defer { keytao_free_string(json) }
        let length = strlen(json)
        let data = Data(bytesNoCopy: json, count: length, deallocator: .none)
        do {
            return try Self.decoder.decode(KeyTaoImeState.self, from: data)
        } catch {
            NSLog("KeyTao: failed to decode IME state JSON: %@", "\(error)")
            return nil
        }
    }
}

extension String {
    /// Converts a Unicode scalar offset from `ImeState` into the UTF-16 offset
    /// IMKit counts `NSRange` in, matching `keytao_core::utf16_offset_from_chars`
    /// without crossing FFI on the key path.
    func keytaoUtf16Offset(fromCharacterOffset offset: Int) -> Int {
        guard offset > 0, !isEmpty else { return 0 }
        var remaining = offset
        var units = 0
        for scalar in unicodeScalars {
            units += scalar.utf16.count
            remaining -= 1
            if remaining == 0 { break }
        }
        return Swift.min(units, utf16.count)
    }
}
