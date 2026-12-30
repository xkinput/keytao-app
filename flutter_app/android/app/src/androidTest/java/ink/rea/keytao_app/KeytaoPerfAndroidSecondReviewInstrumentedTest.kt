package ink.rea.keytao_app

import android.graphics.Bitmap
import android.graphics.Color
import androidx.test.platform.app.InstrumentationRegistry
import java.io.File
import java.io.FileOutputStream
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNotSame
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Second independent review Android instrumentation regression tests for `perf/android-keyboard`.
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

    @Test
    fun soundPlayer_warmUpAfterHiddenDoesNotBecomeVisibleAndReleaseBlocksUpdateConfig() {
        val ctx = InstrumentationRegistry.getInstrumentation().targetContext
        val defaultCfg = KeytaoAndroidImeConfig.parse(
            ctx.resources.openRawResource(R.raw.keytao_android_ime).bufferedReader().use { it.readText() },
        ).copy(keySoundEnabled = true)
        val player = KeytaoKeySoundPlayer(ctx)
        try {
            // Showing then hiding before a queued warmUp runs must NOT flip keyboardVisible back to true.
            player.onKeyboardShown()
            player.onKeyboardHidden()
            player.warmUp(defaultCfg)
            assertFalse(
                "warmUp() after onKeyboardHidden() must not mark keyboardVisible = true",
                getPrivateField(player, "keyboardVisible") as Boolean,
            )

            // Normal shown warm-up creates a pool; trimPool releases it without permanently killing the player.
            player.onKeyboardShown()
            player.warmUp(defaultCfg)
            assertNotNull("Expected SoundPool after shown warmUp()", getPrivateField(player, "soundPool"))
            player.trimPool()
            assertNull("Expected SoundPool cleared by trimPool()", getPrivateField(player, "soundPool"))
            player.warmUp(defaultCfg)
            assertNotNull("Expected SoundPool reloaded after trimPool()", getPrivateField(player, "soundPool"))

            // Terminal release() blocks subsequent updateConfig() and onKeyboardShown() + warmUp().
            player.release()
            player.updateConfig(defaultCfg)
            player.onKeyboardShown()
            player.warmUp(defaultCfg)
            assertNull("Expected no SoundPool after terminal release()", getPrivateField(player, "soundPool"))
            assertFalse("Expected keyboardVisible=false after terminal release()", getPrivateField(player, "keyboardVisible") as Boolean)
        } finally {
            player.release()
        }
    }

    @Test
    fun backgroundImage_keepsOldImageWhileDecodingInvalidatesOnDeleteAndDeduplicatesInFlight() {
        val ctx = InstrumentationRegistry.getInstrumentation().targetContext
        val testRoot = File(ctx.cacheDir, "keytao-storage-tests").apply {
            deleteRecursively()
            mkdirs()
        }
        val bgDir = File(testRoot, "theme-backgrounds").apply { mkdirs() }
        val bgFile = File(bgDir, "ridge-day.png")
        fun writePng(color: Int, w: Int, h: Int) {
            val bmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888).apply { eraseColor(color) }
            FileOutputStream(bgFile).use { bmp.compress(Bitmap.CompressFormat.PNG, 100, it) }
            bmp.recycle()
        }

        KeytaoAndroidPaths.setUserRootForTests(ctx, testRoot)
        try {
            writePng(Color.RED, 160, 120)
            val themeFile = File(testRoot, "theme.yaml")
            val kbFile = File(testRoot, "keyboard.yaml")
            assertTrue(KeytaoNativeBridge.applyTheme(themeFile.absolutePath, "keytao.ridge"))
            val theme = KeytaoImeTheme.fromJson(
                KeytaoNativeBridge.resolveThemeJson(null, themeFile.absolutePath, "light"),
                ctx,
                reloadStamp = "bg-test",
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

            val invalidateCount = AtomicInteger(0)
            lateinit var view: KeytaoKeyboardView
            runOnMainSync {
                val parent = object : android.widget.FrameLayout(ctx) {
                    override fun onDescendantInvalidated(child: android.view.View, target: android.view.View) {
                        invalidateCount.incrementAndGet()
                        super.onDescendantInvalidated(child, target)
                    }
                }
                view = KeytaoKeyboardView(ctx, initialConfig = cfg, initialTheme = theme)
                parent.addView(view, android.view.ViewGroup.LayoutParams(1080, 860))
                parent.measure(
                    android.view.View.MeasureSpec.makeMeasureSpec(1080, android.view.View.MeasureSpec.EXACTLY),
                    android.view.View.MeasureSpec.makeMeasureSpec(860, android.view.View.MeasureSpec.EXACTLY),
                )
                parent.layout(0, 0, 1080, 860)
                invokePrivate(view, "updateBackgroundImage")
            }

            // Wait for initial RED background decode to land.
            val deadline1 = System.currentTimeMillis() + 5_000L
            var firstBmp: Bitmap? = null
            while (System.currentTimeMillis() < deadline1 && firstBmp == null) {
                runOnMainSync { firstBmp = getPrivateField(view, "keyboardImage") as? Bitmap }
                if (firstBmp == null) Thread.sleep(20)
            }
            assertNotNull("Expected initial background image decoded", firstBmp)

            // Replace with a larger BLUE PNG and verify:
            // 1) old bitmap stays non-null immediately after updateBackgroundImage() (never blank),
            // 2) calling updateBackgroundImage() a second time while in-flight does not bump generation.
            writePng(Color.BLUE, 320, 240)
            bgFile.setLastModified(System.currentTimeMillis() + 5_000L)
            var imageDuringDecode: Bitmap? = null
            var genAfterFirstCall = 0L
            var genAfterDuplicateCall = 0L
            val blockExecutor = CountDownLatch(1)
            val executorEntered = CountDownLatch(1)
            runOnMainSync {
                val exec = getPrivateField(view, "backgroundImageExecutor") as java.util.concurrent.ExecutorService
                exec.execute {
                    executorEntered.countDown()
                    blockExecutor.await(5, TimeUnit.SECONDS)
                }
            }
            assertTrue(executorEntered.await(5, TimeUnit.SECONDS))
            runOnMainSync {
                invokePrivate(view, "updateBackgroundImage")
                imageDuringDecode = getPrivateField(view, "keyboardImage") as? Bitmap
                genAfterFirstCall = getPrivateField(view, "backgroundImageGeneration") as Long
                invokePrivate(view, "updateBackgroundImage")
                genAfterDuplicateCall = getPrivateField(view, "backgroundImageGeneration") as Long
            }
            assertSame("Old background bitmap must stay visible while replacement decodes", firstBmp, imageDuringDecode)
            assertEquals("Duplicate in-flight decode for same (signature, w, h) must be skipped", genAfterFirstCall, genAfterDuplicateCall)

            // Release executor and wait for replacement BLUE bitmap to swap in.
            blockExecutor.countDown()
            val deadline2 = System.currentTimeMillis() + 5_000L
            var secondBmp: Bitmap? = null
            while (System.currentTimeMillis() < deadline2) {
                runOnMainSync { secondBmp = getPrivateField(view, "keyboardImage") as? Bitmap }
                if (secondBmp != null && secondBmp !== firstBmp) break
                Thread.sleep(20)
            }
            assertNotNull(secondBmp)
            assertNotSame("Expected replacement background bitmap to swap in", firstBmp, secondBmp)

            // Delete the active background file and verify keyboardImage clears AND invalidate() marks view dirty.
            assertTrue(bgFile.delete())
            var dirtyBefore = true
            var dirtyAfter = false
            var afterDeleteBmp: Bitmap? = secondBmp
            runOnMainSync {
                val scratch = Bitmap.createBitmap(1080, 860, Bitmap.Config.ARGB_8888)
                try {
                    val c = android.graphics.Canvas(scratch)
                    view.draw(c)
                } finally {
                    scratch.recycle()
                }
                dirtyBefore = view.isDirty
                invokePrivate(view, "updateBackgroundImage")
                dirtyAfter = view.isDirty
                afterDeleteBmp = getPrivateField(view, "keyboardImage") as? Bitmap
            }
            assertNull("Deleted background file must clear keyboardImage", afterDeleteBmp)
            assertFalse("Expected view clean right after draw", dirtyBefore)
            assertTrue("Deleting active background file must call invalidate() (view.isDirty)", dirtyAfter)
        } finally {
            KeytaoAndroidPaths.setUserRootForTests(ctx, null)
            testRoot.deleteRecursively()
        }
    }
}
