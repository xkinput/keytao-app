import Foundation
#if canImport(UIKit)
import UIKit
import ObjectiveC
#endif

// MARK: - Installed Speech Model & Settings

struct KeyTaoVoiceInstalledModel: Equatable, Decodable {
    let path: String
    let version: String

    static func decode(json: String?) -> KeyTaoVoiceInstalledModel? {
        guard let json, let data = json.data(using: .utf8),
              let model = try? JSONDecoder().decode(KeyTaoVoiceInstalledModel.self, from: data),
              !model.path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !model.version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return model
    }
}

enum KeyTaoVoiceSettings {
    /// Reads `voiceInputEnabled` from the App Group `UserDefaults`. Missing means on.
    static func isEnabled(in defaults: UserDefaults?) -> Bool {
        guard let defaults else { return true }
        guard defaults.object(forKey: KeyTaoVoiceConstants.enabledKey) != nil else {
            return true
        }
        return defaults.bool(forKey: KeyTaoVoiceConstants.enabledKey)
    }
}

enum KeyTaoVoiceDisplayPhase: Equatable {
    case idle
    case listening
    case converting

    var logName: String {
        switch self {
        case .idle: return "idle"
        case .listening: return "listening"
        case .converting: return "converting"
        }
    }
}

enum KeyTaoVoiceLeaveEvent: String, Equatable {
    case viewWillDisappear = "view_will_disappear"
    case hostWillResignActive = "host_will_resign_active"
    case hostDidEnterBackground = "host_did_enter_background"
}

struct KeyTaoVoiceLeaveResult: Equatable {
    let event: KeyTaoVoiceLeaveEvent
    let hadMarkedText: Bool
    let committed: Bool
    let phaseBefore: KeyTaoVoiceDisplayPhase
}

enum KeyTaoVoiceReturnFieldStatus: String, Equatable {
    case same = "same"
    case other = "other"
    case none = "none"
}

struct KeyTaoVoiceAppearResult: Equatable {
    let summary: KeyTaoVoiceSyncSummary?
    let fieldStatus: KeyTaoVoiceReturnFieldStatus
    let statePhase: KeyTaoVoicePhase?
}

/// Complete conditions table for whether voice input is offered on the space key.
struct KeyTaoVoiceOfferInputs: Equatable {
    var switchEnabled: Bool
    var modelInstalled: Bool
    var hasFullAccess: Bool
    var hasAppGroup: Bool
    var hasComposition: Bool
    var searchActive: Bool
    var spaceHasConfiguredLongPress: Bool
    var isSecureField: Bool
    var isNumberOrPhonePad: Bool

    var featureAvailable: Bool {
        switchEnabled && modelInstalled && hasFullAccess && hasAppGroup
    }

    var fieldAllowsVoice: Bool {
        !searchActive && !isSecureField && !isNumberOrPhonePad
    }

    var isOffered: Bool {
        featureAvailable
            && fieldAllowsVoice
            && !hasComposition
            && !spaceHasConfiguredLongPress
    }
}

// MARK: - Store & Text Proxy Abstractions

protocol KeyTaoVoiceStoreAccess: AnyObject {
    func readState() -> KeyTaoVoiceState?
    func readCommand() -> KeyTaoVoiceCommand?
    func writeCommand(_ command: KeyTaoVoiceCommand) throws
    func readBinding() -> KeyTaoVoiceBinding?
    func writeBinding(_ binding: KeyTaoVoiceBinding) throws
    func removeBinding()
    func nextSeededCommandSeq() -> UInt64
    func claimCommit(dictationId: String, now: Double) -> Bool
    func isCommitted(dictationId: String) -> Bool
    func readLiveLevel(dictationId: String, now: Double) -> (level: Float, timestamp: Double)?
    func resetLiveLevelReader()
}

extension KeyTaoVoiceStoreAccess {
    func readLiveLevel(dictationId: String, now: Double) -> (level: Float, timestamp: Double)? {
        nil
    }

    func resetLiveLevelReader() {}
}

extension KeyTaoVoiceStore: KeyTaoVoiceStoreAccess {}

protocol KeyTaoVoiceTextProxy: AnyObject {
    func setMarkedText(_ markedText: String, selectedRange: NSRange)
    func unmarkText()
    func insertText(_ text: String)
}

// MARK: - In-Process Instance Lease & Document Ownership

enum KeyTaoVoiceDocumentOwnership: Equatable {
    case allowed
    case otherField
    case jumpWindowExpired
}

/// Coordinates which keyboard controller instance in the current process is allowed
/// to mutate the text proxy, and tracks `documentIdentifier` ownership across
/// instances for both no-jump and post-jump dictations.
final class KeyTaoVoiceLeaseCoordinator {
    static let shared = KeyTaoVoiceLeaseCoordinator()
    static let jumpTakeoverWindowSeconds: TimeInterval = 60.0
    static let lateBindRebindWindowSeconds: TimeInterval = 0.5

    private struct DictationBinding {
        var boundDocument: UUID?
        var isBound: Bool
        var jumpRequestedAt: Double?
        var hasWrittenText: Bool
        var rebindWindowUntil: Double?
        var allowNilUpgrade: Bool
        var order: UInt64
    }

    private let lock = NSLock()
    private var activeId: String?
    private var bindings: [String: DictationBinding] = [:]
    private var nextOrder: UInt64 = 0

    init() {}

    func activate(instanceId: String) {
        lock.lock()
        activeId = instanceId
        lock.unlock()
    }

    func deactivate(instanceId: String) {
        lock.lock()
        if activeId == instanceId {
            activeId = nil
        }
        lock.unlock()
    }

    func isActive(instanceId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeId == instanceId
    }

    /// Binds a no-jump dictation immediately to the starting `documentIdentifier`.
    /// When started with `nil`, it adopts the first real identifier and allows
    /// rebinding within 0.5 s before any text is written.
    func bindNoJump(dictationId: String, documentId: UUID?, startedAt: Double = 0) {
        guard !dictationId.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        nextOrder &+= 1
        bindings[dictationId] = DictationBinding(
            boundDocument: documentId,
            isBound: true,
            jumpRequestedAt: nil,
            hasWrittenText: false,
            rebindWindowUntil: documentId == nil ? startedAt + Self.lateBindRebindWindowSeconds : nil,
            allowNilUpgrade: documentId == nil,
            order: nextOrder
        )
        pruneLocked()
    }

    /// Marks a jump-based dictation as unbound until the first eligible text field
    /// takes it over within 60 s.
    func registerJump(dictationId: String, requestedAt: Double) {
        guard !dictationId.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        nextOrder &+= 1
        bindings[dictationId] = DictationBinding(
            boundDocument: nil,
            isBound: false,
            jumpRequestedAt: requestedAt,
            hasWrittenText: false,
            rebindWindowUntil: nil,
            allowNilUpgrade: true,
            order: nextOrder
        )
        pruneLocked()
    }

    func markTextWritten(dictationId: String) {
        guard !dictationId.isEmpty else { return }
        lock.lock()
        if var entry = bindings[dictationId] {
            entry.hasWrittenText = true
            bindings[dictationId] = entry
        }
        lock.unlock()
    }

    func boundDocument(for dictationId: String) -> (isBound: Bool, document: UUID?)? {
        guard !dictationId.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard let entry = bindings[dictationId] else { return nil }
        return (entry.isBound, entry.boundDocument)
    }

    /// Reconciles a live `documentIdentifier` change for `dictationId`.
    /// Returns `true` if the dictation stays valid (same field, nil upgraded to
    /// first real id, or rebound within 0.5 s before text was written), or `false`
    /// if the dictation now belongs to a different field and must be cancelled.
    func reconcileFieldChange(
        dictationId: String,
        newDocument: UUID?,
        now: Double,
        onBind: ((KeyTaoVoiceBinding) -> Void)? = nil
    ) -> Bool {
        guard !dictationId.isEmpty else { return true }
        var updatedBinding: KeyTaoVoiceBinding? = nil
        let staysValid: Bool = {
            lock.lock()
            defer { lock.unlock() }
            guard var entry = bindings[dictationId], entry.isBound else {
                return true
            }
            if entry.boundDocument == newDocument {
                return true
            }
            if entry.allowNilUpgrade, entry.boundDocument == nil, let realDocument = newDocument {
                entry.boundDocument = realDocument
                bindings[dictationId] = entry
                updatedBinding = KeyTaoVoiceBinding(
                    dictationId: dictationId,
                    document: realDocument.uuidString,
                    writtenAt: now
                )
                return true
            }
            if let realDocument = newDocument,
               !entry.hasWrittenText,
               let until = entry.rebindWindowUntil,
               now <= until {
                entry.boundDocument = realDocument
                bindings[dictationId] = entry
                updatedBinding = KeyTaoVoiceBinding(
                    dictationId: dictationId,
                    document: realDocument.uuidString,
                    writtenAt: now
                )
                return true
            }
            return false
        }()
        if let updatedBinding {
            onBind?(updatedBinding)
        }
        return staysValid
    }

