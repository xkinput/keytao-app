import AVFoundation
import CKeytaoCore
import Foundation
import Speech

// MARK: - Helper Binary Locator

enum VoiceHelperLocator {
    /// Returns the executable path for `keytao-voice` if installed as an existing
    /// absolute executable file, or `nil` when missing (in which case SenseVoice
    /// dictation does not exist).
    ///
    /// `KEYTAO_VOICE_HELPER_PATH` is only honored in debug builds and must likewise
    /// be an absolute path to an existing executable file.
    static func resolvedHelperPath(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundleExecutableURL: URL? = Bundle.main.executableURL,
        fileManager: FileManager = .default
    ) -> String? {
        #if DEBUG
        if let rawOverride = environment["KEYTAO_VOICE_HELPER_PATH"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !rawOverride.isEmpty {
            return isValidAbsoluteExecutableFile(rawOverride, fileManager: fileManager)
                ? rawOverride
                : nil
        }
        #endif
        guard let exeURL = bundleExecutableURL else { return nil }
        let helperPath = exeURL.deletingLastPathComponent()
            .appendingPathComponent("keytao-voice").path
        return isValidAbsoluteExecutableFile(helperPath, fileManager: fileManager)
            ? helperPath
            : nil
    }

    static func isValidAbsoluteExecutableFile(
        _ path: String,
        fileManager: FileManager = .default
    ) -> Bool {
        guard path.hasPrefix("/") else { return false }
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            return false
        }
        return fileManager.isExecutableFile(atPath: path)
    }
}

// MARK: - Permissions

protocol VoicePermissionChecking {
    func checkAndRequest(for engine: KeyTaoVoiceEngine) -> VoicePermissionDecision
}

final class SystemVoicePermissionChecker: VoicePermissionChecking {
    func checkAndRequest(for engine: KeyTaoVoiceEngine) -> VoicePermissionDecision {
        let micState: VoicePermissionState
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: micState = .authorized
        case .notDetermined: micState = .notDetermined
        case .denied, .restricted: micState = .denied
        @unknown default: micState = .denied
        }

        let speechState: VoicePermissionState
        if engine == .system {
            switch SFSpeechRecognizer.authorizationStatus() {
            case .authorized: speechState = .authorized
            case .notDetermined: speechState = .notDetermined
            case .denied, .restricted: speechState = .denied
            @unknown default: speechState = .denied
            }
        } else {
            speechState = .authorized
        }

        let decision = VoicePermissionPolicy.evaluate(
            engine: engine,
            microphone: micState,
            speechRecognition: speechState
        )
        switch decision {
        case .requestMicrophone:
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
        case .requestSpeechRecognition:
            SFSpeechRecognizer.requestAuthorization { _ in }
        case .grant, .deny:
            break
        }
        return decision
    }
}

// MARK: - macOS System Speech Recognizer Seam & Engine

protocol SpeechRecognitionTaskHandle: AnyObject {
    func append(samples: UnsafeBufferPointer<Int16>)
    func endAudio()
    func cancel()
}

protocol SpeechRecognizerDriver: AnyObject {
    var isAvailable: Bool { get }
    var supportsOnDeviceRecognition: Bool { get }
    func startTask(
        id: UInt64,
        onResult: @escaping (_ id: UInt64, _ text: String, _ isFinal: Bool) -> Void,
        onError: @escaping (_ id: UInt64, _ isNoSpeechOrCancel: Bool) -> Void
    ) -> SpeechRecognitionTaskHandle?
}

