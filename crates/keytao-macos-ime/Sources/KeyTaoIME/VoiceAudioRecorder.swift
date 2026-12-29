import AudioToolbox
import CoreAudio
import Foundation

/// Reason an active `VoiceAudioRecorder` session terminated on its own.
enum VoiceRecorderEndReason: Equatable {
    case deviceChanged(hasInputDevice: Bool)
    case error(hasInputDevice: Bool)
    case noDataTimeout(hasInputDevice: Bool)
}

/// Recording seam used by `VoiceDictationCoordinator` so tests can drive
/// audio capture without touching the system microphone.
protocol VoiceAudioCapturing: AnyObject {
    func hasDefaultInputDevice() -> Bool
    func start(
        token: UInt64,
        now: TimeInterval,
        onAudio: @escaping (_ token: UInt64, _ samples: UnsafeBufferPointer<Int16>, _ level: Float) -> Void,
        onEnded: @escaping (_ token: UInt64, _ reason: VoiceRecorderEndReason) -> Void,
        completion: @escaping (_ token: UInt64, _ result: VoiceAudioRecorder.StartResult) -> Void
    )
    func tick(now: TimeInterval)
    func stop(waitUntilDisposed: Bool)
}

/// Low-level AudioQueue session handle so `VoiceAudioRecorder` can be tested
/// deterministically against fake status codes, stopped queues, and device changes.
protocol AudioQueueSessionHandle: AnyObject {
    func start() -> OSStatus
    func stopAndDispose()
}

/// Low-level AudioQueue + CoreAudio factory seam.
protocol AudioQueueDriver: AnyObject {
    func hasDefaultInputDevice() -> Bool
    func createInputQueue(
        format: AudioStreamBasicDescription,
        bufferByteSize: UInt32,
        bufferCount: Int,
        onBuffer: @escaping (_ samples: UnsafeBufferPointer<Int16>) -> Void,
        onEnqueueError: @escaping (_ status: OSStatus) -> Void,
        onQueueStopped: @escaping () -> Void,
        onDefaultDeviceChanged: @escaping () -> Void
    ) -> (handle: AudioQueueSessionHandle?, status: OSStatus)
}

/// Production AudioQueue driver backed by macOS `AudioToolbox` and `CoreAudio`.
///
/// AudioQueue converts from any hardware default input format (including Bluetooth
/// HFP transitions, multi-channel USB interfaces, and aggregate devices) into 16 kHz
/// mono 16-bit PCM, returns `OSStatus` error codes, and never throws Objective-C
/// exceptions.
final class SystemAudioQueueDriver: AudioQueueDriver {
    private let deviceListenerQueue = DispatchQueue(
        label: "ink.rea.keytao.voice.audio.device",
        qos: .userInitiated
    )

    func hasDefaultInputDevice() -> Bool {
        Self.queryDefaultInputDevice()
    }

    static func queryDefaultInputDevice() -> Bool {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else {
            return false
        }

        // Verify the device actually exposes at least one input channel.
        var streamAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &streamAddress, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            return false
        }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &streamAddress, 0, nil, &dataSize, raw) == noErr else {
            return false
        }
        let bufferList = UnsafeMutableAudioBufferListPointer(
            raw.assumingMemoryBound(to: AudioBufferList.self)
        )
        let totalChannels = bufferList.reduce(0) { $0 + Int($1.mNumberChannels) }
        return totalChannels > 0
    }

    func createInputQueue(
        format: AudioStreamBasicDescription,
        bufferByteSize: UInt32,
        bufferCount: Int,
        onBuffer: @escaping (_ samples: UnsafeBufferPointer<Int16>) -> Void,
        onEnqueueError: @escaping (_ status: OSStatus) -> Void,
        onQueueStopped: @escaping () -> Void,
        onDefaultDeviceChanged: @escaping () -> Void
    ) -> (handle: AudioQueueSessionHandle?, status: OSStatus) {
        let session = SystemAudioQueueSession(
            deviceListenerQueue: deviceListenerQueue,
            onBuffer: onBuffer,
            onEnqueueError: onEnqueueError,
            onQueueStopped: onQueueStopped,
            onDefaultDeviceChanged: onDefaultDeviceChanged
        )
        let status = session.setup(
            format: format,
            bufferByteSize: bufferByteSize,
            bufferCount: bufferCount
        )
        guard status == noErr else {
            session.stopAndDispose()
            return (nil, status)
        }
        return (session, noErr)
    }
}

