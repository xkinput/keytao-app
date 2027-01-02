package ink.rea.keytao_app

import org.json.JSONObject
import org.json.JSONArray
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.nio.file.Files

class KeytaoAndroidImeConfigTest {
    @Test
    fun `default heights adapt to phone and tablet without overriding custom settings`() {
        val standard = KeytaoAndroidImeConfig.parse(
            java.io.File("src/main/res/raw/keytao_android_ime.json").readText(),
        )
        val phone = standard.fittedToDefaultHeight(screenHeightDp = 667, wide = false)
        val tablet = standard.fittedToDefaultHeight(screenHeightDp = 1194, wide = true)
        assertEquals(252f, phone.effectiveKeyboardHeightDp + phone.candidateBarHeightDp, 0f)
        assertEquals(324f, tablet.effectiveKeyboardHeightDp + tablet.candidateBarHeightDp, 0f)
        val numberRow = standard.copy(numberRowEnabled = true)
            .fittedToDefaultHeight(screenHeightDp = 667, wide = false)
        assertEquals(phone.effectiveKeyboardHeightDp, numberRow.effectiveKeyboardHeightDp, 1f)
        val landscape = standard.fittedToCompactLandscape(screenHeightDp = 375)
        assertEquals(206.25f, landscape.effectiveKeyboardHeightDp + landscape.candidateBarHeightDp, 1f)

        val tallBuiltIn = JSONObject("""{"id":"keytao.lssp_3x5","height":300,"builtIn":true,"adaptiveHeight":true}""")
        val defaults = JSONObject(java.io.File("src/main/res/raw/keytao_android_ime.json").readText())
        val legacy = KeytaoAndroidImeConfig.parseSources(tallBuiltIn, """{"keyboardHeightDp":300}""", defaults)
        assertEquals(252f, legacy.fittedToDefaultHeight(667, false).effectiveKeyboardHeightDp + 50, 0f)
        val manual = KeytaoAndroidImeConfig.parseSources(tallBuiltIn, """{"keyboardHeightDp":270}""", defaults)
        assertEquals(270, manual.fittedToDefaultHeight(667, false).keyboardHeightDp)
        assertEquals(300, legacy.copy(keyboardId = "my.layout", builtIn = false, adaptiveHeight = false).fittedToDefaultHeight(667, false).keyboardHeightDp)
    }

    @Test
    fun `an own keyboard keeps its height next to the stored standard one`() {
        val own = JSONObject("""{"id":"my.layout","height":320}""")
        val defaults = JSONObject(java.io.File("src/main/res/raw/keytao_android_ime.json").readText())
        val stale = KeytaoAndroidImeConfig.parseSources(own, """{"keyboardHeightDp":238}""", defaults)
        assertEquals(320, stale.keyboardHeightDp)
        assertFalse(stale.hasCustomKeyboardHeight)
        val slider = KeytaoAndroidImeConfig.parseSources(own, """{"keyboardHeightDp":239}""", defaults)
        assertEquals(239, slider.keyboardHeightDp)
        assertTrue(slider.hasCustomKeyboardHeight)
    }

    @Test
    fun `hidden number rows apply in both languages while embedded layouts allow an English number row`() {
        val hidden = KeytaoAndroidImeConfig.parse("""{"numberRow":"hidden","numberRowEnabled":true}""")
        assertFalse(hidden.supportsNumberRow(false))
        assertFalse(hidden.supportsNumberRow(true))
        val embedded = hidden.copy(numberRowMode = "embedded")
        assertFalse(embedded.supportsNumberRow(false))
        assertTrue(embedded.supportsNumberRow(true))
    }

    @Test
    fun `English uses standard letter rows with ASCII punctuation and preserves scheme rows`() {
        val bundled = JSONObject(java.io.File("src/main/res/raw/keytao_android_ime.json").readText())
        val scheme = JSONObject("""{"rows":[[{"label":"zh","value":"t"}]],"numberRow":"embedded"}""")
        // A resolved layout without asciiRows keeps its own rows instead of pulling layers from the bundle.
        val withoutAscii = KeytaoAndroidImeConfig.parseSources(scheme, null, bundled)
        assertEquals("t", withoutAscii.rowsForLayer("letters", english = true).single().single().value)
        assertEquals("zh", withoutAscii.rowsForLayer("letters").single().single().label)

        // When the resolved layout provides asciiRows (as core always emits), English uses it directly.
        scheme.put("asciiRows", bundled.getJSONArray("rows"))
        val config = KeytaoAndroidImeConfig.parseSources(scheme, null, bundled)
        val english = config.rowsForLayer("letters", english = true).flatten()
        assertEquals(
            "qwertyuiopasdfghjklzxcvbnm",
            english.filter { it.value.matches(Regex("[a-z]")) }.joinToString("") { it.value },
        )
        assertEquals(listOf(",", "."), english.mapNotNull { it.asciiValue }.filter { it in listOf(",", ".") })
        assertTrue(english.any { it.action.type == KeyCommandTypes.MODE })
        assertEquals("zh", config.rowsForLayer("letters").single().single().label)
        assertEquals(config.numberRows, config.rowsForLayer("numbers", english = true))
    }

    @Test
    fun `symbol stacks share the same clipped geometry for rendering and taps`() {
        fun viewport(count: Int, size: Float?, offset: Float) = KeyStackViewport(count, 120f, 4f, size, 24f, offset)
        val first = viewport(10, null, -100f)
        assertEquals(0..3, first.visible)
        assertEquals(27f, first.itemHeight, 0f)
        assertEquals(null, first.indexAt(29f))
        val last = viewport(10, null, 1000f)
        assertEquals(6..9, last.visible)
        assertEquals(9, last.indexAt(119f))
        assertEquals(null, last.indexAt(120f))
        assertEquals(58f, viewport(2, null, 0f).itemHeight, 0f)
        assertEquals(40f, viewport(2, 40f, 0f).itemHeight, 0f)
        assertEquals(null, viewport(2, 40f, 0f).indexAt(100f))
    }

