package ink.rea.keytao_app

import java.io.File
import java.nio.file.Files
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertSame
import org.junit.Before
import org.junit.Test

/**
 * Non-flaky JVM work-budget tests for the Android keyboard:
 * - verifies steady-state opens reuse the cached theme with 0 reloads and detect file edits;
 * - verifies background image decode sizing preserves built-in quality while downsampling huge photos
 *   for the longest side of the display (both orientations).
 */
class KeytaoKeyboardPerfBudgetTest {
    private lateinit var tempDir: File

    @Before
    fun setUp() {
        tempDir = Files.createTempDirectory("keytao-perf-budget").toFile()
        KeytaoAndroidPaths.resetUserRootCacheForTests()
    }

    @After
    fun tearDown() {
        KeytaoAndroidPaths.resetUserRootCacheForTests()
        tempDir.deleteRecursively()
    }

    @Test
    fun `steady state opens reuse cached theme with 0 reloads and stat detects edits`() {
        val root = File(tempDir, "keytao").apply { mkdirs() }
        val themeFile = File(root, "theme.yaml").apply { writeText("themeId: keytao.blank\n") }
        val fontsDir = File(root, "fonts").apply { mkdirs() }
        var readCount = 0

        val themeCache = KeytaoThemeCache<String>()
        fun resolvePresentation(scheme: String): String {
            val sig = themeCacheSignature(themeFile, fontsDir, "stamp-1", scheme)
            return themeCache.getOrLoad(sig) {
                readCount++
                themeFile.readText()
            }
        }

        val first = resolvePresentation("light")
        assertEquals(1, readCount)

        // 50 normal opens with unchanged files: 0 reloads.
        repeat(50) {
            assertSame(first, resolvePresentation("light"))
        }
        assertEquals(1, readCount)

        // theme.yaml edited -> reloads once.
        themeFile.writeText("themeId: keytao.ridge\n")
        themeFile.setLastModified(System.currentTimeMillis() + 5_000L)
        resolvePresentation("light")
        assertEquals(2, readCount)
    }

    @Test
    fun `background image sample size preserves built-in quality and downsamples oversized photos`() {
        // Built-in 1200x900 background stays sampleSize=1 (pixel-exact).
        assertEquals(1, KeyboardBackgroundImage.computeSampleSize(1200, 900, 1080, 861))
        // Oversized 4000x3000 user photo downsamples by 2x for 1080x861 and stays sampleSize=1 for 2400x1080 display-max.
        assertEquals(2, KeyboardBackgroundImage.computeSampleSize(4000, 3000, 1080, 861))
        assertEquals(1, KeyboardBackgroundImage.computeSampleSize(4000, 3000, 2400, 1080))
        // Huge 8000x6000 photo downsamples by 2x for 2400x1080 (4000x3000 -> scaled to 2400x1800) and 4x for 1080x861.
        assertEquals(2, KeyboardBackgroundImage.computeSampleSize(8000, 6000, 2400, 1080))
        assertEquals(4, KeyboardBackgroundImage.computeSampleSize(8000, 6000, 1080, 861))
    }
}