    /// Evaluates or establishes document ownership for `dictationId` in `currentDocument`.
    func checkOrBind(
        dictationId: String,
        currentDocument: UUID?,
        now: Double,
        appearedAt: Double? = nil,
        bindingLookup: () -> KeyTaoVoiceBinding? = { nil },
        commandLookup: () -> KeyTaoVoiceCommand?,
        onBind: (KeyTaoVoiceBinding) -> Void = { _ in }
    ) -> KeyTaoVoiceDocumentOwnership {
        guard !dictationId.isEmpty else { return .allowed }
        let rebindBase = appearedAt ?? now

        var existingBindingToPersist: KeyTaoVoiceBinding? = nil
        lock.lock()
        if var entry = bindings[dictationId] {
            var didUpdate = false
            let result = evaluateExistingLocked(
                &entry,
                currentDocument: currentDocument,
                now: now,
                rebindBase: rebindBase,
                didUpdateBinding: &didUpdate
            )
            bindings[dictationId] = entry
            if didUpdate {
                existingBindingToPersist = KeyTaoVoiceBinding(
                    dictationId: dictationId,
                    document: entry.boundDocument?.uuidString,
                    writtenAt: now
                )
            }
            lock.unlock()
            if let existingBindingToPersist {
                onBind(existingBindingToPersist)
            }
            return result
        }
        lock.unlock()

        // First time this process sees `dictationId`: check persisted `voice/binding.json` first.
        let diskBinding = bindingLookup()
        if let diskBinding, diskBinding.dictationId == dictationId {
            let recentJumpCommand: KeyTaoVoiceCommand? = {
                guard diskBinding.document == nil,
                      let command = commandLookup(),
                      command.dictationId == dictationId,
                      command.kind == .start,
                      !command.noJump,
                      (now - command.requestedAt) <= Self.jumpTakeoverWindowSeconds else {
                    return nil
                }
                return command
            }()
            var updatedBinding: KeyTaoVoiceBinding? = nil
            let result: KeyTaoVoiceDocumentOwnership = {
                lock.lock()
                defer { lock.unlock() }
                if var entry = bindings[dictationId] {
                    var didUpdate = false
                    let res = evaluateExistingLocked(
                        &entry,
                        currentDocument: currentDocument,
                        now: now,
                        rebindBase: rebindBase,
                        didUpdateBinding: &didUpdate
                    )
                    bindings[dictationId] = entry
                    if didUpdate {
                        updatedBinding = KeyTaoVoiceBinding(
                            dictationId: dictationId,
                            document: entry.boundDocument?.uuidString,
                            writtenAt: now
                        )
                    }
                    return res
                }

                if let jumpCommand = recentJumpCommand {
                    nextOrder &+= 1
                    bindings[dictationId] = DictationBinding(
                        boundDocument: currentDocument,
                        isBound: true,
                        jumpRequestedAt: jumpCommand.requestedAt,
                        hasWrittenText: false,
                        rebindWindowUntil: rebindBase + Self.lateBindRebindWindowSeconds,
                        allowNilUpgrade: true,
                        order: nextOrder
                    )
                    pruneLocked()
                    updatedBinding = KeyTaoVoiceBinding(
                        dictationId: dictationId,
                        document: currentDocument?.uuidString,
                        writtenAt: now
                    )
                    return .allowed
                }

                let currentDocString = currentDocument?.uuidString
                if diskBinding.document == currentDocString {
                    nextOrder &+= 1
                    bindings[dictationId] = DictationBinding(
                        boundDocument: currentDocument,
                        isBound: true,
                        jumpRequestedAt: nil,
                        hasWrittenText: false,
                        rebindWindowUntil: nil,
                        allowNilUpgrade: false,
                        order: nextOrder
                    )
                    pruneLocked()
                    return .allowed
                }

                let otherDoc = diskBinding.document.flatMap(UUID.init(uuidString:))
                nextOrder &+= 1
                bindings[dictationId] = DictationBinding(
                    boundDocument: otherDoc,
                    isBound: true,
                    jumpRequestedAt: nil,
                    hasWrittenText: true,
                    rebindWindowUntil: nil,
                    allowNilUpgrade: false,
                    order: nextOrder
                )
                pruneLocked()
                return .otherField
            }()
            if let updatedBinding {
                onBind(updatedBinding)
            }
            return result
        }

        // No binding on disk for this id: only a jump start command (`noJump == false`)
        // for this id within 60 s may bind; everything else is `.otherField`.
        let command = commandLookup()
        var bindingToPersist: KeyTaoVoiceBinding? = nil
        let result: KeyTaoVoiceDocumentOwnership = {
            lock.lock()
            defer { lock.unlock() }
            if var entry = bindings[dictationId] {
                var didUpdate = false
                let res = evaluateExistingLocked(
                    &entry,
                    currentDocument: currentDocument,
                    now: now,
                    rebindBase: rebindBase,
                    didUpdateBinding: &didUpdate
                )
                bindings[dictationId] = entry
                if didUpdate {
                    bindingToPersist = KeyTaoVoiceBinding(
                        dictationId: dictationId,
                        document: entry.boundDocument?.uuidString,
                        writtenAt: now
                    )
                }
                return res
            }

            if let command, command.dictationId == dictationId, command.kind == .start, !command.noJump {
                if (now - command.requestedAt) > Self.jumpTakeoverWindowSeconds {
                    nextOrder &+= 1
                    bindings[dictationId] = DictationBinding(
                        boundDocument: nil,
                        isBound: false,
                        jumpRequestedAt: command.requestedAt,
                        hasWrittenText: false,
                        rebindWindowUntil: nil,
                        allowNilUpgrade: false,
                        order: nextOrder
                    )
                    pruneLocked()
                    return .jumpWindowExpired
                }
                nextOrder &+= 1
                bindings[dictationId] = DictationBinding(
                    boundDocument: currentDocument,
                    isBound: true,
                    jumpRequestedAt: command.requestedAt,
                    hasWrittenText: false,
                    rebindWindowUntil: rebindBase + Self.lateBindRebindWindowSeconds,
                    allowNilUpgrade: true,
                    order: nextOrder
                )
                pruneLocked()
                bindingToPersist = KeyTaoVoiceBinding(
                    dictationId: dictationId,
                    document: currentDocument?.uuidString,
                    writtenAt: now
                )
                return .allowed
            }

            return .otherField
        }()
        if let bindingToPersist {
            onBind(bindingToPersist)
        }
        return result
    }

    private func evaluateExistingLocked(
        _ entry: inout DictationBinding,
        currentDocument: UUID?,
        now: Double,
        rebindBase: Double,
        didUpdateBinding: inout Bool
    ) -> KeyTaoVoiceDocumentOwnership {
        if entry.isBound {
            if entry.boundDocument == currentDocument {
                return .allowed
            }
            if entry.allowNilUpgrade, entry.boundDocument == nil, let realDocument = currentDocument {
                entry.boundDocument = realDocument
                didUpdateBinding = true
                return .allowed
            }
            if let realDocument = currentDocument,
               !entry.hasWrittenText,
               let until = entry.rebindWindowUntil,
               now <= until {
                entry.boundDocument = realDocument
                didUpdateBinding = true
                return .allowed
            }
            return .otherField
        }
        if let requestedAt = entry.jumpRequestedAt,
           (now - requestedAt) > Self.jumpTakeoverWindowSeconds {
            return .jumpWindowExpired
        }
        nextOrder &+= 1
        entry.boundDocument = currentDocument
        entry.isBound = true
        entry.hasWrittenText = false
        entry.rebindWindowUntil = rebindBase + Self.lateBindRebindWindowSeconds
        entry.allowNilUpgrade = true
        entry.order = nextOrder
        didUpdateBinding = true
        return .allowed
    }

    private func pruneLocked() {
        guard bindings.count > 128 else { return }
        let kept = bindings.sorted { $0.value.order > $1.value.order }.prefix(64)
        bindings = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
    }
}

// MARK: - Text Synchronizer

