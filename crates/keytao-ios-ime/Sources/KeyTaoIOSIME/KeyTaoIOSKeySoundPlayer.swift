import Foundation
#if canImport(AVFoundation) && canImport(UIKit)
import AVFoundation
import UIKit
#endif

public enum KeyTaoKeySoundSlot: String, CaseIterable {
    case standard
    case delete
    case space
    case `return`
}

/// Low-latency custom keypress sound player for the iOS Keyboard Extension.
///
/// Design constraints for keyboard extensions:
/// - Only activates when `hasFullAccess` is granted, `keySoundEnabled` is true,
///   and a built-in sound pack or custom audio file exists under
///   `<AppGroupContainer>/keytao/key-sounds/`.
/// - Uses `AVAudioSession.Category.ambient` with `.mixWithOthers` and a 5 ms
///   preferred IO buffer duration so keypress audio stays tightly synchronized
///   with Taptic Engine haptics, respects the hardware silent switch, and never
///   interrupts background audio.
/// - Pre-warms `AVAudioSession`, `AVAudioEngine`, and the voice-pool
///   `AVAudioPlayerNode`s off the main thread in `viewWillAppear` so the first
///   keystroke has no cold-start delay, pauses without discarding decoded PCM
///   buffers in `viewDidDisappear`, and releases everything on memory warning
///   or idle reclamation.
final class KeyTaoIOSKeySoundPlayer {
    #if canImport(AVFoundation) && canImport(UIKit)
    private static let maxAudioFileBytes: Int = 2 * 1024 * 1024
    private static let maxDurationSeconds: Double = 1.5
    private static let maxDecodedPCMBytes: Int = 1024 * 1024
    private static let voicePoolSize: Int = 4
    private static let preferredIOBufferSeconds: TimeInterval = 0.005

    private struct SavedUpdateRequest {
        let userRoot: URL
        let enabled: Bool
        let profile: String
        let customStandard: String?
        let customDelete: String?
        let customSpace: String?
        let customReturn: String?
        let fullAccess: Bool
    }

    private let lock = NSLock()
    private let metaLock = NSLock()
    private let audioQueue = DispatchQueue(label: "ink.rea.keytao.ios.keysound", qos: .userInteractive)
    private var engine: AVAudioEngine?
    private var players: [AVAudioPlayerNode] = []
    private var nextVoiceIndex: Int = 0
    private var buffers: [KeyTaoKeySoundSlot: AVAudioPCMBuffer] = [:]
    private var loadedSignature: String?
    private var activeSignature: String?
    private var configuredSlots: Set<KeyTaoKeySoundSlot> = []
    private var isLoading: Bool = false
    private var keyboardVisible: Bool = false
    private var needsEngineRestart: Bool = false
    private var savedRequest: SavedUpdateRequest?
    private var configChangeObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?

    deinit {
        lock.lock()
        releaseLocked()
        lock.unlock()
    }
    #endif

    private static let builtinProfiles: Set<String> = [
        "system",
        "mechanical_blue",
        "mechanical_brown",
        "mahjong_thock",
        "typewriter",
        "waterdrop",
    ]
    private var systemSlots: Set<KeyTaoKeySoundSlot> = []

    static func sanitizeFilename(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed.count <= 128,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains(".."),
              !trimmed.hasPrefix(".") else {
            return nil
        }
        if trimmed == "system" {
            return "system"
        }
        if trimmed.hasPrefix("builtin:") {
            let parts = trimmed.dropFirst("builtin:".count).split(separator: ":").map(String.init)
            guard let prof = parts.first, builtinProfiles.contains(prof) else { return nil }
            if parts.count == 1 { return "builtin:\(prof)" }
            if parts.count == 2, KeyTaoKeySoundSlot(rawValue: parts[1]) != nil {
                return "builtin:\(prof):\(parts[1])"
            }
            return nil
        }
        return trimmed
    }

