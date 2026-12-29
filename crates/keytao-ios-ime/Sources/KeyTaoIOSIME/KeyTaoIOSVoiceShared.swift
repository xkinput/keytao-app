import Foundation
import Darwin

// Voice input between the keyboard and the App, compiled into both targets.
// The keyboard sends commands, the App records, recognizes and publishes one state.

enum KeyTaoVoiceConstants {
    static let folderName = "voice"
    static let stateFileName = "state.json"
    static let commandFileName = "command.json"
    static let bindingFileName = "binding.json"
    static let claimsFileName = "claims.json"
    static let claimsLockFileName = "claims.lock"
    static let levelFileName = "level.bin"
    static let liveLevelMaxAgeSeconds: TimeInterval = 0.5

    /// `UserDefaults` of the App Group. A missing value means on.
    static let enabledKey = "voiceInputEnabled"
    /// Host and path of `keytao://ime/dictate?id=<dictationId>`.
    static let dictatePath = "/dictate"

    static let heartbeatFreshnessSeconds: TimeInterval = 2.0
    static let heartbeatIntervalSeconds: TimeInterval = 0.8
    static let warmSessionSeconds: TimeInterval = 300
    static let recognizerIdleSeconds: TimeInterval = 60
    static let pauseAfterSpeechMs: UInt32 = 2000
    static let noSpeechSeconds: TimeInterval = 6
    static let maxDictationSeconds: TimeInterval = 300
    static let maxUnclaimedFinishAgeSeconds: TimeInterval = 120

    static func stateNotification(group: String) -> String { group + ".voice.state" }
    static func commandNotification(group: String) -> String { group + ".voice.command" }
}

enum KeyTaoVoicePhase: String, Codable, Equatable {
    case idle
    case listening
    case finished
    case cancelled
    case interrupted
    case needsApp
}

struct KeyTaoVoiceState: Codable, Equatable {
    var seq: UInt64
    var dictationId: String
    var phase: KeyTaoVoicePhase
    var fixed: String
    var open: String
    var level: Float
    var heard: Bool
    var silenceMs: UInt32
    var sessionAlive: Bool
    var audioReady: Bool
    var heartbeat: Double
    var updatedAt: Double
    var warmExpiresAt: Double?
    var reason: String?

    enum CodingKeys: String, CodingKey {
        case seq
        case dictationId
        case phase
        case fixed
        case open
        case level
        case heard
        case silenceMs
        case sessionAlive
        case audioReady
        case heartbeat
        case updatedAt
        case warmExpiresAt
        case reason
    }

    init(
        seq: UInt64,
        dictationId: String,
        phase: KeyTaoVoicePhase,
        fixed: String = "",
        open: String = "",
        level: Float = 0,
        heard: Bool = false,
        silenceMs: UInt32 = 0,
        sessionAlive: Bool = false,
        audioReady: Bool = false,
        heartbeat: Double = 0,
        updatedAt: Double = Date().timeIntervalSince1970,
        warmExpiresAt: Double? = nil,
        reason: String? = nil
    ) {
        self.seq = seq
        self.dictationId = dictationId
        self.phase = phase
        self.fixed = fixed
        self.open = open
        self.level = level
        self.heard = heard
        self.silenceMs = silenceMs
        self.sessionAlive = sessionAlive
        self.audioReady = audioReady
        self.heartbeat = heartbeat
        self.updatedAt = updatedAt
        self.warmExpiresAt = warmExpiresAt
        self.reason = reason
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        seq = try container.decode(UInt64.self, forKey: .seq)
        dictationId = try container.decode(String.self, forKey: .dictationId)
        phase = try container.decode(KeyTaoVoicePhase.self, forKey: .phase)
        fixed = try container.decode(String.self, forKey: .fixed)
        open = try container.decode(String.self, forKey: .open)
        level = try container.decode(Float.self, forKey: .level)
        heard = try container.decode(Bool.self, forKey: .heard)
        silenceMs = try container.decode(UInt32.self, forKey: .silenceMs)
        sessionAlive = try container.decode(Bool.self, forKey: .sessionAlive)
        audioReady = try container.decodeIfPresent(Bool.self, forKey: .audioReady) ?? false
        heartbeat = try container.decode(Double.self, forKey: .heartbeat)
        updatedAt = try container.decode(Double.self, forKey: .updatedAt)
        warmExpiresAt = try container.decodeIfPresent(Double.self, forKey: .warmExpiresAt)
        reason = try container.decodeIfPresent(String.self, forKey: .reason)
    }

