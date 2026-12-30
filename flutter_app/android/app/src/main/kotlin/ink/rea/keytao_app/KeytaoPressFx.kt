package ink.rea.keytao_app

import android.graphics.BlurMaskFilter
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Matrix
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RadialGradient
import android.graphics.RectF
import android.graphics.Shader
import android.graphics.Typeface
import android.icu.text.BreakIterator
import android.os.Build
import android.os.SystemClock
import android.provider.Settings
import android.util.SparseArray
import android.view.View
import java.util.Locale
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.roundToInt
import kotlin.math.sin
import kotlin.math.sqrt

enum class KeytaoPressBody {
    NONE, SINK, SCALE, BOUNCE, JELLY, LIFT, GLOW, FLASH, RIPPLE, OUTLINE, LABEL_POP, COLOR_CYCLE;

    companion object {
        fun parse(value: String): KeytaoPressBody = when (value) {
            "none" -> NONE
            "scale" -> SCALE
            "bounce" -> BOUNCE
            "jelly" -> JELLY
            "lift" -> LIFT
            "glow" -> GLOW
            "flash" -> FLASH
            "ripple" -> RIPPLE
            "outline" -> OUTLINE
            "labelPop" -> LABEL_POP
            "colorCycle" -> COLOR_CYCLE
            else -> SINK
        }
    }
}

internal class KeytaoPressSlots {
    val slots = Array(8) { Slot() }
    private var slotsByKey = arrayOfNulls<Slot>(0)
    private var holds = IntArray(0)
    private var instant = BooleanArray(0)
    private val instantSlot = Slot().apply { visible = true }
    var generation = 0L
        private set
    var activeCount = 0
        private set

    fun clear(keyCount: Int) {
        generation++
        if (holds.size != keyCount) {
            slotsByKey = arrayOfNulls(keyCount)
            holds = IntArray(keyCount)
            instant = BooleanArray(keyCount)
        } else {
            slotsByKey.fill(null)
            holds.fill(0)
            instant.fill(false)
        }
        for (slot in slots) slot.keyIndex = -1
        activeCount = 0
    }

    fun slotFor(keyIndex: Int): Slot? = if (instant[keyIndex]) instantSlot else slotsByKey[keyIndex]

    fun isHeld(keyIndex: Int): Boolean = holds[keyIndex] != 0

    fun hold(keyIndex: Int, legacy: Boolean): Boolean {
        val previous = holds[keyIndex]
        // The sign records whether the first pointer used the legacy animator.
        holds[keyIndex] = previous + if (previous < 0 || (previous == 0 && legacy)) -1 else 1
        return previous == 0
    }

    fun release(keyIndex: Int, now: Long): Boolean {
        val previous = holds[keyIndex]
        if (previous == 0) return false
        holds[keyIndex] = previous + if (previous < 0) 1 else -1
        if (previous == 1) {
            instant[keyIndex] = false
            slotsByKey[keyIndex]?.released = now
        }
        return previous == -1
    }

    fun holdInstant(keyIndex: Int) {
        instant[keyIndex] = true
        slotsByKey[keyIndex]?.let(::remove)
    }

    fun acquire(keyIndex: Int, now: Long, body: KeytaoPressBody): Slot? {
        val previous = slotsByKey[keyIndex]
        var slot = previous
        if (slot == null) {
            for (candidate in slots) {
                if (candidate.keyIndex < 0) {
                    slot = candidate
                    break
                }
                if (candidate.released >= 0 && (slot == null || candidate.released < slot.released)) {
                    slot = candidate
                }
            }
        }
        if (slot == null) return null

        val from = if (previous != null && body != KeytaoPressBody.RIPPLE) {
            previous.amountAt(now).coerceIn(0f, 1f)
        } else {
            0f
        }
        if (slot.keyIndex >= 0) slotsByKey[slot.keyIndex] = null else activeCount++
        slotsByKey[keyIndex] = slot
        slot.keyIndex = keyIndex
        slot.body = body
        slot.started = now
        slot.released = -1L
        slot.from = from
        slot.visible = false
        return slot
    }

    fun advance(now: Long): Boolean {
        var animating = false
        for (slot in slots) {
            if (slot.keyIndex < 0) continue
            val runDuration = slot.runDuration()
            val up = slot.released
            val releaseDuration = slot.releaseDuration()
            val elapsed = now - slot.started
            val finished = if (runDuration > 0f) elapsed >= runDuration else now - up >= releaseDuration
            if (up >= 0 && finished) {
                remove(slot)
                continue
            }
            slot.visible = runDuration == 0f || elapsed < runDuration
            if (!slot.visible) continue
            slot.amount = slot.amountAt(now)
            slot.run = pressProgress(elapsed, runDuration)
            slot.decay = if (up < 0) 0f else pressProgress(now - up, releaseDuration)
            slot.rippleSize = if (slot.body != KeytaoPressBody.RIPPLE || up < 0) slot.amount else {
                pressMix(slot.downAmount(up), 1f, pressEase(slot.decay))
            }
            animating = animating || when {
                runDuration > 0f || up >= 0 -> true
                slot.body == KeytaoPressBody.NONE || slot.body == KeytaoPressBody.COLOR_CYCLE -> false
                else -> elapsed < slot.duration
            }
        }
        return animating
    }

