import Foundation

// MARK: - Wire & Descriptor Types (Contract Sections 2, 3, 4, 6)

public struct KeyTaoHandwritingModelInfo: Codable, Equatable, Sendable {
    public let id: String
    public let fileName: String
    public let size: Int64
    public let sha256: String
    public let url: String

    public init(id: String, fileName: String, size: Int64, sha256: String, url: String) {
        self.id = id
        self.fileName = fileName
        self.size = size
        self.sha256 = sha256
        self.url = url
    }

    public static let fallbackIPhone = KeyTaoHandwritingModelInfo(
        id: "handwriting-tiny",
        fileName: "ppocrv6-tiny.kthw",
        size: 1_241_519,
        sha256: "a7226a2c1a8b3e1260a8aed1e538fb821cd88b04fb4545fd512989016ea823f1",
        url: "https://dl.keytao.rea.ink/schemes/packages/models/handwriting-tiny/a7226a2c1a8b/ppocrv6-tiny.kthw"
    )

    public var sizeDisplayMB: String {
        Self.formatMB(size)
    }

    public static func formatMB(_ bytes: Int64) -> String {
        let mb = max(0, Double(bytes)) / 1_000_000.0
        return String(format: "%.1f MB", mb)
    }

    public static func formatProgress(done: Int64, total: Int64) -> String {
        let safeTotal = max(total, 0)
        let clampedDone = max(0, min(done, safeTotal > 0 ? safeTotal : done))
        let doneMB = Double(clampedDone) / 1_000_000.0
        let totalMB = Double(safeTotal) / 1_000_000.0
        return String(format: "%.1f / %.1f MB", doneMB, totalMB)
    }

    public static func decode(json: String?) -> KeyTaoHandwritingModelInfo? {
        guard let json, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(KeyTaoHandwritingModelInfo.self, from: data)
    }
}

public struct KeyTaoHandwritingCandidate: Codable, Equatable, Sendable {
    public let text: String
    public let score: Float

    public init(text: String, score: Float) {
        self.text = text
        self.score = score
    }
}

public struct KeyTaoHandwritingRecognizeResult: Codable, Equatable, Sendable {
    public let ok: Bool
    public let generation: UInt64
    public let cancelled: Bool
    public let error: String?
    public let candidates: [KeyTaoHandwritingCandidate]

    public init(
        ok: Bool,
        generation: UInt64,
        cancelled: Bool = false,
        error: String? = nil,
        candidates: [KeyTaoHandwritingCandidate] = []
    ) {
        self.ok = ok
        self.generation = generation
        self.cancelled = cancelled
        self.error = error
        self.candidates = candidates
    }

    public static func decode(json: String?) -> KeyTaoHandwritingRecognizeResult? {
        guard let json, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(KeyTaoHandwritingRecognizeResult.self, from: data)
    }
}

public enum KeyTaoHandwritingSessionPhase: String, Codable, Equatable, Sendable {
    case idle
    case writing
    case composing
    case replaceable
}

public enum KeyTaoHandwritingSessionEffect: String, Codable, Equatable, Sendable {
    case none
    case commit
    case replace
    case wait
}

public struct KeyTaoHandwritingSessionState: Codable, Equatable, Sendable {
    public let phase: KeyTaoHandwritingSessionPhase
    public let generation: UInt64
    public let strokeCount: UInt32
    public let replaceable: Bool
    public let waitingKeyCommit: Bool
    public let selectedIndex: Int
    public let candidates: [KeyTaoHandwritingCandidate]

    public init(
        phase: KeyTaoHandwritingSessionPhase = .idle,
        generation: UInt64 = 0,
        strokeCount: UInt32 = 0,
        replaceable: Bool = false,
        waitingKeyCommit: Bool = false,
        selectedIndex: Int = 0,
        candidates: [KeyTaoHandwritingCandidate] = []
    ) {
        self.phase = phase
        self.generation = generation
        self.strokeCount = strokeCount
        self.replaceable = replaceable
        self.waitingKeyCommit = waitingKeyCommit
        self.selectedIndex = selectedIndex
        self.candidates = candidates
    }

    public static let idle = KeyTaoHandwritingSessionState()
}

public struct KeyTaoHandwritingSessionResponse: Codable, Equatable, Sendable {
    public let effect: KeyTaoHandwritingSessionEffect
    public let text: String?
    public let previousText: String?
    public let deleteChars: Int
    public let deleteUtf16: Int
    public let consumed: Bool
    public let popStroke: Bool
    public let strokesCleared: Bool
    public let needRecognize: Bool
    public let cancelTimer: Bool
    public let autoCommitDelayMs: UInt32?
    public let flushPendingKeys: Bool
    public let stale: Bool
    public let state: KeyTaoHandwritingSessionState

    public init(
        effect: KeyTaoHandwritingSessionEffect = .none,
        text: String? = nil,
        previousText: String? = nil,
        deleteChars: Int = 0,
        deleteUtf16: Int = 0,
        consumed: Bool = true,
        popStroke: Bool = false,
        strokesCleared: Bool = false,
        needRecognize: Bool = false,
        cancelTimer: Bool = false,
        autoCommitDelayMs: UInt32? = nil,
        flushPendingKeys: Bool = false,
        stale: Bool = false,
        state: KeyTaoHandwritingSessionState = .idle
    ) {
        self.effect = effect
        self.text = text
        self.previousText = previousText
        self.deleteChars = deleteChars
        self.deleteUtf16 = deleteUtf16
        self.consumed = consumed
        self.popStroke = popStroke
        self.strokesCleared = strokesCleared
        self.needRecognize = needRecognize
        self.cancelTimer = cancelTimer
        self.autoCommitDelayMs = autoCommitDelayMs
        self.flushPendingKeys = flushPendingKeys
        self.stale = stale
        self.state = state
    }