struct KeyTaoVoiceSyncSummary: Equatable {
    var didSetMarked: Bool = false
    var didCommit: Bool = false
    var didCancelClear: Bool = false
    var didRejectOtherField: Bool = false
    var didEndDeadSession: Bool = false
    var didEndMissedDictation: Bool = false
    var adoptedNewDictation: Bool = false
    var committedText: String? = nil
    var committedLength: Int = 0
    var markedLength: Int = 0
    var ignoredReason: String? = nil
}

/// Applies `KeyTaoVoiceState` updates to a `KeyTaoVoiceTextProxy` with live marked text,
/// `documentIdentifier` ownership, single-commit guarantees via `claimCommit`, seamless
/// adoption after keyboard recreation (replacing any residual marked text without doubling),
/// dead-App heartbeat recovery, and duplicate suppression across multiple live instances.
final class KeyTaoVoiceDictationSynchronizer {
    let instanceId: String
    private let store: KeyTaoVoiceStoreAccess
    private let lease: KeyTaoVoiceLeaseCoordinator
    private let nowProvider: () -> Double

    private(set) var activeDictationId: String?
    private(set) var lastAppliedSeq: UInt64 = 0
    private(set) var currentMarkedText: String?
    private(set) var hasMarkedInProxy: Bool = false
    private var seenAliveDictationIds: Set<String> = []

    init(
        instanceId: String,
        store: KeyTaoVoiceStoreAccess,
        lease: KeyTaoVoiceLeaseCoordinator = .shared,
        nowProvider: @escaping () -> Double = { Date().timeIntervalSince1970 }
    ) {
        self.instanceId = instanceId
        self.store = store
        self.lease = lease
        self.nowProvider = nowProvider
    }

    func apply(
        state: KeyTaoVoiceState,
        proxy: KeyTaoVoiceTextProxy,
        currentDocument: UUID?,
        fieldAllowsVoice: Bool = true,
        appearedAt: Double? = nil,
        inPostStartGrace: Bool = false,
        isFinishing: Bool = false
    ) -> KeyTaoVoiceSyncSummary {
        guard lease.isActive(instanceId: instanceId) else {
            return KeyTaoVoiceSyncSummary(ignoredReason: "inactive_instance")
        }

        let now = nowProvider()

        if state.dictationId.isEmpty || state.phase == .idle || state.phase == .needsApp {
            if state.seq > lastAppliedSeq {
                lastAppliedSeq = state.seq
            }
            if let trackedId = activeDictationId {
                let cleared = endMissedDictation(
                    trackedId: trackedId,
                    proxy: proxy,
                    currentDocument: currentDocument,
                    now: now
                )
                return KeyTaoVoiceSyncSummary(
                    didCancelClear: cleared,
                    didEndMissedDictation: true,
                    ignoredReason: state.dictationId.isEmpty ? "empty_dictation_id" : "non_dictation_phase"
                )
            }
            return KeyTaoVoiceSyncSummary(
                ignoredReason: state.dictationId.isEmpty ? "empty_dictation_id" : "non_dictation_phase"
            )
        }

        if state.seq < lastAppliedSeq {
            return KeyTaoVoiceSyncSummary(ignoredReason: "stale_seq")
        }

        // If we previously saw a different dictation alive and the store now reports
        // another dictation id, that prior dictation ended without text.
        var endedMissedPrior = false
        var clearedMissedPrior = false
        if let trackedId = activeDictationId, trackedId != state.dictationId {
            clearedMissedPrior = endMissedDictation(
                trackedId: trackedId,
                proxy: proxy,
                currentDocument: currentDocument,
                now: now
            )
            endedMissedPrior = true
        }

        func finishSummary(_ summary: KeyTaoVoiceSyncSummary) -> KeyTaoVoiceSyncSummary {
            guard endedMissedPrior else { return summary }
            var merged = summary
            merged.didEndMissedDictation = true
            if clearedMissedPrior {
                merged.didCancelClear = true
            }
            return merged
        }

        let listeningHeartbeatFresh = (state.phase == .listening) ? state.isSessionFresh(now: now) : true
        let isDeadListening = (state.phase == .listening && !listeningHeartbeatFresh && !inPostStartGrace)

        if state.seq == lastAppliedSeq && activeDictationId == state.dictationId && !isDeadListening {
            return finishSummary(KeyTaoVoiceSyncSummary(ignoredReason: "duplicate_seq"))
        }

        if store.isCommitted(dictationId: state.dictationId) {
            if hasMarkedInProxy && activeDictationId == state.dictationId {
                if isOwnField(dictationId: state.dictationId, currentDocument: currentDocument) {
                    clearMarked(proxy: proxy)
                } else {
                    resetLocalProxyTracking()
                }
            }
            if activeDictationId == state.dictationId {
                activeDictationId = nil
            }
            lastAppliedSeq = max(lastAppliedSeq, state.seq)
            return finishSummary(KeyTaoVoiceSyncSummary(ignoredReason: "already_committed"))
        }

        // Within the 1.5 s post-start grace window, a missing heartbeat does not kill the dictation.
        if state.phase == .listening && !listeningHeartbeatFresh && inPostStartGrace {
            return finishSummary(KeyTaoVoiceSyncSummary(ignoredReason: "awaiting_heartbeat"))
        }

        // Dead App while listening/converting: if never seen alive, claim and write nothing;
        // if seen alive, finish like `.interrupted` (commit words so far once via claimCommit).
        if isDeadListening {
            let wasSeenAlive = (activeDictationId == state.dictationId)
                || seenAliveDictationIds.contains(state.dictationId)
                || isFinishing
            if !wasSeenAlive {
                _ = store.claimCommit(dictationId: state.dictationId, now: now)
                lastAppliedSeq = max(lastAppliedSeq, state.seq)
                return finishSummary(KeyTaoVoiceSyncSummary(
                    didEndDeadSession: true,
                    ignoredReason: "dead_unseen_listening"
                ))
            }
        }

        guard fieldAllowsVoice else {
            if activeDictationId == state.dictationId {
                resetLocalProxyTracking()
                activeDictationId = nil
            }
            return finishSummary(KeyTaoVoiceSyncSummary(
                didRejectOtherField: true,
                ignoredReason: "field_disallowed"
            ))
        }

        switch lease.checkOrBind(
            dictationId: state.dictationId,
            currentDocument: currentDocument,
            now: now,
            appearedAt: appearedAt,
            bindingLookup: { [store] in store.readBinding() },
            commandLookup: { [store] in store.readCommand() },
            onBind: { [store] binding in try? store.writeBinding(binding) }
        ) {
        case .allowed:
            break
        case .otherField:
            if activeDictationId == state.dictationId {
                resetLocalProxyTracking()
                activeDictationId = nil
            }
            return finishSummary(KeyTaoVoiceSyncSummary(
                didRejectOtherField: true,
                ignoredReason: "other_field"
            ))
        case .jumpWindowExpired:
            lastAppliedSeq = max(lastAppliedSeq, state.seq)
            return finishSummary(KeyTaoVoiceSyncSummary(ignoredReason: "jump_window_expired"))
        }

        if isDeadListening {
            let claimed = store.claimCommit(dictationId: state.dictationId, now: now)
            guard claimed else {
                if hasMarkedInProxy && activeDictationId == state.dictationId {
                    clearMarked(proxy: proxy)
                }
                activeDictationId = nil
                lastAppliedSeq = max(lastAppliedSeq, state.seq)
                return finishSummary(KeyTaoVoiceSyncSummary(didEndDeadSession: true, ignoredReason: "already_claimed"))
            }

            let finalText = state.combinedText
            if finalText.isEmpty {
                if hasMarkedInProxy {
                    clearMarked(proxy: proxy)
                }
                activeDictationId = nil
                lastAppliedSeq = max(lastAppliedSeq, state.seq)
                return finishSummary(KeyTaoVoiceSyncSummary(didCommit: false, didEndDeadSession: true, committedLength: 0))
            }

            proxy.insertText(finalText)
            lease.markTextWritten(dictationId: state.dictationId)
            hasMarkedInProxy = false
            currentMarkedText = nil
            activeDictationId = nil
            lastAppliedSeq = max(lastAppliedSeq, state.seq)
            return finishSummary(KeyTaoVoiceSyncSummary(
                didCommit: true,
                didEndDeadSession: true,
                committedText: finalText,
                committedLength: finalText.count
            ))
        }

        switch state.phase {
        case .listening:
            if seenAliveDictationIds.count > 64 {
                seenAliveDictationIds.removeAll(keepingCapacity: true)
            }
            seenAliveDictationIds.insert(state.dictationId)
            let adopted = (activeDictationId != state.dictationId)
            if adopted && hasMarkedInProxy {
                clearMarked(proxy: proxy)
            }
            activeDictationId = state.dictationId
            let combined = state.combinedText
            var didSet = false
            if combined.isEmpty {
                if hasMarkedInProxy {
                    clearMarked(proxy: proxy)
                    didSet = true
                }
            } else if !hasMarkedInProxy || currentMarkedText != combined {
                proxy.setMarkedText(
                    combined,
                    selectedRange: NSRange(location: combined.utf16.count, length: 0)
                )
                lease.markTextWritten(dictationId: state.dictationId)
                currentMarkedText = combined
                hasMarkedInProxy = true
                didSet = true
            }
            lastAppliedSeq = max(lastAppliedSeq, state.seq)
            return finishSummary(KeyTaoVoiceSyncSummary(
                didSetMarked: didSet,
                adoptedNewDictation: adopted,
                markedLength: combined.count
            ))

        case .finished, .interrupted:
            if activeDictationId != state.dictationId &&
                (now - state.updatedAt) > KeyTaoVoiceConstants.maxUnclaimedFinishAgeSeconds {
                lastAppliedSeq = max(lastAppliedSeq, state.seq)
                return finishSummary(KeyTaoVoiceSyncSummary(ignoredReason: "stale_unclaimed_finish"))
            }

            let claimed = store.claimCommit(dictationId: state.dictationId, now: now)
            guard claimed else {
                if hasMarkedInProxy && activeDictationId == state.dictationId {
                    clearMarked(proxy: proxy)
                }
                activeDictationId = nil
                lastAppliedSeq = max(lastAppliedSeq, state.seq)
                return finishSummary(KeyTaoVoiceSyncSummary(ignoredReason: "already_claimed"))
            }

            let finalText = state.combinedText
            if finalText.isEmpty {
                clearMarked(proxy: proxy)
                activeDictationId = nil
                lastAppliedSeq = max(lastAppliedSeq, state.seq)
                return finishSummary(KeyTaoVoiceSyncSummary(didCommit: false, committedLength: 0))
            }

            // Replacing marked text directly via `insertText` matches UIKit's
            // `UITextDocumentProxy` contract and replaces any residual marked text
            // left by a recreated prior keyboard instance without doubling.
            proxy.insertText(finalText)
            lease.markTextWritten(dictationId: state.dictationId)
            hasMarkedInProxy = false
            currentMarkedText = nil
            activeDictationId = nil
            lastAppliedSeq = max(lastAppliedSeq, state.seq)
            return finishSummary(KeyTaoVoiceSyncSummary(
                didCommit: true,
                committedText: finalText,
                committedLength: finalText.count
            ))

        case .cancelled:
            _ = store.claimCommit(dictationId: state.dictationId, now: now)
            clearMarked(proxy: proxy)
            activeDictationId = nil
            lastAppliedSeq = max(lastAppliedSeq, state.seq)
            return finishSummary(KeyTaoVoiceSyncSummary(didCancelClear: true))

        case .idle, .needsApp:
            return finishSummary(KeyTaoVoiceSyncSummary(ignoredReason: "non_dictation_phase"))
        }
    }

