import AVFoundation
import CKeytaoCore
import Foundation
import Speech

// MARK: - Helper Binary Locator

enum VoiceHelperLocator {
    /// Returns the executable path for `keytao-voice` if installed and executable,
    /// or `nil` when missing (in which case SenseVoice dictation does not exist).
    static func resolvedHelperPath() -> String? {
        if let override = ProcessInfo.processInfo.environment["KEYTAO_VOICE_HELPER_PATH"],
           !override.isEmpty {
            return FileManager.default.isExecutableFile(atPath: override) ? override : nil
        }
        guard let exeURL = Bundle.main.executableURL else { return nil }
        let helperURL = exeURL.deletingLastPathComponent().appendingPathComponent("keytao-voice")
        return FileManager.default.isExecutableFile(atPath: helperURL.path) ? helperURL.path : nil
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

// MARK: - macOS System Speech Recognizer Engine

/// Runs `SFSpeechRecognizer` (`zh-CN`, on-device when supported, partial results)
/// inside the input method without spawning a helper process.
final class SystemVoiceEngine: VoiceRecognitionBackend {
    private static let pcmFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: 16_000,
        channels: 1,
        interleaved: true
    )!

    private let lock = NSLock()
    private var stateMachine = SystemVoiceStateMachine()
    private var recognizer: SFSpeechRecognizer?
    private var activeRequest: SFSpeechAudioBufferRecognitionRequest?
    private var activeTask: SFSpeechRecognitionTask?
    private var activeRequestID: UInt64 = 0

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
        let available = ensureRecognizerAvailable()
        let actions: [SystemVoiceStateMachine.Action]
        lock.lock()
        actions = stateMachine.toggle(recognizerAvailable: available, now: now)
        lock.unlock()
        execute(actions, now: now)
    }

    func pushAudio(samples: UnsafeBufferPointer<Int16>, level: Float) {
        guard !samples.isEmpty else { return }
        let request: SFSpeechAudioBufferRecognitionRequest?
        lock.lock()
        let id = stateMachine.currentDictationID
        if stateMachine.isListening && activeRequestID == id {
            stateMachine.onAudioLevel(id: id, level: level)
            request = activeRequest
        } else {
            request = nil
        }
        lock.unlock()

        guard let request else { return }
        let frameCount = AVAudioFrameCount(samples.count)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: Self.pcmFormat, frameCapacity: frameCount),
              let dst = buffer.int16ChannelData,
              let src = samples.baseAddress else { return }
        buffer.frameLength = frameCount
        dst[0].update(from: src, count: samples.count)
        request.append(buffer)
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

    func shutdown() {
        let actions: [SystemVoiceStateMachine.Action]
        lock.lock()
        actions = stateMachine.cancel()
        lock.unlock()
        execute(actions, now: ProcessInfo.processInfo.systemUptime)
        lock.lock()
        recognizer = nil
        lock.unlock()
    }

    // MARK: - Private

    private func ensureRecognizerAvailable() -> Bool {
        lock.lock()
        let existing = recognizer
        lock.unlock()
        let rec = existing ?? SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
        if existing == nil, let rec {
            lock.lock()
            recognizer = rec
            lock.unlock()
        }
        return rec?.isAvailable == true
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
        let rec: SFSpeechRecognizer?
        lock.lock()
        rec = recognizer
        let previousRequest = activeRequest
        let previousTask = activeTask
        activeRequest = nil
        activeTask = nil
        activeRequestID = 0
        lock.unlock()

        previousRequest?.endAudio()
        previousTask?.cancel()

        guard let rec, rec.isAvailable else {
            lock.lock()
            _ = stateMachine.setError(.failed, now: now)
            lock.unlock()
            return
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if rec.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }

        lock.lock()
        guard stateMachine.currentDictationID == id && stateMachine.isListening else {
            lock.unlock()
            return
        }
        activeRequest = request
        activeRequestID = id
        lock.unlock()

        let task = rec.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            let ts = ProcessInfo.processInfo.systemUptime
            var followUp: [SystemVoiceStateMachine.Action] = []
            self.lock.lock()
            if let result {
                let text = result.bestTranscription.formattedString
                followUp = self.stateMachine.onPartialResult(
                    id: id,
                    text: text,
                    isFinal: result.isFinal,
                    now: ts
                )
                if result.isFinal && self.activeRequestID == id {
                    self.activeRequest = nil
                    self.activeTask = nil
                    self.activeRequestID = 0
                }
            } else if let error {
                let nsError = error as NSError
                let isNoSpeechOrCancel = Self.isNoSpeechOrCancellation(nsError)
                followUp = self.stateMachine.onRecognitionError(
                    id: id,
                    isNoSpeechOrCancel: isNoSpeechOrCancel,
                    now: ts
                )
                if self.activeRequestID == id {
                    self.activeRequest = nil
                    self.activeTask = nil
                    self.activeRequestID = 0
                }
            }
            self.lock.unlock()
            self.execute(followUp, now: ts)
        }

