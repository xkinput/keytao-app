package ink.rea.keytao_app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class KeytaoQuickAddCardTest {
    @Test
    fun `action table routes every keyboard word request without launching an Activity`() {
        // Empty action (toolbar 加词 / add-word page) -> OpenAddCard
        assertEquals(
            WordCardActionPlan.OpenAddCard("keytao", "keytao", "", ""),
            resolveWordCardAction(emptyMap<String, Any>(), fallbackPackageKey = "keytao", fallbackSchemaId = "keytao"),
        )
        // ozz / add_user_word -> OpenAddCard preserving prefilled word and lowercased code
        assertEquals(
            WordCardActionPlan.OpenAddCard("keytao", "keytao", "高铁站", "gtz"),
            resolveWordCardAction(
                mapOf("action" to "add_user_word", "word" to " 高铁站 ", "code" to "GTZ"),
                fallbackPackageKey = "keytao",
                fallbackSchemaId = "keytao",
            ),
        )
        // insert_code_word -> OpenAddCard with empty word and prefilled code
        assertEquals(
            WordCardActionPlan.OpenAddCard("builtin/keytao", "keytao-dz", "", "abc"),
            resolveWordCardAction(
                mapOf(
                    "action" to "insert_code_word",
                    "packageKey" to "builtin/keytao",
                    "schema" to "keytao-dz",
                    "word" to "忽略原词",
                    "code" to "ABC",
                ),
                fallbackPackageKey = "keytao",
                fallbackSchemaId = "keytao",
            ),
        )
        // edit_code_order -> OpenEditCard prefilled with word and code
        assertEquals(
            WordCardActionPlan.OpenEditCard("keytao", "keytao", "高铁站", "gtz"),
            resolveWordCardAction(
                mapOf("action" to "edit_code_order", "packageKey" to "keytao", "schema" to "keytao", "word" to "高铁站", "code" to "GTZ"),
                fallbackPackageKey = "other",
                fallbackSchemaId = "other",
            ),
        )
        // pin_candidate -> ImmediatePin (no form)
        assertEquals(
            WordCardActionPlan.ImmediatePin("keytao", "keytao", "时间", "sj"),
            resolveWordCardAction(
                mapOf("action" to "pin_candidate", "word" to "时间", "code" to "sj"),
                fallbackPackageKey = "keytao",
                fallbackSchemaId = "keytao",
            ),
        )
        // hide_candidate -> ImmediateHide (no form)
        assertEquals(
            WordCardActionPlan.ImmediateHide("keytao", "keytao", "世间", "sj"),
            resolveWordCardAction(
                mapOf("action" to "hide_candidate", "word" to "世间", "code" to "sj"),
                fallbackPackageKey = "keytao",
                fallbackSchemaId = "keytao",
            ),
        )
        // Unknown action -> Unsupported (never falls back to an Activity)
        assertEquals(
            WordCardActionPlan.Unsupported("bogus_action"),
            resolveWordCardAction(
                mapOf("action" to "bogus_action"),
                fallbackPackageKey = "keytao",
                fallbackSchemaId = "keytao",
            ),
        )
    }

    @Test
    fun `placement avoids cursor line when room exists and stays put when room is tight`() {
        val windowH = 2400
        val keyboardTop = 1600
        val keyboardH = 800
        val cardH = 150
        val margin = 18
        val safeTop = 80

        // 1. No cursor line info -> directly above keyboard
        val base = resolveQuickAddCardPlacement(
            windowHeight = windowH,
            safeTopInset = safeTop,
            anchorTopInWindow = keyboardTop,
            anchorHeight = keyboardH,
            cardHeight = cardH,
            marginPx = margin,
        )
        assertFalse(base.movedAboveCursorLine)
        assertEquals(1582, base.cardBottom)
        assertEquals(1432, base.cardTop)
        assertEquals(818, base.yOffsetFromBottom)

        // 2. Cursor line sits right above keyboard (1470..1540) -> card would cover it -> moves above line!
        val moved = resolveQuickAddCardPlacement(
            windowHeight = windowH,
            safeTopInset = safeTop,
            anchorTopInWindow = keyboardTop,
            anchorHeight = keyboardH,
            cardHeight = cardH,
            marginPx = margin,
            cursorLineTop = 1470,
            cursorLineBottom = 1540,
        )
        assertTrue(moved.movedAboveCursorLine)
        assertEquals(1452, moved.cardBottom)
        assertEquals(1302, moved.cardTop)
        assertTrue("Card must sit completely above cursor line", moved.cardBottom <= 1470 - margin)

        // 3. Landscape / split screen: cursor line near top (120..180), card height 150 cannot fit above safeTop 80 -> stays!
        val split = resolveQuickAddCardPlacement(
            windowHeight = 700,
            safeTopInset = 80,
            anchorTopInWindow = 320,
            anchorHeight = 380,
            cardHeight = 150,
            marginPx = 16,
            cursorLineTop = 180,
            cursorLineBottom = 240,
        )
        assertFalse("Should stay at default when no room above cursor line", split.movedAboveCursorLine)
        assertEquals(304, split.cardBottom)
        assertEquals(154, split.cardTop)

        // 4. Floating code bubble visible at y=1522..1600 -> card sits strictly above bubble (never overlaps!)
        val withBubble = resolveQuickAddCardPlacement(
            windowHeight = windowH,
            safeTopInset = safeTop,
            anchorTopInWindow = keyboardTop,
            anchorHeight = keyboardH,
            cardHeight = cardH,
            marginPx = margin,
            floatingCodeTop = 1522,
        )
        assertTrue("Card bottom must stay above floating code bubble top", withBubble.cardBottom <= 1522 - margin)
        assertEquals(1504, withBubble.cardBottom)
        assertEquals(1354, withBubble.cardTop)

        // 5. Floating keyboard in middle of screen + narrow screen
        val floating = resolveQuickAddCardPlacement(
            windowHeight = 2000,
            safeTopInset = 60,
            anchorTopInWindow = 900,
            anchorHeight = 600,
            cardHeight = 140,
            marginPx = 16,
        )
        assertEquals(884, floating.cardBottom)
        assertEquals(744, floating.cardTop)
    }

    @Test
    fun `word card validation error clears on next key and retries cleanly`() {
        val submitted = mutableListOf<Pair<String, String>>()
        val switchedToCode = mutableListOf<Boolean>()
        // Create popup without attaching a PopupWindow (pure state logic test).
        val popup = KeytaoQuickAddPopup(
            context = android.content.ContextWrapper(null),
            packageKey = "keytao",
            schemaId = "keytao",
            initialWord = "",
            initialCode = "",
            onRequestPaste = { "高铁站" },
            onSwitchField = { switchedToCode.add(it) },
            onSubmit = { w, c -> submitted.add(w to c) },
            onDismissed = {},
        )

        // Missing word -> error shown, nothing submitted
        popup.submit()
        assertEquals("请输入词条", popup.currentError)
        assertEquals(KeytaoQuickAddPopup.Field.WORD, popup.currentActiveField)
        assertTrue(submitted.isEmpty())

        // Typing next key clears error at once
        popup.appendText("高铁站")
        assertNull(popup.currentError)
        assertEquals("高铁站", popup.currentWord)

        // Missing code -> error shown and switches focus to CODE
        popup.submit()
        assertEquals("请输入编码", popup.currentError)
        assertEquals(KeytaoQuickAddPopup.Field.CODE, popup.currentActiveField)
        assertEquals(listOf(true), switchedToCode)
        assertTrue(submitted.isEmpty())

        // Typing code clears error, normalizes lowercase & strips whitespace
        popup.appendText(" G T Z ")
        assertNull(popup.currentError)
        assertEquals("gtz", popup.currentCode)

        // Submit now succeeds
        popup.submit()
        assertEquals(listOf("高铁站" to "gtz"), submitted)

        // Simulated backend failure shows error, then next key clears it and retry works
        popup.showError("词库正忙，请重试")
        assertEquals("词库正忙，请重试", popup.currentError)
        popup.deleteLastUnit { it.dropLast(1) }
        assertNull(popup.currentError)
        popup.appendText("z")
        popup.submit()
        assertEquals(listOf("高铁站" to "gtz", "高铁站" to "gtz"), submitted)
    }
}
