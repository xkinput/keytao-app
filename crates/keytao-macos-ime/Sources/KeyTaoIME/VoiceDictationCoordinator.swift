import Carbon
import Cocoa
import InputMethodKit

/// Lightweight key event value so `VoiceDictationCoordinator` can be tested
/// directly without synthesising `CGEvent` / `NSEvent`.
struct VoiceKeyEvent {
    let keyCode: UInt16
    let isARepeat: Bool
    let aiKeyEvent: KeyTaoAiKeyEvent
    let modifierFlags: NSEvent.ModifierFlags

    init(_ event: NSEvent) {
        self.keyCode = event.keyCode
        self.isARepeat = event.isARepeat
        self.aiKeyEvent = KeyTaoAiKeyEvent(event)
        self.modifierFlags = event.modifierFlags
    }

    init(
        isKeyDown: Bool = true,
        keyCode: UInt16,
        isARepeat: Bool = false,
        modifierFlags: NSEvent.ModifierFlags = [],
        characters: String? = nil,
        charactersIgnoringModifiers: String? = nil
    ) {
        self.keyCode = keyCode
        self.isARepeat = isARepeat
        self.modifierFlags = modifierFlags
        self.aiKeyEvent = KeyTaoAiKeyEvent(
            isKeyDown: isKeyDown,
            keyCode: keyCode,
            modifierFlags: modifierFlags,
            characters: characters,
            charactersIgnoringModifiers: charactersIgnoringModifiers
        )
    }
}

/// Snapshot of the owning text field at the time of a poll or pre-write check.
struct VoiceContextSnapshot {
    let client: AnyObject?
    let hostPID: Int32?
    let isActive: Bool
    let hasComposition: Bool
    let hasMarkedText: Bool
    let windowLevel: NSWindow.Level
    let cursorRect: NSRect?
}

/// Seam implemented by `KeyTaoInputController` (and fakes in `test-voice.sh`).
protocol VoiceTextClientController: AnyObject {
    func prepareForVoiceDictation(client: AnyObject) -> Bool
    func commitCompositionForVoice(client: AnyObject)
    func insertVoiceText(
        _ text: String,
        into client: AnyObject,
        expectedClientID: (() -> String?)?
    ) -> Bool
    func voiceContextSnapshot(
        expectedClient: AnyObject,
        expectedClientID: (() -> String?)?
    ) -> VoiceContextSnapshot
}

/// Seam observing macOS sleep, screen lock, and fast user switching only while
/// a dictation is running (Amendment Rule 10).
protocol VoiceSystemEventsObserving: AnyObject {
    func startObserving(onCancelEvent: @escaping () -> Void)
    func stopObserving()
}

final class SystemVoiceEventsObserver: VoiceSystemEventsObserving {
    private var workspaceObservers: [NSObjectProtocol] = []
    private var screenLockObserver: NSObjectProtocol?

    deinit {
        stopObserving()
    }

    func startObserving(onCancelEvent: @escaping () -> Void) {
        guard workspaceObservers.isEmpty && screenLockObserver == nil else { return }
        let wsCenter = NSWorkspace.shared.notificationCenter
        workspaceObservers = [
            wsCenter.addObserver(
                forName: NSWorkspace.willSleepNotification,
                object: nil,
                queue: .main
            ) { _ in onCancelEvent() },
            wsCenter.addObserver(
                forName: NSWorkspace.sessionDidResignActiveNotification,
                object: nil,
                queue: .main
            ) { _ in onCancelEvent() },
        ]
        screenLockObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { _ in onCancelEvent() }
    }

    func stopObserving() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            wsCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()
        if let screenLockObserver {
            DistributedNotificationCenter.default().removeObserver(screenLockObserver)
            self.screenLockObserver = nil
        }
    }
}

/// Process-wide macOS dictation coordinator shared by `KeyTaoInputController`.
///
/// Lazy by design: before the first voice shortcut, no helper process, audio
/// queue, system observer, poll timer, or floating panel exists. After the bar
/// hides and any pending commit settles, the poll timer stops, the panel is
/// released after its fade, system observers are removed, and the microphone is
/// released.
final class VoiceDictationCoordinator {
    static let shared = VoiceDictationCoordinator()

    /// Keeps audio capture open briefly after a manual 2nd press while listening so
    /// AudioQueue buffers in flight (50 ms each) and the trailing syllable reach the
    /// recognizer in order before recorder stop and `endAudio` / `finish`.
    static let manualStopTailSeconds: TimeInterval = 0.15

    private struct ManualStopTail {
        let sessionID: UInt64
        let startedAt: TimeInterval
        let epoch: UInt64
    }

    /// Runtime hooks wired at app startup so `VoiceDictationCoordinator.swift`
    /// compiles cleanly in tests without linking `EngineInit.swift`.
    private static var runtimeRefreshEngineChoice: () -> KeyTaoVoiceEngine = {
        KeyTaoVoiceEngineStore.shared.current
    }
    private static var runtimeOpenAppAction: (URL) -> Void = { url in
        NSWorkspace.shared.open(url)
    }

