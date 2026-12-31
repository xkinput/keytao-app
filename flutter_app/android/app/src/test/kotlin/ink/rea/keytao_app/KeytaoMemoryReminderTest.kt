package ink.rea.keytao_app

import android.text.InputType
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

class KeytaoMemoryReminderTest {
    @Test
    fun `message formats counts with grouping commas`() {
        assertEquals("已记住 500 条，还没有同步", KeytaoMemoryReminder.message(500))
        assertEquals("已记住 2,000 条，还没有同步", KeytaoMemoryReminder.message(2_000))
        assertEquals("已记住 10,000 条，还没有同步", KeytaoMemoryReminder.message(10_000))
    }

    @Test
    fun `normal text field check rejects passwords, incognito, and non-text fields`() {
        val imeFlagNoPersonalizedLearning = 0x1000000
        assertTrue(
            isNormalTextFieldForMemoryReminder(
                InputType.TYPE_CLASS_TEXT,
                KeytaoEditorPolicy.resolvePrivacyMode(InputType.TYPE_CLASS_TEXT, 0),
            ),
        )
        for (pw in listOf(
            InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD,
            InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD,
            InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_WEB_PASSWORD,
            InputType.TYPE_CLASS_NUMBER or InputType.TYPE_NUMBER_VARIATION_PASSWORD,
        )) {
            assertFalse(
                "Password type $pw must be blocked",
                isNormalTextFieldForMemoryReminder(pw, KeytaoEditorPolicy.resolvePrivacyMode(pw, 0)),
            )
        }
        assertFalse(
            isNormalTextFieldForMemoryReminder(
                InputType.TYPE_CLASS_TEXT,
                KeytaoEditorPolicy.resolvePrivacyMode(InputType.TYPE_CLASS_TEXT, imeFlagNoPersonalizedLearning),
            ),
        )
        for (nonText in listOf(
            InputType.TYPE_CLASS_NUMBER,
            InputType.TYPE_CLASS_PHONE,
            InputType.TYPE_CLASS_DATETIME,
            InputType.TYPE_NULL,
        )) {
            assertFalse(
                "Non-text type $nonText must be blocked",
                isNormalTextFieldForMemoryReminder(nonText, KeytaoEditorPolicy.resolvePrivacyMode(nonText, 0)),
            )
        }
    }

