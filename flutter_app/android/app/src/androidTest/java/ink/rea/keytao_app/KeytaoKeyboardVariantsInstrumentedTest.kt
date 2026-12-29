package ink.rea.keytao_app

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.view.View
import androidx.test.platform.app.InstrumentationRegistry
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.io.FileOutputStream
import kotlin.math.roundToInt

/**
 * End-to-end Android emulator verification for Part 4 (keyboard variants & new keyboards):
 * - Real Rust JNI upgrade of legacy `keytao.keytao30` and `keytao.lssp_4x4`
 * - Real `listKeyboardsJson` + `applyKeyboard` persistence across variants
 * - Real librime typing for `bopomofo`, `stroke`, `kagiroi_flick` (including Backspace/Space/Enter),
 *   and `kagiroi` (including `-` -> `ー`)
 * - Screenshot generation for panel (light/dark, 键道6 & 日语), real typing keyboards, and modes.
 */
class KeytaoKeyboardVariantsInstrumentedTest {

    private fun resolveTheme(context: Context, themeFile: File, themeId: String, scheme: String): KeytaoImeTheme {
        assertTrue(KeytaoNativeBridge.applyTheme(themeFile.absolutePath, themeId))
        val json = KeytaoNativeBridge.resolveThemeJson(null, themeFile.absolutePath, scheme)
        assertNotNull("resolveThemeJson returned null for $themeId ($scheme)", json)
        return KeytaoImeTheme.fromJson(json!!, context, reloadStamp = "kv-$themeId-$scheme")
    }

    private fun loadBuiltInConfig(
        context: Context,
        kbFile: File,
        defaultRoot: JSONObject,
        refId: String,
    ): KeytaoAndroidImeConfig {
        assertTrue("applyKeyboard failed for $refId", KeytaoNativeBridge.applyKeyboard(kbFile.absolutePath, refId))
        val json = KeytaoNativeBridge.resolveKeyboardJson(null, kbFile.absolutePath)
        assertNotNull("resolveKeyboardJson returned null for $refId", json)
        return KeytaoAndroidImeConfig.parseSources(JSONObject(json!!), null, defaultRoot)
    }

    private fun renderView(view: View, widthPx: Int, heightPx: Int): Bitmap {
        view.measure(
            View.MeasureSpec.makeMeasureSpec(widthPx, View.MeasureSpec.EXACTLY),
            View.MeasureSpec.makeMeasureSpec(heightPx, View.MeasureSpec.EXACTLY),
        )
        view.layout(0, 0, widthPx, heightPx)
        val bmp = Bitmap.createBitmap(widthPx, heightPx, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bmp)
        view.draw(canvas)
        return bmp
    }

    private fun savePng(bitmap: Bitmap, file: File) {
        file.parentFile?.mkdirs()
        FileOutputStream(file).use { bitmap.compress(Bitmap.CompressFormat.PNG, 95, it) }
    }

    private fun invokePrivate(target: Any, name: String, vararg args: Any?): Any? {
        var cls: Class<*>? = target.javaClass
        while (cls != null) {
            val match = cls.declaredMethods.firstOrNull { m ->
                m.name == name && m.parameterTypes.size == args.size
            }
            if (match != null) {
                match.isAccessible = true
                return match.invoke(target, *args)
            }
            cls = cls.superclass
        }
        error("Method $name(${args.size}) not found on ${target.javaClass.name}")
    }

    private fun setPrivateField(target: Any, name: String, value: Any?) {
        var cls: Class<*>? = target.javaClass
        while (cls != null) {
            try {
                val f = cls.getDeclaredField(name)
                f.isAccessible = true
                f.set(target, value)
                return
            } catch (_: NoSuchFieldException) {
                cls = cls.superclass
            }
        }
        error("Field $name not found on ${target.javaClass.name}")
    }