    static func configureRuntimeHooks(
        refreshEngineChoice: @escaping () -> KeyTaoVoiceEngine,
        openAppAction: @escaping (URL) -> Void
    ) {
        runtimeRefreshEngineChoice = refreshEngineChoice
        runtimeOpenAppAction = openAppAction
    }

    private let permissionChecker: VoicePermissionChecking
    private let systemEvents: VoiceSystemEventsObserving
    private let clock: () -> TimeInterval
    private let isSecureInput: () -> Bool
    private let frontmostHostPID: () -> Int32?
    private let currentProcessPID: Int32
    private let shortcutsProvider: () -> KeyTaoAiShortcuts
    private let engineChoiceProvider: (_ refreshFromDisk: Bool) -> KeyTaoVoiceEngine
    private let helperAvailableProvider: () -> Bool
    private let recorderFactory: () -> VoiceAudioCapturing
    private let systemBackendFactory: () -> VoiceRecognitionBackend
    private let senseVoiceBackendFactory: () -> VoiceRecognitionBackend
    private let barPanelFactory: () -> VoiceBarPresenting
    private let themeProvider: () -> ImeTheme
    private let reduceMotionProvider: () -> Bool
    private let openURL: (URL) -> Void
    private let openAppAction: (URL) -> Void
    private let autoScheduleTimer: Bool

    private var systemBackend: VoiceRecognitionBackend?
    private var senseVoiceBackend: VoiceRecognitionBackend?
    private var activeBackend: VoiceRecognitionBackend?
    private var activeEngineChoice: KeyTaoVoiceEngine = .system
    private var recorder: VoiceAudioCapturing?
    private var barPanel: VoiceBarPresenting?
    private var pollTimer: Timer?
    private var policy = VoiceSessionPolicy()
    private var recordingActive = false
    private var observingSystemEvents = false
    private var sessionActive = false
    private var isWritingPendingCommit = false
    private var captureToken: UInt64 = 0
    private var sessionGeneration: UInt64 = 0
    private var manualStopTail: ManualStopTail?
    private var manualStopTailWorkItem: DispatchWorkItem?

    private var isInPollTick = false
    private var needsRepoll = false

    private weak var ownerController: VoiceTextClientController?
    private weak var swallowedKeyController: VoiceTextClientController?

    init(
        permissionChecker: VoicePermissionChecking = SystemVoicePermissionChecker(),
        systemEvents: VoiceSystemEventsObserving = SystemVoiceEventsObserver(),
        clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        isSecureInput: @escaping () -> Bool = { IsSecureEventInputEnabled() },
        frontmostHostPID: @escaping () -> Int32? = {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        },
        currentProcessPID: Int32 = ProcessInfo.processInfo.processIdentifier,
        shortcutsProvider: @escaping () -> KeyTaoAiShortcuts = {
            KeyTaoAiShortcutsStore.shared.current
        },
        engineChoiceProvider: ((_ refreshFromDisk: Bool) -> KeyTaoVoiceEngine)? = nil,
        helperAvailableProvider: @escaping () -> Bool = {
            VoiceHelperLocator.resolvedHelperPath() != nil
        },
        recorderFactory: @escaping () -> VoiceAudioCapturing = { VoiceAudioRecorder() },
        systemBackendFactory: @escaping () -> VoiceRecognitionBackend = { SystemVoiceEngine() },
        senseVoiceBackendFactory: @escaping () -> VoiceRecognitionBackend = { SenseVoiceEngine() },
        barPanelFactory: @escaping () -> VoiceBarPresenting = { VoiceBarPanel() },
        themeProvider: @escaping () -> ImeTheme = { ImeThemeManager.shared.theme() },
        reduceMotionProvider: @escaping () -> Bool = {
            NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        },
        openURL: @escaping (URL) -> Void = { url in NSWorkspace.shared.open(url) },
        openAppAction: ((URL) -> Void)? = nil,
        autoScheduleTimer: Bool = true
    ) {
        self.permissionChecker = permissionChecker
        self.systemEvents = systemEvents
        self.clock = clock
        self.isSecureInput = isSecureInput
        self.frontmostHostPID = frontmostHostPID
        self.currentProcessPID = currentProcessPID
        self.shortcutsProvider = shortcutsProvider
        self.engineChoiceProvider = engineChoiceProvider ?? { refresh in
            refresh ? Self.runtimeRefreshEngineChoice() : KeyTaoVoiceEngineStore.shared.current
        }
        self.helperAvailableProvider = helperAvailableProvider
        self.recorderFactory = recorderFactory
        self.systemBackendFactory = systemBackendFactory
        self.senseVoiceBackendFactory = senseVoiceBackendFactory
        self.barPanelFactory = barPanelFactory
        self.themeProvider = themeProvider
        self.reduceMotionProvider = reduceMotionProvider
        self.openURL = openURL
        self.openAppAction = openAppAction ?? { url in Self.runtimeOpenAppAction(url) }
        self.autoScheduleTimer = autoScheduleTimer
    }

    var isHandlingSession: Bool {
        sessionActive || policy.localError != nil || policy.hasPendingCommit || isWritingPendingCommit
    }