    public static func decode(json: String?) -> KeyTaoHandwritingSessionResponse? {
        guard let json, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(KeyTaoHandwritingSessionResponse.self, from: data)
    }
}

// MARK: - Download & Pad UI State

public enum KeyTaoHandwritingDownloadState: Equatable, Sendable {
    /// Initial readiness check in progress; pad renders empty and accepts strokes.
    case checking
    /// Model verified on disk; pad is empty and ready for writing.
    case ready
    /// Model missing or mismatched; button shows `下载 1.2 MB` or `去 App 下载`.
    case missing(needsFullAccess: Bool)
    /// Downloading in progress; strokes fill incrementally from 0..1.
    case downloading(done: Int64, total: Int64)
    /// Download failed or App Group unavailable; written progress strokes stay as they were.
    case failed(message: String, lastProgress: Double, canRetryInKeyboard: Bool)

    public var isWritable: Bool {
        switch self {
        case .checking, .ready:
            return true
        case .missing, .downloading, .failed:
            return false
        }
    }

    public var progress: Double {
        switch self {
        case .checking, .missing:
            return 0
        case .ready:
            return 1
        case .downloading(let done, let total):
            guard total > 0 else { return 0 }
            return min(1, max(0, Double(done) / Double(total)))
        case .failed(_, let lastProgress, _):
            return min(1, max(0, lastProgress))
        }
    }

    public func buttonAccessibilityLabel(modelInfo: KeyTaoHandwritingModelInfo) -> String? {
        switch self {
        case .checking, .ready:
            return nil
        case .missing(let needsFullAccess):
            return needsFullAccess ? "去 App 下载" : "下载手写识别，\(modelInfo.sizeDisplayMB)"
        case .downloading:
            let pct = Int((progress * 100.0).rounded())
            return "取消下载，已下载 \(pct)%"
        case .failed(let message, _, _):
            return message
        }
    }
}

public enum KeyTaoHandwritingDownloadErrorKind: Equatable, Sendable {
    case networkOrTimeout
    case other
    case appGroupUnavailable

    public var userMessage: String {
        switch self {
        case .networkOrTimeout:
            return "网断了，重试"
        case .other:
            return "下载失败，重试"
        case .appGroupUnavailable:
            return "无法访问共享容器"
        }
    }
}

// MARK: - Native Session Protocol & Host Outputs

public protocol KeyTaoHandwritingSessionProtocol: AnyObject {
    func strokeDown() -> KeyTaoHandwritingSessionResponse?
    func strokeUp() -> KeyTaoHandwritingSessionResponse?
    func strokeCancel() -> KeyTaoHandwritingSessionResponse?
    func recognitionResult(generation: UInt64, candidatesJson: String, elapsedMs: UInt32) -> KeyTaoHandwritingSessionResponse?
    func timerFired(generation: UInt64) -> KeyTaoHandwritingSessionResponse?
    func selectCandidate(index: UInt32) -> KeyTaoHandwritingSessionResponse?
    func backspace() -> KeyTaoHandwritingSessionResponse?
    func beforeKeyCommit() -> KeyTaoHandwritingSessionResponse?
    func invalidateReplace() -> KeyTaoHandwritingSessionResponse?
    func reset() -> KeyTaoHandwritingSessionResponse?
    func state() -> KeyTaoHandwritingSessionResponse?
}

public struct KeyTaoHandwritingRecognizeRequest: Equatable, Sendable {
    public let generation: UInt64
    public let pointsXY: [Float]
    public let strokeLengths: [UInt32]
    public let areaWidth: Float
    public let areaHeight: Float
    public let maxCandidates: UInt32
    public let preferSimplified: Bool

    public init(
        generation: UInt64,
        pointsXY: [Float],
        strokeLengths: [UInt32],
        areaWidth: Float,
        areaHeight: Float,
        maxCandidates: UInt32 = 10,
        preferSimplified: Bool = true
    ) {
        self.generation = generation
        self.pointsXY = pointsXY
        self.strokeLengths = strokeLengths
        self.areaWidth = areaWidth
        self.areaHeight = areaHeight
        self.maxCandidates = maxCandidates
        self.preferSimplified = preferSimplified
    }
}

public enum KeyTaoHandwritingModelOutput<KeyTag: Equatable>: Equatable {
    case commitText(String)
    case replaceText(previousText: String, deleteChars: Int, deleteUtf16: Int, text: String)
    case clearPadStrokes
    case popLastPadStroke
    case finishActivePadStroke
    case discardActivePadStroke
    case replayPendingKeys([KeyTag])
    case executeKey(KeyTag)
    case passthroughBackspace
    case cancelAutoCommitTimer
    case startAutoCommitTimer(generation: UInt64, delayMs: UInt32)
    case requestReadinessCheck
    case requestModelLoad(path: String, loadID: UInt64)
    case requestModelUnload(force: Bool)
    case deleteCorruptModelFile(path: String)
    case requestRecognize(KeyTaoHandwritingRecognizeRequest)
    case startDownload(KeyTaoHandwritingModelInfo, downloadID: UInt64)
    case cancelDownload
    case openContainingAppForDownload
    case scheduleIdleUnload(seconds: TimeInterval)
    case cancelIdleUnload
    case updateCandidates([KeyTaoHandwritingCandidate], selectedIndex: Int, replaceable: Bool)
    case updatePadUIState(KeyTaoHandwritingDownloadState, animateReadyFade: Bool)
}

// MARK: - Pure Handwriting Coordinator Model (No UIKit, Deterministic, Testable)

public final class KeyTaoIOSHandwritingModel<KeyTag: Equatable> {
    public static var idleUnloadDelaySeconds: TimeInterval { 20.0 }
    public static var padAccessibilityLabel: String { "手写区" }
    public static var containingAppHandwritingURL: String { "keytao://ime/handwriting" }

