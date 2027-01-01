package ink.rea.keytao_app

import java.io.File
import java.io.FileInputStream
import java.io.RandomAccessFile
import java.nio.file.Files
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.zip.GZIPInputStream
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test

class KeytaoImeUpgradeTest {
    private lateinit var root: File
    private lateinit var shared: File

    @Before fun setUp() {
        root = Files.createTempDirectory("keytao-ime-upgrade").toFile()
        shared = root.resolve("rime-data").apply { mkdirs() }
    }

    @After fun tearDown() {
        root.deleteRecursively()
    }

    @Test fun `APK upgrade refreshes existing shared data before stamping its version`() {
        shared.resolve("default.yaml").writeText("old")
        shared.resolve(".bundled-version").writeText("1/old")
        shared.resolve("obsolete.lua").writeText("removed from bundle")
        val userFile = root.resolve("keydo.custom.yaml").apply { writeText("user settings") }
        KeytaoImeEngine.refreshBundledSharedData(shared, "2/new") { staging ->
            assertEquals("1/old", shared.resolve(".bundled-version").readText())
            assertEquals("old", shared.resolve("default.yaml").readText())
            assertFalse(staging.resolve(".bundled-version").exists())
            staging.resolve("default.yaml").writeText("new")
            staging.resolve("lua").mkdirs()
            staging.resolve("lua/helper.lua").writeText("new lua")
        }
        assertEquals("new", shared.resolve("default.yaml").readText())
        assertEquals("new lua", shared.resolve("lua/helper.lua").readText())
        assertEquals("2/new", shared.resolve(".bundled-version").readText())
        assertFalse(shared.resolve("obsolete.lua").exists())
        assertEquals("user settings", userFile.readText())
        assertFalse(root.resolve(".rime-data.staging").exists())
        assertFalse(root.resolve(".rime-data.previous").exists())
        KeytaoImeEngine.refreshBundledSharedData(shared, "2/new") {
            fail("Matching bundled version must not be copied again")
        }
    }

    @Test fun `unstamped legacy shared data is copied again`() {
        shared.resolve("default.yaml").writeText("old")
        var copied = false
        KeytaoImeEngine.refreshBundledSharedData(shared, "2/new") { staging ->
            copied = true
            staging.resolve("default.yaml").writeText("new")
        }
        assertTrue(copied)
        assertEquals("new", shared.resolve("default.yaml").readText())
        assertEquals("2/new", shared.resolve(".bundled-version").readText())
    }

    @Test fun `failed copy keeps the old shared data and its version stamp`() {
        shared.resolve("default.yaml").writeText("old")
        shared.resolve(".bundled-version").writeText("1/old")
        try {
            KeytaoImeEngine.refreshBundledSharedData(shared, "2/new") { staging ->
                staging.resolve("default.yaml").writeText("partial")
                error("Copy failed")
            }
            fail("Copy error must propagate")
        } catch (_: IllegalStateException) {
            assertEquals("old", shared.resolve("default.yaml").readText())
            assertEquals("1/old", shared.resolve(".bundled-version").readText())
            assertFalse(root.resolve(".rime-data.staging").exists())
        }
    }

    @Test fun `missing default prevents a successful version stamp`() {
        shared.resolve("default.yaml").writeText("old")
        shared.resolve(".bundled-version").writeText("1/old")
        try {
            KeytaoImeEngine.refreshBundledSharedData(shared, "2/new") { }
            fail("Missing shared data must not be stamped")
        } catch (_: IllegalStateException) {
            assertEquals("old", shared.resolve("default.yaml").readText())
            assertEquals("1/old", shared.resolve(".bundled-version").readText())
            assertFalse(root.resolve(".rime-data.staging").exists())
        }
    }

    @Test fun `interrupted replacement restores old data before retrying a failed copy`() {
        shared.resolve("default.yaml").writeText("old")
        shared.resolve(".bundled-version").writeText("1/old")
        assertTrue(shared.renameTo(root.resolve(".rime-data.previous")))
        root.resolve(".rime-data.staging").mkdirs()
        root.resolve(".rime-data.staging/default.yaml").writeText("partial")
        try {
            KeytaoImeEngine.refreshBundledSharedData(shared, "2/new") { staging ->
                assertFalse(staging.resolve("default.yaml").exists())
                error("Copy failed")
            }
            fail("Copy error must propagate")
        } catch (_: IllegalStateException) {
            assertEquals("old", shared.resolve("default.yaml").readText())
            assertEquals("1/old", shared.resolve(".bundled-version").readText())
            assertFalse(root.resolve(".rime-data.staging").exists())
            assertFalse(root.resolve(".rime-data.previous").exists())
        }
    }

