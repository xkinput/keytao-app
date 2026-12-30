package ink.rea.keytao_app

import java.io.File
import java.lang.reflect.Modifier
import java.nio.file.Files
import org.junit.After
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * Second independent review JVM fault proofs for `perf/android-keyboard`.
 *
 * Each test reproduces a concrete user-visible fault or lifecycle/thread-safety bug
 * introduced or left broken by the branch.
 */
class KeytaoPerfAndroidSecondReviewProofTest {
    private lateinit var tempDir: File

    @Before
    fun setUp() {
        tempDir = Files.createTempDirectory("keytao-perf-review2-proof").toFile()
        KeytaoAndroidPaths.resetUserRootCacheForTests()
        KeytaoAndroidImeConfig.invalidateCache()
    }

    @After
    fun tearDown() {
        KeytaoAndroidImeConfig.invalidateCache()
        KeytaoAndroidPaths.resetUserRootCacheForTests()
        tempDir.deleteRecursively()
    }

    private fun readMain(fileName: String): String =
        File("src/main/kotlin/ink/rea/keytao_app/$fileName").readText()

    @Test
    fun fault2_directoryMtimeSignatureMissesEditsPast64FilesAndInSubdirectories() {
        val keyboardsDir = File(tempDir, "keyboards").apply { mkdirs() }
        for (i in 0 until 70) {
            val name = "kb_%02d.yaml".format(i)
            File(keyboardsDir, name).writeText("id: custom.$i\n")
        }
        val subDir = File(keyboardsDir, "nested").apply { mkdirs() }
        val nestedFile = File(subDir, "own.yaml").apply { writeText("id: custom.nested\n") }

        val sigBefore = directoryMtimeSignature(keyboardsDir)

        // 1. Edit a file sorted past the hardcoded 64-file cap.
        val file68 = File(keyboardsDir, "kb_68.yaml")
        file68.writeText("id: custom.68\nheight: 310\n")
        file68.setLastModified(System.currentTimeMillis() + 5_000L)
        val sigAfterFile68 = directoryMtimeSignature(keyboardsDir)
        assertNotEquals(
            "directoryMtimeSignature() ignored edit to kb_68.yaml because it caps scanning at 64 entries",
            sigBefore,
            sigAfterFile68,
        )

        // 2. Edit a file inside a subdirectory.
        nestedFile.writeText("id: custom.nested\nheight: 320\n")
        nestedFile.setLastModified(System.currentTimeMillis() + 10_000L)
        val sigAfterNested = directoryMtimeSignature(keyboardsDir)
        assertNotEquals(
            "directoryMtimeSignature() ignored edit inside subdirectory keyboards/nested/own.yaml",
            sigAfterFile68,
            sigAfterNested,
        )
    }

    @Test
    fun fault3_fontLoadKeyOmitsActiveFontFileSignatureSoFailedLoadStaysPoisoned() {
        val themeKt = readMain("KeytaoTheme.kt")
        val fontKeyUsage = themeKt
            .substringAfter("val key = KeytaoFontLoadKey(")
            .substringBefore(")")
        assertTrue(
            "KeytaoFontLoadKey only uses (path, index, fontsDirSignature, reloadStamp) and omits fileSignature(effectiveFile), so a font overwritten in place after a failed load stays permanently poisoned if outside fonts/ or past the 64-file cap",
            fontKeyUsage.contains("fileSignature") || fontKeyUsage.contains("fontFileSignature"),
        )
    }

    @Test
    fun fault4_losingStorageAccessMustMarkPresentationFilesDirtyForCleanRecovery() {
        val service = readMain("KeytaoInputMethodService.kt")
        val loadPres = service
            .substringAfter("private fun loadPresentationConfig()")
            .substringBefore("private fun resolvePresentationTheme()")
        val resolveTheme = service
            .substringAfter("private fun resolvePresentationTheme()")
            .substringBefore("private fun updatePresentedTheme(")
        val stopObs = service
            .substringAfter("private fun stopReloadStampObserver()")
            .substringBefore("private fun scheduleReadinessRetry()")

        // When storage permission is revoked (or /sdcard unmounted) after the keyboard was previously READY
        // (presentationFilesDirty == false), opening once caches the no-root default theme while leaving
        // presentationFilesDirty == false. Restoring permission then serves the stale default theme on frame 1!
        val marksDirtyOnNoRoot = loadPres.contains("presentationFilesDirty = true") ||
            resolveTheme.contains("presentationFilesDirty = true") ||
            stopObs.contains("presentationFilesDirty = true")
        assertTrue(
            "Losing storage root (permission revoked / unmounted) never resets presentationFilesDirty = true, so reopening after restoring permission serves the stale no-root default theme on frame 1",
            marksDirtyOnNoRoot,
        )
    }