    func ownsSession(_ controller: VoiceTextClientController) -> Bool {
        isHandlingSession && ownerController === controller
    }

    var hasBarPanelAllocated: Bool {
        barPanel != nil
    }

    var isRecordingAudio: Bool {
        recordingActive
    }

    var isObservingSystemEvents: Bool {
        observingSystemEvents
    }

    var isPolling: Bool {
        pollTimer != nil
    }

    /// Returns whether the input menu should include the voice dictation entry.
    /// Keeps the entry present while a dictation is running so clicking can end it;
    /// otherwise refreshes the configured engine via the stat-cached store and checks
    /// availability without touching audio, Speech framework, or spawning the helper.
    func isVoiceMenuEntryAvailable() -> Bool {
        if sessionActive && currentEffectivePhase().isDictating {
            return true
        }
        let engineChoice = engineChoiceProvider(true)
        return isVoiceAvailable(for: engineChoice)
    }

    /// Handles a click on the input menu's voice dictation entry.
    /// Goes through the same fresh secure-input, engine-refresh/availability,
    /// error-dismissal, and toggle decision as `handleKeyDown` without a key code,
    /// so no key is marked as swallowed.
    @discardableResult
    func handleMenuToggle(
        controller: VoiceTextClientController,
        client: AnyObject?
    ) -> Bool {
        let isSecure = isSecureInput()
        let engineChoice = engineChoiceProvider(true)
        let voiceAvailable = isVoiceAvailable(for: engineChoice)
        let phase = currentEffectivePhase()

        let decision = policy.decideVoiceTrigger(
            isSecureInput: isSecure,
            voiceAvailable: voiceAvailable,
            activePhase: phase
        )
        return executeDecision(
            decision,
            isSecure: isSecure,
            phase: phase,
            controller: controller,
            client: client,
            engineChoice: engineChoice,
            fromKeyDown: false
        )
    }

    /// Evaluates a keyDown `NSEvent` from `KeyTaoInputController`.
    func handleKeyDown(
        _ event: NSEvent,
        controller: VoiceTextClientController,
        client: AnyObject?
    ) -> Bool {
        handleKeyDown(VoiceKeyEvent(event), controller: controller, client: client)
    }

    /// Evaluates a keyDown event. Returns `true` if consumed (voice shortcut, Esc during
    /// dictation, or repeats of an already-swallowed key in this field).
    func handleKeyDown(
        _ event: VoiceKeyEvent,
        controller: VoiceTextClientController,
        client: AnyObject?
    ) -> Bool {
        let shortcuts = shortcutsProvider()
        let isVoiceShortcut = shortcuts.matchesVoice(event.aiKeyEvent)
        let isSwallowedRepeat = event.isARepeat && policy.isKeySwallowed(event.keyCode)

        // Fast path when idle and not the voice shortcut: touch nothing (do not call
        // `IsSecureEventInputEnabled()` or touch audio/disk/timers on ordinary typing).
        if !isVoiceShortcut && !isHandlingSession && !isSwallowedRepeat {
            return false
        }

        // Rule 5: Esc means plain Esc without Shift/Control/Option/Command modifiers.
        let isEscape = Int(event.keyCode) == kVK_Escape
            && KeyTaoAiShortcuts.exactRimeModifiers(from: event.modifierFlags) == 0
        // Rule 4: ask password/secure-input state freshly.
        let isSecure = isSecureInput()

        let engineChoice = engineChoiceProvider(isVoiceShortcut)
        let voiceAvailable = isVoiceAvailable(for: engineChoice)
        let phase = currentEffectivePhase()

        let decision = policy.handleKeyDown(
            keyCode: event.keyCode,
            isRepeat: event.isARepeat,
            isVoiceShortcut: isVoiceShortcut,
            isEscape: isEscape,
            isSecureInput: isSecure,
            voiceAvailable: voiceAvailable,
            activePhase: phase
        )
        return executeDecision(
            decision,
            isSecure: isSecure,
            phase: phase,
            controller: controller,
            client: client,
            engineChoice: engineChoice,
            fromKeyDown: true
        )
    }

    private func executeDecision(
        _ decision: VoiceSessionPolicy.KeyDecision,
        isSecure: Bool,
        phase: VoicePhase,
        controller: VoiceTextClientController,
        client: AnyObject?,
        engineChoice: KeyTaoVoiceEngine,
        fromKeyDown: Bool
    ) -> Bool {
        switch decision {
        case .passThrough:
            if phase.isError {
                dismissErrorNow()
            }
            return false

        case .swallow:
            if fromKeyDown {
                swallowedKeyController = controller
            }
            return true

        case .cancelVoice:
            if fromKeyDown && !isSecure {
                swallowedKeyController = controller
            }
            cancelAll(animated: true)
            return !isSecure

        case .toggleVoice:
            if fromKeyDown {
                swallowedKeyController = controller
            }
            guard let client else { return fromKeyDown }
            toggle(controller: controller, client: client, engineChoice: engineChoice)
            return true
        }
    }

