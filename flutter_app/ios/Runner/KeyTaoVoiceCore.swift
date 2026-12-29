import Foundation
import Darwin

enum KeyTaoVoiceURL {
    static func isDictateURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "keytao",
              url.host?.lowercased() == "ime" else {
            return false
        }
        let path = url.path
        return path == KeyTaoVoiceConstants.dictatePath
            || path == KeyTaoVoiceConstants.dictatePath + "/"
    }

    static func dictationId(from url: URL) -> String? {
        guard isDictateURL(url),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let value = components.queryItems?.first(where: { $0.name == "id" })?.value,
              !value.isEmpty else {
            return nil
        }
        return value
    }
}

enum KeyTaoVoiceModelPathValidator {
    /// Accepts `rawPath` only if it resolves inside `modelsRoot` without any symlink
    /// at `modelsRoot` or any descendant component, and points to a regular file.
    static func validatedModelPath(_ rawPath: String?, modelsRoot: URL) -> String? {
        guard let rawPath, rawPath.hasPrefix("/") else { return nil }

        let rootPath = trimTrailingSlashes(modelsRoot.path)
        let canonicalRoot = trimTrailingSlashes(modelsRoot.resolvingSymlinksInPath().standardizedFileURL.path)
        guard !rootPath.isEmpty, !canonicalRoot.isEmpty else { return nil }

        // Ensure modelsRoot itself exists as a directory and is not a symlink.
        var rootStat = stat()
        guard lstat(rootPath, &rootStat) == 0,
              (rootStat.st_mode & S_IFMT) == S_IFDIR else {
            return nil
        }

        let relative: String
        if rawPath.hasPrefix(rootPath + "/") {
            relative = String(rawPath.dropFirst(rootPath.count + 1))
        } else if rawPath.hasPrefix(canonicalRoot + "/") {
            relative = String(rawPath.dropFirst(canonicalRoot.count + 1))
        } else {
            return nil
        }

        let components = relative.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty else { return nil }
        for part in components {
            if part.isEmpty || part == "." || part == ".." {
                return nil
            }
        }

        var cursor = rootPath
        for (index, part) in components.enumerated() {
            cursor += "/" + part
            var st = stat()
            guard lstat(cursor, &st) == 0 else { return nil }
            let kind = st.st_mode & S_IFMT
            if kind == S_IFLNK {
                return nil
            }
            if index < components.count - 1 {
                guard kind == S_IFDIR else { return nil }
            } else {
                guard kind == S_IFREG else { return nil }
            }
        }

        let resolvedFinal = URL(fileURLWithPath: cursor).resolvingSymlinksInPath().standardizedFileURL.path
        guard resolvedFinal.hasPrefix(canonicalRoot + "/") else { return nil }
        return resolvedFinal
    }

    private struct InstalledManifestRecord: Decodable {
        let dir: String
        let fileName: String
    }

    /// When a previously active model path inside `modelsRoot` was replaced by a newer
    /// version (for example, after TinyASR language selection changed and pruned the old
    /// config version dir), returns the validated path of the replacement file named by
    /// `<modelsRoot>/<modelId>/installed.json`, or `nil` if no valid replacement exists.
    static func replacementModelPath(for previousPath: String, modelsRoot: URL) -> String? {
        let rootPath = trimTrailingSlashes(modelsRoot.path)
        let canonicalRoot = trimTrailingSlashes(modelsRoot.resolvingSymlinksInPath().standardizedFileURL.path)
        guard !rootPath.isEmpty, !canonicalRoot.isEmpty else { return nil }

        let relative: String
        if previousPath.hasPrefix(rootPath + "/") {
            relative = String(previousPath.dropFirst(rootPath.count + 1))
        } else if previousPath.hasPrefix(canonicalRoot + "/") {
            relative = String(previousPath.dropFirst(canonicalRoot.count + 1))
        } else {
            return nil
        }

        let components = relative.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard components.count >= 2 else { return nil }
        let modelId = components[0]
        guard isSafeSegment(modelId) else { return nil }

        let manifestPath = rootPath + "/" + modelId + "/installed.json"
        var st = stat()
        guard lstat(manifestPath, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size > 0,
              st.st_size <= 64 * 1024 else {
            return nil
        }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: manifestPath)),
              let record = try? JSONDecoder().decode(InstalledManifestRecord.self, from: data),
              isSafeSegment(record.dir),
              isSafeSegment(record.fileName) else {
            return nil
        }

        let candidate = rootPath + "/" + modelId + "/" + record.dir + "/" + record.fileName
        return validatedModelPath(candidate, modelsRoot: modelsRoot)
    }

    private static func isSafeSegment(_ segment: String) -> Bool {
        guard !segment.isEmpty, segment.count <= 128, !segment.hasPrefix("."), !segment.contains("..") else {
            return false
        }
        return segment.utf8.allSatisfy { byte in
            (byte >= 48 && byte <= 57)
                || (byte >= 65 && byte <= 90)
                || (byte >= 97 && byte <= 122)
                || byte == 45 || byte == 95 || byte == 46
        }
    }

    private static func trimTrailingSlashes(_ path: String) -> String {
        var result = path
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }
}

struct KeyTaoVoiceSpeechUpdate: Equatable {
    let fixed: String
    let open: String
    let level: Float
    let heard: Bool
    let silenceMs: UInt32
}

enum KeyTaoVoicePermission: String, Equatable {
    case granted
    case denied
    case undetermined
}

enum KeyTaoVoiceOverlayKind: Equatable {
    case hidden
    case listening
    case converting
    case permissionDenied
}

struct KeyTaoVoiceOverlayState: Equatable {
    var kind: KeyTaoVoiceOverlayKind
    var fixed: String
    var open: String
    var level: Float

    static let hidden = KeyTaoVoiceOverlayState(kind: .hidden, fixed: "", open: "", level: 0)

    var combinedText: String { fixed + open }
}

struct KeyTaoVoiceStatusSnapshot: Equatable {
    let enabled: Bool
    let permission: KeyTaoVoicePermission
    let warmUntil: Double?
    let recording: Bool

    func toDictionary() -> [String: Any] {
        [
            "enabled": enabled,
            "permission": permission.rawValue,
            "warmUntil": warmUntil as Any? ?? NSNull(),
            "recording": recording,
        ]
    }
}

/// Privacy-safe summary emitted at the end of a dictation.
/// Contains only counts, timings, levels, phase/reason names, and generic route port types —
/// never recognized words, dictation IDs, document IDs, file paths, or device names.
struct KeyTaoVoiceEndDiagnostic: Equatable {
    let phase: KeyTaoVoicePhase
    let reason: String
    let seconds: Double
    let heard: Bool
    let lastSilenceMs: UInt32
    let level3sMin: Float?
    let level3sMedian: Float?
    let level3sMax: Float?
    let level3sCount: Int
    let audioRoute: String
}

/// Appends structured JSONL voice end diagnostics to `<userRoot>/log/keytao-ios-voice.log`,
/// which is picked up automatically by the App's runtime log viewer (`crates/keytao-app-core/src/logs.rs`).
final class KeyTaoVoiceRuntimeLogWriter {
    static let fileName = "keytao-ios-voice.log"
    private static let settingsFileName = "runtime-log.json"
    private static let rotateBytes: UInt64 = 2 * 1024 * 1024

    let userRoot: URL
    var logDirectory: URL { userRoot.appendingPathComponent("log", isDirectory: true) }
    var logFileURL: URL { logDirectory.appendingPathComponent(Self.fileName, isDirectory: false) }
    private var settingsURL: URL { userRoot.appendingPathComponent(Self.settingsFileName, isDirectory: false) }

    private let lock = NSLock()
    private let nowProvider: () -> Date

    init(userRoot: URL, nowProvider: @escaping () -> Date = { Date() }) {
        self.userRoot = userRoot
        self.nowProvider = nowProvider
        prepareDirectoryAndProtection()
    }

    func writeDictationEnd(_ diagnostic: KeyTaoVoiceEndDiagnostic) {
        lock.lock()
        defer { lock.unlock() }
        guard isRuntimeLogEnabledLocked() else { return }
        guard let line = Self.formatLine(diagnostic, timestamp: nowProvider()) else { return }
        appendLineLocked(line)
    }

    static func formatLine(_ diagnostic: KeyTaoVoiceEndDiagnostic, timestamp: Date) -> Data? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var object: [String: Any] = [
            "ts": formatter.string(from: timestamp),
            "lvl": "info",
            "cat": "ipc",
            "ev": "voice_end",
            "tag": "ios-voice",
            "pid": ProcessInfo.processInfo.processIdentifier,
            "phase": diagnostic.phase.rawValue,
            "reason": diagnostic.reason,
            "seconds": roundTo2(diagnostic.seconds),
            "heard": diagnostic.heard,
            "last_silence_ms": diagnostic.lastSilenceMs,
            "level_3s_count": diagnostic.level3sCount,
            "route": diagnostic.audioRoute,
        ]
        object["level_3s_min"] = diagnostic.level3sMin.map { roundTo4(Double($0)) } ?? NSNull()
        object["level_3s_median"] = diagnostic.level3sMedian.map { roundTo4(Double($0)) } ?? NSNull()
        object["level_3s_max"] = diagnostic.level3sMax.map { roundTo4(Double($0)) } ?? NSNull()
        guard var data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return nil
        }
        data.append(0x0A)
        return data
    }

    private func isRuntimeLogEnabledLocked() -> Bool {
        guard let data = try? Data(contentsOf: settingsURL) else {
            return true
        }
        guard let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let enabled = raw["enabled"] as? Bool else {
            return true
        }
        return enabled
    }

    private func prepareDirectoryAndProtection() {
        let fm = FileManager.default
        try? fm.createDirectory(
            at: logDirectory,
            withIntermediateDirectories: true,
            attributes: Self.protectionAttributes
        )
        Self.ensureProtection(at: logDirectory)
        Self.ensureProtection(at: logFileURL)
    }

    private func appendLineLocked(_ data: Data) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: logDirectory.path) {
            try? fm.createDirectory(
                at: logDirectory,
                withIntermediateDirectories: true,
                attributes: Self.protectionAttributes
            )
            Self.ensureProtection(at: logDirectory)
        }
        if let attrs = try? fm.attributesOfItem(atPath: logFileURL.path),
           let size = attrs[.size] as? UInt64,
           size + UInt64(data.count) > Self.rotateBytes,
           size > 0 {
            rotateLocked()
        }
        if !fm.fileExists(atPath: logFileURL.path) {
            #if os(iOS)
            try? data.write(to: logFileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try? data.write(to: logFileURL, options: [.atomic])
            #endif
            return
        }
        guard let handle = try? FileHandle(forWritingTo: logFileURL) else { return }
        defer { try? handle.close() }
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } catch {
            // Diagnostics never break dictation.
        }
    }

    private func rotateLocked() {
        let fm = FileManager.default
        func rotated(_ index: Int) -> URL {
            logDirectory.appendingPathComponent("\(Self.fileName).\(index)", isDirectory: false)
        }
        try? fm.removeItem(at: rotated(3))
        if fm.fileExists(atPath: rotated(2).path) {
            try? fm.moveItem(at: rotated(2), to: rotated(3))
        }
        if fm.fileExists(atPath: rotated(1).path) {
            try? fm.moveItem(at: rotated(1), to: rotated(2))
        }
        if fm.fileExists(atPath: logFileURL.path) {
            try? fm.moveItem(at: logFileURL, to: rotated(1))
        }
    }

    private static func roundTo2(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return (max(0, value) * 100.0).rounded() / 100.0
    }

    private static func roundTo4(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return (value * 10_000.0).rounded() / 10_000.0
    }

    #if os(iOS)
    private static let protectionAttributes: [FileAttributeKey: Any] = [
        .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication,
    ]
    private static func ensureProtection(at url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try? FileManager.default.setAttributes(protectionAttributes, ofItemAtPath: url.path)
    }
    #else
    private static let protectionAttributes: [FileAttributeKey: Any]? = nil
    private static func ensureProtection(at url: URL) {
        _ = url
    }
    #endif
}

