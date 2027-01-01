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
    public let widestWidth: CGFloat
    public let collapsedWidth: CGFloat
    public let isDraggingArea: Bool
    public let isWidened: Bool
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
        widestWidth: CGFloat? = nil,
        collapsedWidth: CGFloat,
        isDraggingArea: Bool = false,
        isWidened: Bool = false,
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
        self.widestWidth = widestWidth ?? openWidth
        self.collapsedWidth = collapsedWidth
        self.isDraggingArea = isDraggingArea
        self.isWidened = isWidened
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
        widestWidth: 0,
        collapsedWidth: 0,
        isDraggingArea: false,
        isWidened: false,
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

public struct KeyTaoCandidateAiAreaDragResult: Equatable {
    public let width: CGFloat
    public let scrollX: CGFloat
    public let moved: Bool
    public let targetWidened: Bool
    public let flingScrollVelocityX: CGFloat

    public init(
        width: CGFloat,
        scrollX: CGFloat,
        moved: Bool,
        targetWidened: Bool,
        flingScrollVelocityX: CGFloat
    ) {
        self.width = width
        self.scrollX = scrollX
        self.moved = moved
        self.targetWidened = targetWidened
        self.flingScrollVelocityX = flingScrollVelocityX
    }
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
    public static let firstCandidateReserveMaxRatio: CGFloat = 0.30
    public static let overlayWidthRatio: CGFloat = 0.50
    public static let minHandleWidth: CGFloat = 40
    public static let graceWindowMs: Int64 = 300
    public static let flickVelocityThreshold: CGFloat = 280
    public static let dragSlop: CGFloat = 6
    public static let motionDurationSeconds: Double = 0.16
    /// UIScrollView.DecelerationRate.normal = 0.998 / ms -> decay constant -1000 * ln(0.998).
    public static let scrollFlingDecayPerSecond: CGFloat = 2.002003
    public static let minFlingScrollVelocity: CGFloat = 60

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
    public private(set) var userWidened: Bool = false
    public private(set) var isInteractingWithSuggestions: Bool = false
    public private(set) var isDraggingHandle: Bool = false
    public private(set) var isDraggingArea: Bool = false
    public private(set) var areaScrollX: CGFloat = 0
    public private(set) var isLoading: Bool = false
    public private(set) var rowWidth: CGFloat = 0
    public private(set) var candidatesNaturalWidth: CGFloat = 0
    public private(set) var firstCandidateExtent: CGFloat = 0
    public private(set) var answersNeededWidth: CGFloat = 0
    public private(set) var hasCandidateRow: Bool = true
    public private(set) var appearedAtMs: Int64?
    public private(set) var previousUncoveredRightX: CGFloat = 0

