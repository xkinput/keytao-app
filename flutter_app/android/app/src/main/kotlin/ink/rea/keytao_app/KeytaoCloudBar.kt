package ink.rea.keytao_app

import android.graphics.Paint
import android.graphics.Typeface
import android.os.Build
import android.util.TypedValue
import android.widget.TextView
import kotlin.math.abs
import kotlin.math.roundToInt

internal data class CloudBarBounds(val left: Int, val top: Int, val right: Int, val bottom: Int)

internal data class FixedHeightFontMetrics(
    val top: Float,
    val ascent: Float,
    val descent: Float,
    val bottom: Float,
)

internal data class FixedHeightTextLayout(
    val textSizePx: Float,
    val includeFontPadding: Boolean,
    val lineHeightPx: Float,
    val topOffsetPx: Float,
    val baselinePx: Float,
    val bottomOffsetPx: Float,
)

private const val FIXED_HEIGHT_MAX_LINE_RATIO = 0.86f
private const val FIXED_HEIGHT_MAX_TEXT_RATIO = 0.68f

internal fun fitFixedHeightText(
    desiredTextSizePx: Float,
    boxHeightPx: Float,
    metricsAtDesiredSize: FixedHeightFontMetrics,
): FixedHeightTextLayout {
    val safeBox = boxHeightPx.coerceAtLeast(1f)
    val safeDesired = desiredTextSizePx.coerceAtLeast(1f)
    val ascentPerEm = (-metricsAtDesiredSize.ascent / safeDesired).coerceAtLeast(0f)
    val descentPerEm = (metricsAtDesiredSize.descent / safeDesired).coerceAtLeast(0f)
    val linePerEm = (ascentPerEm + descentPerEm).takeIf { it > 0.01f } ?: 1.2f

    val maxLineHeight = safeBox * FIXED_HEIGHT_MAX_LINE_RATIO
    val maxTextByLine = maxLineHeight / linePerEm
    val maxTextByEm = safeBox * FIXED_HEIGHT_MAX_TEXT_RATIO
    val fittedTextSize = minOf(safeDesired, maxTextByLine, maxTextByEm).coerceAtLeast(1f)

    val lineHeight = fittedTextSize * linePerEm
    val topOffset = ((safeBox - lineHeight) * 0.5f).coerceAtLeast(0f)
    val baseline = topOffset + fittedTextSize * ascentPerEm
    return FixedHeightTextLayout(
        textSizePx = fittedTextSize,
        includeFontPadding = false,
        lineHeightPx = lineHeight,
        topOffsetPx = topOffset,
        baselinePx = baseline,
        bottomOffsetPx = topOffset + lineHeight,
    )
}

internal fun resolveFixedHeightTextLayout(
    paint: Paint,
    desiredTextSizePx: Float,
    availableHeightPx: Float,
): FixedHeightTextLayout {
    val safeDesired = desiredTextSizePx.coerceAtLeast(1f)
    val safeHeight = availableHeightPx.coerceAtLeast(1f)
    paint.textSize = safeDesired
    val initialMetrics = paint.fontMetrics
    var layout = fitFixedHeightText(
        desiredTextSizePx = safeDesired,
        boxHeightPx = safeHeight,
        metricsAtDesiredSize = FixedHeightFontMetrics(
            top = initialMetrics.top,
            ascent = initialMetrics.ascent,
            descent = initialMetrics.descent,
            bottom = initialMetrics.bottom,
        ),
    )
    // Re-check once at the fitted size in case a hinted/bitmap font rounds metrics non-linearly.
    paint.textSize = layout.textSizePx
    val actualMetrics = paint.fontMetrics
    val actualLineHeight = actualMetrics.descent - actualMetrics.ascent
    if (actualLineHeight > safeHeight * FIXED_HEIGHT_MAX_LINE_RATIO && actualLineHeight > 0f) {
        layout = fitFixedHeightText(
            desiredTextSizePx = layout.textSizePx,
            boxHeightPx = safeHeight,
            metricsAtDesiredSize = FixedHeightFontMetrics(
                top = actualMetrics.top,
                ascent = actualMetrics.ascent,
                descent = actualMetrics.descent,
                bottom = actualMetrics.bottom,
            ),
        )
    }
    return layout
}

internal fun TextView.applyFixedHeightTextStyle(
    desiredTextSizeSp: Float,
    typeface: Typeface?,
    boxHeightPx: Int,
) {
    this.typeface = typeface
    includeFontPadding = false
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
        isFallbackLineSpacing = false
    }
    val desiredPx = TypedValue.applyDimension(
        TypedValue.COMPLEX_UNIT_SP,
        desiredTextSizeSp,
        resources.displayMetrics,
    ).coerceAtLeast(1f)
    val availableHeightPx = (boxHeightPx - paddingTop - paddingBottom).coerceAtLeast(1).toFloat()
    paint.typeface = typeface
    val layout = resolveFixedHeightTextLayout(paint, desiredPx, availableHeightPx)
    setTextSize(TypedValue.COMPLEX_UNIT_PX, layout.textSizePx)
}

/**
 * Computes the effective keyboard top reported to [android.inputmethodservice.InputMethodService.onComputeInsets].
 * AI suggestions live inside the candidate row, so they never raise the keyboard top; only the
 * separate live polish/translate bar (`aiLiveBarTop`) sits above the keyboard.
 */
internal fun resolveEffectiveKeyboardTop(
    keyboardTop: Int,
    aiLivePanelVisible: Boolean,
    aiLiveBarTop: Int?,
    aiLiveBarHeight: Int,
): Int {
    if (!aiLivePanelVisible) return keyboardTop
    val liveTop = aiLiveBarTop ?: (keyboardTop - aiLiveBarHeight).coerceAtLeast(0)
    return minOf(keyboardTop, liveTop)
}

internal enum class AiRowMode {
    HIDDEN,
    FREE_ROOM,
    OVERLAY_EXPANDED,
    OVERLAY_SHRUNK,
    OVERLAY_DRAGGING,
    POST_COMMIT,
}

internal enum class AiTouchOwner {
    NONE,
    CANDIDATES,
    AI_HANDLE,
    AI_CHIPS,
    POST_COMMIT_CLOSE,
}

internal sealed class AiTapResult {
    data object None : AiTapResult()
    data class CommitCandidate(val candidateIndex: Int) : AiTapResult()
    data class CommitAi(val candidate: KeytaoCandidate) : AiTapResult()
    data object ToggleHandle : AiTapResult()
    data object DismissPostCommit : AiTapResult()
}

internal data class AiRowGeometry(
    var mode: AiRowMode,
    var areaLeft: Float,
    var areaRight: Float,
    var handleLeft: Float,
    var handleRight: Float,
    var chipsLeft: Float,
    var chipsRight: Float,
    var closeLeft: Float,
    var closeRight: Float,
    var extraCandidateTrailingSpace: Float,
    var showShadow: Boolean,
    var opaqueBackdrop: Boolean,
    var openWidth: Float = 0f,
    var widestWidth: Float = 0f,
) {
    val width: Float get() = (areaRight - areaLeft).coerceAtLeast(0f)
    val visible: Boolean get() = mode != AiRowMode.HIDDEN && width > 0f
}

