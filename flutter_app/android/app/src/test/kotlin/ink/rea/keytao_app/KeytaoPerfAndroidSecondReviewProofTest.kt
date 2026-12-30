package ink.rea.keytao_app

import java.io.File
import java.nio.file.Files
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Before
import org.junit.Test

/**
 * Second independent review JVM behavioural regression tests for `perf/android-keyboard`.
 *
 * Tests whose target code was removed back to `integration/next` (`directoryMtimeSignature` 64-file cap,
 * `presentationFilesDirty`, `voicePrewarmLatch`, `reloadStampObservedDirSignature`) were deleted,
 * and source-text-search proofs were replaced with behavioural tests here and in
 * `KeytaoPerfAndroidSecondReviewInstrumentedTest`.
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

    @Test
    fun failedFontLoadRetriesAfterActiveFileReplacementWithSameDirSignatureAndStamp() {
        val fontFile = File(tempDir, "custom-font.ttf").apply { writeBytes(ByteArray(32) { 1 }) }
        val gate = KeytaoFontLoadGate()
        var attempts = 0

        fun loadOnce(result: String?): String? {
            val key = KeytaoFontLoadKey(
                path = fontFile.absolutePath,
                index = 0,
                fontsDirSignature = "fonts:unchanged",
                reloadStamp = "stamp:unchanged",
                fontFileSignature = fileSignature(fontFile),
            )
            return gate.load(key) { _, _ ->
                attempts++
                result
            }
        }

        // Initial corrupt font fails once and is negative-cached while the file is unchanged.
        assertNull(loadOnce(null))
        assertNull(loadOnce("should-not-retry"))
        assertEquals(1, attempts)

        // Overwrite the font file in place without changing fontsDirSignature or reloadStamp.
        fontFile.writeBytes(ByteArray(128) { 2 })
        fontFile.setLastModified(System.currentTimeMillis() + 5_000L)

        // Replacement changes fontFileSignature in KeytaoFontLoadKey, so the gate retries and succeeds.
        assertEquals("loaded-typeface", loadOnce("loaded-typeface"))
        assertEquals(2, attempts)
    }
}