    private fun remove(slot: Slot) {
        slotsByKey[slot.keyIndex] = null
        slot.keyIndex = -1
        activeCount--
    }

    class Slot {
        var keyIndex = -1
        var body = KeytaoPressBody.NONE
        var started = 0L
        var released = -1L
        var duration = 0f
        var from = 0f
        var originX = 0f
        var originY = 0f
        var color: Int? = null
        var rippleColor = 0
        var visible = false
        var amount = 0f
        var run = 0f
        var decay = 0f
        var rippleSize = 0f

        val swapFill: Boolean
            get() = released < 0 && (body == KeytaoPressBody.NONE || body == KeytaoPressBody.SINK || body == KeytaoPressBody.SCALE)
        val swapForeground: Boolean
            get() = swapFill || body == KeytaoPressBody.RIPPLE
        val drawOnTop: Boolean
            get() = visible && when (body) {
                KeytaoPressBody.JELLY, KeytaoPressBody.LABEL_POP -> true
                KeytaoPressBody.SINK, KeytaoPressBody.SCALE, KeytaoPressBody.BOUNCE, KeytaoPressBody.LIFT -> amount != 0f
                KeytaoPressBody.GLOW -> color != null && amount > 0f
                else -> false
            }
        val sinkAmount: Float
            get() = if (body == KeytaoPressBody.SINK) amount else 0f
        val offsetY: Float
            get() = offsetY(0f, 0f)

        fun offsetY(shadowBlur: Float, shadowOffsetY: Float): Float = when (body) {
            KeytaoPressBody.SINK -> hardShadowSinkDepth(shadowBlur, shadowOffsetY) * amount
            KeytaoPressBody.LIFT -> -3f * amount
            else -> 0f
        }

        fun scale(horizontal: Boolean): Float = when (body) {
            KeytaoPressBody.SCALE -> 1f - .08f * amount
            KeytaoPressBody.BOUNCE -> 1f - .10f * amount
            KeytaoPressBody.JELLY -> if (horizontal) pressJellyAxis(run, 1.18f, .90f, 1.05f) else pressJellyAxis(run, .82f, 1.10f, .95f)
            else -> 1f
        }

        fun rippleRadius(rect: RectF): Float {
            val x = maxOf(abs(rect.left - originX), abs(rect.right - originX))
            val y = maxOf(abs(rect.top - originY), abs(rect.bottom - originY))
            return sqrt(x * x + y * y) * rippleSize
        }

        fun downAmount(now: Long): Float = pressMix(from, 1f, pressEase(pressProgress(now - started, duration)))

        fun amountAt(now: Long): Float {
            val up = released
            if (up < 0) return downAmount(now)
            val t = pressProgress(now - up, duration)
            return downAmount(up) * (1f - if (body == KeytaoPressBody.BOUNCE) pressBack(t) else pressEase(t))
        }

        fun runDuration(): Float = when (body) {
            KeytaoPressBody.JELLY -> (2f * duration).coerceIn(200f, 400f)
            KeytaoPressBody.FLASH -> pressLifetime(duration, 1.6f)
            KeytaoPressBody.LABEL_POP -> (2f * duration).coerceIn(120f, 400f)
            else -> 0f
        }

        fun releaseDuration(): Float = when (body) {
            KeytaoPressBody.NONE, KeytaoPressBody.JELLY, KeytaoPressBody.FLASH, KeytaoPressBody.LABEL_POP -> 0f
            KeytaoPressBody.COLOR_CYCLE -> (3f * duration).coerceIn(300f, 600f)
            else -> duration
        }
    }
}

internal class ShadowLayer(var color: Int, var offsetY: Float, var blur: Float, val filter: BlurMaskFilter? = null) {
    var offsetX = 0f
}

internal data class HardShadowSinkGeometry(val offsetX: Float, val offsetY: Float, val visible: Boolean)

internal fun hardShadowSinkDepth(shadowBlur: Float, shadowOffsetY: Float): Float =
    if (shadowBlur == 0f && shadowOffsetY > 0f) maxOf(1f, shadowOffsetY) else 1f

internal fun hardShadowSinkGeometry(
    offsetX: Float,
    offsetY: Float,
    blur: Float,
    sinkAmount: Float,
): HardShadowSinkGeometry {
    if (sinkAmount <= 0f || blur != 0f || offsetY <= 0f) {
        return HardShadowSinkGeometry(offsetX, offsetY, visible = true)
    }
    if (sinkAmount >= 0.999f) {
        return HardShadowSinkGeometry(0f, 0f, visible = false)
    }
    val remaining = 1f - sinkAmount
    return HardShadowSinkGeometry(offsetX * remaining, offsetY * remaining, visible = true)
}

internal enum class KeytaoPressOverlay(val primitives: Int, val lifetimeMultiplier: Float, val usesGlyph: Boolean = false) {
    RING(1, 1.8f), SPARKLE(8, 2.2f), CONFETTI(12, 2.2f), STARS(5, 2.4f), BUBBLE(1, 3f, true),
    WAVE(1, 3f), INK(3, 3f), CHAR_FLY(1, 2.5f, true);