        lock.lock()
        if activeRequestID == id {
            activeTask = task
        } else {
            lock.unlock()
            task.cancel()
            return
        }
        lock.unlock()
    }

    private func endAudioForTask(id: UInt64) {
        let request: SFSpeechAudioBufferRecognitionRequest?
        lock.lock()
        request = activeRequestID == id ? activeRequest : nil
        lock.unlock()
        request?.endAudio()
    }

    private func cancelRecognitionTask(id: UInt64) {
        let request: SFSpeechAudioBufferRecognitionRequest?
        let task: SFSpeechRecognitionTask?
        lock.lock()
        if activeRequestID == id {
            request = activeRequest
            task = activeTask
            activeRequest = nil
            activeTask = nil
            activeRequestID = 0
        } else {
            request = nil
            task = nil
        }
        lock.unlock()
        request?.endAudio()
        task?.cancel()
    }

    private static func isNoSpeechOrCancellation(_ error: NSError) -> Bool {
        // SFSpeechRecognizer / kAFAssistantErrorDomain codes for cancellation (203/216/301)
        // and no speech detected (1110).
        if error.domain == "kAFAssistantErrorDomain" {
            return [203, 216, 301, 1110].contains(error.code)
        }
        if error.domain == NSCocoaErrorDomain && error.code == NSUserCancelledError {
            return true
        }
        return false
    }
}

// MARK: - SenseVoice Helper Engine (via keytao-core-ffi C API)

final class SenseVoiceEngine: VoiceRecognitionBackend {
    private let helperPathProvider: () -> String?
    private let lock = NSLock()
    private var handle: UnsafeMutableRawPointer?
    private var lastView: VoiceView = .hidden

    init(helperPathProvider: @escaping () -> String? = VoiceHelperLocator.resolvedHelperPath) {
        self.helperPathProvider = helperPathProvider
    }

    deinit {
        shutdown()
    }

    var kind: KeyTaoVoiceEngine { .senseVoice }

    var isAvailable: Bool {
        helperPathProvider() != nil
    }

    var isActive: Bool {
        let v = view(now: ProcessInfo.processInfo.systemUptime)
        return v.phase != .hidden
    }

    var isListening: Bool {
        let v = view(now: ProcessInfo.processInfo.systemUptime)
        return v.phase == .listening
    }

    func toggle(now: TimeInterval) {
        guard let h = ensureHandle() else { return }
        keytao_voice_toggle(h)
        _ = view(now: now)
    }

    func pushAudio(samples: UnsafeBufferPointer<Int16>, level: Float) {
        guard !samples.isEmpty, let base = samples.baseAddress else { return }
        lock.lock()
        let h = handle
        lock.unlock()
        guard let h else { return }
        keytao_voice_push(h, base, UInt(samples.count))
    }

    func cancel(now: TimeInterval) {
        lock.lock()
        let h = handle
        lock.unlock()
        guard let h else { return }
        keytao_voice_cancel(h)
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
        lock.unlock()
        guard let h else { return .hidden }
        guard let ptr = keytao_voice_view_json(h) else { return .hidden }
        defer { keytao_free_string(ptr) }
        let json = String(cString: ptr)
        guard let decoded = try? JSONDecoder().decode(VoiceView.self, from: Data(json.utf8)) else {
            return .hidden
        }
        lock.lock()
        lastView = decoded
        lock.unlock()
        return decoded
    }

    func takeText() -> String? {
        lock.lock()
        let h = handle
        lock.unlock()
        guard let h else { return nil }
        guard let ptr = keytao_voice_take_text(h) else { return nil }
        defer { keytao_free_string(ptr) }
        return String(cString: ptr)
    }

    func handleDeviceChange(hasInputDevice: Bool, now: TimeInterval) {
        let current = view(now: now)
        guard current.phase == .listening else { return }
        if !hasInputDevice && current.text.isEmpty {
            cancel(now: now)
        } else {
            // End like a pause: toggle sends Finish to helper.
            toggle(now: now)
        }
    }

    func shutdown() {
        lock.lock()
        let h = handle
        handle = nil
        lastView = .hidden
        lock.unlock()
        if let h {
            keytao_voice_free(h)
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
        let created = path.withCString { keytao_voice_new($0) }
        guard let created else { return nil }
        lock.lock()
        if let existing = handle {
            lock.unlock()
            keytao_voice_free(created)
            return existing
        }
        handle = created
        lock.unlock()
        return created
    }
}
