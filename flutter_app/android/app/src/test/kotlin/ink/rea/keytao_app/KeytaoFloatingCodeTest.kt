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
            // 留白 dark
            ThemeSample(
                "blank-dark", true,
                KeytaoRgba(0x11, 0x11, 0x10), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0),
                KeytaoRgba(0x9A, 0x98, 0x90), KeytaoRgba(0xF1, 0xF0, 0xEC), KeytaoRgba(0xF1, 0xF0, 0xEC),
                KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0),
            ),
            // 远山 light
            ThemeSample(
                "ridge-light", false,
                KeytaoRgba(0xEF, 0xE9, 0xDB), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0),
                KeytaoRgba(0x2C, 0x26, 0x20), KeytaoRgba(0x2C, 0x26, 0x20), KeytaoRgba(0x2C, 0x26, 0x20),
                KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0x4A, 0x46, 0x40, 0x3D),
            ),
            // 晴空 dark
            ThemeSample(
                "sky-dark", true,
                KeytaoRgba(0x1E, 0x1A, 0x4A), KeytaoRgba(0x0D, 0x0B, 0x24, 0x70), KeytaoRgba(0, 0, 0, 0),
                KeytaoRgba(0xED, 0xE8, 0xFF), KeytaoRgba(0xED, 0xE8, 0xFF), KeytaoRgba(0xED, 0xE8, 0xFF),
                KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0xC9, 0xB6, 0xFF, 0x40),
            ),
            // 流光 dark
            ThemeSample(
                "flow-dark", true,
                KeytaoRgba(0x1D, 0x13, 0x3F), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0),
                KeytaoRgba(0xC6, 0xC2, 0xEA), KeytaoRgba(0xF5, 0xF3, 0xFF), KeytaoRgba(0xF5, 0xF3, 0xFF),
                KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0xFF, 0xFF, 0xFF, 0x1F),
            ),
            // 液态玻璃 light
            ThemeSample(
                "liquid-glass-light", false,
                KeytaoRgba(0xDB, 0xE6, 0xF8, 0x8C), KeytaoRgba(0xF4, 0xF7, 0xFF, 0xCF), KeytaoRgba(0, 0, 0, 0),
                KeytaoRgba(0x34, 0x47, 0x66), KeytaoRgba(0x18, 0x26, 0x3D), KeytaoRgba(0x17, 0x26, 0x3F),
                KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0xFF, 0xFF, 0xFF, 0xC7),
            ),
            // Material You dark
            ThemeSample(
                "material-you-dark", true,
                KeytaoRgba(0x1A, 0x1B, 0x20), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0),
                KeytaoRgba(0xE2, 0xE2, 0xE9), KeytaoRgba(0xE2, 0xE2, 0xE9), KeytaoRgba(0xE2, 0xE2, 0xE9),
                KeytaoRgba(0xB0, 0xC6, 0xFF, 0x3E), KeytaoRgba(0x44, 0x46, 0x4F),
            ),
            // 叶影 light & dark
            ThemeSample(
                "leaves-light", false,
                KeytaoRgba(0xF1, 0xEA, 0xDB), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0),
                KeytaoRgba(0x2F, 0x3B, 0x25), KeytaoRgba(0x2F, 0x3B, 0x25), KeytaoRgba(0x2F, 0x3B, 0x25),
                KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0),
            ),
            ThemeSample(
                "leaves-dark", true,
                KeytaoRgba(0x0F, 0x26, 0x20), KeytaoRgba(0x0A, 0x13, 0x0C, 0x70), KeytaoRgba(0, 0, 0, 0),
                KeytaoRgba(0xE0, 0xF2, 0xE5), KeytaoRgba(0xE0, 0xF2, 0xE5), KeytaoRgba(0xE0, 0xF2, 0xE5),
                KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0),
            ),
            // 蜜桃 light & dark
            ThemeSample(
                "peach-light", false,
                KeytaoRgba(0xFF, 0xD9, 0xD4), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0),
                KeytaoRgba(0x8A, 0x3B, 0x46), KeytaoRgba(0x4A, 0x1D, 0x24), KeytaoRgba(0x4A, 0x1D, 0x24),
                KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0),
            ),
            ThemeSample(
                "peach-dark", true,
                KeytaoRgba(0x23, 0x11, 0x18), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0),
                KeytaoRgba(0xE3, 0xA6, 0xAF), KeytaoRgba(0xFD, 0xEB, 0xEE), KeytaoRgba(0xFD, 0xEB, 0xEE),
                KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0),
            ),
            // 键帽 light & dark
            ThemeSample(
                "keycap-light", false,
                KeytaoRgba(0xC8, 0xC0, 0xAD), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0),
                KeytaoRgba(0x45, 0x41, 0x38), KeytaoRgba(0x23, 0x20, 0x1B), KeytaoRgba(0x23, 0x20, 0x1B),
                KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0),
            ),
            ThemeSample(
                "keycap-dark", true,
                KeytaoRgba(0x17, 0x19, 0x1D), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0),
                KeytaoRgba(0xC9, 0xC4, 0xB6), KeytaoRgba(0xEC, 0xE8, 0xDC), KeytaoRgba(0xEC, 0xE8, 0xDC),
                KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0),
            ),
            // 荧光 light & dark
            ThemeSample(
                "phosphor-light", false,
                KeytaoRgba(0xB9, 0xC6, 0x92), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0),
                KeytaoRgba(0x3F, 0x4E, 0x25), KeytaoRgba(0x24, 0x2F, 0x13), KeytaoRgba(0x24, 0x2F, 0x13),
                KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0x33, 0x43, 0x1F, 0x80),
            ),
            ThemeSample(
                "phosphor-dark", true,
                KeytaoRgba(0x05, 0x0E, 0x0A), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0),
                KeytaoRgba(0x43, 0xBD, 0x80), KeytaoRgba(0x43, 0xBD, 0x80), KeytaoRgba(0x43, 0xBD, 0x80),
                KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0x2F, 0xE3, 0x8A, 0x59),
            ),
            // macOS light & dark
            ThemeSample(
                "macos-light", false,
                KeytaoRgba(0xEE, 0xEE, 0xEE), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0),
                KeytaoRgba(0x26, 0x26, 0x26), KeytaoRgba(0x26, 0x26, 0x26), KeytaoRgba(0x00, 0x00, 0x00),
                KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0),
            ),
            ThemeSample(
                "macos-dark", true,
                KeytaoRgba(0x30, 0x30, 0x30), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0),
                KeytaoRgba(0xDF, 0xDF, 0xDF), KeytaoRgba(0xDF, 0xDF, 0xDF), KeytaoRgba(0xFF, 0xFF, 0xFF),
                KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0),
            ),
            // Windows 11 light & dark
            ThemeSample(
                "windows-light", false,
                KeytaoRgba(0xF3, 0xF3, 0xF3), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0),
                KeytaoRgba(0x1A, 0x1A, 0x1A), KeytaoRgba(0x1A, 0x1A, 0x1A), KeytaoRgba(0x1B, 0x1B, 0x1B),
                KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0x00, 0x00, 0x00, 0x0F),
            ),
            ThemeSample(
                "windows-dark", true,
                KeytaoRgba(0x20, 0x20, 0x20), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0),
                KeytaoRgba(0xFF, 0xFF, 0xFF), KeytaoRgba(0xFF, 0xFF, 0xFF), KeytaoRgba(0xFF, 0xFF, 0xFF),
                KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0xFF, 0xFF, 0xFF, 0x12),
            ),
            // GNOME light & dark
            ThemeSample(
                "gnome-light", false,
                KeytaoRgba(0xEB, 0xEB, 0xED), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0),
                KeytaoRgba(0x22, 0x22, 0x26), KeytaoRgba(0x22, 0x22, 0x26), KeytaoRgba(0x22, 0x22, 0x26),
                KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0),
            ),
            ThemeSample(
                "gnome-dark", true,
                KeytaoRgba(0x2E, 0x2E, 0x33), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0),
                KeytaoRgba(0xFF, 0xFF, 0xFF), KeytaoRgba(0xFF, 0xFF, 0xFF), KeytaoRgba(0xFF, 0xFF, 0xFF),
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
        // Zero anchor leaves no room above the anchor, so no bounds are returned
        assertNull(floatingCodeBounds(true, 0, 0, 1080, null, 120, 78))
        assertNull(floatingCodeBounds(true, 0, 40, 1080, aiBarTop = 0, measuredWidth = 120, height = 78))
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
