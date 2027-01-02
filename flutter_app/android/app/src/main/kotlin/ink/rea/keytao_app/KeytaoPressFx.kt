package ink.rea.keytao_app

import android.graphics.BlurMaskFilter
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.LinearGradient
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
import kotlin.math.floor
import kotlin.math.roundToInt
import kotlin.math.sin
import kotlin.math.sqrt

enum class KeytaoPressBody {
    NONE, SINK, SCALE, BOUNCE, JELLY, LIFT, GLOW, FLASH, RIPPLE, OUTLINE, LABEL_POP, COLOR_CYCLE, SHINE, SWING;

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
            "shine" -> SHINE
            "swing" -> SWING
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
                KeytaoPressBody.JELLY, KeytaoPressBody.LABEL_POP, KeytaoPressBody.SWING -> true
                KeytaoPressBody.SINK, KeytaoPressBody.SCALE, KeytaoPressBody.BOUNCE, KeytaoPressBody.LIFT -> amount != 0f
                KeytaoPressBody.GLOW -> color != null && amount > 0f
                else -> false
            }
        val turn: Float
            get() = if (body == KeytaoPressBody.SWING) pressKeyframes(SWING_DEGREES, run) else 0f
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
            KeytaoPressBody.SHINE -> pressLifetime(duration, 2.6f)
            KeytaoPressBody.SWING -> (3f * duration).coerceIn(240f, 480f)
            else -> 0f
        }

        fun releaseDuration(): Float = when (body) {
            KeytaoPressBody.NONE, KeytaoPressBody.JELLY, KeytaoPressBody.FLASH, KeytaoPressBody.LABEL_POP,
            KeytaoPressBody.SHINE, KeytaoPressBody.SWING -> 0f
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
    WAVE(1, 3f), INK(3, 3f), CHAR_FLY(1, 2.5f, true),
    FIREWORK(12, 0f), SNOW(8, 0f), PETALS(8, 0f), HEARTS(6, 0f),
    COINS(5, 0f), LANTERNS(12, 0f), BOLT(8, 0f), PIXELS(12, 3f);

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
            "firework" -> FIREWORK
            "snow" -> SNOW
            "petals" -> PETALS
            "hearts" -> HEARTS
            "coins" -> COINS
            "lanterns" -> LANTERNS
            "bolt" -> BOLT
            "pixels" -> PIXELS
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
        val lifetime = when (overlay) {
            KeytaoPressOverlay.FIREWORK,
            KeytaoPressOverlay.SNOW,
            KeytaoPressOverlay.PETALS,
            KeytaoPressOverlay.HEARTS,
            KeytaoPressOverlay.COINS,
            KeytaoPressOverlay.LANTERNS -> pressFlight(duration)
            KeytaoPressOverlay.BOLT -> (2f * duration).coerceIn(200f, 360f)
            else -> pressLifetime(duration, overlay.lifetimeMultiplier)
        }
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

        fun jitter(index: Int): Float = pressJitterAt(index, seed)
    }
}

internal class KeytaoPressLights {
    private val slots = Array(2) { LightWave() }
    var count = 0
        private set

    operator fun get(index: Int): LightWave = slots[index]

    fun acquire(
        rainbow: Boolean,
        color: Int,
        originX: Float,
        originY: Float,
        reach: Float,
        started: Long,
        pressDuration: Float,
        seed: Int,
        capacity: Int,
    ): LightWave {
        advance(started)
        if (count == slots.size) removeAt(0)
        val slot = slots[count++]
        slot.rainbow = rainbow
        slot.color = color
        slot.originX = originX
        slot.originY = originY
        slot.reach = reach
        slot.started = started
        slot.duration = (5f * pressDuration).coerceIn(400f, 900f)
        slot.seed = seed
        slot.prepareKeys(capacity)
        return slot
    }

    fun advance(now: Long) {
        for (index in count - 1 downTo 0) {
            val slot = slots[index]
            if (now - slot.started >= slot.duration) removeAt(index)
        }
    }

    fun clear() {
        count = 0
    }

    private fun removeAt(index: Int) {
        val removed = slots[index]
        count--
        for (next in index until count) slots[next] = slots[next + 1]
        slots[count] = removed
    }

    class LightWave {
        var rainbow = false
        var color = 0
        var originX = 0f
        var originY = 0f
        var reach = 0f
        var started = 0L
        var duration = 0f
        var seed = 0
        var keyCount = 0
            private set
        var left = FloatArray(0)
            private set
        var top = FloatArray(0)
            private set
        var right = FloatArray(0)
            private set
        var bottom = FloatArray(0)
            private set
        var radius = FloatArray(0)
            private set