protocol KeyTaoVoiceRecognizer: AnyObject {
    var isOpen: Bool { get }
    var loadedModelPath: String? { get }
    func open(modelPath: String) throws
    func startSession(onUpdate: @escaping (KeyTaoVoiceSpeechUpdate) -> Void) throws
    func push(samples: UnsafePointer<Int16>, count: Int)
    func finishSession() throws -> String
    func cancelSession()
    func close()
}

protocol KeyTaoVoiceAudioCapture: AnyObject {
    var isRunning: Bool { get }
    func ensureRunning(onSamples: @escaping (UnsafePointer<Int16>, Int) -> Void) throws
    func stop(resetEngine: Bool)
}

/// Lock-protected bridge between the CoreAudio tap thread and the recognizer.
/// Tap thread never touches files, queues, or UI; while warm idle every buffer is dropped at once.
final class KeyTaoVoiceAudioBridge {
    static let maxBufferedSamples = 30 * 16_000
    static let levelMinIntervalNs: UInt64 = 25_000_000 // 25 ms (40 Hz)

    private enum Mode {
        case dropping
        case buffering([Int16])
        case streaming(KeyTaoVoiceRecognizer)
    }

    private let lock = NSLock()
    private var mode: Mode = .dropping
    private var lastLevelEmitNs: UInt64 = 0
    private var onAudioLevelHandler: ((Float) -> Void)?

    func setOnAudioLevel(_ handler: ((Float) -> Void)?) {
        lock.lock()
        onAudioLevelHandler = handler
        lock.unlock()
    }

    static func computeRms(samples: UnsafePointer<Int16>, count: Int) -> Float {
        guard count > 0 else { return 0 }
        var sumSq: Double = 0
        for i in 0..<count {
            let v = Double(samples[i]) / 32768.0
            sumSq += v * v
        }
        let rms = Float(sqrt(sumSq / Double(count)))
        return rms.isFinite ? min(1, max(0, rms)) : 0
    }

    func setDropping() {
        lock.lock()
        mode = .dropping
        lastLevelEmitNs = 0
        lock.unlock()
    }

    func beginBuffering() {
        lock.lock()
        var buffer: [Int16] = []
        buffer.reserveCapacity(16_000)
        mode = .buffering(buffer)
        lastLevelEmitNs = 0
        lock.unlock()
    }

    /// Atomically flushes any buffered pre-load samples into `recognizer` and switches to live streaming.
    func activateStreamingAndFlush(recognizer: KeyTaoVoiceRecognizer) {
        lock.lock()
        defer { lock.unlock() }
        if case .buffering(let buffered) = mode {
            if !buffered.isEmpty {
                buffered.withUnsafeBufferPointer { buf in
                    if let base = buf.baseAddress {
                        recognizer.push(samples: base, count: buf.count)
                    }
                }
            }
            mode = .streaming(recognizer)
        }
    }

    func drainBufferAndDrop() -> [Int16] {
        lock.lock()
        defer { lock.unlock() }
        lastLevelEmitNs = 0
        if case .buffering(let buffered) = mode {
            mode = .dropping
            return buffered
        }
        mode = .dropping
        return []
    }

    func push(samples: UnsafePointer<Int16>, count: Int) {
        guard count > 0 else { return }
        var levelCallback: ((Float) -> Void)?
        var shouldComputeLevel = false
        let nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)

        lock.lock()
        switch mode {
        case .dropping:
            lock.unlock()
            return
        case .buffering(var buffer):
            mode = .dropping
            let remaining = Self.maxBufferedSamples - buffer.count
            if remaining > 0 {
                let take = min(count, remaining)
                buffer.append(contentsOf: UnsafeBufferPointer(start: samples, count: take))
            }
            mode = .buffering(buffer)
            if let handler = onAudioLevelHandler,
               lastLevelEmitNs == 0 || nowNs &- lastLevelEmitNs >= Self.levelMinIntervalNs {
                lastLevelEmitNs = nowNs
                levelCallback = handler
                shouldComputeLevel = true
            }
            lock.unlock()
        case .streaming(let recognizer):
            if let handler = onAudioLevelHandler,
               lastLevelEmitNs == 0 || nowNs &- lastLevelEmitNs >= Self.levelMinIntervalNs {
                lastLevelEmitNs = nowNs
                levelCallback = handler
                shouldComputeLevel = true
            }
            lock.unlock()
            recognizer.push(samples: samples, count: count)
        }

        if shouldComputeLevel, let cb = levelCallback {
            cb(Self.computeRms(samples: samples, count: count))
        }
    }
}

final class KeyTaoVoiceCore {
    static let maxCommandAgeSeconds: TimeInterval = 30.0
    static let maxActiveWaitSeconds: TimeInterval = 3.0
    static let maxAudioRestartsPerDictation = 3

    private enum ActiveState {
        case idle
        case loadingAndRecording(
            dictationId: String,
            generation: UInt64,
            startedAt: Double,
            startedByJump: Bool,
            noSpeechOrigin: Double?,
            modelPath: String
        )
        case listening(
            dictationId: String,
            generation: UInt64,
            startedAt: Double,
            startedByJump: Bool,
            noSpeechOrigin: Double?,
            heard: Bool,
            fixed: String,
            open: String,
            level: Float,
            silenceMs: UInt32
        )
        case converting(
            dictationId: String,
            generation: UInt64,
            fixed: String,
            open: String,
            keepWarm: Bool,
            targetPhase: KeyTaoVoicePhase,
            reason: String,
            bufferedSamples: [Int16]
        )
    }

    private struct TerminalTextRecord {
        let dictationId: String
        let publishedAt: Double
        let phase: KeyTaoVoicePhase
        let fixed: String
        let reason: String?
    }

    private struct PendingAudioStart {
        let command: KeyTaoVoiceCommand
        let failedAt: Double
    }

    private struct LoadedModelSpec: Equatable {
        let path: String
        let version: String?
    }

    private struct DictationTelemetry {
        let dictationId: String
        let startedAt: Double
        var heard: Bool = false
        var lastSilenceMs: UInt32 = 0
        var levelSamples: [(time: Double, level: Float)] = []
        var recordingEndedAt: Double?
        var routeAtEnd: String?
    }

    let queue: DispatchQueue
    let store: KeyTaoVoiceStore
    let modelsRoot: URL
    let recognizer: KeyTaoVoiceRecognizer
    let audio: KeyTaoVoiceAudioCapture
    let audioBridge = KeyTaoVoiceAudioBridge()

    private static let queueKey = DispatchSpecificKey<UInt8>()
    private static let maxStartedIdHistory = 256
    private static let levelWindowSeconds: TimeInterval = 3.0

    private let now: () -> Double
    private let isEnabled: () -> Bool
    private let permissionProvider: () -> KeyTaoVoicePermission
    private let isAppForeground: () -> Bool
    private let isAppActive: () -> Bool
    private let postStateNotification: () -> Void
    private let onOverlayChange: (KeyTaoVoiceOverlayState) -> Void
    private let onOverlayLevelChange: (Float) -> Void
    private let onMaintenanceNeededChange: (Bool) -> Void
    private let onCommandPollNeededChange: ((Bool) -> Void)?
    private let beginBackgroundTask: ((@escaping () -> Void) -> () -> Void)?
    private let runBackground: (@escaping () -> Void) -> Void
    private let audioRouteProvider: () -> String
    private let onDictationEnded: ((KeyTaoVoiceEndDiagnostic) -> Void)?

    private let snapshotLock = NSLock()
    private var cachedStatus: KeyTaoVoiceStatusSnapshot
    private var cachedOverlay: KeyTaoVoiceOverlayState = .hidden
    private let levelQueue = DispatchQueue(label: "ink.rea.keytao-app.voice.level", qos: .userInitiated)
    private let audioLevelLock = NSLock()
    private var activeAudioDictationId: String?
    private var audioLevelGeneration: UInt64 = 0
    private var latestAudioLevel: Float = 0
    private var hasLiveAudioLevel = false
    private var pendingAudioLevel: Float = 0
    private var pendingAudioLevelDictationId: String?
    private var pendingAudioLevelGeneration: UInt64 = 0
    private var levelDrainScheduled = false
    private let loadedModelLock = NSLock()
    private var loadedModelSpec: LoadedModelSpec?

    private var currentSeq: UInt64 = 0
    private var lastHandledCommandSeq: UInt64 = 0
    private var activeGeneration: UInt64 = 0
    private var sessionAlive = false
    private var warmExpiresAt: Double?
    private var lastDictationEndedAt: Double?
    private var activeModelPath: String?
    private var activeState: ActiveState = .idle
    private var terminalText: TerminalTextRecord?
    private var pendingPermissionDictationId: String?
    private var permissionDeniedSawBackground = false
    private var pendingAudioStart: PendingAudioStart?
    private var recognizerWorkInFlight = 0
    private var audioRestartCount = 0
    private var lastMaintenanceNeeded = false
    private var lastCommandPollNeeded = false
    private var startedDictationIds: Set<String> = []
    private var startedDictationOrder: [String] = []
    private var endConvertingBackgroundTask: (() -> Void)?
    private var dictationTelemetry: DictationTelemetry?