    @Test
    fun fault5_voicePrewarmLatchMustNotBlockUiThreadRepeatedlyOrUpTo300msBeforeFirstFrame() {
        val service = readMain("KeytaoInputMethodService.kt")
        val awaitFn = service
            .substringAfter("private fun awaitVoiceAvailabilityPrewarm()")
            .substringBefore("private fun scheduleVoiceAvailabilityRefresh(")
        val createView = service
            .substringAfter("override fun onCreateInputView(): View {")
            .substringBefore("override fun onFinishInputView(")
        val startView = service
            .substringAfter("override fun onStartInputView(")
            .substringBefore("override fun onWindowShown()")

        // Calling awaitVoiceAvailabilityPrewarm() (150ms CountDownLatch.await) in BOTH onCreateInputView
        // and onStartInputView without retiring the latch on timeout stalls the UI thread for up to 300ms
        // before frame 1, and 150ms on every subsequent onStartInputView forever if the worker hangs!
        val blocksTwiceWithLongTimeout = awaitFn.contains("voicePrewarmLatch.await(150L") &&
            createView.contains("awaitVoiceAvailabilityPrewarm()") &&
            startView.contains("awaitVoiceAvailabilityPrewarm()") &&
            !awaitFn.contains("voiceAvailabilityPrewarmed = true")
        assertFalse(
            "voicePrewarmLatch.await(150L) runs in both onCreateInputView and onStartInputView without retiring on timeout: stalls UI thread up to 300ms before frame 1 and 150ms on every open forever if the prewarm thread stalls",
            blocksTwiceWithLongTimeout,
        )
    }

    @Test
    fun fault6_detachedSoundPlayerHasNoTerminalGuardAgainstQueuedOffThreadWarmup() {
        val soundPlayer = readMain("KeytaoKeySoundPlayer.kt")
        val view = readMain("KeytaoKeyboardView.kt")
        val warmDeferred = view
            .substringAfter("fun warmUpKeySoundPlayerDeferred()")
            .substringBefore("fun invalidateKeySoundFileCache()")
        val onDetach = view
            .substringAfter("override fun onDetachedFromWindow() {")
            .substringBefore("override fun onWindowFocusChanged(")

        // 1. KeytaoKeyboardView.warmUpKeySoundPlayerDeferred() schedules postOnAnimation -> backgroundImageExecutor
        //    without checking isAttachedToWindow / visibility or cancelling the callback on detach.
        // 2. KeytaoKeySoundPlayer.release() sets no terminal flag, so queued updateConfig/warmUp tasks from
        //    backgroundImageExecutor or engine.runInBackground resurrect a leaked native SoundPool after detach.
        val hasDetachGuard = warmDeferred.contains("isAttachedToWindow") &&
            (soundPlayer.contains("released") || soundPlayer.contains("destroyed") || onDetach.contains("removeCallbacks"))
        assertTrue(
            "warmUpKeySoundPlayerDeferred / refreshKeySoundPlayerOffThread can resurrect a leaked SoundPool and set keyboardVisible=true after onDetachedFromWindow() / onKeyboardHidden()",
            hasDetachGuard,
        )
    }

    @Test
    fun fault7_crossThreadDirSignatureMustBeVolatileAndBackgroundDeleteMustInvalidate() {
        val dirSigField = KeytaoInputMethodService::class.java.getDeclaredField("reloadStampObservedDirSignature")
        assertTrue(
            "reloadStampObservedDirSignature is written on the FileObserver thread, read on engine's background thread, and read/written on the main thread without @Volatile",
            Modifier.isVolatile(dirSigField.modifiers),
        )

        val view = readMain("KeytaoKeyboardView.kt")
        val updateBg = view
            .substringAfter("private fun updateBackgroundImage() {")
            .substringBefore("private fun updateBackgroundGradient()")
        val nullFileBranch = updateBg
            .substringAfter("if (file == null) {")
            .substringBefore("}")
        assertTrue(
            "updateBackgroundImage() returns without invalidate() when a deleted background image file becomes null, leaving refreshBackgroundImageIfChanged() stale until another redraw",
            nullFileBranch.contains("invalidate()"),
        )
    }
}
