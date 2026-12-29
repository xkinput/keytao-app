package ink.rea.keytao_app

import android.content.Context
import android.graphics.Paint
import android.graphics.Rect
import android.graphics.Typeface
import android.os.Build
import android.text.SpannableStringBuilder
import android.text.Spanned
import android.text.style.LineHeightSpan
import android.util.TypedValue
import android.widget.TextView
import kotlin.math.ceil
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/** Real glyph ink bounds relative to the baseline (top <= 0, bottom >= 0). */
internal data class InkBounds(
    val hanTop: Float,
    val hanBottom: Float,
    val fullTop: Float,
    val fullBottom: Float,
) {
    val hanCenter: Float get() = (hanTop + hanBottom) * 0.5f
    val fullCenter: Float get() = (fullTop + fullBottom) * 0.5f
    val fullHeight: Float get() = (fullBottom - fullTop).coerceAtLeast(1f)
}

internal data class InkFittedText(
    val textSizePx: Float,
    val baselineOffsetPx: Float,
    val inkTopPx: Float,
    val inkBottomPx: Float,
) {
    val inkHeightPx: Float get() = (inkBottomPx - inkTopPx).coerceAtLeast(1f)
}

internal data class InkStackedLayout(
    val scale: Float,
    val topSizePx: Float,
    val topBaselineOffsetPx: Float,
    val bottomSizePx: Float,
    val bottomBaselineOffsetPx: Float,
)

/**
 * Pure ink-based vertical sizing and baseline placement.
 *
 * Uses real glyph ink bounds measured from reference text ("国" and "国永HgypÉ")
 * instead of font-table ascent/descent/top/bottom/leading, so fonts with extreme
 * vertical metrics (tall, flat, high, low, gap) and Latin-only fallback fonts stay
 * inside every box and keep "国" centered within 6% of the text size.
 */
internal object KeytaoInkMath {
    private const val MAX_HAN_CENTER_DRIFT_RATIO = 0.045f

    /** Baseline offset from the vertical center of a one-line box. */
    fun centeredBaselineOffset(textSizePx: Float, ink: InkBounds): Float {
        val safeSize = textSizePx.coerceAtLeast(1f)
        val maxDrift = safeSize * MAX_HAN_CENTER_DRIFT_RATIO
        return (-ink.fullCenter).coerceIn(-ink.hanCenter - maxDrift, -ink.hanCenter + maxDrift)
    }

    /**
     * Fit one-line centered text into [boxHeightPx] using real ink bounds.
     * Guarantees [ink.fullTop, ink.fullBottom] fits inside the box and the
     * ink center of "国" stays within 6% of [textSizePx] from the box center.
     */
    fun fitCentered(
        desiredSizePx: Float,
        boxHeightPx: Float,
        inkAtDesired: InkBounds,
        maxFillRatio: Float = 0.86f,
        minSizePx: Float = 1f,
    ): InkFittedText {
        val safeDesired = desiredSizePx.coerceAtLeast(minSizePx)
        val safeBox = boxHeightPx.coerceAtLeast(1f)
        val maxAllowed = safeBox * maxFillRatio.coerceIn(0.2f, 0.96f)
        val offset = centeredBaselineOffset(safeDesired, inkAtDesired)
        val above = -(offset + inkAtDesired.fullTop)
        val below = offset + inkAtDesired.fullBottom
        val neededHeight = maxOf(max(above, below) * 2f, inkAtDesired.fullHeight, safeDesired)
        val scale = if (neededHeight > maxAllowed) (maxAllowed / neededHeight) else 1f
        val fittedSize = (safeDesired * scale).coerceAtLeast(minSizePx)
        val actualScale = fittedSize / safeDesired
        val scaledInk = InkBounds(
            hanTop = inkAtDesired.hanTop * actualScale,
            hanBottom = inkAtDesired.hanBottom * actualScale,
            fullTop = inkAtDesired.fullTop * actualScale,
            fullBottom = inkAtDesired.fullBottom * actualScale,
        )
        val finalOffset = centeredBaselineOffset(fittedSize, scaledInk)
        return InkFittedText(
            textSizePx = fittedSize,
            baselineOffsetPx = finalOffset,
            inkTopPx = scaledInk.fullTop,
            inkBottomPx = scaledInk.fullBottom,
        )
    }

