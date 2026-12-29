package ink.rea.keytao_app

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.os.SystemClock
import android.view.MotionEvent
import android.view.View
import androidx.core.view.accessibility.AccessibilityNodeInfoCompat
import androidx.customview.widget.ExploreByTouchHelper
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

    @Test
    fun verifyReviewFixesTypingAndBopomofoThemes() {
        val args = InstrumentationRegistry.getArguments()
        val baseContext = InstrumentationRegistry.getInstrumentation().targetContext
        assertTrue("KeytaoNativeBridge must be loaded", KeytaoNativeBridge.loaded)

        val outDir = File(
            args.getString("outDir")
                ?: File(baseContext.getExternalFilesDir("keyboard-variants") ?: baseContext.cacheDir, "review").absolutePath,
        ).apply { mkdirs() }
        val schemesDir = args.getString("schemesDir")?.let(::File)

        val defaultRoot = JSONObject(
            baseContext.resources.openRawResource(R.raw.keytao_android_ime).bufferedReader().use { it.readText() },
        )
        val tempDir = File(baseContext.cacheDir, "kv-review-work").apply {
            deleteRecursively()
            mkdirs()
        }
        val themeFile = File(tempDir, "theme.yaml")
        val kbFile = File(tempDir, "keyboard.yaml")

        var thrown: Throwable? = null
        InstrumentationRegistry.getInstrumentation().runOnMainSync {
            try {
                val density = baseContext.resources.displayMetrics.density
                val dp = { v: Float -> v * density }
                val portraitWidthPx = dp(412f).roundToInt()

                // 1. Japanese 12-key: live MotionEvent taps, short slips, 4-way flicks, second-finger alternate panel,
                //    layout change touch clearing, and TalkBack flick actions.
                val jp12Cfg = loadBuiltInConfig(baseContext, kbFile, defaultRoot, "keytao.japanese#main")
                    .fittedToDefaultHeight(screenHeightDp = 892, wide = false)
                val jp26Cfg = loadBuiltInConfig(baseContext, kbFile, defaultRoot, "keytao.japanese#romaji")
                    .fittedToDefaultHeight(screenHeightDp = 892, wide = false)
                val flowLight = resolveTheme(baseContext, themeFile, "keytao.flow", "light")
                val kbH = dp(jp12Cfg.effectiveKeyboardHeightDp + jp12Cfg.candidateBarHeightDp).roundToInt()

                val view = KeytaoKeyboardView(baseContext)
                view.updateTheme(flowLight)
                view.updateConfig(jp12Cfg)
                val dispatched = mutableListOf<KeyCommand>()
                val jpDir = schemesDir?.let { File(it, "kagiroi") }?.takeIf { it.isDirectory }
                val flickSession = jpDir?.let { deployAndStartSession(it, "kagiroi_flick") }
                var latestState = KeytaoImeState.empty().copy(schemaName = "カギロイ")
                view.listener = object : KeytaoKeyboardView.Listener {
                    override fun onUserInteraction() {}
                    override fun onVoiceInputRequested(): Boolean = false
                    override fun onBeforeDirectInsertPage() {}
                    override fun onKeyCommand(command: KeyCommand) {
                        dispatched.add(command)
                        if (flickSession != null && command.type == KeyCommandTypes.RIME_INPUT) {
                            val code = command.value ?: return
                            val key = AndroidKeyMapper.fromText(code) ?: return
                            latestState = KeytaoNativeBridge.processKey(flickSession, key.keyCode, key.modifiers)
                                ?.copy(schemaName = "カギロイ") ?: latestState
                            view.updateState(latestState)
                        }
                    }
                    override fun allowsChordInput(): Boolean = false
                    override fun onChordKey(text: String, released: Boolean) {}
                    override fun onCandidate(index: Int, global: Boolean) {}
                    override fun onCandidateIsUserPhrase(index: Int): Boolean = false
                    override fun candidateWordTarget(index: Int): CandidateWordTarget? = null
                    override fun onCandidateWordAction(index: Int, target: CandidateWordTarget, action: String) {}
                    override fun onDeleteCandidate(index: Int): Boolean = false
                    override fun onDismissKeyboard() {}
                    override fun onRequestExpandCandidates(callback: (List<KeytaoCandidate>) -> Unit) {}
                    override fun onRequestClipboardHistory(callback: (List<ClipboardEntry>) -> Unit) {}
                    override fun onDeleteClipboardEntry(key: String, media: Boolean) {}
                    override fun onToggleClipboardPin(key: String, media: Boolean) {}
                    override fun onIsClipboardEntryPinned(key: String, media: Boolean): Boolean = false
                    override fun onClearClipboardHistory() {}
                    override fun onCommitClipboardMedia(key: String) {}
                    override fun onEmojiSearchRequested(active: Boolean) {}
                    override fun onUnifiedSearchClearQuery() {}
                    override fun onUnifiedSearchToggleLanguage() {}
                    override fun onEmojiSearchResult(emoji: String) {}
                    override fun onSettingPreview(key: String, value: String) {}
                    override fun onSettingChanged(key: String, value: String) {}
                }

                try {
                    renderView(view, portraitWidthPx, kbH).recycle()
                    val hitLayout = getPrivateField(view, "keyHitLayout") as ImmediateHitLayout<*>
                    val aKeyObj = hitLayout.items[1]!!
                    val aRect = getPrivateField(aKeyObj, "rect") as RectF
                    val kbTop = (invokePrivate(view, "keyboardTop") as Float)

                    var now = SystemClock.uptimeMillis() + 10_000L
                    fun sendSingleGesture(downX: Float, downY: Float, endX: Float, endY: Float): Pair<String, KeyCommand>? {
                        now += 200L
                        val down = MotionEvent.obtain(now, now, MotionEvent.ACTION_DOWN, downX, downY, 0)
                        view.onTouchEvent(down)
                        down.recycle()
                        now += 20L
                        val move = MotionEvent.obtain(now - 20L, now, MotionEvent.ACTION_MOVE, endX, endY, 0)
                        view.onTouchEvent(move)
                        move.recycle()
                        val touches = getPrivateField(view, "activeKeyTouches") as PerPointerLongPressDispatcher<*>
                        val active = touches[0]
                        @Suppress("UNCHECKED_CAST")
                        val preview = active?.let { invokePrivate(view, "previewContent", it) as? Pair<String, KeyCommand> }
                        now += 20L
                        val up = MotionEvent.obtain(now - 40L, now, MotionEvent.ACTION_UP, endX, endY, 0)
                        view.onTouchEvent(up)
                        up.recycle()
                        return preview
                    }

                    // 1a. Type あいうえお using: short slip across key border (あ) + 4 flicks (い う え お).
                    val slipPreview = sendSingleGesture(aRect.right - dp(2f), aRect.centerY(), aRect.right + dp(12f), aRect.centerY())
                    assertEquals("short slip across key border must keep preview あ", "あ", slipPreview?.first)
                    val leftPreview = sendSingleGesture(aRect.centerX(), aRect.centerY(), aRect.centerX() - dp(44f), aRect.centerY())
                    assertEquals("い", leftPreview?.first)
                    val upPreview = sendSingleGesture(aRect.centerX(), aRect.centerY(), aRect.centerX(), aRect.centerY() - dp(44f))
                    assertEquals("う", upPreview?.first)
                    val rightPreview = sendSingleGesture(aRect.centerX(), aRect.centerY(), aRect.centerX() + dp(44f), aRect.centerY())
                    assertEquals("え", rightPreview?.first)
                    val downPreview = sendSingleGesture(aRect.centerX(), aRect.centerY(), aRect.centerX(), aRect.centerY() + dp(44f))
                    assertEquals("お", downPreview?.first)

                    assertEquals(listOf("a", "b", "c", "d", "e"), dispatched.map { it.value })
                    if (flickSession != null) {
                        val preedit = latestState.candidatePanel.preedit ?: latestState.preedit
                        assertEquals("real kagiroi_flick preedit must be あいうえお", "あいうえお", preedit)
                    }

                    // Capture PNG of 日语 12 键 with あいうえお typed and live short-slip preview held on あ.
                    now += 200L
                    val holdDown = MotionEvent.obtain(now, now, MotionEvent.ACTION_DOWN, aRect.right - dp(2f), aRect.centerY(), 0)
                    view.onTouchEvent(holdDown)
                    holdDown.recycle()
                    val holdMove = MotionEvent.obtain(now, now + 16L, MotionEvent.ACTION_MOVE, aRect.right + dp(12f), aRect.centerY(), 0)
                    view.onTouchEvent(holdMove)
                    holdMove.recycle()
                    val jpShot = renderView(view, portraitWidthPx, kbH)
                    savePng(jpShot, File(outDir, "japanese-12key-aiueo.png"))
                    jpShot.recycle()

                    // 1b. Non-layout config reload keeps the active touch; variant switch clears it (Fault 7).
                    val touches = getPrivateField(view, "activeKeyTouches") as PerPointerLongPressDispatcher<*>
                    assertTrue("active touch should be held", touches.isNotEmpty())
                    view.updateConfig(jp12Cfg.copy(hapticsEnabled = !jp12Cfg.hapticsEnabled))
                    assertTrue("non-layout reload must preserve active touch", touches.isNotEmpty())
                    view.updateConfig(jp26Cfg)
                    assertFalse("variant switch must clear active touch", touches.isNotEmpty())
                    view.updateConfig(jp12Cfg)
                    renderView(view, portraitWidthPx, kbH).recycle()

                    // 1c. Short slip 5dp above top keyboard border keeps preview and types あ (Fault 1).
                    dispatched.clear()
                    val topSlipPreview = sendSingleGesture(aRect.centerX(), aRect.top + dp(2f), aRect.centerX(), kbTop - dp(5f))
                    assertEquals("short slip above keyboard must keep preview あ", "あ", topSlipPreview?.first)
                    assertEquals(listOf("a"), dispatched.map { it.value })

                    // 1c-2. Second finger on open alternate panel in candidate-bar area picks item and suppresses owner release (Fault 8).
                    dispatched.clear()
                    now += 200L
                    val lpDown = MotionEvent.obtain(now, now, MotionEvent.ACTION_DOWN, aRect.centerX(), aRect.centerY(), 0)
                    view.onTouchEvent(lpDown)
                    lpDown.recycle()
                    val ownerTouch = touches[0]!!
                    val options = invokePrivate(view, "explicitAlternates", aKeyObj.let { getPrivateField(it, "spec") }) as List<*>
                    val panel = invokePrivate(view, "createAlternatePanel", aKeyObj, options, aRect.centerX())!!
                    setPrivateField(ownerTouch, "alternatePanel", panel)
                    setPrivateField(ownerTouch, "longPressConsumed", true)
                    val panelRect = getPrivateField(panel, "rect") as RectF
                    assertTrue("row-0 alternate panel sits in candidate bar area", panelRect.top < kbTop)
                    val item2X = panelRect.left + panelRect.width() * (2.5f / 5f)
                    val item2Y = panelRect.centerY()
                    val p0 = MotionEvent.PointerProperties().apply { id = 0; toolType = MotionEvent.TOOL_TYPE_FINGER }
                    val p1 = MotionEvent.PointerProperties().apply { id = 1; toolType = MotionEvent.TOOL_TYPE_FINGER }
                    val c0 = MotionEvent.PointerCoords().apply { x = aRect.centerX(); y = aRect.centerY(); pressure = 1f; size = 1f }
                    val c1 = MotionEvent.PointerCoords().apply { x = item2X; y = item2Y; pressure = 1f; size = 1f }
                    val ptrDown = MotionEvent.obtain(
                        now, now + 40L,
                        MotionEvent.ACTION_POINTER_DOWN or (1 shl MotionEvent.ACTION_POINTER_INDEX_SHIFT),
                        2, arrayOf(p0, p1), arrayOf(c0, c1), 0, 0, 1f, 1f, 0, 0, 0, 0,
                    )
                    view.onTouchEvent(ptrDown)
                    ptrDown.recycle()
                    val ptrUp = MotionEvent.obtain(
                        now, now + 80L,
                        MotionEvent.ACTION_POINTER_UP or (1 shl MotionEvent.ACTION_POINTER_INDEX_SHIFT),
                        2, arrayOf(p0, p1), arrayOf(c0, c1), 0, 0, 1f, 1f, 0, 0, 0, 0,
                    )
                    view.onTouchEvent(ptrUp)
                    ptrUp.recycle()
                    assertEquals("second finger must pick う (code c)", listOf("c"), dispatched.map { it.value })
                    assertEquals("owner alternatePanel must close", null, getPrivateField(ownerTouch, "alternatePanel"))
                    val ownerUp = MotionEvent.obtain(now, now + 120L, MotionEvent.ACTION_UP, aRect.centerX(), aRect.centerY(), 0)
                    view.onTouchEvent(ownerUp)
                    ownerUp.recycle()
                    assertEquals("owner release must type nothing more", listOf("c"), dispatched.map { it.value })

                    // 1d. TalkBack custom flick actions on あ (Fault 4).
                    dispatched.clear()
                    val helper = getPrivateField(view, "accessibilityHelper") as ExploreByTouchHelper
                    val node = AccessibilityNodeInfoCompat.obtain()
                    try {
                        val virtualId = 5_000 + 1
                        invokePrivate(helper, "onPopulateNodeForVirtualView", virtualId, node)
                        val customLabels = node.actionList
                            .filter {
                                it.id in setOf(
                                    R.id.keytao_accessibility_action_flick_left,
                                    R.id.keytao_accessibility_action_flick_up,
                                    R.id.keytao_accessibility_action_flick_right,
                                    R.id.keytao_accessibility_action_flick_down,
                                )
                            }
                            .map { it.label?.toString() }
                        assertEquals(listOf("い", "う", "え", "お"), customLabels)
                        val performed = invokePrivate(
                            helper,
                            "onPerformActionForVirtualView",
                            virtualId,
                            R.id.keytao_accessibility_action_flick_left,
                            null,
                        ) as Boolean
                        assertTrue(performed)
                        assertEquals(listOf("b"), dispatched.map { it.value })
                    } finally {
                        @Suppress("DEPRECATION")
                        node.recycle()
                    }
                } finally {
                    if (flickSession != null) {
                        KeytaoNativeBridge.destroySession(flickSession)
                    }
                }

                // 2. Bopomofo in 3 distinct themes, light and dark (Fault 9).
                val bopCfg = loadBuiltInConfig(baseContext, kbFile, defaultRoot, "keytao.bopomofo")
                    .fittedToDefaultHeight(screenHeightDp = 892, wide = false)
                assertEquals(null, bopCfg.keyGroups["tone"])
                val bopH = dp(bopCfg.effectiveKeyboardHeightDp + bopCfg.candidateBarHeightDp).roundToInt()
                val themes = listOf(
                    "peach" to "keytao.peach",
                    "leaves" to "keytao.leaves",
                    "ridge" to "keytao.ridge",
                )
                val bopState = KeytaoImeState.empty().copy(schemaName = "注音")
                for ((slug, themeId) in themes) {
                    for (scheme in listOf("light", "dark")) {
                        val theme = resolveTheme(baseContext, themeFile, themeId, scheme)
                        val bopView = KeytaoKeyboardView(baseContext)
                        bopView.updateTheme(theme)
                        bopView.updateConfig(bopCfg)
                        bopView.updateState(bopState)
                        val toneKey = bopCfg.rows[0][2] // ˇ (group: tone)
                        val fnKey = bopCfg.rows[4][0] // 123 (keyboardMode -> function)
                        val toneStyle = invokePrivate(bopView, "resolvedKeyStyle", toneKey, bopCfg.rows[0][2].action, null, toneKey.group) as KeytaoKeyStyle
                        val fnStyle = invokePrivate(bopView, "resolvedKeyStyle", fnKey, fnKey.action, null, fnKey.group) as KeytaoKeyStyle
                        assertEquals("$themeId/$scheme tone background must match function key", fnStyle.background, toneStyle.background)
                        assertEquals("$themeId/$scheme tone foreground must match function key", fnStyle.foreground, toneStyle.foreground)
                        val bmp = renderView(bopView, portraitWidthPx, bopH)
                        savePng(bmp, File(outDir, "bopomofo-$slug-$scheme.png"))
                        bmp.recycle()
                    }
                }
            } catch (t: Throwable) {
                thrown = t
            }
        }
        thrown?.let { throw it }
        tempDir.deleteRecursively()
    }
}
