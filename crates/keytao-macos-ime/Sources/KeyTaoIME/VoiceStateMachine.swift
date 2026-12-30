import Foundation

// MARK: - Objective-C Exception & IMKit Client Identity Helpers

@_silgen_name("keytao_objc_try_catch")
private func keytao_objc_try_catch(
    _ block: @convention(block) () -> Void
) -> ObjCBool

@_silgen_name("keytao_objc_is_equal")
private func keytao_objc_is_equal(
    _ a: UnsafeRawPointer,
    _ b: UnsafeRawPointer
) -> ObjCBool

@_silgen_name("keytao_objc_copy_unique_client_id")
private func keytao_objc_copy_unique_client_id(
    _ client: UnsafeRawPointer
) -> UnsafeMutablePointer<CChar>?

/// Executes `body` inside an Objective-C `@try/@catch (NSException *)` boundary.
/// Returns `true` if `body` completed normally, or `false` if an `NSException` was caught.
@discardableResult
func withObjCExceptionCatch(_ body: () -> Void) -> Bool {
    keytao_objc_try_catch(body).boolValue
}

/// Queries `IMKTextInput.uniqueClientIdentifierString()` safely (catching `NSException`).
/// Returns a non-empty identifier string, or `nil` if unsupported, empty, or raised.
func voiceClientUniqueIdentifier(_ client: AnyObject) -> String? {
    let raw = Unmanaged.passUnretained(client).toOpaque()
    guard let ptr = keytao_objc_copy_unique_client_id(raw) else { return nil }
    defer { free(ptr) }
    let value = String(cString: ptr)
    return value.isEmpty ? nil : value
}

/// Compares two IMKit client references according to macOS system identity:
/// 1. Same object (`===`),
/// 2. Objective-C `isEqual:` (catching any `NSException`),
/// 3. Same non-empty `uniqueClientIdentifierString()` (only queried when both
///    object identity and `isEqual:` differ).
///
/// Optional lazy identifier providers let callers reuse an owner's cached
/// identifier from the start of a dictation without repeating cross-process IPC.
func sameVoiceClient(
    _ a: AnyObject?,
    _ b: AnyObject?,
    aIdentifier: (() -> String?)? = nil,
    bIdentifier: (() -> String?)? = nil
) -> Bool {
    guard let a, let b else { return false }
    if a === b { return true }
    let rawA = Unmanaged.passUnretained(a).toOpaque()
    let rawB = Unmanaged.passUnretained(b).toOpaque()
    if keytao_objc_is_equal(rawA, rawB).boolValue {
        return true
    }
    let idA = aIdentifier != nil ? aIdentifier!() : voiceClientUniqueIdentifier(a)
    guard let idA, !idA.isEmpty else { return false }
    let idB = bIdentifier != nil ? bIdentifier!() : voiceClientUniqueIdentifier(b)
    guard let idB, !idB.isEmpty else { return false }
    return idA == idB
}

enum VoicePhase: String, Codable, Equatable {
    case hidden
    case starting
    case listening
    case converting
    case noPermission = "no_permission"
    case noMicrophone = "no_microphone"
    case noModel = "no_model"
    case failed

    var isError: Bool {
        switch self {
        case .noPermission, .noMicrophone, .noModel, .failed:
            return true
        case .hidden, .starting, .listening, .converting:
            return false
        }
    }

    var isDictating: Bool {
        self == .starting || self == .listening || self == .converting
    }

    var isCapturingAudio: Bool {
        self == .starting || self == .listening
    }
}

struct VoiceView: Codable, Equatable {
    var epoch: UInt64
    var dictation: UInt64
    var phase: VoicePhase
    var text: String
    var level: Float

    static let hidden = VoiceView(epoch: 0, dictation: 0, phase: .hidden, text: "", level: 0)
}

enum VoicePermissionKind: Equatable {
    case microphone
    case speechRecognition

    var systemSettingsURL: URL {
        switch self {
        case .microphone:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!
        case .speechRecognition:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition")!
        }
    }
}

enum VoicePermissionState: Equatable {
    case authorized
    case notDetermined
    case denied
}

