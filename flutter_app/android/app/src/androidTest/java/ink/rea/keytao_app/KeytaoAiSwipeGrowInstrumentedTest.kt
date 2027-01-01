package ink.rea.keytao_app

import android.content.Context
import android.os.SystemClock
import android.view.MotionEvent
import android.view.View
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.roundToInt

/**
 * Real-view touch sequence verification for swiping inside the AI area.
 */
class KeytaoAiSwipeGrowInstrumentedTest {
    private val nativeTexts = listOf("时间", "事件", "世间", "实践", "十点", "瞬间", "山间", "市价")
    private val aiTexts = listOf("时间还没定", "时间来得及", "时间改到下午", "时间太赶了")

    private fun runOnMainSync(block: () -> Unit) {
        var error: Throwable? = null
        InstrumentationRegistry.getInstrumentation().runOnMainSync {
            try {
                block()
            } catch (t: Throwable) {
                error = t
            }
        }
        error?.let { throw it }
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

    private fun makeState(native: List<String>, ai: List<String>, preedit: String = "sj"): KeytaoImeState {
        val nat = native.mapIndexed { idx, t -> KeytaoCandidate(idx, t) }
        val cloud = ai.mapIndexed { idx, t -> KeytaoCandidate(native.size + idx, t) }
        val all = nat + cloud
        val panelCands = all.mapIndexed { idx, c ->
            KeytaoPanelCandidate(index = c.index, label = "${idx + 1}", text = c.text, selected = idx == 0)
        }
        return KeytaoImeState(
            preedit = preedit,
            candidates = all,
            highlightedCandidateIndex = 0,
            pageSize = native.size.coerceAtLeast(1),
            candidatePanel = KeytaoPanelModel(preedit = preedit, candidates = panelCands),
            cloudStart = if (cloud.isNotEmpty()) native.size else null,
            cloudFocused = false,
            predictionLoading = false,
        )
    }

    private fun loadConfig(context: Context): KeytaoAndroidImeConfig {
        val raw = context.resources.openRawResource(R.raw.keytao_android_ime).bufferedReader().use { it.readText() }
        return KeytaoAndroidImeConfig.parse(raw)
    }

    private class RecordingListener : KeytaoKeyboardView.Listener {
        val committedCandidates = mutableListOf<Int>()
        val committedAi = mutableListOf<String>()
        override fun onUserInteraction() {}
        override fun onVoiceInputRequested(): Boolean = false
        override fun onBeforeDirectInsertPage() {}
        override fun onKeyCommand(command: KeyCommand) {}
        override fun allowsChordInput(): Boolean = false
        override fun onChordKey(text: String, released: Boolean) {}
        override fun onCandidate(index: Int, global: Boolean) { committedCandidates.add(index) }
        override fun onCloudCandidate(candidate: KeytaoCandidate) { committedAi.add(candidate.text) }
        override fun onCandidateIsUserPhrase(index: Int): Boolean = false
        override fun candidateWordTarget(index: Int): CandidateWordTarget? = null
        override fun onCandidateWordAction(index: Int, target: CandidateWordTarget, action: String) {}
        override fun onDeleteCandidate(index: Int): Boolean = false
        override fun onDismissKeyboard() {}
        override fun onRequestExpandCandidates(callback: (List<KeytaoCandidate>) -> Unit) { callback(emptyList()) }
        override fun onRequestClipboardHistory(callback: (List<ClipboardEntry>) -> Unit) { callback(emptyList()) }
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

    private fun layoutView(view: KeytaoKeyboardView, widthPx: Int, heightPx: Int) {
        view.measure(
            View.MeasureSpec.makeMeasureSpec(widthPx, View.MeasureSpec.EXACTLY),
            View.MeasureSpec.makeMeasureSpec(heightPx, View.MeasureSpec.EXACTLY),
        )
        view.layout(0, 0, widthPx, heightPx)
    }

    private fun dispatchTouch(view: View, downTime: Long, eventTime: Long, action: Int, x: Float, y: Float) {
        val ev = MotionEvent.obtain(downTime, eventTime, action, x, y, 0)
        try {
            view.onTouchEvent(ev)
        } finally {
            ev.recycle()
        }
    }

    private fun finishAnimationIfRunning(view: KeytaoKeyboardView) {
        val anim = getPrivateField(view, "aiWidthAnimator") as? android.animation.ValueAnimator
        anim?.end()
    }

    @Test
    fun realTouchSequencesOnKeyboardView() {
        val ctx = InstrumentationRegistry.getInstrumentation().targetContext
        val density = ctx.resources.displayMetrics.density
        val cfg = loadConfig(ctx)
        val theme = KeytaoImeTheme.fallback(ctx)

        // 1. Real touch sequences on overlay mode (390dp)
        runOnMainSync {
            val wPx = (390f * density).roundToInt()
            val hPx = (260f * density).roundToInt()
            val view = KeytaoKeyboardView(ctx, initialConfig = cfg, initialTheme = theme)
            val listener = RecordingListener()
            view.listener = listener
            layoutView(view, wPx, hPx)

            val st = makeState(nativeTexts, aiTexts)
            view.updateState(st)
            layoutView(view, wPx, hPx)
            // Advance past 300ms grace window so direct AI taps/drags are active.
            val appearedField = AiCandidateRowModel::class.java.getDeclaredField("overlayAppearedAtMs").apply { isAccessible = true }
            appearedField.set(view.aiRowModel, SystemClock.uptimeMillis() - 500L)

            val geoOpen = (getPrivateField(view, "aiGeometry") as AiRowGeometry).copy()
            val barMidY = (cfg.candidateBarHeightDp * density) * 0.5f
            assertEquals(AiRowMode.OVERLAY_EXPANDED, geoOpen.mode)
            assertTrue("widest (${geoOpen.widestWidth}) must exceed open (${geoOpen.openWidth})", geoOpen.widestWidth > geoOpen.openWidth + 20f)
            val openTrailing = geoOpen.extraCandidateTrailingSpace
            val room = geoOpen.widestWidth - geoOpen.openWidth

            // Swipe left inside AI chips: 1:1 widen then scroll!
            val t0 = SystemClock.uptimeMillis()
            val startX = (geoOpen.chipsLeft + geoOpen.chipsRight) * 0.5f
            dispatchTouch(view, t0, t0, MotionEvent.ACTION_DOWN, startX, barMidY)
            val midDelta = room * 0.5f
            dispatchTouch(view, t0, t0 + 16, MotionEvent.ACTION_MOVE, startX - midDelta, barMidY)
            val geoMid = (getPrivateField(view, "aiGeometry") as AiRowGeometry).copy()
            assertEquals("1:1 mid-drag width", geoOpen.openWidth + midDelta, geoMid.width, 2f)
            assertEquals("scroll stays 0 while widening", 0f, view.aiRowModel.aiScrollX, 1f)
            assertEquals("R5: candidate trailing padding unchanged during widen", openTrailing, geoMid.extraCandidateTrailingSpace, 0.5f)

            // Continue left past widest into scroll!
            val extraScroll = 36f * density
            dispatchTouch(view, t0, t0 + 32, MotionEvent.ACTION_MOVE, startX - room - extraScroll, barMidY)
            val geoScrolled = (getPrivateField(view, "aiGeometry") as AiRowGeometry).copy()
            assertEquals("width caps at widest", geoOpen.widestWidth, geoScrolled.width, 1.5f)
            assertTrue("scroll advances past widest (${view.aiRowModel.aiScrollX})", view.aiRowModel.aiScrollX > 10f)

            // Release -> stays at widest!
            dispatchTouch(view, t0, t0 + 48, MotionEvent.ACTION_UP, startX - room - extraScroll, barMidY)
            finishAnimationIfRunning(view)
            val geoWide = (getPrivateField(view, "aiGeometry") as AiRowGeometry).copy()
            assertTrue(view.aiRowModel.userWidened)
            assertEquals(geoOpen.widestWidth, geoWide.width, 1.5f)

            // R1 & R6: first candidate stays uncovered and tappable; widened AI chip is tappable!
            @Suppress("UNCHECKED_CAST")
            val candRects = getPrivateField(view, "candidateRects") as List<Any>
            val cand0Rect = candRects.first().javaClass.getDeclaredField("drawingRect").apply { isAccessible = true }.get(candRects.first()) as android.graphics.RectF
            assertTrue("R1: first candidate uncovered (${cand0Rect.right} <= ${geoWide.areaLeft})", cand0Rect.right <= geoWide.areaLeft + 1.5f)

            val tTapCand = SystemClock.uptimeMillis()
            dispatchTouch(view, tTapCand, tTapCand, MotionEvent.ACTION_DOWN, cand0Rect.centerX(), barMidY)
            dispatchTouch(view, tTapCand, tTapCand + 20, MotionEvent.ACTION_UP, cand0Rect.centerX(), barMidY)
            assertEquals("R6: tap left of widened panel commits candidate 0", listOf(0), listener.committedCandidates)

            // Reset scroll to 0 while keeping widest, then tap chip in newly widened part!
            view.aiRowModel.aiScrollX = 0f
            layoutView(view, wPx, hPx)
            val tTapAi = SystemClock.uptimeMillis()
            val widenedChipX = geoWide.chipsLeft + 24f * density
            dispatchTouch(view, tTapAi, tTapAi, MotionEvent.ACTION_DOWN, widenedChipX, barMidY)
            dispatchTouch(view, tTapAi, tTapAi + 20, MotionEvent.ACTION_UP, widenedChipX, barMidY)
            assertEquals("R6: tap in widened part commits AI chip", listOf(aiTexts[0]), listener.committedAi)

            // R4: Refresh with same answers keeps widened width!
            view.updateState(st)
            assertTrue("R4: same answers keeps widened", view.aiRowModel.userWidened)

            // R4: Tap ✦ while widened in overlay shrinks straight to collapsed; next tap opens to open (50%)!
            val tTapHandle = SystemClock.uptimeMillis()
            val handleX = (geoWide.handleLeft + geoWide.handleRight) * 0.5f
            dispatchTouch(view, tTapHandle, tTapHandle, MotionEvent.ACTION_DOWN, handleX, barMidY)
            dispatchTouch(view, tTapHandle, tTapHandle + 20, MotionEvent.ACTION_UP, handleX, barMidY)
            finishAnimationIfRunning(view)
            assertTrue("R4: overlay tap sparkle shrinks straight to collapsed", view.aiRowModel.userShrunk && !view.aiRowModel.userWidened)

            val geoCollapsed = (getPrivateField(view, "aiGeometry") as AiRowGeometry).copy()
            val tTapHandle2 = SystemClock.uptimeMillis()
            val handleX2 = (geoCollapsed.handleLeft + geoCollapsed.handleRight) * 0.5f
            dispatchTouch(view, tTapHandle2, tTapHandle2, MotionEvent.ACTION_DOWN, handleX2, barMidY)
            dispatchTouch(view, tTapHandle2, tTapHandle2 + 20, MotionEvent.ACTION_UP, handleX2, barMidY)
            finishAnimationIfRunning(view)
            assertFalse("R4: second tap opens to open, not widest", view.aiRowModel.userShrunk || view.aiRowModel.userWidened)

            // R3: Widen then drag right at scroll 0 -> returns to open!
            val tW = SystemClock.uptimeMillis()
            dispatchTouch(view, tW, tW, MotionEvent.ACTION_DOWN, startX, barMidY)
            dispatchTouch(view, tW, tW + 16, MotionEvent.ACTION_MOVE, startX - 40f * density, barMidY)
            dispatchTouch(view, tW, tW + 32, MotionEvent.ACTION_UP, startX - 40f * density, barMidY)
            finishAnimationIfRunning(view)
            assertTrue(view.aiRowModel.userWidened)
            val tR = SystemClock.uptimeMillis()
            val startXR = geoWide.chipsLeft + 30f * density
            dispatchTouch(view, tR, tR, MotionEvent.ACTION_DOWN, startXR, barMidY)
            dispatchTouch(view, tR, tR + 16, MotionEvent.ACTION_MOVE, startXR + 50f * density, barMidY)
            dispatchTouch(view, tR, tR + 32, MotionEvent.ACTION_UP, startXR + 50f * density, barMidY)
            finishAnimationIfRunning(view)
            assertFalse("R3: rightward drag at scroll 0 returns to open", view.aiRowModel.userWidened)
        }

        // 2. Real touch sequences in FREE_ROOM mode (430dp, 2 candidates): gets overlay panel look when widened,
        //    trailing space stays 0, tap ✦ returns to open!
        runOnMainSync {
            val wPx = (430f * density).roundToInt()
            val hPx = (260f * density).roundToInt()
            val view = KeytaoKeyboardView(ctx, initialConfig = cfg, initialTheme = theme)
            layoutView(view, wPx, hPx)
            view.updateState(makeState(listOf("时间", "事件"), aiTexts))
            layoutView(view, wPx, hPx)

            val geoOpen = (getPrivateField(view, "aiGeometry") as AiRowGeometry).copy()
            val barMidY = (cfg.candidateBarHeightDp * density) * 0.5f
            assertEquals(AiRowMode.FREE_ROOM, geoOpen.mode)
            assertFalse(geoOpen.showShadow)
            assertFalse(geoOpen.opaqueBackdrop)
            assertTrue("freeRoom can widen over candidate 2", geoOpen.widestWidth > geoOpen.openWidth + 10f)

            val t0 = SystemClock.uptimeMillis()
            val startX = (geoOpen.chipsLeft + geoOpen.chipsRight) * 0.5f
            dispatchTouch(view, t0, t0, MotionEvent.ACTION_DOWN, startX, barMidY)
            dispatchTouch(view, t0, t0 + 16, MotionEvent.ACTION_MOVE, startX - 40f * density, barMidY)
            val geoMid = (getPrivateField(view, "aiGeometry") as AiRowGeometry).copy()
            assertTrue("R5: widened freeRoom gets shadow", geoMid.showShadow)
            assertTrue("R5: widened freeRoom gets opaqueBackdrop", geoMid.opaqueBackdrop)
            assertEquals("R5: freeRoom trailing space stays 0", 0f, geoMid.extraCandidateTrailingSpace, 0.5f)
            dispatchTouch(view, t0, t0 + 32, MotionEvent.ACTION_UP, startX - 40f * density, barMidY)
            finishAnimationIfRunning(view)

            val geoWide = (getPrivateField(view, "aiGeometry") as AiRowGeometry).copy()
            assertTrue(view.aiRowModel.userWidened && geoWide.showShadow && geoWide.opaqueBackdrop)

            // Tap ✦ in widened freeRoom -> returns to open without shadow/backdrop!
            val tH = SystemClock.uptimeMillis()
            val handleX = (geoWide.handleLeft + geoWide.handleRight) * 0.5f
            dispatchTouch(view, tH, tH, MotionEvent.ACTION_DOWN, handleX, barMidY)
            dispatchTouch(view, tH, tH + 20, MotionEvent.ACTION_UP, handleX, barMidY)
            finishAnimationIfRunning(view)
            val geoBack = (getPrivateField(view, "aiGeometry") as AiRowGeometry).copy()
            assertFalse("R4/R5: freeRoom tap sparkle returns to open without shadow/backdrop",
                view.aiRowModel.userWidened || geoBack.showShadow || geoBack.opaqueBackdrop)
        }
    }
}