    companion object {
        fun parse(value: String): KeytaoPressOverlay? = when (value) {
            "ring" -> RING
            "sparkle" -> SPARKLE
            "confetti" -> CONFETTI
            "stars" -> STARS
            "bubble" -> BUBBLE
            "wave" -> WAVE
            "ink" -> INK
            "charFly" -> CHAR_FLY
            else -> null
        }
    }
}

internal class KeytaoPressBursts {
    private val slots = Array(6) { Burst() }
    var count = 0
        private set
    var primitiveCount = 0
        private set

    operator fun get(index: Int): Burst = slots[index]

    fun acquire(overlay: KeytaoPressOverlay, now: Long, duration: Float, seed: Int): Burst {
        advance(now)
        if (overlay == KeytaoPressOverlay.WAVE) {
            for (index in 0 until count) {
                if (slots[index].overlay == overlay) {
                    removeAt(index)
                    break
                }
            }
        }
        while (count == slots.size || primitiveCount + overlay.primitives > 72) removeAt(0)
        val slot = slots[count++]
        primitiveCount += overlay.primitives
        slot.overlay = overlay
        slot.started = now
        slot.duration = duration
        slot.seed = seed
        val lifetime = pressLifetime(duration, overlay.lifetimeMultiplier)
        slot.starLife = (lifetime - 160f).coerceAtLeast(120f)
        slot.lifetime = if (overlay == KeytaoPressOverlay.STARS) slot.starLife + 160f else lifetime
        return slot
    }

    fun advance(now: Long) {
        for (index in count - 1 downTo 0) {
            val slot = slots[index]
            if (now - slot.started >= slot.lifetime) removeAt(index)
        }
    }

    fun hasLiveWave(now: Long): Boolean {
        for (index in 0 until count) {
            val slot = slots[index]
            if (slot.overlay == KeytaoPressOverlay.WAVE && now - slot.started < slot.lifetime) return true
        }
        return false
    }

    fun clear() {
        for (index in 0 until count) slots[index].glyph = null
        count = 0
        primitiveCount = 0
    }

    private fun removeAt(index: Int) {
        val removed = slots[index]
        primitiveCount -= removed.overlay.primitives
        removed.glyph = null
        count--
        for (next in index until count) slots[next] = slots[next + 1]
        slots[count] = removed
    }

    class Burst {
        var overlay = KeytaoPressOverlay.RING
        var started = 0L
        var duration = 0f
        var lifetime = 0f
        var starLife = 0f
        var seed = 0
        var centerX = 0f
        var centerY = 0f
        var width = 0f
        var height = 0f
        var originX = 0f
        var originY = 0f
        var radius = 0f
        var color = 0
        var glyph: String? = null
        var useIconFont: Boolean = false
        var barHeight = 0f

        fun jitter(index: Int): Float = PRESS_FX_JITTER[(index + seed) % PRESS_FX_JITTER.size]
    }
}

internal class KeytaoPressNeighbors {
    enum class Effect { AVOID, SHRINK, DOMINO, WAVE }

    private val near = Array(2) { Pulse() }
    private var nextNear = 0
    private val domino = Pulse()
    private val wave = Pulse()
    private var shakeStarted = 0L
    private var shakeDuration = 0f
    private var now = 0L
    var shakeOffset = 0f
        private set
    var translationX = 0f
        private set
    var translationY = 0f
        private set
    var scale = 1f
        private set

    val hasKeyMotion: Boolean get() = near[0].active || near[1].active || domino.active || wave.active
    val active: Boolean get() = hasKeyMotion || shakeDuration > 0f

    fun start(effect: Effect, at: Long, duration: Float, range: Float, diagonal: Float, keyCount: Int): Pulse {
        val pulse = when (effect) {
            Effect.AVOID, Effect.SHRINK -> {
                for (candidate in near) candidate.advance(at)
                val other = (nextNear + 1) % near.size
                val index = if (near[nextNear].active && !near[other].active) other else nextNear
                nextNear = (index + 1) % near.size
                near[index]
            }
            Effect.DOMINO -> domino
            Effect.WAVE -> wave
        }
        pulse.start(effect, at, duration, range, diagonal, keyCount)
        return pulse
    }

    fun startShake(at: Long, duration: Float) {
        shakeStarted = at
        shakeDuration = (1.6f * duration).coerceIn(180f, 600f)
        shakeOffset = 0f
    }

    fun advance(at: Long) {
        now = at
        for (pulse in near) pulse.advance(at)
        domino.advance(at)
        wave.advance(at)
        if (shakeDuration > 0f) {
            val t = pressProgress(at - shakeStarted, shakeDuration)
            val position = t * (SHAKE.size - 1)
            val index = position.toInt()
            shakeOffset = if (index < SHAKE.lastIndex) {
                pressMix(SHAKE[index], SHAKE[index + 1], position - index)
            } else {
                shakeDuration = 0f
                0f
            }
        }
    }

