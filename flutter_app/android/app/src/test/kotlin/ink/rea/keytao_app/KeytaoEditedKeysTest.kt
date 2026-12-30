package ink.rea.keytao_app

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

class KeytaoEditedKeysTest {
    private fun fixtureFile(name: String): File {
        val candidates = listOf(
            File("../../../crates/keytao-theme/fixtures/$name"),
            File("../../crates/keytao-theme/fixtures/$name"),
            File("crates/keytao-theme/fixtures/$name"),
        )
        return candidates.firstOrNull { it.isFile }
            ?: error("Fixture $name not found from ${File(".").absolutePath}")
    }

    private fun parseExpectedCommand(json: JSONObject?): KeyCommand? {
        if (json == null) return null
        val type = json.getString("type")
        val value = if (json.has("value") && !json.isNull("value")) json.getString("value") else null
        val fallback = if (json.has("fallbackValue") && !json.isNull("fallbackValue")) {
            json.getString("fallbackValue")
        } else {
            null
        }
        return KeyCommand(type, value, fallback)
    }

    private fun isSymbolLayer(layer: String): Boolean =
        layer == "symbols" || layer.startsWith("symbols_")

    @Test
    fun `shared key_actions fixture matches Android tap, stack, and alternate rules`() {
        val root = JSONObject(fixtureFile("key_actions.json").readText())

        val tapCases = root.getJSONArray("tapCases")
        assertTrue(tapCases.length() > 30)
        for (i in 0 until tapCases.length()) {
            val c = tapCases.getJSONObject(i)
            val name = c.getString("name")
            val key = KeytaoAndroidImeConfig.parseKeyJsonForTest(c.getJSONObject("key"))
            val english = c.getString("language") == "en"
            val isSym = isSymbolLayer(c.getString("layer"))
            val expected = parseExpectedCommand(c.getJSONObject("expected"))!!
            val actual = resolveTapCommand(key, english, isSym)
            assertEquals("tapCase $name", expected, actual)
        }

        val stackCases = root.getJSONArray("stackCases")
        assertTrue(stackCases.length() >= 5)
        for (i in 0 until stackCases.length()) {
            val c = stackCases.getJSONObject(i)
            val name = c.getString("name")
            val item = KeytaoAndroidImeConfig.parseStackItemJsonForTest(c.getJSONObject("item"))
            val english = c.getString("language") == "en"
            val isSym = isSymbolLayer(c.getString("layer"))
            val expected = parseExpectedCommand(c.getJSONObject("expected"))!!
            val actual = resolveStackItemCommand(item, english, isSym)
            assertEquals("stackCase $name", expected, actual)
        }

        val altCases = root.getJSONArray("alternateCases")
        assertTrue(altCases.length() >= 5)
        for (i in 0 until altCases.length()) {
            val c = altCases.getJSONObject(i)
            val name = c.getString("name")
            val key = KeytaoAndroidImeConfig.parseKeyJsonForTest(c.getJSONObject("key"))
            val english = c.getString("language") == "en"
            val isSym = isSymbolLayer(c.getString("layer"))
            val expectedFirst = parseExpectedCommand(c.getJSONObject("expectedFirst"))!!
            val expectedCount = c.getInt("expectedCount")
            val actual = resolveExplicitAlternates(key, english, isSym)
            assertEquals("altCase count $name", expectedCount, actual.size)
            assertEquals("altCase first $name", expectedFirst, actual.first().second)
        }
    }

