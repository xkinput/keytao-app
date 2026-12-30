package ink.rea.keytao_app

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

class KeytaoKeyboardVariantsTest {
    private val repoRoot: File = File("../../../").canonicalFile
    private val goldenFile: File = File(repoRoot, "crates/keytao-theme/tests/fixtures/keyboard-layouts-golden.txt")
    private val keyboardsDir: File = File(repoRoot, "crates/keytao-theme/keyboards")

    private fun goldenLayoutJson(entryKey: String): String {
        assertTrue("missing golden fixture: ${goldenFile.absolutePath}", goldenFile.isFile)
        val prefix = "$entryKey\t"
        val line = goldenFile.useLines { seq -> seq.firstOrNull { it.startsWith(prefix) } }
        assertNotNull("missing golden entry '$entryKey'", line)
        return line!!.substring(prefix.length)
    }

    private fun sampleStoreJson(
        activeKeyboardId: String = "keytao.keytao26",
        activeVariantId: String? = "semicolon",
        lastVariants: Map<String, String> = mapOf(
            "keytao.keytao26" to "semicolon",
            "keytao.lssp_3x5" to "4x4",
            "keytao.japanese" to "main",
        ),
    ): String {
        fun preview(id: String, variantId: String?): String =
            JSONObject().apply {
                put("id", id)
                if (variantId != null) put("variantId", variantId)
            }.toString()

        fun kb(
            id: String,
            name: String,
            recs: List<String>,
            variants: List<Triple<String, String, List<String>>> = emptyList(),
        ): JSONObject {
            val isCurrent = id == activeKeyboardId
            val effectiveVariant = if (isCurrent) activeVariantId else lastVariants[id]
            return JSONObject().apply {
                put("id", id)
                put("name", name)
                put("builtIn", true)
                put("current", isCurrent)
                put("recommendedSchemas", recs)
                put("previewLayoutJson", preview(id, if (variants.isNotEmpty()) effectiveVariant ?: "main" else null))
                put("variants", variants.map { (vId, vName, vRecs) ->
                    JSONObject().apply {
                        put("id", "$id#$vId")
                        put("name", vName)
                        put("current", isCurrent && (activeVariantId ?: "main") == vId)
                        put("recommendedSchemas", vRecs)
                    }
                })
            }
        }

        val list = listOf(
            kb("keytao.qwerty26", "标准 26 键", listOf("rime_ice", "wanxiang", "double_pinyin_flypy")),
            kb(
                "keytao.keytao26",
                "键道6",
                listOf("keytao", "xmjd6"),
                listOf(
                    Triple("main", "26 键", listOf("keytao", "xmjd6")),
                    Triple("semicolon", "分号键盘", listOf("keytao", "xmjd6")),
                ),
            ),
            kb("keytao.keydo30", "Colemak DH", listOf("keydo")),
            kb("keytao.pinyin9", "T9 键盘", listOf("t9", "rime_frost_t9")),
            kb(
                "keytao.lssp_3x5",
                "李氏三拼",
                listOf("triple_pinyin_lssp"),
                listOf(
                    Triple("main", "3×5", listOf("triple_pinyin_lssp")),
                    Triple("4x4", "4×4", listOf("triple_pinyin_lssp")),
                ),
            ),
            kb("keytao.bopomofo", "注音", listOf("bopomofo", "bopomofo_tw")),
            kb("keytao.stroke", "笔画", listOf("stroke", "rime_frost_stroke_t9")),
            kb(
                "keytao.japanese",
                "日语",
                listOf("kagiroi_flick", "kagiroi", "jaroomaji"),
                listOf(
                    Triple("main", "12 键", listOf("kagiroi_flick")),
                    Triple("romaji", "26 键", listOf("kagiroi", "jaroomaji")),
                ),
            ),
        )
        return org.json.JSONArray(list).toString()
    }