private final class SystemAudioQueueSession: AudioQueueSessionHandle {
    private let lock = NSLock()
    private let deviceListenerQueue: DispatchQueue
    private let onBuffer: (UnsafeBufferPointer<Int16>) -> Void
    private let onEnqueueError: (OSStatus) -> Void
    private let onQueueStopped: () -> Void
    private let onDefaultDeviceChanged: () -> Void

    private var queue: AudioQueueRef?
    private var retainedContext: UnsafeMutableRawPointer?
    private var deviceListenerBlock: AudioObjectPropertyListenerBlock?
    private var stopped = false
    private var disposed = false

    init(
        deviceListenerQueue: DispatchQueue,
        onBuffer: @escaping (UnsafeBufferPointer<Int16>) -> Void,
        onEnqueueError: @escaping (OSStatus) -> Void,
        onQueueStopped: @escaping () -> Void,
        onDefaultDeviceChanged: @escaping () -> Void
    ) {
        self.deviceListenerQueue = deviceListenerQueue
        self.onBuffer = onBuffer
        self.onEnqueueError = onEnqueueError
        self.onQueueStopped = onQueueStopped
        self.onDefaultDeviceChanged = onDefaultDeviceChanged
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    func setup(
        format: AudioStreamBasicDescription,
        bufferByteSize: UInt32,
        bufferCount: Int
    ) -> OSStatus {
        var asbd = format
        var aq: AudioQueueRef?
        let userData = Unmanaged.passRetained(self).toOpaque()
        retainedContext = userData

        var status = AudioQueueNewInput(
            &asbd,
            Self.inputCallback,
            userData,
            nil,
            nil,
            0,
            &aq
        )
        guard status == noErr, let aq else {
            return status == noErr ? kAudio_ParamError : status
        }
        queue = aq

        status = AudioQueueAddPropertyListener(
            aq,
            kAudioQueueProperty_IsRunning,
            Self.isRunningCallback,
            userData
        )
        guard status == noErr else { return status }

        for _ in 0..<max(1, bufferCount) {
            var buffer: AudioQueueBufferRef?
            status = AudioQueueAllocateBuffer(aq, bufferByteSize, &buffer)
            guard status == noErr, let buffer else {
                return status == noErr ? kAudio_ParamError : status
            }
            status = AudioQueueEnqueueBuffer(aq, buffer, 0, nil)
            guard status == noErr else { return status }
        }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, !self.isStopped else { return }
            self.onDefaultDeviceChanged()
        }
        status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            deviceListenerQueue,
            block
        )
        guard status == noErr else { return status }
        deviceListenerBlock = block
        return noErr
    }

    func start() -> OSStatus {
        lock.lock()
        let aq = queue
        let alreadyStopped = stopped || disposed
        lock.unlock()
        guard !alreadyStopped, let aq else { return kAudio_ParamError }
        return AudioQueueStart(aq, nil)
    }

    func stopAndDispose() {
        lock.lock()
        guard !disposed else {
            lock.unlock()
            return
        }
        stopped = true
        disposed = true
        let aq = queue
        queue = nil
        let context = retainedContext
        retainedContext = nil
        let listenerBlock = deviceListenerBlock
        deviceListenerBlock = nil
        lock.unlock()

        if let listenerBlock {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultInputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                deviceListenerQueue,
                listenerBlock
            )
        }

        if let aq {
            if let context {
                AudioQueueRemovePropertyListener(
                    aq,
                    kAudioQueueProperty_IsRunning,
                    Self.isRunningCallback,
                    context
                )
            }
            // Synchronous stop and dispose guarantee no AudioQueue C callback can
            // execute after these calls return.
            _ = AudioQueueStop(aq, true)
            _ = AudioQueueDispose(aq, true)
        }

        if let context {
            Unmanaged<SystemAudioQueueSession>.fromOpaque(context).release()
        }
    }

    private static let inputCallback: AudioQueueInputCallback = {
        userData, inAQ, inBuffer, _, _, _ in
        guard let userData else { return }
        let session = Unmanaged<SystemAudioQueueSession>.fromOpaque(userData).takeUnretainedValue()
        guard !session.isStopped else { return }

        let byteCount = Int(inBuffer.pointee.mAudioDataByteSize)
        let sampleCount = byteCount / MemoryLayout<Int16>.size
        if sampleCount > 0 {
            let ptr = inBuffer.pointee.mAudioData.assumingMemoryBound(to: Int16.self)
            session.onBuffer(UnsafeBufferPointer(start: ptr, count: sampleCount))
        }

        guard !session.isStopped else { return }
        let status = AudioQueueEnqueueBuffer(inAQ, inBuffer, 0, nil)
        if status != noErr && !session.isStopped {
            session.onEnqueueError(status)
        }
    }

    private static let isRunningCallback: AudioQueuePropertyListenerProc = {
        userData, inAQ, inID in
        guard let userData, inID == kAudioQueueProperty_IsRunning else { return }
        let session = Unmanaged<SystemAudioQueueSession>.fromOpaque(userData).takeUnretainedValue()
        guard !session.isStopped else { return }

        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioQueueGetProperty(inAQ, kAudioQueueProperty_IsRunning, &running, &size)
        if status != noErr || running == 0 {
            session.onQueueStopped()
        }
    }
}

