import AVFoundation
import Flutter
import UIKit

/// AVAudioSession + AVAudioEngine capture wrapper for iOS.
/// The tap thread only converts audio to 16 kHz mono Int16 and pushes it to the lock-guarded bridge;
/// it never touches files, JSON stores, or the main thread.
private final class KeyTaoAVAudioCapture: KeyTaoVoiceAudioCapture {
    private var engine = AVAudioEngine()
    private var tapInstalled = false
    private var sessionActive = false

    private let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: 16_000,
        channels: 1,
        interleaved: true
    )!

    var isRunning: Bool {
        sessionActive && engine.isRunning
    }

    func ownsEngine(_ object: AnyObject) -> Bool {
        object === engine
    }

    func ensureRunning(onSamples: @escaping (UnsafePointer<Int16>, Int) -> Void) throws {
        if sessionActive && engine.isRunning && tapInstalled {
            return
        }

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(
                .playAndRecord,
                mode: .default,
                options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP]
            )
            try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
            try session.setActive(true)
            sessionActive = true

            let inputNode = engine.inputNode
            let hwFormat = inputNode.outputFormat(forBus: 0)
            guard hwFormat.sampleRate > 0 && hwFormat.channelCount > 0 else {
                throw NSError(domain: "KeyTaoVoice", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Invalid audio input format",
                ])
            }

            if tapInstalled {
                inputNode.removeTap(onBus: 0)
                tapInstalled = false
            }

            let targetFormat = self.targetFormat
            var converter: AVAudioConverter?
            var converterInputFormat: AVAudioFormat?
            let handler = onSamples

            inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
                Self.processTapBuffer(
                    buffer,
                    targetFormat: targetFormat,
                    converter: &converter,
                    converterInputFormat: &converterInputFormat,
                    handler: handler
                )
            }
            tapInstalled = true

            engine.prepare()
            try engine.start()
        } catch {
            stop(resetEngine: false)
            throw error
        }
    }

    func stop(resetEngine: Bool) {
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if engine.isRunning {
            engine.stop()
        }
        if resetEngine {
            engine = AVAudioEngine()
        } else {
            engine.reset()
        }

        if sessionActive {
            sessionActive = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private static func processTapBuffer(
        _ buffer: AVAudioPCMBuffer,
        targetFormat: AVAudioFormat,
        converter: inout AVAudioConverter?,
        converterInputFormat: inout AVAudioFormat?,
        handler: (UnsafePointer<Int16>, Int) -> Void
    ) {
        let inputFormat = buffer.format
        guard inputFormat.sampleRate > 0 && inputFormat.channelCount > 0 else { return }

        if inputFormat.commonFormat == .pcmFormatInt16 &&
            inputFormat.sampleRate == 16_000 &&
            inputFormat.channelCount == 1,
           let channelData = buffer.int16ChannelData {
            handler(channelData[0], Int(buffer.frameLength))
            return
        }

        if converter == nil || converterInputFormat != inputFormat {
            converter = AVAudioConverter(from: inputFormat, to: targetFormat)
            converterInputFormat = inputFormat
        }
        guard let converter else { return }

        let ratio = targetFormat.sampleRate / inputFormat.sampleRate
        let outFrames = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 16
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outFrames) else {
            return
        }

        var provided = false
        var error: NSError?
        let status = converter.convert(to: outBuffer, error: &error) { _, outStatus in
            if provided {
                outStatus.pointee = .noDataNow
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return buffer
        }

        if status != .error, outBuffer.frameLength > 0, let int16Ptr = outBuffer.int16ChannelData {
            handler(int16Ptr[0], Int(outBuffer.frameLength))
        }
    }
}

final class KeyTaoVoiceService {
    static let shared = KeyTaoVoiceService()

    private let foregroundLock = NSLock()
    private var appInForeground = true
    private var appIsActive = false

    private let overlayPresenter = KeyTaoVoiceOverlayWindowPresenter()
    private let recognizer = KeyTaoNativeSpeechRecognizer()
    private let audioCapture = KeyTaoAVAudioCapture()

    private var appGroup: KeyTaoIOSAppGroup?
    private var core: KeyTaoVoiceCore?
    private var commandObserver: KeyTaoVoiceObserver?
    private var maintenanceTimer: DispatchSourceTimer?
    private var commandPollTimer: DispatchSourceTimer?
    private var started = false

    private init() {
        overlayPresenter.onCancel = { [weak self] in
            self?.core?.handleUserCancelFromOverlay()
        }
        overlayPresenter.onFinish = { [weak self] in
            self?.core?.handleUserFinishFromOverlay()
        }
        overlayPresenter.onOpenSettings = { [weak self] in
            self?.core?.handleUserCancelFromOverlay()
            if let url = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
            }
        }
    }

    func startIfNeeded(expectingDictateURL: Bool = false) {
        if started { return }
        updateForegroundFlag(UIApplication.shared.applicationState != .background)
        updateActiveFlag(UIApplication.shared.applicationState == .active)

        guard let resolvedGroup = KeyTaoIOSAppGroup.resolve() else { return }
        started = true
        appGroup = resolvedGroup

        let voiceDir = resolvedGroup.container.appendingPathComponent(
            KeyTaoVoiceConstants.folderName,
            isDirectory: true
        )
        let modelsRoot = resolvedGroup.container.appendingPathComponent(
            "speech-models",
            isDirectory: true
        )
        let store = KeyTaoVoiceStore(baseURL: voiceDir)
        let logWriter = KeyTaoVoiceRuntimeLogWriter(userRoot: resolvedGroup.userRoot)
        let stateNotificationName = KeyTaoVoiceConstants.stateNotification(group: resolvedGroup.identifier)

        let voiceCore = KeyTaoVoiceCore(
            store: store,
            modelsRoot: modelsRoot,
            recognizer: recognizer,
            audio: audioCapture,
            isEnabled: { [weak self] in self?.readEnabledFlag() ?? true },
            permissionProvider: { Self.currentMicPermission() },
            isAppForeground: { [weak self] in self?.isForeground() ?? false },
            isAppActive: { [weak self] in self?.isActive() ?? false },
            postStateNotification: { KeyTaoVoiceNotifier.post(name: stateNotificationName) },
            onOverlayChange: { [weak self] overlayState in
                self?.overlayPresenter.update(state: overlayState)
            },
            onOverlayLevelChange: { [weak self] level in
                self?.overlayPresenter.updateLiveLevel(level)
            },
            onMaintenanceNeededChange: { [weak self] needed in
                self?.setMaintenanceTimerActive(needed)
            },
            onCommandPollNeededChange: { [weak self] needed in
                self?.setCommandPollTimerActive(needed)
            },
            beginBackgroundTask: { onExpire in
                let lock = NSLock()
                var taskId: UIBackgroundTaskIdentifier = .invalid
                var endedEarly = false
                let finish: () -> Void = {
                    lock.lock()
                    let id = taskId
                    taskId = .invalid
                    if id == .invalid {
                        endedEarly = true
                    }
                    lock.unlock()
                    if id != .invalid {
                        UIApplication.shared.endBackgroundTask(id)
                    }
                }
                let startedId = UIApplication.shared.beginBackgroundTask(withName: "KeyTaoVoiceConverting") {
                    onExpire()
                    finish()
                }
                var shouldEndNow = false
                lock.lock()
                if endedEarly {
                    shouldEndNow = true
                } else {
                    taskId = startedId
                }
                lock.unlock()
                if shouldEndNow && startedId != .invalid {
                    UIApplication.shared.endBackgroundTask(startedId)
                }
                return finish
            },
            audioRouteProvider: { Self.currentAudioRouteSummary() },
            onDictationEnded: { diagnostic in
                logWriter.writeDictationEnd(diagnostic)
            }
        )
        core = voiceCore
        voiceCore.startup(expectingDictateURL: expectingDictateURL)

        let cmdNotificationName = KeyTaoVoiceConstants.commandNotification(group: resolvedGroup.identifier)
        commandObserver = KeyTaoVoiceNotifier.observe(name: cmdNotificationName) { [weak voiceCore] in
            voiceCore?.handleCommandNotification()
        }

        observeSystemNotifications()
    }

    func attachScene(_ scene: UIWindowScene?) {
        overlayPresenter.attachScene(scene)
    }

    /// Handles `keytao://ime/dictate?id=<id>` natively before Flutter starts.
    /// Returns `true` for dictate URLs (never forwarded to Dart) and `false` for all other links.
    func handleIncomingURL(_ url: URL, in windowScene: UIWindowScene? = nil) -> Bool {
        guard KeyTaoVoiceURL.isDictateURL(url) else {
            return false
        }
        startIfNeeded(expectingDictateURL: true)
        updateForegroundFlag(true)
        let active: Bool
        if let windowScene {
            active = windowScene.activationState == .foregroundActive
        } else {
            active = UIApplication.shared.applicationState == .active
        }
        updateActiveFlag(active)
        if let windowScene {
            overlayPresenter.attachScene(windowScene)
        }

        guard let core else { return true }
        let permission = Self.currentMicPermission()
        let dictationId = KeyTaoVoiceURL.dictationId(from: url)

        // Present the native UIWindow immediately so it stands before Flutter initializes.
        if readEnabledFlag() {
            if permission == .denied {
                overlayPresenter.update(
                    state: KeyTaoVoiceOverlayState(kind: .permissionDenied, fixed: "", open: "", level: 0)
                )
            } else if dictationId != nil {
                overlayPresenter.update(
                    state: KeyTaoVoiceOverlayState(kind: .listening, fixed: "", open: "", level: 0)
                )
            }
        }

        core.handleDictateURL(url)

        if permission == .undetermined, readEnabledFlag(), let dictationId {
            Self.requestMicPermission { [weak core] granted in
                core?.handlePermissionResolved(granted: granted, pendingDictationId: dictationId)
            }
        }
        return true
    }

    func handleSceneWillEnterForeground(_ scene: UIWindowScene?) {
        overlayPresenter.attachScene(scene)
        updateForegroundFlag(true)
        core?.handleWillEnterForeground()
    }

    func handleSceneDidEnterBackground() {
        updateForegroundFlag(false)
        updateActiveFlag(false)
        core?.handleDidEnterBackground()
    }

    func handleWillTerminate() {
        core?.handleWillTerminate()
    }

    // MARK: - Method Channel (`keytao/ios`)

    func voiceStatusDictionary() -> [String: Any] {
        startIfNeeded()
        if let core {
            return core.statusSnapshot().toDictionary()
        }
        return KeyTaoVoiceStatusSnapshot(
            enabled: readEnabledFlag(),
            permission: Self.currentMicPermission(),
            warmUntil: nil,
            recording: false
        ).toDictionary()
    }

    func setVoiceInputEnabled(_ arguments: Any?, result: @escaping FlutterResult) {
        startIfNeeded()
        let enabled: Bool?
        if let value = arguments as? Bool {
            enabled = value
        } else if let dict = arguments as? [String: Any], let value = dict["enabled"] as? Bool {
            enabled = value
        } else {
            enabled = nil
        }
        guard let enabled else {
            result(FlutterError(
                code: "INVALID_ARGUMENT",
                message: "Expected boolean enabled value.",
                details: nil
            ))
            return
        }

        let group = appGroup ?? KeyTaoIOSAppGroup.resolve()
        group?.defaults?.set(enabled, forKey: KeyTaoVoiceConstants.enabledKey)
        if let core {
            core.handleEnabledChanged(enabled)
            core.queue.async { [weak self] in
                let status = self?.voiceStatusDictionary() ?? [:]
                DispatchQueue.main.async { result(status) }
            }
        } else {
            result(voiceStatusDictionary())
        }
    }

    func requestVoicePermission(result: @escaping FlutterResult) {
        startIfNeeded()
        switch Self.currentMicPermission() {
        case .granted:
            result(voiceStatusDictionary())
        case .denied:
            if let url = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(url, options: [:]) { [weak self] _ in
                    result(self?.voiceStatusDictionary() ?? [:])
                }
            } else {
                result(voiceStatusDictionary())
            }
        case .undetermined:
            Self.requestMicPermission { [weak self] _ in
                DispatchQueue.main.async {
                    result(self?.voiceStatusDictionary() ?? [:])
                }
            }
        }
    }

    func endVoiceWarmSession(result: @escaping FlutterResult) {
        startIfNeeded()
        if let core {
            // Reply only after audio teardown and recognizer.close() complete on the serial queues,
            // so callers deleting model files immediately afterward never race an open mmap handle.
            core.handleEndWarmSession { [weak self] in
                let status = self?.voiceStatusDictionary() ?? [:]
                DispatchQueue.main.async { result(status) }
            }
        } else {
            result(voiceStatusDictionary())
        }
    }

    // MARK: - Private System Notifications & Timer

    private func observeSystemNotifications() {
        let nc = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        nc.addObserver(
            self,
            selector: #selector(handleAudioInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: session
        )
        nc.addObserver(
            self,
            selector: #selector(handleAudioRouteChange(_:)),
            name: AVAudioSession.routeChangeNotification,
            object: session
        )
        nc.addObserver(
            self,
            selector: #selector(handleAudioEngineConfigurationChange(_:)),
            name: .AVAudioEngineConfigurationChange,
            object: nil
        )
        nc.addObserver(
            self,
            selector: #selector(handleMediaServicesReset(_:)),
            name: AVAudioSession.mediaServicesWereResetNotification,
            object: session
        )
        nc.addObserver(
            self,
            selector: #selector(handleMemoryWarning),
            name: UIApplication.didReceiveMemoryWarningNotification,
            object: nil
        )
        nc.addObserver(
            self,
            selector: #selector(handleProtectedDataUnavailable),
            name: UIApplication.protectedDataWillBecomeUnavailableNotification,
            object: nil
        )
        nc.addObserver(
            self,
            selector: #selector(handleDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        nc.addObserver(
            self,
            selector: #selector(handleWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
        nc.addObserver(
            self,
            selector: #selector(handleDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        nc.addObserver(
            self,
            selector: #selector(handleDidBecomeActive),
            name: UIScene.didActivateNotification,
            object: nil
        )
        nc.addObserver(
            self,
            selector: #selector(handleWillResignActive),
            name: UIApplication.willResignActiveNotification,
            object: nil
        )
        nc.addObserver(
            self,
            selector: #selector(handleWillResignActive),
            name: UIScene.willDeactivateNotification,
            object: nil
        )
    }

    private func setMaintenanceTimerActive(_ active: Bool) {
        guard let core else { return }
        if active {
            if maintenanceTimer != nil { return }
            let timer = DispatchSource.makeTimerSource(queue: core.queue)
            timer.schedule(
                deadline: .now() + KeyTaoVoiceConstants.heartbeatIntervalSeconds,
                repeating: KeyTaoVoiceConstants.heartbeatIntervalSeconds
            )
            timer.setEventHandler { [weak core] in
                core?.tick()
            }
            timer.resume()
            maintenanceTimer = timer
        } else {
            maintenanceTimer?.cancel()
            maintenanceTimer = nil
        }
    }

    private func setCommandPollTimerActive(_ active: Bool) {
        guard let core else { return }
        if active {
            if commandPollTimer != nil { return }
            let timer = DispatchSource.makeTimerSource(queue: core.queue)
            timer.schedule(
                deadline: .now() + 0.1,
                repeating: 0.1
            )
            timer.setEventHandler { [weak core] in
                core?.pollCommand()
            }
            timer.resume()
            commandPollTimer = timer
        } else {
            commandPollTimer?.cancel()
            commandPollTimer = nil
        }
    }

    @objc private func handleAudioInterruption(_ notification: Notification) {
        let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt ?? 0
        if AVAudioSession.InterruptionType(rawValue: rawType) == .began {
            core?.handleAudioInterruptionBegan()
        }
    }

    @objc private func handleAudioRouteChange(_ notification: Notification) {
        core?.handleAudioRouteChange()
    }

    @objc private func handleAudioEngineConfigurationChange(_ notification: Notification) {
        let engineObject = notification.object as AnyObject?
        guard let core else { return }
        core.queue.async { [weak self, weak core] in
            guard let self, let core else { return }
            if let engineObject, !self.audioCapture.ownsEngine(engineObject) {
                return
            }
            core.handleAudioConfigurationChange()
        }
    }

    @objc private func handleMediaServicesReset(_ notification: Notification) {
        core?.handleMediaServicesReset()
    }

    @objc private func handleMemoryWarning() {
        core?.handleMemoryWarning()
    }

    @objc private func handleProtectedDataUnavailable() {
        core?.handleScreenLocked()
    }

    @objc private func handleDidEnterBackground() {
        updateForegroundFlag(false)
        updateActiveFlag(false)
        core?.handleDidEnterBackground()
    }

    @objc private func handleWillEnterForeground() {
        updateForegroundFlag(true)
        core?.handleWillEnterForeground()
    }

    @objc private func handleDidBecomeActive() {
        updateForegroundFlag(true)
        updateActiveFlag(true)
        core?.handleDidBecomeActive()
    }

    @objc private func handleWillResignActive() {
        updateActiveFlag(false)
    }

    private func readEnabledFlag() -> Bool {
        guard let defaults = (appGroup ?? KeyTaoIOSAppGroup.resolve())?.defaults else {
            return true
        }
        guard defaults.object(forKey: KeyTaoVoiceConstants.enabledKey) != nil else {
            return true
        }
        return defaults.bool(forKey: KeyTaoVoiceConstants.enabledKey)
    }

    private func updateForegroundFlag(_ value: Bool) {
        foregroundLock.lock()
        appInForeground = value
        foregroundLock.unlock()
    }

    private func isForeground() -> Bool {
        foregroundLock.lock()
        let value = appInForeground
        foregroundLock.unlock()
        return value
    }

    private func updateActiveFlag(_ value: Bool) {
        foregroundLock.lock()
        appIsActive = value
        foregroundLock.unlock()
    }

    private func isActive() -> Bool {
        foregroundLock.lock()
        let value = appIsActive
        foregroundLock.unlock()
        return value
    }

    private static func currentMicPermission() -> KeyTaoVoicePermission {
        if #available(iOS 17.0, *) {
            switch AVAudioApplication.shared.recordPermission {
            case .granted: return .granted
            case .denied: return .denied
            case .undetermined: return .undetermined
            @unknown default: return .undetermined
            }
        } else {
            switch AVAudioSession.sharedInstance().recordPermission {
            case .granted: return .granted
            case .denied: return .denied
            case .undetermined: return .undetermined
            @unknown default: return .undetermined
            }
        }
    }

    private static func requestMicPermission(completion: @escaping (Bool) -> Void) {
        if #available(iOS 17.0, *) {
            AVAudioApplication.requestRecordPermission(completionHandler: completion)
        } else {
            AVAudioSession.sharedInstance().requestRecordPermission(completion)
        }
    }

    /// Formats the active audio route using only Apple's generic `portType` constants
    /// (never `portName` or hardware UIDs) so diagnostics stay free of personal identifiers.
    private static func currentAudioRouteSummary() -> String {
        let route = AVAudioSession.sharedInstance().currentRoute
        let inputs = route.inputs.map { $0.portType.rawValue }
        let outputs = route.outputs.map { $0.portType.rawValue }
        let inPart = inputs.isEmpty ? "none" : inputs.joined(separator: "+")
        let outPart = outputs.isEmpty ? "none" : outputs.joined(separator: "+")
        return "in:\(inPart),out:\(outPart)"
    }
}
