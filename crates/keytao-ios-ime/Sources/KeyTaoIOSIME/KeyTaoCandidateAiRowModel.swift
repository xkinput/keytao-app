import CoreGraphics
import Foundation

public enum KeyTaoCandidateAiPlacement: Equatable {
    case hidden
    case freeRoom
    case overlay
    case afterCommit
}

public struct KeyTaoCandidateAiItem: Equatable {
    public let index: Int
    public let text: String
    public let replace: String?
    public let deleteChars: Int?
    public let replaceTail: String?

    public init(
        index: Int,
        text: String,
        replace: String? = nil,
        deleteChars: Int? = nil,
        replaceTail: String? = nil
    ) {
        self.index = index
        self.text = text
        self.replace = replace
        self.deleteChars = deleteChars
        self.replaceTail = replaceTail
    }
}

public struct KeyTaoCandidateSlot: Equatable {
    public let index: Int
    public let minX: CGFloat
    public let maxX: CGFloat

    public init(index: Int, minX: CGFloat, maxX: CGFloat) {
        self.index = index
        self.minX = minX
        self.maxX = maxX
    }

    public func contains(_ x: CGFloat) -> Bool {
        x >= minX && x < maxX
    }
}

public struct KeyTaoCandidateAiRowLayout: Equatable {
    public let placement: KeyTaoCandidateAiPlacement
    public let isVisible: Bool
    public let isCollapsed: Bool
    public let isDraggingHandle: Bool
    public let width: CGFloat
    public let openWidth: CGFloat
    public let collapsedWidth: CGFloat
    public let showsSoftEdge: Bool
    public let showsCloseButton: Bool
    public let showsChips: Bool
    public let extraCandidateTrailingPadding: CGFloat
    public let heightDelta: CGFloat
    public let shouldPulseSparkle: Bool
    public let predictionSource: String?

    public var usesHabitSparkleColor: Bool {
        placement == .afterCommit && predictionSource == "habit" && !shouldPulseSparkle
    }

    public var canForgetSuggestion: Bool {
        placement == .afterCommit && (predictionSource == "habit" || predictionSource == "mixed")
    }

    public init(
        placement: KeyTaoCandidateAiPlacement,
        isVisible: Bool,
        isCollapsed: Bool,
        isDraggingHandle: Bool,
        width: CGFloat,
        openWidth: CGFloat,
        collapsedWidth: CGFloat,
        showsSoftEdge: Bool,
        showsCloseButton: Bool,
        showsChips: Bool,
        extraCandidateTrailingPadding: CGFloat,
        heightDelta: CGFloat,
        shouldPulseSparkle: Bool,
        predictionSource: String? = nil
    ) {
        self.placement = placement
        self.isVisible = isVisible
        self.isCollapsed = isCollapsed
        self.isDraggingHandle = isDraggingHandle
        self.width = width
        self.openWidth = openWidth
        self.collapsedWidth = collapsedWidth
        self.showsSoftEdge = showsSoftEdge
        self.showsCloseButton = showsCloseButton
        self.showsChips = showsChips
        self.extraCandidateTrailingPadding = extraCandidateTrailingPadding
        self.heightDelta = heightDelta
        self.shouldPulseSparkle = shouldPulseSparkle
        self.predictionSource = predictionSource
    }

    public static let hidden = KeyTaoCandidateAiRowLayout(
        placement: .hidden,
        isVisible: false,
        isCollapsed: false,
        isDraggingHandle: false,
        width: 0,
        openWidth: 0,
        collapsedWidth: 0,
        showsSoftEdge: false,
        showsCloseButton: false,
        showsChips: false,
        extraCandidateTrailingPadding: 0,
        heightDelta: 0,
        shouldPulseSparkle: false,
        predictionSource: nil
    )
}

public enum KeyTaoCandidateAiTapResult: Equatable {
    case none
    case candidate(Int)
    case suggestion(Int)
    case toggleHandle
    case dismiss
}