enum VoicePermissionDecision: Equatable {
    case grant
    case requestMicrophone
    case requestSpeechRecognition
    case deny(VoicePermissionKind)
}

enum VoicePermissionPolicy {
    /// Evaluates macOS microphone and speech-recognition permission states.
    /// Speech recognition permission is only checked for the `system` engine.
    static func evaluate(
        engine: KeyTaoVoiceEngine,
        microphone: VoicePermissionState,
        speechRecognition: VoicePermissionState
    ) -> VoicePermissionDecision {
        switch microphone {
        case .notDetermined:
            return .requestMicrophone
        case .denied:
            return .deny(.microphone)
        case .authorized:
            break
        }
        guard engine == .system else {
            return .grant
        }
        switch speechRecognition {
        case .notDetermined:
            return .requestSpeechRecognition
        case .denied:
            return .deny(.speechRecognition)
        case .authorized:
            return .grant
        }
    }
}

/// Small common protocol implemented by both the macOS system speech recognizer
/// engine and the SenseVoice helper C-FFI engine.
protocol VoiceRecognitionBackend: AnyObject {
    var kind: KeyTaoVoiceEngine { get }
    var isAvailable: Bool { get }
    var isActive: Bool { get }
    var isListening: Bool { get }
    func toggle(now: TimeInterval)
    func pushAudio(samples: UnsafeBufferPointer<Int16>, level: Float)
    func cancel(now: TimeInterval)
    func dismissError(now: TimeInterval)
    func tick(now: TimeInterval)
    func view(now: TimeInterval) -> VoiceView
    func takeText() -> String?
    func handleDeviceChange(hasInputDevice: Bool, now: TimeInterval)
    func handleRecorderError(hasInputDevice: Bool, now: TimeInterval)
    func setManualStopTailActive(_ active: Bool)
    func shutdown()
}

extension VoiceRecognitionBackend {
    func setManualStopTailActive(_ active: Bool) {}
}

/// Pure, clock-driven state machine for macOS `SFSpeechRecognizer` (`system` engine).
///
/// End rules (per `pc-voice-contract.md`, `pc-voice-mac.md`, and `pc-voice-amend-1.md`):
/// - 2 s after the last change of partial text -> `endAudio`, enter `converting`
/// - 6 s without any text -> `endAudio`, enter `converting` (empty end if no text arrives)
/// - 55 s when NOT running on-device -> `endAudio`, enter `converting` (Apple server limit)
/// - `toggle` during `listening` -> `endAudio`, enter `converting`
/// - `toggle` during `converting` -> no-op
/// - At most 3 s in `converting` waiting for the final text, else fall back to last partial text
/// - Any error with text already recognized delivers that text instead of showing error phase
/// - Unconsumed `completedText` survives a quick new `toggle` until fetched by `takeText()`
/// - Error phases auto-hide after 4 s or on the next key
struct SystemVoiceStateMachine {
    static let pauseAfterTextSeconds: TimeInterval = 2.0
    static let silenceWithoutTextSeconds: TimeInterval = 6.0
    static let serverRequestLimitSeconds: TimeInterval = 55.0
    static let finalWaitTimeoutSeconds: TimeInterval = 3.0
    static let errorHideSeconds: TimeInterval = 4.0

    enum Action: Equatable {
        case startRecognition(id: UInt64)
        case endAudio(id: UInt64)
        case cancelRecognition(id: UInt64)
    }

    private enum Stage: Equatable {
        case idle
        case listening(
            id: UInt64,
            startedAt: TimeInterval,
            lastTextChangeAt: TimeInterval?,
            onDevice: Bool,
            deferAutoEnd: Bool
        )
        case converting(id: UInt64, since: TimeInterval, fromSilenceTimeout: Bool)
        case error(since: TimeInterval)
    }

    private var epoch: UInt64 = 0
    private var dictation: UInt64 = 0
    private var phase: VoicePhase = .hidden
    private var text: String = ""
    private var level: Float = 0
    private var stage: Stage = .idle
    private var completedText: String?