    fun sample(keyIndex: Int, density: Float, horizontalGap: Float): Boolean {
        var x = 0f
        var y = 0f
        var s = 1f
        for (pulse in near) {
            val amount = pulse.sample(keyIndex, now)
            if (amount == 0f) continue
            if (pulse.effect == Effect.AVOID) {
                x += pulse.directionX(keyIndex) * (7f * density * amount)
                y += pulse.directionY(keyIndex) * (7f * density * amount)
            } else {
                s *= 1f - .12f * amount
            }
        }
        val limit = minOf(7f * density, horizontalGap)
        val distanceSquared = x * x + y * y
        if (distanceSquared > limit * limit) {
            val shrink = limit / sqrt(distanceSquared)
            x *= shrink
            y *= shrink
        }
        translationX = x
        translationY = y - 6f * density * domino.sample(keyIndex, now)
        scale = (s * (1f - .06f * wave.sample(keyIndex, now))).coerceAtLeast(.88f)
        return translationX != 0f || translationY != 0f || scale != 1f
    }

    fun clearWave() = wave.clear()

    fun clear() {
        for (pulse in near) pulse.clear()
        nextNear = 0
        domino.clear()
        wave.clear()
        shakeOffset = 0f
        shakeDuration = 0f
    }

    class Pulse {
        var effect = Effect.AVOID
            private set
        var active = false
            private set
        private var started = 0L
        private var lifetime = 0f
        private var out = 0f
        private var duration = 0f
        private var range = 0f
        private var delayPerPixel = 0f
        private var falloffOrDelay = FloatArray(0)
        private var dx = FloatArray(0)
        private var dy = FloatArray(0)

        fun start(effect: Effect, at: Long, duration: Float, range: Float, diagonal: Float, keyCount: Int) {
            this.effect = effect
            started = at
            active = false
            this.range = range
            this.duration = if (effect == Effect.AVOID || effect == Effect.SHRINK) duration.coerceAtMost(300f) else duration
            out = this.duration.coerceAtLeast(60f)
            var delay = 0f
            lifetime = when (effect) {
                Effect.AVOID, Effect.SHRINK -> out + this.duration
                Effect.DOMINO -> (3f * duration).coerceIn(160f, 600f).also { delay = .6f * it }
                Effect.WAVE -> pressLifetime(duration, 3f).let {
                    delay = (it - 180f).coerceAtLeast(0f)
                    it.coerceAtLeast(180f)
                }
            }
            delayPerPixel = if (diagonal > 0f) delay / diagonal else 0f
            if (falloffOrDelay.size != keyCount) {
                falloffOrDelay = FloatArray(keyCount)
                dx = FloatArray(keyCount)
                dy = FloatArray(keyCount)
            }
            falloffOrDelay.fill(-1f)
        }

        fun addTarget(index: Int, x: Float, y: Float) {
            val distance = sqrt(x * x + y * y)
            if (effect == Effect.AVOID || effect == Effect.SHRINK) {
                if (distance <= 0f || distance >= range) return
                falloffOrDelay[index] = 1f - distance / range
                dx[index] = x / distance
                dy[index] = y / distance
            } else {
                falloffOrDelay[index] = distance * delayPerPixel
            }
            active = true
        }

        fun directionX(keyIndex: Int): Float = dx[keyIndex]
        fun directionY(keyIndex: Int): Float = dy[keyIndex]

        fun advance(now: Long) {
            if (active && now - started >= lifetime) active = false
        }

        fun sample(keyIndex: Int, now: Long): Float {
            if (!active) return 0f
            val falloffOrDelay = falloffOrDelay[keyIndex]
            if (falloffOrDelay < 0f) return 0f
            val elapsed = (now - started).toFloat()
            if (elapsed <= 0f) return 0f
            return when (effect) {
                Effect.AVOID, Effect.SHRINK -> {
                    val amount = if (elapsed < out) pressEase(elapsed / out) else {
                        1f - pressEase(((elapsed - out) / duration).coerceIn(0f, 1f))
                    }
                    amount * falloffOrDelay
                }
                Effect.DOMINO -> {
                    val t = ((elapsed - falloffOrDelay) / (.4f * lifetime)).coerceIn(0f, 1f)
                    if (t < .4f) pressEase(t / .4f) else 1f - pressEase((t - .4f) / .6f)
                }
                Effect.WAVE -> {
                    val t = ((elapsed - falloffOrDelay) / 90f).coerceIn(0f, 2f)
                    if (t < 1f) pressEase(t) else 1f - pressEase(t - 1f)
                }
            }
        }

        fun clear() { active = false }
    }

    companion object {
        private val SHAKE = floatArrayOf(0f, -4f, 4f, -3f, 2f, 0f)
    }
}

