package ink.rea.keytao_app

import android.content.Context
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RectF
import android.os.SystemClock
import android.view.MotionEvent
import android.view.View
import kotlin.math.exp
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * Pure Kotlin 24-bar scrolling waveform model with exponential attack/release easing.
 * Runs at 30-60 fps while recording and stops completely when idle.
 */
internal class KeytaoVoiceBarWaveModel(
    val barCount: Int = DEFAULT_BAR_COUNT,
) {
    private val targetLevels = FloatArray(barCount)
    private val displayedLevels = FloatArray(barCount)
    private var levelIndex = 0

    var voiceState: KeytaoVoiceInput.State = KeytaoVoiceInput.State.IDLE
        private set

    val shouldAnimate: Boolean
        get() = voiceState != KeytaoVoiceInput.State.IDLE

    fun setState(nextState: KeytaoVoiceInput.State) {
        if (voiceState != nextState && nextState != KeytaoVoiceInput.State.TRANSCRIBING) {
            targetLevels.fill(0f)
            displayedLevels.fill(0f)
            levelIndex = 0
        }
        voiceState = nextState
    }

    fun pushRmsDb(rmsdB: Float): Boolean {
        if (voiceState != KeytaoVoiceInput.State.RECORDING || !rmsdB.isFinite()) return false
        targetLevels[levelIndex] = ((rmsdB + 2f) / 12f).coerceIn(0f, 1f)
        levelIndex = (levelIndex + 1) % barCount
        return true
    }

    fun stepEasing(dtMs: Long) {
        val dtSec = dtMs.coerceIn(1L, 64L) / 1000f
        // Fast attack (~25 ms) for crisp speech onset; smooth release (~95 ms) so bars never jump.
        val attackAlpha = 1f - exp(-dtSec / 0.025f)
        val releaseAlpha = 1f - exp(-dtSec / 0.095f)
        for (i in 0 until barCount) {
            val target = targetLevels[(levelIndex + i) % barCount]
            val current = displayedLevels[i]
            val alpha = if (target >= current) attackAlpha else releaseAlpha
            displayedLevels[i] = (current + (target - current) * alpha).coerceIn(0f, 1f)
        }
    }

    fun displayedLevel(index: Int): Float = displayedLevels[index]

    fun displayedSnapshot(): FloatArray = displayedLevels.copyOf()

    companion object {
        const val DEFAULT_BAR_COUNT = 24
    }
}

/**
 * Pure Kotlin hit-testing helpers for [KeytaoVoiceBarView] so multi-touch and
 * floating resize-edge precedence are covered by JVM unit tests as well as on-device tests.
 */
internal object KeytaoVoiceBarHitTest {
    enum class TouchAction { NONE, CANCEL, STOP }

    fun touchActionForEvent(
        actionMasked: Int,
        x: Float,
        y: Float,
        closeLeft: Float,
        closeTop: Float,
        closeRight: Float,
        closeBottom: Float,
        voiceState: KeytaoVoiceInput.State,
    ): TouchAction {
        if (voiceState == KeytaoVoiceInput.State.IDLE) return TouchAction.NONE
        if (actionMasked != MotionEvent.ACTION_DOWN && actionMasked != MotionEvent.ACTION_POINTER_DOWN) {
            return TouchAction.NONE
        }
        if (x >= closeLeft && x < closeRight && y >= closeTop && y < closeBottom) {
            return TouchAction.CANCEL
        }
        return if (voiceState == KeytaoVoiceInput.State.RECORDING) {
            TouchAction.STOP
        } else {
            TouchAction.NONE
        }
    }

    fun isInsideCloseCircle(
        x: Float,
        y: Float,
        closeLeft: Float,
        closeTop: Float,
        closeRight: Float,
        closeBottom: Float,
    ): Boolean {
        val radius = min(closeRight - closeLeft, closeBottom - closeTop) / 2f
        if (radius <= 0f) return false
        val cx = (closeLeft + closeRight) / 2f
        val cy = (closeTop + closeBottom) / 2f
        val dx = x - cx
        val dy = y - cy
        return dx * dx + dy * dy <= radius * radius
    }
}