    var combinedText: String {
        fixed + open
    }

    func isSessionFresh(now: Double) -> Bool {
        guard sessionAlive, heartbeat > 0 else { return false }
        let age = now - heartbeat
        return age >= -2.0 && age < KeyTaoVoiceConstants.heartbeatFreshnessSeconds
    }
}

enum KeyTaoVoiceCommandKind: String, Codable, Equatable {
    case start
    case finish
    case cancel
}

struct KeyTaoVoiceCommand: Codable, Equatable {
    var seq: UInt64
    var kind: KeyTaoVoiceCommandKind
    var dictationId: String
    var requestedAt: Double
    var keyboardInstanceId: String
    var noJump: Bool
    /// Only with `start`: the installed model, read by the keyboard through core.
    var modelPath: String?
    var modelVersion: String?

    init(
        seq: UInt64,
        kind: KeyTaoVoiceCommandKind,
        dictationId: String,
        requestedAt: Double,
        keyboardInstanceId: String,
        noJump: Bool,
        modelPath: String? = nil,
        modelVersion: String? = nil
    ) {
        self.seq = seq
        self.kind = kind
        self.dictationId = dictationId
        self.requestedAt = requestedAt
        self.keyboardInstanceId = keyboardInstanceId
        self.noJump = noJump
        self.modelPath = modelPath
        self.modelVersion = modelVersion
    }
}

struct KeyTaoVoiceBinding: Codable, Equatable {
    var dictationId: String
    var document: String?
    var writtenAt: Double

    enum CodingKeys: String, CodingKey {
        case dictationId
        case document
        case writtenAt
    }

    init(dictationId: String, document: String?, writtenAt: Double) {
        self.dictationId = dictationId
        self.document = document
        self.writtenAt = writtenAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        dictationId = try container.decode(String.self, forKey: .dictationId)
        document = try container.decodeIfPresent(String.self, forKey: .document)
        writtenAt = try container.decode(Double.self, forKey: .writtenAt)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(dictationId, forKey: .dictationId)
        try container.encode(document, forKey: .document)
        try container.encode(writtenAt, forKey: .writtenAt)
    }
}

/// Speech reaches only a few percent of the full amplitude, so bars and rings follow decibels:
/// -50 dB..-10 dB become `0...1`, the same range on every platform.
func keyTaoVoiceDisplayLevel(rms: Float) -> Float {
    guard rms.isFinite, rms > 0 else { return 0 }
    return min(1, max(0, (20 * log10(rms) + 50) / 40))
}

final class KeyTaoVoiceStore {
    private static let levelMagic: UInt32 = 0x4B54_4C56 // "KTLV"

    let baseURL: URL
    private let inProcessLock = NSLock()
    private let levelLock = NSLock()
    private var levelWriteFd: Int32 = -1
    private var levelWriteDictationHash: UInt64 = 0
    private var levelReadFd: Int32 = -1
    private var levelReadDictationHash: UInt64 = 0
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(baseURL: URL) {
        self.baseURL = baseURL
        try? FileManager.default.createDirectory(
            at: baseURL,
            withIntermediateDirectories: true,
            attributes: Self.protectionAttributes
        )
        Self.ensureUnlockedAfterFirstAuthProtection(at: baseURL)
        if !FileManager.default.fileExists(atPath: levelURL.path) {
            try? Data(repeating: 0, count: 24).write(to: levelURL, options: Self.createLiveLevelOptions)
        }
        for fileURL in [stateURL, commandURL, bindingURL, claimsURL, claimsLockURL, levelURL] {
            Self.ensureUnlockedAfterFirstAuthProtection(at: fileURL)
        }
    }

    deinit {
        if levelWriteFd >= 0 { close(levelWriteFd) }
        if levelReadFd >= 0 { close(levelReadFd) }
    }