    func isOwnField(dictationId: String, currentDocument: UUID?) -> Bool {
        guard !dictationId.isEmpty else { return false }
        if let bound = lease.boundDocument(for: dictationId), bound.isBound {
            return bound.document == currentDocument
        }
        if let disk = store.readBinding(), disk.dictationId == dictationId {
            return disk.document == currentDocument?.uuidString
        }
        return false
    }

    func hasBindingForOtherField(dictationId: String, currentDocument: UUID?) -> Bool {
        guard !dictationId.isEmpty else { return false }
        if let bound = lease.boundDocument(for: dictationId), bound.isBound {
            return bound.document != currentDocument
        }
        if let disk = store.readBinding(), disk.dictationId == dictationId {
            return disk.document != currentDocument?.uuidString
        }
        return false
    }

    /// Leaves active dictation marked text standing as normal text via `unmarkText()`,
    /// records the commit on disk (`claimCommit`), and clears local proxy tracking.
    func commitMarkedTextOnLeave(
        dictationId: String,
        proxy: KeyTaoVoiceTextProxy
    ) -> (committed: Bool, text: String?) {
        guard !dictationId.isEmpty,
              hasMarkedInProxy,
              activeDictationId == dictationId,
              let text = currentMarkedText,
              !text.isEmpty else {
            return (false, nil)
        }
        let claimed = store.claimCommit(dictationId: dictationId, now: nowProvider())
        if claimed {
            proxy.unmarkText()
        }
        hasMarkedInProxy = false
        currentMarkedText = nil
        activeDictationId = nil
        return (claimed, claimed ? text : nil)
    }

    private func endMissedDictation(
        trackedId: String,
        proxy: KeyTaoVoiceTextProxy,
        currentDocument: UUID?,
        now: Double
    ) -> Bool {
        _ = store.claimCommit(dictationId: trackedId, now: now)
        var didClear = false
        if hasMarkedInProxy {
            if isOwnField(dictationId: trackedId, currentDocument: currentDocument) {
                clearMarked(proxy: proxy)
                didClear = true
            } else {
                resetLocalProxyTracking()
            }
        }
        if activeDictationId == trackedId {
            activeDictationId = nil
        }
        return didClear
    }

    func cancelLocally(dictationId: String, proxy: KeyTaoVoiceTextProxy, clearProxy: Bool = true) {
        if !dictationId.isEmpty {
            _ = store.claimCommit(dictationId: dictationId, now: nowProvider())
        }
        if clearProxy {
            clearMarked(proxy: proxy)
        } else {
            resetLocalProxyTracking()
        }
        if activeDictationId == dictationId || dictationId.isEmpty {
            activeDictationId = nil
        }
    }

    func resetLocalProxyTracking() {
        hasMarkedInProxy = false
        currentMarkedText = nil
    }

    private func clearMarked(proxy: KeyTaoVoiceTextProxy) {
        proxy.setMarkedText("", selectedRange: NSRange(location: 0, length: 0))
        proxy.unmarkText()
        hasMarkedInProxy = false
        currentMarkedText = nil
    }
}

// MARK: - Session Manager (Start, 1.5 s Fallback, Polling, Notifications)

enum KeyTaoVoiceStartOutcome: Equatable {
    case startedNoJump(dictationId: String)
    case openedApp(dictationId: String, url: URL)
    case failedToOpenApp(dictationId: String)
}

/// Manages the keyboard-side voice dictation lifecycle:
/// - reads `state.json` only at `viewWillAppear`, on Darwin notification, at start,
///   and during active polling (while dictating or within 60 s after a jump);
/// - falls back from no-jump to opening `keytao://ime/dictate?id=<id>` after 1.5 s
///   if no `.listening` state arrives for the started id;
/// - coordinates `KeyTaoVoiceDictationSynchronizer`, `KeyTaoVoiceLeaseCoordinator`,
///   and UI phase/level updates.
final class KeyTaoVoiceSessionManager {
    static let noJumpFallbackSeconds: TimeInterval = 1.5
    static let pollIntervalSeconds: TimeInterval = 0.1
    static let jumpPollWindowSeconds: TimeInterval = 60.0
    static let openAppFailureMessage = "无法打开 KeyTao"

    private struct PendingNoJump {
        let dictationId: String
        let requestedAt: Double
        let model: KeyTaoVoiceInstalledModel
    }

    let instanceId: String
    let store: KeyTaoVoiceStoreAccess
    let lease: KeyTaoVoiceLeaseCoordinator
    let synchronizer: KeyTaoVoiceDictationSynchronizer
    private let nowProvider: () -> Double
    private let postCommandNotification: () -> Void
    private let openAppURL: (_ url: URL, _ completion: @escaping (_ success: Bool) -> Void) -> Void

    private(set) var displayPhase: KeyTaoVoiceDisplayPhase = .idle
    private(set) var currentLevel: Float = 0
    private(set) var isPolling: Bool = false
    private(set) var activeSessionDictationId: String?
    private(set) var finishingDictationId: String?
    private var finishRequestedAt: Double?
    private var lastAppearedAt: Double?
    private var pendingNoJump: PendingNoJump?
    private var jumpPollUntil: Double?
    private var lastCommandSeq: UInt64 = 0
    private var commandSeqSeeded = false