internal data class CandidateRowMeasureKey(
    val density: Float,
    val scaledDensity: Float,
    val configCandidateFontScale: Float,
    val barHeightPx: Float,
    val controlHeightPx: Float,
    val typefaceIdentity: Int,
    val themeCandidateFontScale: Float,
    val candidateLabelFontSize: Float,
    val candidateCommentFontSize: Float?,
    val showComment: Boolean,
    val commentBelow: Boolean,
    val candidatePaddingXDp: Float,
    val candidateInlineGapDp: Float,
    val candidateLabelFormat: String,
)

internal data class AiRowAvailabilityInput(
    val serviceDestroyed: Boolean = false,
    val inputViewShown: Boolean,
    val editorUpdatePending: Boolean,
    val inputAvailable: Boolean,
    val hasInputConnection: Boolean,
    val privacyAllowsAi: Boolean,
    val directInputEditor: Boolean = false,
    val searchActive: Boolean = false,
    val aiPanelOpen: Boolean = false,
    val wordCardOpen: Boolean = false,
    val voiceBarOpen: Boolean = false,
    val clipboardSuggestionsVisible: Boolean = false,
    val englishMode: Boolean = false,
)

/**
 * Single source of truth for whether the AI suggestion row may be shown right now,
 * evaluated from the current field, runtime readiness, and open panels.
 */
internal fun canShowAiSuggestions(input: AiRowAvailabilityInput): Boolean =
    !input.serviceDestroyed &&
        input.inputViewShown &&
        !input.editorUpdatePending &&
        input.inputAvailable &&
        input.hasInputConnection &&
        input.privacyAllowsAi &&
        !input.directInputEditor &&
        !input.searchActive &&
        !input.aiPanelOpen &&
        !input.wordCardOpen &&
        !input.voiceBarOpen &&
        !input.clipboardSuggestionsVisible &&
        !input.englishMode

internal data class AiRowColors(
    val overlayBackground: KeytaoRgba,
    val postCommitBackground: KeytaoRgba,
    val accent: KeytaoRgba,
    val closeForeground: KeytaoRgba,
    val selectedChipBackground: KeytaoRgba,
    val selectedChipForeground: KeytaoRgba,
    val selectedChipBorder: KeytaoRgba?,
    val firstChipBackground: KeytaoRgba,
    val firstChipForeground: KeytaoRgba,
    val firstChipBorder: KeytaoRgba,
    val chipBackground: KeytaoRgba,
    val chipForeground: KeytaoRgba,
    val chipBorder: KeytaoRgba?,
    val shadowStart: KeytaoRgba,
)

internal fun resolveAiRowColors(
    isDark: Boolean,
    panelBackground: KeytaoRgba,
    candidateBarBackground: KeytaoRgba?,
    toolbarBackground: KeytaoRgba?,
    candidateBackground: KeytaoRgba,
    candidateForeground: KeytaoRgba,
    candidateBorder: KeytaoRgba?,
    candidateSelectedBackground: KeytaoRgba,
    candidateSelectedForeground: KeytaoRgba,
    candidateSelectedBorder: KeytaoRgba?,
    keyBackground: KeytaoRgba,
    keyForeground: KeytaoRgba,
    accentColor: KeytaoRgba,
    selectedLabelColor: KeytaoRgba,
    toolbarForeground: KeytaoRgba?,
    toolbarSelectedBackground: KeytaoRgba?,
    toolbarSelectedForeground: KeytaoRgba?,
    toolbarActiveBackground: KeytaoRgba?,
    toolbarActiveBorder: KeytaoRgba?,
    toolbarButtonBackground: KeytaoRgba?,
    toolbarButtonBorder: KeytaoRgba?,
): AiRowColors {
    val fallbackBase = if (isDark) KeytaoRgba(28, 30, 38) else KeytaoRgba(236, 239, 244)
    val keyboardBase = KeytaoColorMath.compositeOver(panelBackground, fallbackBase)
    val barOverlay = candidateBarBackground?.takeIf { it.alpha > 0 }
        ?: toolbarBackground?.takeIf { it.alpha > 0 }
    val barBase = barOverlay?.let { KeytaoColorMath.compositeOver(it, keyboardBase) } ?: keyboardBase

    val rawAccentCandidates = listOfNotNull(
        accentColor.takeIf { it.alpha >= 120 },
        candidateSelectedBorder?.takeIf { it.alpha >= 120 },
        selectedLabelColor.takeIf { it.alpha >= 120 },
        toolbarActiveBorder?.takeIf { it.alpha >= 120 },
    )
    val tintSource = rawAccentCandidates.firstOrNull() ?: if (isDark) KeytaoRgba(110, 168, 255) else KeytaoRgba(63, 111, 216)

    // Mix candidate/bar ground with a subtle lift and accent tint at full opacity (alpha = 255)
    // so text below the AI overlay never shines through on any theme, including image themes.
    val lift = if (isDark) KeytaoRgba(255, 255, 255, 18) else KeytaoRgba(255, 255, 255, 110)
    val lifted = KeytaoColorMath.compositeOver(lift, barBase)
    val overlayBg = KeytaoColorMath.compositeOver(tintSource.copy(alpha = if (isDark) 24 else 18), lifted)

    val fgRgba = KeytaoColorMath.readableForeground(
        preferred = toolbarForeground?.takeIf { it.alpha > 0 } ?: candidateForeground,
        over = barBase,
        fallbacks = listOf(candidateForeground, keyForeground),
        minRatio = 4.5,
    )
    val accent = KeytaoColorMath.readableAccent(
        candidates = rawAccentCandidates + fgRgba,
        over = overlayBg,
        fallbackForeground = fgRgba,
        minRatio = KeytaoColorMath.AI_MARK_MIN_CONTRAST,
    )
    val closeFg = KeytaoColorMath.readableForeground(
        preferred = fgRgba,
        over = barBase,
        fallbacks = listOf(candidateForeground, keyForeground),
        minRatio = 4.5,
    )

    val rawSelectedBg = candidateSelectedBackground.takeIf { it.alpha > 0 }
        ?: toolbarSelectedBackground?.takeIf { it.alpha > 0 }
        ?: toolbarActiveBackground?.takeIf { it.alpha > 0 }
        ?: accent
    val selectedBg = KeytaoColorMath.compositeOver(rawSelectedBg, overlayBg)
    val selectedFg = KeytaoColorMath.readableForeground(
        preferred = candidateSelectedForeground.takeIf { it.alpha > 0 }
            ?: toolbarSelectedForeground?.takeIf { it.alpha > 0 }
            ?: candidateForeground,
        over = selectedBg,
        fallbacks = listOf(candidateForeground, keyForeground),
        minRatio = 4.5,
    )
    val selectedBorder = candidateSelectedBorder?.takeIf { it.alpha >= 16 }
        ?: toolbarActiveBorder?.takeIf { it.alpha >= 16 }

    val rawChipBg = candidateBackground.takeIf { it.alpha >= 40 }
        ?: toolbarButtonBackground?.takeIf { it.alpha >= 40 }
        ?: keyBackground.takeIf { it.alpha >= 40 }
        ?: if (isDark) KeytaoRgba(255, 255, 255, 28) else KeytaoRgba(255, 255, 255, 240)
    var chipBg = KeytaoColorMath.compositeOver(rawChipBg, overlayBg)
    // Ensure unselected chips visibly separate from the overlay surface.
    if (KeytaoColorMath.contrastRatio(chipBg, overlayBg) < 1.08) {
        val chipShift = if (isDark) KeytaoRgba(255, 255, 255, 26) else KeytaoRgba(255, 255, 255, 220)
        chipBg = KeytaoColorMath.compositeOver(chipShift, overlayBg)
    }
    val chipFg = KeytaoColorMath.readableForeground(
        preferred = candidateForeground,
        over = chipBg,
        fallbacks = listOf(keyForeground),
        minRatio = 4.5,
    )
    val chipBorder = candidateBorder?.takeIf { it.alpha >= 16 }
        ?: toolbarButtonBorder?.takeIf { it.alpha >= 16 }
    // Passive first AI entry gets a light accent tint + thin accent border (matching iPhone),
    // reserving the strong solid fill exclusively for the entry that Space/Enter will commit.
    val firstBg = KeytaoColorMath.compositeOver(
        accent.copy(alpha = if (isDark) 44 else 26),
        chipBg,
    )
    val firstFg = KeytaoColorMath.readableForeground(
        preferred = candidateForeground,
        over = firstBg,
        fallbacks = listOf(chipFg, keyForeground),
        minRatio = 4.5,
    )
    val firstBorder = KeytaoColorMath.compositeOver(
        accent.copy(alpha = if (isDark) 170 else 150),
        overlayBg,
    )
    val shadowStart = if (isDark) KeytaoRgba(0, 0, 0, 110) else KeytaoRgba(51, 80, 138, 64)

    return AiRowColors(
        overlayBackground = overlayBg,
        postCommitBackground = barBase,
        accent = accent,
        closeForeground = closeFg,
        selectedChipBackground = selectedBg,
        selectedChipForeground = selectedFg,
        selectedChipBorder = selectedBorder,
        firstChipBackground = firstBg,
        firstChipForeground = firstFg,
        firstChipBorder = firstBorder,
        chipBackground = chipBg,
        chipForeground = chipFg,
        chipBorder = chipBorder,
        shadowStart = shadowStart,
    )
}