    var isActive: Bool {
        stage != .idle || phase != .hidden
    }

    var isListening: Bool {
        if case .listening = stage { return true }
        return false
    }

    var currentDictationID: UInt64 { dictation }

    mutating func view(now: TimeInterval) -> (VoiceView, [Action]) {
        let actions = tick(now: now)
        let snapshot = VoiceView(
            epoch: epoch,
            dictation: dictation,
            phase: phase,
            text: text,
            level: level
        )
        return (snapshot, actions)
    }

    mutating func toggle(
        recognizerAvailable: Bool,
        onDevice: Bool = true,
        now: TimeInterval
    ) -> [Action] {
        var actions = tick(now: now)
        switch stage {
        case .converting:
            // Contract: toggle during Converting does nothing.
            return actions
        case let .listening(id, _, _, _, _):
            level = 0
            stage = .converting(id: id, since: now, fromSilenceTimeout: text.isEmpty)
            setPhase(.converting)
            actions.append(.endAudio(id: id))
            return actions
        case .idle, .error:
            // Rule 6: preserve any unconsumed `completedText` until fetched by `takeText()`.
            dictation &+= 1
            let id = dictation
            guard recognizerAvailable else {
                setError(.failed, now: now)
                return actions
            }
            text = ""
            level = 0
            stage = .listening(
                id: id,
                startedAt: now,
                lastTextChangeAt: nil,
                onDevice: onDevice,
                deferAutoEnd: false
            )
            phase = .listening
            epoch &+= 1
            actions.append(.startRecognition(id: id))
            return actions
        }
    }

    mutating func onPartialResult(
        id: UInt64,
        text nextText: String,
        isFinal: Bool,
        now: TimeInterval
    ) -> [Action] {
        guard id == dictation else { return [] }
        switch stage {
        case let .listening(lid, startedAt, lastTextChangeAt, onDevice, deferAutoEnd) where lid == id:
            var updatedLastChange = lastTextChangeAt
            if !nextText.isEmpty && nextText != text {
                text = nextText
                updatedLastChange = now
            }
            if isFinal {
                let finalText = !nextText.isEmpty ? nextText : text
                if !finalText.isEmpty {
                    completedText = finalText
                }
                setHiddenIdle()
                return []
            }
            stage = .listening(
                id: lid,
                startedAt: startedAt,
                lastTextChangeAt: updatedLastChange,
                onDevice: onDevice,
                deferAutoEnd: deferAutoEnd
            )
            return []

        case let .converting(cid, _, _) where cid == id:
            if !nextText.isEmpty {
                text = nextText
            }
            if isFinal {
                let finalText = !nextText.isEmpty ? nextText : text
                if !finalText.isEmpty {
                    completedText = finalText
                }
                setHiddenIdle()
            }
            return []

        default:
            return []
        }
    }

    mutating func setManualStopTailActive(_ active: Bool) {
        guard case let .listening(id, startedAt, lastTextChangeAt, onDevice, _) = stage else {
            return
        }
        stage = .listening(
            id: id,
            startedAt: startedAt,
            lastTextChangeAt: lastTextChangeAt,
            onDevice: onDevice,
            deferAutoEnd: active
        )
    }

    mutating func onAudioLevel(id: UInt64, level nextLevel: Float) {
        guard case let .listening(lid, _, _, _, _) = stage, lid == id else { return }
        level = nextLevel.isFinite ? min(max(nextLevel, 0), 1) : 0
    }

    mutating func onRecognitionError(
        id: UInt64,
        isNoSpeechOrCancel: Bool,
        now: TimeInterval
    ) -> [Action] {
        guard id == dictation else { return [] }
        switch stage {
        case let .converting(cid, _, fromSilenceTimeout) where cid == id:
            if !text.isEmpty {
                // Rule 9: deliver already-recognized text instead of showing an error.
                completedText = text
                setHiddenIdle()
            } else if fromSilenceTimeout || isNoSpeechOrCancel {
                setHiddenIdle()
            } else {
                setError(.failed, now: now)
            }
            return []

        case let .listening(lid, _, _, _, _) where lid == id:
            if !text.isEmpty {
                // Rule 9: deliver already-recognized text instead of showing an error.
                completedText = text
                setHiddenIdle()
            } else if isNoSpeechOrCancel {
                setHiddenIdle()
            } else {
                setError(.failed, now: now)
            }
            return []

        default:
            return []
        }
    }

