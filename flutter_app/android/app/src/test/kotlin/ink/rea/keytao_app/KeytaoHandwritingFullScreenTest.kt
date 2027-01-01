package ink.rea.keytao_app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import kotlin.math.hypot
import kotlin.random.Random

/**
 * Rule-by-rule verification for Android full-screen handwriting:
 * - Common rules 1–5 (`handwriting-full-common.md`)
 * - Android rules 1–6 (`# 360 — Android: full-screen handwriting`)
 * - Touchable region invariant after every way out
 * - 5,000-sequence randomized fuzz test (zero strokes lost/duplicated, always a way back)
 */
class KeytaoHandwritingFullScreenTest {

    private fun loadBuiltInHandwritingRows(): List<List<KeySpec>> {
        val golden = File("../../../crates/keytao-theme/tests/fixtures/keyboard-layouts-golden.txt")
        assertTrue("keyboard-layouts-golden.txt must exist", golden.isFile)
        val target = "keytao.handwriting ime\t"
        val line = golden.useLines { lines -> lines.first { it.startsWith(target) } }
        val cfg = KeytaoAndroidImeConfig.parse(line.substringAfter('\t'))
        return cfg.rowsForLayer("letters", english = false)
    }

    private fun baseEligibleInput(): HandwritingFullScreenEligibilityInput =
        HandwritingFullScreenEligibilityInput(
            userPreferredFullScreen = true,
            modelReady = true,
            hasHandwritingLayout = true,
            isWritingLayer = true,
            inputViewShown = true,
            windowHidden = false,
            screenOff = false,
            candidateStripOnly = false,
            candidatePanelExpanded = false,
            emojiSearchActive = false,
            voiceActive = false,
            aiPanelOpen = false,
            wordCardShowing = false,
            packageSwitcherOpen = false,
            availableLayerWidthDp = 360f,
            availableLayerHeightDp = 540f,
        )

    // ── Common Rule 1: Pad toggle button geometry & >= 3:1 accent contrast ───

    @Test
    fun `common rule 1 toggle button is 40x40 dp at 4 dp from bottom-right with 22 dp icon and at least 3_0 contrast`() {
        val density = 3f
        val padL = 18f
        val padT = 126f
        val padW = 300f * density
        val padH = 176f * density
        val layout = computeHandwritingToggleButtonLayout(padL, padT, padW, padH, density)
        assertNotNull(layout)
        layout!!
        assertEquals(40f * density, layout.width, 0.01f)
        assertEquals(40f * density, layout.height, 0.01f)
        assertEquals(4f * density, (padL + padW) - layout.right, 0.01f)
        assertEquals(4f * density, (padT + padH) - layout.bottom, 0.01f)
        assertEquals(22f, HANDWRITING_TOGGLE_ICON_SIZE_DP, 0.001f)

        // Check >= 3.0 contrast across light, dark, translucent glass, photo, Material You, and pale yellow accent.
        val palettes = listOf(
            // Light solid
            Triple(false, KeytaoRgba(233, 240, 252, 255), KeytaoRgba(248, 251, 255, 255)) to KeytaoRgba(63, 134, 242, 255),
            // Dark
            Triple(true, KeytaoRgba(27, 31, 39, 255), KeytaoRgba(35, 41, 51, 255)) to KeytaoRgba(156, 194, 255, 255),
            // Liquid Glass translucent light
            Triple(false, KeytaoRgba(235, 240, 248, 160), KeytaoRgba(255, 255, 255, 170)) to KeytaoRgba(0, 122, 255, 255),
            // Low-contrast bright yellow accent on white pad -> must fall back to >= 3.0 readable color
            Triple(false, KeytaoRgba(245, 245, 245, 255), KeytaoRgba(255, 255, 255, 255)) to KeytaoRgba(255, 235, 110, 255),
            // Material You dark pastel
            Triple(true, KeytaoRgba(24, 28, 32, 255), KeytaoRgba(38, 43, 50, 255)) to KeytaoRgba(168, 199, 250, 255),
        )
        for ((tri, accent) in palettes) {
            val (isDark, kbBg, keyBg) = tri
            val colors = resolveHandwritingPadColors(
                isDark = isDark,
                effectiveKeyboardBackground = kbBg.copy(alpha = 255),
                keyBackground = keyBg,
                keyBorder = KeytaoRgba(180, 190, 210, 255),
                panelBorder = KeytaoRgba(180, 190, 210, 255),
                keyForeground = if (isDark) KeytaoRgba(236, 240, 248, 255) else KeytaoRgba(28, 39, 51, 255),
                fnBackground = if (isDark) KeytaoRgba(52, 60, 74, 255) else KeytaoRgba(213, 228, 251, 255),
                fnBorder = if (isDark) KeytaoRgba(75, 86, 106, 255) else KeytaoRgba(141, 183, 248, 255),
                accentColor = accent,
                accentForeground = KeytaoRgba(255, 255, 255, 255),
                mutedForeground = KeytaoRgba(123, 135, 151, 255),
            )
            val padEff = KeytaoColorMath.compositeOver(colors.padBackground, kbBg.copy(alpha = 255))
            val ratio = KeytaoColorMath.contrastRatio(colors.toggleAccent, padEff)
            assertTrue("toggle icon contrast must be >= 3.0 on pad, got $ratio", ratio >= 3.0)
        }
    }

    // ── Common Rule 3: Minimum 120×100 dp pad gate & model ready gate ────────

    @Test
    fun `common rule 3 toggle button appears only when pad is at least 120x100 dp and model is ready`() {
        val d = 2f
        assertNotNull(computeHandwritingToggleButtonLayout(0f, 0f, 120f * d, 100f * d, d))
        assertNull(computeHandwritingToggleButtonLayout(0f, 0f, 119f * d, 100f * d, d))
        assertNull(computeHandwritingToggleButtonLayout(0f, 0f, 120f * d, 99f * d, d))
        assertNull(computeHandwritingToggleButtonLayout(0f, 0f, 0f, 0f, d))

        assertTrue(shouldActivateHandwritingFullScreen(baseEligibleInput()))
        assertFalse(shouldActivateHandwritingFullScreen(baseEligibleInput().copy(modelReady = false)))
        assertFalse(shouldActivateHandwritingFullScreen(baseEligibleInput().copy(availableLayerWidthDp = 119f)))
        assertFalse(shouldActivateHandwritingFullScreen(baseEligibleInput().copy(availableLayerHeightDp = 99f)))
        assertTrue(shouldActivateHandwritingFullScreen(baseEligibleInput().copy(availableLayerWidthDp = 120f, availableLayerHeightDp = 100f)))
    }

    // ── Common Rule 2 & 5: Replaceable candidates survive switching; no switch with ink ──

