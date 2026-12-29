package ink.rea.keytao_app

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class KeytaoNativeThemeTest {
    @Test
    fun `theme categories group into 纯色 and 定制 and keep legacy categories in 定制`() {
        assertEquals("solid", normalizeThemeCategory("solid"))
        assertEquals("custom", normalizeThemeCategory("custom"))
        assertEquals("custom", normalizeThemeCategory("image"))
        assertEquals("custom", normalizeThemeCategory("diy"))
        assertEquals("custom", normalizeThemeCategory(""))
        assertEquals("custom", normalizeThemeCategory(null))

        val delivered = listOf(
            KeytaoThemeOption("keytao.blank", "留白", "solid", false),
            KeytaoThemeOption("keytao.peach", "蜜桃", "solid", false),
            KeytaoThemeOption("keytao.flow", "流光", "custom", true),
            KeytaoThemeOption("old.image", "旧图", "image", false),
            KeytaoThemeOption("old.diy", "旧DIY", "diy", false),
            KeytaoThemeOption("old.blank", "无类", "", false),
        )
        val sections = groupThemeOptionsBySection(delivered)
        assertEquals(listOf("纯色", "定制"), sections.map { it.first })
        assertEquals(listOf("留白", "蜜桃"), sections[0].second.map { it.name })
        assertEquals(listOf("流光", "旧图", "旧DIY", "无类"), sections[1].second.map { it.name })
    }

    @Test
    fun `bundled background ids accept 12 new presets, 3 retired presets, and custom 64-hex`() {
        val root = File("/tmp/keytao-bg-test")
        val valid = listOf(
            "ridge-day", "ridge-day-panel", "ridge-night", "ridge-night-panel",
            "sky-day", "sky-day-panel", "sky-night", "sky-night-panel",
            "leaves-day", "leaves-day-panel", "leaves-night", "leaves-night-panel",
            "ink-mist", "tidal-blue", "dune-light",
            "custom-" + "0123456789abcdef".repeat(4),
        )
        for (id in valid) {
            val file = KeyboardBackgroundImage.file(root, id)
            assertNotNull("Expected $id to be accepted", file)
            assertEquals("$id.png", file!!.name)
        }
        val invalid = listOf(
            "",
            "ridge",
            "ridge-day-extra",
            "../ridge-day",
            "custom-1234",
            "custom-" + "ABCDEF0123456789".repeat(4),
        )
        for (id in invalid) {
            assertNull("Expected $id to be rejected", KeyboardBackgroundImage.file(root, id))
        }
    }

    @Test
    fun `hard shadow sink moves key by max(1, shadowOffsetY) and shrinks shadow until gone`() {
        assertEquals(4f, hardShadowSinkDepth(shadowBlur = 0f, shadowOffsetY = 4f), 0.001f)
        assertEquals(1f, hardShadowSinkDepth(shadowBlur = 0f, shadowOffsetY = 0.5f), 0.001f)
        assertEquals(1f, hardShadowSinkDepth(shadowBlur = 4f, shadowOffsetY = 4f), 0.001f)
        assertEquals(1f, hardShadowSinkDepth(shadowBlur = 0f, shadowOffsetY = 0f), 0.001f)

        val slot = KeytaoPressSlots.Slot().apply {
            body = KeytaoPressBody.SINK
            amount = 0.5f
        }
        assertEquals(2f, slot.offsetY(shadowBlur = 0f, shadowOffsetY = 4f), 0.001f)
        assertEquals(0.5f, slot.offsetY(shadowBlur = 4f, shadowOffsetY = 4f), 0.001f)
        assertEquals(0.5f, slot.sinkAmount, 0.001f)

        val mid = hardShadowSinkGeometry(offsetX = 2f, offsetY = 4f, blur = 0f, sinkAmount = 0.5f)
        assertTrue(mid.visible)
        assertEquals(1f, mid.offsetX, 0.001f)
        assertEquals(2f, mid.offsetY, 0.001f)

        val full = hardShadowSinkGeometry(offsetX = 2f, offsetY = 4f, blur = 0f, sinkAmount = 1f)
        assertFalse(full.visible)
        assertEquals(0f, full.offsetX, 0.001f)
        assertEquals(0f, full.offsetY, 0.001f)

        val blurred = hardShadowSinkGeometry(offsetX = 0f, offsetY = 4f, blur = 6f, sinkAmount = 1f)
        assertTrue(blurred.visible)
        assertEquals(4f, blurred.offsetY, 0.001f)
    }

    @Test
    fun `hint inset moves inward for round corners and stays 5,3 up to radius 8`() {
        val sharp = keyHintInsetDp(cornerRadiusDp = 6f, keyWidthDp = 34f)
        assertEquals(5f, sharp.x, 0.001f)
        assertEquals(3f, sharp.y, 0.001f)

        val blank = keyHintInsetDp(cornerRadiusDp = 16f, keyWidthDp = 34f)
        assertEquals(8.6f, blank.x, 0.001f)
        assertEquals(4.44f, blank.y, 0.001f)

        val capsuleNarrow = keyHintInsetDp(cornerRadiusDp = 24f, keyWidthDp = 34f)
        assertEquals(9.05f, capsuleNarrow.x, 0.001f)
        assertEquals(4.62f, capsuleNarrow.y, 0.001f)

        val capsuleWide = keyHintInsetDp(cornerRadiusDp = 24f, keyWidthDp = 80f)
        assertEquals(12.2f, capsuleWide.x, 0.001f)
        assertEquals(5.88f, capsuleWide.y, 0.001f)
    }

    @Test
    fun `pressed toolbar button keeps foreground when unchanged and stays readable when distinct`() {
        val darkInk = KeytaoRgba(0x2F, 0x2A, 0x25, 255)
        val paleCream = KeytaoRgba(0xFB, 0xF4, 0xE6, 255)
        val ridgeBarBg = KeytaoRgba(0xEF, 0xE9, 0xDB, 255)
        val ridgeIdle = KeytaoRgba(0xFB, 0xF7, 0xEC, 0x59)
        val ridgeSel = KeytaoRgba(0xA9, 0x2C, 0x1D, 255)
        val ridgePrs = KeytaoRgba(0xFB, 0xF7, 0xEC, 0xCC)

        // Distinct light pressedBackground (ridge light): uses dark foreground, never pale selectedForeground.
        val ridgePressedFg = toolbarButtonForeground(
            foreground = darkInk,
            selectedForeground = paleCream,
            buttonBackground = ridgeIdle,
            activeBackground = ridgeIdle,
            selectedBackground = ridgeSel,
            pressedBackground = ridgePrs,
            barBackground = ridgeBarBg,
            pressed = true,
        )
        assertEquals(darkInk, ridgePressedFg)

        // No differing pressedBackground: keeps toolbar.foreground verbatim.
        val unchangedFg = toolbarButtonForeground(
            foreground = KeytaoRgba(0x50, 0x50, 0x50, 255),
            selectedForeground = KeytaoRgba(0xFF, 0xFF, 0xFF, 255),
            buttonBackground = ridgeIdle,
            activeBackground = ridgeIdle,
            selectedBackground = ridgeSel,
            pressedBackground = ridgeIdle,
            barBackground = ridgeBarBg,
            pressed = true,
        )
        assertEquals(KeytaoRgba(0x50, 0x50, 0x50, 255), unchangedFg)

        // macOS light: pressedBackground == selectedBackground (#1E6BFC) -> white selectedForeground.
        val macBlue = KeytaoRgba(0x1E, 0x6B, 0xFC, 255)
        val macFg = toolbarButtonForeground(
            foreground = KeytaoRgba(0x1D, 0x1D, 0x1F, 255),
            selectedForeground = KeytaoRgba(0xFF, 0xFF, 0xFF, 255),
            buttonBackground = KeytaoRgba(0, 0, 0, 0),
            activeBackground = KeytaoRgba(0, 0, 0, 0),
            selectedBackground = macBlue,
            pressedBackground = macBlue,
            barBackground = KeytaoRgba(0xEC, 0xEC, 0xEE, 255),
            pressed = true,
        )
        assertEquals(KeytaoRgba(0xFF, 0xFF, 0xFF, 255), macFg)

        // Unreadable foreground + selectedForeground over dark pressedBackground falls back to >= 4.5:1.
        val darkPrs = KeytaoRgba(0x14, 0x14, 0x18, 255)
        val rescued = toolbarButtonForeground(
            foreground = KeytaoRgba(0x20, 0x20, 0x24, 255),
            selectedForeground = KeytaoRgba(0x22, 0x22, 0x26, 255),
            buttonBackground = ridgeIdle,
            activeBackground = ridgeIdle,
            selectedBackground = ridgeSel,
            pressedBackground = darkPrs,
            barBackground = ridgeBarBg,
            pressed = true,
        )
        val surface = KeytaoColorMath.compositeOver(darkenRgba(darkPrs, 0.14f), ridgeBarBg)
        assertTrue(KeytaoColorMath.contrastRatio(rescued, surface) >= 4.5)
    }

    @Test
    fun `clampedCornerRadius caps pill radii to half the shortest edge and rejects negatives`() {
        assertEquals(20f, clampedCornerRadius(999f, widthPx = 120f, heightPx = 40f), 0.001f)
        assertEquals(15f, clampedCornerRadius(999f, widthPx = 30f, heightPx = 50f), 0.001f)
        assertEquals(12f, clampedCornerRadius(12f, widthPx = 120f, heightPx = 40f), 0.001f)
        assertEquals(0f, clampedCornerRadius(-4f, widthPx = 120f, heightPx = 40f), 0.001f)
        assertEquals(0f, clampedCornerRadius(12f, widthPx = 0f, heightPx = 40f), 0.001f)
    }

    @Test
    fun `functionPanelHeaderBackground uses pageBackground when toolbar background is transparent`() {
        val transparentToolbar = KeytaoRgba(0, 0, 0, 0)
        val skyPage = KeytaoRgba(0xB2, 0xDB, 0xFA, 255)
        assertEquals(skyPage, functionPanelHeaderBackground(transparentToolbar, skyPage))

        val solidToolbar = KeytaoRgba(0xEF, 0xE9, 0xDB, 255)
        assertEquals(solidToolbar, functionPanelHeaderBackground(solidToolbar, skyPage))
    }

    @Test
    fun `liquidGlassHighlightColors avoids dark bottom mud in light mode and harsh top glare in dark mode`() {
        val light = liquidGlassHighlightColors(isDark = false)
        assertEquals(2, light.size)
        assertEquals(0xFFFFFF, light[0] and 0xFFFFFF)
        assertTrue((light[0] ushr 24) in 0x20..0x40)
        assertEquals(0, light[1] ushr 24)

        val dark = liquidGlassHighlightColors(isDark = true)
        assertEquals(2, dark.size)
        assertEquals(0xFFFFFF, dark[0] and 0xFFFFFF)
        assertTrue((dark[0] ushr 24) in 0x10..0x24)
        assertEquals(0, dark[1] ushr 24)
    }

    @Test
    fun `fallbackBubbleFillColor makes translucent pressedBackground opaque over backdrop`() {
        val liquidPressed = KeytaoRgba(164, 194, 246, 212)
        val backdrop = KeytaoRgba(236, 241, 251, 255)
        val resolved = fallbackBubbleFillColor(liquidPressed, backdrop)
        assertEquals(255, resolved.alpha)
        assertEquals(KeytaoColorMath.compositeOver(liquidPressed, backdrop), resolved)

        val opaquePressed = KeytaoRgba(0xC2, 0x48, 0x15, 255)
        assertEquals(opaquePressed, fallbackBubbleFillColor(opaquePressed, backdrop))
    }

    @Test
    fun `shouldDrawCandidateSeparator suppresses trailing divider when next item is clipped off-screen`() {
        assertTrue(shouldDrawCandidateSeparator(nextLeft = 320f, viewportRight = 400f, minVisibleWidth = 6f))
        assertFalse(shouldDrawCandidateSeparator(nextLeft = 396f, viewportRight = 400f, minVisibleWidth = 6f))
        assertFalse(shouldDrawCandidateSeparator(nextLeft = 404f, viewportRight = 400f, minVisibleWidth = 6f))
    }
}
