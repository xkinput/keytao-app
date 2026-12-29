package ink.rea.keytao_app

import kotlin.math.abs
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
    val isRowSpan: Boolean = false,
) {
    fun contains(x: Float, y: Float): Boolean =
        x >= left && x < right && y >= top && y < bottom

    fun containsExpanded(x: Float, y: Float, slop: Float): Boolean =
        x >= left - slop && x < right + slop && y >= top - slop && y < bottom + slop
}

internal data class KeyTouchSurface(
    val left: Float,
    val top: Float,
    val right: Float,
    val bottom: Float,
) {
    fun contains(x: Float, y: Float): Boolean =
        right > left && bottom > top && x >= left && x < right && y >= top && y < bottom
}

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
        var activeTrailingSpans = mutableListOf<Pair<Float, Int>>()
        var bestUnitWidth = Float.POSITIVE_INFINITY
        var found = false
        for (row in rows) {
            val effectiveKeyCount = activeLeadingSpans.size + row.size + activeTrailingSpans.size
            if (effectiveKeyCount > 0) {
                val rowWeightSum = row.sumOf { slotWeight(it, ignoreGaps).toDouble() }.toFloat().coerceAtLeast(1f)
                val leadingWeight = activeLeadingSpans.sumOf { it.first.toDouble() }.toFloat()
                val trailingWeight = activeTrailingSpans.sumOf { it.first.toDouble() }.toFloat()
                val effectiveWeight = (leadingWeight + rowWeightSum + trailingWeight).coerceAtLeast(1f)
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
            val nextTrailingSpans = row.drop(nextLeadingSpans.size)
                .takeLastWhile { it.rowSpan.coerceIn(1, 8) > 1 }
                .map { slotWeight(it, ignoreGaps) to (it.rowSpan.coerceIn(1, 8) - 1) }
            activeLeadingSpans = activeLeadingSpans.mapNotNull { (w, rem) ->
                if (rem - 1 > 0) w to (rem - 1) else null
            }.toMutableList()
            activeLeadingSpans.addAll(nextLeadingSpans)
            activeTrailingSpans = activeTrailingSpans.mapNotNull { (w, rem) ->
                if (rem - 1 > 0) w to (rem - 1) else null
            }.toMutableList()
            activeTrailingSpans.addAll(nextTrailingSpans)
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
        trailingSpanWeights: List<Float> = emptyList(),
        ignoreGaps: Boolean = false,
    ): List<KeyHorizontalPlacement> {
        if (row.isEmpty()) return emptyList()
        val leadingWeight = leadingSpanWeights.sumOf { it.toDouble() }.toFloat()
        val trailingWeight = trailingSpanWeights.sumOf { it.toDouble() }.toFloat()
        val rowWeightSum = row.sumOf { slotWeight(it, ignoreGaps).toDouble() }.toFloat().coerceAtLeast(1f)
        val totalWeight = (leadingWeight + rowWeightSum + trailingWeight).coerceAtLeast(1f)
        val effectiveKeyCount = leadingSpanWeights.size + row.size + trailingSpanWeights.size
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
        surface: KeyTouchSurface,
    ): Int? {
        if (boxes.isEmpty() || !surface.contains(x, y)) return null
        for (index in boxes.indices) {
            if (boxes[index].contains(x, y)) return index
        }
        // If y falls inside a non-spanning row band, blanks (column gaps, outer margins,
        // gapLeft / gapRight) belong to the nearest key of that row (including row-spanning
        // keys covering that row) rather than jumping vertically to an adjacent row.
        var hasRowBand = false
        var minTop = Float.POSITIVE_INFINITY
        var maxBottom = Float.NEGATIVE_INFINITY
        for (index in boxes.indices) {
            val box = boxes[index]
            if (box.top < minTop) minTop = box.top
            if (box.bottom > maxBottom) maxBottom = box.bottom
            if (!box.isRowSpan && y >= box.top && y < box.bottom) {
                hasRowBand = true
            }
        }
        if (hasRowBand) {
            return nearestHorizontally(x, boxes) { box -> y >= box.top && y < box.bottom }
        }
        // Space above row 0 belongs to row 0; space below the last row belongs to the last row.
        if (y < minTop) {
            return nearestHorizontally(x, boxes) { box -> box.top <= minTop + 0.5f }
        }
        if (y >= maxBottom) {
            return nearestHorizontally(x, boxes) { box -> box.bottom >= maxBottom - 0.5f }
        }
        // In a row gap between rows, assign to the nearest key by Euclidean distance.
        var bestIndex = -1
        var bestDistanceSq = Float.POSITIVE_INFINITY
        var bestCenterDy = Float.POSITIVE_INFINITY
        var bestCenterDx = Float.POSITIVE_INFINITY
        for (index in boxes.indices) {
            val box = boxes[index]
            val dx = horizontalDistance(x, box)
            val dy = when {
                y < box.top -> box.top - y
                y > box.bottom -> y - box.bottom
                else -> 0f
            }
            val distSq = dx * dx + dy * dy
            val centerDy = abs(y - (box.top + box.bottom) * 0.5f)
            val centerDx = abs(x - (box.left + box.right) * 0.5f)
            if (
                distSq < bestDistanceSq - 0.001f ||
                (abs(distSq - bestDistanceSq) <= 0.001f && (
                    centerDy < bestCenterDy - 0.001f ||
                        (abs(centerDy - bestCenterDy) <= 0.001f && centerDx < bestCenterDx)
                    ))
            ) {
                bestDistanceSq = distSq
                bestCenterDy = centerDy
                bestCenterDx = centerDx
                bestIndex = index
            }
        }
        return bestIndex.takeIf { it >= 0 }
    }

    fun isInKeyTouchArea(
        keyIndex: Int,
        x: Float,
        y: Float,
        boxes: List<KeyHitBox>,
        surface: KeyTouchSurface,
        capSlopPx: Float = 0f,
    ): Boolean {
        if (!surface.contains(x, y)) return false
        val box = boxes.getOrNull(keyIndex) ?: return false
        if (capSlopPx > 0f) {
            if (box.containsExpanded(x, y, capSlopPx)) return true
        } else if (box.contains(x, y)) {
            return true
        }
        return findNearestKeyIndex(x, y, boxes, surface) == keyIndex
    }

    fun shouldAcceptKeyRelease(
        pressedKeyIndex: Int,
        x: Float,
        y: Float,
        downX: Float,
        downY: Float,
        originKeyWidthPx: Float,
        swipeDirection: SwipeDirection,
        composingSpace: Boolean,
        boxes: List<KeyHitBox>,
        surface: KeyTouchSurface,
        capSlopPx: Float,
        minVerticalSwipeHorizontalLimitPx: Float,
        horizontalSwipeEnabled: Boolean = false,
    ): Boolean {
        if (composingSpace) return true
        if (isInKeyTouchArea(pressedKeyIndex, x, y, boxes, surface, capSlopPx)) {
            return true
        }
        return when (swipeDirection) {
            SwipeDirection.LEFT, SwipeDirection.RIGHT -> true
            // A 4-way flick key never retargets across keys, so a short slip under the
            // swipe threshold stays a tap even past a key or keyboard edge.
            SwipeDirection.TAP -> horizontalSwipeEnabled
            SwipeDirection.UP, SwipeDirection.DOWN -> acceptsVerticalSwipeRelease(
                dxPx = x - downX,
                dyPx = y - downY,
                keyWidthPx = originKeyWidthPx,
                minHorizontalLimitPx = minVerticalSwipeHorizontalLimitPx,
            )
        }
    }

    fun alternateSelectionBounds(
        panelTop: Float,
        panelBottom: Float,
        keyBottom: Float,
        viewWidth: Float,
        keyboardBottom: Float,
        topPadPx: Float,
        bottomPadPx: Float,
    ): KeyTouchSurface {
        val top = (panelTop - topPadPx).coerceAtLeast(0f)
        val bottom = (maxOf(panelBottom, keyBottom) + bottomPadPx).coerceAtMost(keyboardBottom)
        return KeyTouchSurface(
            left = 0f,
            top = top,
            right = viewWidth.coerceAtLeast(0f),
            bottom = bottom.coerceAtLeast(top),
        )
    }

    private inline fun nearestHorizontally(
        x: Float,
        boxes: List<KeyHitBox>,
        predicate: (KeyHitBox) -> Boolean,
    ): Int? {
        var bestIndex = -1
        var bestDx = Float.POSITIVE_INFINITY
        var bestCenterDx = Float.POSITIVE_INFINITY
        for (index in boxes.indices) {
            val box = boxes[index]
            if (!predicate(box)) continue
            val dx = horizontalDistance(x, box)
            val centerDx = abs(x - (box.left + box.right) * 0.5f)
            if (dx < bestDx - 0.001f || (abs(dx - bestDx) <= 0.001f && centerDx < bestCenterDx)) {
                bestDx = dx
                bestCenterDx = centerDx
                bestIndex = index
            }
        }
        return bestIndex.takeIf { it >= 0 }
    }

    private fun horizontalDistance(x: Float, box: KeyHitBox): Float = when {
        x < box.left -> box.left - x
        x > box.right -> x - box.right
        else -> 0f
    }
}
