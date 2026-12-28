package ink.rea.keytao_app

import android.text.SpannableStringBuilder
import android.text.Spanned
import android.text.style.ForegroundColorSpan
import android.text.style.StrikethroughSpan

import android.animation.ValueAnimator
import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.provider.Settings
import android.view.Gravity
import android.view.View
import android.widget.HorizontalScrollView
import android.widget.LinearLayout
import android.widget.TextView
import kotlin.math.roundToInt

internal data class CloudBarBounds(val left: Int, val top: Int, val right: Int, val bottom: Int)

internal fun cloudBarBounds(
    visible: Boolean, keyboardLeft: Int, keyboardTop: Int, keyboardRight: Int,
    margin: Int, gap: Int, height: Int,
): CloudBarBounds? {
    if (!visible || keyboardRight - keyboardLeft <= margin * 2 || keyboardTop < height + gap) return null
    val bottom = keyboardTop - gap
    return CloudBarBounds(keyboardLeft + margin, bottom - height, keyboardRight - margin, bottom)
}

internal class KeytaoCloudBar(context: Context) : LinearLayout(context) {
    private val icon = AiSparkleBadgeView(context).apply { contentDescription = "AI 联想" }
    private val divider = View(context)
    private val chips = LinearLayout(context).apply { gravity = Gravity.CENTER_VERTICAL }
    private val scroll = HorizontalScrollView(context).apply {
        isHorizontalFadingEdgeEnabled = true
        setFadingEdgeLength(dp(12))
        isHorizontalScrollBarEnabled = false
        addView(chips, LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.MATCH_PARENT))
    }
    private val close = label(
        KeytaoTablerIcons.iconTextOrFallback(context, KeytaoTablerIcons.X, KeytaoTablerIcons.FALLBACK_X),
    ).apply {
        KeytaoTablerIcons.typeface(context)?.let { typeface = it }
        textSize = 15f
        contentDescription = "关闭云预测"
        setOnClickListener { onDismiss?.invoke() }
    }
    private var theme: KeytaoImeTheme? = null
    private var candidates = emptyList<KeytaoCandidate>()
    private var selectedIndex: Int? = null
    private var isPostCommit = false
    var onCandidate: ((KeytaoCandidate) -> Unit)? = null
    var onDismiss: (() -> Unit)? = null
    var onGeometryChanged: (() -> Unit)? = null

    init {
        visibility = GONE
        gravity = Gravity.CENTER_VERTICAL
        setPadding(dp(10), 0, dp(10), 0)
        addView(icon, LayoutParams(dp(20), LayoutParams.MATCH_PARENT))
        addView(divider, LayoutParams(dp(1), dp(16)).apply {
            marginStart = dp(5)
            marginEnd = dp(6)
        })
        addView(scroll, LayoutParams(0, LayoutParams.MATCH_PARENT, 1f))
        addView(close, LayoutParams(dp(28), LayoutParams.MATCH_PARENT))
    }

    fun updateTheme(value: KeytaoImeTheme) {
        if (theme === value) return
        theme = value
        val fallbackBase = if (value.isDark) KeytaoRgba(28, 30, 38) else KeytaoRgba(236, 239, 244)
        val keyboardBase = KeytaoColorMath.compositeOver(value.panelBackground.toRgba(), fallbackBase)
        val barOverlay = optRgba(value.candidateBar, "background")?.takeIf { it.alpha > 0 }
            ?: optRgba(value.toolbar, "background")?.takeIf { it.alpha > 0 }
        val barBase = barOverlay?.let { KeytaoColorMath.compositeOver(it, keyboardBase) } ?: keyboardBase
        val barRadius = dpF(value.panelCornerRadiusDp.coerceIn(10f, 18f))
        val barBorder = value.candidateBorderColor.takeIf { it.alpha > 0 }?.toArgb()
            ?: value.panelBorder.takeIf { it.alpha > 0 }?.toArgb()
        background = roundedPill(barBase.toArgb(), barRadius, barBorder)

        val fgRgba = KeytaoColorMath.readableForeground(
            preferred = optRgba(value.toolbar, "foreground")?.takeIf { it.alpha > 0 }
                ?: value.candidateForeground.toRgba(),
            over = barBase,
            fallbacks = listOf(value.candidateForeground.toRgba(), value.keyForeground.toRgba()),
            minRatio = 4.5,
        )
        val accentCandidates = listOfNotNull(
            value.accentColor.toRgba().takeIf { it.alpha >= 120 },
            value.candidateSelectedBorderColor.toRgba().takeIf { it.alpha >= 120 },
            optRgba(value.toolbar, "activeBorderColor")?.takeIf { it.alpha >= 120 },
            value.selectedLabelColor.toRgba().takeIf { it.alpha >= 120 },
            fgRgba,
        )
        val accent = KeytaoColorMath.readableAccent(accentCandidates, barBase, fgRgba, minRatio = 3.0)
        icon.setColor(accent.toArgb())
        close.setTextColor(fgRgba.toArgb())
        val dividerColor = value.candidateBorderColor.takeIf { it.alpha >= 30 }?.toArgb()
            ?: optRgba(value.toolbar, "buttonBorderColor")?.takeIf { it.alpha >= 30 }?.toArgb()
            ?: Color.argb(60, fgRgba.red, fgRgba.green, fgRgba.blue)
        divider.setBackgroundColor(dividerColor)
        renderChips()
    }

    fun updateState(state: KeytaoImeState) {
        val next = state.cloudCandidates
        val selected = state.highlightedCandidateIndex.takeIf { state.cloudFocused }
        val postCommit = state.prediction && next.isNotEmpty()
        val show = next.isNotEmpty()
        val wasVisible = visibility == VISIBLE
        if (next != candidates || selected != selectedIndex || postCommit != isPostCommit) {
            val resetScroll = next != candidates
            candidates = next
            selectedIndex = selected
            isPostCommit = postCommit
            renderChips()
            if (resetScroll) scroll.scrollTo(0, 0)
        }
        close.visibility = if (postCommit) VISIBLE else GONE
        if (show == wasVisible) return
        animate().cancel()
        visibility = if (show) VISIBLE else GONE
        val animationsEnabled = if (Build.VERSION.SDK_INT >= 26) {
            ValueAnimator.areAnimatorsEnabled()
        } else {
            Settings.Global.getFloat(context.contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 1f) != 0f
        }
        alpha = if (show && animationsEnabled) 0f else 1f
        translationY = if (show && animationsEnabled) dp(10).toFloat() else 0f
        if (show && animationsEnabled) {
            animate().translationY(0f).alpha(1f).setDuration(160)
                .setUpdateListener { onGeometryChanged?.invoke() }.start()
        }
        onGeometryChanged?.invoke()
    }

    private fun renderChips() {
        val theme = theme ?: return
        val fallbackBase = if (theme.isDark) KeytaoRgba(28, 30, 38) else KeytaoRgba(236, 239, 244)
        val keyboardBase = KeytaoColorMath.compositeOver(theme.panelBackground.toRgba(), fallbackBase)
        val barOverlay = optRgba(theme.candidateBar, "background")?.takeIf { it.alpha > 0 }
            ?: optRgba(theme.toolbar, "background")?.takeIf { it.alpha > 0 }
        val barBase = barOverlay?.let { KeytaoColorMath.compositeOver(it, keyboardBase) } ?: keyboardBase

        val rawSelectedBg = theme.candidateSelectedBackground.toRgba().takeIf { it.alpha > 0 }
            ?: optRgba(theme.toolbar, "selectedBackground")?.takeIf { it.alpha > 0 }
            ?: optRgba(theme.toolbar, "activeBackground")?.takeIf { it.alpha > 0 }
            ?: theme.accentColor.toRgba()
        val selectedBg = KeytaoColorMath.compositeOver(rawSelectedBg, barBase)
        val selectedFg = KeytaoColorMath.readableForeground(
            preferred = theme.candidateSelectedForeground.toRgba().takeIf { it.alpha > 0 }
                ?: optRgba(theme.toolbar, "selectedForeground")?.takeIf { it.alpha > 0 }
                ?: theme.candidateForeground.toRgba(),
            over = selectedBg,
            fallbacks = listOf(theme.candidateForeground.toRgba(), theme.keyForeground.toRgba()),
            minRatio = 4.5,
        )
        val selectedBorder = theme.candidateSelectedBorderColor.takeIf { it.alpha > 0 }?.toArgb()
            ?: optRgba(theme.toolbar, "activeBorderColor")?.takeIf { it.alpha > 0 }?.toArgb()
        val selectedBorderWidth = if (selectedBorder != null) {
            kotlin.math.max(1, dpF(if (theme.candidateSelectedBorderWidthDp > 0f) theme.candidateSelectedBorderWidthDp else 1f).roundToInt())
        } else 0

        val rawItemBg = theme.candidateBackground.toRgba().takeIf { it.alpha >= 20 }
            ?: optRgba(theme.toolbar, "buttonBackground")?.takeIf { it.alpha >= 20 }
            ?: theme.keyBackground.toRgba()
        val itemBg = KeytaoColorMath.compositeOver(rawItemBg, barBase)
        val itemFg = KeytaoColorMath.readableForeground(
            preferred = theme.candidateForeground.toRgba(),
            over = itemBg,
            fallbacks = listOf(theme.keyForeground.toRgba()),
            minRatio = 4.5,
        )
        val itemBorder = theme.candidateBorderColor.takeIf { it.alpha >= 16 }?.toArgb()
            ?: optRgba(theme.toolbar, "buttonBorderColor")?.takeIf { it.alpha >= 16 }?.toArgb()
        val itemBorderWidth = if (itemBorder != null) {
            kotlin.math.max(1, dpF(if (theme.candidateBorderWidthDp > 0f) theme.candidateBorderWidthDp else 1f).roundToInt())
        } else 0

        val chipRadius = dpF(theme.candidateCornerRadiusDp.coerceIn(6f, 15f))

        chips.removeAllViews()
        candidates.forEachIndexed { position, candidate ->
            val selected = candidate.index == selectedIndex ||
                (selectedIndex == null && position == 0 && (isPostCommit || candidate.replace != null))
            val fg = if (selected) selectedFg else itemFg
            val bg = if (selected) selectedBg else itemBg
            val border = if (selected) selectedBorder else itemBorder
            val borderWidth = if (selected) selectedBorderWidth else itemBorderWidth
            val chip = label(candidate.text).apply {
                val wrong = candidate.replace
                if (wrong != null) {
                    val strikeColor = Color.argb(148, fg.red, fg.green, fg.blue)
                    text = SpannableStringBuilder(wrong).apply {
                        setSpan(StrikethroughSpan(), 0, wrong.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                        setSpan(ForegroundColorSpan(strikeColor), 0, wrong.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                        append(" ")
                        append(candidate.text)
                    }
                }
                textSize = 20f * 0.88f * theme.candidateFontScale
                typeface = theme.typeface
                setTextColor(fg.toArgb())
                background = roundedPill(bg.toArgb(), chipRadius, border, borderWidth)
                setPadding(dp(10), 0, dp(10), 0)
                setOnClickListener { onCandidate?.invoke(candidate) }
            }
            chips.addView(chip, LayoutParams(LayoutParams.WRAP_CONTENT, dp(30)).apply {
                if (position > 0) marginStart = dp(6)
            })
        }
    }

    private fun label(value: String) = TextView(context).apply {
        text = value
        gravity = Gravity.CENTER
        setSingleLine()
        ellipsize = null
    }

    private fun roundedPill(color: Int, radiusPx: Float, border: Int? = null, borderWidthPx: Int = dp(1)) =
        GradientDrawable().apply {
            cornerRadius = radiusPx
            setColor(color)
            if (border != null && borderWidthPx > 0) setStroke(borderWidthPx, border)
        }

    private fun KeytaoColor.toRgba() = KeytaoRgba(red, green, blue, alpha)
    private fun KeytaoRgba.toArgb() = Color.argb(alpha, red, green, blue)
    private fun optRgba(json: org.json.JSONObject, key: String): KeytaoRgba? =
        json.optJSONObject(key)?.let { obj ->
            runCatching {
                KeytaoRgba(obj.getInt("red"), obj.getInt("green"), obj.getInt("blue"), obj.optInt("alpha", 255))
            }.getOrNull()
        }

    private fun dp(value: Int) = (value * resources.displayMetrics.density).roundToInt()
    private fun dpF(value: Float) = value * resources.displayMetrics.density
}

private class AiSparkleBadgeView(context: Context) : View(context) {
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL }
    private val path = Path()
    private var baseColor: Int = Color.WHITE

    fun setColor(color: Int) {
        baseColor = color
        invalidate()
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        val size = minOf(width, height).toFloat().coerceAtMost(18f * resources.displayMetrics.density)
        if (size <= 0f) return
        val unit = size / 24f
        val left = (width - size) * 0.5f
        val top = (height - size) * 0.5f
        drawStar(canvas, left + 10.5f * unit, top + 11.5f * unit, 8.0f * unit, 0.28f, 1.0f)
        drawStar(canvas, left + 18.5f * unit, top + 5.5f * unit, 3.2f * unit, 0.30f, 0.78f)
        drawStar(canvas, left + 18.0f * unit, top + 18.0f * unit, 2.7f * unit, 0.30f, 0.55f)
    }

    private fun drawStar(canvas: Canvas, cx: Float, cy: Float, radius: Float, insetRatio: Float, opacity: Float) {
        val inset = radius * insetRatio
        path.reset()
        path.moveTo(cx, cy - radius)
        path.lineTo(cx + inset, cy - inset)
        path.lineTo(cx + radius, cy)
        path.lineTo(cx + inset, cy + inset)
        path.lineTo(cx, cy + radius)
        path.lineTo(cx - inset, cy + inset)
        path.lineTo(cx - radius, cy)
        path.lineTo(cx - inset, cy - inset)
        path.close()
        val alpha = (Color.alpha(baseColor) * opacity).roundToInt().coerceIn(0, 255)
        paint.color = (baseColor and 0x00FFFFFF) or (alpha shl 24)
        canvas.drawPath(path, paint)
    }
}
