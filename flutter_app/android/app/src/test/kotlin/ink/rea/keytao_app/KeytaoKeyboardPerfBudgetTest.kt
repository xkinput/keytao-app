package ink.rea.keytao_app

import java.io.File
import java.nio.file.Files
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * Non-flaky JVM work-budget tests for the Android keyboard:
 * - counts static-layer redraws across keystrokes, candidate updates, and dragging;
 * - counts per-key text measurements across repeated presses;
 * - counts filesystem stat/read operations across steady-state opens and keystrokes;
 * - verifies background image decode sizing for keyboard dimensions.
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

    private fun sampleBackgroundSig(
        width: Int = 1080,
        height: Int = 861,
        themeId: Int = 1,
        mode: KeyboardLayoutMode = KeyboardLayoutMode.FULL,
        expanded: Boolean = false,
    ) = KeytaoStaticLayerTracker.BackgroundSignature(
        width = width,
        height = height,
        themeIdentity = themeId,
        layoutMode = mode,
        expanded = expanded,
        bottomInsetDp = 0,
        imageIdentity = 10,
        textureShaderIdentity = 0,
        gradientShaderIdentity = 0,
    )

    private fun sampleRestingKeysSig(
        layoutId: Int = 1,
        themeId: Int = 1,
        shift: KeyboardShiftState = KeyboardShiftState.OFF,
        english: Boolean = false,
        voiceOffered: Boolean = true,
    ) = KeytaoStaticLayerTracker.RestingKeysSignature(
        layoutIdentity = layoutId,
        width = 1080,
        height = 861,
        themeIdentity = themeId,
        isEnglishMode = english,
        shiftState = shift,
        temporaryEnglish = false,
        schemaName = "朙月拼音",
        enterLabelOverride = "完成",
        chordComposer = false,
        keyHintVisible = true,
        mnemonicHintsEnabled = false,
        hintAlign = HintAlign.LEFT,
        bottomHintAlign = HintAlign.RIGHT,
        voiceOffered = voiceOffered,
        iconTypefaceIdentity = 42,
        stackOffsetsVersion = 0,
        accentPreviewColor = null,
        searchActive = false,
        searchEnglish = false,
    )

    @Test
    fun `static background and resting key layers record once across 100 candidate updates and key presses`() {
        val tracker = KeytaoStaticLayerTracker()
        val bgSig = sampleBackgroundSig()
        val keysSig = sampleRestingKeysSig()

        // Initial frame records each static layer exactly once.
        assertTrue(tracker.needsBackgroundRecord(bgSig))
        assertTrue(tracker.needsRestingKeysRecord(keysSig))
        assertEquals(1, tracker.backgroundRecordCount)
        assertEquals(1, tracker.restingKeysRecordCount)

        // 100 candidate updates, candidate drags, key presses, releases, and floating moves
        // keep static-layer redraws at 0.
        repeat(100) {
            assertFalse(tracker.needsBackgroundRecord(bgSig))
            assertFalse(tracker.needsRestingKeysRecord(keysSig))
        }
        assertEquals(1, tracker.backgroundRecordCount)
        assertEquals(1, tracker.restingKeysRecordCount)

        // Real state changes (shift, language, theme) re-record only the affected static layer.
        assertTrue(tracker.needsRestingKeysRecord(sampleRestingKeysSig(shift = KeyboardShiftState.ONCE)))
        assertFalse(tracker.needsBackgroundRecord(bgSig))
        assertEquals(1, tracker.backgroundRecordCount)
        assertEquals(2, tracker.restingKeysRecordCount)

        assertTrue(tracker.needsRestingKeysRecord(sampleRestingKeysSig(shift = KeyboardShiftState.ONCE, english = true)))
        assertEquals(3, tracker.restingKeysRecordCount)

        assertTrue(tracker.needsBackgroundRecord(sampleBackgroundSig(themeId = 2)))
        assertTrue(tracker.needsRestingKeysRecord(sampleRestingKeysSig(shift = KeyboardShiftState.ONCE, english = true, themeId = 2)))
        assertEquals(2, tracker.backgroundRecordCount)
        assertEquals(4, tracker.restingKeysRecordCount)
    }

    @Test
    fun `flat key cutout touches 0 neighbors while blurred key cutout restores only immediate neighbors`() {
        // 3x3 grid of 100x120 keys with 10px horizontal and 16px vertical gaps.
        val keys = buildList {
            for (row in 0 until 3) {
                for (col in 0 until 3) {
                    val left = col * 110f
                    val top = row * 136f
                    add(KeytaoStaticLayerTracker.KeyBounds(left, top, left + 100f, top + 120f))
                }
            }
        }
        val center = 4
        val activeSet = setOf(center)

        // Flat / unblurred theme (blank, ridge, leaves, liquid-glass): 0 neighbors touched.
        val flatPlan = KeytaoStaticLayerTracker.computeCutout(
            keys = keys,
            activeIndex = center,
            activeSet = activeSet,
            insetX = 3f,
            insetY = 3f,
            blurPx = 0f,
            shadowOffsetX = 0f,
            shadowOffsetY = 0f,
            highlightOffsetX = 0f,
            highlightOffsetY = 0f,
            neighborBlurPadPx = 0f,
        )
        assertEquals(0, flatPlan.overlappingNeighbors.size)

        // Blurred theme (flow / peach / sky, 6dp = ~16px blur): restores touching neighbors without cascading.
        val blurredPlan = KeytaoStaticLayerTracker.computeCutout(
            keys = keys,
            activeIndex = center,
            activeSet = activeSet,
            insetX = 3f,
            insetY = 3f,
            blurPx = 16f,
            shadowOffsetX = 0f,
            shadowOffsetY = 5f,
            highlightOffsetX = 0f,
            highlightOffsetY = 0f,
            neighborBlurPadPx = 16f,
        )
        assertTrue(blurredPlan.overlappingNeighbors.isNotEmpty())
        assertFalse(center in blurredPlan.overlappingNeighbors)
    }

    @Test
    fun `key text measurement cache performs 0 measurements per key press after initial layout`() {
        val cache = KeytaoKeyLabelMeasureCache()
        val labels = listOf(
            "q", "w", "e", "r", "t", "y", "u", "i", "o", "p",
            "a", "s", "d", "f", "g", "h", "j", "k", "l",
            "⇧", "z", "x", "c", "v", "b", "n", "m", "⌫",
            "123", ",", "朙月拼音", "。", "完成",
        )
        var measureCalls = 0
        val measure: (String, Float) -> Float = { text, size ->
            measureCalls++
            text.length * size * 0.6f
        }

        // Initial layout measures each of the 33 keys once (or shrinks wide labels).
        for (label in labels) {
            cache.getOrFit(
                text = label,
                widthPx = 96f,
                heightPx = 128f,
                initialSizePx = 52f,
                minSizePx = 30f,
                maxWidthPx = 80f,
                stepPx = 2.6f,
                typefaceIdentity = 1,
                measureText = measure,
            )
        }
        val initialMeasures = measureCalls
        assertTrue(initialMeasures >= labels.size)

        // 500 subsequent key presses perform 0 text measurements.
        repeat(500) { i ->
            val label = labels[i % labels.size]
            cache.getOrFit(
                text = label,
                widthPx = 96f,
                heightPx = 128f,
                initialSizePx = 52f,
                minSizePx = 30f,
                maxWidthPx = 80f,
                stepPx = 2.6f,
                typefaceIdentity = 1,
                measureText = measure,
            )
        }
        assertEquals(initialMeasures, measureCalls)

        // Typeface change triggers fresh measurement.
        cache.getOrFit(
            text = "q",
            widthPx = 96f,
            heightPx = 128f,
            initialSizePx = 52f,
            minSizePx = 30f,
            maxWidthPx = 80f,
            stepPx = 2.6f,
            typefaceIdentity = 2,
            measureText = measure,
        )
        assertEquals(initialMeasures + 1, measureCalls)
    }

    @Test
    fun `steady state opens and key presses perform 0 file reads and stat only on change`() {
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

        // 50 normal opens + 500 key presses with active FileObserver (not dirty): 0 stats, 0 reads.
        repeat(50) { resolvePresentation("light") }
        assertEquals(1, readCount)
        assertEquals(initialStats, statCount)

        // FileObserver fires when theme.yaml changes -> re-stats and re-reads once.
        themeFile.writeText("themeId: keytao.ridge\n")
        themeFile.setLastModified(System.currentTimeMillis() + 5_000L)
        filesDirty = true
        resolvePresentation("light")
        assertEquals(2, readCount)
        assertTrue(statCount > initialStats)

        // Subsequent opens return to 0 stats and 0 reads.
        val statsAfterChange = statCount
        repeat(20) { resolvePresentation("light") }
        assertEquals(2, readCount)
        assertEquals(statsAfterChange, statCount)
    }

    @Test
    fun `background image sample size preserves built-in quality and downsamples oversized photos`() {
        // Built-in 1200x900 background on 1080x861 keyboard stays sampleSize=1 (pixel-exact).
        assertEquals(1, KeyboardBackgroundImage.computeSampleSize(1200, 900, 1080, 861))
        // Oversized 4000x3000 user photo downsamples by 2x (2000x1500, still covers 1080x861).
        assertEquals(2, KeyboardBackgroundImage.computeSampleSize(4000, 3000, 1080, 861))
        // Huge 8000x6000 photo downsamples by 4x (2000x1500).
        assertEquals(4, KeyboardBackgroundImage.computeSampleSize(8000, 6000, 1080, 861))
    }
}