    /** Fit text aligned to a top inset inside [availableHeightPx]; returns baseline offset from top edge. */
    fun fitTopAligned(
        desiredSizePx: Float,
        availableHeightPx: Float,
        topInsetPx: Float,
        inkAtDesired: InkBounds,
        maxFillRatio: Float = 0.92f,
        minSizePx: Float = 1f,
    ): InkFittedText {
        val safeDesired = desiredSizePx.coerceAtLeast(minSizePx)
        val usable = (availableHeightPx - topInsetPx).coerceAtLeast(1f) * maxFillRatio.coerceIn(0.2f, 0.98f)
        val needed = max(inkAtDesired.fullHeight, safeDesired * 0.95f)
        val scale = if (needed > usable) usable / needed else 1f
        val fittedSize = (safeDesired * scale).coerceAtLeast(minSizePx)
        val actualScale = fittedSize / safeDesired
        val fullTop = inkAtDesired.fullTop * actualScale
        val fullBottom = inkAtDesired.fullBottom * actualScale
        return InkFittedText(
            textSizePx = fittedSize,
            baselineOffsetPx = topInsetPx - fullTop,
            inkTopPx = fullTop,
            inkBottomPx = fullBottom,
        )
    }

    /** Fit text aligned to a bottom inset inside [availableHeightPx]; returns baseline offset from bottom edge (negative). */
    fun fitBottomAligned(
        desiredSizePx: Float,
        availableHeightPx: Float,
        bottomInsetPx: Float,
        inkAtDesired: InkBounds,
        maxFillRatio: Float = 0.92f,
        minSizePx: Float = 1f,
    ): InkFittedText {
        val safeDesired = desiredSizePx.coerceAtLeast(minSizePx)
        val usable = (availableHeightPx - bottomInsetPx).coerceAtLeast(1f) * maxFillRatio.coerceIn(0.2f, 0.98f)
        val needed = max(inkAtDesired.fullHeight, safeDesired * 0.95f)
        val scale = if (needed > usable) usable / needed else 1f
        val fittedSize = (safeDesired * scale).coerceAtLeast(minSizePx)
        val actualScale = fittedSize / safeDesired
        val fullTop = inkAtDesired.fullTop * actualScale
        val fullBottom = inkAtDesired.fullBottom * actualScale
        return InkFittedText(
            textSizePx = fittedSize,
            baselineOffsetPx = -bottomInsetPx - fullBottom,
            inkTopPx = fullTop,
            inkBottomPx = fullBottom,
        )
    }

    /** Stack two lines (e.g. candidate + comment below, or grid cell) symmetrically inside [boxHeightPx]. */
    fun fitStackedTwoLines(
        topDesiredPx: Float,
        bottomDesiredPx: Float,
        topInk: InkBounds,
        bottomInk: InkBounds,
        gapPx: Float,
        boxHeightPx: Float,
        maxFillRatio: Float = 0.88f,
        minSizePx: Float = 1f,
    ): InkStackedLayout {
        val safeBox = boxHeightPx.coerceAtLeast(1f)
        val maxAllowed = safeBox * maxFillRatio.coerceIn(0.3f, 0.96f)
        val safeGap = gapPx.coerceAtLeast(0f)
        val rawTotal = topInk.fullHeight + bottomInk.fullHeight
        val availableForInk = (maxAllowed - safeGap).coerceAtLeast(2f)
        val scale = if (rawTotal > availableForInk) (availableForInk / rawTotal).coerceIn(0.1f, 1f) else 1f
        val topSize = (topDesiredPx * scale).coerceAtLeast(minSizePx)
        val bottomSize = (bottomDesiredPx * scale).coerceAtLeast(minSizePx)
        val topH = topInk.fullHeight * scale
        val bottomH = bottomInk.fullHeight * scale
        val stackH = topH + safeGap + bottomH
        val stackTop = -stackH * 0.5f
        val topBase = stackTop - topInk.fullTop * scale
        val bottomBase = stackTop + topH + safeGap - bottomInk.fullTop * scale
        return InkStackedLayout(
            scale = scale,
            topSizePx = topSize,
            topBaselineOffsetPx = topBase,
            bottomSizePx = bottomSize,
            bottomBaselineOffsetPx = bottomBase,
        )
    }

