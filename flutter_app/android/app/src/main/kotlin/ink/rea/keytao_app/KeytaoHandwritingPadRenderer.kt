package ink.rea.keytao_app

import android.graphics.Canvas
import android.graphics.Color
import android.graphics.DashPathEffect
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PathMeasure
import android.graphics.RectF
import android.graphics.Typeface
import kotlin.math.ceil
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

internal data class HandwritingPadColors(
    val padBackground: KeytaoRgba,
    val padBorder: KeytaoRgba,
    val ink: KeytaoRgba,
    val cellOutline: KeytaoRgba,
    val paleStroke: KeytaoRgba,
    val buttonGoBackground: KeytaoRgba,
    val buttonGoForeground: KeytaoRgba,
    val buttonRunBackground: KeytaoRgba,
    val buttonRunBorder: KeytaoRgba,
    val buttonRunFill: KeytaoRgba,
    val buttonRunText: KeytaoRgba,
    val buttonRunCancel: KeytaoRgba,
    val toggleAccent: KeytaoRgba = ink,
)

private fun KeytaoRgba.toArgbInt(): Int = Color.argb(alpha, red, green, blue)

private fun blendRgba(bg: KeytaoRgba, fg: KeytaoRgba, ratio: Double): KeytaoRgba {
    val t = ratio.coerceIn(0.0, 1.0)
    val inv = 1.0 - t
    return KeytaoRgba(
        red = (bg.red * inv + fg.red * t).roundToInt().coerceIn(0, 255),
        green = (bg.green * inv + fg.green * t).roundToInt().coerceIn(0, 255),
        blue = (bg.blue * inv + fg.blue * t).roundToInt().coerceIn(0, 255),
        alpha = 255,
    )
}

private const val HANDWRITING_SIZE_TEXT_ALPHA = 0.86

private fun sizeTextContrastRatio(fg: KeytaoRgba, bg: KeytaoRgba): Double {
    val fg86 = fg.copy(alpha = (255 * HANDWRITING_SIZE_TEXT_ALPHA).roundToInt())
    return KeytaoColorMath.contrastRatio(KeytaoColorMath.compositeOver(fg86, bg), bg)
}

private fun goButtonPassesContrast(fg: KeytaoRgba, bg: KeytaoRgba): Boolean =
    KeytaoColorMath.contrastRatio(fg, bg) >= 4.5 && sizeTextContrastRatio(fg, bg) >= 4.5

private fun shiftBackgroundForGoButton(baseBg: KeytaoRgba, fg: KeytaoRgba): KeytaoRgba {
    val target = if (KeytaoColorMath.relativeLuminance(fg) >= 0.5) {
        KeytaoRgba(0, 0, 0, 255)
    } else {
        KeytaoRgba(255, 255, 255, 255)
    }
    var lo = 0.0
    var hi = 1.0
    var best = target
    repeat(18) {
        val mid = (lo + hi) * 0.5
        val candidate = blendRgba(baseBg, target, mid)
        if (goButtonPassesContrast(fg, candidate)) {
            best = candidate
            hi = mid
        } else {
            lo = mid
        }
    }
    return best
}

private fun softenPaleStroke(candidate: KeytaoRgba, padEffective: KeytaoRgba): KeytaoRgba {
    if (KeytaoColorMath.contrastRatio(candidate, padEffective) <= 1.85) return candidate
    var lo = 0.0
    var hi = 1.0
    var best = blendRgba(padEffective, candidate, 0.25)
    repeat(16) {
        val mid = (lo + hi) * 0.5
        val c = blendRgba(padEffective, candidate, mid)
        if (KeytaoColorMath.contrastRatio(c, padEffective) <= 1.50) {
            best = c
            lo = mid
        } else {
            hi = mid
        }
    }
    return best
}