    @Test
    fun `symbol stack height parsing and defaults`() {
        val config = KeytaoAndroidImeConfig.parse("""{"rows":[[
            {"label":"L","stackItemHeight":10,"stack":[{"label":"a","value":"x"},{"label":"b","action":{"type":"enter"}}]},
            {"label":"R","stackItemHeight":100},
            {"label":"S"}
        ]]}""")
        assertEquals(listOf(24f, 96f, null), config.rows.single().map { it.stackItemHeightDp })
        assertEquals("x", config.rows[0][0].stack[0].value)
        assertEquals(KeyCommandTypes.ENTER, config.rows[0][0].stack[1].action?.type)
        assertEquals(listOf("+", "*", "-", "/", "=", "%", ".", ",", "(", ")"), config.numberRows.first().first().stack.map { it.label })
    }

    @Test
    fun `clipboard settings default safely and reject unknown value types`() {
        for (json in listOf("{}", """{
          "clipboardHistoryEnabled":"false", "clipboardHistoryLimit":"25",
          "clipboardSuggestionEnabled":0, "clipboardSuggestionTimeoutSec":12.5,
          "clipboardReturnAfterPaste":{}, "clipboardHideSensitive":null
        }""")) {
            val config = KeytaoAndroidImeConfig.parse(json)
            assertTrue(config.clipboardHistoryEnabled)
            assertEquals(50, config.clipboardHistoryLimit)
            assertTrue(config.clipboardSuggestionEnabled)
            assertEquals(30, config.clipboardSuggestionTimeoutSec)
            assertTrue(config.clipboardReturnAfterPaste)
            assertTrue(config.clipboardHideSensitive)
        }
    }

    @Test
    fun `clipboard numeric settings clamp finite integers only`() {
        for ((input, limit, timeout) in listOf(
            Triple("-100", 10, 5), Triple("500", 200, 120),
            Triple("50.0", 50, 50), Triple("1e100", 200, 120),
            Triple("true", 50, 30), Triple("null", 50, 30),
            Triple("{}", 50, 30), Triple("50.5", 50, 30),
        )) {
            val config = KeytaoAndroidImeConfig.parse("""{
              "clipboardHistoryLimit":$input, "clipboardSuggestionTimeoutSec":$input
            }""")
            assertEquals(input, limit, config.clipboardHistoryLimit)
            assertEquals(input, timeout, config.clipboardSuggestionTimeoutSec)
        }
    }

    @Test
    fun `clipboard explicit preferences survive persistence and partial runtime updates`() {
        val bundled = JSONObject("{}")
        val preferences = JSONObject("""{
          "clipboardHistoryEnabled":false, "clipboardHistoryLimit":125,
          "clipboardSuggestionEnabled":false, "clipboardSuggestionTimeoutSec":75,
          "clipboardReturnAfterPaste":false, "clipboardHideSensitive":false
        }""")
        val directory = Files.createTempDirectory("keytao-clipboard-settings").toFile()
        try {
            val file = directory.resolve("android_ime.json")
            val patch = preferences.keys().asSequence().associateWith { preferences.get(it) }
            assertTrue(KeytaoAndroidImeConfig.persistSettings(file, patch))
            assertTrue(KeytaoAndroidImeConfig.persistSettings(file, mapOf("keyPreviewEnabled" to false)))
            val config = KeytaoAndroidImeConfig.parseSources(bundled, file.readText(), bundled)
            assertFalse(config.clipboardHistoryEnabled)
            assertEquals(125, config.clipboardHistoryLimit)
            assertFalse(config.clipboardSuggestionEnabled)
            assertEquals(75, config.clipboardSuggestionTimeoutSec)
            assertFalse(config.clipboardReturnAfterPaste)
            assertFalse(config.clipboardHideSensitive)
            val partial = KeytaoAndroidImeConfig.parseSources(preferences, "{}", bundled)
            assertFalse(partial.clipboardHistoryEnabled)
            assertEquals(125, partial.clipboardHistoryLimit)
            assertFalse(partial.clipboardSuggestionEnabled)
            assertEquals(75, partial.clipboardSuggestionTimeoutSec)
            assertFalse(partial.clipboardReturnAfterPaste)
            assertFalse(partial.clipboardHideSensitive)
            val malformed = KeytaoAndroidImeConfig.parseSources(preferences, """{
              "clipboardHistoryEnabled":"false", "clipboardHistoryLimit":"125",
              "clipboardSuggestionEnabled":0, "clipboardSuggestionTimeoutSec":12.5,
              "clipboardReturnAfterPaste":{}, "clipboardHideSensitive":null
            }""", bundled)
            assertTrue(malformed.clipboardHistoryEnabled)
            assertEquals(50, malformed.clipboardHistoryLimit)
            assertTrue(malformed.clipboardSuggestionEnabled)
            assertEquals(30, malformed.clipboardSuggestionTimeoutSec)
            assertTrue(malformed.clipboardReturnAfterPaste)
            assertTrue(malformed.clipboardHideSensitive)
        } finally {
            directory.deleteRecursively()
        }
    }

    @Test
    fun `shared navigation commands survive parsing with safe target fallbacks`() {
        val config = KeytaoAndroidImeConfig.parse("""{
          "rows": [[
            {"label":"返回","action":{"type":"keyboardMode","value":"back"}},
            {"label":"符号","action":{"type":"keyboardMode","value":"symbols:last"}},
            {"label":"Emoji","action":{"type":"keyboardMode","value":"emoji:last"}},
            {"label":"短语","action":{"type":"panel","value":"phrases"}},
            {"label":"剪贴板","action":{"type":"panel","value":"clipboard"}}
          ]],
          "layers":{"symbols_emoji_face":[[{"label":"😀","value":"😀"}]]}
        }""")
        assertEquals(listOf("back", "symbols:last", "emoji:last", "phrases", "clipboard"), config.rows.single().map { it.action.value })
        assertEquals("symbols", config.normalizedLayer("symbols:last"))
        assertEquals("symbols_emoji_face", config.normalizedLayer("emoji:last"))
        assertEquals("letters", config.normalizedLayer("back"))
        assertEquals("letters", config.normalizedLayer("unknown:last"))
    }