    private static func resolveSelection(_ selection: String, targetSlot: KeyTaoKeySoundSlot) -> String? {
        if selection == "system" {
            return nil
        }
        if selection.hasPrefix("builtin:") {
            let parts = selection.dropFirst("builtin:".count).split(separator: ":").map(String.init)
            guard let prof = parts.first, builtinProfiles.contains(prof) else { return nil }
            let srcSlot = (parts.count >= 2 ? KeyTaoKeySoundSlot(rawValue: parts[1]) : nil) ?? targetSlot
            return "builtin-\(prof)-\(srcSlot.rawValue).wav"
        }
        return selection
    }

    func update(userRoot: URL, config: KeyTaoIOSImeConfig, fullAccess: Bool) {
        #if canImport(AVFoundation) && canImport(UIKit)
        let request = SavedUpdateRequest(
            userRoot: userRoot,
            enabled: config.keySoundEnabled,
            profile: config.keySoundProfile,
            customStandard: config.keySoundCustomStandard,
            customDelete: config.keySoundCustomDelete,
            customSpace: config.keySoundCustomSpace,
            customReturn: config.keySoundCustomReturn,
            fullAccess: fullAccess
        )
        applyUpdateRequest(request)
        #endif
    }

    #if canImport(AVFoundation) && canImport(UIKit)
    private func applyUpdateRequest(_ request: SavedUpdateRequest) {
        guard request.fullAccess, request.enabled else {
            metaLock.lock()
            savedRequest = nil
            activeSignature = nil
            configuredSlots.removeAll()
            systemSlots.removeAll()
            isLoading = false
            metaLock.unlock()
            scheduleReleaseAsync()
            return
        }

        let soundsDir = request.userRoot.appendingPathComponent("key-sounds", isDirectory: true)
        let overrides: [KeyTaoKeySoundSlot: String?] = [
            .standard: Self.sanitizeFilename(request.customStandard),
            .delete: Self.sanitizeFilename(request.customDelete),
            .space: Self.sanitizeFilename(request.customSpace),
            .return: Self.sanitizeFilename(request.customReturn),
        ]
        var rawSlots: [(KeyTaoKeySoundSlot, String?)] = []
        var nextSystemSlots: Set<KeyTaoKeySoundSlot> = []
        for slot in KeyTaoKeySoundSlot.allCases {
            if let ov = overrides[slot] ?? nil {
                if let fname = Self.resolveSelection(ov, targetSlot: slot) {
                    rawSlots.append((slot, fname))
                } else {
                    nextSystemSlots.insert(slot)
                    rawSlots.append((slot, nil))
                }
            } else if request.profile == "custom" {
                if let stdOv = overrides[.standard] ?? nil,
                   let fname = Self.resolveSelection(stdOv, targetSlot: slot) {
                    rawSlots.append((slot, fname))
                } else {
                    nextSystemSlots.insert(slot)
                    rawSlots.append((slot, nil))
                }
            } else if request.profile != "system", Self.builtinProfiles.contains(request.profile) {
                rawSlots.append((slot, "builtin-\(request.profile)-\(slot.rawValue).wav"))
            } else {
                nextSystemSlots.insert(slot)
                rawSlots.append((slot, nil))
            }
        }
        var resolved: [KeyTaoKeySoundSlot: URL] = [:]
        var sigParts: [String] = [soundsDir.path]
        for (slot, name) in rawSlots {
            guard let name else {
                sigParts.append("\(slot.rawValue)=\(nextSystemSlots.contains(slot) ? "system" : "")")
                continue
            }
            let url = soundsDir.appendingPathComponent(name)
            var st = stat()
            guard stat(url.path, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG,
                  st.st_size >= 12,
                  st.st_size <= Self.maxAudioFileBytes else {
                sigParts.append("\(slot.rawValue)=")
                continue
            }
            resolved[slot] = url
            sigParts.append("\(slot.rawValue)=\(name):\(st.st_ino):\(st.st_size):\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec):\(st.st_ctimespec.tv_sec).\(st.st_ctimespec.tv_nsec)")
        }

        guard !resolved.isEmpty else {
            metaLock.lock()
            savedRequest = nil
            activeSignature = nil
            configuredSlots.removeAll()
            systemSlots.removeAll()
            isLoading = false
            metaLock.unlock()
            scheduleReleaseAsync()
            return
        }

        let signature = sigParts.joined(separator: "|")
        metaLock.lock()
        savedRequest = request
        let alreadyActive = (activeSignature == signature)
        let alreadyLoading = isLoading
        if !alreadyActive {
            activeSignature = signature
            configuredSlots = Set(resolved.keys)
            systemSlots = nextSystemSlots
            isLoading = true
        }
        metaLock.unlock()

        if alreadyActive {
            if alreadyLoading {
                return
            }
            if lock.try() {
                let hasEngine = (loadedSignature == signature && engine != nil)
                lock.unlock()
                if hasEngine { return }
                metaLock.lock()
                isLoading = true
                metaLock.unlock()
            } else {
                return
            }
        }

        let capturedResolved = resolved
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.metaLock.lock()
            let stillCurrent = (self.activeSignature == signature)
            self.metaLock.unlock()
            guard stillCurrent else { return }

            var decoded: [KeyTaoKeySoundSlot: AVAudioPCMBuffer] = [:]
            var cachedByPath: [String: AVAudioPCMBuffer] = [:]
            var commonFormat: AVAudioFormat?

            for (slot, url) in capturedResolved {
                let path = url.path
                if let existing = cachedByPath[path] {
                    decoded[slot] = existing
                    continue
                }
                guard let buffer = Self.decodeBoundedBuffer(url: url, targetFormat: commonFormat) else {
                    continue
                }
                if commonFormat == nil {
                    commonFormat = buffer.format
                }
                cachedByPath[path] = buffer
                decoded[slot] = buffer
            }

            guard !decoded.isEmpty, let format = commonFormat else {
                self.lock.lock()
                self.metaLock.lock()
                let stillSame = (self.activeSignature == signature)
                if stillSame {
                    self.activeSignature = nil
                    self.configuredSlots.removeAll()
                    self.isLoading = false
                }
                self.metaLock.unlock()
                if stillSame {
                    self.releaseLocked()
                }
                self.lock.unlock()
                return
            }

            let newEngine = AVAudioEngine()
            var newPlayers: [AVAudioPlayerNode] = []
            for _ in 0..<Self.voicePoolSize {
                let node = AVAudioPlayerNode()
                newEngine.attach(node)
                newEngine.connect(node, to: newEngine.mainMixerNode, format: format)
                newPlayers.append(node)
            }
            newEngine.prepare()

            self.lock.lock()
            self.metaLock.lock()
            let currentAfterDecode = (self.activeSignature == signature)
            let shouldWarm = self.keyboardVisible
            if currentAfterDecode {
                self.isLoading = false
                self.configuredSlots = Set(decoded.keys)
            }
            self.metaLock.unlock()
            guard currentAfterDecode else {
                self.lock.unlock()
                return
            }
            self.releaseLocked()
            self.engine = newEngine
            self.players = newPlayers
            self.buffers = decoded
            self.loadedSignature = signature
            self.nextVoiceIndex = 0
            self.needsEngineRestart = false
            self.installObserversLocked(for: newEngine)
            if shouldWarm {
                self.warmUpLocked()
            }
            self.lock.unlock()
        }
    }
    #endif