    var stateURL: URL { baseURL.appendingPathComponent(KeyTaoVoiceConstants.stateFileName) }
    var commandURL: URL { baseURL.appendingPathComponent(KeyTaoVoiceConstants.commandFileName) }
    var bindingURL: URL { baseURL.appendingPathComponent(KeyTaoVoiceConstants.bindingFileName) }
    var claimsURL: URL { baseURL.appendingPathComponent(KeyTaoVoiceConstants.claimsFileName) }
    var claimsLockURL: URL { baseURL.appendingPathComponent(KeyTaoVoiceConstants.claimsLockFileName) }
    var levelURL: URL { baseURL.appendingPathComponent(KeyTaoVoiceConstants.levelFileName) }

    func resetLiveLevelWriter() {
        levelLock.lock()
        if levelWriteFd >= 0 {
            close(levelWriteFd)
            levelWriteFd = -1
        }
        levelWriteDictationHash = 0
        levelLock.unlock()
    }

    func resetLiveLevelReader() {
        levelLock.lock()
        if levelReadFd >= 0 {
            close(levelReadFd)
            levelReadFd = -1
        }
        levelReadDictationHash = 0
        levelLock.unlock()
    }

    private func openLevelFileForWriteLocked() -> Int32 {
        if !FileManager.default.fileExists(atPath: levelURL.path) {
            try? Data(repeating: 0, count: 24).write(to: levelURL, options: Self.createLiveLevelOptions)
        }
        var fd = open(levelURL.path, O_RDWR)
        if fd < 0 {
            try? Data(repeating: 0, count: 24).write(to: levelURL, options: Self.createLiveLevelOptions)
            fd = open(levelURL.path, O_RDWR)
        }
        return fd
    }