final class SystemSpeechRecognizerDriver: SpeechRecognizerDriver {
    private static let pcmFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: 16_000,
        channels: 1,
        interleaved: true
    )!

    private final class TaskHandle: SpeechRecognitionTaskHandle {
        private let request: SFSpeechAudioBufferRecognitionRequest
        private let lock = NSLock()
        private var task: SFSpeechRecognitionTask?
        private var cancelled = false

        init(request: SFSpeechAudioBufferRecognitionRequest) {
            self.request = request
        }

        func attach(task: SFSpeechRecognitionTask) {
            lock.lock()
            let shouldCancel = cancelled
            if !shouldCancel {
                self.task = task
            }
            lock.unlock()
            if shouldCancel {
                task.cancel()
            }
        }

        func append(samples: UnsafeBufferPointer<Int16>) {
            guard !samples.isEmpty, let src = samples.baseAddress else { return }
            let frameCount = AVAudioFrameCount(samples.count)
            guard let buffer = AVAudioPCMBuffer(
                pcmFormat: SystemSpeechRecognizerDriver.pcmFormat,
                frameCapacity: frameCount
            ), let dst = buffer.int16ChannelData else { return }
            buffer.frameLength = frameCount
            dst[0].update(from: src, count: samples.count)
            request.append(buffer)
        }

        func endAudio() {
            request.endAudio()
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let currentTask = task
            task = nil
            lock.unlock()
            request.endAudio()
            currentTask?.cancel()
        }
    }

    private let recognizer: SFSpeechRecognizer?

    init(locale: Locale = Locale(identifier: "zh-CN")) {
        self.recognizer = SFSpeechRecognizer(locale: locale)
    }

    var isAvailable: Bool {
        recognizer?.isAvailable == true
    }

    var supportsOnDeviceRecognition: Bool {
        recognizer?.supportsOnDeviceRecognition == true
    }

    func startTask(
        id: UInt64,
        onResult: @escaping (_ id: UInt64, _ text: String, _ isFinal: Bool) -> Void,
        onError: @escaping (_ id: UInt64, _ isNoSpeechOrCancel: Bool) -> Void
    ) -> SpeechRecognitionTaskHandle? {
        guard let recognizer, recognizer.isAvailable else { return nil }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        let handle = TaskHandle(request: request)
        let task = recognizer.recognitionTask(with: request) { result, error in
            if let result {
                onResult(id, result.bestTranscription.formattedString, result.isFinal)
            } else if let error {
                let nsError = error as NSError
                onError(id, Self.isNoSpeechOrCancellation(nsError))
            }
        }
        handle.attach(task: task)
        return handle
    }

    static func isNoSpeechOrCancellation(_ error: NSError) -> Bool {
        // SFSpeechRecognizer / kAFAssistantErrorDomain codes for cancellation (216/301)
        // and no speech detected (1110). Code 203 (retry/service error) is treated as a
        // real error so partial text is delivered (Rule 9) or Failed is shown when empty.
        if error.domain == "kAFAssistantErrorDomain" {
            return [216, 301, 1110].contains(error.code)
        }
        if error.domain == NSCocoaErrorDomain && error.code == NSUserCancelledError {
            return true
        }
        return false
    }
}

/// Runs `SFSpeechRecognizer` (`zh-CN`, on-device when supported, partial results)
/// inside the input method without spawning a helper process.
final class SystemVoiceEngine: VoiceRecognitionBackend {
    private let driverFactory: () -> SpeechRecognizerDriver
    private let clock: () -> TimeInterval
    private let lock = NSLock()
    private var stateMachine = SystemVoiceStateMachine()
    private var driver: SpeechRecognizerDriver?
    private var activeTask: SpeechRecognitionTaskHandle?
    private var activeTaskID: UInt64 = 0

    init(
        driverFactory: @escaping () -> SpeechRecognizerDriver = { SystemSpeechRecognizerDriver() },
        clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.driverFactory = driverFactory
        self.clock = clock
    }