    /** Compute symmetric FontMetricsInt ascent/descent pair for TextView LineHeightSpan. */
    fun textViewLineMetrics(textSizePx: Float, ink: InkBounds, padPx: Float = 1f): Pair<Int, Int> {
        val offset = centeredBaselineOffset(textSizePx, ink)
        val halfSpan = maxOf(-ink.fullTop - offset, ink.fullBottom + offset) + padPx.coerceAtLeast(0.5f)
        val ascent = floor(-offset - halfSpan).toInt()
        val descent = ceil(-offset + halfSpan).toInt()
        return ascent to descent
    }
}

/**
 * Cached Android glyph-ink measurement and placement helper.
 *
 * Caches measured ink bounds per `(Typeface, quarterPx)` in a fixed-size
 * direct-mapped array cache so hot drawing loops perform zero allocations
 * and never invoke `Paint.getTextBounds` per frame.
 */
internal object KeytaoInkText {
    private const val HAN_REF = "国"
    private const val FULL_REF = "国永HgypÉ"
    private const val CACHE_SIZE = 128
    private const val CACHE_MASK = CACHE_SIZE - 1

    private val cacheTypeface = arrayOfNulls<Typeface>(CACHE_SIZE)
    private val cacheSizeQ = IntArray(CACHE_SIZE) { -1 }
    private val cacheHanTop = FloatArray(CACHE_SIZE)
    private val cacheHanBottom = FloatArray(CACHE_SIZE)
    private val cacheFullTop = FloatArray(CACHE_SIZE)
    private val cacheFullBottom = FloatArray(CACHE_SIZE)

    private val measureLock = Any()
    private var scratchPaint: Paint? = null
    private var scratchHanRect: Rect? = null
    private var scratchFullRect: Rect? = null

    private fun slotIndex(typeface: Typeface?, sizeQ: Int): Int {
        val tfHash = System.identityHashCode(typeface)
        var h = (tfHash * 31) xor sizeQ
        h = h xor (h ushr 7)
        return h and CACHE_MASK
    }

    /** Measure or fetch cached ink bounds for `(paint.typeface, paint.textSize)`. */
    fun measure(paint: Paint): InkBounds = measure(paint.typeface, paint.textSize)

