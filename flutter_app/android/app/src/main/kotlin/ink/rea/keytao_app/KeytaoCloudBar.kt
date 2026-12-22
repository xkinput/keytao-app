package ink.rea.keytao_app

import android.text.SpannableStringBuilder
import android.text.Spanned
import android.text.style.ForegroundColorSpan
import android.text.style.StrikethroughSpan

import android.animation.ValueAnimator
import android.content.Context
import android.content.res.ColorStateList
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.provider.Settings
import android.view.Gravity
import android.view.View
import android.widget.HorizontalScrollView
import android.widget.LinearLayout
import android.widget.ProgressBar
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
    private val icon = label("☁").apply { contentDescription = "云预测" }
    private val divider = View(context)
    private val loadingSpinner = ProgressBar(context, null, android.R.attr.progressBarStyleSmall).apply {
        isIndeterminate = true
    }
    private val loadingLabel = label("联想中…").apply {
        textSize = 13f
    }
    private val loadingRow = LinearLayout(context).apply {
        visibility = GONE
        gravity = Gravity.CENTER_VERTICAL
        addView(loadingSpinner, LayoutParams(dp(14), dp(14)))
        addView(loadingLabel, LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT).apply {
            marginStart = dp(6)
        })
    }
    private val chips = LinearLayout(context).apply { gravity = Gravity.CENTER_VERTICAL }
    private val scroll = HorizontalScrollView(context).apply {
        isHorizontalFadingEdgeEnabled = true
        setFadingEdgeLength(dp(12))
        isHorizontalScrollBarEnabled = false
        addView(chips, LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.MATCH_PARENT))
    }
    private val close = label("×").apply {
        contentDescription = "关闭云预测"
        setOnClickListener { onDismiss?.invoke() }
    }
    private var theme: KeytaoImeTheme? = null
    private var candidates = emptyList<KeytaoCandidate>()
    private var selectedIndex: Int? = null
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
        addView(loadingRow, LayoutParams(0, LayoutParams.MATCH_PARENT, 1f))
        addView(scroll, LayoutParams(0, LayoutParams.MATCH_PARENT, 1f))
        addView(close, LayoutParams(dp(28), LayoutParams.MATCH_PARENT))
    }

    fun updateTheme(value: KeytaoImeTheme) {
        if (theme === value) return
        theme = value
        val muted = value.commentColor.toArgb()
        background = capsule(value.panelBackground.toArgb(), value.candidateBorderColor.toArgb())
        icon.setTextColor(muted)
        close.setTextColor(muted)
        loadingLabel.setTextColor(muted)
        loadingSpinner.indeterminateTintList = ColorStateList.valueOf(muted)
        divider.setBackgroundColor(value.candidateBorderColor.toArgb())
        renderChips()
    }

    fun updateState(state: KeytaoImeState) {
        val next = state.cloudCandidates
        val selected = state.highlightedCandidateIndex.takeIf { state.cloudFocused }
        val loading = state.predictionLoading && next.isEmpty()
        val show = next.isNotEmpty() || loading
        val wasVisible = visibility == VISIBLE
        loadingRow.visibility = if (loading) VISIBLE else GONE
        scroll.visibility = if (loading) GONE else VISIBLE
        if (next != candidates || selected != selectedIndex) {
            val resetScroll = next != candidates
            candidates = next
            selectedIndex = selected
            renderChips()
            if (resetScroll) scroll.scrollTo(0, 0)
        }
        close.visibility = if (state.prediction && next.isNotEmpty()) VISIBLE else GONE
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
        chips.removeAllViews()
        candidates.forEachIndexed { position, candidate ->
            val selected = candidate.index == selectedIndex
            val chip = label(candidate.text).apply {
                val wrong = candidate.replace
                if (wrong != null) {
                    text = SpannableStringBuilder(wrong).apply {
                        setSpan(StrikethroughSpan(), 0, wrong.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                        setSpan(ForegroundColorSpan(0xCCDD5555.toInt()), 0, wrong.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                        append(" ")
                        append(candidate.text)
                    }
                }
                textSize = 20f * 0.88f * theme.candidateFontScale
                typeface = theme.typeface
                setTextColor(if (selected) theme.candidateSelectedForeground.toArgb() else theme.candidateForeground.toArgb())
                background = capsule(
                    if (selected) theme.candidateSelectedBackground.toArgb() else theme.candidateBackground.toArgb(),
                )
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

    private fun capsule(color: Int, border: Int? = null) = GradientDrawable().apply {
        cornerRadius = dp(18).toFloat()
        setColor(color)
        border?.let { setStroke(dp(1), it) }
    }

    private fun dp(value: Int) = (value * resources.displayMetrics.density).roundToInt()
}
