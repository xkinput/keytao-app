package ink.rea.keytao_app

import kotlin.math.min

internal data class KeyRowStackMetrics(
    val barInset: Float,
    val startOffset: Float,
    val rowHeight: Float,
    val rowGap: Float,
)

internal data class KeyHorizontalPlacement(
    val left: Float,
    val right: Float,
)

internal data class KeyHitBox(
    val left: Float,
    val top: Float,
    val right: Float,
    val bottom: Float,
)

internal object KeytaoRowLayout {
    const val MIN_BAR_INSET_DP = 4f
    const val MIN_BAR_CONTROL_HEIGHT_DP = 30f
    const val MIN_KEY_HEIGHT_DP = 36f
    const val MIN_SHRUNK_GAP_DP = 2f

    fun barInset(
        barHeight: Float,
        verticalGap: Float,
        minInset: Float = MIN_BAR_INSET_DP,
        minControlHeight: Float = MIN_BAR_CONTROL_HEIGHT_DP,
        keyInsetY: Float = 0f,
    ): Float {
        val maxInset = ((barHeight - minControlHeight) / 2f).coerceAtLeast(0f)
        val floor = min(minInset, maxInset)
        val target = (verticalGap + keyInsetY.coerceAtLeast(0f))
        return target.coerceIn(floor, maxInset)
    }

    /**
     * Vertical stack for every non-scrolling key layer:
     * - Normal room: gap = G, inset = clamp(G + iy, 4, (bar - 30) / 2), start = max(0, G + iy - inset),
     *   rowHeight = (H - start - rows * G) / rows.
     * - Little room (rowHeight < minKeyHeight): shrink gap down to minShrunkGap (never growing
     *   a smaller configured gap), recompute inset and start from G', and share the room exactly
     *   so rows never overflow the keyboard.
     */
    fun computeRowStack(
        availableHeight: Float,
        rowCount: Int,
        barHeight: Float,
        verticalGap: Float,
        minKeyHeight: Float = MIN_KEY_HEIGHT_DP,
        minShrunkGap: Float = MIN_SHRUNK_GAP_DP,
        minBarInset: Float = MIN_BAR_INSET_DP,
        minBarControlHeight: Float = MIN_BAR_CONTROL_HEIGHT_DP,
        keyInsetY: Float = 0f,
    ): KeyRowStackMetrics {
        val rows = rowCount.coerceAtLeast(1)
        val height = availableHeight.coerceAtLeast(0f)
        val configuredGap = verticalGap.coerceAtLeast(0f)
        val safeKeyInsetY = keyInsetY.coerceAtLeast(0f)
        val initialInset = barInset(barHeight, configuredGap, minBarInset, minBarControlHeight, safeKeyInsetY)
        val initialStart = (configuredGap + safeKeyInsetY - initialInset).coerceAtLeast(0f)
        val initialRowHeight = (height - initialStart - rows * configuredGap) / rows
        val effectiveGap = if (initialRowHeight < minKeyHeight && configuredGap > minShrunkGap) {
            val shrunk = (height - rows * minKeyHeight) / rows
            shrunk.coerceIn(min(minShrunkGap, configuredGap), configuredGap)
        } else {
            configuredGap
        }
        val inset = barInset(barHeight, effectiveGap, minBarInset, minBarControlHeight, safeKeyInsetY)
        val start = (effectiveGap + safeKeyInsetY - inset).coerceAtLeast(0f)
        val rowHeight = ((height - start - rows * effectiveGap) / rows).coerceAtLeast(0f)
        return KeyRowStackMetrics(
            barInset = inset,
            startOffset = start,
            rowHeight = rowHeight,
            rowGap = effectiveGap,
        )
    }

    fun slotWeight(key: KeySpec, ignoreGaps: Boolean = false): Float =
        if (ignoreGaps) key.weight else key.slotWeight

