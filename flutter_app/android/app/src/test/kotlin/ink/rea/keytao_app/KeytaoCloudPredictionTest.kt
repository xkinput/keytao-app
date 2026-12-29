package ink.rea.keytao_app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class KeytaoCloudPredictionTest {
    @Test
    fun postCommitSuggestionsDoNotStartComposition() {
        val state = requireNotNull(KeytaoImeState.fromJson(
            """{"prediction":true,"cloud_start":null,"cloud_focused":true,"candidates":[{"text":"你好"}]}""",
        ))
        assertTrue(state.prediction)
        assertTrue(state.cloudFocused)
        assertNull(state.cloudStart)
        assertFalse(state.hasComposition)
        assertTrue(state.nativeCandidates.isEmpty())
        assertEquals(listOf(KeytaoCandidate(0, "你好")), state.cloudCandidates)
    }

    @Test
    fun composingSuggestionsKeepTheirFullPageIndexes() {
        val state = requireNotNull(KeytaoImeState.fromJson(
            """
            {
                "preedit":"ni","cloud_start":1,"cloud_focused":true,
                "candidates":[{"text":"你"},{"text":"你好"},{"text":"你好吗"}],
                "candidatePanel":{"candidates":[{"text":"你"},{"text":"你好"},{"text":"你好吗"}]}
            }
            """,
        ))
        assertTrue(state.hasComposition)
        assertFalse(state.prediction)
        assertTrue(state.cloudFocused)
        assertEquals(1, state.cloudStart)
        assertEquals(listOf("你"), state.nativeCandidates.map { it.text })
        assertEquals(listOf("你"), state.nativeCandidatePanel.candidates.map { it.text })
        assertEquals(listOf(1, 2), state.cloudCandidates.map { it.index })
    }

    @Test
    fun missingPredictionFieldsKeepLegacyCandidates() {
        val state = requireNotNull(KeytaoImeState.fromJson("""{"candidates":[{"text":"你"}]}"""))
        assertTrue(state.hasComposition)
        assertFalse(state.prediction)
        assertFalse(state.cloudFocused)
        assertNull(state.cloudStart)
        assertEquals(state.candidates, state.nativeCandidates)
        assertTrue(state.cloudCandidates.isEmpty())
    }

    @Test
    fun cloudTouchableBoundsFollowKeyboardWithoutMovingItsTop() {
        assertNull(cloudBarBounds(false, 0, 48, 360, 9, 6, 36))
        assertEquals(CloudBarBounds(9, 6, 351, 42), cloudBarBounds(true, 0, 48, 360, 9, 6, 36))
        assertEquals(CloudBarBounds(89, 18, 343, 54), cloudBarBounds(true, 80, 60, 352, 9, 6, 36))
        assertEquals(CloudBarBounds(39, 158, 281, 194), cloudBarBounds(true, 30, 200, 290, 9, 6, 36))
    }

    @Test
    fun fixedHeightTextFitsAndCentersSerifAndScaledMetricsWithoutClipping() {
        val density = 3f
        val chipHeightPx = 30f * density // 90 px
        fun metrics(size: Float, top: Float, ascent: Float, descent: Float, bottom: Float) =
            FixedHeightFontMetrics(
                top = top * size,
                ascent = ascent * size,
                descent = descent * size,
                bottom = bottom * size,
            )

        // Serif-like metrics (ridge / Noto Serif CJK): top -1.8, ascent -1.15, descent 0.29, bottom 1.0
        for (candidateScale in listOf(0.85f, 1.0f, 1.1f, 1.5f)) {
            for (systemScale in listOf(1.0f, 1.3f, 2.0f)) {
                val desiredPx = 20f * 0.88f * candidateScale * density * systemScale
                val layout = fitFixedHeightText(
                    desiredTextSizePx = desiredPx,
                    boxHeightPx = chipHeightPx,
                    metricsAtDesiredSize = metrics(desiredPx, -1.8f, -1.15f, 0.29f, 1.0f),
                )
                assertFalse("Font padding must be off so huge top/bottom do not overflow", layout.includeFontPadding)
                assertTrue(
                    "Serif line height ${layout.lineHeightPx} must fit inside $chipHeightPx (c=$candidateScale, s=$systemScale)",
                    layout.lineHeightPx <= chipHeightPx * 0.90f,
                )
                assertTrue("Text top offset ${layout.topOffsetPx} must stay inside chip", layout.topOffsetPx > 0f)
                assertTrue("Text bottom ${layout.bottomOffsetPx} must stay inside chip", layout.bottomOffsetPx < chipHeightPx)
                assertEquals(
                    "Line box must be vertically centered",
                    chipHeightPx / 2f,
                    (layout.topOffsetPx + layout.bottomOffsetPx) / 2f,
                    0.5f,
                )
                // Em-box glyph bounds [-0.88, +0.12] around baseline must stay inside the chip.
                val glyphTop = layout.baselinePx - 0.88f * layout.textSizePx
                val glyphBottom = layout.baselinePx + 0.12f * layout.textSizePx
                assertTrue("Glyph top $glyphTop must be inside chip", glyphTop > 4f)
                assertTrue("Glyph bottom $glyphBottom must be inside chip", glyphBottom < chipHeightPx - 4f)
            }
        }

        // Standard sans metrics at 1.0x must keep their exact original size (no design change).
        val standardDesiredPx = 20f * 0.88f * 1.0f * density
        val standard = fitFixedHeightText(
            desiredTextSizePx = standardDesiredPx,
            boxHeightPx = chipHeightPx,
            metricsAtDesiredSize = metrics(standardDesiredPx, -1.056f, -0.928f, 0.244f, 0.271f),
        )
        assertEquals(standardDesiredPx, standard.textSizePx, 0.01f)
        assertEquals(chipHeightPx / 2f, (standard.topOffsetPx + standard.bottomOffsetPx) / 2f, 0.5f)

        // Large system scale (2.0x) on sans and unusual imported font metrics must shrink to fit.
        val scaledSansPx = standardDesiredPx * 2.0f
        val scaledSans = fitFixedHeightText(
            desiredTextSizePx = scaledSansPx,
            boxHeightPx = chipHeightPx,
            metricsAtDesiredSize = metrics(scaledSansPx, -1.056f, -0.928f, 0.244f, 0.271f),
        )
        assertTrue(scaledSans.textSizePx < scaledSansPx)
        assertTrue(scaledSans.lineHeightPx <= chipHeightPx * 0.90f)
        assertEquals(chipHeightPx / 2f, (scaledSans.topOffsetPx + scaledSans.bottomOffsetPx) / 2f, 0.5f)

        val extremeImported = fitFixedHeightText(
            desiredTextSizePx = standardDesiredPx,
            boxHeightPx = chipHeightPx,
            metricsAtDesiredSize = metrics(standardDesiredPx, -2.4f, -1.9f, 0.6f, 1.5f),
        )
        assertTrue(extremeImported.textSizePx < standardDesiredPx)
        assertTrue(extremeImported.lineHeightPx <= chipHeightPx * 0.90f)
        assertEquals(chipHeightPx / 2f, (extremeImported.topOffsetPx + extremeImported.bottomOffsetPx) / 2f, 0.5f)
    }
}
