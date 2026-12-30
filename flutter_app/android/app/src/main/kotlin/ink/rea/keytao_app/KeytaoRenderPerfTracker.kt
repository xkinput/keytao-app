package ink.rea.keytao_app

import kotlin.math.ceil
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min

/**
 * Pure-Kotlin state tracker for KeytaoKeyboardView's two hardware-composited static layers
 * (background and resting keys) and key cutout intersection math.
 *
 * Extracted from the View so JVM unit tests execute the exact invalidation and partial-redraw
 * logic without needing Android framework rendering.
 */
internal class KeytaoStaticLayerTracker {
    data class BackgroundSignature(
        val width: Int,
        val height: Int,
        val themeIdentity: Int,
        val layoutMode: KeyboardLayoutMode,
        val expanded: Boolean,
        val bottomInsetDp: Int,
        val imageIdentity: Int,
        val textureShaderIdentity: Int,
        val gradientShaderIdentity: Int,
    )

    data class RestingKeysSignature(
        val layoutIdentity: Int,
        val width: Int,
        val height: Int,
        val themeIdentity: Int,
        val isEnglishMode: Boolean,
        val shiftState: KeyboardShiftState,
        val temporaryEnglish: Boolean,
        val schemaName: String,
        val enterLabelOverride: String?,
        val chordComposer: Boolean,
        val keyHintVisible: Boolean,
        val mnemonicHintsEnabled: Boolean,
        val hintAlign: HintAlign,
        val bottomHintAlign: HintAlign,
        val voiceOffered: Boolean,
        val iconTypefaceIdentity: Int,
        val stackOffsetsVersion: Int,
        val accentPreviewColor: KeytaoColor?,
        val searchActive: Boolean,
        val searchEnglish: Boolean,
    )

    data class KeyBounds(val left: Float, val top: Float, val right: Float, val bottom: Float)

    data class CutoutPlan(
        val cutoutLeft: Float,
        val cutoutTop: Float,
        val cutoutRight: Float,
        val cutoutBottom: Float,
        val overlappingNeighbors: List<Int>,
    )

    private var lastBackgroundSig: BackgroundSignature? = null
    private var backgroundDirty: Boolean = true
    private var lastRestingKeysSig: RestingKeysSignature? = null
    private var restingKeysDirty: Boolean = true

    var backgroundRecordCount: Int = 0
        private set
    var restingKeysRecordCount: Int = 0
        private set

    fun invalidateBackground() {
        backgroundDirty = true
    }

    fun invalidateRestingKeys() {
        restingKeysDirty = true
    }

    fun invalidateAll() {
        backgroundDirty = true
        restingKeysDirty = true
    }

    /** Returns true if the background layer must be re-recorded for [signature]. */
    fun needsBackgroundRecord(signature: BackgroundSignature): Boolean {
        if (!backgroundDirty && lastBackgroundSig == signature) return false
        backgroundDirty = false
        lastBackgroundSig = signature
        backgroundRecordCount++
        return true
    }

    /** Returns true if the resting-keys layer must be re-recorded for [signature]. */
    fun needsRestingKeysRecord(signature: RestingKeysSignature): Boolean {
        if (!restingKeysDirty && lastRestingKeysSig == signature) return false
        restingKeysDirty = false
        lastRestingKeysSig = signature
        restingKeysRecordCount++
        return true
    }

    companion object {
        /**
         * Computes the resting visual cutout bounds for [activeIndex] and the non-cascading set of
         * resting neighbors whose visual bounds intersect that cutout.
         */
        fun computeCutout(
            keys: List<KeyBounds>,
            activeIndex: Int,
            activeSet: Set<Int>,
            insetX: Float,
            insetY: Float,
            blurPx: Float,
            shadowOffsetX: Float,
            shadowOffsetY: Float,
            highlightOffsetX: Float,
            highlightOffsetY: Float,
            neighborBlurPadPx: Float,
        ): CutoutPlan {
            val rect = keys[activeIndex]
            val blurPad = if (blurPx > 0f) blurPx * 2.2f else 0f
            val padL = blurPad + max(0f, -shadowOffsetX) + max(0f, -highlightOffsetX) + 1f
            val padT = blurPad + max(0f, -shadowOffsetY) + max(0f, -highlightOffsetY) + 1f
            val padR = blurPad + max(0f, shadowOffsetX) + max(0f, highlightOffsetX) + 1f
            val padB = blurPad + max(0f, shadowOffsetY) + max(0f, highlightOffsetY) + 1f
            val cLeft = floor(rect.left + insetX - padL)
            val cTop = floor(rect.top + insetY - padT)
            val cRight = ceil(rect.right - insetX + padR)
            val cBottom = ceil(rect.bottom - insetY + padB)
            val neighbors = mutableListOf<Int>()
            for (i in keys.indices) {
                if (i in activeSet) continue
                val r = keys[i]
                if (r.right + neighborBlurPadPx > cLeft && r.left - neighborBlurPadPx < cRight &&
                    r.bottom + neighborBlurPadPx > cTop && r.top - neighborBlurPadPx < cBottom
                ) {
                    neighbors.add(i)
                }
            }
            return CutoutPlan(cLeft, cTop, cRight, cBottom, neighbors)
        }
    }
}

/**
 * Pure-Kotlin bounded cache for fitted key main-label measurements.
 * Avoids repeated `Paint.measureText` loops on pressed/redrawn keys once layout metrics are settled.
 */
internal class KeytaoKeyLabelMeasureCache(private val maxEntries: Int = 256) {
    data class Key(
        val text: String,
        val widthQuarterPx: Int,
        val heightQuarterPx: Int,
        val desiredSizeQuarterPx: Int,
        val minSizeQuarterPx: Int,
        val maxWidthQuarterPx: Int,
        val typefaceIdentity: Int,
    )

    data class Fitted(val textSizePx: Float, val stepPx: Float)

    private val entries = HashMap<Key, Float>(64)

    fun getOrFit(
        text: String,
        widthPx: Float,
        heightPx: Float,
        initialSizePx: Float,
        minSizePx: Float,
        maxWidthPx: Float,
        stepPx: Float,
        typefaceIdentity: Int,
        measureText: (String, Float) -> Float,
    ): Float {
        val key = Key(
            text = text,
            widthQuarterPx = (widthPx * 4f).toInt(),
            heightQuarterPx = (heightPx * 4f).toInt(),
            desiredSizeQuarterPx = (initialSizePx * 4f).toInt(),
            minSizeQuarterPx = (minSizePx * 4f).toInt(),
            maxWidthQuarterPx = (maxWidthPx * 4f).toInt(),
            typefaceIdentity = typefaceIdentity,
        )
        entries[key]?.let { return it }
        var size = initialSizePx
        val safeStep = max(0.5f, stepPx)
        while (size > minSizePx && measureText(text, size) > maxWidthPx) {
            size -= safeStep
        }
        val result = max(minSizePx, min(initialSizePx, size))
        if (entries.size >= maxEntries) entries.clear()
        entries[key] = result
        return result
    }

    fun clear() {
        entries.clear()
    }
}