    /// Swallows the matching keyUp for a swallowed voice shortcut or Esc.
    func handleKeyUp(_ event: NSEvent) -> Bool {
        handleKeyUp(keyCode: event.keyCode)
    }

    func handleKeyUp(keyCode: UInt16) -> Bool {
        let swallowed = policy.handleKeyUp(keyCode: keyCode)
        if !policy.hasSwallowedKeys {
            swallowedKeyController = nil
        }
        return swallowed
    }

    /// Cancels dictation if the active controller/client/focus/security changed,
    /// and clears swallowed keys whenever focus leaves the field.
    func notifyFocusOrClientChanged(
        controller: VoiceTextClientController?,
        client: AnyObject?,
        isActive: Bool
    ) {
        if !isActive || (swallowedKeyController != nil && swallowedKeyController !== controller) {
            policy.clearSwallowedKeys()
            swallowedKeyController = nil
        }
        guard isHandlingSession else { return }
        if controller !== ownerController {
            policy.clearSwallowedKeys()
            swallowedKeyController = nil
            cancelAll(animated: false)
            return
        }
        let now = clock()
        let decision = policy.evaluateContext(
            now: now,
            isActive: isActive,
            currentClient: client,
            currentHostPID: frontmostHostPID(),
            isSecureInput: isSecureInput()
        )
        if decision == .cancel {
            policy.clearSwallowedKeys()
            swallowedKeyController = nil
            cancelAll(animated: false)
        }
    }

    /// Called by `KeyTaoInputController` whenever its composition state changes.
    func notifyCompositionChanged(controller: VoiceTextClientController) {
        guard isHandlingSession, controller === ownerController else { return }
        pollTick()
    }

    func cancelForDeactivate(controller: VoiceTextClientController) {
        if swallowedKeyController === controller || ownerController === controller {
            policy.clearSwallowedKeys()
            swallowedKeyController = nil
        }
        guard isHandlingSession, ownerController === controller else { return }
        cancelAll(animated: false)
    }

    func cancelForShutdown() {
        policy.clearSwallowedKeys()
        swallowedKeyController = nil
        let now = clock()
        clearManualStopTail()
        stopAudioCapture(waitUntilDisposed: true)
        stopSystemObservers()
        activeBackend?.cancel(now: now)
        policy.resetSession()
        sessionActive = false
        ownerController = nil
        hideBarPanel(animated: false, releaseAfterHide: true)
        stopPolling()
        systemBackend?.shutdown()
        senseVoiceBackend?.shutdown()
        systemBackend = nil
        senseVoiceBackend = nil
        activeBackend = nil
        recorder = nil
    }

    // MARK: - Toggle & Session Lifecycle

    private func isSameOwner(
        controller: VoiceTextClientController,
        client: AnyObject,
        owner: VoiceSessionPolicy.Owner
    ) -> Bool {
        guard ownerController === controller else { return false }
        if let currentPID = frontmostHostPID(), currentPID != owner.hostPID {
            return false
        }
        return sameVoiceClient(
            owner.client,
            client,
            aIdentifier: owner.resolveClientIdentifier
        )
    }

    private func prepareForVoiceDictationSafely(
        controller: VoiceTextClientController,
        client: AnyObject
    ) -> Bool {
        var prepared = false
        let ok = withObjCExceptionCatch {
            prepared = controller.prepareForVoiceDictation(client: client)
        }
        return ok && prepared
    }

    private func voiceContextSnapshotSafely(
        controller: VoiceTextClientController,
        owner: VoiceSessionPolicy.Owner
    ) -> VoiceContextSnapshot? {
        var snapshot: VoiceContextSnapshot?
        let ok = withObjCExceptionCatch {
            snapshot = controller.voiceContextSnapshot(
                expectedClient: owner.client,
                expectedClientID: owner.resolveClientIdentifier
            )
        }
        return ok ? snapshot : nil
    }

