import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

enum KeyTaoPendingWordAction {
    enum Result { case staged, occupied, tooLarge }

    static func stage(_ data: Data, in directory: URL) throws -> Result {
        // The app atomically claims this marker and accepts at most 4096 bytes.
        guard data.count <= 4096 else { return .tooLarge }
        let marker = directory.appendingPathComponent(".keytao-pending-action.json")
        let staging = directory.appendingPathComponent(".keytao-staging-\(UUID().uuidString)")
        try data.write(to: staging, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: staging) }
        do {
            // Publish a complete file only if the previous request has been claimed.
            try FileManager.default.linkItem(at: staging, to: marker)
            return .staged
        } catch let error as CocoaError where error.code == .fileWriteFileExists {
            return .occupied
        }
    }
}

struct KeyTaoMemoryReclamationPolicy {
    var hiddenSince: TimeInterval?
    var memoryWarningPending = false

    func releaseReason(now: TimeInterval, composing: Bool, busy: Bool) -> String? {
        guard !composing, !busy else { return nil }
        if memoryWarningPending { return "memory_warning" }
        if let hiddenSince, now - hiddenSince > 60 { return "hidden_timeout" }
        return nil
    }

    mutating func didRelease() {
        hiddenSince = nil
        memoryWarningPending = false
    }
}

public enum KeyTaoShiftState {
    case off
    case once
    case locked
}

public struct KeyTaoKeyboardLayer: Equatable {
    public var id: String

    public init(_ id: String) {
        self.id = id
    }

    public static let letters = KeyTaoKeyboardLayer("letters")
    public static let numbers = KeyTaoKeyboardLayer("numbers")
    public static let symbols = KeyTaoKeyboardLayer("symbols")

    var isEmoji: Bool { id.hasPrefix("symbols_emoji_") }
    var isSymbol: Bool { id == "symbols" || id.hasPrefix("symbols_") }
    var isInputPage: Bool { self == .numbers || isSymbol }
}

enum KeyTaoFunctionPanelMode: Equatable {
    case rime
    case clipboard
    case settings
    case phrases
}

enum KeyTaoNavigationPanel: Equatable {
    case candidates
    case function(KeyTaoFunctionPanelMode)
}

enum KeyTaoNavigationAction {
    case layer(KeyTaoKeyboardLayer)
    case back
    case panel(KeyTaoNavigationPanel?)
    case reset(KeyTaoKeyboardLayer)

    var requiresCompositionCommit: Bool {
        switch self {
        case .layer(let layer): return layer != .letters
        case .panel(.function(.clipboard)), .panel(.function(.phrases)): return true
        default: return false
        }
    }
}

struct KeyTaoKeyboardNavigation: Equatable {
    private(set) var layer = KeyTaoKeyboardLayer.letters
    private(set) var returnLayer = KeyTaoKeyboardLayer.letters
    private(set) var panel: KeyTaoNavigationPanel?
    private(set) var lastSymbolCategory = KeyTaoKeyboardLayer.symbols
    private(set) var lastEmojiCategory = KeyTaoKeyboardLayer("symbols_emoji_face")
    var shift = KeyTaoShiftState.off

    static func redirectLegacyRecentEmoji(_ layer: KeyTaoKeyboardLayer) -> KeyTaoKeyboardLayer {
        layer.id == "symbols_emoji_recent" ? KeyTaoKeyboardLayer("symbols_emoji_face") : layer
    }

    mutating func setSymbolLanguage(english: Bool, hasEnglishSymbols: Bool) {
        let englishSymbols = KeyTaoKeyboardLayer("symbols_en")
        let target = english && hasEnglishSymbols ? englishSymbols : .symbols
        if lastSymbolCategory == .symbols || lastSymbolCategory == englishSymbols {
            lastSymbolCategory = target
        }
        if layer == .symbols || layer == englishSymbols { layer = target }
        if returnLayer == .symbols || returnLayer == englishSymbols { returnLayer = target }
    }

    func resolve(_ value: String?) -> KeyTaoKeyboardLayer {
        switch value {
        case "back": return layer == .numbers ? .letters : returnLayer
        case "symbols:last": return lastSymbolCategory
        case "emoji:last": return Self.redirectLegacyRecentEmoji(lastEmojiCategory)
        default: return Self.redirectLegacyRecentEmoji(KeyTaoKeyboardLayer(value ?? "letters"))
        }
    }

    mutating func navigate(to action: KeyTaoNavigationAction) {
        switch action {
        case .panel(let next):
            panel = next
            return
        case .reset(let forcedLayer):
            layer = Self.redirectLegacyRecentEmoji(forcedLayer)
            returnLayer = .letters
            panel = nil
            shift = .off
            return
        case .back:
            if panel != nil {
                panel = nil
                return
            }
            layer = resolve("back")
            returnLayer = .letters
        case .layer(let rawNext):
            let next = Self.redirectLegacyRecentEmoji(rawNext)
            if next == .letters {
                returnLayer = .letters
            } else if next != layer, !(layer.isInputPage && next.isInputPage) {
                returnLayer = layer
            }
            layer = next
        }
        panel = nil
        if shift == .once { shift = .off }
        if layer.isEmoji {
            lastEmojiCategory = layer
        } else if layer.isSymbol {
            lastSymbolCategory = layer
        }
    }

    func shouldReturnAfterDirectCommit(symbolAutoReturn: Bool) -> Bool {
        symbolAutoReturn && layer.isSymbol && !layer.isEmoji && panel == nil
    }
}

func keyTaoToolbarActionOrder(_ configuredOrder: [String], available: [String], clipboardHistoryEnabled: Bool) -> [String] {
    (configuredOrder + available).reduce(into: []) { result, id in
        if available.contains(id), clipboardHistoryEnabled || id != "clipboard", !result.contains(id) {
            result.append(id)
        }
    }
}

struct KeyTaoClipboardRecord: Codable, Equatable {
    let key: String
    var text: String? = nil
    var mime: String? = nil
    var name: String? = nil
    var size: Int = 0
    var width: Int = 0
    var height: Int = 0
    var timestamp: TimeInterval
    var pinned: Bool = false
}

struct KeyTaoClipboardAccessPolicy {
    var historyEnabled: Bool
    var hideSensitive: Bool
    var isSensitive: Bool

    var canShowHistory: Bool { !hideSensitive || !isSensitive }
    var canRecord: Bool { historyEnabled && canShowHistory }

    func canSuggest(enabled: Bool) -> Bool { enabled && canRecord }
}

struct KeyTaoClipboardHistory {
    static let maxTextBytes = 64 * 1024
    static let maxHistoryBytes = 1024 * 1024
    private static let maxMediaCount = 8
    private(set) var records: [KeyTaoClipboardRecord]
    private(set) var limit: Int

    init(records: [KeyTaoClipboardRecord] = [], limit: Int = 50) {
        self.records = records
        self.limit = max(10, min(200, limit))
        normalize()
    }

    init(data: Data, limit: Int = 50) throws {
        self.init(records: try Self.decodeRecords(data), limit: limit)
    }

    init(contentsOf file: URL, limit: Int = 50) throws {
        self.init(records: try Self.readRecords(contentsOf: file), limit: limit)
    }

    static func readRecords(contentsOf file: URL) throws -> [KeyTaoClipboardRecord] {
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard let size, size <= Self.maxHistoryBytes else { return [] }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        return try decodeRecords(handle.read(upToCount: Self.maxHistoryBytes + 1) ?? Data())
    }