internal class KeytaoPressFx(private val view: View) {
    val state = KeytaoPressSlots()
    private val bursts = KeytaoPressBursts()
    private val neighbors = KeytaoPressNeighbors()
    val hasKeyMotion: Boolean get() = neighbors.hasKeyMotion
    private val neighborMatrix = Matrix()
    private var neighborDensity = 1f
    private var neighborGap = 0f
    private val fxPaint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val fxTextPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { textAlign = Paint.Align.CENTER }
    private var overlayFontSource: Typeface? = null
    private val starPath = Path().apply {
        moveTo(0f, -.5f)
        lineTo(.12f, -.12f)
        lineTo(.5f, 0f)
        lineTo(.12f, .12f)
        lineTo(0f, .5f)
        lineTo(-.12f, .12f)
        lineTo(-.5f, 0f)
        lineTo(-.12f, -.12f)
        close()
    }
    private var glyphIterator: BreakIterator? = null
    private var burstSeed = 0
    val paint = Paint(Paint.ANTI_ALIAS_FLAG)
    val rect = RectF()
    val detailRect = RectF()
    val rippleMatrix = Matrix()
    private val baseLayers = Array(2) { ShadowLayer(Color.TRANSPARENT, 0f, 0f) }
    private val effectLayers = ArrayList<ShadowLayer>(baseLayers.size + 1)
    private val liftShadow = effectShadow(6f)
    private val glowShadow = effectShadow(8f)
    private val rippleShaders = SparseArray<RadialGradient>()
    private val hsv = FloatArray(3)
    private var hueOffset = 0f
    private var durationScale = 1f
    private var fxNow = 0L
    private var framePosted = false
    var lifecycleGeneration = 0L
        private set
    private val frame = Runnable {
        framePosted = false
        view.invalidate()
    }

    fun readDurationScale() {
        durationScale = runCatching {
            Settings.Global.getFloat(view.context.contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 1f)
        }.getOrDefault(1f).takeIf { it.isFinite() && it >= 0f } ?: 1f
        if (durationScale == 0f) neighbors.clear()
    }

    fun clear(keyCount: Int, keyLayoutChanged: Boolean = false) {
        if (!keyLayoutChanged) lifecycleGeneration++
        state.clear(keyCount)
        bursts.clear()
        neighbors.clear()
        fxNow = 0L
        cancelFrame()
    }

    fun updateTheme(keyCount: Int) {
        clear(keyCount)
        rippleShaders.clear()
        overlayFontSource = null
        fxTextPaint.typeface = null
        readDurationScale()
    }

    fun press(keyIndex: Int, style: KeytaoKeyStyle, x: Float, y: Float, now: Long) {
        hueOffset = (hueOffset + 47f) % 360f
        val duration = (style.pressDuration * durationScale).coerceAtMost(600f)
        val body = style.pressEffect
        if (duration == 0f || body == KeytaoPressBody.NONE) {
            state.holdInstant(keyIndex)
            return
        }
        val slot = state.acquire(keyIndex, now, body) ?: return
        slot.duration = duration
        slot.originX = x
        slot.originY = y
        slot.color = style.pressEffectColor?.toArgb()
        if (body == KeytaoPressBody.COLOR_CYCLE && slot.color != null) {
            val color = checkNotNull(slot.color)
            Color.colorToHSV(color, hsv)
            hsv[0] = (hsv[0] + hueOffset) % 360f
            slot.color = Color.HSVToColor(Color.alpha(color), hsv)
        }
        if (body == KeytaoPressBody.RIPPLE) {
            slot.rippleColor = style.pressedBackground.toArgb()
            rippleShader(slot.rippleColor)
        }
    }

    fun onDraw() {
        if (state.activeCount == 0 && bursts.count == 0 && !neighbors.active) {
            cancelFrame()
            fxNow = 0L
            return
        }
        val now = SystemClock.uptimeMillis()
        if (now - fxNow >= FRAME_INTERVAL_MS) fxNow = now
        bursts.advance(fxNow)
        if (neighbors.active) neighbors.advance(fxNow)
        if (state.advance(fxNow) || bursts.count > 0 || neighbors.active) {
            if (!framePosted) {
                framePosted = true
                view.postOnAnimationDelayed(frame, (fxNow + FRAME_INTERVAL_MS - now).coerceAtLeast(0L))
            }
        } else {
            cancelFrame()
        }
    }

    fun startNeighbors(
        style: KeytaoKeyStyle,
        source: RectF,
        x: Float,
        y: Float,
        now: Long,
        wave: Boolean,
        touchDown: Boolean,
        horizontalGap: Float,
        keyCount: Int,
        eligibleRect: (Int) -> RectF?,
    ) {
        val duration = (style.pressDuration * durationScale).coerceAtMost(600f)
        if (duration == 0f) return
        val effect = when (style.pressNeighbors) {
            "avoid" -> KeytaoPressNeighbors.Effect.AVOID
            "shrink" -> KeytaoPressNeighbors.Effect.SHRINK
            "domino" -> KeytaoPressNeighbors.Effect.DOMINO
            "shake" -> {
                if (touchDown) neighbors.startShake(now, duration)
                null
            }
            else -> null
        }
        if (effect != null || wave) {
            val range = 2.1f * minOf(source.width(), source.height())
            val diagonal = keyboardDiagonal(x, y)
            val pulse = effect?.let { neighbors.start(it, now, duration, range, diagonal, keyCount) }
            val dip = if (wave) {
                neighbors.start(KeytaoPressNeighbors.Effect.WAVE, now, duration, range, diagonal, keyCount)
            } else {
                null
            }
            neighborDensity = view.resources.displayMetrics.density
            neighborGap = horizontalGap.coerceAtLeast(0f)
            for (index in 0 until keyCount) {
                val target = eligibleRect(index) ?: continue
                val dx = target.centerX() - x
                val dy = target.centerY() - y
                pulse?.addTarget(index, dx, dy)
                dip?.addTarget(index, dx, dy)
            }
        }
        if (neighbors.active) view.invalidate()
    }

