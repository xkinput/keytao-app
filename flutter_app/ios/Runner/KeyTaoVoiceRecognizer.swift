import Foundation

enum KeyTaoSpeechRecognizerError: LocalizedError {
    case openFailed(String)
    case startFailed(String)
    case finishFailed(String)
    case notOpen

    var errorDescription: String? {
        switch self {
        case .openFailed(let msg): return "openFailed: \(msg)"
        case .startFailed(let msg): return "startFailed: \(msg)"
        case .finishFailed(let msg): return "finishFailed: \(msg)"
        case .notOpen: return "recognizerNotOpen"
        }
    }
}

private final class KeyTaoSpeechCallbackBox {
    private let lock = NSLock()
    private var handler: ((KeyTaoVoiceSpeechUpdate) -> Void)?

    init(handler: @escaping (KeyTaoVoiceSpeechUpdate) -> Void) {
        self.handler = handler
    }

    func clear() {
        lock.lock()
        handler = nil
        lock.unlock()
    }

    func dispatch(_ update: KeyTaoVoiceSpeechUpdate) {
        lock.lock()
        let current = handler
        lock.unlock()
        current?(update)
    }
}

private func keyTaoSpeechUpdateTrampoline(
    updatePtr: UnsafePointer<KeytaoSpeechUpdate>?,
    userData: UnsafeMutableRawPointer?
) {
    guard let updatePtr, let userData else { return }
    let raw = updatePtr.pointee
    let fixed = raw.fixed.map { String(cString: $0) } ?? ""
    let open = raw.open.map { String(cString: $0) } ?? ""
    let update = KeyTaoVoiceSpeechUpdate(
        fixed: fixed,
        open: open,
        level: raw.level,
        heard: raw.heard,
        silenceMs: raw.silence_ms
    )
    let box = Unmanaged<KeyTaoSpeechCallbackBox>.fromOpaque(userData).takeUnretainedValue()
    box.dispatch(update)
}

private func keyTaoSpeechReleaseTrampoline(userData: UnsafeMutableRawPointer?) {
    guard let userData else { return }
    _ = Unmanaged<KeyTaoSpeechCallbackBox>.fromOpaque(userData).takeRetainedValue()
}

final class KeyTaoNativeSpeechRecognizer: KeyTaoVoiceRecognizer {
    private let lock = NSLock()
    private var handle: OpaquePointer?
    private var currentPath: String?
    private var sessionActive = false
    private var activeCallbackBox: KeyTaoSpeechCallbackBox?
    private var lifecycleGeneration: UInt64 = 0

    deinit {
        close()
    }

    var isOpen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return handle != nil
    }

    var loadedModelPath: String? {
        lock.lock()
        defer { lock.unlock() }
        return currentPath
    }

    static func simdVariant() -> String {
        guard let ptr = keytao_speech_simd_variant() else { return "unknown" }
        return String(cString: ptr)
    }

    func open(modelPath: String) throws {
        lock.lock()
        if handle != nil && currentPath == modelPath {
            lock.unlock()
            return
        }
        lifecycleGeneration &+= 1
        let openGen = lifecycleGeneration
        let previousHandle = handle
        let previousBox = activeCallbackBox
        handle = nil
        currentPath = nil
        sessionActive = false
        activeCallbackBox = nil
        lock.unlock()

        previousBox?.clear()
        if let previousHandle {
            keytao_speech_close(previousHandle)
        }

        var errBuf = [CChar](repeating: 0, count: 512)
        let opened = modelPath.withCString { cPath in
            keytao_speech_open(cPath, &errBuf, errBuf.count)
        }
        guard let opened else {
            throw KeyTaoSpeechRecognizerError.openFailed(Self.stringFromBuffer(errBuf))
        }

        lock.lock()
        if lifecycleGeneration != openGen || handle != nil {
            lock.unlock()
            keytao_speech_close(opened)
            return
        }
        handle = opened
        currentPath = modelPath
        lock.unlock()
    }

    func startSession(onUpdate: @escaping (KeyTaoVoiceSpeechUpdate) -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle else { throw KeyTaoSpeechRecognizerError.notOpen }

        activeCallbackBox?.clear()
        let box = KeyTaoSpeechCallbackBox(handler: onUpdate)
        let retainedPtr = Unmanaged.passRetained(box).toOpaque()
        var errBuf = [CChar](repeating: 0, count: 512)
        let rc = keytao_speech_session_start(
            handle,
            keyTaoSpeechUpdateTrampoline,
            retainedPtr,
            keyTaoSpeechReleaseTrampoline,
            &errBuf,
            errBuf.count
        )
        if rc != 0 {
            // Rust never invokes `release` on a failed start.
            Unmanaged<KeyTaoSpeechCallbackBox>.fromOpaque(retainedPtr).release()
            throw KeyTaoSpeechRecognizerError.startFailed(Self.stringFromBuffer(errBuf))
        }
        activeCallbackBox = box
        sessionActive = true
    }

    /// Non-blocking audio push safe to call from the CoreAudio tap thread.
    func push(samples: UnsafePointer<Int16>, count: Int) {
        guard count > 0 else { return }
        guard lock.try() else { return }
        defer { lock.unlock() }
        guard sessionActive, let handle else { return }
        keytao_speech_session_push(handle, samples, count)
    }

    func finishSession() throws -> String {
        lock.lock()
        let currentHandle = handle
        let currentBox = activeCallbackBox
        sessionActive = false
        activeCallbackBox = nil
        lock.unlock()

        guard let currentHandle else { throw KeyTaoSpeechRecognizerError.notOpen }
        currentBox?.clear()

        var errBuf = [CChar](repeating: 0, count: 512)
        let cStr = keytao_speech_session_finish(currentHandle, &errBuf, errBuf.count)
        guard let cStr else {
            throw KeyTaoSpeechRecognizerError.finishFailed(Self.stringFromBuffer(errBuf))
        }
        defer { keytao_speech_string_free(cStr) }
        return String(cString: cStr)
    }

    func cancelSession() {
        lock.lock()
        let currentHandle = handle
        let currentBox = activeCallbackBox
        sessionActive = false
        activeCallbackBox = nil
        lock.unlock()

        currentBox?.clear()
        if let currentHandle {
            keytao_speech_cancel(currentHandle)
        }
    }

    func close() {
        lock.lock()
        lifecycleGeneration &+= 1
        let currentHandle = handle
        let currentBox = activeCallbackBox
        handle = nil
        currentPath = nil
        sessionActive = false
        activeCallbackBox = nil
        lock.unlock()

        currentBox?.clear()
        if let currentHandle {
            keytao_speech_close(currentHandle)
        }
    }

    private static func stringFromBuffer(_ buffer: [CChar]) -> String {
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }
}