    @Test
    fun `panel entries preserve store order and place variant row directly under active keyboard row`() {
        // Active keyboard in right column of row 0 (键道6).
        val keytaoOptions = KeytaoRimeSwitchPanel.parseKeyboardOptions(
            sampleStoreJson(activeKeyboardId = "keytao.keytao26", activeVariantId = "semicolon"),
            schemaId = "KEYTAO",
        )
        assertEquals(
            listOf("标准 26 键", "键道6", "Colemak DH", "T9 键盘", "李氏三拼", "注音", "笔画", "日语"),
            keytaoOptions.map { it.name },
        )
        assertEquals(listOf("keytao.keytao26"), keytaoOptions.filter { it.recommended }.map { it.id })

        val keytaoEntries = KeytaoRimeSwitchPanel.buildKeyboardPanelEntries(keytaoOptions, columns = 2)
        assertEquals(9, keytaoEntries.size)
        assertEquals("标准 26 键", (keytaoEntries[0] as KeytaoKeyboardPanelEntry.Tile).option.name)
        assertEquals("键道6", (keytaoEntries[1] as KeytaoKeyboardPanelEntry.Tile).option.name)
        val keytaoVariantRow = keytaoEntries[2] as KeytaoKeyboardPanelEntry.VariantRow
        assertEquals("键道6 变体", keytaoVariantRow.title)
        assertEquals(listOf("keytao.keytao26#main", "keytao.keytao26#semicolon"), keytaoVariantRow.variants.map { it.id })
        assertEquals(listOf("26 键", "分号键盘"), keytaoVariantRow.variants.map { it.name })
        assertEquals(listOf(false, true), keytaoVariantRow.variants.map { it.current })
        assertEquals("Colemak DH", (keytaoEntries[3] as KeytaoKeyboardPanelEntry.Tile).option.name)

        // Active keyboard in left column of row 2 (李氏三拼): row 2 stays paired with 注音, variant row goes directly under row 2!
        val lsspOptions = KeytaoRimeSwitchPanel.parseKeyboardOptions(
            sampleStoreJson(activeKeyboardId = "keytao.lssp_3x5", activeVariantId = "4x4"),
            schemaId = "triple_pinyin_lssp",
        )
        val lsspEntries = KeytaoRimeSwitchPanel.buildKeyboardPanelEntries(lsspOptions, columns = 2)
        assertEquals(9, lsspEntries.size)
        assertEquals("李氏三拼", (lsspEntries[4] as KeytaoKeyboardPanelEntry.Tile).option.name)
        assertEquals("注音", (lsspEntries[5] as KeytaoKeyboardPanelEntry.Tile).option.name)
        val lsspVariantRow = lsspEntries[6] as KeytaoKeyboardPanelEntry.VariantRow
        assertEquals("李氏三拼 变体", lsspVariantRow.title)
        assertEquals(listOf("3×5", "4×4"), lsspVariantRow.variants.map { it.name })
        assertEquals(listOf(false, true), lsspVariantRow.variants.map { it.current })
        assertEquals("笔画", (lsspEntries[7] as KeytaoKeyboardPanelEntry.Tile).option.name)

        // Active keyboard in right column of last row (日语).
        val jpOptions = KeytaoRimeSwitchPanel.parseKeyboardOptions(
            sampleStoreJson(activeKeyboardId = "keytao.japanese", activeVariantId = "main"),
            schemaId = "kagiroi_flick",
        )
        val jpEntries = KeytaoRimeSwitchPanel.buildKeyboardPanelEntries(jpOptions, columns = 2)
        assertEquals(9, jpEntries.size)
        val jpVariantRow = jpEntries[8] as KeytaoKeyboardPanelEntry.VariantRow
        assertEquals("日语 变体", jpVariantRow.title)
        assertEquals(listOf("keytao.japanese#main", "keytao.japanese#romaji"), jpVariantRow.variants.map { it.id })
        assertEquals(listOf("12 键", "26 键"), jpVariantRow.variants.map { it.name })
        assertEquals(listOf(true, false), jpVariantRow.variants.map { it.current })

        // Single-variant active keyboard (注音) emits no variant row.
        val bopomofoOptions = KeytaoRimeSwitchPanel.parseKeyboardOptions(
            sampleStoreJson(activeKeyboardId = "keytao.bopomofo", activeVariantId = null),
            schemaId = "bopomofo",
        )
        val bopomofoEntries = KeytaoRimeSwitchPanel.buildKeyboardPanelEntries(bopomofoOptions, columns = 2)
        assertEquals(8, bopomofoEntries.size)
        assertTrue(bopomofoEntries.all { it is KeytaoKeyboardPanelEntry.Tile })
    }