/**
 * Isolated lightweight overlay view that draws only the voice dictation bar
 * (waveform while recording, spinner while transcribing, and close button).
 *
 * Keeping the voice bar in its own view prevents 30-60 fps voice animations
 * from invalidating and redrawing the full keyboard surface underneath.
 */
internal class KeytaoVoiceBarView(context: Context) : View(context) {
    interface Listener {
        fun onCancelRequested()
        fun onStopRequested()
    }

    var listener: Listener? = null
    internal var onVisibilityChanged: ((visible: Boolean) -> Unit)? = null

    private var theme = KeytaoImeTheme.fallback(context)
    private val wave = KeytaoVoiceBarWaveModel()
    private var barHeightDp = 42f
    private var compactMode = false

    private var lastFrameAtMs = 0L
    private var frameScheduled = false
    private var touchActive = false

    private val paint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val iconPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        textAlign = Paint.Align.CENTER
    }
    private val clipPath = Path()
    private val barRect = RectF()
    private val closeRect = RectF()

    private val frameRunnable = Runnable {
        frameScheduled = false
        if (!wave.shouldAnimate || visibility != VISIBLE || !isAttachedToWindow) {
            return@Runnable
        }
        val now = SystemClock.uptimeMillis()
        val dtMs = if (lastFrameAtMs > 0L) (now - lastFrameAtMs).coerceIn(1L, 64L) else 16L
        lastFrameAtMs = now
        if (wave.voiceState == KeytaoVoiceInput.State.RECORDING) {
            wave.stepEasing(dtMs)
        }
        invalidate()
        scheduleNextFrameIfNeeded()
    }

    init {
        visibility = GONE
        isClickable = true
        contentDescription = "停止语音输入"
        iconPaint.typeface = KeytaoTablerIcons.typeface(context) ?: theme.typeface
    }

    fun desiredHeightPx(maxHeightPx: Int): Int {
        val wanted = dp(barHeightDp).roundToInt().coerceAtLeast(1)
        return if (maxHeightPx > 0) min(wanted, maxHeightPx) else wanted
    }

    fun updateTheme(next: KeytaoImeTheme) {
        if (theme === next) return
        theme = next
        iconPaint.typeface = KeytaoTablerIcons.typeface(context) ?: next.typeface
        if (visibility == VISIBLE) {
            updateClipPath()
            invalidate()
        }
    }

    fun setCompactMode(compact: Boolean) {
        if (compactMode == compact) return
        compactMode = compact
        updateClipPath()
        if (visibility == VISIBLE) invalidate()
    }

    fun updateState(nextState: KeytaoVoiceInput.State, candidateBarHeightDp: Float) {
        val heightChanged = barHeightDp != candidateBarHeightDp
        val stateChanged = wave.voiceState != nextState
        barHeightDp = candidateBarHeightDp
        if (stateChanged && nextState != KeytaoVoiceInput.State.TRANSCRIBING) {
            lastFrameAtMs = 0L
        }
        wave.setState(nextState)
        val nextVisibility = if (nextState == KeytaoVoiceInput.State.IDLE) GONE else VISIBLE
        val visibilityChanged = visibility != nextVisibility
        if (visibilityChanged) {
            visibility = nextVisibility
        } else if (heightChanged && nextVisibility == VISIBLE) {
            requestLayout()
        }
        if (!wave.shouldAnimate) {
            touchActive = false
            stopFrameLoop()
        } else {
            if (stateChanged) invalidate()
            scheduleNextFrameIfNeeded()
        }
        if (visibilityChanged) {
            onVisibilityChanged?.invoke(nextVisibility == VISIBLE)
        }
    }

    internal fun currentBarHeightDp(): Float = barHeightDp

    internal fun isInsideCloseCircle(xInView: Float, yInView: Float): Boolean {
        if (visibility != VISIBLE || !wave.shouldAnimate || width <= 0 || height <= 0) return false
        computeCloseRect(closeRect)
        return KeytaoVoiceBarHitTest.isInsideCloseCircle(
            x = xInView,
            y = yInView,
            closeLeft = closeRect.left,
            closeTop = closeRect.top,
            closeRight = closeRect.right,
            closeBottom = closeRect.bottom,
        )
    }

    internal fun copyCloseRect(out: RectF) {
        computeCloseRect(out)
    }

    fun updateVoiceLevel(rmsdB: Float) {
        if (!wave.pushRmsDb(rmsdB)) return
        if (isAttachedToWindow && visibility == VISIBLE) {
            scheduleNextFrameIfNeeded()
        } else {
            wave.stepEasing(16L)
            invalidate()
        }
    }

    internal val isAnimating: Boolean get() = frameScheduled

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        scheduleNextFrameIfNeeded()
    }

    override fun onDetachedFromWindow() {
        stopFrameLoop()
        super.onDetachedFromWindow()
    }

    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
        super.onSizeChanged(w, h, oldw, oldh)
        updateClipPath()
    }

    /** A click without a position comes from a screen reader. */
    override fun performClick(): Boolean {
        super.performClick()
        listener?.onCancelRequested()
        return true
    }

    override fun onTouchEvent(event: MotionEvent): Boolean {
        if (!wave.shouldAnimate) return false
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN, MotionEvent.ACTION_POINTER_DOWN -> {
                touchActive = true
                val index = event.actionIndex
                computeCloseRect(closeRect)
                when (
                    KeytaoVoiceBarHitTest.touchActionForEvent(
                        actionMasked = event.actionMasked,
                        x = event.getX(index),
                        y = event.getY(index),
                        closeLeft = closeRect.left,
                        closeTop = closeRect.top,
                        closeRight = closeRect.right,
                        closeBottom = closeRect.bottom,
                        voiceState = wave.voiceState,
                    )
                ) {
                    KeytaoVoiceBarHitTest.TouchAction.CANCEL -> listener?.onCancelRequested()
                    KeytaoVoiceBarHitTest.TouchAction.STOP -> listener?.onStopRequested()
                    KeytaoVoiceBarHitTest.TouchAction.NONE -> Unit
                }
                return true
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                val handled = touchActive
                touchActive = false
                return handled
            }
            else -> return touchActive
        }
    }

    override fun onDraw(canvas: Canvas) {
        if (!wave.shouldAnimate || width <= 0 || height <= 0) return
        val save = if (compactMode && theme.panelCornerRadiusDp > 0f) {
            canvas.save().also { canvas.clipPath(clipPath) }
        } else {
            -1
        }
        try {
            barRect.set(0f, 0f, width.toFloat(), height.toFloat())
            computeCloseRect(closeRect)

            paint.style = Paint.Style.FILL
            paint.color = theme.candidateBar.themeColor("background").toArgb()
            canvas.drawRect(barRect, paint)

            val iconTf = KeytaoTablerIcons.typeface(context)
            iconPaint.typeface = iconTf ?: theme.typeface
            iconPaint.color = theme.keyForeground.toArgb()
            iconPaint.textSize = minOf(dp(20f), closeRect.width(), closeRect.height())
            val glyph = if (iconTf != null) KeytaoTablerIcons.X else KeytaoTablerIcons.FALLBACK_X
            val baseline = closeRect.centerY() - (iconPaint.ascent() + iconPaint.descent()) / 2f
            canvas.drawText(glyph, closeRect.centerX(), baseline, iconPaint)

            paint.color = theme.accentColor.toArgb()
            val centerX = (barRect.left + closeRect.left) / 2f
            val centerY = barRect.centerY()
            if (wave.voiceState == KeytaoVoiceInput.State.TRANSCRIBING) {
                val spinnerRadius = min(dp(9f), barRect.height() * 0.2f)
                paint.style = Paint.Style.STROKE
                paint.strokeWidth = dp(3f)
                paint.strokeCap = Paint.Cap.ROUND
                val angle = (SystemClock.uptimeMillis() % 1_000L) * 0.36f
                canvas.drawArc(
                    centerX - spinnerRadius,
                    centerY - spinnerRadius,
                    centerX + spinnerRadius,
                    centerY + spinnerRadius,
                    angle,
                    250f,
                    false,
                    paint,
                )
            } else {
                val waveformWidth = (closeRect.left - barRect.left) * 0.72f
                val spacing = waveformWidth / wave.barCount
                val barWidth = min(dp(5f), spacing * 0.55f)
                val maxHeight = barRect.height() * 0.55f
                val minHeight = min(dp(4f), maxHeight)
                for (index in 0 until wave.barCount) {
                    val level = wave.displayedLevel(index)
                    val barHeight = minHeight + level * (maxHeight - minHeight)
                    val x = centerX - waveformWidth / 2f + spacing * (index + 0.5f)
                    canvas.drawRoundRect(
                        x - barWidth / 2f,
                        centerY - barHeight / 2f,
                        x + barWidth / 2f,
                        centerY + barHeight / 2f,
                        barWidth / 2f,
                        barWidth / 2f,
                        paint,
                    )
                }
            }
            paint.style = Paint.Style.FILL
        } finally {
            if (save >= 0) canvas.restoreToCount(save)
        }
    }

    private fun computeCloseRect(out: RectF) {
        val barH = height.toFloat()
        val barW = width.toFloat()
        val inset = KeytaoRowLayout.barInset(
            barHeight = barH,
            verticalGap = dp(4f),
            minInset = dp(KeytaoRowLayout.MIN_BAR_INSET_DP),
            minControlHeight = dp(KeytaoRowLayout.MIN_BAR_CONTROL_HEIGHT_DP),
            keyInsetY = dp(theme.keyInsetYDp),
        )
        val controlHeight = (barH - 2f * inset).coerceAtLeast(0f)
        val buttonWidth = min(dp(48f), barW)
        val right = (barW - dp(PANEL_GAP_DP) * 1.5f).coerceAtLeast(buttonWidth)
        out.set(right - buttonWidth, inset, right, inset + controlHeight)
    }

    private fun updateClipPath() {
        clipPath.rewind()
        if (!compactMode || width <= 0 || height <= 0) return
        val r = dp(theme.panelCornerRadiusDp)
        if (r <= 0f) return
        val radii = floatArrayOf(r, r, r, r, 0f, 0f, 0f, 0f)
        clipPath.addRoundRect(0f, 0f, width.toFloat(), height.toFloat(), radii, Path.Direction.CW)
    }

    private fun scheduleNextFrameIfNeeded() {
        if (frameScheduled) return
        if (!wave.shouldAnimate || visibility != VISIBLE || !isAttachedToWindow) return
        frameScheduled = true
        // Vsync-aligned pacing: runs at ~30 fps on 60 Hz displays and ~40 fps on 120 Hz displays,
        // keeping the waveform smooth without saturating the RenderThread during offline decoding.
        postOnAnimationDelayed(frameRunnable, FRAME_PACING_DELAY_MS)
    }

    private fun stopFrameLoop() {
        if (frameScheduled) {
            frameScheduled = false
            removeCallbacks(frameRunnable)
        }
        lastFrameAtMs = 0L
    }

    private fun dp(value: Float): Float = value * resources.displayMetrics.density

    companion object {
        private const val PANEL_GAP_DP = 4f
        private const val FRAME_PACING_DELAY_MS = 17L
    }
}