    @Test fun `interrupted replacement without a stamp is copied again`() {
        shared.resolve("default.yaml").writeText("incomplete")
        root.resolve(".rime-data.previous").mkdirs()
        root.resolve(".rime-data.previous/default.yaml").writeText("old")
        KeytaoImeEngine.refreshBundledSharedData(shared, "2/new") { staging ->
            staging.resolve("default.yaml").writeText("new")
        }
        assertEquals("new", shared.resolve("default.yaml").readText())
        assertEquals("2/new", shared.resolve(".bundled-version").readText())
        assertFalse(root.resolve(".rime-data.previous").exists())
    }

    @Test fun `concurrent refreshes create the parent and copy shared data once`() {
        val target = root.resolve("new-parent/rime-data")
        val executor = Executors.newFixedThreadPool(8)
        val start = CountDownLatch(1)
        try {
            val attempts = (1..16).map {
                executor.submit<Boolean> {
                    check(start.await(5, TimeUnit.SECONDS))
                    var copied = false
                    KeytaoImeEngine.refreshBundledSharedData(target, "2/new") { staging ->
                        copied = true
                        staging.resolve("default.yaml").writeText("new")
                    }
                    copied
                }
            }
            start.countDown()
            assertEquals(1, attempts.count { it.get(5, TimeUnit.SECONDS) })
            assertEquals("new", target.resolve("default.yaml").readText())
            assertEquals("2/new", target.resolve(".bundled-version").readText())
            val lockFile = root.resolve("new-parent/.rime-data.lock")
            assertTrue(lockFile.isFile)
            RandomAccessFile(lockFile, "rw").use { probe ->
                val lock = probe.channel.tryLock()
                assertNotNull(lock)
                lock?.release()
            }
        } finally {
            start.countDown()
            executor.shutdownNow()
            executor.awaitTermination(5, TimeUnit.SECONDS)
        }
    }

    private fun loadUpgradeMatrix(): JSONObject {
        val candidates = listOf(
            File("../../crates/keytao-theme/testdata/upgrade-matrix.json.gz"),
            File("../../../crates/keytao-theme/testdata/upgrade-matrix.json.gz"),
            File("crates/keytao-theme/testdata/upgrade-matrix.json.gz"),
        )
        val gz = candidates.firstOrNull { it.isFile }
            ?: error("upgrade-matrix.json.gz not found from ${File(".").absolutePath}")
        assertTrue("compressed matrix must be <= 300 KB", gz.length() <= 300 * 1024)
        val text = GZIPInputStream(FileInputStream(gz)).bufferedReader(Charsets.UTF_8).use { it.readText() }
        return JSONObject(text)
    }