    fun shakeX(): Float = if (neighbors.shakeOffset != 0f) dp(neighbors.shakeOffset) else 0f

    fun neighborMatrix(index: Int, rect: RectF): Matrix? {
        if (!neighbors.hasKeyMotion || !neighbors.sample(index, neighborDensity, neighborGap)) return null
        val scale = neighbors.scale
        neighborMatrix.setScale(scale, scale, rect.centerX(), rect.centerY())
        neighborMatrix.postTranslate(neighbors.translationX, neighbors.translationY)
        return neighborMatrix
    }

    fun nextBurstSeed(): Int {
        burstSeed = (burstSeed + 1) % PRESS_FX_JITTER.size
        return burstSeed
    }

    fun spawnOverlay(
        overlay: KeytaoPressOverlay,
        style: KeytaoKeyStyle,
        bounds: RectF,
        x: Float,
        y: Float,
        now: Long,
        seed: Int,
        glyph: String? = null,
        barHeight: Float = 0f,
        useIconFont: Boolean = false,
    ): Boolean {
        if (overlay.usesGlyph != (glyph != null)) return false
        val duration = (style.pressDuration * durationScale).coerceAtMost(600f)
        if (duration == 0f || (overlay == KeytaoPressOverlay.CHAR_FLY && barHeight <= 0f)) return false
        val color = style.pressEffectColor?.toArgb() ?: return false
        if (glyph != null && !useIconFont && !isSingleGrapheme(glyph)) return false

        val hadWave = overlay != KeytaoPressOverlay.WAVE && bursts.hasLiveWave(now)
        val burst = bursts.acquire(overlay, now, duration, seed)
        if (hadWave && !bursts.hasLiveWave(now)) neighbors.clearWave()
        burst.centerX = bounds.centerX()
        burst.centerY = bounds.centerY()
        burst.width = bounds.width()
        burst.height = bounds.height()
        burst.originX = x
        burst.originY = y
        burst.radius = dp(style.cornerRadius)
        burst.color = color
        burst.glyph = glyph
        burst.useIconFont = useIconFont
        burst.barHeight = barHeight
        view.invalidate()
        return true
    }

    private fun isSingleGrapheme(glyph: String): Boolean {
        if (glyph.isEmpty()) return false
        val iterator = glyphIterator ?: BreakIterator.getCharacterInstance(Locale.ROOT).also { glyphIterator = it }
        iterator.setText(glyph)
        return iterator.next() == glyph.length
    }

    fun drawPressFx(canvas: Canvas, typeface: Typeface, iconTypeface: Typeface? = null) {
        if (bursts.count == 0) return
        val density = view.resources.displayMetrics.density
        if (overlayFontSource !== typeface) {
            overlayFontSource = typeface
            fxTextPaint.typeface = if (Build.VERSION.SDK_INT >= 28) {
                Typeface.create(typeface, 400, false)
            } else {
                Typeface.create(typeface, Typeface.NORMAL)
            }
        }
        val baseTypeface = fxTextPaint.typeface
        fxTextPaint.textSize = 18f * density
        for (index in 0 until bursts.count) {
            val burst = bursts[index]
            val age = fxNow - burst.started
            if (age >= 0L) {
                if (burst.useIconFont && iconTypeface == null && burst.glyph?.let(KeytaoTablerIcons::isPrivateUseGlyph) == true) {
                    continue
                }
                fxTextPaint.typeface = if (burst.useIconFont && iconTypeface != null) iconTypeface else baseTypeface
                drawBurst(canvas, burst, age, density)
            }
        }
        fxTextPaint.typeface = baseTypeface
    }