    @Test
    fun `symbol auto return and phrases preserve defaults empty lists and runtime overrides`() {
        val bundled = JSONObject("""{"rows":[[{"label":"q","value":"q"}]]}""")
        val defaults = KeytaoAndroidImeConfig.parse(bundled.toString())
        assertFalse(defaults.symbolAutoReturn)
        assertEquals(listOf("谢谢", "好的", "收到", "稍等", "我在路上"), defaults.phrases)
        val directory = Files.createTempDirectory("keytao-shared-keyboard-settings").toFile()
        try {
            val file = directory.resolve("android_ime.json")
            for (enabled in listOf(true, false)) {
                val phrases = if (enabled) listOf("自定义", "收到") else emptyList()
                assertTrue(KeytaoAndroidImeConfig.persistSettings(file, mapOf(
                    "symbolAutoReturn" to enabled,
                    "phrases" to JSONArray(phrases),
                )))
                val config = KeytaoAndroidImeConfig.parseSources(bundled, file.readText(), bundled)
                assertEquals(enabled, config.symbolAutoReturn)
                assertEquals(phrases, config.phrases)
            }
            val malformed = KeytaoAndroidImeConfig.parseSources(
                bundled, """{"symbolAutoReturn":{},"phrases":[42]}""", bundled,
            )
            assertFalse(malformed.symbolAutoReturn)
            assertEquals(defaults.phrases, malformed.phrases)
        } finally {
            directory.deleteRecursively()
        }
    }

    @Test
    fun `every historical default is refreshed even with an unrelated seed history`() {
        val bundledHash = "0".repeat(64)
        val unrelatedSeed = setOf("1".repeat(64))
        for (hash in KeytaoAndroidImeConfig.historicalDefaultKeyboardHashes) {
            assertTrue(KeytaoAndroidImeConfig.shouldRefreshDefaultKeyboard(hash, bundledHash, unrelatedSeed))
        }
        assertFalse(KeytaoAndroidImeConfig.shouldRefreshDefaultKeyboard("2".repeat(64), bundledHash, unrelatedSeed))
        assertFalse(KeytaoAndroidImeConfig.shouldRefreshDefaultKeyboard(bundledHash, bundledHash, unrelatedSeed))
    }

    @Test
    fun `single hash seeds remain readable and upgrades retain every seeded default`() {
        val directory = Files.createTempDirectory("keytao-keyboard-seeds").toFile()
        try {
            val file = directory.resolve("keyboard.yaml")
            val seed = directory.resolve(".keyboard.seed")
            KeytaoAndroidImeConfig.ensureDefaultKeyboardConfig(file, "first default")
            val firstHash = seed.readText()
            assertEquals(setOf(firstHash), KeytaoAndroidImeConfig.readKeyboardSeedHistory("$firstHash\n"))
            KeytaoAndroidImeConfig.ensureDefaultKeyboardConfig(file, "second default")
            assertEquals("second default", file.readText())
            val secondHistory = KeytaoAndroidImeConfig.readKeyboardSeedHistory(seed.readText())
            assertEquals(2, secondHistory.size)
            assertTrue(firstHash in secondHistory)
            file.writeText("first default")
            KeytaoAndroidImeConfig.ensureDefaultKeyboardConfig(file, "third default")
            assertEquals("third default", file.readText())
            assertEquals(3, KeytaoAndroidImeConfig.readKeyboardSeedHistory(seed.readText()).size)
        } finally {
            directory.deleteRecursively()
        }
    }

    @Test
    fun `edited layouts are kept until an explicit restore backs them up`() {
        val directory = Files.createTempDirectory("keytao-keyboard-restore").toFile()
        try {
            val file = directory.resolve("keyboard.yaml")
            KeytaoAndroidImeConfig.ensureDefaultKeyboardConfig(file, "first default")
            file.writeText("my edited layout")
            KeytaoAndroidImeConfig.ensureDefaultKeyboardConfig(file, "new default")
            assertEquals("my edited layout", file.readText())
            assertFalse(directory.resolve("keyboard.yaml.bak").exists())
            KeytaoAndroidImeConfig.ensureDefaultKeyboardConfig(file, "new default", restore = true)
            assertEquals("new default", file.readText())
            assertEquals("my edited layout", directory.resolve("keyboard.yaml.bak").readText())
            KeytaoAndroidImeConfig.ensureDefaultKeyboardConfig(file, "new default", restore = true)
            assertEquals("my edited layout", directory.resolve("keyboard.yaml.bak").readText())
        } finally {
            directory.deleteRecursively()
        }
    }

    @Test
    fun `resetting known defaults preserves the edited layout backup`() {
        val directory = Files.createTempDirectory("keytao-default-keyboard-restore").toFile()
        try {
            val file = directory.resolve("keyboard.yaml")
            val backup = directory.resolve("keyboard.yaml.bak")
            KeytaoAndroidImeConfig.ensureDefaultKeyboardConfig(file, "first default")
            KeytaoAndroidImeConfig.ensureDefaultKeyboardConfig(file, "new default")
            KeytaoAndroidImeConfig.ensureDefaultKeyboardConfig(file, "new default", restore = true)
            assertFalse(backup.exists())
            backup.writeText("my edited layout")
            file.writeText("first default")
            KeytaoAndroidImeConfig.ensureDefaultKeyboardConfig(file, "new default", restore = true)
            assertEquals("new default", file.readText())
            assertEquals("my edited layout", backup.readText())
            directory.resolve(".keyboard.seed").delete()
            KeytaoAndroidImeConfig.ensureDefaultKeyboardConfig(file, "new default", restore = true)
            assertEquals("my edited layout", backup.readText())
        } finally {
            directory.deleteRecursively()
        }
    }

    @Test
    fun `blank layouts are reseeded without replacing an existing backup`() {
        val directory = Files.createTempDirectory("keytao-blank-keyboard").toFile()
        try {
            val file = directory.resolve("keyboard.yaml")
            val backup = directory.resolve("keyboard.yaml.bak")
            backup.writeText("my edited layout")
            for (layout in listOf("", " \n\t\r\n")) {
                file.writeText(layout)
                KeytaoAndroidImeConfig.ensureDefaultKeyboardConfig(file, "new default")
                assertEquals("new default", file.readText())
                assertEquals("my edited layout", backup.readText())
                assertEquals(1, KeytaoAndroidImeConfig.readKeyboardSeedHistory(directory.resolve(".keyboard.seed").readText()).size)
            }
        } finally {
            directory.deleteRecursively()
        }
    }