    @Test
    fun `controller handles 1s threshold, first key dismissal, login tap, hide, and waiting for next opening`() {
        var pendingTimer: (() -> Unit)? = null
        var scheduledDelayMs: Long? = null
        val shownSteps = mutableListOf<Int?>()
        val committedSteps = mutableListOf<Int>()
        var loginTaps = 0

        val controller = KeytaoMemoryReminderController(
            scheduleOneSecondTimer = { delay, action ->
                scheduledDelayMs = delay
                pendingTimer = action
            },
            cancelOneSecondTimer = { pendingTimer = null },
            onDisplayChanged = { shownSteps.add(it) },
            onCommitShown = { committedSteps.add(it) },
            onOpenLogin = { loginTaps += 1 },
        )

        // 1. Opening with competing strip -> blocked for entire opening, waits for next opening
        controller.onOpeningStarted()
        assertNull(controller.beginBackgroundCheck(canShow = false))
        assertNull(controller.beginBackgroundCheck(canShow = true))
        assertNull(controller.activeStep)

        // 2. Key pressed BEFORE 1s -> hides and does NOT commit shown
        controller.onOpeningStarted()
        val gen2 = controller.beginBackgroundCheck(canShow = true)
        assertNotNull(gen2)
        controller.onBackgroundCheckResult(gen2!!, 500, canShow = true)
        assertEquals(500, controller.activeStep)
        assertEquals(1_000L, scheduledDelayMs)
        assertNotNull(pendingTimer)
        controller.onKeyPressed()
        assertNull(controller.activeStep)
        assertNull(pendingTimer)
        assertTrue(committedSteps.isEmpty())

        // 3. Keyboard hides BEFORE 1s -> hides and does NOT commit shown
        controller.onOpeningStarted()
        val gen3 = controller.beginBackgroundCheck(canShow = true)!!
        controller.onBackgroundCheckResult(gen3, 500, canShow = true)
        assertEquals(500, controller.activeStep)
        controller.onKeyboardHidden()
        assertNull(controller.activeStep)
        assertNull(pendingTimer)
        assertTrue(committedSteps.isEmpty())

        // 4. Visible for 1s -> commits once, stays visible until first key
        controller.onOpeningStarted()
        val gen4 = controller.beginBackgroundCheck(canShow = true)!!
        controller.onBackgroundCheckResult(gen4, 500, canShow = true)
        pendingTimer!!.invoke()
        assertEquals(listOf(500), committedSteps)
        assertEquals(500, controller.activeStep)
        controller.onKeyPressed()
        assertNull(controller.activeStep)

        // 5. Tap 登录同步 hides strip and opens App login
        controller.onOpeningStarted()
        val gen5 = controller.beginBackgroundCheck(canShow = true)!!
        controller.onBackgroundCheckResult(gen5, 2_000, canShow = true)
        controller.onLoginTapped()
        assertNull(controller.activeStep)
        assertEquals(1, loginTaps)

        // 6. Key pressed while background check is in flight -> result discarded
        controller.onOpeningStarted()
        val gen6 = controller.beginBackgroundCheck(canShow = true)!!
        controller.onKeyPressed()
        controller.onBackgroundCheckResult(gen6, 2_000, canShow = true)
        assertNull(controller.activeStep)

        // 7. Competing strip arrives while check is in flight -> result discarded
        controller.onOpeningStarted()
        val gen7 = controller.beginBackgroundCheck(canShow = true)!!
        controller.onBackgroundCheckResult(gen7, 2_000, canShow = false)
        assertNull(controller.activeStep)

        // 8. Check before window is visible does NOT block the later visible check
        controller.onOpeningStarted()
        assertNull(controller.beginBackgroundCheck(canShow = false, windowVisible = false))
        val gen8 = controller.beginBackgroundCheck(canShow = true, windowVisible = true)
        assertNotNull(gen8)
        controller.onBackgroundCheckResult(gen8!!, 500, canShow = true)
        assertEquals(500, controller.activeStep)
    }

    @Test
    fun `strip layout fits cleanly across phone widths without overlap`() {
        for (width in listOf(320f, 360f, 390f, 412f, 600f)) {
            val density = 2f
            val layout = computeMemoryStripLayout(
                width = width * density,
                barHeight = 40f * density,
                density = density,
                actionTextWidth = 54f * density,
                leftPadding = 6f * density,
            )
            assertTrue("fits at width $width", layout.fits)
            assertTrue("icon left of text at $width", layout.iconLeft + layout.iconSize < layout.textLeft)
            assertTrue("text does not overlap action at $width", layout.textRight < layout.actionLeft)
            assertTrue("action target >= 44dp at $width", (layout.actionRight - layout.actionLeft) >= 44f * density - 0.1f)
            assertTrue("stays inside bar height at $width", layout.actionTop >= 0f && layout.actionBottom <= 40f * density)
        }
    }

