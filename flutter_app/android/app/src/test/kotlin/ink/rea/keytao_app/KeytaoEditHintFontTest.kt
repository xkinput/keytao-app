package ink.rea.keytao_app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder

class KeytaoEditHintFontTest {
    @Test
    fun editHintsUseIconFontIncludingVariationSelectorsAndScissorsLookalikes() {
        val editKey = KeySpec(label = "x", value = "x", longPress = KeyCommand.edit("cut"))
        for ((raw, expected) in listOf(
            "☑" to "\u2611",
            "☑\ufe0f" to "\u2611",
            "☑\ufe0e" to "\u2611",
            "❐" to "\u2750",
            "❐\ufe0f" to "\u2750",
            "✂" to "\u2702",
            "✂\ufe0f" to "\u2702",
            "✂\ufe0e" to "\u2702",
            "✁" to "\u2702",
            "✄" to "\u2702",
            "▣" to "\u25a3",
            "▣\ufe0f" to "\u25a3",
        )) {
            assertTrue("edit hint $raw should use icon font", KeytaoKeyboardView.usesIconFontForKeyHint(raw))
            assertEquals(expected, KeytaoEditIcons.resolveHintGlyph(raw, editKey))
            assertEquals(expected, KeytaoEditIcons.resolveSlotGlyph(raw, editKey))
        }
        for (hint in listOf("#", "1", "@", "全选", "复制", "剪切", "粘贴", "", null)) {
            assertFalse("plain hint $hint should not use icon font", KeytaoKeyboardView.usesIconFontForKeyHint(hint))
            assertNull(KeytaoEditIcons.resolveHintGlyph(hint, editKey))
        }
    }

    @Test
    fun nonEditKeysAndEmojiOrSymbolEntriesStayInSystemFont() {
        val emojiCut = KeySpec(label = "✂️", value = "✂️", action = KeyCommand.directInput("✂️"))
        val symbolCheck = KeySpec(label = "☑", value = "☑", action = KeyCommand.directInput("☑"))
        val symbolCopy = KeySpec(label = "❐", value = "❐", action = KeyCommand.directInput("❐"))

        assertNull(KeytaoEditIcons.resolveHintGlyph("✂️", emojiCut))
        assertNull(KeytaoEditIcons.resolveLabelGlyph("✂️", emojiCut.action))
        assertNull(KeytaoEditIcons.resolvePreviewGlyph("✂️", emojiCut.action))
        assertNull(KeytaoEditIcons.resolveAlternateGlyph("✂️", emojiCut.action))
        assertNull(KeytaoEditIcons.resolvePressFxGlyph("✂️", emojiCut.action))
        assertNull(KeytaoEditIcons.resolveLabelGlyph("☑", symbolCheck.action))
        assertNull(KeytaoEditIcons.resolveLabelGlyph("❐", symbolCopy.action))
    }