    mutating func onDeviceChange(hasInputDevice: Bool, now: TimeInterval) -> [Action] {
        guard case let .listening(id, _, _, _, _) = stage else { return [] }
        if !hasInputDevice && text.isEmpty {
            setError(.noMicrophone, now: now)
            return [.cancelRecognition(id: id)]
        }
        // End as if the pause had come; never restart.
        level = 0
        stage = .converting(id: id, since: now, fromSilenceTimeout: text.isEmpty)
        setPhase(.converting)
        return [.endAudio(id: id)]
    }

    mutating func onRecorderError(hasInputDevice: Bool, now: TimeInterval) -> [Action] {
        guard case let .listening(id, _, _, _, _) = stage else { return [] }
        if !text.isEmpty {
            // Rule 9 + 10: an error with recognized text delivers that text.
            completedText = text
            setHiddenIdle()
            return [.cancelRecognition(id: id)]
        }
        setError(hasInputDevice ? .failed : .noMicrophone, now: now)
        return [.cancelRecognition(id: id)]
    }

    @discardableResult
    mutating func setError(_ errorPhase: VoicePhase, now: TimeInterval) -> [Action] {
        var actions: [Action] = []
        switch stage {
        case let .listening(id, _, _, _, _), let .converting(id, _, _):
            actions.append(.cancelRecognition(id: id))
        case .idle, .error:
            break
        }
        text = ""
        level = 0
        stage = .error(since: now)
        setPhase(errorPhase)
        return actions
    }

    mutating func tick(now: TimeInterval) -> [Action] {
        switch stage {
        case .idle:
            return []
        case let .listening(id, startedAt, lastTextChangeAt, onDevice, deferAutoEnd):
            if deferAutoEnd {
                return []
            }
            // Server-backed SFSpeechRecognizer has an ~1-minute per-request limit;
            // end cleanly at 55 s like a pause. On-device recognition has no such cap.
            if !onDevice && now - startedAt >= Self.serverRequestLimitSeconds {
                level = 0
                stage = .converting(id: id, since: now, fromSilenceTimeout: text.isEmpty)
                setPhase(.converting)
                return [.endAudio(id: id)]
            }
            if let lastTextChangeAt, now - lastTextChangeAt >= Self.pauseAfterTextSeconds {
                level = 0
                stage = .converting(id: id, since: now, fromSilenceTimeout: false)
                setPhase(.converting)
                return [.endAudio(id: id)]
            }
            if lastTextChangeAt == nil && text.isEmpty && now - startedAt >= Self.silenceWithoutTextSeconds {
                level = 0
                stage = .converting(id: id, since: now, fromSilenceTimeout: true)
                setPhase(.converting)
                return [.endAudio(id: id)]
            }
            return []
        case let .converting(id, since, _):
            if now - since >= Self.finalWaitTimeoutSeconds {
                if !text.isEmpty {
                    completedText = text
                }
                setHiddenIdle()
                return [.cancelRecognition(id: id)]
            }
            return []
        case let .error(since):
            if now - since >= Self.errorHideSeconds {
                setHiddenIdle()
            }
            return []
        }
    }

    mutating func cancel() -> [Action] {
        completedText = nil
        var actions: [Action] = []
        switch stage {
        case let .listening(id, _, _, _, _), let .converting(id, _, _):
            actions.append(.cancelRecognition(id: id))
        case .idle, .error:
            break
        }
        setHiddenIdle()
        return actions
    }

    mutating func dismissError() {
        if case .error = stage {
            setHiddenIdle()
        }
    }

    mutating func takeText() -> String? {
        let result = completedText
        completedText = nil
        return result
    }

    private mutating func setPhase(_ next: VoicePhase) {
        if phase != next {
            phase = next
            epoch &+= 1
        }
    }