        fun prepareKeys(capacity: Int) {
            if (left.size < capacity) {
                left = FloatArray(capacity)
                top = FloatArray(capacity)
                right = FloatArray(capacity)
                bottom = FloatArray(capacity)
                radius = FloatArray(capacity)
            }
            keyCount = 0
        }

        fun addKey(l: Float, t: Float, r: Float, b: Float, rad: Float) {
            val index = keyCount++
            left[index] = l
            top[index] = t
            right[index] = r
            bottom[index] = b
            radius[index] = rad
        }
    }
}

internal fun advancePressFxFrame(
    slots: KeytaoPressSlots,
    bursts: KeytaoPressBursts,
    lights: KeytaoPressLights,
    neighbors: KeytaoPressNeighbors,
    now: Long,
): Boolean {
    bursts.advance(now)
    lights.advance(now)
    if (neighbors.active) neighbors.advance(now)
    return slots.advance(now) || bursts.count > 0 || lights.count > 0 || neighbors.active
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
    private val lights = KeytaoPressLights()
    private val neighbors = KeytaoPressNeighbors()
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
    private val snowflakePath = Path().apply {
        for (i in 0 until 6) {
            val a = i * PI / 3.0
            val ca = cos(a).toFloat()
            val sa = sin(a).toFloat()
            fun xAt(r: Float, side: Float): Float = ca * r - sa * side
            fun yAt(r: Float, side: Float): Float = sa * r + ca * side
            moveTo(0f, 0f)
            lineTo(xAt(1f, 0f), yAt(1f, 0f))
            moveTo(xAt(.5f, 0f), yAt(.5f, 0f))
            lineTo(xAt(.76f, -.26f), yAt(.76f, -.26f))
            moveTo(xAt(.5f, 0f), yAt(.5f, 0f))
            lineTo(xAt(.76f, .26f), yAt(.76f, .26f))
        }
    }
    private val petalPath = Path().apply {
        moveTo(0f, .5f)
        cubicTo(-.62f, .15f, -.5f, -.45f, -.14f, -.5f)
        lineTo(0f, -.36f)
        lineTo(.14f, -.5f)
        cubicTo(.5f, -.45f, .62f, .15f, 0f, .5f)
        close()
    }
    private val heartPath = Path().apply {
        moveTo(0f, .46f)
        cubicTo(-.75f, -.06f, -.48f, -.56f, -.2f, -.46f)
        cubicTo(-.08f, -.42f, 0f, -.3f, 0f, -.22f)
        cubicTo(0f, -.3f, .08f, -.42f, .2f, -.46f)
        cubicTo(.48f, -.56f, .75f, -.06f, 0f, .46f)
        close()
    }
    private val coinPath = Path().apply {
        fillType = Path.FillType.EVEN_ODD
        addOval(-.5f, -.5f, .5f, .5f, Path.Direction.CW)
        addOval(-.41f, -.41f, .41f, .41f, Path.Direction.CW)
        addOval(-.36f, -.36f, .36f, .36f, Path.Direction.CW)
        addRect(-.13f, -.13f, .13f, .13f, Path.Direction.CW)
    }
    private val lanternPath = Path().apply {
        addRect(-.2f, -.5f, .2f, -.38f, Path.Direction.CW)
        addOval(-.5f, -.4f, .5f, .32f, Path.Direction.CW)
        addRect(-.2f, .3f, .2f, .42f, Path.Direction.CW)
        addRect(-.04f, .42f, .04f, .72f, Path.Direction.CW)
    }
    private val boltPath = Path()
    private val clipPath = Path()
    private val shineShaders = SparseArray<LinearGradient>()
    private val shineMatrix = Matrix()
    private val shineSample = ShineSample()
    private val lineSample = LineSample()
    private val stampSample = StampSample()
    private val lanternSample = LanternSample()
    private val boltSample = BoltSample()
    private val pixelSample = PixelSample()
    private val lightSample = LightKeySample()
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
        if (durationScale == 0f) {
            neighbors.clear()
            lights.clear()
        }
    }

    fun clear(keyCount: Int, keyLayoutChanged: Boolean = false) {
        if (!keyLayoutChanged) lifecycleGeneration++
        state.clear(keyCount)
        bursts.clear()
        lights.clear()
        neighbors.clear()
        fxNow = 0L
        cancelFrame()
    }

    fun updateTheme(keyCount: Int) {
        clear(keyCount)
        rippleShaders.clear()
        shineShaders.clear()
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
        if (state.activeCount == 0 && bursts.count == 0 && lights.count == 0 && !neighbors.active) {
            cancelFrame()
            fxNow = 0L
            return
        }
        val now = SystemClock.uptimeMillis()
        if (now - fxNow >= FRAME_INTERVAL_MS) fxNow = now
        if (advancePressFxFrame(state, bursts, lights, neighbors, fxNow)) {
            if (!framePosted) {
                framePosted = true
                view.postOnAnimationDelayed(frame, (fxNow + FRAME_INTERVAL_MS - now).coerceAtLeast(0L))
            }
        } else {
            cancelFrame()
        }
    }

    fun startLightWave(
        style: KeytaoKeyStyle,
        x: Float,
        y: Float,
        now: Long,
        seed: Int,
        keyCount: Int,
        insetX: Float,
        insetY: Float,
        populateKey: (Int, RectF) -> Float,
    ) {
        val duration = (style.pressDuration * durationScale).coerceAtMost(600f)
        if (duration == 0f) return
        val color = style.pressEffectColor?.toArgb() ?: return
        val rainbow = style.pressNeighbors == "rainbowWave"
        val reach = keyboardDiagonal(x, y)
        val wave = lights.acquire(rainbow, color, x, y, reach, now, duration, seed, keyCount)
        for (index in 0 until keyCount) {
            val radiusPx = populateKey(index, detailRect)
            if (radiusPx < 0f) continue
            detailRect.inset(insetX, insetY)
            if (detailRect.width() <= 0f || detailRect.height() <= 0f) continue
            val r = radiusPx.coerceIn(0f, minOf(detailRect.width(), detailRect.height()) / 2f)
            wave.addKey(detailRect.left, detailRect.top, detailRect.right, detailRect.bottom, r)
        }
        view.invalidate()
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
        burstSeed = if (burstSeed == Int.MAX_VALUE) 1 else burstSeed + 1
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
        if (bursts.count == 0 && lights.count == 0) return
        val density = view.resources.displayMetrics.density
        if (lights.count > 0) drawLightWaves(canvas, density)
        if (bursts.count == 0) return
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

    private fun drawLightWaves(canvas: Canvas, density: Float) {
        val edgeInset = .75f * density
        val edgeStroke = 1.5f * density
        for (waveIndex in 0 until lights.count) {
            val wave = lights[waveIndex]
            for (keyIndex in 0 until wave.keyCount) {
                if (!sampleLightKey(wave, keyIndex, fxNow, lightSample)) continue
                val l = wave.left[keyIndex]
                val t = wave.top[keyIndex]
                val r = wave.right[keyIndex]
                val b = wave.bottom[keyIndex]
                val rad = wave.radius[keyIndex]
                fxPaint.style = Paint.Style.FILL
                fxPaint.color = lightSample.fillColor
                canvas.drawRoundRect(l, t, r, b, rad, rad, fxPaint)
                val innerRad = (rad - edgeInset).coerceAtLeast(0f)
                fxPaint.style = Paint.Style.STROKE
                fxPaint.strokeWidth = edgeStroke
                fxPaint.color = lightSample.edgeColor
                canvas.drawRoundRect(
                    l + edgeInset, t + edgeInset, r - edgeInset, b - edgeInset,
                    innerRad, innerRad, fxPaint,
                )
            }
        }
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
            KeytaoPressOverlay.FIREWORK -> {
                if (t < .26f) {
                    sampleFireworkLaunch(burst.originX, burst.originY, t, color, density, lineSample)
                    setLinePaint(lineSample.strokeWidth, lineSample.color)
                    canvas.drawLine(lineSample.startX, lineSample.startY, lineSample.endX, lineSample.endY, fxPaint)
                } else {
                    for (i in 0 until FIREWORK_COUNT) {
                        sampleFireworkRay(burst.originX, burst.originY, t, color, burst.seed, i, density, lineSample)
                        setLinePaint(lineSample.strokeWidth, lineSample.color)
                        canvas.drawLine(lineSample.startX, lineSample.startY, lineSample.endX, lineSample.endY, fxPaint)
                    }
                }
                resetLinePaint()
            }
            KeytaoPressOverlay.SNOW -> {
                for (i in 0 until SNOW_COUNT) {
                    if (!sampleSnowFlake(burst.originX, burst.originY, t, color, burst.seed, i, density, stampSample)) {
                        continue
                    }
                    setLinePaint(stampSample.strokeWidth, stampSample.color)
                    drawStamp(canvas, snowflakePath, stampSample)
                }
                resetLinePaint()
            }
            KeytaoPressOverlay.PETALS -> {
                fxPaint.style = Paint.Style.FILL
                for (i in 0 until PETALS_COUNT) {
                    samplePetal(burst.originX, burst.originY, t, color, burst.seed, i, density, stampSample)
                    fxPaint.color = stampSample.color
                    drawStamp(canvas, petalPath, stampSample)
                }
            }
            KeytaoPressOverlay.HEARTS -> {
                fxPaint.style = Paint.Style.FILL
                for (i in 0 until HEARTS_COUNT) {
                    if (!sampleHeart(burst.originX, burst.originY, age, burst.lifetime, color, burst.seed, i, density, stampSample)) {
                        continue
                    }
                    fxPaint.color = stampSample.color
                    drawStamp(canvas, heartPath, stampSample)
                }
            }
            KeytaoPressOverlay.COINS -> {
                fxPaint.style = Paint.Style.FILL
                for (i in 0 until COINS_COUNT) {
                    sampleCoin(burst.originX, burst.originY, t, color, burst.seed, i, density, stampSample)
                    fxPaint.color = stampSample.color
                    drawStamp(canvas, coinPath, stampSample)
                }
            }
            KeytaoPressOverlay.LANTERNS -> {
                fxPaint.style = Paint.Style.FILL
                for (i in 0 until LANTERNS_COUNT) {
                    sampleLantern(burst.originX, burst.originY, t, color, burst.seed, i, density, lanternSample)
                    val atX = lanternSample.x
                    val atY = lanternSample.y
                    val size = lanternSample.size
                    fxPaint.color = lanternSample.haloColor
                    canvas.drawCircle(atX, atY, size * 1.15f, fxPaint)
                    canvas.drawCircle(atX, atY, size * .8f, fxPaint)
                    fxPaint.color = lanternSample.bodyColor
                    stampSample.x = atX
                    stampSample.y = atY
                    stampSample.scaleX = size
                    stampSample.scaleY = size
                    stampSample.rotationDeg = lanternSample.swayDeg
                    drawStamp(canvas, lanternPath, stampSample)
                    fxPaint.color = lanternSample.coreColor
                    val coreHalfW = size * .21f
                    val coreHalfH = size * .25f
                    val coreCenterY = atY - size * .04f
                    canvas.drawOval(
                        atX - coreHalfW, coreCenterY - coreHalfH,
                        atX + coreHalfW, coreCenterY + coreHalfH, fxPaint,
                    )
                }
            }
            KeytaoPressOverlay.BOLT -> {
                for (i in 0 until BOLT_COUNT) {
                    sampleBolt(burst.originX, burst.originY, age, color, burst.seed, i, density, boltSample)
                    boltPath.rewind()
                    boltPath.moveTo(burst.originX, burst.originY)
                    for (k in 0 until 5) {
                        boltPath.lineTo(boltSample.xs[k], boltSample.ys[k])
                    }
                    setLinePaint(boltSample.glowWidth, boltSample.glowColor)
                    canvas.drawPath(boltPath, fxPaint)
                    setLinePaint(boltSample.coreWidth, boltSample.coreColor)
                    canvas.drawPath(boltPath, fxPaint)
                }
                resetLinePaint()
            }
            KeytaoPressOverlay.PIXELS -> {
                fxPaint.style = Paint.Style.FILL
                for (i in 0 until PIXELS_COUNT) {
                    samplePixel(burst.originX, burst.originY, t, color, burst.seed, i, density, pixelSample)
                    fxPaint.color = pixelSample.color
                    canvas.drawRect(
                        pixelSample.left, pixelSample.top,
                        pixelSample.left + pixelSample.size, pixelSample.top + pixelSample.size, fxPaint,
                    )
                }
            }
        }
    }

    private fun setLinePaint(width: Float, color: Int) {
        fxPaint.style = Paint.Style.STROKE
        fxPaint.strokeCap = Paint.Cap.ROUND
        fxPaint.strokeJoin = Paint.Join.ROUND
        fxPaint.strokeWidth = width
        fxPaint.color = color
    }

    private fun resetLinePaint() {
        fxPaint.strokeCap = Paint.Cap.BUTT
        fxPaint.strokeJoin = Paint.Join.MITER
    }

    private fun drawStamp(canvas: Canvas, shape: Path, sample: StampSample) {
        val checkpoint = canvas.save()
        canvas.translate(sample.x, sample.y)
        canvas.rotate(sample.rotationDeg)
        canvas.scale(sample.scaleX, sample.scaleY)
        canvas.drawPath(shape, fxPaint)
        canvas.restoreToCount(checkpoint)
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

    private fun shineShader(color: Int): LinearGradient {
        shineShaders[color]?.let { return it }
        val edge = pressFade(color, 0f)
        val peak = pressFade(color, .75f)
        val shader = LinearGradient(
            -.5f, 0f, .5f, 0f, intArrayOf(edge, peak, edge), null, Shader.TileMode.CLAMP,
        )
        shineShaders.put(color, shader)
        return shader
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
            KeytaoPressBody.SHINE -> {
                if (rect.width() <= 0f || rect.height() <= 0f) return
                val density = view.resources.displayMetrics.density
                sampleShine(rect.width(), rect.height(), slot.run, color, density, shineSample)
                val r = radius.coerceIn(0f, minOf(rect.width(), rect.height()) / 2f)
                clipPath.rewind()
                clipPath.addRoundRect(rect, r, r, Path.Direction.CW)
                val checkpoint = canvas.save()
                try {
                    canvas.clipPath(clipPath)
                    canvas.translate(rect.left + shineSample.x, rect.centerY())
                    canvas.skew(SHINE_SKEW_X, 0f)
                    val halfBand = shineSample.band / 2f
                    val halfH = rect.height() / 2f
                    detailRect.set(-halfBand, -halfH, halfBand, halfH)
                    val shader = shineShader(color)
                    shineMatrix.setScale(shineSample.band, 1f)
                    shader.setLocalMatrix(shineMatrix)
                    paint.style = Paint.Style.FILL
                    paint.color = Color.WHITE
                    paint.shader = shader
                    canvas.drawRect(detailRect, paint)
                } finally {
                    paint.shader = null
                    canvas.restoreToCount(checkpoint)
                }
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
        private const val FIREWORK_COUNT = 12
        private const val SNOW_COUNT = 8
        private const val PETALS_COUNT = 8
        private const val HEARTS_COUNT = 6
        private const val COINS_COUNT = 5
        private const val LANTERNS_COUNT = 3
        private const val BOLT_COUNT = 4
        private const val PIXELS_COUNT = 12
        private val CONFETTI_COLORS = intArrayOf(
            0xffff6fa5.toInt(), 0xff3ccfa8.toInt(), 0xffffc93c.toInt(), 0xff6c8cff.toInt(), 0xffb98cff.toInt(),
        )
    }
}

internal val PRESS_FX_JITTER = floatArrayOf(.12f, .83f, .45f, .67f, .29f, .91f, .05f, .58f, .36f, .74f, .18f, .97f)
internal const val SHINE_SKEW_X = -.35f
private val SWING_DEGREES = floatArrayOf(0f, -6f, 5f, -3f, 1.5f, 0f)
private val FIREWORK_TURNS = floatArrayOf(0f, 0f, 42f)
private val FIREWORK_WHITES = floatArrayOf(0f, .5f, .1f)
private val PETAL_WHITES = floatArrayOf(0f, .35f, .15f)
private val HEART_WHITES = floatArrayOf(0f, .3f)
private val BOLT_FLICKER = floatArrayOf(1f, .45f, .95f, .3f, .7f, .4f, .2f)
private val PIXEL_TURNS = floatArrayOf(0f, 60f, 180f, -60f)
private const val RAD_TO_DEG = (180.0 / PI).toFloat()

internal class ShineSample {
    var band = 0f
    var x = 0f
    var peakColor = 0
}

internal class LineSample {
    var startX = 0f
    var startY = 0f
    var endX = 0f
    var endY = 0f
    var strokeWidth = 0f
    var color = 0
}

internal class StampSample {
    var x = 0f
    var y = 0f
    var scaleX = 0f
    var scaleY = 0f
    var rotationDeg = 0f
    var strokeWidth = 0f
    var color = 0
}

internal class LanternSample {
    var x = 0f
    var y = 0f
    var size = 0f
    var swayDeg = 0f
    var haloColor = 0
    var bodyColor = 0
    var coreColor = 0
}

internal class BoltSample {
    var step = 0
    var flicker = 0f
    var reach = 0f
    val xs = FloatArray(5)
    val ys = FloatArray(5)
    var glowWidth = 0f
    var glowColor = 0
    var coreWidth = 0f
    var coreColor = 0
}

internal class PixelSample {
    var left = 0f
    var top = 0f
    var size = 0f
    var color = 0
}

internal class LightKeySample {
    var distanceRatio = 0f
    var waveProgress = 0f
    var amount = 0f
    var fillColor = 0
    var edgeColor = 0
}

internal fun pressJitterAt(index: Int, seed: Int): Float =
    PRESS_FX_JITTER[Math.floorMod(index + seed, PRESS_FX_JITTER.size)]

internal fun pressLifetime(duration: Float, multiplier: Float): Float = (duration * multiplier).coerceIn(120f, 600f)

internal fun pressFlight(duration: Float): Float = (5f * duration).coerceIn(480f, 900f)

private fun pressProgress(elapsed: Long, duration: Float): Float =
    if (duration > 0f) (elapsed / duration).coerceIn(0f, 1f) else 1f

internal fun pressKeyframes(values: FloatArray, t: Float): Float {
    val clamped = t.coerceIn(0f, 1f)
    val position = clamped * (values.size - 1)
    val index = position.toInt()
    return if (index >= values.lastIndex) values.last() else pressMix(values[index], values[index + 1], position - index)
}

internal fun sampleShine(
    widthPx: Float,
    heightPx: Float,
    t: Float,
    color: Int,
    density: Float,
    out: ShineSample,
) {
    val band = maxOf(14f * density, widthPx * .45f)
    out.band = band
    out.x = pressMix(-band, widthPx + band, pressEase(t))
    out.peakColor = pressFade(color, .75f)
}

internal fun sampleFireworkLaunch(
    originX: Float,
    originY: Float,
    t: Float,
    color: Int,
    density: Float,
    out: LineSample,
) {
    val apexY = maxOf(18f * density, originY - 54f * density)
    val up = pressEase(t / .26f)
    val headY = pressMix(originY, apexY, up)
    out.startX = originX
    out.startY = headY + (14f * (1f - up) + 3f) * density
    out.endX = originX
    out.endY = headY
    out.strokeWidth = 2.4f * density
    out.color = pressTone(color, 0f, .4f)
}

internal fun sampleFireworkRay(
    originX: Float,
    originY: Float,
    t: Float,
    color: Int,
    seed: Int,
    index: Int,
    density: Float,
    out: LineSample,
) {
    val apexY = maxOf(18f * density, originY - 54f * density)
    val q = (t - .26f) / .74f
    val j = pressJitterAt(index, seed)
    val angle = index * PI / 6.0 + .35 * j
    val rayX = cos(angle).toFloat()
    val rayY = sin(angle).toFloat()
    val far = (30f + 20f * j) * pressEase(q) * density
    val drop = 12f * q * q * density
    val startFactor = pressMix(.25f, .8f, q)
    out.startX = originX + rayX * far * startFactor
    out.startY = apexY + rayY * far * startFactor + drop
    out.endX = originX + rayX * far
    out.endY = apexY + rayY * far + drop
    out.strokeWidth = pressMix(2.8f, 1f, q) * density
    out.color = pressFade(pressTone(color, FIREWORK_TURNS[index % 3], FIREWORK_WHITES[index % 3]), 1f - q * q)
}

internal fun sampleSnowFlake(
    originX: Float,
    originY: Float,
    t: Float,
    color: Int,
    seed: Int,
    index: Int,
    density: Float,
    out: StampSample,
): Boolean {
    val p = (t - .05f * ((3 * index) % 8)) / .65f
    if (p <= 0f || p >= 1f) return false
    val j = pressJitterAt(index, seed)
    val sizeDp = 5f + 7f * pressJitterAt(3 * index + 4, seed)
    val sizePx = sizeDp * density
    out.x = originX + ((index / 7f - .5f) * 104f + 12f * (j - .5f) + 5f * sin(2.0 * PI * (p + j)).toFloat()) * density
    out.y = originY + (-34f + 26f * pressJitterAt(2 * index + 5, seed) + (40f + 26f * j) * p) * density
    out.scaleX = sizePx
    out.scaleY = sizePx
    out.rotationDeg = (j * PI + 1.2 * p).toFloat() * RAD_TO_DEG
    out.strokeWidth = 1.5f / sizeDp
    val alpha = if (p < .2f) p / .2f else minOf(1f, (1f - p) / .4f)
    out.color = pressFade(color, alpha)
    return true
}

internal fun samplePetal(
    originX: Float,
    originY: Float,
    t: Float,
    color: Int,
    seed: Int,
    index: Int,
    density: Float,
    out: StampSample,
) {
    val j = pressJitterAt(index, seed)
    val sizePx = (10f + 5f * pressJitterAt(3 * index + 4, seed)) * density
    val flip = cos(2.0 * PI * (1.1 * t + j)).toFloat()
    val angle = index * PI / 4.0 + .6 * j
    val radial = (20f + 22f * j) * pressEase(minOf(1f, 2.2f * t))
    out.x = originX + (cos(angle).toFloat() * radial + 26f * t) * density
    out.y = originY + (sin(angle).toFloat() * radial + 46f * t * t + 4f * sin(2.0 * PI * (t + j)).toFloat()) * density
    out.scaleX = sizePx * if (abs(flip) < .3f) .3f else flip
    out.scaleY = sizePx
    out.rotationDeg = (j * 2.0 * PI + 2.6 * t).toFloat() * RAD_TO_DEG
    out.strokeWidth = 0f
    out.color = pressFade(pressTone(color, 0f, PETAL_WHITES[index % 3]), if (t < .6f) 1f else (1f - t) / .4f)
}

internal fun sampleHeart(
    originX: Float,
    originY: Float,
    age: Long,
    lifetime: Float,
    color: Int,
    seed: Int,
    index: Int,
    density: Float,
    out: StampSample,
): Boolean {
    val p = pressProgress(age - 40L * index, lifetime - 200f)
    if (p <= 0f || p >= 1f) return false
    val j = pressJitterAt(index, seed)
    val sizePx = (11f + 8f * pressJitterAt(3 * index + 4, seed)) * pressBack(minOf(1f, p / .3f)).coerceIn(0f, 1.3f) * density
    out.x = originX + ((index / 5f - .5f) * 70f + 5f * sin(2.0 * PI * (p + j)).toFloat()) * density
    out.y = originY + (-6f - (34f + 30f * j) * pressEase(p)) * density
    out.scaleX = sizePx
    out.scaleY = sizePx
    out.rotationDeg = (j - .5f) * .8f * RAD_TO_DEG
    out.strokeWidth = 0f
    out.color = pressFade(pressTone(color, 0f, HEART_WHITES[index % 2]), if (p < .55f) 1f else (1f - p) / .45f)
    return true
}

internal fun sampleCoin(
    originX: Float,
    originY: Float,
    t: Float,
    color: Int,
    seed: Int,
    index: Int,
    density: Float,
    out: StampSample,
) {
    val j = pressJitterAt(index, seed)
    val sizePx = (17f + 5f * pressJitterAt(3 * index + 4, seed)) * density
    val arc = (t - .4f) / .4f
    val flip = cos(2.0 * PI * (1.6 * t + j)).toFloat()
    out.x = originX + ((index / 4f - .5f) * 128f + 14f * (j - .5f)) * pressEase(minOf(1f, 1.3f * t)) * density
    out.y = originY - (30f + 30f * j) * (1f - arc * arc) * density
    val absFlip = abs(flip)
    out.scaleX = sizePx * if (absFlip < .18f) .18f else absFlip
    out.scaleY = sizePx
    out.rotationDeg = (j - .5f) * .7f * RAD_TO_DEG
    out.strokeWidth = 0f
    out.color = pressFade(pressTone(color, 0f, if (flip > 0f) .25f else 0f), if (t < .65f) 1f else (1f - t) / .35f)
}

internal fun sampleLantern(
    originX: Float,
    originY: Float,
    t: Float,
    color: Int,
    seed: Int,
    index: Int,
    density: Float,
    out: LanternSample,
) {
    val j = pressJitterAt(index, seed)
    val sizePx = (19f + 7f * pressJitterAt(3 * index + 4, seed)) * density
    val alpha = when {
        t < .15f -> t / .15f
        t < .6f -> 1f
        else -> (1f - t) / .4f
    }
    val wave = sin(2.0 * PI * (t + j)).toFloat()
    out.x = originX + ((index / 2f - .5f) * 78f + 3f * wave) * density
    out.y = originY + (-4f - (30f + 32f * j) * pressEase(t)) * density
    out.size = sizePx
    out.swayDeg = .12f * wave * RAD_TO_DEG
    out.haloColor = pressFade(pressTone(color, 25f, .2f), .12f * alpha)
    out.bodyColor = pressFade(color, alpha)
    out.coreColor = pressFade(pressTone(color, 30f, .6f), .75f * alpha)
}

internal fun sampleBolt(
    originX: Float,
    originY: Float,
    age: Long,
    color: Int,
    seed: Int,
    index: Int,
    density: Float,
    out: BoltSample,
) {
    val step = (age / 55L).toInt().coerceAtLeast(0)
    val flicker = BOLT_FLICKER[minOf(step, BOLT_FLICKER.lastIndex)]
    val heading = index * PI / 2.0 + 1.1 * pressJitterAt(index + step, seed)
    val rayX = cos(heading).toFloat()
    val rayY = sin(heading).toFloat()
    val sideX = -rayY
    val sideY = rayX
    val reach = (34f + 26f * pressJitterAt(2 * index + step + 1, seed)) * density
    out.step = step
    out.flicker = flicker
    out.reach = reach
    for (k in 1..5) {
        val side = if (k == 5) 0f else (if (k and 1 == 1) 1f else -1f) * (3f + 6f * pressJitterAt(index + k + step, seed)) * density
        out.xs[k - 1] = originX + rayX * reach * (k / 5f) + sideX * side
        out.ys[k - 1] = originY + rayY * reach * (k / 5f) + sideY * side
    }
    out.glowWidth = 6f * density
    out.glowColor = pressFade(color, .32f * flicker)
    out.coreWidth = 2f * density
    out.coreColor = pressFade(pressTone(color, 0f, .65f), flicker)
}

internal fun samplePixel(
    originX: Float,
    originY: Float,
    t: Float,
    color: Int,
    seed: Int,
    index: Int,
    density: Float,
    out: PixelSample,
) {
    val j = pressJitterAt(index, seed)
    val angle = index * PI / 6.0 + .5 * j
    val dist = (28f + 26f * j) * pressEase(t)
    val rawX = originX + cos(angle).toFloat() * dist * density
    val rawY = originY + (sin(angle).toFloat() * dist + 16f * t * t) * density
    val grid = 4f * density
    val sizePx = (if (j > .5f) 8f else 5f) * density
    out.left = (rawX / grid).roundToInt() * grid - sizePx / 2f
    out.top = (rawY / grid).roundToInt() * grid - sizePx / 2f
    out.size = sizePx
    out.color = pressFade(pressTone(color, PIXEL_TURNS[index % 4]), 1f - floor(4f * t) / 4f)
}

internal fun sampleLightKey(
    wave: KeytaoPressLights.LightWave,
    keyIndex: Int,
    now: Long,
    out: LightKeySample,
): Boolean {
    val cx = (wave.left[keyIndex] + wave.right[keyIndex]) * .5f
    val cy = (wave.top[keyIndex] + wave.bottom[keyIndex]) * .5f
    val dx = cx - wave.originX
    val dy = cy - wave.originY
    val d = if (wave.reach > 0f) (sqrt(dx * dx + dy * dy) / wave.reach).coerceIn(0f, 1f) else 0f
    val k = ((now - wave.started).toFloat() - d * .6f * wave.duration) / (.4f * wave.duration)
    if (k <= 0f || k >= 1f) return false
    val amount = sin(PI * k).toFloat() * (1f - .45f * d)
    val baseColor = if (wave.rainbow) {
        val hue = ((330f * d + 47f * wave.seed) % 360f + 360f) % 360f
        pressHsvToArgb(255, hue, .78f, 1f)
    } else {
        wave.color
    }
    out.distanceRatio = d
    out.waveProgress = k
    out.amount = amount
    out.fillColor = pressFade(baseColor, .34f * amount)
    out.edgeColor = pressFade(baseColor, amount)
    return true
}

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

private fun pressAlpha(color: Int): Int = color ushr 24
private fun pressRed(color: Int): Int = (color shr 16) and 0xff
private fun pressGreen(color: Int): Int = (color shr 8) and 0xff
private fun pressBlue(color: Int): Int = color and 0xff

internal fun pressArgb(alpha: Int, red: Int, green: Int, blue: Int): Int =
    (alpha.coerceIn(0, 255) shl 24) or (red.coerceIn(0, 255) shl 16) or
        (green.coerceIn(0, 255) shl 8) or blue.coerceIn(0, 255)

internal fun pressFade(color: Int, opacity: Float): Int =
    (color and 0x00ffffff) or ((pressAlpha(color) * opacity).roundToInt().coerceIn(0, 255) shl 24)

internal fun pressColorMix(start: Int, end: Int, t: Float): Int = pressArgb(
    pressMix(pressAlpha(start).toFloat(), pressAlpha(end).toFloat(), t).roundToInt(),
    pressMix(pressRed(start).toFloat(), pressRed(end).toFloat(), t).roundToInt(),
    pressMix(pressGreen(start).toFloat(), pressGreen(end).toFloat(), t).roundToInt(),
    pressMix(pressBlue(start).toFloat(), pressBlue(end).toFloat(), t).roundToInt(),
)

internal fun pressHsvToArgb(alpha: Int, hue: Float, saturation: Float, value: Float): Int {
    val h = ((hue % 360f) + 360f) % 360f
    val c = saturation * value
    val x = c * (1f - abs((h / 60f) % 2f - 1f))
    val m = value - c
    val r: Float
    val g: Float
    val b: Float
    when {
        h < 60f -> { r = c; g = x; b = 0f }
        h < 120f -> { r = x; g = c; b = 0f }
        h < 180f -> { r = 0f; g = c; b = x }
        h < 240f -> { r = 0f; g = x; b = c }
        h < 300f -> { r = x; g = 0f; b = c }
        else -> { r = c; g = 0f; b = x }
    }
    return pressArgb(
        alpha,
        ((r + m) * 255f).roundToInt(),
        ((g + m) * 255f).roundToInt(),
        ((b + m) * 255f).roundToInt(),
    )
}

internal fun pressTone(color: Int, turn: Float, white: Float = 0f): Int {
    val turned = if (turn == 0f) {
        color
    } else {
        val rf = pressRed(color) / 255f
        val gf = pressGreen(color) / 255f
        val bf = pressBlue(color) / 255f
        val maxVal = maxOf(rf, maxOf(gf, bf))
        val minVal = minOf(rf, minOf(gf, bf))
        val delta = maxVal - minVal
        val hue = when {
            delta == 0f -> 0f
            maxVal == rf -> 60f * (((gf - bf) / delta) % 6f)
            maxVal == gf -> 60f * ((bf - rf) / delta + 2f)
            else -> 60f * ((rf - gf) / delta + 4f)
        }
        val saturation = if (maxVal == 0f) 0f else delta / maxVal
        pressHsvToArgb(pressAlpha(color), hue + turn, saturation, maxVal)
    }
    return if (white == 0f) turned else pressColorMix(turned, 0xffffffff.toInt(), white)
}