public enum KeyTaoKeyboardTopBarInset {
    /// AI suggestions live inside the candidate row and never raise the keyboard
    /// or alter its reported insets, whether typing or after a commit.
    public static func topInset(
        aiLiveHeight: CGFloat,
        hasTypingAiSuggestions: Bool,
        hasAfterCommitAiSuggestions: Bool,
        wordCardHeight: CGFloat = 0
    ) -> CGFloat {
        _ = hasTypingAiSuggestions
        _ = hasAfterCommitAiSuggestions
        return max(0, max(aiLiveHeight, wordCardHeight))
    }
}

public struct KeyTaoCandidateAiRowModel {
    public static let freeRoomRatioThreshold: CGFloat = 0.30
    public static let overlayWidthRatio: CGFloat = 0.50
    public static let minHandleWidth: CGFloat = 40
    public static let graceWindowMs: Int64 = 300
    public static let flickVelocityThreshold: CGFloat = 280
    public static let dragSlop: CGFloat = 6
    public static let motionDurationSeconds: Double = 0.16

    public enum Mode: Equatable {
        case none
        case typing
        case afterCommit
    }

    private struct PendingArrival: Equatable {
        let suggestions: [KeyTaoCandidateAiItem]
        let code: String
        let generation: UInt64
        let revealAtMs: Int64
        let predictionSource: String?
    }

    public var delayMs: Int64
    public private(set) var compositionActive: Bool = false
    public private(set) var currentCode: String = ""
    public private(set) var codeGeneration: UInt64 = 0
    public private(set) var lastKeyPressTimeMs: Int64 = 0
    public private(set) var mode: Mode = .none
    public private(set) var visibleSuggestions: [KeyTaoCandidateAiItem] = []
    public private(set) var visibleSuggestionsCode: String = ""
    public private(set) var visibleSuggestionsGeneration: UInt64 = 0
    public private(set) var predictionSource: String? = nil
    public private(set) var predictionInUse: Bool = false
    public private(set) var userCollapsed: Bool = false
    public private(set) var isInteractingWithSuggestions: Bool = false
    public private(set) var isDraggingHandle: Bool = false
    public private(set) var isLoading: Bool = false
    public private(set) var rowWidth: CGFloat = 0
    public private(set) var candidatesNaturalWidth: CGFloat = 0
    public private(set) var hasCandidateRow: Bool = true
    public private(set) var appearedAtMs: Int64?
    public private(set) var previousUncoveredRightX: CGFloat = 0

    private var handleDragStartWidth: CGFloat = 0
    private var handleDragCurrentWidth: CGFloat = 0
    private var handleDragStartX: CGFloat = 0
    private var handleDragMoved: Bool = false
    private var pendingDelayed: PendingArrival?
    private var deferredWhileInteracting: PendingArrival?

    public init(delayMs: Int64 = 0) {
        self.delayMs = max(0, delayMs)
    }

    public var hasPendingDelayedSuggestions: Bool {
        pendingDelayed != nil
    }

    public var hasDeferredSuggestions: Bool {
        deferredWhileInteracting != nil
    }

    public mutating func setGeometry(
        rowWidth: CGFloat,
        candidatesNaturalWidth: CGFloat,
        hasCandidateRow: Bool = true
    ) {
        self.rowWidth = max(0, rowWidth)
        self.candidatesNaturalWidth = max(0, candidatesNaturalWidth)
        self.hasCandidateRow = hasCandidateRow
    }

    public mutating func setLoading(_ loading: Bool) {
        isLoading = loading
    }

    /// Record a key press during composition: stale suggestions disappear immediately,
    /// while `userCollapsed` is preserved until the composition ends.
    public mutating func onKeyPressed(newCode: String, nowMs: Int64) {
        compositionActive = true
        currentCode = newCode
        codeGeneration &+= 1
        lastKeyPressTimeMs = nowMs
        mode = .typing
        visibleSuggestions = []
        visibleSuggestionsCode = ""
        visibleSuggestionsGeneration = codeGeneration
        predictionSource = nil
        predictionInUse = false
        pendingDelayed = nil
        deferredWhileInteracting = nil
        isInteractingWithSuggestions = false
        isDraggingHandle = false
        handleDragMoved = false
        appearedAtMs = nil
    }

