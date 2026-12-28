import Foundation

enum VoicePhase: String, Codable, Equatable {
    case hidden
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
        case .hidden, .listening, .converting:
            return false
        }
    }

    var isDictating: Bool {
        self == .listening || self == .converting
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
    func shutdown()
}

/// Pure, clock-driven state machine for macOS `SFSpeechRecognizer` (`system` engine).
///
/// End rules (per `pc-voice-contract.md` and `pc-voice-mac.md`):
/// - 2 s after the last change of partial text -> `endAudio`, enter `converting`
/// - 6 s without any text -> `endAudio`, enter `converting` (empty end if no text arrives)
/// - `toggle` during `listening` -> `endAudio`, enter `converting`
/// - `toggle` during `converting` -> no-op
/// - At most 3 s in `converting` waiting for the final text, else fall back to last partial text
/// - Error phases auto-hide after 4 s or on the next key
struct SystemVoiceStateMachine {
    static let pauseAfterTextSeconds: TimeInterval = 2.0
    static let silenceWithoutTextSeconds: TimeInterval = 6.0
    static let finalWaitTimeoutSeconds: TimeInterval = 3.0
    static let errorHideSeconds: TimeInterval = 4.0

    enum Action: Equatable {
        case startRecognition(id: UInt64)
        case endAudio(id: UInt64)
        case cancelRecognition(id: UInt64)
    }

    private enum Stage: Equatable {
        case idle
        case listening(id: UInt64, startedAt: TimeInterval, lastTextChangeAt: TimeInterval?)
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

    mutating func toggle(recognizerAvailable: Bool, now: TimeInterval) -> [Action] {
        var actions = tick(now: now)
        switch stage {
        case .converting:
            // Contract: toggle during Converting does nothing.
            return actions
        case let .listening(id, _, _):
            level = 0
            stage = .converting(id: id, since: now, fromSilenceTimeout: text.isEmpty)
            setPhase(.converting)
            actions.append(.endAudio(id: id))
            return actions
        case .idle, .error:
            completedText = nil
            dictation &+= 1
            let id = dictation
            guard recognizerAvailable else {
                setError(.failed, now: now)
                return actions
            }
            text = ""
            level = 0
            stage = .listening(id: id, startedAt: now, lastTextChangeAt: nil)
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
        case let .listening(lid, startedAt, lastTextChangeAt) where lid == id:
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
            stage = .listening(id: lid, startedAt: startedAt, lastTextChangeAt: updatedLastChange)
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

    mutating func onAudioLevel(id: UInt64, level nextLevel: Float) {
        guard case let .listening(lid, _, _) = stage, lid == id else { return }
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
                completedText = text
                setHiddenIdle()
            } else if fromSilenceTimeout || isNoSpeechOrCancel {
                setHiddenIdle()
            } else {
                setError(.failed, now: now)
            }
            return []

        case let .listening(lid, _, _) where lid == id:
            if isNoSpeechOrCancel {
                if !text.isEmpty {
                    completedText = text
                }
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
        guard case let .listening(id, _, _) = stage else { return [] }
        if !hasInputDevice && text.isEmpty {
            setError(.noMicrophone, now: now)
            return [.cancelRecognition(id: id)]
        }
        // End like a pause when the audio device changes and cannot seamlessly resume.
        level = 0
        stage = .converting(id: id, since: now, fromSilenceTimeout: text.isEmpty)
        setPhase(.converting)
        return [.endAudio(id: id)]
    }

    @discardableResult
    mutating func setError(_ errorPhase: VoicePhase, now: TimeInterval) -> [Action] {
        var actions: [Action] = []
        switch stage {
        case let .listening(id, _, _), let .converting(id, _, _):
            actions.append(.cancelRecognition(id: id))
        case .idle, .error:
            break
        }
        completedText = nil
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
        case let .listening(id, startedAt, lastTextChangeAt):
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
        case let .listening(id, _, _), let .converting(id, _, _):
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

/// Pure session-level policy governing shortcut/Esc swallowing, password fields,
/// client/focus ownership, composition coexistence, and 10 s commit retry.
struct VoiceSessionPolicy {
    static let pendingCommitTimeoutSeconds: TimeInterval = 10.0
    static let errorHideSeconds: TimeInterval = 4.0

    struct Owner: Equatable {
        let clientID: ObjectIdentifier
        let hostPID: Int32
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
    }

    enum KeyDecision: Equatable {
        case passThrough
        case swallow
        case toggleVoice
        case cancelVoice
    }

    private(set) var owner: Owner?
    private(set) var localError: LocalError?
    private(set) var pendingCommit: PendingCommit?
    private var localEpoch: UInt64 = 1_000_000
    private var swallowedKeyCodes: Set<UInt16> = []

    var hasPendingCommit: Bool { pendingCommit != nil }

    var permissionKindForSettings: VoicePermissionKind {
        localError?.permissionKind ?? .microphone
    }

    mutating func setOwner(_ owner: Owner?) {
        self.owner = owner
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

    mutating func resetSession() {
        owner = nil
        localError = nil
        pendingCommit = nil
        swallowedKeyCodes.removeAll()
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
        if isSecureInput {
            // Password/PIN field: shortcut does nothing; active dictation must cancel.
            if activePhase != .hidden || pendingCommit != nil {
                return .cancelVoice
            }
            return .passThrough
        }

        if isVoiceShortcut {
            guard voiceAvailable else {
                // Helper missing -> voice does not exist; key goes to host program.
                return .passThrough
            }
            swallowedKeyCodes.insert(keyCode)
            return isRepeat ? .swallow : .toggleVoice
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
    /// Hidden whenever a composition is open (candidate panel owns the caret).
    static func shouldShowBar(phase: VoicePhase, hasComposition: Bool) -> Bool {
        phase != .hidden && !hasComposition
    }

    /// Returns true if the current focus/client/security state invalidates the owning session.
    func shouldCancelForContextChange(
        isActive: Bool,
        currentClientID: ObjectIdentifier?,
        currentHostPID: Int32?,
        isSecureInput: Bool
    ) -> Bool {
        guard let owner else { return false }
        if !isActive || isSecureInput { return true }
        if currentClientID != owner.clientID { return true }
        if let currentHostPID, currentHostPID != owner.hostPID { return true }
        return false
    }

    /// Advances the local error auto-hide timer.
    mutating func tickLocalError(now: TimeInterval) {
        if let err = localError, now - err.since >= Self.errorHideSeconds {
            localError = nil
        }
    }

    /// Attempts to deliver any pending finished dictation text.
    /// - While a composition is open: waits until it closes, or forces `commitComposition()`
    ///   after 10 s and then writes the text.
    /// - If the host refuses `insertText`, keeps retrying until 10 s have elapsed, then drops it.
    /// - Returns the committed text if written on this tick.
    @discardableResult
    mutating func processPendingCommit(
        now: TimeInterval,
        hasComposition: Bool,
        commitComposition: () -> Void,
        insertText: (String) -> Bool
    ) -> String? {
        guard let pending = pendingCommit else { return nil }
        let elapsed = now - pending.readySince
        if hasComposition {
            guard elapsed >= Self.pendingCommitTimeoutSeconds else { return nil }
            commitComposition()
        }
        if insertText(pending.text) {
            pendingCommit = nil
            return pending.text
        }
        if elapsed >= Self.pendingCommitTimeoutSeconds {
            pendingCommit = nil
        }
        return nil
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