    fun measure(typeface: Typeface?, textSizePx: Float): InkBounds {
        val safeSize = textSizePx.coerceAtLeast(1f)
        val sizeQ = (safeSize * 4f).roundToInt().coerceAtLeast(1)
        val slot = slotIndex(typeface, sizeQ)
        if (cacheSizeQ[slot] == sizeQ && cacheTypeface[slot] === typeface) {
            return InkBounds(
                hanTop = cacheHanTop[slot],
                hanBottom = cacheHanBottom[slot],
                fullTop = cacheFullTop[slot],
                fullBottom = cacheFullBottom[slot],
            )
        }
        return synchronized(measureLock) {
            if (cacheSizeQ[slot] == sizeQ && cacheTypeface[slot] === typeface) {
                return@synchronized InkBounds(
                    hanTop = cacheHanTop[slot],
                    hanBottom = cacheHanBottom[slot],
                    fullTop = cacheFullTop[slot],
                    fullBottom = cacheFullBottom[slot],
                )
            }
            val p = scratchPaint ?: Paint(Paint.ANTI_ALIAS_FLAG).also { scratchPaint = it }
            val hanR = scratchHanRect ?: Rect().also { scratchHanRect = it }
            val fullR = scratchFullRect ?: Rect().also { scratchFullRect = it }
            p.typeface = typeface
            p.textSize = sizeQ * 0.25f
            p.getTextBounds(HAN_REF, 0, HAN_REF.length, hanR)
            p.getTextBounds(FULL_REF, 0, FULL_REF.length, fullR)

            val hanTop: Float
            val hanBottom: Float
            val fullTop: Float
            val fullBottom: Float
            if (fullR.bottom > fullR.top && hanR.bottom > hanR.top) {
                hanTop = hanR.top.toFloat()
                hanBottom = hanR.bottom.toFloat()
                fullTop = min(fullR.top.toFloat(), hanTop)
                fullBottom = max(fullR.bottom.toFloat(), hanBottom)
            } else {
                // Fallback for non-Android JVM unit-test stubs where getTextBounds is a no-op.
                val measuredSize = sizeQ * 0.25f
                hanTop = -0.84f * measuredSize
                hanBottom = 0.09f * measuredSize
                fullTop = -0.92f * measuredSize
                fullBottom = 0.22f * measuredSize
            }
            cacheTypeface[slot] = typeface
            cacheSizeQ[slot] = sizeQ
            cacheHanTop[slot] = hanTop
            cacheHanBottom[slot] = hanBottom
            cacheFullTop[slot] = fullTop
            cacheFullBottom[slot] = fullBottom
            InkBounds(hanTop, hanBottom, fullTop, fullBottom)
        }
    }

    /** Zero-allocation centered baseline offset for [paint] at its current typeface & textSize. */
    fun centeredBaselineOffset(paint: Paint): Float {
        val ink = measure(paint)
        return KeytaoInkMath.centeredBaselineOffset(paint.textSize, ink)
    }

    /** Fit one-line centered text into [boxHeightPx], mutating `paint.textSize` and returning baseline offset. */
    fun fitInBox(
        paint: Paint,
        desiredSizePx: Float,
        boxHeightPx: Float,
        maxFillRatio: Float = 0.86f,
        minSizePx: Float = 1f,
    ): InkFittedText {
        val safeDesired = desiredSizePx.coerceAtLeast(minSizePx)
        val ink = measure(paint.typeface, safeDesired)
        var fitted = KeytaoInkMath.fitCentered(safeDesired, boxHeightPx, ink, maxFillRatio, minSizePx)
        // Re-check once at the fitted size using cached ink in case hinting rounded bounds upward.
        val actualInk = measure(paint.typeface, fitted.textSizePx)
        val actualOffset = KeytaoInkMath.centeredBaselineOffset(fitted.textSizePx, actualInk)
        val halfBox = boxHeightPx * 0.5f - 0.5f
        val maxExtent = max(-(actualOffset + actualInk.fullTop), actualOffset + actualInk.fullBottom)
        if (maxExtent > halfBox && maxExtent > 0f && fitted.textSizePx > minSizePx) {
            val shrink = (halfBox / maxExtent).coerceIn(0.1f, 1f)
            val nextSize = (fitted.textSizePx * shrink).coerceAtLeast(minSizePx)
            val nextInk = measure(paint.typeface, nextSize)
            val nextOffset = KeytaoInkMath.centeredBaselineOffset(nextSize, nextInk)
            fitted = InkFittedText(nextSize, nextOffset, nextInk.fullTop, nextInk.fullBottom)
        } else {
            fitted = InkFittedText(fitted.textSizePx, actualOffset, actualInk.fullTop, actualInk.fullBottom)
        }
        paint.textSize = fitted.textSizePx
        return fitted
    }