    /// Deliver suggestions fetched for `(code, generation)`.
    /// Stale deliveries are dropped; deliveries before `delayMs` wait until `tick(nowMs:)`;
    /// deliveries while the user is pressing/scrolling suggestions wait until interaction ends.
    public mutating func onSuggestionsArrived(
        _ suggestions: [KeyTaoCandidateAiItem],
        forCode code: String,
        generation: UInt64? = nil,
        predictionSource: String? = nil,
        nowMs: Int64
    ) {
        guard compositionActive, mode == .typing else { return }
        if code != currentCode { return }
        if let generation, generation != codeGeneration { return }
        let targetGeneration = generation ?? codeGeneration
        let revealAt = lastKeyPressTimeMs + delayMs
        let arrival = PendingArrival(
            suggestions: suggestions,
            code: code,
            generation: targetGeneration,
            revealAtMs: revealAt,
            predictionSource: predictionSource
        )
        if isInteractingWithSuggestions {
            deferredWhileInteracting = arrival
            return
        }
        if nowMs < revealAt {
            pendingDelayed = arrival
            return
        }
        applyTypingArrival(arrival, nowMs: nowMs)
    }

    /// Advance time so delayed suggestions can appear once no newer key followed.
    @discardableResult
    public mutating func tick(nowMs: Int64) -> Bool {
        guard let pending = pendingDelayed else { return false }
        guard compositionActive, mode == .typing,
              pending.code == currentCode, pending.generation == codeGeneration else {
            pendingDelayed = nil
            return false
        }
        guard nowMs >= pending.revealAtMs else { return false }
        if isInteractingWithSuggestions {
            deferredWhileInteracting = pending
            pendingDelayed = nil
            return false
        }
        pendingDelayed = nil
        applyTypingArrival(pending, nowMs: nowMs)
        return true
    }

    @discardableResult
    public mutating func markPredictionInUse() -> Bool {
        guard mode == .afterCommit, !visibleSuggestions.isEmpty, !predictionInUse else { return false }
        predictionInUse = true
        return true
    }

    /// Enter post-commit suggestion mode (replaces the full toolbar row).
    public mutating func showAfterCommit(
        suggestions: [KeyTaoCandidateAiItem],
        predictionSource: String? = nil,
        nowMs: Int64,
        isAsyncPredictionUpdate: Bool = false
    ) {
        _ = nowMs
        if isAsyncPredictionUpdate && mode == .afterCommit && predictionInUse && !suggestions.isEmpty {
            return
        }
        compositionActive = false
        currentCode = ""
        codeGeneration &+= 1
        userCollapsed = false
        pendingDelayed = nil
        deferredWhileInteracting = nil
        isDraggingHandle = false
        handleDragMoved = false
        appearedAtMs = nil
        if !isAsyncPredictionUpdate && !isInteractingWithSuggestions {
            predictionInUse = false
        }
        if suggestions.isEmpty {
            if isInteractingWithSuggestions && !visibleSuggestions.isEmpty {
                mode = .afterCommit
                deferredWhileInteracting = PendingArrival(
                    suggestions: [],
                    code: "",
                    generation: codeGeneration,
                    revealAtMs: 0,
                    predictionSource: nil
                )
            } else {
                mode = .none
                visibleSuggestions = []
                visibleSuggestionsCode = ""
                self.predictionSource = nil
                predictionInUse = false
                isInteractingWithSuggestions = false
            }
        } else {
            mode = .afterCommit
            if isInteractingWithSuggestions && !visibleSuggestions.isEmpty {
                deferredWhileInteracting = PendingArrival(
                    suggestions: suggestions,
                    code: "",
                    generation: codeGeneration,
                    revealAtMs: 0,
                    predictionSource: predictionSource
                )
            } else {
                visibleSuggestions = suggestions
                visibleSuggestionsCode = ""
                visibleSuggestionsGeneration = codeGeneration
                self.predictionSource = predictionSource
            }
        }
    }

    public mutating func dismissAfterCommit() {
        guard mode == .afterCommit else { return }
        mode = .none
        visibleSuggestions = []
        visibleSuggestionsCode = ""
        predictionSource = nil
        predictionInUse = false
        deferredWhileInteracting = nil
        isInteractingWithSuggestions = false
        isDraggingHandle = false
        appearedAtMs = nil
    }