    /// Writes a 24-byte RMS level sample in place (`pwrite`, no JSON or temp rename)
    /// so the keyboard extension can sample 30-60 Hz voice levels without rewriting `state.json`.
    func writeLiveLevel(dictationId: String, level: Float, now: Double) {
        let clamped = level.isFinite ? min(1, max(0, level)) : 0
        let hash = Self.fnv1a64(dictationId)
        var buf = [UInt8](repeating: 0, count: 24)
        Self.putUInt32LE(Self.levelMagic, into: &buf, at: 0)
        Self.putUInt32LE(clamped.bitPattern, into: &buf, at: 4)
        Self.putUInt64LE(now.bitPattern, into: &buf, at: 8)
        Self.putUInt64LE(hash, into: &buf, at: 16)

        levelLock.lock()
        defer { levelLock.unlock() }
        if levelWriteFd >= 0 && levelWriteDictationHash != hash {
            close(levelWriteFd)
            levelWriteFd = -1
        }
        if levelWriteFd < 0 {
            let fd = openLevelFileForWriteLocked()
            guard fd >= 0 else { return }
            levelWriteFd = fd
            levelWriteDictationHash = hash
        }
        let n = buf.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return pwrite(levelWriteFd, base, 24, 0)
        }
        if n != 24 {
            close(levelWriteFd)
            levelWriteFd = -1
            levelWriteDictationHash = 0
        }
    }

    func clearLiveLevel() {
        let zeros = [UInt8](repeating: 0, count: 24)
        levelLock.lock()
        defer { levelLock.unlock() }
        if levelWriteFd < 0 {
            levelWriteFd = openLevelFileForWriteLocked()
        }
        if levelWriteFd >= 0 {
            zeros.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    _ = pwrite(levelWriteFd, base, 24, 0)
                }
            }
            close(levelWriteFd)
            levelWriteFd = -1
        }
        levelWriteDictationHash = 0
    }

    func readLiveLevel(dictationId: String, now: Double) -> (level: Float, timestamp: Double)? {
        guard !dictationId.isEmpty else { return nil }
        let hash = Self.fnv1a64(dictationId)
        var buf = [UInt8](repeating: 0, count: 24)
        levelLock.lock()
        if levelReadFd >= 0 && levelReadDictationHash != hash {
            close(levelReadFd)
            levelReadFd = -1
        }
        if levelReadFd < 0 {
            let fd = open(levelURL.path, O_RDONLY)
            if fd < 0 {
                levelReadDictationHash = 0
                levelLock.unlock()
                return nil
            }
            levelReadFd = fd
            levelReadDictationHash = hash
        }
        let n = buf.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return pread(levelReadFd, base, 24, 0)
        }
        if n != 24 {
            close(levelReadFd)
            levelReadFd = -1
            levelReadDictationHash = 0
        }
        levelLock.unlock()
        guard n == 24 else { return nil }

        let magic = Self.getUInt32LE(buf, at: 0)
        guard magic == Self.levelMagic else { return nil }
        let fileHash = Self.getUInt64LE(buf, at: 16)
        guard fileHash == hash else { return nil }
        let level = Float(bitPattern: Self.getUInt32LE(buf, at: 4))
        let ts = Double(bitPattern: Self.getUInt64LE(buf, at: 8))
        guard level.isFinite, ts.isFinite else { return nil }
        let age = now - ts
        guard age >= -1.0 && age <= KeyTaoVoiceConstants.liveLevelMaxAgeSeconds else { return nil }
        return (min(1, max(0, level)), ts)
    }

    private static func fnv1a64(_ string: String) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return hash
    }

    private static func putUInt32LE(_ value: UInt32, into buf: inout [UInt8], at offset: Int) {
        buf[offset] = UInt8(truncatingIfNeeded: value)
        buf[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
        buf[offset + 2] = UInt8(truncatingIfNeeded: value >> 16)
        buf[offset + 3] = UInt8(truncatingIfNeeded: value >> 24)
    }

    private static func putUInt64LE(_ value: UInt64, into buf: inout [UInt8], at offset: Int) {
        for i in 0..<8 {
            buf[offset + i] = UInt8(truncatingIfNeeded: value >> (UInt64(i) * 8))
        }
    }

    private static func getUInt32LE(_ buf: [UInt8], at offset: Int) -> UInt32 {
        UInt32(buf[offset])
            | (UInt32(buf[offset + 1]) << 8)
            | (UInt32(buf[offset + 2]) << 16)
            | (UInt32(buf[offset + 3]) << 24)
    }

    private static func getUInt64LE(_ buf: [UInt8], at offset: Int) -> UInt64 {
        var out: UInt64 = 0
        for i in 0..<8 {
            out |= UInt64(buf[offset + i]) << (UInt64(i) * 8)
        }
        return out
    }

    func readState() -> KeyTaoVoiceState? {
        guard let data = try? Data(contentsOf: stateURL) else { return nil }
        return try? decoder.decode(KeyTaoVoiceState.self, from: data)
    }

    func writeState(_ state: KeyTaoVoiceState) throws {
        let data = try encoder.encode(state)
        try writeAtomically(data, to: stateURL)
    }

    func readCommand() -> KeyTaoVoiceCommand? {
        guard let data = try? Data(contentsOf: commandURL) else { return nil }
        return try? decoder.decode(KeyTaoVoiceCommand.self, from: data)
    }

    func writeCommand(_ command: KeyTaoVoiceCommand) throws {
        let data = try encoder.encode(command)
        try writeAtomically(data, to: commandURL)
    }

    func readBinding() -> KeyTaoVoiceBinding? {
        guard let data = try? Data(contentsOf: bindingURL) else { return nil }
        return try? decoder.decode(KeyTaoVoiceBinding.self, from: data)
    }

    func writeBinding(_ binding: KeyTaoVoiceBinding) throws {
        let data = try encoder.encode(binding)
        try writeAtomically(data, to: bindingURL)
    }

    func removeBinding() {
        try? FileManager.default.removeItem(at: bindingURL)
    }

    func nextSeededSeq() -> UInt64 {
        (readState()?.seq ?? 0) + 1
    }

    func nextSeededCommandSeq() -> UInt64 {
        (readCommand()?.seq ?? 0) + 1
    }

    /// Atomically claims commit ownership for `dictationId` across threads and processes.
    /// Returns `true` strictly for the first caller; all subsequent callers receive `false`.
    func claimCommit(dictationId: String, now: Double) -> Bool {
        guard !dictationId.isEmpty else { return false }
        return withFileLock(at: claimsLockURL) {
            var ledger = readClaimsUnlocked()
            if ledger[dictationId] != nil {
                return false
            }
            ledger[dictationId] = now
            // Keep recent history bounded while retaining 24 hours of ids.
            let cutoff = now - 86_400
            ledger = ledger.filter { $0.value >= cutoff }
            if ledger.count > 128 {
                let sorted = ledger.sorted { $0.value > $1.value }.prefix(128)
                ledger = Dictionary(uniqueKeysWithValues: sorted.map { ($0.key, $0.value) })
            }
            if let data = try? encoder.encode(ledger) {
                try? writeAtomically(data, to: claimsURL)
            }
            return true
        }
    }

    func isCommitted(dictationId: String) -> Bool {
        guard !dictationId.isEmpty else { return false }
        return withFileLock(at: claimsLockURL) {
            let ledger = readClaimsUnlocked()
            return ledger[dictationId] != nil
        }
    }

    private func readClaimsUnlocked() -> [String: Double] {
        guard let data = try? Data(contentsOf: claimsURL),
              let dict = try? decoder.decode([String: Double].self, from: data) else {
            return [:]
        }
        return dict
    }

    private func writeAtomically(_ data: Data, to destination: URL) throws {
        try data.write(to: destination, options: Self.atomicWriteOptions)
    }

    private func withFileLock<T>(at lockURL: URL, body: () -> T) -> T {
        inProcessLock.lock()
        defer { inProcessLock.unlock() }
        let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else {
            return body()
        }
        Self.ensureUnlockedAfterFirstAuthProtection(at: lockURL)
        defer {
            flock(fd, LOCK_UN)
            close(fd)
        }
        flock(fd, LOCK_EX)
        return body()
    }

    #if os(iOS)
    static let atomicWriteOptions: Data.WritingOptions = [
        .atomic,
        .completeFileProtectionUntilFirstUserAuthentication,
    ]
    private static let createLiveLevelOptions: Data.WritingOptions = [
        .withoutOverwriting,
        .completeFileProtectionUntilFirstUserAuthentication,
    ]
    private static let protectionAttributes: [FileAttributeKey: Any] = [
        .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication,
    ]

    private static func ensureUnlockedAfterFirstAuthProtection(at url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try? FileManager.default.setAttributes(protectionAttributes, ofItemAtPath: url.path)
    }
    #else
    static let atomicWriteOptions: Data.WritingOptions = [.atomic]
    private static let createLiveLevelOptions: Data.WritingOptions = [.withoutOverwriting]
    private static let protectionAttributes: [FileAttributeKey: Any]? = nil

    private static func ensureUnlockedAfterFirstAuthProtection(at url: URL) {
        _ = url
    }
    #endif
}