/// Captures 16 kHz mono 16-bit PCM audio from the system default microphone
/// using `AudioQueueNewInput` (50 ms buffers).
///
/// - Any non-zero `OSStatus`, unexpectedly stopped queue, or 1 s without a buffer
///   ends recording immediately and reports the error with the recording token.
/// - Default input device changes end recording as a pause (no restart).
/// - `stop()` is synchronous for "no more samples arrive" and retains `self`
///   strongly until the AudioQueue is stopped and disposed.
final class VoiceAudioRecorder: VoiceAudioCapturing {
    enum StartResult: Equatable {
        case started
        case noMicrophone
        case failed
    }

    static let targetSampleRate: Double = 16_000
    static let bufferDurationSeconds: Double = 0.05
    static let framesPerBuffer: UInt32 = 800
    static let bytesPerBuffer: UInt32 = framesPerBuffer * UInt32(MemoryLayout<Int16>.size)
    static let bufferCount: Int = 4
    static let noBufferTimeoutSeconds: TimeInterval = 1.0

    static var targetASBD: AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: targetSampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )
    }

    typealias AudioHandler = (_ token: UInt64, _ samples: UnsafeBufferPointer<Int16>, _ level: Float) -> Void
    typealias EndedHandler = (_ token: UInt64, _ reason: VoiceRecorderEndReason) -> Void
    typealias CompletionHandler = (_ token: UInt64, _ result: StartResult) -> Void

    private static let queueKey = DispatchSpecificKey<UInt8>()

    private let driver: AudioQueueDriver
    private let clock: () -> TimeInterval
    private let dispatchCallback: (@escaping () -> Void) -> Void
    private let queue: DispatchQueue

    private let stateLock = NSLock()
    private let deliveryLock = NSLock()

    private var activeToken: UInt64 = 0
    private var isRecording = false
    private var lastBufferAt: TimeInterval = 0
    private var activeAudioHandler: AudioHandler?
    private var activeEndedHandler: EndedHandler?

    // Accessed only on `queue`.
    private var activeSession: AudioQueueSessionHandle?

    init(
        driver: AudioQueueDriver = SystemAudioQueueDriver(),
        clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        dispatchCallback: @escaping (@escaping () -> Void) -> Void = { block in
            DispatchQueue.main.async(execute: block)
        },
        queue: DispatchQueue? = nil
    ) {
        self.driver = driver
        self.clock = clock
        self.dispatchCallback = dispatchCallback
        let targetQueue = queue ?? DispatchQueue(label: "ink.rea.keytao.voice.audio", qos: .userInitiated)
        targetQueue.setSpecific(key: Self.queueKey, value: 1)
        self.queue = targetQueue
    }

    deinit {
        stateLock.lock()
        activeToken &+= 1
        isRecording = false
        activeAudioHandler = nil
        activeEndedHandler = nil
        stateLock.unlock()

        deliveryLock.lock()
        deliveryLock.unlock()

        // Any pending `queue.async` block held a strong reference to `self` and
        // has already finished before `deinit` runs. Dispose any remaining session
        // directly without creating a new strong reference to `self`.
        if let session = activeSession {
            activeSession = nil
            session.stopAndDispose()
        }
    }

    static func hasDefaultInputDevice() -> Bool {
        SystemAudioQueueDriver.queryDefaultInputDevice()
    }

    func hasDefaultInputDevice() -> Bool {
        driver.hasDefaultInputDevice()
    }

    /// Starts capturing audio on the audio queue and invokes `completion` via `dispatchCallback`.
    func start(
        token: UInt64,
        now: TimeInterval,
        onAudio: @escaping AudioHandler,
        onEnded: @escaping EndedHandler,
        completion: @escaping CompletionHandler
    ) {
        stateLock.lock()
        activeToken = token
        isRecording = true
        lastBufferAt = now
        activeAudioHandler = onAudio
        activeEndedHandler = onEnded
        stateLock.unlock()

        // Hold `self` strongly until setup (and any teardown on failure) finishes.
        queue.async { [self] in
            self.disposeSessionLocked()
            guard self.isCurrent(token) else { return }

            guard self.driver.hasDefaultInputDevice() else {
                self.invalidateIfCurrent(token)
                self.dispatchCallback { completion(token, .noMicrophone) }
                return
            }

            let created = self.driver.createInputQueue(
                format: Self.targetASBD,
                bufferByteSize: Self.bytesPerBuffer,
                bufferCount: Self.bufferCount,
                onBuffer: { [weak self] samples in
                    self?.handleIncomingSamples(token: token, samples: samples)
                },
                onEnqueueError: { [weak self] _ in
                    self?.handleSessionEnded(token: token, kind: .error)
                },
                onQueueStopped: { [weak self] in
                    self?.handleSessionEnded(token: token, kind: .error)
                },
                onDefaultDeviceChanged: { [weak self] in
                    self?.handleSessionEnded(token: token, kind: .deviceChanged)
                }
            )

            guard created.status == noErr, let session = created.handle else {
                let result: StartResult = self.driver.hasDefaultInputDevice() ? .failed : .noMicrophone
                self.invalidateIfCurrent(token)
                self.dispatchCallback { completion(token, result) }
                return
            }

            guard self.isCurrent(token) else {
                session.stopAndDispose()
                return
            }

            let startStatus = session.start()
            guard startStatus == noErr else {
                session.stopAndDispose()
                let result: StartResult = self.driver.hasDefaultInputDevice() ? .failed : .noMicrophone
                self.invalidateIfCurrent(token)
                self.dispatchCallback { completion(token, result) }
                return
            }

            guard self.isCurrent(token) else {
                session.stopAndDispose()
                return
            }

            self.activeSession = session
            self.stateLock.lock()
            if self.activeToken == token && self.isRecording {
                self.lastBufferAt = max(self.lastBufferAt, self.clock())
            }
            self.stateLock.unlock()

            self.dispatchCallback { completion(token, .started) }
        }
    }

    /// Checks the 1 s no-buffer watchdog. Any recording without audio data for 1 s
    /// is treated as a sound-source error and closed immediately.
    func tick(now: TimeInterval) {
        let timedOutToken: UInt64?
        stateLock.lock()
        if isRecording && now - lastBufferAt >= Self.noBufferTimeoutSeconds {
            timedOutToken = activeToken
        } else {
            timedOutToken = nil
        }
        stateLock.unlock()

        if let token = timedOutToken {
            handleSessionEnded(token: token, kind: .noDataTimeout)
        }
    }

    /// Synchronously guarantees no further samples are delivered after return,
    /// and retains `self` strongly until the AudioQueue is stopped and disposed.
    func stop(waitUntilDisposed: Bool = false) {
        stateLock.lock()
        activeToken &+= 1
        isRecording = false
        activeAudioHandler = nil
        activeEndedHandler = nil
        stateLock.unlock()

        // Wait for any in-flight `onAudio` delivery to finish before returning.
        deliveryLock.lock()
        deliveryLock.unlock()

        if waitUntilDisposed {
            if DispatchQueue.getSpecific(key: Self.queueKey) != nil {
                disposeSessionLocked()
            } else {
                queue.sync {
                    self.disposeSessionLocked()
                }
            }
        } else {
            // Retain `self` strongly until disposal finishes even if the caller drops its reference.
            queue.async {
                self.disposeSessionLocked()
            }
        }
    }

    static func computeLevel(_ samples: UnsafeBufferPointer<Int16>) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sumSq: Double = 0
        for sample in samples {
            let v = Double(sample) / 32768.0
            sumSq += v * v
        }
        let rms = sqrt(sumSq / Double(samples.count))
        // Same range as every other platform: -50 dB..-10 dB.
        return rms > 0 ? Float(min(max((20 * log10(rms) + 50) / 40, 0), 1)) : 0
    }

    // MARK: - Private

    private enum InternalEndKind {
        case deviceChanged
        case error
        case noDataTimeout
    }

    private func isCurrent(_ token: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isRecording && activeToken == token
    }

    private func invalidateIfCurrent(_ token: UInt64) {
        stateLock.lock()
        if isRecording && activeToken == token {
            activeToken &+= 1
            isRecording = false
            activeAudioHandler = nil
            activeEndedHandler = nil
        }
        stateLock.unlock()
    }

    private func handleIncomingSamples(token: UInt64, samples: UnsafeBufferPointer<Int16>) {
        guard !samples.isEmpty else { return }
        deliveryLock.lock()
        defer { deliveryLock.unlock() }

        let handler: AudioHandler?
        stateLock.lock()
        if isRecording && activeToken == token {
            lastBufferAt = max(lastBufferAt, clock())
            handler = activeAudioHandler
        } else {
            handler = nil
        }
        stateLock.unlock()

        guard let handler else { return }
        handler(token, samples, Self.computeLevel(samples))
    }

    private func handleSessionEnded(token: UInt64, kind: InternalEndKind) {
        let endedHandler: EndedHandler?
        stateLock.lock()
        if isRecording && activeToken == token {
            activeToken &+= 1
            isRecording = false
            activeAudioHandler = nil
            endedHandler = activeEndedHandler
            activeEndedHandler = nil
        } else {
            endedHandler = nil
        }
        stateLock.unlock()

        guard let endedHandler else { return }

        // Retain `self` strongly until the queue is disposed and callback dispatched.
        queue.async {
            self.disposeSessionLocked()
            let hasDevice = self.driver.hasDefaultInputDevice()
            let reason: VoiceRecorderEndReason
            switch kind {
            case .deviceChanged:
                reason = .deviceChanged(hasInputDevice: hasDevice)
            case .error:
                reason = .error(hasInputDevice: hasDevice)
            case .noDataTimeout:
                reason = .noDataTimeout(hasInputDevice: hasDevice)
            }
            self.dispatchCallback {
                endedHandler(token, reason)
            }
        }
    }

    private func disposeSessionLocked() {
        if let session = activeSession {
            activeSession = nil
            session.stopAndDispose()
        }
    }
}