    private static func decodeRecords(_ data: Data) throws -> [KeyTaoClipboardRecord] {
        guard data.count <= Self.maxHistoryBytes else { return [] }
        return try JSONDecoder().decode([KeyTaoClipboardRecord].self, from: data)
    }

    func encoded() throws -> Data {
        try JSONEncoder().encode(records)
    }

    @discardableResult
    mutating func setLimit(_ limit: Int?) -> Bool {
        let newLimit = max(10, min(200, limit ?? 200))
        guard newLimit != self.limit else { return false }
        let previousRecords = records
        self.limit = newLimit
        normalize()
        return limit != nil && records != previousRecords
    }

    mutating func upsert(_ record: KeyTaoClipboardRecord) {
        guard (record.text?.utf8.count ?? 0) <= Self.maxTextBytes else { return }
        var next = record
        if let existing = records.first(where: { $0.key == record.key }) {
            next.pinned = existing.pinned
        }
        records.removeAll { $0.key == record.key }
        records.append(next)
        normalize()
    }

    mutating func togglePin(_ key: String) {
        guard let index = records.firstIndex(where: { $0.key == key }) else { return }
        records[index].pinned.toggle()
        normalize()
    }

    mutating func remove(_ key: String) {
        records.removeAll { $0.key == key }
    }

    mutating func clearUnpinned() {
        records.removeAll { !$0.pinned }
    }

    private mutating func normalize() {
        records.sort {
            if $0.pinned != $1.pinned { return $0.pinned }
            if $0.timestamp != $1.timestamp { return $0.timestamp > $1.timestamp }
            return $0.key < $1.key
        }
        var keys = Set<String>()
        var unpinnedCount = 0
        var mediaCount = 0
        var remainingBytes = Self.maxHistoryBytes - 2
        let encoder = JSONEncoder()
        records = records.filter {
            guard ($0.text?.utf8.count ?? 0) <= Self.maxTextBytes,
                  keys.insert($0.key).inserted else { return false }
            if !$0.pinned, unpinnedCount >= limit { return false }
            if !$0.pinned, $0.mime != nil, mediaCount >= Self.maxMediaCount { return false }
            // Include JSON escaping, the text key, metadata and array separators.
            guard let data = try? encoder.encode($0), data.count + 1 <= remainingBytes else { return false }
            remainingBytes -= data.count + 1
            if !$0.pinned { unpinnedCount += 1 }
            if $0.mime != nil { mediaCount += 1 }
            return true
        }
    }
}

struct KeyTaoCharacterSearchEntry: Equatable {
    let text: String
    let keywords: [String]
}

/// Unified search index shared by both emoji and symbols (Contract E).
struct KeyTaoCharacterSearchIndex {
    static let defaultLimit = 40

    private struct IndexedEntry {
        let text: String
        let firstKeyword: String?
        let words: [String]
        let order: Int
    }

    private let entries: [IndexedEntry]
    private let firstKeywordByText: [String: String]

    init(entries: [KeyTaoCharacterSearchEntry]) {
        var seen = Set<String>()
        var built: [IndexedEntry] = []
        var firstByText: [String: String] = [:]
        for raw in entries {
            let text = raw.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, seen.insert(text).inserted else { continue }
            let cleanedKeywords = raw.keywords
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let first = cleanedKeywords.first
            if let first { firstByText[text] = first }
            var wordSet = Set<String>()
            var words: [String] = []
            for word in [text] + cleanedKeywords {
                let lowered = word.lowercased()
                if wordSet.insert(lowered).inserted {
                    words.append(lowered)
                }
            }
            built.append(IndexedEntry(text: text, firstKeyword: first, words: words, order: built.count))
        }
        self.entries = built
        self.firstKeywordByText = firstByText
    }

    init(keywords: [String: [String]], orderedKeys: [String]? = nil) {
        let keys = orderedKeys ?? keywords.keys.sorted()
        var entries: [KeyTaoCharacterSearchEntry] = []
        var seen = Set<String>()
        for key in keys where seen.insert(key).inserted {
            entries.append(KeyTaoCharacterSearchEntry(text: key, keywords: keywords[key] ?? []))
        }
        for key in keywords.keys.sorted() where seen.insert(key).inserted {
            entries.append(KeyTaoCharacterSearchEntry(text: key, keywords: keywords[key] ?? []))
        }
        self.init(entries: entries)
    }

    func firstKeyword(for text: String) -> String? {
        firstKeywordByText[text]
    }

    func search(query: String, recents: [String] = [], limit: Int = defaultLimit) -> [String] {
        guard limit > 0 else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var recentRanks: [String: Int] = [:]
        var uniqueRecents: [String] = []
        for item in recents where !item.isEmpty && recentRanks[item] == nil {
            recentRanks[item] = uniqueRecents.count
            uniqueRecents.append(item)
        }
        guard !trimmed.isEmpty else {
            return Array(uniqueRecents.prefix(limit))
        }
        let tokens = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else {
            return Array(uniqueRecents.prefix(limit))
        }

        func tokenRank(_ token: String, in words: [String]) -> Int? {
            if words.contains(token) { return 0 }
            if words.contains(where: { $0.hasPrefix(token) }) { return 1 }
            if token.count >= 2, words.contains(where: { $0.contains(token) }) { return 2 }
            return nil
        }

        var matches: [(text: String, rank: Int, recent: Int, order: Int)] = []
        for entry in entries {
            let rank: Int?
            if tokens.count == 1 {
                rank = tokenRank(tokens[0], in: entry.words)
            } else {
                let wholeRank = tokenRank(trimmed, in: entry.words)
                var tokenMax: Int? = 0
                for token in tokens {
                    guard let r = tokenRank(token, in: entry.words) else {
                        tokenMax = nil
                        break
                    }
                    tokenMax = max(tokenMax ?? 0, r)
                }
                switch (wholeRank, tokenMax) {
                case let (w?, t?): rank = min(w, t)
                case let (w?, nil): rank = w
                case let (nil, t?): rank = t
                case (nil, nil): rank = nil
                }
            }
            guard let rank else { continue }
            matches.append((entry.text, rank, recentRanks[entry.text] ?? Int.max, entry.order))
        }
        matches.sort {
            if $0.rank != $1.rank { return $0.rank < $1.rank }
            if $0.recent != $1.recent { return $0.recent < $1.recent }
            return $0.order < $1.order
        }
        return matches.prefix(limit).map(\.text)
    }
}

struct KeyTaoBrowseGridCell: Equatable {
    let index: Int
    let rect: CGRect
    let wide: Bool
}

struct KeyTaoBrowseGridResult: Equatable {
    let recentLabelRect: CGRect?
    let recentCells: [KeyTaoBrowseGridCell]
    let dividerY: CGFloat?
    let mainCells: [KeyTaoBrowseGridCell]
    let contentHeight: CGFloat
}

enum KeyTaoBrowseGridLayout {
    static let cellHeight: CGFloat = 42
    static let recentLabelHeight: CGFloat = 20
    static let dividerMargin: CGFloat = 4
    static let dividerThickness: CGFloat = 1

    static func regularColumns(bodyWidth: CGFloat) -> Int {
        max(8, Int(floor(max(0, bodyWidth) / 56)))
    }

    static func wideColumns(bodyWidth: CGFloat) -> Int {
        max(4, Int(floor(max(0, bodyWidth) / 112)))
    }