    private mutating func setHiddenIdle() {
        text = ""
        level = 0
        stage = .idle
        if phase != .hidden {
            phase = .hidden
            epoch &+= 1
        }
    }
}

/// Pure, value-returning session policy governing shortcut/Esc swallowing,
/// password fields, strong client ownership + 300 ms unknown-field timeout,
/// two-step composition coexistence, and 10 s refusal retry.
///
/// Never invokes external closures while mutating so reentrant IMKit callbacks
/// cannot trigger Swift Law-of-Exclusivity violations.
struct VoiceSessionPolicy {
    static let pendingCommitTimeoutSeconds: TimeInterval = 10.0
    static let unknownFieldTimeoutSeconds: TimeInterval = 0.3
    static let errorHideSeconds: TimeInterval = 4.0

    /// Strongly retains the owning IMKit client object while the dictation lives
    /// so its memory address can never be reused by a new client (preventing ABA reuse),
    /// carries the session generation ID, and lazily caches `uniqueClientIdentifierString()`
    /// once if pointer identity and `isEqual:` ever differ.
    struct Owner: Equatable {
        private final class ClientIdentifierCache {
            private let client: AnyObject
            private var resolved = false
            private var cached: String?

            init(client: AnyObject) {
                self.client = client
            }

            func value() -> String? {
                if !resolved {
                    cached = voiceClientUniqueIdentifier(client)
                    resolved = true
                }
                return cached
            }
        }

        let client: AnyObject
        let hostPID: Int32
        let sessionID: UInt64
        private let identifierCache: ClientIdentifierCache

        init(client: AnyObject, hostPID: Int32, sessionID: UInt64 = 0) {
            self.client = client
            self.hostPID = hostPID
            self.sessionID = sessionID
            self.identifierCache = ClientIdentifierCache(client: client)
        }

        func resolveClientIdentifier() -> String? {
            identifierCache.value()
        }

        static func == (lhs: Owner, rhs: Owner) -> Bool {
            lhs.sessionID == rhs.sessionID
                && lhs.hostPID == rhs.hostPID
                && sameVoiceClient(
                    lhs.client,
                    rhs.client,
                    aIdentifier: lhs.resolveClientIdentifier,
                    bIdentifier: rhs.resolveClientIdentifier
                )
        }
    }

    struct LocalError: Equatable {
        let phase: VoicePhase
        let since: TimeInterval
        let permissionKind: VoicePermissionKind
        let epoch: UInt64
    }

    struct PendingCommit: Equatable {
        let text: String
        let readySince: TimeInterval
        let owner: Owner
        var compositionCommitRequested: Bool = false
        var writeFirstAttemptAt: TimeInterval? = nil
    }

    enum KeyDecision: Equatable {
        case passThrough
        case swallow
        case toggleVoice
        case cancelVoice
    }

    enum ContextDecision: Equatable {
        case valid
        case unknownFieldWait
        case cancel
    }

    enum PendingCommitAction: Equatable {
        case none
        case commitComposition
        case writeText(PendingCommit)
    }

    private(set) var owner: Owner?
    private(set) var localError: LocalError?
    private(set) var pendingCommit: PendingCommit?
    private(set) var unknownFieldSince: TimeInterval?
    private var localEpoch: UInt64 = 1_000_000
    private var swallowedKeyCodes: Set<UInt16> = []

    var hasPendingCommit: Bool { pendingCommit != nil }
    var hasSwallowedKeys: Bool { !swallowedKeyCodes.isEmpty }

    var permissionKindForSettings: VoicePermissionKind {
        localError?.permissionKind ?? .microphone
    }

    func isKeySwallowed(_ keyCode: UInt16) -> Bool {
        swallowedKeyCodes.contains(keyCode)
    }

    mutating func setOwner(_ owner: Owner?) {
        self.owner = owner
        if owner == nil {
            unknownFieldSince = nil
        }
    }