    init(
        queue: DispatchQueue = DispatchQueue(label: "ink.rea.keytao-app.voice.core", qos: .userInitiated),
        store: KeyTaoVoiceStore,
        modelsRoot: URL,
        recognizer: KeyTaoVoiceRecognizer,
        audio: KeyTaoVoiceAudioCapture,
        now: @escaping () -> Double = { Date().timeIntervalSince1970 },
        isEnabled: @escaping () -> Bool = { true },
        permissionProvider: @escaping () -> KeyTaoVoicePermission = { .granted },
        isAppForeground: @escaping () -> Bool = { false },
        isAppActive: @escaping () -> Bool = { true },
        postStateNotification: @escaping () -> Void = {},
        onOverlayChange: @escaping (KeyTaoVoiceOverlayState) -> Void = { _ in },
        onOverlayLevelChange: @escaping (Float) -> Void = { _ in },
        onMaintenanceNeededChange: @escaping (Bool) -> Void = { _ in },
        onCommandPollNeededChange: ((Bool) -> Void)? = nil,
        beginBackgroundTask: ((@escaping () -> Void) -> () -> Void)? = nil,
        runBackground: ((@escaping () -> Void) -> Void)? = nil,
        audioRouteProvider: @escaping () -> String = { "unknown" },
        onDictationEnded: ((KeyTaoVoiceEndDiagnostic) -> Void)? = nil
    ) {
        self.queue = queue
        self.queue.setSpecific(key: Self.queueKey, value: 1)
        self.store = store
        self.modelsRoot = modelsRoot
        self.recognizer = recognizer
        self.audio = audio
        self.now = now
        self.isEnabled = isEnabled
        self.permissionProvider = permissionProvider
        self.isAppForeground = isAppForeground
        self.isAppActive = isAppActive
        self.postStateNotification = postStateNotification
        self.onOverlayChange = onOverlayChange
        self.onOverlayLevelChange = onOverlayLevelChange
        self.onMaintenanceNeededChange = onMaintenanceNeededChange
        self.onCommandPollNeededChange = onCommandPollNeededChange
        self.beginBackgroundTask = beginBackgroundTask
        self.audioRouteProvider = audioRouteProvider
        self.onDictationEnded = onDictationEnded
        if let runBackground {
            self.runBackground = runBackground
        } else {
            let recognizerQueue = DispatchQueue(
                label: "ink.rea.keytao-app.voice.recognizer",
                qos: .userInitiated
            )
            self.runBackground = { work in
                recognizerQueue.async(execute: work)
            }
        }
        self.cachedStatus = KeyTaoVoiceStatusSnapshot(
            enabled: isEnabled(),
            permission: permissionProvider(),
            warmUntil: nil,
            recording: false
        )
        self.audioBridge.setOnAudioLevel { [weak self] level in
            self?.handleLiveAudioLevel(level)
        }
    }

    private func setActiveAudioLevelDictation(_ dictationId: String?) {
        audioLevelLock.lock()
        audioLevelGeneration &+= 1
        activeAudioDictationId = dictationId
        latestAudioLevel = 0
        hasLiveAudioLevel = false
        pendingAudioLevelDictationId = nil
        pendingAudioLevelGeneration = 0
        audioLevelLock.unlock()

        // Drain the serial level queue synchronously so once this returns, no older
        // job can write to level.bin or deliver a stale overlay level callback.
        levelQueue.sync {
            if dictationId == nil {
                store.clearLiveLevel()
            } else {
                store.resetLiveLevelWriter()
            }
        }
    }

    private func currentAudioLevel(fallback: Float) -> Float {
        audioLevelLock.lock()
        let v = hasLiveAudioLevel ? latestAudioLevel : fallback
        audioLevelLock.unlock()
        return v
    }

    /// Runs on the CoreAudio tap thread: stores only the newest level under one short lock
    /// and schedules at most one waiting drain job on `levelQueue` (no file I/O or overlay calls).
    private func handleLiveAudioLevel(_ level: Float) {
        let clamped = level.isFinite ? min(1, max(0, level)) : 0
        var shouldSchedule = false
        audioLevelLock.lock()
        if let dictationId = activeAudioDictationId {
            latestAudioLevel = clamped
            hasLiveAudioLevel = true
            pendingAudioLevel = clamped
            pendingAudioLevelDictationId = dictationId
            pendingAudioLevelGeneration = audioLevelGeneration
            if !levelDrainScheduled {
                levelDrainScheduled = true
                shouldSchedule = true
            }
        }
        audioLevelLock.unlock()
        if shouldSchedule {
            levelQueue.async { [weak self] in
                self?.drainPendingAudioLevel()
            }
        }
    }

    private func drainPendingAudioLevel() {
        audioLevelLock.lock()
        levelDrainScheduled = false
        let dictationId = pendingAudioLevelDictationId
        let generation = pendingAudioLevelGeneration
        let level = pendingAudioLevel
        pendingAudioLevelDictationId = nil
        let isValid = (dictationId != nil
            && dictationId == activeAudioDictationId
            && generation == audioLevelGeneration)
        audioLevelLock.unlock()
        guard isValid, let dictationId else { return }

        store.writeLiveLevel(dictationId: dictationId, level: level, now: now())

        audioLevelLock.lock()
        let stillActive = (dictationId == activeAudioDictationId
            && generation == audioLevelGeneration)
        audioLevelLock.unlock()
        guard stillActive else { return }

        snapshotLock.lock()
        let isListeningOverlay = (cachedOverlay.kind == .listening)
        snapshotLock.unlock()
        if isListeningOverlay {
            onOverlayLevelChange(level)
        }
    }

    func startup(expectingDictateURL: Bool = false) {
        queue.async { [weak self] in
            guard let self else { return }
            self.setActiveAudioLevelDictation(nil)
            self.currentSeq = self.store.nextSeededSeq()
            if !expectingDictateURL {
                self.lastHandledCommandSeq = self.store.readCommand()?.seq ?? 0
            }
            if let prev = self.store.readState() {
                if !prev.dictationId.isEmpty && Self.isConsumedPhase(prev.phase) {
                    self.recordStartedDictationIdLocked(prev.dictationId)
                }
                if !prev.fixed.isEmpty || !prev.open.isEmpty || prev.sessionAlive {
                    self.publishStateLocked(
                        dictationId: "",
                        phase: .idle,
                        fixed: "",
                        open: "",
                        level: 0,
                        heard: false,
                        silenceMs: 0,
                        reason: "app_launch",
                        bumpSeq: true
                    )
                }
            }
            self.syncSnapshotsLocked()
        }
    }

    func handleDictateURL(_ url: URL) {
        guard let dictationId = KeyTaoVoiceURL.dictationId(from: url) else {
            queue.async { [weak self] in
                guard let self else { return }
                self.setOverlayLocked(.hidden)
                self.syncSnapshotsLocked()
            }
            return
        }
        queue.async { [weak self] in
            self?.handleDictateURLOnQueue(dictationId: dictationId)
        }
    }

    func handlePermissionResolved(granted: Bool, pendingDictationId: String?) {
        queue.async { [weak self] in
            guard let self else { return }
            let targetId = pendingDictationId ?? self.pendingPermissionDictationId
            self.pendingPermissionDictationId = nil
            if granted, let targetId {
                self.handleDictateURLOnQueue(dictationId: targetId)
            } else if !granted {
                self.permissionDeniedSawBackground = false
                self.setOverlayLocked(KeyTaoVoiceOverlayState(kind: .permissionDenied, fixed: "", open: "", level: 0))
                self.publishStateLocked(
                    dictationId: targetId ?? "",
                    phase: .needsApp,
                    fixed: "",
                    open: "",
                    level: 0,
                    heard: false,
                    silenceMs: 0,
                    reason: "mic_denied",
                    bumpSeq: true
                )
                self.syncSnapshotsLocked()
            } else {
                self.syncSnapshotsLocked()
            }
        }
    }

    func handleCommandNotification() {
        queue.async { [weak self] in
            self?.pollCommandLocked()
        }
    }

    func pollCommand() {
        queue.async { [weak self] in
            self?.pollCommandLocked()
        }
    }

    func tick() {
        queue.async { [weak self] in
            self?.tickLocked()
        }
    }

    func handleSpeechUpdate(dictationId: String, generation: UInt64, update: KeyTaoVoiceSpeechUpdate) {
        queue.async { [weak self] in
            self?.handleSpeechUpdateLocked(dictationId: dictationId, generation: generation, update: update)
        }
    }

    func handleUserFinishFromOverlay() {
        queue.async { [weak self] in
            guard let self else { return }
            switch self.activeState {
            case .listening, .loadingAndRecording:
                self.beginFinishLocked(reason: "user_finish", keepWarm: true, targetPhase: .finished)
            case .converting:
                break
            case .idle:
                self.setOverlayLocked(.hidden)
                self.syncSnapshotsLocked()
            }
        }
    }

    func handleUserCancelFromOverlay() {
        queue.async { [weak self] in
            guard let self else { return }
            switch self.activeState {
            case .listening, .loadingAndRecording:
                self.cancelActiveDictationLocked(reason: "user_cancel", endWarm: false)
            case .converting:
                self.abortConvertingLocked(reason: "user_cancel", endWarm: false)
            case .idle:
                if let pending = self.pendingAudioStart {
                    self.pendingAudioStart = nil
                    self.publishStateLocked(
                        dictationId: pending.command.dictationId,
                        phase: .cancelled,
                        fixed: "",
                        open: "",
                        level: 0,
                        heard: false,
                        silenceMs: 0,
                        reason: "user_cancel",
                        bumpSeq: true
                    )
                }
            }
            self.pendingPermissionDictationId = nil
            self.permissionDeniedSawBackground = false
            self.setOverlayLocked(.hidden)
            self.syncSnapshotsLocked()
        }
    }

    func handleAudioInterruptionBegan() {
        queue.async { [weak self] in
            self?.handleFatalAudioEventLocked(reason: "interruption", resetEngine: false)
        }
    }

    func handleAudioRouteLost() {
        queue.async { [weak self] in
            self?.handleFatalAudioEventLocked(reason: "route_change", resetEngine: false)
        }
    }

    func handleAudioRouteChange() {
        queue.async { [weak self] in
            self?.handleAudioRouteOrConfigChangeLocked()
        }
    }

    func handleAudioConfigurationChange() {
        queue.async { [weak self] in
            self?.handleAudioRouteOrConfigChangeLocked()
        }
    }

