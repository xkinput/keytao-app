package ink.rea.keytao_app

import android.content.Context
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Rect
import android.graphics.RectF
import android.graphics.RenderNode
import android.os.Build
import android.view.MotionEvent
import android.view.View
import androidx.annotation.RequiresApi
import kotlin.math.min
import kotlin.math.roundToInt

internal const val HANDWRITING_MIN_PAD_WIDTH_DP = 120f
internal const val HANDWRITING_MIN_PAD_HEIGHT_DP = 100f
internal const val HANDWRITING_TOGGLE_MARGIN_DP = 4f
internal const val HANDWRITING_TOGGLE_HIT_SIZE_DP = 40f
internal const val HANDWRITING_TOGGLE_ICON_SIZE_DP = 22f
internal const val HANDWRITING_FULL_INK_WIDTH_DP = 7.5f
internal const val HANDWRITING_FULL_INK_EDGE_DP = 2.0f
internal const val HANDWRITING_FULL_VEIL_ALPHA = 0.40f
internal const val HANDWRITING_BOTTOM_ROW_MIN_KEY_WIDTH_DP = 34f

internal fun isHandwritingPadBigEnoughForToggle(padWidthDp: Float, padHeightDp: Float): Boolean =
    padWidthDp >= HANDWRITING_MIN_PAD_WIDTH_DP - 0.01f &&
        padHeightDp >= HANDWRITING_MIN_PAD_HEIGHT_DP - 0.01f

internal data class HandwritingToggleButtonLayout(
    val left: Float,
    val top: Float,
    val right: Float,
    val bottom: Float,
) {
    val width: Float get() = (right - left).coerceAtLeast(0f)
    val height: Float get() = (bottom - top).coerceAtLeast(0f)
    val centerX: Float get() = (left + right) * 0.5f
    val centerY: Float get() = (top + bottom) * 0.5f
}

internal fun computeHandwritingToggleButtonLayout(
    padLeft: Float,
    padTop: Float,
    padWidth: Float,
    padHeight: Float,
    density: Float,
): HandwritingToggleButtonLayout? {
    if (density <= 0f || padWidth <= 0f || padHeight <= 0f) return null
    val padWidthDp = padWidth / density
    val padHeightDp = padHeight / density
    if (!isHandwritingPadBigEnoughForToggle(padWidthDp, padHeightDp)) return null
    val margin = HANDWRITING_TOGGLE_MARGIN_DP * density
    val hitSize = HANDWRITING_TOGGLE_HIT_SIZE_DP * density
    val right = padLeft + padWidth - margin
    val bottom = padTop + padHeight - margin
    return HandwritingToggleButtonLayout(
        left = right - hitSize,
        top = bottom - hitSize,
        right = right,
        bottom = bottom,
    )
}

internal fun computeHandwritingToggleButtonRect(
    padRect: RectF,
    density: Float,
): RectF? {
    val layout = computeHandwritingToggleButtonLayout(
        padLeft = padRect.left,
        padTop = padRect.top,
        padWidth = padRect.width(),
        padHeight = padRect.height(),
        density = density,
    ) ?: return null
    return RectF(layout.left, layout.top, layout.right, layout.bottom)
}

internal data class HandwritingFullScreenEligibilityInput(
    val userPreferredFullScreen: Boolean,
    val modelReady: Boolean,
    val hasHandwritingLayout: Boolean,
    val isWritingLayer: Boolean,
    val inputViewShown: Boolean,
    val windowHidden: Boolean,
    val screenOff: Boolean,
    val candidateStripOnly: Boolean,
    val candidatePanelExpanded: Boolean,
    val emojiSearchActive: Boolean,
    val voiceActive: Boolean,
    val aiPanelOpen: Boolean,
    val wordCardShowing: Boolean,
    val packageSwitcherOpen: Boolean,
    val availableLayerWidthDp: Float,
    val availableLayerHeightDp: Float,
)

