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
    fun resolveKeySignDrawHandlesWithAndWithoutIconFontAcrossAllDrawPaths() {
        // 1. Hints: section G & section H signs (including PUA-mapped 🌐 and →).
        val globeKey = KeySpec(
            label = "123",
            value = "",
            hint = "🌐",
            action = KeyCommand(KeyCommandTypes.KEYBOARD_MODE, "numbers"),
            longPress = KeyCommand(KeyCommandTypes.NEXT_INPUT_METHOD),
        )
        assertEquals(
            KeytaoResolvedSign(KeytaoTablerIcons.WORLD, useIconFont = true),
            KeytaoEditIcons.resolveKeySignDraw("🌐", globeKey, hasIconFont = true),
        )
        val globeHintFallback = KeytaoEditIcons.resolveKeySignDraw("🌐", globeKey, hasIconFont = false)
        assertEquals(KeytaoResolvedSign("🌐", useIconFont = false), globeHintFallback)
        assertFalse(KeytaoTablerIcons.isPrivateUseGlyph(globeHintFallback.text))

        val cutHintKey = KeySpec(label = "x", value = "x", hint = "✂", longPress = KeyCommand.edit("cut"))
        assertEquals(
            KeytaoResolvedSign(KeytaoEditIcons.GLYPH_CUT, useIconFont = true),
            KeytaoEditIcons.resolveKeySignDraw("✂", cutHintKey, hasIconFont = true),
        )
        assertEquals(
            KeytaoResolvedSign("✂", useIconFont = false),
            KeytaoEditIcons.resolveKeySignDraw("✂", cutHintKey, hasIconFont = false),
        )

        // 2. Slots: built-in lssp_3x5 / lssp_4x4 't' key has slots.topRight = "→" and swipeUp = cursorRight.
        val tSlotKey = KeySpec(
            label = "t",
            value = "t",
            action = KeyCommand.input("t"),
            swipeUp = KeyCommand.edit("cursorRight"),
            slots = KeySlots(topRight = "→"),
        )
        assertEquals(
            KeytaoResolvedSign(KeytaoTablerIcons.ARROW_RIGHT, useIconFont = true),
            KeytaoEditIcons.resolveKeySignDraw("→", tSlotKey, hasIconFont = true),
        )
        val slotFallback = KeytaoEditIcons.resolveKeySignDraw("→", tSlotKey, hasIconFont = false)
        assertEquals(KeytaoResolvedSign("→", useIconFont = false), slotFallback)
        assertFalse(KeytaoTablerIcons.isPrivateUseGlyph(slotFallback.text))

        // 3. Main text: Shift, Backspace, Enter, Mode, Edit, and allowIcon = false ("label").
        val shiftKey = KeySpec(label = "⇧", value = "", action = KeyCommand(KeyCommandTypes.SHIFT))
        assertEquals(
            KeytaoResolvedSign(KeytaoTablerIcons.ARROW_BIG_UP, useIconFont = true),
            KeytaoEditIcons.resolveKeySignDraw("⇧", shiftKey, hasIconFont = true, command = shiftKey.action),
        )
        assertEquals(
            KeytaoResolvedSign("⇧", useIconFont = false),
            KeytaoEditIcons.resolveKeySignDraw("⇧", shiftKey, hasIconFont = false, command = shiftKey.action),
        )
        val backspaceKey = KeySpec(label = "⌫", value = "", action = KeyCommand(KeyCommandTypes.BACKSPACE))
        assertEquals(
            KeytaoResolvedSign(KeytaoTablerIcons.BACKSPACE, useIconFont = true),
            KeytaoEditIcons.resolveKeySignDraw("⌫", backspaceKey, hasIconFont = true, command = backspaceKey.action),
        )
        assertEquals(
            KeytaoResolvedSign("⌫", useIconFont = false),
            KeytaoEditIcons.resolveKeySignDraw("⌫", backspaceKey, hasIconFont = false, command = backspaceKey.action),
        )
        val modeKey = KeySpec(label = "中", value = "", action = KeyCommand(KeyCommandTypes.MODE))
        assertEquals(
            KeytaoResolvedSign(KeytaoKeyboardView.MODE_ICON_CHINESE, useIconFont = true),
            KeytaoEditIcons.resolveKeySignDraw("中", modeKey, hasIconFont = true, command = modeKey.action, englishMode = false),
        )
        assertEquals(
            KeytaoResolvedSign("中", useIconFont = false),
            KeytaoEditIcons.resolveKeySignDraw("中", modeKey, hasIconFont = false, command = modeKey.action, englishMode = false),
        )
        assertEquals(
            KeytaoResolvedSign("中", useIconFont = false),
            KeytaoEditIcons.resolveKeySignDraw("中", modeKey, hasIconFont = true, command = modeKey.action, allowIcon = false, englishMode = false),
        )

        // 4. Preview: keeps the original sign and resolves ONCE at drawing (never double-resolved into tofu).
        val cursorRightCmd = tSlotKey.swipeUp!!
        val previewOriginal = KeytaoEditIcons.previewEditSignText(tSlotKey.slots?.topRight, tSlotKey, cursorRightCmd)
        assertEquals("preview must keep original sign, not PUA glyph", "→", previewOriginal)
        assertEquals(
            KeytaoResolvedSign(KeytaoTablerIcons.ARROW_RIGHT, useIconFont = true),
            KeytaoEditIcons.resolveKeySignDraw(previewOriginal!!, tSlotKey, hasIconFont = true, command = cursorRightCmd),
        )
        val previewNoFont = KeytaoEditIcons.resolveKeySignDraw(previewOriginal, tSlotKey, hasIconFont = false, command = cursorRightCmd)
        assertEquals(KeytaoResolvedSign("→", useIconFont = false), previewNoFont)
        assertFalse(KeytaoTablerIcons.isPrivateUseGlyph(previewNoFont.text))

        val cutCmd = KeyCommand.edit("cut")
        val cutPreviewOriginal = KeytaoEditIcons.previewEditSignText(cutHintKey.hint, cutHintKey, cutCmd)
        assertEquals("✂", cutPreviewOriginal)
        assertEquals(
            KeytaoResolvedSign(KeytaoEditIcons.GLYPH_CUT, useIconFont = true),
            KeytaoEditIcons.resolveKeySignDraw(cutPreviewOriginal!!, cutHintKey, hasIconFont = true, command = cutCmd),
        )
        assertEquals(
            KeytaoResolvedSign("✂", useIconFont = false),
            KeytaoEditIcons.resolveKeySignDraw(cutPreviewOriginal, cutHintKey, hasIconFont = false, command = cutCmd),
        )

        // 5. Alternatives popup: edit/system signs resolve with font and stay original sign without font.
        assertEquals(
            KeytaoResolvedSign(KeytaoTablerIcons.ARROW_RIGHT, useIconFont = true),
            KeytaoEditIcons.resolveKeySignDraw("→", tSlotKey, hasIconFont = true, command = cursorRightCmd),
        )
        assertEquals(
            KeytaoResolvedSign("→", useIconFont = false),
            KeytaoEditIcons.resolveKeySignDraw("→", tSlotKey, hasIconFont = false, command = cursorRightCmd),
        )
        assertEquals(
            KeytaoResolvedSign("剪切", useIconFont = false),
            KeytaoEditIcons.resolveKeySignDraw("剪切", cutHintKey, hasIconFont = true, command = cutCmd),
        )

        // 6. Toolbar: edit actions and general toolbar icons resolve to glyph with font, readable text without font.
        for ((action, expectedGlyph, expectedFallback) in listOf(
            Triple("selectAll", KeytaoEditIcons.GLYPH_SELECT_ALL, "全选"),
            Triple("copy", KeytaoEditIcons.GLYPH_COPY, "复制"),
            Triple("cut", KeytaoEditIcons.GLYPH_CUT, "剪切"),
            Triple("paste", KeytaoEditIcons.GLYPH_PASTE_TOOLBAR, "粘贴"),
            Triple("undo", KeytaoEditIcons.GLYPH_UNDO, "撤销"),
            Triple("redo", KeytaoEditIcons.GLYPH_REDO, "重做"),
        )) {
            val cmd = KeyCommand.edit(action)
            assertEquals(
                KeytaoResolvedSign(expectedGlyph, useIconFont = true),
                KeytaoEditIcons.resolveToolbarEditDraw(cmd, "", hasIconFont = true),
            )
            val withoutFont = KeytaoEditIcons.resolveToolbarEditDraw(cmd, "", hasIconFont = false)
            assertEquals(KeytaoResolvedSign(expectedFallback, useIconFont = false), withoutFont)
            assertFalse(KeytaoTablerIcons.isPrivateUseGlyph(withoutFont!!.text))
        }
        assertEquals(
            KeytaoResolvedSign(KeytaoTablerIcons.WORLD, useIconFont = true),
            KeytaoEditIcons.resolveToolbarSignDraw(KeytaoTablerIcons.WORLD, "切换", hasIconFont = true),
        )
        assertEquals(
            KeytaoResolvedSign("切换", useIconFont = false),
            KeytaoEditIcons.resolveToolbarSignDraw(KeytaoTablerIcons.WORLD, "切换", hasIconFont = false),
        )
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