    private func toggle(
        controller: VoiceTextClientController,
        client: AnyObject,
        engineChoice: KeyTaoVoiceEngine
    ) {
        let now = clock()

        // Rule 6: fetch any finished-but-uncollected text BEFORE toggling and write it first.
        if let finished = activeBackend?.takeText(), !finished.isEmpty {
            if let owner = policy.owner,
               isSameOwner(controller: controller, client: client, owner: owner) {
                policy.enqueuePendingCommit(text: finished, now: now)
            }
        }
        if policy.hasPendingCommit {
            if let owner = policy.owner,
               isSameOwner(controller: controller, client: client, owner: owner) {
                let preWriteSessionID = owner.sessionID
                if !isSecureInput() {
                    _ = prepareForVoiceDictationSafely(controller: controller, client: client)
                    if policy.owner?.sessionID != preWriteSessionID {
                        return
                    }
                }
                switch attemptPendingCommit(controller: controller, owner: owner, now: now) {
                case .wrote, .idle:
                    if policy.owner?.sessionID != preWriteSessionID {
                        // A reentrant callback cancelled or started a new dictation:
                        // touch nothing of the new session.
                        return
                    }
                    if currentEffectivePhase() == .hidden && !policy.hasPendingCommit {
                        stopAudioCapture(waitUntilDisposed: false)
                        stopSystemObservers()
                        stopPollingAndClearOwner()
                    }
                case .cancelled:
                    return
                case .waiting, .committedComposition:
                    if policy.owner?.sessionID != preWriteSessionID {
                        return
                    }
                    ensurePolling()
                    return
                }
            } else {
                // Rule 3: never write previous field's finished text into a different field.
                cancelAll(animated: false)
            }
        }

        let phase = currentEffectivePhase()

        // If already dictating on this client, toggle ends starting/listening (or is a no-op during Converting
        // and during the 150 ms manual-stop tail), even if the user switched `voiceEngine` to an unavailable one.
        if phase.isDictating {
            guard let owner = policy.owner,
                  isSameOwner(controller: controller, client: client, owner: owner),
                  let backend = activeBackend else {
                cancelAll(animated: false)
                return
            }
            if phase == .listening {
                beginManualStopTail(for: backend, owner: owner, now: now)
                pollTick()
            } else if phase == .starting {
                stopAudioCapture(waitUntilDisposed: false)
                backend.toggle(now: now)
                pollTick()
            }
            return
        }

        // Starting a new dictation: verify target engine availability, fresh password check,
        // verify host, and commit open composition.
        guard isVoiceAvailable(for: engineChoice) else { return }
        guard !isSecureInput() else { return }
        guard let hostPID = frontmostHostPID(), hostPID != currentProcessPID else {
            return
        }
        if !prepareForVoiceDictationSafely(controller: controller, client: client) {
            return
        }

        // Clear any stale error and bind ownership strongly to this exact client/host/session.
        policy.clearLocalError()
        activeBackend?.dismissError(now: now)
        sessionGeneration &+= 1
        ownerController = controller
        policy.setOwner(VoiceSessionPolicy.Owner(
            client: client,
            hostPID: hostPID,
            sessionID: sessionGeneration
        ))

        // Check permissions before starting audio or showing the bar.
        switch permissionChecker.checkAndRequest(for: engineChoice) {
        case .requestMicrophone, .requestSpeechRecognition:
            // Contract: first time only asks the system; no bar is shown.
            // TCC dialog steals focus so keyUp may never arrive -> clear swallowed keys,
            // hide any previously visible error bar, and stop polling immediately.
            policy.clearSwallowedKeys()
            swallowedKeyController = nil
            stopSystemObservers()
            hideBarPanel(animated: false, releaseAfterHide: true)
            stopPollingAndClearOwner()
            return

        case let .deny(kind):
            sessionActive = true
            policy.setLocalError(.noPermission, permissionKind: kind, now: now)
            ensurePolling()
            pollTick()
            return

        case .grant:
            break
        }

        // Switch engine cleanly if the user changed `voiceEngine`.
        let backend = backendFor(engineChoice)
        if let previous = activeBackend, previous !== backend {
            previous.cancel(now: now)
        }
        activeBackend = backend
        activeEngineChoice = engineChoice
        sessionActive = true

        if engineChoice.isOffline {
            // Let the offline helper check whether the selected model is installed before touching the mic.
            backend.toggle(now: now)
            let postToggle = backend.view(now: now)
            if postToggle.phase == .hidden {
                cancelAll(animated: false)
                return
            }
            if postToggle.phase.isError {
                ensurePolling()
                pollTick()
                return
            }
            ensureSystemObservers()
            ensurePolling()
            startAudioCapture(for: backend, now: now)
            pollTick()
        } else {
            // System recognizer: verify input device first, then start recognizer and audio.
            let rec = ensureRecorder()
            guard rec.hasDefaultInputDevice() else {
                policy.setLocalError(.noMicrophone, now: now)
                ensurePolling()
                pollTick()
                return
            }
            backend.toggle(now: now)
            let postToggle = backend.view(now: now)
            if postToggle.phase == .hidden {
                cancelAll(animated: false)
                return
            }
            if postToggle.phase.isError {
                ensurePolling()
                pollTick()
                return
            }
            ensureSystemObservers()
            ensurePolling()
            startAudioCapture(for: backend, now: now)
            pollTick()
        }
    }

    private func ensureRecorder() -> VoiceAudioCapturing {
        if let recorder { return recorder }
        let created = recorderFactory()
        recorder = created
        return created
    }

