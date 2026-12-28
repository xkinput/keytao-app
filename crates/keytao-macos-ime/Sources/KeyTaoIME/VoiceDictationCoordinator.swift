import Carbon
import Cocoa
import InputMethodKit

/// Process-wide macOS dictation coordinator shared by `KeyTaoInputController`.
///
/// Lazy by design: before the first voice shortcut, no helper process, audio
/// engine, poll timer, or floating panel exists. After the bar hides and any
/// pending commit settles, the poll timer stops and the microphone is released.
final class VoiceDictationCoordinator {
    static let shared = VoiceDictationCoordinator()

    struct ContextSnapshot {
        let controller: KeyTaoInputController
        let client: IMKTextInput
        let hostPID: Int32
        let isActive: Bool
        let hasComposition: Bool
        let hasMarkedText: Bool
        let windowLevel: NSWindow.Level
        let cursorRect: NSRect?
    }

    private let permissionChecker: VoicePermissionChecking
    private var systemBackend: SystemVoiceEngine?
    private var senseVoiceBackend: SenseVoiceEngine?
    private var activeBackend: VoiceRecognitionBackend?
    private var recorder: VoiceAudioRecorder?
    private var barPanel: VoiceBarPanel?
    private var pollTimer: Timer?
    private var policy = VoiceSessionPolicy()
    private var recordingActive = false

    private weak var ownerController: KeyTaoInputController?
    private weak var ownerClient: IMKTextInput?
    private var ownerHostPID: Int32 = 0

    private init(permissionChecker: VoicePermissionChecking = SystemVoicePermissionChecker()) {
        self.permissionChecker = permissionChecker
    }

    var isHandlingSession: Bool {
        currentEffectivePhase() != .hidden || policy.hasPendingCommit
    }

    /// Evaluates a keyDown event from `KeyTaoInputController`.
    /// Returns `true` if the event was consumed (voice shortcut or Esc during dictation).
    func handleKeyDown(
        _ event: NSEvent,
        controller: KeyTaoInputController,
        client: IMKTextInput?
    ) -> Bool {
        let shortcuts = KeyTaoAiShortcutsStore.shared.current
        let isVoiceShortcut = shortcuts.matchesVoice(event)
        let isEscape = Int(event.keyCode) == kVK_Escape
        let isSecure = IsSecureEventInputEnabled()

        // Fast path when idle and not the voice shortcut: touch nothing.
        if !isVoiceShortcut && !isHandlingSession {
            return false
        }

        let engineChoice = currentEngineChoice(refreshFromDisk: isVoiceShortcut)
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

        switch decision {
        case .passThrough:
            if phase.isError {
                dismissErrorNow()
            }
            return false

        case .swallow:
            return true

        case .cancelVoice:
            cancelAll(animated: true)
            return !isSecure

        case .toggleVoice:
            guard let client else { return true }
            toggle(controller: controller, client: client, engineChoice: engineChoice)
            return true
        }
    }

    /// Swallows the matching keyUp for a swallowed voice shortcut or Esc.
    func handleKeyUp(_ event: NSEvent) -> Bool {
        policy.handleKeyUp(keyCode: event.keyCode)
    }

    /// Cancels dictation if the active controller/client/focus/security changed.
    func notifyFocusOrClientChanged(
        controller: KeyTaoInputController?,
        client: IMKTextInput?,
        isActive: Bool
    ) {
        guard isHandlingSession else { return }
        if controller !== ownerController {
            cancelAll(animated: false)
            return
        }
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let clientID = client.map { ObjectIdentifier($0 as AnyObject) }
        if policy.shouldCancelForContextChange(
            isActive: isActive,
            currentClientID: clientID,
            currentHostPID: frontPID,
            isSecureInput: IsSecureEventInputEnabled()
        ) {
            cancelAll(animated: false)
        }
    }

    /// Called by `KeyTaoInputController` whenever its composition state changes.
    func notifyCompositionChanged(controller: KeyTaoInputController) {
        guard isHandlingSession, controller === ownerController else { return }
        pollTick()
    }

    func cancelForDeactivate(controller: KeyTaoInputController) {
        guard isHandlingSession, ownerController === controller else { return }
        cancelAll(animated: false)
    }

    func cancelForShutdown() {
        cancelAll(animated: false)
        systemBackend?.shutdown()
        senseVoiceBackend?.shutdown()
        systemBackend = nil
        senseVoiceBackend = nil
        activeBackend = nil
        recorder = nil
    }

    // MARK: - Toggle & Session Lifecycle