    func warmUp() {
        #if canImport(AVFoundation) && canImport(UIKit)
        metaLock.lock()
        keyboardVisible = true
        let req = savedRequest
        let hasActive = (activeSignature != nil)
        let loading = isLoading
        metaLock.unlock()

        if !hasActive, !loading, let req {
            applyUpdateRequest(req)
            return
        }
        guard hasActive else { return }
        scheduleWarmUpAsync()
        #endif
    }

    func pause() {
        #if canImport(AVFoundation) && canImport(UIKit)
        metaLock.lock()
        keyboardVisible = false
        let hasActive = (activeSignature != nil)
        metaLock.unlock()
        guard hasActive else { return }
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            self.metaLock.lock()
            let shouldPause = !self.keyboardVisible
            self.metaLock.unlock()
            guard shouldPause, let engine = self.engine else { return }
            for player in self.players {
                player.stop()
            }
            engine.pause()
            try? AVAudioSession.sharedInstance().setActive(false, options: [])
        }
        #endif
    }

    func play(slot: KeyTaoKeySoundSlot, volume: Float) -> Bool {
        #if canImport(AVFoundation) && canImport(UIKit)
        metaLock.lock()
        let sig = activeSignature
        let isSystem = systemSlots.contains(slot)
        let hasSlot = configuredSlots.contains(slot) || configuredSlots.contains(.standard)
        metaLock.unlock()

        guard let sig, !isSystem, hasSlot else {
            return false
        }
        let clamped = max(0, min(1, volume))
        if clamped <= 0 {
            return true
        }

        // Fast non-blocking main-thread path when engine is already loaded & running.
        if lock.try() {
            if loadedSignature == sig,
               let engine,
               engine.isRunning,
               !needsEngineRestart,
               !players.isEmpty,
               let buffer = buffers[slot] ?? buffers[.standard] {
                let player = players[nextVoiceIndex % players.count]
                nextVoiceIndex = (nextVoiceIndex + 1) % players.count
                player.volume = clamped
                player.scheduleBuffer(buffer, at: nil, options: .interrupts, completionHandler: nil)
                if !player.isPlaying {
                    player.play()
                }
                lock.unlock()
                return true
            }
            lock.unlock()
        }

        // Never block the main thread on WAV decoding, AVAudioSession, or AVAudioEngine.start():
        // enqueue onto the serial audioQueue right behind any in-flight update/warmUp.
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            self.metaLock.lock()
            let stillActive = (self.activeSignature == sig)
            self.metaLock.unlock()
            guard stillActive,
                  self.loadedSignature == sig,
                  let engine = self.engine,
                  !self.players.isEmpty,
                  let buffer = self.buffers[slot] ?? self.buffers[.standard] else {
                return
            }
            if !engine.isRunning || self.needsEngineRestart {
                self.warmUpLocked()
                guard engine.isRunning else { return }
            }
            let player = self.players[self.nextVoiceIndex % self.players.count]
            self.nextVoiceIndex = (self.nextVoiceIndex + 1) % self.players.count
            player.volume = clamped
            player.scheduleBuffer(buffer, at: nil, options: .interrupts, completionHandler: nil)
            if !player.isPlaying {
                player.play()
            }
        }
        return true
        #else
        return false
        #endif
    }

    func release() {
        #if canImport(AVFoundation) && canImport(UIKit)
        metaLock.lock()
        activeSignature = nil
        configuredSlots.removeAll()
        isLoading = false
        metaLock.unlock()
        if lock.try() {
            releaseLocked()
            lock.unlock()
        } else {
            scheduleReleaseAsync()
        }
        #endif
    }

    #if canImport(AVFoundation) && canImport(UIKit)
    private func scheduleReleaseAsync() {
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.metaLock.lock()
            let shouldKeep = (self.activeSignature != nil)
            self.metaLock.unlock()
            if !shouldKeep {
                self.releaseLocked()
            }
            self.lock.unlock()
        }
    }

    private func warmUpLocked() {
        guard let engine = self.engine, !self.players.isEmpty else {
            return
        }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.ambient, options: [.mixWithOthers])
            try? session.setPreferredIOBufferDuration(Self.preferredIOBufferSeconds)
            try session.setActive(true)
        } catch {
            return
        }
        if !engine.isRunning || self.needsEngineRestart {
            if self.needsEngineRestart {
                engine.prepare()
            }
            do {
                try engine.start()
                self.needsEngineRestart = false
            } catch {
                return
            }
        }
        for player in self.players {
            if !player.isPlaying {
                player.play()
            }
        }
    }

    private func scheduleWarmUpAsync() {
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            self.metaLock.lock()
            let visible = self.keyboardVisible
            self.metaLock.unlock()
            guard visible else { return }
            self.warmUpLocked()
        }
    }

    private func installObserversLocked(for audioEngine: AVAudioEngine) {
        removeObserversLocked()
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.lock.lock()
            self.needsEngineRestart = true
            self.lock.unlock()
            self.metaLock.lock()
            let visible = self.keyboardVisible
            self.metaLock.unlock()
            if visible {
                self.scheduleWarmUpAsync()
            }
        }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] notification in
            guard let self,
                  let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: rawType) else {
                return
            }
            switch type {
            case .began:
                self.lock.lock()
                self.needsEngineRestart = true
                for player in self.players {
                    player.stop()
                }
                self.engine?.pause()
                self.lock.unlock()
            case .ended:
                self.lock.lock()
                self.needsEngineRestart = true
                self.lock.unlock()
                self.metaLock.lock()
                let visible = self.keyboardVisible
                self.metaLock.unlock()
                if visible {
                    self.scheduleWarmUpAsync()
                }
            @unknown default:
                break
            }
        }
    }

    private func removeObserversLocked() {
        if let observer = configChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            configChangeObserver = nil
        }
        if let observer = interruptionObserver {
            NotificationCenter.default.removeObserver(observer)
            interruptionObserver = nil
        }
    }

    private func releaseLocked() {
        removeObserversLocked()
        for player in players {
            player.stop()
        }
        engine?.stop()
        engine = nil
        players.removeAll()
        buffers.removeAll()
        loadedSignature = nil
        nextVoiceIndex = 0
        needsEngineRestart = false
    }

    private static func decodeBoundedBuffer(url: URL, targetFormat: AVAudioFormat?) -> AVAudioPCMBuffer? {
        guard let file = try? AVAudioFile(forReading: url) else {
            return nil
        }
        let fileFormat = file.processingFormat
        let sampleRate = max(8000.0, fileFormat.sampleRate)
        let channels = max(1, Int(fileFormat.channelCount))
        let maxFramesByTime = AVAudioFrameCount(sampleRate * maxDurationSeconds)
        let bytesPerFrame = max(4, channels * 4)
        let maxFramesByMem = AVAudioFrameCount(maxDecodedPCMBytes / bytesPerFrame)
        let fileFrames = file.length > 0 ? AVAudioFrameCount(min(Int64(UInt32.max), file.length)) : 0
        let framesToRead = min(fileFrames, min(maxFramesByTime, maxFramesByMem))
        guard framesToRead > 0,
              let rawBuffer = AVAudioPCMBuffer(pcmFormat: fileFormat, frameCapacity: framesToRead) else {
            return nil
        }
        do {
            try file.read(into: rawBuffer, frameCount: framesToRead)
        } catch {
            return nil
        }
        guard rawBuffer.frameLength > 0 else {
            return nil
        }
        guard let targetFormat, !fileFormat.isEqual(targetFormat) else {
            return rawBuffer
        }
        guard let converter = AVAudioConverter(from: fileFormat, to: targetFormat) else {
            return nil
        }
        let ratio = targetFormat.sampleRate / sampleRate
        let outCapacity = AVAudioFrameCount(ceil(Double(rawBuffer.frameLength) * ratio)) + 16
        guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else {
            return nil
        }
        var consumed = false
        var convError: NSError?
        converter.convert(to: converted, error: &convError) { _, outStatus in
            if consumed {
                outStatus.pointee = .endOfStream
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return rawBuffer
        }
        if convError != nil || converted.frameLength == 0 {
            return nil
        }
        return converted
    }
    #endif
}