    var onDisplayStateChanged: ((KeyTaoVoiceDisplayPhase, Float) -> Void)?
    var onActiveChanged: ((Bool) -> Void)?
    var onPollingChanged: ((Bool) -> Void)?
    var onCommittedText: ((String) -> Void)?
    var onOpenAppFailed: ((String) -> Void)?

    var isActive: Bool {
        displayPhase != .idle || pendingNoJump != nil || synchronizer.hasMarkedInProxy
    }

    init(
        instanceId: String = "kb-\(UUID().uuidString.prefix(8))",
        store: KeyTaoVoiceStoreAccess,
        lease: KeyTaoVoiceLeaseCoordinator = .shared,
        nowProvider: @escaping () -> Double = { Date().timeIntervalSince1970 },
        postCommandNotification: @escaping () -> Void,
        openAppURL: @escaping (_ url: URL, _ completion: @escaping (_ success: Bool) -> Void) -> Void
    ) {
        self.instanceId = instanceId
        self.store = store
        self.lease = lease
        self.nowProvider = nowProvider
        self.postCommandNotification = postCommandNotification
        self.openAppURL = openAppURL
        self.synchronizer = KeyTaoVoiceDictationSynchronizer(
            instanceId: instanceId,
            store: store,
            lease: lease,
            nowProvider: nowProvider
        )
    }

    static func dictateURL(for dictationId: String) -> URL {
        var components = URLComponents()
        components.scheme = "keytao"
        components.host = "ime"
        components.path = KeyTaoVoiceConstants.dictatePath
        components.queryItems = [URLQueryItem(name: "id", value: dictationId)]
        return components.url!
    }

    func activate() {
        lease.activate(instanceId: instanceId)
        onActiveChanged?(true)
    }

    func deactivate() {
        lease.deactivate(instanceId: instanceId)
        setPolling(false)
        store.resetLiveLevelReader()
        onActiveChanged?(false)
    }

    /// Reads `state.json` once when the keyboard appears (only called when voice is enabled
    /// and a model is installed). Starts polling only if a dictation is running or a jump
    /// happened within the last 60 s.
    @discardableResult
    func syncOnAppear(
        proxy: KeyTaoVoiceTextProxy,
        currentDocument: UUID?,
        fieldAllowsVoice: Bool
    ) -> KeyTaoVoiceSyncSummary? {
        syncOnAppearWithDiagnostics(
            proxy: proxy,
            currentDocument: currentDocument,
            fieldAllowsVoice: fieldAllowsVoice
        ).summary
    }

    @discardableResult
    func syncOnAppearWithDiagnostics(
        proxy: KeyTaoVoiceTextProxy,
        currentDocument: UUID?,
        fieldAllowsVoice: Bool
    ) -> KeyTaoVoiceAppearResult {
        activate()
        store.resetLiveLevelReader()
        lastAppearedAt = nowProvider()
        let state = store.readState()
        let summary = applyState(
            state,
            proxy: proxy,
            currentDocument: currentDocument,
            fieldAllowsVoice: fieldAllowsVoice
        )
        var jumpFieldStatus: KeyTaoVoiceReturnFieldStatus = .none
        if displayPhase == .idle && pendingNoJump == nil {
            let now = nowProvider()
            if let command = store.readCommand(),
               command.kind == .start,
               !command.noJump,
               !command.dictationId.isEmpty,
               (now - command.requestedAt) >= -5.0,
               (now - command.requestedAt) <= Self.jumpPollWindowSeconds,
               !store.isCommitted(dictationId: command.dictationId) {
                let diskBinding = store.readBinding()
                let boundToOtherField = (diskBinding?.dictationId == command.dictationId)
                    && (diskBinding?.document != nil)
                    && (diskBinding?.document != currentDocument?.uuidString)
                if boundToOtherField {
                    jumpFieldStatus = .other
                } else {
                    if lease.boundDocument(for: command.dictationId) == nil,
                       diskBinding?.dictationId != command.dictationId {
                        lease.registerJump(dictationId: command.dictationId, requestedAt: command.requestedAt)
                    }
                    activeSessionDictationId = command.dictationId
                    jumpPollUntil = command.requestedAt + Self.jumpPollWindowSeconds
                    jumpFieldStatus = .same
                }
            }
        }
        updatePollingState()

        let fieldStatus: KeyTaoVoiceReturnFieldStatus
        if let state, !state.dictationId.isEmpty, state.phase != .idle && state.phase != .needsApp {
            if summary?.didRejectOtherField == true {
                fieldStatus = .other
            } else if summary?.ignoredReason == "already_committed" {
                if synchronizer.isOwnField(dictationId: state.dictationId, currentDocument: currentDocument) {
                    fieldStatus = .same
                } else if synchronizer.hasBindingForOtherField(dictationId: state.dictationId, currentDocument: currentDocument) {
                    fieldStatus = .other
                } else {
                    fieldStatus = .none
                }
            } else if summary?.ignoredReason == "stale_unclaimed_finish"
                || summary?.ignoredReason == "jump_window_expired"
                || summary?.ignoredReason == "dead_unseen_listening" {
                fieldStatus = .none
            } else if summary?.didCommit == true
                || summary?.didSetMarked == true
                || summary?.adoptedNewDictation == true
                || summary?.didCancelClear == true
                || synchronizer.isOwnField(dictationId: state.dictationId, currentDocument: currentDocument) {
                fieldStatus = .same
            } else {
                fieldStatus = jumpFieldStatus
            }
        } else {
            fieldStatus = jumpFieldStatus
        }

        return KeyTaoVoiceAppearResult(
            summary: summary,
            fieldStatus: fieldStatus,
            statePhase: state?.phase
        )
    }

    /// Amendment 4: when the keyboard leaves (`viewWillDisappear`, `NSExtensionHostWillResignActive`,
    /// `NSExtensionHostDidEnterBackground`), if this keyboard has its own underlined dictation text
    /// in its own field, leave it standing as normal text via `unmarkText()`, mark the dictation
    /// committed on disk, and send `cancel`. If no underlined text is present yet, do nothing so
    /// jumps and in-flight dictations continue untouched. Idempotent across repeated leave events.
    @discardableResult
    func handleLeave(
        event: KeyTaoVoiceLeaveEvent,
        proxy: KeyTaoVoiceTextProxy,
        currentDocument: UUID?
    ) -> KeyTaoVoiceLeaveResult {
        let phaseBefore = displayPhase
        guard lease.isActive(instanceId: instanceId),
              let dictId = synchronizer.activeDictationId,
              !dictId.isEmpty,
              synchronizer.hasMarkedInProxy,
              let markedText = synchronizer.currentMarkedText,
              !markedText.isEmpty,
              synchronizer.isOwnField(dictationId: dictId, currentDocument: currentDocument) else {
            return KeyTaoVoiceLeaveResult(
                event: event,
                hadMarkedText: false,
                committed: false,
                phaseBefore: phaseBefore
            )
        }

        let outcome = synchronizer.commitMarkedTextOnLeave(dictationId: dictId, proxy: proxy)
        pendingNoJump = nil
        finishingDictationId = nil
        finishRequestedAt = nil
        activeSessionDictationId = nil
        jumpPollUntil = nil
        sendCommand(
            kind: .cancel,
            dictationId: dictId,
            requestedAt: nowProvider(),
            noJump: true
        )
        setDisplay(phase: .idle, level: 0)
        updatePollingState()
        if outcome.committed, let text = outcome.text, !text.isEmpty {
            onCommittedText?(text)
        }
        return KeyTaoVoiceLeaveResult(
            event: event,
            hadMarkedText: true,
            committed: outcome.committed,
            phaseBefore: phaseBefore
        )
    }

    /// Reads `state.json` once (triggered by a Darwin notification or a 100 ms poll tick).
    @discardableResult
    func syncFromStore(
        proxy: KeyTaoVoiceTextProxy,
        currentDocument: UUID?,
        fieldAllowsVoice: Bool
    ) -> KeyTaoVoiceSyncSummary? {
        let state = store.readState()
        let summary = applyState(
            state,
            proxy: proxy,
            currentDocument: currentDocument,
            fieldAllowsVoice: fieldAllowsVoice
        )
        checkNoJumpFallbackIfDue(state: state)
        updatePollingState()
        return summary
    }

