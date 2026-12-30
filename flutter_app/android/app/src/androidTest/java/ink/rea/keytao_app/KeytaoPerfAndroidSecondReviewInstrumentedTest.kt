package ink.rea.keytao_app

import android.os.SystemClock
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import androidx.test.platform.app.InstrumentationRegistry
import java.io.File
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Second independent review Android instrumentation fault proofs for `perf/android-keyboard`.
 */
class KeytaoPerfAndroidSecondReviewInstrumentedTest {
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

    @Test
    fun fault_floatingMoveInPlaceStrandsAndCollapsesFloatingCodeViewAtTopEdge() {
        val ctx = InstrumentationRegistry.getInstrumentation().targetContext
        val tmpDir = File(ctx.cacheDir, "perf2-float-edge").apply { deleteRecursively(); mkdirs() }
        val themeFile = File(tmpDir, "theme.yaml")
        val kbFile = File(tmpDir, "keyboard.yaml")
        assertTrue(KeytaoNativeBridge.applyTheme(themeFile.absolutePath, "keytao.blank"))
        val theme = KeytaoImeTheme.fromJson(
            KeytaoNativeBridge.resolveThemeJson(null, themeFile.absolutePath, "light"),
            ctx,
            reloadStamp = "float-edge",
        )
        val defaultRoot = JSONObject(
            ctx.resources.openRawResource(R.raw.keytao_android_ime).bufferedReader().use { it.readText() },
        )
        assertTrue(KeytaoNativeBridge.applyKeyboard(kbFile.absolutePath, "keytao.qwerty26"))
        val cfg = KeytaoAndroidImeConfig.parseSources(
            JSONObject(KeytaoNativeBridge.resolveKeyboardJson(null, kbFile.absolutePath)!!),
            null,
            defaultRoot,
        )

        var strandedHeightAfterDragToTop = -1
        var visibleHeightAfterDragDown = -1
        try {
            runOnMainSync {
                val host = KeytaoKeyboardHost(ctx)
                val kb = KeytaoKeyboardView(ctx, initialConfig = cfg, initialTheme = theme)
                host.addView(
                    kb,
                    0,
                    ViewGroup.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT),
                )
                val aiExecutor = java.util.concurrent.Executors.newSingleThreadExecutor()
                val aiLivePanel = KeytaoAiPanel(
                    context = ctx,
                    executor = aiExecutor,
                    capture = { null },
                    write = { _, _, _ -> false },
                    onModeChanged = {},
                    openSubscription = {},
                    close = {},
                )
                aiLivePanel.updateTheme(theme)
                val liveField = KeytaoAiPanel::class.java.getDeclaredField("live").apply { isAccessible = true }
                liveField.setBoolean(aiLivePanel, true)
                host.showAiPanel(aiLivePanel, animate = false)
                host.floatingCodeView.updateTheme(theme)
                host.floatingCodeView.updateCode("nihao", null)

                // Part A: Short host (landscape/split-screen height where top edge puts aiBarTop == 0).
                // Start keyboard near the bottom where floatingCodeView has room above aiPanel.
                val startBottomState = KeyboardLayoutState(
                    mode = KeyboardLayoutMode.FLOATING,
                    floatingHorizontalPosition = 0.5f,
                    floatingVerticalPosition = 1.0f,
                    floatingScale = 0.72f,
                )
                // Force negative paddingTop=0 and tight height so availableBounds().top == cloudBandHeight,
                // while dragging with small top room hits aiBarTop == 0 when keyboard moves up.
                host.updatePresentation(startBottomState, 0f, 300f, 0f, false, theme)
                val hostW = 1080
                val hostH = 1100
                host.measure(
                    View.MeasureSpec.makeMeasureSpec(hostW, View.MeasureSpec.EXACTLY),
                    View.MeasureSpec.makeMeasureSpec(hostH, View.MeasureSpec.EXACTLY),
                )
                host.layout(0, 0, hostW, hostH)

                // Verify initial layout has visible floatingCodeView above live aiPanel.
                assertTrue("Expected visible floatingCodeView initially", host.floatingCodeView.height > 0)

                // Now simulate a top-edge layout where onLayout() collapses floatingCodeView to 0x0
                // (e.g. keyboard laid out at top where aiBarTop == 0 -> floatingCodeBounds returns null).
                // Directly collapse as onLayout() does when anchorBottom <= 0, then drag DOWN in place.
                val topState = startBottomState.copy(floatingVerticalPosition = 0.0f)
                host.updatePresentation(topState, 0f, 300f, 0f, false, theme)
                host.measure(
                    View.MeasureSpec.makeMeasureSpec(hostW, View.MeasureSpec.EXACTLY),
                    View.MeasureSpec.makeMeasureSpec(hostH, View.MeasureSpec.EXACTLY),
                )
                host.layout(0, 0, hostW, hostH)
                // Simulate collapsed floatingCodeView (0,0,0,0) as produced by onLayout() when aiBarTop <= 0.
                host.floatingCodeView.layout(0, 0, 0, 0)
                assertEquals(0, host.floatingCodeView.height)

                val startX = (kb.left + kb.right) / 2f
                val startY = kb.bottom - 4f
                val t = SystemClock.uptimeMillis()
                val down = MotionEvent.obtain(t, t, MotionEvent.ACTION_DOWN, startX, startY, 0)
                val moveDown = MotionEvent.obtain(t, t + 16, MotionEvent.ACTION_MOVE, startX, startY + 240f, 0)
                assertTrue("Expected MOVE drag intercept", host.onInterceptTouchEvent(down))
                host.onTouchEvent(moveDown)
                // During in-place drag down, codeBounds is non-null with height == floatingCodeHeight,
                // yet offsetFloatingChildrenInPlace() only calls offsetLeftAndRight/offsetTopAndBottom
                // on the 0x0 view so it stays 0x0 (invisible!) until drag finishes!
                visibleHeightAfterDragDown = host.floatingCodeView.height
                val up = MotionEvent.obtain(t, t + 32, MotionEvent.ACTION_UP, startX, startY + 240f, 0)
                host.onTouchEvent(up)
                down.recycle(); moveDown.recycle(); up.recycle()
                aiExecutor.shutdownNow()
            }
        } finally {
            tmpDir.deleteRecursively()
        }
        assertTrue(
            "offsetFloatingChildrenInPlace() left floatingCodeView collapsed at 0x0 (height=$visibleHeightAfterDragDown) while dragging down instead of restoring its measured bounds like onLayout()",
            visibleHeightAfterDragDown > 0,
        )
    }

    @Test
    fun fault_fuseSameSizeOverwriteInSameTickCollidesInSingleNodeStatSignature() {
        val root = File("/sdcard/keytao").apply { mkdirs() }
        val file = File(root, ".perf2-stat-collision-test.txt")
        var collisions = 0
        try {
            for (i in 0 until 20) {
                file.writeText("AAAAAAAAAA")
                val s1 = singleNodeStatSignature(file)
                file.writeText("BBBBBBBBBB")
                val s2 = singleNodeStatSignature(file)
                if (s1 == s2) collisions++
            }
        } finally {
            file.delete()
        }
        assertEquals(
            "singleNodeStatSignature() missed $collisions/20 same-size in-place overwrites on /sdcard FUSE within the same coarse clock tick",
            0,
            collisions,
        )
    }

    @Test
    fun fault_detachedKeySoundPlayerResurrectsSoundPoolWhenOffThreadUpdateRuns() {
        val ctx = InstrumentationRegistry.getInstrumentation().targetContext
        val defaultCfg = KeytaoAndroidImeConfig.parse(
            ctx.resources.openRawResource(R.raw.keytao_android_ime).bufferedReader().use { it.readText() },
        ).copy(keySoundEnabled = true)
        val player = KeytaoKeySoundPlayer(ctx)
        try {
            // Simulate KeytaoKeyboardView.onDetachedFromWindow() releasing the sound player.
            player.release()
            // Simulate a queued backgroundImageExecutor / engine thread updateConfig or warmUp running post-detach.
            player.warmUp(defaultCfg)
            val leakedPool = getPrivateField(player, "soundPool")
            assertNull(
                "KeytaoKeySoundPlayer allocated a new leaked SoundPool after release() when off-thread warmUp() ran post-detach",
                leakedPool,
            )
        } finally {
            player.release()
        }
    }
}