    mutating func setLocalError(
        _ phase: VoicePhase,
        permissionKind: VoicePermissionKind = .microphone,
        now: TimeInterval
    ) {
        localEpoch &+= 1
        localError = LocalError(
            phase: phase,
            since: now,
            permissionKind: permissionKind,
            epoch: localEpoch
        )
    }

    mutating func clearLocalError() {
        localError = nil
    }

    mutating func enqueuePendingCommit(text: String, now: TimeInterval) {
        guard !text.isEmpty, let owner else { return }
        pendingCommit = PendingCommit(text: text, readySince: now, owner: owner)
    }

    mutating func clearSwallowedKeys() {
        swallowedKeyCodes.removeAll()
    }

    /// Resets dictation session state without clearing `swallowedKeyCodes` (Rule 5:
    /// swallowed shortcut/Esc keys stay in their own set until keyUp or focus loss).
    mutating func resetSession() {
        owner = nil
        localError = nil
        pendingCommit = nil
        unknownFieldSince = nil
    }

    /// The input menu can outlive its field, and IMKit does not always deactivate the
    /// controller of a program that went to the background. A click counts only for the
    /// controller with the focus, and a start only for a field of the program in front.
    static func acceptsMenuClick(
        controllerHasFocus: Bool,
        ownsSession: Bool,
        clientBundle: String?,
        hostBundle: String?
    ) -> Bool {
        controllerHasFocus
            && (ownsSession || (clientBundle != nil && clientBundle == hostBundle))
    }

    /// Evaluates a voice trigger (shortcut or input menu click) without touching
    /// `swallowedKeyCodes`.
    func decideVoiceTrigger(
        isSecureInput: Bool,
        voiceAvailable: Bool,
        activePhase: VoicePhase
    ) -> KeyDecision {
        if isSecureInput {
            // Password/PIN field: trigger does nothing; active dictation must cancel.
            if activePhase != .hidden || pendingCommit != nil {
                return .cancelVoice
            }
            return .passThrough
        }

        guard voiceAvailable || activePhase.isDictating else {
            // Helper missing and no active dictation -> voice does not exist.
            return .passThrough
        }
        return .toggleVoice
    }

    /// Evaluates a keyDown event against active dictation / error / secure input state.
    mutating func handleKeyDown(
        keyCode: UInt16,
        isRepeat: Bool,
        isVoiceShortcut: Bool,
        isEscape: Bool,
        isSecureInput: Bool,
        voiceAvailable: Bool,
        activePhase: VoicePhase
    ) -> KeyDecision {
        // Auto-repeats of a key already swallowed in this field (e.g. held Esc after cancel)
        // stay swallowed until key-up or focus loss (Rule 5).
        if isRepeat && swallowedKeyCodes.contains(keyCode) {
            return .swallow
        }

        if isVoiceShortcut {
            let decision = decideVoiceTrigger(
                isSecureInput: isSecureInput,
                voiceAvailable: voiceAvailable,
                activePhase: activePhase
            )
            if decision == .toggleVoice {
                swallowedKeyCodes.insert(keyCode)
                return isRepeat ? .swallow : .toggleVoice
            }
            return decision
        }

        if isSecureInput {
            // Password/PIN field: shortcut does nothing; active dictation must cancel.
            if activePhase != .hidden || pendingCommit != nil {
                return .cancelVoice
            }
            return .passThrough
        }

        if isEscape && activePhase.isDictating {
            swallowedKeyCodes.insert(keyCode)
            return isRepeat ? .swallow : .cancelVoice
        }

        if activePhase.isError {
            localError = nil
            // Caller also dismisses backend error; key itself passes through untouched.
            return .passThrough
        }

        return .passThrough
    }

    /// Swallows the matching keyUp of a previously swallowed voice shortcut or Esc.
    mutating func handleKeyUp(keyCode: UInt16) -> Bool {
        swallowedKeyCodes.remove(keyCode) != nil
    }

    /// Returns whether the floating bar should be visible right now.
    /// Hidden while idle, while starting (before helper `ready`), and whenever a
    /// composition or marked text is open.
    static func shouldShowBar(phase: VoicePhase, hasComposition: Bool) -> Bool {
        phase != .hidden && phase != .starting && !hasComposition
    }