    private let session: KeyTaoHandwritingSessionProtocol
    public private(set) var modelInfo: KeyTaoHandwritingModelInfo
    public private(set) var downloadState: KeyTaoHandwritingDownloadState = .checking
    public private(set) var verifiedModelPath: String?
    public private(set) var hasFullAccess: Bool = false
    public private(set) var hasAppGroup: Bool = true
    public private(set) var isKeyboardVisible: Bool = false
    public private(set) var isPadVisible: Bool = false
    public private(set) var isModelLoaded: Bool = false
    public private(set) var isModelLoading: Bool = false

    public private(set) var sessionState: KeyTaoHandwritingSessionState = .idle
    public private(set) var completedPointsXY: [Float] = []
    public private(set) var completedStrokeLengths: [UInt32] = []
    public private(set) var activePointsXY: [Float] = []

    private var activePointerID: Int?
    private var ignoringActivePointer: Bool = false
    private var pendingKeys: [KeyTag] = []
    public private(set) var lastAreaWidth: Float = 0
    public private(set) var lastAreaHeight: Float = 0
    private var deferredRecognize: KeyTaoHandwritingRecognizeRequest?
    private var lastStrokeUpTimeMs: Int64?
    private var readinessCheckInFlight: Bool = false
    private var hasCompletedInitialReadinessCheck: Bool = false
    private var nextLoadID: UInt64 = 0
    public private(set) var activeLoadID: UInt64?
    private var didRetryUnloadedLoad: Bool = false
    private var nextDownloadID: UInt64 = 0
    public private(set) var activeDownloadID: UInt64?
    private var lastPublishedCandidates: [KeyTaoHandwritingCandidate] = []
    private var lastPublishedSelectedIndex: Int = 0
    private var lastPublishedReplaceable: Bool = false

    public init(
        session: KeyTaoHandwritingSessionProtocol,
        modelInfo: KeyTaoHandwritingModelInfo = .fallbackIPhone,
        isKeyboardVisible: Bool = false
    ) {
        self.session = session
        self.modelInfo = modelInfo
        self.isKeyboardVisible = isKeyboardVisible
        completedPointsXY.reserveCapacity(512)
        completedStrokeLengths.reserveCapacity(32)
        activePointsXY.reserveCapacity(128)
        if let initial = session.state() {
            sessionState = initial.state
        }
    }

    public var completedStrokeCount: Int { completedStrokeLengths.count }
    public var activePointCount: Int { activePointsXY.count / 2 }
    public var hasActiveStrokes: Bool { !completedStrokeLengths.isEmpty || !activePointsXY.isEmpty }
    public var hasCandidates: Bool { !sessionState.candidates.isEmpty }
    public var pendingKeyCount: Int { pendingKeys.count }
    public var isTrackingPointer: Bool { activePointerID != nil }
    public func isTrackingPointer(_ pointerID: Int) -> Bool {
        activePointerID == pointerID && !ignoringActivePointer
    }

    public func updateModelInfo(_ info: KeyTaoHandwritingModelInfo) {
        modelInfo = info
    }

    // MARK: - Lifecycle & Readiness

    public func onKeyboardAppear(hasFullAccess: Bool, hasAppGroup: Bool, padVisible: Bool) -> [KeyTaoHandwritingModelOutput<KeyTag>] {
        var outputs: [KeyTaoHandwritingModelOutput<KeyTag>] = []
        self.hasFullAccess = hasFullAccess
        self.hasAppGroup = hasAppGroup
        isKeyboardVisible = true
        isPadVisible = padVisible
        outputs.append(.cancelIdleUnload)
        guard padVisible else {
            return outputs
        }
        appendReadinessRequestIfNeeded(into: &outputs)
        return outputs
    }

    public func onPadVisibilityChanged(visible: Bool, hasFullAccess: Bool, hasAppGroup: Bool) -> [KeyTaoHandwritingModelOutput<KeyTag>] {
        var outputs: [KeyTaoHandwritingModelOutput<KeyTag>] = []
        self.hasFullAccess = hasFullAccess
        self.hasAppGroup = hasAppGroup
        let wasVisible = isPadVisible
        isPadVisible = visible
        if !visible {
            if wasVisible {
                if case .downloading = downloadState {
                    activeDownloadID = nil
                    outputs.append(.cancelDownload)
                    transitionDownloadState(.missing(needsFullAccess: !hasFullAccess), animateReadyFade: false, into: &outputs)
                }
                appendReset(discardPendingKeys: true, into: &outputs)
            }
            return outputs
        }
        if !wasVisible && isKeyboardVisible {
            outputs.append(.cancelIdleUnload)
            appendReadinessRequestIfNeeded(into: &outputs)
        }
        return outputs
    }

    public func onKeyboardDisappear() -> [KeyTaoHandwritingModelOutput<KeyTag>] {
        var outputs: [KeyTaoHandwritingModelOutput<KeyTag>] = []
        isKeyboardVisible = false
        if case .downloading = downloadState {
            activeDownloadID = nil
            outputs.append(.cancelDownload)
            transitionDownloadState(.missing(needsFullAccess: !hasFullAccess), animateReadyFade: false, into: &outputs)
        }
        appendReset(discardPendingKeys: true, into: &outputs)
        if isModelLoaded || isModelLoading {
            outputs.append(.scheduleIdleUnload(seconds: Self.idleUnloadDelaySeconds))
        }
        return outputs
    }

    public func onIdleUnloadTimerFired() -> [KeyTaoHandwritingModelOutput<KeyTag>] {
        guard !isKeyboardVisible else { return [] }
        return performUnload(force: false)
    }