    public mutating func endComposition() {
        compositionActive = false
        currentCode = ""
        codeGeneration &+= 1
        mode = .none
        visibleSuggestions = []
        visibleSuggestionsCode = ""
        predictionSource = nil
        predictionInUse = false
        userCollapsed = false
        pendingDelayed = nil
        deferredWhileInteracting = nil
        isInteractingWithSuggestions = false
        isDraggingHandle = false
        handleDragMoved = false
        appearedAtMs = nil
    }

    /// Synchronize directly from engine state snapshots (where Rust handles delay/key staleness).
    public mutating func syncEngineState(
        composing: Bool,
        code: String,
        postCommit: Bool,
        suggestions: [KeyTaoCandidateAiItem],
        loading: Bool,
        predictionSource: String? = nil,
        nowMs: Int64,
        isAsyncPredictionUpdate: Bool = false
    ) {
        isLoading = loading
        if postCommit {
            showAfterCommit(
                suggestions: suggestions,
                predictionSource: predictionSource,
                nowMs: nowMs,
                isAsyncPredictionUpdate: isAsyncPredictionUpdate
            )
            return
        }
        if !composing {
            if mode == .afterCommit && isInteractingWithSuggestions && !visibleSuggestions.isEmpty {
                deferredWhileInteracting = PendingArrival(
                    suggestions: [],
                    code: "",
                    generation: codeGeneration,
                    revealAtMs: 0,
                    predictionSource: nil
                )
                return
            }
            if compositionActive || mode != .none {
                endComposition()
            }
            return
        }
        if !compositionActive || code != currentCode {
            onKeyPressed(newCode: code, nowMs: nowMs)
        }
        if suggestions.isEmpty {
            if !isInteractingWithSuggestions {
                visibleSuggestions = []
                visibleSuggestionsCode = ""
                self.predictionSource = nil
                appearedAtMs = nil
            } else {
                deferredWhileInteracting = PendingArrival(
                    suggestions: [],
                    code: code,
                    generation: codeGeneration,
                    revealAtMs: nowMs,
                    predictionSource: nil
                )
            }
        } else if suggestions != visibleSuggestions || visibleSuggestionsCode != code || self.predictionSource != predictionSource {
            onSuggestionsArrived(
                suggestions,
                forCode: code,
                generation: codeGeneration,
                predictionSource: predictionSource,
                nowMs: nowMs
            )
        }
    }

    public mutating func beginSuggestionInteraction() {
        guard !visibleSuggestions.isEmpty else { return }
        isInteractingWithSuggestions = true
    }

    public mutating func endSuggestionInteraction(nowMs: Int64) {
        guard isInteractingWithSuggestions else { return }
        isInteractingWithSuggestions = false
        guard let deferred = deferredWhileInteracting else { return }
        deferredWhileInteracting = nil
        if mode == .afterCommit && deferred.code.isEmpty {
            if predictionInUse && !deferred.suggestions.isEmpty {
                return
            }
            visibleSuggestions = deferred.suggestions
            predictionSource = deferred.predictionSource
            if visibleSuggestions.isEmpty {
                mode = .none
                predictionSource = nil
                predictionInUse = false
            }
            return
        }
        if compositionActive, mode == .typing,
           deferred.code == currentCode, deferred.generation == codeGeneration {
            if nowMs < deferred.revealAtMs {
                pendingDelayed = deferred
            } else {
                applyTypingArrival(deferred, nowMs: nowMs)
            }
        }
    }

    /// Scrolling the candidate list immediately shrinks an expanded overlay AI area to `✦`.
    @discardableResult
    public mutating func onCandidateScrollStarted() -> Bool {
        let layout = currentLayout()
        guard layout.isVisible, layout.placement == .overlay, !layout.isCollapsed else {
            return false
        }
        userCollapsed = true
        isDraggingHandle = false
        handleDragMoved = false
        appearedAtMs = nil
        return true
    }

    /// Tap on the `✦` handle toggles open/shrunk without triggering the arrival grace window.
    @discardableResult
    public mutating func toggleHandle() -> Bool {
        let layout = currentLayout()
        guard layout.isVisible, !visibleSuggestions.isEmpty,
              layout.placement == .overlay || layout.placement == .freeRoom else {
            return false
        }
        userCollapsed.toggle()
        isDraggingHandle = false
        handleDragMoved = false
        appearedAtMs = nil
        return true
    }