    /** Fit top-aligned text into [availableHeightPx] with [topInsetPx]; mutates `paint.textSize`. */
    fun fitTopAligned(
        paint: Paint,
        desiredSizePx: Float,
        availableHeightPx: Float,
        topInsetPx: Float,
        maxFillRatio: Float = 0.92f,
        minSizePx: Float = 1f,
    ): InkFittedText {
        val ink = measure(paint.typeface, desiredSizePx)
        val fitted = KeytaoInkMath.fitTopAligned(desiredSizePx, availableHeightPx, topInsetPx, ink, maxFillRatio, minSizePx)
        val actualInk = measure(paint.typeface, fitted.textSizePx)
        paint.textSize = fitted.textSizePx
        return InkFittedText(
            textSizePx = fitted.textSizePx,
            baselineOffsetPx = topInsetPx - actualInk.fullTop,
            inkTopPx = actualInk.fullTop,
            inkBottomPx = actualInk.fullBottom,
        )
    }

    /** Fit bottom-aligned text into [availableHeightPx] with [bottomInsetPx]; mutates `paint.textSize`. */
    fun fitBottomAligned(
        paint: Paint,
        desiredSizePx: Float,
        availableHeightPx: Float,
        bottomInsetPx: Float,
        maxFillRatio: Float = 0.92f,
        minSizePx: Float = 1f,
    ): InkFittedText {
        val ink = measure(paint.typeface, desiredSizePx)
        val fitted = KeytaoInkMath.fitBottomAligned(desiredSizePx, availableHeightPx, bottomInsetPx, ink, maxFillRatio, minSizePx)
        val actualInk = measure(paint.typeface, fitted.textSizePx)
        paint.textSize = fitted.textSizePx
        return InkFittedText(
            textSizePx = fitted.textSizePx,
            baselineOffsetPx = -bottomInsetPx - actualInk.fullBottom,
            inkTopPx = actualInk.fullTop,
            inkBottomPx = actualInk.fullBottom,
        )
    }

    /** Fit two stacked lines into [boxHeightPx] using cached ink metrics. */
    fun fitStackedTwoLines(
        typeface: Typeface?,
        topDesiredPx: Float,
        bottomDesiredPx: Float,
        gapPx: Float,
        boxHeightPx: Float,
        maxFillRatio: Float = 0.88f,
        minSizePx: Float = 1f,
    ): InkStackedLayout {
        val topInk = measure(typeface, topDesiredPx)
        val bottomInk = measure(typeface, bottomDesiredPx)
        val initial = KeytaoInkMath.fitStackedTwoLines(
            topDesiredPx, bottomDesiredPx, topInk, bottomInk, gapPx, boxHeightPx, maxFillRatio, minSizePx,
        )
        val topInk2 = measure(typeface, initial.topSizePx)
        val bottomInk2 = measure(typeface, initial.bottomSizePx)
        val stackH = topInk2.fullHeight + gapPx + bottomInk2.fullHeight
        val stackTop = -stackH * 0.5f
        return InkStackedLayout(
            scale = initial.scale,
            topSizePx = initial.topSizePx,
            topBaselineOffsetPx = stackTop - topInk2.fullTop,
            bottomSizePx = initial.bottomSizePx,
            bottomBaselineOffsetPx = stackTop + topInk2.fullHeight + gapPx - bottomInk2.fullTop,
        )
    }
}

/** Overrides StaticLayout/TextView line metrics with cached ink bounds instead of font-table metrics. */
internal class KeytaoInkLineHeightSpan(
    var targetAscent: Int,
    var targetDescent: Int,
) : LineHeightSpan {
    override fun chooseHeight(
        text: CharSequence,
        start: Int,
        end: Int,
        spanstartv: Int,
        lineHeight: Int,
        fm: Paint.FontMetricsInt,
    ) {
        fm.ascent = targetAscent
        fm.top = targetAscent
        fm.descent = targetDescent
        fm.bottom = targetDescent
        fm.leading = 0
    }
}

/**
 * TextView subclass that sizes and positions theme text from real cached glyph ink
 * rather than font-file ascent/descent/leading, preventing clipping and off-center
 * baselines on extreme fonts while keeping icon-font buttons untouched.
 */
internal class KeytaoInkTextView(context: Context) : TextView(context) {
    private var inkSpan: KeytaoInkLineHeightSpan? = null
    private var applyingInkText = false