    public func onMemoryWarning() -> [KeyTaoHandwritingModelOutput<KeyTag>] {
        var outputs: [KeyTaoHandwritingModelOutput<KeyTag>] = []
        let hadPendingWork = hasActiveStrokes || sessionState.waitingKeyCommit || deferredRecognize != nil
        if hadPendingWork && (isModelLoading || isModelLoaded || deferredRecognize != nil) {
            // Reset cleanly (replaying any waiting keys in FIFO order) so strokes are never
            // stranded with recognitionPending == true after unloading under memory pressure.
            appendReset(discardPendingKeys: false, preserveActivePointer: true, into: &outputs)
        }
        outputs.append(.cancelIdleUnload)
        outputs.append(contentsOf: performUnload(force: true))
        return outputs
    }

    public func onPadSizeChanged(areaWidth: Float, areaHeight: Float) -> [KeyTaoHandwritingModelOutput<KeyTag>] {
        guard areaWidth > 0, areaHeight > 0 else { return [] }
        let sizeChanged = lastAreaWidth > 0 && lastAreaHeight > 0
            && (abs(lastAreaWidth - areaWidth) > 0.5 || abs(lastAreaHeight - areaHeight) > 0.5)
        lastAreaWidth = areaWidth
        lastAreaHeight = areaHeight
        guard sizeChanged else { return [] }
        guard hasActiveStrokes || sessionState.phase == .writing || sessionState.phase == .composing || sessionState.waitingKeyCommit else {
            return []
        }
        var outputs: [KeyTaoHandwritingModelOutput<KeyTag>] = []
        appendReset(discardPendingKeys: false, into: &outputs)
        return outputs
    }

    private func performUnload(force: Bool) -> [KeyTaoHandwritingModelOutput<KeyTag>] {
        guard isModelLoaded || isModelLoading else { return [] }
        isModelLoaded = false
        isModelLoading = false
        activeLoadID = nil
        didRetryUnloadedLoad = false
        deferredRecognize = nil
        return [.requestModelUnload(force: force)]
    }

    private func beginModelLoad(
        path: String,
        isUnloadedRetry: Bool = false,
        into outputs: inout [KeyTaoHandwritingModelOutput<KeyTag>]
    ) {
        nextLoadID &+= 1
        if nextLoadID == 0 { nextLoadID = 1 }
        let loadID = nextLoadID
        activeLoadID = loadID
        isModelLoading = true
        didRetryUnloadedLoad = isUnloadedRetry
        outputs.append(.requestModelLoad(path: path, loadID: loadID))
    }

    private func beginDownload(into outputs: inout [KeyTaoHandwritingModelOutput<KeyTag>]) {
        nextDownloadID &+= 1
        if nextDownloadID == 0 { nextDownloadID = 1 }
        let downloadID = nextDownloadID
        activeDownloadID = downloadID
        transitionDownloadState(.downloading(done: 0, total: modelInfo.size), animateReadyFade: false, into: &outputs)
        outputs.append(.startDownload(modelInfo, downloadID: downloadID))
    }

    private func appendReadinessRequestIfNeeded(into outputs: inout [KeyTaoHandwritingModelOutput<KeyTag>]) {
        if case .downloading = downloadState {
            return
        }
        if !hasCompletedInitialReadinessCheck {
            // Keep pad empty while first check runs (Contract: ready/checking accepts strokes).
            if downloadState != .checking {
                transitionDownloadState(.checking, animateReadyFade: false, into: &outputs)
            }
        }
        if !readinessCheckInFlight {
            readinessCheckInFlight = true
            outputs.append(.requestReadinessCheck)
        }
    }

    public func onReadinessResult(ready: Bool, modelPath: String?, hasFullAccess: Bool, hasAppGroup: Bool) -> [KeyTaoHandwritingModelOutput<KeyTag>] {
        var outputs: [KeyTaoHandwritingModelOutput<KeyTag>] = []
        readinessCheckInFlight = false
        hasCompletedInitialReadinessCheck = true
        self.hasFullAccess = hasFullAccess
        self.hasAppGroup = hasAppGroup

        if case .downloading = downloadState {
            // User already started a download; let it own state transitions.
            return outputs
        }

        if ready, let modelPath, !modelPath.isEmpty {
            verifiedModelPath = modelPath
            let wasShowingOverlay = !downloadState.isWritable
            transitionDownloadState(.ready, animateReadyFade: wasShowingOverlay, into: &outputs)
            // If user already started writing while the first readiness check ran, start loading now.
            if (hasActiveStrokes || deferredRecognize != nil), !isModelLoaded, !isModelLoading {
                beginModelLoad(path: modelPath, into: &outputs)
            }
            return outputs
        }

        verifiedModelPath = nil
        // Drop any strokes written before the first readiness check answered "missing" (Contract),
        // while preserving and replaying any keys the user pressed in FIFO order.
        if hasActiveStrokes || hasCandidates || !pendingKeys.isEmpty {
            appendReset(discardPendingKeys: false, into: &outputs)
        }
        if hasFullAccess && !hasAppGroup {
            transitionDownloadState(
                .failed(message: KeyTaoHandwritingDownloadErrorKind.appGroupUnavailable.userMessage, lastProgress: 0, canRetryInKeyboard: false),
                animateReadyFade: false,
                into: &outputs
            )
        } else {
            transitionDownloadState(.missing(needsFullAccess: !hasFullAccess), animateReadyFade: false, into: &outputs)
        }
        return outputs
    }

    // MARK: - Download UI & Events