internal fun resolveHandwritingPadColors(
    isDark: Boolean,
    effectiveKeyboardBackground: KeytaoRgba,
    keyBackground: KeytaoRgba,
    keyBorder: KeytaoRgba,
    panelBorder: KeytaoRgba,
    keyForeground: KeytaoRgba,
    fnBackground: KeytaoRgba,
    fnBorder: KeytaoRgba,
    accentColor: KeytaoRgba,
    accentForeground: KeytaoRgba,
    mutedForeground: KeytaoRgba,
): HandwritingPadColors {
    val kbOpaque = effectiveKeyboardBackground.copy(alpha = 255)
    val padEffective = KeytaoColorMath.compositeOver(keyBackground, kbOpaque)

    val ink = KeytaoColorMath.readableForeground(
        preferred = keyForeground,
        over = padEffective,
        fallbacks = listOf(
            if (isDark) KeytaoRgba(238, 241, 246, 255) else KeytaoRgba(28, 39, 51, 255),
        ),
        minRatio = 4.5,
    )

    val padBorderComposite = KeytaoColorMath.compositeOver(keyBorder, kbOpaque)
    val padBorder = when {
        keyBorder.alpha >= 24 && KeytaoColorMath.contrastRatio(padBorderComposite, padEffective) >= 1.12 -> keyBorder
        panelBorder.alpha >= 24 && KeytaoColorMath.contrastRatio(
            KeytaoColorMath.compositeOver(panelBorder, kbOpaque),
            padEffective,
        ) >= 1.12 -> panelBorder
        else -> ink.copy(alpha = if (isDark) 52 else 40)
    }

    val accentOpaque = KeytaoColorMath.compositeOver(accentColor, kbOpaque)
    val fnBorderComposite = KeytaoColorMath.compositeOver(fnBorder, padEffective)
    val cellOutline = if (fnBorder.alpha >= 48 && KeytaoColorMath.contrastRatio(fnBorderComposite, padEffective) >= 1.28) {
        fnBorderComposite
    } else {
        val accentTint = blendRgba(padEffective, accentOpaque, if (isDark) 0.42 else 0.34)
        if (KeytaoColorMath.contrastRatio(accentTint, padEffective) >= 1.32) {
            accentTint
        } else {
            blendRgba(padEffective, ink, if (isDark) 0.32 else 0.26)
        }
    }

    val fnBgComposite = KeytaoColorMath.compositeOver(fnBackground, padEffective)
    val fnBgContrast = KeytaoColorMath.contrastRatio(fnBgComposite, padEffective)
    val rawPaleStroke = if (fnBackground.alpha >= 48 && fnBgContrast >= 1.20) {
        fnBgComposite
    } else {
        val accentPale = blendRgba(padEffective, accentOpaque, if (isDark) 0.28 else 0.20)
        if (KeytaoColorMath.contrastRatio(accentPale, padEffective) >= 1.20) {
            accentPale
        } else {
            blendRgba(padEffective, ink, if (isDark) 0.22 else 0.16)
        }
    }
    val paleStroke = softenPaleStroke(rawPaleStroke, padEffective)

    // Keep the theme's accent colour untouched wherever primary text and 0.86-alpha size text
    // already reach 4.5:1. Otherwise keep the preferred foreground (white stays white on blue
    // themes) and move the button background minimally until both reach 4.5:1.
    val baseGoBg = if (accentColor.alpha >= 230) accentColor.copy(alpha = 255) else accentOpaque
    val white = KeytaoRgba(255, 255, 255, 255)
    val darkOnAccent = KeytaoRgba(16, 33, 60, 255)
    val preferredFg = accentForeground.takeIf { it.alpha >= 200 }?.copy(alpha = 255)
    val passingFg = listOfNotNull(preferredFg, white, darkOnAccent)
        .firstOrNull { goButtonPassesContrast(it, baseGoBg) }
    val buttonGoBg: KeytaoRgba
    val buttonGoFg: KeytaoRgba
    if (passingFg != null) {
        buttonGoBg = baseGoBg
        buttonGoFg = passingFg
    } else {
        val chosenFg = when {
            preferredFg != null && KeytaoColorMath.contrastRatio(preferredFg, baseGoBg) >= 3.0 -> preferredFg
            KeytaoColorMath.contrastRatio(white, baseGoBg) >= KeytaoColorMath.contrastRatio(darkOnAccent, baseGoBg) -> white
            else -> darkOnAccent
        }
        buttonGoFg = chosenFg
        buttonGoBg = shiftBackgroundForGoButton(baseGoBg, chosenFg)
    }

    val runBgCandidate = if (fnBgContrast > 2.2) {
        blendRgba(padEffective, paleStroke, 0.55)
    } else {
        blendRgba(padEffective, fnBgComposite, 0.45)
    }
    var buttonRunBg = if (KeytaoColorMath.contrastRatio(runBgCandidate, padEffective) >= 1.06) {
        runBgCandidate
    } else {
        blendRgba(padEffective, paleStroke, 0.55)
    }

    val buttonRunText = KeytaoColorMath.readableForeground(
        preferred = ink,
        over = buttonRunBg,
        fallbacks = listOf(
            if (isDark) KeytaoRgba(245, 248, 255, 255) else KeytaoRgba(16, 28, 44, 255),
        ),
        minRatio = 4.5,
    )
    // If the empty progress field is too close to the text (e.g. lightened mid-gray dark pad),
    // shift it slightly away from text so the progress bar has room for a distinct filled part.
    if (KeytaoColorMath.contrastRatio(buttonRunText, buttonRunBg) < 5.6) {
        val away = if (KeytaoColorMath.relativeLuminance(buttonRunText) >= 0.5) {
            KeytaoRgba(0, 0, 0, 255)
        } else {
            KeytaoRgba(255, 255, 255, 255)
        }
        var t = 0.08
        while (t <= 0.45 && KeytaoColorMath.contrastRatio(buttonRunText, buttonRunBg) < 5.6) {
            buttonRunBg = blendRgba(buttonRunBg, away, t)
            t += 0.08
        }
    }

    val preferredCancel = KeytaoColorMath.readableForeground(
        preferred = mutedForeground,
        over = buttonRunBg,
        fallbacks = listOf(buttonRunText),
        minRatio = 3.0,
    )
    fun fillPasses(fill: KeytaoRgba, cancel: KeytaoRgba): Boolean =
        KeytaoColorMath.contrastRatio(buttonRunText, fill) >= 4.5 &&
            KeytaoColorMath.contrastRatio(cancel, fill) >= 3.0

    var buttonRunCancel = preferredCancel
    var buttonRunFill = cellOutline
    if (!fillPasses(buttonRunFill, buttonRunCancel)) {
        // First try softening the filled bar slightly toward buttonRunBg while keeping it visible.
        var foundFill: KeytaoRgba? = null
        var factor = 0.85
        while (factor >= 0.25) {
            val softer = blendRgba(buttonRunBg, cellOutline, factor)
            if (fillPasses(softer, buttonRunCancel) && KeytaoColorMath.contrastRatio(softer, buttonRunBg) >= 1.15) {
                foundFill = softer
                break
            }
            factor -= 0.05
        }
        if (foundFill != null) {
            buttonRunFill = foundFill
        } else {
            // Muted cancel is too faint over the filled bar; strengthen cancel toward buttonRunText
            // and keep the filled bar readable for both text (>= 4.5:1) and cancel (>= 3.0:1).
            var strengthenedCancel = buttonRunText
            var ct = 0.25
            while (ct <= 1.0) {
                val c = blendRgba(preferredCancel, buttonRunText, ct)
                if (KeytaoColorMath.contrastRatio(c, buttonRunBg) >= 3.0 &&
                    KeytaoColorMath.contrastRatio(c, buttonRunFill) >= 3.0
                ) {
                    strengthenedCancel = c
                    break
                }
                ct += 0.15
            }
            buttonRunCancel = strengthenedCancel
            if (!fillPasses(buttonRunFill, buttonRunCancel)) {
                var f2 = 0.85
                var bestFill = blendRgba(buttonRunBg, cellOutline, 0.20)
                while (f2 >= 0.15) {
                    val softer = blendRgba(buttonRunBg, cellOutline, f2)
                    if (fillPasses(softer, buttonRunCancel)) {
                        bestFill = softer
                        break
                    }
                    f2 -= 0.05
                }
                buttonRunFill = bestFill
            }
        }
    }

    val toggleAccent = KeytaoColorMath.readableAccent(
        candidates = listOf(accentColor, accentOpaque),
        over = padEffective,
        fallbackForeground = ink,
        minRatio = 3.0,
    )

    return HandwritingPadColors(
        padBackground = keyBackground,
        padBorder = padBorder,
        ink = ink,
        cellOutline = cellOutline,
        paleStroke = paleStroke,
        buttonGoBackground = buttonGoBg,
        buttonGoForeground = buttonGoFg,
        buttonRunBackground = buttonRunBg,
        buttonRunBorder = cellOutline,
        buttonRunFill = buttonRunFill,
        buttonRunText = buttonRunText,
        buttonRunCancel = buttonRunCancel,
        toggleAccent = toggleAccent,
    )
}

