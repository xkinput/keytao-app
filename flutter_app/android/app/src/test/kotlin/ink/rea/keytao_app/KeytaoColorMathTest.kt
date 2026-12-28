package ink.rea.keytao_app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class KeytaoColorMathTest {
    @Test
    fun `preset accents survive a hex to hsv round trip`() {
        for (hex in listOf("#3B73D9", "#0F9F8F", "#D87A32", "#8B5CF6", "#FFFFFF", "#000000")) {
            val hsv = requireNotNull(KeytaoColorMath.hexToHsv(hex)) { hex }
            assertEquals(hex, KeytaoColorMath.hsvToHex(hsv.hue, hsv.saturation, hsv.value))
        }
    }

    @Test
    fun `lowercase hex round trips to the canonical uppercase form`() {
        val hsv = requireNotNull(KeytaoColorMath.hexToHsv("#3b73d9"))
        assertEquals("#3B73D9", KeytaoColorMath.hsvToHex(hsv.hue, hsv.saturation, hsv.value))
    }

    @Test
    fun `hue wraps into 0 until 360`() {
        assertEquals(0f, KeytaoColorMath.normalizeHue(360f), 0.0001f)
        assertEquals(350f, KeytaoColorMath.normalizeHue(-10f), 0.0001f)
        assertEquals(10f, KeytaoColorMath.normalizeHue(730f), 0.0001f)
        assertEquals(
            KeytaoColorMath.hsvToHex(0f, 1f, 1f),
            KeytaoColorMath.hsvToHex(360f, 1f, 1f),
        )
    }

    @Test
    fun `zero saturation is grey and zero value is black at any hue`() {
        assertEquals("#808080", KeytaoColorMath.hsvToHex(210f, 0f, 0.5019608f))
        assertEquals("#000000", KeytaoColorMath.hsvToHex(210f, 1f, 0f))
        val grey = KeytaoColorMath.rgbToHsv(128, 128, 128)
        assertEquals(0f, grey.hue, 0.0001f)
        assertEquals(0f, grey.saturation, 0.0001f)
        val black = KeytaoColorMath.rgbToHsv(0, 0, 0)
        assertEquals(0f, black.saturation, 0.0001f)
        assertEquals(0f, black.value, 0.0001f)
    }

    @Test
    fun `hue positions match the primaries`() {
        assertEquals("#FF0000", KeytaoColorMath.hsvToHex(0f, 1f, 1f))
        assertEquals("#00FF00", KeytaoColorMath.hsvToHex(120f, 1f, 1f))
        assertEquals("#0000FF", KeytaoColorMath.hsvToHex(240f, 1f, 1f))
        assertEquals(240f, KeytaoColorMath.rgbToHsv(0, 0, 255).hue, 0.0001f)
    }

    @Test
    fun `malformed hex is rejected`() {
        assertNull(KeytaoColorMath.hexToHsv("#12345"))
        assertNull(KeytaoColorMath.hexToHsv("#GGGGGG"))
        assertNull(KeytaoColorMath.hexToHsv("custom"))
        assertNull(KeytaoColorMath.hexToHsv("+12345"))
    }

    @Test
    fun `readableForeground and readableAccent prevent light-on-light and dark-on-dark conflicts`() {
        val white = KeytaoRgba(255, 255, 255)
        val black = KeytaoRgba(12, 14, 18)
        val softLightPill = KeytaoRgba(230, 234, 238)
        val softDarkPill = KeytaoRgba(54, 63, 70)
        val sakuraPill = KeytaoRgba(201, 72, 111)
        val terminalPill = KeytaoRgba(51, 255, 102)

        val fixedOnLight = KeytaoColorMath.readableForeground(white, softLightPill)
        assertTrue(KeytaoColorMath.contrastRatio(fixedOnLight, softLightPill) >= 4.5)

        val fixedOnDark = KeytaoColorMath.readableForeground(black, softDarkPill)
        assertTrue(KeytaoColorMath.contrastRatio(fixedOnDark, softDarkPill) >= 4.5)

        assertEquals(white, KeytaoColorMath.readableForeground(white, sakuraPill))
        assertEquals(black, KeytaoColorMath.readableForeground(black, terminalPill))

        val accentOnLight = KeytaoColorMath.readableAccent(listOf(white, sakuraPill), softLightPill, black)
        assertEquals(sakuraPill, accentOnLight)
        assertTrue(KeytaoColorMath.contrastRatio(accentOnLight, softLightPill) >= 3.0)

        val accentOnDark = KeytaoColorMath.readableAccent(listOf(black, terminalPill), softDarkPill, white)
        assertEquals(terminalPill, accentOnDark)
    }

    @Test
    fun `panel typography stays unified and gently bounded across candidate font scales`() {
        val primaryDefault = KeytaoPanelTypography.primarySizeSp(1.0f, 1.0f)
        val secondaryDefault = KeytaoPanelTypography.secondarySizeSp(1.0f, 1.0f)
        val primarySmall = KeytaoPanelTypography.primarySizeSp(0.8f, 1.0f)
        val primaryLarge = KeytaoPanelTypography.primarySizeSp(1.4f, 1.0f)
        val primaryExtreme = KeytaoPanelTypography.primarySizeSp(2.0f, 1.5f)

        assertEquals(14.0f, primaryDefault, 0.001f)
        assertEquals(12.0f, secondaryDefault, 0.001f)
        assertTrue(primarySmall < primaryDefault && primarySmall >= 12.5f)
        assertTrue(primaryLarge > primaryDefault && primaryLarge <= 16.0f)
        assertTrue(primaryExtreme <= 16.0f)
    }

    @Test
    fun `navigation bar requests dark icons on light keyboard backgrounds and light icons on dark`() {
        val lightBlue = KeytaoRgba(0xC9, 0xD4, 0xEE)
        val darkPanel = KeytaoRgba(0x1C, 0x1C, 0x21)
        val translucentLight = KeytaoRgba(0xFF, 0xFF, 0xFF, 0x94)
        val translucentDark = KeytaoRgba(0x1C, 0x22, 0x2A, 0x61)

        assertTrue(KeytaoColorMath.isLightNavigationBarBackground(lightBlue, null, isDark = false))
        assertTrue(KeytaoColorMath.isLightNavigationBarBackground(darkPanel, lightBlue, isDark = false))
        assertTrue(KeytaoColorMath.isLightNavigationBarBackground(translucentLight, null, isDark = false))
        assertEquals(false, KeytaoColorMath.isLightNavigationBarBackground(darkPanel, null, isDark = true))
        assertEquals(false, KeytaoColorMath.isLightNavigationBarBackground(lightBlue, darkPanel, isDark = true))
        assertEquals(false, KeytaoColorMath.isLightNavigationBarBackground(translucentDark, null, isDark = true))
    }
}