    var kind: KeyTaoVoiceEngine { .system }
    var isAvailable: Bool { true }

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stateMachine.isActive
    }

    var isListening: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stateMachine.isListening
    }

    func toggle(now: TimeInterval) {
        let currentDriver = ensureDriver()
        let available = currentDriver.isAvailable
        let onDevice = currentDriver.supportsOnDeviceRecognition
        let actions: [SystemVoiceStateMachine.Action]
        lock.lock()
        actions = stateMachine.toggle(
            recognizerAvailable: available,
            onDevice: onDevice,
            now: now
        )
        lock.unlock()
        execute(actions, now: now)
    }

    func pushAudio(samples: UnsafeBufferPointer<Int16>, level: Float) {
        guard !samples.isEmpty else { return }
        let task: SpeechRecognitionTaskHandle?
        lock.lock()
        let id = stateMachine.currentDictationID
        if stateMachine.isListening && activeTaskID == id {
            stateMachine.onAudioLevel(id: id, level: level)
            task = activeTask
        } else {
            task = nil
        }
        lock.unlock()

        task?.append(samples: samples)
    }

    func cancel(now: TimeInterval) {
        let actions: [SystemVoiceStateMachine.Action]
        lock.lock()
        actions = stateMachine.cancel()
        lock.unlock()
        execute(actions, now: now)
    }

    func dismissError(now: TimeInterval) {
        lock.lock()
        stateMachine.dismissError()
        lock.unlock()
    }

    func tick(now: TimeInterval) {
        let actions: [SystemVoiceStateMachine.Action]
        lock.lock()
        actions = stateMachine.tick(now: now)
        lock.unlock()
        execute(actions, now: now)
    }

    func view(now: TimeInterval) -> VoiceView {
        let snapshot: VoiceView
        let actions: [SystemVoiceStateMachine.Action]
        lock.lock()
        (snapshot, actions) = stateMachine.view(now: now)
        lock.unlock()
        execute(actions, now: now)
        return snapshot
    }

    func takeText() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return stateMachine.takeText()
    }

    func handleDeviceChange(hasInputDevice: Bool, now: TimeInterval) {
        let actions: [SystemVoiceStateMachine.Action]
        lock.lock()
        actions = stateMachine.onDeviceChange(hasInputDevice: hasInputDevice, now: now)
        lock.unlock()
        execute(actions, now: now)
    }

    func handleRecorderError(hasInputDevice: Bool, now: TimeInterval) {
        let actions: [SystemVoiceStateMachine.Action]
        lock.lock()
        actions = stateMachine.onRecorderError(hasInputDevice: hasInputDevice, now: now)
        lock.unlock()
        execute(actions, now: now)
    }

    func setManualStopTailActive(_ active: Bool) {
        lock.lock()
        stateMachine.setManualStopTailActive(active)
        lock.unlock()
    }

    func shutdown() {
        let actions: [SystemVoiceStateMachine.Action]
        lock.lock()
        actions = stateMachine.cancel()
        lock.unlock()
        execute(actions, now: clock())
        lock.lock()
        driver = nil
        lock.unlock()
    }

    // MARK: - Private

    private func ensureDriver() -> SpeechRecognizerDriver {
        lock.lock()
        if let existing = driver {
            lock.unlock()
            return existing
        }
        lock.unlock()

        let created = driverFactory()
        lock.lock()
        if let existing = driver {
            lock.unlock()
            return existing
        }
        driver = created
        lock.unlock()
        return created
    }

    private func execute(_ actions: [SystemVoiceStateMachine.Action], now: TimeInterval) {
        for action in actions {
            switch action {
            case let .startRecognition(id):
                startRecognitionTask(id: id, now: now)
            case let .endAudio(id):
                endAudioForTask(id: id)
            case let .cancelRecognition(id):
                cancelRecognitionTask(id: id)
            }
        }
    }

    private func startRecognitionTask(id: UInt64, now: TimeInterval) {
        let currentDriver: SpeechRecognizerDriver?
        let previousTask: SpeechRecognitionTaskHandle?
        lock.lock()
        currentDriver = driver
        previousTask = activeTask
        activeTask = nil
        activeTaskID = 0
        lock.unlock()

        previousTask?.cancel()

        guard let currentDriver, currentDriver.isAvailable else {
            lock.lock()
            if stateMachine.currentDictationID == id {
                _ = stateMachine.setError(.failed, now: now)
            }
            lock.unlock()
            return
        }

        let createdTask = currentDriver.startTask(
            id: id,
            onResult: { [weak self] callbackID, text, isFinal in
                guard let self else { return }
                let ts = self.clock()
                var followUp: [SystemVoiceStateMachine.Action] = []
                self.lock.lock()
                followUp = self.stateMachine.onPartialResult(
                    id: callbackID,
                    text: text,
                    isFinal: isFinal,
                    now: ts
                )
                if isFinal && self.activeTaskID == callbackID {
                    self.activeTask = nil
                    self.activeTaskID = 0
                }
                self.lock.unlock()
                self.execute(followUp, now: ts)
            },
            onError: { [weak self] callbackID, isNoSpeechOrCancel in
                guard let self else { return }
                let ts = self.clock()
                var followUp: [SystemVoiceStateMachine.Action] = []
                self.lock.lock()
                followUp = self.stateMachine.onRecognitionError(
                    id: callbackID,
                    isNoSpeechOrCancel: isNoSpeechOrCancel,
                    now: ts
                )
                if self.activeTaskID == callbackID {
                    self.activeTask = nil
                    self.activeTaskID = 0
                }
                self.lock.unlock()
                self.execute(followUp, now: ts)
            }
        )

        guard let createdTask else {
            lock.lock()
            if stateMachine.currentDictationID == id {
                _ = stateMachine.setError(.failed, now: now)
            }
            lock.unlock()
            return
        }

        var shouldCancel = false
        lock.lock()
        if stateMachine.currentDictationID == id && stateMachine.isListening {
            activeTask = createdTask
            activeTaskID = id
        } else {
            shouldCancel = true
        }
        lock.unlock()

        if shouldCancel {
            createdTask.cancel()
        }
    }

    private func endAudioForTask(id: UInt64) {
        let task: SpeechRecognitionTaskHandle?
        lock.lock()
        task = activeTaskID == id ? activeTask : nil
        lock.unlock()
        task?.endAudio()
    }

    private func cancelRecognitionTask(id: UInt64) {
        let task: SpeechRecognitionTaskHandle?
        lock.lock()
        if activeTaskID == id {
            task = activeTask
            activeTask = nil
            activeTaskID = 0
        } else {
            task = nil
        }
        lock.unlock()
        task?.cancel()
    }
}