    @Test
    fun `tapping another keyboard picks recommended variant when specific else plain id for last used`() {
        // Current scheme kagiroi recommends only keytao.japanese#romaji; last used was #main -> tap must pick #romaji!
        val forRomaji = KeytaoRimeSwitchPanel.parseKeyboardOptions(
            sampleStoreJson(
                activeKeyboardId = "keytao.qwerty26",
                activeVariantId = null,
                lastVariants = mapOf("keytao.japanese" to "main", "keytao.keytao26" to "semicolon"),
            ),
            schemaId = "kagiroi",
        )
        val jpForRomaji = forRomaji.first { it.id == "keytao.japanese" }
        assertTrue(jpForRomaji.recommended)
        assertEquals("keytao.japanese#romaji", KeytaoRimeSwitchPanel.tapTargetForKeyboard(jpForRomaji))

        // Current scheme kagiroi_flick recommends only keytao.japanese#main; last used was #romaji -> tap must pick #main!
        val forFlick = KeytaoRimeSwitchPanel.parseKeyboardOptions(
            sampleStoreJson(
                activeKeyboardId = "keytao.qwerty26",
                activeVariantId = null,
                lastVariants = mapOf("keytao.japanese" to "romaji"),
            ),
            schemaId = "kagiroi_flick",
        )
        val jpForFlick = forFlick.first { it.id == "keytao.japanese" }
        assertEquals("keytao.japanese#main", KeytaoRimeSwitchPanel.tapTargetForKeyboard(jpForFlick))

        // Current scheme rime_ice does not recommend 日语 -> tap sends plain id so Rust applies last-used variant!
        val forPinyin = KeytaoRimeSwitchPanel.parseKeyboardOptions(
            sampleStoreJson(
                activeKeyboardId = "keytao.qwerty26",
                activeVariantId = null,
                lastVariants = mapOf("keytao.japanese" to "romaji"),
            ),
            schemaId = "rime_ice",
        )
        val jpForPinyin = forPinyin.first { it.id == "keytao.japanese" }
        assertFalse(jpForPinyin.recommended)
        assertEquals("keytao.japanese", KeytaoRimeSwitchPanel.tapTargetForKeyboard(jpForPinyin))

        // Current scheme keytao recommends BOTH variants of 键道6; last used was semicolon -> plain id keeps semicolon!
        val forKeytao = KeytaoRimeSwitchPanel.parseKeyboardOptions(
            sampleStoreJson(
                activeKeyboardId = "keytao.qwerty26",
                activeVariantId = null,
                lastVariants = mapOf("keytao.keytao26" to "semicolon"),
            ),
            schemaId = "keytao",
        )
        val kt = forKeytao.first { it.id == "keytao.keytao26" }
        assertTrue(kt.recommended)
        assertEquals("keytao.keytao26", KeytaoRimeSwitchPanel.tapTargetForKeyboard(kt))
    }

    @Test
    fun `recommendation marks only declared schemas with no substring word search fallback`() {
        val fakePinyin = KeytaoRimeSwitchPanel.parseKeyboardOptions(
            sampleStoreJson(),
            schemaId = "custom_pinyin_shuangpin_wanxiang_rime_ice_rime_mint_rime_frost",
        )
        assertTrue("undeclared schema must never trigger word-search recommendation", fakePinyin.none { it.recommended })

        val serviceSource = File("src/main/kotlin/ink/rea/keytao_app/KeytaoInputMethodService.kt").readText()
        assertFalse("word-search fallback must be deleted from KeytaoInputMethodService.kt", serviceSource.contains("useQwertyFallback"))
        assertFalse("shuangpin word search must be deleted", serviceSource.contains("shuangpin"))

        val configSource = File("src/main/kotlin/ink/rea/keytao_app/KeytaoAndroidImeConfig.kt").readText()
        assertFalse("adaptiveHeightLayouts id list must be deleted from KeytaoAndroidImeConfig.kt", configSource.contains("adaptiveHeightLayouts"))
    }