    public mutating func beginHandleDrag(atX x: CGFloat) -> Bool {
        let layout = currentLayout()
        guard layout.isVisible, !visibleSuggestions.isEmpty,
              layout.placement == .overlay || layout.placement == .freeRoom else {
            return false
        }
        isDraggingHandle = true
        handleDragStartX = x
        handleDragStartWidth = layout.width
        handleDragCurrentWidth = layout.width
        handleDragMoved = false
        return true
    }

    public mutating func updateHandleDrag(toX x: CGFloat) {
        guard isDraggingHandle else { return }
        let deltaX = x - handleDragStartX
        if !handleDragMoved && abs(deltaX) >= Self.dragSlop {
            handleDragMoved = true
        }
        let bounds = typingWidthBounds()
        let proposed = handleDragStartWidth - deltaX
        handleDragCurrentWidth = max(bounds.collapsed, min(bounds.open, proposed))
    }

    /// Finishes handle drag; returns true if it ended open, false if collapsed.
    /// `velocityX` is in pt/s: negative = leftward (opening), positive = rightward (closing).
    @discardableResult
    public mutating func endHandleDrag(velocityX: CGFloat) -> Bool {
        guard isDraggingHandle else { return !userCollapsed }
        let moved = handleDragMoved
        let currentWidth = handleDragCurrentWidth
        isDraggingHandle = false
        handleDragMoved = false
        appearedAtMs = nil
        if !moved {
            userCollapsed.toggle()
            return !userCollapsed
        }
        let bounds = typingWidthBounds()
        let shouldOpen: Bool
        if abs(velocityX) >= Self.flickVelocityThreshold {
            shouldOpen = velocityX < 0
        } else {
            let midpoint = (bounds.collapsed + bounds.open) * 0.5
            shouldOpen = currentWidth >= midpoint
        }
        userCollapsed = !shouldOpen
        return shouldOpen
    }

    public mutating func cancelHandleDrag() {
        isDraggingHandle = false
        handleDragMoved = false
    }

    public func currentLayout() -> KeyTaoCandidateAiRowLayout {
        guard hasCandidateRow, rowWidth >= Self.minHandleWidth else { return .hidden }
        switch mode {
        case .none:
            return .hidden
        case .afterCommit:
            guard !visibleSuggestions.isEmpty else { return .hidden }
            return KeyTaoCandidateAiRowLayout(
                placement: .afterCommit,
                isVisible: true,
                isCollapsed: false,
                isDraggingHandle: false,
                width: rowWidth,
                openWidth: rowWidth,
                collapsedWidth: min(rowWidth, Self.minHandleWidth),
                showsSoftEdge: false,
                showsCloseButton: true,
                showsChips: true,
                extraCandidateTrailingPadding: 0,
                heightDelta: 0,
                shouldPulseSparkle: isLoading,
                predictionSource: predictionSource
            )
        case .typing:
            let waiting = visibleSuggestions.isEmpty
            if waiting {
                guard compositionActive, isLoading else { return .hidden }
            } else {
                guard visibleSuggestionsCode == currentCode,
                      visibleSuggestionsGeneration == codeGeneration else {
                    return .hidden
                }
            }
            let bounds = typingWidthBounds()
            let placement: KeyTaoCandidateAiPlacement = bounds.isFreeRoom ? .freeRoom : .overlay
            // In free room the waiting `✦` already stands where the answer opens, as on Android;
            // in a full row it covers only its own width.
            let collapsed = waiting ? !bounds.isFreeRoom : (userCollapsed && !isDraggingHandle)
            let dragging = !waiting && isDraggingHandle
            let width: CGFloat
            if dragging {
                width = max(bounds.collapsed, min(bounds.open, handleDragCurrentWidth))
            } else {
                width = collapsed ? bounds.collapsed : bounds.open
            }
            let showsChips = !waiting && !collapsed && (!dragging || width > bounds.collapsed + 1)
            let extraPadding: CGFloat = (!waiting && placement == .overlay) ? width : 0
            return KeyTaoCandidateAiRowLayout(
                placement: placement,
                isVisible: true,
                isCollapsed: collapsed,
                isDraggingHandle: dragging,
                width: width,
                openWidth: bounds.open,
                collapsedWidth: bounds.collapsed,
                showsSoftEdge: placement == .overlay,
                showsCloseButton: false,
                showsChips: showsChips,
                extraCandidateTrailingPadding: extraPadding,
                heightDelta: 0,
                shouldPulseSparkle: isLoading,
                predictionSource: predictionSource
            )
        }
    }

