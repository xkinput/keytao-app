package ink.rea.keytao_app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class KeytaoRimeSchemaSwitchTest {
    @Test
    fun `parse boolean switch with states`() {
        val switches = KeytaoRimeSchemaSwitch.parseArray(
            """
            [
              {
                "name": "simplification",
                "states": ["漢字", "汉字"],
                "reset": 0
              }
            ]
            """.trimIndent()
        )

        assertEquals(
            listOf(
                KeytaoRimeSchemaSwitch(
                    name = "simplification",
                    options = emptyList(),
                    states = listOf("漢字", "汉字"),
                    reset = 0,
                )
            ),
            switches,
        )
    }

    @Test
    fun `parse single choice switch options`() {
        val switches = KeytaoRimeSchemaSwitch.parseArray(
            """
            [
              {
                "options": ["zh_tw", "zh_cn", "zh_hk"],
                "states": ["臺灣", "大陆", "香港"]
              }
            ]
            """.trimIndent()
        )

        assertEquals(
            listOf(
                KeytaoRimeSchemaSwitch(
                    name = null,
                    options = listOf("zh_tw", "zh_cn", "zh_hk"),
                    states = listOf("臺灣", "大陆", "香港"),
                    reset = null,
                )
            ),
            switches,
        )
    }

    @Test
    fun `drop switch missing both name and options`() {
        val switches = KeytaoRimeSchemaSwitch.parseArray(
            """
            [
              {"states": ["关", "开"]},
              {"name": "ascii_mode", "states": ["中", "英"]}
            ]
            """.trimIndent()
        )

        assertEquals(listOf("ascii_mode"), switches.map { it.name })
    }

    @Test
    fun `parse preserves empty state and option positions instead of shifting labels`() {
        val switches = KeytaoRimeSchemaSwitch.parseArray(
            """
            [
              {
                "options": ["s2s", "s2t", "s2hk", "s2tw"],
                "states": ["", "通繁", "", "臺繁"]
              },
              {
                "options": ["", "opt_b", "opt_c"],
                "states": ["忽略", "乙", "丙"]
              }
            ]
            """.trimIndent()
        )

        assertEquals(listOf("", "通繁", "", "臺繁"), switches[0].states)
        assertEquals(listOf("", "opt_b", "opt_c"), switches[1].options)
        assertEquals(listOf("opt_b", "opt_c"), switches[1].optionNames)
    }

    @Test
    fun `resolve entries matches librime visibility, default first option, and edge cases`() {
        val switches = listOf(
            // Real wanxiang groups + edge cases
            KeytaoRimeSchemaSwitch("ascii_mode", emptyList(), listOf("中文", "英文"), null),
            KeytaoRimeSchemaSwitch("super_tips", emptyList(), emptyList(), 1), // hidden toggle
            KeytaoRimeSchemaSwitch("emoji", emptyList(), listOf("💀", "😄", "多余"), 1), // >2 states + emoji
            KeytaoRimeSchemaSwitch(
                null,
                listOf("raw_input", "tone_display", "full_pinyin"),
                listOf("原编码", "有声调", "无声调"),
                null,
            ), // none on -> index 0 selected (no 未选择)
            KeytaoRimeSchemaSwitch(
                null,
                listOf("s2s", "s2t", "s2hk", "s2tw"),
                listOf("简体", "通繁", "港繁"),
                null,
            ), // fewer states than options: keeps labelled, retains s2tw in allRawOptions
            KeytaoRimeSchemaSwitch(
                null,
                listOf("gap_a", "gap_b", "gap_c"),
                listOf("", "乙", "丙"),
                null,
            ), // sparse states keep positions
            KeytaoRimeSchemaSwitch(
                null,
                listOf("hidden_a", "hidden_b"),
                emptyList(),
                null,
            ), // unlabelled radio group hidden
            KeytaoRimeSchemaSwitch(
                null,
                listOf("only_a", "hidden_c"),
                listOf("仅此项"),
                null,
            ), // 1 labelled option kept
            KeytaoRimeSchemaSwitch("ascii_punct", emptyList(), listOf("中文标点", "英文标点"), null),
        )
        val state = mapOf(
            "emoji" to true,
            "s2t" to true,
            "gap_c" to true,
            "ascii_punct" to false,
        )

        val entries = KeytaoRimeSwitchPanel.resolveEntries(switches, state, hideAsciiMode = true)
        assertEquals(6, entries.size)

        val emoji = entries[0] as KeytaoRimeSwitchPanelEntry.Toggle
        assertEquals("emoji", emoji.name)
        assertEquals(listOf("💀", "😄"), emoji.states)
        assertEquals("😄", emoji.stateLabel)
        assertTrue(emoji.enabled)

        val rawInput = entries[1] as KeytaoRimeSwitchPanelEntry.RadioGroup
        assertEquals(listOf("原编码", "有声调", "无声调"), rawInput.options.map { it.label })
        assertEquals(listOf(true, false, false), rawInput.options.map { it.selected })

        val s2s = entries[2] as KeytaoRimeSwitchPanelEntry.RadioGroup
        assertEquals(listOf("s2s", "s2t", "s2hk"), s2s.options.map { it.optionName })
        assertEquals(listOf(false, true, false), s2s.options.map { it.selected })
        assertEquals(listOf("s2s", "s2t", "s2hk", "s2tw"), s2s.allRawOptions)

        val gap = entries[3] as KeytaoRimeSwitchPanelEntry.RadioGroup
        assertEquals(listOf("gap_b", "gap_c"), gap.options.map { it.optionName })
        assertEquals(listOf("乙", "丙"), gap.options.map { it.label })
        assertEquals(listOf(false, true), gap.options.map { it.selected })
        assertEquals(listOf("gap_a", "gap_b", "gap_c"), gap.allRawOptions)

        val only = entries[4] as KeytaoRimeSwitchPanelEntry.RadioGroup
        assertEquals(listOf("only_a"), only.options.map { it.optionName })
        assertTrue(only.options[0].selected)

        val punct = entries[5] as KeytaoRimeSwitchPanelEntry.Toggle
        assertEquals("ascii_punct", punct.name)
        assertFalse(punct.enabled)
    }

    @Test
    fun `selecting radio option turns off every other option including unlabelled siblings`() {
        val action = KeytaoRimeSwitchPanel.encodeRadioGroupAction(listOf("s2s", "s2t", "s2hk", "s2tw"))
        val decoded = KeytaoRimeSwitchPanel.decodeRadioGroupAction(action)!!
        val updates = KeytaoRimeSwitchPanel.buildRadioOptionUpdates("s2t", decoded)
        assertEquals(
            listOf(
                "s2s" to false,
                "s2hk" to false,
                "s2tw" to false,
                "s2t" to true,
            ),
            updates,
        )
    }

    @Test
    fun `two groups sharing an option name each clear only their own group`() {
        val group1Action = KeytaoRimeSwitchPanel.encodeRadioGroupAction(listOf("shared", "opt_a"))
        val group2Action = KeytaoRimeSwitchPanel.encodeRadioGroupAction(listOf("shared", "opt_b"))
        assertEquals(
            listOf("shared" to false, "opt_b" to true),
            KeytaoRimeSwitchPanel.buildRadioOptionUpdates(
                "opt_b",
                KeytaoRimeSwitchPanel.decodeRadioGroupAction(group2Action)!!,
            ),
        )
        assertEquals(
            listOf("opt_a" to false, "shared" to true),
            KeytaoRimeSwitchPanel.buildRadioOptionUpdates(
                "shared",
                KeytaoRimeSwitchPanel.decodeRadioGroupAction(group1Action)!!,
            ),
        )
    }

    @Test
    fun `radio group layout fits wanxiang groups on one line and wraps long labels without cutting`() {
        val measure: (String) -> Float = { text -> text.length * 14f }
        // Portrait width: 390 - 21 = 369
        val s2sCells = KeytaoRimeSwitchPanel.layoutRadioGroupCells(
            labels = listOf("简体", "通繁", "港繁", "臺繁"),
            availableWidth = 369f,
            gap = 7f,
            rowHeight = 44f,
            horizontalChrome = 36f,
            minCellWidth = 56f,
            measureText = measure,
        )
        assertEquals(4, s2sCells.size)
        assertTrue(s2sCells.all { it.top == 0f })
        assertEquals(369f, s2sCells.last().left + s2sCells.last().width, 0.1f)

        val longLabels = listOf("关闭辅助码提示", "仅首字显示辅助码提示", "全词显示辅助码与声调提示")
        val longCells = KeytaoRimeSwitchPanel.layoutRadioGroupCells(
            labels = longLabels,
            availableWidth = 369f,
            gap = 7f,
            rowHeight = 44f,
            horizontalChrome = 36f,
            minCellWidth = 56f,
            measureText = measure,
        )
        assertEquals(3, longCells.size)
        // Wraps onto 2 rows so no label is squeezed smaller than its natural width.
        assertTrue(longCells[2].top > longCells[0].top)
        for ((i, cell) in longCells.withIndex()) {
            assertTrue(
                "cell $i width ${cell.width} must fit label ${longLabels[i]}",
                cell.width >= measure(longLabels[i]) + 36f - 0.1f,
            )
        }
    }

    @Test
    fun `chinese switch snapshot includes all radio and unlabelled options`() {
        val switches = listOf(
            KeytaoRimeSchemaSwitch("ascii_mode", emptyList(), listOf("中文", "英文"), null),
            KeytaoRimeSchemaSwitch("hidden_flag", emptyList(), emptyList(), 1),
            KeytaoRimeSchemaSwitch(null, listOf("s2s", "s2t", "", "s2tw"), listOf("简体", "通繁"), null),
        )
        val live = mapOf("ascii_mode" to true, "hidden_flag" to true, "s2s" to false, "s2t" to false, "s2tw" to true)
        val snapshot = snapshotChineseSwitchOptions(switches.flatMap { it.optionNames }) { live[it] == true }
        assertFalse("ascii_mode" in snapshot)
        assertFalse("" in snapshot)
        assertEquals(true, snapshot["hidden_flag"])
        assertEquals(false, snapshot["s2s"])
        assertEquals(false, snapshot["s2t"])
        assertEquals(true, snapshot["s2tw"])
    }

    @Test
    fun `single-state toggle is shown like librime`() {
        val switches = listOf(
            KeytaoRimeSchemaSwitch("one_state", emptyList(), listOf("仅一态"), 0),
        )
        val offEntries = KeytaoRimeSwitchPanel.resolveEntries(switches, emptyMap(), hideAsciiMode = false)
        assertEquals(1, offEntries.size)
        val off = offEntries[0] as KeytaoRimeSwitchPanelEntry.Toggle
        assertEquals("仅一态", off.label)
        assertEquals("关", off.stateLabel)
        assertFalse(off.enabled)

        val onEntries = KeytaoRimeSwitchPanel.resolveEntries(switches, mapOf("one_state" to true), hideAsciiMode = false)
        val on = onEntries[0] as KeytaoRimeSwitchPanelEntry.Toggle
        assertEquals("仅一态", on.label)
        assertEquals("开", on.stateLabel)
        assertTrue(on.enabled)
    }

    @Test
    fun `accessibility signature changes on scroll and radio selection with unchanged item count`() {
        val before = KeytaoRimeSwitchPanel.expandedPanelAccessibilitySignature(
            expandedScrollY = 0,
            items = listOf("简体" to true, "通繁" to false, "港繁" to false),
            rimeSchemaId = "wanxiang",
            rimeOptions = mapOf("s2s" to true, "s2t" to false),
        )
        val afterTap = KeytaoRimeSwitchPanel.expandedPanelAccessibilitySignature(
            expandedScrollY = 0,
            items = listOf("简体" to false, "通繁" to true, "港繁" to false),
            rimeSchemaId = "wanxiang",
            rimeOptions = mapOf("s2s" to false, "s2t" to true),
        )
        val afterScroll = KeytaoRimeSwitchPanel.expandedPanelAccessibilitySignature(
            expandedScrollY = 48,
            items = listOf("简体" to true, "通繁" to false, "港繁" to false),
            rimeSchemaId = "wanxiang",
            rimeOptions = mapOf("s2s" to true, "s2t" to false),
        )
        assertTrue(before != afterTap)
        assertTrue(before != afterScroll)
    }

    @Test
    fun `expanded panel rect clipping cuts straddling rows at top and keyboardBottom`() {
        assertEquals(280f to 300f, KeytaoRimeSwitchPanel.clipVerticalRange(280f, 324f, 44f, 300f))
        assertEquals(44f to 68f, KeytaoRimeSwitchPanel.clipVerticalRange(24f, 68f, 44f, 300f))
        assertEquals(null, KeytaoRimeSwitchPanel.clipVerticalRange(300f, 344f, 44f, 300f))
        assertEquals(null, KeytaoRimeSwitchPanel.clipVerticalRange(0f, 44f, 44f, 300f))
    }
}