    static func isLongEntry(_ text: String) -> Bool {
        text.count > 3
    }

    static func layout(
        bodyWidth: CGFloat,
        recentTexts: [String],
        mainTexts: [String],
        forceWideMain: Bool = false
    ) -> KeyTaoBrowseGridResult {
        guard bodyWidth > 0 else {
            return KeyTaoBrowseGridResult(
                recentLabelRect: nil,
                recentCells: [],
                dividerY: nil,
                mainCells: [],
                contentHeight: 0
            )
        }
        let regCols = regularColumns(bodyWidth: bodyWidth)
        let wCols = wideColumns(bodyWidth: bodyWidth)

        func placeSection(
            _ texts: [String],
            forceWide: Bool,
            maxRows: Int?,
            startY: CGFloat
        ) -> (cells: [KeyTaoBrowseGridCell], endY: CGFloat) {
            var cells: [KeyTaoBrowseGridCell] = []
            var y = startY
            var col = 0
            var rowWide = false
            var rowsUsed = 0
            for (index, raw) in texts.enumerated() {
                let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                let wide = forceWide || isLongEntry(text)
                let cols = wide ? wCols : regCols
                if col > 0 && (rowWide != wide || col >= cols) {
                    y += cellHeight
                    col = 0
                    rowsUsed += 1
                }
                if let maxRows, rowsUsed >= maxRows {
                    break
                }
                if col == 0 {
                    rowWide = wide
                }
                let cellWidth = bodyWidth / CGFloat(cols)
                cells.append(
                    KeyTaoBrowseGridCell(
                        index: index,
                        rect: CGRect(x: CGFloat(col) * cellWidth, y: y, width: cellWidth, height: cellHeight),
                        wide: wide
                    )
                )
                col += 1
                if col >= cols {
                    y += cellHeight
                    col = 0
                    rowsUsed += 1
                }
            }
            if col > 0 {
                y += cellHeight
            }
            return (cells, y)
        }

        let hasRecents = recentTexts.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        var recentLabelRect: CGRect?
        var recentCells: [KeyTaoBrowseGridCell] = []
        var dividerY: CGFloat?
        var mainStartY: CGFloat = 0

        if hasRecents {
            recentLabelRect = CGRect(x: 0, y: 0, width: bodyWidth, height: recentLabelHeight)
            let placedRecents = placeSection(recentTexts, forceWide: false, maxRows: 2, startY: recentLabelHeight)
            recentCells = placedRecents.cells
            if !recentCells.isEmpty {
                dividerY = placedRecents.endY + dividerMargin
                mainStartY = placedRecents.endY + dividerMargin * 2 + dividerThickness
            } else {
                recentLabelRect = nil
            }
        }

        let placedMain = placeSection(mainTexts, forceWide: forceWideMain, maxRows: nil, startY: mainStartY)
        return KeyTaoBrowseGridResult(
            recentLabelRect: recentLabelRect,
            recentCells: recentCells,
            dividerY: dividerY,
            mainCells: placedMain.cells,
            contentHeight: max(mainStartY, placedMain.endY)
        )
    }
}

enum KeyTaoBrowseFooterSlotKind: Equatable {
    case abc
    case numbers
    case segmentEmoji
    case segmentSymbol
    case space
    case backspace
    case enter
}

struct KeyTaoBrowseFooterSlot: Equatable {
    let kind: KeyTaoBrowseFooterSlotKind
    let rect: CGRect
}

struct KeyTaoBrowseFooterResult: Equatable {
    let segmentTrackRect: CGRect?
    let slots: [KeyTaoBrowseFooterSlot]
}

enum KeyTaoBrowseFooterLayout {
    static let defaultHeight: CGFloat = 44
    static let minimumHeight: CGFloat = 36
    static let segmentTrackInset: CGFloat = 3
    static let segmentGap: CGFloat = 2
    static let totalWeight: CGFloat = 10.2

    static func footerHeight(
        totalHeight: CGFloat,
        headerBottom: CGFloat,
        verticalGap: CGFloat
    ) -> CGFloat {
        let available = totalHeight - headerBottom - 2 * verticalGap
        let bodyWithDefault = available - defaultHeight - verticalGap
        if bodyWithDefault >= 60 { return defaultHeight }
        return max(minimumHeight, min(defaultHeight, available - 60 - verticalGap))
    }

    static func layout(
        width: CGFloat,
        outerInset: CGFloat,
        horizontalGap: CGFloat,
        top: CGFloat,
        height: CGFloat,
        hasBothPages: Bool
    ) -> KeyTaoBrowseFooterResult {
        let innerWidth = max(0, width - 2 * outerInset)
        let items: [(KeyTaoBrowseFooterSlotKind?, CGFloat)] = hasBothPages
            ? [(.abc, 1.15), (.numbers, 1.15), (nil, 2.3), (.space, 3.2), (.backspace, 1.15), (.enter, 1.25)]
            : [(.abc, 1.15), (.numbers, 1.15), (.space, 5.5), (.backspace, 1.15), (.enter, 1.25)]
        let totalGap = horizontalGap * CGFloat(max(0, items.count - 1))
        let unit = max(0, innerWidth - totalGap) / totalWeight
        var x = outerInset
        var slots: [KeyTaoBrowseFooterSlot] = []
        var segmentTrackRect: CGRect?
        for (kind, weight) in items {
            let w = unit * weight
            let rect = CGRect(x: x, y: top, width: w, height: height)
            if let kind {
                slots.append(KeyTaoBrowseFooterSlot(kind: kind, rect: rect))
            } else {
                segmentTrackRect = rect
                let innerSegW = max(0, (w - 2 * segmentTrackInset - segmentGap) / 2)
                let segH = max(0, height - 2 * segmentTrackInset)
                let leftRect = CGRect(
                    x: x + segmentTrackInset,
                    y: top + segmentTrackInset,
                    width: innerSegW,
                    height: segH
                )
                let rightRect = CGRect(
                    x: leftRect.maxX + segmentGap,
                    y: top + segmentTrackInset,
                    width: innerSegW,
                    height: segH
                )
                slots.append(KeyTaoBrowseFooterSlot(kind: .segmentEmoji, rect: leftRect))
                slots.append(KeyTaoBrowseFooterSlot(kind: .segmentSymbol, rect: rightRect))
            }
            x += w + horizontalGap
        }
        return KeyTaoBrowseFooterResult(segmentTrackRect: segmentTrackRect, slots: slots)
    }
}

enum KeyTaoRecentCharactersPolicy {
    static let maxCount = 32

    static func canStore(isSensitive: Bool, learningEnabled: Bool) -> Bool {
        !isSensitive && learningEnabled
    }

    static func visible(_ stored: [String], isSensitive: Bool, learningEnabled: Bool) -> [String] {
        canStore(isSensitive: isSensitive, learningEnabled: learningEnabled) ? stored : []
    }

    static func record(
        _ item: String,
        into current: [String],
        isSensitive: Bool,
        learningEnabled: Bool
    ) -> [String] {
        let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canStore(isSensitive: isSensitive, learningEnabled: learningEnabled), !trimmed.isEmpty else {
            return current
        }
        return Array(([trimmed] + current.filter { $0 != trimmed }).prefix(maxCount))
    }
}

struct KeyTaoSearchSession: Equatable {
    var originNavigation: KeyTaoKeyboardNavigation
    var originScrollY: CGFloat
    var originTabScrollX: CGFloat
    var savedKeyboardEnglish: Bool
    var searchEnglish: Bool
    var query: String = ""

