package ink.rea.keytao_app

import android.text.InputType
import java.util.Locale
import kotlin.math.max
import kotlin.math.min

internal object KeytaoMemoryReminder {
    const val ACTION_LABEL = "登录同步"
    const val SHOWN_VISIBLE_MS = 1_000L

    fun formatCount(step: Int): String = "%,d".format(Locale.US, step.coerceAtLeast(0))

    fun message(step: Int): String = "已记住 ${formatCount(step)} 条，还没有同步"
}

internal fun isNormalTextFieldForMemoryReminder(
    inputType: Int,
    privacyMode: InputPrivacyMode,
): Boolean {
    if (privacyMode.password || privacyMode.noLearning) return false
    if (KeytaoEditorPolicy.isDirectInputEditor(inputType)) return false
    return (inputType and InputType.TYPE_MASK_CLASS) == InputType.TYPE_CLASS_TEXT
}

/** State machine for the one-time keyboard strip reminder of 输入记忆词条. */
internal class KeytaoMemoryReminderController(
    private val scheduleOneSecondTimer: (delayMs: Long, action: () -> Unit) -> Unit,
    private val cancelOneSecondTimer: () -> Unit,
    private val onDisplayChanged: (Int?) -> Unit,
    private val onCommitShown: (Int) -> Unit,
    private val onOpenLogin: () -> Unit,
) {
    var openingGeneration: Long = 0L
        private set
    var activeStep: Int? = null
        private set
    private var checkedGeneration: Long = -1L
    private var openingBlocked: Boolean = false
    private var committedInOpening: Boolean = false

    fun onOpeningStarted() {
        openingGeneration += 1L
        openingBlocked = false
        committedInOpening = false
        hideInternal()
    }

    fun beginBackgroundCheck(canShow: Boolean, windowVisible: Boolean = true): Long? {
        if (openingBlocked || checkedGeneration == openingGeneration) return null
        if (!windowVisible) return null
        if (!canShow) {
            openingBlocked = true
            return null
        }
        checkedGeneration = openingGeneration
        return openingGeneration
    }

    fun onBackgroundCheckResult(generation: Long, step: Int?, canShow: Boolean) {
        if (generation != openingGeneration || openingBlocked || step == null || step <= 0) return
        if (!canShow) {
            openingBlocked = true
            return
        }
        activeStep = step
        committedInOpening = false
        onDisplayChanged(step)
        cancelOneSecondTimer()
        scheduleOneSecondTimer(KeytaoMemoryReminder.SHOWN_VISIBLE_MS) {
            onOneSecondTimerFired(generation, step)
        }
    }

    internal fun onOneSecondTimerFired(generation: Long, step: Int) {
        if (generation != openingGeneration || activeStep != step || committedInOpening) return
        committedInOpening = true
        onCommitShown(step)
    }

    fun onKeyPressed() {
        openingBlocked = true
        hideInternal()
    }

    fun onCompetingStripAppeared() {
        openingBlocked = true
        hideInternal()
    }

    fun onLoginTapped() {
        openingBlocked = true
        val wasVisible = activeStep != null
        hideInternal()
        if (wasVisible) onOpenLogin()
    }

    fun onKeyboardHidden() {
        openingGeneration += 1L
        openingBlocked = false
        committedInOpening = false
        hideInternal()
    }

    private fun hideInternal() {
        cancelOneSecondTimer()
        if (activeStep != null) {
            activeStep = null
            onDisplayChanged(null)
        }
    }
}

internal data class KeytaoMemoryStripColors(
    val surfaceBackground: KeytaoRgba,
    val textColor: KeytaoRgba,
    val iconColor: KeytaoRgba,
    val actionTextColor: KeytaoRgba,
    val actionPressedBackground: KeytaoRgba,
    val actionPressedTextColor: KeytaoRgba,
)