    @Test
    fun `valid unknown layouts without a seed are kept`() {
        val directory = Files.createTempDirectory("keytao-unknown-keyboard").toFile()
        try {
            val file = directory.resolve("keyboard.yaml")
            for (layout in listOf("unknown keyboard layout", "rows: [[{label: q, value: q}]]\n")) {
                file.writeText(layout)
                KeytaoAndroidImeConfig.ensureDefaultKeyboardConfig(file, "new default")
                assertEquals(layout, file.readText())
                assertFalse(directory.resolve(".keyboard.seed").exists())
            }
        } finally {
            directory.deleteRecursively()
        }
    }

    @Test
    fun `toolbar hides clipboard from saved and fallback orders only while history is disabled`() {
        val config = KeytaoAndroidImeConfig.parse("""{
          "clipboardHistoryEnabled":false,
          "toolbarActionOrder":["emoji","clipboard","rime","language"]
        }""")
        val expectedOrder = listOf("emoji", "rime", "language")
        assertEquals(expectedOrder, config.visibleToolbarActionIds(config.toolbarActionOrder))
        assertEquals(expectedOrder, config.visibleToolbarActionIds(expectedOrder + "clipboard"))
        assertEquals(
            KeytaoAndroidImeConfig.defaultSymbolToolbarActionOrder,
            config.visibleToolbarActionIds(KeytaoAndroidImeConfig.defaultSymbolToolbarActionOrder),
        )
        assertEquals(
            config.toolbarActionOrder,
            config.copy(clipboardHistoryEnabled = true).visibleToolbarActionIds(config.toolbarActionOrder),
        )
    }

    @Test
    fun `unseen toolbar actions enter their default position without reordering known actions`() {
        val saved = listOf("emoji", "rime", "clipboard", "language", "layout")
        val (order, pinned) = KeytaoAndroidImeConfig.mergeToolbarCustomization(saved, 3, saved.toSet())
        assertEquals(listOf("emoji", "rime", "ai", "editor", "clipboard", "language", "layout"), order)
        assertEquals(saved, order.filterNot { it == "ai" || it == "editor" })
        assertEquals(5, pinned)
        assertEquals(order to pinned, KeytaoAndroidImeConfig.mergeToolbarCustomization(order, pinned, order.toSet()))
    }

    @Test
    fun `new toolbar actions outside the pinned area stay in more and known missing actions append`() {
        val defaults = listOf("rime", "language", "clipboard", "emoji")
        val saved = listOf("language", "rime", "clipboard")
        val (order, pinned) = KeytaoAndroidImeConfig.mergeToolbarCustomization(saved, 2, saved.toSet(), defaults)
        assertEquals(listOf("language", "rime", "clipboard", "emoji"), order)
        assertEquals(2, pinned)
        val seen = setOf("rime", "language", "clipboard", "emoji")
        assertEquals(
            listOf("language", "clipboard", "emoji", "rime") to 2,
            KeytaoAndroidImeConfig.mergeToolbarCustomization(listOf("language", "clipboard", "emoji"), 2, seen, defaults),
        )
    }

    @Test
    fun `toolbar migration persists seen actions and keeps symbol pinning independent`() {
        val directory = Files.createTempDirectory("keytao-toolbar-upgrade").toFile()
        try {
            val file = directory.resolve("android_ime.json")
            file.writeText("""{
              "toolbarActionOrder": ["emoji", "rime", "clipboard", "language", "layout"],
              "toolbarPinnedCount": 3
            }""")
            val migrated = KeytaoAndroidImeConfig.migrateToolbarCustomization(
                file, file.readText(), KeytaoAndroidImeConfig.parse(file.readText()),
            )
            assertEquals(listOf("emoji", "rime", "ai", "editor", "clipboard", "language", "layout"), migrated.toolbarActionOrder)
            assertEquals(5, migrated.toolbarPinnedCount)
            assertEquals(KeytaoAndroidImeConfig.defaultSymbolToolbarActionOrder, migrated.toolbarSymbolActionOrder)
            assertEquals(6, migrated.toolbarSymbolPinnedCount)
            val persisted = JSONObject(file.readText())
            val seen = persisted.getJSONArray("toolbarSeenActionIds")
            assertEquals(11, seen.length())
            val reloaded = KeytaoAndroidImeConfig.migrateToolbarCustomization(
                file, file.readText(), KeytaoAndroidImeConfig.parse(file.readText()),
            )
            assertEquals(migrated.toolbarActionOrder, reloaded.toolbarActionOrder)
            assertEquals(migrated.toolbarPinnedCount, reloaded.toolbarPinnedCount)
            assertEquals(migrated.toolbarSymbolActionOrder, reloaded.toolbarSymbolActionOrder)
            assertEquals(migrated.toolbarSymbolPinnedCount, reloaded.toolbarSymbolPinnedCount)
        } finally {
            directory.deleteRecursively()
        }
    }

    @Test
    fun `mixed legacy toolbar orders insert new actions at each visible default index`() {
        val json = """{
          "toolbarActionOrder": ["rime", "chinese", "english", "numbers", "letters", "layout", "language", "clipboard", "emoji"],
          "toolbarPinnedCount": 3
        }"""
        val migrated = KeytaoAndroidImeConfig.migrateToolbarCustomization(null, json, KeytaoAndroidImeConfig.parse(json))
        assertEquals(listOf("rime", "layout", "ai", "editor", "language", "clipboard", "emoji"), migrated.toolbarActionOrder)
        assertEquals(5, migrated.toolbarPinnedCount)
        assertEquals(KeytaoAndroidImeConfig.defaultSymbolToolbarActionOrder, migrated.toolbarSymbolActionOrder)
        assertEquals(3, migrated.toolbarSymbolPinnedCount)
    }