    init(
        originNavigation: KeyTaoKeyboardNavigation,
        originScrollY: CGFloat = 0,
        originTabScrollX: CGFloat = 0,
        keyboardEnglish: Bool
    ) {
        self.originNavigation = originNavigation
        self.originScrollY = originScrollY
        self.originTabScrollX = originTabScrollX
        self.savedKeyboardEnglish = keyboardEnglish
        self.searchEnglish = keyboardEnglish
    }

    @discardableResult
    mutating func toggleLanguage() -> Bool {
        searchEnglish.toggle()
        return searchEnglish
    }
}

/// Global unified non-linear motion curve and timing constants matching Android `KeytaoMotion`.
/// Uses emphasized ease-out cubic-bezier(0.22, 1.0, 0.36, 1.0).
enum KeyTaoMotion {
    static let panelTransitionDuration: TimeInterval = 0.22
    static let tabSwitchDuration: TimeInterval = 0.18
    static let popupEnterDuration: TimeInterval = 0.14
    static let keyPressDuration: TimeInterval = 0.095

    private static let x1: Double = 0.22
    private static let y1: Double = 1.0
    private static let x2: Double = 0.36
    private static let y2: Double = 1.0

    static func easeOut(_ progress: CGFloat) -> CGFloat {
        if progress <= 0 { return 0 }
        if progress >= 1 { return 1 }
        let x = Double(progress)
        var u = x
        for _ in 0..<6 {
            let inv = 1.0 - u
            let bx = 3.0 * inv * inv * u * x1 + 3.0 * inv * u * u * x2 + u * u * u
            let dx = 3.0 * inv * inv * x1 + 6.0 * inv * u * (x2 - x1) + 3.0 * u * u * (1.0 - x2)
            if abs(dx) < 1e-6 { break }
            u = max(0.0, min(1.0, u - (bx - x) / dx))
        }
        let inv = 1.0 - u
        let by = 3.0 * inv * inv * u * y1 + 3.0 * inv * u * u * y2 + u * u * u
        return CGFloat(max(0.0, min(1.0, by)))
    }
}

public enum KeyTaoDeleteSpeed: String, Codable {
    case slow
    case standard
    case fast

    public init(setting: String?) {
        self = KeyTaoDeleteSpeed(rawValue: setting?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "") ?? .standard
    }
}

struct KeyTaoBackspaceRepeatProfile: Equatable {
    let initialDelayMs: Int
    let intervalMs: Int
    let segmentThresholdMs: Int
}

enum KeyTaoBackspaceDeletionGranularity: Equatable {
    case character
    case segment
}

enum KeyTaoBackspaceGestureMode: String {
    case immediate
    case selectThenDelete

    init(setting: String?) {
        self = KeyTaoBackspaceGestureMode(rawValue: setting ?? "") ?? .immediate
    }
}

struct KeyTaoBackspaceGestureCommand: Equatable {
    let action: String
    let count: Int
}

enum KeyTaoBackspaceGesturePolicy {
    static func dragCommand(
        mode: KeyTaoBackspaceGestureMode,
        currentUnits: Int,
        requestedUnits: Int,
        maximumUnits: Int
    ) -> KeyTaoBackspaceGestureCommand? {
        switch mode {
        case .immediate:
            let target = max(-maximumUnits, min(maximumUnits, requestedUnits))
            let delta = target - currentUnits
            guard delta != 0 else { return nil }
            return KeyTaoBackspaceGestureCommand(
                action: delta > 0 ? "delete" : "restore",
                count: abs(delta)
            )
        case .selectThenDelete:
            let target = max(0, min(maximumUnits, requestedUnits))
            guard target != currentUnits else { return nil }
            return KeyTaoBackspaceGestureCommand(
                action: target == 0 ? "cancelSelection" : "select",
                count: target
            )
        }
    }

    static func releaseCommand(
        mode: KeyTaoBackspaceGestureMode,
        selectedUnits: Int
    ) -> KeyTaoBackspaceGestureCommand? {
        guard mode == .selectThenDelete else { return nil }
        return KeyTaoBackspaceGestureCommand(
            action: selectedUnits > 0 ? "commitSelection" : "cancelSelection",
            count: max(0, selectedUnits)
        )
    }
}

struct KeyTaoSymbolStackLayout {
    let itemHeight: CGFloat
    let gap: CGFloat
    let maxOffset: CGFloat

    init(height: CGFloat, count: Int, requested: CGFloat?, gap: CGFloat) {
        let slots = CGFloat(max(1, min(count, 4)))
        self.gap = gap
        let automatic = (height - (slots - 1) * gap) / slots
        itemHeight = requested.map { min(96, max(24, $0)) } ?? max(24, automatic)
        maxOffset = max(0, CGFloat(count) * (itemHeight + gap) - gap - height)
    }

    func offset(_ value: CGFloat) -> CGFloat { min(max(0, value), maxOffset) }

    func rect(for index: Int, viewport: CGRect, offset value: CGFloat) -> CGRect {
        CGRect(x: viewport.minX, y: viewport.minY + CGFloat(index) * (itemHeight + gap) - offset(value),
               width: viewport.width, height: itemHeight)
    }

    func index(at point: CGPoint, viewport: CGRect, offset value: CGFloat, count: Int) -> Int? {
        guard viewport.contains(point) else { return nil }
        let index = Int((point.y - viewport.minY + offset(value)) / (itemHeight + gap))
        guard index < count, rect(for: index, viewport: viewport, offset: value).contains(point) else { return nil }
        return index
    }
}

struct KeyTaoSymbolStackDrag {
    let start: CGPoint
    let initialOffset: CGFloat
    private(set) var moved = false

    mutating func update(at point: CGPoint) -> CGFloat? {
        let distance = CGPoint(x: point.x - start.x, y: point.y - start.y)
        moved = moved || hypot(distance.x, distance.y) >= KeyTaoIMEInteractionTuning.candidateDragSlop
        return moved ? initialOffset - distance.y : nil
    }
}

struct KeyTaoInlineCandidateBarLayout {
    let previous: CGRect?
    private let nextFrame: CGRect?
    let trailingSpace: CGFloat
    let viewport: CGRect

    init(bounds: CGRect, expand: CGRect, gap: CGFloat, previousAvailable: Bool, nextAvailable: Bool) {
        let inset = gap * 1.5
        let width = min(expand.width, max(0, (bounds.width - expand.width - 2 * inset - 2 * gap) / 3))
        previous = previousAvailable
            ? CGRect(x: bounds.minX + inset, y: expand.minY, width: width, height: expand.height) : nil
        nextFrame = nextAvailable ? CGRect(x: 0, y: expand.minY, width: width, height: expand.height) : nil
        trailingSpace = nextAvailable ? width + gap : 0
        let left = previous.map { $0.maxX + gap } ?? bounds.minX + inset
        let right = expand.minX - gap
        viewport = CGRect(x: left, y: bounds.minY, width: max(0, right - left), height: bounds.height)
    }

    func next(contentWidth: CGFloat, offset: CGFloat) -> CGRect? {
        guard let nextFrame else { return nil }
        let rect = nextFrame.offsetBy(dx: viewport.minX + contentWidth - nextFrame.width - offset, dy: 0)
        return rect.intersection(viewport).width > 0 ? rect : nil
    }