    private func startAudioCapture(for backend: VoiceRecognitionBackend, now: TimeInterval) {
        let rec = ensureRecorder()
        captureToken &+= 1
        let token = captureToken
        recordingActive = true

        rec.start(
            token: token,
            now: now,
            onAudio: { [weak backend] sampleToken, samples, level in
                guard sampleToken == token else { return }
                backend?.pushAudio(samples: samples, level: level)
            },
            onEnded: { [weak self, weak backend] endedToken, reason in
                guard let self, let backend,
                      endedToken == self.captureToken,
                      self.activeBackend === backend else { return }
                self.recordingActive = false
                let wasInStopTail = self.manualStopTail != nil
                self.clearManualStopTail(notifyBackend: false)
                let ts = self.clock()
                let currentView = backend.view(now: ts)
                guard currentView.phase.isCapturingAudio else {
                    backend.setManualStopTailActive(false)
                    self.pollTick()
                    return
                }
                if wasInStopTail && currentView.phase == .listening {
                    // Recorder already closed during manual-stop tail: finish once with all captured audio.
                    backend.toggle(now: ts)
                    backend.setManualStopTailActive(false)
                    self.pollTick()
                    return
                }
                backend.setManualStopTailActive(false)
                switch reason {
                case let .deviceChanged(hasInputDevice):
                    if !hasInputDevice && backend.kind.isOffline && currentView.text.isEmpty {
                        backend.cancel(now: ts)
                        self.policy.setLocalError(.noMicrophone, now: ts)
                    } else {
                        backend.handleDeviceChange(hasInputDevice: hasInputDevice, now: ts)
                    }
                case let .error(hasInputDevice), let .noDataTimeout(hasInputDevice):
                    let hadText = !currentView.text.isEmpty
                    backend.handleRecorderError(hasInputDevice: hasInputDevice, now: ts)
                    if !hadText && backend.kind.isOffline {
                        self.policy.setLocalError(hasInputDevice ? .failed : .noMicrophone, now: ts)
                    }
                }
                self.pollTick()
            },
            completion: { [weak self, weak backend] completionToken, result in
                guard let self, let backend,
                      completionToken == self.captureToken,
                      self.activeBackend === backend else { return }
                guard result != .started else { return }
                self.recordingActive = false
                self.clearManualStopTail()
                let ts = self.clock()
                let currentView = backend.view(now: ts)
                guard currentView.phase.isCapturingAudio else {
                    self.pollTick()
                    return
                }
                let hadText = !currentView.text.isEmpty
                backend.handleRecorderError(hasInputDevice: result != .noMicrophone, now: ts)
                if !hadText && backend.kind.isOffline {
                    self.policy.setLocalError(result == .noMicrophone ? .noMicrophone : .failed, now: ts)
                }
                self.pollTick()
            }
        )
    }

    private func beginManualStopTail(
        for backend: VoiceRecognitionBackend,
        owner: VoiceSessionPolicy.Owner,
        now: TimeInterval
    ) {
        guard recordingActive else {
            backend.toggle(now: now)
            return
        }
        clearManualStopTail()
        let currentEpoch = backend.view(now: now).epoch
        let sessionID = owner.sessionID
        manualStopTail = ManualStopTail(
            sessionID: sessionID,
            startedAt: now,
            epoch: currentEpoch &+ 1
        )
        backend.setManualStopTailActive(true)
        ensurePolling()
        if autoScheduleTimer {
            let item = DispatchWorkItem { [weak self] in
                guard let self, self.manualStopTail?.sessionID == sessionID else { return }
                self.pollTick()
            }
            manualStopTailWorkItem = item
            DispatchQueue.main.asyncAfter(
                deadline: .now() + Self.manualStopTailSeconds + 0.002,
                execute: item
            )
        }
    }

    private func clearManualStopTail(notifyBackend: Bool = true) {
        let hadTail = manualStopTail != nil || manualStopTailWorkItem != nil
        manualStopTail = nil
        manualStopTailWorkItem?.cancel()
        manualStopTailWorkItem = nil
        if hadTail && notifyBackend {
            activeBackend?.setManualStopTailActive(false)
        }
    }

    private func stopAudioCapture(waitUntilDisposed: Bool) {
        // Invalidate capture token immediately so any queued recorder callback is stale (Rule 7).
        captureToken &+= 1
        guard recordingActive || recorder != nil else { return }
        recordingActive = false
        recorder?.stop(waitUntilDisposed: waitUntilDisposed)
    }

    private func ensureSystemObservers() {
        guard !observingSystemEvents else { return }
        observingSystemEvents = true
        systemEvents.startObserving { [weak self] in
            guard let self, self.isHandlingSession else { return }
            self.cancelAll(animated: false)
        }
    }

    private func stopSystemObservers() {
        guard observingSystemEvents else { return }
        observingSystemEvents = false
        systemEvents.stopObserving()
    }

    private func dismissErrorNow() {
        let now = clock()
        policy.clearLocalError()
        activeBackend?.dismissError(now: now)
        hideBarPanel(animated: true, releaseAfterHide: true)
        if !policy.hasPendingCommit && !isWritingPendingCommit {
            stopSystemObservers()
            stopPollingAndClearOwner()
        }
    }

    private func cancelAll(animated: Bool) {
        let now = clock()
        clearManualStopTail()
        stopAudioCapture(waitUntilDisposed: false)
        stopSystemObservers()
        activeBackend?.cancel(now: now)
        policy.resetSession()
        sessionActive = false
        ownerController = nil
        hideBarPanel(animated: animated, releaseAfterHide: true)
        stopPolling()
    }

    private enum PendingCommitStepResult {
        case idle
        case waiting
        case committedComposition
        case wrote
        case cancelled
    }