    @Test
    fun `mnemonic hints default off and persist runtime overrides in both directions`() {
        val bundled = JSONObject("""{ "rows": [[{ "label": "q", "value": "q" }]] }""")
        assertEquals(false, KeytaoAndroidImeConfig.parse(bundled.toString()).mnemonicHintsEnabled)
        val directory = Files.createTempDirectory("keytao-mnemonic-settings").toFile()
        try {
            val file = directory.resolve("android_ime.json")
            for (enabled in listOf(true, false)) {
                assertTrue(KeytaoAndroidImeConfig.persistSettings(file, mapOf("mnemonicHintsEnabled" to enabled)))
                assertEquals(enabled, KeytaoAndroidImeConfig.parse(file.readText()).mnemonicHintsEnabled)
                val config = KeytaoAndroidImeConfig.parseSources(
                    userKeyboard = JSONObject(bundled.toString()).put("mnemonicHintsEnabled", !enabled),
                    userJson = file.readText(),
                    defaultRoot = bundled,
                )
                assertEquals(enabled, config.mnemonicHintsEnabled)
                assertEquals("q", config.rows.single().single().value)
            }
        } finally {
            directory.deleteRecursively()
        }
    }

    @Test
    fun `embedded composition defaults off, rejects unreadable values, ignores theme yaml, and preserves unknown keys`() {
        val bundled = JSONObject("""{ "rows": [[{ "label": "q", "value": "q" }]] }""")
        assertEquals(false, KeytaoAndroidImeConfig.parse(bundled.toString()).embeddedComposition)
        val directory = Files.createTempDirectory("keytao-embedded-settings").toFile()
        try {
            // Theme trap: theme.yaml carrying embeddedComposition: true must not affect phone config.
            directory.resolve("theme.yaml").writeText("version: 2\nui:\n  embeddedComposition: true\n")
            val file = directory.resolve("android_ime.json")
            for (raw in listOf(
                """{}""",
                """{"embeddedComposition": null}""",
                """{"embeddedComposition": "true"}""",
                """{"embeddedComposition": 1}""",
                """{"embeddedComposition": []}""",
                """{"embeddedComposition": {}}""",
            )) {
                val parsed = KeytaoAndroidImeConfig.parseSources(
                    userKeyboard = JSONObject(bundled.toString()).put("embeddedComposition", true),
                    userJson = raw,
                    defaultRoot = bundled,
                )
                assertEquals("Expected false for $raw", false, parsed.embeddedComposition)
            }
            assertEquals(
                false,
                KeytaoAndroidImeConfig.parseSources(
                    userKeyboard = JSONObject(bundled.toString()).put("embeddedComposition", true),
                    userJson = null,
                    defaultRoot = bundled,
                ).embeddedComposition,
            )
            file.writeText("""{"unknownKeep": {"flag": 7}}""")
            for (enabled in listOf(true, false)) {
                assertTrue(KeytaoAndroidImeConfig.persistSettings(file, mapOf("embeddedComposition" to enabled)))
                val saved = JSONObject(file.readText())
                assertEquals(enabled, saved.getBoolean("embeddedComposition"))
                assertEquals(7, saved.getJSONObject("unknownKeep").getInt("flag"))
                val config = KeytaoAndroidImeConfig.parseSources(
                    userKeyboard = JSONObject(bundled.toString()).put("embeddedComposition", !enabled),
                    userJson = file.readText(),
                    defaultRoot = bundled,
                )
                assertEquals(enabled, config.embeddedComposition)
            }
        } finally {
            directory.deleteRecursively()
        }
    }

    @Test
    fun `keyboard and runtime files retain bundled row fallback`() {
        val bundled = JSONObject(
            """
            {
              "rows": [[{ "label": "bundled-letter", "value": "a" }]],
              "numberRows": [[{ "label": "bundled-number", "value": "1" }]],
              "symbolRows": [[{ "label": "bundled-symbol", "value": "!" }]]
            }
            """.trimIndent()
        )
        // Without a resolved keyboard, runtime settings still inherit rows from the bundle.
        val runtimeOnly = KeytaoAndroidImeConfig.parseSources(
            userKeyboard = null,
            userJson = """{ "keyPreviewEnabled": false }""",
            defaultRoot = bundled,
        )
        assertEquals("bundled-letter", runtimeOnly.rows.single().single().label)
        assertEquals("bundled-number", runtimeOnly.numberRows.single().single().label)
        assertEquals("bundled-symbol", runtimeOnly.symbolRows.single().single().label)
        assertEquals(false, runtimeOnly.keyPreviewEnabled)

        // With a resolved keyboard, no layer is ever pulled from the bundle.
        val resolved = KeytaoAndroidImeConfig.parseSources(
            userKeyboard = JSONObject("""{ "height": 270, "rows": [[{ "label": "own", "value": "x" }]] }"""),
            userJson = """{ "keyPreviewEnabled": false }""",
            defaultRoot = bundled,
        )
        assertEquals("own", resolved.rows.single().single().label)
        assertTrue(resolved.numberRows.isEmpty())
        assertTrue(resolved.symbolRows.isEmpty())
        assertEquals(270, resolved.keyboardHeightDp)
        assertEquals(false, resolved.keyPreviewEnabled)
    }

    @Test
    fun `parse config keeps key hints and swipe page commands`() {
        val config = KeytaoAndroidImeConfig.parse(
            """
            {
              "keyboardHeightDp": 280,
              "candidateBarHeightDp": 58,
              "keyboardBottomInsetDp": 32,
              "swipeThresholdDp": 30,
              "rows": [
                [
                  {
                "label": "空格",
                "hint": "主题",
                "weight": 4.5,
                "style": "accent",
                "rimeValue": ";w",
                "action": { "type": "space" },
                "longPress": { "type": "directInput", "value": "！" },
                "asciiLongPress": { "type": "directInput", "value": "!" },
                "swipeUp": { "type": "openPage", "value": "theme" },
                "swipeDown": { "type": "keyboardPicker" }
              }
                ]
              ]
            }
            """.trimIndent()
        )

        val key = config.rows.single().single()
        assertEquals(32, config.keyboardBottomInsetDp)
        assertEquals("空格", key.label)
        assertEquals("主题", key.hint)
        assertEquals(4.5f, key.weight)
        assertEquals("accent", key.style)
        assertEquals(";w", key.rimeValue)
        assertEquals(KeyCommandTypes.SPACE, key.action.type)
        assertEquals(KeyCommandTypes.DIRECT_INPUT, key.longPress?.type)
        assertEquals("！", key.longPress?.value)
        assertEquals(KeyCommandTypes.DIRECT_INPUT, key.asciiLongPress?.type)
        assertEquals("!", key.asciiLongPress?.value)
        assertEquals(KeyCommandTypes.OPEN_PAGE, key.swipeUp?.type)
        assertEquals("theme", key.swipeUp?.value)
        assertEquals(KeyCommandTypes.KEYBOARD_PICKER, key.swipeDown?.type)
    }