    private fun getPrivateField(target: Any, name: String): Any? {
        var cls: Class<*>? = target.javaClass
        while (cls != null) {
            try {
                val f = cls.getDeclaredField(name)
                f.isAccessible = true
                return f.get(target)
            } catch (_: NoSuchFieldException) {
                cls = cls.superclass
            }
        }
        error("Field $name not found on ${target.javaClass.name}")
    }

    private fun openRimePanel(view: KeytaoKeyboardView) {
        val nav = getPrivateField(view, "navigation") as KeyboardNavigationState
        nav.navigate(panel = KeyboardPanel.RIME)
        setPrivateField(view, "contentTransitionStartMs", 0L)
        setPrivateField(view, "interactiveRectsDirty", true)
        invokePrivate(view, "invalidateExpandedCandidateItemsCache")
        invokePrivate(view, "rebuildInteractiveRects")
    }

    private fun typeChars(session: Long, sequence: String): KeytaoImeState {
        var last = KeytaoNativeBridge.sessionState(session) ?: KeytaoImeState.empty()
        for (ch in sequence) {
            val key = AndroidKeyMapper.fromText(ch.toString())
                ?: error("Unmappable character '$ch' in '$sequence'")
            last = KeytaoNativeBridge.processKey(session, key.keyCode, key.modifiers)
                ?: error("processKey returned null for '$ch'")
        }
        return last
    }

    private fun deployAndStartSession(userDir: File, schemaId: String): Long {
        assertTrue("nativeInit failed for ${userDir.absolutePath}", KeytaoNativeBridge.init(userDir.absolutePath, false))
        val session = KeytaoNativeBridge.createSession()
        assertTrue("createSession failed", session != 0L)
        val selected = KeytaoNativeBridge.selectSchema(session, schemaId)
        assertNotNull("selectSchema($schemaId) returned null", selected)
        val current = KeytaoNativeBridge.currentSchema(session)
        assertEquals("active schema mismatch", schemaId, current?.id)
        return session
    }