    @Test
    fun amend10TypedSignsStayTextAndCustomShiftBackspaceLabelsStayText() {
        // Key 'x' with long press cut and hint ✂ -> icon.
        val cutKey = KeySpec(
            label = "x",
            value = "x",
            hint = "✂",
            action = KeyCommand.input("x"),
            longPress = KeyCommand.edit("cut"),
        )
        assertEquals("\u2702", KeytaoEditIcons.resolveHintGlyph("✂", cutKey))

        // Hint ✂ when a swipe types ✂ (even on a key with edit long press) -> TEXT.
        val cutKeyTypingScissors = cutKey.copy(swipeUp = KeyCommand.input("✂"))
        assertNull(KeytaoEditIcons.resolveHintGlyph("✂", cutKeyTypingScissors))
        assertNull(KeytaoEditIcons.resolveHintGlyph("✂\ufe0f", cutKeyTypingScissors))
        assertNull(KeytaoEditIcons.resolveKeySignGlyph("✂", cutKeyTypingScissors))

        // Hint × or → typed by a swipe on a key with an edit long press -> TEXT.
        val timesSwipeKey = KeySpec(
            label = "a",
            value = "a",
            hint = "×",
            action = KeyCommand.input("a"),
            longPress = KeyCommand.edit("selectAll"),
            swipeUp = KeyCommand.input("×"),
        )
        assertNull(KeytaoEditIcons.resolveKeySignGlyph("×", timesSwipeKey))

        val arrowSwipeKey = KeySpec(
            label = "c",
            value = "c",
            hint = "→",
            action = KeyCommand.input("c"),
            longPress = KeyCommand.edit("copy"),
            swipeDown = KeyCommand.directInput("→"),
        )
        assertNull(KeytaoEditIcons.resolveKeySignGlyph("→", arrowSwipeKey))

        // Hint 🌐 on a key with nextInputMethod -> icon.
        val globeKey = KeySpec(
            label = "123",
            value = "",
            hint = "🌐",
            action = KeyCommand(KeyCommandTypes.KEYBOARD_MODE, "numbers"),
            longPress = KeyCommand(KeyCommandTypes.NEXT_INPUT_METHOD),
        )
        assertEquals(KeytaoTablerIcons.WORLD, KeytaoEditIcons.resolveKeySignGlyph("🌐", globeKey))

        // Custom text label on SHIFT or BACKSPACE stays text; only system signs ⇧ ⇪ ⌫ become icons.
        val customShiftKey = KeySpec(label = "大写", value = "", action = KeyCommand(KeyCommandTypes.SHIFT))
        val customBackspaceKey = KeySpec(label = "清空", value = "", action = KeyCommand(KeyCommandTypes.BACKSPACE))
        assertNull(KeytaoEditIcons.resolveKeySignGlyph("大写", customShiftKey, customShiftKey.action))
        assertNull(KeytaoEditIcons.resolveKeySignGlyph("清空", customBackspaceKey, customBackspaceKey.action))
        assertNull(
            KeytaoTablerIcons.resolveKeyIconGlyph(
                label = "大写",
                command = KeyCommand(KeyCommandTypes.SHIFT),
                filled = false,
                shiftLocked = false,
                enterIcon = false,
            ),
        )
        assertNull(
            KeytaoTablerIcons.resolveKeyIconGlyph(
                label = "清空",
                command = KeyCommand(KeyCommandTypes.BACKSPACE),
                filled = false,
                shiftLocked = false,
                enterIcon = false,
            ),
        )
        assertEquals(
            KeytaoTablerIcons.ARROW_BIG_UP,
            KeytaoTablerIcons.resolveKeyIconGlyph("⇧", KeyCommand(KeyCommandTypes.SHIFT), filled = false, shiftLocked = false, enterIcon = false),
        )
        assertEquals(
            KeytaoTablerIcons.ARROW_BIG_UP_LINES,
            KeytaoTablerIcons.resolveKeyIconGlyph("⇪", KeyCommand(KeyCommandTypes.SHIFT), filled = false, shiftLocked = true, enterIcon = false),
        )
        assertEquals(
            KeytaoTablerIcons.BACKSPACE,
            KeytaoTablerIcons.resolveKeyIconGlyph("⌫", KeyCommand(KeyCommandTypes.BACKSPACE), filled = false, shiftLocked = false, enterIcon = false),
        )
    }