/**
 * Pure state machine and layout rules for AI suggestions embedded inside the candidate row.
 *
 * Enforces:
 * - Free room (> 30% of row free behind last candidate) takes only the free room, no shadow.
 * - Tight room (<= 30% free) overlays the right 50% with soft edge and reserves equal trailing room
 *   at the end of the candidate list so every candidate can scroll into view.
 * - Candidate scrolling shrinks the overlay to a >= 40 dp handle and stays shrunk until the
 *   current composition ends.
 * - Holding and pulling the handle tracks the finger between handle width and 50%, snapping on
 *   release by flick velocity or nearer side.
 * - Every key immediately clears stale suggestions; suggestions arriving for a stale code are
 *   ignored; delay is respected; taps on a newly appeared overlay within 300 ms fall through to
 *   the native candidate underneath.
 * - Suggestions are not replaced while a finger is interacting with the AI area.
 * - After a commit, suggestions take the full candidate row with a close button on the right.
 */
internal class AiCandidateRowModel {
    private data class BufferedSuggestions(
        val forCode: String,
        val suggestions: List<KeytaoCandidate>,
        val isPostCommit: Boolean,
        val highlightedIndex: Int?,
        val predictionSource: String?,
        val delayMs: Long,
        val arrivedAtMs: Long,
    )

    var aiAllowed: Boolean = true
        private set
    var currentCode: String = ""
        private set
    var compositionActive: Boolean = false
        private set
    var lastKeyTimeMs: Long = 0L
        private set
    var userShrunk: Boolean = false
        private set
    var userWidened: Boolean = false
        private set
    var loading: Boolean = false
        private set
    var suggestions: List<KeytaoCandidate> = emptyList()
        private set
    var suggestionsCode: String = ""
        private set
    var isPostCommit: Boolean = false
        private set
    var predictionSource: String? = null
        private set
    var predictionInUse: Boolean = false
        private set
    var highlightedIndex: Int? = null
        private set
    var aiScrollX: Float = 0f
    var overlayAppearedAtMs: Long? = null
        private set
    var pointerActive: Boolean = false
        private set
    var draggingHandle: Boolean = false
        private set
    var dragWidthPx: Float = 0f
        private set
    var draggingArea: Boolean = false
        private set
    var areaDragWidthPx: Float = 0f
        private set

    val usesHabitSparkleColor: Boolean
        get() = isPostCommit && predictionSource == "habit" && !loading

    val canForgetSuggestion: Boolean
        get() = isPostCommit && (predictionSource == "habit" || predictionSource == "mixed")

    fun markPredictionInUse(): Boolean {
        if (!isPostCommit || suggestions.isEmpty() || predictionInUse) return false
        predictionInUse = true
        return true
    }

    private var dragGrabOffsetPx: Float = 0f
    private var handleDragStartInFreeRoom: Boolean = false
    private var areaDragStartX: Float = 0f
    private var areaDragAnchorX: Float = 0f
    private var areaDragDirRefX: Float = 0f
    private var areaDragStartWidth: Float = 0f
    private var areaDragStartScrollX: Float = 0f
    private var areaDragMoved: Boolean = false
    private var areaDragLastDeltaX: Float = 0f
    private var pendingUpdate: BufferedSuggestions? = null
    private var wasOverlayExpanded: Boolean = false
    private var needsOverlayGraceMeasurement: Boolean = false

    val hasVisibleSuggestions: Boolean
        get() = aiAllowed && suggestions.isNotEmpty()

    fun isPostCommitVisible(): Boolean = aiAllowed && isPostCommit && suggestions.isNotEmpty()

    fun isTypingVisible(): Boolean = aiAllowed && !isPostCommit && (
        suggestions.isNotEmpty() || (compositionActive && loading)
    )

    fun clipsCandidateAccessibilityTouch(geometry: AiRowGeometry): Boolean =
        geometry.visible && geometry.opaqueBackdrop && hasVisibleSuggestions

    fun setAiAllowed(allowed: Boolean) {
        if (aiAllowed == allowed) return
        aiAllowed = allowed
        if (!allowed) {
            clearVisible()
        }
    }

    fun setLoading(active: Boolean) {
        loading = active
    }

    /** Called immediately on any typing keystroke to hide stale suggestions at once. */
    fun onKey(nowMs: Long, nextCode: String = currentCode, hasComposition: Boolean = true) {
        lastKeyTimeMs = nowMs
        currentCode = nextCode
        pendingUpdate = null
        if (!hasComposition) {
            compositionActive = false
            userShrunk = false
        } else {
            compositionActive = true
        }
        clearVisible()
    }

    fun onCompositionEnded() {
        compositionActive = false
        currentCode = ""
        userShrunk = false
        pendingUpdate = null
        clearVisible()
    }

    fun onRowHidden() {
        resetWidenedState()
    }

    private fun resetWidenedState() {
        userWidened = false
        draggingArea = false
        areaDragMoved = false
        aiScrollX = 0f
    }