    @Test
    fun `parse config falls back to input command from value`() {
        val config = KeytaoAndroidImeConfig.parse(
            """
            {
              "rows": [[{ "label": "a", "value": "a" }]]
            }
            """.trimIndent()
        )

        val key = config.rows.single().single()
        assertEquals(KeyCommandTypes.INPUT, key.action.type)
        assertEquals("a", key.action.value)
        assertNull(key.swipeUp)
        assertEquals(5, config.toolbarPinnedCount)
    }

    @Test
    fun `parse config keeps long press command`() {
        val config = KeytaoAndroidImeConfig.parse(
            """
            {
              "rows": [[{
                "label": "中",
                "action": { "type": "mode" },
                "longPress": { "type": "openPage", "value": "settings" }
              }]]
            }
            """.trimIndent()
        )

        val key = config.rows.single().single()
        assertEquals(KeyCommandTypes.MODE, key.action.type)
        assertEquals(KeyCommandTypes.OPEN_PAGE, key.longPress?.type)
        assertEquals("settings", key.longPress?.value)
    }

    @Test
    fun `parse config keeps more keys and clamps interaction settings`() {
        val config = KeytaoAndroidImeConfig.parse(
            """
            {
              "keyPreviewEnabled": false,
              "longPressDelayMs": 900,
              "deleteSpeed": "fast",
              "keySoundEnabled": false,
              "keySoundVolume": 120,
              "keyHintVisible": false,
              "flickKeysEnabled": false,
              "numberRowEnabled": true,
              "candidateFontScale": 1.8,
              "doubleSpacePeriodEnabled": false,
              "rows": [[{
                "label": "，",
                "value": "，",
                "alternates": [
                  { "label": "！", "value": "！" },
                  { "label": "？", "action": { "type": "directInput", "value": "？" } },
                  { "label": "、", "rimeValue": ";d" }
                ],
                "asciiAlternates": [
                  { "label": "!", "action": { "type": "input", "value": "1", "fallbackValue": "!" } }
                ]
              }]]
            }
            """.trimIndent()
        )

        val key = config.rows.single().single()
        assertEquals(false, config.keyPreviewEnabled)
        assertEquals(700L, config.longPressDelayMs)
        assertEquals("fast", config.deleteSpeed)
        assertEquals(false, config.keySoundEnabled)
        assertEquals(100, config.keySoundVolume)
        assertEquals(false, config.keyHintVisible)
        assertEquals(false, config.flickKeysEnabled)
        assertEquals(true, config.numberRowEnabled)
        assertEquals(1.4f, config.candidateFontScale)
        assertEquals(false, config.doubleSpacePeriodEnabled)
        assertEquals(config.keyboardHeightDp * 2f, config.effectiveKeyboardHeightDp)
        assertEquals(listOf("！", "？", "、"), key.alternates.map { it.label })
        assertEquals(KeyCommandTypes.DIRECT_INPUT, key.alternates[1].action.type)
        assertEquals(KeyCommandTypes.RIME_INPUT, key.alternates[2].action.type)
        assertEquals(";d", key.alternates[2].action.value)
        assertEquals("、", key.alternates[2].action.fallbackValue)
        assertEquals(listOf("!"), key.asciiAlternates.map { it.label })
        val asciiAlternate = key.asciiAlternates.single()
        assertEquals(true, asciiAlternate.hasExplicitAction)
        assertEquals(KeyCommandTypes.INPUT, asciiAlternate.action.type)
        assertEquals("1", asciiAlternate.action.value)
        assertEquals("!", asciiAlternate.action.fallbackValue)
    }

    @Test
    fun `parse config keeps backspace mode and toolbar customization`() {
        val config = KeytaoAndroidImeConfig.parse(
            """
            {
              "englishMode": "schema",
              "backspaceGestureMode": "selectThenDelete",
              "toolbarActionOrder": ["emoji", "clipboard", "emoji", " settings "],
              "toolbarPinnedCount": 3,
              "rows": [[{ "label": "a", "value": "a" }]]
            }
            """.trimIndent()
        )

        assertEquals("schema", config.englishMode)
        assertEquals("selectThenDelete", config.backspaceGestureMode)
        assertEquals(listOf("emoji", "clipboard"), config.toolbarActionOrder)
        assertEquals(3, config.toolbarPinnedCount)
    }

    @Test
    fun `English mode defaults invalid values to ASCII`() {
        fun parseMode(field: String): KeytaoAndroidImeConfig = KeytaoAndroidImeConfig.parse(
            """
            {
              $field
              "rows": [[{ "label": "a", "value": "a" }]]
            }
            """.trimIndent()
        )

        assertEquals("schema", parseMode("").englishMode)
        assertEquals("ascii", parseMode("\"englishMode\": \"ascii\",").englishMode)
        assertEquals("ascii", parseMode("\"englishMode\": \"auto\",").englishMode)
        assertEquals("schema", parseMode("\"englishMode\": \"SCHEMA\",").englishMode)
    }

    @Test
    fun `keyboard height scale accepts five percent steps and otherwise falls back`() {
        fun parseScale(value: String?): KeytaoAndroidImeConfig {
            val field = value?.let { "\"keyboardHeightScale\": $it," }.orEmpty()
            return KeytaoAndroidImeConfig.parse(
                """
                {
                  $field
                  "keyboardHeightDp": 200,
                  "candidateBarHeightDp": 52,
                  "rows": [[{ "label": "a", "value": "a" }]]
                }
                """.trimIndent()
            )
        }

        assertEquals(100, parseScale(null).keyboardHeightScale)
        assertEquals(85, parseScale("85").keyboardHeightScale)
        assertEquals(130, parseScale("130").keyboardHeightScale)
        assertEquals(100, parseScale("84").keyboardHeightScale)
        assertEquals(100, parseScale("135").keyboardHeightScale)
        assertEquals(100, parseScale("87").keyboardHeightScale)
        assertEquals(100, parseScale("105.5").keyboardHeightScale)
        assertEquals(100, parseScale("\"105\"").keyboardHeightScale)

        val scaled = parseScale("130")
        assertEquals(260f, scaled.effectiveKeyboardHeightDp)
        assertEquals(1.3f, scaled.keyboardHeightScaleFactor)
        assertEquals(52, scaled.candidateBarHeightDp)
        assertEquals(54f, scaled.maxKeyHeightDp)
    }