    @Test
    fun `generated edited_key_shapes fixture matches Android tap, longPress, swipes, and labels`() {
        val root = JSONObject(fixtureFile("edited_key_shapes.json").readText())
        val cases = root.getJSONArray("cases")
        assertTrue("expected >200 edited shape cases", cases.length() > 200)

        for (i in 0 until cases.length()) {
            val c = cases.getJSONObject(i)
            val name = c.getString("name")
            val english = c.getString("language") == "en"
            val layer = c.getString("layer")
            val isSym = isSymbolLayer(layer)
            val key = KeytaoAndroidImeConfig.parseKeyJsonForTest(c.getJSONObject("key"))
            val expected = c.getJSONObject("expected")

            val tap = resolveTapCommand(key, english, isSym)
            assertEquals("tap $name", parseExpectedCommand(expected.getJSONObject("tap")), tap)

            val alts = resolveExplicitAlternates(key, english, isSym)
            assertEquals("altsCount $name", expected.getInt("alternatesCount"), alts.size)
            val expectedFirstAlt = if (expected.isNull("firstAlternate")) null else parseExpectedCommand(expected.getJSONObject("firstAlternate"))
            assertEquals("firstAlt $name", expectedFirstAlt, alts.firstOrNull()?.second)

            val isBackspace = tap.type == KeyCommandTypes.BACKSPACE
            val effectiveLp: KeyCommand? = when {
                alts.isNotEmpty() -> alts.first().second
                (english && key.asciiLongPress != null) -> key.asciiLongPress
                key.longPress != null -> key.longPress
                !isBackspace && key.hint?.length == 1 -> KeyCommand.input(key.hint)
                else -> null
            }
            val expectedLp = if (expected.isNull("longPress")) null else parseExpectedCommand(expected.getJSONObject("longPress"))
            assertEquals("longPress $name", expectedLp, effectiveLp)

            val expectedSwipeUp = if (expected.isNull("swipeUp")) null else parseExpectedCommand(expected.getJSONObject("swipeUp"))
            val actualSwipeUp: KeyCommand? = key.swipeUp ?: if (isBackspace) {
                null
            } else {
                (if (english) key.asciiLongPress else null)
                    ?: key.longPress
                    ?: key.hint?.takeIf { it.length == 1 }?.let { KeyCommand.input(it) }
            }
            assertEquals("swipeUp $name", expectedSwipeUp, actualSwipeUp)

            val expectedSwipeDown = if (expected.isNull("swipeDown")) null else parseExpectedCommand(expected.getJSONObject("swipeDown"))
            assertEquals("swipeDown $name", expectedSwipeDown, key.swipeDown)

            val expectedSwipeLeft = if (expected.isNull("swipeLeft")) null else parseExpectedCommand(expected.getJSONObject("swipeLeft"))
            assertEquals("swipeLeft $name", expectedSwipeLeft, key.swipeLeft)

            val expectedSwipeRight = if (expected.isNull("swipeRight")) null else parseExpectedCommand(expected.getJSONObject("swipeRight"))
            assertEquals("swipeRight $name", expectedSwipeRight, key.swipeRight)

            val defaultModeLabels = setOf("中", "英", "En", "en", "EN", "中/英", "中/En")
            val drawn = resolveKeyDisplayLabel(
                key = key,
                command = tap,
                english = english,
                shiftState = KeyboardShiftState.OFF,
                schemaName = "方案名",
                enterLabelOverride = "发送",
                usesCategorizedSymbolKeyboard = false,
                emojiSearchEnglish = false,
                modeHintEnglishText = "En",
                modeHintChineseText = "中",
                defaultModeLabels = defaultModeLabels,
            )
            val expectedDrawn = if (tap.type == KeyCommandTypes.MODE &&
                key.icon != "label" &&
                labelForKeyMode(key, english).trim() in defaultModeLabels
            ) {
                if (english) "En" else "中"
            } else {
                expected.getString("drawnLabel")
            }
            assertEquals("drawnLabel $name", expectedDrawn, drawn)
        }
    }

    @Test
    fun `R3 normalizeRows and normalizeNumberRows only touch unedited keys`() {
        val cfg = KeytaoAndroidImeConfig.parse(
            """
            {
              "rows": [[
                {"label": "，", "value": "，"},
                {"label": "，", "value": ";"},
                {"label": "。", "value": "。", "action": {"type": "edit", "value": "paste"}}
              ]],
              "numberRows": [[
                {"label": "#+="},
                {"label": "#+=", "value": "custom"},
                {"label": "#+=", "action": {"type": "edit", "value": "copy"}}
              ]]
            }
            """.trimIndent(),
        )
        // Unedited ， gets ASCII variant; edited value or explicit action stays untouched.
        assertEquals(",", cfg.rows[0][0].asciiValue)
        assertNull(cfg.rows[0][1].asciiValue)
        assertNull(cfg.rows[0][2].asciiValue)

        // Unedited #+= becomes symbols:last; edited value or explicit action stays untouched.
        assertEquals(KeyCommandTypes.KEYBOARD_MODE, cfg.numberRows[0][0].action.type)
        assertEquals("symbols:last", cfg.numberRows[0][0].action.value)
        assertEquals(KeyCommandTypes.INPUT, cfg.numberRows[0][1].action.type)
        assertEquals("custom", cfg.numberRows[0][1].value)
        assertEquals(KeyCommandTypes.EDIT, cfg.numberRows[0][2].action.type)
        assertEquals("copy", cfg.numberRows[0][2].action.value)
    }