    static func offset(_ requested: CGFloat, contentWidth: CGFloat, viewportWidth: CGFloat) -> CGFloat {
        max(0, min(max(0, contentWidth - viewportWidth), requested))
    }

    static func isTap(from start: CGPoint, to point: CGPoint) -> Bool {
        let slop = KeyTaoIMEInteractionTuning.candidateDragSlop
        return abs(point.x - start.x) <= slop && abs(point.y - start.y) <= slop
    }
}

func keyTaoCandidateWordActions(hasTarget: Bool, hasPackage: Bool, canDelete: Bool) -> [String] {
    let canManageStock = hasTarget && hasPackage
    var actions: [String] = []
    if canManageStock { actions.append("pin_candidate") }
    if canDelete {
        actions.append("delete")
    } else if canManageStock {
        actions.append("hide_candidate")
    }
    if hasTarget { actions += ["edit_code_order", "insert_code_word"] }
    return actions
}

enum KeyTaoSwipeDirection: Equatable {
    case tap, up, down, left, right
}

/// Same rule as Android's swipeDirection: left/right only count on keys that set one;
/// otherwise dy alone decides, as before.
func keyTaoSwipeDirection(dx: CGFloat, dy: CGFloat, threshold: CGFloat, horizontalEnabled: Bool) -> KeyTaoSwipeDirection {
    if horizontalEnabled, abs(dx) >= threshold, abs(dx) > abs(dy) {
        return dx < 0 ? .left : .right
    }
    if abs(dy) >= threshold {
        return dy < 0 ? .up : .down
    }
    return .tap
}

/// Allow natural diagonal up/down flicks within a 45-degree vertical cone (|dx| <= |dy|)
/// as well as at least one full key width for short flicks, while still rejecting wide
/// horizontal slide-offs meant to cancel or retarget.
func keyTaoVerticalSwipeHorizontalLimit(
    keyWidth: CGFloat,
    absDy: CGFloat,
    minHorizontalLimit: CGFloat = 16
) -> CGFloat {
    max(minHorizontalLimit, max(keyWidth, absDy))
}

func keyTaoAcceptsVerticalSwipeRelease(
    dx: CGFloat,
    dy: CGFloat,
    keyWidth: CGFloat,
    minHorizontalLimit: CGFloat = 16
) -> Bool {
    abs(dx) <= keyTaoVerticalSwipeHorizontalLimit(
        keyWidth: keyWidth,
        absDy: abs(dy),
        minHorizontalLimit: minHorizontalLimit
    )
}

/// The fields of one key that a swipe can resolve to.
struct KeyTaoSwipeKey<Command> {
    var swipeUp: Command?
    var swipeDown: Command?
    var swipeLeft: Command?
    var swipeRight: Command?
    var asciiLongPress: Command?
    var longPress: Command?
    var hint: String?
}

/// Up: swipeUp → [en]asciiLongPress → longPress → 1-char hint → tap.
/// Down: swipeDown → tap when flick keys are off → the same fallback as up.
/// Left/right: their own command only; nil means the swipe does nothing.
func keyTaoSwipeCommand<Command>(
    _ direction: KeyTaoSwipeDirection,
    key: KeyTaoSwipeKey<Command>,
    english: Bool,
    flickKeysEnabled: Bool,
    tap: Command,
    input: (String) -> Command
) -> Command? {
    switch direction {
    case .tap:
        return tap
    case .left:
        return key.swipeLeft
    case .right:
        return key.swipeRight
    case .up:
        if let command = key.swipeUp { return command }
    case .down:
        if let command = key.swipeDown { return command }
        if !flickKeysEnabled { return tap }
    }
    if english, let command = key.asciiLongPress { return command }
    if let command = key.longPress { return command }
    if let hint = key.hint, hint.count == 1 { return input(hint) }
    return tap
}

public enum KeyTaoIMEInteractionTuning {
    public static let longPressDelayMinMs = 100
    public static let longPressDelayDefaultMs = 300
    public static let longPressDelayMaxMs = 700
    public static let slideRetargetHysteresis: CGFloat = 8
    public static let bounceIntervalMs = 40
    public static let bounceDistance: CGFloat = 12.6
    public static let backspaceHoldTolerance: CGFloat = 8
    public static let cursorGestureActivation: CGFloat = 12.6
    public static let cursorGestureStep: CGFloat = 10
    public static let candidateDragSlop: CGFloat = 8
    public static let doubleSpacePeriodTimeoutMs = 1_100
    static let repeatableEditIntervalMs = 72
    static let repeatTimerToleranceFraction = 0.2
    static let repeatTimerMaximumToleranceSeconds = 0.01
    static let backspacePreviewMinimumHorizontalInset: CGFloat = 4
    static let backspacePreviewTextHorizontalPadding: CGFloat = 8
    static let backspacePreviewMaxTailGraphemes = 18
    public static let colorPreviewThrottleMs: TimeInterval = 0.05

    private static let slowBackspace = KeyTaoBackspaceRepeatProfile(
        initialDelayMs: 500,
        intervalMs: 70,
        segmentThresholdMs: 1_800
    )
    private static let standardBackspace = KeyTaoBackspaceRepeatProfile(
        initialDelayMs: 400,
        intervalMs: 50,
        segmentThresholdMs: 1_500
    )
    private static let fastBackspace = KeyTaoBackspaceRepeatProfile(
        initialDelayMs: 300,
        intervalMs: 35,
        segmentThresholdMs: 1_200
    )

    static func backspaceProfile(for speed: KeyTaoDeleteSpeed) -> KeyTaoBackspaceRepeatProfile {
        switch speed {
        case .slow:
            return slowBackspace
        case .standard:
            return standardBackspace
        case .fast:
            return fastBackspace
        }
    }

    static func isBounceDown(sinceLastUpMs: Double, distanceFromLastUp: CGFloat) -> Bool {
        sinceLastUpMs >= 0
            && sinceLastUpMs < Double(bounceIntervalMs)
            && distanceFromLastUp < bounceDistance
    }
}

/// Atomically replaces the geometry consumed by touch hit-testing. Layout and
/// state changes publish a complete snapshot before the next touch is handled.
final class KeyTaoImmediateHitLayout<Element> {
    private(set) var items: [Element] = []

    func rebuild(_ next: [Element]) {
        items = next
    }

    func first(where predicate: (Element) -> Bool) -> Element? {
        items.first(where: predicate)
    }

    func firstIndex(where predicate: (Element) -> Bool) -> Int? {
        items.firstIndex(where: predicate)
    }
}

final class KeyTaoPerPointerBounceTracker<PointerID: Hashable> {
    private struct PreviousUp {
        let eventTimeMs: Double
        let x: CGFloat
        let y: CGFloat
    }

    private var previousUps: [PointerID: PreviousUp] = [:]
    private var bouncedPointers: Set<PointerID> = []

    func isBounceDown(
        pointerID: PointerID,
        eventTimeMs: Double,
        x: CGFloat,
        y: CGFloat
    ) -> Bool {
        let isBounce = previousUps[pointerID].map { previousUp in
            KeyTaoIMEInteractionTuning.isBounceDown(
                sinceLastUpMs: eventTimeMs - previousUp.eventTimeMs,
                distanceFromLastUp: hypot(x - previousUp.x, y - previousUp.y)
            )
        } ?? false
        if isBounce {
            bouncedPointers.insert(pointerID)
        } else {
            bouncedPointers.remove(pointerID)
        }
        return isBounce
    }