    @Test fun `permanent upgrade matrix from 3_0_4 and alpha 1 to 4 keeps own keyboards and phone settings`() {
        val matrix = loadUpgradeMatrix()
        val entries = matrix.getJSONArray("entries")
        assertEquals(5, entries.length())
        val bundledDefault = JSONObject(File("src/main/res/raw/keytao_android_ime.json").readText())

        for (i in 0 until entries.length()) {
            val entry = entries.getJSONObject(i)
            val version = entry.getString("version")
            val supportsGaps = entry.getBoolean("supportsGaps")
            val oldTyped = entry.getJSONObject("keyboard").getJSONObject("oldTyped")
            val phoneSettings = entry.getJSONObject("androidSettings")

            val config = KeytaoAndroidImeConfig.parseSources(oldTyped, phoneSettings.toString(), bundledDefault)

            assertEquals("$version id", oldTyped.getString("id"), config.keyboardId)
            assertEquals("$version name", oldTyped.getString("name"), config.keyboardName)
            assertEquals("$version numberRow", oldTyped.getString("numberRow"), config.numberRowMode)
            assertEquals("$version height", oldTyped.getDouble("height").toInt(), config.keyboardHeightDp)
            assertEquals("$version candidateBarHeight", oldTyped.getDouble("candidateBarHeight").toInt(), config.candidateBarHeightDp)
            assertEquals("$version horizontalGap", oldTyped.getDouble("horizontalGap").toFloat(), config.horizontalGapDp, 0.01f)
            assertEquals("$version verticalGap", oldTyped.getDouble("verticalGap").toFloat(), config.verticalGapDp, 0.01f)
            assertEquals("$version outerInset", oldTyped.getDouble("outerInset").toFloat(), config.outerInsetDp, 0.01f)
            assertEquals("$version maxKeyHeight", oldTyped.getDouble("maxKeyHeight").toFloat(), config.maxKeyHeightDp, 0.01f)

            val expectedFirstKey = oldTyped.getJSONArray("rows").getJSONArray(0).getJSONObject(0)
            val actualFirstKey = config.rows[0][0]
            assertEquals("$version letter label", expectedFirstKey.getString("label"), actualFirstKey.label)
            assertEquals("$version letter value", expectedFirstKey.getString("value"), actualFirstKey.value)
            assertEquals("$version letter weight", expectedFirstKey.getDouble("weight").toFloat(), actualFirstKey.weight, 0.01f)
            if (supportsGaps) {
                assertEquals("$version gapLeft", 0.25f, actualFirstKey.gapLeft, 0.01f)
                assertEquals("$version gapRight", 0.5f, actualFirstKey.gapRight, 0.01f)
            }
            assertEquals("$version swipeUp", "上", actualFirstKey.swipeUp?.value)
            assertEquals("$version swipeDown", "下", actualFirstKey.swipeDown?.value)
            assertEquals("$version swipeLeft", "左", actualFirstKey.swipeLeft?.value)
            assertEquals("$version swipeRight", "右", actualFirstKey.swipeRight?.value)
            assertEquals("$version longPress", "长", actualFirstKey.longPress?.value)
            assertEquals("$version alternates", listOf("备1", "备2"), actualFirstKey.alternates.map { it.label })

            // Number layer + stack + symbol layer.
            val numStackKey = config.numberRows[0].first { it.stack.isNotEmpty() }
            assertEquals("$version stack first", "±", numStackKey.stack[0].label)
            assertTrue("$version edited digit 壹", config.numberRows[0].any { it.label == "壹" && it.value == "壹" })
            assertTrue("$version edited symbol ※", config.symbolRows.flatten().any { it.label == "※" && it.value == "※" })

            // Phone settings in android_ime.json survive.
            assertFalse("$version haptics", config.hapticsEnabled)
            assertEquals("$version hapticIntensity", 68, config.hapticIntensity)
            assertEquals("$version enterKeyBehavior", "newline", config.enterKeyBehavior)
            assertFalse("$version keyPreviewEnabled", config.keyPreviewEnabled)
            assertEquals("$version longPressDelayMs", 420L, config.longPressDelayMs)
            assertEquals("$version keyboardHeightScale", 115, config.keyboardHeightScale)
            assertEquals("$version deleteSpeed", "fast", config.deleteSpeed)
            assertEquals("$version englishMode", "ascii", config.englishMode)
            assertEquals("$version backspaceGestureMode", "selectThenDelete", config.backspaceGestureMode)
            assertTrue("$version keySoundEnabled", config.keySoundEnabled)
            assertEquals("$version keySoundVolume", 55, config.keySoundVolume)
            assertFalse("$version keyHintVisible", config.keyHintVisible)
            assertTrue("$version mnemonicHintsEnabled", config.mnemonicHintsEnabled)
            assertFalse("$version flickKeysEnabled", config.flickKeysEnabled)
            assertTrue("$version numberRowEnabled", config.numberRowEnabled)
            assertEquals("$version candidateFontScale", 1.2f, config.candidateFontScale, 0.01f)
            assertFalse("$version doubleSpacePeriodEnabled", config.doubleSpacePeriodEnabled)
            assertTrue("$version symbolAutoReturn", config.symbolAutoReturn)
            assertEquals("$version phrases", listOf("短语-$version", "收到"), config.phrases)
            assertEquals("$version clipboardHistoryLimit", 80, config.clipboardHistoryLimit)
            assertFalse("$version clipboardSuggestionEnabled", config.clipboardSuggestionEnabled)
            assertEquals("$version floating portrait", true, config.floating.portrait.enabled)
            assertEquals("$version floating portrait scale", 0.84f, config.floating.portrait.scale, 0.01f)
        }
    }