    @Test
    fun `contrast meets 4_5 for text and chromatic accent and 3_0 for icon across light and dark palettes`() {
        val palettes = listOf(
            Triple(false, KeytaoRgba(242, 244, 248, 255), KeytaoRgba(59, 102, 214, 255)),
            Triple(true, KeytaoRgba(26, 29, 36, 255), KeytaoRgba(122, 174, 255, 255)),
            Triple(false, KeytaoRgba(238, 238, 238, 255), KeytaoRgba(0, 122, 255, 255)),
            Triple(true, KeytaoRgba(48, 48, 48, 255), KeytaoRgba(0, 122, 255, 255)),
            Triple(false, KeytaoRgba(248, 244, 232, 255), KeytaoRgba(235, 195, 45, 255)),
            Triple(false, KeytaoRgba(232, 226, 252, 255), KeytaoRgba(104, 120, 240, 255)),
        )
        for ((isDark, bg, accent) in palettes) {
            val colors = resolveMemoryStripColors(
                isDark = isDark,
                panelBackground = bg,
                toolbarBackground = KeytaoRgba(0, 0, 0, 0),
                toolbarForeground = if (isDark) KeytaoRgba(235, 238, 244, 255) else KeytaoRgba(34, 38, 46, 255),
                candidateForeground = if (isDark) KeytaoRgba(235, 238, 244, 255) else KeytaoRgba(34, 38, 46, 255),
                keyForeground = if (isDark) KeytaoRgba(245, 247, 250, 255) else KeytaoRgba(20, 24, 32, 255),
                accentColor = accent,
                selectedLabelColor = accent,
                activeBorderColor = accent,
                selectedBackground = accent,
            )
            assertTrue(
                "text contrast >= 4.5 for $bg",
                KeytaoColorMath.contrastRatio(colors.textColor, colors.surfaceBackground) >= 4.5,
            )
            assertTrue(
                "action contrast >= 4.5 for $bg / $accent",
                KeytaoColorMath.contrastRatio(colors.actionTextColor, colors.surfaceBackground) >= 4.5,
            )
            assertTrue(
                "action keeps chromatic accent tone (not neutral black/grey) for $accent",
                maxOf(colors.actionTextColor.red, colors.actionTextColor.green, colors.actionTextColor.blue) -
                    minOf(colors.actionTextColor.red, colors.actionTextColor.green, colors.actionTextColor.blue) >= 20,
            )
            assertTrue(
                "icon contrast >= 3.0 for $bg",
                KeytaoColorMath.contrastRatio(colors.iconColor, colors.surfaceBackground) >= 3.0,
            )
            assertTrue(
                "pressed action contrast >= 4.5 for $bg",
                KeytaoColorMath.contrastRatio(colors.actionPressedTextColor, colors.actionPressedBackground) >= 4.5,
            )
        }
    }

    @Test
    fun `source wiring places MEMORY_REMINDER below competing strips, draws nothing when hidden, and calls core bridge`() {
        val viewSource = File("src/main/kotlin/ink/rea/keytao_app/KeytaoKeyboardView.kt").readText()
        val barFn = viewSource.substringAfter("private fun candidateBarContent(): CandidateBarContent")
            .substringBefore("private fun isSearchComposingChinese")
        val clipIdx = barFn.indexOf("CLIPBOARD_SUGGESTION")
        val aiIdx = barFn.indexOf("POST_COMMIT_AI")
        val memIdx = barFn.indexOf("MEMORY_REMINDER")
        val toolbarIdx = barFn.indexOf("TOOLBAR")
        assertTrue("CLIPBOARD_SUGGESTION before POST_COMMIT_AI", clipIdx in 0 until aiIdx)
        assertTrue("POST_COMMIT_AI before MEMORY_REMINDER", aiIdx in 0 until memIdx)
        assertTrue("MEMORY_REMINDER before TOOLBAR", memIdx in 0 until toolbarIdx)
        assertTrue(
            "Hidden reminder draws normal toolbar (nothing drawn for reminder when step is null)",
            barFn.contains("memoryReminderStep != null &&") &&
                barFn.contains("else -> CandidateBarContent.TOOLBAR"),
        )
        assertTrue(
            "drawMemoryReminderStrip returns immediately when hidden",
            viewSource.contains("val step = memoryReminderStep ?: return"),
        )

        val imsSource = File("src/main/kotlin/ink/rea/keytao_app/KeytaoInputMethodService.kt").readText()
        assertTrue(
            "Memory reminder login opens AI auth route",
            imsSource.contains("openAppPage(\"ai-subscribe\", \"AUTH_REQUIRED\")"),
        )
        assertTrue(
            "Background check calls core memoryReminderStep()",
            imsSource.contains("engine.memoryReminderStep()"),
        )
        assertTrue(
            "Commit calls core markMemoryReminderShown(step)",
            imsSource.contains("engine.markMemoryReminderShown(step)"),
        )
        val scheduleFn = imsSource.substringAfter("private fun scheduleMemoryReminderCheck()")
            .substringBefore("override fun isCloudSuggestionsAllowed()")
        assertTrue(
            "scheduleMemoryReminderCheck must not block opening when view is not yet shown",
            scheduleFn.contains("isShown"),
        )
    }