    @discardableResult
    func recordUp(
        pointerID: PointerID,
        eventTimeMs: Double,
        x: CGFloat,
        y: CGFloat
    ) -> Bool {
        previousUps[pointerID] = PreviousUp(eventTimeMs: eventTimeMs, x: x, y: y)
        return bouncedPointers.remove(pointerID) != nil
    }

    func cancel(pointerID: PointerID) {
        bouncedPointers.remove(pointerID)
    }

    func reset() {
        previousUps.removeAll()
        bouncedPointers.removeAll()
    }
}

final class KeyTaoDoubleSpacePeriodTracker {
    private let timeoutMs: Int
    private var lastEligibleSpaceTimeMs: Int?

    init(timeoutMs: Int = KeyTaoIMEInteractionTuning.doubleSpacePeriodTimeoutMs) {
        self.timeoutMs = timeoutMs
    }

    func shouldReplaceSpace(
        nowMs: Int,
        contextBefore: String,
        enabled: Bool,
        hasComposition: Bool
    ) -> Bool {
        guard enabled, !hasComposition else {
            reset()
            return false
        }
        let canReplace = lastEligibleSpaceTimeMs.map { nowMs - $0 >= 0 && nowMs - $0 <= timeoutMs } == true
            && contextBefore.hasSuffix(" ")
            && keyTaoHasDoubleSpaceEligibleSuffix(String(contextBefore.dropLast()))
        if canReplace {
            reset()
            return true
        }
        lastEligibleSpaceTimeMs = keyTaoHasDoubleSpaceEligibleSuffix(contextBefore) ? nowMs : nil
        return false
    }

    func reset() {
        lastEligibleSpaceTimeMs = nil
    }
}

private func keyTaoHasDoubleSpaceEligibleSuffix(_ text: String) -> Bool {
    guard let last = text.last else {
        return false
    }
    switch keyTaoDeletionSegmentClass(last) {
    case .whitespace, .punctuation:
        return false
    default:
        return true
    }
}

struct KeyTaoCursorGestureUpdate: Equatable {
    let active: Bool
    let stepDelta: Int
}

struct KeyTaoAlternateSelectionTracker {
    private let startX: CGFloat
    private let movementThreshold: CGFloat
    private var hasMoved = false

    init(startX: CGFloat, movementThreshold: CGFloat) {
        self.startX = startX
        self.movementThreshold = movementThreshold
    }

    mutating func selectedIndex(
        x: CGFloat,
        insideSelection: Bool,
        panelLeft: CGFloat,
        itemWidth: CGFloat,
        itemCount: Int
    ) -> Int? {
        guard insideSelection, itemWidth > 0, itemCount > 0 else {
            return nil
        }
        if !hasMoved, abs(x - startX) <= movementThreshold {
            return 0
        }
        hasMoved = true
        return max(0, min(itemCount - 1, Int((x - panelLeft) / itemWidth)))
    }
}

final class KeyTaoCursorGestureTracker {
    private let startX: CGFloat
    private let activationDistance: CGFloat
    private let stepDistance: CGFloat
    private(set) var active = false
    private var dispatchedSteps = 0

    init(
        startX: CGFloat,
        activationDistance: CGFloat = KeyTaoIMEInteractionTuning.cursorGestureActivation,
        stepDistance: CGFloat = KeyTaoIMEInteractionTuning.cursorGestureStep
    ) {
        self.startX = startX
        self.activationDistance = activationDistance
        self.stepDistance = stepDistance
    }

    func update(x: CGFloat) -> KeyTaoCursorGestureUpdate {
        let displacement = x - startX
        if !active, abs(displacement) + Self.floatingPointComparisonEpsilon < activationDistance {
            return KeyTaoCursorGestureUpdate(active: false, stepDelta: 0)
        }
        active = true
        let targetSteps = Int(displacement / stepDistance)
        let delta = targetSteps - dispatchedSteps
        dispatchedSteps = targetSteps
        return KeyTaoCursorGestureUpdate(active: true, stepDelta: delta)
    }


    private static let floatingPointComparisonEpsilon: CGFloat = 0.0001
}

struct KeyTaoBackspaceRepeatPolicy {
    let profile: KeyTaoBackspaceRepeatProfile

    func repeatCount(at holdDurationMs: Int) -> Int {
        guard holdDurationMs >= profile.initialDelayMs else {
            return 0
        }
        return 1 + (holdDurationMs - profile.initialDelayMs) / profile.intervalMs
    }

    func granularity(at holdDurationMs: Int) -> KeyTaoBackspaceDeletionGranularity {
        holdDurationMs >= profile.segmentThresholdMs ? .segment : .character
    }
}

/// Characters removed by one bounded backward-deletion batch, in deletion
/// order. The same batch feeds the undo stack so it never restores text that
/// remained in the document when the operation reached its limit.
func keyTaoBackwardDeletionBatch(_ text: String, remainingLimit: Int) -> [String] {
    guard remainingLimit > 0 else { return [] }
    return text.suffix(remainingLimit).reversed().map(String.init)
}

/// librime's selStart..selEnd is the active segment (the whole raw code), not a caret.
/// UIKit selects whatever range setMarkedText gets, so only ever pass a caret, as macOS and Android do.
func keyTaoMarkedTextSelectedRange(preedit: String, cursor: Int) -> NSRange {
    let caret = String(preedit.unicodeScalars.prefix(max(0, cursor))).utf16.count
    return NSRange(location: caret, length: 0)
}

/// Marked text belongs to one document, even though a keyboard controller and
/// its text proxy can survive a field switch. Release ownership before invoking
/// the host so a synchronous callback cannot clear the same region twice.
struct KeyTaoMarkedTextOwnership {
    private var documentIdentifier: UUID?
    /// The marked string, so a commit can select it before replacing it.
    private(set) var text = ""

    init() {}

    mutating func claim(_ documentIdentifier: UUID?, text: String = "") {
        self.documentIdentifier = documentIdentifier
        self.text = text
    }

    func belongs(to currentDocument: UUID?) -> Bool {
        // Two unknown identifiers must never authorize writes using cached marked text.
        guard let currentDocument else { return false }
        return documentIdentifier == currentDocument
    }

    mutating func release(for currentDocument: UUID?) -> Bool {
        let ownedCurrentDocument = belongs(to: currentDocument)
        documentIdentifier = nil
        text = ""
        return ownedCurrentDocument
    }
}

/// A copied startup queue still belongs to its original input context. Host
/// writes can synchronously move focus or reset the caret between commands.
func keyTaoReplayPendingCommands<Command>(
    _ commands: [Command],
    isCurrent: () -> Bool,
    perform: (Command) -> Void
) {
    for command in commands {
        guard isCurrent() else { return }
        perform(command)
        guard isCurrent() else { return }
    }
}

private enum KeyTaoDeletionSegmentClass {
    case whitespace
    case cjk
    case latin
    case punctuation
    case other
}

func keyTaoTrailingDeletionSegmentLength(_ text: String) -> Int {
    max(1, keyTaoTrailingDeletionSegmentsLength(text, count: 1))
}

func keyTaoTrailingDeletionSegmentsLength(_ text: String, count: Int) -> Int {
    let units = Array(text)
    guard !units.isEmpty else { return 0 }
    let limit = max(1, count)
    var selectedUnits = 0
    var selectedSegments = 0
    var previousClass: KeyTaoDeletionSegmentClass?
    for unit in units.reversed() {
        let currentClass = keyTaoDeletionSegmentClass(unit)
        if currentClass != previousClass {
            guard selectedSegments < limit else { break }
            selectedSegments += 1
            previousClass = currentClass
        }
        selectedUnits += 1
    }
    return selectedUnits
}