// MARK: - SenseVoice Helper Engine (via keytao-core-ffi C API)

protocol SenseVoiceFFI: AnyObject {
    func create(helperPath: String) -> UnsafeMutableRawPointer?
    func free(_ handle: UnsafeMutableRawPointer)
    func toggle(_ handle: UnsafeMutableRawPointer)
    func push(_ handle: UnsafeMutableRawPointer, samples: UnsafePointer<Int16>, count: Int)
    func cancel(_ handle: UnsafeMutableRawPointer)
    func viewJSON(_ handle: UnsafeMutableRawPointer) -> String?
    func takeText(_ handle: UnsafeMutableRawPointer) -> String?
}

final class LiveSenseVoiceFFI: SenseVoiceFFI {
    func create(helperPath: String) -> UnsafeMutableRawPointer? {
        helperPath.withCString { keytao_voice_new($0) }
    }

    func free(_ handle: UnsafeMutableRawPointer) {
        keytao_voice_free(handle)
    }

    func toggle(_ handle: UnsafeMutableRawPointer) {
        keytao_voice_toggle(handle)
    }

    func push(_ handle: UnsafeMutableRawPointer, samples: UnsafePointer<Int16>, count: Int) {
        keytao_voice_push(handle, samples, UInt(count))
    }

    func cancel(_ handle: UnsafeMutableRawPointer) {
        keytao_voice_cancel(handle)
    }

    func viewJSON(_ handle: UnsafeMutableRawPointer) -> String? {
        guard let ptr = keytao_voice_view_json(handle) else { return nil }
        defer { keytao_free_string(ptr) }
        return String(cString: ptr)
    }

    func takeText(_ handle: UnsafeMutableRawPointer) -> String? {
        guard let ptr = keytao_voice_take_text(handle) else { return nil }
        defer { keytao_free_string(ptr) }
        return String(cString: ptr)
    }
}

final class SenseVoiceEngine: VoiceRecognitionBackend {
    private struct FfiVoiceViewPayload: Decodable {
        let epoch: UInt64
        let dictation: UInt64
        let phase: VoicePhase
        let text: String
        let level: Float
        let active: Bool?
    }

    private let helperPathProvider: () -> String?
    private let ffi: SenseVoiceFFI
    private let clock: () -> TimeInterval
    private let lock = NSLock()
    private var handle: UnsafeMutableRawPointer?
    private var fallbackCompletedText: String?
    private var liveAudioLevel: Float = 0
    private var hasLiveAudioLevel = false

    init(
        helperPathProvider: @escaping () -> String? = { VoiceHelperLocator.resolvedHelperPath() },
        ffi: SenseVoiceFFI = LiveSenseVoiceFFI(),
        clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.helperPathProvider = helperPathProvider
        self.ffi = ffi
        self.clock = clock
    }

    deinit {
        shutdown()
    }

    var kind: KeyTaoVoiceEngine { .senseVoice }