    /// Starts a new dictation. Reads `state.json` once to decide no-jump vs App jump.
    @discardableResult
    func startDictation(
        model: KeyTaoVoiceInstalledModel,
        currentDocument: UUID?,
        dictationId: String = UUID().uuidString
    ) -> KeyTaoVoiceStartOutcome {
        activate()
        store.resetLiveLevelReader()
        let now = nowProvider()
        let currentState = store.readState()
        let canStartNoJump = (currentState?.isSessionFresh(now: now) ?? false)
            && (currentState?.audioReady ?? false)

        if canStartNoJump {
            lease.bindNoJump(dictationId: dictationId, documentId: currentDocument, startedAt: now)
            try? store.writeBinding(KeyTaoVoiceBinding(
                dictationId: dictationId,
                document: currentDocument?.uuidString,
                writtenAt: now
            ))
            sendCommand(
                kind: .start,
                dictationId: dictationId,
                requestedAt: now,
                noJump: true,
                model: model
            )
            pendingNoJump = PendingNoJump(dictationId: dictationId, requestedAt: now, model: model)
            activeSessionDictationId = dictationId
            finishingDictationId = nil
            finishRequestedAt = nil
            jumpPollUntil = nil
            setDisplay(phase: .listening, level: 0)
            updatePollingState()
            return .startedNoJump(dictationId: dictationId)
        }

        let url = Self.dictateURL(for: dictationId)
        lease.registerJump(dictationId: dictationId, requestedAt: now)
        store.removeBinding()
        sendCommand(
            kind: .start,
            dictationId: dictationId,
            requestedAt: now,
            noJump: false,
            model: model
        )
        pendingNoJump = nil
        activeSessionDictationId = dictationId
        finishingDictationId = nil
        finishRequestedAt = nil
        jumpPollUntil = now + Self.jumpPollWindowSeconds
        updatePollingState()

        var syncFailed = false
        openAppURL(url) { [weak self] success in
            guard let self else { return }
            if !success {
                syncFailed = true
                self.handleOpenAppFailure(dictationId: dictationId)
            }
        }
        return syncFailed ? .failedToOpenApp(dictationId: dictationId) : .openedApp(dictationId: dictationId, url: url)
    }

    /// Requests the App to finish recognizing and enters the `.converting` UI state.
    func finishDictation() {
        guard displayPhase == .listening else { return }
        let dictId = synchronizer.activeDictationId
            ?? pendingNoJump?.dictationId
            ?? activeSessionDictationId
            ?? ""
        pendingNoJump = nil
        let now = nowProvider()
        if !dictId.isEmpty {
            sendCommand(
                kind: .finish,
                dictationId: dictId,
                requestedAt: now,
                noJump: true
            )
            finishingDictationId = dictId
            finishRequestedAt = now
            activeSessionDictationId = dictId
        }
        setDisplay(phase: .converting, level: 0)
        updatePollingState()
    }

    /// Cancels any active dictation (from the cross button, another key press, or a field change).
    func cancelDictation(proxy: KeyTaoVoiceTextProxy, clearProxyMarkedText: Bool = true) {
        let dictId = synchronizer.activeDictationId
            ?? finishingDictationId
            ?? pendingNoJump?.dictationId
            ?? activeSessionDictationId
            ?? ""
        let hadWork = !dictId.isEmpty || isActive || jumpPollUntil != nil
        guard hadWork else { return }

        pendingNoJump = nil
        finishingDictationId = nil
        finishRequestedAt = nil
        activeSessionDictationId = nil
        jumpPollUntil = nil
        synchronizer.cancelLocally(dictationId: dictId, proxy: proxy, clearProxy: clearProxyMarkedText)
        if !dictId.isEmpty {
            sendCommand(
                kind: .cancel,
                dictationId: dictId,
                requestedAt: nowProvider(),
                noJump: true
            )
        }
        setDisplay(phase: .idle, level: 0)
        updatePollingState()
    }

    /// Cancels any active dictation when voice input becomes unavailable (switch off / model deleted)
    /// and puts the manager to sleep. Clears marked text only if `currentDocument` is the dictation's
    /// own field; in any other field clears only local tracking.
    func cancelForFeatureUnavailable(proxy: KeyTaoVoiceTextProxy, currentDocument: UUID?) {
        let dictId = synchronizer.activeDictationId
            ?? finishingDictationId
            ?? pendingNoJump?.dictationId
            ?? activeSessionDictationId
            ?? ""
        let clearProxy = synchronizer.hasMarkedInProxy
            && !dictId.isEmpty
            && synchronizer.isOwnField(dictationId: dictId, currentDocument: currentDocument)
        cancelDictation(proxy: proxy, clearProxyMarkedText: clearProxy)
        deactivate()
    }

    /// Ends an active dictation bound to a previous text field without touching the new field's proxy,
    /// unless the binding was nil or is still inside the 0.5 s pre-text rebind window.
    func handleFieldChanged(
        to newDocument: UUID?,
        fieldAllowsVoice: Bool,
        proxy: KeyTaoVoiceTextProxy
    ) {
        guard let dictId = synchronizer.activeDictationId
            ?? finishingDictationId
            ?? pendingNoJump?.dictationId
            ?? activeSessionDictationId,
              !dictId.isEmpty else {
            return
        }
        if !fieldAllowsVoice {
            if displayPhase != .idle || pendingNoJump != nil || synchronizer.activeDictationId != nil {
                cancelDictation(proxy: proxy, clearProxyMarkedText: false)
            }
            return
        }
        if !lease.reconcileFieldChange(
            dictationId: dictId,
            newDocument: newDocument,
            now: nowProvider(),
            onBind: { [store] binding in try? store.writeBinding(binding) }
        ) {
            cancelDictation(proxy: proxy, clearProxyMarkedText: false)
        }
    }

    /// Checks whether a pending no-jump start has exceeded 1.5 s without `.listening`
    /// and falls back to opening `keytao://ime/dictate?id=<id>`.
    @discardableResult
    func checkNoJumpFallbackIfDue(state: KeyTaoVoiceState? = nil) -> Bool {
        guard let pending = pendingNoJump else { return false }
        let now = nowProvider()
        guard now - pending.requestedAt >= Self.noJumpFallbackSeconds else { return false }

        let latestState = state ?? store.readState()
        if latestState?.dictationId == pending.dictationId && latestState?.phase == .listening {
            pendingNoJump = nil
            return false
        }

        pendingNoJump = nil
        lease.registerJump(dictationId: pending.dictationId, requestedAt: now)
        store.removeBinding()
        sendCommand(
            kind: .start,
            dictationId: pending.dictationId,
            requestedAt: now,
            noJump: false,
            model: pending.model
        )
        jumpPollUntil = now + Self.jumpPollWindowSeconds
        setDisplay(phase: .idle, level: 0)
        updatePollingState()

        let url = Self.dictateURL(for: pending.dictationId)
        openAppURL(url) { [weak self] success in
            guard let self else { return }
            if !success {
                self.handleOpenAppFailure(dictationId: pending.dictationId)
            }
        }
        return true
    }

    private func handleOpenAppFailure(dictationId: String) {
        if activeSessionDictationId == dictationId || activeSessionDictationId == nil {
            pendingNoJump = nil
            finishingDictationId = nil
            activeSessionDictationId = nil
            jumpPollUntil = nil
            _ = store.claimCommit(dictationId: dictationId, now: nowProvider())
            setDisplay(phase: .idle, level: 0)
            updatePollingState()
        }
        onOpenAppFailed?(Self.openAppFailureMessage)
    }

