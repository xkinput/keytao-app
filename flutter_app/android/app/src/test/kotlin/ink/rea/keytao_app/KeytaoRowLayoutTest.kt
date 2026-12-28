package ink.rea.keytao_app

import org.junit.Assert.assertEquals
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
        assertEquals(0, KeytaoRowLayout.findNearestKeyIndex(15f, 20f, boxes))
        assertEquals(0, KeytaoRowLayout.findNearestKeyIndex(45f, 20f, boxes))
        assertEquals(1, KeytaoRowLayout.findNearestKeyIndex(55f, 20f, boxes))
        assertEquals(1, KeytaoRowLayout.findNearestKeyIndex(85f, 20f, boxes))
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
}