final class KeyTaoVoiceObserver {
    private let name: String
    private var boxPointer: UnsafeMutableRawPointer?

    fileprivate init(name: String, boxPointer: UnsafeMutableRawPointer) {
        self.name = name
        self.boxPointer = boxPointer
    }

    func cancel() {
        guard let ptr = boxPointer else { return }
        boxPointer = nil
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterRemoveObserver(center, ptr, CFNotificationName(name as CFString), nil)
        Unmanaged<KeyTaoVoiceObserverBox>.fromOpaque(ptr).release()
    }

    deinit {
        cancel()
    }
}

private final class KeyTaoVoiceObserverBox {
    let handler: () -> Void
    init(handler: @escaping () -> Void) {
        self.handler = handler
    }
}

private func keyTaoVoiceNotificationCallback(
    center: CFNotificationCenter?,
    observer: UnsafeMutableRawPointer?,
    name: CFNotificationName?,
    object: UnsafeRawPointer?,
    userInfo: CFDictionary?
) {
    guard let observer else { return }
    let box = Unmanaged<KeyTaoVoiceObserverBox>.fromOpaque(observer).takeUnretainedValue()
    box.handler()
}

enum KeyTaoVoiceNotifier {
    static func post(name: String) {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterPostNotification(
            center,
            CFNotificationName(name as CFString),
            nil,
            nil,
            true
        )
    }

    static func observe(name: String, handler: @escaping () -> Void) -> KeyTaoVoiceObserver {
        let box = KeyTaoVoiceObserverBox(handler: handler)
        let ptr = Unmanaged.passRetained(box).toOpaque()
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterAddObserver(
            center,
            ptr,
            keyTaoVoiceNotificationCallback,
            name as CFString,
            nil,
            .deliverImmediately
        )
        return KeyTaoVoiceObserver(name: name, boxPointer: ptr)
    }
}