    @Test
    fun `parse config keeps ascii variants and symbol rows`() {
        val config = KeytaoAndroidImeConfig.parse(
            """
            {
              "rows": [[{ "label": "，", "value": "，", "asciiLabel": ",", "asciiValue": "," }]],
              "symbolRows": [[{ "label": "【", "value": "【", "asciiLabel": "[", "asciiValue": "[" }]]
            }
            """.trimIndent()
        )

        val key = config.rows.single().single()
        assertEquals("，", key.label)
        assertEquals(",", key.asciiLabel)
        assertEquals(",", key.asciiValue)

        val symbolKey = config.symbolRows.single().single()
        assertEquals("【", symbolKey.label)
        assertEquals("[", symbolKey.asciiLabel)
        assertEquals("[", symbolKey.asciiValue)
    }

    @Test
    fun `parse config normalizes old punctuation and number symbol switch`() {
        val config = KeytaoAndroidImeConfig.parse(
            """
            {
              "rows": [[
                { "label": "，", "value": "，" },
                { "label": "。", "value": "。" }
              ]],
              "numberRows": [[
                { "label": "#+=", "value": "#+=" }
              ]]
            }
            """.trimIndent()
        )

        val comma = config.rows.single()[0]
        assertEquals(",", comma.asciiLabel)
        assertEquals(",", comma.asciiValue)

        val period = config.rows.single()[1]
        assertEquals(".", period.asciiLabel)
        assertEquals(".", period.asciiValue)

        val symbolSwitch = config.numberRows.single().single()
        assertEquals(KeyCommandTypes.KEYBOARD_MODE, symbolSwitch.action.type)
        assertEquals("symbols:last", symbolSwitch.action.value)
    }

    @Test
    fun `parse config keeps custom keyboard layers`() {
        val config = KeytaoAndroidImeConfig.parse(
            """
            {
              "rows": [[{ "label": "a", "value": "a" }]],
              "layers": {
                "emoji": [[{ "label": "🙂", "value": "🙂" }]]
              }
            }
            """.trimIndent()
        )

        assertEquals(true, config.hasLayer("emoji"))
        assertEquals("🙂", config.rowsForLayer("emoji").single().single().label)
        assertEquals("letters", config.normalizedLayer("missing"))
    }

    @Test
    fun `parse config keeps independent floating profiles and scales geometry`() {
        val config = KeytaoAndroidImeConfig.parse(
            """
            {
              "keyboardHeightDp": 300,
              "candidateBarHeightDp": 60,
              "horizontalGapDp": 6,
              "floating": {
                "margin": 10,
                "portrait": { "enabled": true, "scale": 0.8 },
                "landscape": { "enabled": false, "scale": 92 }
              },
              "rows": [[{ "label": "a", "value": "a" }]]
            }
            """.trimIndent()
        )

        assertEquals(10f, config.floating.marginDp)
        assertEquals(true, config.floating.portrait.enabled)
        assertEquals(0.8f, config.floating.portrait.scale)
        assertEquals(false, config.floating.landscape.enabled)
        assertEquals(0.92f, config.floating.landscape.scale)

        val scaled = config.scaledForFloating(config.floating.portrait)
        assertEquals(240, scaled.keyboardHeightDp)
        assertEquals(48, scaled.candidateBarHeightDp)
        assertEquals(4.8f, scaled.horizontalGapDp)
    }

    @Test
    fun `landscape floating config supports forty five percent width with readable height`() {
        val config = KeytaoAndroidImeConfig.parse(
            """
            {
              "keyboardHeightDp": 300,
              "candidateBarHeightDp": 60,
              "horizontalGapDp": 6,
              "verticalGapDp": 5,
              "floating": {
                "landscape": { "enabled": true, "scale": 0.42 }
              },
              "rows": [[{ "label": "a", "value": "a" }]]
            }
            """.trimIndent()
        )

        assertEquals(0.45f, config.floating.landscape.scale)

        val scaled = config.scaledForFloating(config.floating.landscape, isLandscape = true)
        assertEquals(180, scaled.keyboardHeightDp)
        assertEquals(36, scaled.candidateBarHeightDp)
        assertEquals(2.7f, scaled.horizontalGapDp, 0.0001f)
        assertEquals(3f, scaled.verticalGapDp, 0.0001f)
    }

    @Test
    fun `default m long press goes through rime input path`() {
        val config = KeytaoAndroidImeConfig.parse("""{ "rows": [] }""")
        val mKey = config.rows
            .flatten()
            .first { it.label == "m" }

        assertEquals("=", mKey.hint)
        assertEquals(KeyCommandTypes.INPUT, mKey.longPress?.type)
        assertEquals("=", mKey.longPress?.value)
    }

    @Test
    fun `bundled and default qwerty rows map x c v long press to edit commands and show common symbols`() {
        val configs = listOf(
            "bundled" to KeytaoAndroidImeConfig.parse(
                java.io.File("src/main/res/raw/keytao_android_ime.json").readText(),
            ),
            "defaultRows" to KeytaoAndroidImeConfig.parse("""{ "rows": [] }"""),
        )
        val expected = listOf(
            Triple("x", "✂", "cut" to "/"),
            Triple("c", "❐", "copy" to ":"),
            Triple("v", "▣", "paste" to ";"),
        )
        for ((source, config) in configs) {
            val keys = config.rows.flatten().associateBy { it.label }
            for ((label, hint, cmds) in expected) {
                val (verb, symbol) = cmds
                val key = keys.getValue(label)
                assertEquals("$source $label hint", hint, key.hint)
                assertEquals("$source $label longPress", KeyCommand.edit(verb), key.longPress)
                assertEquals("$source $label swipeUp", KeyCommand.input(symbol), key.swipeUp)
            }
            for ((label, symbol) in listOf("a" to "@", "s" to "#", "d" to "%", "f" to "/", "g" to ":", "h" to "~", "z" to "-")) {
                val key = keys.getValue(label)
                assertEquals("$source $label hint", symbol, key.hint)
                assertEquals("$source $label longPress", KeyCommand.directInput(symbol), key.longPress)
                assertNull("$source $label swipeUp follows the long press", key.swipeUp)
            }
            for (choices in listOf(keys.getValue("a").alternates, keys.getValue("a").asciiAlternates)) {
                assertEquals("$source a choices", listOf("@", "全选"), choices.take(2).map { it.label })
                assertEquals(
                    "$source a commands",
                    listOf(KeyCommand.directInput("@"), KeyCommand.edit("selectAll")),
                    choices.take(2).map { it.action },
                )
                assertTrue("$source a explicit", choices.take(2).all { it.hasExplicitAction })
            }

            val cAlt = keys.getValue("c").asciiAlternates
            assertEquals("$source c first asciiAlternate label", "复制", cAlt.first().label)
            assertTrue("$source c first asciiAlternate explicit", cAlt.first().hasExplicitAction)
            assertEquals("$source c first asciiAlternate action", KeyCommand.edit("copy"), cAlt.first().action)
            assertEquals("$source c second asciiAlternate", ":", cAlt[1].value)
        }
    }