internal fun shouldActivateHandwritingFullScreen(input: HandwritingFullScreenEligibilityInput): Boolean {
    if (!input.userPreferredFullScreen) return false
    if (!input.modelReady) return false
    if (!input.hasHandwritingLayout || !input.isWritingLayer) return false
    if (!input.inputViewShown || input.windowHidden || input.screenOff) return false
    if (input.candidateStripOnly ||
        input.candidatePanelExpanded ||
        input.emojiSearchActive ||
        input.voiceActive ||
        input.aiPanelOpen ||
        input.wordCardShowing ||
        input.packageSwitcherOpen
    ) {
        return false
    }
    return isHandwritingPadBigEnoughForToggle(input.availableLayerWidthDp, input.availableLayerHeightDp)
}

internal enum class HandwritingFullScreenBackOutcome {
    NOT_HANDLED,
    CONSUMED_NO_OP_INK_PRESENT,
    CONSUMED_EXIT_TO_KEYBOARD_AREA,
}

internal fun resolveHandwritingFullScreenBack(
    fullScreenActive: Boolean,
    hasInkOnScreen: Boolean,
): HandwritingFullScreenBackOutcome {
    if (!fullScreenActive) return HandwritingFullScreenBackOutcome.NOT_HANDLED
    return if (hasInkOnScreen) {
        HandwritingFullScreenBackOutcome.CONSUMED_NO_OP_INK_PRESENT
    } else {
        HandwritingFullScreenBackOutcome.CONSUMED_EXIT_TO_KEYBOARD_AREA
    }
}

private val HANDWRITING_CHARACTER_COMMAND_TYPES = setOf(
    KeyCommandTypes.INPUT,
    KeyCommandTypes.DIRECT_INPUT,
    KeyCommandTypes.RIME_INPUT,
)

private fun isHandwritingSideCharacterKey(key: KeySpec): Boolean =
    key.action.type in HANDWRITING_CHARACTER_COMMAND_TYPES

private fun alternateForSideCharacter(key: KeySpec, ascii: Boolean): KeyAlternate? {
    val label = if (ascii) (key.asciiLabel ?: key.label) else key.label
    val value = if (ascii) (key.asciiValue ?: key.value) else key.value
    val rimeValue = if (ascii) null else key.rimeValue
    val action = if (ascii) {
        key.asciiAction ?: KeyCommand.input(value)
    } else {
        key.action
    }
    if (label.isEmpty() && value.isEmpty() && action.value.isNullOrEmpty()) return null
    val hasExplicit = if (ascii) {
        key.asciiAction != null
    } else {
        key.hasExplicitAction
    }
    return KeyAlternate(
        label = label.ifEmpty { value },
        value = value.takeIf { it.isNotEmpty() },
        rimeValue = rimeValue,
        action = action,
        hasExplicitAction = hasExplicit,
    )
}

private fun appendMergedAlternate(target: MutableList<KeyAlternate>, alt: KeyAlternate) {
    if (target.none { it.label == alt.label && it.action == alt.action }) {
        target.add(alt)
    }
}

private fun appendResolvedAlternates(target: MutableList<KeyAlternate>, key: KeySpec, ascii: Boolean) {
    for ((label, cmd) in resolveExplicitAlternates(key, english = ascii, isSymbolLayer = false)) {
        appendMergedAlternate(
            target,
            KeyAlternate(
                label = label,
                value = cmd.value,
                action = cmd,
                hasExplicitAction = true,
            ),
        )
    }
}

private fun mergeSideCharacterKeys(first: KeySpec, others: List<KeySpec>): KeySpec {
    if (others.isEmpty()) return first.copy(rowSpan = 1)

    val mergedAlts = first.alternates.toMutableList()
    if (mergedAlts.isEmpty() && first.longPress == null && !first.hint.isNullOrBlank()) {
        appendResolvedAlternates(mergedAlts, first, ascii = false)
    }
    for (other in others) {
        alternateForSideCharacter(other, ascii = false)?.let { appendMergedAlternate(mergedAlts, it) }
        for (extra in other.alternates) {
            appendMergedAlternate(mergedAlts, extra)
        }
        appendResolvedAlternates(mergedAlts, other, ascii = false)
    }

    val mergedAsciiAlts = first.asciiAlternates.toMutableList()
    if (mergedAsciiAlts.isEmpty() && first.asciiLongPress == null && first.longPress == null && !first.hint.isNullOrBlank()) {
        appendResolvedAlternates(mergedAsciiAlts, first, ascii = true)
    }
    for (other in others) {
        alternateForSideCharacter(other, ascii = true)?.let { appendMergedAlternate(mergedAsciiAlts, it) }
        for (extra in other.asciiAlternates) {
            appendMergedAlternate(mergedAsciiAlts, extra)
        }
        appendResolvedAlternates(mergedAsciiAlts, other, ascii = true)
    }

    return first.copy(
        rowSpan = 1,
        alternates = mergedAlts,
        asciiAlternates = mergedAsciiAlts,
    )
}