    fun onDismissPostCommit() {
        if (!isPostCommit) return
        pendingUpdate = null
        clearVisible()
    }

    /**
     * Synchronises the model with a full [KeytaoImeState] snapshot from the engine.
     * Preserves `userShrunk` across keys within the same composition and resets it when
     * composition ends.
     */
    fun syncFromEngineState(
        nowMs: Long,
        state: KeytaoImeState,
        rowWidth: Float = 0f,
        candidatesContentWidth: Float = 0f,
        isAsyncPredictionUpdate: Boolean = false,
    ) {
        loading = state.predictionLoading
        val nextCode = state.preedit
        val nextComposing = state.hasComposition
        val nextPostCommit = state.prediction && state.cloudCandidates.isNotEmpty()
        val nextCloud = if (aiAllowed) state.cloudCandidates else emptyList()
        val nextHighlight = state.highlightedCandidateIndex.takeIf { state.cloudFocused && !state.prediction }
        val nextSource = state.predictionSource

        var codeChanged = false
        if (!nextComposing) {
            if (compositionActive) {
                compositionActive = false
                userShrunk = false
                resetWidenedState()
            }
            currentCode = ""
        } else {
            codeChanged = nextCode != currentCode || !compositionActive
            compositionActive = true
            if (codeChanged) {
                currentCode = nextCode
                lastKeyTimeMs = nowMs
                if (nextCloud.isEmpty()) {
                    pendingUpdate = null
                    clearVisible()
                    return
                }
            }
        }

        if (!aiAllowed) {
            clearVisible()
            return
        }
        if (nextCloud.isEmpty()) {
            if (pointerActive) {
                pendingUpdate = BufferedSuggestions(currentCode, emptyList(), false, null, null, 0L, nowMs)
            } else {
                clearVisible()
            }
            return
        }
        // Once the user has touched a post-commit row, an async AI arrival must not swap it.
        if (isAsyncPredictionUpdate && isPostCommit && nextPostCommit && predictionInUse) {
            return
        }
        if (pointerActive) {
            pendingUpdate = BufferedSuggestions(
                currentCode, nextCloud, nextPostCommit, nextHighlight, nextSource, 0L, nowMs,
            )
            return
        }
        if (!isAsyncPredictionUpdate) {
            predictionInUse = false
        }
        applySuggestions(
            nowMs = nowMs,
            forCode = if (nextPostCommit) "" else currentCode,
            nextSuggestions = nextCloud,
            postCommit = nextPostCommit,
            nextHighlighted = nextHighlight,
            nextPredictionSource = nextSource,
            rowWidth = rowWidth,
            candidatesContentWidth = candidatesContentWidth,
            forceResetWidened = codeChanged,
        )
    }

    /**
     * Re-evaluates the 300 ms overlay grace window once real row/candidate widths are
     * measured (for states pushed before the view completed its first layout pass).
     */
    fun onLayoutMeasured(nowMs: Long, rowWidth: Float, candidatesContentWidth: Float) {
        if (!needsOverlayGraceMeasurement || rowWidth <= 0f || isPostCommit || suggestions.isEmpty()) return
        needsOverlayGraceMeasurement = false
        val hasFree = hasFreeRoom(rowWidth, candidatesContentWidth)
        val nowOverlayExpanded = !hasFree && !userShrunk && !draggingHandle
        if (nowOverlayExpanded && !wasOverlayExpanded) {
            overlayAppearedAtMs = nowMs
        } else if (!nowOverlayExpanded) {
            overlayAppearedAtMs = null
        }
        wasOverlayExpanded = nowOverlayExpanded
    }

    private fun applySuggestions(
        nowMs: Long,
        forCode: String,
        nextSuggestions: List<KeytaoCandidate>,
        postCommit: Boolean,
        nextHighlighted: Int?,
        nextPredictionSource: String?,
        rowWidth: Float,
        candidatesContentWidth: Float,
        forceResetWidened: Boolean = false,
    ) {
        val listChanged = nextSuggestions != suggestions ||
            postCommit != isPostCommit ||
            nextPredictionSource != predictionSource ||
            (!postCommit && forCode != suggestionsCode)
        val becameVisible = suggestions.isEmpty() && nextSuggestions.isNotEmpty()
        suggestions = nextSuggestions
        suggestionsCode = if (postCommit) "" else forCode
        isPostCommit = postCommit
        predictionSource = nextPredictionSource
        highlightedIndex = nextHighlighted
        if (listChanged || forceResetWidened || postCommit) {
            resetWidenedState()
        }
        if (postCommit) {
            wasOverlayExpanded = false
            overlayAppearedAtMs = null
            needsOverlayGraceMeasurement = false
        } else if (rowWidth <= 0f) {
            // Defer free-room vs overlay grace decision until the real row width is measured.
            wasOverlayExpanded = false
            overlayAppearedAtMs = null
            needsOverlayGraceMeasurement = true
        } else {
            needsOverlayGraceMeasurement = false
            val hasFreeRoom = hasFreeRoom(rowWidth, candidatesContentWidth)
            val nowOverlayExpanded = !hasFreeRoom && !userShrunk && !draggingHandle
            if (nowOverlayExpanded && (!wasOverlayExpanded || becameVisible)) {
                overlayAppearedAtMs = nowMs
            } else if (!nowOverlayExpanded) {
                overlayAppearedAtMs = null
            }
            wasOverlayExpanded = nowOverlayExpanded
        }
    }

    private fun clearVisible() {
        suggestions = emptyList()
        suggestionsCode = ""
        isPostCommit = false
        predictionSource = null
        predictionInUse = false
        highlightedIndex = null
        pointerActive = false
        resetWidenedState()
        overlayAppearedAtMs = null
        wasOverlayExpanded = false
        needsOverlayGraceMeasurement = false
        draggingHandle = false
    }

    fun beginAiTouch() {
        pointerActive = true
    }

    fun endAiTouch(nowMs: Long, rowWidth: Float = 0f, candidatesContentWidth: Float = 0f) {
        pointerActive = false
        val buffered = pendingUpdate ?: return
        pendingUpdate = null
        if (!aiAllowed) {
            clearVisible()
            return
        }
        if (buffered.isPostCommit && isPostCommit && predictionInUse) {
            return
        }
        if (!buffered.isPostCommit && buffered.forCode != currentCode) {
            return
        }
        if (buffered.suggestions.isEmpty()) {
            clearVisible()
        } else {
            applySuggestions(
                nowMs = nowMs,
                forCode = buffered.forCode,
                nextSuggestions = buffered.suggestions,
                postCommit = buffered.isPostCommit,
                nextHighlighted = buffered.highlightedIndex,
                nextPredictionSource = buffered.predictionSource,
                rowWidth = rowWidth,
                candidatesContentWidth = candidatesContentWidth,
            )
        }
    }

    fun onCandidateScrollStarted(rowWidth: Float, candidatesContentWidth: Float): Boolean {
        if (!aiAllowed || isPostCommit || suggestions.isEmpty()) return false
        if (hasFreeRoom(rowWidth, candidatesContentWidth)) {
            if (!userWidened && !draggingArea) return false
            resetWidenedState()
            overlayAppearedAtMs = null
            return true
        }
        if (userShrunk && !draggingHandle && !userWidened && !draggingArea) return false
        userShrunk = true
        draggingHandle = false
        resetWidenedState()
        overlayAppearedAtMs = null
        wasOverlayExpanded = false
        return true
    }