    @Test
    fun allDrawPathsResolveEditIconsAndKeepWordsAsText() {
        val cutCmd = KeyCommand.edit("cut")
        val copyCmd = KeyCommand.edit("copy")
        val selectAllCmd = KeyCommand.edit("selectAll")
        val pasteCmd = KeyCommand.edit("paste")

        assertEquals("\u2702", KeytaoEditIcons.resolveLabelGlyph("✂\ufe0f", cutCmd))
        assertEquals("\u2702", KeytaoEditIcons.resolvePreviewGlyph("✂\ufe0f", cutCmd))
        assertEquals("\u2702", KeytaoEditIcons.resolveAlternateGlyph("✄", cutCmd))
        assertEquals("\u2702", KeytaoEditIcons.resolvePressFxGlyph("✂\ufe0f", cutCmd))
        assertEquals("\u2750", KeytaoEditIcons.resolvePreviewGlyph("❐", copyCmd))
        assertEquals("\u2611", KeytaoEditIcons.resolveAlternateGlyph("☑\ufe0f", selectAllCmd))
        assertEquals("\u25a3", KeytaoEditIcons.resolveLabelGlyph("▣", pasteCmd))

        // Rule 4: words stay words in popups and edit layer keys.
        assertNull(KeytaoEditIcons.resolveAlternateGlyph("全选", selectAllCmd))
        assertNull(KeytaoEditIcons.resolveAlternateGlyph("复制", copyCmd))
        assertNull(KeytaoEditIcons.resolveAlternateGlyph("剪切", cutCmd))
        assertNull(KeytaoEditIcons.resolveAlternateGlyph("粘贴", pasteCmd))
        assertNull(KeytaoEditIcons.resolveLabelGlyph("全选", selectAllCmd))
    }

    @Test
    fun toolbarEditActionsUseIconsUnlessButtonHasOwnLabel() {
        assertEquals(KeytaoToolbarEditIcon.SELECT_ALL, KeytaoEditIcons.toolbarIconForEditCommand(KeyCommand.edit("selectAll"), ""))
        assertEquals(KeytaoToolbarEditIcon.SELECT_ALL, KeytaoEditIcons.toolbarIconForEditCommand(KeyCommand.edit("selectAll"), "全选"))
        assertEquals(KeytaoToolbarEditIcon.COPY, KeytaoEditIcons.toolbarIconForEditCommand(KeyCommand.edit("copy"), "复制"))
        assertEquals(KeytaoToolbarEditIcon.CUT, KeytaoEditIcons.toolbarIconForEditCommand(KeyCommand.edit("cut"), "剪切"))
        assertEquals(KeytaoToolbarEditIcon.PASTE, KeytaoEditIcons.toolbarIconForEditCommand(KeyCommand.edit("paste"), "粘贴"))
        assertEquals(KeytaoToolbarEditIcon.UNDO, KeytaoEditIcons.toolbarIconForEditCommand(KeyCommand.edit("undo"), "撤销"))
        assertEquals(KeytaoToolbarEditIcon.REDO, KeytaoEditIcons.toolbarIconForEditCommand(KeyCommand.edit("redo"), "重做"))

        // Paste in toolbar uses clipboard-text (U+F089), distinct from clipboard panel (U+EA6F).
        assertEquals("\uf089", KeytaoToolbarEditIcon.PASTE.glyph)
        assertEquals("\ueb77", KeytaoToolbarEditIcon.UNDO.glyph)
        assertEquals("\ueb78", KeytaoToolbarEditIcon.REDO.glyph)

        // Custom user labels stay text, and other edit actions keep their words.
        assertNull(KeytaoEditIcons.toolbarIconForEditCommand(KeyCommand.edit("paste"), "粘"))
        assertNull(KeytaoEditIcons.toolbarIconForEditCommand(KeyCommand.edit("undo"), "撤"))
        assertNull(KeytaoEditIcons.toolbarIconForEditCommand(KeyCommand.edit("forwardDelete"), "向后删"))
        assertNull(KeytaoEditIcons.toolbarIconForEditCommand(KeyCommand.edit("lineStart"), "行首"))
    }

    @Test
    fun bundledIconFontMapsAllEditAndToolbarGlyphCodepoints() {
        val fontFile = File("src/main/res/font/keytao_icons.ttf")
        assertTrue("bundled keytao_icons.ttf exists", fontFile.isFile)
        val mapped = parseUnicodeCmapCodepoints(fontFile.readBytes())
        for (cp in intArrayOf(0x2611, 0x2702, 0x2750, 0x25A3, 0xF089, 0xEB77, 0xEB78)) {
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