    @Test
    fun `japanese 12-key direction recognition, kana preview, five alternates, and two-thumb fast typing`() {
        val jp12 = KeytaoAndroidImeConfig.parse(goldenLayoutJson("keytao.japanese#main ime"))
        val aKey = jp12.rows[0][1]
        assertEquals("あ", aKey.label)
        assertEquals("あ行", aKey.accessibilityLabel)

        val threshold = 34f
        val modeAction = KeyCommand.rimeInput(aKey.rimeValue!!, aKey.value)

        // Short slip stays a tap.
        for ((dx, dy) in listOf(0f to 0f, 12f to -18f, -33f to 33f, 30f to 15f)) {
            val dir = swipeDirection(dx, dy, threshold, horizontalEnabled = true)
            assertEquals("short slip ($dx,$dy) must stay TAP", SwipeDirection.TAP, dir)
            val cmd = resolveKeyCommand(aKey, dir, english = false, flickKeysEnabled = true, modeAction = modeAction)!!
            assertEquals("a", cmd.value)
            assertEquals("あ", previewLabelForDirection(aKey, dir, cmd, aKey.label, english = false))
        }

        // Four directions classified by main axis, returning one code each and previewing the kana that will come.
        val cases = listOf(
            Triple(-40f to 15f, SwipeDirection.LEFT, "b" to "い"),
            Triple(10f to -40f, SwipeDirection.UP, "c" to "う"),
            Triple(40f to -15f, SwipeDirection.RIGHT, "d" to "え"),
            Triple(-15f to 40f, SwipeDirection.DOWN, "e" to "お"),
        )
        for ((delta, expectedDir, expectedCodeAndKana) in cases) {
            val dir = swipeDirection(delta.first, delta.second, threshold, horizontalEnabled = true)
            assertEquals(expectedDir, dir)
            val cmd = resolveKeyCommand(aKey, dir, english = false, flickKeysEnabled = true, modeAction = modeAction)!!
            assertEquals(KeyCommandTypes.RIME_INPUT, cmd.type)
            assertEquals(expectedCodeAndKana.first, cmd.value)
            assertEquals(expectedCodeAndKana.second, previewLabelForDirection(aKey, dir, cmd, aKey.label, english = false))
        }

        // Long press alternates list all five kana in order.
        assertEquals(listOf("あ", "い", "う", "え", "お"), aKey.alternates.map { it.label })
        assertEquals(listOf("a", "b", "c", "d", "e"), aKey.alternates.map { it.rimeValue })

        // Fast overlapping typing with two thumbs (pointers 0 and 1) loses nothing.
        val bounce = PerPointerBounceTracker<Int>()
        val scheduled = mutableListOf<String>()
        val dispatcher = PerPointerLongPressDispatcher<String>(
            postDelayed = { _, _ -> },
            removeCallbacks = {},
        )
        assertFalse(bounce.isBounceDown(0, 100L, 100f, 80f))
        dispatcher.begin(0, "あ")
        assertFalse(bounce.isBounceDown(1, 105L, 200f, 80f))
        dispatcher.begin(1, "か")
        assertFalse(bounce.recordUp(1, 115L, 200f, 80f))
        scheduled.add(dispatcher.finish(1)!!)
        assertFalse(bounce.recordUp(0, 120L, 100f, 80f))
        scheduled.add(dispatcher.finish(0)!!)
        assertEquals(listOf("か", "あ"), scheduled)
        assertNull(dispatcher[0])
        assertNull(dispatcher[1])
    }

    @Test
    fun `old ids migration and english mode preserve heights, settings, and chosen variant`() {
        val defaults = JSONObject(File("src/main/res/raw/keytao_android_ime.json").readText())
        val runtimeSettings = """{"keyboardHeightScale":110,"numberRowEnabled":true,"mnemonicHintsEnabled":true,"keyHintVisible":false}"""

        // Upgraded keytao.keytao30 -> keytao.keytao26#semicolon
        val semicolonJson = JSONObject(goldenLayoutJson("keytao.keytao26#semicolon ime"))
        val semicolon = KeytaoAndroidImeConfig.parseSources(semicolonJson, runtimeSettings, defaults)
        assertEquals("keytao.keytao26", semicolon.keyboardId)
        assertEquals("semicolon", semicolon.keyboardVariant)
        assertTrue(semicolon.builtIn)
        assertTrue(semicolon.adaptiveHeight)
        assertEquals(110, semicolon.keyboardHeightScale)
        assertTrue(semicolon.numberRowEnabled)
        assertTrue(semicolon.mnemonicHintsEnabled)
        assertFalse(semicolon.keyHintVisible)
        assertTrue("semicolon variant keeps ';' key on row 2", semicolon.rows[1].any { it.label == ";" })
        assertTrue("semicolon variant keeps '/' key on row 4", semicolon.rows[3].any { it.label == "/" })
        val semicolonPhone = semicolon.fittedToDefaultHeight(screenHeightDp = 667, wide = false)
        assertEquals(252f, semicolonPhone.keyboardHeightDp * (5f / 4f) + semicolonPhone.candidateBarHeightDp, 1.5f)

        // Upgraded keytao.lssp_4x4 -> keytao.lssp_3x5#4x4
        val lssp4x4Json = JSONObject(goldenLayoutJson("keytao.lssp_3x5#4x4 ime"))
        val lssp4x4 = KeytaoAndroidImeConfig.parseSources(lssp4x4Json, runtimeSettings, defaults)
        assertEquals("keytao.lssp_3x5", lssp4x4.keyboardId)
        assertEquals("4x4", lssp4x4.keyboardVariant)
        assertTrue(lssp4x4.builtIn)
        assertTrue(lssp4x4.adaptiveHeight)
        assertEquals(5, lssp4x4.rows.size)
        assertEquals(3, lssp4x4.rows[0][0].rowSpan)
        assertEquals(110, lssp4x4.keyboardHeightScale)

        // English mode shows normal 26 keys and returns to the chosen variant on all three new keyboards + variants.
        for (entryKey in listOf(
            "keytao.bopomofo ime",
            "keytao.stroke ime",
            "keytao.japanese#main ime",
            "keytao.japanese#romaji ime",
            "keytao.keytao26#semicolon ime",
            "keytao.lssp_3x5#4x4 ime",
        )) {
            val cfg = KeytaoAndroidImeConfig.parse(goldenLayoutJson(entryKey))
            assertTrue("$entryKey must be builtIn", cfg.builtIn)
            assertTrue("$entryKey must have adaptiveHeight", cfg.adaptiveHeight)
            val enLetters = cfg.rowsForLayer("letters", english = true)
                .flatten()
                .filter { it.value.length == 1 && it.value[0] in 'a'..'z' }
                .joinToString("") { it.value }
            assertEquals("$entryKey English mode must show standard 26 keys", "qwertyuiopasdfghjklzxcvbnm", enLetters)
            assertEquals("$entryKey returning from English must show chosen variant rows", cfg.rows, cfg.rowsForLayer("letters", english = false))
        }
    }