    /// Resolve a tap at `tapX` (relative to the candidate viewport's left edge, in `[0, rowWidth]`),
    /// honoring the 300 ms grace window after automatic appearance in overlay mode.
    public func resolveTap(
        atX tapX: CGFloat,
        touchDownTimeMs: Int64,
        candidates: [KeyTaoCandidateSlot],
        tappedHandle: Bool = false,
        tappedSuggestionIndex: Int? = nil,
        tappedClose: Bool = false
    ) -> KeyTaoCandidateAiTapResult {
        let layout = currentLayout()
        guard layout.isVisible, !visibleSuggestions.isEmpty else {
            if let hit = candidates.first(where: { $0.contains(tapX) }) {
                return .candidate(hit.index)
            }
            return .none
        }
        if layout.placement == .afterCommit {
            if tappedClose { return .dismiss }
            if let s = tappedSuggestionIndex, visibleSuggestions.indices.contains(s) {
                return .suggestion(s)
            }
            return .none
        }
        let aiLeftX = rowWidth - layout.width
        if tapX < aiLeftX {
            if let hit = candidates.first(where: { $0.contains(tapX) }) {
                return .candidate(hit.index)
            }
            return .none
        }
        if layout.placement == .overlay,
           !layout.isCollapsed,
           !layout.isDraggingHandle,
           let appeared = appearedAtMs,
           touchDownTimeMs >= appeared,
           touchDownTimeMs - appeared < Self.graceWindowMs,
           tapX < previousUncoveredRightX,
           let underlying = candidates.first(where: { $0.contains(tapX) }) {
            return .candidate(underlying.index)
        }
        if tappedHandle {
            return .toggleHandle
        }
        if layout.showsChips,
           let s = tappedSuggestionIndex,
           visibleSuggestions.indices.contains(s) {
            return .suggestion(s)
        }
        return .none
    }

    private func typingWidthBounds() -> (isFreeRoom: Bool, collapsed: CGFloat, open: CGFloat) {
        let collapsed = min(rowWidth, Self.minHandleWidth)
        let freeWidth = max(0, rowWidth - candidatesNaturalWidth)
        let isFreeRoom = freeWidth > rowWidth * Self.freeRoomRatioThreshold
        let open: CGFloat
        if isFreeRoom {
            open = max(collapsed, freeWidth)
        } else {
            open = max(collapsed, rowWidth * Self.overlayWidthRatio)
        }
        return (isFreeRoom, collapsed, open)
    }

    private mutating func applyTypingArrival(_ arrival: PendingArrival, nowMs: Int64) {
        let priorLayout = currentLayout()
        // A waiting `✦` lets taps through, so it does not count as covering candidates.
        let priorCovering = !visibleSuggestions.isEmpty
            && priorLayout.isVisible && priorLayout.placement == .overlay
        let priorUncoveredRight: CGFloat = priorCovering
            ? max(0, rowWidth - priorLayout.width)
            : rowWidth

        visibleSuggestions = arrival.suggestions
        visibleSuggestionsCode = arrival.code
        visibleSuggestionsGeneration = arrival.generation
        predictionSource = arrival.predictionSource

        let nextLayout = currentLayout()
        let nowCoveringOpen = nextLayout.isVisible
            && nextLayout.placement == .overlay
            && !nextLayout.isCollapsed
        if nowCoveringOpen && (!priorCovering || priorLayout.isCollapsed) {
            appearedAtMs = nowMs
            previousUncoveredRightX = priorUncoveredRight
        } else if !nowCoveringOpen {
            appearedAtMs = nil
        }
    }
}