    fun toggleHandle(rowWidth: Float, candidatesContentWidth: Float): Boolean {
        if (!aiAllowed || isPostCommit || suggestions.isEmpty()) return false
        if (hasFreeRoom(rowWidth, candidatesContentWidth)) {
            if (!userWidened && !draggingArea) return false
            resetWidenedState()
            draggingHandle = false
            overlayAppearedAtMs = null
            return true
        }
        val wasWidened = userWidened || draggingArea
        resetWidenedState()
        draggingHandle = false
        overlayAppearedAtMs = null
        if (wasWidened) {
            userShrunk = true
            wasOverlayExpanded = false
            return true
        }
        userShrunk = !userShrunk
        wasOverlayExpanded = !userShrunk
        return true
    }

    fun beginHandleDrag(
        fingerX: Float,
        viewportRight: Float,
        rowWidth: Float,
        candidatesContentWidth: Float,
        handleWidth: Float,
        freeGapPx: Float = 0f,
        firstCandidateExtentPx: Float = 0f,
        answersNeededWidthPx: Float = 0f,
        currentDisplayedWidth: Float? = null,
    ): Boolean {
        if (!aiAllowed || isPostCommit || suggestions.isEmpty()) return false
        val freeRoom = hasFreeRoom(rowWidth, candidatesContentWidth)
        if (freeRoom && !userWidened && !draggingArea) return false
        val openW = if (freeRoom) {
            freeRoomOpenWidth(rowWidth, candidatesContentWidth, freeGapPx)
        } else {
            expandedOverlayWidth(rowWidth, handleWidth)
        }
        val minW = if (freeRoom) openW else minHandleWidth(rowWidth, handleWidth)
        val maxW = widestWidth(rowWidth, openW, firstCandidateExtentPx, answersNeededWidthPx)
        val currentWidth = (
            currentDisplayedWidth ?: targetTypingWidth(
                rowWidth = rowWidth,
                candidatesContentWidth = candidatesContentWidth,
                handleWidthPx = handleWidth,
                freeGapPx = freeGapPx,
                firstCandidateExtentPx = firstCandidateExtentPx,
                answersNeededWidthPx = answersNeededWidthPx,
            )
            ).coerceIn(minW, maxW)
        handleDragStartInFreeRoom = freeRoom
        draggingArea = false
        areaDragMoved = false
        dragGrabOffsetPx = currentWidth - (viewportRight - fingerX)
        dragWidthPx = currentWidth
        draggingHandle = true
        overlayAppearedAtMs = null
        return true
    }

    fun updateHandleDrag(
        fingerX: Float,
        viewportRight: Float,
        rowWidth: Float,
        handleWidth: Float,
        candidatesContentWidth: Float = rowWidth,
        freeGapPx: Float = 0f,
        firstCandidateExtentPx: Float = 0f,
        answersNeededWidthPx: Float = 0f,
    ): Float {
        if (!draggingHandle) return dragWidthPx
        val openW = if (handleDragStartInFreeRoom) {
            freeRoomOpenWidth(rowWidth, candidatesContentWidth, freeGapPx)
        } else {
            expandedOverlayWidth(rowWidth, handleWidth)
        }
        val minW = if (handleDragStartInFreeRoom) openW else minHandleWidth(rowWidth, handleWidth)
        val maxW = widestWidth(rowWidth, openW, firstCandidateExtentPx, answersNeededWidthPx)
        dragWidthPx = (viewportRight - fingerX + dragGrabOffsetPx).coerceIn(minW, maxW)
        return dragWidthPx
    }

    fun finishHandleDrag(
        velocityXPxPerSec: Float,
        flickThresholdPxPerSec: Float,
        rowWidth: Float,
        handleWidth: Float,
        candidatesContentWidth: Float = rowWidth,
        freeGapPx: Float = 0f,
        firstCandidateExtentPx: Float = 0f,
        answersNeededWidthPx: Float = 0f,
    ): Boolean {
        if (!draggingHandle) return false
        val freeRoom = handleDragStartInFreeRoom
        val openW = if (freeRoom) {
            freeRoomOpenWidth(rowWidth, candidatesContentWidth, freeGapPx)
        } else {
            expandedOverlayWidth(rowWidth, handleWidth)
        }
        val minW = if (freeRoom) openW else minHandleWidth(rowWidth, handleWidth)
        val maxW = widestWidth(rowWidth, openW, firstCandidateExtentPx, answersNeededWidthPx)
        draggingHandle = false
        overlayAppearedAtMs = null
        if (freeRoom) {
            val shouldWiden = when {
                maxW <= openW + 0.5f -> false
                velocityXPxPerSec <= -flickThresholdPxPerSec -> true
                velocityXPxPerSec >= flickThresholdPxPerSec -> false
                else -> dragWidthPx >= (openW + maxW) * 0.5f
            }
            userWidened = shouldWiden
            if (!shouldWiden) aiScrollX = 0f
            return shouldWiden
        }
        if (dragWidthPx > openW + 0.5f && maxW > openW + 0.5f) {
            when {
                velocityXPxPerSec >= flickThresholdPxPerSec -> {
                    userShrunk = true
                    resetWidenedState()
                    wasOverlayExpanded = false
                    return false
                }
                velocityXPxPerSec <= -flickThresholdPxPerSec -> {
                    userShrunk = false
                    userWidened = true
                    wasOverlayExpanded = true
                    return true
                }
                else -> {
                    userShrunk = false
                    userWidened = dragWidthPx >= (openW + maxW) * 0.5f
                    if (!userWidened) aiScrollX = 0f
                    wasOverlayExpanded = true
                    return true
                }
            }
        }
        resetWidenedState()
        val shouldExpand = when {
            velocityXPxPerSec <= -flickThresholdPxPerSec -> true
            velocityXPxPerSec >= flickThresholdPxPerSec -> false
            else -> dragWidthPx >= (minW + openW) * 0.5f
        }
        userShrunk = !shouldExpand
        wasOverlayExpanded = shouldExpand
        return shouldExpand
    }

    fun cancelHandleDrag() {
        draggingHandle = false
    }

    /**
     * Starts a swipe inside the AI chips area (typing mode only).
     * Finger left widens 1:1 to [widestWidth] before scrolling; finger right scrolls back to 0
     * before narrowing to [openWidth], never below [openWidth].
     */
    fun beginAreaDrag(
        fingerX: Float,
        currentDisplayedWidth: Float,
        rowWidth: Float,
        candidatesContentWidth: Float,
        handleWidthPx: Float,
        freeGapPx: Float,
        firstCandidateExtentPx: Float,
        answersNeededWidthPx: Float,
    ): Boolean {
        if (!aiAllowed || isPostCommit || suggestions.isEmpty() || rowWidth <= 0f) return false
        val freeRoom = hasFreeRoom(rowWidth, candidatesContentWidth)
        if (!freeRoom && userShrunk) return false
        val openW = openWidth(rowWidth, candidatesContentWidth, handleWidthPx, freeGapPx)
        val widestW = widestWidth(rowWidth, openW, firstCandidateExtentPx, answersNeededWidthPx)
        val maxScroll = (answersNeededWidthPx - widestW).coerceAtLeast(0f)
        val startW = currentDisplayedWidth.coerceIn(openW, widestW)
        val startS = aiScrollX.coerceIn(0f, maxScroll)
        draggingHandle = false
        draggingArea = true
        areaDragStartX = fingerX
        areaDragAnchorX = fingerX
        areaDragDirRefX = fingerX
        areaDragStartWidth = startW
        areaDragStartScrollX = startS
        areaDragWidthPx = startW
        aiScrollX = startS
        areaDragMoved = false
        areaDragLastDeltaX = 0f
        return true
    }

