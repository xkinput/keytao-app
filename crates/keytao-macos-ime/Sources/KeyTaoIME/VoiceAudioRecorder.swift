import AVFoundation
import CoreAudio
import Foundation

/// Captures 16 kHz mono 16-bit PCM audio from the system default microphone
/// using a single `AVAudioEngine` and `AVAudioConverter`.
///
/// The engine is created only when `start` is called and is stopped, reset,
/// and deallocated immediately on `stop` so the macOS orange microphone
/// indicator disappears as soon as listening ends.
///
/// Audio tap callbacks run on the real-time audio thread and never touch
/// AppKit or main-thread objects; they only convert buffers and invoke the
/// thread-safe `onAudio` handler.
final class VoiceAudioRecorder {
    enum StartResult: Equatable {
        case started
        case noMicrophone
        case failed
    }

    typealias AudioHandler = (UnsafeBufferPointer<Int16>, Float) -> Void
    typealias DeviceEndedHandler = (_ hasInputDevice: Bool) -> Void

    private static let targetSampleRate: Double = 16_000
    private static let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: targetSampleRate,
        channels: 1,
        interleaved: true
    )!

    private let queue = DispatchQueue(label: "ink.rea.keytao.voice.audio", qos: .userInitiated)
    private let stateLock = NSLock()
    private var activeToken: UInt64 = 0
    private var engine: AVAudioEngine?
    private var configObserver: NSObjectProtocol?
    private var currentAudioHandler: AudioHandler?
    private var currentDeviceEndedHandler: DeviceEndedHandler?

    deinit {
        stop()
    }

    /// Queries CoreAudio for whether a usable default input device exists.
    static func hasDefaultInputDevice() -> Bool {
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
        let bufferList = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        let totalChannels = bufferList.reduce(0) { $0 + Int($1.mNumberChannels) }
        return totalChannels > 0
    }

    /// Starts capturing audio asynchronously on the audio queue and invokes `completion` on `.main`.
    func start(
        onAudio: @escaping AudioHandler,
        onDeviceEnded: @escaping DeviceEndedHandler,
        completion: @escaping (StartResult) -> Void
    ) {
        let token = nextToken()
        queue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion(.failed) }
                return
            }
            guard self.isCurrent(token) else { return }
            self.teardownEngineLocked()
            self.currentAudioHandler = onAudio
            self.currentDeviceEndedHandler = onDeviceEnded

            let result = self.startEngineLocked(token: token, onAudio: onAudio)
            if result != .started {
                self.currentAudioHandler = nil
                self.currentDeviceEndedHandler = nil
            }
            DispatchQueue.main.async {
                guard self.isCurrent(token) else { return }
                completion(result)
            }
        }
    }

    /// Stops capturing and releases the `AVAudioEngine` completely.
    func stop() {
        _ = nextToken()
        queue.async { [weak self] in
            guard let self else { return }
            self.teardownEngineLocked()
            self.currentAudioHandler = nil
            self.currentDeviceEndedHandler = nil
        }
    }

    // MARK: - Private (audio queue)

    private func nextToken() -> UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        activeToken &+= 1
        return activeToken
    }

    private func isCurrent(_ token: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return activeToken == token
    }

    private func startEngineLocked(token: UInt64, onAudio: @escaping AudioHandler) -> StartResult {
        guard Self.hasDefaultInputDevice() else {
            return .noMicrophone
        }
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let inputFormat = inputNode.inputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            engine.reset()
            return .noMicrophone
        }
        guard let converter = AVAudioConverter(from: inputFormat, to: Self.targetFormat) else {
            engine.reset()
            return .failed
        }

        let targetFormat = Self.targetFormat
        let ratio = Self.targetSampleRate / inputFormat.sampleRate

        // Capture only immutable/Sendable values in the real-time audio tap block.
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            guard let self, self.isCurrent(token) else { return }
            Self.convertAndForward(
                buffer: buffer,
                converter: converter,
                targetFormat: targetFormat,
                sampleRateRatio: ratio,
                onAudio: onAudio
            )
        }

        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            self?.handleConfigurationChange(token: token)
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            NotificationCenter.default.removeObserver(observer)
            inputNode.removeTap(onBus: 0)
            engine.stop()
            engine.reset()
            return Self.hasDefaultInputDevice() ? .failed : .noMicrophone
        }

        self.engine = engine
        self.configObserver = observer
        return .started
    }

    private func teardownEngineLocked() {
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            engine.reset()
            self.engine = nil
        }
    }

    private func handleConfigurationChange(token: UInt64) {
        queue.async { [weak self] in
            guard let self, self.isCurrent(token),
                  let onAudio = self.currentAudioHandler,
                  let onDeviceEnded = self.currentDeviceEndedHandler else { return }
            self.teardownEngineLocked()

            // Try to continue seamlessly with the newly selected default input device.
            let restart = self.startEngineLocked(token: token, onAudio: onAudio)
            guard restart != .started else { return }

            // Otherwise release audio and let the active engine finish like a pause
            // (or show NoMicrophone when no input device remains).
            let hasDevice = restart != .noMicrophone && Self.hasDefaultInputDevice()
            self.currentAudioHandler = nil
            self.currentDeviceEndedHandler = nil
            onDeviceEnded(hasDevice)
        }
    }

    private static func convertAndForward(
        buffer: AVAudioPCMBuffer,
        converter: AVAudioConverter,
        targetFormat: AVAudioFormat,
        sampleRateRatio: Double,
        onAudio: AudioHandler
    ) {
        let inputFrames = buffer.frameLength
        guard inputFrames > 0 else { return }

        if buffer.format.commonFormat == .pcmFormatInt16
            && buffer.format.sampleRate == targetSampleRate
            && buffer.format.channelCount == 1,
           let channelData = buffer.int16ChannelData {
            let count = Int(inputFrames)
            let ptr = UnsafeBufferPointer(start: channelData[0], count: count)
            onAudio(ptr, computeLevel(ptr))
            return
        }

        let estimatedOut = AVAudioFrameCount(ceil(Double(inputFrames) * sampleRateRatio)) + 64
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: max(estimatedOut, 256)) else {
            return
        }

        var fed = false
        var error: NSError?
        let status = converter.convert(to: outBuffer, error: &error) { _, outStatus in
            if fed {
                outStatus.pointee = .noDataNow
                return nil
            }
            fed = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard error == nil,
              status == .haveData || status == .inputRanDry,
              outBuffer.frameLength > 0,
              let channelData = outBuffer.int16ChannelData else {
            return
        }
        let count = Int(outBuffer.frameLength)
        let ptr = UnsafeBufferPointer(start: channelData[0], count: count)
        onAudio(ptr, computeLevel(ptr))
    }

    static func computeLevel(_ samples: UnsafeBufferPointer<Int16>) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sumSq: Double = 0
        for sample in samples {
            let v = Double(sample) / 32768.0
            sumSq += v * v
        }
        let rms = sqrt(sumSq / Double(samples.count))
        let scaled = Float(rms * 4.5)
        return min(max(scaled, 0), 1)
    }
}