    /// Single authoritative pending-text writer used by both `pollTick()` and `toggle()`.
    /// Performs the fresh pre-write context/password/composition checks once, takes the
    /// text OUT of `policy` BEFORE calling `insertVoiceText`, writes into the live client,
    /// catches any Objective-C `NSException` from the host, and only restores the text
    /// (preserving `writeFirstAttemptAt`) on a definite refusal within the same session.
    private func attemptPendingCommit(
        controller: VoiceTextClientController,
        owner: VoiceSessionPolicy.Owner,
        now: TimeInterval
    ) -> PendingCommitStepResult {
        guard policy.hasPendingCommit else { return .idle }

        let freshSecure = isSecureInput()
        guard let freshSnap = voiceContextSnapshotSafely(controller: controller, owner: owner) else {
            cancelAll(animated: false)
            return .cancelled
        }
        let freshHostPID = freshSnap.hostPID ?? frontmostHostPID()
        let freshDecision = policy.evaluateContext(
            now: now,
            isActive: freshSnap.isActive,
            currentClient: freshSnap.client,
            currentHostPID: freshHostPID,
            isSecureInput: freshSecure
        )
        if freshDecision == .cancel {
            cancelAll(animated: false)
            return .cancelled
        }

        let liveClient = freshSnap.client
        let canWriteField = (freshDecision == .valid)
            && (liveClient != nil)
            && sameVoiceClient(owner.client, liveClient, aIdentifier: owner.resolveClientIdentifier)
            && !freshSecure
        let hasBlockingComposition = freshSnap.hasComposition || freshSnap.hasMarkedText

        let action = policy.nextPendingCommitAction(
            now: now,
            hasComposition: hasBlockingComposition,
            canWriteField: canWriteField
        )
        switch action {
        case .none:
            return .waiting
        case .commitComposition:
            // Step (a): commit composition alone; do not touch voice text.
            guard let targetClient = liveClient else { return .waiting }
            let ok = withObjCExceptionCatch {
                controller.commitCompositionForVoice(client: targetClient)
            }
            if !ok {
                cancelAll(animated: false)
                return .cancelled
            }
            return .committedComposition
        case let .writeText(pending):
            // Step (b): `pending` is already removed from `policy`, so any reentrant
            // callback during `insertVoiceText` finds nothing to write.
            guard let targetClient = liveClient else {
                let kept = policy.restoreRefusedPendingCommit(pending, now: now)
                return kept ? .waiting : .idle
            }
            isWritingPendingCommit = true
            var written = true
            let ok = withObjCExceptionCatch {
                written = controller.insertVoiceText(
                    pending.text,
                    into: targetClient,
                    expectedClientID: owner.resolveClientIdentifier
                )
            }
            isWritingPendingCommit = false
            if !ok || written {
                // Text that may have been written (including when the host raised an
                // NSException during insertText) counts as written.
                return .wrote
            }
            let kept = policy.restoreRefusedPendingCommit(pending, now: now)
            return kept ? .waiting : .idle
        }
    }

    // MARK: - Polling & Rendering