    public func onDownloadButtonTapped() -> [KeyTaoHandwritingModelOutput<KeyTag>] {
        var outputs: [KeyTaoHandwritingModelOutput<KeyTag>] = []
        switch downloadState {
        case .checking, .ready:
            return []
        case .missing(let needsFullAccess):
            if needsFullAccess || !hasFullAccess {
                outputs.append(.openContainingAppForDownload)
                return outputs
            }
            if !hasAppGroup {
                transitionDownloadState(
                    .failed(message: KeyTaoHandwritingDownloadErrorKind.appGroupUnavailable.userMessage, lastProgress: 0, canRetryInKeyboard: false),
                    animateReadyFade: false,
                    into: &outputs
                )
                return outputs
            }
            beginDownload(into: &outputs)
            return outputs
        case .downloading:
            activeDownloadID = nil
            outputs.append(.cancelDownload)
            transitionDownloadState(.missing(needsFullAccess: !hasFullAccess), animateReadyFade: false, into: &outputs)
            return outputs
        case .failed(_, _, let canRetryInKeyboard):
            if !hasFullAccess {
                outputs.append(.openContainingAppForDownload)
                return outputs
            }
            guard canRetryInKeyboard, hasAppGroup else {
                appendReadinessRequestIfNeeded(into: &outputs)
                return outputs
            }
            beginDownload(into: &outputs)
            return outputs
        }
    }

    public func onDownloadProgress(downloadID: UInt64, done: Int64, total: Int64) -> [KeyTaoHandwritingModelOutput<KeyTag>] {
        guard case .downloading = downloadState, activeDownloadID == downloadID else { return [] }
        let effectiveTotal = total > 0 ? total : modelInfo.size
        let clampedDone = max(0, min(done, effectiveTotal))
        var outputs: [KeyTaoHandwritingModelOutput<KeyTag>] = []
        transitionDownloadState(.downloading(done: clampedDone, total: effectiveTotal), animateReadyFade: false, into: &outputs)
        return outputs
    }

    public func onDownloadSucceeded(downloadID: UInt64, verifiedPath: String) -> [KeyTaoHandwritingModelOutput<KeyTag>] {
        guard case .downloading = downloadState, activeDownloadID == downloadID else { return [] }
        activeDownloadID = nil
        var outputs: [KeyTaoHandwritingModelOutput<KeyTag>] = []
        verifiedModelPath = verifiedPath
        hasCompletedInitialReadinessCheck = true
        transitionDownloadState(.ready, animateReadyFade: true, into: &outputs)
        return outputs
    }

    public func onDownloadFailed(downloadID: UInt64, kind: KeyTaoHandwritingDownloadErrorKind) -> [KeyTaoHandwritingModelOutput<KeyTag>] {
        guard case .downloading = downloadState, activeDownloadID == downloadID else { return [] }
        activeDownloadID = nil
        let lastProgress = downloadState.progress
        var outputs: [KeyTaoHandwritingModelOutput<KeyTag>] = []
        let canRetry = kind != .appGroupUnavailable && hasFullAccess
        transitionDownloadState(
            .failed(message: kind.userMessage, lastProgress: lastProgress, canRetryInKeyboard: canRetry),
            animateReadyFade: false,
            into: &outputs
        )
        return outputs
    }

    // MARK: - Model Load Result (including Corrupt-File Recovery)

    public func onModelLoadResult(
        succeeded: Bool,
        path: String,
        unloadedDuringLoad: Bool = false,
        loadID: UInt64
    ) -> [KeyTaoHandwritingModelOutput<KeyTag>] {
        // Drop stale completions from superseded/unloaded load requests.
        guard let currentLoadID = activeLoadID, loadID == currentLoadID else {
            return []
        }
        var outputs: [KeyTaoHandwritingModelOutput<KeyTag>] = []
        activeLoadID = nil
        isModelLoading = false

        if unloadedDuringLoad {
            isModelLoaded = false
            let hadPendingWork = hasActiveStrokes || sessionState.waitingKeyCommit || !pendingKeys.isEmpty || deferredRecognize != nil
            if hadPendingWork {
                let reloadPath = verifiedModelPath ?? (path.isEmpty ? nil : path)
                if !didRetryUnloadedLoad,
                   isPadVisible,
                   isKeyboardVisible,
                   case .ready = downloadState,
                   let reloadPath {
                    if deferredRecognize == nil,
                       !completedStrokeLengths.isEmpty,
                       lastAreaWidth > 0,
                       lastAreaHeight > 0 {
                        deferredRecognize = KeyTaoHandwritingRecognizeRequest(
                            generation: sessionState.generation,
                            pointsXY: completedPointsXY,
                            strokeLengths: completedStrokeLengths,
                            areaWidth: lastAreaWidth,
                            areaHeight: lastAreaHeight,
                            maxCandidates: 10,
                            preferSimplified: true
                        )
                    }
                    beginModelLoad(path: reloadPath, isUnloadedRetry: true, into: &outputs)
                    return outputs
                }
                didRetryUnloadedLoad = false
                appendReset(discardPendingKeys: false, preserveActivePointer: activePointerID != nil, into: &outputs)
                return outputs
            }
            didRetryUnloadedLoad = false
            deferredRecognize = nil
            return outputs
        }

        didRetryUnloadedLoad = false
        if succeeded {
            isModelLoaded = true
            if let req = deferredRecognize {
                deferredRecognize = nil
                if req.generation == sessionState.generation && !completedStrokeLengths.isEmpty {
                    outputs.append(.requestRecognize(req))
                }
            }
            return outputs
        }

        // Contract Section 2 & 4: loadFile failed on a file previously reported ready:
        // call reset, replay kept keys (flushPendingKeys), delete file once, show missing state.
        isModelLoaded = false
        deferredRecognize = nil
        verifiedModelPath = nil
        appendReset(discardPendingKeys: false, into: &outputs)
        outputs.append(.deleteCorruptModelFile(path: path))
        transitionDownloadState(.missing(needsFullAccess: !hasFullAccess), animateReadyFade: false, into: &outputs)
        return outputs
    }

    // MARK: - Stroke & Touch Events (Single-Pointer Lock, Clamped Coordinates)

