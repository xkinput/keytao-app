import Cocoa
import InputMethodKit
import Carbon
import ApplicationServices
import CKeytaoCore
import QuartzCore

private let rimeModifierShift: UInt32 = 0x0001
private let rimeModifierLock: UInt32 = 0x0002
private let rimeModifierControl: UInt32 = 0x0004
private let rimeModifierAlt: UInt32 = 0x0008
private let rimeModifierSuper: UInt32 = 1 << 26
private let rimeReleaseMask: UInt32 = 1 << 30
private let rimeKeyReturn: UInt32 = 0xff0d
private let rimeKeyKeypadEnter: UInt32 = 0xff8d
private let rimeKeyF4: UInt32 = 0xffc1

private let chordModifiers: NSEvent.ModifierFlags = [.command, .control, .option]

/// KeyTao's IMKInputController subclass.
/// macOS creates one controller per client context and routes key events here.
final class KeyTaoInputController: IMKInputController, VoiceTextClientController {

    private static let syntheticCorrectionEventTag: Int64 = 0x4B544352 // "KTCR"
    private static var backspaceReplacementHostCache: [String: Bool] = [:]
    private static let controllers = NSHashTable<KeyTaoInputController>.weakObjects()
    private static weak var focusedController: KeyTaoInputController?
    private static weak var aiAssistantController: KeyTaoInputController?
    private static weak var aiLiveController: KeyTaoInputController?
    private static var keyHandlingDepth = 0
    private static var shuttingDown = false
    private static var schemaChangeTracker = KeyTaoSchemaChangeTracker()

    private var session: UnsafeMutableRawPointer?
    // Retain sessions for the 4 most recently deactivated controllers so quick
    // document switches stay instant even when no spare session is ready, while
    // evicting older controllers keeps long-running memory bounded to O(1).
    private static let maxRetainedInactiveSessions = 4
    private struct WeakController {
        weak var controller: KeyTaoInputController?
    }
    private static var inactiveSessionControllers: [WeakController] = []
    // Process-wide floating panels: IMKit retains controllers for every client
    // document over hours, so per-controller NSPanels multiply CoreAnimation
    // backing stores and AppKit view trees linearly with open windows/tabs.
    private static var sharedCandidatePanel: CandidatePanel?
    private static weak var candidatePanelOwner: KeyTaoInputController?
    private static var sharedModeIndicatorPanel: ModeIndicatorPanel?
    private static weak var modeIndicatorOwner: KeyTaoInputController?
    private static let sharedChordEventSource = CGEventSource(stateID: .combinedSessionState)
    private static var aiAssistantPanel: AiAssistantPanel?
    private static var aiLiveBar: AiLiveBarPanel?
    private var isLiveBarActiveOnSelf: Bool {
        Self.aiLiveController === self && Self.aiLiveBar?.isVisible == true
    }
    private var ownedCandidatePanel: CandidatePanel? {
        Self.candidatePanelOwner === self ? Self.sharedCandidatePanel : nil
    }
    private var lastModifierFlags: NSEvent.ModifierFlags = []
    private var modifierTap = KeyTaoModifierTap()
    private var hasComposition = false
    private var isActive = false
    private weak var activeClient: IMKTextInput?
    private var englishMode = false
    private var asciiMode = false
    private var chordComposer = false
    private var chordReleases = KeyTaoChordReleaseTracker()
    private var chordReleaseTimer: Timer?
    private var hasMarkedText = false
    private var lastPreeditCursor = 0
    private var hasLoggedMissingCursorRect = false
    private var keyPanelQueries: PanelQueries?
    private var panelQueryRevision: UInt64 = 0
    private var reloadObserver: NSObjectProtocol?
    private var aiShortcutsObserver: NSObjectProtocol?
    private var stateObserver: NSObjectProtocol?
    private var deploymentObserver: NSObjectProtocol?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var showingDeploymentHint = false
    private var normalCandidateModel: KeyTaoPanelModel?
    private enum PendingSyntheticEvent {
        case keyCode(Int)
        case unicode(String)
    }

    private let inputContextGeneration = KeyTaoInputContextGeneration()
    private var pendingCorrectionToken: UInt64 = 0
    private var pendingSyntheticEvents: [PendingSyntheticEvent] = []
    private var lastConsumedSyntheticKeyCode: Int?
    private var pendingSyntheticKeyDeadline: TimeInterval = 0
    private var keyTiming: KeyTiming?

    private struct KeyTiming {
        var clientIPC: UInt64 = 0
        var panelUpdate: UInt64 = 0
    }

    private final class PanelQueries {
        let generation: UInt64
        let client: IMKTextInput?
        var level: NSWindow.Level?
        var caret: NSRect?

        func invalidate() {
            level = nil
            caret = nil
        }

        init(generation: UInt64, client: IMKTextInput?) {
            self.generation = generation
            self.client = client
        }
    }

    // MARK: Lifecycle

    static var canTerminateForRelaunch: Bool { keyHandlingDepth == 0 }

    static func prepareForShutdown() {
        guard !shuttingDown else { return }
        shuttingDown = true
        VoiceDictationCoordinator.shared.cancelForShutdown()
        for controller in controllers.allObjects {
            if controller.hasComposition || controller.hasMarkedText {
                controller.endComposition(commit: true, client: controller.client())
            }
            controller.hidePalettes()
        }
        keytao_log_drain_key_stats()
    }

    static func resumeAfterCancelledShutdown() {
        shuttingDown = false
    }