internal fun resolveMemoryStripColors(
    isDark: Boolean,
    panelBackground: KeytaoRgba,
    toolbarBackground: KeytaoRgba?,
    toolbarForeground: KeytaoRgba?,
    candidateForeground: KeytaoRgba,
    keyForeground: KeytaoRgba,
    accentColor: KeytaoRgba?,
    selectedLabelColor: KeytaoRgba?,
    activeBorderColor: KeytaoRgba?,
    selectedBackground: KeytaoRgba?,
): KeytaoMemoryStripColors {
    val fallbackBase = if (isDark) KeytaoRgba(28, 30, 38) else KeytaoRgba(236, 239, 244)
    val kbBase = KeytaoColorMath.compositeOver(panelBackground, fallbackBase)
    val barSurface = toolbarBackground?.takeIf { it.alpha > 0 }
        ?.let { KeytaoColorMath.compositeOver(it, kbBase) } ?: kbBase

    val fgCandidates = listOfNotNull(
        toolbarForeground?.takeIf { it.alpha >= 120 },
        candidateForeground.takeIf { it.alpha >= 120 },
        keyForeground.takeIf { it.alpha >= 120 },
    )
    val fallbackText = if (isDark) KeytaoRgba(242, 244, 248) else KeytaoRgba(28, 32, 40)
    val textColor = KeytaoColorMath.readableForeground(
        preferred = fgCandidates.firstOrNull() ?: fallbackText,
        over = barSurface,
        fallbacks = fgCandidates.drop(1),
        minRatio = 4.5,
    )

    val softIcon = textColor.copy(alpha = if (isDark) 235 else 224)
    val iconColor = KeytaoColorMath.compositeOver(
        KeytaoColorMath.readableForeground(softIcon, barSurface, listOf(textColor), 3.5),
        barSurface,
    )

    val rawAccent = listOfNotNull(accentColor, selectedLabelColor, activeBorderColor, selectedBackground)
        .firstOrNull { it.alpha >= 120 }
        ?: if (isDark) KeytaoRgba(122, 174, 255) else KeytaoRgba(59, 102, 214)
    val tint = if (KeytaoColorMath.relativeLuminance(barSurface) < 0.18) {
        KeytaoRgba(255, 255, 255)
    } else {
        KeytaoRgba(12, 18, 32)
    }
    fun toned(base: KeytaoRgba): List<KeytaoRgba> = (0..240 step 6).map { alpha ->
        KeytaoColorMath.compositeOver(tint.copy(alpha = alpha), base.copy(alpha = 255))
    }
    val actionTextColor = KeytaoColorMath.readableAccent(toned(rawAccent), barSurface, textColor, 4.5)
    val pressedBg = KeytaoColorMath.compositeOver(
        actionTextColor.copy(alpha = if (isDark) 42 else 28),
        barSurface,
    )
    val pressedTextColor = KeytaoColorMath.readableAccent(toned(actionTextColor), pressedBg, textColor, 4.5)

    return KeytaoMemoryStripColors(
        surfaceBackground = barSurface,
        textColor = textColor,
        iconColor = iconColor,
        actionTextColor = actionTextColor,
        actionPressedBackground = pressedBg,
        actionPressedTextColor = pressedTextColor,
    )
}

internal data class KeytaoMemoryStripLayout(
    val iconLeft: Float,
    val iconTop: Float,
    val iconSize: Float,
    val textLeft: Float,
    val textRight: Float,
    val actionLeft: Float,
    val actionTop: Float,
    val actionRight: Float,
    val actionBottom: Float,
    val actionTextCenterX: Float,
    val centerY: Float,
) {
    val fits: Boolean get() = textRight > textLeft && actionRight > actionLeft
}

internal fun computeMemoryStripLayout(
    width: Float,
    barHeight: Float,
    density: Float,
    actionTextWidth: Float,
    leftPadding: Float,
): KeytaoMemoryStripLayout {
    val safeW = width.coerceAtLeast(1f)
    val safeH = barHeight.coerceAtLeast(1f)
    val d = density.coerceAtLeast(0.5f)
    val pad = max(leftPadding, 12f * d)
    val iconSize = (15f * d).coerceIn(12f * d, safeH * 0.48f)
    val vInset = max(2f * d, min(4f * d, safeH * 0.10f))
    val actionWidth = min(max(44f * d, actionTextWidth + 20f * d), max(1f, safeW - pad * 2f))
    val actionRight = (safeW - pad + 4f * d).coerceAtMost(safeW - 4f * d)
    val actionLeft = (actionRight - actionWidth).coerceAtLeast(pad)
    val centerY = safeH * 0.5f
    val textLeft = pad + iconSize + 6f * d
    val textRight = (actionLeft - 8f * d).coerceAtLeast(textLeft)
    return KeytaoMemoryStripLayout(
        iconLeft = pad,
        iconTop = centerY - iconSize * 0.5f,
        iconSize = iconSize,
        textLeft = textLeft,
        textRight = textRight,
        actionLeft = actionLeft,
        actionTop = vInset,
        actionRight = actionRight,
        actionBottom = (safeH - vInset).coerceAtLeast(vInset + 1f),
        actionTextCenterX = (actionLeft + actionRight) * 0.5f,
        centerY = centerY,
    )
}