internal data class HandwritingDownloadBlockLayout(
    val showCells: Boolean,
    val scale: Float,
    val cellsLeft: Float,
    val cellsTop: Float,
    val cellsRight: Float,
    val cellsBottom: Float,
    val buttonLeft: Float,
    val buttonTop: Float,
    val buttonRight: Float,
    val buttonBottom: Float,
    val cornerRadiusPx: Float,
) {
    val cellsWidth: Float get() = (cellsRight - cellsLeft).coerceAtLeast(0f)
    val cellsHeight: Float get() = (cellsBottom - cellsTop).coerceAtLeast(0f)
    val buttonWidth: Float get() = (buttonRight - buttonLeft).coerceAtLeast(0f)
    val buttonHeight: Float get() = (buttonBottom - buttonTop).coerceAtLeast(0f)
    val centerX: Float get() = (buttonLeft + buttonRight) * 0.5f
    val centerY: Float get() = if (showCells) (cellsTop + buttonBottom) * 0.5f else (buttonTop + buttonBottom) * 0.5f

    fun buttonContains(x: Float, y: Float, slopPx: Float = 0f): Boolean =
        x >= buttonLeft - slopPx && x <= buttonRight + slopPx &&
            y >= buttonTop - slopPx && y <= buttonBottom + slopPx
}

internal fun computeHandwritingDownloadBlockLayout(
    padLeft: Float,
    padTop: Float,
    padWidth: Float,
    padHeight: Float,
    density: Float,
): HandwritingDownloadBlockLayout {
    fun dp(v: Float) = v * density
    val maxW = (padWidth - dp(24f)).coerceAtLeast(dp(64f)).coerceAtMost(padWidth.coerceAtLeast(0f))
    val availH = (padHeight - dp(8f)).coerceAtLeast(0f)
    val nominalW = dp(176f)
    val nominalCellsH = dp(88f)
    val nominalGap = dp(12f)
    val nominalBtnH = dp(44f)
    val nominalPadThresholdH = dp(176f)

    val scaleW = (maxW / nominalW).coerceIn(0f, 1f)
    val scaleH = if (padHeight < nominalPadThresholdH) {
        (padHeight / nominalPadThresholdH).coerceIn(0f, 1f)
    } else {
        1f
    }
    val scale = min(scaleW, scaleH)

    val scaledBlockW = (nominalW * scale).coerceAtMost(maxW)
    val scaledCellsH = nominalCellsH * scale
    val scaledGap = nominalGap * scale
    val btnH = max(nominalBtnH, nominalBtnH * scale).coerceAtMost(padHeight.coerceAtLeast(0f))
    val combinedH = scaledCellsH + scaledGap + btnH

    val showCells = scaledCellsH >= dp(36f) && combinedH <= availH + 0.5f
    val centerX = padLeft + padWidth * 0.5f
    val centerY = padTop + padHeight * 0.5f

    return if (showCells) {
        val top = centerY - combinedH * 0.5f
        val halfW = scaledBlockW * 0.5f
        val cellsBottom = top + scaledCellsH
        val btnTop = cellsBottom + scaledGap
        HandwritingDownloadBlockLayout(
            showCells = true,
            scale = scale,
            cellsLeft = centerX - halfW,
            cellsTop = top,
            cellsRight = centerX + halfW,
            cellsBottom = cellsBottom,
            buttonLeft = centerX - halfW,
            buttonTop = btnTop,
            buttonRight = centerX + halfW,
            buttonBottom = btnTop + btnH,
            cornerRadiusPx = dp(12f) * scale.coerceAtLeast(0.75f),
        )
    } else {
        val onlyBtnW = min(nominalW, maxW)
        val halfW = onlyBtnW * 0.5f
        val btnTop = centerY - btnH * 0.5f
        HandwritingDownloadBlockLayout(
            showCells = false,
            scale = (onlyBtnW / nominalW).coerceIn(0.5f, 1f),
            cellsLeft = 0f,
            cellsTop = 0f,
            cellsRight = 0f,
            cellsBottom = 0f,
            buttonLeft = centerX - halfW,
            buttonTop = btnTop,
            buttonRight = centerX + halfW,
            buttonBottom = btnTop + btnH,
            cornerRadiusPx = dp(12f),
        )
    }
}

/**
 * Pure primitive stroke storage for the handwriting pad.
 *
 * Allocates nothing per point beyond doubling primitive arrays on growth, clamps
 * out-of-bounds coordinates to `[0..padWidth] x [0..padHeight]`, and reports the
 * exact pad-local dirty rectangle for incremental invalidation.
 */