    private func applyState(
        _ state: KeyTaoVoiceState?,
        proxy: KeyTaoVoiceTextProxy,
        currentDocument: UUID?,
        fieldAllowsVoice: Bool
    ) -> KeyTaoVoiceSyncSummary? {
        let now = nowProvider()
        guard let state else {
            if displayPhase == .converting,
               let requestedAt = finishRequestedAt,
               (now - requestedAt) >= KeyTaoVoiceConstants.heartbeatFreshnessSeconds {
                finishingDictationId = nil
                finishRequestedAt = nil
                activeSessionDictationId = nil
                jumpPollUntil = nil
                setDisplay(phase: .idle, level: 0)
            }
            return nil
        }

        if let waitingId = waitingStartDictationId(now: now), state.dictationId != waitingId {
            return KeyTaoVoiceSyncSummary(ignoredReason: "awaiting_start")
        }

        let inPostStartGrace = pendingNoJump.map {
            $0.dictationId == state.dictationId && (now - $0.requestedAt) < Self.noJumpFallbackSeconds
        } ?? false
        let isFinishing = (finishingDictationId == state.dictationId)

        let summary = synchronizer.apply(
            state: state,
            proxy: proxy,
            currentDocument: currentDocument,
            fieldAllowsVoice: fieldAllowsVoice,
            appearedAt: lastAppearedAt,
            inPostStartGrace: inPostStartGrace,
            isFinishing: isFinishing
        )

        if summary.didEndMissedDictation {
            finishingDictationId = nil
            finishRequestedAt = nil
            if activeSessionDictationId != state.dictationId || state.phase == .idle || state.phase == .needsApp {
                activeSessionDictationId = nil
            }
            jumpPollUntil = nil
            if state.phase != .listening || summary.ignoredReason != nil {
                setDisplay(phase: .idle, level: 0)
            }
        }

        if summary.didEndDeadSession {
            if pendingNoJump?.dictationId == state.dictationId {
                pendingNoJump = nil
            }
            if activeSessionDictationId == state.dictationId || finishingDictationId == state.dictationId || summary.didCommit {
                finishingDictationId = nil
                finishRequestedAt = nil
                activeSessionDictationId = nil
                jumpPollUntil = nil
                setDisplay(phase: .idle, level: 0)
            }
            if summary.didCommit, let text = summary.committedText, !text.isEmpty {
                onCommittedText?(text)
            }
            return summary
        }

        if summary.didRejectOtherField {
            if state.phase == .listening || state.phase == .finished || state.phase == .interrupted || state.dictationId == finishingDictationId {
                _ = store.claimCommit(dictationId: state.dictationId, now: now)
                sendCommand(
                    kind: .cancel,
                    dictationId: state.dictationId,
                    requestedAt: now,
                    noJump: true
                )
            }
            if activeSessionDictationId == state.dictationId {
                activeSessionDictationId = nil
            }
            if finishingDictationId == state.dictationId {
                finishingDictationId = nil
                finishRequestedAt = nil
            }
            if pendingNoJump?.dictationId == state.dictationId {
                pendingNoJump = nil
            }
            jumpPollUntil = nil
            setDisplay(phase: .idle, level: 0)
            return summary
        }

        switch state.phase {
        case .listening:
            if summary.ignoredReason == nil {
                if pendingNoJump?.dictationId == state.dictationId {
                    pendingNoJump = nil
                }
                activeSessionDictationId = state.dictationId
                jumpPollUntil = nil
                if finishingDictationId == state.dictationId {
                    setDisplay(phase: .converting, level: 0)
                } else {
                    setDisplay(phase: .listening, level: 0)
                }
            }

        case .finished, .interrupted:
            if pendingNoJump?.dictationId == state.dictationId {
                pendingNoJump = nil
            }
            if activeSessionDictationId == state.dictationId || finishingDictationId == state.dictationId || summary.didCommit {
                finishingDictationId = nil
                finishRequestedAt = nil
                activeSessionDictationId = nil
                jumpPollUntil = nil
                setDisplay(phase: .idle, level: 0)
            }
            if summary.didCommit, let text = summary.committedText, !text.isEmpty {
                onCommittedText?(text)
            }

        case .cancelled:
            if pendingNoJump?.dictationId == state.dictationId {
                pendingNoJump = nil
            }
            if activeSessionDictationId == state.dictationId || finishingDictationId == state.dictationId || summary.didCancelClear {
                finishingDictationId = nil
                finishRequestedAt = nil
                activeSessionDictationId = nil
                jumpPollUntil = nil
                setDisplay(phase: .idle, level: 0)
            }

        case .idle, .needsApp:
            if let finishing = finishingDictationId,
               state.dictationId == finishing || state.dictationId.isEmpty {
                finishingDictationId = nil
                finishRequestedAt = nil
                activeSessionDictationId = nil
                jumpPollUntil = nil
                setDisplay(phase: .idle, level: 0)
            } else if displayPhase == .listening, pendingNoJump == nil,
                      state.dictationId == activeSessionDictationId || state.dictationId.isEmpty {
                activeSessionDictationId = nil
                setDisplay(phase: .idle, level: 0)
            }
        }

        return summary
    }

    private func waitingStartDictationId(now: Double) -> String? {
        if let pending = pendingNoJump {
            return pending.dictationId
        }
        if let until = jumpPollUntil, now < until,
           let activeId = activeSessionDictationId, !activeId.isEmpty {
            return activeId
        }
        return nil
    }

    private func sendCommand(
        kind: KeyTaoVoiceCommandKind,
        dictationId: String,
        requestedAt: Double,
        noJump: Bool,
        model: KeyTaoVoiceInstalledModel? = nil
    ) {
        if !commandSeqSeeded {
            lastCommandSeq = store.nextSeededCommandSeq()
            commandSeqSeeded = true
        } else {
            lastCommandSeq = max(lastCommandSeq + 1, store.nextSeededCommandSeq())
        }
        let command = KeyTaoVoiceCommand(
            seq: lastCommandSeq,
            kind: kind,
            dictationId: dictationId,
            requestedAt: requestedAt,
            keyboardInstanceId: instanceId,
            noJump: noJump,
            modelPath: model?.path,
            modelVersion: model?.version
        )
        try? store.writeCommand(command)
        postCommandNotification()
    }

    private func setDisplay(phase: KeyTaoVoiceDisplayPhase, level: Float) {
        let clampedLevel = level.isFinite ? min(1, max(0, level)) : 0
        let changed = (displayPhase != phase)
        displayPhase = phase
        currentLevel = phase == .listening ? clampedLevel : 0
        if phase == .idle {
            store.resetLiveLevelReader()
        }
        if changed {
            onDisplayStateChanged?(displayPhase, currentLevel)
        }
    }

    private func updatePollingState() {
        let now = nowProvider()
        if let until = jumpPollUntil, now >= until {
            jumpPollUntil = nil
        }
        let shouldPoll = lease.isActive(instanceId: instanceId)
            && (displayPhase != .idle || pendingNoJump != nil || jumpPollUntil != nil)
        setPolling(shouldPoll)
    }

    /// Reads the latest audio-thread RMS level written to `level.bin` for the active dictation,
    /// bypassing `state.json` so the keyboard waveform updates at 30-60 Hz while decoding blocks.
    func readLiveLevelSample() -> (level: Float, timestamp: Double)? {
        guard displayPhase == .listening,
              let dictationId = synchronizer.activeDictationId ?? activeSessionDictationId,
              !dictationId.isEmpty else {
            return nil
        }
        return store.readLiveLevel(dictationId: dictationId, now: nowProvider())
    }

    private func setPolling(_ active: Bool) {
        guard isPolling != active else { return }
        isPolling = active
        onPollingChanged?(active)
    }
}

// MARK: - Responder Chain URL Opener (never deprecated 1-arg openURL:)

#if canImport(UIKit)
enum KeyTaoVoiceResponderOpener {
    /// Opens a URL from a keyboard extension by locating `UIApplication` on the
    /// responder chain and invoking `openURL:options:completionHandler:`.
    /// Never uses the deprecated single-argument `openURL:` selector.
    static func openURL(
        _ url: URL,
        from startResponder: UIResponder,
        completion: @escaping (_ responderFound: Bool, _ success: Bool) -> Void
    ) {
        var current: UIResponder? = startResponder
        var applicationResponder: NSObject?
        while let candidate = current {
            if candidate is UIApplication {
                applicationResponder = candidate
                break
            }
            current = candidate.next
        }

        guard let app = applicationResponder else {
            completion(false, false)
            return
        }

        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        guard app.responds(to: selector),
              let imp = class_getMethodImplementation(type(of: app), selector) else {
            completion(true, false)
            return
        }

        typealias OpenURLIMP = @convention(c) (
            AnyObject,
            Selector,
            NSURL,
            NSDictionary,
            (@convention(block) (Bool) -> Void)?
        ) -> Void

        let fn = unsafeBitCast(imp, to: OpenURLIMP.self)
        let callback: @convention(block) (Bool) -> Void = { ok in
            DispatchQueue.main.async {
                completion(true, ok)
            }
        }
        fn(app, selector, url as NSURL, [:] as NSDictionary, callback)
    }
}

/// Weak target proxy so `CADisplayLink` never creates a retain cycle with `KeyTaoVoiceBarWaveView`.
private final class KeyTaoVoiceDisplayLinkProxy: NSObject {
    weak var target: KeyTaoVoiceBarWaveView?

    init(target: KeyTaoVoiceBarWaveView) {
        self.target = target
    }

    @objc func handleFrame(_ link: CADisplayLink) {
        guard let target else {
            link.invalidate()
            return
        }
        target.handleDisplayLinkFrame(link)
    }
}