    private func ensurePolling() {
        guard autoScheduleTimer, pollTimer == nil else { return }
        let timer = Timer(timeInterval: 0.025, repeats: true) { [weak self] _ in
            self?.pollTick()
        }
        pollTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func stopPollingAndClearOwner() {
        stopPolling()
        policy.setOwner(nil)
        sessionActive = false
        ownerController = nil
    }

    /// Drives one poll cycle. Reentrancy-safe: if a host/IMKit callback invokes
    /// `notifyCompositionChanged` while `pollTick()` is running, it coalesces into
    /// a clean follow-up iteration after the external call returns.
    func pollTick() {
        if isInPollTick {
            needsRepoll = true
            return
        }
        isInPollTick = true
        defer { isInPollTick = false }

        var iterations = 0
        repeat {
            needsRepoll = false
            iterations += 1
            performPollTick()
        } while needsRepoll && iterations < 4
    }

    private func performPollTick() {
        let now = clock()
        policy.tickLocalError(now: now)
        if recordingActive {
            recorder?.tick(now: now)
        }
        activeBackend?.tick(now: now)

        guard let controller = ownerController, let owner = policy.owner else {
            cancelAll(animated: false)
            return
        }
        let tickSessionID = owner.sessionID

        guard let snapshot = voiceContextSnapshotSafely(controller: controller, owner: owner) else {
            cancelAll(animated: false)
            return
        }
        let secure = isSecureInput()
        let hostPID = snapshot.hostPID ?? frontmostHostPID()
        let contextDecision = policy.evaluateContext(
            now: now,
            isActive: snapshot.isActive,
            currentClient: snapshot.client,
            currentHostPID: hostPID,
            isSecureInput: secure
        )
        if contextDecision == .cancel {
            cancelAll(animated: false)
            return
        }

        if let tail = manualStopTail {
            let tailBackendPhase = activeBackend?.view(now: now).phase ?? .hidden
            if tail.sessionID != tickSessionID || tailBackendPhase != .listening {
                clearManualStopTail()
                if recordingActive && !tailBackendPhase.isCapturingAudio {
                    stopAudioCapture(waitUntilDisposed: false)
                }
            } else if now - tail.startedAt + 1e-9 >= Self.manualStopTailSeconds {
                // Tail elapsed: stop recorder first (synchronously draining any in-flight
                // sample delivery), then trigger backend endAudio / finish exactly once.
                clearManualStopTail(notifyBackend: false)
                stopAudioCapture(waitUntilDisposed: false)
                activeBackend?.toggle(now: now)
                activeBackend?.setManualStopTailActive(false)
            }
        }

        let backendView = activeBackend?.view(now: now) ?? .hidden
        let view = effectiveView(backendView: backendView)

        // Release the microphone as soon as we leave `.starting` / `.listening`
        // (except while actively draining the manual-stop tail).
        if recordingActive && !view.phase.isCapturingAudio && manualStopTail == nil {
            stopAudioCapture(waitUntilDisposed: false)
        }
        if !view.phase.isDictating {
            stopSystemObservers()
        }

        // Collect finished dictation text at most once and queue for delivery.
        if let finishedText = activeBackend?.takeText(), !finishedText.isEmpty {
            policy.enqueuePendingCommit(text: finishedText, now: now)
        }

        // Rules 1 & 2: single authoritative writer used by both pollTick() and toggle().
        if policy.hasPendingCommit {
            switch attemptPendingCommit(
                controller: controller,
                owner: owner,
                now: now
            ) {
            case .cancelled:
                return
            case .committedComposition:
                if policy.owner?.sessionID != tickSessionID || needsRepoll {
                    return
                }
            case .idle, .waiting, .wrote:
                if policy.owner?.sessionID != tickSessionID {
                    // A reentrant callback cancelled this session or started a new dictation:
                    // touch nothing of the new session.
                    return
                }
            }
        }

        // Show or hide the bar (hidden in `.hidden`/`.starting` or whenever a composition/marked text is open).
        let barHiddenByComposition = snapshot.hasComposition || snapshot.hasMarkedText
        if VoiceSessionPolicy.shouldShowBar(phase: view.phase, hasComposition: barHiddenByComposition) {
            let panel = ensureBarPanel()
            panel.update(
                view: view,
                theme: themeProvider(),
                windowLevel: snapshot.windowLevel,
                near: snapshot.cursorRect,
                reduceMotion: reduceMotionProvider()
            )
        } else {
            hideBarPanel(
                animated: view.phase == .hidden,
                releaseAfterHide: view.phase == .hidden || view.phase == .starting
            )
        }

        if view.phase == .hidden && !policy.hasPendingCommit && !isWritingPendingCommit {
            stopAudioCapture(waitUntilDisposed: false)
            stopSystemObservers()
            stopPollingAndClearOwner()
        }
    }

    private func ensureBarPanel() -> VoiceBarPresenting {
        if let barPanel { return barPanel }
        let panel = barPanelFactory()
        panel.onButtonAction = { [weak self] action in
            self?.handleBarButtonAction(action)
        }
        barPanel = panel
        return panel
    }

    private func hideBarPanel(animated: Bool, releaseAfterHide: Bool) {
        guard let panel = barPanel else { return }
        panel.hide(animated: animated) { [weak self, weak panel] in
            guard let self, let panel, releaseAfterHide, self.barPanel === panel else { return }
            self.barPanel = nil
        }
    }

    private func handleBarButtonAction(_ action: VoiceBarButtonAction) {
        switch action {
        case .openSettings:
            let url = policy.permissionKindForSettings.systemSettingsURL
            dismissErrorNow()
            openURL(url)
        case .openModelDownload:
            dismissErrorNow()
            if let url = URL(string: VoiceBarMetrics.voiceModelDownloadURI) {
                openAppAction(url)
            }
        }
    }

    // MARK: - Engine Selection

    private func isVoiceAvailable(for choice: KeyTaoVoiceEngine) -> Bool {
        choice.isOffline ? helperAvailableProvider() : true
    }

    private func backendFor(_ choice: KeyTaoVoiceEngine) -> VoiceRecognitionBackend {
        if !choice.isOffline {
            if let systemBackend { return systemBackend }
            let created = systemBackendFactory()
            systemBackend = created
            return created
        }
        if let senseVoiceBackend { return senseVoiceBackend }
        let created = senseVoiceBackendFactory()
        senseVoiceBackend = created
        return created
    }

    private func effectiveView(backendView: VoiceView) -> VoiceView {
        var resolved: VoiceView
        if policy.localError != nil {
            resolved = policy.effectiveView(backendView: backendView)
        } else if let tail = manualStopTail, backendView.phase == .listening {
            resolved = VoiceView(
                epoch: max(backendView.epoch, tail.epoch),
                dictation: backendView.dictation,
                phase: .converting,
                text: backendView.text,
                level: 0
            )
        } else {
            resolved = policy.effectiveView(backendView: backendView)
        }
        if resolved.phase == .noModel && resolved.text.isEmpty,
           let missingText = activeEngineChoice.missingModelText {
            resolved.text = missingText
        }
        return resolved
    }

    private func currentEffectivePhase() -> VoicePhase {
        let now = clock()
        let backendView = activeBackend?.view(now: now) ?? .hidden
        return effectiveView(backendView: backendView).phase
    }
}