    private fun drawBurst(canvas: Canvas, burst: KeytaoPressBursts.Burst, age: Long, density: Float) {
        val t = pressProgress(age, burst.lifetime)
        val color = burst.color
        fxPaint.style = Paint.Style.FILL
        fxPaint.color = pressFade(color, 1f - t)
        when (burst.overlay) {
            KeytaoPressOverlay.RING -> {
                val scale = pressMix(1f, 1.7f, t)
                val halfWidth = burst.width * scale / 2f
                val halfHeight = burst.height * scale / 2f
                val radius = burst.radius * scale
                fxPaint.style = Paint.Style.STROKE
                fxPaint.strokeWidth = 2f * density
                fxPaint.color = pressFade(color, .9f * (1f - t))
                canvas.drawRoundRect(
                    burst.centerX - halfWidth, burst.centerY - halfHeight,
                    burst.centerX + halfWidth, burst.centerY + halfHeight, radius, radius, fxPaint,
                )
            }
            KeytaoPressOverlay.SPARKLE, KeytaoPressOverlay.CONFETTI -> {
                val confetti = burst.overlay == KeytaoPressOverlay.CONFETTI
                val ease = pressEase(t)
                val angleStep = 2 * PI / burst.overlay.primitives
                for (i in 0 until burst.overlay.primitives) {
                    val j = burst.jitter(i)
                    val angle = i * angleStep + .5 * j
                    val distance = (30f + 22f * j) * ease * density
                    val x = burst.originX + cos(angle).toFloat() * distance
                    val y = burst.originY + sin(angle).toFloat() * distance
                    if (confetti) {
                        val fallY = y + 18f * t * t * density
                        val halfWidth = 2.5f * density
                        val halfHeight = 4.5f * density
                        fxPaint.color = pressFade(CONFETTI_COLORS[i % CONFETTI_COLORS.size], 1f - t)
                        val checkpoint = canvas.save()
                        canvas.rotate(j * 360f * t, x, fallY)
                        canvas.drawRect(x - halfWidth, fallY - halfHeight, x + halfWidth, fallY + halfHeight, fxPaint)
                        canvas.restoreToCount(checkpoint)
                    } else {
                        canvas.drawCircle(x, y, 3f * pressMix(1f, .5f, t) * density, fxPaint)
                    }
                }
            }
            KeytaoPressOverlay.STARS -> {
                for (i in 0 until burst.overlay.primitives) {
                    val starAge = age - 40L * i
                    if (starAge < 0L || starAge >= burst.starLife) continue
                    val p = starAge / burst.starLife
                    val j = burst.jitter(i)
                    val x = burst.centerX + (j - .5f) * 1.8f * burst.width
                    val y = burst.centerY + (burst.jitter(2 * i + 8) - .5f) * 1.6f * burst.height
                    val scale = (10f + 8f * j) * pressMix(.2f, 1f, p) * density
                    fxPaint.color = pressFade(color, if (p < .3f) p / .3f else (1f - p) / .7f)
                    val checkpoint = canvas.save()
                    canvas.translate(x, y)
                    canvas.rotate(90f * p)
                    canvas.scale(scale, scale)
                    canvas.drawPath(starPath, fxPaint)
                    canvas.restoreToCount(checkpoint)
                }
            }
            KeytaoPressOverlay.BUBBLE -> {
                val ease = pressEase(t)
                drawBurstText(
                    canvas, burst, burst.centerX, burst.centerY - 40f * ease * density, pressMix(1f, 1.4f, ease),
                )
            }
            KeytaoPressOverlay.WAVE -> {
                fxPaint.style = Paint.Style.STROKE
                fxPaint.strokeWidth = 3f * density
                fxPaint.color = pressFade(color, .8f * (1f - t))
                canvas.drawCircle(burst.originX, burst.originY, keyboardDiagonal(burst.originX, burst.originY) * t, fxPaint)
            }
            KeytaoPressOverlay.INK -> {
                val scale = pressMix(.2f, 1.3f, pressProgress(age, pressLifetime(burst.duration, 2.4f)))
                fxPaint.color = pressFade(color, .35f * (1f - t))
                for (i in 0 until burst.overlay.primitives) {
                    val j = burst.jitter(i)
                    val halfWidth = burst.width * (.9f + .7f * j) * scale / 2f
                    val halfHeight = halfWidth * (.8f + .4f * j)
                    val checkpoint = canvas.save()
                    canvas.rotate(j * 360f, burst.originX, burst.originY)
                    canvas.drawOval(
                        burst.originX - halfWidth, burst.originY - halfHeight,
                        burst.originX + halfWidth, burst.originY + halfHeight, fxPaint,
                    )
                    canvas.restoreToCount(checkpoint)
                }
            }
            KeytaoPressOverlay.CHAR_FLY -> {
                val ease = pressEase(t)
                drawBurstText(
                    canvas, burst, pressMix(burst.centerX, 20f * density, ease),
                    pressMix(burst.centerY, burst.barHeight / 2f, ease), pressMix(1f, .6f, t),
                )
            }
        }
    }

    private fun drawBurstText(canvas: Canvas, burst: KeytaoPressBursts.Burst, x: Float, y: Float, scale: Float) {
        val glyph = burst.glyph ?: return
        fxTextPaint.color = fxPaint.color
        val baselineOffset = if (burst.useIconFont && KeytaoTablerIcons.isPrivateUseGlyph(glyph)) {
            -(fxTextPaint.ascent() + fxTextPaint.descent()) / 2f
        } else {
            KeytaoInkText.centeredBaselineOffset(fxTextPaint)
        }
        val checkpoint = canvas.save()
        canvas.scale(scale, scale, x, y)
        canvas.drawText(glyph, x, y + baselineOffset, fxTextPaint)
        canvas.restoreToCount(checkpoint)
    }

    private fun cancelFrame() {
        if (!framePosted) return
        view.removeCallbacks(frame)
        framePosted = false
    }

    fun rippleShader(color: Int): RadialGradient {
        rippleShaders[color]?.let { return it }
        val shader = RadialGradient(
            0f, 0f, 1f, intArrayOf(color, color, color and 0x00ffffff),
            floatArrayOf(0f, 1f, 1f), Shader.TileMode.CLAMP,
        )
        rippleShaders.put(color, shader)
        return shader
    }

    fun shadowLayers(base: List<ShadowLayer>, slot: KeytaoPressSlots.Slot): List<ShadowLayer> {
        if (slot.amount <= 0f) return base
        if (slot.body == KeytaoPressBody.LIFT) {
            liftShadow.color = 0x40000000
            liftShadow.offsetY = dp(3f * slot.amount)
            return withBase(base, liftShadow)
        }
        if (slot.body == KeytaoPressBody.GLOW && Build.VERSION.SDK_INT >= 28) {
            glowShadow.color = pressFade(slot.color ?: return base, slot.amount)
            if (Color.alpha(glowShadow.color) > 0) return withBase(base, glowShadow)
        }
        return base
    }