    @Test
    fun `every key code of bopomofo, stroke, and japanese 12-key and 26-key matches YAML`() {
        // 1. 注音 (keytao.bopomofo)
        val bopomofoYaml = File(keyboardsDir, "bopomofo.yaml").readText()
        val bopomofo = KeytaoAndroidImeConfig.parse(goldenLayoutJson("keytao.bopomofo ime"))
        assertEquals("keytao.bopomofo", bopomofo.keyboardId)
        assertEquals("hidden", bopomofo.numberRowMode)
        assertEquals(5, bopomofo.rows.size)
        assertNull("built-in bopomofo must not fix keyGroups.tone colors", bopomofo.keyGroups["tone"])
        assertTrue(
            "group: tone without own keyGroups.tone falls back to function key style",
            isSemanticFunctionGroup("tone", bopomofo.keyGroups["tone"]?.resolve(isDark = false)),
        )
        assertTrue(
            "group: tone without own keyGroups.tone falls back to function key style in dark mode",
            isSemanticFunctionGroup("tone", bopomofo.keyGroups["tone"]?.resolve(isDark = true)),
        )
        val userToneGroup = KeyGroup(
            light = KeyGroupStyle(background = "#FFEEAA"),
            dark = KeyGroupStyle(background = "#443311"),
        )
        assertFalse(
            "user keyGroups.tone must win over function key fallback",
            isSemanticFunctionGroup("tone", userToneGroup.resolve(isDark = false)),
        )
        assertFalse(
            "user keyGroups.tone must win over function key fallback in dark mode",
            isSemanticFunctionGroup("tone", userToneGroup.resolve(isDark = true)),
        )
        assertFalse(isSemanticFunctionGroup("row1", null))

        val expectedBopomofoCodes = listOf(
            listOf("ㄅ" to "1", "ㄉ" to "2", "ˇ" to "3", "ˋ" to "4", "ㄓ" to "5", "ˊ" to "6", "˙" to "7", "ㄚ" to "8", "ㄞ" to "9", "ㄢ" to "0", "ㄦ" to "-"),
            listOf("ㄆ" to "q", "ㄊ" to "w", "ㄍ" to "e", "ㄐ" to "r", "ㄔ" to "t", "ㄗ" to "y", "ㄧ" to "u", "ㄛ" to "i", "ㄟ" to "o", "ㄣ" to "p"),
            listOf("ㄇ" to "a", "ㄋ" to "s", "ㄎ" to "d", "ㄑ" to "f", "ㄕ" to "g", "ㄘ" to "h", "ㄨ" to "j", "ㄜ" to "k", "ㄠ" to "l", "ㄤ" to ";"),
            listOf("ㄈ" to "z", "ㄌ" to "x", "ㄏ" to "c", "ㄒ" to "v", "ㄖ" to "b", "ㄙ" to "n", "ㄩ" to "m", "ㄝ" to ",", "ㄡ" to ".", "ㄥ" to "/"),
        )
        for (r in 0..3) {
            for ((c, pair) in expectedBopomofoCodes[r].withIndex()) {
                val key = bopomofo.rows[r][c]
                assertEquals("bopomofo r$r c$c label", pair.first, key.label)
                assertEquals("bopomofo r$r c$c rimeValue", pair.second, key.rimeValue)
                assertNotNull("bopomofo r$r c$c accessibilityLabel", key.accessibilityLabel)
                assertTrue("YAML contains ${pair.first}", bopomofoYaml.contains("label: \"${pair.first}\""))
            }
        }
        assertEquals(listOf("ˇ", "ˋ", "ˊ", "˙"), bopomofo.rows[0].filter { it.group == "tone" }.map { it.label })
        assertEquals(KeyCommandTypes.BACKSPACE, bopomofo.rows[3][10].action.type)
        assertEquals(listOf("123", "中/英", "空格", "，", "。", "↵"), bopomofo.rows[4].map { it.label })
        assertTrue(bopomofo.rows.flatten().all { !it.accessibilityLabel.isNullOrBlank() })

        // 2. 笔画 (keytao.stroke)
        val strokeYaml = File(keyboardsDir, "stroke.yaml").readText()
        val stroke = KeytaoAndroidImeConfig.parse(goldenLayoutJson("keytao.stroke ime"))
        assertEquals("keytao.stroke", stroke.keyboardId)
        assertEquals("hidden", stroke.numberRowMode)
        assertEquals(4, stroke.rows.size)
        val expectedStrokes = listOf(
            Triple(stroke.rows[0][1], "一" to "h", "横" to "1"),
            Triple(stroke.rows[0][2], "丨" to "s", "竖" to "2"),
            Triple(stroke.rows[0][3], "丿" to "p", "撇" to "3"),
            Triple(stroke.rows[1][1], "丶" to "n", "点捺" to "4"),
            Triple(stroke.rows[1][2], "乛" to "z", "折" to "5"),
        )
        for ((key, labelAndCode, nameAndDigit) in expectedStrokes) {
            assertEquals(labelAndCode.first, key.label)
            assertEquals(labelAndCode.second, key.rimeValue)
            assertEquals(nameAndDigit.first, key.slots?.bottomCenter)
            assertEquals(KeyCommand.directInput(nameAndDigit.second), key.longPress)
            assertEquals(nameAndDigit.first, key.accessibilityLabel)
            assertTrue("YAML contains ${labelAndCode.first}", strokeYaml.contains("label: \"${labelAndCode.first}\""))
        }
        assertEquals("'", stroke.rows[1][3].rimeValue)
        assertEquals(KeyCommandTypes.RESET, stroke.rows[1][4].action.type)
        assertEquals(KeyCommandTypes.BACKSPACE, stroke.rows[0][4].action.type)
        assertEquals(KeyCommandTypes.SPACE, stroke.rows[3][1].action.type)
        assertEquals(KeyCommandTypes.ENTER, stroke.rows[3][2].action.type)
        assertTrue(stroke.rows.flatten().all { !it.accessibilityLabel.isNullOrBlank() })

        // 3. 日语 12 键 (keytao.japanese#main)
        val jpYaml = File(keyboardsDir, "japanese.yaml").readText()
        val jp12 = KeytaoAndroidImeConfig.parse(goldenLayoutJson("keytao.japanese#main ime"))
        assertEquals("keytao.japanese", jp12.keyboardId)
        assertEquals("main", jp12.keyboardVariant)
        assertEquals("hidden", jp12.numberRowMode)
        assertEquals(4, jp12.rows.size)
        assertEquals(2, jp12.rows[2][4].rowSpan)
        assertEquals(KeyCommandTypes.ENTER, jp12.rows[2][4].action.type)
        assertEquals("空白", jp12.rows[1][4].label)
        assertEquals(KeyCommandTypes.SPACE, jp12.rows[1][4].action.type)

        data class FlickSpec(
            val row: Int,
            val col: Int,
            val tap: Pair<String, String?>,
            val left: Pair<String, Pair<String, String>>,
            val up: Pair<String, Pair<String, String>>,
            val right: Pair<String, Pair<String, String>>,
            val down: Pair<String, Pair<String, String>>,
        )
        val expectedFlicks = listOf(
            FlickSpec(0, 1, "あ" to "a", "い" to (KeyCommandTypes.RIME_INPUT to "b"), "う" to (KeyCommandTypes.RIME_INPUT to "c"), "え" to (KeyCommandTypes.RIME_INPUT to "d"), "お" to (KeyCommandTypes.RIME_INPUT to "e")),
            FlickSpec(0, 2, "か" to "f", "き" to (KeyCommandTypes.RIME_INPUT to "g"), "く" to (KeyCommandTypes.RIME_INPUT to "i"), "け" to (KeyCommandTypes.RIME_INPUT to "j"), "こ" to (KeyCommandTypes.RIME_INPUT to "k")),
            FlickSpec(0, 3, "さ" to "l", "し" to (KeyCommandTypes.RIME_INPUT to "m"), "す" to (KeyCommandTypes.RIME_INPUT to "n"), "せ" to (KeyCommandTypes.RIME_INPUT to "o"), "そ" to (KeyCommandTypes.RIME_INPUT to "p")),
            FlickSpec(1, 1, "た" to "q", "ち" to (KeyCommandTypes.RIME_INPUT to "r"), "つ" to (KeyCommandTypes.RIME_INPUT to "s"), "て" to (KeyCommandTypes.RIME_INPUT to "t"), "と" to (KeyCommandTypes.RIME_INPUT to "u")),
            FlickSpec(1, 2, "な" to "v", "に" to (KeyCommandTypes.RIME_INPUT to "w"), "ぬ" to (KeyCommandTypes.RIME_INPUT to "x"), "ね" to (KeyCommandTypes.RIME_INPUT to "y"), "の" to (KeyCommandTypes.RIME_INPUT to "z")),
            FlickSpec(1, 3, "は" to "A", "ひ" to (KeyCommandTypes.RIME_INPUT to "B"), "ふ" to (KeyCommandTypes.RIME_INPUT to "C"), "へ" to (KeyCommandTypes.RIME_INPUT to "D"), "ほ" to (KeyCommandTypes.RIME_INPUT to "E")),
            FlickSpec(2, 1, "ま" to "F", "み" to (KeyCommandTypes.RIME_INPUT to "G"), "む" to (KeyCommandTypes.RIME_INPUT to "H"), "め" to (KeyCommandTypes.RIME_INPUT to "I"), "も" to (KeyCommandTypes.RIME_INPUT to "J")),
            FlickSpec(2, 2, "や" to "K", "（" to (KeyCommandTypes.INPUT to "（"), "ゆ" to (KeyCommandTypes.RIME_INPUT to "L"), "）" to (KeyCommandTypes.INPUT to "）"), "よ" to (KeyCommandTypes.RIME_INPUT to "M")),
            FlickSpec(2, 3, "ら" to "N", "り" to (KeyCommandTypes.RIME_INPUT to "O"), "る" to (KeyCommandTypes.RIME_INPUT to "P"), "れ" to (KeyCommandTypes.RIME_INPUT to "Q"), "ろ" to (KeyCommandTypes.RIME_INPUT to "R")),
            FlickSpec(3, 2, "わ" to "S", "を" to (KeyCommandTypes.RIME_INPUT to "T"), "ん" to (KeyCommandTypes.RIME_INPUT to "U"), "ー" to (KeyCommandTypes.RIME_INPUT to "V"), "〜" to (KeyCommandTypes.INPUT to "〜")),
            FlickSpec(3, 3, "、" to null, "。" to (KeyCommandTypes.INPUT to "。"), "？" to (KeyCommandTypes.INPUT to "？"), "！" to (KeyCommandTypes.INPUT to "！"), "…" to (KeyCommandTypes.INPUT to "…")),
        )
        for (spec in expectedFlicks) {
            val key = jp12.rows[spec.row][spec.col]
            assertEquals(spec.tap.first, key.label)
            assertEquals(spec.tap.second, key.rimeValue)
            assertEquals(spec.left.first, key.slots?.centerLeft)
            assertEquals(spec.up.first, key.slots?.topCenter)
            assertEquals(spec.right.first, key.slots?.centerRight)
            assertEquals(spec.down.first, key.slots?.bottomCenter)
            assertEquals(spec.left.second.first, key.swipeLeft?.type)
            assertEquals(spec.left.second.second, key.swipeLeft?.value)
            assertEquals(spec.up.second.first, key.swipeUp?.type)
            assertEquals(spec.up.second.second, key.swipeUp?.value)
            assertEquals(spec.right.second.first, key.swipeRight?.type)
            assertEquals(spec.right.second.second, key.swipeRight?.value)
            assertEquals(spec.down.second.first, key.swipeDown?.type)
            assertEquals(spec.down.second.second, key.swipeDown?.value)
            assertEquals(5, key.alternates.size)
            assertEquals(
                listOf(spec.tap.first, spec.left.first, spec.up.first, spec.right.first, spec.down.first),
                key.alternates.map { it.label },
            )
            assertTrue("YAML contains ${spec.tap.first}", jpYaml.contains("label: \"${spec.tap.first}\""))
        }
        assertEquals("゛゜小", jp12.rows[3][1].label)
        assertEquals("X", jp12.rows[3][1].rimeValue)
        assertTrue(jp12.rows.flatten().all { !it.accessibilityLabel.isNullOrBlank() })

        // 4. 日语 26 键 (keytao.japanese#romaji)
        val jp26 = KeytaoAndroidImeConfig.parse(goldenLayoutJson("keytao.japanese#romaji ime"))
        assertEquals("keytao.japanese", jp26.keyboardId)
        assertEquals("romaji", jp26.keyboardVariant)
        assertEquals("auto", jp26.numberRowMode)
        assertEquals(4, jp26.rows.size)
        val romajiLetters = jp26.rows.take(3).flatten()
            .filter { it.value.length == 1 && it.value[0] in 'a'..'z' }
            .joinToString("") { it.value }
        assertEquals("qwertyuiopasdfghjklzxcvbnm", romajiLetters)
        val dashKey = jp26.rows[3][3]
        assertEquals("ー", dashKey.label)
        assertEquals("-", dashKey.value)
        assertEquals("-", dashKey.rimeValue)
        assertEquals("-", dashKey.asciiLabel)
        assertEquals("-", dashKey.asciiValue)
        assertEquals(KeyCommand.directInput("〜"), dashKey.longPress)
        assertEquals(
            "ー",
            previewLabelForDirection(
                key = dashKey,
                direction = SwipeDirection.TAP,
                command = KeyCommand.rimeInput("-", "-"),
                displayLabel = dashKey.label,
                english = false,
            ),
        )
        assertEquals(KeyCommand.input("-"), jp26.rows[2][1].swipeUp)
        assertTrue(jp26.rows.flatten().all { !it.accessibilityLabel.isNullOrBlank() })
    }