    /// Evaluates current focus/client/security state against the owning session (Rules 3 & 4).
    /// - Client changed, deactivated, host changed, or secure input -> `.cancel` immediately.
    /// - Client temporarily unknown (`nil`) -> `.unknownFieldWait` (no writes), then `.cancel`
    ///   once unknown for >= 300 ms.
    mutating func evaluateContext(
        now: TimeInterval,
        isActive: Bool,
        currentClient: AnyObject?,
        currentHostPID: Int32?,
        isSecureInput: Bool
    ) -> ContextDecision {
        guard let owner else {
            unknownFieldSince = nil
            return .valid
        }
        if !isActive || isSecureInput {
            unknownFieldSince = nil
            return .cancel
        }
        if let currentHostPID, currentHostPID != owner.hostPID {
            unknownFieldSince = nil
            return .cancel
        }
        guard let currentClient else {
            if let since = unknownFieldSince {
                if now - since + 1e-9 >= Self.unknownFieldTimeoutSeconds {
                    unknownFieldSince = nil
                    return .cancel
                }
            } else {
                unknownFieldSince = now
            }
            return .unknownFieldWait
        }
        if !sameVoiceClient(owner.client, currentClient, aIdentifier: owner.resolveClientIdentifier) {
            unknownFieldSince = nil
            return .cancel
        }
        unknownFieldSince = nil
        return .valid
    }

    /// Advances the local error auto-hide timer.
    mutating func tickLocalError(now: TimeInterval) {
        if let err = localError, now - err.since >= Self.errorHideSeconds {
            localError = nil
        }
    }

    /// Decides what pending-commit action (if any) the coordinator should execute next (Rule 1 & 2).
    /// - Step (a): While a composition is open, waits up to 10 s, then returns `.commitComposition`
    ///   alone without touching the voice text.
    /// - Step (b): When no composition is open and the field is valid, takes the `PendingCommit`
    ///   OUT of `pendingCommit` BEFORE returning `.writeText(pending)` so any reentrant entry into
    ///   the coordinator during `insertText` finds nothing to write. Starts the 10 s refusal-retry
    ///   clock on the FIRST attempt of this step.
    mutating func nextPendingCommitAction(
        now: TimeInterval,
        hasComposition: Bool,
        canWriteField: Bool
    ) -> PendingCommitAction {
        guard var pending = pendingCommit else { return .none }
        guard canWriteField else { return .none }

        if hasComposition {
            if !pending.compositionCommitRequested
                && now - pending.readySince >= Self.pendingCommitTimeoutSeconds {
                pending.compositionCommitRequested = true
                pendingCommit = pending
                return .commitComposition
            }
            return .none
        }

        if pending.writeFirstAttemptAt == nil {
            pending.writeFirstAttemptAt = now
        }
        pendingCommit = nil
        return .writeText(pending)
    }

    /// Restores a `PendingCommit` after a definite "could not write" refusal (Rules 1b & 2),
    /// preserving its original `writeFirstAttemptAt` timestamp. Drops it once 10 s have elapsed
    /// since the FIRST write attempt of step (b), or if session ownership changed while writing.
    /// Returns `true` if kept for retry, `false` if dropped.
    @discardableResult
    mutating func restoreRefusedPendingCommit(_ pending: PendingCommit, now: TimeInterval) -> Bool {
        guard owner == pending.owner, pendingCommit == nil else {
            return false
        }
        let firstAttempt = pending.writeFirstAttemptAt ?? now
        if now - firstAttempt >= Self.pendingCommitTimeoutSeconds {
            return false
        }
        var restored = pending
        restored.writeFirstAttemptAt = firstAttempt
        pendingCommit = restored
        return true
    }

    /// Computes effective view combining local error overlay and backend view.
    func effectiveView(backendView: VoiceView) -> VoiceView {
        if let err = localError {
            return VoiceView(
                epoch: err.epoch,
                dictation: backendView.dictation,
                phase: err.phase,
                text: "",
                level: 0
            )
        }
        return backendView
    }
}