/**
 * Builds the single key row shown under the candidate row during Android full-screen
 * handwriting:
 * - starts from the last row of the layout;
 * - inserts before its last key: the first character key standing beside the pad
 *   (with any remaining character keys beside the pad merged into its long-press
 *   alternates) and the backspace key beside the pad;
 * - preserves every key's functions (long press, swipe, alternates, edited values);
 * - enforces at least [minKeyWidthDp] (34 dp on 360 dp phones) for every key by
 *   reducing the space key first, then other wide keys if needed.
 */
internal fun buildHandwritingFullScreenBottomRow(
    rows: List<List<KeySpec>>,
    availableRowWidthDp: Float,
    horizontalGapDp: Float,
    minKeyWidthDp: Float = HANDWRITING_BOTTOM_ROW_MIN_KEY_WIDTH_DP,
): List<KeySpec> {
    if (rows.isEmpty()) return emptyList()

    val lastRow = rows.last()
        .filter { it.action.type != KeyCommandTypes.HANDWRITING }
        .map { it.copy(rowSpan = 1) }

    val sideKeys = if (rows.size > 1) {
        rows.dropLast(1)
            .flatten()
            .filter { it.action.type != KeyCommandTypes.HANDWRITING }
    } else {
        emptyList()
    }

    val sideCharKeys = sideKeys.filter(::isHandwritingSideCharacterKey)
    val mergedCharKey = sideCharKeys.firstOrNull()?.let { first ->
        mergeSideCharacterKeys(first, sideCharKeys.drop(1))
    }
    val sideBackspaceKey = sideKeys.firstOrNull { it.action.type == KeyCommandTypes.BACKSPACE }
        ?.takeIf { lastRow.none { k -> k.action.type == KeyCommandTypes.BACKSPACE } }
        ?.copy(rowSpan = 1)

    val inserted = listOfNotNull(mergedCharKey, sideBackspaceKey)
    val assembled = if (lastRow.isEmpty()) {
        inserted
    } else {
        lastRow.dropLast(1) + inserted + lastRow.last()
    }
    if (assembled.isEmpty()) return emptyList()

    return enforceMinimumRowKeyWidths(
        row = assembled,
        availableRowWidthDp = availableRowWidthDp,
        horizontalGapDp = horizontalGapDp,
        minKeyWidthDp = minKeyWidthDp,
    )
}

internal fun enforceMinimumRowKeyWidths(
    row: List<KeySpec>,
    availableRowWidthDp: Float,
    horizontalGapDp: Float,
    minKeyWidthDp: Float = HANDWRITING_BOTTOM_ROW_MIN_KEY_WIDTH_DP,
): List<KeySpec> {
    if (row.isEmpty()) return emptyList()
    val gapTotal = horizontalGapDp.coerceAtLeast(0f) * (row.size - 1).coerceAtLeast(0)
    val netWidth = availableRowWidthDp - gapTotal
    if (netWidth <= 1f) return row

    val weights = DoubleArray(row.size) { row[it].weight.coerceAtLeast(0.1f).toDouble() }
    val sumWeights = weights.sum().coerceAtLeast(0.1)
    val widths = DoubleArray(row.size) { netWidth * (weights[it] / sumWeights) }

    val floorW = min(minKeyWidthDp.toDouble(), netWidth.toDouble() / row.size.toDouble())
    var deficit = 0.0
    for (i in widths.indices) {
        if (widths[i] < floorW) {
            deficit += (floorW - widths[i])
            widths[i] = floorW
        }
    }
    if (deficit <= 1e-4) {
        return row.map { key ->
            if (key.gapLeft != 0f || key.gapRight != 0f) key.copy(gapLeft = 0f, gapRight = 0f) else key
        }
    }

    // 1. Space key gives way first.
    val spaceIndices = row.indices.filter { row[it].action.type == KeyCommandTypes.SPACE }
    deficit = deductSurplus(widths, spaceIndices, floorW, deficit)

    // 2. If deficit still remains, other keys wider than floorW give way proportionally.
    if (deficit > 1e-4) {
        val otherIndices = row.indices.filter { it !in spaceIndices && widths[it] > floorW }
        deductSurplus(widths, otherIndices, floorW, deficit)
    }

    val adjustedSum = widths.sum().coerceAtLeast(1.0)
    return row.mapIndexed { idx, key ->
        val nextWeight = ((widths[idx] / adjustedSum) * sumWeights).toFloat().coerceAtLeast(0.1f)
        key.copy(weight = nextWeight, gapLeft = 0f, gapRight = 0f)
    }
}

