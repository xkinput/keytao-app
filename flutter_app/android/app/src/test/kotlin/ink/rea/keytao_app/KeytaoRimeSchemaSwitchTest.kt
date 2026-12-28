package ink.rea.keytao_app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class KeytaoRimeSchemaSwitchTest {
    @Test
    fun `parse boolean switch with states and optional title and toggle`() {
        val switches = KeytaoRimeSchemaSwitch.parseArray(
            """
            [
              {
                "name": "simplification",
                "states": ["漢字", "汉字"],
                "reset": 0,
                "title": "简繁",
                "toggle": false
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
                    title = "简繁",
                    toggle = false,
                )
            ),
            switches,
        )
    }

    @Test
    fun `parse single choice switch options without title or toggle stays compatible with older core`() {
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
                    title = null,
                    toggle = null,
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
    fun `resolve entries matches librime visibility, toggles-first order, and older-core fallbacks`() {
        val switches = listOf(
            // Older core: no title/toggle fields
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

        // All toggles first in scheme order (fallback title = second state).
        val emoji = entries[0] as KeytaoRimeSwitchPanelEntry.Toggle
        assertEquals("emoji", emoji.name)
        assertEquals("😄", emoji.title)
        assertEquals(listOf("💀", "😄"), emoji.states)
        assertTrue(emoji.enabled)

        val punct = entries[1] as KeytaoRimeSwitchPanelEntry.Toggle
        assertEquals("ascii_punct", punct.name)
        assertEquals("英文标点", punct.title)
        assertFalse(punct.enabled)

        // Then all choices in scheme order (fallback title = states joined with " / ").
        val rawInput = entries[2] as KeytaoRimeSwitchPanelEntry.RadioGroup
        assertEquals("原编码 / 有声调 / 无声调", rawInput.title)
        assertEquals(listOf("原编码", "有声调", "无声调"), rawInput.options.map { it.label })
        assertEquals(listOf(true, false, false), rawInput.options.map { it.selected })

        val s2s = entries[3] as KeytaoRimeSwitchPanelEntry.RadioGroup
        assertEquals("简体 / 通繁 / 港繁", s2s.title)
        assertEquals(listOf("s2s", "s2t", "s2hk"), s2s.options.map { it.optionName })
        assertEquals(listOf(false, true, false), s2s.options.map { it.selected })
        assertEquals(listOf("s2s", "s2t", "s2hk", "s2tw"), s2s.allRawOptions)

        val gap = entries[4] as KeytaoRimeSwitchPanelEntry.RadioGroup
        assertEquals("乙 / 丙", gap.title)
        assertEquals(listOf("gap_b", "gap_c"), gap.options.map { it.optionName })
        assertEquals(listOf("乙", "丙"), gap.options.map { it.label })
        assertEquals(listOf(false, true), gap.options.map { it.selected })
        assertEquals(listOf("gap_a", "gap_b", "gap_c"), gap.allRawOptions)

        val only = entries[5] as KeytaoRimeSwitchPanelEntry.RadioGroup
        assertEquals("仅此项", only.title)
        assertEquals(listOf("only_a"), only.options.map { it.optionName })
        assertTrue(only.options[0].selected)
    }

    @Test
    fun `contract B orders toggles before choices, maps 2-state choice to segmented group, and supports 2-option toggle`() {
        val switches = KeytaoRimeSchemaSwitch.parseArray(
            """
            [
              {"name": "full_shape", "states": ["半角", "全角"], "title": "全半角", "toggle": false},
              {"name": "emoji", "states": ["表情关", "表情开"], "title": "表情", "toggle": true},
              {"options": ["s2s", "s2t", "s2hk", "s2tw"], "states": ["简体", "通繁", "港繁", "臺繁"], "title": "简繁", "toggle": false},
              {"name": "english", "states": ["英文关", "英文开"], "title": "英文候选", "toggle": true},
              {"options": ["hint_off", "hint_on"], "states": ["提示关", "提示开"], "title": "提示", "toggle": true}
            ]
            """.trimIndent(),
        )
        val entries = KeytaoRimeSwitchPanel.resolveEntries(
            switches = switches,
            options = mapOf("full_shape" to true, "emoji" to true, "s2t" to true, "english" to false, "hint_on" to true),
            hideAsciiMode = false,
        )
        assertEquals(5, entries.size)

        val emoji = entries[0] as KeytaoRimeSwitchPanelEntry.Toggle
        assertEquals("表情", emoji.title)
        assertTrue(emoji.enabled)
        assertEquals("emoji", emoji.commandOptionName)
        assertEquals("false", emoji.commandAction)

        val english = entries[1] as KeytaoRimeSwitchPanelEntry.Toggle
        assertEquals("英文候选", english.title)
        assertFalse(english.enabled)
        assertEquals("english", english.commandOptionName)
        assertEquals("true", english.commandAction)

        val hint = entries[2] as KeytaoRimeSwitchPanelEntry.Toggle
        assertEquals("提示", hint.title)
        assertTrue(hint.enabled)
        assertEquals("hint_off", hint.commandOptionName)
        assertEquals(listOf("hint_off", "hint_on"), KeytaoRimeSwitchPanel.decodeRadioGroupAction(hint.commandAction))

        val fullShape = entries[3] as KeytaoRimeSwitchPanelEntry.RadioGroup
        assertEquals("全半角", fullShape.title)
        assertEquals(listOf("半角", "全角"), fullShape.options.map { it.label })
        assertEquals(listOf(false, true), fullShape.options.map { it.selected })
        assertEquals(listOf("false", "true"), fullShape.options.map { it.action })

        val s2s = entries[4] as KeytaoRimeSwitchPanelEntry.RadioGroup
        assertEquals("简繁", s2s.title)
        assertEquals(listOf("简体", "通繁", "港繁", "臺繁"), s2s.options.map { it.label })
        assertEquals(listOf(false, true, false, false), s2s.options.map { it.selected })
    }

    @Test
    fun `choice group layout fixes title column up to 30 percent and falls back to wrapped rows when choices overflow`() {
        val measure: (String) -> Float = { text -> text.length * 13f }
        val availableWidth = 369f

        val colWidth = KeytaoRimeSwitchPanel.choiceTitleColumnWidth(
            titles = listOf("简繁", "输入预测", "候选注释"),
            availableWidth = availableWidth,
            measureTitle = measure,
        )
        assertEquals(52f, colWidth, 0.1f)
        assertTrue(colWidth <= availableWidth * 0.30f + 0.1f)

        val cappedColWidth = KeytaoRimeSwitchPanel.choiceTitleColumnWidth(
            titles = listOf("一个特别特别特别长的标题名称"),
            availableWidth = availableWidth,
            measureTitle = measure,
        )
        assertEquals(availableWidth * 0.30f, cappedColWidth, 0.1f)

        // Single-line segmented choice: title at left, choices at right on one line.
        val inline = KeytaoRimeSwitchPanel.layoutChoiceGroup(
            title = "简繁",
            labels = listOf("简体", "通繁", "港繁", "臺繁"),
            availableWidth = availableWidth,
            titleColumnWidth = colWidth,
            titleGap = 10f,
            rowHeight = 42f,
            trackPadding = 3f,
            segmentGap = 2f,
            segmentHorizontalPadding = 10f,
            wrappedTitleHeight = 22f,
            wrappedTitleGap = 4f,
            wrappedCellGap = 7f,
            wrappedHorizontalChrome = 36f,
            wrappedMinCellWidth = 56f,
            measureChoice = measure,
        )
        assertTrue(inline.inlineTitle)
        assertEquals(4, inline.cells.size)
        assertEquals(colWidth + 10f, inline.trackLeft, 0.1f)
        assertEquals(availableWidth, inline.trackLeft + inline.trackWidth, 0.1f)
        assertTrue(inline.cells.all { it.top == 3f })

        // Long choices do not fit in one line: title moves above and choices wrap below.
        val wrapped = KeytaoRimeSwitchPanel.layoutChoiceGroup(
            title = "辅助码",
            labels = listOf("关闭辅助码提示", "仅首字显示辅助码提示", "全词显示辅助码与声调提示"),
            availableWidth = availableWidth,
            titleColumnWidth = colWidth,
            titleGap = 10f,
            rowHeight = 42f,
            trackPadding = 3f,
            segmentGap = 2f,
            segmentHorizontalPadding = 10f,
            wrappedTitleHeight = 22f,
            wrappedTitleGap = 4f,
            wrappedCellGap = 7f,
            wrappedHorizontalChrome = 36f,
            wrappedMinCellWidth = 56f,
            measureChoice = measure,
        )
        assertFalse(wrapped.inlineTitle)
        assertEquals(availableWidth, wrapped.titleWidth, 0.1f)
        assertEquals(22f, wrapped.titleHeight, 0.1f)
        assertEquals(0f, wrapped.trackWidth, 0.1f)
        assertTrue(wrapped.cells[0].top >= 26f)
        assertTrue(wrapped.cells[2].top > wrapped.cells[0].top)
    }

    @Test
    fun `choice accessibility label pairs title with option`() {
        assertEquals("简繁：通繁", KeytaoRimeSwitchPanel.choiceAccessibilityLabel("简繁", "通繁"))
        assertEquals("通繁", KeytaoRimeSwitchPanel.choiceAccessibilityLabel("", "通繁"))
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
        assertEquals("仅一态", off.title)
        assertFalse(off.enabled)

        val onEntries = KeytaoRimeSwitchPanel.resolveEntries(switches, mapOf("one_state" to true), hideAsciiMode = false)
        val on = onEntries[0] as KeytaoRimeSwitchPanelEntry.Toggle
        assertEquals("仅一态", on.title)
        assertTrue(on.enabled)
    }

    @Test
    fun `accessibility signature changes on scroll and radio selection with unchanged item count`() {
        val before = KeytaoRimeSwitchPanel.expandedPanelAccessibilitySignature(
            expandedScrollY = 0,
            items = listOf("简繁：简体" to true, "简繁：通繁" to false, "简繁：港繁" to false),
            rimeSchemaId = "wanxiang",
            rimeOptions = mapOf("s2s" to true, "s2t" to false),
        )
        val afterTap = KeytaoRimeSwitchPanel.expandedPanelAccessibilitySignature(
            expandedScrollY = 0,
            items = listOf("简繁：简体" to false, "简繁：通繁" to true, "简繁：港繁" to false),
            rimeSchemaId = "wanxiang",
            rimeOptions = mapOf("s2s" to false, "s2t" to true),
        )
        val afterScroll = KeytaoRimeSwitchPanel.expandedPanelAccessibilitySignature(
            expandedScrollY = 48,
            items = listOf("简繁：简体" to true, "简繁：通繁" to false, "简繁：港繁" to false),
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