    @Test
    fun `all 13 themes day and night pass contrast checks`() {
        val themesDirPath = System.getenv("KEYTAO_MEMORY_STRIP_THEMES_DIR") ?: return
        val themesDir = File(themesDirPath)
        val files = themesDir.listFiles { f -> f.isFile && f.name.endsWith(".json") }?.sortedBy { it.name }.orEmpty()
        assertEquals("Expected all 13 built-in themes x 2 schemes = 26 JSONs", 26, files.size)

        fun JSONObject.optRgba(key: String): KeytaoRgba? {
            val c = optJSONObject(key) ?: return null
            return KeytaoRgba(
                red = c.optInt("red", 0),
                green = c.optInt("green", 0),
                blue = c.optInt("blue", 0),
                alpha = c.optInt("alpha", 255),
            )
        }

        for (file in files) {
            val stem = file.name.removeSuffix(".json")
            val root = JSONObject(file.readText())
            val ui = root.getJSONObject("ui")
            val mobile = root.getJSONObject("mobile")
            val isDark = mobile.getBoolean("isDark")
            val kb = mobile.getJSONObject("keyboard")
            val tb = kb.getJSONObject("toolbar")
            val cb = mobile.getJSONObject("candidateBar")
            val keyObj = kb.getJSONObject("key")
            val panelBg = kb.optRgba("background") ?: KeytaoRgba(236, 239, 244, 255)
            val tbBg = tb.optRgba("background")
            val colors = resolveMemoryStripColors(
                isDark = isDark,
                panelBackground = panelBg,
                toolbarBackground = tbBg,
                toolbarForeground = tb.optRgba("foreground"),
                candidateForeground = cb.optRgba("foreground") ?: KeytaoRgba(30, 34, 42, 255),
                keyForeground = keyObj.optRgba("foreground") ?: KeytaoRgba(30, 34, 42, 255),
                accentColor = ui.optRgba("accentColor"),
                selectedLabelColor = cb.optRgba("selectedLabelColor"),
                activeBorderColor = tb.optRgba("activeBorderColor"),
                selectedBackground = cb.optRgba("selectedBackground"),
            )
            assertTrue(
                "$stem text contrast >= 4.5 (got ${KeytaoColorMath.contrastRatio(colors.textColor, colors.surfaceBackground)})",
                KeytaoColorMath.contrastRatio(colors.textColor, colors.surfaceBackground) >= 4.5,
            )
            assertTrue(
                "$stem action contrast >= 4.5 (got ${KeytaoColorMath.contrastRatio(colors.actionTextColor, colors.surfaceBackground)})",
                KeytaoColorMath.contrastRatio(colors.actionTextColor, colors.surfaceBackground) >= 4.5,
            )
            assertTrue(
                "$stem icon contrast >= 3.0 (got ${KeytaoColorMath.contrastRatio(colors.iconColor, colors.surfaceBackground)})",
                KeytaoColorMath.contrastRatio(colors.iconColor, colors.surfaceBackground) >= 3.0,
            )
            assertTrue(
                "$stem pressed action contrast >= 4.5",
                KeytaoColorMath.contrastRatio(colors.actionPressedTextColor, colors.actionPressedBackground) >= 4.5,
            )
        }
    }
}