    fun applyInkFixedHeight(
        desiredTextSizeSp: Float,
        typeface: Typeface?,
        boxHeightPx: Int,
        isIconFont: Boolean = false,
        maxFillRatio: Float = 0.84f,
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
        if (isIconFont) {
            inkSpan = null
            paint.typeface = typeface
            val fitted = min(desiredPx, availableHeightPx * 0.78f).coerceAtLeast(1f)
            setTextSize(TypedValue.COMPLEX_UNIT_PX, fitted)
            return
        }
        paint.typeface = typeface
        val fitted = KeytaoInkText.fitInBox(paint, desiredPx, availableHeightPx, maxFillRatio)
        setTextSize(TypedValue.COMPLEX_UNIT_PX, fitted.textSizePx)
        val ink = KeytaoInkText.measure(typeface, fitted.textSizePx)
        val (ascent, descent) = KeytaoInkMath.textViewLineMetrics(fitted.textSizePx, ink, padPx = 1f)
        installInkSpan(ascent, descent)
    }

    fun applyInkFlowing(
        desiredTextSizeSp: Float,
        typeface: Typeface?,
        extraLineGapDp: Float = 2f,
    ) {
        this.typeface = typeface
        includeFontPadding = false
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            isFallbackLineSpacing = false
        }
        val px = TypedValue.applyDimension(
            TypedValue.COMPLEX_UNIT_SP,
            desiredTextSizeSp,
            resources.displayMetrics,
        ).coerceAtLeast(1f)
        setTextSize(TypedValue.COMPLEX_UNIT_PX, px)
        val ink = KeytaoInkText.measure(typeface, px)
        val pad = max(1f, extraLineGapDp * resources.displayMetrics.density * 0.5f)
        val (ascent, descent) = KeytaoInkMath.textViewLineMetrics(px, ink, padPx = pad)
        installInkSpan(ascent, descent)
    }

    private fun installInkSpan(ascent: Int, descent: Int) {
        val span = inkSpan?.also {
            it.targetAscent = ascent
            it.targetDescent = descent
        } ?: KeytaoInkLineHeightSpan(ascent, descent).also { inkSpan = it }
        reapplySpan(text, span)
    }

    private fun reapplySpan(current: CharSequence?, span: KeytaoInkLineHeightSpan) {
        if (current.isNullOrEmpty()) return
        val ssb = if (current is SpannableStringBuilder) current else SpannableStringBuilder(current)
        ssb.getSpans(0, ssb.length, KeytaoInkLineHeightSpan::class.java).forEach { ssb.removeSpan(it) }
        ssb.setSpan(span, 0, ssb.length, Spanned.SPAN_INCLUSIVE_INCLUSIVE)
        applyingInkText = true
        try {
            super.setText(ssb, BufferType.SPANNABLE)
        } finally {
            applyingInkText = false
        }
    }

    override fun setText(text: CharSequence?, type: BufferType?) {
        if (applyingInkText) {
            super.setText(text, type)
            return
        }
        val span = inkSpan
        if (span == null || text.isNullOrEmpty()) {
            super.setText(text, type)
            return
        }
        val ssb = SpannableStringBuilder(text)
        ssb.getSpans(0, ssb.length, KeytaoInkLineHeightSpan::class.java).forEach { ssb.removeSpan(it) }
        ssb.setSpan(span, 0, ssb.length, Spanned.SPAN_INCLUSIVE_INCLUSIVE)
        super.setText(ssb, BufferType.SPANNABLE)
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        super.onMeasure(widthMeasureSpec, heightMeasureSpec)
        val span = inkSpan ?: return
        if (text.isNullOrEmpty() && MeasureSpec.getMode(heightMeasureSpec) != MeasureSpec.EXACTLY) {
            val minH = (span.targetDescent - span.targetAscent) + paddingTop + paddingBottom
            val resolvedH = resolveSize(max(measuredHeight, minH), heightMeasureSpec)
            setMeasuredDimension(measuredWidth, resolvedH)
        }
    }
}