internal class HandwritingStrokeBuffer(
    private val buildPaths: Boolean = true,
) {
    private var pointsXy = FloatArray(256)
    private var totalPoints = 0
    private var strokeLengths = IntArray(32)
    private var completedCount = 0

    private var activeStartPoint = -1
    private var activePoints = 0
    private var activePrevX = 0f
    private var activePrevY = 0f
    private var activeMidX = 0f
    private var activeMidY = 0f

    private val completedPaths = ArrayList<Path>(16)
    private val completedDotXs = FloatArray(32)
    private var dotXs = completedDotXs
    private var dotYs = FloatArray(32)
    private var isDotStroke = BooleanArray(32)
    private var strokeMinX = FloatArray(32)
    private var strokeMinY = FloatArray(32)
    private var strokeMaxX = FloatArray(32)
    private var strokeMaxY = FloatArray(32)
    private var activeMinX = 0f
    private var activeMinY = 0f
    private var activeMaxX = 0f
    private var activeMaxY = 0f
    private val clipRect = android.graphics.Rect()
    private val recycledPaths = ArrayList<Path>(16)
    private var activePath: Path? = if (buildPaths) Path() else null

    var completedVersion: Int = 0
        private set

    var dirtyLeft = 0f
        private set
    var dirtyTop = 0f
        private set
    var dirtyRight = 0f
        private set
    var dirtyBottom = 0f
        private set
    var hasDirty = false
        private set

    val completedStrokeCount: Int get() = completedCount
    val hasActiveStroke: Boolean get() = activeStartPoint >= 0 && activePoints > 0
    val isEmpty: Boolean get() = completedCount == 0 && !hasActiveStroke
    val totalPointCount: Int get() = totalPoints

    fun strokeWidthForHeight(padHeight: Float): Float =
        (padHeight * (6f / 176f)).coerceAtLeast(1.5f)

    fun resetDirty() {
        hasDirty = false
    }

    private fun includeDirty(x: Float, y: Float, pad: Float) {
        val l = x - pad
        val t = y - pad
        val r = x + pad
        val b = y + pad
        if (!hasDirty) {
            dirtyLeft = l
            dirtyTop = t
            dirtyRight = r
            dirtyBottom = b
            hasDirty = true
        } else {
            if (l < dirtyLeft) dirtyLeft = l
            if (t < dirtyTop) dirtyTop = t
            if (r > dirtyRight) dirtyRight = r
            if (b > dirtyBottom) dirtyBottom = b
        }
    }

    private fun ensurePointCapacity(neededPoints: Int) {
        val neededFloats = neededPoints * 2
        if (neededFloats <= pointsXy.size) return
        var next = pointsXy.size * 2
        while (next < neededFloats) next *= 2
        pointsXy = pointsXy.copyOf(next)
    }

    private fun ensureStrokeCapacity(neededStrokes: Int) {
        if (neededStrokes <= strokeLengths.size) return
        var next = strokeLengths.size * 2
        while (next < neededStrokes) next *= 2
        strokeLengths = strokeLengths.copyOf(next)
        dotXs = dotXs.copyOf(next)
        dotYs = dotYs.copyOf(next)
        isDotStroke = isDotStroke.copyOf(next)
        strokeMinX = strokeMinX.copyOf(next)
        strokeMinY = strokeMinY.copyOf(next)
        strokeMaxX = strokeMaxX.copyOf(next)
        strokeMaxY = strokeMaxY.copyOf(next)
    }

    fun beginStroke(
        rawX: Float,
        rawY: Float,
        padWidth: Float,
        padHeight: Float,
        visualStrokeWidthPx: Float = -1f,
    ) {
        val x = rawX.coerceIn(0f, padWidth.coerceAtLeast(0f))
        val y = rawY.coerceIn(0f, padHeight.coerceAtLeast(0f))
        if (activeStartPoint >= 0) {
            discardActiveStroke()
        }
        activeStartPoint = totalPoints
        activePoints = 1
        ensurePointCapacity(totalPoints + 1)
        pointsXy[totalPoints * 2] = x
        pointsXy[totalPoints * 2 + 1] = y
        totalPoints += 1
        activePrevX = x
        activePrevY = y
        activeMidX = x
        activeMidY = y
        activeMinX = x
        activeMinY = y
        activeMaxX = x
        activeMaxY = y
        if (buildPaths) {
            val path = activePath ?: Path().also { activePath = it }
            path.rewind()
            path.moveTo(x, y)
        }
        val strokeW = if (visualStrokeWidthPx > 0f) visualStrokeWidthPx else strokeWidthForHeight(padHeight)
        val expand = strokeW * 0.75f + 2f
        includeDirty(x, y, expand)
    }

    fun appendPoint(
        rawX: Float,
        rawY: Float,
        padWidth: Float,
        padHeight: Float,
        visualStrokeWidthPx: Float = -1f,
    ): Boolean {
        if (activeStartPoint < 0) return false
        val x = rawX.coerceIn(0f, padWidth.coerceAtLeast(0f))
        val y = rawY.coerceIn(0f, padHeight.coerceAtLeast(0f))
        val dx = x - activePrevX
        val dy = y - activePrevY
        if (dx * dx + dy * dy < 0.25f) return false

        ensurePointCapacity(totalPoints + 1)
        pointsXy[totalPoints * 2] = x
        pointsXy[totalPoints * 2 + 1] = y
        totalPoints += 1
        activePoints += 1

        val nextMidX = (activePrevX + x) * 0.5f
        val nextMidY = (activePrevY + y) * 0.5f
        val strokeW = if (visualStrokeWidthPx > 0f) visualStrokeWidthPx else strokeWidthForHeight(padHeight)
        val expand = strokeW * 0.75f + 2f
        includeDirty(activeMidX, activeMidY, expand)
        includeDirty(activePrevX, activePrevY, expand)
        includeDirty(nextMidX, nextMidY, expand)
        includeDirty(x, y, expand)

        if (buildPaths) {
            val path = activePath
            if (path != null) {
                if (activePoints == 2) {
                    path.lineTo(nextMidX, nextMidY)
                } else {
                    path.quadTo(activePrevX, activePrevY, nextMidX, nextMidY)
                }
            }
        }
        activePrevX = x
        activePrevY = y
        activeMidX = nextMidX
        activeMidY = nextMidY
        if (x < activeMinX) activeMinX = x
        if (y < activeMinY) activeMinY = y
        if (x > activeMaxX) activeMaxX = x
        if (y > activeMaxY) activeMaxY = y
        return true
    }

    fun finishActiveStroke(padHeight: Float, visualStrokeWidthPx: Float = -1f): Boolean {
        if (activeStartPoint < 0 || activePoints <= 0) {
            activeStartPoint = -1
            activePoints = 0
            return false
        }
        ensureStrokeCapacity(completedCount + 1)
        strokeLengths[completedCount] = activePoints
        val isDot = activePoints == 1
        isDotStroke[completedCount] = isDot
        dotXs[completedCount] = activePrevX
        dotYs[completedCount] = activePrevY
        strokeMinX[completedCount] = activeMinX
        strokeMinY[completedCount] = activeMinY
        strokeMaxX[completedCount] = activeMaxX
        strokeMaxY[completedCount] = activeMaxY
        if (buildPaths) {
            val finishedPath = activePath ?: Path()
            if (!isDot) {
                finishedPath.lineTo(activePrevX, activePrevY)
            }
            completedPaths.add(finishedPath)
            activePath = if (recycledPaths.isNotEmpty()) {
                recycledPaths.removeAt(recycledPaths.size - 1).apply { rewind() }
            } else {
                Path()
            }
        }
        val strokeW = if (visualStrokeWidthPx > 0f) visualStrokeWidthPx else strokeWidthForHeight(padHeight)
        val expand = strokeW * 0.75f + 2f
        includeDirty(activeMidX, activeMidY, expand)
        includeDirty(activePrevX, activePrevY, expand)
        completedCount += 1
        completedVersion += 1
        activeStartPoint = -1
        activePoints = 0
        return true
    }

    fun discardActiveStroke() {
        if (activeStartPoint >= 0) {
            totalPoints = activeStartPoint
            activeStartPoint = -1
            activePoints = 0
            activePath?.rewind()
        }
    }

    fun popLastStroke(): Boolean {
        discardActiveStroke()
        if (completedCount <= 0) return false
        completedCount -= 1
        completedVersion += 1
        val removedPoints = strokeLengths[completedCount]
        totalPoints = (totalPoints - removedPoints).coerceAtLeast(0)
        if (buildPaths && completedPaths.isNotEmpty()) {
            val recycled = completedPaths.removeAt(completedPaths.size - 1)
            recycled.rewind()
            recycledPaths.add(recycled)
        }
        return true
    }

    fun clear() {
        totalPoints = 0
        completedCount = 0
        completedVersion += 1
        activeStartPoint = -1
        activePoints = 0
        hasDirty = false
        if (buildPaths) {
            activePath?.rewind()
            for (i in completedPaths.indices) {
                val p = completedPaths[i]
                p.rewind()
                recycledPaths.add(p)
            }
            completedPaths.clear()
        }
    }

    fun snapshotCompleted(areaWidth: Float, areaHeight: Float): HandwritingStrokeSnapshot? {
        if (completedCount <= 0 || areaWidth <= 0f || areaHeight <= 0f) return null
        val completedPoints = if (activeStartPoint >= 0) activeStartPoint else totalPoints
        if (completedPoints <= 0) return null
        val pts = pointsXy.copyOf(completedPoints * 2)
        val lens = strokeLengths.copyOf(completedCount)
        return HandwritingStrokeSnapshot(pts, lens, areaWidth, areaHeight)
    }

    fun drawCompletedStrokes(canvas: Canvas, padLeft: Float, padTop: Float, inkPaint: Paint) {
        if (!buildPaths || completedCount <= 0) return
        val hasClip = canvas.getClipBounds(clipRect)
        val margin = inkPaint.strokeWidth * 0.5f + 2f
        val clipL = clipRect.left - padLeft - margin
        val clipT = clipRect.top - padTop - margin
        val clipR = clipRect.right - padLeft + margin
        val clipB = clipRect.bottom - padTop + margin
        val save = canvas.save()
        canvas.translate(padLeft, padTop)
        for (i in 0 until completedCount) {
            if (hasClip && (
                    strokeMaxX[i] < clipL ||
                    strokeMinX[i] > clipR ||
                    strokeMaxY[i] < clipT ||
                    strokeMinY[i] > clipB
                )
            ) {
                continue
            }
            if (isDotStroke[i]) {
                canvas.drawPoint(dotXs[i], dotYs[i], inkPaint)
            } else if (i < completedPaths.size) {
                canvas.drawPath(completedPaths[i], inkPaint)
            }
        }
        canvas.restoreToCount(save)
    }

    fun drawActiveStroke(canvas: Canvas, padLeft: Float, padTop: Float, inkPaint: Paint) {
        if (!buildPaths || activeStartPoint < 0 || activePoints <= 0) return
        if (canvas.getClipBounds(clipRect)) {
            val margin = inkPaint.strokeWidth * 0.5f + 2f
            if (activeMaxX < clipRect.left - padLeft - margin ||
                activeMinX > clipRect.right - padLeft + margin ||
                activeMaxY < clipRect.top - padTop - margin ||
                activeMinY > clipRect.bottom - padTop + margin
            ) {
                return
            }
        }
        val save = canvas.save()
        canvas.translate(padLeft, padTop)
        if (activePoints == 1) {
            canvas.drawPoint(activePrevX, activePrevY, inkPaint)
        } else {
            activePath?.let { path ->
                canvas.drawPath(path, inkPaint)
                // Draw final segment from last midpoint to current finger tip without mutating path
                canvas.drawLine(activeMidX, activeMidY, activePrevX, activePrevY, inkPaint)
            }
        }
        canvas.restoreToCount(save)
    }

    fun drawStrokes(canvas: Canvas, padLeft: Float, padTop: Float, inkPaint: Paint) {
        if (!buildPaths || isEmpty) return
        drawCompletedStrokes(canvas, padLeft, padTop, inkPaint)
        drawActiveStroke(canvas, padLeft, padTop, inkPaint)
    }
}

