import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(Darwin)
import Darwin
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

let keyTaoClipboardPreviewMaxScalars = 120

/// Builds a single-line bounded preview (up to `maxScalars` Unicode scalar values,
/// collapsing runs of whitespace into single spaces, trimmed) without scanning past
/// the cap on large clipboard entries.
func keyTaoBuildClipboardPreview(
    _ text: String,
    maxScalars: Int = keyTaoClipboardPreviewMaxScalars
) -> String {
    guard !text.isEmpty, maxScalars > 0 else { return "" }
    var out = ""
    out.reserveCapacity(min(text.utf8.count, maxScalars * 3))
    var count = 0
    var pendingSpace = false
    for scalar in text.unicodeScalars {
        if scalar.properties.isWhitespace {
            if count > 0 { pendingSpace = true }
            continue
        }
        if pendingSpace {
            if count >= maxScalars { break }
            out.append(" ")
            count += 1
            pendingSpace = false
        }
        if count >= maxScalars { break }
        out.unicodeScalars.append(scalar)
        count += 1
    }
    return out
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
    var preview: String = ""

    enum CodingKeys: String, CodingKey {
        case key, text, mime, name, size, width, height, timestamp, pinned
    }

    init(
        key: String,
        text: String? = nil,
        mime: String? = nil,
        name: String? = nil,
        size: Int = 0,
        width: Int = 0,
        height: Int = 0,
        timestamp: TimeInterval,
        pinned: Bool = false,
        preview: String? = nil
    ) {
        self.key = key
        self.text = text
        self.mime = mime
        self.name = name
        self.size = size
        self.width = width
        self.height = height
        self.timestamp = timestamp
        self.pinned = pinned
        self.preview = preview ?? text.map { keyTaoBuildClipboardPreview($0) } ?? ""
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decode(String.self, forKey: .key)
        text = try c.decodeIfPresent(String.self, forKey: .text)
        mime = try c.decodeIfPresent(String.self, forKey: .mime)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        size = try c.decodeIfPresent(Int.self, forKey: .size) ?? 0
        width = try c.decodeIfPresent(Int.self, forKey: .width) ?? 0
        height = try c.decodeIfPresent(Int.self, forKey: .height) ?? 0
        timestamp = try c.decode(TimeInterval.self, forKey: .timestamp)
        pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        preview = text.map { keyTaoBuildClipboardPreview($0) } ?? ""
    }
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
    static let maxMediaCount = 8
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

    struct LoadResult: Equatable {
        let records: [KeyTaoClipboardRecord]
        let recoveredFromBrokenFile: Bool
    }

    static func readRecords(contentsOf file: URL) throws -> [KeyTaoClipboardRecord] {
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard let size, size <= Self.maxHistoryBytes else { return [] }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        return try decodeRecords(handle.read(upToCount: Self.maxHistoryBytes + 1) ?? Data())
    }

    /// Reads `history.json`, or if broken/corrupted moves it aside to
    /// `history.json.broken` (keeping at most one backup copy) and starts fresh.
    static func loadOrRecoverRecords(
        contentsOf file: URL,
        fileManager: FileManager = .default
    ) -> LoadResult {
        guard fileManager.fileExists(atPath: file.path) else {
            return LoadResult(records: [], recoveredFromBrokenFile: false)
        }
        do {
            return LoadResult(records: try readRecords(contentsOf: file), recoveredFromBrokenFile: false)
        } catch {
            let brokenURL = file.deletingLastPathComponent()
                .appendingPathComponent(file.lastPathComponent + ".broken")
            if fileManager.fileExists(atPath: brokenURL.path) {
                try? fileManager.removeItem(at: brokenURL)
            }
            do {
                try fileManager.moveItem(at: file, to: brokenURL)
            } catch {
                try? fileManager.removeItem(at: file)
            }
            return LoadResult(records: [], recoveredFromBrokenFile: true)
        }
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
    let tabKeywords: [String]

    init(text: String, keywords: [String], tabKeywords: [String] = []) {
        self.text = text
        self.keywords = keywords
        self.tabKeywords = tabKeywords
    }
}

/// Contiguous buffer backed by `mmap`/`munmap` on Darwin so large keyword pools
/// return 100% of their pages to the OS immediately on `deinit` without lingering
/// in libmalloc's medium-zone cache. Only for trivial value types (POD).
private final class KeyTaoMmapBuffer<Element> {
    private(set) var count: Int = 0
    private var capacity: Int = 0
    #if canImport(Darwin)
    private var base: UnsafeMutablePointer<Element>?
    private var mappedBytes: Int = 0
    #else
    private var storage: [Element] = []
    #endif

    init(initialCapacity: Int = 0) {
        if initialCapacity > 0 {
            reserveCapacity(initialCapacity)
        }
    }

    deinit {
        #if canImport(Darwin)
        if let base, mappedBytes > 0 {
            munmap(base, mappedBytes)
        }
        #endif
    }

    subscript(index: Int) -> Element {
        get {
            #if canImport(Darwin)
            return base![index]
            #else
            return storage[index]
            #endif
        }
        set {
            #if canImport(Darwin)
            base![index] = newValue
            #else
            storage[index] = newValue
            #endif
        }
    }

    func append(_ element: Element) {
        if count == capacity {
            reserveCapacity(max(64, capacity * 2))
        }
        #if canImport(Darwin)
        base!.advanced(by: count).initialize(to: element)
        #else
        storage.append(element)
        #endif
        count += 1
    }

    func append<S: Sequence>(contentsOf elements: S) where S.Element == Element {
        for element in elements {
            append(element)
        }
    }

    func truncate(to newCount: Int) {
        guard newCount < count else { return }
        #if !canImport(Darwin)
        storage.removeSubrange(newCount..<count)
        #endif
        count = newCount
    }

    func reserveCapacity(_ requested: Int) {
        guard requested > capacity else { return }
        #if canImport(Darwin)
        let stride = MemoryLayout<Element>.stride
        let pageSize = max(4096, Int(getpagesize()))
        let rawBytes = max(pageSize, requested * stride)
        let alignedBytes = (rawBytes + pageSize - 1) & ~(pageSize - 1)
        let ptr = mmap(nil, alignedBytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0)
        guard ptr != MAP_FAILED, let rawPtr = ptr else { return }
        let typed = rawPtr.bindMemory(to: Element.self, capacity: alignedBytes / stride)
        if let oldBase = base {
            if count > 0 {
                memcpy(typed, oldBase, count * stride)
            }
            if mappedBytes > 0 {
                munmap(oldBase, mappedBytes)
            }
        }
        base = typed
        mappedBytes = alignedBytes
        capacity = alignedBytes / stride
        #else
        storage.reserveCapacity(requested)
        capacity = requested
        #endif
    }

    func copyBytes(offset: Int, length: Int) -> String where Element == UInt8 {
        guard length > 0 else { return "" }
        #if canImport(Darwin)
        guard let base else { return "" }
        let buf = UnsafeBufferPointer(start: base.advanced(by: offset), count: length)
        return String(decoding: buf, as: UTF8.self)
        #else
        return String(decoding: storage[offset..<(offset + length)], as: UTF8.self)
        #endif
    }
}

/// Unified search index shared by both emoji and symbols (Contract E).
/// Stores all entry texts, first keywords, and lowercased UTF-8 search words in
/// contiguous mmap-backed pools with zero per-word or per-entry heap `String`
/// allocations, so the full emoji + symbol indexes occupy ~1 MB while open
/// and return cleanly to the OS on `release()`.
struct KeyTaoCharacterSearchIndex {
    static let defaultLimit = 40

    private struct WordSpan {
        let offset: UInt32
        let length: UInt16
        let scalarLength: UInt16
        let isName: Bool
    }

    private struct IndexedEntry {
        let textOffset: UInt32
        let textLength: UInt16
        let firstKeywordOffset: UInt32
        let firstKeywordLength: UInt16
        let loweredTextOffset: UInt32
        let loweredTextLength: UInt16
        let textScalarLength: UInt16
        let wordsStart: UInt32
        let wordsCount: UInt16
        let tabWordsStart: UInt32
        let tabWordsCount: UInt16
        let nameIndex0: Int32
        let nameIndex1: Int32
        let order: Int32
    }

    private final class Storage {
        let textPool: KeyTaoMmapBuffer<UInt8>
        let bytePool: KeyTaoMmapBuffer<UInt8>
        let words: KeyTaoMmapBuffer<WordSpan>
        let entries: KeyTaoMmapBuffer<IndexedEntry>

        init(
            textPool: KeyTaoMmapBuffer<UInt8>,
            bytePool: KeyTaoMmapBuffer<UInt8>,
            words: KeyTaoMmapBuffer<WordSpan>,
            entries: KeyTaoMmapBuffer<IndexedEntry>
        ) {
            self.textPool = textPool
            self.bytePool = bytePool
            self.words = words
            self.entries = entries
        }

        static let empty = Storage(
            textPool: KeyTaoMmapBuffer(),
            bytePool: KeyTaoMmapBuffer(),
            words: KeyTaoMmapBuffer(),
            entries: KeyTaoMmapBuffer()
        )

        func entryText(at index: Int) -> String {
            let e = entries[index]
            return textPool.copyBytes(offset: Int(e.textOffset), length: Int(e.textLength))
        }

        func contains(utf8: [UInt8]) -> Bool {
            let len = utf8.count
            guard len > 0 else { return false }
            for idx in 0..<entries.count {
                let e = entries[idx]
                guard Int(e.textLength) == len else { continue }
                let off = Int(e.textOffset)
                var eq = true
                var i = 0
                while i < len {
                    if textPool[off + i] != utf8[i] { eq = false; break }
                    i += 1
                }
                if eq { return true }
            }
            return false
        }

        func indexOf(utf8: [UInt8]) -> Int? {
            let len = utf8.count
            guard len > 0 else { return nil }
            for idx in 0..<entries.count {
                let e = entries[idx]
                guard Int(e.textLength) == len else { continue }
                let off = Int(e.textOffset)
                var eq = true
                var i = 0
                while i < len {
                    if textPool[off + i] != utf8[i] { eq = false; break }
                    i += 1
                }
                if eq { return idx }
            }
            return nil
        }

        func firstKeyword(matching utf8: [UInt8]) -> String? {
            let len = utf8.count
            guard len > 0 else { return nil }
            for idx in 0..<entries.count {
                let e = entries[idx]
                guard Int(e.textLength) == len else { continue }
                let off = Int(e.textOffset)
                var eq = true
                var i = 0
                while i < len {
                    if textPool[off + i] != utf8[i] { eq = false; break }
                    i += 1
                }
                if eq {
                    guard e.firstKeywordLength > 0 else { return nil }
                    return textPool.copyBytes(offset: Int(e.firstKeywordOffset), length: Int(e.firstKeywordLength))
                }
            }
            return nil
        }
    }

    private struct MatchKey: Comparable {
        let rank: Int
        let wordLength: Int
        let startsOrder: Int

        static func < (lhs: MatchKey, rhs: MatchKey) -> Bool {
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            if lhs.wordLength != rhs.wordLength { return lhs.wordLength < rhs.wordLength }
            return lhs.startsOrder < rhs.startsOrder
        }
    }

    private let base: Storage
    private let tabBytePool: KeyTaoMmapBuffer<UInt8>
    private let tabWords: KeyTaoMmapBuffer<WordSpan>
    private let tabSpanByBaseIndex: [Int: Range<Int>]
    private let extra: Storage?

    init(entries: [KeyTaoCharacterSearchEntry]) {
        self.base = Self.buildStorage(from: entries, startOrder: 0)
        self.tabBytePool = KeyTaoMmapBuffer()
        self.tabWords = KeyTaoMmapBuffer()
        self.tabSpanByBaseIndex = [:]
        self.extra = nil
    }

    init(orderedEntries: [(String, [String])]) {
        self.base = Self.buildStorage(orderedEntries: orderedEntries, startOrder: 0)
        self.tabBytePool = KeyTaoMmapBuffer()
        self.tabWords = KeyTaoMmapBuffer()
        self.tabSpanByBaseIndex = [:]
        self.extra = nil
    }

    /// Parses a flat keyword JSON `{"entry": ["word1", ...], ...}` directly into
    /// contiguous mmap-backed pools without allocating intermediate `[String]` arrays.
    init(keywordJSONData data: Data) {
        self.base = Self.buildStorageFromJSON(data)
        self.tabBytePool = KeyTaoMmapBuffer()
        self.tabWords = KeyTaoMmapBuffer()
        self.tabSpanByBaseIndex = [:]
        self.extra = nil
    }

    init(keywords: [String: [String]], orderedKeys: [String]? = nil) {
        let keys = orderedKeys ?? keywords.keys.sorted()
        var ordered: [(String, [String])] = []
        ordered.reserveCapacity(keywords.count)
        var seen = Set<String>()
        seen.reserveCapacity(keywords.count)
        for key in keys where seen.insert(key).inserted {
            ordered.append((key, keywords[key] ?? []))
        }
        for key in keywords.keys.sorted() where seen.insert(key).inserted {
            ordered.append((key, keywords[key] ?? []))
        }
        self.init(orderedEntries: ordered)
    }

    private init(
        base: Storage,
        tabBytePool: KeyTaoMmapBuffer<UInt8>,
        tabWords: KeyTaoMmapBuffer<WordSpan>,
        tabSpanByBaseIndex: [Int: Range<Int>],
        extra: Storage?
    ) {
        self.base = base
        self.tabBytePool = tabBytePool
        self.tabWords = tabWords
        self.tabSpanByBaseIndex = tabSpanByBaseIndex
        self.extra = extra
    }

    /// Reuses the shared prebuilt base storage without copying it, attaching only
    /// tab-label words (rank 5 at best) and any layout-only extra entries.
    func applyingTabKeywords(
        _ tabKeywordsByText: [String: [String]],
        extraEntries: [KeyTaoCharacterSearchEntry] = []
    ) -> KeyTaoCharacterSearchIndex {
        let nextTabPool = KeyTaoMmapBuffer<UInt8>()
        let nextTabWords = KeyTaoMmapBuffer<WordSpan>()
        var tabByIndex: [Int: Range<Int>] = [:]
        var internedTabSpans: [String: WordSpan] = [:]

        func internTabWord(_ raw: String) -> WordSpan? {
            let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !lowered.isEmpty else { return nil }
            if let existing = internedTabSpans[lowered] { return existing }
            let utf8 = lowered.utf8
            guard utf8.count <= Int(UInt16.max) else { return nil }
            let offset = UInt32(nextTabPool.count)
            nextTabPool.append(contentsOf: utf8)
            let span = WordSpan(
                offset: offset,
                length: UInt16(utf8.count),
                scalarLength: UInt16(min(lowered.unicodeScalars.count, Int(UInt16.max))),
                isName: false
            )
            internedTabSpans[lowered] = span
            return span
        }

        // Attach tab-label words only for keys present in the base storage without
        // materializing all base entry strings into a Set<String>.
        if !tabKeywordsByText.isEmpty {
            for (text, extraTab) in tabKeywordsByText where !extraTab.isEmpty {
                guard let idx = base.indexOf(utf8: Array(text.utf8)) else { continue }
                let start = nextTabWords.count
                var seenWords = Set<String>()
                for raw in extraTab {
                    let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    guard !lowered.isEmpty, seenWords.insert(lowered).inserted,
                          let span = internTabWord(lowered) else { continue }
                    nextTabWords.append(span)
                }
                if nextTabWords.count > start {
                    tabByIndex[idx] = start..<nextTabWords.count
                }
            }
        }

        var extraOnly: [KeyTaoCharacterSearchEntry] = []
        var seenExtra = Set<String>()
        for raw in extraEntries {
            let text = raw.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, seenExtra.insert(text).inserted, !base.contains(utf8: Array(text.utf8)) else { continue }
            let extraTabs = (tabKeywordsByText[text] ?? []) + raw.tabKeywords
            extraOnly.append(KeyTaoCharacterSearchEntry(
                text: text,
                keywords: raw.keywords,
                tabKeywords: extraTabs
            ))
        }
        let extraStorage = extraOnly.isEmpty ? nil : Self.buildStorage(from: extraOnly, startOrder: base.entries.count)
        return KeyTaoCharacterSearchIndex(
            base: base,
            tabBytePool: nextTabPool,
            tabWords: nextTabWords,
            tabSpanByBaseIndex: tabByIndex,
            extra: extraStorage
        )
    }

    private static func utf8ScalarCount(_ pool: KeyTaoMmapBuffer<UInt8>, offset: Int, length: Int) -> Int {
        var count = 0
        var i = 0
        while i < length {
            if (pool[offset + i] & 0xC0) != 0x80 { count += 1 }
            i += 1
        }
        return count
    }

    private static func containsHanBytes(_ pool: KeyTaoMmapBuffer<UInt8>, offset: Int, length: Int) -> Bool {
        var i = 0
        while i < length {
            let b0 = pool[offset + i]
            if b0 < 0x80 {
                i += 1
            } else if b0 < 0xE0 {
                i += 2
            } else if b0 < 0xF0 {
                guard i + 2 < length else { return false }
                let scalar = (UInt32(b0 & 0x0F) << 12)
                    | (UInt32(pool[offset + i + 1] & 0x3F) << 6)
                    | UInt32(pool[offset + i + 2] & 0x3F)
                if scalar > 0x2E7F { return true }
                i += 3
            } else {
                return true
            }
        }
        return false
    }

    private static func hasTwoConsecutiveASCIILetters(_ pool: KeyTaoMmapBuffer<UInt8>, offset: Int, length: Int) -> Bool {
        var run = 0
        var i = 0
        while i < length {
            let b = pool[offset + i]
            if b >= 97 && b <= 122 {
                run += 1
                if run == 2 { return true }
            } else {
                run = 0
            }
            i += 1
        }
        return false
    }

    private static func trimASCIIWhitespace(_ bytes: [UInt8]) -> ArraySlice<UInt8> {
        var lo = bytes.startIndex
        var hi = bytes.endIndex
        while lo < hi {
            let b = bytes[lo]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { lo += 1 } else { break }
        }
        while hi > lo {
            let b = bytes[hi - 1]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { hi -= 1 } else { break }
        }
        return bytes[lo..<hi]
    }

    private static func appendLowercasedUTF8(
        _ slice: ArraySlice<UInt8>,
        into pool: KeyTaoMmapBuffer<UInt8>
    ) -> (offset: UInt32, length: UInt16) {
        let offset = UInt32(pool.count)
        var needsUnicodeLower = false
        for b in slice where b >= 0xC2 && b <= 0xDF {
            needsUnicodeLower = true
            break
        }
        if !needsUnicodeLower {
            let maxLen = min(slice.count, Int(UInt16.max))
            var count = 0
            for b in slice {
                if count == maxLen { break }
                pool.append((b >= 65 && b <= 90) ? (b + 32) : b)
                count += 1
            }
            return (offset, UInt16(count))
        } else {
            let lowered = String(decoding: slice, as: UTF8.self).lowercased()
            let utf8 = lowered.utf8
            let len = min(utf8.count, Int(UInt16.max))
            pool.append(contentsOf: utf8.prefix(len))
            return (offset, UInt16(len))
        }
    }

    private static func spansEqual(
        _ pool: KeyTaoMmapBuffer<UInt8>,
        aOff: Int,
        aLen: Int,
        bOff: Int,
        bLen: Int
    ) -> Bool {
        guard aLen == bLen else { return false }
        var i = 0
        while i < aLen {
            if pool[aOff + i] != pool[bOff + i] { return false }
            i += 1
        }
        return true
    }

    private static func finishEntry(
        rawTextBytes: ArraySlice<UInt8>,
        firstKeywordOffset: UInt32,
        firstKeywordLength: UInt16,
        wordsStart: UInt32,
        tabWordsStart: UInt32,
        order: Int,
        textPool: KeyTaoMmapBuffer<UInt8>,
        bytePool: KeyTaoMmapBuffer<UInt8>,
        words: KeyTaoMmapBuffer<WordSpan>,
        entries: KeyTaoMmapBuffer<IndexedEntry>
    ) {
        let wStart = Int(wordsStart)
        let wEnd = Int(tabWordsStart)
        var firstHanIdx = -1
        var firstLatinIdx = -1
        for i in wStart..<wEnd {
            let w = words[i]
            let off = Int(w.offset)
            let len = Int(w.length)
            if firstHanIdx == -1 && containsHanBytes(bytePool, offset: off, length: len) {
                firstHanIdx = i
            } else if firstLatinIdx == -1
                        && !containsHanBytes(bytePool, offset: off, length: len)
                        && hasTwoConsecutiveASCIILetters(bytePool, offset: off, length: len) {
                firstLatinIdx = i
            }
            if firstHanIdx != -1 && firstLatinIdx != -1 { break }
        }
        var nameIndex0: Int32 = -1
        var nameIndex1: Int32 = -1
        if firstHanIdx != -1 {
            let w = words[firstHanIdx]
            words[firstHanIdx] = WordSpan(offset: w.offset, length: w.length, scalarLength: w.scalarLength, isName: true)
            nameIndex0 = Int32(firstHanIdx)
        }
        if firstLatinIdx != -1 {
            let w = words[firstLatinIdx]
            words[firstLatinIdx] = WordSpan(offset: w.offset, length: w.length, scalarLength: w.scalarLength, isName: true)
            if nameIndex0 == -1 { nameIndex0 = Int32(firstLatinIdx) }
            else { nameIndex1 = Int32(firstLatinIdx) }
        }

        let textOff = UInt32(textPool.count)
        let textLen = min(rawTextBytes.count, Int(UInt16.max))
        textPool.append(contentsOf: rawTextBytes.prefix(textLen))

        let loweredText = appendLowercasedUTF8(rawTextBytes, into: bytePool)
        let textScalars = utf8ScalarCount(bytePool, offset: Int(loweredText.offset), length: Int(loweredText.length))

        entries.append(IndexedEntry(
            textOffset: textOff,
            textLength: UInt16(textLen),
            firstKeywordOffset: firstKeywordOffset,
            firstKeywordLength: firstKeywordLength,
            loweredTextOffset: loweredText.offset,
            loweredTextLength: loweredText.length,
            textScalarLength: UInt16(min(textScalars, Int(UInt16.max))),
            wordsStart: wordsStart,
            wordsCount: UInt16(min(wEnd - wStart, Int(UInt16.max))),
            tabWordsStart: tabWordsStart,
            tabWordsCount: UInt16(min(words.count - wEnd, Int(UInt16.max))),
            nameIndex0: nameIndex0,
            nameIndex1: nameIndex1,
            order: Int32(order)
        ))
    }

    private static func appendEntryFromStrings(
        text: String,
        keywords: [String],
        tabKeywords: [String],
        order: Int,
        textPool: KeyTaoMmapBuffer<UInt8>,
        bytePool: KeyTaoMmapBuffer<UInt8>,
        words: KeyTaoMmapBuffer<WordSpan>,
        entries: KeyTaoMmapBuffer<IndexedEntry>
    ) {
        let wordsStart = UInt32(words.count)
        var firstKwOff: UInt32 = 0
        var firstKwLen: UInt16 = 0
        for rawWord in keywords {
            let trimmed = rawWord.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let rawBytes = Array(trimmed.utf8)
            if firstKwLen == 0 {
                firstKwOff = UInt32(textPool.count)
                let l = min(rawBytes.count, Int(UInt16.max))
                textPool.append(contentsOf: rawBytes.prefix(l))
                firstKwLen = UInt16(l)
            }
            let beforeCount = bytePool.count
            let lowered = appendLowercasedUTF8(rawBytes[...], into: bytePool)
            var dup = false
            for i in Int(wordsStart)..<words.count {
                if spansEqual(bytePool, aOff: Int(words[i].offset), aLen: Int(words[i].length),
                              bOff: Int(lowered.offset), bLen: Int(lowered.length)) {
                    dup = true
                    break
                }
            }
            if dup {
                bytePool.truncate(to: beforeCount)
            } else {
                let sc = utf8ScalarCount(bytePool, offset: Int(lowered.offset), length: Int(lowered.length))
                words.append(WordSpan(
                    offset: lowered.offset,
                    length: lowered.length,
                    scalarLength: UInt16(min(sc, Int(UInt16.max))),
                    isName: false
                ))
            }
        }
        let tabWordsStart = UInt32(words.count)
        for raw in tabKeywords {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let rawBytes = Array(trimmed.utf8)
            let beforeCount = bytePool.count
            let lowered = appendLowercasedUTF8(rawBytes[...], into: bytePool)
            var dup = false
            for i in Int(tabWordsStart)..<words.count {
                if spansEqual(bytePool, aOff: Int(words[i].offset), aLen: Int(words[i].length),
                              bOff: Int(lowered.offset), bLen: Int(lowered.length)) {
                    dup = true
                    break
                }
            }
            if dup {
                bytePool.truncate(to: beforeCount)
            } else {
                let sc = utf8ScalarCount(bytePool, offset: Int(lowered.offset), length: Int(lowered.length))
                words.append(WordSpan(
                    offset: lowered.offset,
                    length: lowered.length,
                    scalarLength: UInt16(min(sc, Int(UInt16.max))),
                    isName: false
                ))
            }
        }
        let textBytes = Array(text.utf8)
        finishEntry(
            rawTextBytes: textBytes[...],
            firstKeywordOffset: firstKwOff,
            firstKeywordLength: firstKwLen,
            wordsStart: wordsStart,
            tabWordsStart: tabWordsStart,
            order: order,
            textPool: textPool,
            bytePool: bytePool,
            words: words,
            entries: entries
        )
    }

    private static func buildStorage(from rawEntries: [KeyTaoCharacterSearchEntry], startOrder: Int) -> Storage {
        guard !rawEntries.isEmpty else { return .empty }
        var seen = Set<String>()
        seen.reserveCapacity(rawEntries.count)
        let textPool = KeyTaoMmapBuffer<UInt8>(initialCapacity: rawEntries.count * 24)
        let bytePool = KeyTaoMmapBuffer<UInt8>(initialCapacity: rawEntries.count * 64)
        let words = KeyTaoMmapBuffer<WordSpan>(initialCapacity: rawEntries.count * 6)
        let entries = KeyTaoMmapBuffer<IndexedEntry>(initialCapacity: rawEntries.count)
        for raw in rawEntries {
            let text = raw.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, seen.insert(text).inserted else { continue }
            appendEntryFromStrings(
                text: text,
                keywords: raw.keywords,
                tabKeywords: raw.tabKeywords,
                order: startOrder + entries.count,
                textPool: textPool,
                bytePool: bytePool,
                words: words,
                entries: entries
            )
        }
        return Storage(textPool: textPool, bytePool: bytePool, words: words, entries: entries)
    }

    private static func buildStorage(orderedEntries: [(String, [String])], startOrder: Int) -> Storage {
        guard !orderedEntries.isEmpty else { return .empty }
        var seen = Set<String>()
        seen.reserveCapacity(orderedEntries.count)
        let textPool = KeyTaoMmapBuffer<UInt8>(initialCapacity: orderedEntries.count * 24)
        let bytePool = KeyTaoMmapBuffer<UInt8>(initialCapacity: orderedEntries.count * 64)
        let words = KeyTaoMmapBuffer<WordSpan>(initialCapacity: orderedEntries.count * 6)
        let entries = KeyTaoMmapBuffer<IndexedEntry>(initialCapacity: orderedEntries.count)
        for (rawText, keywords) in orderedEntries {
            let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, seen.insert(text).inserted else { continue }
            appendEntryFromStrings(
                text: text,
                keywords: keywords,
                tabKeywords: [],
                order: startOrder + entries.count,
                textPool: textPool,
                bytePool: bytePool,
                words: words,
                entries: entries
            )
        }
        return Storage(textPool: textPool, bytePool: bytePool, words: words, entries: entries)
    }

    private static func fnv1a(_ bytes: [UInt8]) -> UInt64 {
        var h: UInt64 = 14695981039346656037
        for b in bytes {
            h ^= UInt64(b)
            h &*= 1099511628211
        }
        return h
    }

    private static func buildStorageFromJSON(_ data: Data) -> Storage {
        guard !data.isEmpty else { return .empty }
        return data.withUnsafeBytes { rawBuf -> Storage in
            let bytes = rawBuf.bindMemory(to: UInt8.self)
            let count = bytes.count
            var i = 0

            func skipWS() {
                while i < count {
                    let b = bytes[i]
                    if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { i += 1 } else { break }
                }
            }
            func hexVal(_ b: UInt8) -> UInt32? {
                if b >= 48 && b <= 57 { return UInt32(b - 48) }
                if b >= 65 && b <= 70 { return UInt32(b - 55) }
                if b >= 97 && b <= 102 { return UInt32(b - 87) }
                return nil
            }
            func parseHex4() -> UInt32? {
                guard i + 4 <= count,
                      let a = hexVal(bytes[i]), let b = hexVal(bytes[i + 1]),
                      let c = hexVal(bytes[i + 2]), let d = hexVal(bytes[i + 3]) else { return nil }
                i += 4
                return (a << 12) | (b << 8) | (c << 4) | d
            }
            var scratch: [UInt8] = []
            scratch.reserveCapacity(128)
            func parseStringBytes() -> Bool {
                scratch.removeAll(keepingCapacity: true)
                guard i < count && bytes[i] == 0x22 else { return false }
                i += 1
                while i < count {
                    let b = bytes[i]
                    if b == 0x22 {
                        i += 1
                        return true
                    }
                    if b == 0x5C {
                        i += 1
                        guard i < count else { return false }
                        let esc = bytes[i]
                        i += 1
                        switch esc {
                        case 0x22: scratch.append(0x22)
                        case 0x5C: scratch.append(0x5C)
                        case 0x2F: scratch.append(0x2F)
                        case 0x62: scratch.append(0x08)
                        case 0x66: scratch.append(0x0C)
                        case 0x6E: scratch.append(0x0A)
                        case 0x72: scratch.append(0x0D)
                        case 0x74: scratch.append(0x09)
                        case 0x75:
                            guard let u1 = parseHex4() else { return false }
                            var scalarValue = u1
                            if (0xD800...0xDBFF).contains(u1),
                               i + 6 <= count, bytes[i] == 0x5C, bytes[i + 1] == 0x75 {
                                let saved = i
                                i += 2
                                if let u2 = parseHex4(), (0xDC00...0xDFFF).contains(u2) {
                                    scalarValue = 0x10000 + ((u1 - 0xD800) << 10) + (u2 - 0xDC00)
                                } else {
                                    i = saved
                                }
                            }
                            if let scalar = UnicodeScalar(scalarValue) {
                                scratch.append(contentsOf: String(scalar).utf8)
                            }
                        default:
                            return false
                        }
                    } else {
                        scratch.append(b)
                        i += 1
                    }
                }
                return false
            }

            skipWS()
            guard i < count && bytes[i] == 0x7B else { return .empty }
            i += 1

            let estEntries = max(64, count / 96)
            let textPool = KeyTaoMmapBuffer<UInt8>(initialCapacity: max(4096, count / 3))
            let bytePool = KeyTaoMmapBuffer<UInt8>(initialCapacity: max(4096, count))
            let words = KeyTaoMmapBuffer<WordSpan>(initialCapacity: max(256, count / 10))
            let entries = KeyTaoMmapBuffer<IndexedEntry>(initialCapacity: estEntries)

            // Open-addressing hash table backed by mmap to deduplicate keys with zero tiny heap allocations.
            var tableCap = 128
            while tableCap < estEntries * 3 { tableCap *= 2 }
            let hashTable = KeyTaoMmapBuffer<Int32>(initialCapacity: tableCap)
            for _ in 0..<tableCap { hashTable.append(-1) }
            let mask = tableCap - 1

            func insertKeyIfNew(_ key: [UInt8], entryIndex: Int32) -> Bool {
                var slot = Int(truncatingIfNeeded: fnv1a(key)) & mask
                var probes = 0
                while probes < tableCap {
                    let existing = hashTable[slot]
                    if existing == -1 {
                        hashTable[slot] = entryIndex
                        return true
                    }
                    let e = entries[Int(existing)]
                    if Int(e.textLength) == key.count {
                        let off = Int(e.textOffset)
                        var eq = true
                        var k = 0
                        while k < key.count {
                            if textPool[off + k] != key[k] { eq = false; break }
                            k += 1
                        }
                        if eq { return false }
                    }
                    slot = (slot + 1) & mask
                    probes += 1
                }
                return true
            }

            var keyBuf: [UInt8] = []
            keyBuf.reserveCapacity(32)

            while i < count {
                skipWS()
                if i < count && bytes[i] == 0x7D { break }
                guard parseStringBytes() else { break }
                let trimmedKey = trimASCIIWhitespace(scratch)
                keyBuf.removeAll(keepingCapacity: true)
                keyBuf.append(contentsOf: trimmedKey)
                skipWS()
                guard i < count && bytes[i] == 0x3A else { break }
                i += 1
                skipWS()
                guard i < count && bytes[i] == 0x5B else { break }
                i += 1

                let nextEntryIdx = Int32(entries.count)
                let shouldRecord = !keyBuf.isEmpty && insertKeyIfNew(keyBuf, entryIndex: nextEntryIdx)
                let wordsStart = UInt32(words.count)
                var firstKwOff: UInt32 = 0
                var firstKwLen: UInt16 = 0

                while i < count {
                    skipWS()
                    if i < count && bytes[i] == 0x5D {
                        i += 1
                        break
                    }
                    guard parseStringBytes() else {
                        return Storage(textPool: textPool, bytePool: bytePool, words: words, entries: entries)
                    }
                    if shouldRecord {
                        let trimmedWord = trimASCIIWhitespace(scratch)
                        if !trimmedWord.isEmpty {
                            if firstKwLen == 0 {
                                firstKwOff = UInt32(textPool.count)
                                let l = min(trimmedWord.count, Int(UInt16.max))
                                textPool.append(contentsOf: trimmedWord.prefix(l))
                                firstKwLen = UInt16(l)
                            }
                            let beforeCount = bytePool.count
                            let lowered = appendLowercasedUTF8(trimmedWord, into: bytePool)
                            var dup = false
                            for wi in Int(wordsStart)..<words.count {
                                if spansEqual(bytePool, aOff: Int(words[wi].offset), aLen: Int(words[wi].length),
                                              bOff: Int(lowered.offset), bLen: Int(lowered.length)) {
                                    dup = true
                                    break
                                }
                            }
                            if dup {
                                bytePool.truncate(to: beforeCount)
                            } else {
                                let sc = utf8ScalarCount(bytePool, offset: Int(lowered.offset), length: Int(lowered.length))
                                words.append(WordSpan(
                                    offset: lowered.offset,
                                    length: lowered.length,
                                    scalarLength: UInt16(min(sc, Int(UInt16.max))),
                                    isName: false
                                ))
                            }
                        }
                    }
                    skipWS()
                    if i < count && bytes[i] == 0x2C { i += 1 }
                }

                if shouldRecord {
                    let tabWordsStart = UInt32(words.count)
                    finishEntry(
                        rawTextBytes: keyBuf[...],
                        firstKeywordOffset: firstKwOff,
                        firstKeywordLength: firstKwLen,
                        wordsStart: wordsStart,
                        tabWordsStart: tabWordsStart,
                        order: entries.count,
                        textPool: textPool,
                        bytePool: bytePool,
                        words: words,
                        entries: entries
                    )
                }
                skipWS()
                if i < count && bytes[i] == 0x2C { i += 1 }
            }
            return Storage(textPool: textPool, bytePool: bytePool, words: words, entries: entries)
        }
    }

    func firstKeyword(for text: String) -> String? {
        let utf8 = Array(text.utf8)
        return base.firstKeyword(matching: utf8) ?? extra?.firstKeyword(matching: utf8)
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
        let tokenStrings = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokenStrings.isEmpty else {
            return Array(uniqueRecents.prefix(limit))
        }
        let wholeBytes = Array(trimmed.utf8)
        let wholeInside = Self.containsHan(trimmed) || trimmed.unicodeScalars.count > 1
        let preparedTokens: [(bytes: [UInt8], inside: Bool)] = tokenStrings.map { token in
            (Array(token.utf8), Self.containsHan(token) || token.unicodeScalars.count > 1)
        }

        struct Candidate {
            let text: String
            let rank: Int
            let recent: Int
            let wordLength: Int
            let startsOrder: Int
            let order: Int32
        }

        var matches: [Candidate] = []
        let hasRecents = !recentRanks.isEmpty

        func scanStorage(_ storage: Storage, useOverlayTabs: Bool) {
            let pool = storage.bytePool
            let wordList = storage.words
            for idx in 0..<storage.entries.count {
                let entry = storage.entries[idx]
                let extraTabRange = useOverlayTabs ? tabSpanByBaseIndex[idx] : nil
                let matchKey: MatchKey?
                if preparedTokens.count == 1 {
                    matchKey = Self.matchToken(
                        qBytes: preparedTokens[0].bytes,
                        inside: preparedTokens[0].inside,
                        entry: entry,
                        pool: pool,
                        words: wordList,
                        overlayTabPool: tabBytePool,
                        overlayTabWords: tabWords,
                        overlayTabRange: extraTabRange
                    )
                } else {
                    let wholeKey = Self.matchToken(
                        qBytes: wholeBytes,
                        inside: wholeInside,
                        entry: entry,
                        pool: pool,
                        words: wordList,
                        overlayTabPool: tabBytePool,
                        overlayTabWords: tabWords,
                        overlayTabRange: extraTabRange
                    )
                    var worstTokenKey: MatchKey?
                    var allMatched = true
                    for token in preparedTokens {
                        guard let tk = Self.matchToken(
                            qBytes: token.bytes,
                            inside: token.inside,
                            entry: entry,
                            pool: pool,
                            words: wordList,
                            overlayTabPool: tabBytePool,
                            overlayTabWords: tabWords,
                            overlayTabRange: extraTabRange
                        ) else {
                            allMatched = false
                            break
                        }
                        if let current = worstTokenKey {
                            if current < tk { worstTokenKey = tk }
                        } else {
                            worstTokenKey = tk
                        }
                    }
                    let combinedTokens = allMatched ? worstTokenKey : nil
                    switch (wholeKey, combinedTokens) {
                    case let (w?, t?): matchKey = min(w, t)
                    case let (w?, nil): matchKey = w
                    case let (nil, t?): matchKey = t
                    case (nil, nil): matchKey = nil
                    }
                }
                guard let key = matchKey else { continue }
                let text = storage.entryText(at: idx)
                let recent = hasRecents ? (recentRanks[text] ?? Int.max) : Int.max
                matches.append(Candidate(
                    text: text,
                    rank: key.rank,
                    recent: recent,
                    wordLength: key.wordLength,
                    startsOrder: key.startsOrder,
                    order: entry.order
                ))
            }
        }

        scanStorage(base, useOverlayTabs: !tabSpanByBaseIndex.isEmpty)
        if let extra {
            scanStorage(extra, useOverlayTabs: false)
        }

        matches.sort { a, b in
            if a.rank != b.rank { return a.rank < b.rank }
            if a.recent != b.recent { return a.recent < b.recent }
            if a.wordLength != b.wordLength { return a.wordLength < b.wordLength }
            if a.startsOrder != b.startsOrder { return a.startsOrder < b.startsOrder }
            return a.order < b.order
        }
        return matches.prefix(limit).map(\.text)
    }

    private static func matchToken(
        qBytes: [UInt8],
        inside: Bool,
        entry: IndexedEntry,
        pool: KeyTaoMmapBuffer<UInt8>,
        words: KeyTaoMmapBuffer<WordSpan>,
        overlayTabPool: KeyTaoMmapBuffer<UInt8>,
        overlayTabWords: KeyTaoMmapBuffer<WordSpan>,
        overlayTabRange: Range<Int>?
    ) -> MatchKey? {
        var best: MatchKey?
        var nameContainsChecked = false
        var nameContainsQuery = false

        let wStart = Int(entry.wordsStart)
        let wEnd = wStart + Int(entry.wordsCount)
        if wStart < wEnd {
            for i in wStart..<wEnd {
                let w = words[i]
                let off = Int(w.offset)
                let len = Int(w.length)
                let starts = startsWithSpan(pool, offset: off, length: len, needle: qBytes)
                let has = starts || (inside && containsSpan(pool, offset: off, length: len, needle: qBytes))
                guard has else { continue }
                let r: Int
                if len == qBytes.count && starts {
                    if w.isName {
                        r = 0
                    } else if inside {
                        if !nameContainsChecked {
                            nameContainsChecked = true
                            if entry.nameIndex0 >= 0 {
                                let n0 = words[Int(entry.nameIndex0)]
                                nameContainsQuery = containsSpan(pool, offset: Int(n0.offset), length: Int(n0.length), needle: qBytes)
                            }
                            if !nameContainsQuery && entry.nameIndex1 >= 0 {
                                let n1 = words[Int(entry.nameIndex1)]
                                nameContainsQuery = containsSpan(pool, offset: Int(n1.offset), length: Int(n1.length), needle: qBytes)
                            }
                        }
                        r = nameContainsQuery ? 1 : 2
                    } else {
                        r = 2
                    }
                } else if w.isName {
                    r = 3
                } else if starts {
                    r = 4
                } else {
                    r = 5
                }
                let key = MatchKey(rank: r, wordLength: Int(w.scalarLength), startsOrder: starts ? 0 : 1)
                if best == nil || key < best! { best = key }
            }
        }

        let tStart = Int(entry.tabWordsStart)
        let tEnd = tStart + Int(entry.tabWordsCount)
        if tStart < tEnd {
            for i in tStart..<tEnd {
                let w = words[i]
                let off = Int(w.offset)
                let len = Int(w.length)
                let starts = startsWithSpan(pool, offset: off, length: len, needle: qBytes)
                let has = starts || (inside && containsSpan(pool, offset: off, length: len, needle: qBytes))
                guard has else { continue }
                let key = MatchKey(rank: 5, wordLength: Int(w.scalarLength), startsOrder: starts ? 0 : 1)
                if best == nil || key < best! { best = key }
            }
        }

        if let overlayTabRange {
            for i in overlayTabRange {
                let w = overlayTabWords[i]
                let off = Int(w.offset)
                let len = Int(w.length)
                let starts = startsWithSpan(overlayTabPool, offset: off, length: len, needle: qBytes)
                let has = starts || (inside && containsSpan(overlayTabPool, offset: off, length: len, needle: qBytes))
                guard has else { continue }
                let key = MatchKey(rank: 5, wordLength: Int(w.scalarLength), startsOrder: starts ? 0 : 1)
                if best == nil || key < best! { best = key }
            }
        }

        let tLen = Int(entry.loweredTextLength)
        if tLen == qBytes.count && startsWithSpan(pool, offset: Int(entry.loweredTextOffset), length: tLen, needle: qBytes) {
            let key = MatchKey(rank: 0, wordLength: Int(entry.textScalarLength), startsOrder: 0)
            if best == nil || key < best! { best = key }
        }
        return best
    }

    private static func containsHan(_ word: String) -> Bool {
        word.unicodeScalars.contains { $0.value > 0x2E7F }
    }

    private static func startsWithSpan(_ pool: KeyTaoMmapBuffer<UInt8>, offset: Int, length: Int, needle: [UInt8]) -> Bool {
        let n = needle.count
        guard n <= length else { return false }
        var i = 0
        while i < n {
            if pool[offset + i] != needle[i] { return false }
            i += 1
        }
        return true
    }

    private static func containsSpan(_ pool: KeyTaoMmapBuffer<UInt8>, offset: Int, length: Int, needle: [UInt8]) -> Bool {
        let n = needle.count
        guard n > 0 else { return true }
        let limit = length - n
        guard limit >= 0 else { return false }
        let first = needle[0]
        var i = 0
        while i <= limit {
            if pool[offset + i] == first {
                var j = 1
                while j < n && pool[offset + i + j] == needle[j] { j += 1 }
                if j == n { return true }
            }
            i += 1
        }
        return false
    }

    /// Parses a flat JSON object `{"entry": ["word1", "word2"], ...}` while preserving exact file key order.
    static func parseOrderedKeywordJSON(_ data: Data) -> [(String, [String])] {
        let bytes = Array(data)
        let count = bytes.count
        var i = 0

        func skipWS() {
            while i < count {
                let b = bytes[i]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                    i += 1
                } else {
                    break
                }
            }
        }

        func hexValue(_ b: UInt8) -> UInt32? {
            if b >= 48 && b <= 57 { return UInt32(b - 48) }
            if b >= 65 && b <= 70 { return UInt32(b - 55) }
            if b >= 97 && b <= 102 { return UInt32(b - 87) }
            return nil
        }

        func parseHex4() -> UInt32? {
            guard i + 4 <= count,
                  let a = hexValue(bytes[i]),
                  let b = hexValue(bytes[i + 1]),
                  let c = hexValue(bytes[i + 2]),
                  let d = hexValue(bytes[i + 3]) else { return nil }
            i += 4
            return (a << 12) | (b << 8) | (c << 4) | d
        }

        func parseString() -> String? {
            guard i < count && bytes[i] == 0x22 else { return nil }
            i += 1
            let start = i
            var hasEscape = false
            while i < count {
                let b = bytes[i]
                if b == 0x22 {
                    if !hasEscape {
                        let str = String(decoding: bytes[start..<i], as: UTF8.self)
                        i += 1
                        return str
                    }
                    break
                } else if b == 0x5C {
                    hasEscape = true
                    i += 2
                } else {
                    i += 1
                }
            }
            guard hasEscape else { return nil }
            i = start
            var out: [UInt8] = []
            while i < count {
                let b = bytes[i]
                if b == 0x22 {
                    i += 1
                    return String(decoding: out, as: UTF8.self)
                }
                if b == 0x5C {
                    i += 1
                    guard i < count else { return nil }
                    let esc = bytes[i]
                    i += 1
                    switch esc {
                    case 0x22: out.append(0x22)
                    case 0x5C: out.append(0x5C)
                    case 0x2F: out.append(0x2F)
                    case 0x62: out.append(0x08)
                    case 0x66: out.append(0x0C)
                    case 0x6E: out.append(0x0A)
                    case 0x72: out.append(0x0D)
                    case 0x74: out.append(0x09)
                    case 0x75:
                        guard let u1 = parseHex4() else { return nil }
                        var scalarValue = u1
                        if (0xD800...0xDBFF).contains(u1),
                           i + 6 <= count, bytes[i] == 0x5C, bytes[i + 1] == 0x75 {
                            let saved = i
                            i += 2
                            if let u2 = parseHex4(), (0xDC00...0xDFFF).contains(u2) {
                                scalarValue = 0x10000 + ((u1 - 0xD800) << 10) + (u2 - 0xDC00)
                            } else {
                                i = saved
                            }
                        }
                        if let scalar = UnicodeScalar(scalarValue) {
                            out.append(contentsOf: String(scalar).utf8)
                        }
                    default:
                        return nil
                    }
                } else {
                    out.append(b)
                    i += 1
                }
            }
            return nil
        }

        skipWS()
        guard i < count && bytes[i] == 0x7B else { return [] }
        i += 1
        var result: [(String, [String])] = []
        while i < count {
            skipWS()
            if i < count && bytes[i] == 0x7D { break }
            guard let key = parseString() else { break }
            skipWS()
            guard i < count && bytes[i] == 0x3A else { break }
            i += 1
            skipWS()
            guard i < count && bytes[i] == 0x5B else { break }
            i += 1
            var words: [String] = []
            while i < count {
                skipWS()
                if i < count && bytes[i] == 0x5D {
                    i += 1
                    break
                }
                guard let word = parseString() else { return result }
                words.append(word)
                skipWS()
                if i < count && bytes[i] == 0x2C {
                    i += 1
                }
            }
            result.append((key, words))
            skipWS()
            if i < count && bytes[i] == 0x2C {
                i += 1
            }
        }
        return result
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

private func keyTaoSwipeHintIsSingleScalar(_ hint: String) -> Bool {
    guard !hint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
    var count = 0
    for scalar in hint.unicodeScalars {
        if scalar.value != 0xFE0E && scalar.value != 0xFE0F {
            count += 1
            if count > 1 { return false }
        }
    }
    return count == 1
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
    isBackspace: Bool = false,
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
        if isBackspace { return tap }
    case .down:
        if let command = key.swipeDown { return command }
        if isBackspace || !flickKeysEnabled { return tap }
    }
    if english, let command = key.asciiLongPress { return command }
    if let command = key.longPress { return command }
    if !isBackspace, let hint = key.hint, keyTaoSwipeHintIsSingleScalar(hint) { return input(hint) }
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

    func mutateEach(_ body: (inout Element) -> Void) {
        for index in items.indices {
            body(&items[index])
        }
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
    /// The marked typing code, so a commit can select it before replacing it.
    /// Empty when marked text belongs to backspace select-then-delete.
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

struct KeyTaoCandidateBarTwoLineLayout: Equatable {
    static let nominalBarHeight: CGFloat = 50
    static let nominalTopPadding: CGFloat = 2
    static let nominalPreeditHeight: CGFloat = 14
    static let nominalPreeditFontSize: CGFloat = 11
    static let nominalLineGap: CGFloat = 1
    static let nominalCandidateHeight: CGFloat = 30
    static let nominalBottomPadding: CGFloat = 3
    /// Upper bound for rendered CJK glyph line height relative to font point size
    /// (PingFang SC runs ~1.40x point size; Latin runs ~1.20x point size).
    static let cjkLineHeightFactor: CGFloat = 1.40
    static let preeditLineHeightFactor: CGFloat = 1.25

    let preeditTop: CGFloat
    let preeditHeight: CGFloat
    let preeditFontSize: CGFloat
    let candidateTop: CGFloat
    let candidateHeight: CGFloat
    let candidateFontSize: CGFloat
    let candidateLabelSize: CGFloat
    let candidateCommentSize: CGFloat
    let candidateMaxFontSize: CGFloat

    var preeditBottom: CGFloat { preeditTop + preeditHeight }
    var candidateBottom: CGFloat { candidateTop + candidateHeight }

    static func compute(
        barHeight: CGFloat,
        fontScale: CGFloat,
        baseCandidateSize: CGFloat = 18,
        baseLabelSize: CGFloat = 14,
        baseCommentSize: CGFloat = 12
    ) -> KeyTaoCandidateBarTwoLineLayout {
        let height = max(0, barHeight)
        let safeScale = fontScale.isFinite ? max(0.5, fontScale) : 1.0
        let shrink = min(1, height / nominalBarHeight)

        let topPadding: CGFloat
        let preeditHeight: CGFloat
        let preeditFontSize: CGFloat
        let lineGap: CGFloat
        let bottomPadding: CGFloat
        let candidateHeight: CGFloat

        if height <= nominalBarHeight {
            topPadding = nominalTopPadding * shrink
            preeditHeight = nominalPreeditHeight * shrink
            preeditFontSize = nominalPreeditFontSize * shrink
            lineGap = nominalLineGap * shrink
            bottomPadding = nominalBottomPadding * shrink
            candidateHeight = max(0, height - topPadding - preeditHeight - lineGap - bottomPadding)
        } else {
            let extra = height - nominalBarHeight
            topPadding = nominalTopPadding + min(2, extra * 0.1)
            bottomPadding = nominalBottomPadding + min(3, extra * 0.1)
            lineGap = nominalLineGap + min(2, extra * 0.1)
            preeditHeight = nominalPreeditHeight
            preeditFontSize = nominalPreeditFontSize
            candidateHeight = max(0, height - topPadding - preeditHeight - lineGap - bottomPadding)
        }

        // Leave minimal vertical breathing room while ensuring CJK glyphs never clip or overlap.
        let candidateMaxFontSize = candidateHeight / cjkLineHeightFactor
        let candidateFontSize = min(baseCandidateSize * shrink * safeScale, candidateMaxFontSize)
        let candidateLabelSize = min(baseLabelSize * shrink * safeScale, candidateMaxFontSize * 0.76)
        let candidateCommentSize = min(baseCommentSize * shrink * safeScale, candidateMaxFontSize * 0.76)

        return KeyTaoCandidateBarTwoLineLayout(
            preeditTop: topPadding,
            preeditHeight: preeditHeight,
            preeditFontSize: preeditFontSize,
            candidateTop: topPadding + preeditHeight + lineGap,
            candidateHeight: candidateHeight,
            candidateFontSize: candidateFontSize,
            candidateLabelSize: candidateLabelSize,
            candidateCommentSize: candidateCommentSize,
            candidateMaxFontSize: candidateMaxFontSize
        )
    }
}

struct KeyTaoVisiblePreedit: Equatable {
    let text: String
    /// Offset in Unicode scalars within `text` where the caret should be drawn,
    /// or `nil` when the caret is at the end (normal typing) or outside the visible slice.
    let caretScalarOffset: Int?
}

func keyTaoFitPreedit(
    _ preedit: String,
    cursor: Int,
    maxWidth: CGFloat,
    measure: (String) -> CGFloat
) -> KeyTaoVisiblePreedit {
    let scalarCount = preedit.unicodeScalars.count
    guard scalarCount > 0, maxWidth > 0 else {
        return KeyTaoVisiblePreedit(text: "", caretScalarOffset: nil)
    }
    let showCaret = cursor > 0 && cursor < scalarCount
    if measure(preedit) <= maxWidth {
        return KeyTaoVisiblePreedit(text: preedit, caretScalarOffset: showCaret ? cursor : nil)
    }
    let ellipsis = "…"
    guard measure(ellipsis) <= maxWidth else {
        return KeyTaoVisiblePreedit(text: "", caretScalarOffset: nil)
    }
    let characters = Array(preedit)
    var low = 1
    var high = characters.count
    var bestDrop = characters.count
    while low <= high {
        let mid = (low + high) / 2
        let candidate = ellipsis + String(characters[mid...])
        if measure(candidate) <= maxWidth {
            bestDrop = mid
            high = mid - 1
        } else {
            low = mid + 1
        }
    }
    let visible = ellipsis + String(characters[bestDrop...])
    let droppedScalars = String(characters[..<bestDrop]).unicodeScalars.count
    let caretOffset: Int?
    if showCaret && cursor >= droppedScalars {
        caretOffset = 1 + (cursor - droppedScalars)
    } else {
        caretOffset = nil
    }
    return KeyTaoVisiblePreedit(text: visible, caretScalarOffset: caretOffset)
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

    /// Same limit as `MIN_ACCENT_CONTRAST` on PC (`voice_bar.rs`): above it the AI
    /// mark keeps the theme colour instead of falling back to the text colour.
    public static let aiMarkMinContrast = 2.2

    public static func readableAccent(
        candidates: [KeyTaoRgba],
        over background: KeyTaoRgba,
        fallbackForeground: KeyTaoRgba,
        minRatio: Double = 3.0
    ) -> KeyTaoRgba {
        let opaqueBg = background.withAlpha(255)
        for candidate in candidates where candidate.alpha > 0 {
            let opaque = candidate.withAlpha(255)
            if contrastRatio(opaque, opaqueBg) >= minRatio {
                return opaque
            }
        }
        return readableForeground(preferred: fallbackForeground, over: opaqueBg, minRatio: 4.5)
    }

    public static func deepened(_ color: KeyTaoRgba, factor: Double) -> KeyTaoRgba {
        let scale = max(0, min(1, 1 - factor))
        return KeyTaoRgba(
            red: Int((Double(color.red) * scale).rounded()),
            green: Int((Double(color.green) * scale).rounded()),
            blue: Int((Double(color.blue) * scale).rounded()),
            alpha: color.alpha
        )
    }

    public static func toolbarButtonForeground(
        foreground: KeyTaoRgba,
        selectedForeground: KeyTaoRgba,
        buttonBackground: KeyTaoRgba,
        activeBackground: KeyTaoRgba,
        selectedBackground: KeyTaoRgba,
        pressedBackground: KeyTaoRgba,
        barBackground: KeyTaoRgba,
        pressed: Bool,
        active: Bool = true,
        selected: Bool = false,
        glass: Bool = false
    ) -> KeyTaoRgba {
        if selected && !pressed {
            let surface = glass
                ? compositeOver(KeyTaoRgba(red: 0, green: 0, blue: 0, alpha: 26), background: barBackground)
                : compositeOver(deepened(selectedBackground, factor: 0.11), background: barBackground)
            return readableForeground(
                preferred: selectedForeground,
                over: surface,
                fallbacks: [foreground],
                minRatio: 4.5
            )
        }
        if !pressed { return foreground }
        let idleBackground = active ? activeBackground : buttonBackground
        if pressedBackground == idleBackground && !selected {
            return foreground
        }
        let surface: KeyTaoRgba
        if glass {
            let tint = pressedBackground.withAlpha(Int((Double(pressedBackground.alpha) * 0.32).rounded()))
            let tinted = compositeOver(tint, background: barBackground)
            surface = compositeOver(KeyTaoRgba(red: 0, green: 0, blue: 0, alpha: 46), background: tinted)
        } else {
            surface = compositeOver(deepened(pressedBackground, factor: 0.14), background: barBackground)
        }
        let prefersSelected = selected || pressedBackground == selectedBackground
        let preferred = prefersSelected ? selectedForeground : foreground
        let fallback = prefersSelected ? foreground : selectedForeground
        return readableForeground(
            preferred: preferred,
            over: surface,
            fallbacks: [fallback],
            minRatio: 4.5
        )
    }
}

public func keyTaoKeyHintInset(cornerRadius: CGFloat, keyWidth: CGFloat) -> CGPoint {
    let extra = max(0, min(cornerRadius, keyWidth / 2) - 8)
    return CGPoint(x: 5 + extra * 0.45, y: 3 + extra * 0.18)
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

struct KeyTaoClipboardSuggestionItem: Equatable {
    let id: String
    let key: String
    let text: String
    let preview: String
    let copiedAt: TimeInterval

    init(key: String, text: String, copiedAt: TimeInterval, preview: String? = nil) {
        self.key = key
        self.text = text
        self.preview = preview ?? keyTaoBuildClipboardPreview(text)
        self.copiedAt = copiedAt
        self.id = "\(KeyTaoClipboardSuggestionTracker.fingerprint(key))@\(Int((copiedAt * 1000).rounded()))"
    }
}

struct KeyTaoClipboardChipSurface: Equatable {
    let fill: KeyTaoRgba
    let borderColor: KeyTaoRgba
    let borderWidth: CGFloat
    let cornerRadius: CGFloat
    let foreground: KeyTaoRgba
    let compositedFill: KeyTaoRgba
}

/// Resolves a guaranteed-visible surface for clipboard suggestion chips.
/// When the theme's toolbar button surface is transparent, falls back to the
/// theme's key surface (with its border), then space-key surface (`blank`),
/// and finally a readable translucent scrim.
func keyTaoResolveClipboardChipSurface(
    toolbarButtonBg: KeyTaoRgba,
    toolbarButtonBorder: KeyTaoRgba,
    toolbarButtonBorderWidth: CGFloat,
    toolbarPressedBg: KeyTaoRgba,
    toolbarActiveBorder: KeyTaoRgba,
    toolbarCornerRadius: CGFloat,
    toolbarForeground: KeyTaoRgba,
    toolbarSelectedForeground: KeyTaoRgba,
    keyBg: KeyTaoRgba,
    keyPressedBg: KeyTaoRgba,
    keyBorder: KeyTaoRgba,
    keyBorderWidth: CGFloat,
    keyCornerRadius: CGFloat,
    keyForeground: KeyTaoRgba,
    spaceKeyBg: KeyTaoRgba,
    spaceKeyPressedBg: KeyTaoRgba,
    spaceKeyBorder: KeyTaoRgba,
    spaceKeyBorderWidth: CGFloat,
    barBackground: KeyTaoRgba,
    pressed: Bool
) -> KeyTaoClipboardChipSurface {
    let idleBg: KeyTaoRgba
    let activeBg: KeyTaoRgba
    let border: KeyTaoRgba
    let borderWidth: CGFloat
    let cornerRadius: CGFloat
    if toolbarButtonBg.alpha > 0 {
        idleBg = toolbarButtonBg
        activeBg = toolbarPressedBg.alpha > 0
            ? KeyTaoColorMath.deepened(toolbarPressedBg, factor: 0.14)
            : KeyTaoColorMath.deepened(toolbarButtonBg, factor: 0.14)
        border = (pressed && toolbarActiveBorder.alpha > 0) ? toolbarActiveBorder : toolbarButtonBorder
        borderWidth = toolbarButtonBorderWidth
        cornerRadius = toolbarCornerRadius
    } else if keyBg.alpha > 0 {
        idleBg = keyBg
        if keyPressedBg.alpha > 0 {
            activeBg = KeyTaoColorMath.deepened(keyPressedBg, factor: 0.08)
        } else if toolbarPressedBg.alpha > 0 {
            activeBg = KeyTaoColorMath.deepened(toolbarPressedBg, factor: 0.14)
        } else {
            activeBg = KeyTaoColorMath.deepened(keyBg, factor: 0.12)
        }
        border = keyBorder
        borderWidth = keyBorderWidth
        cornerRadius = toolbarCornerRadius > 0 ? toolbarCornerRadius : keyCornerRadius
    } else if spaceKeyBg.alpha > 0 {
        idleBg = spaceKeyBg
        if spaceKeyPressedBg.alpha > 0 {
            activeBg = KeyTaoColorMath.deepened(spaceKeyPressedBg, factor: 0.08)
        } else if toolbarPressedBg.alpha > 0 {
            activeBg = KeyTaoColorMath.deepened(toolbarPressedBg, factor: 0.14)
        } else {
            activeBg = KeyTaoColorMath.deepened(spaceKeyBg, factor: 0.12)
        }
        border = spaceKeyBorder
        borderWidth = spaceKeyBorderWidth
        cornerRadius = toolbarCornerRadius > 0 ? toolbarCornerRadius : keyCornerRadius
    } else {
        idleBg = toolbarPressedBg.alpha > 0 ? toolbarPressedBg : toolbarForeground.withAlpha(28)
        activeBg = KeyTaoColorMath.deepened(idleBg, factor: 0.14)
        border = toolbarForeground.withAlpha(36)
        borderWidth = 1
        cornerRadius = toolbarCornerRadius > 0 ? toolbarCornerRadius : keyCornerRadius
    }
    let fill = pressed ? activeBg : idleBg
    let composited = KeyTaoColorMath.compositeOver(fill, background: barBackground)
    let fg = KeyTaoColorMath.readableForeground(
        preferred: toolbarForeground,
        over: composited,
        fallbacks: [keyForeground, toolbarSelectedForeground],
        minRatio: 4.5
    )
    return KeyTaoClipboardChipSurface(
        fill: fill,
        borderColor: border,
        borderWidth: borderWidth,
        cornerRadius: cornerRadius,
        foreground: fg,
        compositedFill: composited
    )
}

func keyTaoClipRectToViewport(
    _ rect: CGRect,
    viewport: CGRect,
    minVisible: CGFloat = 1
) -> CGRect? {
    let clipped = rect.intersection(viewport)
    guard !clipped.isNull, clipped.width > minVisible, clipped.height > minVisible else {
        return nil
    }
    return clipped
}

func keyTaoNextClipboardSuggestionScrollOffset(
    current: CGFloat,
    maxScroll: CGFloat,
    viewportWidth: CGFloat,
    minStep: CGFloat = 44,
    forward: Bool
) -> CGFloat {
    guard maxScroll > 0 else { return 0 }
    let step = max(minStep, viewportWidth - 24)
    let delta = forward ? step : -step
    return max(0, min(maxScroll, current + delta))
}

func keyTaoFormatClipboardRelativeTime(
    timestamp: TimeInterval,
    now: TimeInterval,
    calendar: Calendar = .current
) -> String {
    guard timestamp > 0 else { return "" }
    let diff = now - timestamp
    guard diff >= -5 else { return "" }
    if diff < 60 { return "刚刚" }
    if diff < 3600 { return "\(Int(diff / 60)) 分钟前" }
    let nowDate = Date(timeIntervalSince1970: now)
    let tsDate = Date(timeIntervalSince1970: timestamp)
    if calendar.isDate(tsDate, inSameDayAs: nowDate) {
        return "\(max(1, Int(diff / 3600))) 小时前"
    }
    if let yesterday = calendar.date(byAdding: .day, value: -1, to: nowDate),
       calendar.isDate(tsDate, inSameDayAs: yesterday) {
        return "昨天"
    }
    let nowYear = calendar.component(.year, from: nowDate)
    let tsComponents = calendar.dateComponents([.year, .month, .day], from: tsDate)
    let month = tsComponents.month ?? 1
    let day = tsComponents.day ?? 1
    if tsComponents.year == nowYear {
        return "\(month)月\(day)日"
    }
    return "\(tsComponents.year ?? nowYear)/\(month)/\(day)"
}

/// Ensures a tap on the clipboard suggestion strip never activates a chip that
/// just slid under the finger due to expiry, live insertion, or removal.
struct KeyTaoClipboardSuggestionTouchGuard: Equatable {
    let shiftLockoutSec: TimeInterval
    private(set) var pressedChipID: String?
    private(set) var pressedChipMinX: CGFloat = 0
    private(set) var lastShiftTime: TimeInterval = -1000

    init(shiftLockoutSec: TimeInterval = 0.24) {
        self.shiftLockoutSec = shiftLockoutSec
    }

    mutating func recordShift(now: TimeInterval) {
        lastShiftTime = now
        pressedChipID = nil
    }

    mutating func invalidatePress() {
        pressedChipID = nil
    }

    /// Handles touch cancellation. Invalidates any active press and returns
    /// `true` when a deferred expiry prune must execute immediately.
    mutating func onTouchCancelled(prunePending: Bool) -> Bool {
        invalidatePress()
        return prunePending
    }

    mutating func beginPress(chipID: String, chipMinX: CGFloat, now: TimeInterval) -> Bool {
        let elapsed = now - lastShiftTime
        if elapsed >= 0 && elapsed < shiftLockoutSec {
            pressedChipID = nil
            return false
        }
        pressedChipID = chipID
        pressedChipMinX = chipMinX
        return true
    }

    mutating func canActivate(chipID: String, currentChipMinX: CGFloat, tolerance: CGFloat = 2) -> Bool {
        let ok = pressedChipID == chipID && abs(currentChipMinX - pressedChipMinX) <= tolerance
        pressedChipID = nil
        return ok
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
    private(set) var consumedIDs: [String] = []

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

    func eligibleOffers(
        from records: [KeyTaoClipboardRecord],
        now: TimeInterval,
        timeoutSec: Int,
        enabled: Bool,
        maxCount: Int = 5
    ) -> [KeyTaoClipboardSuggestionItem] {
        guard enabled, maxCount > 0 else { return [] }
        let window = TimeInterval(max(5, min(120, timeoutSec)))
        let consumedSet = Set(consumedIDs)
        let eligible = records.compactMap { record -> KeyTaoClipboardSuggestionItem? in
            guard let text = record.text,
                  !record.preview.isEmpty,
                  record.timestamp > 0 else { return nil }
            let elapsed = now - record.timestamp
            guard elapsed >= 0, elapsed < window else { return nil }
            let item = KeyTaoClipboardSuggestionItem(
                key: record.key,
                text: text,
                copiedAt: record.timestamp,
                preview: record.preview
            )
            guard !consumedSet.contains(item.id) else { return nil }
            return item
        }
        return Array(eligible.sorted { $0.copiedAt > $1.copiedAt }.prefix(maxCount))
    }

    mutating func markConsumed(_ items: [KeyTaoClipboardSuggestionItem]) {
        for item in items {
            if !consumedIDs.contains(item.id) {
                consumedIDs.append(item.id)
            }
        }
        if consumedIDs.count > 64 {
            consumedIDs.removeFirst(consumedIDs.count - 64)
        }
        if let observed,
           items.contains(where: { Self.fingerprint($0.text) == observed.fingerprint }) {
            offered = observed
        }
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
        if let storedConsumed = defaults.stringArray(forKey: "clipboardSuggestionConsumedIDs") {
            consumedIDs = Array(storedConsumed.suffix(64))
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
        defaults.set(Array(consumedIDs.suffix(64)), forKey: "clipboardSuggestionConsumedIDs")
    }
}

/// Gates pasteboard content reads behind `UIPasteboard.general.changeCount`
/// (persisted in App Group `UserDefaults`) and tracks bounded deleted-content
/// fingerprints so periodic polling, extension reloads, and controller
/// recreations never re-read an unchanged pasteboard or resurrect deleted items.
struct KeyTaoClipboardChangeMonitor: Equatable {
    static let maxDeletedFingerprints = 64
    private static let observedKey = "clipboardMonitorLastObservedChangeCount"
    private static let suppressedKey = "clipboardMonitorSuppressedChangeCount"
    private static let deletedKey = "clipboardMonitorDeletedFingerprints"

    private(set) var lastObservedChangeCount: Int?
    private(set) var suppressedChangeCount: Int?
    private(set) var deletedFingerprints: [String] = []

    static func textFingerprint(_ text: String) -> String {
        "t:\(KeyTaoClipboardSuggestionTracker.fingerprint(text))"
    }

    static func mediaFingerprint(digest: String) -> String {
        "m:\(digest)"
    }

    static func mediaDigest(fromKey key: String) -> String? {
        guard key.hasPrefix("media:") else { return nil }
        let rest = key.dropFirst("media:".count)
        let digest = rest.prefix(while: { $0 != "." })
        guard !digest.isEmpty else { return nil }
        return String(digest)
    }

    func shouldPoll(
        visible: Bool,
        hasFullAccess: Bool,
        configLoaded: Bool,
        access: KeyTaoClipboardAccessPolicy
    ) -> Bool {
        visible && hasFullAccess && configLoaded && access.canRecord
    }

    mutating func beginReadIfChanged(
        changeCount: Int,
        visible: Bool,
        hasFullAccess: Bool,
        configLoaded: Bool,
        access: KeyTaoClipboardAccessPolicy
    ) -> Bool {
        guard shouldPoll(
            visible: visible,
            hasFullAccess: hasFullAccess,
            configLoaded: configLoaded,
            access: access
        ) else {
            return false
        }
        if suppressedChangeCount == changeCount {
            lastObservedChangeCount = changeCount
            return false
        }
        if lastObservedChangeCount == changeCount {
            return false
        }
        // A higher count is a new copy, also of text that was deleted before. The
        // count starts again after a reboot, then the deleted marks still apply.
        if let last = lastObservedChangeCount, changeCount > last {
            deletedFingerprints.removeAll()
        }
        suppressedChangeCount = nil
        lastObservedChangeCount = changeCount
        return true
    }

    mutating func suppress(changeCount: Int) {
        suppressedChangeCount = changeCount
        lastObservedChangeCount = changeCount
    }

    mutating func markObserved(changeCount: Int) {
        lastObservedChangeCount = changeCount
    }

    mutating func rewindIfMatching(changeCount: Int) {
        if lastObservedChangeCount == changeCount && suppressedChangeCount != changeCount {
            lastObservedChangeCount = nil
        }
    }

    @discardableResult
    mutating func markDeleted(fingerprint: String) -> Bool {
        guard !fingerprint.isEmpty else { return false }
        let existed = deletedFingerprints.contains(fingerprint)
        deletedFingerprints.removeAll { $0 == fingerprint }
        deletedFingerprints.append(fingerprint)
        if deletedFingerprints.count > Self.maxDeletedFingerprints {
            deletedFingerprints.removeFirst(deletedFingerprints.count - Self.maxDeletedFingerprints)
        }
        return !existed
    }

    @discardableResult
    mutating func markDeleted(fingerprints: [String]) -> Bool {
        var changed = false
        for fp in fingerprints where markDeleted(fingerprint: fp) {
            changed = true
        }
        return changed
    }

    func isDeleted(fingerprint: String) -> Bool {
        deletedFingerprints.contains(fingerprint)
    }

    @discardableResult
    mutating func clearDeletedFingerprints() -> Bool {
        guard !deletedFingerprints.isEmpty else { return false }
        deletedFingerprints.removeAll()
        return true
    }

    mutating func load(from defaults: UserDefaults?) {
        guard let defaults else { return }
        if defaults.object(forKey: Self.observedKey) != nil {
            lastObservedChangeCount = defaults.integer(forKey: Self.observedKey)
        }
        if defaults.object(forKey: Self.suppressedKey) != nil {
            suppressedChangeCount = defaults.integer(forKey: Self.suppressedKey)
        }
        if let stored = defaults.stringArray(forKey: Self.deletedKey) {
            deletedFingerprints = Array(stored.filter { !$0.isEmpty }.suffix(Self.maxDeletedFingerprints))
        }
    }

    func save(to defaults: UserDefaults?) {
        guard let defaults else { return }
        if let lastObservedChangeCount {
            defaults.set(lastObservedChangeCount, forKey: Self.observedKey)
        } else {
            defaults.removeObject(forKey: Self.observedKey)
        }
        if let suppressedChangeCount {
            defaults.set(suppressedChangeCount, forKey: Self.suppressedKey)
        } else {
            defaults.removeObject(forKey: Self.suppressedKey)
        }
        defaults.set(Array(deletedFingerprints.suffix(Self.maxDeletedFingerprints)), forKey: Self.deletedKey)
    }
}

enum KeyTaoPasteboardTextReadResult: Equatable {
    case text(String)
    case empty
    case denied
}

struct KeyTaoPlannedPasteboardTexts: Equatable {
    struct Entry: Equatable {
        let index: Int
        let text: String
    }
    let entries: [Entry]
    let mediaItems: [KeyTaoClipboardPasteboardPlan.PlannedItem]
    let denied: Bool
}

/// Reads planned text items in order, aborting immediately on the first paste
/// denial so iOS never shows repeated paste prompts for remaining items.
func keyTaoReadPlannedPasteboardItems(
    plan: KeyTaoClipboardPasteboardPlan,
    maxTextBytes: Int = KeyTaoClipboardHistory.maxTextBytes,
    canContinue: () -> Bool = { true },
    readText: (_ typeIdentifier: String, _ index: Int) -> KeyTaoPasteboardTextReadResult
) -> KeyTaoPlannedPasteboardTexts? {
    var entries: [KeyTaoPlannedPasteboardTexts.Entry] = []
    var mediaItems: [KeyTaoClipboardPasteboardPlan.PlannedItem] = []
    for planned in plan.items {
        guard canContinue() else { return nil }
        switch planned.kind {
        case .text(let typeIdentifier):
            switch readText(typeIdentifier, planned.index) {
            case .text(let text):
                if text.utf8.count <= maxTextBytes {
                    entries.append(.init(index: planned.index, text: text))
                }
            case .empty:
                break
            case .denied:
                return KeyTaoPlannedPasteboardTexts(entries: entries, mediaItems: [], denied: true)
            }
        case .media:
            mediaItems.append(planned)
        }
    }
    return KeyTaoPlannedPasteboardTexts(entries: entries, mediaItems: mediaItems, denied: false)
}

/// Plans per-item pasteboard extraction from UTI metadata alone (without loading
/// any payload bytes) so multi-item copies can record all texts and pictures
/// within limits while holding at most one picture in memory at a time.
struct KeyTaoClipboardPasteboardPlan: Equatable {
    enum ItemKind: Equatable {
        case text(typeIdentifier: String)
        case media(typeIdentifier: String, mime: String, fileExtension: String)
    }

    struct PlannedItem: Equatable {
        let index: Int
        let kind: ItemKind
    }

    let items: [PlannedItem]

    static let maxItemsPerPaste = 50

    /// Compressed image UTIs come before uncompressed TIFF/BMP so we stay well
    /// inside the iOS keyboard extension's ~60 MB memory ceiling.
    static let preferredImageTypes: [(uti: String, mime: String, ext: String)] = [
        ("public.heic", "image/heic", "heic"),
        ("public.jpeg", "image/jpeg", "jpg"),
        ("public.png", "image/png", "png"),
        ("org.webmproject.webp", "image/webp", "webp"),
        ("com.compuserve.gif", "image/gif", "gif"),
        ("public.tiff", "image/tiff", "tiff"),
        ("com.microsoft.bmp", "image/bmp", "bmp"),
    ]

    static let preferredTextTypes: [String] = [
        "public.utf8-plain-text",
        "public.utf16-external-plain-text",
        "public.utf16-plain-text",
        "public.plain-text",
        "public.text",
    ]

    static func build(
        itemTypes: [[String]],
        historyLimit: Int,
        mediaLimit: Int = KeyTaoClipboardHistory.maxMediaCount,
        fallbackMedia: ((String) -> (mime: String, ext: String)?)? = nil
    ) -> KeyTaoClipboardPasteboardPlan {
        let maxTotal = min(max(1, historyLimit), maxItemsPerPaste)
        let maxMedia = max(0, min(mediaLimit, maxTotal))
        var planned: [PlannedItem] = []
        var mediaCount = 0

        for (index, rawTypes) in itemTypes.prefix(maxTotal).enumerated() {
            let typeSet = Set(rawTypes)
            if let image = preferredImageTypes.first(where: { typeSet.contains($0.uti) }) {
                if mediaCount < maxMedia {
                    planned.append(PlannedItem(
                        index: index,
                        kind: .media(typeIdentifier: image.uti, mime: image.mime, fileExtension: image.ext)
                    ))
                    mediaCount += 1
                }
                continue
            }
            if let fallbackMedia,
               let customImage = rawTypes.compactMap({ uti -> (String, String, String)? in
                   guard let info = fallbackMedia(uti), info.mime.hasPrefix("image/") else { return nil }
                   return (uti, info.mime, info.ext)
               }).first {
                if mediaCount < maxMedia {
                    planned.append(PlannedItem(
                        index: index,
                        kind: .media(typeIdentifier: customImage.0, mime: customImage.1, fileExtension: customImage.2)
                    ))
                    mediaCount += 1
                }
                continue
            }
            if let textUTI = preferredTextTypes.first(where: { typeSet.contains($0) }) {
                planned.append(PlannedItem(index: index, kind: .text(typeIdentifier: textUTI)))
                continue
            }
            if let fallbackMedia,
               let dataItem = rawTypes.compactMap({ uti -> (String, String, String)? in
                   guard let info = fallbackMedia(uti) else { return nil }
                   return (uti, info.mime, info.ext)
               }).first {
                if mediaCount < maxMedia {
                    planned.append(PlannedItem(
                        index: index,
                        kind: .media(typeIdentifier: dataItem.0, mime: dataItem.1, fileExtension: dataItem.2)
                    ))
                    mediaCount += 1
                }
            }
        }
        return KeyTaoClipboardPasteboardPlan(items: planned)
    }

    static func itemTimestamp(baseTimestamp: TimeInterval, index: Int) -> TimeInterval {
        baseTimestamp - Double(index) * 0.0001
    }
}

enum KeyTaoInputModeSwitchOverlayPolicy {
    struct Placement: Equatable {
        let isHidden: Bool
        let frame: CGRect?
    }

    static func resolve(
        needsInputModeSwitchKey: Bool,
        globeKeyFrameInHost: CGRect?
    ) -> Placement {
        guard needsInputModeSwitchKey,
              let frame = globeKeyFrameInHost,
              !frame.isNull, !frame.isEmpty else {
            return Placement(isHidden: true, frame: nil)
        }
        return Placement(isHidden: false, frame: frame)
    }

    static func needsUpdate(
        currentHidden: Bool,
        currentFrame: CGRect,
        isTopmost: Bool,
        target: Placement
    ) -> Bool {
        if target.isHidden {
            return !currentHidden
        }
        guard let targetFrame = target.frame else { return !currentHidden }
        return currentHidden || currentFrame != targetFrame || !isTopmost
    }
}

/// Tracks the union of rects painted in `FeedbackOverlayView` so every transition
/// invalidates only the union of the previous and current bubble/panel rects and
/// guarantees the last frame after release is cleaned before the next press appears.
struct KeyTaoFeedbackOverlayDirtyState: Equatable {
    struct Transition: Equatable {
        let isHidden: Bool
        let dirtyRect: CGRect?
    }

    private(set) var paintedRect: CGRect?

    mutating func sync(currentRect: CGRect?) -> Transition {
        let normalized = currentRect.flatMap { $0.isNull || $0.isEmpty ? nil : $0 }
        switch (paintedRect, normalized) {
        case (nil, nil):
            return Transition(isHidden: true, dirtyRect: nil)
        case let (nil, current?):
            paintedRect = current
            return Transition(isHidden: false, dirtyRect: current)
        case let (previous?, nil):
            // Keep `previous` pending until `didDraw(rect:)` confirms the backing
            // store was cleared, because a hidden UIView skips draw(_:).
            return Transition(isHidden: true, dirtyRect: previous)
        case let (previous?, current?):
            let dirty = previous.union(current)
            paintedRect = current
            return Transition(isHidden: false, dirtyRect: dirty)
        }
    }

    mutating func didDraw(rect: CGRect, currentRect: CGRect?) {
        let normalizedCurrent = currentRect.flatMap { $0.isNull || $0.isEmpty ? nil : $0 }
        if let normalizedCurrent {
            paintedRect = normalizedCurrent
        } else if let previous = paintedRect, rect.contains(previous) {
            paintedRect = nil
        }
    }

    mutating func reset() {
        paintedRect = nil
    }
}
