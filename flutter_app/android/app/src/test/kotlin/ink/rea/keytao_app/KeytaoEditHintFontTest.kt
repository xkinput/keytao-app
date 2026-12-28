package ink.rea.keytao_app

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder

class KeytaoEditHintFontTest {
    @Test
    fun editHintsUseIconFontWhileOtherHintsDoNot() {
        for (hint in listOf("☑", "✂", "❐", "▣")) {
            assertTrue("edit hint $hint should use icon font", KeytaoKeyboardView.usesIconFontForKeyHint(hint))
        }
        for (hint in listOf("#", "1", "@", "全选", "", null)) {
            assertFalse("plain hint $hint should not use icon font", KeytaoKeyboardView.usesIconFontForKeyHint(hint))
        }
    }

    @Test
    fun bundledIconFontMapsAllEditHintCodepoints() {
        val fontFile = File("src/main/res/font/keytao_icons.ttf")
        assertTrue("bundled keytao_icons.ttf exists", fontFile.isFile)
        val mapped = parseUnicodeCmapCodepoints(fontFile.readBytes())
        for (cp in intArrayOf(0x2611, 0x2702, 0x2750, 0x25A3)) {
            assertTrue(
                "keytao_icons.ttf should map U+${cp.toString(16).uppercase()}",
                cp in mapped,
            )
        }
        assertFalse("keytao_icons.ttf should not map '#' (U+0023)", 0x0023 in mapped)
    }

    private fun parseUnicodeCmapCodepoints(ttf: ByteArray): Set<Int> {
        val buf = ByteBuffer.wrap(ttf).order(ByteOrder.BIG_ENDIAN)
        val numTables = buf.getShort(4).toInt() and 0xFFFF
        var cmapOffset = -1
        for (i in 0 until numTables) {
            val rec = 12 + i * 16
            val tag = String(ttf, rec, 4, Charsets.US_ASCII)
            if (tag == "cmap") {
                cmapOffset = buf.getInt(rec + 8)
                break
            }
        }
        require(cmapOffset >= 0) { "cmap table missing" }
        val numSubtables = buf.getShort(cmapOffset + 2).toInt() and 0xFFFF
        val result = HashSet<Int>()
        for (i in 0 until numSubtables) {
            val rec = cmapOffset + 4 + i * 8
            val platformId = buf.getShort(rec).toInt() and 0xFFFF
            val encodingId = buf.getShort(rec + 2).toInt() and 0xFFFF
            val subOffset = cmapOffset + buf.getInt(rec + 4)
            val isUnicode = platformId == 0 || (platformId == 3 && (encodingId == 1 || encodingId == 10))
            if (!isUnicode) continue
            val format = buf.getShort(subOffset).toInt() and 0xFFFF
            if (format == 4) {
                val segCount = (buf.getShort(subOffset + 6).toInt() and 0xFFFF) / 2
                val endCodesPos = subOffset + 14
                val startCodesPos = endCodesPos + segCount * 2 + 2
                val idDeltaPos = startCodesPos + segCount * 2
                val idRangeOffsetPos = idDeltaPos + segCount * 2
                for (s in 0 until segCount) {
                    val end = buf.getShort(endCodesPos + s * 2).toInt() and 0xFFFF
                    val start = buf.getShort(startCodesPos + s * 2).toInt() and 0xFFFF
                    if (start == 0xFFFF && end == 0xFFFF) break
                    val delta = buf.getShort(idDeltaPos + s * 2).toInt()
                    val rangeOffset = buf.getShort(idRangeOffsetPos + s * 2).toInt() and 0xFFFF
                    for (cp in start..end) {
                        val glyph = if (rangeOffset == 0) {
                            (cp + delta) and 0xFFFF
                        } else {
                            val addr = idRangeOffsetPos + s * 2 + rangeOffset + (cp - start) * 2
                            val g = buf.getShort(addr).toInt() and 0xFFFF
                            if (g == 0) 0 else (g + delta) and 0xFFFF
                        }
                        if (glyph != 0) result.add(cp)
                    }
                }
            }
        }
        return result
    }
}