    fun updateAreaDrag(
        fingerX: Float,
        touchSlopPx: Float,
        rowWidth: Float,
        candidatesContentWidth: Float,
        handleWidthPx: Float,
        freeGapPx: Float,
        firstCandidateExtentPx: Float,
        answersNeededWidthPx: Float,
    ): Boolean {
        if (!draggingArea) return false
        val totalDeltaX = fingerX - areaDragStartX
        val stepDeltaX = fingerX - areaDragDirRefX
        if (abs(stepDeltaX) >= touchSlopPx * 0.5f) { // A finger that lifts trembles a little.
            areaDragLastDeltaX = stepDeltaX
            areaDragDirRefX = fingerX
        }
        if (!areaDragMoved && abs(totalDeltaX) > touchSlopPx) {
            areaDragMoved = true
            overlayAppearedAtMs = null
        }
        val openW = openWidth(rowWidth, candidatesContentWidth, handleWidthPx, freeGapPx)
        val widestW = widestWidth(rowWidth, openW, firstCandidateExtentPx, answersNeededWidthPx)
        val room = (widestW - openW).coerceAtLeast(0f)
        val maxScroll = (answersNeededWidthPx - widestW).coerceAtLeast(0f)
        if (!areaDragMoved) {
            areaDragWidthPx = areaDragStartWidth.coerceIn(openW, widestW)
            aiScrollX = areaDragStartScrollX.coerceIn(0f, maxScroll)
            return false
        }
        val maxTotal = room + maxScroll
        val deltaFromAnchor = fingerX - areaDragAnchorX
        val rawT = (areaDragStartWidth - openW) + areaDragStartScrollX - deltaFromAnchor
        val clampedT = rawT.coerceIn(0f, maxTotal)
        val nextWidth = openW + minOf(room, clampedT)
        val nextScroll = (clampedT - room).coerceAtLeast(0f)
        areaDragWidthPx = nextWidth
        aiScrollX = nextScroll
        if (clampedT != rawT) {
            areaDragAnchorX = fingerX
            areaDragStartWidth = nextWidth
            areaDragStartScrollX = nextScroll
        }
        return true
    }

    /**
     * Finishes an area swipe: moved left or answers scrolled -> glide to widest;
     * moved right at scroll 0 -> glide to open. Returns whether the area stays widened.
     */
    fun finishAreaDrag(
        rowWidth: Float,
        candidatesContentWidth: Float,
        handleWidthPx: Float,
        freeGapPx: Float,
        firstCandidateExtentPx: Float,
        answersNeededWidthPx: Float,
    ): Boolean {
        val openW = openWidth(rowWidth, candidatesContentWidth, handleWidthPx, freeGapPx)
        val widestW = widestWidth(rowWidth, openW, firstCandidateExtentPx, answersNeededWidthPx)
        val canWiden = widestW > openW + 0.5f
        if (!draggingArea) return userWidened && canWiden
        val moved = areaDragMoved
        val maxScroll = (answersNeededWidthPx - widestW).coerceAtLeast(0f)
        val currentScroll = aiScrollX.coerceIn(0f, maxScroll)
        val totalDeltaX = areaDragLastDeltaX
        draggingArea = false
        areaDragMoved = false
        if (!moved) {
            return userWidened && canWiden
        }
        val shouldWiden = canWiden && (totalDeltaX < 0f || currentScroll > 0.5f)
        userWidened = shouldWiden
        aiScrollX = if (shouldWiden || !canWiden) currentScroll else 0f
        return shouldWiden
    }

    fun cancelAreaDrag() {
        if (!draggingArea) return
        draggingArea = false
        areaDragMoved = false
        if (aiScrollX > 0.5f) {
            userWidened = true
        }
    }

    fun openWidth(
        rowWidth: Float,
        candidatesContentWidth: Float,
        handleWidthPx: Float,
        freeGapPx: Float = 0f,
    ): Float {
        val safeRow = rowWidth.coerceAtLeast(0f)
        return if (hasFreeRoom(safeRow, candidatesContentWidth)) {
            freeRoomOpenWidth(safeRow, candidatesContentWidth, freeGapPx)
        } else {
            expandedOverlayWidth(safeRow, handleWidthPx)
        }
    }

    fun targetTypingWidth(
        rowWidth: Float,
        candidatesContentWidth: Float,
        handleWidthPx: Float,
        freeGapPx: Float = 0f,
        firstCandidateExtentPx: Float = 0f,
        answersNeededWidthPx: Float = 0f,
    ): Float {
        val safeRow = rowWidth.coerceAtLeast(0f)
        val freeRoom = hasFreeRoom(safeRow, candidatesContentWidth)
        val openW = openWidth(safeRow, candidatesContentWidth, handleWidthPx, freeGapPx)
        val widestW = widestWidth(safeRow, openW, firstCandidateExtentPx, answersNeededWidthPx)
        val minW = if (freeRoom) openW else minHandleWidth(safeRow, handleWidthPx)
        val canWiden = widestW > openW + 0.5f
        return when {
            suggestions.isEmpty() -> minW
            draggingHandle -> dragWidthPx.coerceIn(minW, widestW)
            !freeRoom && userShrunk -> minW
            draggingArea -> areaDragWidthPx.coerceIn(openW, widestW)
            userWidened && canWiden -> widestW
            else -> openW
        }
    }

    fun shouldPulseSparkle(mode: AiRowMode): Boolean =
        loading && mode != AiRowMode.HIDDEN

    fun resolveMode(rowWidth: Float, candidatesContentWidth: Float): AiRowMode {
        if (!aiAllowed || rowWidth <= 0f) return AiRowMode.HIDDEN
        if (isPostCommitVisible()) return AiRowMode.POST_COMMIT
        if (!isTypingVisible()) return AiRowMode.HIDDEN
        if (hasFreeRoom(rowWidth, candidatesContentWidth)) return AiRowMode.FREE_ROOM
        if (suggestions.isEmpty()) return AiRowMode.OVERLAY_SHRUNK
        if (draggingHandle) return AiRowMode.OVERLAY_DRAGGING
        return if (userShrunk) AiRowMode.OVERLAY_SHRUNK else AiRowMode.OVERLAY_EXPANDED
    }