struct KeyTaoLanguageModeDecision: Equatable {
    let usesEnglishSchema: Bool
    let targetEnglish: Bool
}

func keyTaoEnglishSchemaID(schemas: [(id: String, name: String)]) -> String? {
    schemas.first(where: { $0.id == "easy_en" })?.id
        ?? schemas.first(where: { $0.id == "english" })?.id
        ?? schemas.first(where: {
            $0.name.caseInsensitiveCompare("Easy English") == .orderedSame
                || $0.name.caseInsensitiveCompare("English") == .orderedSame
        })?.id
}

func keyTaoLanguageModeDecision(
    englishMode: String,
    englishSchemaID: String?,
    value: String?,
    currentSchemaID: String?,
    asciiMode: Bool
) -> KeyTaoLanguageModeDecision {
    let prefersEnglishSchema = englishMode.trimmingCharacters(in: .whitespacesAndNewlines)
        .caseInsensitiveCompare("schema") == .orderedSame && englishSchemaID != nil
    let onEnglishSchema = englishSchemaID != nil && currentSchemaID == englishSchemaID
    let targetEnglish: Bool
    switch value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "ascii", "english", "en":
        targetEnglish = true
    case "chinese", "zh", "cn":
        targetEnglish = false
    default:
        targetEnglish = !onEnglishSchema && !asciiMode
    }
    return KeyTaoLanguageModeDecision(
        usesEnglishSchema: onEnglishSchema || (prefersEnglishSchema && targetEnglish),
        targetEnglish: targetEnglish
    )
}

func keyTaoChineseSwitchSnapshot(
    names: [String],
    optionValue: (String) -> Bool
) -> [String: Bool] {
    var snapshot: [String: Bool] = [:]
    for name in names where name != "ascii_mode" && snapshot[name] == nil {
        snapshot[name] = optionValue(name)
    }
    return snapshot
}

private func keyTaoDeletionSegmentClass(_ character: Character) -> KeyTaoDeletionSegmentClass {
    if character.isWhitespace {
        return .whitespace
    }
    guard let scalar = character.unicodeScalars.first else {
        return .other
    }
    if keyTaoIsCJK(scalar.value) {
        return .cjk
    }
    if character.isNumber || keyTaoIsLatin(scalar.value) {
        return .latin
    }
    switch scalar.properties.generalCategory {
    case .connectorPunctuation,
         .dashPunctuation,
         .openPunctuation,
         .closePunctuation,
         .initialPunctuation,
         .finalPunctuation,
         .otherPunctuation:
        return .punctuation
    default:
        return .other
    }
}

private func keyTaoIsCJK(_ value: UInt32) -> Bool {
    (0x3400...0x4DBF).contains(value) ||
        (0x4E00...0x9FFF).contains(value) ||
        (0xF900...0xFAFF).contains(value) ||
        (0x20000...0x3134F).contains(value)
}

private func keyTaoIsLatin(_ value: UInt32) -> Bool {
    (0x0041...0x005A).contains(value) ||
        (0x0061...0x007A).contains(value) ||
        (0x00C0...0x024F).contains(value)
}

public struct KeyTaoHSV: Equatable {
    public var hue: CGFloat
    public var saturation: CGFloat
    public var value: CGFloat

    public init(hue: CGFloat, saturation: CGFloat, value: CGFloat) {
        self.hue = hue
        self.saturation = saturation
        self.value = value
    }
}

/// The only colour maths the in-keyboard 主题色 picker uses: HSV ⇄ sRGB plus `#RRGGBB` text.
public enum KeyTaoColorMath {
    public static func normalizeHue(_ hue: CGFloat) -> CGFloat {
        guard hue.isFinite else { return 0 }
        let wrapped = hue.truncatingRemainder(dividingBy: 360)
        return wrapped < 0 ? wrapped + 360 : wrapped
    }

    public static func rgb(hue: CGFloat, saturation: CGFloat, value: CGFloat) -> (red: Int, green: Int, blue: Int) {
        let h = normalizeHue(hue)
        let s = min(max(saturation, 0), 1)
        let v = min(max(value, 0), 1)
        let chroma = v * s
        let sector = h / 60
        let x = chroma * (1 - abs(sector.truncatingRemainder(dividingBy: 2) - 1))
        let base: (CGFloat, CGFloat, CGFloat)
        switch Int(sector) {
        case 0: base = (chroma, x, 0)
        case 1: base = (x, chroma, 0)
        case 2: base = (0, chroma, x)
        case 3: base = (0, x, chroma)
        case 4: base = (x, 0, chroma)
        default: base = (chroma, 0, x)
        }
        let m = v - chroma
        return (channel(base.0 + m), channel(base.1 + m), channel(base.2 + m))
    }

    public static func hsv(red: Int, green: Int, blue: Int) -> KeyTaoHSV {
        let r = CGFloat(min(max(red, 0), 255)) / 255
        let g = CGFloat(min(max(green, 0), 255)) / 255
        let b = CGFloat(min(max(blue, 0), 255)) / 255
        let maxChannel = max(r, max(g, b))
        let minChannel = min(r, min(g, b))
        let delta = maxChannel - minChannel
        let hue: CGFloat
        if delta == 0 {
            hue = 0
        } else if maxChannel == r {
            hue = 60 * (((g - b) / delta).truncatingRemainder(dividingBy: 6))
        } else if maxChannel == g {
            hue = 60 * ((b - r) / delta + 2)
        } else {
            hue = 60 * ((r - g) / delta + 4)
        }
        return KeyTaoHSV(
            hue: normalizeHue(hue),
            saturation: maxChannel == 0 ? 0 : delta / maxChannel,
            value: maxChannel
        )
    }

    public static func hex(hue: CGFloat, saturation: CGFloat, value: CGFloat) -> String {
        let color = rgb(hue: hue, saturation: saturation, value: value)
        return String(format: "#%02X%02X%02X", color.red, color.green, color.blue)
    }

    public static func hsv(fromHex value: String) -> KeyTaoHSV? {
        var hex = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if hex.hasPrefix("#") { hex.removeFirst() }
        guard hex.count == 6, hex.allSatisfy(\.isHexDigit), let packed = UInt32(hex, radix: 16) else { return nil }
        return hsv(
            red: Int((packed >> 16) & 0xFF),
            green: Int((packed >> 8) & 0xFF),
            blue: Int(packed & 0xFF)
        )
    }

    private static func channel(_ value: CGFloat) -> Int {
        min(max(Int((value * 255).rounded()), 0), 255)
    }

    public static func compositeOver(_ fg: KeyTaoRgba, background bg: KeyTaoRgba) -> KeyTaoRgba {
        let alpha = Double(min(max(fg.alpha, 0), 255)) / 255.0
        let inv = 1.0 - alpha
        return KeyTaoRgba(
            red: Int((Double(fg.red) * alpha + Double(bg.red) * inv).rounded()),
            green: Int((Double(fg.green) * alpha + Double(bg.green) * inv).rounded()),
            blue: Int((Double(fg.blue) * alpha + Double(bg.blue) * inv).rounded()),
            alpha: 255
        )
    }