    public func onStrokeDown(
        pointerID: Int,
        x: Float,
        y: Float,
        areaWidth: Float,
        areaHeight: Float
    ) -> [KeyTaoHandwritingModelOutput<KeyTag>] {
        guard areaWidth > 0, areaHeight > 0 else { return [] }
        guard downloadState.isWritable else { return [] }
        // One finger: ignore additional pointers while a stroke is active.
        guard activePointerID == nil else { return [] }

        var outputs: [KeyTaoHandwritingModelOutput<KeyTag>] = []
        // If pad geometry changed (e.g. rotation) while strokes existed, drop old drawing and
        // Rust session together before starting the new stroke in the new coordinate space.
        if hasActiveStrokes, lastAreaWidth > 0, lastAreaHeight > 0,
           (abs(lastAreaWidth - areaWidth) > 0.5 || abs(lastAreaHeight - areaHeight) > 0.5) {
            appendReset(discardPendingKeys: false, into: &outputs)
        }
        activePointerID = pointerID
        ignoringActivePointer = false
        lastAreaWidth = areaWidth
        lastAreaHeight = areaHeight

        if let response = session.strokeDown() {
            applySessionResponse(response, trigger: .strokeDown, into: &outputs)
        }

        // Start recording the new stroke on the (now-cleared if waitingKeyCommit) pad.
        activePointsXY.removeAll(keepingCapacity: true)
        let (cx, cy) = clampPoint(x: x, y: y, width: areaWidth, height: areaHeight)
        activePointsXY.append(cx)
        activePointsXY.append(cy)

        // Lazy model load on first strokeDown once model is verified on disk.
        if case .ready = downloadState, !isModelLoaded, !isModelLoading, let path = verifiedModelPath {
            beginModelLoad(path: path, into: &outputs)
        }

        return outputs
    }

    @discardableResult
    public func onStrokeMove(
        pointerID: Int,
        points: [(Float, Float)],
        areaWidth: Float,
        areaHeight: Float
    ) -> Bool {
        guard pointerID == activePointerID, !ignoringActivePointer else { return false }
        guard areaWidth > 0, areaHeight > 0 else { return false }
        lastAreaWidth = areaWidth
        lastAreaHeight = areaHeight
        var added = false
        for (x, y) in points {
            let (cx, cy) = clampPoint(x: x, y: y, width: areaWidth, height: areaHeight)
            let count = activePointsXY.count
            if count >= 2 && activePointsXY[count - 2] == cx && activePointsXY[count - 1] == cy {
                continue
            }
            activePointsXY.append(cx)
            activePointsXY.append(cy)
            added = true
        }
        return added
    }

    public func onStrokeUp(
        pointerID: Int,
        x: Float,
        y: Float,
        areaWidth: Float,
        areaHeight: Float,
        nowMs: Int64
    ) -> [KeyTaoHandwritingModelOutput<KeyTag>] {
        guard pointerID == activePointerID else { return [] }
        activePointerID = nil
        if ignoringActivePointer {
            ignoringActivePointer = false
            activePointsXY.removeAll(keepingCapacity: true)
            return []
        }

        if areaWidth > 0 && areaHeight > 0 {
            lastAreaWidth = areaWidth
            lastAreaHeight = areaHeight
            let (cx, cy) = clampPoint(x: x, y: y, width: areaWidth, height: areaHeight)
            let count = activePointsXY.count
            if count < 2 || activePointsXY[count - 2] != cx || activePointsXY[count - 1] != cy {
                activePointsXY.append(cx)
                activePointsXY.append(cy)
            }
        }

        let pointCount = activePointsXY.count / 2
        guard pointCount > 0 else {
            activePointsXY.removeAll(keepingCapacity: true)
            return []
        }

        completedPointsXY.append(contentsOf: activePointsXY)
        completedStrokeLengths.append(UInt32(pointCount))
        activePointsXY.removeAll(keepingCapacity: true)
        lastStrokeUpTimeMs = nowMs

        var outputs: [KeyTaoHandwritingModelOutput<KeyTag>] = []
        if let response = session.strokeUp() {
            applySessionResponse(response, trigger: .strokeUp, into: &outputs)
        }
        return outputs
    }

    public func onStrokeCancel(pointerID: Int) -> [KeyTaoHandwritingModelOutput<KeyTag>] {
        guard pointerID == activePointerID else { return [] }
        activePointerID = nil
        activePointsXY.removeAll(keepingCapacity: true)
        if ignoringActivePointer {
            ignoringActivePointer = false
            return []
        }
        var outputs: [KeyTaoHandwritingModelOutput<KeyTag>] = [.discardActivePadStroke]
        if let response = session.strokeCancel() {
            applySessionResponse(response, trigger: .strokeCancel, into: &outputs)
        }
        return outputs
    }

    // MARK: - Recognition, Timer, Candidate, Keys, Context

    public func onRecognitionResult(
        _ result: KeyTaoHandwritingRecognizeResult,
        rawJson: String?,
        nowMs: Int64
    ) -> [KeyTaoHandwritingModelOutput<KeyTag>] {
        // Contract Section 3: hosts must NEVER pass a cancelled: true response to recognitionResult.
        guard !result.cancelled else { return [] }
        guard result.generation == sessionState.generation else { return [] }

        // Never treat a transient "not_loaded" runtime state (e.g. concurrent unload) as empty "[]"
        // recognition candidates; instead keep strokes recoverable by reloading if visible & ready.
        if !result.ok && result.error == "not_loaded" {
            isModelLoaded = false
            if !completedStrokeLengths.isEmpty, lastAreaWidth > 0, lastAreaHeight > 0,
               case .ready = downloadState, isPadVisible, isKeyboardVisible, let path = verifiedModelPath {
                var outputs: [KeyTaoHandwritingModelOutput<KeyTag>] = []
                deferredRecognize = KeyTaoHandwritingRecognizeRequest(
                    generation: result.generation,
                    pointsXY: completedPointsXY,
                    strokeLengths: completedStrokeLengths,
                    areaWidth: lastAreaWidth,
                    areaHeight: lastAreaHeight,
                    maxCandidates: 10,
                    preferSimplified: true
                )
                if !isModelLoading {
                    beginModelLoad(path: path, into: &outputs)
                }
                return outputs
            }
            return []
        }

        let elapsedMs: UInt32
        if let upMs = lastStrokeUpTimeMs, nowMs >= upMs {
            elapsedMs = UInt32(min(Int64(UInt32.max), nowMs - upMs))
        } else {
            elapsedMs = 0
        }

        let payloadJson: String
        if !result.ok {
            payloadJson = "[]"
        } else if let rawJson {
            payloadJson = rawJson
        } else if let data = try? JSONEncoder().encode(result.candidates),
                  let encoded = String(data: data, encoding: .utf8) {
            payloadJson = encoded
        } else {
            payloadJson = "[]"
        }

        var outputs: [KeyTaoHandwritingModelOutput<KeyTag>] = []
        if let response = session.recognitionResult(
            generation: result.generation,
            candidatesJson: payloadJson,
            elapsedMs: elapsedMs
        ) {
            applySessionResponse(response, trigger: .other, into: &outputs)
        }
        return outputs
    }