    fun referenceUnitWidth(
        rows: List<List<KeySpec>>,
        viewWidth: Float,
        outerInset: Float,
        horizontalGap: Float,
        minUnitWidth: Float,
        defaultUnitWidth: Float,
        ignoreGaps: Boolean = false,
    ): Float {
        var activeLeadingSpans = mutableListOf<Pair<Float, Int>>()
        var bestUnitWidth = Float.POSITIVE_INFINITY
        var found = false
        for (row in rows) {
            val effectiveKeyCount = activeLeadingSpans.size + row.size
            if (effectiveKeyCount > 0) {
                val rowWeightSum = row.sumOf { slotWeight(it, ignoreGaps).toDouble() }.toFloat().coerceAtLeast(1f)
                val effectiveWeight = (
                    activeLeadingSpans.sumOf { it.first.toDouble() }.toFloat() + rowWeightSum
                ).coerceAtLeast(1f)
                val gapWidth = horizontalGap * (effectiveKeyCount - 1).coerceAtLeast(0)
                val availableWidth = (viewWidth - outerInset * 2f - gapWidth).coerceAtLeast(1f)
                val candidate = availableWidth / effectiveWeight
                if (candidate < bestUnitWidth) {
                    bestUnitWidth = candidate
                    found = true
                }
            }
            val nextLeadingSpans = row.takeWhile { it.rowSpan.coerceIn(1, 8) > 1 }
                .map { slotWeight(it, ignoreGaps) to (it.rowSpan.coerceIn(1, 8) - 1) }
            activeLeadingSpans = activeLeadingSpans.mapNotNull { (w, rem) ->
                if (rem - 1 > 0) w to (rem - 1) else null
            }.toMutableList()
            activeLeadingSpans.addAll(nextLeadingSpans)
        }
        if (!found) return defaultUnitWidth
        return bestUnitWidth.coerceAtLeast(minUnitWidth)
    }

    fun layoutRowHorizontally(
        row: List<KeySpec>,
        viewWidth: Float,
        maximumRowWidth: Float,
        referenceUnitWidth: Float,
        horizontalGap: Float,
        fillWidth: Boolean,
        leadingSpanWeights: List<Float> = emptyList(),
        ignoreGaps: Boolean = false,
    ): List<KeyHorizontalPlacement> {
        if (row.isEmpty()) return emptyList()
        val leadingWeight = leadingSpanWeights.sumOf { it.toDouble() }.toFloat()
        val rowWeightSum = row.sumOf { slotWeight(it, ignoreGaps).toDouble() }.toFloat().coerceAtLeast(1f)
        val totalWeight = (leadingWeight + rowWeightSum).coerceAtLeast(1f)
        val effectiveKeyCount = leadingSpanWeights.size + row.size
        val gapWidth = horizontalGap * (effectiveKeyCount - 1).coerceAtLeast(0)
        val rowWidth = if (fillWidth) {
            maximumRowWidth
        } else {
            (referenceUnitWidth * totalWeight + gapWidth).coerceAtMost(maximumRowWidth)
        }
        val unitWidth = ((rowWidth - gapWidth) / totalWeight).coerceAtLeast(1f)
        var x = (viewWidth - rowWidth) / 2f
        for (spanWeight in leadingSpanWeights) {
            x += unitWidth * spanWeight + horizontalGap
        }
        return row.map { key ->
            val gapLeft = if (ignoreGaps) 0f else key.gapLeft
            val placeWeight = slotWeight(key, ignoreGaps)
            val keyLeft = x + unitWidth * gapLeft
            val keyWidth = unitWidth * key.weight
            x += unitWidth * placeWeight + horizontalGap
            KeyHorizontalPlacement(keyLeft, keyLeft + keyWidth)
        }
    }

    fun findNearestKeyIndex(
        x: Float,
        y: Float,
        boxes: List<KeyHitBox>,
    ): Int? {
        var bestIndex = -1
        var bestDistanceSq = Float.POSITIVE_INFINITY
        for (index in boxes.indices) {
            val box = boxes[index]
            if (x >= box.left && x < box.right && y >= box.top && y < box.bottom) {
                return index
            }
            val dx = when {
                x < box.left -> box.left - x
                x > box.right -> x - box.right
                else -> 0f
            }
            val dy = when {
                y < box.top -> box.top - y
                y > box.bottom -> y - box.bottom
                else -> 0f
            }
            val distSq = dx * dx + dy * dy
            if (distSq < bestDistanceSq) {
                bestDistanceSq = distSq
                bestIndex = index
            }
        }
        return bestIndex.takeIf { it >= 0 }
    }
}