    var isAvailable: Bool {
        helperPathProvider() != nil
    }

    var isActive: Bool {
        view(now: clock()).phase != .hidden
    }

    var isListening: Bool {
        view(now: clock()).phase.isCapturingAudio
    }

    func toggle(now: TimeInterval) {
        guard let h = ensureHandle() else { return }
        lock.lock()
        liveAudioLevel = 0
        hasLiveAudioLevel = false
        lock.unlock()
        ffi.toggle(h)
        _ = view(now: now)
    }

    func pushAudio(samples: UnsafeBufferPointer<Int16>, level: Float) {
        guard !samples.isEmpty, let base = samples.baseAddress else { return }
        let clamped = level.isFinite ? min(max(level, 0), 1) : 0
        lock.lock()
        let h = handle
        liveAudioLevel = clamped
        hasLiveAudioLevel = true
        lock.unlock()
        guard let h else { return }
        ffi.push(h, samples: base, count: samples.count)
    }

    func cancel(now: TimeInterval) {
        lock.lock()
        let h = handle
        fallbackCompletedText = nil
        liveAudioLevel = 0
        hasLiveAudioLevel = false
        lock.unlock()
        guard let h else { return }
        ffi.cancel(h)
        _ = view(now: now)
    }

    func dismissError(now: TimeInterval) {
        let current = view(now: now)
        guard current.phase.isError else { return }
        cancel(now: now)
    }

    func tick(now: TimeInterval) {
        _ = view(now: now)
    }

    func view(now: TimeInterval) -> VoiceView {
        lock.lock()
        let h = handle
        let audioLevel = liveAudioLevel
        let useAudioLevel = hasLiveAudioLevel
        lock.unlock()
        guard let h else { return .hidden }
        guard let json = ffi.viewJSON(h),
              let decoded = try? JSONDecoder().decode(FfiVoiceViewPayload.self, from: Data(json.utf8)) else {
            return .hidden
        }
        let resolvedPhase: VoicePhase = (decoded.phase == .hidden && decoded.active == true)
            ? .starting
            : decoded.phase
        let level: Float
        if resolvedPhase == .listening && useAudioLevel {
            level = audioLevel
        } else {
            level = decoded.level
        }
        return VoiceView(
            epoch: decoded.epoch,
            dictation: decoded.dictation,
            phase: resolvedPhase,
            text: decoded.text,
            level: level
        )
    }

    func takeText() -> String? {
        lock.lock()
        if let fallback = fallbackCompletedText {
            fallbackCompletedText = nil
            lock.unlock()
            return fallback
        }
        let h = handle
        lock.unlock()
        guard let h else { return nil }
        return ffi.takeText(h)
    }

    func handleDeviceChange(hasInputDevice: Bool, now: TimeInterval) {
        let current = view(now: now)
        guard current.phase.isCapturingAudio else { return }
        if !hasInputDevice && current.text.isEmpty {
            cancel(now: now)
        } else {
            // End as if the pause had come: toggle sends Finish in `.listening`
            // and cancels cleanly in `.starting`.
            toggle(now: now)
        }
    }

    func handleRecorderError(hasInputDevice: Bool, now: TimeInterval) {
        let current = view(now: now)
        guard current.phase.isCapturingAudio else { return }
        if !current.text.isEmpty {
            // Rule 9 + 10: deliver already-recognized text immediately instead of showing an error.
            lock.lock()
            let h = handle
            fallbackCompletedText = current.text
            lock.unlock()
            if let h {
                ffi.cancel(h)
            }
        } else {
            cancel(now: now)
        }
    }

    func shutdown() {
        lock.lock()
        let h = handle
        handle = nil
        fallbackCompletedText = nil
        liveAudioLevel = 0
        hasLiveAudioLevel = false
        lock.unlock()
        if let h {
            ffi.free(h)
        }
    }

    private func ensureHandle() -> UnsafeMutableRawPointer? {
        lock.lock()
        if let existing = handle {
            lock.unlock()
            return existing
        }
        lock.unlock()

        guard let path = helperPathProvider() else { return nil }
        guard let created = ffi.create(helperPath: path) else { return nil }
        lock.lock()
        if let existing = handle {
            lock.unlock()
            ffi.free(created)
            return existing
        }
        handle = created
        lock.unlock()
        return created
    }
}