    private func toggle(
        controller: KeyTaoInputController,
        client: IMKTextInput,
        engineChoice: KeyTaoVoiceEngine
    ) {
        let now = ProcessInfo.processInfo.systemUptime
        let phase = currentEffectivePhase()

        // If already dictating on this client, toggle ends listening (or is a no-op during Converting).
        if phase.isDictating {
            guard ownerController === controller,
                  ownerClient === client,
                  let backend = activeBackend else {
                cancelAll(animated: false)
                return
            }
            if phase == .listening {
                stopAudioCapture()
                backend.toggle(now: now)
                pollTick()
            }
            return
        }

        // Starting a new dictation: verify host and commit any open composition first.
        guard let host = NSWorkspace.shared.frontmostApplication,
              host.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return
        }
        if !controller.prepareForVoiceDictation(client: client) {
            return
        }

        // Clear any stale error and bind ownership to this exact field/client/host.
        policy.clearLocalError()
        activeBackend?.dismissError(now: now)
        ownerController = controller
        ownerClient = client
        ownerHostPID = host.processIdentifier
        policy.setOwner(VoiceSessionPolicy.Owner(
            clientID: ObjectIdentifier(client as AnyObject),
            hostPID: host.processIdentifier
        ))

        // Check permissions before starting audio or showing the bar.
        switch permissionChecker.checkAndRequest(for: engineChoice) {
        case .requestMicrophone, .requestSpeechRecognition:
            // Contract: first time only asks the system; no bar is shown.
            policy.setOwner(nil)
            ownerController = nil
            ownerClient = nil
            return

        case let .deny(kind):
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

        // For SenseVoice, let the backend check whether a model is installed before touching the mic.
        if engineChoice == .senseVoice {
            backend.toggle(now: now)
            let postToggle = backend.view(now: now)
            if postToggle.phase.isError {
                ensurePolling()
                pollTick()
                return
            }
            startAudioCapture(for: backend)
            ensurePolling()
            pollTick()
        } else {
            // System recognizer: verify input device first, then start recognizer and audio.
            guard VoiceAudioRecorder.hasDefaultInputDevice() else {
                policy.setLocalError(.noMicrophone, now: now)
                ensurePolling()
                pollTick()
                return
            }
            backend.toggle(now: now)
            let postToggle = backend.view(now: now)
            if postToggle.phase.isError {
                ensurePolling()
                pollTick()
                return
            }
            startAudioCapture(for: backend)
            ensurePolling()
            pollTick()
        }
    }

    private func startAudioCapture(for backend: VoiceRecognitionBackend) {
        let rec = recorder ?? VoiceAudioRecorder()
        recorder = rec
        recordingActive = true

        rec.start(
            onAudio: { [weak backend] samples, level in
                backend?.pushAudio(samples: samples, level: level)
            },
            onDeviceEnded: { [weak self, weak backend] hasInputDevice in
                DispatchQueue.main.async {
                    guard let self, let backend, self.activeBackend === backend else { return }
                    self.recordingActive = false
                    let now = ProcessInfo.processInfo.systemUptime
                    if !hasInputDevice && backend.kind == .senseVoice && backend.view(now: now).text.isEmpty {
                        backend.cancel(now: now)
                        self.policy.setLocalError(.noMicrophone, now: now)
                    } else {
                        backend.handleDeviceChange(hasInputDevice: hasInputDevice, now: now)
                    }
                    self.pollTick()
                }
            },
            completion: { [weak self, weak backend] result in
                guard let self, let backend, self.activeBackend === backend else { return }
                guard result != .started else { return }
                self.recordingActive = false
                let now = ProcessInfo.processInfo.systemUptime
                backend.cancel(now: now)
                self.policy.setLocalError(result == .noMicrophone ? .noMicrophone : .failed, now: now)
                self.pollTick()
            }
        )
    }

    private func stopAudioCapture() {
        guard recordingActive || recorder != nil else { return }
        recordingActive = false
        recorder?.stop()
    }

    private func dismissErrorNow() {
        let now = ProcessInfo.processInfo.systemUptime
        policy.clearLocalError()
        activeBackend?.dismissError(now: now)
        barPanel?.hide(animated: true)
        if !policy.hasPendingCommit {
            stopPollingAndClearOwner()
        }
    }

    private func cancelAll(animated: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        stopAudioCapture()
        activeBackend?.cancel(now: now)
        policy.resetSession()
        ownerController = nil
        ownerClient = nil
        ownerHostPID = 0
        barPanel?.hide(animated: animated)
        stopPolling()
    }