    public static func relativeLuminance(_ color: KeyTaoRgba) -> Double {
        func linearize(_ c: Int) -> Double {
            let s = Double(min(max(c, 0), 255)) / 255.0
            return s <= 0.03928 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(color.red)
            + 0.7152 * linearize(color.green)
            + 0.0722 * linearize(color.blue)
    }

    public static func contrastRatio(_ a: KeyTaoRgba, _ b: KeyTaoRgba) -> Double {
        let l1 = relativeLuminance(a)
        let l2 = relativeLuminance(b)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    public static func readableForeground(
        preferred: KeyTaoRgba,
        over background: KeyTaoRgba,
        fallbacks: [KeyTaoRgba] = [],
        minRatio: Double = 4.5
    ) -> KeyTaoRgba {
        let opaqueBg = background.withAlpha(255)
        let preferredEff = compositeOver(preferred, background: opaqueBg)
        if contrastRatio(preferredEff, opaqueBg) >= minRatio {
            return preferred
        }
        for candidate in fallbacks {
            let eff = compositeOver(candidate, background: opaqueBg)
            if contrastRatio(eff, opaqueBg) >= minRatio {
                return candidate
            }
        }
        let light = KeyTaoRgba(red: 255, green: 255, blue: 255, alpha: 255)
        let dark = KeyTaoRgba(red: 17, green: 24, blue: 39, alpha: 255)
        return contrastRatio(light, opaqueBg) >= contrastRatio(dark, opaqueBg) ? light : dark
    }

    public static func readableAccent(
        candidates: [KeyTaoRgba],
        over background: KeyTaoRgba,
        fallbackForeground: KeyTaoRgba,
        minRatio: Double = 3.0
    ) -> KeyTaoRgba {
        let opaqueBg = background.withAlpha(255)
        for candidate in candidates {
            let opaque = candidate.withAlpha(255)
            if contrastRatio(opaque, opaqueBg) >= minRatio {
                return opaque
            }
        }
        return readableForeground(preferred: fallbackForeground, over: opaqueBg, minRatio: 4.5)
    }
}

public struct KeyTaoRgba: Equatable {
    public let red: Int
    public let green: Int
    public let blue: Int
    public let alpha: Int

    public init(red: Int, green: Int, blue: Int, alpha: Int = 255) {
        self.red = min(max(red, 0), 255)
        self.green = min(max(green, 0), 255)
        self.blue = min(max(blue, 0), 255)
        self.alpha = min(max(alpha, 0), 255)
    }

    public func withAlpha(_ alpha: Int) -> KeyTaoRgba {
        KeyTaoRgba(red: red, green: green, blue: blue, alpha: alpha)
    }
}

/// Unified, bounded typography hierarchy shared by Clipboard, Rime Options, Phrases, and Settings panels.
public enum KeyTaoPanelTypography {
    public static func scale(candidateFontScale: CGFloat, themeFontScale: CGFloat) -> CGFloat {
        let product = candidateFontScale * themeFontScale
        let raw = product.isFinite ? min(max(product, 0.75), 1.5) : 1.0
        return min(max(1.0 + (raw - 1.0) * 0.45, 0.90), 1.15)
    }

    public static func primarySize(candidateFontScale: CGFloat, themeFontScale: CGFloat) -> CGFloat {
        min(max(14.0 * scale(candidateFontScale: candidateFontScale, themeFontScale: themeFontScale), 12.5), 16.0)
    }

    public static func secondarySize(candidateFontScale: CGFloat, themeFontScale: CGFloat) -> CGFloat {
        min(max(12.0 * scale(candidateFontScale: candidateFontScale, themeFontScale: themeFontScale), 11.0), 13.5)
    }

    public static func sectionSize(candidateFontScale: CGFloat, themeFontScale: CGFloat) -> CGFloat {
        secondarySize(candidateFontScale: candidateFontScale, themeFontScale: themeFontScale)
    }

    public static func footerSize(candidateFontScale: CGFloat, themeFontScale: CGFloat) -> CGFloat {
        min(max(13.0 * scale(candidateFontScale: candidateFontScale, themeFontScale: themeFontScale), 11.5), 14.5)
    }

    public static func badgeSize(candidateFontScale: CGFloat, themeFontScale: CGFloat) -> CGFloat {
        min(max(10.5 * scale(candidateFontScale: candidateFontScale, themeFontScale: themeFontScale), 9.5), 12.0)
    }
}

/// Tracks clipboard suggestion observation and single-offer/dismissal state so
/// iOS keyboard reloads never resurrect expired or dismissed paste prompts.
struct KeyTaoClipboardSuggestionTracker: Equatable {
    struct Stamp: Equatable {
        let changeCount: Int
        let fingerprint: String
    }

    private(set) var observed: Stamp?
    private(set) var observedAt: TimeInterval = 0
    private(set) var offered: Stamp?

    static func fingerprint(_ text: String) -> String {
        var hash: UInt64 = 14695981039346656037
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return "\(text.utf8.count):\(String(hash, radix: 16))"
    }

    mutating func observe(text: String, changeCount: Int, now: TimeInterval) -> TimeInterval {
        let stamp = Stamp(changeCount: changeCount, fingerprint: Self.fingerprint(text))
        if observed != stamp {
            observed = stamp
            observedAt = now
        }
        return observedAt
    }

    mutating func evaluateOffer(
        text: String,
        changeCount: Int,
        now: TimeInterval,
        timeoutSec: Int,
        enabled: Bool
    ) -> (text: String, copiedAt: TimeInterval)? {
        let copiedAt = observe(text: text, changeCount: changeCount, now: now)
        guard enabled, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        let stamp = Stamp(changeCount: changeCount, fingerprint: Self.fingerprint(text))
        if offered == stamp {
            return nil
        }
        let window = TimeInterval(max(5, min(120, timeoutSec)))
        let elapsed = now - copiedAt
        guard elapsed >= 0, elapsed < window else {
            return nil
        }
        offered = stamp
        return (text, copiedAt)
    }

    mutating func markDismissedCurrent() {
        if let observed {
            offered = observed
        }
    }

    mutating func load(from defaults: UserDefaults?) {
        guard let defaults else { return }
        if let fp = defaults.string(forKey: "clipboardSuggestionObservedFp"), !fp.isEmpty,
           defaults.object(forKey: "clipboardSuggestionObservedChangeCount") != nil {
            observed = Stamp(
                changeCount: defaults.integer(forKey: "clipboardSuggestionObservedChangeCount"),
                fingerprint: fp
            )
            observedAt = defaults.double(forKey: "clipboardSuggestionObservedAt")
        }
        if let fp = defaults.string(forKey: "clipboardSuggestionOfferedFp"), !fp.isEmpty,
           defaults.object(forKey: "clipboardSuggestionOfferedChangeCount") != nil {
            offered = Stamp(
                changeCount: defaults.integer(forKey: "clipboardSuggestionOfferedChangeCount"),
                fingerprint: fp
            )
        }
    }

    func save(to defaults: UserDefaults?) {
        guard let defaults else { return }
        if let observed {
            defaults.set(observed.changeCount, forKey: "clipboardSuggestionObservedChangeCount")
            defaults.set(observed.fingerprint, forKey: "clipboardSuggestionObservedFp")
            defaults.set(observedAt, forKey: "clipboardSuggestionObservedAt")
        }
        if let offered {
            defaults.set(offered.changeCount, forKey: "clipboardSuggestionOfferedChangeCount")
            defaults.set(offered.fingerprint, forKey: "clipboardSuggestionOfferedFp")
        }
    }
}