private fun deductSurplus(
    widths: DoubleArray,
    indices: List<Int>,
    floorW: Double,
    deficit: Double,
): Double {
    if (deficit <= 1e-4 || indices.isEmpty()) return deficit
    var totalSurplus = 0.0
    for (i in indices) {
        totalSurplus += (widths[i] - floorW).coerceAtLeast(0.0)
    }
    if (totalSurplus <= 1e-4) return deficit
    val take = min(deficit, totalSurplus)
    for (i in indices) {
        val surplus = (widths[i] - floorW).coerceAtLeast(0.0)
        if (surplus > 0.0) {
            widths[i] -= take * (surplus / totalSurplus)
        }
    }
    return (deficit - take).coerceAtLeast(0.0)
}

internal fun computeHandwritingFullScreenRowContentHeightDp(
    normalKeyboardHeightDp: Float,
    normalRowCount: Int,
    candidateBarHeightDp: Float,
    verticalGapDp: Float,
    keyInsetYDp: Float = 0f,
): Float {
    val stack = KeytaoRowLayout.computeRowStack(
        availableHeight = normalKeyboardHeightDp.coerceAtLeast(48f),
        rowCount = normalRowCount.coerceAtLeast(1),
        barHeight = candidateBarHeightDp.coerceAtLeast(24f),
        verticalGap = verticalGapDp.coerceAtLeast(0f),
        keyInsetY = keyInsetYDp.coerceAtLeast(0f),
    )
    return (stack.startOffset + stack.rowHeight + stack.rowGap).coerceAtLeast(44f)
}

internal fun computeKeyboardBottomReservedInsetPx(
    requestedPx: Float,
    viewHeightPx: Float,
    keyboardTopPx: Float,
    showCandidateStrip: Boolean,
    handwritingFullScreenSingleRow: Boolean,
    density: Float,
): Float {
    val minKeyboardContentHeightPx = when {
        showCandidateStrip -> 0f
        handwritingFullScreenSingleRow -> 40f * density
        else -> 180f * density
    }
    val available = (viewHeightPx - keyboardTopPx - minKeyboardContentHeightPx).coerceAtLeast(0f)
    return min(requestedPx, available)
}

internal fun shouldCommitHandwritingBeforeCommand(
    command: KeyCommand,
    handwritingFullScreenMode: Boolean,
): Boolean = when (command.type) {
    KeyCommandTypes.BACKSPACE,
    KeyCommandTypes.BACKSPACE_GESTURE,
    KeyCommandTypes.DISMISS_KEYBOARD,
    KeyCommandTypes.RESET,
    KeyCommandTypes.SHIFT,
    KeyCommandTypes.SETTING,
    KeyCommandTypes.HANDWRITING,
    -> false
    KeyCommandTypes.ONE_HANDED,
    KeyCommandTypes.FLOATING,
    -> handwritingFullScreenMode
    KeyCommandTypes.PANEL -> command.value !in setOf(
        "close",
        "dismissClipboard",
        "colorPickerDrag",
        "colorPickerConfirm",
        "colorPickerCancel",
    )
    else -> true
}