    @Test
    fun verifyUpgradeRealTypingAndCaptureScreenshots() {
        val args = InstrumentationRegistry.getArguments()
        val baseContext = InstrumentationRegistry.getInstrumentation().targetContext
        assertTrue("KeytaoNativeBridge must be loaded", KeytaoNativeBridge.loaded)

        val outDir = File(
            args.getString("outDir")
                ?: File(baseContext.getExternalFilesDir("keyboard-variants") ?: baseContext.cacheDir, "out").absolutePath,
        ).apply { mkdirs() }
        val schemesDir = args.getString("schemesDir")?.let(::File)

        val defaultRoot = JSONObject(
            baseContext.resources.openRawResource(R.raw.keytao_android_ime).bufferedReader().use { it.readText() },
        )
        val tempDir = File(baseContext.cacheDir, "kv-e2e-work").apply {
            deleteRecursively()
            mkdirs()
        }
        val themeFile = File(tempDir, "theme.yaml")
        val kbFile = File(tempDir, "keyboard.yaml")

        // 1. Legacy upgrade verification via real Rust JNI (`keytao.keytao30` and `keytao.lssp_4x4`).
        assertTrue(KeytaoNativeBridge.applyKeyboard(kbFile.absolutePath, "keytao.keytao30"))
        val upgraded30Json = JSONObject(KeytaoNativeBridge.resolveKeyboardJson(null, kbFile.absolutePath)!!)
        val upgraded30 = KeytaoAndroidImeConfig.parseSources(upgraded30Json, """{"keyboardHeightScale":105}""", defaultRoot)
        assertEquals("keytao.keytao26", upgraded30.keyboardId)
        assertEquals("semicolon", upgraded30.keyboardVariant)
        assertTrue(upgraded30.builtIn)
        assertTrue(upgraded30.adaptiveHeight)
        assertEquals(105, upgraded30.keyboardHeightScale)
        assertTrue(upgraded30.rows[1].any { it.label == ";" })

        assertTrue(KeytaoNativeBridge.applyKeyboard(kbFile.absolutePath, "keytao.lssp_4x4"))
        val upgraded4x4Json = JSONObject(KeytaoNativeBridge.resolveKeyboardJson(null, kbFile.absolutePath)!!)
        val upgraded4x4 = KeytaoAndroidImeConfig.parseSources(upgraded4x4Json, """{"keyboardHeightScale":105}""", defaultRoot)
        assertEquals("keytao.lssp_3x5", upgraded4x4.keyboardId)
        assertEquals("4x4", upgraded4x4.keyboardVariant)
        assertTrue(upgraded4x4.builtIn)
        assertTrue(upgraded4x4.adaptiveHeight)
        assertEquals(5, upgraded4x4.rows.size)
        assertEquals(105, upgraded4x4.keyboardHeightScale)

        // 2. Real scheme typing verification (bopomofo, stroke, kagiroi_flick, kagiroi).
        var bopomofoState = KeytaoImeState.empty()
        var strokeState = KeytaoImeState.empty()
        var jp12State = KeytaoImeState.empty()
        var jp26State = KeytaoImeState.empty()

        if (schemesDir != null && schemesDir.isDirectory) {
            // 2a. Bopomofo (`bopomofo`)
            val bopDir = File(schemesDir, "bopomofo")
            if (bopDir.isDirectory) {
                val session = deployAndStartSession(bopDir, "bopomofo")
                try {
                    // ㄋㄧˇ ㄏㄠˇ -> s u 3 c l 3
                    bopomofoState = typeChars(session, "su3cl3").copy(schemaName = "注音")
                    assertTrue(
                        "bopomofo must produce candidates for su3cl3 (got ${bopomofoState.candidates.map { it.text }})",
                        bopomofoState.candidates.isNotEmpty(),
                    )
                    assertTrue(
                        "bopomofo candidates should include 你好/妳好 (got ${bopomofoState.candidates.map { it.text }})",
                        bopomofoState.candidates.any { it.text == "你好" || it.text == "妳好" },
                    )
                } finally {
                    KeytaoNativeBridge.destroySession(session)
                }
            }

            // 2b. Stroke (`stroke`)
            val strokeDir = File(schemesDir, "stroke")
            if (strokeDir.isDirectory) {
                val session = deployAndStartSession(strokeDir, "stroke")
                try {
                    // h s p n -> 木
                    strokeState = typeChars(session, "hspn").copy(schemaName = "五笔画")
                    assertTrue(
                        "stroke must produce candidates for hspn (got ${strokeState.candidates.map { it.text }})",
                        strokeState.candidates.any { it.text == "木" },
                    )
                } finally {
                    KeytaoNativeBridge.destroySession(session)
                }
            }

            // 2c. Japanese (`kagiroi_flick` 12-key + `kagiroi` 26-key)
            val jpDir = File(schemesDir, "kagiroi")
            if (jpDir.isDirectory) {
                val flickSession = deployAndStartSession(jpDir, "kagiroi_flick")
                try {
                    // Backspace removes a whole kana: w(に) E(ほ) U(ん) -> BS -> にほ -> BS -> に
                    val nihon = typeChars(flickSession, "wEU")
                    assertEquals("にほん", nihon.candidatePanel.preedit ?: nihon.preedit)
                    val afterBs1 = KeytaoNativeBridge.processKey(flickSession, AndroidKeyMapper.XK_BACK_SPACE, 0)!!
                    assertEquals("にほ", afterBs1.candidatePanel.preedit ?: afterBs1.preedit)
                    val afterBs2 = KeytaoNativeBridge.processKey(flickSession, AndroidKeyMapper.XK_BACK_SPACE, 0)!!
                    assertEquals("に", afterBs2.candidatePanel.preedit ?: afterBs2.preedit)
                    KeytaoNativeBridge.reset(flickSession)

                    // Full sentence: SqmAfXiobtXn -> わたしはがくせいです -> 私は学生です
                    jp12State = typeChars(flickSession, "SqmAfXiobtXn").copy(schemaName = "カギロイ")
                    assertTrue(
                        "kagiroi_flick must offer 私は学生です (got ${jp12State.candidates.map { it.text }})",
                        jp12State.candidates.any { it.text == "私は学生です" },
                    )

                    // Space converts/commits candidate
                    val afterSpace = KeytaoNativeBridge.processKey(flickSession, AndroidKeyMapper.XK_SPACE, 0)!!
                    assertEquals("私は学生です", afterSpace.committed)

                    // Enter confirms raw hiragana
                    typeChars(flickSession, "SqmAfXiobtXn")
                    val afterEnter = KeytaoNativeBridge.processEnter(flickSession)!!
                    assertEquals("わたしはがくせいです", afterEnter.committed)
                } finally {
                    KeytaoNativeBridge.destroySession(flickSession)
                }

                val romajiSession = deployAndStartSession(jpDir, "kagiroi")
                try {
                    // 26-key: `-` gives `ー` (ra-men -> らーめん -> ラーメン)
                    jp26State = typeChars(romajiSession, "ra-men").copy(schemaName = "カギロイ")
                    val preedit = jp26State.candidatePanel.preedit ?: jp26State.preedit
                    assertTrue("kagiroi '-' must produce ー in preedit (got '$preedit')", preedit.contains("ー"))
                    assertTrue(
                        "kagiroi ra-men must offer ラーメン (got ${jp26State.candidates.map { it.text }})",
                        jp26State.candidates.any { it.text == "ラーメン" },
                    )
                } finally {
                    KeytaoNativeBridge.destroySession(romajiSession)
                }
            }
        }

        // 3. Render screenshots on the main thread!
        var thrown: Throwable? = null
        InstrumentationRegistry.getInstrumentation().runOnMainSync {
            try {
                val density = baseContext.resources.displayMetrics.density
                val portraitWidthPx = (412f * density).roundToInt()
                val landscapeWidthPx = (915f * density).roundToInt()
                val tabletWidthPx = (800f * density).roundToInt()

                val flowLight = resolveTheme(baseContext, themeFile, "keytao.flow", "light")
                val flowDark = resolveTheme(baseContext, themeFile, "keytao.flow", "dark")

                // Panel screenshots: 键道6 (semicolon) and 日语 (12 键), light & dark!
                val sampleSwitches = listOf(
                    KeytaoRimeSchemaSwitch(
                        name = "ascii_mode",
                        options = emptyList(),
                        states = listOf("中文", "英文"),
                        reset = 0,
                        title = "中英文",
                        toggle = null,
                    ),
                    KeytaoRimeSchemaSwitch(
                        name = "ascii_punct",
                        options = emptyList(),
                        states = listOf("中文标点", "英文标点"),
                        reset = 0,
                        title = "标点",
                        toggle = null,
                    ),
                )

                fun renderPanelShot(
                    refId: String,
                    schemaId: String,
                    schemaName: String,
                    theme: KeytaoImeTheme,
                    outName: String,
                ) {
                    val cfg = loadBuiltInConfig(baseContext, kbFile, defaultRoot, refId)
                    val listJson = KeytaoNativeBridge.listKeyboardsJson(kbFile.absolutePath)
                    val kbOptions = KeytaoRimeSwitchPanel.parseKeyboardOptions(listJson, schemaId)
                    val view = KeytaoKeyboardView(baseContext)
                    view.updateTheme(theme)
                    view.updateConfig(cfg)
                    view.updateRimeOptions(
                        KeytaoRimeOptionsState(
                            schemas = listOf(KeytaoRimeSchema(schemaId, schemaName)),
                            currentSchema = KeytaoRimeSchema(schemaId, schemaName),
                            englishSchemaId = null,
                            switches = sampleSwitches,
                            options = mapOf("ascii_mode" to false, "ascii_punct" to false),
                            keyboards = kbOptions,
                        ),
                    )
                    openRimePanel(view)
                    val panelHeightPx = (480f * density).roundToInt()
                    val firstBmp = renderView(view, portraitWidthPx, panelHeightPx)
                    // Scroll past the top 方案 row so 选项 (中英文/标点) and 键盘切换 + 变体 all show cleanly.
                    val scrollPx = 88f * density
                    setPrivateField(view, "expandedCandidateScrollY", scrollPx)
                    invokePrivate(view, "rebuildExpandedCandidateLayout")
                    val scrolled = renderView(view, portraitWidthPx, panelHeightPx)
                    firstBmp.recycle()
                    savePng(scrolled, File(outDir, outName))
                    scrolled.recycle()
                }

                renderPanelShot("keytao.keytao26#semicolon", "keytao", "键道6", flowLight, "panel-keytao6-light.png")
                renderPanelShot("keytao.keytao26#semicolon", "keytao", "键道6", flowDark, "panel-keytao6-dark.png")
                renderPanelShot("keytao.japanese#main", "kagiroi_flick", "カギロイ", flowLight, "panel-japanese-light.png")
                renderPanelShot("keytao.japanese#main", "kagiroi_flick", "カギロイ", flowDark, "panel-japanese-dark.png")

                // Real typing screenshots for 注音, 笔画, 日语 12 键 (+ live flick preview), 日语 26 键!
                fun renderTypingShot(
                    refId: String,
                    state: KeytaoImeState,
                    theme: KeytaoImeTheme,
                    outName: String,
                    previewKeyIndex: Int? = null,
                    previewText: String? = null,
                ): Bitmap {
                    val cfg = loadBuiltInConfig(baseContext, kbFile, defaultRoot, refId)
                        .fittedToDefaultHeight(screenHeightDp = 892, wide = false)
                    val kbH = ((cfg.effectiveKeyboardHeightDp + cfg.candidateBarHeightDp) * density).roundToInt()
                    val view = KeytaoKeyboardView(baseContext)
                    view.updateTheme(theme)
                    view.updateConfig(cfg)
                    view.updateState(state)
                    val bmp = renderView(view, portraitWidthPx, kbH)
                    if (previewKeyIndex != null && previewText != null) {
                        val hitLayout = getPrivateField(view, "keyHitLayout") as ImmediateHitLayout<*>
                        val targetKey = hitLayout.items.getOrNull(previewKeyIndex)
                        if (targetKey != null) {
                            val c = Canvas(bmp)
                            invokePrivate(view, "drawKeyPreview", c, targetKey, previewText, KeyCommand.rimeInput("b"))
                        }
                    }
                    savePng(bmp, File(outDir, outName))
                    return bmp
                }

                renderTypingShot("keytao.bopomofo", bopomofoState, flowLight, "bopomofo-typing.png").recycle()
                renderTypingShot("keytao.stroke", strokeState, flowLight, "stroke-typing.png").recycle()
                // Index 1 in row 0 is あ key; show live flick preview bubble "い" for swipe left!
                renderTypingShot("keytao.japanese#main", jp12State, flowLight, "japanese-12key-typing.png", previewKeyIndex = 1, previewText = "い").recycle()
                renderTypingShot("keytao.japanese#romaji", jp26State, flowLight, "japanese-26key-typing.png").recycle()

                // Modes sheet: dark mode, number row on (26-key), landscape, one-handed, floating, tablet width.
                val modeTiles = mutableListOf<Pair<String, Bitmap>>()
                val bopCfg = loadBuiltInConfig(baseContext, kbFile, defaultRoot, "keytao.bopomofo")
                val strokeCfg = loadBuiltInConfig(baseContext, kbFile, defaultRoot, "keytao.stroke")
                val jp12Cfg = loadBuiltInConfig(baseContext, kbFile, defaultRoot, "keytao.japanese#main")
                val jp26Cfg = loadBuiltInConfig(baseContext, kbFile, defaultRoot, "keytao.japanese#romaji")

                fun renderModeTile(cfg: KeytaoAndroidImeConfig, theme: KeytaoImeTheme, widthPx: Int, state: KeytaoImeState): Bitmap {
                    val h = ((cfg.effectiveKeyboardHeightDp + cfg.candidateBarHeightDp) * density).roundToInt()
                    val v = KeytaoKeyboardView(baseContext)
                    v.updateTheme(theme)
                    v.updateConfig(cfg)
                    v.updateState(state)
                    return renderView(v, widthPx, h)
                }

                modeTiles += "注音 (dark)" to renderModeTile(bopCfg, flowDark, portraitWidthPx, bopomofoState)
                modeTiles += "笔画 (dark)" to renderModeTile(strokeCfg, flowDark, portraitWidthPx, strokeState)
                modeTiles += "日语 12 键 (dark)" to renderModeTile(jp12Cfg, flowDark, portraitWidthPx, jp12State)
                modeTiles += "日语 26 键 (numberRow ON)" to renderModeTile(jp26Cfg.copy(numberRowEnabled = true), flowLight, portraitWidthPx, jp26State)
                modeTiles += "日语 12 键 (one-handed 0.78x)" to renderModeTile(jp12Cfg.scaledForOneHanded(0.78f), flowLight, (portraitWidthPx * 0.78f).roundToInt(), jp12State)
                modeTiles += "笔画 (floating 0.75x)" to renderModeTile(strokeCfg.scaledForFloating(FloatingKeyboardProfile(true, 0.75f), false), flowLight, (portraitWidthPx * 0.75f).roundToInt(), strokeState)
                modeTiles += "注音 (landscape)" to renderModeTile(bopCfg.fittedToCompactLandscape(412), flowLight, landscapeWidthPx, bopomofoState)
                modeTiles += "日语 12 键 (tablet 800dp)" to renderModeTile(jp12Cfg.fittedToDefaultHeight(1194, wide = true), flowLight, tabletWidthPx, jp12State)

                saveSheet("New Keyboards — Dark, Number Row, One-Handed, Floating, Landscape, Tablet", modeTiles, 2, File(outDir, "new-keyboards-modes.png"))
                modeTiles.forEach { it.second.recycle() }
            } catch (t: Throwable) {
                thrown = t
            }
        }
        thrown?.let { throw it }
        tempDir.deleteRecursively()
    }