    fun computeGeometryInto(
        out: AiRowGeometry,
        viewportLeft: Float,
        viewportRight: Float,
        candidatesContentWidth: Float,
        handleWidthPx: Float,
        closeWidthPx: Float,
        freeGapPx: Float,
        animatedOverlayWidthPx: Float? = null,
        firstCandidateExtentPx: Float = 0f,
        answersNeededWidthPx: Float = 0f,
    ): AiRowGeometry {
        val rowWidth = (viewportRight - viewportLeft).coerceAtLeast(0f)
        val mode = resolveMode(rowWidth, candidatesContentWidth)
        out.mode = mode
        if (mode == AiRowMode.HIDDEN) {
            out.areaLeft = viewportRight
            out.areaRight = viewportRight
            out.handleLeft = viewportRight
            out.handleRight = viewportRight
            out.chipsLeft = viewportRight
            out.chipsRight = viewportRight
            out.closeLeft = viewportRight
            out.closeRight = viewportRight
            out.extraCandidateTrailingSpace = 0f
            out.showShadow = false
            out.opaqueBackdrop = false
            out.openWidth = 0f
            out.widestWidth = 0f
            return out
        }
        val safeHandleW = minHandleWidth(rowWidth, handleWidthPx)
        when (mode) {
            AiRowMode.POST_COMMIT -> {
                val safeCloseW = closeWidthPx.coerceAtMost(rowWidth * 0.35f)
                val handleLeft = viewportLeft
                val handleRight = (handleLeft + safeHandleW).coerceAtMost(viewportRight - safeCloseW)
                val closeRight = viewportRight
                val closeLeft = (closeRight - safeCloseW).coerceAtLeast(handleRight)
                out.areaLeft = viewportLeft
                out.areaRight = viewportRight
                out.handleLeft = handleLeft
                out.handleRight = handleRight
                out.chipsLeft = handleRight
                out.chipsRight = closeLeft
                out.closeLeft = closeLeft
                out.closeRight = closeRight
                out.extraCandidateTrailingSpace = 0f
                out.showShadow = false
                out.opaqueBackdrop = false
                out.openWidth = rowWidth
                out.widestWidth = rowWidth
            }
            AiRowMode.FREE_ROOM -> {
                val openW = freeRoomOpenWidth(rowWidth, candidatesContentWidth, freeGapPx)
                val widestW = widestWidth(rowWidth, openW, firstCandidateExtentPx, answersNeededWidthPx)
                val canWiden = widestW > openW + 0.5f
                if (!canWiden && !draggingArea) {
                    userWidened = false
                }
                val targetW = when {
                    suggestions.isEmpty() -> openW
                    draggingHandle -> dragWidthPx.coerceIn(openW, widestW)
                    draggingArea -> areaDragWidthPx.coerceIn(openW, widestW)
                    userWidened && canWiden -> widestW
                    else -> openW
                }
                val displayedW = if (suggestions.isEmpty()) {
                    openW
                } else {
                    (animatedOverlayWidthPx ?: targetW).coerceIn(openW, widestW)
                }
                val coveringCandidates = suggestions.isNotEmpty() && displayedW > openW + 0.5f
                val areaLeft = (viewportRight - displayedW).coerceAtLeast(viewportLeft)
                val areaRight = viewportRight
                val handleRight = (areaLeft + safeHandleW).coerceAtMost(areaRight)
                out.areaLeft = areaLeft
                out.areaRight = areaRight
                out.handleLeft = areaLeft
                out.handleRight = handleRight
                out.chipsLeft = handleRight
                out.chipsRight = areaRight
                out.closeLeft = areaRight
                out.closeRight = areaRight
                out.extraCandidateTrailingSpace = 0f
                out.showShadow = coveringCandidates
                out.opaqueBackdrop = coveringCandidates
                out.openWidth = openW
                out.widestWidth = widestW
            }
            AiRowMode.OVERLAY_EXPANDED, AiRowMode.OVERLAY_SHRUNK, AiRowMode.OVERLAY_DRAGGING -> {
                val openW = expandedOverlayWidth(rowWidth, handleWidthPx)
                val widestW = widestWidth(rowWidth, openW, firstCandidateExtentPx, answersNeededWidthPx)
                val canWiden = widestW > openW + 0.5f
                if (!canWiden && !draggingArea) {
                    userWidened = false
                }
                val targetW = when (mode) {
                    AiRowMode.OVERLAY_DRAGGING -> dragWidthPx.coerceIn(safeHandleW, widestW)
                    AiRowMode.OVERLAY_SHRUNK -> safeHandleW
                    else -> when {
                        draggingArea -> areaDragWidthPx.coerceIn(openW, widestW)
                        userWidened && canWiden -> widestW
                        else -> openW
                    }
                }
                val displayedW = if (suggestions.isEmpty()) {
                    safeHandleW
                } else {
                    (animatedOverlayWidthPx ?: targetW).coerceIn(safeHandleW, widestW)
                }
                val areaLeft = (viewportRight - displayedW).coerceAtLeast(viewportLeft)
                val areaRight = viewportRight
                val handleRight = (areaLeft + safeHandleW).coerceAtMost(areaRight)
                val showChips = mode != AiRowMode.OVERLAY_SHRUNK || displayedW > safeHandleW + 1f
                out.areaLeft = areaLeft
                out.areaRight = areaRight
                out.handleLeft = areaLeft
                out.handleRight = handleRight
                out.chipsLeft = if (showChips) handleRight else areaRight
                out.chipsRight = areaRight
                out.closeLeft = areaRight
                out.closeRight = areaRight
                // Rule 5: candidates do not move when widening; trailing padding stays that of `open`.
                out.extraCandidateTrailingSpace = if (suggestions.isNotEmpty()) minOf(displayedW, openW) else 0f
                out.showShadow = true
                out.opaqueBackdrop = true
                out.openWidth = openW
                out.widestWidth = widestW
            }
            AiRowMode.HIDDEN -> Unit
        }
        return out
    }

    fun computeGeometry(
        viewportLeft: Float,
        viewportRight: Float,
        candidatesContentWidth: Float,
        handleWidthPx: Float,
        closeWidthPx: Float,
        freeGapPx: Float,
        animatedOverlayWidthPx: Float? = null,
        firstCandidateExtentPx: Float = 0f,
        answersNeededWidthPx: Float = 0f,
    ): AiRowGeometry = computeGeometryInto(
        out = AiRowGeometry(AiRowMode.HIDDEN, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, 0f, false, false),
        viewportLeft = viewportLeft,
        viewportRight = viewportRight,
        candidatesContentWidth = candidatesContentWidth,
        handleWidthPx = handleWidthPx,
        closeWidthPx = closeWidthPx,
        freeGapPx = freeGapPx,
        animatedOverlayWidthPx = animatedOverlayWidthPx,
        firstCandidateExtentPx = firstCandidateExtentPx,
        answersNeededWidthPx = answersNeededWidthPx,
    )