internal fun prepareHandwritingFullScreenExpandCandidates(
    controller: KeytaoHandwritingController<() -> Unit>,
    fullScreenActive: Boolean,
    openPanel: () -> Unit,
): Boolean {
    if (!fullScreenActive) return false
    return controller.onExpandCandidatesInFullScreen(openPanel)
}

/**
 * Coordinates user-requested exit from full-screen handwriting while a stroke or
 * recognition is still finishing.
 *
 * "Closing" is derived (`exitRequested && controller.currentSessionState.waitingKeyCommit`)
 * so it can never remain stuck when an in-place reset discards waiting keys.
 */
internal class HandwritingFullScreenExitCoordinator {
    var exitRequested: Boolean = false
        private set

    fun isClosing(controller: KeytaoHandwritingController<*>?): Boolean =
        exitRequested && controller?.currentSessionState?.waitingKeyCommit == true

    fun requestExit(
        controller: KeytaoHandwritingController<() -> Unit>?,
        finishExit: () -> Unit,
    ) {
        controller?.cancelPendingExpandCandidates()
        if (isClosing(controller)) return
        if (controller != null && controller.hasActiveStrokesOrWait) {
            exitRequested = true
            val waited = controller.onBeforeKeyCommit {
                exitRequested = false
                finishExit()
            }
            if (!waited) {
                exitRequested = false
                finishExit()
            }
        } else {
            exitRequested = false
            finishExit()
        }
    }

    fun onPendingKeysDiscarded(finishExit: () -> Unit) {
        if (!exitRequested) return
        exitRequested = false
        finishExit()
    }

    fun consumeExitRequestedOnFullScreenExit(): Boolean {
        val wasRequested = exitRequested
        exitRequested = false
        return wasRequested
    }

    fun clear() {
        exitRequested = false
    }
}

internal data class HandwritingFullScreenOverlayColors(
    val veil: KeytaoRgba,
    val halo: KeytaoRgba,
    val ink: KeytaoRgba,
) {
    val veilArgb: Int get() = (veil.alpha shl 24) or (veil.red shl 16) or (veil.green shl 8) or veil.blue
    val haloArgb: Int get() = (halo.alpha shl 24) or (halo.red shl 16) or (halo.green shl 8) or halo.blue
    val inkArgb: Int get() = (ink.alpha shl 24) or (ink.red shl 16) or (ink.green shl 8) or ink.blue
}

internal fun resolveHandwritingFullScreenOverlayColors(
    isDark: Boolean,
    panelBackground: KeytaoRgba,
    keyBackground: KeytaoRgba,
    keyForeground: KeytaoRgba,
): HandwritingFullScreenOverlayColors {
    val backdrop = if (isDark) KeytaoRgba(17, 18, 20, 255) else KeytaoRgba(255, 255, 255, 255)
    val kbOpaque = KeytaoColorMath.compositeOver(panelBackground, backdrop).copy(alpha = 255)
    val padEffective = KeytaoColorMath.compositeOver(keyBackground, kbOpaque)
    val padInk = KeytaoColorMath.readableForeground(
        preferred = keyForeground,
        over = padEffective,
        fallbacks = listOf(
            if (isDark) KeytaoRgba(238, 241, 246, 255) else KeytaoRgba(28, 39, 51, 255),
        ),
        minRatio = 4.5,
    )
    // Ensure ink is also readable directly over the 2 dp keyboard-background edge halo.
    val ink = KeytaoColorMath.readableForeground(
        preferred = padInk,
        over = kbOpaque,
        fallbacks = listOf(
            if (isDark) KeytaoRgba(238, 241, 246, 255) else KeytaoRgba(28, 39, 51, 255),
        ),
        minRatio = 4.5,
    )
    val veilAlpha = (255f * HANDWRITING_FULL_VEIL_ALPHA).roundToInt().coerceIn(0, 255)
    return HandwritingFullScreenOverlayColors(
        veil = kbOpaque.copy(alpha = veilAlpha),
        halo = kbOpaque.copy(alpha = 255),
        ink = ink.copy(alpha = 255),
    )
}

/**
 * Full-screen handwriting surface hosted inside [KeytaoKeyboardHost] from the top
 * of the IME window to the top edge of the bottom bar.
 *
 * Created only when full-screen handwriting starts and removed immediately when it
 * ends. Repaints only the dirty stroke rectangle on move events.
 */