    @Test
    fun `default height fitting counts rows gaps rather than rows plus one`() {
        val standard = KeytaoAndroidImeConfig.parse(
            java.io.File("src/main/res/raw/keytao_android_ime.json").readText(),
        )
        val phone = standard.fittedToDefaultHeight(screenHeightDp = 667, wide = false)
        // total=252, bar=50 -> kb=202; 4 rows * 48 = 192; 10 / 4 = 2.5 (was 10 / 5 = 2.0).
        assertEquals(2.5f, phone.verticalGapDp, 0.001f)
        val landscape = standard.fittedToCompactLandscape(screenHeightDp = 375)
        val expectedGap = minOf(standard.verticalGapDp * (landscape.effectiveKeyboardHeightDp / standard.effectiveKeyboardHeightDp), (landscape.effectiveKeyboardHeightDp - 4 * 36f) / 4f)
        assertEquals(expectedGap, landscape.verticalGapDp, 0.1f)
    }

    @Test
    fun `key gapLeft and gapRight parse in 0 to 3 across rows and asciiRows and drop invalid values`() {
        val config = KeytaoAndroidImeConfig.parse(
            """
            {
              "rows": [[
                {"label": "a", "value": "a", "gapLeft": 0.5, "gapRight": 1},
                {"label": "b", "value": "b", "gapLeft": -2, "gapRight": 9},
                {"label": "c", "value": "c", "gapLeft": "bad", "gapRight": null}
              ]],
              "asciiRows": [[
                {"label": "t", "value": "t", "gapRight": 1.2}
              ]]
            }
            """.trimIndent(),
        )
        val row = config.rows.single()
        assertEquals(0.5f, row[0].gapLeft, 0.0001f)
        assertEquals(1f, row[0].gapRight, 0.0001f)
        assertEquals(2.5f, row[0].slotWeight, 0.0001f)
        assertEquals(0f, row[1].gapLeft, 0.0001f)
        assertEquals(3f, row[1].gapRight, 0.0001f)
        assertEquals(0f, row[2].gapLeft, 0.0001f)
        assertEquals(0f, row[2].gapRight, 0.0001f)
        assertEquals(1.2f, config.asciiRows.single().single().gapRight, 0.0001f)
    }

    @Test
    fun `M4 and M6 empty keyboard yaml stays untouched when last-good or own keyboard exists and restore clears last-good`() {
        val dir = Files.createTempDirectory("keytao-empty-kb-test").toFile()
        try {
            val kbFile = File(dir, "keyboard.yaml")
            val lastGood = File(dir, ".keyboard.last-good.json")
            val defaultYaml = "version: 2\nrows:\n  - - { label: q, value: q }\n"

            // Case 1: empty keyboard.yaml with .keyboard.last-good.json must NOT be overwritten.
            kbFile.writeText("")
            lastGood.writeText("""{"id":"my.own"}""")
            KeytaoAndroidImeConfig.ensureDefaultKeyboardConfig(kbFile, defaultYaml, restore = false)
            assertEquals("", kbFile.readText())
            assertTrue(lastGood.isFile)

            // Case 2: empty keyboard.yaml with an own keyboard in keyboards/ must NOT be overwritten.
            lastGood.delete()
            val kbDir = File(dir, "keyboards").apply { mkdirs() }
            File(kbDir, "my.own.yaml").writeText("version: 2\nmeta:\n  id: my.own\n")
            kbFile.writeText("   \n")
            KeytaoAndroidImeConfig.ensureDefaultKeyboardConfig(kbFile, defaultYaml, restore = false)
            assertEquals("   \n", kbFile.readText())

            // Case 3: explicit restore=true overwrites keyboard.yaml AND removes stale .keyboard.last-good.json.
            lastGood.writeText("""{"id":"my.own"}""")
            KeytaoAndroidImeConfig.ensureDefaultKeyboardConfig(kbFile, defaultYaml, restore = true)
            assertEquals(defaultYaml, kbFile.readText())
            assertFalse(lastGood.exists())

            // Case 4: empty keyboard.yaml with neither last-good nor own keyboard is seeded.
            File(kbDir, "my.own.yaml").delete()
            kbFile.writeText("")
            KeytaoAndroidImeConfig.ensureDefaultKeyboardConfig(kbFile, defaultYaml, restore = false)
            assertEquals(defaultYaml, kbFile.readText())
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun `M8 and Small 1 empty asciiRows falls back to rows, parseKeyStack skips missing label, phraseList keeps valid strings`() {
        val config = KeytaoAndroidImeConfig.parse(
            """
            {
              "phrases": ["保留", 123],
              "rows": [[
                {
                  "label": "自",
                  "value": "z",
                  "stack": [
                    {"bad": 1},
                    {"label": 999},
                    {"label": "堆A", "value": "A"}
                  ]
                }
              ]]
            }
            """.trimIndent(),
        )
        assertEquals(listOf("保留"), config.phrases)
        assertEquals(1, config.rows.single().single().stack.size)
        assertEquals("堆A", config.rows.single().single().stack.single().label)

        val clearedAscii = config.copy(asciiRows = emptyList())
        assertEquals("自", clearedAscii.rowsForLayer("letters", english = true).single().single().label)
    }
}