    @Test fun `resolved layout uses no bundle layers and one damaged field costs only that field`() {
        val bundledDefault = JSONObject(File("src/main/res/raw/keytao_android_ime.json").readText())
        val baseJson = """
            {
              "id": "my.android_dmg",
              "name": "安卓容错",
              "numberRow": "embedded",
              "height": 266,
              "candidateBarHeight": 56,
              "horizontalGap": 6,
              "verticalGap": 7,
              "outerInset": 9,
              "maxKeyHeight": 58,
              "rows": [[
                {
                  "label": "甲",
                  "value": "a",
                  "weight": 1.5,
                  "gapLeft": 0.5,
                  "rowSpan": 2,
                  "stackItemHeight": 42,
                  "swipeUp": {"type": "input", "value": "上"},
                  "longPress": {"type": "directInput", "value": "长"},
                  "alternates": [{"label": "备A", "value": "备A"}],
                  "stack": [{"label": "堆A", "value": "堆A"}],
                  "slots": {"topLeft": "左"},
                  "mnemonic": {"top": "助"}
                },
                {"label": "乙", "value": "b"}
              ]],
              "numberRows": [[{"label": "壹", "value": "1"}]],
              "symbolRows": [[{"label": "※", "value": "※"}]],
              "layers": {"custom_only": [[{"label": "层", "value": "L"}]]}
            }
        """.trimIndent()

        // Verify resolved layout does NOT inherit bundle layers when omitted.
        val clean = KeytaoAndroidImeConfig.parseSources(JSONObject(baseJson), null, bundledDefault)
        assertEquals(setOf("custom_only"), clean.customRows.keys)

        // 42, the old default, was stored with every other setting: nobody chose it.
        for ((stored, strength) in listOf(
            "{}" to 20,
            """{"haptics":{"intensity":42}}""" to 20,
            """{"hapticIntensity":42}""" to 20,
            """{"haptics":{"intensity":60}}""" to 60,
            """{"haptics":{"intensity":43}}""" to 43,
        )) {
            for (layout in listOf(JSONObject(baseJson), null)) {
                val config = KeytaoAndroidImeConfig.parseSources(layout, stored, bundledDefault)
                assertEquals("vibration strength of $stored", strength, config.hapticIntensity)
            }
        }
        assertEquals(20, clean.hapticIntensity)

        val mutators: List<Pair<String, (JSONObject) -> Unit>> = listOf(
            "numberRow" to { it.put("numberRow", "always") },
            "height" to { it.put("height", "tall") },
            "floating" to { it.put("floating", "bad") },
            "phrases" to { it.put("phrases", "bad") },
            "toolbarButtons" to { it.put("toolbarButtons", JSONArray("""[{"bad":1},{"id":"ai"}]""")) },
            "key_weight" to { it.getJSONArray("rows").getJSONArray(0).getJSONObject(0).put("weight", "wide") },
            "key_gapLeft" to { it.getJSONArray("rows").getJSONArray(0).getJSONObject(0).put("gapLeft", "bad") },
            "key_rowSpan" to { it.getJSONArray("rows").getJSONArray(0).getJSONObject(0).put("rowSpan", "two") },
            "key_stackItemHeight" to { it.getJSONArray("rows").getJSONArray(0).getJSONObject(0).put("stackItemHeight", "bad") },
            "key_action" to { it.getJSONArray("rows").getJSONArray(0).getJSONObject(0).put("action", 123) },
            "key_swipeUp" to { it.getJSONArray("rows").getJSONArray(0).getJSONObject(0).put("swipeUp", JSONObject("{}")) },
            "key_longPress" to { it.getJSONArray("rows").getJSONArray(0).getJSONObject(0).put("longPress", true) },
            "key_alternates" to { it.getJSONArray("rows").getJSONArray(0).getJSONObject(0).put("alternates", JSONArray("""[{"bad":1},{"label":"备A","value":"备A"}]""")) },
            "key_stack" to { it.getJSONArray("rows").getJSONArray(0).getJSONObject(0).put("stack", JSONArray("""["bad",{"label":"堆A","value":"堆A"}]""")) },
            "key_slots" to { it.getJSONArray("rows").getJSONArray(0).getJSONObject(0).put("slots", "bad") },
            "key_mnemonic" to { it.getJSONArray("rows").getJSONArray(0).getJSONObject(0).put("mnemonic", 42) },
            "bad_key_in_rows" to { it.getJSONArray("rows").getJSONArray(0).put(JSONObject("""{"noLabel":1}""")) },
            "bad_key_in_numberRows" to { it.getJSONArray("numberRows").getJSONArray(0).put("bad-key") },
            "bad_key_in_symbolRows" to { it.getJSONArray("symbolRows").getJSONArray(0).put(123) },
            "bad_key_in_layer" to { it.getJSONObject("layers").getJSONArray("custom_only").getJSONArray(0).put(JSONObject("{}")) },
        )

        for ((name, mutate) in mutators) {
            val root = JSONObject(baseJson)
            mutate(root)
            val parsed = KeytaoAndroidImeConfig.parseSources(root, """{"hapticIntensity":77,"keyboardHeightScale":"bad"}""", bundledDefault)
            assertEquals("$name id", "my.android_dmg", parsed.keyboardId)
            assertEquals("$name first key", "甲", parsed.rows[0][0].label)
            assertEquals("$name second key", "乙", parsed.rows[0][1].label)
            assertEquals("$name numberRows", "壹", parsed.numberRows[0][0].label)
            assertEquals("$name symbolRows", "※", parsed.symbolRows[0][0].label)
            assertEquals("$name custom layer", "层", parsed.customRows["custom_only"]!![0][0].label)
            assertEquals("$name valid runtime setting kept despite sibling bad field", 77, parsed.hapticIntensity)
            if (name != "height") assertEquals("$name height", 266, parsed.keyboardHeightDp)
            if (name != "numberRow") assertEquals("$name numberRow", "embedded", parsed.numberRowMode)
            if (name != "key_swipeUp") assertEquals("$name swipeUp", "上", parsed.rows[0][0].swipeUp?.value)
            if (name != "key_longPress") assertEquals("$name longPress", "长", parsed.rows[0][0].longPress?.value)
        }
    }

}