    private fun withBase(base: List<ShadowLayer>, effect: ShadowLayer): List<ShadowLayer> {
        effectLayers.clear()
        // Copy the view's shared layers instead of aliasing them.
        for (index in base.indices) {
            val source = base[index]
            val layer = baseLayers[index]
            layer.color = source.color
            layer.offsetX = source.offsetX
            layer.offsetY = source.offsetY
            layer.blur = source.blur
            effectLayers.add(layer)
        }
        effectLayers.add(effect)
        return effectLayers
    }

    private fun effectShadow(blurDp: Float): ShadowLayer {
        val blur = if (Build.VERSION.SDK_INT >= 28) dp(blurDp) else 0f
        val filter = if (blur > 0f) BlurMaskFilter(blur, BlurMaskFilter.Blur.NORMAL) else null
        return ShadowLayer(Color.TRANSPARENT, 0f, blur, filter)
    }

    fun drawHalo(canvas: Canvas, rect: RectF, radius: Float, slot: KeytaoPressSlots.Slot) {
        val color = slot.color ?: return
        if (slot.amount <= 0f) return
        val outset = dp(1f)
        detailRect.set(rect)
        detailRect.inset(-outset, -outset)
        paint.style = Paint.Style.STROKE
        paint.strokeWidth = 2f * outset
        paint.color = pressFade(color, slot.amount)
        canvas.drawRoundRect(detailRect, radius + outset, radius + outset, paint)
    }

    fun drawCoating(canvas: Canvas, rect: RectF, radius: Float, slot: KeytaoPressSlots.Slot) {
        val color = slot.color ?: return
        when (slot.body) {
            KeytaoPressBody.FLASH -> {
                paint.style = Paint.Style.FILL
                paint.color = pressFade(color, .6f * (1f - slot.run))
                canvas.drawRoundRect(rect, radius, radius, paint)
            }
            KeytaoPressBody.OUTLINE -> {
                val stroke = dp(2.5f * slot.amount)
                if (stroke <= 0f) return
                val inset = stroke / 2f
                detailRect.set(rect)
                detailRect.inset(inset, inset)
                paint.style = Paint.Style.STROKE
                paint.strokeWidth = stroke
                paint.color = color
                val innerRadius = (radius - inset).coerceAtLeast(0f)
                canvas.drawRoundRect(detailRect, innerRadius, innerRadius, paint)
            }
            else -> Unit
        }
    }

    private fun keyboardDiagonal(x: Float, y: Float): Float {
        val dx = maxOf(abs(x), abs(view.width - x))
        val dy = maxOf(abs(y), abs(view.height - y))
        return sqrt(dx * dx + dy * dy)
    }

    private fun dp(value: Float): Float = value * view.resources.displayMetrics.density

    companion object {
        private const val FRAME_INTERVAL_MS = 12L
        private val CONFETTI_COLORS = intArrayOf(
            0xffff6fa5.toInt(), 0xff3ccfa8.toInt(), 0xffffc93c.toInt(), 0xff6c8cff.toInt(), 0xffb98cff.toInt(),
        )
    }
}

internal val PRESS_FX_JITTER = floatArrayOf(.12f, .83f, .45f, .67f, .29f, .91f, .05f, .58f, .36f, .74f, .18f, .97f)

internal fun pressLifetime(duration: Float, multiplier: Float): Float = (duration * multiplier).coerceIn(120f, 600f)

private fun pressProgress(elapsed: Long, duration: Float): Float =
    if (duration > 0f) (elapsed / duration).coerceIn(0f, 1f) else 1f

private fun pressEase(t: Float): Float = KeytaoMotion.easeOut(t)

private fun pressBack(t: Float): Float {
    val u = t - 1f
    return 1f + (2.70158f * u + 1.70158f) * u * u
}

internal fun pressJellyAxis(t: Float, first: Float, second: Float, third: Float): Float = when {
    t < .3f -> pressMix(1f, first, t / .3f)
    t < .5f -> pressMix(first, second, (t - .3f) / .2f)
    t < .7f -> pressMix(second, third, (t - .5f) / .2f)
    else -> pressMix(third, 1f, (t - .7f) / .3f)
}

internal fun pressLabelEnvelope(t: Float): Float = sin(PI * t).toFloat()

private fun pressMix(start: Float, end: Float, t: Float): Float = start + (end - start) * t

internal fun pressFade(color: Int, opacity: Float): Int =
    (color and 0x00ffffff) or ((Color.alpha(color) * opacity).roundToInt() shl 24)

internal fun pressColorMix(start: Int, end: Int, t: Float): Int = Color.argb(
    pressMix(Color.alpha(start).toFloat(), Color.alpha(end).toFloat(), t).roundToInt(),
    pressMix(Color.red(start).toFloat(), Color.red(end).toFloat(), t).roundToInt(),
    pressMix(Color.green(start).toFloat(), Color.green(end).toFloat(), t).roundToInt(),
    pressMix(Color.blue(start).toFloat(), Color.blue(end).toFloat(), t).roundToInt(),
)
