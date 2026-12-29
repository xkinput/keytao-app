package ink.rea.keytao_app

import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RectF
import android.graphics.Typeface
import android.util.TypedValue
import android.view.View
import org.json.JSONObject
import kotlin.math.ceil
import kotlin.math.max
import kotlin.math.roundToInt

internal data class FloatingCodeColors(
    val background: KeytaoRgba,
    val foreground: KeytaoRgba,
    val border: KeytaoRgba,
    val caret: KeytaoRgba,
)

internal fun resolveFloatingCodeColors(
    isDark: Boolean,
    panelBackground: KeytaoRgba,
    candidateBarBackground: KeytaoRgba?,
    toolbarBackground: KeytaoRgba?,
    preeditBackground: KeytaoRgba?,
    preeditForeground: KeytaoRgba?,
    candidateForeground: KeytaoRgba,
    keyForeground: KeytaoRgba,
    candidateBorderColor: KeytaoRgba?,
    panelBorderColor: KeytaoRgba?,
    floatingBorderColor: KeytaoRgba?,
): FloatingCodeColors {
    val fallbackBase = if (isDark) KeytaoRgba(28, 30, 38) else KeytaoRgba(236, 239, 244)
    val keyboardBase = KeytaoColorMath.compositeOver(panelBackground, fallbackBase)
    val barOverlay = candidateBarBackground?.takeIf { it.alpha > 0 }
        ?: toolbarBackground?.takeIf { it.alpha > 0 }
    val barBase = barOverlay?.let { KeytaoColorMath.compositeOver(it, keyboardBase) } ?: keyboardBase
    val ground = preeditBackground?.takeIf { it.alpha > 0 }
        ?.let { KeytaoColorMath.compositeOver(it, barBase) }
        ?: barBase

    val preferredFg = preeditForeground?.takeIf { it.alpha > 0 } ?: candidateForeground
    val foreground = KeytaoColorMath.readableForeground(
        preferred = preferredFg,
        over = ground,
        fallbacks = listOf(candidateForeground, keyForeground),
        minRatio = 4.5,
    )

    fun usableBorder(candidate: KeytaoRgba?): KeytaoRgba? {
        val color = candidate?.takeIf { it.alpha >= 16 } ?: return null
        if (!isDark && KeytaoColorMath.relativeLuminance(color.copy(alpha = 255)) >= 0.85) {
            return null
        }
        val blended = KeytaoColorMath.compositeOver(color, ground)
        return color.takeIf { KeytaoColorMath.contrastRatio(blended, ground) >= 1.12 }
    }

    val border = usableBorder(candidateBorderColor)
        ?: usableBorder(panelBorderColor)
        ?: usableBorder(floatingBorderColor)
        ?: foreground.copy(alpha = if (isDark) 62 else 46)
    val caret = foreground.copy(alpha = 216)
    return FloatingCodeColors(
        background = ground,
        foreground = foreground,
        border = border,
        caret = caret,
    )
}

internal fun floatingCodeBounds(
    visible: Boolean,
    keyboardLeft: Int,
    keyboardTop: Int,
    keyboardRight: Int,
    aiBarTop: Int?,
    measuredWidth: Int,
    height: Int,
): CloudBarBounds? {
    if (!visible || measuredWidth <= 0 || height <= 0) return null
    val maxWidth = (keyboardRight - keyboardLeft).coerceAtLeast(0)
    if (maxWidth <= 0) return null
    val anchorBottom = aiBarTop ?: keyboardTop
    if (anchorBottom <= 0) return null
    val clampedWidth = measuredWidth.coerceAtMost(maxWidth)
    val top = (anchorBottom - height).coerceAtLeast(0)
    return CloudBarBounds(
        left = keyboardLeft,
        top = top,
        right = keyboardLeft + clampedWidth,
        bottom = top + height,
    )
}

/**
 * Horizontal draw offset relative to the text clip's left edge.
 * A code wider than the available width loses its beginning, not its end;
 * when a schema places the caret inside a long code, keep the caret visible.
 */
internal fun floatingCodeHorizontalOffset(
    textWidth: Float,
    availableWidth: Float,
    caretX: Float?,
): Float {
    if (textWidth <= availableWidth || availableWidth <= 0f) return 0f
    var scroll = (textWidth - availableWidth).coerceAtLeast(0f)
    if (caretX != null) {
        if (caretX < scroll) {
            scroll = caretX.coerceAtLeast(0f)
        } else if (caretX > scroll + availableWidth) {
            scroll = (caretX - availableWidth).coerceAtMost(textWidth - availableWidth)
        }
    }
    return -scroll
}