internal class KeytaoHandwritingOverlayView(
    context: Context,
    internal val strokeBuffer: HandwritingStrokeBuffer,
) : View(context) {
    interface Listener {
        fun onOverlayStrokeDown(x: Float, y: Float, areaWidth: Float, areaHeight: Float): Boolean
        fun onOverlayStrokeUp()
        fun onOverlayStrokeCancel()
        fun onOverlayAreaSizeChanged(width: Int, height: Int)
    }

    var listener: Listener? = null

    private val veilPaint = Paint().apply { style = Paint.Style.FILL }
    private val haloPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeCap = Paint.Cap.ROUND
        strokeJoin = Paint.Join.ROUND
    }
    private val inkPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeCap = Paint.Cap.ROUND
        strokeJoin = Paint.Join.ROUND
    }

    private var activePointerId: Int? = null
    private var ignorePointer: Boolean = false
    private var lastGestureExclusionRect: Rect? = null
    private var themeVersion: Int = 0
    private var completedHaloCacheNode: Any? = null
    private var completedInkCacheNode: Any? = null
    private var cachedCompletedVersion: Int = -1
    private var cachedNodeWidth: Int = -1
    private var cachedNodeHeight: Int = -1
    private var cachedNodeThemeVersion: Int = -1

    private val density: Float get() = resources.displayMetrics.density
    private val inkWidthPx: Float get() = HANDWRITING_FULL_INK_WIDTH_DP * density
    private val haloWidthPx: Float get() = (HANDWRITING_FULL_INK_WIDTH_DP + HANDWRITING_FULL_INK_EDGE_DP * 2f) * density

    val hasInk: Boolean get() = !strokeBuffer.isEmpty

    init {
        contentDescription = "手写区"
        isClickable = false
        isFocusable = false
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_YES
    }

    fun updateTheme(theme: KeytaoImeTheme) {
        val colors = resolveHandwritingFullScreenOverlayColors(
            isDark = theme.isDark,
            panelBackground = KeytaoRgba(
                theme.panelBackground.red,
                theme.panelBackground.green,
                theme.panelBackground.blue,
                theme.panelBackground.alpha,
            ),
            keyBackground = KeytaoRgba(
                theme.key.background.red,
                theme.key.background.green,
                theme.key.background.blue,
                theme.key.background.alpha,
            ),
            keyForeground = KeytaoRgba(
                theme.keyForeground.red,
                theme.keyForeground.green,
                theme.keyForeground.blue,
                theme.keyForeground.alpha,
            ),
        )
        veilPaint.color = colors.veilArgb
        haloPaint.color = colors.haloArgb
        inkPaint.color = colors.inkArgb
        themeVersion += 1
        invalidate()
    }

    fun clearStrokes() {
        strokeBuffer.clear()
        discardCompletedNodes()
        invalidate()
    }

    fun popStroke() {
        if (strokeBuffer.popLastStroke()) {
            if (strokeBuffer.completedStrokeCount == 0) {
                discardCompletedNodes()
            }
            invalidate()
        }
    }

    fun startStrokeAt(x: Float, y: Float) {
        if (width <= 0 || height <= 0) return
        strokeBuffer.resetDirty()
        strokeBuffer.beginStroke(
            rawX = x,
            rawY = y,
            padWidth = width.toFloat(),
            padHeight = height.toFloat(),
            visualStrokeWidthPx = haloWidthPx,
        )
        invalidateDirtyStrokeRect()
    }

    fun finishActiveStrokeForWait() {
        if (width <= 0 || height <= 0) return
        strokeBuffer.resetDirty()
        if (strokeBuffer.finishActiveStroke(height.toFloat(), visualStrokeWidthPx = haloWidthPx)) {
            invalidateDirtyStrokeRect()
        }
    }

    fun ignoreActivePointer() {
        ignorePointer = true
        strokeBuffer.discardActiveStroke()
        invalidate()
    }

    fun snapshotStrokes(): HandwritingStrokeSnapshot? {
        if (width <= 0 || height <= 0) return null
        return strokeBuffer.snapshotCompleted(width.toFloat(), height.toFloat())
    }

    fun clearGestureExclusion() {
        updateGestureExclusion(null)
    }

    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
        super.onSizeChanged(w, h, oldw, oldh)
        if (w > 0 && h > 0) {
            updateGestureExclusion(Rect(0, 0, w, h))
        } else {
            updateGestureExclusion(null)
        }
        if (oldw > 0 && oldh > 0 && (w != oldw || h != oldh)) {
            activePointerId = null
            ignorePointer = false
            listener?.onOverlayAreaSizeChanged(w, h)
        }
    }

    override fun onDetachedFromWindow() {
        activePointerId = null
        ignorePointer = false
        updateGestureExclusion(null)
        discardCompletedNodes()
        super.onDetachedFromWindow()
    }

    private fun updateGestureExclusion(rect: Rect?) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return
        if (rect == lastGestureExclusionRect) return
        lastGestureExclusionRect = rect?.let { Rect(it) }
        systemGestureExclusionRects = if (rect != null && !rect.isEmpty) listOf(rect) else emptyList()
    }

    override fun onTouchEvent(event: MotionEvent): Boolean {
        if (width <= 0 || height <= 0) return false
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                if (activePointerId == null) {
                    val pointerId = event.getPointerId(0)
                    activePointerId = pointerId
                    ignorePointer = false
                    val x = event.x.coerceIn(0f, width.toFloat())
                    val y = event.y.coerceIn(0f, height.toFloat())
                    val accepted = listener?.onOverlayStrokeDown(x, y, width.toFloat(), height.toFloat()) ?: false
                    if (!accepted) {
                        activePointerId = null
                    }
                }
                return true
            }
            MotionEvent.ACTION_POINTER_DOWN -> {
                // One finger owns the writing surface; ignore extra fingers.
                return true
            }
            MotionEvent.ACTION_MOVE -> {
                val pid = activePointerId
                if (pid != null && !ignorePointer) {
                    val pIdx = event.findPointerIndex(pid)
                    if (pIdx >= 0) {
                        val areaW = width.toFloat()
                        val areaH = height.toFloat()
                        val visualW = haloWidthPx
                        strokeBuffer.resetDirty()
                        val hist = event.historySize
                        for (h in 0 until hist) {
                            strokeBuffer.appendPoint(
                                rawX = event.getHistoricalX(pIdx, h),
                                rawY = event.getHistoricalY(pIdx, h),
                                padWidth = areaW,
                                padHeight = areaH,
                                visualStrokeWidthPx = visualW,
                            )
                        }
                        strokeBuffer.appendPoint(
                            rawX = event.getX(pIdx),
                            rawY = event.getY(pIdx),
                            padWidth = areaW,
                            padHeight = areaH,
                            visualStrokeWidthPx = visualW,
                        )
                        if (strokeBuffer.hasDirty) {
                            invalidateDirtyStrokeRect()
                        }
                    }
                }
                return true
            }
            MotionEvent.ACTION_POINTER_UP -> {
                val pointerId = event.getPointerId(event.actionIndex)
                if (pointerId == activePointerId) {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
                        (event.flags and MotionEvent.FLAG_CANCELED) != 0
                    ) {
                        cancelPointerStroke()
                    } else {
                        finishPointerStroke()
                    }
                }
                return true
            }
            MotionEvent.ACTION_UP -> {
                val pointerId = event.getPointerId(event.actionIndex)
                if (pointerId == activePointerId) {
                    finishPointerStroke()
                } else {
                    activePointerId = null
                    ignorePointer = false
                }
                return true
            }
            MotionEvent.ACTION_CANCEL -> {
                if (activePointerId != null) {
                    cancelPointerStroke()
                }
                return true
            }
        }
        return true
    }

    private fun cancelPointerStroke() {
        activePointerId = null
        if (!ignorePointer) {
            strokeBuffer.discardActiveStroke()
            invalidate()
            listener?.onOverlayStrokeCancel()
        }
        ignorePointer = false
    }

    private fun finishPointerStroke() {
        activePointerId = null
        if (!ignorePointer) {
            strokeBuffer.resetDirty()
            strokeBuffer.finishActiveStroke(height.toFloat(), visualStrokeWidthPx = haloWidthPx)
            invalidateDirtyStrokeRect()
            listener?.onOverlayStrokeUp()
        }
        ignorePointer = false
    }

    private fun invalidateDirtyStrokeRect() {
        if (!strokeBuffer.hasDirty || width <= 0 || height <= 0) return
        val l = strokeBuffer.dirtyLeft.coerceAtLeast(0f).toDirtyFloor()
        val t = strokeBuffer.dirtyTop.coerceAtLeast(0f).toDirtyFloor()
        val r = strokeBuffer.dirtyRight.coerceAtMost(width.toFloat()).toDirtyCeil()
        val b = strokeBuffer.dirtyBottom.coerceAtMost(height.toFloat()).toDirtyCeil()
        @Suppress("DEPRECATION")
        invalidate(l, t, r, b)
    }

    private fun discardCompletedNodes() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            (completedHaloCacheNode as? RenderNode)?.discardDisplayList()
            (completedInkCacheNode as? RenderNode)?.discardDisplayList()
        }
        cachedCompletedVersion = -1
    }

    @RequiresApi(Build.VERSION_CODES.Q)
    private fun ensureCompletedRenderNodes(): Pair<RenderNode, RenderNode> {
        val haloNode = (completedHaloCacheNode as? RenderNode)
            ?: RenderNode("KeytaoHandwritingCompletedHalo").also { completedHaloCacheNode = it }
        val inkNode = (completedInkCacheNode as? RenderNode)
            ?: RenderNode("KeytaoHandwritingCompletedInk").also { completedInkCacheNode = it }
        val ver = strokeBuffer.completedVersion
        if (cachedCompletedVersion != ver ||
            cachedNodeWidth != width ||
            cachedNodeHeight != height ||
            cachedNodeThemeVersion != themeVersion ||
            !haloNode.hasDisplayList() ||
            !inkNode.hasDisplayList()
        ) {
            haloNode.setPosition(0, 0, width, height)
            val haloRec = haloNode.beginRecording(width, height)
            try {
                haloPaint.strokeWidth = haloWidthPx
                strokeBuffer.drawCompletedStrokes(haloRec, 0f, 0f, haloPaint)
            } finally {
                haloNode.endRecording()
            }
            inkNode.setPosition(0, 0, width, height)
            val inkRec = inkNode.beginRecording(width, height)
            try {
                inkPaint.strokeWidth = inkWidthPx
                strokeBuffer.drawCompletedStrokes(inkRec, 0f, 0f, inkPaint)
            } finally {
                inkNode.endRecording()
            }
            cachedCompletedVersion = ver
            cachedNodeWidth = width
            cachedNodeHeight = height
            cachedNodeThemeVersion = themeVersion
        }
        return haloNode to inkNode
    }

    override fun onDraw(canvas: Canvas) {
        if (width <= 0 || height <= 0) return
        canvas.drawRect(0f, 0f, width.toFloat(), height.toFloat(), veilPaint)
        if (strokeBuffer.isEmpty) return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && canvas.isHardwareAccelerated) {
            val completedNodes = if (strokeBuffer.completedStrokeCount > 0) {
                ensureCompletedRenderNodes()
            } else {
                null
            }
            val hasActive = strokeBuffer.hasActiveStroke
            // Paint order matches the software path: all halos (completed then running),
            // then all inks (completed then running), so crossings never shift on finger-up.
            if (completedNodes != null) {
                canvas.drawRenderNode(completedNodes.first)
            }
            if (hasActive) {
                haloPaint.strokeWidth = haloWidthPx
                strokeBuffer.drawActiveStroke(canvas, 0f, 0f, haloPaint)
            }
            if (completedNodes != null) {
                canvas.drawRenderNode(completedNodes.second)
            }
            if (hasActive) {
                inkPaint.strokeWidth = inkWidthPx
                strokeBuffer.drawActiveStroke(canvas, 0f, 0f, inkPaint)
            }
            return
        }
        haloPaint.strokeWidth = haloWidthPx
        strokeBuffer.drawStrokes(canvas, 0f, 0f, haloPaint)
        inkPaint.strokeWidth = inkWidthPx
        strokeBuffer.drawStrokes(canvas, 0f, 0f, inkPaint)
    }
}