    func handleDidBecomeActive() {
        queue.async { [weak self] in
            guard let self, let pending = self.pendingAudioStart else { return }
            self.pendingAudioStart = nil
            guard self.isEnabled() else {
                self.setOverlayLocked(.hidden)
                self.syncSnapshotsLocked()
                return
            }
            let currentTime = self.now()
            guard currentTime - pending.failedAt < Self.maxActiveWaitSeconds,
                  self.isCommandFresh(pending.command, now: currentTime),
                  self.permissionProvider() == .granted else {
                self.setOverlayLocked(.hidden)
                self.publishStateLocked(
                    dictationId: pending.command.dictationId,
                    phase: .needsApp,
                    fixed: "",
                    open: "",
                    level: 0,
                    heard: false,
                    silenceMs: 0,
                    reason: "audio_start_failed",
                    bumpSeq: true
                )
                self.syncSnapshotsLocked()
                return
            }
            self.startDictationLocked(command: pending.command, startedByJump: true, isRetry: true)
        }
    }

    func handleMediaServicesReset() {
        queue.async { [weak self] in
            self?.handleFatalAudioEventLocked(reason: "media_reset", resetEngine: true)
        }
    }

    func handleMemoryWarning() {
        queue.async { [weak self] in
            guard let self else { return }
            if case .idle = self.activeState,
               (self.recognizer.isOpen || self.recognizerWorkInFlight > 0) {
                self.closeRecognizerLocked()
                self.syncSnapshotsLocked()
            }
        }
    }

    func handleScreenLocked() {
        queue.async { [weak self] in
            guard let self else { return }
            switch self.activeState {
            case .loadingAndRecording, .listening:
                // Amendment 4: stop the microphone immediately and finish with the sound
                // so far (as `finished`, not warm, protected by a background task).
                self.beginFinishLocked(reason: "screen_locked", keepWarm: false, targetPhase: .finished)
                self.setOverlayLocked(.hidden)
            case .converting(let id, let gen, let fixed, let open, _, let targetPhase, let reason, let buffered):
                // Screen locked while converting: stop audio immediately and finish, not warm.
                self.snapshotRecordingEndLocked()
                self.teardownAudioLocked(resetEngine: false)
                self.setOverlayLocked(.hidden)
                self.activeState = .converting(
                    dictationId: id,
                    generation: gen,
                    fixed: fixed,
                    open: open,
                    keepWarm: false,
                    targetPhase: targetPhase,
                    reason: reason,
                    bufferedSamples: buffered
                )
                self.publishStateLocked(
                    dictationId: id,
                    phase: .listening,
                    fixed: fixed,
                    open: open,
                    level: 0,
                    heard: !(fixed.isEmpty && open.isEmpty),
                    silenceMs: 0,
                    reason: nil,
                    bumpSeq: false
                )
            case .idle:
                if let pending = self.pendingAudioStart {
                    self.pendingAudioStart = nil
                    self.setOverlayLocked(.hidden)
                    self.publishStateLocked(
                        dictationId: pending.command.dictationId,
                        phase: .cancelled,
                        fixed: "",
                        open: "",
                        level: 0,
                        heard: false,
                        silenceMs: 0,
                        reason: "screen_locked",
                        bumpSeq: true
                    )
                } else if self.sessionAlive {
                    self.teardownAudioLocked(resetEngine: false)
                    let currentTime = self.now()
                    if let term = self.terminalText,
                       !self.store.isCommitted(dictationId: term.dictationId),
                       (currentTime - term.publishedAt) < KeyTaoVoiceConstants.maxUnclaimedFinishAgeSeconds {
                        self.publishStateLocked(
                            dictationId: term.dictationId,
                            phase: term.phase,
                            fixed: term.fixed,
                            open: "",
                            level: 0,
                            heard: false,
                            silenceMs: 0,
                            reason: term.reason,
                            bumpSeq: false
                        )
                    } else {
                        self.terminalText = nil
                        self.publishStateLocked(
                            dictationId: "",
                            phase: .needsApp,
                            fixed: "",
                            open: "",
                            level: 0,
                            heard: false,
                            silenceMs: 0,
                            reason: "screen_locked",
                            bumpSeq: true
                        )
                    }
                }
            }
            self.syncSnapshotsLocked()
        }
    }

    func handleDidEnterBackground() {
        queue.async { [weak self] in
            guard let self else { return }
            if self.cachedOverlay.kind == .permissionDenied {
                self.permissionDeniedSawBackground = true
            }
            let t = self.now()
            switch self.activeState {
            case .loadingAndRecording(let id, let gen, let startedAt, let byJump, let origin, let modelPath):
                if byJump && origin == nil {
                    self.activeState = .loadingAndRecording(
                        dictationId: id,
                        generation: gen,
                        startedAt: startedAt,
                        startedByJump: byJump,
                        noSpeechOrigin: t,
                        modelPath: modelPath
                    )
                }
            case .listening(let id, let gen, let startedAt, let byJump, let origin, let heard, let fixed, let open, let level, let silenceMs):
                if byJump && origin == nil && !heard {
                    self.activeState = .listening(
                        dictationId: id,
                        generation: gen,
                        startedAt: startedAt,
                        startedByJump: byJump,
                        noSpeechOrigin: t,
                        heard: heard,
                        fixed: fixed,
                        open: open,
                        level: level,
                        silenceMs: silenceMs
                    )
                }
            case .converting, .idle:
                break
            }
        }
    }

    func handleWillEnterForeground() {
        queue.async { [weak self] in
            guard let self else { return }
            if case .idle = self.activeState,
               self.pendingPermissionDictationId == nil,
               self.pendingAudioStart == nil {
                if self.cachedOverlay.kind == .permissionDenied {
                    if self.permissionDeniedSawBackground {
                        self.permissionDeniedSawBackground = false
                        self.setOverlayLocked(.hidden)
                    }
                } else {
                    self.setOverlayLocked(.hidden)
                }
            }
            self.syncSnapshotsLocked()
        }
    }