internal class KeytaoFloatingCodeView(context: Context) : View(context) {
    private val density = resources.displayMetrics.density
    private val heightPx = (HEIGHT_DP * density).roundToInt()
    private val paddingXPx = (PADDING_X_DP * density).roundToInt()
    private val cornerRadiusPx = TOP_RIGHT_RADIUS_DP * density
    private val borderWidthPx = max(1f, density)
    private val caretWidthPx = max(1.5f * density, 1.5f)

    private val fillPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL }
    private val borderPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = borderWidthPx
    }
    private val caretPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL }
    private val textPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        textAlign = Paint.Align.LEFT
    }
    private val fillPath = Path()
    private val borderPath = Path()
    private val arcRect = RectF()
    private val cornerRadii = floatArrayOf(0f, 0f, cornerRadiusPx, cornerRadiusPx, 0f, 0f, 0f, 0f)

    private var theme: KeytaoImeTheme? = null
    private var code: String = ""
    private var caretScalarOffset: Int? = null
    private var textLayout: InkFittedText? = null
    private var lastDesiredTextPx: Float = -1f
    private var colors = FloatingCodeColors(
        background = KeytaoRgba(236, 239, 244),
        foreground = KeytaoRgba(38, 52, 66),
        border = KeytaoRgba(38, 52, 66, 46),
        caret = KeytaoRgba(38, 52, 66, 216),
    )

    init {
        visibility = GONE
        isClickable = false
        isFocusable = false
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
        accessibilityLiveRegion = ACCESSIBILITY_LIVE_REGION_POLITE
    }

    fun updateTheme(value: KeytaoImeTheme) {
        if (theme === value) return
        theme = value
        colors = resolveFloatingCodeColors(
            isDark = value.isDark,
            panelBackground = value.panelBackground.toRgba(),
            candidateBarBackground = optRgba(value.candidateBar, "background"),
            toolbarBackground = optRgba(value.toolbar, "background"),
            preeditBackground = optRgba(value.candidateBar, "preeditBackground"),
            preeditForeground = optRgba(value.candidateBar, "preeditForeground"),
            candidateForeground = value.candidateForeground.toRgba(),
            keyForeground = value.keyForeground.toRgba(),
            candidateBorderColor = value.candidateBorderColor.toRgba(),
            panelBorderColor = value.panelBorder.toRgba(),
            floatingBorderColor = optRgba(value.floating, "borderColor"),
        )
        fillPaint.color = colors.background.toArgb()
        borderPaint.color = colors.border.toArgb()
        caretPaint.color = colors.caret.toArgb()
        textPaint.color = colors.foreground.toArgb()
        textPaint.typeface = value.typeface
        recomputeTextMetrics()
        requestLayout()
        invalidate()
    }

    fun updateCode(nextCode: String, nextCaretScalarOffset: Int?) {
        val visible = nextCode.isNotEmpty()
        val nextVisibility = if (visible) VISIBLE else GONE
        val changed = nextCode != code || nextCaretScalarOffset != caretScalarOffset || visibility != nextVisibility
        if (!changed) return
        code = nextCode
        caretScalarOffset = nextCaretScalarOffset
        visibility = nextVisibility
        importantForAccessibility = if (visible) {
            IMPORTANT_FOR_ACCESSIBILITY_YES
        } else {
            IMPORTANT_FOR_ACCESSIBILITY_NO
        }
        contentDescription = nextCode.takeIf { visible }
        requestLayout()
        invalidate()
    }

    private fun recomputeTextMetrics() {
        val desiredPx = TypedValue.applyDimension(
            TypedValue.COMPLEX_UNIT_SP,
            TEXT_SIZE_SP,
            resources.displayMetrics,
        ).coerceAtLeast(1f)
        lastDesiredTextPx = desiredPx
        val layout = KeytaoInkText.fitInBox(textPaint, desiredPx, heightPx.toFloat(), maxFillRatio = 0.84f)
        textPaint.textSize = layout.textSizePx
        textLayout = layout
    }

    private fun ensureTextMetrics() {
        val desiredPx = TypedValue.applyDimension(
            TypedValue.COMPLEX_UNIT_SP,
            TEXT_SIZE_SP,
            resources.displayMetrics,
        ).coerceAtLeast(1f)
        if (textLayout == null || desiredPx != lastDesiredTextPx) {
            recomputeTextMetrics()
        }
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        ensureTextMetrics()
        val maxWidth = MeasureSpec.getSize(widthMeasureSpec).coerceAtLeast(0)
        val textWidth = if (code.isEmpty()) 0f else textPaint.measureText(code)
        val caretAllowance = if (caretScalarOffset != null) caretWidthPx else 0f
        val desiredWidth = ceil(textWidth + caretAllowance).toInt() + paddingXPx * 2
        val measuredWidth = if (MeasureSpec.getMode(widthMeasureSpec) == MeasureSpec.UNSPECIFIED) {
            desiredWidth
        } else {
            desiredWidth.coerceAtMost(maxWidth)
        }.coerceAtLeast(0)
        val measuredHeight = resolveSize(heightPx, heightMeasureSpec)
        setMeasuredDimension(measuredWidth, measuredHeight)
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        if (code.isEmpty() || width <= 0 || height <= 0) return
        val w = width.toFloat()
        val h = height.toFloat()
        val r = cornerRadiusPx.coerceAtMost(minOf(w, h))

        fillPath.reset()
        cornerRadii[2] = r
        cornerRadii[3] = r
        fillPath.addRoundRect(0f, 0f, w, h, cornerRadii, Path.Direction.CW)
        canvas.drawPath(fillPath, fillPaint)

        // Thin border at top and right only (including the top-right arc).
        val halfStroke = borderWidthPx * 0.5f
        val arcR = (r - halfStroke).coerceAtLeast(0f)
        borderPath.reset()
        borderPath.moveTo(0f, halfStroke)
        if (arcR > 0f) {
            borderPath.lineTo((w - r).coerceAtLeast(0f), halfStroke)
            arcRect.set(w - halfStroke - arcR * 2f, halfStroke, w - halfStroke, halfStroke + arcR * 2f)
            borderPath.arcTo(arcRect, -90f, 90f, false)
        } else {
            borderPath.lineTo(w - halfStroke, halfStroke)
        }
        borderPath.lineTo(w - halfStroke, h)
        canvas.drawPath(borderPath, borderPaint)

        val layout = textLayout ?: run {
            recomputeTextMetrics()
            textLayout!!
        }
        val clipLeft = paddingXPx.toFloat().coerceAtMost(w)
        val clipRight = (w - paddingXPx).coerceAtLeast(clipLeft)
        val availableWidth = (clipRight - clipLeft).coerceAtLeast(0f)
        val fullWidth = textPaint.measureText(code)
        val caretAdvance = caretScalarOffset?.let { scalarIndex ->
            val count = code.codePointCount(0, code.length)
            if (scalarIndex in 0 until count) {
                val utf16 = code.offsetByCodePoints(0, scalarIndex)
                textPaint.measureText(code, 0, utf16)
            } else {
                null
            }
        }
        val offsetX = floatingCodeHorizontalOffset(fullWidth, availableWidth, caretAdvance)
        val drawX = clipLeft + offsetX

        canvas.save()
        canvas.clipRect(clipLeft, 0f, clipRight, h)
        canvas.drawText(code, drawX, h * 0.5f + layout.baselineOffsetPx, textPaint)
        if (caretAdvance != null) {
            val caretX = (drawX + caretAdvance).coerceIn(clipLeft, (clipRight - caretWidthPx).coerceAtLeast(clipLeft))
            val caretHeight = minOf(layout.inkHeightPx + 2f * density, h - 6f * density).coerceAtLeast(8f * density)
            val caretTop = (h - caretHeight) * 0.5f
            canvas.drawRect(caretX, caretTop, caretX + caretWidthPx, caretTop + caretHeight, caretPaint)
        }
        canvas.restore()
    }

    private fun KeytaoColor.toRgba() = KeytaoRgba(red, green, blue, alpha)
    private fun KeytaoRgba.toArgb() = Color.argb(alpha, red, green, blue)
    private fun optRgba(json: JSONObject, key: String): KeytaoRgba? =
        json.optJSONObject(key)?.let { obj ->
            runCatching {
                KeytaoRgba(obj.getInt("red"), obj.getInt("green"), obj.getInt("blue"), obj.optInt("alpha", 255))
            }.getOrNull()
        }

    companion object {
        const val HEIGHT_DP = 26f
        const val TEXT_SIZE_SP = 15f
        const val PADDING_X_DP = 12f
        const val TOP_RIGHT_RADIUS_DP = 8f
    }
}
