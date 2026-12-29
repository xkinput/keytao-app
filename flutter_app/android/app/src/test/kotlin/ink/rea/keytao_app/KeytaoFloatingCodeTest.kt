package ink.rea.keytao_app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class KeytaoFloatingCodeTest {
    @Test
    fun `opaque ground and readable contrast hold across transparent and translucent themes`() {
        data class ThemeSample(
            val name: String,
            val isDark: Boolean,
            val panelBg: KeytaoRgba,
            val barBg: KeytaoRgba?,
            val preeditBg: KeytaoRgba?,
            val preeditFg: KeytaoRgba?,
            val candFg: KeytaoRgba,
            val keyFg: KeytaoRgba,
            val candBorder: KeytaoRgba?,
            val panelBorder: KeytaoRgba?,
        )

        val samples = listOf(
            // 远山 dark (transparent preeditBg & candidateBar.bg, gold key border)
            ThemeSample(
                "ridge-dark", true,
                KeytaoRgba(0x12, 0x1A, 0x30), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0),
                KeytaoRgba(0xEB, 0xDD, 0xBB), KeytaoRgba(0xEB, 0xDD, 0xBB), KeytaoRgba(0xEB, 0xDD, 0xBB),
                KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0xE4, 0xC2, 0x7A, 0x3D),
            ),
            // 晴空 light (transparent preeditBg, white key border must fall back to readable hairline)
            ThemeSample(
                "sky-light", false,
                KeytaoRgba(0xBF, 0xE0, 0xFA), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0),
                KeytaoRgba(0x12, 0x33, 0x5F), KeytaoRgba(0x12, 0x33, 0x5F), KeytaoRgba(0x12, 0x33, 0x5F),
                KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0xFF, 0xFF, 0xFF, 0xB3),
            ),
            // 流光 light (gradient average panelBg, white key border)
            ThemeSample(
                "flow-light", false,
                KeytaoRgba(0xE6, 0xE1, 0xFA), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0),
                KeytaoRgba(0x4B, 0x50, 0x78), KeytaoRgba(0x1D, 0x21, 0x45), KeytaoRgba(0x1D, 0x21, 0x45),
                KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0xFF, 0xFF, 0xFF, 0xCC),
            ),
            // 液态玻璃 dark (translucent candidateBar.bg)
            ThemeSample(
                "liquid-glass-dark", true,
                KeytaoRgba(0x18, 0x20, 0x2E, 0xE0), KeytaoRgba(0x20, 0x29, 0x3A, 0xDF), KeytaoRgba(0, 0, 0, 0),
                KeytaoRgba(0xE4, 0xEC, 0xFA), KeytaoRgba(0xE4, 0xEC, 0xFA), KeytaoRgba(0xE4, 0xEC, 0xFA),
                KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0xBD, 0xCF, 0xFF, 0x6B),
            ),
            // Material You light
            ThemeSample(
                "material-you-light", false,
                KeytaoRgba(0xF1, 0xF0, 0xF7), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0),
                KeytaoRgba(0x1A, 0x1B, 0x20), KeytaoRgba(0x1A, 0x1B, 0x20), KeytaoRgba(0x1A, 0x1B, 0x20),
                KeytaoRgba(0x47, 0x5D, 0x92, 0x59), KeytaoRgba(0xC5, 0xC6, 0xD0),
            ),
            // 留白 light (borderless theme still gets subtle hairline)
            ThemeSample(
                "blank-light", false,
                KeytaoRgba(0xF5, 0xF5, 0xF2), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0),
                KeytaoRgba(0x6B, 0x6A, 0x63), KeytaoRgba(0x1C, 0x1C, 0x1A), KeytaoRgba(0x1C, 0x1C, 0x1A),
                KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0),
            ),
        )

        for (s in samples) {
            val colors = resolveFloatingCodeColors(
                isDark = s.isDark,
                panelBackground = s.panelBg,
                candidateBarBackground = s.barBg,
                toolbarBackground = null,
                preeditBackground = s.preeditBg,
                preeditForeground = s.preeditFg,
                candidateForeground = s.candFg,
                keyForeground = s.keyFg,
                candidateBorderColor = s.candBorder,
                panelBorderColor = s.panelBorder,
                floatingBorderColor = null,
            )
            assertEquals("${s.name} ground must be opaque", 255, colors.background.alpha)
            val fgContrast = KeytaoColorMath.contrastRatio(
                KeytaoColorMath.compositeOver(colors.foreground, colors.background),
                colors.background,
            )
            assertTrue("${s.name} foreground contrast $fgContrast must be >= 4.5", fgContrast >= 4.5)
            assertTrue("${s.name} border alpha ${colors.border.alpha} must be visible", colors.border.alpha >= 16)
        }
    }

    @Test
    fun `bounds anchor to keyboard top-left, shift above AI bar, and follow floating or one-handed left edge`() {
        assertNull(floatingCodeBounds(false, 0, 500, 1080, null, 120, 78))

        // Full keyboard, no AI bar
        assertEquals(
            CloudBarBounds(0, 422, 120, 500),
            floatingCodeBounds(true, 0, 500, 1080, null, 120, 78),
        )
        // With AI bar visible: label sits directly on top-left edge of AI bar
        assertEquals(
            CloudBarBounds(0, 296, 120, 374),
            floatingCodeBounds(true, 0, 500, 1080, aiBarTop = 374, measuredWidth = 120, height = 78),
        )
        // Floating / one-handed keyboard: uses keyboard left edge, not screen edge
        assertEquals(
            CloudBarBounds(180, 322, 300, 400),
            floatingCodeBounds(true, 180, 400, 960, null, 120, 78),
        )
        // Long code wider than keyboard is clamped to keyboard width
        assertEquals(
            CloudBarBounds(180, 322, 960, 400),
            floatingCodeBounds(true, 180, 400, 960, null, 1200, 78),
        )
    }

    @Test
    fun `long code clips its beginning rather than its end and keeps interior caret visible`() {
        // Fits comfortably: no horizontal shift
        assertEquals(0f, floatingCodeHorizontalOffset(textWidth = 100f, availableWidth = 300f, caretX = null), 0.01f)
        // Wider than keyboard: shifts left so the end stays visible
        assertEquals(-200f, floatingCodeHorizontalOffset(textWidth = 500f, availableWidth = 300f, caretX = null), 0.01f)
        // Caret inside visible tail: keeps end visible
        assertEquals(-200f, floatingCodeHorizontalOffset(textWidth = 500f, availableWidth = 300f, caretX = 350f), 0.01f)
        // Caret moved left of visible tail: scrolls just enough to show caret
        assertEquals(-50f, floatingCodeHorizontalOffset(textWidth = 500f, availableWidth = 300f, caretX = 50f), 0.01f)
    }
}