    func handleEnabledChanged(_ enabled: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            if !enabled {
                self.endAllSessionsLocked(reason: "disabled", closeRecognizer: true)
            }
            self.syncSnapshotsLocked()
        }
    }

    func handleEndWarmSession(completion: (() -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else {
                completion?()
                return
            }
            self.endAllSessionsLocked(
                reason: "end_warm_session",
                closeRecognizer: true,
                onRecognizerClosed: completion
            )
            self.syncSnapshotsLocked()
        }
    }

    func handleWillTerminate() {
        let closed = DispatchSemaphore(value: 0)
        queue.sync {
            self.endAllSessionsLocked(reason: "app_terminate", closeRecognizer: true) {
                closed.signal()
            }
            self.syncSnapshotsLocked()
        }
        _ = closed.wait(timeout: .now() + 2.0)
    }

    func statusSnapshot() -> KeyTaoVoiceStatusSnapshot {
        snapshotLock.lock()
        let snap = cachedStatus
        snapshotLock.unlock()
        // Always refresh live enabled/permission in case settings changed.
        return KeyTaoVoiceStatusSnapshot(
            enabled: isEnabled(),
            permission: permissionProvider(),
            warmUntil: snap.warmUntil,
            recording: snap.recording
        )
    }

    func overlayState() -> KeyTaoVoiceOverlayState {
        snapshotLock.lock()
        let state = cachedOverlay
        snapshotLock.unlock()
        return state
    }

    // MARK: - Internal Queue Logic

    private func handleDictateURLOnQueue(dictationId: String) {
        // If this dictation is running right now, simply keep going and show the screen.
        if let runningOverlay = runningOverlayForDictationLocked(dictationId) {
            setOverlayLocked(runningOverlay, force: true)
            syncSnapshotsLocked()
            return
        }

        guard isEnabled() else {
            endAllSessionsLocked(reason: "disabled", closeRecognizer: true)
            syncSnapshotsLocked()
            return
        }

        // An id starts recording at most once.
        if hasAlreadyStartedLocked(dictationId: dictationId) {
            setOverlayLocked(.hidden)
            syncSnapshotsLocked()
            return
        }

        guard let cmd = store.readCommand(),
              cmd.kind == .start,
              cmd.dictationId == dictationId else {
            setOverlayLocked(.hidden)
            syncSnapshotsLocked()
            return
        }

        let currentTime = now()
        guard isCommandFresh(cmd, now: currentTime) else {
            setOverlayLocked(.hidden)
            syncSnapshotsLocked()
            return
        }

        lastHandledCommandSeq = max(lastHandledCommandSeq, cmd.seq)

        let perm = permissionProvider()
        if perm == .denied {
            permissionDeniedSawBackground = false
            setOverlayLocked(KeyTaoVoiceOverlayState(kind: .permissionDenied, fixed: "", open: "", level: 0))
            publishStateLocked(
                dictationId: dictationId,
                phase: .needsApp,
                fixed: "",
                open: "",
                level: 0,
                heard: false,
                silenceMs: 0,
                reason: "mic_denied",
                bumpSeq: true
            )
            syncSnapshotsLocked()
            return
        }
        if perm == .undetermined {
            pendingPermissionDictationId = dictationId
            setOverlayLocked(KeyTaoVoiceOverlayState(kind: .listening, fixed: "", open: "", level: 0))
            syncSnapshotsLocked()
            return
        }

        startDictationLocked(command: cmd, startedByJump: true)
    }

    private func pollCommandLocked() {
        guard let cmd = store.readCommand(), cmd.seq > lastHandledCommandSeq else { return }
        lastHandledCommandSeq = cmd.seq
        let currentTime = now()

        switch cmd.kind {
        case .start:
            guard isEnabled() else {
                endAllSessionsLocked(reason: "disabled", closeRecognizer: true)
                syncSnapshotsLocked()
                return
            }
            guard isCommandFresh(cmd, now: currentTime) else {
                return
            }
            if cmd.noJump {
                if hasAlreadyStartedLocked(dictationId: cmd.dictationId) || matchesActiveDictation(cmd.dictationId) {
                    return
                }
                guard sessionAlive && audio.isRunning else {
                    sessionAlive = false
                    warmExpiresAt = nil
                    publishStateLocked(
                        dictationId: cmd.dictationId,
                        phase: .needsApp,
                        fixed: "",
                        open: "",
                        level: 0,
                        heard: false,
                        silenceMs: 0,
                        reason: "session_not_alive",
                        bumpSeq: true
                    )
                    syncSnapshotsLocked()
                    return
                }
                startDictationLocked(command: cmd, startedByJump: false)
            }

        case .finish:
            guard matchesActiveDictation(cmd.dictationId) else { return }
            beginFinishLocked(reason: "user_finish", keepWarm: true, targetPhase: .finished)
            syncSnapshotsLocked()

        case .cancel:
            if let pending = pendingAudioStart,
               cmd.dictationId.isEmpty || cmd.dictationId == pending.command.dictationId {
                pendingAudioStart = nil
                setOverlayLocked(.hidden)
                publishStateLocked(
                    dictationId: pending.command.dictationId,
                    phase: .cancelled,
                    fixed: "",
                    open: "",
                    level: 0,
                    heard: false,
                    silenceMs: 0,
                    reason: "user_cancel",
                    bumpSeq: true
                )
                syncSnapshotsLocked()
                return
            }
            if !matchesActiveDictation(cmd.dictationId) {
                if let term = terminalText,
                   !cmd.dictationId.isEmpty,
                   term.dictationId == cmd.dictationId,
                   store.isCommitted(dictationId: cmd.dictationId) {
                    terminalText = nil
                    publishStateLocked(
                        dictationId: "",
                        phase: sessionAlive ? .idle : .needsApp,
                        fixed: "",
                        open: "",
                        level: 0,
                        heard: false,
                        silenceMs: 0,
                        reason: "claimed",
                        bumpSeq: false
                    )
                    syncSnapshotsLocked()
                }
                return
            }
            switch activeState {
            case .loadingAndRecording, .listening:
                cancelActiveDictationLocked(reason: "user_cancel", endWarm: false)
            case .converting:
                abortConvertingLocked(reason: "user_cancel", endWarm: false)
            case .idle:
                break
            }
            syncSnapshotsLocked()
        }
    }

    private func startDictationLocked(command: KeyTaoVoiceCommand, startedByJump: Bool, isRetry: Bool = false) {
        pendingAudioStart = nil
        permissionDeniedSawBackground = false
        guard let validatedPath = KeyTaoVoiceModelPathValidator.validatedModelPath(
            command.modelPath,
            modelsRoot: modelsRoot
        ) else {
            if startedByJump {
                setOverlayLocked(.hidden)
            }
            publishStateLocked(
                dictationId: command.dictationId,
                phase: .needsApp,
                fixed: "",
                open: "",
                level: 0,
                heard: false,
                silenceMs: 0,
                reason: "invalid_model_path",
                bumpSeq: true
            )
            syncSnapshotsLocked()
            return
        }

        // Cancel any lingering dictation first.
        switch activeState {
        case .loadingAndRecording, .listening:
            emitDictationEndDiagnosticLocked(phase: .cancelled, reason: "superseded")
            audioBridge.setDropping()
            recognizer.cancelSession()
        case .converting:
            emitDictationEndDiagnosticLocked(phase: .cancelled, reason: "superseded")
            audioBridge.setDropping()
            recognizer.cancelSession()
            endConvertingBackgroundTaskLocked()
        case .idle:
            break
        }

        activeGeneration &+= 1
        let generation = activeGeneration
        let startedAt = now()
        terminalText = nil
        warmExpiresAt = nil
        activeModelPath = validatedPath
        audioRestartCount = 0

        // Start recording at once BEFORE loading the model; buffer up to 30s of sound.
        setActiveAudioLevelDictation(command.dictationId)
        audioBridge.beginBuffering()
        do {
            try audio.ensureRunning { [weak self] samples, count in
                self?.audioBridge.push(samples: samples, count: count)
            }
        } catch {
            setActiveAudioLevelDictation(nil)
            audioBridge.setDropping()
            sessionAlive = false
            activeState = .idle
            if startedByJump && !isRetry && !isAppActive() {
                pendingAudioStart = PendingAudioStart(command: command, failedAt: now())
                setOverlayLocked(KeyTaoVoiceOverlayState(kind: .listening, fixed: "", open: "", level: 0))
                syncSnapshotsLocked()
                return
            }
            if startedByJump {
                setOverlayLocked(.hidden)
            }
            publishStateLocked(
                dictationId: command.dictationId,
                phase: .needsApp,
                fixed: "",
                open: "",
                level: 0,
                heard: false,
                silenceMs: 0,
                reason: "audio_start_failed",
                bumpSeq: true
            )
            syncSnapshotsLocked()
            return
        }

        sessionAlive = true
        recordStartedDictationIdLocked(command.dictationId)
        dictationTelemetry = DictationTelemetry(dictationId: command.dictationId, startedAt: startedAt)
        let noSpeechOrigin: Double? = (startedByJump && isAppForeground()) ? nil : startedAt
        activeState = .loadingAndRecording(
            dictationId: command.dictationId,
            generation: generation,
            startedAt: startedAt,
            startedByJump: startedByJump,
            noSpeechOrigin: noSpeechOrigin,
            modelPath: validatedPath
        )

        if startedByJump {
            setOverlayLocked(KeyTaoVoiceOverlayState(kind: .listening, fixed: "", open: "", level: 0))
        }

        publishStateLocked(
            dictationId: command.dictationId,
            phase: .listening,
            fixed: "",
            open: "",
            level: 0,
            heard: false,
            silenceMs: 0,
            reason: startedByJump ? "url" : "no_jump",
            bumpSeq: true
        )
        syncSnapshotsLocked()

        let requestedModel = LoadedModelSpec(
            path: validatedPath,
            version: Self.normalizedModelVersion(command.modelVersion)
        )

        // Fast path if recognizer is already open on the exact validated model path & version and no background work is queued.
        if recognizerWorkInFlight == 0,
           recognizer.isOpen,
           recognizer.loadedModelPath == requestedModel.path,
           currentLoadedModelSpec() == requestedModel {
            activateRecognizerSessionLocked(dictationId: command.dictationId, generation: generation)
            return
        }

        // Load model asynchronously on the serial recognizer queue while recording continues into the 30s buffer.
        let rec = recognizer
        recognizerWorkInFlight += 1
        syncSnapshotsLocked()
        runBackground { [weak self] in
            let openError: Error?
            let alreadyLoaded = rec.isOpen
                && rec.loadedModelPath == requestedModel.path
                && (self?.currentLoadedModelSpec() == requestedModel)
            if alreadyLoaded {
                openError = nil
            } else {
                if rec.isOpen {
                    self?.setLoadedModelSpec(nil)
                    rec.close()
                }
                do {
                    try rec.open(modelPath: requestedModel.path)
                    self?.setLoadedModelSpec(requestedModel)
                    openError = nil
                } catch {
                    self?.setLoadedModelSpec(nil)
                    openError = error
                }
            }
            guard let self else {
                rec.close()
                return
            }
            self.queue.async { [weak self] in
                guard let self else { return }
                self.recognizerWorkInFlight = max(0, self.recognizerWorkInFlight - 1)
                self.completeModelLoadLocked(
                    dictationId: command.dictationId,
                    generation: generation,
                    openError: openError
                )
            }
        }
    }

    private func completeModelLoadLocked(dictationId: String, generation: UInt64, openError: Error?) {
        switch activeState {
        case .loadingAndRecording(let activeId, let activeGen, _, _, _, _)
            where activeId == dictationId && activeGen == generation:
            if openError != nil {
                emitDictationEndDiagnosticLocked(phase: .needsApp, reason: "model_open_failed")
                setActiveAudioLevelDictation(nil)
                audioBridge.setDropping()
                activeState = .idle
                audioRestartCount = 0
                lastDictationEndedAt = now()
                warmExpiresAt = now() + KeyTaoVoiceConstants.warmSessionSeconds
                setOverlayLocked(.hidden)
                publishStateLocked(
                    dictationId: dictationId,
                    phase: .needsApp,
                    fixed: "",
                    open: "",
                    level: 0,
                    heard: false,
                    silenceMs: 0,
                    reason: "model_open_failed",
                    bumpSeq: true
                )
                syncSnapshotsLocked()
                return
            }
            activateRecognizerSessionLocked(dictationId: dictationId, generation: generation)

        case .converting(let activeId, let activeGen, let fixed, let open, let keepWarm, let targetPhase, let reason, let buffered)
            where activeId == dictationId && activeGen == generation:
            let fallback = fixed + open
            activeState = .converting(
                dictationId: activeId,
                generation: activeGen,
                fixed: fixed,
                open: open,
                keepWarm: keepWarm,
                targetPhase: targetPhase,
                reason: reason,
                bufferedSamples: []
            )
            if openError != nil || buffered.isEmpty {
                completeConvertingLocked(
                    dictationId: activeId,
                    generation: activeGen,
                    finalText: fallback,
                    keepWarm: keepWarm,
                    targetPhase: targetPhase,
                    reason: reason
                )
                return
            }
            let rec = recognizer
            recognizerWorkInFlight += 1
            syncSnapshotsLocked()
            runBackground { [weak self] in
                guard let self else { return }
                var finalText = fallback
                do {
                    try rec.startSession { _ in }
                    buffered.withUnsafeBufferPointer { buf in
                        if let base = buf.baseAddress {
                            rec.push(samples: base, count: buf.count)
                        }
                    }
                    finalText = try rec.finishSession()
                } catch {
                    rec.cancelSession()
                }
                self.queue.async { [weak self] in
                    guard let self else { return }
                    self.recognizerWorkInFlight = max(0, self.recognizerWorkInFlight - 1)
                    guard case .converting(let cid, let cgen, _, _, let cKeepWarm, let cPhase, let cReason, _) = self.activeState,
                          cid == activeId && cgen == activeGen else {
                        self.syncSnapshotsLocked()
                        return
                    }
                    self.completeConvertingLocked(
                        dictationId: cid,
                        generation: cgen,
                        finalText: finalText,
                        keepWarm: cKeepWarm,
                        targetPhase: cPhase,
                        reason: cReason
                    )
                }
            }

        default:
            // Dictation was cancelled, interrupted, or superseded while loading.
            syncSnapshotsLocked()
        }
    }

    private func activateRecognizerSessionLocked(dictationId: String, generation: UInt64) {
        guard case .loadingAndRecording(
            let activeId, let activeGen, let startedAt, let startedByJump, let noSpeechOrigin, _
        ) = activeState, activeId == dictationId && activeGen == generation else {
            return
        }

        do {
            try recognizer.startSession { [weak self] update in
                self?.handleSpeechUpdate(dictationId: dictationId, generation: generation, update: update)
            }
            activeState = .listening(
                dictationId: dictationId,
                generation: generation,
                startedAt: startedAt,
                startedByJump: startedByJump,
                noSpeechOrigin: noSpeechOrigin,
                heard: false,
                fixed: "",
                open: "",
                level: 0,
                silenceMs: 0
            )
            audioBridge.activateStreamingAndFlush(recognizer: recognizer)
        } catch {
            emitDictationEndDiagnosticLocked(phase: .needsApp, reason: "session_start_failed")
            setActiveAudioLevelDictation(nil)
            audioBridge.setDropping()
            activeState = .idle
            lastDictationEndedAt = now()
            warmExpiresAt = now() + KeyTaoVoiceConstants.warmSessionSeconds
            setOverlayLocked(.hidden)
            publishStateLocked(
                dictationId: dictationId,
                phase: .needsApp,
                fixed: "",
                open: "",
                level: 0,
                heard: false,
                silenceMs: 0,
                reason: "session_start_failed",
                bumpSeq: true
            )
        }
        syncSnapshotsLocked()
    }

    private func handleSpeechUpdateLocked(
        dictationId: String,
        generation: UInt64,
        update: KeyTaoVoiceSpeechUpdate
    ) {
        guard case .listening(
            let activeId, let activeGen, let startedAt, let startedByJump, let noSpeechOrigin,
            let prevHeard, _, _, _, _
        ) = activeState, activeId == dictationId && activeGen == generation else {
            return
        }

        let heard = prevHeard || update.heard
        let audioLevel = currentAudioLevel(fallback: update.level)
        let audioUpdate = KeyTaoVoiceSpeechUpdate(
            fixed: update.fixed,
            open: update.open,
            level: audioLevel,
            heard: update.heard,
            silenceMs: update.silenceMs
        )
        recordSpeechTelemetryLocked(dictationId: activeId, update: audioUpdate, heard: heard)
        activeState = .listening(
            dictationId: activeId,
            generation: activeGen,
            startedAt: startedAt,
            startedByJump: startedByJump,
            noSpeechOrigin: heard ? nil : noSpeechOrigin,
            heard: heard,
            fixed: update.fixed,
            open: update.open,
            level: audioLevel,
            silenceMs: update.silenceMs
        )

        if cachedOverlay.kind == .listening {
            setOverlayLocked(KeyTaoVoiceOverlayState(
                kind: .listening,
                fixed: update.fixed,
                open: update.open,
                level: audioLevel
            ))
        }

        publishStateLocked(
            dictationId: activeId,
            phase: .listening,
            fixed: update.fixed,
            open: update.open,
            level: audioLevel,
            heard: heard,
            silenceMs: update.silenceMs,
            reason: nil,
            bumpSeq: true
        )

        if heard && update.silenceMs >= KeyTaoVoiceConstants.pauseAfterSpeechMs {
            beginFinishLocked(reason: "pause_2s", keepWarm: true, targetPhase: .finished)
        }
        syncSnapshotsLocked()
    }

    private func beginFinishLocked(
        reason: String,
        keepWarm: Bool,
        targetPhase: KeyTaoVoicePhase
    ) {
        switch activeState {
        case .listening(let id, let gen, _, _, _, _, let fixed, let open, _, _):
            snapshotRecordingEndLocked()
            setActiveAudioLevelDictation(nil)
            audioBridge.setDropping()
            if !keepWarm {
                teardownAudioLocked(resetEngine: false)
            }
            let fallbackText = fixed + open
            activeState = .converting(
                dictationId: id,
                generation: gen,
                fixed: fixed,
                open: open,
                keepWarm: keepWarm,
                targetPhase: targetPhase,
                reason: reason,
                bufferedSamples: []
            )
            beginConvertingBackgroundTaskLocked(dictationId: id, generation: gen)
            if !sessionAlive {
                publishStateLocked(
                    dictationId: id,
                    phase: .listening,
                    fixed: fixed,
                    open: open,
                    level: 0,
                    heard: !(fixed.isEmpty && open.isEmpty),
                    silenceMs: 0,
                    reason: nil,
                    bumpSeq: false
                )
            }
            if cachedOverlay.kind == .listening {
                setOverlayLocked(KeyTaoVoiceOverlayState(
                    kind: .converting,
                    fixed: fixed,
                    open: open,
                    level: 0
                ))
            }
            let rec = recognizer
            recognizerWorkInFlight += 1
            syncSnapshotsLocked()

            runBackground { [weak self] in
                guard let self else { return }
                let finalText: String
                do {
                    finalText = try rec.finishSession()
                } catch {
                    rec.cancelSession()
                    finalText = fallbackText
                }
                self.queue.async { [weak self] in
                    guard let self else { return }
                    self.recognizerWorkInFlight = max(0, self.recognizerWorkInFlight - 1)
                    guard case .converting(let cid, let cgen, _, _, let cKeepWarm, let cPhase, let cReason, _) = self.activeState,
                          cid == id && cgen == gen else {
                        self.syncSnapshotsLocked()
                        return
                    }
                    self.completeConvertingLocked(
                        dictationId: cid,
                        generation: cgen,
                        finalText: finalText,
                        keepWarm: cKeepWarm,
                        targetPhase: cPhase,
                        reason: cReason
                    )
                }
            }

        case .loadingAndRecording(let id, let gen, _, _, _, _):
            snapshotRecordingEndLocked()
            setActiveAudioLevelDictation(nil)
            let buffered = audioBridge.drainBufferAndDrop()
            if !keepWarm {
                teardownAudioLocked(resetEngine: false)
            }
            activeState = .converting(
                dictationId: id,
                generation: gen,
                fixed: "",
                open: "",
                keepWarm: keepWarm,
                targetPhase: targetPhase,
                reason: reason,
                bufferedSamples: buffered
            )
            beginConvertingBackgroundTaskLocked(dictationId: id, generation: gen)
            if !sessionAlive {
                publishStateLocked(
                    dictationId: id,
                    phase: .listening,
                    fixed: "",
                    open: "",
                    level: 0,
                    heard: false,
                    silenceMs: 0,
                    reason: nil,
                    bumpSeq: false
                )
            }
            if cachedOverlay.kind == .listening {
                setOverlayLocked(KeyTaoVoiceOverlayState(kind: .converting, fixed: "", open: "", level: 0))
            }
            syncSnapshotsLocked()

        case .converting, .idle:
            break
        }
    }

    private func completeConvertingLocked(
        dictationId: String,
        generation: UInt64,
        finalText: String,
        keepWarm: Bool,
        targetPhase: KeyTaoVoicePhase,
        reason: String
    ) {
        guard case .converting(let activeId, let activeGen, _, _, _, _, _, _) = activeState,
              activeId == dictationId && activeGen == generation else {
            return
        }

        let currentTime = now()
        activeState = .idle
        audioRestartCount = 0
        lastDictationEndedAt = currentTime

        if keepWarm && audio.isRunning && isEnabled() {
            sessionAlive = true
            warmExpiresAt = currentTime + KeyTaoVoiceConstants.warmSessionSeconds
        } else {
            if audio.isRunning {
                teardownAudioLocked(resetEngine: false)
            } else {
                sessionAlive = false
                warmExpiresAt = nil
            }
        }

        if !finalText.isEmpty {
            terminalText = TerminalTextRecord(
                dictationId: dictationId,
                publishedAt: currentTime,
                phase: targetPhase,
                fixed: finalText,
                reason: reason
            )
        } else {
            terminalText = nil
        }

        if cachedOverlay.kind == .listening || cachedOverlay.kind == .converting {
            setOverlayLocked(.hidden)
        }

        publishStateLocked(
            dictationId: dictationId,
            phase: targetPhase,
            fixed: finalText,
            open: "",
            level: 0,
            heard: false,
            silenceMs: 0,
            reason: reason,
            bumpSeq: true
        )
        emitDictationEndDiagnosticLocked(phase: targetPhase, reason: reason)
        endConvertingBackgroundTaskLocked()
        syncSnapshotsLocked()
    }

    private func cancelActiveDictationLocked(reason: String, endWarm: Bool) {
        let dictationId: String
        switch activeState {
        case .loadingAndRecording(let id, _, _, _, _, _):
            dictationId = id
        case .listening(let id, _, _, _, _, _, _, _, _, _):
            dictationId = id
        case .converting(let id, _, _, _, _, _, _, _):
            dictationId = id
        case .idle:
            return
        }

        snapshotRecordingEndLocked()
        setActiveAudioLevelDictation(nil)
        audioBridge.setDropping()
        activeGeneration &+= 1
        recognizer.cancelSession()
        activeState = .idle
        audioRestartCount = 0

        let currentTime = now()
        lastDictationEndedAt = currentTime
        terminalText = nil

        if endWarm {
            teardownAudioLocked(resetEngine: false)
        } else if audio.isRunning && isEnabled() {
            sessionAlive = true
            warmExpiresAt = currentTime + KeyTaoVoiceConstants.warmSessionSeconds
        } else {
            sessionAlive = false
            warmExpiresAt = nil
        }

        publishStateLocked(
            dictationId: dictationId,
            phase: .cancelled,
            fixed: "",
            open: "",
            level: 0,
            heard: false,
            silenceMs: 0,
            reason: reason,
            bumpSeq: true
        )
        emitDictationEndDiagnosticLocked(phase: .cancelled, reason: reason)
        endConvertingBackgroundTaskLocked()
    }

    private func abortConvertingLocked(reason: String, endWarm: Bool) {
        cancelActiveDictationLocked(reason: reason, endWarm: endWarm)
    }

    private func finishNoSpeechLocked(dictationId: String) {
        snapshotRecordingEndLocked()
        setActiveAudioLevelDictation(nil)
        audioBridge.setDropping()
        activeGeneration &+= 1
        recognizer.cancelSession()
        activeState = .idle
        audioRestartCount = 0

        let currentTime = now()
        lastDictationEndedAt = currentTime
        terminalText = nil

        if audio.isRunning && isEnabled() {
            sessionAlive = true
            warmExpiresAt = currentTime + KeyTaoVoiceConstants.warmSessionSeconds
        } else {
            sessionAlive = false
            warmExpiresAt = nil
        }

        if cachedOverlay.kind == .listening {
            setOverlayLocked(.hidden)
        }

        publishStateLocked(
            dictationId: dictationId,
            phase: .finished,
            fixed: "",
            open: "",
            level: 0,
            heard: false,
            silenceMs: 0,
            reason: "no_speech_6s",
            bumpSeq: true
        )
        emitDictationEndDiagnosticLocked(phase: .finished, reason: "no_speech_6s")
        syncSnapshotsLocked()
    }

    private func handleAudioRouteOrConfigChangeLocked() {
        guard sessionAlive else { return }
        if audio.isRunning {
            return
        }
        guard audioRestartCount < Self.maxAudioRestartsPerDictation else {
            handleFatalAudioEventLocked(reason: "route_change", resetEngine: false)
            return
        }
        audioRestartCount += 1
        do {
            try audio.ensureRunning { [weak self] samples, count in
                self?.audioBridge.push(samples: samples, count: count)
            }
            if !audio.isRunning {
                handleFatalAudioEventLocked(reason: "route_change", resetEngine: false)
            }
        } catch {
            handleFatalAudioEventLocked(reason: "route_change", resetEngine: false)
        }
    }

    private func handleFatalAudioEventLocked(reason: String, resetEngine: Bool) {
        if !sessionAlive && isIdleLocked() {
            if resetEngine {
                audio.stop(resetEngine: true)
            }
            return
        }
        snapshotRecordingEndLocked()
        teardownAudioLocked(resetEngine: resetEngine)
        switch activeState {
        case .listening:
            beginFinishLocked(reason: reason, keepWarm: false, targetPhase: .interrupted)
        case .loadingAndRecording(let id, _, _, _, _, _):
            setActiveAudioLevelDictation(nil)
            audioBridge.setDropping()
            activeGeneration &+= 1
            recognizer.cancelSession()
            activeState = .idle
            lastDictationEndedAt = now()
            terminalText = nil
            setOverlayLocked(.hidden)
            publishStateLocked(
                dictationId: id,
                phase: .interrupted,
                fixed: "",
                open: "",
                level: 0,
                heard: false,
                silenceMs: 0,
                reason: reason,
                bumpSeq: true
            )
            emitDictationEndDiagnosticLocked(phase: .interrupted, reason: reason)
        case .converting(let id, let gen, let fixed, let open, _, _, _, let buffered):
            activeState = .converting(
                dictationId: id,
                generation: gen,
                fixed: fixed,
                open: open,
                keepWarm: false,
                targetPhase: .interrupted,
                reason: reason,
                bufferedSamples: buffered
            )
            publishStateLocked(
                dictationId: id,
                phase: .listening,
                fixed: fixed,
                open: open,
                level: 0,
                heard: !(fixed.isEmpty && open.isEmpty),
                silenceMs: 0,
                reason: nil,
                bumpSeq: false
            )
        case .idle:
            publishStateLocked(
                dictationId: "",
                phase: .needsApp,
                fixed: "",
                open: "",
                level: 0,
                heard: false,
                silenceMs: 0,
                reason: reason,
                bumpSeq: true
            )
        }
        syncSnapshotsLocked()
    }

    private func closeRecognizerLocked(completion: (() -> Void)? = nil) {
        if recognizerWorkInFlight == 0 {
            setLoadedModelSpec(nil)
            recognizer.close()
            completion?()
            return
        }
        let rec = recognizer
        recognizerWorkInFlight += 1
        runBackground { [weak self] in
            self?.setLoadedModelSpec(nil)
            rec.close()
            guard let self else {
                completion?()
                return
            }
            self.queue.async { [weak self] in
                guard let self else {
                    completion?()
                    return
                }
                self.recognizerWorkInFlight = max(0, self.recognizerWorkInFlight - 1)
                self.syncSnapshotsLocked()
                completion?()
            }
        }
    }

    private func currentLoadedModelSpec() -> LoadedModelSpec? {
        loadedModelLock.lock()
        defer { loadedModelLock.unlock() }
        return loadedModelSpec
    }

    private func setLoadedModelSpec(_ spec: LoadedModelSpec?) {
        loadedModelLock.lock()
        loadedModelSpec = spec
        loadedModelLock.unlock()
    }

    private static func normalizedModelVersion(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private func endAllSessionsLocked(
        reason: String,
        closeRecognizer: Bool,
        onRecognizerClosed: (() -> Void)? = nil
    ) {
        let activeId: String?
        switch activeState {
        case .loadingAndRecording(let id, _, _, _, _, _),
             .listening(let id, _, _, _, _, _, _, _, _, _),
             .converting(let id, _, _, _, _, _, _, _):
            activeId = id
        case .idle:
            activeId = pendingAudioStart?.command.dictationId
        }

        let hadActiveDictation = !isIdleLocked()
        if hadActiveDictation {
            snapshotRecordingEndLocked()
        }
        setActiveAudioLevelDictation(nil)
        audioBridge.setDropping()
        activeGeneration &+= 1
        if hadActiveDictation {
            recognizer.cancelSession()
        }
        activeState = .idle
        let hadWarm = sessionAlive || audio.isRunning
        teardownAudioLocked(resetEngine: false)
        if hadActiveDictation {
            emitDictationEndDiagnosticLocked(phase: .cancelled, reason: reason)
        }
        let hadTerminalText = terminalText != nil
        terminalText = nil
        pendingPermissionDictationId = nil
        permissionDeniedSawBackground = false
        pendingAudioStart = nil
        setOverlayLocked(.hidden)

        let hadLeftoverWords: Bool = {
            if hadTerminalText { return true }
            if let existing = store.readState() {
                return !existing.fixed.isEmpty || !existing.open.isEmpty
            }
            return false
        }()

        if activeId != nil || hadWarm || hadLeftoverWords || reason == "app_terminate" {
            publishStateLocked(
                dictationId: activeId ?? "",
                phase: activeId != nil ? .cancelled : .needsApp,
                fixed: "",
                open: "",
                level: 0,
                heard: false,
                silenceMs: 0,
                reason: reason,
                bumpSeq: true
            )
        }
        endConvertingBackgroundTaskLocked()

        if closeRecognizer {
            closeRecognizerLocked(completion: onRecognizerClosed)
        } else {
            onRecognizerClosed?()
        }
    }

    private func tickLocked() {
        pollCommandLocked()
        let currentTime = now()

        if !isEnabled() {
            if sessionAlive || !isIdleLocked() || pendingAudioStart != nil
                || recognizer.isOpen || terminalText != nil {
                endAllSessionsLocked(reason: "disabled", closeRecognizer: true)
            }
            syncSnapshotsLocked()
            return
        }

        if let pending = pendingAudioStart,
           currentTime - pending.failedAt >= Self.maxActiveWaitSeconds {
            pendingAudioStart = nil
            setOverlayLocked(.hidden)
            publishStateLocked(
                dictationId: pending.command.dictationId,
                phase: .needsApp,
                fixed: "",
                open: "",
                level: 0,
                heard: false,
                silenceMs: 0,
                reason: "audio_start_failed",
                bumpSeq: true
            )
            syncSnapshotsLocked()
            return
        }

        // Check active dictation timeouts (6s no speech, 5m max duration).
        switch activeState {
        case .loadingAndRecording(let id, _, let startedAt, _, let noSpeechOrigin, _):
            if let origin = noSpeechOrigin, currentTime - origin >= KeyTaoVoiceConstants.noSpeechSeconds {
                finishNoSpeechLocked(dictationId: id)
                return
            }
            if currentTime - startedAt >= KeyTaoVoiceConstants.maxDictationSeconds {
                beginFinishLocked(reason: "max_duration_5m", keepWarm: true, targetPhase: .finished)
                return
            }

        case .listening(let id, _, let startedAt, _, let noSpeechOrigin, let heard, _, _, _, _):
            if !heard, let origin = noSpeechOrigin, currentTime - origin >= KeyTaoVoiceConstants.noSpeechSeconds {
                finishNoSpeechLocked(dictationId: id)
                return
            }
            if currentTime - startedAt >= KeyTaoVoiceConstants.maxDictationSeconds {
                beginFinishLocked(reason: "max_duration_5m", keepWarm: true, targetPhase: .finished)
                return
            }

        case .converting, .idle:
            break
        }

        // Scrub state.json once the keyboard claimed the final text or after 120s.
        if let term = terminalText {
            let claimed = store.isCommitted(dictationId: term.dictationId)
            let expired = currentTime - term.publishedAt >= KeyTaoVoiceConstants.maxUnclaimedFinishAgeSeconds
            if claimed || expired {
                terminalText = nil
                publishStateLocked(
                    dictationId: "",
                    phase: sessionAlive ? .idle : .needsApp,
                    fixed: "",
                    open: "",
                    level: 0,
                    heard: false,
                    silenceMs: 0,
                    reason: claimed ? "claimed" : "expired",
                    bumpSeq: false
                )
            }
        }

        if case .idle = activeState {
            // End warm session early if the installed model file disappeared, unless the same
            // model folder now points to a valid replacement version (e.g. TinyASR language change).
            if sessionAlive, let path = activeModelPath,
               KeyTaoVoiceModelPathValidator.validatedModelPath(path, modelsRoot: modelsRoot) == nil {
                if let replacement = KeyTaoVoiceModelPathValidator.replacementModelPath(for: path, modelsRoot: modelsRoot) {
                    activeModelPath = replacement
                    if recognizer.isOpen || recognizerWorkInFlight > 0 {
                        closeRecognizerLocked()
                    }
                } else {
                    endAllSessionsLocked(reason: "model_removed", closeRecognizer: true)
                    syncSnapshotsLocked()
                    return
                }
            }

            // Close recognizer 60s after the last dictation while keeping warm audio alive.
            if (recognizer.isOpen || recognizerWorkInFlight > 0),
               let endedAt = lastDictationEndedAt,
               currentTime - endedAt >= KeyTaoVoiceConstants.recognizerIdleSeconds {
                lastDictationEndedAt = nil
                closeRecognizerLocked()
            }

            // End warm session at 5 minutes.
            if sessionAlive, let expires = warmExpiresAt, currentTime >= expires {
                teardownAudioLocked(resetEngine: false)
                terminalText = nil
                publishStateLocked(
                    dictationId: "",
                    phase: .needsApp,
                    fixed: "",
                    open: "",
                    level: 0,
                    heard: false,
                    silenceMs: 0,
                    reason: "warm_timeout",
                    bumpSeq: true
                )
                syncSnapshotsLocked()
                return
            }

            // Refresh heartbeat while warm so keyboard sees isSessionFresh(now:) == true.
            if sessionAlive {
                if let term = terminalText {
                    publishStateLocked(
                        dictationId: term.dictationId,
                        phase: term.phase,
                        fixed: term.fixed,
                        open: "",
                        level: 0,
                        heard: false,
                        silenceMs: 0,
                        reason: term.reason,
                        bumpSeq: false
                    )
                } else {
                    publishStateLocked(
                        dictationId: "",
                        phase: .idle,
                        fixed: "",
                        open: "",
                        level: 0,
                        heard: false,
                        silenceMs: 0,
                        reason: nil,
                        bumpSeq: false
                    )
                }
            }
        } else if sessionAlive || isConvertingLocked {
            // Keep heartbeat fresh during long silent/loading/converting stretches.
            switch activeState {
            case .loadingAndRecording(let id, _, _, _, _, _) where sessionAlive:
                publishStateLocked(
                    dictationId: id, phase: .listening, fixed: "", open: "",
                    level: 0, heard: false, silenceMs: 0, reason: nil, bumpSeq: false
                )
            case .listening(let id, _, _, _, _, let heard, let fixed, let open, let level, let silenceMs) where sessionAlive:
                publishStateLocked(
                    dictationId: id, phase: .listening, fixed: fixed, open: open,
                    level: level, heard: heard, silenceMs: silenceMs, reason: nil, bumpSeq: false
                )
            case .converting(let id, _, let fixed, let open, _, _, _, _):
                publishStateLocked(
                    dictationId: id, phase: .listening, fixed: fixed, open: open,
                    level: 0, heard: !(fixed.isEmpty && open.isEmpty), silenceMs: 0,
                    reason: nil, bumpSeq: false
                )
            default:
                break
            }
        }

        syncSnapshotsLocked()
    }

    private var isConvertingLocked: Bool {
        if case .converting = activeState { return true }
        return false
    }

    private static func isConsumedPhase(_ phase: KeyTaoVoicePhase) -> Bool {
        switch phase {
        case .listening, .finished, .cancelled, .interrupted:
            return true
        case .idle, .needsApp:
            return false
        }
    }

    private func recordStartedDictationIdLocked(_ dictationId: String) {
        guard !dictationId.isEmpty else { return }
        if startedDictationIds.insert(dictationId).inserted {
            startedDictationOrder.append(dictationId)
            if startedDictationOrder.count > Self.maxStartedIdHistory {
                let removed = startedDictationOrder.removeFirst()
                startedDictationIds.remove(removed)
            }
        }
    }

    private func hasAlreadyStartedLocked(dictationId: String) -> Bool {
        guard !dictationId.isEmpty else { return false }
        if startedDictationIds.contains(dictationId) {
            return true
        }
        if store.isCommitted(dictationId: dictationId) {
            return true
        }
        if let prev = store.readState(),
           prev.dictationId == dictationId,
           Self.isConsumedPhase(prev.phase) {
            return true
        }
        return false
    }

    private func runningOverlayForDictationLocked(_ dictationId: String) -> KeyTaoVoiceOverlayState? {
        guard !dictationId.isEmpty else { return nil }
        switch activeState {
        case .loadingAndRecording(let id, _, _, _, _, _) where id == dictationId:
            return KeyTaoVoiceOverlayState(kind: .listening, fixed: "", open: "", level: 0)
        case .listening(let id, _, _, _, _, _, let fixed, let open, let level, _) where id == dictationId:
            return KeyTaoVoiceOverlayState(kind: .listening, fixed: fixed, open: open, level: level)
        case .converting(let id, _, let fixed, let open, _, _, _, _) where id == dictationId:
            return KeyTaoVoiceOverlayState(kind: .converting, fixed: fixed, open: open, level: 0)
        default:
            break
        }
        if pendingAudioStart?.command.dictationId == dictationId || pendingPermissionDictationId == dictationId {
            return KeyTaoVoiceOverlayState(kind: .listening, fixed: "", open: "", level: 0)
        }
        return nil
    }

    private func beginConvertingBackgroundTaskLocked(dictationId: String, generation: UInt64) {
        endConvertingBackgroundTaskLocked()
        guard let beginBackgroundTask else { return }
        endConvertingBackgroundTask = beginBackgroundTask { [weak self] in
            self?.handleConvertingBackgroundTaskExpired(dictationId: dictationId, generation: generation)
        }
    }

    private func endConvertingBackgroundTaskLocked() {
        let end = endConvertingBackgroundTask
        endConvertingBackgroundTask = nil
        end?()
    }

    private func runSyncOnQueue(_ block: () -> Void) {
        if DispatchQueue.getSpecific(key: Self.queueKey) != nil {
            block()
        } else {
            queue.sync(execute: block)
        }
    }

    private func handleConvertingBackgroundTaskExpired(dictationId: String, generation: UInt64) {
        runSyncOnQueue {
            self.expireConvertingLocked(dictationId: dictationId, generation: generation)
        }
    }

    private func expireConvertingLocked(dictationId: String, generation: UInt64) {
        guard case .converting(let activeId, let activeGen, let fixed, let open, _, _, _, _) = activeState,
              activeId == dictationId && activeGen == generation else {
            return
        }
        let wordsSoFar = fixed + open
        audioBridge.setDropping()
        activeGeneration &+= 1
        activeState = .idle
        audioRestartCount = 0

        let currentTime = now()
        lastDictationEndedAt = currentTime
        teardownAudioLocked(resetEngine: false)

        if !wordsSoFar.isEmpty {
            terminalText = TerminalTextRecord(
                dictationId: activeId,
                publishedAt: currentTime,
                phase: .interrupted,
                fixed: wordsSoFar,
                reason: "bg_task_expired"
            )
        } else {
            terminalText = nil
        }

        if cachedOverlay.kind == .listening || cachedOverlay.kind == .converting {
            setOverlayLocked(.hidden)
        }

        publishStateLocked(
            dictationId: activeId,
            phase: .interrupted,
            fixed: wordsSoFar,
            open: "",
            level: 0,
            heard: false,
            silenceMs: 0,
            reason: "bg_task_expired",
            bumpSeq: true
        )
        emitDictationEndDiagnosticLocked(phase: .interrupted, reason: "bg_task_expired")
        recognizer.cancelSession()
        endConvertingBackgroundTaskLocked()
        syncSnapshotsLocked()
    }

    private func recordSpeechTelemetryLocked(
        dictationId: String,
        update: KeyTaoVoiceSpeechUpdate,
        heard: Bool
    ) {
        guard var telemetry = dictationTelemetry, telemetry.dictationId == dictationId else {
            return
        }
        let t = now()
        telemetry.heard = telemetry.heard || heard
        telemetry.lastSilenceMs = update.silenceMs
        let clampedLevel: Float = update.level.isFinite ? min(1, max(0, update.level)) : 0
        telemetry.levelSamples.append((time: t, level: clampedLevel))
        let cutoff = t - Self.levelWindowSeconds
        if let firstKept = telemetry.levelSamples.firstIndex(where: { $0.time >= cutoff }),
           firstKept > 0 {
            telemetry.levelSamples.removeFirst(firstKept)
        }
        if telemetry.levelSamples.count > 256 {
            telemetry.levelSamples.removeFirst(telemetry.levelSamples.count - 256)
        }
        dictationTelemetry = telemetry
    }

    private func snapshotRecordingEndLocked() {
        guard var telemetry = dictationTelemetry else { return }
        if telemetry.recordingEndedAt == nil {
            telemetry.recordingEndedAt = now()
        }
        if telemetry.routeAtEnd == nil {
            telemetry.routeAtEnd = audioRouteProvider()
        }
        dictationTelemetry = telemetry
    }

    private func emitDictationEndDiagnosticLocked(phase: KeyTaoVoicePhase, reason: String) {
        guard let telemetry = dictationTelemetry else { return }
        dictationTelemetry = nil
        guard let onDictationEnded else { return }

        let endTime = now()
        let windowEnd = telemetry.recordingEndedAt ?? endTime
        let cutoff = windowEnd - Self.levelWindowSeconds
        let levels = telemetry.levelSamples
            .filter { $0.time >= cutoff && $0.time <= windowEnd + 0.05 }
            .map(\.level)
            .sorted()

        let minLevel = levels.first
        let maxLevel = levels.last
        let medianLevel: Float?
        if levels.isEmpty {
            medianLevel = nil
        } else if levels.count % 2 == 1 {
            medianLevel = levels[levels.count / 2]
        } else {
            medianLevel = (levels[levels.count / 2 - 1] + levels[levels.count / 2]) / 2.0
        }

        let route = telemetry.routeAtEnd ?? audioRouteProvider()
        let diagnostic = KeyTaoVoiceEndDiagnostic(
            phase: phase,
            reason: reason,
            seconds: max(0, endTime - telemetry.startedAt),
            heard: telemetry.heard,
            lastSilenceMs: telemetry.lastSilenceMs,
            level3sMin: minLevel,
            level3sMedian: medianLevel,
            level3sMax: maxLevel,
            level3sCount: levels.count,
            audioRoute: route
        )
        onDictationEnded(diagnostic)
    }

    private func teardownAudioLocked(resetEngine: Bool) {
        audioBridge.setDropping()
        if audio.isRunning || sessionAlive {
            audio.stop(resetEngine: resetEngine)
        }
        sessionAlive = false
        warmExpiresAt = nil
        audioRestartCount = 0
    }

    private func isIdleLocked() -> Bool {
        if case .idle = activeState { return true }
        return false
    }

    private func isCommandFresh(_ cmd: KeyTaoVoiceCommand, now: Double) -> Bool {
        let age = now - cmd.requestedAt
        return age <= Self.maxCommandAgeSeconds && age >= -Self.maxCommandAgeSeconds
    }

    private func matchesActiveDictation(_ dictationId: String) -> Bool {
        let currentId: String?
        switch activeState {
        case .loadingAndRecording(let id, _, _, _, _, _),
             .listening(let id, _, _, _, _, _, _, _, _, _),
             .converting(let id, _, _, _, _, _, _, _):
            currentId = id
        case .idle:
            currentId = nil
        }
        guard let currentId else { return false }
        return dictationId.isEmpty || dictationId == currentId
    }

    private func publishStateLocked(
        dictationId: String,
        phase: KeyTaoVoicePhase,
        fixed: String,
        open: String,
        level: Float,
        heard: Bool,
        silenceMs: UInt32,
        reason: String?,
        bumpSeq: Bool
    ) {
        if bumpSeq {
            currentSeq += 1
        }
        let t = now()
        let publishedAlive = sessionAlive || (phase == .listening && isConvertingLocked)
        let state = KeyTaoVoiceState(
            seq: currentSeq,
            dictationId: dictationId,
            phase: phase,
            fixed: fixed,
            open: open,
            level: level,
            heard: heard,
            silenceMs: silenceMs,
            sessionAlive: publishedAlive,
            audioReady: sessionAlive && audio.isRunning,
            heartbeat: publishedAlive ? t : 0,
            updatedAt: t,
            warmExpiresAt: sessionAlive ? warmExpiresAt : nil,
            reason: reason
        )
        try? store.writeState(state)
        if bumpSeq {
            postStateNotification()
        }
    }

    private func setOverlayLocked(_ state: KeyTaoVoiceOverlayState, force: Bool = false) {
        snapshotLock.lock()
        let changed = cachedOverlay != state
        cachedOverlay = state
        snapshotLock.unlock()
        if force || changed || state.kind == .hidden {
            onOverlayChange(state)
        }
    }

    private func syncSnapshotsLocked() {
        let recording = !isIdleLocked()
        let snap = KeyTaoVoiceStatusSnapshot(
            enabled: isEnabled(),
            permission: permissionProvider(),
            warmUntil: sessionAlive ? warmExpiresAt : nil,
            recording: recording
        )
        snapshotLock.lock()
        cachedStatus = snap
        snapshotLock.unlock()

        let needsMaintenance = sessionAlive || recording || recognizer.isOpen || recognizerWorkInFlight > 0 || terminalText != nil || pendingAudioStart != nil
        if needsMaintenance != lastMaintenanceNeeded {
            lastMaintenanceNeeded = needsMaintenance
            onMaintenanceNeededChange(needsMaintenance)
        }

        let needsCommandPoll = recording || pendingAudioStart != nil
        if needsCommandPoll != lastCommandPollNeeded {
            lastCommandPollNeeded = needsCommandPoll
            onCommandPollNeededChange?(needsCommandPoll)
        }
    }
}