/**
 * Draws the handwriting pad surface, user ink strokes, and the approved first-use
 * practice-cell download block (`handwriting-download-2.html`).
 *
 * Pre-allocates all paints, paths, and path measures once so steady-state drawing
 * performs zero per-frame allocations.
 */
internal class KeytaoHandwritingPadRenderer {
    private val fillPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL }
    private val strokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE }
    private val inkPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeCap = Paint.Cap.ROUND
        strokeJoin = Paint.Join.ROUND
    }
    private val cellLinePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeCap = Paint.Cap.BUTT
    }
    private val cellDashPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeCap = Paint.Cap.BUTT
        pathEffect = DashPathEffect(floatArrayOf(3f, 3.5f), 0f)
    }
    private val practiceStrokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = 5.2f
        strokeCap = Paint.Cap.ROUND
        strokeJoin = Paint.Join.ROUND
    }
    private val labelPaint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val sizePaint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val iconPaint = Paint(Paint.ANTI_ALIAS_FLAG)

    private val padClipPath = Path()
    private val buttonClipPath = Path()
    private val partialPracticePath = Path()
    private val tempRect = RectF()
    private val cellsRect = RectF()
    private val buttonRect = RectF()

    private val practiceStrokes: Array<Path> = buildPracticeStrokePaths()
    private val practiceMeasures: Array<PathMeasure> = Array(practiceStrokes.size) { i ->
        PathMeasure(practiceStrokes[i], false)
    }
    private val practiceLengths: FloatArray = FloatArray(practiceStrokes.size) { i ->
        practiceMeasures[i].length
    }

    private var lastClipLeft = Float.NaN
    private var lastClipTop = Float.NaN
    private var lastClipRight = Float.NaN
    private var lastClipBottom = Float.NaN
    private var lastClipRadius = Float.NaN

    fun drawPad(
        canvas: Canvas,
        padRect: RectF,
        cornerRadiusPx: Float,
        colors: HandwritingPadColors,
        strokeBuffer: HandwritingStrokeBuffer,
        uiState: HandwritingUiState,
        blockLayout: HandwritingDownloadBlockLayout,
        displayProgress: Float,
        fadeAlpha: Float,
        buttonPressed: Boolean,
        density: Float,
        scaledDensity: Float,
        typeface: Typeface,
        iconTypeface: Typeface?,
        toggleButtonRect: RectF? = null,
    ) {
        if (padRect.width() <= 1f || padRect.height() <= 1f) return
        val radius = cornerRadiusPx.coerceIn(0f, min(padRect.width(), padRect.height()) * 0.5f)

        // 1. Quiet pad surface + 1 px border
        fillPaint.color = colors.padBackground.toArgbInt()
        canvas.drawRoundRect(padRect, radius, radius, fillPaint)

        val borderW = max(1f, density)
        val halfBorder = borderW * 0.5f
        tempRect.set(
            padRect.left + halfBorder,
            padRect.top + halfBorder,
            padRect.right - halfBorder,
            padRect.bottom - halfBorder,
        )
        strokePaint.strokeWidth = borderW
        strokePaint.color = colors.padBorder.toArgbInt()
        canvas.drawRoundRect(tempRect, max(0f, radius - halfBorder), max(0f, radius - halfBorder), strokePaint)

        // Clip interior to rounded pad rect
        if (lastClipLeft != padRect.left ||
            lastClipTop != padRect.top ||
            lastClipRight != padRect.right ||
            lastClipBottom != padRect.bottom ||
            lastClipRadius != radius
        ) {
            padClipPath.rewind()
            padClipPath.addRoundRect(padRect, radius, radius, Path.Direction.CW)
            lastClipLeft = padRect.left
            lastClipTop = padRect.top
            lastClipRight = padRect.right
            lastClipBottom = padRect.bottom
            lastClipRadius = radius
        }

        val clipSave = canvas.save()
        canvas.clipPath(padClipPath)

        // 2. Download block (when missing / downloading / failed, or during 250 ms fade-out)
        val blockAlpha = when {
            uiState.showsDownloadBlock -> 1f
            fadeAlpha > 0.001f -> fadeAlpha.coerceIn(0f, 1f)
            else -> 0f
        }
        if (blockAlpha > 0.001f) {
            drawDownloadBlock(
                canvas = canvas,
                layout = blockLayout,
                colors = colors,
                uiState = uiState,
                displayProgress = displayProgress.coerceIn(0f, 1f),
                alpha = blockAlpha,
                buttonPressed = buttonPressed,
                density = density,
                scaledDensity = scaledDensity,
                typeface = typeface,
                iconTypeface = iconTypeface,
            )
        }

        // 3. Corner toggle icon (only when model is ready and pad >= 120×100 dp; 30% alpha while ink is present)
        if (uiState.modelState == HandwritingModelState.READY && toggleButtonRect != null) {
            val iconAlpha = if (!strokeBuffer.isEmpty) 0.30f else (1f - blockAlpha).coerceIn(0f, 1f)
            if (iconAlpha > 0.01f) {
                val base = colors.toggleAccent
                val argb = Color.argb(
                    (255f * iconAlpha).roundToInt().coerceIn(0, 255),
                    base.red,
                    base.green,
                    base.blue,
                )
                KeytaoTablerIcons.drawHandwritingToggleIcon(
                    canvas = canvas,
                    minimize = false,
                    cx = toggleButtonRect.centerX(),
                    cy = toggleButtonRect.centerY(),
                    sizePx = HANDWRITING_TOGGLE_ICON_SIZE_DP * density,
                    color = argb,
                )
            }
        }

        // 4. User ink strokes (always on top, writable even during fade-out and over the dimmed corner icon)
        if (!strokeBuffer.isEmpty) {
            inkPaint.color = colors.ink.toArgbInt()
            inkPaint.strokeWidth = strokeBuffer.strokeWidthForHeight(padRect.height())
            strokeBuffer.drawStrokes(canvas, padRect.left, padRect.top, inkPaint)
        }

        canvas.restoreToCount(clipSave)
    }

    private fun drawDownloadBlock(
        canvas: Canvas,
        layout: HandwritingDownloadBlockLayout,
        colors: HandwritingPadColors,
        uiState: HandwritingUiState,
        displayProgress: Float,
        alpha: Float,
        buttonPressed: Boolean,
        density: Float,
        scaledDensity: Float,
        typeface: Typeface,
        iconTypeface: Typeface?,
    ) {
        val fading = alpha < 0.999f
        val save = if (fading) {
            val scale = 0.97f + 0.03f * alpha
            val layer = canvas.saveLayerAlpha(
                layout.buttonLeft - 4f,
                (if (layout.showCells) layout.cellsTop else layout.buttonTop) - 4f,
                layout.buttonRight + 4f,
                layout.buttonBottom + 4f,
                (alpha * 255f).roundToInt().coerceIn(0, 255),
            )
            canvas.scale(scale, scale, layout.centerX, layout.centerY)
            layer
        } else {
            canvas.save()
        }

        val strokeProgress = when {
            uiState.modelState == HandwritingModelState.MISSING -> 0f
            uiState.modelState == HandwritingModelState.READY -> 1f
            else -> displayProgress
        }

        if (layout.showCells && layout.cellsWidth > 2f && layout.cellsHeight > 2f) {
            drawPracticeCells(canvas, layout, colors, strokeProgress, density)
        }

        drawDownloadButton(
            canvas = canvas,
            layout = layout,
            colors = colors,
            uiState = uiState,
            displayProgress = strokeProgress,
            pressed = buttonPressed,
            density = density,
            scaledDensity = scaledDensity,
            typeface = typeface,
            iconTypeface = iconTypeface,
        )

        canvas.restoreToCount(save)
    }

    private fun drawPracticeCells(
        canvas: Canvas,
        layout: HandwritingDownloadBlockLayout,
        colors: HandwritingPadColors,
        progress: Float,
        density: Float,
    ) {
        cellsRect.set(layout.cellsLeft, layout.cellsTop, layout.cellsRight, layout.cellsBottom)
        val radius = layout.cornerRadiusPx.coerceAtMost(min(cellsRect.width(), cellsRect.height()) * 0.5f)
        val borderW = max(1f, density)
        val halfB = borderW * 0.5f

        val cellSave = canvas.save()
        canvas.translate(cellsRect.left, cellsRect.top)
        canvas.scale(cellsRect.width() / 160f, cellsRect.height() / 80f)

        // Middle vertical divider & dashed cross lines (viewBox 0 0 160 80)
        cellLinePaint.color = colors.cellOutline.toArgbInt()
        cellLinePaint.strokeWidth = 0.9f
        canvas.drawLine(80f, 0f, 80f, 80f, cellLinePaint)

        cellDashPaint.color = colors.cellOutline.toArgbInt()
        cellDashPaint.strokeWidth = 0.8f
        canvas.drawLine(40f, 4f, 40f, 76f, cellDashPaint)
        canvas.drawLine(120f, 4f, 120f, 76f, cellDashPaint)
        canvas.drawLine(4f, 40f, 76f, 40f, cellDashPaint)
        canvas.drawLine(84f, 40f, 156f, 40f, cellDashPaint)

        // Pale ghost strokes
        practiceStrokePaint.color = colors.paleStroke.toArgbInt()
        for (i in practiceStrokes.indices) {
            canvas.drawPath(practiceStrokes[i], practiceStrokePaint)
        }

        // Ink progress strokes (stroke i of 9 drawn to clamp(p * 9 - i, 0, 1))
        if (progress > 0f) {
            practiceStrokePaint.color = colors.ink.toArgbInt()
            val scaledP = progress * practiceStrokes.size
            for (i in practiceStrokes.indices) {
                val k = (scaledP - i).coerceIn(0f, 1f)
                if (k <= 0f) break
                if (k >= 0.999f) {
                    canvas.drawPath(practiceStrokes[i], practiceStrokePaint)
                } else {
                    partialPracticePath.rewind()
                    practiceMeasures[i].getSegment(0f, practiceLengths[i] * k, partialPracticePath, true)
                    canvas.drawPath(partialPracticePath, practiceStrokePaint)
                }
            }
        }
        canvas.restoreToCount(cellSave)

        // 1 px rounded outer frame of the two practice cells
        tempRect.set(
            cellsRect.left + halfB,
            cellsRect.top + halfB,
            cellsRect.right - halfB,
            cellsRect.bottom - halfB,
        )
        strokePaint.strokeWidth = borderW
        strokePaint.color = colors.cellOutline.toArgbInt()
        canvas.drawRoundRect(tempRect, max(0f, radius - halfB), max(0f, radius - halfB), strokePaint)
    }

    private var lastBaseTypeface: Typeface? = null
    private var cachedSemiboldTypeface: Typeface? = null

    private fun semiboldTypeface(base: Typeface): Typeface {
        if (lastBaseTypeface === base && cachedSemiboldTypeface != null) {
            return cachedSemiboldTypeface!!
        }
        val created = if (android.os.Build.VERSION.SDK_INT >= 28) {
            Typeface.create(base, 600, false)
        } else {
            Typeface.create(base, Typeface.BOLD)
        }
        lastBaseTypeface = base
        cachedSemiboldTypeface = created
        return created
    }

    private fun drawDownloadButton(
        canvas: Canvas,
        layout: HandwritingDownloadBlockLayout,
        colors: HandwritingPadColors,
        uiState: HandwritingUiState,
        displayProgress: Float,
        pressed: Boolean,
        density: Float,
        scaledDensity: Float,
        typeface: Typeface,
        iconTypeface: Typeface?,
    ) {
        buttonRect.set(layout.buttonLeft, layout.buttonTop, layout.buttonRight, layout.buttonBottom)
        val radius = layout.cornerRadiusPx.coerceAtMost(min(buttonRect.width(), buttonRect.height()) * 0.5f)
        val btnH = buttonRect.height()
        val btnW = buttonRect.width()
        val semibold = semiboldTypeface(typeface)

        val isRunning = uiState.modelState == HandwritingModelState.DOWNLOADING ||
            uiState.modelState == HandwritingModelState.READY
        if (isRunning) {
            buttonClipPath.rewind()
            buttonClipPath.addRoundRect(buttonRect, radius, radius, Path.Direction.CW)

            val clipSave = canvas.save()
            canvas.clipPath(buttonClipPath)

            // Quiet field background (45% fn on pad)
            fillPaint.color = colors.buttonRunBackground.toArgbInt()
            canvas.drawRect(buttonRect, fillPaint)

            // Left-to-right progress fill
            val fillRight = buttonRect.left + btnW * displayProgress.coerceIn(0f, 1f)
            if (fillRight > buttonRect.left) {
                fillPaint.color = colors.buttonRunFill.toArgbInt()
                canvas.drawRect(buttonRect.left, buttonRect.top, fillRight, buttonRect.bottom, fillPaint)
            }
            if (pressed) {
                fillPaint.color = Color.argb(24, colors.ink.red, colors.ink.green, colors.ink.blue)
                canvas.drawRect(buttonRect, fillPaint)
            }
            canvas.restoreToCount(clipSave)

            // 1 px outline
            val borderW = max(1f, density)
            val halfB = borderW * 0.5f
            tempRect.set(
                buttonRect.left + halfB,
                buttonRect.top + halfB,
                buttonRect.right - halfB,
                buttonRect.bottom - halfB,
            )
            strokePaint.strokeWidth = borderW
            strokePaint.color = colors.buttonRunBorder.toArgbInt()
            canvas.drawRoundRect(tempRect, max(0f, radius - halfB), max(0f, radius - halfB), strokePaint)

            val padX = (14f * density).coerceAtMost(btnW * 0.12f)
            val cancelSize = min(16f * density, btnH * 0.45f)
            val cancelCx = buttonRect.right - padX - cancelSize * 0.5f
            val centerY = buttonRect.centerY()

            // Cancel × on right
            drawGlyph(
                canvas = canvas,
                glyph = KeytaoTablerIcons.X,
                fallback = KeytaoTablerIcons.FALLBACK_X,
                cx = cancelCx,
                cy = centerY,
                sizePx = cancelSize,
                color = colors.buttonRunCancel.toArgbInt(),
                iconTypeface = iconTypeface,
                fallbackTypeface = typeface,
            )

            // Progress text `<done> / <total> MB` on left (14 sp semibold tabular digits)
            val progressText = uiState.progressLabelMb
            val maxTextW = (cancelCx - cancelSize * 0.5f - 6f * density - (buttonRect.left + padX)).coerceAtLeast(1f)
            labelPaint.typeface = semibold
            labelPaint.fontFeatureSettings = "tnum"
            labelPaint.textAlign = Paint.Align.LEFT
            labelPaint.color = colors.buttonRunText.toArgbInt()
            var textSize = min(14f * scaledDensity, btnH * 0.46f)
            labelPaint.textSize = textSize
            val minTextSize = 10f * density
            while (textSize > minTextSize && labelPaint.measureText(progressText) > maxTextW) {
                textSize -= density * 0.5f
                labelPaint.textSize = textSize
            }
            val baselineY = centerY + KeytaoInkText.centeredBaselineOffset(labelPaint)
            canvas.drawText(progressText, buttonRect.left + padX, baselineY, labelPaint)
            labelPaint.fontFeatureSettings = null
            return
        }

        // MISSING or FAILED accent pill button
        fillPaint.color = colors.buttonGoBackground.toArgbInt()
        canvas.drawRoundRect(buttonRect, radius, radius, fillPaint)
        if (pressed) {
            fillPaint.color = Color.argb(32, colors.buttonGoForeground.red, colors.buttonGoForeground.green, colors.buttonGoForeground.blue)
            canvas.drawRoundRect(buttonRect, radius, radius, fillPaint)
        }

        val fgColor = colors.buttonGoForeground.toArgbInt()
        val gap = 7f * density
        val iconSize = min(19f * density, btnH * 0.48f)
        val centerY = buttonRect.centerY()
        val maxContentW = (btnW - 16f * density).coerceAtLeast(1f)

        if (uiState.modelState == HandwritingModelState.MISSING) {
            val primaryText = "下载"
            val sizeText = uiState.sizeLabelMb
            var primarySize = min(16f * scaledDensity, btnH * 0.48f)
            var secondarySize = min(13f * scaledDensity, btnH * 0.38f)
            labelPaint.typeface = semibold
            sizePaint.typeface = typeface
            labelPaint.textSize = primarySize
            sizePaint.textSize = secondarySize
            var totalW = iconSize + gap + labelPaint.measureText(primaryText) + gap + sizePaint.measureText(sizeText)
            val minPrimary = 11f * density
            while (totalW > maxContentW && primarySize > minPrimary) {
                primarySize -= density * 0.5f
                secondarySize = (primarySize * (13f / 16f)).coerceAtLeast(9.5f * density)
                labelPaint.textSize = primarySize
                sizePaint.textSize = secondarySize
                totalW = iconSize + gap + labelPaint.measureText(primaryText) + gap + sizePaint.measureText(sizeText)
            }
            var x = buttonRect.centerX() - totalW * 0.5f
            drawGlyph(
                canvas = canvas,
                glyph = KeytaoTablerIcons.DOWNLOAD,
                fallback = KeytaoTablerIcons.FALLBACK_DOWNLOAD,
                cx = x + iconSize * 0.5f,
                cy = centerY,
                sizePx = iconSize,
                color = fgColor,
                iconTypeface = iconTypeface,
                fallbackTypeface = typeface,
            )
            x += iconSize + gap
            labelPaint.textAlign = Paint.Align.LEFT
            labelPaint.color = fgColor
            canvas.drawText(primaryText, x, centerY + KeytaoInkText.centeredBaselineOffset(labelPaint), labelPaint)
            x += labelPaint.measureText(primaryText) + gap
            sizePaint.textAlign = Paint.Align.LEFT
            sizePaint.color = Color.argb(
                (255 * 0.86f).roundToInt(),
                colors.buttonGoForeground.red,
                colors.buttonGoForeground.green,
                colors.buttonGoForeground.blue,
            )
            canvas.drawText(sizeText, x, centerY + KeytaoInkText.centeredBaselineOffset(sizePaint), sizePaint)
        } else {
            val retryText = uiState.retryLabel
            var textSize = min(16f * scaledDensity, btnH * 0.48f)
            labelPaint.typeface = semibold
            labelPaint.textSize = textSize
            val minText = 11f * density
            while (iconSize + gap + labelPaint.measureText(retryText) > maxContentW && textSize > minText) {
                textSize -= density * 0.5f
                labelPaint.textSize = textSize
            }
            val totalW = iconSize + gap + labelPaint.measureText(retryText)
            var x = buttonRect.centerX() - totalW * 0.5f
            drawGlyph(
                canvas = canvas,
                glyph = KeytaoTablerIcons.REFRESH,
                fallback = KeytaoTablerIcons.FALLBACK_REFRESH,
                cx = x + iconSize * 0.5f,
                cy = centerY,
                sizePx = iconSize,
                color = fgColor,
                iconTypeface = iconTypeface,
                fallbackTypeface = typeface,
            )
            x += iconSize + gap
            labelPaint.textAlign = Paint.Align.LEFT
            labelPaint.color = fgColor
            canvas.drawText(retryText, x, centerY + KeytaoInkText.centeredBaselineOffset(labelPaint), labelPaint)
        }
    }

    private fun drawGlyph(
        canvas: Canvas,
        glyph: String,
        fallback: String,
        cx: Float,
        cy: Float,
        sizePx: Float,
        color: Int,
        iconTypeface: Typeface?,
        fallbackTypeface: Typeface,
    ) {
        iconPaint.typeface = iconTypeface ?: fallbackTypeface
        iconPaint.textSize = sizePx
        iconPaint.textAlign = Paint.Align.CENTER
        iconPaint.color = color
        val text = if (iconTypeface != null) glyph else fallback
        canvas.drawText(text, cx, cy + KeytaoInkText.centeredBaselineOffset(iconPaint), iconPaint)
    }

    companion object {
        /**
         * Exact 9 strokes of 手写 in writing order (`viewBox 0 0 160 80`) from Contract §2
         * and `handwriting-download-2.html`.
         */
        internal fun buildPracticeStrokePaths(): Array<Path> = arrayOf(
            // 手 (strokes 1–4)
            Path().apply {
                moveTo(55f, 16f)
                cubicTo(47f, 21f, 38f, 23f, 27f, 24.5f)
            },
            Path().apply {
                moveTo(25f, 37f)
                cubicTo(36f, 36.5f, 46f, 35f, 57f, 33f)
            },
            Path().apply {
                moveTo(14f, 51.5f)
                cubicTo(32f, 51f, 49f, 49f, 66f, 46f)
            },
            Path().apply {
                moveTo(42f, 23.5f)
                cubicTo(46f, 37f, 47f, 52f, 43.5f, 63.5f)
                cubicTo(42.3f, 67.5f, 39f, 66f, 34f, 61.5f)
            },
            // 写 (strokes 5–9)
            Path().apply {
                moveTo(98.5f, 19.5f)
                cubicTo(98f, 25f, 96.5f, 29f, 94f, 33f)
            },
            Path().apply {
                moveTo(99.5f, 22f)
                cubicTo(113f, 20.8f, 128f, 19.2f, 142f, 17.8f)
                cubicTo(146f, 17.6f, 143.5f, 23f, 138.5f, 28.5f)
            },
            Path().apply {
                moveTo(116.5f, 38f)
                cubicTo(123f, 37.3f, 129f, 36.3f, 135.5f, 35f)
            },
            Path().apply {
                moveTo(115.5f, 28.5f)
                cubicTo(114.3f, 36f, 113f, 42.5f, 111f, 49f)
                cubicTo(121f, 48f, 130f, 46.7f, 137.5f, 45.5f)
                cubicTo(141.5f, 45.2f, 139.5f, 56f, 136f, 64f)
                cubicTo(134.3f, 68f, 130.5f, 66.2f, 126f, 62f)
            },
            Path().apply {
                moveTo(94f, 58.5f)
                cubicTo(105f, 57.5f, 116f, 56f, 127f, 54.5f)
            },
        )
    }
}

internal fun Int.toDirtyFloor(): Int = floor(this.toDouble()).toInt()
internal fun Float.toDirtyFloor(): Int = floor(this.toDouble()).toInt()
internal fun Float.toDirtyCeil(): Int = ceil(this.toDouble()).toInt()