    // MARK: - Polling & Rendering

    private func ensurePolling() {
        guard pollTimer == nil else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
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
        ownerController = nil
        ownerClient = nil
        ownerHostPID = 0
    }

    private func pollTick() {
        let now = ProcessInfo.processInfo.systemUptime
        policy.tickLocalError(now: now)
        activeBackend?.tick(now: now)

        guard let controller = ownerController,
              let snapshot = controller.voiceContextSnapshot(expectedClient: ownerClient) else {
            cancelAll(animated: false)
            return
        }

        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let clientID = ObjectIdentifier(snapshot.client as AnyObject)
        if policy.shouldCancelForContextChange(
            isActive: snapshot.isActive,
            currentClientID: clientID,
            currentHostPID: frontPID,
            isSecureInput: IsSecureEventInputEnabled()
        ) {
            cancelAll(animated: false)
            return
        }

        let backendView = activeBackend?.view(now: now) ?? .hidden
        let view = policy.effectiveView(backendView: backendView)

        // Release the microphone as soon as we leave `.listening` (orange dot goes away).
        if recordingActive && view.phase != .listening {
            stopAudioCapture()
        }

        // Collect finished dictation text at most once and queue for delivery.
        if let finishedText = activeBackend?.takeText(), !finishedText.isEmpty {
            policy.enqueuePendingCommit(text: finishedText, now: now)
        }

        // Deliver pending text if composition is closed (or after 10 s with composition commit).
        if policy.hasPendingCommit {
            _ = policy.processPendingCommit(
                now: now,
                hasComposition: snapshot.hasComposition || snapshot.hasMarkedText,
                commitComposition: {
                    controller.commitCompositionForVoice(client: snapshot.client)
                },
                insertText: { text in
                    controller.insertVoiceText(text, into: snapshot.client)
                }
            )
        }

        // Show or hide the bar (hidden whenever a composition is open).
        if VoiceSessionPolicy.shouldShowBar(phase: view.phase, hasComposition: snapshot.hasComposition) {
            let panel = ensureBarPanel()
            panel.update(
                view: view,
                theme: ImeThemeManager.shared.theme(),
                windowLevel: snapshot.windowLevel,
                near: snapshot.cursorRect
            )
        } else {
            barPanel?.hide(animated: view.phase == .hidden)
        }

        if view.phase == .hidden && !policy.hasPendingCommit {
            stopAudioCapture()
            stopPollingAndClearOwner()
        }
    }

    private func ensureBarPanel() -> VoiceBarPanel {
        if let barPanel { return barPanel }
        let panel = VoiceBarPanel()
        panel.onButtonAction = { [weak self] action in
            self?.handleBarButtonAction(action)
        }
        barPanel = panel
        return panel
    }

    private func handleBarButtonAction(_ action: VoiceBarButtonAction) {
        switch action {
        case .openSettings:
            let url = policy.permissionKindForSettings.systemSettingsURL
            dismissErrorNow()
            NSWorkspace.shared.open(url)
        case .openModelDownload:
            dismissErrorNow()
            if let url = URL(string: VoiceBarMetrics.voiceModelDownloadURI) {
                KeyTaoRuntime.openAppAction(url)
            }
        }
    }

    // MARK: - Engine Selection

    private func currentEngineChoice(refreshFromDisk: Bool) -> KeyTaoVoiceEngine {
        if refreshFromDisk {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let userDir = resolveUserDataDir(home: home)
            return KeyTaoVoiceEngineStore.shared.refresh(userDir: userDir)
        }
        return KeyTaoVoiceEngineStore.shared.current
    }

    private func isVoiceAvailable(for choice: KeyTaoVoiceEngine) -> Bool {
        switch choice {
        case .system:
            return true
        case .senseVoice:
            return VoiceHelperLocator.resolvedHelperPath() != nil
        }
    }

    private func backendFor(_ choice: KeyTaoVoiceEngine) -> VoiceRecognitionBackend {
        switch choice {
        case .system:
            if let systemBackend { return systemBackend }
            let created = SystemVoiceEngine()
            systemBackend = created
            return created
        case .senseVoice:
            if let senseVoiceBackend { return senseVoiceBackend }
            let created = SenseVoiceEngine()
            senseVoiceBackend = created
            return created
        }
    }

    private func currentEffectivePhase() -> VoicePhase {
        let now = ProcessInfo.processInfo.systemUptime
        let backendView = activeBackend?.view(now: now) ?? .hidden
        return policy.effectiveView(backendView: backendView).phase
    }
}