    public func onAutoCommitTimerFired(generation: UInt64) -> [KeyTaoHandwritingModelOutput<KeyTag>] {
        var outputs: [KeyTaoHandwritingModelOutput<KeyTag>] = []
        if let response = session.timerFired(generation: generation) {
            applySessionResponse(response, trigger: .other, into: &outputs)
        }
        return outputs
    }

    public func onSelectCandidate(index: Int) -> [KeyTaoHandwritingModelOutput<KeyTag>] {
        guard index >= 0 else { return [] }
        var outputs: [KeyTaoHandwritingModelOutput<KeyTag>] = []
        if let response = session.selectCandidate(index: UInt32(index)) {
            applySessionResponse(response, trigger: .other, into: &outputs)
        }
        return outputs
    }

    public func onBackspace() -> [KeyTaoHandwritingModelOutput<KeyTag>] {
        var outputs: [KeyTaoHandwritingModelOutput<KeyTag>] = []
        if let response = session.backspace() {
            applySessionResponse(response, trigger: .backspace, into: &outputs)
        } else {
            outputs.append(.passthroughBackspace)
        }
        return outputs
    }

    public func onBeforeKeyCommit(key: KeyTag, nowMs: Int64) -> [KeyTaoHandwritingModelOutput<KeyTag>] {
        var outputs: [KeyTaoHandwritingModelOutput<KeyTag>] = []
        let wasWritingWithActiveStroke = (sessionState.phase == .writing) && (activePointerID != nil) && !ignoringActivePointer && !activePointsXY.isEmpty
        guard let response = session.beforeKeyCommit() else {
            outputs.append(.executeKey(key))
            return outputs
        }
        if wasWritingWithActiveStroke && response.effect == .wait {
            // Contract Section 4: finger still down -> finish active stroke into completed list,
            // ignore later lift/cancel of that touch.
            let pointCount = activePointsXY.count / 2
            completedPointsXY.append(contentsOf: activePointsXY)
            completedStrokeLengths.append(UInt32(pointCount))
            activePointsXY.removeAll(keepingCapacity: true)
            ignoringActivePointer = true
            lastStrokeUpTimeMs = nowMs
            outputs.append(.finishActivePadStroke)
        }
        applySessionResponse(response, trigger: .beforeKeyCommit(key), into: &outputs)
        return outputs
    }

    public func onInvalidateReplace() -> [KeyTaoHandwritingModelOutput<KeyTag>] {
        var outputs: [KeyTaoHandwritingModelOutput<KeyTag>] = []
        if let response = session.invalidateReplace() {
            applySessionResponse(response, trigger: .other, into: &outputs)
        }
        return outputs
    }

    public func onReset(discardPendingKeys: Bool = true) -> [KeyTaoHandwritingModelOutput<KeyTag>] {
        var outputs: [KeyTaoHandwritingModelOutput<KeyTag>] = []
        appendReset(discardPendingKeys: discardPendingKeys, into: &outputs)
        return outputs
    }

    // MARK: - Mandatory Host Response Order (Contract Section 4)

    private enum Trigger {
        case strokeDown
        case strokeUp
        case strokeCancel
        case backspace
        case beforeKeyCommit(KeyTag)
        case other
    }

    private func appendReset(
        discardPendingKeys: Bool,
        preserveActivePointer: Bool = false,
        into outputs: inout [KeyTaoHandwritingModelOutput<KeyTag>]
    ) {
        deferredRecognize = nil
        didRetryUnloadedLoad = false
        if discardPendingKeys {
            pendingKeys.removeAll(keepingCapacity: true)
        }
        let hadActive = !activePointsXY.isEmpty
        let hadCompleted = !completedStrokeLengths.isEmpty
        if preserveActivePointer && activePointerID != nil {
            ignoringActivePointer = true
        } else {
            activePointerID = nil
            ignoringActivePointer = false
        }
        activePointsXY.removeAll(keepingCapacity: true)
        completedPointsXY.removeAll(keepingCapacity: true)
        completedStrokeLengths.removeAll(keepingCapacity: true)

        if let response = session.reset() {
            if response.strokesCleared || hadCompleted || hadActive {
                outputs.append(.clearPadStrokes)
            }
            if !discardPendingKeys && response.flushPendingKeys && !pendingKeys.isEmpty {
                let drained = pendingKeys
                pendingKeys.removeAll(keepingCapacity: true)
                outputs.append(.replayPendingKeys(drained))
            }
            if response.cancelTimer {
                outputs.append(.cancelAutoCommitTimer)
            }
            syncSessionState(response.state, into: &outputs)
        } else {
            if hadCompleted || hadActive {
                outputs.append(.clearPadStrokes)
            }
            if !discardPendingKeys && !pendingKeys.isEmpty {
                let drained = pendingKeys
                pendingKeys.removeAll(keepingCapacity: true)
                outputs.append(.replayPendingKeys(drained))
            }
            outputs.append(.cancelAutoCommitTimer)
            syncSessionState(.idle, into: &outputs)
        }
    }