    private fun saveSheet(title: String, tiles: List<Pair<String, Bitmap>>, cols: Int, outFile: File) {
        val pad = 16
        val headerH = 44
        val labelH = 28
        val cellW = tiles.maxOf { it.second.width }
        val rows = (tiles.size + cols - 1) / cols
        val rowHeights = IntArray(rows) { r ->
            var maxH = 0
            for (c in 0 until cols) {
                val idx = r * cols + c
                if (idx < tiles.size) maxH = maxOf(maxH, tiles[idx].second.height)
            }
            maxH + labelH
        }
        val totalW = pad + cols * (cellW + pad)
        val totalH = headerH + pad + rowHeights.sum() + rows * pad
        val sheet = Bitmap.createBitmap(totalW, totalH, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(sheet)
        canvas.drawColor(Color.rgb(245, 247, 250))
        val p = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.rgb(24, 30, 42)
            textSize = 24f
            isFakeBoldText = true
        }
        canvas.drawText(title, pad.toFloat(), 32f, p)
        val lp = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.rgb(55, 65, 81)
            textSize = 18f
        }
        var y = headerH + pad
        for (r in 0 until rows) {
            for (c in 0 until cols) {
                val idx = r * cols + c
                if (idx >= tiles.size) break
                val (label, bmp) = tiles[idx]
                val x = pad + c * (cellW + pad)
                canvas.drawText(label, x.toFloat(), (y + 20).toFloat(), lp)
                canvas.drawBitmap(bmp, x.toFloat(), (y + labelH).toFloat(), null)
            }
            y += rowHeights[r] + pad
        }
        savePng(sheet, outFile)
        sheet.recycle()
    }
}