/// Isolated lightweight view drawing ONLY the animated voice bar waveform / spinner
/// inside the candidate bar region, so 30-60 fps voice updates never redraw `KeyTaoIOSKeyboardView`.
final class KeyTaoVoiceBarWaveView: UIView {
    static let barCount = 24
    static let reducedMotionStaticLevel: CGFloat = 0.5

    var liveLevelProvider: (() -> (level: Float, timestamp: Double)?)?
    var reduceMotionProvider: () -> Bool = { UIAccessibility.isReduceMotionEnabled }
    var isAttachedToWindowProvider: (() -> Bool)?

    private(set) var phase: KeyTaoVoiceDisplayPhase = .idle
    private(set) var isHostVisible: Bool = true
    private var accentColor: UIColor = .systemBlue
    private var closeMinX: CGFloat = 0
    private var targetLevels: [CGFloat] = Array(repeating: 0, count: barCount)
    private var displayedLevels: [CGFloat] = Array(repeating: 0, count: barCount)
    private var levelIndex = 0
    private var spinnerAngleOverride: CGFloat?
    private var lastLiveSampleTimestamp: Double = -1
    private var lastDisplayLinkTimestamp: CFTimeInterval = 0
    private var displayLink: CADisplayLink?
    private var reduceMotionObserver: NSObjectProtocol?

    var isAnimating: Bool { displayLink != nil }
    var displayedLevelSnapshot: [CGFloat] { displayedLevels }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        contentMode = .redraw
        isHidden = true
        reduceMotionObserver = NotificationCenter.default.addObserver(
            forName: UIAccessibility.reduceMotionStatusDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleReduceMotionDidChange()
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        stopDisplayLink()
        if let reduceMotionObserver {
            NotificationCenter.default.removeObserver(reduceMotionObserver)
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if !isEffectivelyAttachedToWindow {
            stopDisplayLink()
        } else {
            syncDisplayLink()
        }
    }

    func setHostVisible(_ visible: Bool) {
        guard isHostVisible != visible else { return }
        isHostVisible = visible
        if !visible {
            stopDisplayLink()
        } else {
            syncDisplayLink()
        }
    }

    func handleReduceMotionDidChange() {
        syncDisplayLink()
        if phase != .idle {
            setNeedsDisplay()
        }
    }

    func configure(
        phase: KeyTaoVoiceDisplayPhase,
        accentColor: UIColor,
        closeMinX: CGFloat
    ) {
        let phaseChanged = self.phase != phase
        self.accentColor = accentColor
        self.closeMinX = closeMinX
        if phaseChanged {
            if phase != .converting {
                targetLevels = Array(repeating: 0, count: Self.barCount)
                displayedLevels = Array(repeating: 0, count: Self.barCount)
                levelIndex = 0
                lastLiveSampleTimestamp = -1
            }
            if phase == .idle {
                spinnerAngleOverride = nil
            }
        }
        self.phase = phase
        isHidden = (phase == .idle)
        if phase == .idle {
            stopDisplayLink()
        } else {
            syncDisplayLink()
            setNeedsDisplay()
        }
    }

    func setTestingState(
        phase: KeyTaoVoiceDisplayPhase,
        accentColor: UIColor,
        closeMinX: CGFloat,
        levels: [CGFloat]?,
        spinnerAngle: CGFloat?
    ) {
        spinnerAngleOverride = spinnerAngle
        configure(phase: phase, accentColor: accentColor, closeMinX: closeMinX)
        if let levels, !levels.isEmpty {
            targetLevels = Array(repeating: 0, count: Self.barCount)
            displayedLevels = Array(repeating: 0, count: Self.barCount)
            let start = max(0, Self.barCount - levels.count)
            for (offset, value) in levels.suffix(Self.barCount).enumerated() {
                let clamped = min(1, max(0, value))
                targetLevels[start + offset] = clamped
                displayedLevels[start + offset] = clamped
            }
            levelIndex = 0
            setNeedsDisplay()
        }
    }

    func stepWaveEasing(dt: CFTimeInterval) {
        let clampedDt = min(max(dt, 0.001), 0.064)
        let attackAlpha = CGFloat(1.0 - exp(-clampedDt / 0.025))
        let releaseAlpha = CGFloat(1.0 - exp(-clampedDt / 0.095))
        for i in 0..<Self.barCount {
            let target = targetLevels[(levelIndex + i) % Self.barCount]
            let current = displayedLevels[i]
            let alpha = target >= current ? attackAlpha : releaseAlpha
            displayedLevels[i] = min(1, max(0, current + (target - current) * alpha))
        }
    }

    func advanceFrameForTesting(dt: CFTimeInterval = 1.0 / 60.0) {
        advanceFrame(dt: dt)
    }

    private var isEffectivelyAttachedToWindow: Bool {
        isAttachedToWindowProvider?() ?? (window != nil)
    }

    private func syncDisplayLink() {
        let wanted = phase != .idle && isHostVisible && isEffectivelyAttachedToWindow && !reduceMotionProvider()
        if wanted {
            if displayLink == nil {
                lastDisplayLinkTimestamp = 0
                let proxy = KeyTaoVoiceDisplayLinkProxy(target: self)
                let link = CADisplayLink(target: proxy, selector: #selector(KeyTaoVoiceDisplayLinkProxy.handleFrame(_:)))
                link.add(to: .main, forMode: .common)
                displayLink = link
            }
        } else {
            stopDisplayLink()
        }
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        lastDisplayLinkTimestamp = 0
    }

    fileprivate func handleDisplayLinkFrame(_ link: CADisplayLink) {
        let now = link.timestamp
        let dt = lastDisplayLinkTimestamp > 0 ? (now - lastDisplayLinkTimestamp) : (1.0 / 60.0)
        lastDisplayLinkTimestamp = now
        advanceFrame(dt: dt)
    }

    private func advanceFrame(dt: CFTimeInterval) {
        if phase == .idle || isHidden || !isHostVisible || reduceMotionProvider() {
            stopDisplayLink()
            if phase != .idle && reduceMotionProvider() {
                setNeedsDisplay()
            }
            return
        }
        if phase == .listening {
            if let sample = liveLevelProvider?(), sample.timestamp != lastLiveSampleTimestamp {
                lastLiveSampleTimestamp = sample.timestamp
                targetLevels[levelIndex] = CGFloat(keyTaoVoiceDisplayLevel(rms: sample.level))
                levelIndex = (levelIndex + 1) % Self.barCount
            }
            stepWaveEasing(dt: dt)
        }
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard phase != .idle, !bounds.isEmpty else { return }
        let bar = bounds
        let effectiveCloseMinX = closeMinX > 0 ? closeMinX : bar.maxX
        let centerX = (bar.minX + effectiveCloseMinX) / 2
        let centerY = bar.midY
        let reduceMotion = reduceMotionProvider()

        if phase == .converting {
            let radius = min(9, bar.height * 0.2)
            let startAngle: CGFloat
            if let override = spinnerAngleOverride {
                startAngle = override
            } else if reduceMotion {
                startAngle = -.pi / 2
            } else {
                startAngle = CGFloat(CACurrentMediaTime().truncatingRemainder(dividingBy: 1.0)) * 2 * .pi
            }
            let endAngle = startAngle + (250.0 * .pi / 180.0)
            let path = UIBezierPath(
                arcCenter: CGPoint(x: centerX, y: centerY),
                radius: radius,
                startAngle: startAngle,
                endAngle: endAngle,
                clockwise: true
            )
            path.lineWidth = 3
            path.lineCapStyle = .round
            accentColor.setStroke()
            path.stroke()
            return
        }

        let count = Self.barCount
        let waveformWidth = max(0, (effectiveCloseMinX - bar.minX) * 0.72)
        let spacing = waveformWidth / CGFloat(count)
        let barWidth = min(5, max(2, spacing * 0.55))
        let maxHeight = bar.height * 0.55
        let minHeight = min(barWidth, maxHeight)
        accentColor.setFill()
        for index in 0..<count {
            let level = reduceMotion ? Self.reducedMotionStaticLevel : displayedLevels[index]
            let barHeight = minHeight + level * (maxHeight - minHeight)
            let x = centerX - waveformWidth / 2 + spacing * (CGFloat(index) + 0.5)
            let pill = CGRect(
                x: x - barWidth / 2,
                y: centerY - barHeight / 2,
                width: barWidth,
                height: barHeight
            )
            UIBezierPath(roundedRect: pill, cornerRadius: barWidth / 2).fill()
        }
    }
}
#endif