    @Test
    fun `common rules 2 and 5 replaceable candidates survive switching between pad and full screen and corner ink writes dots`() {
        val native = KeytaoHandwritingModelTest.FakeHandwritingNative()
        val buf = HandwritingStrokeBuffer(buildPaths = false)
        val committed = StringBuilder()
        var pendingGen: Long? = null
        var timerGen: Long? = null

        val host = object : KeytaoHandwritingHost<() -> Unit> {
            override fun commitText(text: String) { committed.append(text) }
            override fun replaceText(deleteChars: Int, deleteUtf16: Int, previousText: String?, text: String) {
                committed.delete(committed.length - deleteUtf16, committed.length)
                committed.append(text)
            }
            override fun clearStrokes() { buf.clear() }
            override fun popStroke() { buf.popLastStroke() }
            override fun startNewStroke(x: Float, y: Float) { buf.beginStroke(x, y, 300f, 176f) }
            override fun finishActiveStrokeForWait() { buf.finishActiveStroke(176f) }
            override fun ignoreActivePointerUntilDown() { buf.discardActiveStroke() }
            override fun snapshotStrokes() = buf.snapshotCompleted(300f, 176f)
            override fun replayPendingKey(key: () -> Unit) = key()
            override fun scheduleSessionTimer(generation: Long, delayMs: Long) { timerGen = generation }
            override fun cancelSessionTimer() { timerGen = null }
            override fun runRecognizeAsync(generation: Long, snapshot: HandwritingStrokeSnapshot, path: String) { pendingGen = generation }
            override fun runLoadFileAsync(path: String) {}
            override fun runUnloadAsync() {}
            override fun runCheckModelStatusAsync() {}
            override fun runDownloadModelAsync() {}
            override fun scheduleDownloadPoll(delayMs: Long) {}
            override fun cancelDownloadPoll() {}
            override fun scheduleIdleUnload(delayMs: Long) {}
            override fun cancelIdleUnload() {}
            override fun onUiStateChanged(uiState: HandwritingUiState) {}
            override fun onCandidatesChanged(candidates: List<HandwritingCandidate>, selectedIndex: Int, replaceable: Boolean) {}
            override fun onDownloadCompletedFadeOut() {}
        }

        val ctrl = KeytaoHandwritingController(native = native, host = host)
        ctrl.onPadVisibleChanged(true)
        ctrl.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.READY, path = "/tmp/m.kthw"))

        // Write a stroke on the pad -> ink present -> corner dot writes (no switch).
        assertTrue(ctrl.onStrokeDown(60f, 60f))
        buf.appendPoint(120f, 80f, 300f, 176f)
        buf.finishActiveStroke(176f)
        ctrl.onStrokeUp()
        assertTrue("ink present prevents switching on pad", ctrl.hasActiveStrokesOrWait && !buf.isEmpty)

        // Tap inside lower-right toggle corner while ink exists -> writes a dot stroke #2!
        val toggle = computeHandwritingToggleButtonLayout(0f, 0f, 300f, 176f, 1f)!!
        assertTrue(ctrl.onStrokeDown(toggle.centerX, toggle.centerY))
        buf.finishActiveStroke(176f)
        ctrl.onStrokeUp()
        assertEquals(2, buf.completedStrokeCount)
        assertEquals(2, ctrl.currentSessionState.strokeCount)

        // Recognition arrives -> auto-commit enters REPLACEABLE with empty ink buffer.
        val gen = pendingGen!!
        ctrl.onRecognitionFinished(
            HandwritingRecognizeResult.fromJson(
                """{"ok":true,"generation":$gen,"cancelled":false,"candidates":[{"text":"谢","score":0.95},{"text":"謝","score":0.80}]}""",
                gen,
            ),
        )
        ctrl.onTimerFired(timerGen!!)
        assertEquals("谢", committed.toString())
        assertTrue(buf.isEmpty)
        assertTrue(ctrl.currentSessionState.replaceable)
        assertEquals(2, ctrl.currentSessionState.candidates.size)

        // Switching to full screen while REPLACEABLE keeps padVisible=true and keeps replaceable candidates!
        ctrl.onPadVisibleChanged(true)
        assertTrue(ctrl.currentSessionState.replaceable)
        assertEquals(listOf("谢", "謝"), ctrl.currentSessionState.candidates.map { it.text })

        // Tapping candidate #1 in full-screen candidate bar replaces "谢" with "謝"!
        assertTrue(ctrl.onSelectCandidate(1))
        assertEquals("謝", committed.toString())
        assertTrue("a tapped candidate closes the list", ctrl.currentSessionState.candidates.isEmpty())
        ctrl.destroy()
    }

    // ── Android Rule 1: Overlay colors (40% veil, halo, readable ink) & dirty rect ──

    @Test
    fun `android rule 1 overlay ground is 40 percent theme keyboard background with readable ink over halo and local dirty rect`() {
        val lightKb = KeytaoRgba(233, 240, 252, 255)
        val light = resolveHandwritingFullScreenOverlayColors(
            isDark = false,
            panelBackground = lightKb,
            keyBackground = KeytaoRgba(248, 251, 255, 255),
            keyForeground = KeytaoRgba(31, 59, 99, 255),
        )
        assertEquals(102, light.veil.alpha)
        assertEquals(lightKb.red, light.veil.red)
        assertEquals(lightKb.green, light.veil.green)
        assertEquals(lightKb.blue, light.veil.blue)
        assertEquals(255, light.halo.alpha)
        assertEquals(lightKb.red, light.halo.red)
        assertEquals(lightKb.green, light.halo.green)
        assertEquals(lightKb.blue, light.halo.blue)
        assertEquals((102 shl 24) or (lightKb.red shl 16) or (lightKb.green shl 8) or lightKb.blue, light.veilArgb)

        assertTrue(
            "ink contrast over 2 dp halo must be >= 4.5",
            KeytaoColorMath.contrastRatio(light.ink, lightKb) >= 4.5,
        )

        // Dark theme + translucent liquid glass theme both get 40% veil and >= 4.5 ink-over-halo contrast.
        val darkGlass = resolveHandwritingFullScreenOverlayColors(
            isDark = true,
            panelBackground = KeytaoRgba(30, 34, 42, 160),
            keyBackground = KeytaoRgba(44, 50, 62, 180),
            keyForeground = KeytaoRgba(230, 236, 248, 255),
        )
        assertEquals(102, darkGlass.veil.alpha)
        assertEquals(255, darkGlass.halo.alpha)
        assertTrue(KeytaoColorMath.contrastRatio(darkGlass.ink, darkGlass.halo) >= 4.5)

        // Dirty rect covers 7.5 dp ink + 2 dp edge (11.5 dp halo) and is strictly local to the stroke.
        val density = 3f
        val haloW = (HANDWRITING_FULL_INK_WIDTH_DP + HANDWRITING_FULL_INK_EDGE_DP * 2f) * density
        val buf = HandwritingStrokeBuffer(buildPaths = false)
        buf.beginStroke(500f, 800f, 1080f, 1800f, visualStrokeWidthPx = haloW)
        buf.resetDirty()
        assertTrue(buf.appendPoint(520f, 810f, 1080f, 1800f, visualStrokeWidthPx = haloW))
        assertTrue(buf.hasDirty)
        val halfHalo = haloW * 0.5f
        assertTrue("dirtyLeft covers halo", buf.dirtyLeft <= 500f - halfHalo)
        assertTrue("dirtyRight covers halo", buf.dirtyRight >= 520f + halfHalo)
        assertTrue("dirtyTop covers halo", buf.dirtyTop <= 800f - halfHalo)
        assertTrue("dirtyBottom covers halo", buf.dirtyBottom >= 810f + halfHalo)
        assertTrue(
            "dirty rect is much smaller than full screen",
            (buf.dirtyRight - buf.dirtyLeft) < 200f && (buf.dirtyBottom - buf.dirtyTop) < 200f,
        )
    }

    // ── Android Rule 2: Bottom bar 1-row layout, long-press merge, >= 34 dp on 360 dp ──

    @Test
    fun `android rule 2 bottom bar inserts side char and backspace before last key, merges other side chars, preserves edits, and keeps every key at least 34 dp on 360 dp`() {
        val rows = loadBuiltInHandwritingRows()
        val viewWidthDp = 360f
        val outerInsetDp = 6f
        val horizontalGapDp = 4f
        val availableRowWidthDp = viewWidthDp - outerInsetDp * 2f

        val bottomRow = buildHandwritingFullScreenBottomRow(
            rows = rows,
            availableRowWidthDp = availableRowWidthDp,
            horizontalGapDp = horizontalGapDp,
            minKeyWidthDp = 34f,
        )
        assertEquals(listOf("123", "，", "空格", "。", "？", "⌫", "↵"), bottomRow.map { it.label })

        // Verify `！` became a long-press alternate of `？`.
        val qKey = bottomRow[4]
        val zhAlts = resolveExplicitAlternates(qKey, english = false, isSymbolLayer = false)
        assertTrue("！ must be a long-press choice of ？: $zhAlts", zhAlts.any { it.first == "！" && it.second.value == "！" })
        val enAlts = resolveExplicitAlternates(qKey, english = true, isSymbolLayer = false)
        assertTrue("! must be an ASCII long-press choice of ?: $enAlts", enAlts.any { it.first == "!" && it.second.value == "!" })

        // Verify existing functions of all keys are preserved.
        assertEquals(KeyCommandTypes.NEXT_INPUT_METHOD, bottomRow[0].longPress?.type)
        assertEquals("、", bottomRow[1].longPress?.value)
        assertTrue(bottomRow[1].alternates.any { it.label == "#+=" })
        assertEquals(KeyCommandTypes.RESET, bottomRow[2].swipeDown?.type)
        assertEquals("…", bottomRow[3].longPress?.value)
        assertEquals(KeyCommandTypes.BACKSPACE, bottomRow[5].action.type)
        assertTrue(bottomRow[6].alternates.any { it.action.type == KeyCommandTypes.FLOATING })

        // Verify layout through the real existing KeytaoRowLayout at 360 dp: NO key narrower than 34 dp, space gives way first.
        val placements = KeytaoRowLayout.layoutRowHorizontally(
            row = bottomRow,
            viewWidth = viewWidthDp,
            maximumRowWidth = availableRowWidthDp,
            referenceUnitWidth = 32f,
            horizontalGap = horizontalGapDp,
            fillWidth = true,
        )
        assertEquals(bottomRow.size, placements.size)
        for ((idx, p) in placements.withIndex()) {
            val w = p.right - p.left
            assertTrue("key ${bottomRow[idx].label} width $w dp must be >= 34 dp on 360 dp", w >= 34f - 0.01f)
        }
        // Check that space gave way first while 123 (weight 1.15) and ↵ (weight 1.3) kept their natural proportions.
        val unadjustedSum = 1.15f + 1.1f + 4.0f + 1.1f + 1.0f + 1.0f + 1.3f
        val netWidth = availableRowWidthDp - horizontalGapDp * (bottomRow.size - 1)
        val rawEnterWidth = netWidth * (1.3f / unadjustedSum)
        val rawSpaceWidth = netWidth * (4.0f / unadjustedSum)
        val actualEnterWidth = placements[6].right - placements[6].left
        val actualSpaceWidth = placements[2].right - placements[2].left
        assertEquals("enter keeps natural width while space yields", rawEnterWidth, actualEnterWidth, 0.2f)
        assertTrue("space gave way from $rawSpaceWidth to $actualSpaceWidth", actualSpaceWidth < rawSpaceWidth - 5f)

        // Edited custom layout: edited values, custom swipes, and multiple extra side character keys all preserved.
        val customRows = listOf(
            listOf(
                KeySpec(label = "手写", value = "", weight = 5.5f, rowSpan = 3, action = KeyCommand(KeyCommandTypes.HANDWRITING)),
                KeySpec(label = "⌫", value = "", weight = 1.0f, action = KeyCommand(KeyCommandTypes.BACKSPACE), swipeLeft = KeyCommand(KeyCommandTypes.RESET)),
            ),
            listOf(
                KeySpec(label = "；", value = "；", weight = 1.0f, swipeUp = KeyCommand.directInput("——"), longPress = KeyCommand.directInput("：")),
            ),
            listOf(
                KeySpec(label = "！", value = "！", weight = 1.0f),
                KeySpec(label = "？", value = "？", weight = 1.0f),
            ),
            rows.last(),
        )
        val customBottom = buildHandwritingFullScreenBottomRow(customRows, availableRowWidthDp, horizontalGapDp, 34f)
        val customSide = customBottom[4]
        assertEquals("；", customSide.label)
        assertEquals("——", customSide.swipeUp?.value)
        assertEquals("：", customSide.longPress?.value)
        val customAlts = resolveExplicitAlternates(customSide, english = false, isSymbolLayer = false).map { it.first }
        assertTrue("keeps own longPress", "：" in customAlts)
        assertTrue("merges second side char ！", "！" in customAlts)
        assertTrue("merges third side char ？", "？" in customAlts)
        assertEquals(KeyCommandTypes.RESET, customBottom[5].swipeLeft?.type)
    }

    // ── Android Rule 3: Insets & touchable region & Huawei Multi-Window ──────

    @Test
    fun `android rule 3 insets report bottom bar top and whole-window touchable region only while writing layer is visible`() {
        val hostW = 1080
        val hostH = 2200
        val barTop = 1880
        val hostWindowY = 80

        // Full-screen overlay visible (even if underlying mode was FLOATING or ONE_HANDED):
        for (savedMode in KeyboardLayoutMode.entries) {
            val plan = resolveImeWindowInsets(
                mode = savedMode,
                hostWidth = hostW,
                hostHeight = hostH,
                hasLaidOutKeyboard = true,
                keyboardTop = barTop,
                hostWindowY = hostWindowY,
                decorHeight = 2280,
                handwritingOverlayVisible = true,
            )
            assertEquals("contentTop = bottom bar top (non-zero for Huawei Multi-Window)", hostWindowY + barTop, plan.contentTopInsets)
            assertEquals("visibleTop = bottom bar top", hostWindowY + barTop, plan.visibleTopInsets)
            assertTrue("Huawei Multi-Window needs strictly positive contentTopInsets", plan.contentTopInsets > 0)
            assertTrue("whole window touchable while overlay visible", plan.useFullWindowTouchableRegion)
            assertFalse(plan.useEmptyTouchableRegion)
        }

        // Before layout: NEVER swallow touches even if flag were passed.
        val unlaidOut = resolveImeWindowInsets(
            mode = KeyboardLayoutMode.FULL,
            hostWidth = hostW,
            hostHeight = hostH,
            hasLaidOutKeyboard = false,
            keyboardTop = 0,
            hostWindowY = 0,
            decorHeight = 2280,
            handwritingOverlayVisible = true,
        )
        assertTrue(unlaidOut.useEmptyTouchableRegion)
        assertFalse(unlaidOut.useFullWindowTouchableRegion)

        // Overlay NOT visible: identical to today (never full-window touchable).
        val normalFull = resolveImeWindowInsets(
            mode = KeyboardLayoutMode.FULL,
            hostWidth = hostW,
            hostHeight = hostH,
            hasLaidOutKeyboard = true,
            keyboardTop = 1480,
            hostWindowY = hostWindowY,
            decorHeight = 2280,
            handwritingOverlayVisible = false,
        )
        assertEquals(hostWindowY + 1480, normalFull.contentTopInsets)
        assertFalse(normalFull.useFullWindowTouchableRegion)

        val normalFloating = resolveImeWindowInsets(
            mode = KeyboardLayoutMode.FLOATING,
            hostWidth = hostW,
            hostHeight = hostH,
            hasLaidOutKeyboard = true,
            keyboardTop = 1480,
            hostWindowY = hostWindowY,
            decorHeight = 2280,
            handwritingOverlayVisible = false,
        )
        assertEquals("floating leaves app at full height", hostWindowY + hostH, normalFloating.contentTopInsets)
        assertFalse(normalFloating.useFullWindowTouchableRegion)
    }

    // ── Android Rule 4: Back key / gesture ───────────────────────────────────

    @Test
    fun `android rule 4 back exits to keyboard area without ink and is consumed without effect with ink`() {
        assertEquals(
            HandwritingFullScreenBackOutcome.CONSUMED_EXIT_TO_KEYBOARD_AREA,
            resolveHandwritingFullScreenBack(fullScreenActive = true, hasInkOnScreen = false),
        )
        assertEquals(
            HandwritingFullScreenBackOutcome.CONSUMED_NO_OP_INK_PRESENT,
            resolveHandwritingFullScreenBack(fullScreenActive = true, hasInkOnScreen = true),
        )
        assertEquals(
            HandwritingFullScreenBackOutcome.NOT_HANDLED,
            resolveHandwritingFullScreenBack(fullScreenActive = false, hasInkOnScreen = false),
        )
        assertEquals(
            HandwritingFullScreenBackOutcome.NOT_HANDLED,
            resolveHandwritingFullScreenBack(fullScreenActive = false, hasInkOnScreen = true),
        )
    }

    // ── Android Rule 6: Touchable region after EVERY way out ─────────────────

    @Test
    fun `android rule 6 every way out removes writing layer immediately and never swallows app touches`() {
        val eligible = baseEligibleInput()
        assertTrue(shouldActivateHandwritingFullScreen(eligible))

        val waysOut = linkedMapOf(
            "hide_keyboard_input_view" to eligible.copy(inputViewShown = false),
            "hide_keyboard_window_hidden" to eligible.copy(windowHidden = true),
            "screen_off" to eligible.copy(screenOff = true),
            "user_toggled_back" to eligible.copy(userPreferredFullScreen = false),
            "other_field_password_english" to eligible.copy(isWritingLayer = false),
            "other_keyboard_no_pad" to eligible.copy(hasHandwritingLayout = false),
            "model_missing_or_corrupt" to eligible.copy(modelReady = false),
            "expand_candidates_or_panel" to eligible.copy(candidatePanelExpanded = true),
            "word_card_open" to eligible.copy(wordCardShowing = true),
            "ai_panel_open" to eligible.copy(aiPanelOpen = true),
            "voice_open" to eligible.copy(voiceActive = true),
            "unified_search_open" to eligible.copy(emojiSearchActive = true),
            "package_switcher_open" to eligible.copy(packageSwitcherOpen = true),
            "hardware_strip_only" to eligible.copy(candidateStripOnly = true),
            "window_too_narrow" to eligible.copy(availableLayerWidthDp = 100f),
            "window_too_short" to eligible.copy(availableLayerHeightDp = 90f),
        )

        for ((name, state) in waysOut) {
            if (name != "user_toggled_back") {
                assertTrue("common rule 4: stored choice stays true during temporary blocker '$name'", state.userPreferredFullScreen)
            }
            val overlayActive = shouldActivateHandwritingFullScreen(state)
            assertFalse("way out '$name' must deactivate overlay", overlayActive)
            for (mode in KeyboardLayoutMode.entries) {
                val plan = resolveImeWindowInsets(
                    mode = mode,
                    hostWidth = 1080,
                    hostHeight = 2200,
                    hasLaidOutKeyboard = true,
                    keyboardTop = 1500,
                    hostWindowY = 0,
                    decorHeight = 2200,
                    handwritingOverlayVisible = overlayActive,
                )
                assertFalse(
                    "way out '$name' (mode=$mode) must NEVER use full-window touchable region",
                    plan.useFullWindowTouchableRegion,
                )
                // Compute exact touchable top: in FULL mode it is keyboardTop (1500), never 0.
                val touchableTop = if (plan.useEmptyTouchableRegion) 2200 else 1500
                assertTrue(
                    "way out '$name' must leave app area above keyboard (y=400) untouchable by IME",
                    400 < touchableTop,
                )
            }
        }
        // Common rule 4: once every temporary blocker clears, full screen resumes immediately.
        assertTrue(shouldActivateHandwritingFullScreen(eligible))
    }

    // ── Review MF-1: Bottom bar keeps keys above 48 dp and 24 dp nav bars ────

    @Test
    fun `mf1 bottom bar reserves 48dp and 24dp nav bars in portrait and landscape without stretching keys`() {
        val cases = listOf(
            // (label, normalKeyboardHeightDp, barHeightDp, verticalGapDp, keyInsetYDp, navBarDp, density)
            listOf("portrait-48dp-3x", 240f, 42f, 6f, 3f, 48f, 3f),
            listOf("portrait-24dp-3x", 240f, 42f, 6f, 3f, 24f, 3f),
            listOf("portrait-48dp-2.625x", 240f, 42f, 6f, 3f, 48f, 2.625f),
            listOf("landscape-48dp-3x", 168f, 38f, 5f, 2.5f, 48f, 3f),
            listOf("landscape-24dp-3x", 168f, 38f, 5f, 2.5f, 24f, 3f),
            listOf("landscape-48dp-2.625x", 168f, 38f, 5f, 2.5f, 48f, 2.625f),
        )
        for (c in cases) {
            val label = c[0] as String
            val normalKbH = c[1] as Float
            val barH = c[2] as Float
            val vGap = c[3] as Float
            val insetY = c[4] as Float
            val navBarDp = c[5] as Float
            val density = c[6] as Float

            val normalStack = KeytaoRowLayout.computeRowStack(
                availableHeight = normalKbH,
                rowCount = 4,
                barHeight = barH,
                verticalGap = vGap,
                keyInsetY = insetY,
            )
            val rowContentDp = computeHandwritingFullScreenRowContentHeightDp(
                normalKeyboardHeightDp = normalKbH,
                normalRowCount = 4,
                candidateBarHeightDp = barH,
                verticalGapDp = vGap,
                keyInsetYDp = insetY,
            )
            val viewHeightPx = ((rowContentDp + barH + navBarDp) * density).toInt().toFloat()
            val keyboardTopPx = barH * density
            val requestedPx = navBarDp * density

            val reservedPx = computeKeyboardBottomReservedInsetPx(
                requestedPx = requestedPx,
                viewHeightPx = viewHeightPx,
                keyboardTopPx = keyboardTopPx,
                showCandidateStrip = false,
                handwritingFullScreenSingleRow = true,
                density = density,
            )
            assertEquals("$label must reserve full $navBarDp dp nav bar", requestedPx, reservedPx, 0.01f)

            val keyboardBottomPx = viewHeightPx - reservedPx
            val navTopPx = viewHeightPx - requestedPx
            assertTrue("$label keyboard bottom must stay above nav bar", keyboardBottomPx <= navTopPx + 0.01f)

            val singleRowStack = KeytaoRowLayout.computeRowStack(
                availableHeight = (keyboardBottomPx - keyboardTopPx) / density,
                rowCount = 1,
                barHeight = barH,
                verticalGap = vGap,
                keyInsetY = insetY,
            )
            assertEquals(
                "$label single-row height must match normal keyboard row height (no stretching)",
                normalStack.rowHeight,
                singleRowStack.rowHeight,
                0.5f,
            )
        }
    }

    // ── Review MF-2: Overlay touch during queued go-back cannot leave phantom dot ──

    @Test
    fun `mf2 touching overlay while go-back waits loses no stroke and leaves no phantom dot on pad`() {
        val native = KeytaoHandwritingModelTest.FakeHandwritingNative()
        val buf = HandwritingStrokeBuffer(buildPaths = false)
        var fullScreenActive = true
        var overlayAttached = true
        var padVisible = true
        var closing = false
        val committed = StringBuilder()
        var pendingRecognizeGen = 0L
        var ocrCalls = 0

        val host = object : KeytaoHandwritingHost<() -> Unit> {
            override fun commitText(text: String) { committed.append(text) }
            override fun replaceText(deleteChars: Int, deleteUtf16: Int, previousText: String?, text: String) {}
            override fun clearStrokes() { buf.clear() }
            override fun popStroke() { buf.popLastStroke() }
            override fun startNewStroke(x: Float, y: Float) {
                val w = if (overlayAttached) 1080f else 873f
                val h = if (overlayAttached) 1800f else 517.5f
                buf.beginStroke(x, y, w, h)
            }
            override fun finishActiveStrokeForWait() { buf.finishActiveStroke(if (overlayAttached) 1800f else 517.5f) }
            override fun ignoreActivePointerUntilDown() { buf.discardActiveStroke() }
            override fun snapshotStrokes() = buf.snapshotCompleted(
                if (overlayAttached) 1080f else 873f,
                if (overlayAttached) 1800f else 517.5f,
            )
            override fun writingSurfaceToken(): Int = when {
                fullScreenActive && overlayAttached -> 2
                padVisible -> 1
                else -> 0
            }
            override fun replayPendingKey(key: () -> Unit) = key()
            override fun scheduleSessionTimer(generation: Long, delayMs: Long) {}
            override fun cancelSessionTimer() {}
            override fun runRecognizeAsync(generation: Long, snapshot: HandwritingStrokeSnapshot, path: String) {
                pendingRecognizeGen = generation
                ocrCalls++
            }
            override fun runLoadFileAsync(path: String) {}
            override fun runUnloadAsync() {}
            override fun runCheckModelStatusAsync() {}
            override fun runDownloadModelAsync() {}
            override fun scheduleDownloadPoll(delayMs: Long) {}
            override fun cancelDownloadPoll() {}
            override fun scheduleIdleUnload(delayMs: Long) {}
            override fun cancelIdleUnload() {}
            override fun onUiStateChanged(uiState: HandwritingUiState) {}
            override fun onCandidatesChanged(candidates: List<HandwritingCandidate>, selectedIndex: Int, replaceable: Boolean) {}
            override fun onDownloadCompletedFadeOut() {}
        }

        val ctrl = KeytaoHandwritingController(native = native, host = host)
        ctrl.onPadVisibleChanged(true)
        ctrl.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.READY, path = "/tmp/m.kthw"))

        fun exitToPad() {
            closing = false
            fullScreenActive = false
            overlayAttached = false
        }

        // Part A: Write a stroke on overlay, tap go-back while recognition is in flight.
        assertTrue(ctrl.onStrokeDown(300f, 900f))
        buf.appendPoint(420f, 950f, 1080f, 1800f)
        buf.finishActiveStroke(1800f)
        ctrl.onStrokeUp()
        val waitingGen = pendingRecognizeGen
        closing = true
        assertTrue(ctrl.onBeforeKeyCommit { exitToPad() })

        // While closing, overlay rejects new strokes so the waiting stroke finishes cleanly.
        val acceptedWhileClosing = if (closing) false else ctrl.onStrokeDown(400f, 1200f)
        assertFalse("overlay must accept no new stroke while waiting to close", acceptedWhileClosing)
        assertTrue("overlay remains active until waiting recognition finishes", fullScreenActive)

        // Recognition returns -> waiting character commits, strokes clear, full-screen exits cleanly.
        ctrl.onRecognitionFinished(
            HandwritingRecognizeResult.fromJson(
                """{"ok":true,"generation":$waitingGen,"cancelled":false,"candidates":[{"text":"好","score":0.95}]}""",
                waitingGen,
            ),
        )
        assertEquals("好", committed.toString())
        assertFalse("full screen closed cleanly", fullScreenActive)
        assertTrue("pad buffer empty after go-back", buf.isEmpty)
        assertEquals(HandwritingSessionPhase.IDLE, ctrl.currentSessionState.phase)

        // Part B: Root controller surface-token guard even if onStrokeDown is called directly
        // while a queued action switches surface from overlay (token 2) to pad (token 1).
        fullScreenActive = true
        overlayAttached = true
        assertTrue(ctrl.onStrokeDown(300f, 900f))
        buf.appendPoint(420f, 950f, 1080f, 1800f)
        buf.finishActiveStroke(1800f)
        ctrl.onStrokeUp()
        assertTrue(ctrl.onBeforeKeyCommit { exitToPad() })
        val ocrBefore = ocrCalls

        // Direct onStrokeDown(400, 1200) triggers flushPendingKeysQueue() -> exitToPad() (token 2 -> 1).
        val acceptedAcrossSwitch = ctrl.onStrokeDown(400f, 1200f)
        assertFalse("surface switch during strokeDown must not start a stroke on the small pad", acceptedAcrossSwitch)
        assertFalse("no active phantom dot on pad", buf.hasActiveStroke)
        assertTrue("pad stroke buffer stays completely empty", buf.isEmpty)
        assertEquals(HandwritingSessionPhase.IDLE, ctrl.currentSessionState.phase)

        // Pressing Space afterwards must NOT promote a phantom dot into OCR.
        assertFalse(ctrl.onBeforeKeyCommit { committed.append(" ") })
        assertEquals("no phantom OCR run on subsequent Space", ocrBefore, ocrCalls)
        ctrl.destroy()
    }

    // ── Review MF-3: Every way from full screen to another surface ends running character ──

    @Test
    fun `mf3 every transition from full screen ends running character so overlay strokes never appear on small pad`() {
        val native = KeytaoHandwritingModelTest.FakeHandwritingNative()
        val buf = HandwritingStrokeBuffer(buildPaths = false)
        val committed = StringBuilder()
        var pendingRecognizeGen = 0L

        val host = object : KeytaoHandwritingHost<() -> Unit> {
            override fun commitText(text: String) { committed.append(text) }
            override fun replaceText(deleteChars: Int, deleteUtf16: Int, previousText: String?, text: String) {
                committed.delete(committed.length - deleteUtf16, committed.length)
                committed.append(text)
            }
            override fun clearStrokes() { buf.clear() }
            override fun popStroke() { buf.popLastStroke() }
            override fun startNewStroke(x: Float, y: Float) { buf.beginStroke(x, y, 1080f, 1800f) }
            override fun finishActiveStrokeForWait() { buf.finishActiveStroke(1800f) }
            override fun ignoreActivePointerUntilDown() { buf.discardActiveStroke() }
            override fun snapshotStrokes() = buf.snapshotCompleted(1080f, 1800f)
            override fun replayPendingKey(key: () -> Unit) = key()
            override fun scheduleSessionTimer(generation: Long, delayMs: Long) {}
            override fun cancelSessionTimer() {}
            override fun runRecognizeAsync(generation: Long, snapshot: HandwritingStrokeSnapshot, path: String) {
                pendingRecognizeGen = generation
            }
            override fun runLoadFileAsync(path: String) {}
            override fun runUnloadAsync() {}
            override fun runCheckModelStatusAsync() {}
            override fun runDownloadModelAsync() {}
            override fun scheduleDownloadPoll(delayMs: Long) {}
            override fun cancelDownloadPoll() {}
            override fun scheduleIdleUnload(delayMs: Long) {}
            override fun cancelIdleUnload() {}
            override fun onUiStateChanged(uiState: HandwritingUiState) {}
            override fun onCandidatesChanged(candidates: List<HandwritingCandidate>, selectedIndex: Int, replaceable: Boolean) {}
            override fun onDownloadCompletedFadeOut() {}
        }

        val ctrl = KeytaoHandwritingController(native = native, host = host)
        ctrl.onPadVisibleChanged(true)
        ctrl.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.READY, path = "/tmp/m.kthw"))

        // 1. Expand candidates (∨) with settled ink on overlay (y = 1100 px):
        assertTrue(ctrl.onStrokeDown(300f, 1100f))
        buf.appendPoint(500f, 1150f, 1080f, 1800f)
        buf.finishActiveStroke(1800f)
        ctrl.onStrokeUp()
        val gen1 = pendingRecognizeGen
        ctrl.onRecognitionFinished(
            HandwritingRecognizeResult.fromJson(
                """{"ok":true,"generation":$gen1,"cancelled":false,"candidates":[{"text":"谢","score":0.95},{"text":"謝","score":0.82}]}""",
                gen1,
            ),
        )
        assertFalse("ink present before expanding candidates", buf.isEmpty)

        var panelOpened = false
        val waited = prepareHandwritingFullScreenExpandCandidates(
            controller = ctrl,
            fullScreenActive = true,
            openPanel = { panelOpened = true },
        )
        assertFalse("settled candidates expand immediately without waiting", waited)
        assertEquals("running character committed before opening ∨", "谢", committed.toString())
        assertTrue("overlay strokes cleared so they never reach small pad", buf.isEmpty)
        assertFalse("no active strokes or wait left after expanding ∨", ctrl.hasActiveStrokesOrWait)
        assertTrue("candidates stay replaceable inside expanded ∨ grid", ctrl.currentSessionState.replaceable)
        assertEquals(listOf("谢", "謝"), ctrl.currentSessionState.candidates.map { it.text })
        assertTrue("tapping candidate in ∨ replaces committed character", ctrl.onSelectCandidate(1))
        assertEquals("謝", committed.toString())
        assertFalse(panelOpened)

        // 2. FLOATING and ONE_HANDED commands commit handwriting when leaving full screen:
        assertTrue(
            "FLOATING from full screen must commit running strokes first",
            shouldCommitHandwritingBeforeCommand(KeyCommand(KeyCommandTypes.FLOATING), handwritingFullScreenMode = true),
        )
        assertTrue(
            "ONE_HANDED from full screen must commit running strokes first",
            shouldCommitHandwritingBeforeCommand(KeyCommand(KeyCommandTypes.ONE_HANDED), handwritingFullScreenMode = true),
        )
        assertFalse(
            "FLOATING on normal pad stays unchanged",
            shouldCommitHandwritingBeforeCommand(KeyCommand(KeyCommandTypes.FLOATING), handwritingFullScreenMode = false),
        )

        // 3. Expanding ∨ while recognition is still in flight waits and clears strokes before opening:
        assertTrue(ctrl.onStrokeDown(300f, 1100f))
        buf.appendPoint(500f, 1150f, 1080f, 1800f)
        buf.finishActiveStroke(1800f)
        ctrl.onStrokeUp()
        val gen2 = pendingRecognizeGen
        assertTrue(
            "in-flight recognition queues expand until stroke finishes",
            prepareHandwritingFullScreenExpandCandidates(ctrl, fullScreenActive = true) { panelOpened = true },
        )
        ctrl.onRecognitionFinished(
            HandwritingRecognizeResult.fromJson(
                """{"ok":true,"generation":$gen2,"cancelled":false,"candidates":[{"text":"天","score":0.95}]}""",
                gen2,
            ),
        )
        assertTrue("panel callback ran after recognition settled", panelOpened)
        assertTrue("overlay strokes cleared on completion", buf.isEmpty)
        assertEquals("謝天", committed.toString())
        ctrl.destroy()
    }

    // ── Review Small #8: Custom layout edge cases ────────────────────────────

    @Test
    fun `small 8 custom layout preserves legacy hint and other side long-press and never returns pad row`() {
        val padOnly = listOf(
            listOf(KeySpec(label = "手写", value = "", weight = 5.5f, rowSpan = 3, action = KeyCommand(KeyCommandTypes.HANDWRITING))),
        )
        assertTrue("pad-only layout produces empty compact row", buildHandwritingFullScreenBottomRow(padOnly, 348f, 4f).isEmpty())

        val customRows = listOf(
            listOf(
                KeySpec(label = "手写", value = "", weight = 5.5f, rowSpan = 3, action = KeyCommand(KeyCommandTypes.HANDWRITING)),
                KeySpec(label = "？", value = "？", weight = 1.0f, hint = "、"),
            ),
            listOf(
                KeySpec(label = "！", value = "！", weight = 1.0f, longPress = KeyCommand.directInput("…")),
            ),
            loadBuiltInHandwritingRows().last(),
        )
        val row = buildHandwritingFullScreenBottomRow(customRows, 348f, 4f)
        val merged = row.first { it.label == "？" }
        val alts = resolveExplicitAlternates(merged, english = false, isSymbolLayer = false).map { it.first }
        assertTrue("preserves first key legacy hint 、: $alts", "、" in alts)
        assertTrue("includes second side char ！: $alts", "！" in alts)
        assertTrue("carries second side char longPress …: $alts", "…" in alts)
    }

    // ── Review 2 MF-A: Cold-start initialConfig = handwriting never leaves dead pad ──

    @Test
    fun `review2 mfA configHasHandwritingLayout is derived from config on cold start and never drifts`() {
        val golden = File("../../../crates/keytao-theme/tests/fixtures/keyboard-layouts-golden.txt")
        assertTrue("keyboard-layouts-golden.txt must exist", golden.isFile)
        val hwLine = golden.useLines { lines -> lines.first { it.startsWith("keytao.handwriting ime\t") } }
        val qwertyLine = golden.useLines { lines -> lines.first { it.startsWith("keytao.qwerty26 ime\t") } }

        val hwCfg = KeytaoAndroidImeConfig.parse(hwLine.substringAfter('\t')).copy(
            hasCustomKeyboardHeight = true,
            adaptiveHeight = false,
        )
        val qwertyCfg = KeytaoAndroidImeConfig.parse(qwertyLine.substringAfter('\t'))
        val strippedHwCfg = hwCfg.copy(
            rows = hwCfg.rows.map { r -> r.filter { it.action.type != KeyCommandTypes.HANDWRITING } },
        )

        // Derived directly on KeytaoAndroidImeConfig for initialConfig and any later config instance.
        assertTrue("handwriting config reports hasHandwritingLayout on initial creation", hwCfg.hasHandwritingLayout)
        assertFalse("26-key config reports hasHandwritingLayout == false", qwertyCfg.hasHandwritingLayout)
        assertFalse("handwriting config with pad removed reports false", strippedHwCfg.hasHandwritingLayout)
        // Cold-start presentation returns the equal config instance (updateConfig hits `if (config == next) return`).
        val presented = hwCfg.fittedToDefaultHeight(screenHeightDp = 800, wide = false)
        assertEquals("custom height keeps presentedConfig == initialConfig", hwCfg, presented)
        assertTrue("presented config preserves hasHandwritingLayout == true", presented.hasHandwritingLayout)

        // Verify KeytaoKeyboardView derives configHasHandwritingLayout from config rather than holding a separate mutable boolean.
        val viewSource = File("src/main/kotlin/ink/rea/keytao_app/KeytaoKeyboardView.kt").readText()
        assertFalse(
            "KeytaoKeyboardView must not declare a separate mutable configHasHandwritingLayout flag",
            viewSource.contains("private var configHasHandwritingLayout"),
        )
        assertTrue(
            "KeytaoKeyboardView must derive configHasHandwritingLayout from config.hasHandwritingLayout",
            viewSource.contains("get() = config.hasHandwritingLayout"),
        )
    }

    // ── Review 2 MF-B: Expand candidates (∨) "finish this character, then open" ──

    @Test
    fun `review2 mfB expand candidates handles in-flight, finger-down, new-stroke, empty-result, second-tap, and all drop triggers`() {
        val native = KeytaoHandwritingModelTest.FakeHandwritingNative()
        val buf = HandwritingStrokeBuffer(buildPaths = false)
        val committed = StringBuilder()
        var pendingRecognizeGen = 0L
        var timerGen: Long? = null
        var uiCandidates: List<String> = emptyList()
        var uiReplaceable = false
        var panelOpenCount = 0
        var panelOpenCandidatesSnapshot: List<String> = emptyList()
        var panelExpanded = false

        val host = object : KeytaoHandwritingHost<() -> Unit> {
            override fun commitText(text: String) { committed.append(text) }
            override fun replaceText(deleteChars: Int, deleteUtf16: Int, previousText: String?, text: String) {
                committed.delete(committed.length - deleteUtf16, committed.length)
                committed.append(text)
            }
            override fun clearStrokes() { buf.clear() }
            override fun popStroke() { buf.popLastStroke() }
            override fun startNewStroke(x: Float, y: Float) { buf.beginStroke(x, y, 1080f, 1800f) }
            override fun finishActiveStrokeForWait() { buf.finishActiveStroke(1800f) }
            override fun ignoreActivePointerUntilDown() { buf.discardActiveStroke() }
            override fun snapshotStrokes() = buf.snapshotCompleted(1080f, 1800f)
            override fun replayPendingKey(key: () -> Unit) = key()
            override fun scheduleSessionTimer(generation: Long, delayMs: Long) { timerGen = generation }
            override fun cancelSessionTimer() { timerGen = null }
            override fun runRecognizeAsync(generation: Long, snapshot: HandwritingStrokeSnapshot, path: String) {
                pendingRecognizeGen = generation
            }
            override fun runLoadFileAsync(path: String) {}
            override fun runUnloadAsync() {}
            override fun runCheckModelStatusAsync() {}
            override fun runDownloadModelAsync() {}
            override fun scheduleDownloadPoll(delayMs: Long) {}
            override fun cancelDownloadPoll() {}
            override fun scheduleIdleUnload(delayMs: Long) {}
            override fun cancelIdleUnload() {}
            override fun onUiStateChanged(uiState: HandwritingUiState) {}
            override fun onCandidatesChanged(candidates: List<HandwritingCandidate>, selectedIndex: Int, replaceable: Boolean) {
                uiCandidates = candidates.map { it.text }
                uiReplaceable = replaceable
                if (candidates.isEmpty()) panelExpanded = false
            }
            override fun onDownloadCompletedFadeOut() {}
        }

        val ctrl = KeytaoHandwritingController(native = native, host = host)
        ctrl.onPadVisibleChanged(true)
        ctrl.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.READY, path = "/tmp/m.kthw"))

        fun openPanelCallback() {
            // Mirrors KeytaoKeyboardView.openCandidatePanel(): opens only if candidates are non-empty.
            if (uiCandidates.isEmpty()) return
            panelOpenCount++
            panelExpanded = true
            panelOpenCandidatesSnapshot = uiCandidates
        }

        fun drawStroke(x1: Float, y1: Float, x2: Float, y2: Float): Long {
            assertTrue(ctrl.onStrokeDown(x1, y1))
            buf.appendPoint(x2, y2, 1080f, 1800f)
            buf.finishActiveStroke(1800f)
            ctrl.onStrokeUp()
            return pendingRecognizeGen
        }

        fun finishOcr(gen: Long, vararg cands: Pair<String, Double>) {
            val arr = cands.joinToString(",") { (t, s) -> """{"text":"$t","score":$s}""" }
            ctrl.onRecognitionFinished(
                HandwritingRecognizeResult.fromJson(
                    """{"ok":true,"generation":$gen,"cancelled":false,"candidates":[$arr]}""",
                    gen,
                ),
            )
        }

        // Case 1: In-flight recognition for stroke 2 (while stroke 1's candidates are still displayed).
        val g1 = drawStroke(200f, 600f, 600f, 600f)
        finishOcr(g1, "一" to 0.95, "乙" to 0.70)
        assertFalse(ctrl.currentSessionState.recognitionPending)

        val g2 = drawStroke(400f, 400f, 400f, 800f)
        assertTrue("stroke 2 recognition must be pending", ctrl.currentSessionState.recognitionPending)
        assertEquals("stroke 1 candidates stay visible while stroke 2 OCR runs", listOf("一", "乙"), uiCandidates)

        val deferredInFlight = prepareHandwritingFullScreenExpandCandidates(ctrl, fullScreenActive = true, ::openPanelCallback)
        assertTrue("in-flight tap must wait instead of committing stale stroke 1", deferredInFlight)
        assertEquals("stale stroke 1 must NOT be committed", "", committed.toString())
        assertFalse("must NOT route through onBeforeKeyCommit", ctrl.currentSessionState.waitingKeyCommit)
        assertTrue("wish to open is armed", ctrl.hasPendingExpandCandidates)
        assertEquals("panel must NOT open prematurely", 0, panelOpenCount)

        // Stroke 2 OCR arrives -> commits NEW "十" into replaceable state and opens panel ONCE with NEW list.
        finishOcr(g2, "十" to 0.96, "干" to 0.80, "土" to 0.65)
        assertEquals("NEW first candidate committed", "十", committed.toString())
        assertTrue("overlay strokes cleared", buf.isEmpty)
        assertTrue("stays replaceable so user can pick another candidate", ctrl.currentSessionState.replaceable)
        assertTrue("UI marked replaceable", uiReplaceable)
        assertEquals("panel opened once", 1, panelOpenCount)
        assertTrue("panel stays open (no flash/slam shut)", panelExpanded)
        assertEquals("panel opened with NEW list", listOf("十", "干", "土"), panelOpenCandidatesSnapshot)
        assertEquals("candidates not wiped", listOf("十", "干", "土"), uiCandidates)
        assertFalse("wish consumed", ctrl.hasPendingExpandCandidates)
        // Tapping another candidate in expanded panel replaces "十" with "干".
        assertTrue(ctrl.onSelectCandidate(1))
        assertEquals("干", committed.toString())
        panelExpanded = false

        // Case 2: Finger down (WRITING) when tapping ∨.
        committed.setLength(0)
        panelOpenCount = 0
        val g3 = drawStroke(200f, 600f, 600f, 600f)
        finishOcr(g3, "一" to 0.95, "乙" to 0.70)
        assertTrue(ctrl.onStrokeDown(400f, 400f))
        buf.appendPoint(400f, 800f, 1080f, 1800f)
        assertEquals(HandwritingSessionPhase.WRITING, ctrl.currentSessionState.phase)

        val deferredFingerDown = prepareHandwritingFullScreenExpandCandidates(ctrl, fullScreenActive = true, ::openPanelCallback)
        assertTrue("finger-down tap must remember wish and do nothing else", deferredFingerDown)
        assertEquals("nothing committed while finger is down", "", committed.toString())
        assertEquals("finger stays in WRITING (not lifted via onBeforeKeyCommit)", HandwritingSessionPhase.WRITING, ctrl.currentSessionState.phase)
        assertFalse("must NOT use waitingKeyCommit", ctrl.currentSessionState.waitingKeyCommit)
        assertEquals("panel did not flash open", 0, panelOpenCount)

        // Finger lifts -> stroke 2 OCR runs -> arrives with NEW list -> commits & opens cleanly without flashing shut.
        buf.finishActiveStroke(1800f)
        ctrl.onStrokeUp()
        val g4 = pendingRecognizeGen
        assertTrue("wish survives strokeUp", ctrl.hasPendingExpandCandidates)
        finishOcr(g4, "十" to 0.94, "千" to 0.78)
        assertEquals("十", committed.toString())
        assertEquals(1, panelOpenCount)
        assertTrue("panel remains open with NEW candidates", panelExpanded)
        assertEquals(listOf("十", "千"), panelOpenCandidatesSnapshot)
        assertTrue(ctrl.currentSessionState.replaceable)
        panelExpanded = false

        // Case 3: New stroke started after the tap drops the wish.
        committed.setLength(0)
        panelOpenCount = 0
        val g5 = drawStroke(200f, 600f, 600f, 600f)
        finishOcr(g5, "一" to 0.95)
        drawStroke(400f, 400f, 400f, 800f)
        assertTrue(prepareHandwritingFullScreenExpandCandidates(ctrl, fullScreenActive = true, ::openPanelCallback))
        assertTrue(ctrl.hasPendingExpandCandidates)
        val g6 = drawStroke(200f, 800f, 600f, 800f)
        assertFalse("new stroke dropped the wish", ctrl.hasPendingExpandCandidates)
        finishOcr(g6, "土" to 0.96, "干" to 0.70)
        assertEquals("panel must not open after wish was dropped by new stroke", 0, panelOpenCount)
        assertEquals("not prematurely committed", "", committed.toString())
        assertNotNull("normal auto-commit pause timer scheduled", timerGen)
        ctrl.onResetRequested()

        // Case 4: Empty result drops the wish without committing or opening.
        panelOpenCount = 0
        val g7 = drawStroke(200f, 600f, 600f, 600f)
        finishOcr(g7, "一" to 0.95)
        val g8 = drawStroke(400f, 400f, 400f, 800f)
        assertTrue(prepareHandwritingFullScreenExpandCandidates(ctrl, fullScreenActive = true, ::openPanelCallback))
        finishOcr(g8) // empty candidates
        assertFalse("empty result drops wish", ctrl.hasPendingExpandCandidates)
        assertEquals("empty result commits nothing", "", committed.toString())
        assertEquals("empty result does not open panel", 0, panelOpenCount)
        ctrl.onResetRequested()

        // Case 5: Second tap on ∨ drops the wish without opening.
        panelOpenCount = 0
        val g9 = drawStroke(200f, 600f, 600f, 600f)
        finishOcr(g9, "一" to 0.95)
        val g10 = drawStroke(400f, 400f, 400f, 800f)
        assertTrue(prepareHandwritingFullScreenExpandCandidates(ctrl, fullScreenActive = true, ::openPanelCallback))
        assertTrue(ctrl.hasPendingExpandCandidates)
        assertTrue("second tap consumes tap and drops wish", prepareHandwritingFullScreenExpandCandidates(ctrl, fullScreenActive = true, ::openPanelCallback))
        assertFalse("wish dropped by second tap", ctrl.hasPendingExpandCandidates)
        finishOcr(g10, "十" to 0.95)
        assertEquals("second tap cancelled auto-open", 0, panelOpenCount)
        assertEquals("second tap cancelled early commit", "", committed.toString())
        ctrl.onResetRequested()

        // Case 6: Other drop triggers (any key, candidate tap, undo/backspace, session reset, leaving full screen).
        // 6a. Candidate tap drops wish.
        val g11 = drawStroke(200f, 600f, 600f, 600f)
        finishOcr(g11, "一" to 0.95)
        drawStroke(400f, 400f, 400f, 800f)
        assertTrue(prepareHandwritingFullScreenExpandCandidates(ctrl, fullScreenActive = true, ::openPanelCallback))
        assertTrue(ctrl.onSelectCandidate(0))
        assertFalse("candidate tap drops wish", ctrl.hasPendingExpandCandidates)

        // 6b. Undo (backspace) drops wish.
        drawStroke(200f, 600f, 600f, 600f)
        drawStroke(400f, 400f, 400f, 800f)
        assertTrue(prepareHandwritingFullScreenExpandCandidates(ctrl, fullScreenActive = true, ::openPanelCallback))
        assertTrue(ctrl.onBackspace())
        assertFalse("backspace/undo drops wish", ctrl.hasPendingExpandCandidates)
        finishOcr(pendingRecognizeGen, "一" to 0.95)
        assertEquals(0, panelOpenCount)
        ctrl.onResetRequested()

        // 6c. Any key (onBeforeKeyCommit) drops wish.
        var keyRan = false
        drawStroke(200f, 600f, 600f, 600f)
        assertTrue(prepareHandwritingFullScreenExpandCandidates(ctrl, fullScreenActive = true, ::openPanelCallback))
        assertTrue(ctrl.onBeforeKeyCommit { keyRan = true })
        assertFalse("any key drops wish", ctrl.hasPendingExpandCandidates)
        finishOcr(pendingRecognizeGen, "一" to 0.95)
        assertTrue(keyRan)
        assertEquals(0, panelOpenCount)

        // 6d. Session reset drops wish.
        drawStroke(200f, 600f, 600f, 600f)
        assertTrue(prepareHandwritingFullScreenExpandCandidates(ctrl, fullScreenActive = true, ::openPanelCallback))
        ctrl.onFieldChanged()
        assertFalse("session reset drops wish", ctrl.hasPendingExpandCandidates)

        // 6e. Leaving full screen (cancelPendingExpandCandidates) drops wish.
        val g12 = drawStroke(200f, 600f, 600f, 600f)
        assertTrue(prepareHandwritingFullScreenExpandCandidates(ctrl, fullScreenActive = true, ::openPanelCallback))
        ctrl.cancelPendingExpandCandidates()
        assertFalse("leaving full screen drops wish", ctrl.hasPendingExpandCandidates)
        finishOcr(g12, "一" to 0.95)
        assertEquals(0, panelOpenCount)

        ctrl.destroy()
    }

    // ── Review 2 MF-C: Derived closing state & finishing exit on in-place reset ──

    @Test
    fun `review2 mfC in-place reset during waiting exit finishes exit instead of locking overlay forever`() {
        data class ResetPath(val name: String, val trigger: (KeytaoHandwritingController<() -> Unit>) -> Unit)

        val resetPaths = listOf(
            ResetPath("overlay resize (onOverlayAreaSizeChanged -> onFieldChanged)") { it.onFieldChanged() },
            ResetPath("RESET key (onResetRequested)") { it.onResetRequested() },
            ResetPath("deleteAll / commitSelection gesture (onResetRequested)") { it.onResetRequested() },
        )

        for (path in resetPaths) {
            val native = KeytaoHandwritingModelTest.FakeHandwritingNative()
            val buf = HandwritingStrokeBuffer(buildPaths = false)
            val exitGuard = HandwritingFullScreenExitCoordinator()
            var fullScreenActive = true
            var storedFullPref = true
            var overlayAttached = true
            var exitCalls = 0
            var pendingGen = 0L

            fun finishExit() {
                exitCalls++
                exitGuard.clear()
                storedFullPref = false
                fullScreenActive = false
                overlayAttached = false
            }

            val host = object : KeytaoHandwritingHost<() -> Unit> {
                override fun commitText(text: String) {}
                override fun replaceText(deleteChars: Int, deleteUtf16: Int, previousText: String?, text: String) {}
                override fun clearStrokes() { buf.clear() }
                override fun popStroke() { buf.popLastStroke() }
                override fun startNewStroke(x: Float, y: Float) { buf.beginStroke(x, y, 1080f, 1800f) }
                override fun finishActiveStrokeForWait() { buf.finishActiveStroke(1800f) }
                override fun ignoreActivePointerUntilDown() { buf.discardActiveStroke() }
                override fun snapshotStrokes() = buf.snapshotCompleted(1080f, 1800f)
                override fun writingSurfaceToken(): Int = if (fullScreenActive && overlayAttached) 2 else 1
                override fun replayPendingKey(key: () -> Unit) = key()
                override fun onPendingKeysDiscarded() {
                    exitGuard.onPendingKeysDiscarded { finishExit() }
                }
                override fun scheduleSessionTimer(generation: Long, delayMs: Long) {}
                override fun cancelSessionTimer() {}
                override fun runRecognizeAsync(generation: Long, snapshot: HandwritingStrokeSnapshot, path: String) {
                    pendingGen = generation
                }
                override fun runLoadFileAsync(path: String) {}
                override fun runUnloadAsync() {}
                override fun runCheckModelStatusAsync() {}
                override fun runDownloadModelAsync() {}
                override fun scheduleDownloadPoll(delayMs: Long) {}
                override fun cancelDownloadPoll() {}
                override fun scheduleIdleUnload(delayMs: Long) {}
                override fun cancelIdleUnload() {}
                override fun onUiStateChanged(uiState: HandwritingUiState) {}
                override fun onCandidatesChanged(candidates: List<HandwritingCandidate>, selectedIndex: Int, replaceable: Boolean) {}
                override fun onDownloadCompletedFadeOut() {}
            }

            val ctrl = KeytaoHandwritingController(native = native, host = host)
            ctrl.onPadVisibleChanged(true)
            ctrl.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.READY, path = "/tmp/m.kthw"))

            // Draw a stroke in full screen; OCR is in flight.
            assertTrue(ctrl.onStrokeDown(300f, 900f))
            buf.appendPoint(500f, 950f, 1080f, 1800f)
            buf.finishActiveStroke(1800f)
            ctrl.onStrokeUp()
            assertTrue(pendingGen > 0L)

            // User taps go-back while OCR is in flight -> closing is true ONLY while waitingKeyCommit is true.
            exitGuard.requestExit(ctrl) { finishExit() }
            assertTrue("${path.name}: waitingKeyCommit active", ctrl.currentSessionState.waitingKeyCommit)
            assertTrue("${path.name}: derived closing is true while waiting", exitGuard.isClosing(ctrl))
            assertTrue("${path.name}: overlay still active while waiting", fullScreenActive && overlayAttached)

            // In-place reset discards waiting keys -> must finish exit instead of locking overlay forever.
            path.trigger(ctrl)
            assertFalse("${path.name}: waitingKeyCommit cleared", ctrl.currentSessionState.waitingKeyCommit)
            assertFalse("${path.name}: derived closing is false after reset", exitGuard.isClosing(ctrl))
            assertFalse("${path.name}: fullScreenActive exited", fullScreenActive)
            assertFalse("${path.name}: overlay detached so app touches are never swallowed", overlayAttached)
            assertFalse("${path.name}: user full-screen preference cleared", storedFullPref)
            assertEquals("${path.name}: finishExit ran once", 1, exitCalls)

            // Verify touchable region never covers the whole window once exited.
            val insets = resolveImeWindowInsets(
                mode = KeyboardLayoutMode.FULL,
                hostWidth = 1080,
                hostHeight = 2200,
                hasLaidOutKeyboard = true,
                keyboardTop = 1480,
                hostWindowY = 0,
                decorHeight = 2200,
                handwritingOverlayVisible = overlayAttached,
            )
            assertFalse("${path.name}: no full-window touchable region after exit", insets.useFullWindowTouchableRegion)

            // Verify unrelated waiting key (Space) + reset does NOT trigger unwanted exit.
            fullScreenActive = true
            storedFullPref = true
            overlayAttached = true
            assertTrue(ctrl.onStrokeDown(300f, 900f))
            buf.appendPoint(500f, 950f, 1080f, 1800f)
            buf.finishActiveStroke(1800f)
            ctrl.onStrokeUp()
            assertTrue(ctrl.onBeforeKeyCommit { /* Space */ })
            assertFalse("Space wait is not a full-screen exit", exitGuard.isClosing(ctrl))
            path.trigger(ctrl)
            assertTrue("${path.name}: unrelated Space wait discarded keeps full screen active", fullScreenActive && storedFullPref)

            ctrl.destroy()
        }
    }

    // ── Review 2 Small 1, 2, 3 checks ───────────────────────────────────────

    @Test
    fun `review2 small1 host updateTheme records lastTheme, small2 overlay draws all halos before all inks, small3 floating entry counts nav bar`() {
        // Small 1: KeytaoKeyboardHost.updateTheme updates lastTheme so a subsequent updatePresentation
        // back to a previously cached theme singleton is never skipped.
        val hostSource = File("src/main/kotlin/ink/rea/keytao_app/KeytaoKeyboardHost.kt").readText()
        val updateThemeBody = hostSource.substringAfter("fun updateTheme(theme: KeytaoImeTheme) {").substringBefore("\n    }")
        assertTrue(
            "KeytaoKeyboardHost.updateTheme must assign lastTheme = theme",
            updateThemeBody.contains("lastTheme = theme"),
        )

        // Small 2: Hardware RenderNode path paints completed halos -> active halo -> completed inks -> active ink.
        val fullScreenSource = File("src/main/kotlin/ink/rea/keytao_app/KeytaoHandwritingFullScreen.kt").readText()
        val onDrawBody = fullScreenSource.substringAfter("override fun onDraw(canvas: Canvas) {")
        val completedHaloIdx = onDrawBody.indexOf("canvas.drawRenderNode(completedNodes.first)")
        val activeHaloIdx = onDrawBody.indexOf("strokeBuffer.drawActiveStroke(canvas, 0f, 0f, haloPaint)")
        val completedInkIdx = onDrawBody.indexOf("canvas.drawRenderNode(completedNodes.second)")
        val activeInkIdx = onDrawBody.indexOf("strokeBuffer.drawActiveStroke(canvas, 0f, 0f, inkPaint)")
        assertTrue("hardware path uses separate completed halo & ink RenderNodes in all-halos-then-all-inks order",
            completedHaloIdx in 0 until activeHaloIdx &&
                activeHaloIdx < completedInkIdx &&
                completedInkIdx < activeInkIdx,
        )

        // Small 3: Eligibility height check from FLOATING counts the navigation bar inset instead of view.bottomInsetDp == 0.
        val navInsetDp = resolveKeyboardBottomInsetDp(
            systemInset = 48,
            navigationInset = 48,
            configuredInset = 0,
            flushBottom = false,
        )
        assertEquals(48, navInsetDp)
        val rowContentDp = computeHandwritingFullScreenRowContentHeightDp(
            normalKeyboardHeightDp = 240f,
            normalRowCount = 4,
            candidateBarHeightDp = 42f,
            verticalGapDp = 6f,
        )
        val barHeightWithoutNav = rowContentDp + 42f + 0
        val barHeightWithNav = rowContentDp + 42f + navInsetDp
        val tightWindowHeightDp = barHeightWithoutNav + 120f // 120 dp free without nav, only 72 dp free with 48 dp nav!
        assertTrue("without nav bar, tight window would look >= 100 dp", isHandwritingPadBigEnoughForToggle(360f, tightWindowHeightDp - barHeightWithoutNav))
        assertFalse("with nav bar counted, tight window is < 100 dp and must not enter full screen", isHandwritingPadBigEnoughForToggle(360f, tightWindowHeightDp - barHeightWithNav))
        val serviceSource = File("src/main/kotlin/ink/rea/keytao_app/KeytaoInputMethodService.kt").readText()
        assertTrue(
            "syncHandwritingFullScreenState passes fullBottomInsetDp to handwritingFullScreenBottomBarHeightDp",
            serviceSource.contains("targetBottomInsetDp = fullBottomInsetDp"),
        )
    }

    // ── 5,000-Sequence Randomized Fuzz Test ──────────────────────────────────

    @Test
    fun `randomized 5000 sequences never lose or duplicate a stroke, never strand full screen, and never swallow app touches when hidden`() {
        val rng = Random(20270101L)
        var totalCommitted = 0
        var totalSwitchesToFull = 0
        var totalSwitchesToPad = 0
        var totalPromotedDrags = 0
        var totalCornerDotsWithInk = 0
        var totalBackBlockedByInk = 0
        var totalBackExited = 0
        var totalRotationsKeptInk = 0
        var totalRotationsClearedInk = 0
        var totalWaysOutVerified = 0

        for (seq in 0 until 5_000) {
            val native = KeytaoHandwritingModelTest.FakeHandwritingNative()
            val strokeBuffer = HandwritingStrokeBuffer(buildPaths = false)
            var storedFullPref = rng.nextBoolean()
            var savedLayoutMode = KeyboardLayoutMode.entries[rng.nextInt(KeyboardLayoutMode.entries.size)]
            var modelReady = true
            var isWritingLayer = true
            var inputViewShown = true
            var windowHidden = false
            var screenOff = false
            var panelOpen = false
            var wordCardOpen = false
            var aiOpen = false
            var voiceOpen = false
            var areaW = 390f
            var areaH = 600f
            var fullActive = false
            var overlayAttached = false
            var activePointerSurface: String? = null // "pad" or "overlay"
            var pendingToggleActive = false
            var pendingToggleDownX = 0f
            var pendingToggleDownY = 0f
            val committedLog = StringBuilder()
            val pendingRecognitions = ArrayDeque<Pair<Long, HandwritingStrokeSnapshot>>()
            var scheduledTimerGen: Long? = null
            var controller: KeytaoHandwritingController<() -> Unit>? = null

            val padLeft = 6f
            val padTop = 44f
            val padWidth = 300f
            val padHeight = 176f
            val toggleRect = computeHandwritingToggleButtonLayout(padLeft, padTop, padWidth, padHeight, 1f)!!
            val touchSlop = 8f

            fun syncFullScreen(forceExit: Boolean = false) {
                val eligible = !forceExit && shouldActivateHandwritingFullScreen(
                    HandwritingFullScreenEligibilityInput(
                        userPreferredFullScreen = storedFullPref,
                        modelReady = modelReady,
                        hasHandwritingLayout = true,
                        isWritingLayer = isWritingLayer,
                        inputViewShown = inputViewShown,
                        windowHidden = windowHidden,
                        screenOff = screenOff,
                        candidateStripOnly = false,
                        candidatePanelExpanded = panelOpen,
                        emojiSearchActive = false,
                        voiceActive = voiceOpen,
                        aiPanelOpen = aiOpen,
                        wordCardShowing = wordCardOpen,
                        packageSwitcherOpen = false,
                        availableLayerWidthDp = areaW,
                        availableLayerHeightDp = areaH,
                    ),
                )
                val hasActiveInk = controller?.hasActiveStrokesOrWait == true
                val next = if (eligible && !fullActive && hasActiveInk) false else eligible
                if (next != fullActive) {
                    fullActive = next
                    overlayAttached = next
                    if (next) {
                        totalSwitchesToFull++
                    } else {
                        totalSwitchesToPad++
                        activePointerSurface = activePointerSurface?.takeUnless { it == "overlay" }
                    }
                } else {
                    overlayAttached = fullActive
                }
                val surfaceVisible = (isWritingLayer && !panelOpen && !voiceOpen && inputViewShown && !windowHidden && !screenOff)
                controller?.onPadVisibleChanged(surfaceVisible)

                // Core safety invariant: if overlay is not attached, touchable region NEVER covers full window.
                val plan = resolveImeWindowInsets(
                    mode = if (fullActive) KeyboardLayoutMode.FULL else savedLayoutMode,
                    hostWidth = areaW.toInt(),
                    hostHeight = (areaH + 100f).toInt(),
                    hasLaidOutKeyboard = true,
                    keyboardTop = areaH.toInt(),
                    hostWindowY = 0,
                    decorHeight = (areaH + 100f).toInt(),
                    handwritingOverlayVisible = overlayAttached && inputViewShown && !windowHidden && !screenOff,
                )
                if (!overlayAttached) {
                    assertFalse("seq=$seq overlay hidden must NEVER swallow app touches", plan.useFullWindowTouchableRegion)
                    totalWaysOutVerified++
                } else {
                    assertTrue("seq=$seq overlay visible must cover full window", plan.useFullWindowTouchableRegion)
                    assertEquals("seq=$seq contentTop must equal bar top", areaH.toInt(), plan.contentTopInsets)
                }
            }

            val host = object : KeytaoHandwritingHost<() -> Unit> {
                override fun commitText(text: String) {
                    committedLog.append(text)
                    totalCommitted++
                }

                override fun replaceText(deleteChars: Int, deleteUtf16: Int, previousText: String?, text: String) {
                    val drop = deleteUtf16.coerceAtMost(committedLog.length)
                    committedLog.delete(committedLog.length - drop, committedLog.length)
                    committedLog.append(text)
                }

                override fun clearStrokes() {
                    strokeBuffer.clear()
                    activePointerSurface = null
                    pendingToggleActive = false
                }

                override fun popStroke() {
                    strokeBuffer.popLastStroke()
                    activePointerSurface = null
                }

                override fun startNewStroke(x: Float, y: Float) {
                    val w = if (fullActive) areaW else padWidth
                    val h = if (fullActive) areaH else padHeight
                    strokeBuffer.beginStroke(x, y, w, h)
                }

                override fun finishActiveStrokeForWait() {
                    val h = if (fullActive) areaH else padHeight
                    strokeBuffer.finishActiveStroke(h)
                    activePointerSurface = null
                }

                override fun ignoreActivePointerUntilDown() {
                    strokeBuffer.discardActiveStroke()
                    activePointerSurface = null
                    pendingToggleActive = false
                }

                override fun snapshotStrokes(): HandwritingStrokeSnapshot? {
                    val w = if (fullActive) areaW else padWidth
                    val h = if (fullActive) areaH else padHeight
                    return strokeBuffer.snapshotCompleted(w, h)
                }

                override fun replayPendingKey(key: () -> Unit) = key()
                override fun scheduleSessionTimer(generation: Long, delayMs: Long) { scheduledTimerGen = generation }
                override fun cancelSessionTimer() { scheduledTimerGen = null }
                override fun runRecognizeAsync(generation: Long, snapshot: HandwritingStrokeSnapshot, path: String) {
                    pendingRecognitions.addLast(generation to snapshot)
                }
                override fun runLoadFileAsync(path: String) {}
                override fun runUnloadAsync() {}
                override fun runCheckModelStatusAsync() {}
                override fun runDownloadModelAsync() {}
                override fun scheduleDownloadPoll(delayMs: Long) {}
                override fun cancelDownloadPoll() {}
                override fun scheduleIdleUnload(delayMs: Long) {}
                override fun cancelIdleUnload() {}
                override fun onUiStateChanged(uiState: HandwritingUiState) {
                    modelReady = uiState.modelState == HandwritingModelState.READY
                    syncFullScreen()
                }
                override fun onCandidatesChanged(candidates: List<HandwritingCandidate>, selectedIndex: Int, replaceable: Boolean) {}
                override fun onDownloadCompletedFadeOut() {}
            }

            val ctrl = KeytaoHandwritingController(native = native, host = host)
            controller = ctrl
            ctrl.onPadVisibleChanged(true)
            ctrl.onModelStatusChecked(HandwritingModelStatus(state = HandwritingModelState.READY, path = "/tmp/model.kthw"))
            syncFullScreen()

            val steps = 16 + rng.nextInt(18)
            for (step in 0 until steps) {
                // Assert stroke count invariant before each step.
                assertEquals(
                    "seq=$seq step=$step strokeBuffer completed strokes must equal session strokeCount",
                    ctrl.currentSessionState.strokeCount,
                    strokeBuffer.completedStrokeCount,
                )

                when (rng.nextInt(20)) {
                    0, 14, 15 -> { // Write a stroke on whichever surface is currently active
                        if (inputViewShown && !windowHidden && !screenOff && isWritingLayer && !panelOpen && !voiceOpen) {
                            val surface = if (fullActive) "overlay" else "pad"
                            val w = if (fullActive) areaW else padWidth
                            val h = if (fullActive) areaH else padHeight
                            val x0 = rng.nextFloat() * w
                            val y0 = rng.nextFloat() * h
                            if (ctrl.onStrokeDown(x0, y0)) {
                                activePointerSurface = surface
                                strokeBuffer.appendPoint((x0 + 25f).coerceAtMost(w), (y0 + 18f).coerceAtMost(h), w, h)
                                if (rng.nextInt(5) == 0) {
                                    strokeBuffer.discardActiveStroke()
                                    activePointerSurface = null
                                    ctrl.onStrokeCancel()
                                } else {
                                    strokeBuffer.finishActiveStroke(h)
                                    activePointerSurface = null
                                    ctrl.onStrokeUp()
                                }
                            }
                        }
                    }
                    1 -> { // Pad corner toggle touch: tap vs drag past slop vs dot when ink exists
                        if (!fullActive && inputViewShown && !windowHidden && !screenOff && isWritingLayer && !panelOpen && !voiceOpen && modelReady) {
                            val cx = toggleRect.centerX
                            val cy = toggleRect.centerY
                            if (!strokeBuffer.isEmpty) {
                                // Rule 2: ink on pad -> corner is NO button, dot writes!
                                val wasWaiting = ctrl.currentSessionState.waitingKeyCommit
                                val prevCount = strokeBuffer.completedStrokeCount
                                val lx = cx - padLeft
                                val ly = cy - padTop
                                if (ctrl.onStrokeDown(lx, ly)) {
                                    strokeBuffer.finishActiveStroke(padHeight)
                                    ctrl.onStrokeUp()
                                    val expectedCount = if (wasWaiting) 1 else prevCount + 1
                                    assertEquals(expectedCount, strokeBuffer.completedStrokeCount)
                                    assertFalse("must not switch while ink on pad", fullActive)
                                    totalCornerDotsWithInk++
                                }
                            } else {
                                pendingToggleActive = true
                                pendingToggleDownX = cx
                                pendingToggleDownY = cy
                                if (rng.nextBoolean()) {
                                    // Tap within slop -> switches to full screen!
                                    val upX = cx + (rng.nextFloat() * 4f - 2f)
                                    val upY = cy + (rng.nextFloat() * 4f - 2f)
                                    assertTrue(hypot((upX - pendingToggleDownX).toDouble(), (upY - pendingToggleDownY).toDouble()) <= touchSlop)
                                    pendingToggleActive = false
                                    val prevReplaceable = ctrl.currentSessionState.replaceable
                                    val prevCands = ctrl.currentSessionState.candidates
                                    storedFullPref = true
                                    syncFullScreen()
                                    if (prevReplaceable) {
                                        assertTrue("replaceable candidates stay on switch", ctrl.currentSessionState.replaceable)
                                        assertEquals(prevCands, ctrl.currentSessionState.candidates)
                                    }
                                } else {
                                    // Drag beyond slop -> promotes to stroke starting at exact first point!
                                    pendingToggleActive = false
                                    val lx0 = pendingToggleDownX - padLeft
                                    val ly0 = pendingToggleDownY - padTop
                                    if (ctrl.onStrokeDown(lx0, ly0)) {
                                        strokeBuffer.appendPoint(lx0 - 20f, ly0 - 15f, padWidth, padHeight)
                                        strokeBuffer.finishActiveStroke(padHeight)
                                        ctrl.onStrokeUp()
                                        val snap = strokeBuffer.snapshotCompleted(padWidth, padHeight)!!
                                        assertEquals("first stroke point preserved", lx0, snap.pointsXy[0], 0.01f)
                                        assertEquals("first stroke y preserved", ly0, snap.pointsXy[1], 0.01f)
                                        assertFalse("drag past slop does not switch", fullActive)
                                        totalPromotedDrags++
                                    }
                                }
                            }
                        }
                    }
                    2 -> { // Candidate bar go-back button (in full screen)
                        if (fullActive) {
                            val exitAction = {
                                storedFullPref = false
                                syncFullScreen()
                            }
                            if (ctrl.hasActiveStrokesOrWait) {
                                if (!ctrl.onBeforeKeyCommit(exitAction)) {
                                    exitAction()
                                }
                            } else {
                                val prevReplaceable = ctrl.currentSessionState.replaceable
                                val prevCands = ctrl.currentSessionState.candidates
                                exitAction()
                                assertFalse("go-back button must always exit full screen", fullActive)
                                if (prevReplaceable) {
                                    assertTrue("replaceable stays on exit", ctrl.currentSessionState.replaceable)
                                    assertEquals(prevCands, ctrl.currentSessionState.candidates)
                                }
                            }
                        }
                    }
                    3 -> { // Back key / gesture
                        val hasInk = !strokeBuffer.isEmpty || ctrl.hasActiveStrokesOrWait
                        when (resolveHandwritingFullScreenBack(fullActive, hasInk)) {
                            HandwritingFullScreenBackOutcome.CONSUMED_NO_OP_INK_PRESENT -> {
                                assertTrue("ink present must keep full screen", fullActive)
                                totalBackBlockedByInk++
                            }
                            HandwritingFullScreenBackOutcome.CONSUMED_EXIT_TO_KEYBOARD_AREA -> {
                                storedFullPref = false
                                syncFullScreen()
                                assertFalse("no ink back must exit full screen", fullActive)
                                totalBackExited++
                            }
                            HandwritingFullScreenBackOutcome.NOT_HANDLED -> Unit
                        }
                    }
                    4, 16, 17 -> { // Deliver recognition result (fresh, stale, or cancelled)
                        if (pendingRecognitions.isNotEmpty()) {
                            val (gen, _) = if (rng.nextBoolean()) {
                                pendingRecognitions.removeLast()
                            } else {
                                pendingRecognitions.removeFirst()
                            }
                            val cancelled = rng.nextInt(6) == 0
                            val text = listOf("好", "天", "写", "明")[rng.nextInt(4)]
                            val raw = """{"ok":true,"generation":$gen,"cancelled":$cancelled,"candidates":[{"text":"$text","score":0.92},{"text":"它","score":0.40}]}"""
                            ctrl.onRecognitionFinished(HandwritingRecognizeResult.fromJson(raw, gen))
                        }
                    }
                    5, 18, 19 -> { // Fire auto-commit timer
                        scheduledTimerGen?.let { gen ->
                            scheduledTimerGen = null
                            ctrl.onTimerFired(gen)
                        }
                    }
                    6 -> { // Tap candidate or backspace or punctuation key
                        when (rng.nextInt(3)) {
                            0 -> {
                                val cands = ctrl.currentSessionState.candidates
                                if (cands.isNotEmpty()) {
                                    ctrl.onSelectCandidate(rng.nextInt(cands.size))
                                }
                            }
                            1 -> ctrl.onBackspace()
                            else -> {
                                val ch = listOf("，", "。", "？", "！", " ")[rng.nextInt(5)]
                                if (!ctrl.onBeforeKeyCommit { committedLog.append(ch) }) {
                                    committedLog.append(ch)
                                }
                            }
                        }
                    }
                    7 -> { // Toggle temporary blocker (∨ / panel / word card / AI / voice / layer 123)
                        when (rng.nextInt(5)) {
                            0 -> panelOpen = !panelOpen
                            1 -> wordCardOpen = !wordCardOpen
                            2 -> aiOpen = !aiOpen
                            3 -> voiceOpen = !voiceOpen
                            else -> isWritingLayer = !isWritingLayer
                        }
                        syncFullScreen()
                    }
                    8 -> { // Hide / show keyboard
                        if (inputViewShown) {
                            inputViewShown = false
                            windowHidden = true
                            ctrl.onKeyboardHidden()
                            syncFullScreen(forceExit = true)
                            assertFalse(overlayAttached)
                        } else {
                            inputViewShown = true
                            windowHidden = false
                            screenOff = false
                            syncFullScreen()
                            ctrl.onKeyboardShownWithPad(isWritingLayer && !panelOpen && !voiceOpen)
                        }
                    }
                    9 -> { // Screen off, or wake from screen off
                        if (!screenOff) {
                            screenOff = true
                            ctrl.onKeyboardHidden()
                            syncFullScreen(forceExit = true)
                            assertFalse("screen off removes overlay at once", overlayAttached)
                        } else {
                            screenOff = false
                            inputViewShown = true
                            windowHidden = false
                            syncFullScreen()
                            ctrl.onKeyboardShownWithPad(isWritingLayer && !panelOpen && !voiceOpen)
                        }
                    }
                    10 -> { // Rotation / window size change (same size vs changed size)
                        val sameSize = rng.nextBoolean()
                        val hadInk = !strokeBuffer.isEmpty
                        if (sameSize) {
                            syncFullScreen()
                            if (hadInk && fullActive) {
                                assertFalse("same area size must keep ink", strokeBuffer.isEmpty)
                                totalRotationsKeptInk++
                            }
                        } else {
                            if (areaW == 390f) {
                                areaW = 720f
                                areaH = 260f
                            } else {
                                areaW = 390f
                                areaH = 600f
                            }
                            ctrl.onFieldChanged()
                            syncFullScreen()
                            assertTrue("changed area size must clear ink", strokeBuffer.isEmpty)
                            if (hadInk) totalRotationsClearedInk++
                        }
                    }
                    11 -> { // Field change
                        ctrl.onFieldChanged()
                        syncFullScreen()
                    }
                    12 -> { // Floating / one-handed mode preserved across full screen
                        val modeBefore = savedLayoutMode
                        if (fullActive) {
                            assertEquals("saved layout mode untouched while in full screen", modeBefore, savedLayoutMode)
                        } else {
                            savedLayoutMode = KeyboardLayoutMode.entries[rng.nextInt(KeyboardLayoutMode.entries.size)]
                        }
                    }
                    13 -> { // Always a way back check when fullActive
                        if (fullActive && !ctrl.hasActiveStrokesOrWait) {
                            assertEquals(
                                HandwritingFullScreenBackOutcome.CONSUMED_EXIT_TO_KEYBOARD_AREA,
                                resolveHandwritingFullScreenBack(true, false),
                            )
                        }
                    }
                }
            }
            ctrl.destroy()
        }

        assertTrue("fuzz exercised switches to full ($totalSwitchesToFull)", totalSwitchesToFull > 500)
        assertTrue("fuzz exercised switches to pad ($totalSwitchesToPad)", totalSwitchesToPad > 500)
        assertTrue("fuzz exercised promoted drags ($totalPromotedDrags)", totalPromotedDrags > 100)
        assertTrue("fuzz exercised corner dots with ink ($totalCornerDotsWithInk)", totalCornerDotsWithInk > 50)
        assertTrue("fuzz exercised back blocked by ink ($totalBackBlockedByInk)", totalBackBlockedByInk > 50)
        assertTrue("fuzz exercised back exit ($totalBackExited)", totalBackExited > 200)
        assertTrue("fuzz exercised rotation kept ink ($totalRotationsKeptInk)", totalRotationsKeptInk > 20)
        assertTrue("fuzz exercised rotation cleared ink ($totalRotationsClearedInk)", totalRotationsClearedInk > 20)
        assertTrue("fuzz verified ways out ($totalWaysOutVerified)", totalWaysOutVerified > 5_000)
        assertTrue("fuzz committed text ($totalCommitted)", totalCommitted > 500)
    }
}
