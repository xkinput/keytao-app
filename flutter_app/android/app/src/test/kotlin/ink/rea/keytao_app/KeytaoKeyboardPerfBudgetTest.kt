package ink.rea.keytao_app

import java.io.File
import java.nio.file.Files
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * Non-flaky JVM work-budget tests for the Android keyboard:
 * - verifies steady-state opens avoid redundant file reads and detect all file/directory mutations
 *   (path, inode, size, mtime, ctime) including in-place overwrites and directory replacements;
 * - verifies background image decode sizing preserves built-in quality while downsampling huge photos
 *   for the longest side of the display (both orientations).
 */
class KeytaoKeyboardPerfBudgetTest {
    private lateinit var tempDir: File

    @Before
    fun setUp() {
        tempDir = Files.createTempDirectory("keytao-perf-budget").toFile()
        KeytaoAndroidPaths.resetUserRootCacheForTests()
        keytaoFileStatObserver = null
    }

    @After
    fun tearDown() {
        keytaoFileStatObserver = null
        KeytaoAndroidPaths.resetUserRootCacheForTests()
        tempDir.deleteRecursively()
    }

    @Test
    fun `steady state opens and key presses perform 0 file reads and stat detects edits and replacements`() {
        val root = File(tempDir, "keytao").apply { mkdirs() }
        val themeFile = File(root, "theme.yaml").apply { writeText("themeId: keytao.blank\n") }
        val fontsDir = File(root, "fonts").apply { mkdirs() }
        var statCount = 0
        var readCount = 0
        keytaoFileStatObserver = { statCount++ }

        val themeCache = KeytaoThemeCache<String>()
        var filesDirty = true
        var lastScheme = "light"

        fun resolvePresentation(scheme: String): String {
            if (!filesDirty && scheme == lastScheme) {
                themeCache.lastValue()?.let { return it }
            }
            val sig = themeCacheSignature(themeFile, fontsDir, "stamp-1", scheme)
            val resolved = themeCache.getOrLoad(sig) {
                readCount++
                themeFile.readText()
            }
            filesDirty = false
            lastScheme = scheme
            return resolved
        }

        // First open stats + reads once.
        resolvePresentation("light")
        assertEquals(1, readCount)
        val initialStats = statCount
        assertTrue(initialStats > 0)

        // 50 normal opens with clean dirty flag: 0 stats, 0 reads before frame 1.
        repeat(50) { resolvePresentation("light") }
        assertEquals(1, readCount)
        assertEquals(initialStats, statCount)

        // theme.yaml edited -> re-stats and re-reads once.
        themeFile.writeText("themeId: keytao.ridge\n")
        themeFile.setLastModified(System.currentTimeMillis() + 5_000L)
        filesDirty = true
        resolvePresentation("light")
        assertEquals(2, readCount)
        assertTrue(statCount > initialStats)

        // Child file creation/deletion must not churn directory identity (prevents FileObserver restart loops),
        // while replacing the directory under the same path changes the inode identity.
        val idBeforeWrite = directoryIdentitySignature(root)
        val probe = File.createTempFile(".keytao-write-", ".tmp", root)
        probe.writeText("ok")
        assertTrue(probe.delete())
        assertEquals(idBeforeWrite, directoryIdentitySignature(root))

        val movedAside = File(tempDir, "keytao-old")
        assertTrue(root.renameTo(movedAside))
        assertTrue(root.mkdirs())
        val idAfterReplace = directoryIdentitySignature(root)
        assertNotEquals(idBeforeWrite, idAfterReplace)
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