    fun touchOwnerAt(
        x: Float,
        geometry: AiRowGeometry,
        nowMs: Long,
        underlyingCandidateIndexAtX: Int?,
    ): AiTouchOwner {
        if (!geometry.visible || suggestions.isEmpty()) {
            return AiTouchOwner.CANDIDATES
        }
        return when (geometry.mode) {
            AiRowMode.POST_COMMIT -> when {
                x >= geometry.closeLeft && x <= geometry.closeRight -> AiTouchOwner.POST_COMMIT_CLOSE
                x >= geometry.chipsLeft && x < geometry.chipsRight -> AiTouchOwner.AI_CHIPS
                else -> AiTouchOwner.NONE
            }
            AiRowMode.FREE_ROOM -> when {
                x < geometry.areaLeft -> AiTouchOwner.CANDIDATES
                x >= geometry.handleLeft && x < geometry.handleRight -> AiTouchOwner.AI_HANDLE
                x >= geometry.chipsLeft && x <= geometry.chipsRight -> AiTouchOwner.AI_CHIPS
                else -> AiTouchOwner.NONE
            }
            AiRowMode.OVERLAY_EXPANDED, AiRowMode.OVERLAY_SHRUNK, AiRowMode.OVERLAY_DRAGGING -> {
                if (isTapProtectedByGraceWindow(nowMs, geometry.mode) &&
                    x >= geometry.areaLeft
                ) {
                    return AiTouchOwner.CANDIDATES
                }
                when {
                    x < geometry.areaLeft -> AiTouchOwner.CANDIDATES
                    x >= geometry.handleLeft && x < geometry.handleRight -> AiTouchOwner.AI_HANDLE
                    x >= geometry.chipsLeft && x <= geometry.chipsRight -> AiTouchOwner.AI_CHIPS
                    else -> AiTouchOwner.NONE
                }
            }
            AiRowMode.HIDDEN -> AiTouchOwner.CANDIDATES
        }
    }

    fun resolveTap(
        nowMs: Long,
        x: Float,
        geometry: AiRowGeometry,
        underlyingCandidateIndexAtX: Int?,
        aiChipAtX: KeytaoCandidate?,
    ): AiTapResult {
        if (!geometry.visible || suggestions.isEmpty()) {
            return underlyingCandidateIndexAtX?.let { AiTapResult.CommitCandidate(it) } ?: AiTapResult.None
        }
        return when (geometry.mode) {
            AiRowMode.POST_COMMIT -> when {
                x >= geometry.closeLeft && x <= geometry.closeRight -> AiTapResult.DismissPostCommit
                x >= geometry.chipsLeft && x < geometry.chipsRight && aiChipAtX != null -> AiTapResult.CommitAi(aiChipAtX)
                else -> AiTapResult.None
            }
            AiRowMode.FREE_ROOM -> when {
                x < geometry.areaLeft -> underlyingCandidateIndexAtX?.let { AiTapResult.CommitCandidate(it) } ?: AiTapResult.None
                geometry.opaqueBackdrop && x >= geometry.handleLeft && x < geometry.handleRight -> AiTapResult.ToggleHandle
                x >= geometry.chipsLeft && x <= geometry.chipsRight && aiChipAtX != null -> AiTapResult.CommitAi(aiChipAtX)
                else -> AiTapResult.None
            }
            AiRowMode.OVERLAY_EXPANDED, AiRowMode.OVERLAY_SHRUNK, AiRowMode.OVERLAY_DRAGGING -> {
                if (isTapProtectedByGraceWindow(nowMs, geometry.mode) &&
                    x >= geometry.areaLeft
                ) {
                    return underlyingCandidateIndexAtX?.let { AiTapResult.CommitCandidate(it) } ?: AiTapResult.None
                }
                when {
                    x < geometry.areaLeft -> underlyingCandidateIndexAtX?.let { AiTapResult.CommitCandidate(it) } ?: AiTapResult.None
                    x >= geometry.handleLeft && x < geometry.handleRight -> AiTapResult.ToggleHandle
                    geometry.mode == AiRowMode.OVERLAY_EXPANDED &&
                        x >= geometry.chipsLeft && x <= geometry.chipsRight &&
                        aiChipAtX != null -> AiTapResult.CommitAi(aiChipAtX)
                    else -> AiTapResult.None
                }
            }
            AiRowMode.HIDDEN -> underlyingCandidateIndexAtX?.let { AiTapResult.CommitCandidate(it) } ?: AiTapResult.None
        }
    }

    fun isTapProtectedByGraceWindow(nowMs: Long, mode: AiRowMode): Boolean {
        if (mode != AiRowMode.OVERLAY_EXPANDED || userWidened || draggingArea) return false
        val appeared = overlayAppearedAtMs ?: return false
        return nowMs - appeared in 0L until GRACE_TAP_WINDOW_MS
    }

    companion object {
        /** Fixed soft cool grey (#8B93A1) for still own-word sparkle icons (matches keytao-theme HABIT_SPARKLE_COLOR). */
        const val HABIT_SPARKLE_COLOR_ARGB: Int = 0xFF8B93A1.toInt()
        const val FREE_ROOM_RATIO = 0.30f
        const val FIRST_CANDIDATE_RESERVE_MAX_RATIO = 0.30f
        const val OVERLAY_WIDTH_RATIO = 0.50f
        const val MIN_HANDLE_WIDTH_DP = 40f
        const val GRACE_TAP_WINDOW_MS = 300L
        const val ANIMATION_DURATION_MS = 160L
        const val FLICK_VELOCITY_DP_PER_SEC = 420f

        fun hasFreeRoom(rowWidth: Float, candidatesContentWidth: Float): Boolean {
            if (rowWidth <= 0f) return false
            val free = rowWidth - candidatesContentWidth.coerceAtLeast(0f)
            return free.toDouble() * 10.0 > rowWidth.toDouble() * 3.0
        }

        fun minHandleWidth(rowWidth: Float, handleWidthPx: Float): Float =
            handleWidthPx.coerceAtMost(rowWidth.coerceAtLeast(0f))

        fun expandedOverlayWidth(rowWidth: Float, handleWidthPx: Float): Float {
            val safeRow = rowWidth.coerceAtLeast(0f)
            val minW = minHandleWidth(safeRow, handleWidthPx)
            return maxOf(minW, safeRow * OVERLAY_WIDTH_RATIO).coerceAtMost(safeRow)
        }

        fun freeRoomOpenWidth(rowWidth: Float, candidatesContentWidth: Float, freeGapPx: Float): Float {
            val safeRow = rowWidth.coerceAtLeast(0f)
            return (safeRow - candidatesContentWidth.coerceAtLeast(0f) - freeGapPx.coerceAtLeast(0f)).coerceIn(0f, safeRow)
        }

        fun firstCandidateReserve(rowWidth: Float, firstCandidateExtentPx: Float): Float {
            val safeRow = rowWidth.coerceAtLeast(0f)
            return minOf(firstCandidateExtentPx.coerceAtLeast(0f), safeRow * FIRST_CANDIDATE_RESERVE_MAX_RATIO)
        }

        fun widestWidth(
            rowWidth: Float,
            openWidth: Float,
            firstCandidateExtentPx: Float,
            answersNeededWidthPx: Float,
        ): Float {
            val safeRow = rowWidth.coerceAtLeast(0f)
            val safeOpen = openWidth.coerceIn(0f, safeRow)
            val reserve = firstCandidateReserve(safeRow, firstCandidateExtentPx)
            val maxByReserve = (safeRow - reserve).coerceAtLeast(0f)
            val needed = answersNeededWidthPx.coerceAtLeast(0f)
            return maxOf(safeOpen, minOf(maxByReserve, needed)).coerceAtMost(safeRow)
        }
    }
}