    private var handleDragStartWidth: CGFloat = 0
    private var handleDragCurrentWidth: CGFloat = 0
    private var handleDragStartX: CGFloat = 0
    private var handleDragMoved: Bool = false
    private var areaDragStartX: CGFloat = 0
    private var areaDragAnchorX: CGFloat = 0
    private var areaDragDirRefX: CGFloat = 0
    private var areaDragStartWidth: CGFloat = 0
    private var areaDragStartScrollX: CGFloat = 0
    private var areaDragCurrentWidth: CGFloat = 0
    private var areaDragMoved: Bool = false
    private var areaDragLastDeltaX: CGFloat = 0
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
        hasCandidateRow: Bool = true,
        firstCandidateExtent: CGFloat? = nil,
        answersNeededWidth: CGFloat? = nil
    ) {
        self.rowWidth = max(0, rowWidth)
        self.candidatesNaturalWidth = max(0, candidatesNaturalWidth)
        self.hasCandidateRow = hasCandidateRow
        if let firstCandidateExtent {
            self.firstCandidateExtent = max(0, firstCandidateExtent)
        }
        if let answersNeededWidth {
            self.answersNeededWidth = max(0, answersNeededWidth)
        }
        if !hasCandidateRow || self.rowWidth < Self.minHandleWidth {
            resetWidenedState()
        } else {
            clampWidenedState()
        }
    }

    public mutating func setAnswersNeededWidth(_ width: CGFloat) {
        self.answersNeededWidth = max(0, width)
        clampWidenedState()
    }

    public mutating func setAreaScrollX(_ scrollX: CGFloat) {
        let maxScroll = typingWidthBounds().maxScrollAtWidest
        areaScrollX = max(0, min(maxScroll, scrollX))
    }

    public mutating func onRowHidden() {
        resetWidenedState()
    }

    private mutating func resetWidenedState() {
        userWidened = false
        isDraggingArea = false
        areaDragMoved = false
        areaScrollX = 0
    }

    private mutating func clampWidenedState() {
        let bounds = typingWidthBounds()
        if bounds.widest <= bounds.open + 0.5 {
            userWidened = false
        }
        if isDraggingArea {
            areaDragCurrentWidth = max(bounds.open, min(bounds.widest, areaDragCurrentWidth))
        }
        areaScrollX = max(0, min(bounds.maxScrollAtWidest, areaScrollX))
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
        resetWidenedState()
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
        resetWidenedState()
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
        resetWidenedState()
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
        resetWidenedState()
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
                resetWidenedState()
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

    /// Scrolling the candidate list immediately shrinks an expanded overlay AI area to `✦`,
    /// or returns a widened free-room AI area back to `open`.
    @discardableResult
    public mutating func onCandidateScrollStarted() -> Bool {
        let layout = currentLayout()
        guard layout.isVisible, !visibleSuggestions.isEmpty else {
            return false
        }
        if layout.placement == .freeRoom {
            guard userWidened || isDraggingArea else { return false }
            resetWidenedState()
            appearedAtMs = nil
            return true
        }
        guard layout.placement == .overlay, !layout.isCollapsed || userWidened || isDraggingArea else {
            return false
        }
        userCollapsed = true
        isDraggingHandle = false
        handleDragMoved = false
        resetWidenedState()
        appearedAtMs = nil
        return true
    }

    /// Tap on the `✦` handle:
    /// - Over a full row (overlay): while widened, shrinks straight to collapsed `✦` (forgetting widened state so next tap opens to `open`); otherwise toggles open/collapsed.
    /// - In free room: while widened, returns to `open`; from `open`, does not collapse (matches Android).
    @discardableResult
    public mutating func toggleHandle() -> Bool {
        let layout = currentLayout()
        guard layout.isVisible, !visibleSuggestions.isEmpty,
              layout.placement == .overlay || layout.placement == .freeRoom else {
            return false
        }
        let wasWidened = userWidened || isDraggingArea
        if layout.placement == .freeRoom && !wasWidened {
            return false
        }
        resetWidenedState()
        isDraggingHandle = false
        handleDragMoved = false
        appearedAtMs = nil
        if layout.placement == .freeRoom {
            userCollapsed = false
            return true
        }
        if layout.placement == .overlay && wasWidened {
            userCollapsed = true
            return true
        }
        userCollapsed.toggle()
        return true
    }

    public func isInGraceWindow(nowMs: Int64) -> Bool {
        let layout = currentLayout()
        guard layout.placement == .overlay,
              !layout.isCollapsed,
              !layout.isDraggingHandle,
              !layout.isDraggingArea,
              !layout.isWidened,
              let appeared = appearedAtMs else {
            return false
        }
        return nowMs >= appeared && (nowMs - appeared) < Self.graceWindowMs
    }

    public mutating func beginHandleDrag(atX x: CGFloat, nowMs: Int64? = nil) -> Bool {
        let layout = currentLayout()
        guard layout.isVisible, !visibleSuggestions.isEmpty,
              layout.placement == .overlay || layout.placement == .freeRoom else {
            return false
        }
        if let nowMs, isInGraceWindow(nowMs: nowMs) {
            return false
        }
        if layout.placement == .freeRoom && !userWidened && !isDraggingArea {
            return false
        }
        isDraggingArea = false
        areaDragMoved = false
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
        let minW = bounds.isFreeRoom ? bounds.open : bounds.collapsed
        let maxW = max(bounds.open, bounds.widest)
        handleDragCurrentWidth = max(minW, min(maxW, proposed))
    }

    /// Finishes handle drag; returns true if it ended open/widened, false if collapsed.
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
            _ = toggleHandle()
            return !userCollapsed
        }
        let bounds = typingWidthBounds()
        if bounds.isFreeRoom {
            let shouldWiden: Bool
            if bounds.widest <= bounds.open + 0.5 {
                shouldWiden = false
            } else if velocityX <= -Self.flickVelocityThreshold {
                shouldWiden = true
            } else if velocityX >= Self.flickVelocityThreshold {
                shouldWiden = false
            } else {
                shouldWiden = currentWidth >= (bounds.open + bounds.widest) * 0.5
            }
            userCollapsed = false
            userWidened = shouldWiden
            if !shouldWiden {
                areaScrollX = 0
            }
            return true
        }
        if currentWidth > bounds.open + 0.5 && bounds.widest > bounds.open + 0.5 {
            if velocityX >= Self.flickVelocityThreshold {
                userCollapsed = true
                resetWidenedState()
                return false
            }
            if velocityX <= -Self.flickVelocityThreshold {
                userCollapsed = false
                userWidened = true
                return true
            }
            let midpoint = (bounds.open + bounds.widest) * 0.5
            userCollapsed = false
            userWidened = currentWidth >= midpoint
            if !userWidened {
                areaScrollX = 0
            }
            return true
        }
        resetWidenedState()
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

    /// Starts a swipe inside the AI area (typing mode only).
    /// Finger left widens 1:1 to `widest` before scrolling; finger right scrolls back to 0 before narrowing to `open`.
    @discardableResult
    public mutating func beginAreaDrag(
        atX x: CGFloat,
        currentScrollX: CGFloat? = nil,
        currentDisplayedWidth: CGFloat? = nil,
        nowMs: Int64? = nil
    ) -> Bool {
        let layout = currentLayout()
        guard layout.isVisible, !visibleSuggestions.isEmpty,
              layout.placement == .overlay || layout.placement == .freeRoom,
              !layout.isCollapsed else {
            return false
        }
        if let nowMs, isInGraceWindow(nowMs: nowMs) {
            return false
        }
        let bounds = typingWidthBounds()
        let startW = max(bounds.open, min(bounds.widest, currentDisplayedWidth ?? layout.width))
        let startS = max(0, min(bounds.maxScrollAtWidest, currentScrollX ?? areaScrollX))
        isDraggingHandle = false
        handleDragMoved = false
        isDraggingArea = true
        areaDragStartX = x
        areaDragAnchorX = x
        areaDragDirRefX = x
        areaDragStartWidth = startW
        areaDragStartScrollX = startS
        areaDragCurrentWidth = startW
        areaScrollX = startS
        areaDragMoved = false
        areaDragLastDeltaX = 0
        return true
    }

    @discardableResult
    public mutating func updateAreaDrag(toX x: CGFloat) -> (width: CGFloat, scrollX: CGFloat) {
        guard isDraggingArea else {
            return (currentLayout().width, areaScrollX)
        }
        let totalDeltaX = x - areaDragStartX
        let stepDeltaX = x - areaDragDirRefX
        if abs(stepDeltaX) >= Self.dragSlop * 0.5 { // A finger that lifts trembles a little.
            areaDragLastDeltaX = stepDeltaX
            areaDragDirRefX = x
        }
        if !areaDragMoved && abs(totalDeltaX) >= Self.dragSlop {
            areaDragMoved = true
            appearedAtMs = nil
        }
        let bounds = typingWidthBounds()
        let room = max(0, bounds.widest - bounds.open)
        let maxTotal = room + bounds.maxScrollAtWidest
        if !areaDragMoved {
            areaDragCurrentWidth = max(bounds.open, min(bounds.widest, areaDragStartWidth))
            areaScrollX = max(0, min(bounds.maxScrollAtWidest, areaDragStartScrollX))
            return (areaDragCurrentWidth, areaScrollX)
        }
        let deltaFromAnchor = x - areaDragAnchorX
        let rawT = (areaDragStartWidth - bounds.open) + areaDragStartScrollX - deltaFromAnchor
        let clampedT = max(0, min(maxTotal, rawT))
        let nextWidth = bounds.open + min(room, clampedT)
        let nextScroll = max(0, clampedT - room)
        areaDragCurrentWidth = nextWidth
        areaScrollX = nextScroll
        if clampedT != rawT {
            areaDragAnchorX = x
            areaDragStartWidth = nextWidth
            areaDragStartScrollX = nextScroll
        }
        return (nextWidth, nextScroll)
    }

    /// Finishes an area swipe:
    /// - Moved left, or answers are scrolled -> glide to `widest` (carrying remaining fling velocity into scroll).
    /// - Moved right at the start (scroll == 0) -> glide to `open`.
    @discardableResult
    public mutating func endAreaDrag(velocityX: CGFloat = 0) -> KeyTaoCandidateAiAreaDragResult {
        let bounds = typingWidthBounds()
        guard isDraggingArea else {
            return KeyTaoCandidateAiAreaDragResult(
                width: currentLayout().width,
                scrollX: areaScrollX,
                moved: false,
                targetWidened: userWidened && bounds.widest > bounds.open + 0.5,
                flingScrollVelocityX: 0
            )
        }
        let moved = areaDragMoved
        let currentWidth = max(bounds.open, min(bounds.widest, areaDragCurrentWidth))
        let currentScroll = max(0, min(bounds.maxScrollAtWidest, areaScrollX))
        let totalDeltaX = areaDragLastDeltaX
        isDraggingArea = false
        areaDragMoved = false
        guard moved else {
            return KeyTaoCandidateAiAreaDragResult(
                width: currentLayout().width,
                scrollX: currentScroll,
                moved: false,
                targetWidened: userWidened && bounds.widest > bounds.open + 0.5,
                flingScrollVelocityX: 0
            )
        }
        let canWiden = bounds.widest > bounds.open + 0.5
        let shouldWiden = canWiden && (totalDeltaX < 0 || currentScroll > 0.5)
        userWidened = shouldWiden
        areaScrollX = (shouldWiden || !canWiden) ? currentScroll : 0

        let flingScrollVel: CGFloat
        if bounds.maxScrollAtWidest > 0.5 && (shouldWiden || !canWiden) {
            let scrollVel = -velocityX
            if scrollVel > 0 {
                let remainingWidth = max(0, bounds.widest - currentWidth)
                let adjusted = scrollVel - remainingWidth * Self.scrollFlingDecayPerSecond
                flingScrollVel = (adjusted >= Self.minFlingScrollVelocity && areaScrollX < bounds.maxScrollAtWidest - 0.5)
                    ? adjusted : 0
            } else if scrollVel < 0 && areaScrollX > 0.5 {
                flingScrollVel = abs(scrollVel) >= Self.minFlingScrollVelocity ? scrollVel : 0
            } else {
                flingScrollVel = 0
            }
        } else {
            flingScrollVel = 0
        }

        let targetWidth = shouldWiden ? bounds.widest : bounds.open
        return KeyTaoCandidateAiAreaDragResult(
            width: targetWidth,
            scrollX: areaScrollX,
            moved: true,
            targetWidened: shouldWiden,
            flingScrollVelocityX: flingScrollVel
        )
    }

    public mutating func cancelAreaDrag() {
        guard isDraggingArea else { return }
        let bounds = typingWidthBounds()
        isDraggingArea = false
        areaDragMoved = false
        if bounds.widest <= bounds.open + 0.5 {
            userWidened = false
        } else if areaScrollX > 0.5 {
            userWidened = true
        }
        areaScrollX = max(0, min(bounds.maxScrollAtWidest, areaScrollX))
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
                widestWidth: rowWidth,
                collapsedWidth: min(rowWidth, Self.minHandleWidth),
                isDraggingArea: false,
                isWidened: false,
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
            let collapsed = waiting ? !bounds.isFreeRoom : (!bounds.isFreeRoom && userCollapsed && !isDraggingHandle)
            let draggingHandle = !waiting && isDraggingHandle
            let draggingArea = !waiting && !collapsed && !draggingHandle && isDraggingArea
            let canWiden = bounds.widest > bounds.open + 0.5
            let widened = !waiting && !collapsed && !draggingHandle && !draggingArea && userWidened && canWiden
            let width: CGFloat
            if draggingHandle {
                width = max(bounds.collapsed, min(bounds.widest, handleDragCurrentWidth))
            } else if draggingArea {
                width = max(bounds.open, min(bounds.widest, areaDragCurrentWidth))
            } else if collapsed {
                width = bounds.collapsed
            } else if widened {
                width = bounds.widest
            } else {
                width = bounds.open
            }
            let showsChips = !waiting && !collapsed && (!draggingHandle || width > bounds.collapsed + 1)
            let coveringCandidates = (placement == .overlay) || (!waiting && placement == .freeRoom && width > bounds.open + 0.5)
            // Rule 5: candidates do not move when widening; trailing padding stays that of `open`.
            let extraPadding: CGFloat = (!waiting && placement == .overlay) ? min(width, bounds.open) : 0
            return KeyTaoCandidateAiRowLayout(
                placement: placement,
                isVisible: true,
                isCollapsed: collapsed,
                isDraggingHandle: draggingHandle,
                width: width,
                openWidth: bounds.open,
                widestWidth: bounds.widest,
                collapsedWidth: bounds.collapsed,
                isDraggingArea: draggingArea,
                isWidened: widened || (draggingArea && width > bounds.open + 0.5),
                showsSoftEdge: coveringCandidates,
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
           !layout.isDraggingArea,
           !layout.isWidened,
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

    private func typingWidthBounds() -> (isFreeRoom: Bool, collapsed: CGFloat, open: CGFloat, widest: CGFloat, maxScrollAtWidest: CGFloat) {
        let collapsed = min(rowWidth, Self.minHandleWidth)
        let freeWidth = max(0, rowWidth - candidatesNaturalWidth)
        let isFreeRoom = freeWidth > rowWidth * Self.freeRoomRatioThreshold
        let open: CGFloat
        if isFreeRoom {
            open = max(collapsed, freeWidth)
        } else {
            open = max(collapsed, rowWidth * Self.overlayWidthRatio)
        }
        let reserve = min(max(0, firstCandidateExtent), rowWidth * Self.firstCandidateReserveMaxRatio)
        let maxByReserve = max(0, rowWidth - reserve)
        let needed = max(0, answersNeededWidth)
        let widest = min(rowWidth, max(open, min(maxByReserve, needed)))
        let maxScrollAtWidest = max(0, needed - widest)
        return (isFreeRoom, collapsed, open, widest, maxScrollAtWidest)
    }

    private mutating func applyTypingArrival(_ arrival: PendingArrival, nowMs: Int64) {
        let sameAnswers = arrival.suggestions == visibleSuggestions
            && arrival.code == visibleSuggestionsCode
            && arrival.predictionSource == predictionSource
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
        if !sameAnswers {
            resetWidenedState()
        }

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