    override init!(server: IMKServer!, delegate: Any!, client: Any!) {
        super.init(server: server, delegate: delegate, client: client)
        Self.controllers.add(self)
        KeyTaoRuntime.shared.start()
        reloadObserver = NotificationCenter.default.addObserver(
            forName: KeyTaoRuntime.didReloadNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.runtimeDidReload()
        }
        aiShortcutsObserver = NotificationCenter.default.addObserver(
            forName: KeyTaoRuntime.aiShortcutsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.updateCachedInputMenuTitles()
        }
        stateObserver = NotificationCenter.default.addObserver(
            forName: KeyTaoRuntime.stateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.predictionDidArrive()
        }
        deploymentObserver = NotificationCenter.default.addObserver(
            forName: KeyTaoRuntime.deploymentDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.isActive else { return }
            self.showDeploymentIndicator(client: self.client())
        }
        let wsCenter = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.didDeactivateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
        ] {
            workspaceObservers.append(
                wsCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                    self?.hostApplicationWentAway(note)
                }
            )
        }
    }

    deinit {
        chordReleaseTimer?.invalidate()
        if let reloadObserver {
            NotificationCenter.default.removeObserver(reloadObserver)
        }
        if let aiShortcutsObserver {
            NotificationCenter.default.removeObserver(aiShortcutsObserver)
        }
        if let stateObserver {
            NotificationCenter.default.removeObserver(stateObserver)
        }
        if let deploymentObserver {
            NotificationCenter.default.removeObserver(deploymentObserver)
        }
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        if let session {
            KeyTaoRuntime.shared.releaseSession(session)
        }
        Self.inactiveSessionControllers.removeAll { $0.controller == nil }
    }

    // MARK: IMKStateSetting

    override func recognizedEvents(_ sender: Any!) -> Int {
        Int(
            NSEvent.EventTypeMask.keyDown.rawValue
                | NSEvent.EventTypeMask.keyUp.rawValue
                | NSEvent.EventTypeMask.flagsChanged.rawValue
        )
    }

    override func activateServer(_ sender: Any!) {
        keytao_clear_prediction_context()
        clearPendingSyntheticKeys()
        pendingCorrectionToken &+= 1
        invalidateInputContext()
        resetDeploymentInput()
        clearPendingChordReleases()
        let client = (sender as? IMKTextInput) ?? self.client()
        Self.focusedController = self
        activeClient = client
        isActive = true
        removeFromInactiveSessionPool()
        VoiceDictationCoordinator.shared.notifyFocusOrClientChanged(
            controller: self,
            client: client,
            isActive: true
        )
        lastModifierFlags = NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask)
        modifierTap.clear()
        KeyTaoRuntime.shared.checkForReload()
        let hadSession = session != nil
        ensureSession()
        if hadSession { KeyTaoRuntime.shared.requestPrewarm() }
        DispatchQueue.global(qos: .utility).async {
            keytao_sync_input_habits()
        }
        refreshSessionState(from: client)
    }

    private func hostApplicationWentAway(_ notification: Notification) {
        guard !hasComposition,
              normalCandidateModel?.isPrediction == true
                || normalCandidateModel?.isPredictionLoading == true
                || ownedCandidatePanel?.isShowingCandidates == true else { return }
        if let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
           let clientBundle = activeClient?.bundleIdentifier(),
           let appBundle = app.bundleIdentifier,
           appBundle != clientBundle {
            return
        }
        dismissVisiblePredictionPopup()
    }

    override func deactivateServer(_ sender: Any!) {
        defer { keytao_log_drain_key_stats() }
        clearPendingSyntheticKeys()
        pendingCorrectionToken &+= 1
        let generation = invalidateInputContext()
        clearPendingChordReleases()
        isActive = false
        VoiceDictationCoordinator.shared.cancelForDeactivate(controller: self)
        if Self.focusedController === self { Self.focusedController = nil }
        if Self.aiLiveController === self {
            Self.aiLiveBar?.dismiss()
            Self.aiLiveController = nil
        }
        let client = (sender as? IMKTextInput) ?? activeClient
        activeClient = nil
        resetDeploymentInput()
        // The composition belongs to the client that is going away, so it has to
        // be handed back before the session is dropped; otherwise the client
        // keeps underlined marked text nobody owns any more.
        if hasComposition || hasMarkedText || normalCandidateModel?.isPrediction == true {
            endComposition(commit: true, client: client)
        }
        guard inputContextGeneration.isCurrent(generation) else {
            // The host called back into us while taking the text.
            if !isActive { retainInactiveSessionOrEvictOldest() }
            return
        }
        keytao_clear_prediction_context()
        hideCandidates()
        hideModeIndicator()
        retainInactiveSessionOrEvictOldest()
        lastModifierFlags = []
        modifierTap.clear()
        // Wait until IMKit's callback returns, including any reentrant key handling.
        DispatchQueue.main.async {
            guard Self.keyHandlingDepth == 0,
                  !Self.controllers.allObjects.contains(where: {
                      $0.isActive || $0.hasComposition || $0.hasMarkedText
                  }),
                  KeyTaoExecutableUpdateGuard.shared.hasChanged else { return }
            NSLog("KeyTao: executable replaced; exiting for relaunch")
            Self.prepareForShutdown()
            NSApp.terminate(nil)
        }
    }

    /// The system asks for every visible piece of input method UI to go away.
    override func hidePalettes() {
        if !isActive {
            VoiceDictationCoordinator.shared.cancelForDeactivate(controller: self)
        }
        resetDeploymentInput()
        hideCandidates()
        hideModeIndicator()
        super.hidePalettes()
    }

    // MARK: Key handling

    /// Called for key events in the client app. Return true only when librime consumes it.
    override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
        let recordsTiming = event?.type == .keyDown && keytao_log_enabled(1)
        let keyStarted = recordsTiming ? DispatchTime.now().uptimeNanoseconds : 0
        guard !Self.shuttingDown else { return false }
        Self.keyHandlingDepth += 1
        defer { Self.keyHandlingDepth -= 1 }
        guard let event else { return false }
        if event.type == .keyDown || event.type == .keyUp {
            if event.cgEvent?.getIntegerValueField(.eventSourceUserData) == Self.syntheticCorrectionEventTag
                || consumePendingSyntheticKey(event) {
                // Let our own inline-correction Backspaces pass directly to the host
                // without clearing the freshly corrected prediction context or cancelling
                // the scheduled replacement insertText.
                return false
            }
        }
        if isActive {
            updatePredictionClient(sender as? IMKTextInput)
        }

        let previousPanelQueries = keyPanelQueries
        let previousKeyTiming = keyTiming
        keyPanelQueries = PanelQueries(generation: inputContextGeneration.current, client: sender as? IMKTextInput)
        keyTiming = recordsTiming ? KeyTiming() : nil
        defer {
            previousPanelQueries?.invalidate()
            keyPanelQueries = previousPanelQueries
            keyTiming = previousKeyTiming
        }

        if event.type == .flagsChanged {
            return handleFlagsChanged(event, client: sender as? IMKTextInput)
        }
        if event.type == .keyUp {
            if VoiceDictationCoordinator.shared.handleKeyUp(event) {
                return true
            }
            guard chordComposer else { return false }
            let pressedKeyval = chordReleases.takeRelease(keyCode: event.keyCode)
            let keyval = pressedKeyval ?? rimeKeyValue(from: event)
            if chordReleases.isEmpty { clearPendingChordReleases() }
            let modifiers = pressedKeyval == nil ? rimeModifiers(from: event.modifierFlags) : 0
            guard KeyTaoChordKeyPolicy.shouldForwardRelease(
                chordComposer: chordComposer, asciiMode: asciiMode,
                keyval: keyval, modifiers: modifiers
            ), let session = ensureSession(),
               let state = KeyTaoImeState.consuming(keytao_session_process_key_json(
                   session, keyval, modifiers | rimeReleaseMask
               )) else { return false }
            apply(state, to: sender)
            return state.accepted
        }
        guard event.type == .keyDown else { return false }
        pendingCorrectionToken &+= 1
        if VoiceDictationCoordinator.shared.handleKeyDown(
            event,
            controller: self,
            client: sender as? IMKTextInput
        ) {
            modifierTap.clear()
            return true
        }
        if AiAssistantPanel.isToggle(event) {
            if !IsSecureEventInputEnabled(), let client = sender as? IMKTextInput {
                modifierTap.clear()
                if !event.isARepeat { toggleAiAssistant(client: client) }
                return true
            }
        } else if let liveMode = AiLiveBarPanel.liveToggleMode(event) {
            if !IsSecureEventInputEnabled(), let client = sender as? IMKTextInput {
                modifierTap.clear()
                if !event.isARepeat { toggleAiLiveBar(mode: liveMode, client: client) }
                return true
            }
        } else if Self.aiAssistantController === self, Self.aiAssistantPanel?.isVisible == true,
                  !IsSecureEventInputEnabled(),
                  Self.aiAssistantPanel?.handleShortcut(event) == true {
            return true
        } else if isLiveBarActiveOnSelf, !IsSecureEventInputEnabled() {
            if AiLiveBarPanel.isApplyShortcut(event), !hasComposition, Self.aiLiveBar?.hasReadyResult == true {
                if !event.isARepeat { Self.aiLiveBar?.applyCurrentResult() }
                return true
            }
            if event.keyCode == kVK_Escape, !hasComposition, ownedCandidatePanel?.isShowingCandidates != true {
                if !event.isARepeat { Self.aiLiveBar?.dismiss() }
                return true
            }
        }
        let generation = inputContextGeneration.current
        let deploymentTheme = deploymentKeyPressed(client: sender as? IMKTextInput)
        guard inputContextGeneration.isCurrent(generation) else { return false }

        // Any ordinary key makes a pending modifier press part of a shortcut.
        modifierTap.clear()

        let modifiers = rimeModifiers(from: event.modifierFlags)
        if modifiers & rimeModifierSuper != 0 {
            // Command chords are reserved by the window system; librime never
            // binds them on macOS. Discard any held-back habit pair on
            // Cmd+Backspace / Cmd+ForwardDelete / Cmd+Z (Small 4 / R5), and
            // clear prediction context on all other Command chords.
            if hasMarkedText && !hasComposition { commitComposition(sender) }
            if !hasComposition {
                let isDeleteOrUndo = event.keyCode == kVK_Delete
                    || event.keyCode == kVK_ForwardDelete
                    || ((event.keyCode == kVK_ANSI_Z
                        || event.charactersIgnoringModifiers?.lowercased() == "z")
                        && modifiers & rimeModifierShift == 0)
                if isDeleteOrUndo, let session = self.session {
                    keytao_session_discard_prediction_after_delete(session)
                } else {
                    keytao_clear_prediction_context()
                }
                if normalCandidateModel?.isPrediction == true {
                    normalCandidateModel = nil
                    hideCandidates()
                }
            }
            return false
        }
        guard !keytao_deployment_blocks_input() else {
            // Nothing usable yet: keep asking, so a missed reload event cannot
            // leave every key swallowed until the next focus change.
            KeyTaoRuntime.shared.requestInitialization()
            return true
        }

        guard let session = ensureSession() else { return false }

        let keyval = rimeKeyValue(from: event)
        if keyval == 0 {
            // Nothing librime can be told about this key. Handing it to the app
            // while marked text is still on screen would interleave the two, so
            // the composition is closed first.
            if hasComposition || hasMarkedText || normalCandidateModel?.isPrediction == true {
                commitComposition(sender)
            }
            return false
        }
        // The key set lives in keytao-core::key_policy, not here. The cached
        // flag skips the call only during real composition. Core routes
        // prediction keys even while the placeholder owns marked text.
        if !hasComposition, keytao_key_policy_should_bypass(session, keyval, modifiers) {
            let hadStandalonePrediction = normalCandidateModel?.isPrediction == true
                || normalCandidateModel?.isPredictionLoading == true
            if hasMarkedText {
                clearMarkedText(client: sender as? IMKTextInput)
            }
            if hadStandalonePrediction {
                normalCandidateModel = nil
                hideCandidates()
            }
            // Notify core off the disk path: discards held-back habit pair on
            // Backspace/Delete, breaks habit chain on Enter/Space/navigation,
            // and clears any unfocused prediction overlay.
            keytao_session_key_left_to_application(session, keyval, modifiers)
            if Self.clearsPredictionContextOnBypass(keyval) {
                keytao_clear_prediction_context()
            }
            if isLiveBarActiveOnSelf {
                if keyval == rimeKeyReturn || keyval == rimeKeyKeypadEnter {
                    Self.aiLiveBar?.notifySentenceBoundaryReset()
                } else if keyval == 0xff08 || keyval == 0xffff {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.isLiveBarActiveOnSelf else { return }
                        Self.aiLiveBar?.notifyTypingActivity(isComposing: false)
                    }
                }
            }
            return false
        }

        let usesEnterPath = keytao_key_policy_is_enter(keyval)
            && modifiers & (rimeModifierControl | rimeModifierAlt) == 0
        let theme = deploymentTheme ?? ImeThemeManager.shared.themeForKeyPath()
        let ffiStarted = recordsTiming ? DispatchTime.now().uptimeNanoseconds : 0
        let json = usesEnterPath
            ? keytao_session_process_enter_json(session)
            : keytao_session_process_key_with_panel_json(
                session, keyval, modifiers,
                ownedCandidatePanel?.isShowingCandidates == true
                    && (!theme.ui.hideCandidatePanel || normalCandidateModel?.isPackageSwitcher == true
                        || normalCandidateModel?.isPrediction == true),
                theme.panel.orientation == .vertical
            )
        let decodeStarted = recordsTiming ? DispatchTime.now().uptimeNanoseconds : 0
        guard let state = KeyTaoImeState.consuming(json) else { return false }
        let decoded = recordsTiming ? DispatchTime.now().uptimeNanoseconds : 0

        chordReleases.record(
            keyCode: event.keyCode, keyval: keyval,
            chordComposer: state.chordComposer, asciiMode: state.asciiMode,
            accepted: state.accepted, now: ProcessInfo.processInfo.systemUptime,
            isPressed: Self.sharedChordEventSource != nil
                && CGEventSource.keyState(.combinedSessionState, key: event.keyCode)
        )
        if !chordReleases.isEmpty && chordReleaseTimer == nil {
            // IMKit does not reliably deliver printable keyUp events.
            let timer = Timer(timeInterval: 0.008, repeats: true) { [weak self] _ in
                self?.pollPendingChordReleases()
            }
            chordReleaseTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
        apply(state, to: sender, theme: theme)
        if isLiveBarActiveOnSelf, !state.accepted, !hasComposition, (0x20...0x7e).contains(keyval) {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isLiveBarActiveOnSelf, !self.hasComposition else { return }
                Self.aiLiveBar?.notifyTypingActivity(isComposing: false)
            }
        }
        if let timing = keyTiming {
            let elapsed = DispatchTime.now().uptimeNanoseconds - keyStarted
            state.schemaId.withCString { schema in
                keytao_log_keystroke_stages(
                    schema, Double(elapsed) / 1_000_000,
                    Double(decodeStarted - ffiStarted) / 1_000_000,
                    Double(decoded - decodeStarted) / 1_000_000,
                    timing.clientIPC == 0 ? .nan : Double(timing.clientIPC) / 1_000_000,
                    timing.panelUpdate == 0 ? .nan : Double(timing.panelUpdate) / 1_000_000
                )
            }
        }
        return state.accepted
    }

    private func measureKeyStage<T>(_ stage: WritableKeyPath<KeyTiming, UInt64>, _ work: () -> T) -> T {
        guard var timing = keyTiming else { return work() }
        keyTiming = nil
        let started = DispatchTime.now().uptimeNanoseconds
        let result = work()
        timing[keyPath: stage] += DispatchTime.now().uptimeNanoseconds - started
        keyTiming = timing
        return result
    }

    private func pollPendingChordReleases() {
        guard Self.keyHandlingDepth == 0 else { return }
        Self.keyHandlingDepth += 1
        defer { Self.keyHandlingDepth -= 1 }
        guard isActive, chordComposer, !asciiMode, let session, let client = client() else {
            clearPendingChordReleases()
            return
        }
        let generation = inputContextGeneration.current
        let released = chordReleases.poll(now: ProcessInfo.processInfo.systemUptime) { keyCode in
            guard Self.sharedChordEventSource != nil else { return nil }
            return CGEventSource.keyState(.combinedSessionState, key: keyCode)
        }
        if chordReleases.isEmpty { clearPendingChordReleases() }
        for keyval in released {
            guard inputContextGeneration.isCurrent(generation), isActive, chordComposer, !asciiMode else { return }
            guard let state = KeyTaoImeState.consuming(
                keytao_session_process_key_json(session, keyval, rimeReleaseMask)
            ) else { continue }
            keyPanelQueries = PanelQueries(generation: generation, client: client)
            defer { keyPanelQueries = nil }
            apply(state, to: client)
        }
    }

    private func clearPendingChordReleases() {
        chordReleaseTimer?.invalidate()
        chordReleaseTimer = nil
        chordReleases.clear()
    }

    // MARK: Commit / cancel

    override func commitComposition(_ sender: Any!) {
        let shouldEndComposition = hasComposition || hasMarkedText || normalCandidateModel?.isPrediction == true
        let generation = invalidateInputContext()
        resetDeploymentInput()
        clearPendingChordReleases()
        guard shouldEndComposition else {
            hideCandidates()
            hideModeIndicator()
            VoiceDictationCoordinator.shared.notifyCompositionChanged(controller: self)
            return
        }
        endComposition(commit: true, client: (sender as? IMKTextInput) ?? activeClient)
        guard inputContextGeneration.isCurrent(generation) else { return }
        hideCandidates()
        hideModeIndicator()
        VoiceDictationCoordinator.shared.notifyCompositionChanged(controller: self)
    }

    override func cancelComposition() {
        let generation = invalidateInputContext()
        resetDeploymentInput()
        endComposition(commit: false, client: client())
        guard inputContextGeneration.isCurrent(generation) else { return }
        hideCandidates()
        hideModeIndicator()
        VoiceDictationCoordinator.shared.notifyCompositionChanged(controller: self)
    }

    /// Ends the composition session in both directions: librime forgets it and
    /// the client is left without marked text.
    private func endComposition(commit: Bool, client: IMKTextInput?) {
        clearPendingChordReleases()
        let generation = inputContextGeneration.current
        guard let session else {
            clearMarkedText(client: client)
            return
        }

        let json = commit
            ? keytao_session_commit_composition_json(session)
            : keytao_session_clear_composition_json(session)
        if let state = KeyTaoImeState.consuming(json) {
            apply(state, to: client)
        }
        guard inputContextGeneration.isCurrent(generation) else { return }

        if hasComposition {
            // librime kept something composing; the session is over regardless.
            if let state = KeyTaoImeState.consuming(keytao_session_clear_composition_json(session)) {
                englishMode = state.englishMode
            }
        }
        if hasComposition || hasMarkedText { clearMarkedText(client: client) }
    }

    // MARK: State application

    private func apply(_ state: KeyTaoImeState, to sender: Any?, theme: ImeTheme = ImeThemeManager.shared.theme()) {
        // Every engine call funnels here; Lua may have just written a request file.
        KeyTaoRuntime.shared.requestClaims()
        if Self.schemaChangeTracker.observe(
            schemaId: state.schemaId,
            isPackageSwitcher: state.isPackageSwitcher
        ) {
            KeyTaoRuntime.shared.requestAiShortcutsRefresh()
        }
        let client = sender as? IMKTextInput
        let generation = inputContextGeneration.current
        let didCommit = !state.committed.isEmpty

        if didCommit {
            invalidatePanelQueries()
            inputContextGeneration.prepareForCommit(hasComposition: state.hasComposition)
            if state.deleteBefore > 0 {
                guard inputContextGeneration.perform(generation, {
                    defer { invalidatePanelQueries() }
                    measureKeyStage(\.clientIPC) {
                        if !applyCorrection(state, to: client, generation: generation) {
                            keytao_clear_prediction_context()
                        }
                    }
                }) else { return }
            } else {
                if hasMarkedText {
                    guard inputContextGeneration.perform(generation, {
                        clearMarkedText(client: client, preserveCursorRect: true)
                    }) else { return }
                }
                guard inputContextGeneration.perform(generation, {
                    defer { invalidatePanelQueries() }
                    measureKeyStage(\.clientIPC) {
                        _ = withObjCExceptionCatch {
                            client?.insertText(state.committed, replacementRange: NSRange(location: NSNotFound, length: 0))
                        }
                    }
                }) else { return }
            }
        }

        // Publish ownership before the host call, so a reentrant commit/cancel
        // sees the composition being installed and can end it immediately.
        hasComposition = state.hasComposition
        if (hasComposition || state.hasPredictionCandidates), !hasMarkedText {
            // Some clients return invalid caret geometry once marked text is installed.
            invalidatePanelQueries()
            let rect = measureKeyStage(\.clientIPC) {
                cursorRect(for: client, refreshAnchor: didCommit, installingMarkedText: true)
            }
            guard rect != nil, inputContextGeneration.isCurrent(generation) else { return }
        }
        guard inputContextGeneration.perform(generation, {
            updateMarkedText(state, client: client, theme: theme)
        }) else { return }
        hasComposition = state.hasComposition
        englishMode = state.englishMode
        asciiMode = state.asciiMode
        chordComposer = state.chordComposer
        if !chordComposer || asciiMode { clearPendingChordReleases() }

        let suppressStandalonePrediction = isLiveBarActiveOnSelf
            && !state.hasComposition
            && (state.prediction || state.predictionLoading)
        if suppressStandalonePrediction
            || (!state.predictionLoading && state.candidatePanel.candidates.isEmpty && (state.preedit.isEmpty || theme.ui.effectiveEmbeddedComposition)) {
            normalCandidateModel = nil
        } else {
            normalCandidateModel = panelModel(for: state, theme: theme)
        }
        if isLiveBarActiveOnSelf {
            let anchor = cursorRect(for: client) ?? .zero
            Self.aiLiveBar?.reposition(near: anchor, preferAbove: state.hasComposition || normalCandidateModel != nil)
            if didCommit || state.hasComposition {
                Self.aiLiveBar?.notifyTypingActivity(isComposing: state.hasComposition)
            }
        }
        if KeyTaoRuntime.shared.deploymentHint != nil || showingDeploymentHint {
            KeyTaoRuntime.shared.refreshDeploymentHint()
        }
        guard inputContextGeneration.isCurrent(generation) else { return }
        showDeploymentIndicator(client: client, theme: theme)
        if let hint = state.switchHint, inputContextGeneration.isCurrent(generation) {
            showModeIndicator(
                KeyTaoModeHintModel(asciiMode: state.englishMode, text: hint),
                client: client,
                theme: theme
            )
        }
        VoiceDictationCoordinator.shared.notifyCompositionChanged(controller: self)
    }

    private func clearMarkedText(client: IMKTextInput?, preserveCursorRect: Bool = false) {
        // Client callbacks can synchronously reenter the controller. Release
        // ownership before asking the client to clear our marked text.
        let ownedMarkedText = hasMarkedText
        hasComposition = false
        lastPreeditCursor = 0
        hasMarkedText = false
        invalidatePanelQueries()
        if !preserveCursorRect { inputContextGeneration.clearCursorRect() }
        guard ownedMarkedText, let client else { return }
        setMarkedText(
            "",
            client: client,
            selectionRange: NSRange(location: 0, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
    }

    private func updateMarkedText(_ state: KeyTaoImeState, client: IMKTextInput?, theme: ImeTheme) {
        let generation = inputContextGeneration.current
        let needsInsertionRange = state.hasPredictionCandidates || (state.hasComposition && state.preedit.isEmpty)
        let selectedRange = !hasMarkedText && needsInsertionRange
            ? measureKeyStage(\.clientIPC) { client?.selectedRange() ?? NSRange(location: NSNotFound, length: 0) }
            : NSRange(location: NSNotFound, length: 0)
        guard inputContextGeneration.isCurrent(generation) else { return }
        let decision = KeyTaoMarkedTextPolicy.decide(
            preedit: state.preedit,
            commitPreview: state.commitPreview,
            hasComposition: state.hasComposition,
            hasPredictionCandidates: state.hasPredictionCandidates,
            isPackageSwitcher: state.isPackageSwitcher,
            embeddedComposition: theme.ui.effectiveEmbeddedComposition,
            hideCandidatePanel: theme.ui.hideCandidatePanel,
            hadMarkedText: hasMarkedText,
            selectedRange: selectedRange
        )
        switch decision {
        case .none:
            lastPreeditCursor = 0
            invalidatePanelQueries()
            inputContextGeneration.clearCursorRect()
        case .clear:
            clearMarkedText(client: client)
        case let .placeholder(replacementRange):
            lastPreeditCursor = 0
            guard let client else { return }
            // Keep a non-empty marked range so clients suppress default key actions.
            hasMarkedText = true
            setMarkedText(
                KeyTaoMarkedTextPolicy.placeholderText,
                client: client,
                selectionRange: NSRange(location: 0, length: 0),
                replacementRange: replacementRange
            )
        case let .inline(preedit, hidden):
            let length = preedit.utf16.count
            // ImeState counts in Unicode scalars, IMKit's NSRange counts UTF-16.
            lastPreeditCursor = hidden ? length : preedit.keytaoUtf16Offset(fromCharacterOffset: state.cursor)
            guard let client else { return }

            let selectionStart = min(
                preedit.keytaoUtf16Offset(fromCharacterOffset: state.selStart),
                length
            )
            let selectionEnd = min(
                max(preedit.keytaoUtf16Offset(fromCharacterOffset: state.selEnd), selectionStart),
                length
            )

            let marked = NSMutableAttributedString(string: preedit)
            // What Rime already converted, what it is converting now, and what is
            // still raw input each get the style macOS input methods use for it.
            if hidden {
                mark(marked, NSRange(location: 0, length: length), style: kTSMHiliteConvertedText)
            } else if selectionEnd > selectionStart {
                mark(marked, NSRange(location: 0, length: selectionStart), style: kTSMHiliteConvertedText)
                mark(
                    marked,
                    NSRange(location: selectionStart, length: selectionEnd - selectionStart),
                    style: kTSMHiliteSelectedRawText
                )
                mark(
                    marked,
                    NSRange(location: selectionEnd, length: length - selectionEnd),
                    style: kTSMHiliteRawText
                )
            } else {
                mark(marked, NSRange(location: 0, length: selectionStart), style: kTSMHiliteConvertedText)
                mark(
                    marked,
                    NSRange(location: selectionStart, length: length - selectionStart),
                    style: kTSMHiliteSelectedRawText
                )
            }

            hasMarkedText = true
            setMarkedText(
                marked,
                client: client,
                selectionRange: NSRange(location: min(lastPreeditCursor, length), length: 0),
                replacementRange: NSRange(location: NSNotFound, length: 0)
            )
        }
    }

    private func setMarkedText(_ text: Any, client: IMKTextInput, selectionRange: NSRange, replacementRange: NSRange) {
        invalidatePanelQueries()
        defer { invalidatePanelQueries() }
        measureKeyStage(\.clientIPC) {
            _ = withObjCExceptionCatch {
                client.setMarkedText(text, selectionRange: selectionRange, replacementRange: replacementRange)
            }
        }
    }

    private func mark(_ text: NSMutableAttributedString, _ range: NSRange, style: Int) {
        guard range.length > 0, range.location >= 0 else { return }
        guard let attributes = mark(forStyle: style, at: range) as? [NSAttributedString.Key: Any] else {
            return
        }
        text.addAttributes(attributes, range: range)
    }

    // MARK: Candidate window helpers

    private func panelModel(for state: KeyTaoImeState, theme: ImeTheme) -> KeyTaoPanelModel {
        var model = state.candidatePanel
        model.isPackageSwitcher = state.isPackageSwitcher
        model.isPrediction = state.prediction
        model.predictionSource = state.predictionSource
        model.isPredictionLoading = state.predictionLoading
        model.cloudStart = state.cloudStart
        model.cloudFocused = state.cloudFocused
        model.schemaID = state.schemaId
        if theme.ui.effectiveEmbeddedComposition || state.preedit.isEmpty {
            model.preedit = nil
            model.preeditCaretRange = nil
        } else {
            var scalars = Array(state.preedit.unicodeScalars)
            let cursor = min(max(state.cursor, 0), scalars.count)
            scalars.insert("|", at: cursor)
            model.preedit = String(String.UnicodeScalarView(scalars))
            model.preeditCaretRange = NSRange(
                location: state.preedit.keytaoUtf16Offset(fromCharacterOffset: cursor),
                length: 1
            )
        }
        return model
    }

    private static func clearsPredictionContextOnBypass(_ keyval: UInt32) -> Bool {
        switch keyval {
        case rimeKeyReturn, rimeKeyKeypadEnter, 0xff08, 0xff09, 0xff1b, 0xffff, 0xff50...0xff57:
            return true
        default:
            return false
        }
    }

    private static func requiresBackspaceReplacement(_ host: NSRunningApplication?, bundleID: String?) -> Bool {
        if let bundleID, let cached = backspaceReplacementHostCache[bundleID] {
            return cached
        }
        var detected = InlineCorrection.requiresBackspaceReplacement(bundleID: bundleID)
        if !detected, let bundleURL = host?.bundleURL {
            let frameworks = bundleURL.appendingPathComponent("Contents/Frameworks")
            for marker in InlineCorrection.backspaceHostFrameworkMarkers {
                if FileManager.default.fileExists(atPath: frameworks.appendingPathComponent(marker).path) {
                    detected = true
                    break
                }
            }
        }
        if let bundleID {
            backspaceReplacementHostCache[bundleID] = detected
        }
        return detected
    }

    private static func logCorrectionEvent(
        bundle: String,
        chromium: Bool,
        postAccess: Bool,
        marked: NSRange,
        selection: NSRange,
        reqLen: Int,
        path: String
    ) {
        guard keytao_log_enabled(1) else { return }
        let logURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/keytao/log/inline-correction.jsonl")
        let entry = "{\"ts\":\(Int(Date().timeIntervalSince1970)),\"bundle\":\"\(bundle)\",\"chromium\":\(chromium),\"postAccess\":\(postAccess),\"markedLoc\":\(marked.location == NSNotFound ? -1 : marked.location),\"markedLen\":\(marked.length),\"selLoc\":\(selection.location == NSNotFound ? -1 : selection.location),\"selLen\":\(selection.length),\"reqLen\":\(reqLen),\"path\":\"\(path)\"}\n"
        guard let data = entry.data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: logURL.path),
           let handle = try? FileHandle(forWritingTo: logURL) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            try? handle.close()
        } else {
            try? FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: logURL)
        }
    }

    private func applyCorrection(_ state: KeyTaoImeState, to client: IMKTextInput?, generation: UInt64) -> Bool {
        guard let client else { return false }
        let fullLength = state.replaceOriginal?.utf16.count ?? state.deleteBefore
        let delta: InlineCorrection.MinimalDelta
        if let original = state.replaceOriginal {
            delta = InlineCorrection.minimalReplacement(original: original, committed: state.committed)
        } else {
            delta = InlineCorrection.MinimalDelta(
                prefixUtf16Count: 0,
                deleteOriginal: String(repeating: " ", count: state.deleteBefore),
                insertText: state.committed
            )
        }
        if delta.deleteCharCount == 0 {
            if !delta.insertText.isEmpty {
                if hasMarkedText {
                    clearMarkedText(client: client, preserveCursorRect: true)
                    guard inputContextGeneration.isCurrent(generation) else { return false }
                }
                client.insertText(delta.insertText, replacementRange: NSRange(location: NSNotFound, length: 0))
            }
            return true
        }
        let deleteCount = state.replaceOriginal != nil ? delta.deleteCharCount : state.deleteBefore
        let deleteUtf16 = state.replaceOriginal != nil ? delta.deleteUtf16Count : state.deleteBefore
        let insertText = delta.insertText
        let marked = hasMarkedText ? client.markedRange() : NSRange(location: NSNotFound, length: 0)
        let host = NSWorkspace.shared.frontmostApplication
        let clientBundle = client.bundleIdentifier() ?? host?.bundleIdentifier ?? ""
        let useBackspace = Self.requiresBackspaceReplacement(host, bundleID: clientBundle)
        let isTerminal = InlineCorrection.isTerminalHost(bundleID: clientBundle)
            || InlineCorrection.isTerminalHost(bundleID: host?.bundleIdentifier)
        let postAccess = CGPreflightPostEventAccess()

        // In Chromium/Electron, Qt (e.g. macOS WeChat 4.x, Telegram), Flutter,
        // JetBrains, and terminal hosts, `insertText(_:replacementRange:)` with a
        // non-NSNotFound range either appends at the cursor or wipes the paragraph.
        // For GUI hosts, prefer non-destructive Shift+Left selection + atomic
        // `insertText` (zero data loss if interrupted, minimal single-step undo,
        // selection-verified with automatic Backspace fallback). For terminals,
        // use minimal-delta Backspace + cursor-verified `insertText`.
        if useBackspace {
            if hasMarkedText {
                clearMarkedText(client: client, preserveCursorRect: true)
                guard inputContextGeneration.isCurrent(generation) else { return false }
            }
            let selection = client.selectedRange()
            guard deleteCount <= 24,
                  let host,
                  host.bundleIdentifier == nil || clientBundle.isEmpty || host.bundleIdentifier == clientBundle
            else {
                Self.logCorrectionEvent(bundle: clientBundle, chromium: true, postAccess: postAccess,
                                        marked: marked, selection: selection, reqLen: deleteUtf16, path: "backspace_guard_skip")
                return false
            }
            if !postAccess {
                AccessibilityPermissionHelper.shared.correctionNeedsAccess()
                Self.logCorrectionEvent(bundle: clientBundle, chromium: true, postAccess: false,
                                        marked: marked, selection: selection, reqLen: deleteUtf16, path: "backspace_need_permission")
                return false
            }
            guard inputContextGeneration.isCurrent(generation) else { return false }
            if !isTerminal {
                return performShiftSelectReplacement(
                    deleteCount: deleteCount,
                    deleteUtf16: deleteUtf16,
                    insertText: insertText,
                    beforeSelection: selection,
                    marked: marked,
                    host: host,
                    clientBundle: clientBundle
                )
            }
            return performBackspaceReplacement(
                deleteCount: deleteCount,
                deleteUtf16: deleteUtf16,
                insertText: insertText,
                beforeSelection: selection,
                marked: marked,
                host: host,
                clientBundle: clientBundle,
                chromium: true
            )
        }

        // Native macOS AppKit / WebKit path: verify full `replaceOriginal` before
        // clearing placeholder, clear marked text, then replace only the minimal
        // differing suffix range atomically.
        var preVerifiedRange: NSRange?
        if hasMarkedText, let atomic = InlineCorrection.atomicRange(before: marked, length: fullLength) {
            let resolved = InlineCorrection.resolveReplacement(
                verifyRange: atomic.verify,
                replaceRange: atomic.verify,
                expected: state.replaceOriginal
            ) { range in
                client.attributedSubstring(from: range)?.string
            }
            guard inputContextGeneration.isCurrent(generation) else { return false }
            if let verified = resolved {
                preVerifiedRange = verified
            } else {
                clearMarkedText(client: client, preserveCursorRect: true)
                Self.logCorrectionEvent(bundle: clientBundle, chromium: false, postAccess: postAccess,
                                        marked: marked, selection: NSRange(location: NSNotFound, length: 0),
                                        reqLen: fullLength, path: "native_marked_mismatch")
                return false
            }
        }

        if hasMarkedText {
            clearMarkedText(client: client, preserveCursorRect: true)
            guard inputContextGeneration.isCurrent(generation) else { return false }
        }

        if let verified = preVerifiedRange {
            let replaceRange = NSRange(
                location: verified.location + delta.prefixUtf16Count,
                length: max(0, verified.length - delta.prefixUtf16Count)
            )
            client.insertText(insertText, replacementRange: replaceRange)
            let after = client.selectedRange()
            let appended = InlineCorrection.didReplacementAppend(
                replaceRange: replaceRange,
                insertedUtf16Length: insertText.utf16.count,
                selectionAfter: after
            )
            if appended, !clientBundle.isEmpty {
                Self.backspaceReplacementHostCache[clientBundle] = true
            }
            Self.logCorrectionEvent(bundle: clientBundle, chromium: appended, postAccess: postAccess,
                                    marked: marked, selection: replaceRange, reqLen: deleteUtf16,
                                    path: appended ? "native_marked_replace_appended" : "native_marked_replace")
            return true
        }

        let selection = client.selectedRange()
        if let range = InlineCorrection.range(before: selection, length: fullLength) {
            let resolved = InlineCorrection.resolveReplacement(
                verifyRange: range,
                replaceRange: range,
                expected: state.replaceOriginal
            ) { probe in
                client.attributedSubstring(from: probe)?.string
            }
            guard inputContextGeneration.isCurrent(generation) else { return false }
            if let resolved {
                let replaceRange = NSRange(
                    location: resolved.location + delta.prefixUtf16Count,
                    length: max(0, resolved.length - delta.prefixUtf16Count)
                )
                client.insertText(insertText, replacementRange: replaceRange)
                let after = client.selectedRange()
                let appended = InlineCorrection.didReplacementAppend(
                    replaceRange: replaceRange,
                    insertedUtf16Length: insertText.utf16.count,
                    selectionAfter: after
                )
                if appended, !clientBundle.isEmpty {
                    Self.backspaceReplacementHostCache[clientBundle] = true
                }
                Self.logCorrectionEvent(bundle: clientBundle, chromium: appended, postAccess: postAccess,
                                        marked: marked, selection: selection, reqLen: deleteUtf16,
                                        path: appended ? "native_sel_replace_appended" : "native_sel_replace")
                return true
            }
            Self.logCorrectionEvent(bundle: clientBundle, chromium: false, postAccess: postAccess,
                                    marked: marked, selection: selection, reqLen: fullLength, path: "native_sel_mismatch")
            return false
        }

        let canFallback = selection.length == 0
            && (selection.location == NSNotFound || selection.location < fullLength)
            && deleteCount <= 24
        guard canFallback,
              let host,
              let bundle = host.bundleIdentifier, bundle == client.bundleIdentifier(),
              postAccess,
              inputContextGeneration.isCurrent(generation) else {
            Self.logCorrectionEvent(bundle: clientBundle, chromium: false, postAccess: postAccess,
                                    marked: marked, selection: selection, reqLen: deleteUtf16, path: "native_skipped")
            return false
        }
        return performBackspaceReplacement(
            deleteCount: deleteCount,
            deleteUtf16: deleteUtf16,
            insertText: insertText,
            beforeSelection: selection,
            marked: marked,
            host: host,
            clientBundle: clientBundle,
            chromium: false
        )
    }

    private func performShiftSelectReplacement(
        deleteCount: Int,
        deleteUtf16: Int,
        insertText: String,
        beforeSelection: NSRange,
        marked: NSRange,
        host: NSRunningApplication,
        clientBundle: String
    ) -> Bool {
        let chunks = Self.unicodeChunks(insertText)
        let window = max(InlineCorrection.backspaceInsertDelay(deleteCount: deleteCount) + 0.25, 0.35)
        var expected: [PendingSyntheticEvent] = Array(repeating: .keyCode(kVK_LeftArrow), count: deleteCount)
        expected.append(contentsOf: chunks.map { .unicode($0) })
        armPendingSyntheticEvents(expected, window: window)
        guard Self.postHostKey(kVK_LeftArrow, count: deleteCount, flags: .maskShift, to: host),
              Self.postHostUnicodeChunks(chunks, to: host) else {
            clearPendingSyntheticKeys()
            return false
        }
        Self.logCorrectionEvent(bundle: clientBundle, chromium: true, postAccess: true,
                                marked: marked, selection: beforeSelection, reqLen: deleteUtf16,
                                path: "shift_select_unicode_posted")
        return true
    }

    private func performBackspaceReplacement(
        deleteCount: Int,
        deleteUtf16: Int,
        insertText: String,
        beforeSelection: NSRange,
        marked: NSRange,
        host: NSRunningApplication,
        clientBundle: String,
        chromium: Bool
    ) -> Bool {
        let chunks = Self.unicodeChunks(insertText)
        let window = max(InlineCorrection.backspaceInsertDelay(deleteCount: deleteCount) + 0.25, 0.35)
        var expected: [PendingSyntheticEvent] = Array(repeating: .keyCode(kVK_Delete), count: deleteCount)
        expected.append(contentsOf: chunks.map { .unicode($0) })
        armPendingSyntheticEvents(expected, window: window)
        guard Self.postHostKey(kVK_Delete, count: deleteCount, to: host),
              Self.postHostUnicodeChunks(chunks, to: host) else {
            clearPendingSyntheticKeys()
            return false
        }
        Self.logCorrectionEvent(bundle: clientBundle, chromium: chromium, postAccess: true,
                                marked: marked, selection: beforeSelection, reqLen: deleteUtf16,
                                path: chromium ? "backspace_unicode_posted" : "native_backspace_unicode_posted")
        return true
    }

    private func showCandidates(_ model: KeyTaoPanelModel, client: IMKTextInput?, theme: ImeTheme) {
        let generation = inputContextGeneration.current
        guard isActive,
              !theme.ui.hideCandidatePanel || model.isPackageSwitcher || model.isPrediction || model.isPredictionLoading || showingDeploymentHint else {
            hideCandidates()
            return
        }
        guard let windowLevel = measureKeyStage(\.clientIPC, { panelLevel(for: client) }),
              inputContextGeneration.isCurrent(generation), isActive else { return }
        let selectedCorrection = model.isPrediction
            ? model.candidates.first(where: { $0.selected && $0.replace != nil })
            : nil
        let correction = selectedCorrection ?? (model.isPrediction ? model.candidates.first : nil)
        let preferAboveAnchor = correction?.replace != nil
        var staleCorrection = false
        let anchor: NSRect? = measureKeyStage(\.clientIPC) {
            let caret = cursorRect(for: client)
            if let client, let wrong = correction?.replace, let tail = correction?.replaceTail {
                let cursor = hasMarkedText ? client.markedRange().location : client.selectedRange().location
                if let tailRange = InlineCorrection.range(before: NSRange(location: cursor, length: 0),
                                                          length: tail.utf16.count) {
                    let liveTail = client.attributedSubstring(from: tailRange)?.string
                    if !InlineCorrection.matches(actual: liveTail, expected: tail) {
                        staleCorrection = true
                        return nil
                    }
                    var actualRange = NSRange(location: NSNotFound, length: 0)
                    let word = NSRange(location: tailRange.location, length: wrong.utf16.count)
                    let rect = client.firstRect(forCharacterRange: word, actualRange: &actualRange)
                    if let normalized = normalizeTextInputRect(rect),
                       actualRange.location == word.location
                        || (caret.map { normalized.minX < $0.minX - 2 } ?? false) {
                        return normalized
                    }
                }
                // Fallback when Electron/Chromium returns caret X or zero rect for
                // earlier character ranges: shift left by the estimated tail width
                // so the correction card still floats directly above the wrong word.
                if let caret, caret.isUsableTextInputRect {
                    let shift = InlineCorrection.estimatedAdvance(of: tail, lineHeight: caret.height)
                    let wordWidth = InlineCorrection.estimatedAdvance(of: wrong, lineHeight: caret.height)
                    return NSRect(x: caret.minX - shift, y: caret.minY, width: wordWidth, height: caret.height)
                }
            }
            return caret
        }
        if staleCorrection {
            if hasMarkedText && !hasComposition { clearMarkedText(client: client) }
            keytao_clear_prediction_context()
            normalCandidateModel = nil
            hideCandidates()
            return
        }
        guard let rect = anchor, inputContextGeneration.isCurrent(generation), isActive else { return }
        let panel = Self.sharedCandidatePanel ?? CandidatePanel()
        Self.sharedCandidatePanel = panel
        Self.candidatePanelOwner = self

        panel.onSelect = { [weak self, weak client] index in
            guard let self, let client, self.isActive, self.inputContextGeneration.isCurrent(generation) else { return }
            self.handleCandidateSelection(index: index, client: client)
        }
        panel.onPageChange = { [weak self, weak client] backward in
            guard let self, let client, self.isActive, self.inputContextGeneration.isCurrent(generation) else { return }
            self.handlePageChange(backward: backward, client: client)
        }
        panel.wordActionContext = { [weak self] index in
            guard let self, self.isActive, self.inputContextGeneration.isCurrent(generation),
                  !self.showingDeploymentHint, !model.isPackageSwitcher,
                  let row = model.candidates.first(where: { $0.index == index }),
                  let session = self.session
            else { return nil }
            return CandidateWordContext.read(session: session, row: row, schema: model.schemaID)
        }
        panel.onMarkPredictionInUse = { [weak self] in
            guard let self, self.isActive, self.inputContextGeneration.isCurrent(generation),
                  let session = self.session else { return }
            keytao_session_mark_prediction_in_use(session)
        }
        panel.onForgetHabit = { [weak self, weak client] text in
            guard let self, let client, self.isActive, self.inputContextGeneration.isCurrent(generation),
                  let session = self.session else { return }
            let json = text.withCString { keytao_session_forget_habit_suggestion_json(session, $0) }
            if let state = KeyTaoImeState.consuming(json) {
                self.apply(state, to: client)
            }
        }

        measureKeyStage(\.panelUpdate) {
            panel.update(model: model, theme: theme, windowLevel: windowLevel, near: rect,
                         preferAboveAnchor: preferAboveAnchor)
        }
    }

    private func hideCandidates(immediate: Bool = true) {
        guard Self.candidatePanelOwner === self, let panel = Self.sharedCandidatePanel else { return }
        panel.onSelect = nil
        panel.onPageChange = nil
        panel.wordActionContext = nil
        panel.onMarkPredictionInUse = nil
        panel.onForgetHabit = nil
        if immediate {
            Self.candidatePanelOwner = nil
            panel.orderOut(nil)
        } else {
            panel.hideBetweenWords()
        }
    }

    private func showModeIndicator(_ modeHint: KeyTaoModeHintModel, client: IMKTextInput?, theme: ImeTheme) {
        let generation = inputContextGeneration.current
        guard isActive, !showingDeploymentHint else { return }
        guard let windowLevel = measureKeyStage(\.clientIPC, { panelLevel(for: client) }),
              inputContextGeneration.isCurrent(generation), isActive else { return }
        guard let rect = measureKeyStage(\.clientIPC, { cursorRect(for: client) }),
              inputContextGeneration.isCurrent(generation), isActive else { return }
        guard !hasComposition || rect.isUsableTextInputRect else {
            hideModeIndicator()
            return
        }
        let panel = Self.sharedModeIndicatorPanel ?? ModeIndicatorPanel()
        Self.sharedModeIndicatorPanel = panel
        Self.modeIndicatorOwner = self
        measureKeyStage(\.panelUpdate) {
            panel.show(modeHint: modeHint, theme: theme, windowLevel: windowLevel, near: rect)
        }
    }

    private func showDeploymentIndicator(
        client: IMKTextInput?, theme: @autoclosure () -> ImeTheme = ImeThemeManager.shared.theme()
    ) {
        if let hint = KeyTaoRuntime.shared.deploymentHint,
           keytao_deployment_blocks_input() || normalCandidateModel?.candidates.isEmpty != false {
            showingDeploymentHint = true
            hideModeIndicator()
            var model = KeyTaoPanelModel.empty
            model.preedit = hint
            showCandidates(model, client: client, theme: theme())
            ownedCandidatePanel?.onSelect = nil
            ownedCandidatePanel?.onPageChange = nil
            ownedCandidatePanel?.displayIfNeeded()
            CATransaction.flush()
        } else {
            showingDeploymentHint = false
            if let model = normalCandidateModel {
                showCandidates(model, client: client, theme: theme())
            } else {
                hideCandidates(immediate: !isActive || Self.shuttingDown)
            }
        }
    }

    private func hideModeIndicator() {
        guard Self.modeIndicatorOwner === self else { return }
        Self.modeIndicatorOwner = nil
        Self.sharedModeIndicatorPanel?.orderOut(nil)
    }

    private func deploymentKeyPressed(client: IMKTextInput?) -> ImeTheme? {
        if session != nil && keytao_has_usable_input_session()
            && !keytao_deployment_blocks_input()
            && KeyTaoRuntime.shared.deploymentHint == nil
            && !showingDeploymentHint {
            return nil
        }
        keytao_deployment_key_pressed()
        KeyTaoRuntime.shared.refreshDeploymentHint()
        guard KeyTaoRuntime.shared.deploymentHint != nil else { return nil }
        let theme = ImeThemeManager.shared.themeForKeyPath()
        showDeploymentIndicator(client: client, theme: theme)
        return theme
    }

    private func resetDeploymentInput() {
        keytao_deployment_reset_input()
        KeyTaoRuntime.shared.deploymentInputReset()
        normalCandidateModel = nil
        KeyTaoRuntime.shared.refreshDeploymentHint()
    }

    /// IMKit tells the input method which level the client's window sits at, and
    /// expects self-drawn candidate windows one level above it.
    private func panelLevel(for client: IMKTextInput?) -> NSWindow.Level? {
        guard let client else { return .popUpMenu }
        let queries = panelQueries(for: client)
        if let level = queries?.level { return level }
        let revision = panelQueryRevision
        var rawLevel: CGWindowLevel = 0
        guard withObjCExceptionCatch({ rawLevel = client.windowLevel() }) else {
            return .popUpMenu
        }
        let clientLevel = Int(rawLevel)
        guard panelQueryRevision == revision else { return nil }
        let level = clientLevel > 0
            ? NSWindow.Level(rawValue: max(clientLevel + 1, NSWindow.Level.popUpMenu.rawValue))
            : .popUpMenu
        queries?.level = level
        return level
    }

    private func panelQueries(for client: IMKTextInput?) -> PanelQueries? {
        guard let queries = keyPanelQueries, queries.client === client,
              inputContextGeneration.isCurrent(queries.generation) else { return nil }
        return queries
    }

    private func invalidatePanelQueries() {
        panelQueryRevision &+= 1
        keyPanelQueries?.invalidate()
    }

    private func handleCandidateSelection(index: Int, client: IMKTextInput?) {
        guard isActive, ownedCandidatePanel?.isShowingCandidates == true, index >= 0 else { return }
        guard let session = ensureSession() else { return }
        guard let state = KeyTaoImeState.consuming(
            keytao_session_select_candidate_json(session, UInt32(index))
        ) else { return }
        apply(state, to: client)
    }

    private func handlePageChange(backward: Bool, client: IMKTextInput?) {
        guard isActive, ownedCandidatePanel?.isShowingCandidates == true else { return }
        guard let session = ensureSession() else { return }
        guard let state = KeyTaoImeState.consuming(
            keytao_session_change_page_json(session, backward)
        ) else { return }
        apply(state, to: client)
    }

    private func cursorRect(for client: IMKTextInput?, refreshAnchor: Bool = false,
                            installingMarkedText: Bool = false) -> NSRect? {
        let queries = panelQueries(for: client)
        if let rect = queries?.caret { return rect }
        let revision = panelQueryRevision
        let rect = inputContextGeneration.cursorRect(
            isComposing: hasComposition || hasMarkedText || installingMarkedText,
            refreshAnchor: refreshAnchor
        ) {
            let rect = resolveCursorRect(for: client)
            // A synchronous client callback may have moved on to another composition.
            return panelQueryRevision == revision ? rect : nil
        }
        guard panelQueryRevision == revision else { return nil }
        queries?.caret = rect
        return rect
    }

    private func resolveCursorRect(for client: IMKTextInput?) -> NSRect? {
        guard let client else { return nil }

        var lineRect = NSRect.zero
        // This IMKit API uses an inline-relative index. Without our own marked
        // text, zero requests the current selection, not document character 0.
        let inlineCursor = hasMarkedText ? lastPreeditCursor : 0
        if withObjCExceptionCatch({
            _ = client.attributes(forCharacterIndex: inlineCursor, lineHeightRectangle: &lineRect)
        }), let normalizedLineRect = normalizeTextInputRect(lineRect) {
            return normalizedLineRect
        }

        var attemptedRects: [String] = []
        if !hasLoggedMissingCursorRect {
            attemptedRects.append("lineHeight=\(NSStringFromRect(lineRect))")
        }
        var triedRanges: Set<NSRange> = []
        for query in cursorRectQueries(for: client) where triedRanges.insert(query.range).inserted {
            var actualRange = NSRange(location: NSNotFound, length: 0)
            var rect = NSRect.zero
            guard withObjCExceptionCatch({
                rect = client.firstRect(forCharacterRange: query.range, actualRange: &actualRange)
            }) else {
                continue
            }
            if let normalizedRect = normalizeTextInputRect(rect) {
                return normalizedRect
            }
            if !hasLoggedMissingCursorRect {
                attemptedRects.append("\(query.source)=\(NSStringFromRect(rect)) actual=\(NSStringFromRange(actualRange))")
            }
        }

        if !hasLoggedMissingCursorRect {
            hasLoggedMissingCursorRect = true
            NSLog("KeyTao: no usable client cursor rect, tried=%@", attemptedRects.joined(separator: " | "))
        }
        return nil
    }

    private func cursorRectQueries(for client: IMKTextInput) -> [(source: String, range: NSRange)] {
        var queries: [(source: String, range: NSRange)] = []

        if hasMarkedText {
            var markedRange = NSRange(location: NSNotFound, length: 0)
            if withObjCExceptionCatch({ markedRange = client.markedRange() }),
               markedRange.location != NSNotFound {
                let cursor = min(lastPreeditCursor, max(markedRange.length, 0))
                queries.append((
                    source: "markedRange",
                    range: NSRange(location: markedRange.location + cursor, length: 0)
                ))
            }
        }

        var selectedRange = NSRange(location: NSNotFound, length: 0)
        if withObjCExceptionCatch({ selectedRange = client.selectedRange() }),
           selectedRange.location != NSNotFound {
            queries.append((
                source: "selectedRange",
                range: NSRange(location: selectedRange.location, length: 0)
            ))
        }

        queries.append((source: "firstRect", range: NSRange(location: 0, length: 0)))
        return queries
    }

    private func normalizeTextInputRect(_ rect: NSRect) -> NSRect? {
        guard rect.isUsableTextInputRect, NSScreen.screen(containing: rect) != nil,
              !rect.isLikelyMissingTextInputRect else { return nil }
        return rect
    }

    // MARK: Session helpers

    @discardableResult
    private func invalidateInputContext() -> UInt64 {
        invalidatePanelQueries()
        return inputContextGeneration.invalidate()
    }

    @discardableResult
    private func ensureSession() -> UnsafeMutableRawPointer? {
        if let session {
            if isActive { keytao_set_focused_session(session) }
            return session
        }
        session = KeyTaoRuntime.shared.takeSession() ?? keytao_create_session()
        if session == nil {
            // The runtime is not up yet; retrying happens in the background so
            // this callback stays cheap and keys keep reaching the application.
            KeyTaoRuntime.shared.requestInitialization()
        }
        if let session, isActive {
            keytao_set_focused_session(session)
            KeyTaoRuntime.shared.requestPrewarm()
        }
        return session
    }

    private func removeFromInactiveSessionPool() {
        Self.inactiveSessionControllers.removeAll { $0.controller == nil || $0.controller === self }
    }

    private func releaseOwnedSession() {
        removeFromInactiveSessionPool()
        if let released = session {
            session = nil
            KeyTaoRuntime.shared.releaseSession(released)
        }
    }

    private func retainInactiveSessionOrEvictOldest() {
        Self.inactiveSessionControllers.removeAll { $0.controller == nil || $0.controller === self }
        guard session != nil else { return }
        Self.inactiveSessionControllers.append(WeakController(controller: self))
        while Self.inactiveSessionControllers.count > Self.maxRetainedInactiveSessions {
            let oldest = Self.inactiveSessionControllers.removeFirst().controller
            oldest?.releaseOwnedSession()
        }
    }

    private func runtimeDidReload() {
        ImeThemeManager.shared.invalidateCache()
        updateCachedInputMenuTitles()
        clearPendingSyntheticKeys()
        pendingCorrectionToken &+= 1
        let generation = invalidateInputContext()
        clearPendingChordReleases()
        modifierTap.clear()
        guard isActive else {
            hasComposition = false
            hideCandidates()
            hideModeIndicator()
            releaseOwnedSession()
            return
        }

        guard inputContextGeneration.isCurrent(generation), let session = ensureSession(),
              let state = KeyTaoImeState.consuming(keytao_session_state_json(session)) else { return }
        apply(state, to: client())
    }

    private func predictionDidArrive() {
        guard !Self.shuttingDown, isActive, Self.focusedController === self, !isLiveBarActiveOnSelf, let session else { return }
        let generation = inputContextGeneration.current
        let client = client()
        guard inputContextGeneration.isCurrent(generation), Self.focusedController === self,
              !updatePredictionClient(client), let client,
              let state = KeyTaoImeState.consuming(keytao_session_state_json(session)) else { return }
        apply(state, to: client)
    }

    @discardableResult
    private func updatePredictionClient(_ client: IMKTextInput?) -> Bool {
        guard activeClient !== client else { return false }
        let previousClient = activeClient
        activeClient = client
        VoiceDictationCoordinator.shared.notifyFocusOrClientChanged(
            controller: self,
            client: client,
            isActive: isActive
        )
        keytao_clear_prediction_context()
        if normalCandidateModel?.isPrediction == true
            || normalCandidateModel?.isPredictionLoading == true
            || (hasMarkedText && !hasComposition) {
            normalCandidateModel = nil
            hideCandidates()
            clearMarkedText(client: previousClient)
        }
        return true
    }

    private func refreshSessionState(from client: IMKTextInput?) {
        guard let session = ensureSession() else {
            if KeyTaoRuntime.shared.deploymentHint != nil {
                showDeploymentIndicator(client: client)
            }
            return
        }
        guard let state = KeyTaoImeState.consuming(keytao_session_state_json(session)) else { return }
        apply(state, to: client)
    }

    // MARK: Modifier handling

    private func handleFlagsChanged(_ event: NSEvent, client: IMKTextInput?) -> Bool {
        let generation = inputContextGeneration.current
        let newFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let previousFlags = lastModifierFlags
        // Install before calling the host. A reentrant focus reset must not
        // later be overwritten by a defer from the obsolete flags callback.
        lastModifierFlags = newFlags
        if Int(event.keyCode) == kVK_CapsLock {
            modifierTap.clear()
            return false
        }
        var deploymentTheme: ImeTheme?
        if !newFlags.subtracting(previousFlags).isEmpty {
            deploymentTheme = deploymentKeyPressed(client: client)
            guard inputContextGeneration.isCurrent(generation) else { return false }
        }
        guard !keytao_deployment_blocks_input() else {
            modifierTap.clear()
            return false
        }

        guard let keyval = modifierTap.update(
            keyCode: event.keyCode,
            previousFlags: previousFlags,
            currentFlags: newFlags,
            time: event.timestamp
        ), let session = ensureSession() else { return false }
        let wasEnglishMode = keytao_session_get_english_mode(session)
        guard let state = KeyTaoImeState.consuming(
            keytao_session_process_modifier_tap_json(session, keyval)
        ) else { return false }
        let theme = deploymentTheme ?? ImeThemeManager.shared.themeForKeyPath()
        apply(state, to: client, theme: theme)
        guard inputContextGeneration.isCurrent(generation) else { return state.accepted }
        let handled = state.accepted || englishMode != wasEnglishMode
        if handled {
            showModeIndicator(state.modeHint, client: client, theme: theme)
        }
        return handled
    }

    // MARK: Voice dictation bridge

    private func liveVoiceClient() -> IMKTextInput? {
        var live: IMKTextInput?
        _ = withObjCExceptionCatch {
            live = self.client()
        }
        return live
    }

    func prepareForVoiceDictation(client: AnyObject) -> Bool {
        guard let imkClient = client as? IMKTextInput else { return false }
        guard !IsSecureEventInputEnabled() else { return false }
        if hasComposition || hasMarkedText || normalCandidateModel?.isPrediction == true {
            let commitTarget = liveVoiceClient().flatMap {
                sameVoiceClient(imkClient, $0) ? $0 : nil
            } ?? imkClient
            _ = withObjCExceptionCatch {
                self.commitComposition(commitTarget)
            }
        }
        guard isActive, !hasMarkedText, let live = liveVoiceClient() else { return false }
        return sameVoiceClient(imkClient, live)
    }

    func commitCompositionForVoice(client: AnyObject) {
        guard let expectedClient = client as? IMKTextInput else { return }
        let commitTarget = liveVoiceClient().flatMap {
            sameVoiceClient(expectedClient, $0) ? $0 : nil
        } ?? expectedClient
        if hasComposition || hasMarkedText || normalCandidateModel?.isPrediction == true {
            _ = withObjCExceptionCatch {
                self.commitComposition(commitTarget)
            }
        }
    }

    func insertVoiceText(
        _ text: String,
        into client: AnyObject,
        expectedClientID: (() -> String?)?
    ) -> Bool {
        guard !text.isEmpty,
              !IsSecureEventInputEnabled(),
              isActive,
              !hasComposition,
              !hasMarkedText,
              let liveClient = liveVoiceClient(),
              sameVoiceClient(client, liveClient, aIdentifier: expectedClientID) else {
            return false
        }
        invalidatePanelQueries()
        keytao_clear_prediction_context()
        // Rule 2: `IMKTextInput.insertText` has no refusal return value; once called
        // after pre-write checks pass, the text counts as written even if the host
        // synchronously invalidates context, re-enters `commitComposition`, or raises
        // an Objective-C `NSException`. Always write into the live client now.
        _ = withObjCExceptionCatch {
            liveClient.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        return true
    }

    func voiceContextSnapshot(
        expectedClient: AnyObject,
        expectedClientID: (() -> String?)?
    ) -> VoiceContextSnapshot {
        let currentClient = liveVoiceClient()
        let hostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let matchedClient = sameVoiceClient(
            expectedClient,
            currentClient,
            aIdentifier: expectedClientID
        ) ? currentClient : nil
        let level = matchedClient.flatMap { panelLevel(for: $0) } ?? .popUpMenu
        let caret = matchedClient.flatMap { cursorRect(for: $0) }
        return VoiceContextSnapshot(
            client: currentClient,
            hostPID: hostPID,
            isActive: isActive,
            hasComposition: hasComposition,
            hasMarkedText: hasMarkedText,
            windowLevel: level,
            cursorRect: caret
        )
    }

    // MARK: Input menu

    private enum AiSource {
        case selection(NSRange)
        case beforeCursor(NSRange, characterCount: Int)

        var range: NSRange {
            switch self {
            case .selection(let range), .beforeCursor(let range, _): return range
            }
        }
    }

    private func armPendingSyntheticEvents(_ events: [PendingSyntheticEvent], window: TimeInterval) {
        pendingSyntheticEvents = events
        lastConsumedSyntheticKeyCode = nil
        pendingSyntheticKeyDeadline = ProcessInfo.processInfo.systemUptime + max(window, 0.05)
    }

    private func clearPendingSyntheticKeys() {
        pendingSyntheticEvents.removeAll()
        lastConsumedSyntheticKeyCode = nil
        pendingSyntheticKeyDeadline = 0
    }

    private func consumePendingSyntheticKey(_ event: NSEvent) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        if now > pendingSyntheticKeyDeadline {
            if !pendingSyntheticEvents.isEmpty || lastConsumedSyntheticKeyCode != nil {
                clearPendingSyntheticKeys()
            }
            return false
        }
        let code = Int(event.keyCode)
        if event.type == .keyUp {
            if let last = lastConsumedSyntheticKeyCode, last == code {
                return true
            }
            if let first = pendingSyntheticEvents.first {
                switch first {
                case .keyCode(let expected) where expected == code:
                    return true
                case .unicode(let chunk) where event.characters == chunk || code == 0:
                    return true
                default:
                    break
                }
            }
            return false
        }
        guard event.type == .keyDown, let first = pendingSyntheticEvents.first else {
            return false
        }
        switch first {
        case .keyCode(let expected):
            guard expected == code else { return false }
            pendingSyntheticEvents.removeFirst()
            lastConsumedSyntheticKeyCode = code
            return true
        case .unicode(let chunk):
            guard event.characters == chunk else { return false }
            pendingSyntheticEvents.removeFirst()
            lastConsumedSyntheticKeyCode = code
            return true
        }
    }

    /// Splits a string into chunks of at most 16 UTF-16 code units (below
    /// macOS `CGEventKeyboardSetUnicodeString`'s 20-UniChar limit) without
    /// breaking grapheme clusters or surrogate pairs.
    private static func unicodeChunks(_ text: String, maxUtf16Units: Int = 16) -> [String] {
        guard !text.isEmpty else { return [] }
        var chunks: [String] = []
        var current = ""
        var currentUnits = 0
        for ch in text {
            let units = ch.utf16.count
            if currentUnits > 0 && currentUnits + units > maxUtf16Units {
                chunks.append(current)
                current = ""
                currentUnits = 0
            }
            current.append(ch)
            currentUnits += units
        }
        if !current.isEmpty {
            chunks.append(current)
        }
        return chunks
    }

    private static func postHostUnicodeChunks(_ chunks: [String], to host: NSRunningApplication) -> Bool {
        for chunk in chunks {
            let utf16 = Array(chunk.utf16)
            guard !utf16.isEmpty,
                  let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else {
                return false
            }
            down.flags = []
            up.flags = []
            down.setIntegerValueField(.eventSourceUserData, value: syntheticCorrectionEventTag)
            up.setIntegerValueField(.eventSourceUserData, value: syntheticCorrectionEventTag)
            utf16.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: base)
                up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: base)
            }
            down.postToPid(host.processIdentifier)
            up.postToPid(host.processIdentifier)
        }
        return true
    }

    private static func postHostKey(
        _ key: Int,
        count: Int,
        flags: CGEventFlags = [],
        to host: NSRunningApplication
    ) -> Bool {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(key), keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(key), keyDown: false) else { return false }
        for event in [down, up] {
            event.flags = flags
            event.setIntegerValueField(.eventSourceUserData, value: syntheticCorrectionEventTag)
        }
        for _ in 0..<count {
            down.postToPid(host.processIdentifier)
            up.postToPid(host.processIdentifier)
        }
        return true
    }

    private static func aiSubstring(_ range: NSRange, client: IMKTextInput) -> String? {
        if let modernClient = client as? NSTextInputClient {
            var actual = NSRange(location: NSNotFound, length: 0)
            if let text = modernClient.attributedSubstring(forProposedRange: range, actualRange: &actual),
               actual == range, text.length == range.length {
                return text.string
            }
        }
        guard let text = client.attributedSubstring(from: range), text.length == range.length else { return nil }
        return text.string
    }

    private static func aiSource(client: IMKTextInput, selection: NSRange) -> (String, AiSource?) {
        guard selection.location != NSNotFound else { return ("", nil) }
        if selection.length > 0 {
            guard let text = aiSubstring(selection, client: client) else { return ("", nil) }
            return (text, .selection(selection))
        }
        let length = min(160, selection.location)
        guard length > 0 else { return ("", nil) }
        let range = NSRange(location: selection.location - length, length: length)
        guard let context = aiSubstring(range, client: client) else { return ("", nil) }
        let candidate = context[...]
        let boundaries = "。！？!?；;."
        let contentEnd = candidate.lastIndex(where: { !$0.isWhitespace && !boundaries.contains($0) })
        let lineBreak = candidate.lastIndex(where: { $0.isNewline })
        let sentenceBreak = contentEnd.flatMap { end in
            candidate[..<end].lastIndex(where: { boundaries.contains($0) })
        }
        let start = [lineBreak, sentenceBreak].compactMap { $0 }.max()
        let suffix = start.map { candidate[candidate.index(after: $0)...] } ?? candidate
        let text = String(suffix.drop(while: { $0.isWhitespace }))
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return ("", nil) }
        let sourceRange = NSRange(location: selection.location - text.utf16.count, length: text.utf16.count)
        return (text, .beforeCursor(sourceRange, characterCount: text.count))
    }

    private static func activeImePopupController() -> KeyTaoInputController? {
        if let focused = focusedController,
           focused.hasComposition || focused.normalCandidateModel?.isPrediction == true || focused.ownedCandidatePanel?.isShowingCandidates == true {
            return focused
        }
        return controllers.allObjects.first {
            $0.hasComposition || $0.normalCandidateModel?.isPrediction == true || $0.ownedCandidatePanel?.isShowingCandidates == true
        }
    }

    private func dismissVisiblePredictionPopup() {
        if hasMarkedText && !hasComposition {
            clearMarkedText(client: activeClient)
        }
        keytao_clear_prediction_context()
        if normalCandidateModel?.isPrediction == true || ownedCandidatePanel?.isShowingCandidates == true {
            normalCandidateModel = nil
            hideCandidates()
        }
    }

    private func toggleAiAssistant(client: IMKTextInput) {
        guard !IsSecureEventInputEnabled(), Self.aiAssistantPanel?.isApplying != true else { return }
        if Self.aiLiveBar?.isVisible == true {
            Self.aiLiveBar?.dismiss()
            Self.aiLiveController = nil
        }
        if let panel = Self.aiAssistantPanel, panel.isVisible {
            panel.dismiss()
            return
        }
        guard let host = NSWorkspace.shared.frontmostApplication,
              host.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              client.bundleIdentifier() == host.bundleIdentifier else { return }
        if hasComposition || hasMarkedText || normalCandidateModel?.isPrediction == true {
            commitComposition(client)
        }
        guard isActive, activeClient === client, !hasMarkedText else { return }
        let selection = client.selectedRange()
        let (text, source) = Self.aiSource(client: client, selection: selection)
        let panel = Self.aiAssistantPanel ?? AiAssistantPanel()
        panel.escapeImeState = {
            guard let active = Self.activeImePopupController() else {
                return (hasComposition: false, hasVisiblePopup: false)
            }
            return (
                hasComposition: active.hasComposition,
                hasVisiblePopup: active.normalCandidateModel?.isPrediction == true || active.ownedCandidatePanel?.isShowingCandidates == true
            )
        }
        panel.dismissImePopup = {
            if let active = Self.activeImePopupController(), !active.hasComposition {
                active.dismissVisiblePredictionPopup()
            }
        }
        panel.onDismiss = {
            if let active = Self.activeImePopupController(), !active.hasComposition {
                active.dismissVisiblePredictionPopup()
            }
        }
        panel.onSwitchToLive = { [weak self, weak client] liveMode in
            guard let self, let client else { return }
            self.toggleAiLiveBar(mode: liveMode, client: client)
        }
        Self.aiAssistantPanel = panel
        Self.aiAssistantController = self
        panel.show(text: text, canReplace: source != nil, canInsert: true,
                   theme: ImeThemeManager.shared.theme(), near: cursorRect(for: client) ?? .zero) {
            [weak self, weak client] result, replacing, wasKey, completion in
            guard let self, let client else {
                completion("原输入框已关闭。")
                return
            }
            if wasKey { host.activate(options: []) }
            let write = {
                self.applyAiResult(result, replacing: replacing, source: source, original: text,
                                   selection: selection, client: client, host: host, completion: completion)
            }
            if wasKey {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.040, execute: write)
            } else {
                write()
            }
        }
    }

    private func canWriteAiResult(to client: IMKTextInput, host: NSRunningApplication) -> Bool {
        !IsSecureEventInputEnabled() && isActive && activeClient === client && !hasMarkedText &&
            NSWorkspace.shared.frontmostApplication?.processIdentifier == host.processIdentifier
    }

    private func applyAiResult(_ result: String, replacing: Bool, source: AiSource?, original: String,
                               selection: NSRange, client: IMKTextInput, host: NSRunningApplication,
                               completion: @escaping (String?) -> Void) {
        if hasMarkedText && !hasComposition {
            dismissVisiblePredictionPopup()
        }
        let changed = "原输入位置或文本已变化。可复制结果，或重新打开助手。"
        let currentSelection = client.selectedRange()
        guard canWriteAiResult(to: client, host: host), currentSelection == selection else {
            NSLog(
                "KeyTao: applyAiResult aborted (active=%d sameClient=%d marked=%d frontPid=%d hostPid=%d sel=%d/%d expected=%d/%d)",
                isActive ? 1 : 0,
                activeClient === client ? 1 : 0,
                hasMarkedText ? 1 : 0,
                NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1,
                host.processIdentifier,
                currentSelection.location, currentSelection.length,
                selection.location, selection.length
            )
            completion(changed)
            return
        }
        let useBackspace = Self.requiresBackspaceReplacement(host, bundleID: client.bundleIdentifier())
        let plain = NSRange(location: NSNotFound, length: 0)
        var event: (Int, Int)?
        var replacement = plain
        if replacing {
            guard let source, Self.aiSubstring(source.range, client: client) == original else {
                completion(changed)
                return
            }
            if useBackspace {
                if case .beforeCursor(_, let count) = source { event = (kVK_Delete, count) }
            } else {
                replacement = source.range
            }
        } else if selection.length > 0 {
            guard selection.location != NSNotFound, selection.location <= Int.max - selection.length else {
                completion(changed)
                return
            }
            if useBackspace {
                event = (kVK_RightArrow, 1)
            } else {
                replacement = NSRange(location: NSMaxRange(selection), length: 0)
            }
        }
        guard canWriteAiResult(to: client, host: host), client.selectedRange() == selection else {
            completion(changed)
            return
        }
        keytao_clear_prediction_context()
        if let (key, count) = event {
            guard CGPreflightPostEventAccess() else {
                AccessibilityPermissionHelper.shared.correctionNeedsAccess()
                completion("请授权辅助功能后重试。")
                return
            }
            pendingCorrectionToken &+= 1
            let chunks = Self.unicodeChunks(result)
            let isTerminal = InlineCorrection.isTerminalHost(bundleID: client.bundleIdentifier())
                || InlineCorrection.isTerminalHost(bundleID: host.bundleIdentifier)
            let navKey = (replacing && !isTerminal && key == kVK_Delete) ? kVK_LeftArrow : key
            let navFlags: CGEventFlags = (navKey == kVK_LeftArrow) ? .maskShift : []
            var expected: [PendingSyntheticEvent] = Array(repeating: .keyCode(navKey), count: count)
            expected.append(contentsOf: chunks.map { .unicode($0) })
            armPendingSyntheticEvents(expected, window: max(InlineCorrection.backspaceInsertDelay(deleteCount: count) + 0.25, 0.45))
            guard Self.postHostKey(navKey, count: count, flags: navFlags, to: host),
                  Self.postHostUnicodeChunks(chunks, to: host) else {
                clearPendingSyntheticKeys()
                completion("无法向原输入框发送按键。")
                return
            }
            completion(nil)
        } else {
            client.insertText(result, replacementRange: replacement)
            completion(nil)
        }
    }

    private func toggleAiLiveBar(mode: AiLiveMode, client: IMKTextInput) {
        guard !IsSecureEventInputEnabled(), Self.aiAssistantPanel?.isApplying != true else { return }
        if Self.aiAssistantPanel?.isVisible == true {
            Self.aiAssistantPanel?.dismiss()
        }
        if let bar = Self.aiLiveBar, bar.isVisible, Self.aiLiveController === self, bar.liveMode == mode {
            bar.dismiss()
            Self.aiLiveController = nil
            return
        }
        guard let host = NSWorkspace.shared.frontmostApplication,
              host.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              client.bundleIdentifier() == host.bundleIdentifier else { return }
        if normalCandidateModel?.isPrediction == true {
            dismissVisiblePredictionPopup()
        }
        guard isActive, activeClient === client else { return }

        let bar = Self.aiLiveBar ?? AiLiveBarPanel()
        bar.onDismiss = { [weak self] in
            if Self.aiLiveController === self {
                Self.aiLiveController = nil
            }
        }
        Self.aiLiveBar = bar
        Self.aiLiveController = self
        let anchor = cursorRect(for: client) ?? .zero
        bar.open(
            mode: mode,
            theme: ImeThemeManager.shared.theme(),
            near: anchor,
            preferAbove: hasComposition || ownedCandidatePanel?.isShowingCandidates == true,
            capture: { [weak self, weak client] in
                guard let self, let client, !IsSecureEventInputEnabled(),
                      self.isActive, self.activeClient === client, !self.hasComposition else {
                    return nil
                }
                if self.hasMarkedText {
                    self.dismissVisiblePredictionPopup()
                }
                let selection = client.selectedRange()
                let (text, source) = Self.aiSource(client: client, selection: selection)
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                return AiLiveBarPanel.CapturedSource(
                    text: text,
                    selection: selection,
                    canReplace: source != nil,
                    apply: { [weak self, weak client] result, completion in
                        guard let self, let client else {
                            completion("原输入框已关闭。")
                            return
                        }
                        self.applyAiResult(
                            result,
                            replacing: true,
                            source: source,
                            original: text,
                            selection: selection,
                            client: client,
                            host: host,
                            completion: completion
                        )
                    }
                )
            },
            expand: { [weak self, weak client] in
                guard let self, let client else { return }
                self.toggleAiAssistant(client: client)
            }
        )
    }

    @objc func openAiAssistant(_ sender: Any? = nil) {
        if let client = activeClient ?? client() {
            toggleAiAssistant(client: client)
        }
    }

    @objc func toggleLiveTranslate(_ sender: Any? = nil) {
        if let client = activeClient ?? client() {
            toggleAiLiveBar(mode: .translate, client: client)
        }
    }

    @objc func toggleLivePolish(_ sender: Any? = nil) {
        if let client = activeClient ?? client() {
            toggleAiLiveBar(mode: .polish, client: client)
        }
    }

    @objc func toggleVoiceDictation(_ sender: Any? = nil) {
        guard let client = activeClient ?? liveVoiceClient(),
              VoiceSessionPolicy.acceptsMenuClick(
                  controllerHasFocus: isActive && Self.focusedController === self,
                  ownsSession: VoiceDictationCoordinator.shared.ownsSession(self),
                  clientBundle: client.bundleIdentifier(),
                  hostBundle: NSWorkspace.shared.frontmostApplication?.bundleIdentifier
              ) else { return }
        VoiceDictationCoordinator.shared.handleMenuToggle(controller: self, client: client)
    }

    private var cachedInputMenu: NSMenu?

    private func updateCachedInputMenuTitles() {
        guard let menu = cachedInputMenu else { return }
        KeyTaoAiShortcutsStore.shared.current.applyMenuTitles(
            to: menu,
            assistantAction: #selector(openAiAssistant(_:)),
            liveTranslateAction: #selector(toggleLiveTranslate(_:)),
            livePolishAction: #selector(toggleLivePolish(_:)),
            voiceAction: #selector(toggleVoiceDictation(_:)),
            voiceAvailable: VoiceDictationCoordinator.shared.isVoiceMenuEntryAvailable(),
            voiceTarget: self
        )
    }

    override func menu() -> NSMenu! {
        let menu = NSMenu(title: "KeyTao")
        menu.autoenablesItems = false
        let aiShortcuts = KeyTaoAiShortcutsStore.shared.current

        let assistant = NSMenuItem(
            title: aiShortcuts.menuTitle(base: "AI 润色与翻译", binding: aiShortcuts.assistant),
            action: #selector(openAiAssistant(_:)),
            keyEquivalent: ""
        )
        assistant.target = self
        assistant.isEnabled = true
        menu.addItem(assistant)

        let liveTranslate = NSMenuItem(
            title: aiShortcuts.menuTitle(base: "边输边译", binding: aiShortcuts.liveTranslate),
            action: #selector(toggleLiveTranslate(_:)),
            keyEquivalent: ""
        )
        liveTranslate.target = self
        liveTranslate.isEnabled = true
        liveTranslate.state = (Self.aiLiveBar?.isVisible == true && Self.aiLiveBar?.liveMode == .translate) ? .on : .off
        menu.addItem(liveTranslate)

        let livePolish = NSMenuItem(
            title: aiShortcuts.menuTitle(base: "边输边润色", binding: aiShortcuts.livePolish),
            action: #selector(toggleLivePolish(_:)),
            keyEquivalent: ""
        )
        livePolish.target = self
        livePolish.isEnabled = true
        livePolish.state = (Self.aiLiveBar?.isVisible == true && Self.aiLiveBar?.liveMode == .polish) ? .on : .off
        menu.addItem(livePolish)

        if VoiceDictationCoordinator.shared.isVoiceMenuEntryAvailable() {
            let voice = NSMenuItem(
                title: aiShortcuts.menuTitle(base: "语音输入", binding: aiShortcuts.voice),
                action: #selector(toggleVoiceDictation(_:)),
                keyEquivalent: ""
            )
            voice.target = self
            voice.isEnabled = true
            menu.addItem(voice)
        }

        menu.addItem(.separator())

        let redeploy = NSMenuItem(
            title: NSLocalizedString("Redeploy KeyTao", comment: "Input menu item"),
            action: #selector(redeployKeyTao(_:)),
            keyEquivalent: ""
        )
        redeploy.target = self
        redeploy.isEnabled = true
        menu.addItem(redeploy)

        let openApp = NSMenuItem(
            title: NSLocalizedString("Open KeyTao App", comment: "Input menu item"),
            action: #selector(openKeyTaoApp(_:)),
            keyEquivalent: ""
        )
        openApp.target = self
        openApp.isEnabled = true
        menu.addItem(openApp)

        cachedInputMenu = menu
        return menu
    }

    @objc func redeployKeyTao(_ sender: Any? = nil) {
        KeyTaoRuntime.shared.reloadNow { succeeded in
            guard succeeded else {
                NSLog("KeyTao: manual runtime redeployment failed")
                return
            }
            NSSound(named: NSSound.Name("Glass"))?.play()
        }
    }

    @objc func openKeyTaoApp(_ sender: Any? = nil) {
        let workspace = NSWorkspace.shared
        let appURL = workspace.urlForApplication(withBundleIdentifier: "ink.rea.keytao-app")
            ?? URL(fileURLWithPath: "/Applications/KeyTao.app")

        let configuration = NSWorkspace.OpenConfiguration()
        workspace.openApplication(at: appURL, configuration: configuration) { _, error in
            if let error {
                NSLog("KeyTao: failed to open app: %@", error.localizedDescription)
            }
        }
    }

    // MARK: Key code conversion

    private func rimeKeyValue(from event: NSEvent) -> UInt32 {
        switch Int(event.keyCode) {
        case kVK_Return:           return rimeKeyReturn
        case kVK_ANSI_KeypadEnter: return rimeKeyKeypadEnter
        case kVK_ANSI_KeypadDecimal: return 0xffae
        case kVK_Delete:           return 0xff08
        case kVK_ForwardDelete:    return 0xffff
        case kVK_Escape:           return 0xff1b
        case kVK_Space:            return 0x0020
        case kVK_LeftArrow:        return 0xff51
        case kVK_RightArrow:       return 0xff53
        case kVK_UpArrow:          return 0xff52
        case kVK_DownArrow:        return 0xff54
        case kVK_Home:             return 0xff50
        case kVK_End:              return 0xff57
        case kVK_PageUp:           return 0xff55
        case kVK_PageDown:         return 0xff56
        case kVK_Tab:              return 0xff09
        case kVK_F4:               return rimeKeyF4
        default:
            if let scalar = event.charactersIgnoringModifiers?.unicodeScalars.first?.value,
               (UInt32(NSF1FunctionKey)...UInt32(NSF35FunctionKey)).contains(scalar) {
                return 0xffbe + scalar - UInt32(NSF1FunctionKey)
            }
            return keysym(from: event)
        }
    }

    /// Text-to-keysym lives in keytao-core so that every frontend encodes
    /// non-Latin-1 characters the same way instead of colliding with the X11
    /// function key block. 0 means "not something librime can be told about".
    private func keysym(from event: NSEvent) -> UInt32 {
        let text = typedText(from: event)
        guard !text.isEmpty else { return 0 }
        return text.withCString { keytao_text_to_keysym($0) }
    }

    private func typedText(from event: NSEvent) -> String {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.isDisjoint(with: chordModifiers),
           let text = event.characters,
           !text.isEmpty {
            return text
        }
        return event.charactersIgnoringModifiers ?? event.characters ?? ""
    }

    private func rimeModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var mask: UInt32 = 0
        if flags.contains(.shift) { mask |= rimeModifierShift }
        if flags.contains(.capsLock) { mask |= rimeModifierLock }
        if flags.contains(.control) { mask |= rimeModifierControl }
        if flags.contains(.option) { mask |= rimeModifierAlt }
        // X11 and Rime call the window system's own modifier Super; on macOS
        // that is Command.
        if flags.contains(.command) { mask |= rimeModifierSuper }
        return mask
    }
}

extension NSRect {
    var isUsableTextInputRect: Bool {
        !isNull
            && origin.x.isFinite
            && origin.y.isFinite
            && size.width.isFinite
            && size.height.isFinite
            && size.width >= 0
            && size.height > 0
            && abs(origin.x) < 100_000
            && abs(origin.y) < 100_000
    }

    var textInputLookupRect: NSRect {
        NSRect(
            x: minX,
            y: minY,
            width: max(width, 1),
            height: max(height, 1)
        )
    }

    var isLikelyMissingTextInputRect: Bool {
        guard let screen = NSScreen.screen(containing: self) else { return false }
        let frame = screen.frame
        let tolerance: CGFloat = 4
        let nearLeft = abs(minX - frame.minX) <= tolerance
        let nearRight = abs(maxX - frame.maxX) <= tolerance
        let nearBottom = abs(minY - frame.minY) <= tolerance
        let nearTop = abs(maxY - frame.maxY) <= tolerance || abs(minY - frame.maxY) <= tolerance
        return (nearLeft || nearRight) && (nearBottom || nearTop)
    }
}
