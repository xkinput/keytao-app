package ink.rea.keytao_app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class KeytaoHandwritingPadRendererTest {
    @Test
    fun `download block layout centers 176x88 cells + 12 gap + 176x44 button at normal height`() {
        val layout = computeHandwritingDownloadBlockLayout(
            padLeft = 10f,
            padTop = 40f,
            padWidth = 300f,
            padHeight = 180f,
            density = 1f,
        )
        assertTrue(layout.showCells)
        assertEquals(1f, layout.scale, 0.001f)
        assertEquals(176f, layout.cellsWidth, 0.01f)
        assertEquals(88f, layout.cellsHeight, 0.01f)
        assertEquals(176f, layout.buttonWidth, 0.01f)
        assertEquals(44f, layout.buttonHeight, 0.01f)
        assertEquals(12f, layout.buttonTop - layout.cellsBottom, 0.01f)
        assertEquals(160f, layout.centerX, 0.01f)
        assertEquals(130f, layout.centerY, 0.01f)
    }

    @Test
    fun `download block scales down below 176 height and keeps button at least 44dp`() {
        val compact = computeHandwritingDownloadBlockLayout(
            padLeft = 0f,
            padTop = 0f,
            padWidth = 240f,
            padHeight = 156f,
            density = 1f,
        )
        assertTrue(compact.showCells)
        assertTrue(compact.scale < 1f)
        assertTrue("button height >= 44", compact.buttonHeight >= 44f)
        assertTrue("block fits vertically", compact.buttonBottom <= 156f && compact.cellsTop >= 0f)

        // Very short landscape pad -> only button shown, height 44
        val landscape = computeHandwritingDownloadBlockLayout(
            padLeft = 0f,
            padTop = 0f,
            padWidth = 560f,
            padHeight = 96f,
            density = 1f,
        )
        assertFalse(landscape.showCells)
        assertEquals(176f, landscape.buttonWidth, 0.01f)
        assertEquals(44f, landscape.buttonHeight, 0.01f)
        assertEquals(26f, landscape.buttonTop, 0.01f)
    }

    @Test
    fun `download block never exceeds pad width minus 24dp`() {
        val narrow = computeHandwritingDownloadBlockLayout(
            padLeft = 0f,
            padTop = 0f,
            padWidth = 160f,
            padHeight = 180f,
            density = 1f,
        )
        assertTrue("width <= padWidth - 24", narrow.buttonWidth <= 136f + 0.01f)
        assertTrue("cells left >= 12", narrow.cellsLeft >= 12f - 0.01f)
        assertTrue("cells right <= 148", narrow.cellsRight <= 148f + 0.01f)
    }

    @Test
    fun `pad colors guarantee 4_5 contrast on accent button, ink, and downloading text across themes`() {
        val themePalettes = listOf(
            // Light solid blue
            listOf(
                false,
                KeytaoRgba(233, 240, 252, 255),
                KeytaoRgba(251, 253, 255, 255),
                KeytaoRgba(211, 223, 239, 255),
                KeytaoRgba(211, 223, 239, 255),
                KeytaoRgba(31, 59, 99, 255),
                KeytaoRgba(213, 228, 251, 255),
                KeytaoRgba(180, 206, 248, 255),
                KeytaoRgba(47, 111, 224, 255),
                KeytaoRgba(255, 255, 255, 255),
                KeytaoRgba(93, 107, 126, 255),
            ),
            // Dark
            listOf(
                true,
                KeytaoRgba(27, 31, 39, 255),
                KeytaoRgba(35, 41, 51, 255),
                KeytaoRgba(52, 59, 72, 255),
                KeytaoRgba(52, 59, 72, 255),
                KeytaoRgba(219, 232, 255, 255),
                KeytaoRgba(54, 67, 90, 255),
                KeytaoRgba(67, 82, 108, 255),
                KeytaoRgba(156, 194, 255, 255),
                KeytaoRgba(16, 33, 60, 255),
                KeytaoRgba(170, 181, 197, 255),
            ),
            // Translucent Flow (white translucent keys/borders on pastel gradient)
            listOf(
                false,
                KeytaoRgba(230, 225, 250, 255),
                KeytaoRgba(255, 255, 255, 166),
                KeytaoRgba(255, 255, 255, 204),
                KeytaoRgba(255, 255, 255, 204),
                KeytaoRgba(29, 33, 69, 255),
                KeytaoRgba(255, 255, 255, 89),
                KeytaoRgba(255, 255, 255, 128),
                KeytaoRgba(75, 95, 232, 255),
                KeytaoRgba(255, 255, 255, 255),
                KeytaoRgba(75, 80, 120, 255),
            ),
            // Low-contrast accent (yellowish/bright accent with white preferred fg -> must flip to dark fg)
            listOf(
                false,
                KeytaoRgba(240, 240, 240, 255),
                KeytaoRgba(255, 255, 255, 255),
                KeytaoRgba(220, 220, 220, 255),
                KeytaoRgba(220, 220, 220, 255),
                KeytaoRgba(30, 30, 30, 255),
                KeytaoRgba(235, 235, 235, 255),
                KeytaoRgba(200, 200, 200, 255),
                KeytaoRgba(250, 220, 80, 255),
                KeytaoRgba(255, 255, 255, 255),
                KeytaoRgba(120, 120, 120, 255),
            ),
        )

        for (p in themePalettes) {
            val isDark = p[0] as Boolean
            val kbBg = p[1] as KeytaoRgba
            val colors = resolveHandwritingPadColors(
                isDark = isDark,
                effectiveKeyboardBackground = kbBg,
                keyBackground = p[2] as KeytaoRgba,
                keyBorder = p[3] as KeytaoRgba,
                panelBorder = p[4] as KeytaoRgba,
                keyForeground = p[5] as KeytaoRgba,
                fnBackground = p[6] as KeytaoRgba,
                fnBorder = p[7] as KeytaoRgba,
                accentColor = p[8] as KeytaoRgba,
                accentForeground = p[9] as KeytaoRgba,
                mutedForeground = p[10] as KeytaoRgba,
            )
            val padEff = KeytaoColorMath.compositeOver(colors.padBackground, kbBg)
            assertTrue(
                "ink contrast >= 4.5",
                KeytaoColorMath.contrastRatio(colors.ink, padEff) >= 4.5,
            )
            assertTrue(
                "go button contrast >= 4.5",
                KeytaoColorMath.contrastRatio(colors.buttonGoForeground, colors.buttonGoBackground) >= 4.5,
            )
            assertTrue(
                "run text contrast on unfilled >= 4.5",
                KeytaoColorMath.contrastRatio(colors.buttonRunText, colors.buttonRunBackground) >= 4.5,
            )
            assertTrue(
                "run text contrast on filled >= 4.5",
                KeytaoColorMath.contrastRatio(colors.buttonRunText, colors.buttonRunFill) >= 4.5,
            )
            assertTrue(
                "cell outline visible against pad",
                KeytaoColorMath.contrastRatio(colors.cellOutline, padEff) >= 1.25,
            )
            assertTrue(
                "pale stroke visible against pad",
                KeytaoColorMath.contrastRatio(colors.paleStroke, padEff) >= 1.18,
            )
        }
    }

    @Test
    fun `stroke buffer clamps points to pad edges, pops, clears, and stays well under 4ms per move event`() {
        val buf = HandwritingStrokeBuffer(buildPaths = false)
        val padW = 300f
        val padH = 176f
        assertEquals(6f, buf.strokeWidthForHeight(176f), 0.001f)
        assertEquals(12f, buf.strokeWidthForHeight(352f), 0.001f)

        // Clamping out-of-bounds coordinates
        buf.beginStroke(-20f, 250f, padW, padH)
        buf.appendPoint(400f, -15f, padW, padH)
        assertTrue(buf.hasDirty)
        assertTrue(buf.finishActiveStroke(padH))

        val snap1 = buf.snapshotCompleted(padW, padH)
        assertNotNull(snap1)
        assertEquals(1, snap1!!.strokeLengths.size)
        assertEquals(2, snap1.strokeLengths[0])
        assertEquals(0f, snap1.pointsXy[0], 0.001f)
        assertEquals(176f, snap1.pointsXy[1], 0.001f)
        assertEquals(300f, snap1.pointsXy[2], 0.001f)
        assertEquals(0f, snap1.pointsXy[3], 0.001f)

        // Pop last stroke
        assertTrue(buf.popLastStroke())
        assertEquals(0, buf.completedStrokeCount)
        assertNull(buf.snapshotCompleted(padW, padH))

        // Performance benchmark: 200 move events with 4 historical points each (1,000 points total)
        // Warmup
        for (w in 0 until 20) {
            buf.beginStroke(10f, 10f, padW, padH)
            for (i in 1..20) buf.appendPoint(10f + i * 5f, 10f + i * 2f, padW, padH)
            buf.finishActiveStroke(padH)
            buf.clear()
        }

        buf.beginStroke(5f, 5f, padW, padH)
        val startNs = System.nanoTime()
        var moveEvents = 0
        for (ev in 0 until 200) {
            buf.resetDirty()
            for (h in 0 until 5) {
                val t = ev * 5 + h
                buf.appendPoint((t % 290).toFloat() + 5f, ((t * 3) % 166).toFloat() + 5f, padW, padH)
            }
            moveEvents++
        }
        val elapsedNs = System.nanoTime() - startNs
        val perMoveEventMs = (elapsedNs.toDouble() / moveEvents) / 1_000_000.0
        println("HandwritingStrokeBuffer move-event (5 pts/event): ${"%.4f".format(perMoveEventMs)} ms/event")
        assertTrue("move event work must stay well under 4 ms (got $perMoveEventMs ms)", perMoveEventMs < 1.0)
    }
}