    private func applySessionResponse(
        _ response: KeyTaoHandwritingSessionResponse,
        trigger: Trigger,
        into outputs: inout [KeyTaoHandwritingModelOutput<KeyTag>]
    ) {
        if response.stale {
            return
        }

        // Step 1: Commit or Replace text in editor.
        switch response.effect {
        case .commit:
            if let text = response.text, !text.isEmpty {
                outputs.append(.commitText(text))
            }
        case .replace:
            if let text = response.text {
                outputs.append(.replaceText(
                    previousText: response.previousText ?? "",
                    deleteChars: response.deleteChars,
                    deleteUtf16: response.deleteUtf16,
                    text: text
                ))
            }
        case .none, .wait:
            break
        }

        // Step 2: Update pad strokes (strokesCleared XOR popStroke).
        let isStrokeDown: Bool
        if case .strokeDown = trigger { isStrokeDown = true } else { isStrokeDown = false }

        if response.strokesCleared {
            completedPointsXY.removeAll(keepingCapacity: true)
            completedStrokeLengths.removeAll(keepingCapacity: true)
            activePointsXY.removeAll(keepingCapacity: true)
            deferredRecognize = nil
            if activePointerID != nil && !isStrokeDown {
                ignoringActivePointer = true
            }
            outputs.append(.clearPadStrokes)
        } else if response.popStroke {
            if let lastLen = completedStrokeLengths.popLast() {
                let floatsToDrop = min(completedPointsXY.count, Int(lastLen) * 2)
                completedPointsXY.removeLast(floatsToDrop)
            }
            let hadActive = !activePointsXY.isEmpty
            activePointsXY.removeAll(keepingCapacity: true)
            if activePointerID != nil && !isStrokeDown {
                ignoringActivePointer = true
            }
            outputs.append(.popLastPadStroke)
            if hadActive {
                outputs.append(.discardActivePadStroke)
            }
        } else if !isStrokeDown && response.state.phase == .idle && activePointerID != nil && !ignoringActivePointer {
            // E.g. backspace pressed while drawing first stroke (strokeCount == 0 -> idle).
            let hadActive = !activePointsXY.isEmpty
            activePointsXY.removeAll(keepingCapacity: true)
            ignoringActivePointer = true
            if hadActive {
                outputs.append(.discardActivePadStroke)
            }
        }

        // Step 3: Replay kept keys in exact FIFO order if flushPendingKeys == true.
        if response.flushPendingKeys && !pendingKeys.isEmpty {
            let drained = pendingKeys
            pendingKeys.removeAll(keepingCapacity: true)
            outputs.append(.replayPendingKeys(drained))
        }

        // Step 4: Handle triggering event if still pending.
        switch trigger {
        case .backspace:
            if !response.consumed {
                outputs.append(.passthroughBackspace)
            }
        case .beforeKeyCommit(let key):
            if response.effect == .wait {
                pendingKeys.append(key)
            } else {
                outputs.append(.executeKey(key))
            }
        case .strokeDown, .strokeUp, .strokeCancel, .other:
            break
        }

        // Publish updated session state & candidates before timer/recognition triggers.
        syncSessionState(response.state, into: &outputs)

        // Step 5: Timers and recognition.
        if response.cancelTimer {
            outputs.append(.cancelAutoCommitTimer)
        }
        if let delayMs = response.autoCommitDelayMs {
            outputs.append(.startAutoCommitTimer(generation: response.state.generation, delayMs: delayMs))
        }
        if response.needRecognize && !completedStrokeLengths.isEmpty && lastAreaWidth > 0 && lastAreaHeight > 0 {
            let req = KeyTaoHandwritingRecognizeRequest(
                generation: response.state.generation,
                pointsXY: completedPointsXY,
                strokeLengths: completedStrokeLengths,
                areaWidth: lastAreaWidth,
                areaHeight: lastAreaHeight,
                maxCandidates: 10,
                preferSimplified: true
            )
            if isModelLoaded {
                deferredRecognize = nil
                outputs.append(.requestRecognize(req))
            } else {
                deferredRecognize = req
                if case .ready = downloadState, !isModelLoading, let path = verifiedModelPath {
                    beginModelLoad(path: path, into: &outputs)
                }
            }
        }
    }

    private func syncSessionState(
        _ next: KeyTaoHandwritingSessionState,
        into outputs: inout [KeyTaoHandwritingModelOutput<KeyTag>]
    ) {
        sessionState = next
        if next.candidates != lastPublishedCandidates
            || next.selectedIndex != lastPublishedSelectedIndex
            || next.replaceable != lastPublishedReplaceable {
            lastPublishedCandidates = next.candidates
            lastPublishedSelectedIndex = next.selectedIndex
            lastPublishedReplaceable = next.replaceable
            outputs.append(.updateCandidates(next.candidates, selectedIndex: next.selectedIndex, replaceable: next.replaceable))
        }
    }

    private func transitionDownloadState(
        _ next: KeyTaoHandwritingDownloadState,
        animateReadyFade: Bool,
        into outputs: inout [KeyTaoHandwritingModelOutput<KeyTag>]
    ) {
        guard next != downloadState || animateReadyFade else { return }
        downloadState = next
        outputs.append(.updatePadUIState(next, animateReadyFade: animateReadyFade))
    }

    private func clampPoint(x: Float, y: Float, width: Float, height: Float) -> (Float, Float) {
        let cx = min(max(x.isFinite ? x : 0, 0), width)
        let cy = min(max(y.isFinite ? y : 0, 0), height)
        return (cx, cy)
    }
}