    @Test
    fun `layoutChangedFrom clears touches on keyboard, variant, or row changes but ignores non-layout reloads`() {
        val jp12 = KeytaoAndroidImeConfig.parse(goldenLayoutJson("keytao.japanese#main ime"))
        val jp26 = KeytaoAndroidImeConfig.parse(goldenLayoutJson("keytao.japanese#romaji ime"))
        val stroke = KeytaoAndroidImeConfig.parse(goldenLayoutJson("keytao.stroke ime"))

        // Non-layout settings reload keeps touches alive.
        val nonLayoutReload = jp12.copy(
            hapticsEnabled = !jp12.hapticsEnabled,
            keySoundEnabled = !jp12.keySoundEnabled,
            keyPreviewEnabled = !jp12.keyPreviewEnabled,
            keyHintVisible = !jp12.keyHintVisible,
            deleteSpeed = "fast",
        )
        assertFalse(jp12.layoutChangedFrom(jp12.copy()))
        assertFalse(jp12.layoutChangedFrom(nonLayoutReload))

        // Keyboard, variant, scale, number-row, and row edits all clear active touches.
        assertTrue(jp12.layoutChangedFrom(stroke))
        assertTrue(jp12.layoutChangedFrom(jp26))
        assertTrue(jp12.layoutChangedFrom(jp12.copy(keyboardVariant = "other")))
        assertTrue(jp12.layoutChangedFrom(jp12.copy(keyboardHeightScale = jp12.keyboardHeightScale + 10)))
        assertTrue(jp12.layoutChangedFrom(jp12.copy(numberRowEnabled = !jp12.numberRowEnabled)))
        val editedRows = jp12.rows.mapIndexed { idx, row ->
            if (idx == 0) row.mapIndexed { col, k -> if (col == 1) k.copy(label = "ア") else k } else row
        }
        assertTrue(jp12.layoutChangedFrom(jp12.copy(rows = editedRows)))
        val editedAscii = jp12.asciiRows.dropLast(1)
        assertTrue(jp12.layoutChangedFrom(jp12.copy(asciiRows = editedAscii)))
    }
}
