package ink.rea.keytao_app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.abs

class KeytaoInkTextTest {
    private fun standardSansInk(sizePx: Float) = InkBounds(
        hanTop = -0.84f * sizePx,
        hanBottom = 0.09f * sizePx,
        fullTop = -0.92f * sizePx,
        fullBottom = 0.22f * sizePx,
    )

    private fun tallAccentInk(sizePx: Float) = InkBounds(
        hanTop = -0.84f * sizePx,
        hanBottom = 0.09f * sizePx,
        fullTop = -1.10f * sizePx,
        fullBottom = 0.20f * sizePx,
    )

    @Test
    fun `built-in sans baseline stays within 1 px of legacy midpoint and centers han within 6 percent`() {
        val density = 3f
        for (sizeSp in listOf(12f, 14f, 16f, 20f, 28f)) {
            val sizePx = sizeSp * density
            val ink = standardSansInk(sizePx)
            val newOffset = KeytaoInkMath.centeredBaselineOffset(sizePx, ink)
            // Roboto / Noto Sans CJK legacy midpoint: -(ascent(-0.928) + descent(0.244)) / 2 = +0.342 * size
            val legacyOffset = 0.342f * sizePx
            assertTrue(
                "Baseline drift for ${sizeSp}sp (${abs(newOffset - legacyOffset)}px) must be <= 1.0px",
                abs(newOffset - legacyOffset) <= 1.0f,
            )
            val hanCenterFromBoxCenter = newOffset + ink.hanCenter
            val hanErrorPct = abs(hanCenterFromBoxCenter) / sizePx * 100f
            assertTrue("Han center error $hanErrorPct% must be <= 6%", hanErrorPct <= 6.0f)
        }
    }

    @Test
    fun `extreme font-table metrics do not affect ink-based layout across scales and heights`() {
        val density = 2.625f
        // Regardless of hhea/OS2 ascent/descent/lineGap (tall/flat/high/low/gap),
        // identical glyph ink produces identical size and centered baseline inside every box.
        val boxHeightsDp = listOf(18f, 26f, 28f, 30f, 36f, 44f, 50f)
        for (boxDp in boxHeightsDp) {
            val boxPx = boxDp * density
            for (desiredSp in listOf(10.5f, 13f, 15f, 20f, 28f)) {
                for (fontScale in listOf(0.85f, 1.0f, 1.5f)) {
                    for (sysScale in listOf(1.0f, 2.0f)) {
                        val desiredPx = desiredSp * fontScale * sysScale * density
                        for (ink in listOf(standardSansInk(desiredPx), tallAccentInk(desiredPx))) {
                            val fitted = KeytaoInkMath.fitCentered(desiredPx, boxPx, ink)
                            val halfBox = boxPx * 0.5f
                            val topFromCenter = fitted.baselineOffsetPx + fitted.inkTopPx
                            val bottomFromCenter = fitted.baselineOffsetPx + fitted.inkBottomPx
                            assertTrue(
                                "Top ink $topFromCenter must stay inside -$halfBox (box=$boxDp, sp=$desiredSp, fs=$fontScale, ss=$sysScale)",
                                topFromCenter >= -halfBox,
                            )
                            assertTrue(
                                "Bottom ink $bottomFromCenter must stay inside +$halfBox (box=$boxDp, sp=$desiredSp, fs=$fontScale, ss=$sysScale)",
                                bottomFromCenter <= halfBox,
                            )
                            val scale = fitted.textSizePx / desiredPx
                            val hanCenter = fitted.baselineOffsetPx + ink.hanCenter * scale
                            val hanErrorPct = abs(hanCenter) / fitted.textSizePx * 100f
                            assertTrue(
                                "Han center error $hanErrorPct% must be <= 6%",
                                hanErrorPct <= 6.0f,
                            )
                        }
                    }
                }
            }
        }
    }

    @Test
    fun `top and bottom hints fit inside key corner bands without clipping`() {
        val density = 2.625f
        val keyHeightsDp = listOf(36f, 48f, 64f)
        for (keyDp in keyHeightsDp) {
            val bandPx = keyDp * 0.30f * density
            val insetPx = 3f * density
            for (sysScale in listOf(1.0f, 2.0f)) {
                val desiredPx = 11f * sysScale * density
                val ink = standardSansInk(desiredPx)
                val topFit = KeytaoInkMath.fitTopAligned(desiredPx, bandPx, insetPx, ink)
                assertTrue(topFit.baselineOffsetPx + topFit.inkTopPx >= insetPx - 0.1f)
                assertTrue(topFit.baselineOffsetPx + topFit.inkBottomPx <= bandPx + 0.1f)

                val bottomFit = KeytaoInkMath.fitBottomAligned(desiredPx, bandPx, insetPx, ink)
                val bottomInkBottom = bottomFit.baselineOffsetPx + bottomFit.inkBottomPx
                val bottomInkTop = bottomFit.baselineOffsetPx + bottomFit.inkTopPx
                assertTrue(bottomInkBottom <= -insetPx + 0.1f)
                assertTrue(bottomInkTop >= -bandPx - 0.1f)
            }
        }
    }

    @Test
    fun `stacked two-line layout prevents overlap and clipping at all scales`() {
        val density = 2.625f
        for (boxDp in listOf(32f, 36f, 46f, 52f)) {
            val boxPx = boxDp * density
            val gapPx = 1.5f * density
            for (sysScale in listOf(1.0f, 2.0f)) {
                val topDesired = 20f * sysScale * density
                val bottomDesired = 12f * sysScale * density
                val topInk = standardSansInk(topDesired)
                val bottomInk = standardSansInk(bottomDesired)
                val stacked = KeytaoInkMath.fitStackedTwoLines(
                    topDesired, bottomDesired, topInk, bottomInk, gapPx, boxPx,
                )
                val topBottom = stacked.topBaselineOffsetPx + topInk.fullBottom * stacked.scale
                val bottomTop = stacked.bottomBaselineOffsetPx + bottomInk.fullTop * stacked.scale
                val topTop = stacked.topBaselineOffsetPx + topInk.fullTop * stacked.scale
                val bottomBottom = stacked.bottomBaselineOffsetPx + bottomInk.fullBottom * stacked.scale

                assertTrue("Top line must stay inside box ($topTop >= -${boxPx / 2f})", topTop >= -boxPx * 0.5f)
                assertTrue("Bottom line must stay inside box ($bottomBottom <= ${boxPx / 2f})", bottomBottom <= boxPx * 0.5f)
                assertTrue("Lines must not overlap ($topBottom + gap <= $bottomTop)", bottomTop - topBottom >= gapPx - 0.2f)
            }
        }
    }

    @Test
    fun `TextView ink line metrics center baseline and enclose full ink`() {
        val sizePx = 42f
        val ink = standardSansInk(sizePx)
        val (ascent, descent) = KeytaoInkMath.textViewLineMetrics(sizePx, ink, padPx = 1f)
        assertTrue("ascent $ascent must be <= ink.fullTop ${ink.fullTop}", ascent <= ink.fullTop)
        assertTrue("descent $descent must be >= ink.fullBottom ${ink.fullBottom}", descent >= ink.fullBottom)
        val expectedOffset = KeytaoInkMath.centeredBaselineOffset(sizePx, ink)
        val actualMidOffset = -(ascent + descent) * 0.5f
        assertEquals(expectedOffset, actualMidOffset, 1.0f)
    }
}
