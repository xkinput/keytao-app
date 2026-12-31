package ink.rea.keytao_app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class KeytaoRowLayoutTest {
    @Test
    fun `row stack fits heights 160 to 420 across 3, 4 and 5 rows with gaps 0, 6 and 20`() {
        val barHeight = 50f
        val heights = listOf(160f, 238f, 280f, 340f, 420f)
        val rowCounts = listOf(3, 4, 5)
        val gaps = listOf(0f, 6f, 20f)

        for (height in heights) {
            for (rows in rowCounts) {
                for (gap in gaps) {
                    val m = KeytaoRowLayout.computeRowStack(
                        availableHeight = height,
                        rowCount = rows,
                        barHeight = barHeight,
                        verticalGap = gap,
                    )
                    val sum = m.startOffset + rows * m.rowHeight + rows * m.rowGap
                    assertEquals(
                        "sum must fit height=$height rows=$rows gap=$gap",
                        height,
                        sum,
                        0.001f,
                    )
                    assertTrue(
                        "rowHeight must be positive for height=$height rows=$rows gap=$gap",
                        m.rowHeight > 0f,
                    )
                    // Gap below bar control equals rowGap whenever rowGap >= minBarInset (4 dp).
                    val spaceBelowBar = m.barInset + m.startOffset
                    if (m.rowGap >= KeytaoRowLayout.MIN_BAR_INSET_DP) {
                        assertEquals(
                            "bar-to-first-row space must equal row gap for height=$height rows=$rows gap=$gap",
                            m.rowGap,
                            spaceBelowBar,
                            0.001f,
                        )
                    } else {
                        assertEquals(KeytaoRowLayout.MIN_BAR_INSET_DP, m.barInset, 0.001f)
                        assertEquals(0f, m.startOffset, 0.001f)
                    }
                    // Bar control height is bar - 2 * inset and at least 30 dp.
                    val controlHeight = barHeight - 2f * m.barInset
                    assertTrue(controlHeight >= KeytaoRowLayout.MIN_BAR_CONTROL_HEIGHT_DP - 0.001f)
                }
            }
        }
    }

    @Test
    fun `little room examples shrink gap first down to 2 then share remaining room`() {
        val h160r4 = KeytaoRowLayout.computeRowStack(160f, 4, barHeight = 50f, verticalGap = 6f)
        assertEquals(4f, h160r4.rowGap, 0.001f)
        assertEquals(4f, h160r4.barInset, 0.001f)
        assertEquals(0f, h160r4.startOffset, 0.001f)
        assertEquals(36f, h160r4.rowHeight, 0.001f)

        val h160r5 = KeytaoRowLayout.computeRowStack(160f, 5, barHeight = 50f, verticalGap = 6f)
        assertEquals(2f, h160r5.rowGap, 0.001f)
        assertEquals(4f, h160r5.barInset, 0.001f)
        assertEquals(0f, h160r5.startOffset, 0.001f)
        assertEquals(30f, h160r5.rowHeight, 0.001f)

        val h238r5g20 = KeytaoRowLayout.computeRowStack(238f, 5, barHeight = 50f, verticalGap = 20f)
        assertEquals(11.6f, h238r5g20.rowGap, 0.01f)
        assertEquals(10f, h238r5g20.barInset, 0.001f)
        assertEquals(1.6f, h238r5g20.startOffset, 0.01f)
        assertEquals(35.68f, h238r5g20.rowHeight, 0.02f)

        // Default gap 6 at tall height grows rowHeight without upper cap.
        val h420r4 = KeytaoRowLayout.computeRowStack(420f, 4, barHeight = 50f, verticalGap = 6f)
        assertEquals(6f, h420r4.rowGap, 0.001f)
        assertEquals(0f, h420r4.startOffset, 0.001f)
        assertEquals(99f, h420r4.rowHeight, 0.001f)
    }

    @Test
    fun `blank of 1 in middle of 9-key row matches 10-key row width and keeps key width`() {
        val tenRow = (1..10).map { KeySpec(label = "k$it", value = "k$it") }
        val nineWithBlank = (1..9).map { idx ->
            KeySpec(
                label = "a$idx",
                value = "a$idx",
                gapRight = if (idx == 5) 1f else 0f,
            )
        }
        val rows = listOf(tenRow, nineWithBlank)

        // With horizontalGap = 0, both rows have identical total width and identical key widths.
        val viewWidth = 390f
        val outerInset = 6f
        val maxWidth = viewWidth - outerInset * 2f
        val refZero = KeytaoRowLayout.referenceUnitWidth(rows, viewWidth, outerInset, 0f, 24f, 32f)
        val tenZero = KeytaoRowLayout.layoutRowHorizontally(tenRow, viewWidth, maxWidth, refZero, 0f, fillWidth = true)
        val nineZero = KeytaoRowLayout.layoutRowHorizontally(nineWithBlank, viewWidth, maxWidth, refZero, 0f, fillWidth = false)
        assertEquals(tenZero.last().right - tenZero.first().left, nineZero.last().right - nineZero.first().left, 0.01f)
        assertEquals(tenZero[0].right - tenZero[0].left, nineZero[0].right - nineZero[0].left, 0.01f)
        assertEquals(refZero, nineZero[5].left - nineZero[4].right, 0.01f)

        // With horizontalGap = 4, 9-key row keeps exact 10-key width per key and adds a 1-key blank in the middle.
        val hg = 4f
        val ref = KeytaoRowLayout.referenceUnitWidth(rows, viewWidth, outerInset, hg, 24f, 32f)
        val ten = KeytaoRowLayout.layoutRowHorizontally(tenRow, viewWidth, maxWidth, ref, hg, fillWidth = true)
        val nine = KeytaoRowLayout.layoutRowHorizontally(nineWithBlank, viewWidth, maxWidth, ref, hg, fillWidth = false)
        val tenKeyWidth = ten[0].right - ten[0].left
        for (placement in nine) {
            assertEquals(tenKeyWidth, placement.right - placement.left, 0.01f)
        }
        assertEquals(maxWidth - hg, nine.last().right - nine.first().left, 0.01f)
        assertEquals(tenKeyWidth + hg, nine[5].left - nine[4].right, 0.01f)
    }

    @Test
    fun `touch inside blank routes to nearer key`() {
        val boxes = listOf(
            KeyHitBox(0f, 0f, 30f, 40f),
            KeyHitBox(70f, 0f, 100f, 40f),
        )
        val surface = KeyTouchSurface(0f, 0f, 100f, 40f)
        assertEquals(0, KeytaoRowLayout.findNearestKeyIndex(15f, 20f, boxes, surface))
        assertEquals(0, KeytaoRowLayout.findNearestKeyIndex(45f, 20f, boxes, surface))
        assertEquals(1, KeytaoRowLayout.findNearestKeyIndex(55f, 20f, boxes, surface))
        assertEquals(1, KeytaoRowLayout.findNearestKeyIndex(85f, 20f, boxes, surface))
    }

    @Test
    fun `gapLeft blank belongs to nearest key of its row and space above row 0 belongs to row 0`() {
        // Row 0: keys at x=0..40 and x=46..86, y=10..50 (startOffset=10 above row 0)
        // Row 1: wide gapLeft=2 (x=0..80 blank), key at x=80..120, y=56..96
        val boxes = listOf(
            KeyHitBox(0f, 10f, 40f, 50f),
            KeyHitBox(46f, 10f, 86f, 50f),
            KeyHitBox(80f, 56f, 120f, 96f),
        )
        val surface = KeyTouchSurface(0f, 0f, 120f, 100f)
        // Tap inside row 1's gapLeft blank directly below row 0's first key: must hit row 1's key (index 2).
        assertEquals(2, KeytaoRowLayout.findNearestKeyIndex(20f, 76f, boxes, surface))
        // Tap above row 0 (y=4 < row0.top=10) directly above row 1's rightmost key: must hit row 0 (index 1).
        assertEquals(1, KeytaoRowLayout.findNearestKeyIndex(110f, 4f, boxes, surface))
    }

    @Test
    fun `rowSpan key shares row band without stealing row gap between normal keys`() {
        // Row 0: [7] (0..40, 0..40), [8] (46..86, 0..40), [Enter] spanning row 0..1 (92..132, 0..86)
        // Row 1: [4] (0..40, 46..86), [5] (46..86, 46..86)
        val boxes = listOf(
            KeyHitBox(0f, 0f, 40f, 40f),
            KeyHitBox(46f, 0f, 86f, 40f),
            KeyHitBox(92f, 0f, 132f, 86f, isRowSpan = true),
            KeyHitBox(0f, 46f, 40f, 86f),
            KeyHitBox(46f, 46f, 86f, 86f),
        )
        val surface = KeyTouchSurface(0f, 0f, 132f, 86f)
        // Row gap between [7] and [4] at x=20, y=42: must stay with [7] (not jump to spanning Enter).
        assertEquals(0, KeytaoRowLayout.findNearestKeyIndex(20f, 42f, boxes, surface))
        assertEquals(3, KeytaoRowLayout.findNearestKeyIndex(20f, 44f, boxes, surface))
        // Column gap between [5] and spanning [Enter] splits evenly.
        assertEquals(4, KeytaoRowLayout.findNearestKeyIndex(88f, 66f, boxes, surface))
        assertEquals(2, KeytaoRowLayout.findNearestKeyIndex(90f, 66f, boxes, surface))
    }

    @Test
    fun `release and hold stay accepted inside touch area and cap slop, and cancel when slid away`() {
        // Drawn keyboard surface x=0..106, y=50..200; outer margin 10px on left and right.
        val boxes = listOf(
            KeyHitBox(10f, 60f, 50f, 100f),   // 0: key '1'
            KeyHitBox(56f, 60f, 96f, 100f),   // 1: key '2'
            KeyHitBox(10f, 106f, 50f, 146f),  // 2: key '4'
            KeyHitBox(56f, 106f, 96f, 146f),  // 3: key '5'
        )
        val surface = KeyTouchSurface(0f, 50f, 106f, 200f)
        val capSlop = 8f

        // Tap in exact column gap between '1' and '2' (x=52, y=80) snaps to '1' and accepts release + hold.
        val colGapKey = KeytaoRowLayout.findNearestKeyIndex(52f, 80f, boxes, surface)!!
        assertEquals(0, colGapKey)
        assertTrue(KeytaoRowLayout.isInKeyTouchArea(colGapKey, 52.5f, 80f, boxes, surface, 0f))
        assertTrue(
            KeytaoRowLayout.shouldAcceptKeyRelease(
                pressedKeyIndex = colGapKey, x = 52f, y = 80f, downX = 52f, downY = 80f,
                originKeyWidthPx = 40f, swipeDirection = SwipeDirection.TAP, composingSpace = false,
                boxes = boxes, surface = surface,
                capSlopPx = capSlop, minVerticalSwipeHorizontalLimitPx = 16f,
            ),
        )

        // Tap in row gap between '1' and '4' (x=30, y=102) snaps to '1' and accepts release.
        val rowGapKey = KeytaoRowLayout.findNearestKeyIndex(30f, 102f, boxes, surface)!!
        assertEquals(0, rowGapKey)
        assertTrue(
            KeytaoRowLayout.shouldAcceptKeyRelease(
                pressedKeyIndex = rowGapKey, x = 30f, y = 102f, downX = 30f, downY = 102f,
                originKeyWidthPx = 40f, swipeDirection = SwipeDirection.TAP, composingSpace = false,
                boxes = boxes, surface = surface,
                capSlopPx = capSlop, minVerticalSwipeHorizontalLimitPx = 16f,
            ),
        )

        // Tap above row 0 (x=30, y=54) snaps to '1' and accepts release + hold.
        val aboveRow0Key = KeytaoRowLayout.findNearestKeyIndex(30f, 54f, boxes, surface)!!
        assertEquals(0, aboveRow0Key)
        assertTrue(KeytaoRowLayout.isInKeyTouchArea(aboveRow0Key, 30f, 55f, boxes, surface, 0f))
        assertTrue(
            KeytaoRowLayout.shouldAcceptKeyRelease(
                pressedKeyIndex = aboveRow0Key, x = 30f, y = 54f, downX = 30f, downY = 54f,
                originKeyWidthPx = 40f, swipeDirection = SwipeDirection.TAP, composingSpace = false,
                boxes = boxes, surface = surface,
                capSlopPx = capSlop, minVerticalSwipeHorizontalLimitPx = 16f,
            ),
        )

        // Outer keys own the outer margin strips up to the edges of the view (0 and width - eps).
        assertEquals(0, KeytaoRowLayout.findNearestKeyIndex(0f, 80f, boxes, surface))
        assertEquals(1, KeytaoRowLayout.findNearestKeyIndex(105.9f, 80f, boxes, surface))
        assertTrue(KeytaoRowLayout.isInKeyTouchArea(0, 0f, 80f, boxes, surface, capSlop))
        assertTrue(KeytaoRowLayout.isInKeyTouchArea(1, 105.9f, 80f, boxes, surface, capSlop))

        // Tap on '1' and drift within cap slop (x=57, y=80: inside '2' by 1px, within 8px of '1') -> accepted.
        assertTrue(
            KeytaoRowLayout.shouldAcceptKeyRelease(
                pressedKeyIndex = 0, x = 57f, y = 80f, downX = 48f, downY = 80f,
                originKeyWidthPx = 40f, swipeDirection = SwipeDirection.TAP, composingSpace = false,
                boxes = boxes, surface = surface,
                capSlopPx = capSlop, minVerticalSwipeHorizontalLimitPx = 16f,
            ),
        )

        // Tap on '1' and slide far away onto '2' (x=80, y=80) without retargeting -> cancelled!
        assertFalse(
            KeytaoRowLayout.shouldAcceptKeyRelease(
                pressedKeyIndex = 0, x = 80f, y = 80f, downX = 30f, downY = 80f,
                originKeyWidthPx = 40f, swipeDirection = SwipeDirection.TAP, composingSpace = false,
                boxes = boxes, surface = surface,
                capSlopPx = capSlop, minVerticalSwipeHorizontalLimitPx = 16f,
            ),
        )
        // Hold move onto '2' (x=80, y=80) cancels long press / repeat.
        assertFalse(KeytaoRowLayout.isInKeyTouchArea(0, 80f, 80f, boxes, surface, 0f))

        // Outside all four sides of the drawn keyboard: no key, hold/repeat stops, release cancels
        // even with cap slop or Backspace hold tolerance (14dp > outer margin).
        val backspaceHoldTol = 14f
        val outsidePoints = listOf(
            Triple(0, -1f, 80f),       // left of view
            Triple(1, 106f, 80f),      // right edge (exclusive)
            Triple(1, 200f, 80f),      // far right (floating/one-handed slide-off)
            Triple(0, 30f, 49.5f),     // above surfaceTop
            Triple(2, 30f, 200f),      // below surfaceBottom (exclusive)
            Triple(3, 80f, 220f),      // far below drawn keyboard
        )
        for ((keyIndex, ox, oy) in outsidePoints) {
            assertNull("outside ($ox,$oy) must return null key", KeytaoRowLayout.findNearestKeyIndex(ox, oy, boxes, surface))
            assertFalse(
                "outside ($ox,$oy) must stop long press / repeat even with hold tolerance",
                KeytaoRowLayout.isInKeyTouchArea(keyIndex, ox, oy, boxes, surface, backspaceHoldTol),
            )
            assertFalse(
                "outside ($ox,$oy) must cancel tap release",
                KeytaoRowLayout.shouldAcceptKeyRelease(
                    pressedKeyIndex = keyIndex, x = ox, y = oy, downX = 30f, downY = 80f,
                    originKeyWidthPx = 40f, swipeDirection = SwipeDirection.TAP, composingSpace = false,
                    boxes = boxes, surface = surface,
                    capSlopPx = capSlop, minVerticalSwipeHorizontalLimitPx = 16f,
                ),
            )
        }

        // Slide out off right edge then slide back into key '2': outside cancels, back in accepts.
        assertFalse(KeytaoRowLayout.isInKeyTouchArea(1, 140f, 80f, boxes, surface, capSlop))
        assertTrue(KeytaoRowLayout.isInKeyTouchArea(1, 76f, 80f, boxes, surface, capSlop))
        assertTrue(
            KeytaoRowLayout.shouldAcceptKeyRelease(
                pressedKeyIndex = 1, x = 76f, y = 80f, downX = 76f, downY = 80f,
                originKeyWidthPx = 40f, swipeDirection = SwipeDirection.TAP, composingSpace = false,
                boxes = boxes, surface = surface,
                capSlopPx = capSlop, minVerticalSwipeHorizontalLimitPx = 16f,
            ),
        )
    }

    @Test
    fun `alternatives popup, page tabs, and bottom row never hit outside the drawn keyboard`() {
        val viewWidth = 320f
        val keyboardBottom = 260f

        // 1. Popup of alternatives: selection band clamped to [0, viewWidth) x [0, keyboardBottom).
        val altBounds = KeytaoRowLayout.alternateSelectionBounds(
            panelTop = 40f,
            panelBottom = 84f,
            keyBottom = 250f,
            viewWidth = viewWidth,
            keyboardBottom = keyboardBottom,
            topPadPx = 56f,
            bottomPadPx = 88f,
        )
        assertEquals(0f, altBounds.left, 0.001f)
        assertEquals(0f, altBounds.top, 0.001f)
        assertEquals(viewWidth, altBounds.right, 0.001f)
        assertEquals(keyboardBottom, altBounds.bottom, 0.001f)
        val tracker = AlternateSelectionTracker(startX = 120f, movementThreshold = 8f)
        // Inside selects cleanly; outside all 4 sides returns null; sliding back inside restores selection.
        assertEquals(0, tracker.selectedIndex(120f, altBounds.contains(120f, 60f), panelLeft = 80f, itemWidth = 40f, itemCount = 3))
        assertNull(tracker.selectedIndex(-1f, altBounds.contains(-1f, 60f), panelLeft = 80f, itemWidth = 40f, itemCount = 3))
        assertNull(tracker.selectedIndex(viewWidth, altBounds.contains(viewWidth, 60f), panelLeft = 80f, itemWidth = 40f, itemCount = 3))
        assertNull(tracker.selectedIndex(120f, altBounds.contains(120f, -1f), panelLeft = 80f, itemWidth = 40f, itemCount = 3))
        assertNull(tracker.selectedIndex(120f, altBounds.contains(120f, keyboardBottom), panelLeft = 80f, itemWidth = 40f, itemCount = 3))
        assertEquals(2, tracker.selectedIndex(180f, altBounds.contains(180f, 60f), panelLeft = 80f, itemWidth = 40f, itemCount = 3))

        // 2. Page tabs zone: outer tabs/actions own up to 0 and viewWidth, outside all 4 sides returns null.
        val tabBoxes = listOf(
            KeyHitBox(6f, 6f, 44f, 44f),
            KeyHitBox(48f, 6f, 120f, 44f),
            KeyHitBox(276f, 6f, 314f, 44f),
        )
        val tabSurface = KeyTouchSurface(0f, 0f, viewWidth, 50f)
        assertEquals(0, KeytaoRowLayout.findNearestKeyIndex(0f, 25f, tabBoxes, tabSurface))
        assertEquals(2, KeytaoRowLayout.findNearestKeyIndex(viewWidth - 0.5f, 25f, tabBoxes, tabSurface))
        assertNull(KeytaoRowLayout.findNearestKeyIndex(-1f, 25f, tabBoxes, tabSurface))
        assertNull(KeytaoRowLayout.findNearestKeyIndex(viewWidth, 25f, tabBoxes, tabSurface))
        assertNull(KeytaoRowLayout.findNearestKeyIndex(25f, -1f, tabBoxes, tabSurface))
        assertNull(KeytaoRowLayout.findNearestKeyIndex(25f, 50f, tabBoxes, tabSurface))

        // 3. Bottom row zone (footer): outer keys own up to view edges; outside all 4 sides returns null & stops Backspace repeat.
        val footerBoxes = listOf(
            KeyHitBox(6f, 210f, 54f, 254f),   // ABC
            KeyHitBox(220f, 210f, 264f, 254f), // Backspace
            KeyHitBox(268f, 210f, 314f, 254f), // Enter
        )
        val footerSurface = KeyTouchSurface(0f, 204f, viewWidth, keyboardBottom)
        assertEquals(0, KeytaoRowLayout.findNearestKeyIndex(0f, 230f, footerBoxes, footerSurface))
        assertEquals(2, KeytaoRowLayout.findNearestKeyIndex(viewWidth - 0.5f, 230f, footerBoxes, footerSurface))
        assertNull(KeytaoRowLayout.findNearestKeyIndex(-1f, 230f, footerBoxes, footerSurface))
        assertNull(KeytaoRowLayout.findNearestKeyIndex(viewWidth, 230f, footerBoxes, footerSurface))
        assertNull(KeytaoRowLayout.findNearestKeyIndex(240f, 203f, footerBoxes, footerSurface))
        assertNull(KeytaoRowLayout.findNearestKeyIndex(240f, keyboardBottom, footerBoxes, footerSurface))
        assertFalse(KeytaoRowLayout.isInKeyTouchArea(1, 240f, keyboardBottom, footerBoxes, footerSurface, capSlopPx = 14f))
        assertFalse(KeytaoRowLayout.isInKeyTouchArea(2, viewWidth + 10f, 230f, footerBoxes, footerSurface, capSlopPx = 14f))
    }

    @Test
    fun `language toggle uses alphabet icons, respects own custom labels, and keeps screen reader hints`() {
        val defaultModeKey = KeySpec(label = "中", value = "", action = KeyCommand(KeyCommandTypes.MODE))
        val blankModeKey = KeySpec(label = "", value = "", action = KeyCommand(KeyCommandTypes.MODE))
        val chineseValueModeKey = KeySpec(label = "", value = "", action = KeyCommand(KeyCommandTypes.MODE, "chinese"))
        val englishValueModeKey = KeySpec(label = "", value = "", action = KeyCommand(KeyCommandTypes.MODE, "english"))
        val asciiValueModeKey = KeySpec(label = "", value = "", action = KeyCommand(KeyCommandTypes.MODE, "ascii"))
        val customLabelModeKey = KeySpec(label = "切换", value = "", action = KeyCommand(KeyCommandTypes.MODE))
        val forcedLabelModeKey = KeySpec(label = "中", value = "", icon = "label", action = KeyCommand(KeyCommandTypes.MODE))

        assertEquals("\uf8c5", KeytaoKeyboardView.modeKeyIconGlyph(defaultModeKey, defaultModeKey.action, english = false))
        assertEquals("\uf1e1", KeytaoKeyboardView.modeKeyIconGlyph(defaultModeKey, defaultModeKey.action, english = true))
        assertEquals("\uf8c5", KeytaoKeyboardView.modeKeyIconGlyph(blankModeKey, blankModeKey.action, english = false))
        assertEquals("\uf1e1", KeytaoKeyboardView.modeKeyIconGlyph(blankModeKey, blankModeKey.action, english = true))
        // Fixed chinese/english/ascii mode keys always show their value's icon regardless of current state.
        assertEquals("\uf8c5", KeytaoKeyboardView.modeKeyIconGlyph(chineseValueModeKey, chineseValueModeKey.action, english = true))
        assertEquals("\uf1e1", KeytaoKeyboardView.modeKeyIconGlyph(englishValueModeKey, englishValueModeKey.action, english = false))
        assertEquals("\uf1e1", KeytaoKeyboardView.modeKeyIconGlyph(asciiValueModeKey, asciiValueModeKey.action, english = false))
        assertEquals(null, KeytaoKeyboardView.modeKeyIconGlyph(customLabelModeKey, customLabelModeKey.action, english = false))
        assertEquals(null, KeytaoKeyboardView.modeKeyIconGlyph(forcedLabelModeKey, forcedLabelModeKey.action, english = false))

        assertEquals("中文", KeytaoKeyboardView.languageModeAccessibilityLabel(english = false))
        assertEquals("英文", KeytaoKeyboardView.languageModeAccessibilityLabel(english = true))
        assertEquals("点按切换到英文", KeytaoKeyboardView.languageModeAccessibilityHint(english = false))
        assertEquals("点按切换到中文", KeytaoKeyboardView.languageModeAccessibilityHint(english = true))
    }

    @Test
    fun `visible gap below bar matches row gap within 1dp with vertical key inset`() {
        val barHeight = 50f
        for (iy in listOf(1.5f, 2.5f)) {
            for (g in listOf(6f, 20f)) {
                for (rows in listOf(4, 5)) {
                    for (height in listOf(160f, 238f, 340f)) {
                        val m = KeytaoRowLayout.computeRowStack(
                            availableHeight = height,
                            rowCount = rows,
                            barHeight = barHeight,
                            verticalGap = g,
                            keyInsetY = iy,
                        )
                        val visibleBarToRow0 = m.barInset + m.startOffset + iy
                        val visibleRowToRow = m.rowGap + 2f * iy
                        val diff = kotlin.math.abs(visibleBarToRow0 - visibleRowToRow)
                        assertTrue(
                            "iy=$iy G=$g rows=$rows H=$height: bar->row0=$visibleBarToRow0 vs row->row=$visibleRowToRow (diff=$diff)",
                            diff <= 1.0f + 0.001f,
                        )
                        val total = m.startOffset + rows * m.rowHeight + rows * m.rowGap
                        assertEquals("sum fits exactly (iy=$iy G=$g rows=$rows H=$height)", height, total, 0.05f)
                    }
                }
            }
        }
        // Assert barInset and startOffset individually with theme vertical key insets
        // so dropping keyInsetY from barInset cannot be masked by startOffset.
        val androidDefault = KeytaoRowLayout.computeRowStack(
            availableHeight = 238f, rowCount = 4, barHeight = 50f, verticalGap = 6f, keyInsetY = 1.5f,
        )
        assertEquals(7.5f, androidDefault.barInset, 0.001f)
        assertEquals(0f, androidDefault.startOffset, 0.001f)

        val iosDefault = KeytaoRowLayout.computeRowStack(
            availableHeight = 238f, rowCount = 4, barHeight = 50f, verticalGap = 6f, keyInsetY = 2.5f,
        )
        assertEquals(8.5f, iosDefault.barInset, 0.001f)
        assertEquals(0f, iosDefault.startOffset, 0.001f)

        val androidLargeGap = KeytaoRowLayout.computeRowStack(
            availableHeight = 340f, rowCount = 4, barHeight = 50f, verticalGap = 20f, keyInsetY = 1.5f,
        )
        assertEquals(10f, androidLargeGap.barInset, 0.001f)
        assertEquals(11.5f, androidLargeGap.startOffset, 0.001f)
    }

    @Test
    fun `text or boolean gapLeft and gapRight drop only the bad field without dropping key or layout`() {
        val json = """
            {
              "rows": [[
                {"label": "a", "value": "a", "gapLeft": "bad", "gapRight": true},
                {"label": "b", "value": "b", "gapLeft": false, "gapRight": "1.2"},
                {"label": "c", "value": "c", "gapLeft": 0.5, "gapRight": 1.2}
              ]]
            }
        """.trimIndent()
        val parsed = KeytaoAndroidImeConfig.parseKeyboardJsonForTest(json)
        assertEquals(3, parsed.size)
        assertEquals(0f, parsed[0].gapLeft, 0.001f)
        assertEquals(0f, parsed[0].gapRight, 0.001f)
        assertEquals(0f, parsed[1].gapLeft, 0.001f)
        assertEquals(0f, parsed[1].gapRight, 0.001f)
        assertEquals(0.5f, parsed[2].gapLeft, 0.001f)
        assertEquals(1.2f, parsed[2].gapRight, 0.001f)
    }

    @Test
    fun `updateConfig detects customRows symbol layer edits and unused keyboardMaxKeyHeight is removed`() {
        val viewSource = java.io.File("src/main/kotlin/ink/rea/keytao_app/KeytaoKeyboardView.kt").readText()
        assertTrue(
            "unused keyboardMaxKeyHeight() helper must be removed",
            !viewSource.contains("fun keyboardMaxKeyHeight("),
        )
        val updateConfigBody = viewSource.substringAfter("fun updateConfig(")
            .substringBefore("fun currentConfig(")
        assertTrue(
            "updateConfig must detect changes in customRows symbol layers under the same keyboardId",
            updateConfigBody.contains("symbolLayersEqual"),
        )
        val base = KeytaoAndroidImeConfig.parse("{}")
        val same = base.copy()
        assertTrue(base.symbolLayersEqual(same))
        val editedMath = base.copy(
            customRows = base.customRows + ("symbols_math" to listOf(listOf(KeySpec(label = "∞", value = "∞")))),
        )
        assertTrue("editing customRows symbol layer under same keyboardId must be detected", !base.symbolLayersEqual(editedMath))
    }

    @Test
    fun `trailing rowSpan reserves right column so subsequent rows align without overlap`() {
        val row0 = listOf(
            KeySpec("123", "", weight = 0.70f),
            KeySpec("あ", "a", weight = 1.0f),
            KeySpec("か", "f", weight = 1.0f),
            KeySpec("さ", "l", weight = 1.0f),
            KeySpec("⌫", "", weight = 0.72f),
        )
        val row1 = listOf(
            KeySpec("符", "", weight = 0.70f),
            KeySpec("た", "q", weight = 1.0f),
            KeySpec("な", "v", weight = 1.0f),
            KeySpec("は", "A", weight = 1.0f),
            KeySpec("空白", " ", weight = 0.72f),
        )
        val row2 = listOf(
            KeySpec("英", "", weight = 0.70f),
            KeySpec("ま", "F", weight = 1.0f),
            KeySpec("や", "K", weight = 1.0f),
            KeySpec("ら", "N", weight = 1.0f),
            KeySpec("↵", "\n", weight = 0.72f, rowSpan = 2),
        )
        val row3 = listOf(
            KeySpec("☺", "", weight = 0.70f),
            KeySpec("゛゜小", "X", weight = 1.0f),
            KeySpec("わ", "S", weight = 1.0f),
            KeySpec("、", "、", weight = 1.0f),
        )
        val rows = listOf(row0, row1, row2, row3)
        val viewWidth = 390f
        val outerInset = 6f
        val gap = 4f
        val maxWidth = viewWidth - outerInset * 2f
        val refUnit = KeytaoRowLayout.referenceUnitWidth(rows, viewWidth, outerInset, gap, 24f, 32f)

        val p2 = KeytaoRowLayout.layoutRowHorizontally(row2, viewWidth, maxWidth, refUnit, gap, fillWidth = true)
        val p3 = KeytaoRowLayout.layoutRowHorizontally(
            row = row3,
            viewWidth = viewWidth,
            maximumRowWidth = maxWidth,
            referenceUnitWidth = refUnit,
            horizontalGap = gap,
            fillWidth = true,
            trailingSpanWeights = listOf(0.72f),
        )
        assertEquals(5, p2.size)
        assertEquals(4, p3.size)
        for (col in 0 until 4) {
            assertEquals("col $col left", p2[col].left, p3[col].left, 0.01f)
            assertEquals("col $col right", p2[col].right, p3[col].right, 0.01f)
        }
        assertTrue("row 3 rightmost key must stay left of spanning Enter", p3[3].right + gap <= p2[4].left + 0.01f)
    }

    @Test
    fun `short slip on four-way flick key stays a tap across key and keyboard borders while plain keys cancel`() {
        val boxes = listOf(
            KeyHitBox(10f, 54f, 60f, 100f),  // 0: あ (row 0)
            KeyHitBox(64f, 54f, 114f, 100f), // 1: か (row 0)
            KeyHitBox(10f, 106f, 60f, 152f), // 2: わ (bottom row)
        )
        val surface = KeyTouchSurface(0f, 50f, 124f, 156f)
        val threshold = 24f
        val capSlop = 8f

        // 1. Short slip right by 14dp across key border onto か (past 8dp capSlop, under 24dp threshold).
        val slipRightDir = swipeDirection(14f, 0f, threshold, horizontalEnabled = true)
        assertEquals(SwipeDirection.TAP, slipRightDir)
        assertTrue(
            KeytaoRowLayout.shouldAcceptKeyRelease(
                pressedKeyIndex = 0, x = 72f, y = 76f, downX = 58f, downY = 76f,
                originKeyWidthPx = 50f, swipeDirection = slipRightDir, composingSpace = false,
                boxes = boxes, surface = surface, capSlopPx = capSlop,
                minVerticalSwipeHorizontalLimitPx = 16f, horizontalSwipeEnabled = true,
            ),
        )
        assertFalse(
            KeytaoRowLayout.shouldAcceptKeyRelease(
                pressedKeyIndex = 0, x = 72f, y = 76f, downX = 58f, downY = 76f,
                originKeyWidthPx = 50f, swipeDirection = slipRightDir, composingSpace = false,
                boxes = boxes, surface = surface, capSlopPx = capSlop,
                minVerticalSwipeHorizontalLimitPx = 16f, horizontalSwipeEnabled = false,
            ),
        )

        // 2. Short slip 4dp above top keyboard border or 4dp below bottom keyboard border.
        val slipUpEdge = swipeDirection(0f, -8f, threshold, horizontalEnabled = true)
        assertEquals(SwipeDirection.TAP, slipUpEdge)
        assertTrue(
            KeytaoRowLayout.shouldAcceptKeyRelease(
                pressedKeyIndex = 0, x = 35f, y = 46f, downX = 35f, downY = 54f,
                originKeyWidthPx = 50f, swipeDirection = slipUpEdge, composingSpace = false,
                boxes = boxes, surface = surface, capSlopPx = capSlop,
                minVerticalSwipeHorizontalLimitPx = 16f, horizontalSwipeEnabled = true,
            ),
        )
        assertFalse(
            KeytaoRowLayout.shouldAcceptKeyRelease(
                pressedKeyIndex = 0, x = 35f, y = 46f, downX = 35f, downY = 54f,
                originKeyWidthPx = 50f, swipeDirection = slipUpEdge, composingSpace = false,
                boxes = boxes, surface = surface, capSlopPx = capSlop,
                minVerticalSwipeHorizontalLimitPx = 16f, horizontalSwipeEnabled = false,
            ),
        )
        val slipDownEdge = swipeDirection(0f, 8f, threshold, horizontalEnabled = true)
        assertTrue(
            KeytaoRowLayout.shouldAcceptKeyRelease(
                pressedKeyIndex = 2, x = 35f, y = 160f, downX = 35f, downY = 152f,
                originKeyWidthPx = 50f, swipeDirection = slipDownEdge, composingSpace = false,
                boxes = boxes, surface = surface, capSlopPx = capSlop,
                minVerticalSwipeHorizontalLimitPx = 16f, horizontalSwipeEnabled = true,
            ),
        )

        // 3. Far diagonal swipe beyond threshold keeps vertical cone rejection intact.
        val farUpDir = swipeDirection(28f, -30f, threshold, horizontalEnabled = true)
        assertEquals(SwipeDirection.UP, farUpDir)
        assertTrue(
            KeytaoRowLayout.shouldAcceptKeyRelease(
                pressedKeyIndex = 0, x = 86f, y = 46f, downX = 58f, downY = 76f,
                originKeyWidthPx = 50f, swipeDirection = farUpDir, composingSpace = false,
                boxes = boxes, surface = surface, capSlopPx = capSlop,
                minVerticalSwipeHorizontalLimitPx = 16f, horizontalSwipeEnabled = true,
            ),
        )
        val farWideUpDir = swipeDirection(55f, -56f, threshold, horizontalEnabled = true)
        assertEquals(SwipeDirection.UP, farWideUpDir)
        // |dx| = 55 <= max(16, 50, 56) = 56 -> still in 45-deg cone; outside cone (dx=80, dy=-30 -> RIGHT).
        val farRightDir = swipeDirection(80f, -30f, threshold, horizontalEnabled = true)
        assertEquals(SwipeDirection.RIGHT, farRightDir)
        assertTrue(
            KeytaoRowLayout.shouldAcceptKeyRelease(
                pressedKeyIndex = 0, x = 138f, y = 46f, downX = 58f, downY = 76f,
                originKeyWidthPx = 50f, swipeDirection = farRightDir, composingSpace = false,
                boxes = boxes, surface = surface, capSlopPx = capSlop,
                minVerticalSwipeHorizontalLimitPx = 16f, horizontalSwipeEnabled = true,
            ),
        )
    }

    @Test
    fun `rowSpan reserves exact drawn width with gaps and differing row weights and clamps to remaining rows`() {
        val viewWidth = 412f
        val outerInset = 6f
        val maxWidth = viewWidth - outerInset * 2f
        val gap = 4f
        val rowHeight = 50f
        val verticalGap = 6f

        // 1. Trailing rowSpan above a heavier row: 3 keys above 4 keys -> zero overlap.
        val heavyNextRows = listOf(
            listOf(
                KeySpec("A", "a", weight = 1f),
                KeySpec("B", "b", weight = 1f),
                KeySpec("C", "c", weight = 1f, rowSpan = 2),
            ),
            listOf(
                KeySpec("D", "d", weight = 1f),
                KeySpec("E", "e", weight = 1f),
                KeySpec("F", "f", weight = 1f),
                KeySpec("G", "g", weight = 1f),
            ),
        )
        val ref1 = KeytaoRowLayout.referenceUnitWidth(heavyNextRows, viewWidth, outerInset, gap, 24f, 32f)
        val (placed1, _) = KeytaoRowLayout.layoutRows(
            rows = heavyNextRows, rowIndexOffset = 0, startY = 0f, rowHeight = rowHeight, verticalGap = verticalGap,
            viewWidth = viewWidth, maximumRowWidth = maxWidth, referenceUnitWidth = ref1, horizontalGap = gap,
        ) { _, _, _ -> true }
        val keyC = placed1.first { it.key.label == "C" }
        val keyG = placed1.first { it.key.label == "G" }
        assertEquals(keyC.left - gap, keyG.right, 0.01f)
        assertTrue("G must not overlap C", keyG.right + gap <= keyC.left + 0.01f)

        // 2. Leading + trailing rowSpan with key gaps (gapLeft / gapRight) on spanning and next rows.
        val gappedRows = listOf(
            listOf(
                KeySpec("L", "l", weight = 0.8f, gapLeft = 0.2f, rowSpan = 2),
                KeySpec("M1", "m1", weight = 1f),
                KeySpec("M2", "m2", weight = 1f),
                KeySpec("R", "r", weight = 0.72f, gapRight = 0.2f, rowSpan = 2),
            ),
            listOf(
                KeySpec("N1", "n1", weight = 1f, gapLeft = 0.5f),
                KeySpec("N2", "n2", weight = 1f),
                KeySpec("N3", "n3", weight = 1f),
            ),
        )
        val ref2 = KeytaoRowLayout.referenceUnitWidth(gappedRows, viewWidth, outerInset, gap, 24f, 32f)
        val (placed2, _) = KeytaoRowLayout.layoutRows(
            rows = gappedRows, rowIndexOffset = 0, startY = 0f, rowHeight = rowHeight, verticalGap = verticalGap,
            viewWidth = viewWidth, maximumRowWidth = maxWidth, referenceUnitWidth = ref2, horizontalGap = gap,
        ) { _, _, _ -> true }
        val keyL = placed2.first { it.key.label == "L" }
        val keyM1 = placed2.first { it.key.label == "M1" }
        val keyR = placed2.first { it.key.label == "R" }
        val keyN1 = placed2.first { it.key.label == "N1" }
        val keyN3 = placed2.first { it.key.label == "N3" }
        assertTrue("N1 must start strictly right of L", keyN1.left >= keyL.right + gap - 0.01f)
        assertTrue("N1 with gapLeft must sit right of M1 start", keyN1.left > keyM1.left)
        assertTrue("N3 must end strictly left of R", keyN3.right + gap <= keyR.left + 0.01f)

        // 3. Bottom-row rowSpan is clamped to remaining rows so keys never overflow keyboardBottom.
        val clampedRows = listOf(
            listOf(KeySpec("T1", "t1", rowSpan = 4), KeySpec("T2", "t2")),
            listOf(KeySpec("B1", "b1", rowSpan = 3)),
        )
        val ref3 = KeytaoRowLayout.referenceUnitWidth(clampedRows, viewWidth, outerInset, gap, 24f, 32f)
        val (placed3, endY) = KeytaoRowLayout.layoutRows(
            rows = clampedRows, rowIndexOffset = 0, startY = 10f, rowHeight = rowHeight, verticalGap = verticalGap,
            viewWidth = viewWidth, maximumRowWidth = maxWidth, referenceUnitWidth = ref3, horizontalGap = gap,
        ) { _, _, _ -> true }
        val maxBottom = 10f + 2f * rowHeight + verticalGap
        assertEquals(maxBottom + verticalGap, endY, 0.01f)
        val keyT1 = placed3.first { it.key.label == "T1" }
        val keyB1 = placed3.first { it.key.label == "B1" }
        assertEquals(2, keyT1.spanRows)
        assertEquals(maxBottom, keyT1.bottom, 0.01f)
        assertEquals(1, keyB1.spanRows)
        assertEquals(maxBottom, keyB1.bottom, 0.01f)
    }

    @Test
    fun `all built-in keyboards keep identical rects in portrait and landscape widths`() {
        val goldenFile = java.io.File("../../../crates/keytao-theme/tests/fixtures/keyboard-layouts-golden.txt").canonicalFile
        assertTrue("missing golden fixture: ${goldenFile.absolutePath}", goldenFile.isFile)
        val imeEntries = goldenFile.readLines()
            .filter { it.substringBefore('\t').endsWith(" ime") }
        assertEquals(12, imeEntries.size)

        fun shouldFill(row: List<KeySpec>, rowIndex: Int, allRows: List<List<KeySpec>>, hasActiveSpans: Boolean): Boolean {
            if (rowIndex == 0 || rowIndex == allRows.lastIndex) return true
            if (hasActiveSpans || row.any { it.rowSpan.coerceIn(1, 8) > 1 }) return true
            if (row.size <= 5) return true
            return row.any { it.action.type == KeyCommandTypes.SHIFT || it.action.type == KeyCommandTypes.BACKSPACE }
        }

        // Legacy weight-only placement (without reservedWidth) for comparison.
        fun legacyLayoutRows(
            rows: List<List<KeySpec>>,
            viewWidth: Float,
            outerInset: Float,
            horizontalGap: Float,
            rowHeight: Float,
            verticalGap: Float,
        ): List<KeyRowPlacement> {
            val maxWidth = (viewWidth - outerInset * 2f).coerceAtLeast(1f)
            val refUnit = KeytaoRowLayout.referenceUnitWidth(rows, viewWidth, outerInset, horizontalGap, 24f, 32f)
            var y = 0f
            var lead = emptyList<Pair<Float, Int>>()
            var trail = emptyList<Pair<Float, Int>>()
            val out = mutableListOf<KeyRowPlacement>()
            for ((rowIndex, row) in rows.withIndex()) {
                val hasActive = lead.isNotEmpty() || trail.isNotEmpty()
                val placements = KeytaoRowLayout.layoutRowHorizontally(
                    row = row,
                    viewWidth = viewWidth,
                    maximumRowWidth = maxWidth,
                    referenceUnitWidth = refUnit,
                    horizontalGap = horizontalGap,
                    fillWidth = shouldFill(row, rowIndex, rows, hasActive),
                    leadingSpanWeights = lead.map { it.first },
                    trailingSpanWeights = trail.map { it.first },
                )
                val nextLead = row.takeWhile { it.rowSpan.coerceIn(1, 8) > 1 }
                    .map { KeytaoRowLayout.slotWeight(it) to (it.rowSpan.coerceIn(1, 8) - 1) }
                val nextTrail = row.drop(nextLead.size).takeLastWhile { it.rowSpan.coerceIn(1, 8) > 1 }
                    .map { KeytaoRowLayout.slotWeight(it) to (it.rowSpan.coerceIn(1, 8) - 1) }
                for (i in row.indices) {
                    val key = row[i]
                    val span = key.rowSpan.coerceIn(1, 8)
                    val h = rowHeight * span + verticalGap * (span - 1)
                    out.add(KeyRowPlacement(key, placements[i].left, y, placements[i].right, y + h, span))
                }
                lead = lead.mapNotNull { (w, r) -> if (r - 1 > 0) w to (r - 1) else null } + nextLead
                trail = trail.mapNotNull { (w, r) -> if (r - 1 > 0) w to (r - 1) else null } + nextTrail
                y += rowHeight + verticalGap
            }
            return out
        }

        for (line in imeEntries) {
            val name = line.substringBefore('\t')
            val config = KeytaoAndroidImeConfig.parse(line.substringAfter('\t'))
            val rowSets = listOf("rows" to config.rows, "asciiRows" to config.asciiRows, "numberRows" to config.numberRows)
            for (viewWidth in listOf(390f, 844f)) {
                val outerInset = config.outerInsetDp
                val maxWidth = (viewWidth - outerInset * 2f).coerceAtLeast(1f)
                val hGap = config.horizontalGapDp
                val vGap = config.verticalGapDp
                val rowHeight = 48f
                for ((setName, rows) in rowSets) {
                    if (rows.isEmpty()) continue
                    val refUnit = KeytaoRowLayout.referenceUnitWidth(rows, viewWidth, outerInset, hGap, 24f, 32f)
                    val (actual, _) = KeytaoRowLayout.layoutRows(
                        rows = rows, rowIndexOffset = 0, startY = 0f, rowHeight = rowHeight, verticalGap = vGap,
                        viewWidth = viewWidth, maximumRowWidth = maxWidth, referenceUnitWidth = refUnit, horizontalGap = hGap,
                    ) { row, rowIndex, hasActive -> shouldFill(row, rowIndex, rows, hasActive) }
                    val expected = legacyLayoutRows(rows, viewWidth, outerInset, hGap, rowHeight, vGap)
                    assertEquals("$name/$setName@$viewWidth count", expected.size, actual.size)
                    for (i in actual.indices) {
                        val a = actual[i]
                        val e = expected[i]
                        assertEquals("$name/$setName@$viewWidth #$i (${a.key.label}) left", e.left, a.left, 0.01f)
                        assertEquals("$name/$setName@$viewWidth #$i (${a.key.label}) top", e.top, a.top, 0.01f)
                        assertEquals("$name/$setName@$viewWidth #$i (${a.key.label}) right", e.right, a.right, 0.01f)
                        assertEquals("$name/$setName@$viewWidth #$i (${a.key.label}) bottom", e.bottom, a.bottom, 0.01f)
                    }
                    // Verify no two keys overlap on any built-in keyboard.
                    for (i in actual.indices) {
                        for (j in i + 1 until actual.size) {
                            val a = actual[i]
                            val b = actual[j]
                            val overlaps = a.left < b.right - 0.01f && a.right > b.left + 0.01f &&
                                a.top < b.bottom - 0.01f && a.bottom > b.top + 0.01f
                            assertFalse("$name/$setName@$viewWidth overlap between ${a.key.label} and ${b.key.label}", overlaps)
                        }
                    }
                }
            }
        }
    }

    @Test
    fun `handwriting rowSpan 3 spans exact height of three rows including gaps across custom heights and gaps`() {
        val pad = KeySpec("手写", "", weight = 5.5f, rowSpan = 3, action = KeyCommand(KeyCommandTypes.HANDWRITING))
        val rows = listOf(
            listOf(pad, KeySpec("⌫", "", weight = 1f, action = KeyCommand(KeyCommandTypes.BACKSPACE))),
            listOf(KeySpec("？", "？", weight = 1f)),
            listOf(KeySpec("！", "！", weight = 1f)),
            listOf(
                KeySpec("123", "", weight = 1.15f, action = KeyCommand(KeyCommandTypes.KEYBOARD_MODE, "numbers")),
                KeySpec("，", "，", weight = 1.1f),
                KeySpec("空格", "", weight = 4.0f, action = KeyCommand(KeyCommandTypes.SPACE)),
                KeySpec("。", "。", weight = 1.1f),
                KeySpec("↵", "", weight = 1.3f, action = KeyCommand(KeyCommandTypes.ENTER)),
            ),
        )
        for ((rowHeight, verticalGap, hGap) in listOf(
            Triple(48f, 6f, 6f),
            Triple(36f, 2f, 4f),
            Triple(64f, 11f, 8f),
            Triple(52f, 0f, 5f),
        )) {
            val viewWidth = 390f
            val outerInset = 6f
            val maxWidth = viewWidth - outerInset * 2f
            val refUnit = KeytaoRowLayout.referenceUnitWidth(rows, viewWidth, outerInset, hGap, 24f, 32f)
            val (placed, endY) = KeytaoRowLayout.layoutRows(
                rows = rows,
                rowIndexOffset = 0,
                startY = 12f,
                rowHeight = rowHeight,
                verticalGap = verticalGap,
                viewWidth = viewWidth,
                maximumRowWidth = maxWidth,
                referenceUnitWidth = refUnit,
                horizontalGap = hGap,
            ) { _, _, _ -> true }
            val padRect = placed.first { it.key.action.type == KeyCommandTypes.HANDWRITING }
            val bsRect = placed.first { it.key.label == "⌫" }
            val qRect = placed.first { it.key.label == "？" }
            val bangRect = placed.first { it.key.label == "！" }
            val bottomRow = placed.filter { it.top > bangRect.top }

            assertEquals(3, padRect.spanRows)
            assertEquals(bsRect.top, padRect.top, 0.01f)
            assertEquals(bangRect.bottom, padRect.bottom, 0.01f)
            assertEquals(3f * rowHeight + 2f * verticalGap, padRect.bottom - padRect.top, 0.01f)
            assertEquals(bsRect.left, qRect.left, 0.01f)
            assertEquals(bsRect.left, bangRect.left, 0.01f)
            assertEquals(bsRect.right, qRect.right, 0.01f)
            assertEquals(bsRect.right, bangRect.right, 0.01f)
            assertEquals(padRect.right + hGap, bsRect.left, 0.01f)
            assertEquals(5, bottomRow.size)
            assertEquals(padRect.bottom + verticalGap, bottomRow.first().top, 0.01f)
            assertEquals(12f + 4f * rowHeight + 4f * verticalGap, endY, 0.01f)
        }
    }
}