    @Test
    fun `R4 and D display labels and Shift and Backspace icon rules`() {
        fun labelFor(
            key: KeySpec,
            english: Boolean = false,
            shiftState: KeyboardShiftState = KeyboardShiftState.OFF,
            schemaName: String = "键道6",
            enterOverride: String? = "发送",
        ): String = resolveKeyDisplayLabel(
            key = key,
            command = resolveTapCommand(key, english, false),
            english = english,
            shiftState = shiftState,
            schemaName = schemaName,
            enterLabelOverride = enterOverride,
            usesCategorizedSymbolKeyboard = false,
            emojiSearchEnglish = false,
            modeHintEnglishText = "En",
            modeHintChineseText = "中",
            defaultModeLabels = setOf("中", "英", "En", "en", "EN", "中/英", "中/En"),
        )

        // Space: default labels replaced, narrow 空白 stays 空白, custom label stays at any width.
        assertEquals("键道6", labelFor(KeySpec("空格", "", weight = 4.2f, action = KeyCommand(KeyCommandTypes.SPACE))))
        assertEquals("键道6", labelFor(KeySpec("", "", weight = 1.0f, action = KeyCommand(KeyCommandTypes.SPACE))))
        assertEquals("键道6", labelFor(KeySpec("Space", "", weight = 1.0f, action = KeyCommand(KeyCommandTypes.SPACE))))
        assertEquals("键道6", labelFor(KeySpec("スペース", "", weight = 1.0f, action = KeyCommand(KeyCommandTypes.SPACE))))
        assertEquals("键道6", labelFor(KeySpec("空白", "", weight = 3.0f, action = KeyCommand(KeyCommandTypes.SPACE))))
        assertEquals("空白", labelFor(KeySpec("空白", "", weight = 0.72f, action = KeyCommand(KeyCommandTypes.SPACE))))
        assertEquals("我的空格", labelFor(KeySpec("我的空格", "", weight = 4.2f, action = KeyCommand(KeyCommandTypes.SPACE))))

        // Enter: override replaces default labels only, keeps custom label.
        for (def in listOf("", "\u21B5", "\u21A9", "\u23CE", "换行", "回车", "确认", "Return", "Enter")) {
            assertEquals("发送", labelFor(KeySpec(def, "", action = KeyCommand(KeyCommandTypes.ENTER))))
        }
        assertEquals("冲", labelFor(KeySpec("冲", "", action = KeyCommand(KeyCommandTypes.ENTER))))

        // D: ABC targeting letters stays ABC (no longer rewritten to 键盘).
        assertEquals("ABC", labelFor(KeySpec("ABC", "", action = KeyCommand(KeyCommandTypes.KEYBOARD_MODE, "letters"))))

        // Shift & Backspace icon rules (R4).
        val shiftCustom = KeySpec("大写", "", action = KeyCommand(KeyCommandTypes.SHIFT))
        assertFalse(shouldUseShiftIcon(shiftCustom, "大写"))
        assertNull(KeytaoEditIcons.resolveKeySignGlyph("大写", shiftCustom, shiftCustom.action))
        assertEquals("大写", labelFor(shiftCustom, shiftState = KeyboardShiftState.LOCKED))

        val shiftEmpty = KeySpec("", "", action = KeyCommand(KeyCommandTypes.SHIFT))
        assertTrue(shouldUseShiftIcon(shiftEmpty, ""))
        assertEquals(KeytaoTablerIcons.ARROW_BIG_UP, KeytaoEditIcons.resolveKeySignGlyph("", shiftEmpty, shiftEmpty.action))

        val shiftForced = KeySpec("大写", "", icon = "filled", action = KeyCommand(KeyCommandTypes.SHIFT))
        assertTrue(shouldUseShiftIcon(shiftForced, "大写"))
        assertEquals(
            KeytaoTablerIcons.ARROW_BIG_UP_FILLED,
            KeytaoEditIcons.resolveKeySignGlyph("大写", shiftForced, shiftForced.action, filled = true),
        )

        val bsCustom = KeySpec("删", "", action = KeyCommand(KeyCommandTypes.BACKSPACE))
        assertFalse(shouldUseBackspaceIcon(bsCustom, "删"))
        assertNull(KeytaoEditIcons.resolveKeySignGlyph("删", bsCustom, bsCustom.action))

        val bsEmpty = KeySpec("", "", action = KeyCommand(KeyCommandTypes.BACKSPACE))
        assertTrue(shouldUseBackspaceIcon(bsEmpty, ""))
        assertEquals(KeytaoTablerIcons.BACKSPACE, KeytaoEditIcons.resolveKeySignGlyph("", bsEmpty, bsEmpty.action))

        val bsLabelForced = KeySpec("\u232B", "", icon = "label", action = KeyCommand(KeyCommandTypes.BACKSPACE))
        assertFalse(shouldUseBackspaceIcon(bsLabelForced, "\u232B"))
        assertNull(KeytaoEditIcons.resolveKeySignGlyph("\u232B", bsLabelForced, bsLabelForced.action))
    }

    @Test
    fun `C backspace longPress always activates when configured and ignores hint`() {
        val bsHintOnly = KeySpec(
            label = "\u232B",
            value = "",
            hint = "行",
            action = KeyCommand(KeyCommandTypes.BACKSPACE),
            swipeUp = KeyCommand.edit("clearAll"),
        )
        assertFalse(hasConfiguredBackspaceLongPress(bsHintOnly, english = false))
        assertTrue(resolveExplicitAlternates(bsHintOnly, english = false, isSymbolLayer = false).isEmpty())

        val bsSameAsSwipe = bsHintOnly.copy(longPress = KeyCommand.edit("clearAll"))
        assertTrue(hasConfiguredBackspaceLongPress(bsSameAsSwipe, english = false))
        val alts = resolveExplicitAlternates(bsSameAsSwipe, english = false, isSymbolLayer = false)
        assertEquals(1, alts.size)
        assertEquals(KeyCommand.edit("clearAll"), alts.first().second)
    }
}
