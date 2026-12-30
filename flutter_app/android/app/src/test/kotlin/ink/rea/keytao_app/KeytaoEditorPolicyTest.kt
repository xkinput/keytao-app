package ink.rea.keytao_app

import android.text.InputType
import android.view.inputmethod.EditorInfo
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class KeytaoEditorPolicyTest {
    @Test
    fun `only a complete non nested trailing bracket token delegates deletion`() {
        for ((text, expected) in listOf(
            "[微笑]" to TextUnitRange(0, 4),
            "[OK]" to TextUnitRange(0, 4),
            "abc[哭]" to TextUnitRange(3, 6),
            "[微笑][哭]" to TextUnitRange(4, 7),
            "[abcdefghijkl]" to TextUnitRange(0, 14),
        )) {
            assertEquals(text, expected, KeytaoEditorPolicy.trailingBracketTokenRange(text))
        }
        for (text in listOf(
            "", "[]", "[a[b]", "[超过十二个字符的很长很长的名字]",
            "[abcdefghijklm]", "[微笑]abc", "abc]", "[a\rb]", "[a\nb]",
        )) {
            assertNull(text, KeytaoEditorPolicy.trailingBracketTokenRange(text))
        }
    }

    @Test
    fun `host backspace recall requires a proven bounded backward cursor difference`() {
        assertEquals("[微笑]", KeytaoEditorPolicy.reconcileHostBackspace("abc[微笑]", 7, 3, "abc", "", 1))
        assertEquals("]", KeytaoEditorPolicy.reconcileHostBackspace("abc[微笑]", 7, 6, "abc[微笑", "", 1))
        assertEquals("[微笑]", KeytaoEditorPolicy.reconcileHostBackspace("x[微笑]", 100, 96, "prefix", "", 1))
        assertNull(KeytaoEditorPolicy.reconcileHostBackspace("[微笑]", 100, 95, "prefix", "", 1))
        assertNull(KeytaoEditorPolicy.reconcileHostBackspace("abc[微笑]", 7, 7, "abc[微笑]", "", 1))
        assertNull(KeytaoEditorPolicy.reconcileHostBackspace("abc[微笑]", 7, 8, "abc[微笑]x", "", 1))
        assertNull(KeytaoEditorPolicy.reconcileHostBackspace("[微笑]", 3, -1, "", "", 1))
        assertNull(KeytaoEditorPolicy.reconcileHostBackspace("", 7, 6, "prefix", "", 1))
    }

    @Test
    fun `ignored host delete followed by a cursor move must not create restore text`() {
        assertNull(KeytaoEditorPolicy.reconcileHostBackspace("hello[ok]", 9, 4, "hell", "o[ok]", 1))
        assertNull(KeytaoEditorPolicy.reconcileHostBackspace("hello[ok]", 9, 8, "hello[ok", "]", 1))
        assertNull(KeytaoEditorPolicy.reconcileHostBackspace("hello[ok]", 9, 4, "hell", "o[ok]tail", 1))
    }

    @Test
    fun `host deletion proof compares overlapping context windows`() {
        assertEquals("[ok]", KeytaoEditorPolicy.reconcileHostBackspace("lo[ok]", 100, 96, "hello", "tail", 1))
        assertEquals("[ok]", KeytaoEditorPolicy.reconcileHostBackspace("hello[ok]", 100, 96, "lo", "tail", 1))
    }

    @Test
    fun `host deletion proof rejects mismatched or stale context`() {
        assertNull(KeytaoEditorPolicy.reconcileHostBackspace("hello[ok]", 9, 5, "other", "", 1))
        assertNull(KeytaoEditorPolicy.reconcileHostBackspace("hello[ok]", 9, 5, "hello[ok]", "", 1))
        assertNull(KeytaoEditorPolicy.reconcileHostBackspace("hello[ok]", 9, 8, "hello[oX", "", 1))
    }

    @Test
    fun `host deletion proof requires readable context and overlap away from buffer start`() {
        assertNull(KeytaoEditorPolicy.reconcileHostBackspace("hello[ok]", 9, 5, null, "", 1))
        assertNull(KeytaoEditorPolicy.reconcileHostBackspace("hello[ok]", 9, 5, "hello", null, 1))
        assertNull(KeytaoEditorPolicy.reconcileHostBackspace("hello[ok]", 9, 5, "", "", 1))
        assertNull(KeytaoEditorPolicy.reconcileHostBackspace("[ok]", 100, 96, "hello", "", 1))
    }

    @Test
    fun `host can delete the whole token at buffer start`() {
        assertEquals("[ok]", KeytaoEditorPolicy.reconcileHostBackspace("[ok]", 4, 0, "", "", 1))
        assertEquals("[ok]", KeytaoEditorPolicy.reconcileHostBackspace("[ok]", 4, 0, "", "tail", 1))
        assertNull(KeytaoEditorPolicy.reconcileHostBackspace("[ok]", 4, 0, "", "[ok]", 1))
    }

    @Test
    fun `only one outstanding host delete is eligible for reconciliation`() {
        for (outstanding in listOf(-1, 0, 2, 3)) {
            assertNull(KeytaoEditorPolicy.reconcileHostBackspace("ab[c]", 5, 4, "ab[c", "", outstanding))
        }
        assertEquals("]", KeytaoEditorPolicy.reconcileHostBackspace("ab[c]", 5, 4, "ab[c", "", 1))
    }

    @Test
    fun `late repeat updates must not turn stale bracket snapshots into restore units`() {
        val restoreStack = mutableListOf<String>()
        // The second injected DEL invalidates recall for the whole outstanding
        // burst, including coalesced callbacks and its final delayed update.
        for ((oldCursor, newCursor, beforeCursor) in listOf(
            Triple(5, 4, "ab[c"), Triple(4, 3, "ab["), Triple(3, 2, "ab"),
        )) {
            KeytaoEditorPolicy.reconcileHostBackspace(
                "ab[c]", oldCursor, newCursor, beforeCursor, "", 2,
            )?.let(restoreStack::add)
        }
        assertTrue(restoreStack.isEmpty())
        assertEquals("ab", "ab" + restoreStack.asReversed().joinToString(""))
    }

    @Test
    fun `repeated following text and truncated cursor move evidence remain ambiguous`() {
        assertNull(KeytaoEditorPolicy.reconcileHostBackspace("hello[ok]", 9, 5, "hello", "[ok]", 1))
        assertNull(KeytaoEditorPolicy.reconcileHostBackspace("hello[ok]", 9, 4, "hell", "o[", 1))
    }

    @Test
    fun `host deletion proof uses UTF16 offsets with supplementary characters`() {
        assertEquals("[微笑]", KeytaoEditorPolicy.reconcileHostBackspace("😀[微笑]", 6, 2, "😀", "", 1))
        assertEquals("]", KeytaoEditorPolicy.reconcileHostBackspace("😀[微笑]", 6, 5, "😀[微笑", "", 1))
    }

    @Test
    fun `null input class sends a delete key even with input flags`() {
        for (inputType in listOf(InputType.TYPE_NULL, InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS)) {
            assertEquals(BackspaceDecision.SEND_DEL_KEY, backspace(inputType = inputType))
        }
    }

    @Test
    fun `unknown cursor sends a delete key in a text editor`() {
        assertEquals(BackspaceDecision.SEND_DEL_KEY, backspace(hasKnownCursor = false))
    }

    @Test
    fun `known cursor in a text editor keeps buffer deletion`() {
        assertEquals(BackspaceDecision.DELETE_BEFORE_CURSOR, backspace())
    }

    @Test
    fun `known selection in a text editor is deleted first`() {
        assertEquals(BackspaceDecision.DELETE_SELECTION, backspace(hasSelection = true))
    }

    @Test
    fun `bufferless editors send delete even if a selection is reported`() {
        assertEquals(
            BackspaceDecision.SEND_DEL_KEY,
            backspace(inputType = InputType.TYPE_NULL, hasSelection = true),
        )
        assertEquals(
            BackspaceDecision.SEND_DEL_KEY,
            backspace(hasKnownCursor = false, hasSelection = true),
        )
    }

    @Test
    fun `composition keeps backspace in the engine before any host decision`() {
        for (inputType in listOf(InputType.TYPE_NULL, InputType.TYPE_CLASS_TEXT)) {
            for (hasKnownCursor in listOf(false, true)) {
                for (hasSelection in listOf(false, true)) {
                    assertEquals(
                        BackspaceDecision.ENGINE,
                        backspace(
                            hasComposition = true,
                            inputType = inputType,
                            hasKnownCursor = hasKnownCursor,
                            hasSelection = hasSelection,
                        ),
                    )
                }
            }
        }
    }

    @Test
    fun `password editors follow cursor and selection availability`() {
        val inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD
        assertEquals(BackspaceDecision.DELETE_BEFORE_CURSOR, backspace(inputType = inputType))
        assertEquals(
            BackspaceDecision.DELETE_SELECTION,
            backspace(inputType = inputType, hasSelection = true),
        )
        assertEquals(
            BackspaceDecision.SEND_DEL_KEY,
            backspace(inputType = inputType, hasKnownCursor = false),
        )
        assertFalse(KeytaoEditorPolicy.resolvePrivacyMode(inputType, 0).allowsTextRecall)
    }

    @Test
    fun `composition confirmation wins over fixed newline`() {
        val decision = resolve(
            hasComposition = true,
            forceNewline = true,
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_MULTI_LINE,
            imeOptions = EditorInfo.IME_ACTION_NONE,
        )

        assertEquals(EnterDecisionType.CONFIRM_COMPOSITION, decision.type)
    }

    @Test
    fun `multiline editor inserts newline even when it advertises send`() {
        val decision = resolve(
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_MULTI_LINE,
            imeOptions = EditorInfo.IME_ACTION_SEND,
        )

        assertEquals(EnterDecisionType.INSERT_NEWLINE, decision.type)
    }

    @Test
    fun `single line editor performs its action`() {
        val decision = resolve(
            inputType = InputType.TYPE_CLASS_TEXT,
            imeOptions = EditorInfo.IME_ACTION_SEND,
        )

        assertEquals(EnterDecisionType.PERFORM_ACTION, decision.type)
        assertEquals(EditorInfo.IME_ACTION_SEND, decision.actionId)
    }

    @Test
    fun `ime multiline display flag does not make a single line editor multiline`() {
        val decision = resolve(
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_IME_MULTI_LINE,
            imeOptions = EditorInfo.IME_ACTION_DONE,
        )

        assertEquals(EnterDecisionType.PERFORM_ACTION, decision.type)
        assertEquals(EditorInfo.IME_ACTION_DONE, decision.actionId)
    }

    @Test
    fun `fixed newline inserts newline without composition`() {
        val decision = resolve(
            forceNewline = true,
            inputType = InputType.TYPE_CLASS_TEXT,
            imeOptions = EditorInfo.IME_ACTION_SEND,
        )

        assertEquals(EnterDecisionType.INSERT_NEWLINE, decision.type)
    }

    @Test
    fun `no enter action flag sends enter key to the host`() {
        val decision = resolve(
            inputType = InputType.TYPE_CLASS_TEXT,
            imeOptions = EditorInfo.IME_ACTION_SEND or EditorInfo.IME_FLAG_NO_ENTER_ACTION,
        )

        assertEquals(EnterDecisionType.SEND_ENTER_KEY, decision.type)
    }

    @Test
    fun `custom action label uses its action id`() {
        val decision = resolve(
            inputType = InputType.TYPE_CLASS_TEXT,
            imeOptions = EditorInfo.IME_ACTION_UNSPECIFIED,
            actionId = 42,
            hasActionLabel = true,
        )

        assertEquals(EnterDecisionType.PERFORM_ACTION, decision.type)
        assertEquals(42, decision.actionId)
    }

    @Test
    fun `styled replacement span merges adjacent grapheme ranges`() {
        val ranges = KeytaoEditorPolicy.mergeAtomicTextRanges(
            graphemeRanges = listOf(
                TextUnitRange(0, 1),
                TextUnitRange(1, 2),
                TextUnitRange(2, 3),
                TextUnitRange(3, 4),
            ),
            styledRanges = listOf(TextUnitRange(0, 3)),
        )

        assertEquals(
            listOf(TextUnitRange(0, 3), TextUnitRange(3, 4)),
            ranges,
        )
    }

    @Test
    fun `separate styled ranges stay as separate deletion units`() {
        val ranges = KeytaoEditorPolicy.mergeAtomicTextRanges(
            graphemeRanges = listOf(
                TextUnitRange(0, 1),
                TextUnitRange(1, 2),
                TextUnitRange(2, 3),
                TextUnitRange(3, 4),
            ),
            styledRanges = listOf(TextUnitRange(0, 2), TextUnitRange(2, 4)),
        )

        assertEquals(
            listOf(TextUnitRange(0, 2), TextUnitRange(2, 4)),
            ranges,
        )
    }

    @Test
    fun `password editors lose composition, clipboard and learning`() {
        val mode = KeytaoEditorPolicy.resolvePrivacyMode(
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_WEB_PASSWORD,
            imeOptions = EditorInfo.IME_ACTION_DONE,
        )

        assertFalse(mode.allowsComposing)
        assertFalse(mode.allowsLearning)
        assertFalse(mode.allowsCandidateWordActions)
        assertFalse(mode.allowsClipboard)
        assertFalse(mode.allowsAi)
        assertFalse(mode.allowsTextRecall)
    }

    @Test
    fun `numeric password variant counts as a password editor`() {
        assertTrue(
            KeytaoEditorPolicy.isPasswordEditor(
                InputType.TYPE_CLASS_NUMBER or InputType.TYPE_NUMBER_VARIATION_PASSWORD
            )
        )
    }

    @Test
    fun `incognito editors keep composing without learning or clipboard access`() {
        val mode = KeytaoEditorPolicy.resolvePrivacyMode(
            inputType = InputType.TYPE_CLASS_TEXT,
            imeOptions = EditorInfo.IME_ACTION_SEND or EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING,
        )

        assertTrue(mode.allowsComposing)
        assertFalse(mode.allowsLearning)
        assertFalse(mode.allowsCandidateWordActions)
        assertFalse(mode.allowsClipboard)
        assertFalse(mode.allowsAi)
    }

    @Test
    fun `no suggestions editors keep composing without learning`() {
        val mode = KeytaoEditorPolicy.resolvePrivacyMode(
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS,
            imeOptions = EditorInfo.IME_ACTION_NONE,
        )

        assertTrue(mode.allowsComposing)
        assertFalse(mode.allowsLearning)
        assertTrue(mode.allowsCandidateWordActions)
        assertTrue(mode.allowsAi)
    }

    @Test
    fun `password with no suggestions still loses composing`() {
        val mode = KeytaoEditorPolicy.resolvePrivacyMode(
            inputType = InputType.TYPE_CLASS_TEXT or
                InputType.TYPE_TEXT_VARIATION_PASSWORD or
                InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS,
            imeOptions = EditorInfo.IME_ACTION_DONE,
        )

        assertFalse(mode.allowsComposing)
    }

    @Test
    fun `a no suggestions flag outside a text editor changes nothing`() {
        val mode = KeytaoEditorPolicy.resolvePrivacyMode(
            inputType = InputType.TYPE_CLASS_NUMBER or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS,
            imeOptions = EditorInfo.IME_ACTION_NONE,
        )

        assertTrue(mode.allowsComposing)
        assertTrue(mode.allowsLearning)
    }

    @Test
    fun `ordinary text editors keep every capability`() {
        val mode = KeytaoEditorPolicy.resolvePrivacyMode(
            inputType = InputType.TYPE_CLASS_TEXT,
            imeOptions = EditorInfo.IME_ACTION_SEARCH,
        )

        assertTrue(mode.allowsComposing)
        assertTrue(mode.allowsLearning)
        assertTrue(mode.allowsClipboard)
        assertTrue(mode.allowsCandidateWordActions)
        assertTrue(mode.allowsTextRecall)
    }

    @Test
    fun `numeric editors ask for the digits layer and direct input`() {
        assertEquals("numbers", KeytaoEditorPolicy.resolveInitialLayer(InputType.TYPE_CLASS_PHONE))
        assertEquals("numbers", KeytaoEditorPolicy.resolveInitialLayer(InputType.TYPE_CLASS_NUMBER))
        assertTrue(KeytaoEditorPolicy.isDirectInputEditor(InputType.TYPE_CLASS_DATETIME))
        assertNull(KeytaoEditorPolicy.resolveInitialLayer(InputType.TYPE_CLASS_TEXT))
        assertFalse(KeytaoEditorPolicy.isDirectInputEditor(InputType.TYPE_CLASS_TEXT))
    }

    @Test
    fun `enter label follows the declared action`() {
        assertEquals(
            "搜索",
            KeytaoEditorPolicy.resolveEnterLabel(
                inputType = InputType.TYPE_CLASS_TEXT,
                imeOptions = EditorInfo.IME_ACTION_SEARCH,
                actionLabel = null,
                forceNewline = false,
            ),
        )
    }

    @Test
    fun `enter label prefers the editor supplied label`() {
        assertEquals(
            "去支付",
            KeytaoEditorPolicy.resolveEnterLabel(
                inputType = InputType.TYPE_CLASS_TEXT,
                imeOptions = EditorInfo.IME_ACTION_GO,
                actionLabel = " 去支付 ",
                forceNewline = false,
            ),
        )
    }

    @Test
    fun `multiline editors keep the layout label`() {
        assertNull(
            KeytaoEditorPolicy.resolveEnterLabel(
                inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_MULTI_LINE,
                imeOptions = EditorInfo.IME_ACTION_SEND,
                actionLabel = null,
                forceNewline = false,
            ),
        )
    }

    @Test
    fun `an editor without an action never inherits a layout action word`() {
        assertEquals(
            "↵",
            KeytaoEditorPolicy.resolveEnterLabel(
                inputType = InputType.TYPE_CLASS_NUMBER,
                imeOptions = EditorInfo.IME_ACTION_NONE,
                actionLabel = null,
                forceNewline = false,
            ),
        )
        assertEquals(
            "↵",
            KeytaoEditorPolicy.resolveEnterLabel(
                inputType = InputType.TYPE_CLASS_TEXT,
                imeOptions = EditorInfo.IME_ACTION_SEND or EditorInfo.IME_FLAG_NO_ENTER_ACTION,
                actionLabel = "发送",
                forceNewline = false,
            ),
        )
    }

    @Test
    fun `a caret at the end of the preedit needs no explicit selection`() {
        assertNull(
            KeytaoEditorPolicy.resolveComposingCaret(
                preeditCharCount = 3,
                cursor = 3,
                selStart = 0,
                selEnd = 3,
            )
        )
    }

    @Test
    fun `a caret inside the preedit is reported in scalar offsets`() {
        assertEquals(
            1,
            KeytaoEditorPolicy.resolveComposingCaret(
                preeditCharCount = 3,
                cursor = 1,
                selStart = 1,
                selEnd = 3,
            )
        )
    }

    @Test
    fun `an out of range cursor falls back to a collapsed selection`() {
        assertEquals(
            2,
            KeytaoEditorPolicy.resolveComposingCaret(
                preeditCharCount = 4,
                cursor = -1,
                selStart = 2,
                selEnd = 2,
            )
        )
        assertNull(
            KeytaoEditorPolicy.resolveComposingCaret(
                preeditCharCount = 4,
                cursor = 9,
                selStart = 0,
                selEnd = 4,
            )
        )
    }

    @Test
    fun `an empty preedit never asks for a selection`() {
        assertNull(
            KeytaoEditorPolicy.resolveComposingCaret(
                preeditCharCount = 0,
                cursor = 0,
                selStart = 0,
                selEnd = 0,
            )
        )
    }

    @Test
    fun `clearing floating code never emits empty commitText that would delete selection`() {
        // Typing a code on soft keyboard with selected text: no setComposingText, no commitText
        val open = KeytaoEditorPolicy.resolveEditorComposingAction(
            presentation = PreeditPresentation.FLOATING_LABEL,
            hostComposing = false,
            committed = "",
            preedit = "ni",
            isPackageSwitcher = false,
        )
        assertNull(open.commitText)
        assertFalse(open.clearHostComposing)
        assertNull(open.setComposingText)
        assertFalse(open.nextHostComposing)

        // Backspacing/clearing floating code to empty must NOT emit commitText("", 1)
        val cleared = KeytaoEditorPolicy.resolveEditorComposingAction(
            presentation = PreeditPresentation.FLOATING_LABEL,
            hostComposing = false,
            committed = "",
            preedit = "",
            isPackageSwitcher = false,
        )
        assertNull(cleared.commitText)
        assertFalse("Must not emit empty commitText without an editor composing region", cleared.clearHostComposing)
        assertNull(cleared.setComposingText)
        assertFalse(cleared.nextHostComposing)

        // Choosing a real word replaces the selection
        val chosen = KeytaoEditorPolicy.resolveEditorComposingAction(
            presentation = PreeditPresentation.FLOATING_LABEL,
            hostComposing = false,
            committed = "你",
            preedit = "",
            isPackageSwitcher = false,
        )
        assertEquals("你", chosen.commitText)
        assertFalse(chosen.clearHostComposing)
        assertNull(chosen.setComposingText)
        assertFalse(chosen.nextHostComposing)

        // Switching from hardware composing to soft floating label clears the old host composing region once
        val switchedToSoft = KeytaoEditorPolicy.resolveEditorComposingAction(
            presentation = PreeditPresentation.FLOATING_LABEL,
            hostComposing = true,
            committed = "",
            preedit = "nih",
            isPackageSwitcher = false,
        )
        assertNull(switchedToSoft.commitText)
        assertTrue(switchedToSoft.clearHostComposing)
        assertNull(switchedToSoft.setComposingText)
        assertFalse(switchedToSoft.nextHostComposing)

        // Hardware composing keeps setComposingText as before
        val hw = KeytaoEditorPolicy.resolveEditorComposingAction(
            presentation = PreeditPresentation.EDITOR_COMPOSING,
            hostComposing = false,
            committed = "",
            preedit = "ni",
            isPackageSwitcher = false,
        )
        assertNull(hw.commitText)
        assertFalse(hw.clearHostComposing)
        assertEquals("ni", hw.setComposingText)
        assertTrue(hw.nextHostComposing)
    }

    @Test
    fun `embedded mode on writes composing text into field and still shows floating top-left code`() {
        // Off: soft keyboard stays in floating label only; hardware strip uses editor composing.
        assertEquals(
            PreeditPresentation.FLOATING_LABEL,
            KeytaoEditorPolicy.defaultPreeditPresentation(
                inputViewShown = true,
                candidateStripOnly = false,
                embeddedComposition = false,
                editorAllowsEmbedded = true,
            ),
        )
        assertEquals(
            PreeditPresentation.EDITOR_COMPOSING,
            KeytaoEditorPolicy.defaultPreeditPresentation(
                inputViewShown = true,
                candidateStripOnly = true,
                embeddedComposition = false,
                editorAllowsEmbedded = true,
            ),
        )
        // On: soft keyboard uses editor composing AND floating top-left code still shows.
        val presentation = KeytaoEditorPolicy.defaultPreeditPresentation(
            inputViewShown = true,
            candidateStripOnly = false,
            embeddedComposition = true,
            editorAllowsEmbedded = true,
        )
        assertEquals(PreeditPresentation.EDITOR_COMPOSING, presentation)
        val action = KeytaoEditorPolicy.resolveEditorComposingAction(
            presentation = presentation,
            hostComposing = false,
            committed = "",
            preedit = "ni",
            isPackageSwitcher = false,
        )
        assertEquals("ni", action.setComposingText)
        assertTrue(action.nextHostComposing)
        assertTrue(
            KeytaoEditorPolicy.shouldShowFloatingCode(
                inputViewShown = true,
                editorUpdatePending = false,
                emojiSearchActive = false,
                quickAddShowing = false,
                voiceActive = false,
                aiPanelBlocking = false,
                isPackageSwitcher = false,
                preedit = "ni",
            ),
        )
        // Last letter deleted clears host composing with no leftover.
        val lastDeleted = KeytaoEditorPolicy.resolveEditorComposingAction(
            presentation = presentation,
            hostComposing = true,
            committed = "",
            preedit = "",
            isPackageSwitcher = false,
        )
        assertNull(lastDeleted.commitText)
        assertTrue(lastDeleted.clearHostComposing)
        assertNull(lastDeleted.setComposingText)
        assertFalse(lastDeleted.nextHostComposing)
    }

    @Test
    fun `password, url, email, number, and TYPE_NULL fields never enable embedded composing`() {
        val disallowed = listOf(
            InputType.TYPE_NULL,
            InputType.TYPE_CLASS_NUMBER,
            InputType.TYPE_CLASS_PHONE,
            InputType.TYPE_CLASS_DATETIME,
            InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_PASSWORD,
            InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD,
            InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_WEB_PASSWORD,
            InputType.TYPE_CLASS_NUMBER or InputType.TYPE_NUMBER_VARIATION_PASSWORD,
            InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI,
            InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_EMAIL_ADDRESS,
            InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_WEB_EMAIL_ADDRESS,
        )
        for (inputType in disallowed) {
            assertFalse("Expected embedded off for 0x${inputType.toString(16)}", KeytaoEditorPolicy.allowsEmbeddedComposition(inputType))
            assertEquals(
                PreeditPresentation.FLOATING_LABEL,
                KeytaoEditorPolicy.defaultPreeditPresentation(
                    inputViewShown = true,
                    candidateStripOnly = false,
                    embeddedComposition = true,
                    editorAllowsEmbedded = KeytaoEditorPolicy.allowsEmbeddedComposition(inputType),
                ),
            )
        }
        for (allowed in listOf(
            InputType.TYPE_CLASS_TEXT,
            InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_MULTI_LINE,
            InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_WEB_EDIT_TEXT,
        )) {
            assertTrue("Expected embedded allowed for 0x${allowed.toString(16)}", KeytaoEditorPolicy.allowsEmbeddedComposition(allowed))
        }
    }

    @Test
    fun `adjustOffsetAfterRemovingSpan keeps tapped caret at the right character`() {
        // Text "hello[ni]world", composing span [5, 7)
        assertEquals(2, KeytaoEditorPolicy.adjustOffsetAfterRemovingSpan(2, 5, 7))
        assertEquals(5, KeytaoEditorPolicy.adjustOffsetAfterRemovingSpan(5, 5, 7))
        assertEquals(5, KeytaoEditorPolicy.adjustOffsetAfterRemovingSpan(6, 5, 7))
        assertEquals(5, KeytaoEditorPolicy.adjustOffsetAfterRemovingSpan(7, 5, 7))
        assertEquals(8, KeytaoEditorPolicy.adjustOffsetAfterRemovingSpan(10, 5, 7))
        assertEquals(-1, KeytaoEditorPolicy.adjustOffsetAfterRemovingSpan(-1, 5, 7))
    }

    @Test
    fun `cursor report in label mode never drops code while field mode drops outside composing region`() {
        // Label mode (hostComposing == false): any cursor move keeps the floating code.
        assertFalse(
            KeytaoEditorPolicy.shouldAbandonCompositionOnSelectionUpdate(
                hostComposing = false,
                newSelStart = 2,
                newSelEnd = 2,
                candidatesStart = -1,
                candidatesEnd = -1,
            ),
        )
        assertFalse(
            KeytaoEditorPolicy.shouldAbandonCompositionOnSelectionUpdate(
                hostComposing = false,
                newSelStart = 2,
                newSelEnd = 6,
                candidatesStart = -1,
                candidatesEnd = -1,
            ),
        )
        // Field mode (hostComposing == true): inside composing region stays, outside drops.
        assertFalse(
            KeytaoEditorPolicy.shouldAbandonCompositionOnSelectionUpdate(
                hostComposing = true,
                newSelStart = 7,
                newSelEnd = 7,
                candidatesStart = 5,
                candidatesEnd = 9,
            ),
        )
        assertTrue(
            KeytaoEditorPolicy.shouldAbandonCompositionOnSelectionUpdate(
                hostComposing = true,
                newSelStart = 2,
                newSelEnd = 2,
                candidatesStart = 5,
                candidatesEnd = 9,
            ),
        )
        assertTrue(
            KeytaoEditorPolicy.shouldAbandonCompositionOnSelectionUpdate(
                hostComposing = true,
                newSelStart = 5,
                newSelEnd = 5,
                candidatesStart = -1,
                candidatesEnd = -1,
            ),
        )
    }

    @Test
    fun `same field restart keeps floating code while other field, non-restarting, or hidden keyboard drops it`() {
        assertTrue(
            KeytaoEditorPolicy.shouldKeepFloatingCompositionOnRestart(
                restarting = true,
                hasFloatingPreedit = true,
                sameEditor = true,
                inputViewShown = true,
            ),
        )
        assertFalse(
            KeytaoEditorPolicy.shouldKeepFloatingCompositionOnRestart(
                restarting = true,
                hasFloatingPreedit = true,
                sameEditor = false,
                inputViewShown = true,
            ),
        )
        assertFalse(
            KeytaoEditorPolicy.shouldKeepFloatingCompositionOnRestart(
                restarting = false,
                hasFloatingPreedit = true,
                sameEditor = true,
                inputViewShown = true,
            ),
        )
        assertFalse(
            KeytaoEditorPolicy.shouldKeepFloatingCompositionOnRestart(
                restarting = true,
                hasFloatingPreedit = true,
                sameEditor = true,
                inputViewShown = false,
            ),
        )
        assertFalse(
            KeytaoEditorPolicy.shouldKeepFloatingCompositionOnRestart(
                restarting = true,
                hasFloatingPreedit = false,
                sameEditor = true,
                inputViewShown = true,
            ),
        )
    }

    @Test
    fun `rejected hardware key and shift tap keep label mode and write nothing into the field`() {
        val afterRejected = KeytaoEditorPolicy.resolvePresentationAfterHardwareKey(
            current = PreeditPresentation.FLOATING_LABEL,
            accepted = false,
        )
        assertEquals(PreeditPresentation.FLOATING_LABEL, afterRejected)
        val rejectedAction = KeytaoEditorPolicy.resolveEditorComposingAction(
            presentation = afterRejected,
            hostComposing = false,
            committed = "",
            preedit = "ni",
            isPackageSwitcher = false,
        )
        assertNull(rejectedAction.commitText)
        assertFalse(rejectedAction.clearHostComposing)
        assertNull(rejectedAction.setComposingText)
        assertFalse(rejectedAction.nextHostComposing)

        for (accepted in listOf(false, true)) {
            val afterShiftTap = KeytaoEditorPolicy.resolvePresentationAfterHardwareKey(
                current = PreeditPresentation.FLOATING_LABEL,
                accepted = accepted,
                isModifierTap = true,
            )
            assertEquals(PreeditPresentation.FLOATING_LABEL, afterShiftTap)
            val shiftAction = KeytaoEditorPolicy.resolveEditorComposingAction(
                presentation = afterShiftTap,
                hostComposing = false,
                committed = "",
                preedit = "ni",
                isPackageSwitcher = false,
            )
            assertNull(shiftAction.commitText)
            assertFalse(shiftAction.clearHostComposing)
            assertNull(shiftAction.setComposingText)
            assertFalse(shiftAction.nextHostComposing)
        }

        val afterAccepted = KeytaoEditorPolicy.resolvePresentationAfterHardwareKey(
            current = PreeditPresentation.FLOATING_LABEL,
            accepted = true,
        )
        assertEquals(PreeditPresentation.EDITOR_COMPOSING, afterAccepted)
        val acceptedAction = KeytaoEditorPolicy.resolveEditorComposingAction(
            presentation = afterAccepted,
            hostComposing = false,
            committed = "",
            preedit = "ni",
            isPackageSwitcher = false,
        )
        assertEquals("ni", acceptedAction.setComposingText)
        assertTrue(acceptedAction.nextHostComposing)
    }

    @Test
    fun `stale own onUpdateSelection after commit does not strand newly typed letter`() {
        val tracker = KeytaoHostComposingTracker()
        tracker.reset(0, 0)
        // Type "ni" -> commit "你" -> fast tap "h" before Binder callback from commit arrives.
        tracker.onSetComposing(2)
        tracker.onCommit(1)
        tracker.onSetComposing(1)
        val outcome = tracker.onUpdateSelection(
            oldSelStart = 2,
            oldSelEnd = 2,
            newSelStart = 1,
            newSelEnd = 1,
            candidatesStart = -1,
            candidatesEnd = -1,
            hostComposing = true,
        )
        assertEquals(HostSelectionUpdateOutcome.OWN_STALE, outcome)
        assertEquals(1, tracker.spanStart)
        assertEquals(2, tracker.spanEnd)
        // Subsequent callback for "h" confirms the active span.
        val current = tracker.onUpdateSelection(
            oldSelStart = 1,
            oldSelEnd = 1,
            newSelStart = 2,
            newSelEnd = 2,
            candidatesStart = 1,
            candidatesEnd = 2,
            hostComposing = true,
        )
        assertEquals(HostSelectionUpdateOutcome.OWN_CURRENT, current)
        assertEquals(1, tracker.spanStart)
        assertEquals(2, tracker.spanEnd)
    }

    @Test
    fun `editor omitting candidate spans keeps composing while typing and drops cleanly on external tap`() {
        val tracker = KeytaoHostComposingTracker()
        tracker.reset(2, 2)
        // Type "n", then "ni" in an editor that always reports candidatesStart=-1, candidatesEnd=-1.
        tracker.onSetComposing(1)
        assertEquals(
            HostSelectionUpdateOutcome.OWN_CURRENT,
            tracker.onUpdateSelection(2, 2, 3, 3, -1, -1, hostComposing = true),
        )
        tracker.onSetComposing(2)
        assertEquals(
            HostSelectionUpdateOutcome.OWN_CURRENT,
            tracker.onUpdateSelection(3, 3, 4, 4, -1, -1, hostComposing = true),
        )
        assertEquals(2, tracker.spanStart)
        assertEquals(4, tracker.spanEnd)
        // External tap to offset 0 is recognized as outside edit and preserves span bounds for clearing.
        assertEquals(
            HostSelectionUpdateOutcome.EXTERNAL,
            tracker.onUpdateSelection(4, 4, 0, 0, -1, -1, hostComposing = true),
        )
        assertEquals(2, tracker.spanStart)
        assertEquals(4, tracker.spanEnd)
    }

    @Test
    fun `input filter rejecting composing letters without candidate span does not drop composition`() {
        val tracker = KeytaoHostComposingTracker()
        tracker.reset(2, 2)
        tracker.onSetComposing(1)
        // Filter rejects "n": caret stays at 2 with candidatesStart=-1.
        assertEquals(
            HostSelectionUpdateOutcome.OWN_CURRENT,
            tracker.onUpdateSelection(2, 2, 2, 2, -1, -1, hostComposing = true),
        )
        tracker.onSetComposing(2)
        assertEquals(
            HostSelectionUpdateOutcome.OWN_CURRENT,
            tracker.onUpdateSelection(2, 2, 2, 2, -1, -1, hostComposing = true),
        )
        // Tapping away to offset 0 is still caught as external.
        assertEquals(
            HostSelectionUpdateOutcome.EXTERNAL,
            tracker.onUpdateSelection(2, 2, 0, 0, -1, -1, hostComposing = true),
        )
    }

    @Test
    fun `android embedded proofs pass for stale selection, missing candidate span, live toggle, and rejected backspace`() {
        class FakeIc(initial: String = "") {
            private val buf = StringBuilder(initial)
            var selStart = initial.length
            var selEnd = initial.length
            var compStart = -1
            var compEnd = -1
            var finishComposingCalls = 0
            val text: String get() = buf.toString()
            val hasComposingSpan: Boolean get() = compStart >= 0 && compEnd > compStart

            fun setComposingText(t: CharSequence): Boolean {
                val a = if (hasComposingSpan) compStart else minOf(selStart, selEnd)
                val b = if (hasComposingSpan) compEnd else maxOf(selStart, selEnd)
                buf.replace(a, b, t.toString())
                if (t.isEmpty()) {
                    compStart = -1; compEnd = -1; selStart = a; selEnd = a
                } else {
                    compStart = a; compEnd = a + t.length; selStart = compEnd; selEnd = compEnd
                }
                return true
            }

            fun commitText(t: CharSequence): Boolean {
                val a = if (hasComposingSpan) compStart else minOf(selStart, selEnd)
                val b = if (hasComposingSpan) compEnd else maxOf(selStart, selEnd)
                buf.replace(a, b, t.toString())
                compStart = -1; compEnd = -1
                selStart = a + t.length; selEnd = selStart
                return true
            }

            fun setSelection(s: Int, e: Int) {
                selStart = s.coerceIn(0, buf.length)
                selEnd = e.coerceIn(0, buf.length)
            }

            fun dropSpanExternally() {
                compStart = -1; compEnd = -1
            }

            fun deleteBefore(count: Int) {
                val start = (selStart - count).coerceAtLeast(0)
                buf.delete(start, selStart)
                selStart = start; selEnd = start
            }
        }

        class Harness(initial: String = "", var presentation: PreeditPresentation = PreeditPresentation.EDITOR_COMPOSING) {
            val ic = FakeIc(initial)
            val tracker = KeytaoHostComposingTracker().apply { reset(initial.length, initial.length) }
            var composing = false
            var preedit = ""
            var engineComposition = ""

            fun apply(committed: String = "", nextPreedit: String = "") {
                val action = KeytaoEditorPolicy.resolveEditorComposingAction(
                    presentation = presentation,
                    hostComposing = composing,
                    committed = committed,
                    preedit = nextPreedit,
                    isPackageSwitcher = false,
                )
                if (action.commitText != null) {
                    ic.commitText(action.commitText)
                    tracker.onCommit(action.commitText.length)
                    composing = false
                }
                if (action.setComposingText != null) {
                    if (ic.setComposingText(action.setComposingText)) {
                        composing = true
                        tracker.onSetComposing(action.setComposingText.length)
                    } else composing = false
                } else if (action.clearHostComposing && action.commitText == null) {
                    ic.commitText("")
                    tracker.onClearComposing()
                    composing = false
                } else if (!action.nextHostComposing) {
                    composing = false
                }
                preedit = nextPreedit
            }

            fun onUpdateSelection(oldS: Int, oldE: Int, newS: Int, newE: Int, cS: Int, cE: Int) {
                val outcome = tracker.onUpdateSelection(oldS, oldE, newS, newE, cS, cE, composing)
                if (outcome == HostSelectionUpdateOutcome.OWN_STALE) return
                if (composing && outcome == HostSelectionUpdateOutcome.EXTERNAL) {
                    val spanStart = if (cS >= 0 && cE > cS) cS else tracker.spanStart
                    val spanEnd = if (cS >= 0 && cE > cS) cE else tracker.spanEnd
                    val adjStart = KeytaoEditorPolicy.adjustOffsetAfterRemovingSpan(newS, spanStart, spanEnd)
                    val adjEnd = KeytaoEditorPolicy.adjustOffsetAfterRemovingSpan(newE, spanStart, spanEnd)
                    if (cS < 0 && newS >= 0 && newE >= 0 && newS != newE) {
                        ic.setSelection(newS, newS)
                    }
                    ic.commitText("")
                    if (newS >= 0 && newE >= 0) {
                        if (spanStart >= 0 && spanEnd > spanStart) {
                            ic.setSelection(adjStart, adjEnd)
                        } else if (newS != newE) {
                            ic.setSelection(newS, newE)
                        }
                    }
                    composing = false
                    tracker.reset(adjStart, adjEnd)
                    engineComposition = ""
                    preedit = ""
                }
            }

            fun migrate(next: PreeditPresentation) {
                if (presentation == next) return
                presentation = next
                if (preedit.isEmpty()) return
                if (next == PreeditPresentation.EDITOR_COMPOSING && !composing) {
                    if (ic.setComposingText(preedit)) {
                        composing = true
                        tracker.onSetComposing(preedit.length)
                    }
                } else if (next == PreeditPresentation.FLOATING_LABEL && composing) {
                    ic.commitText("")
                    tracker.onClearComposing()
                    composing = false
                }
            }

            fun handleBackspace() {
                if (preedit.isNotEmpty()) {
                    if (engineComposition.isNotEmpty()) {
                        engineComposition = engineComposition.dropLast(1)
                        apply(nextPreedit = engineComposition)
                    } else {
                        // Engine has no composition any more: clear our open letters and nothing else.
                        apply(nextPreedit = "")
                    }
                    return
                }
                if (composing) {
                    ic.commitText("")
                    tracker.onClearComposing()
                    composing = false
                    return
                }
                ic.deleteBefore(1)
            }
        }

        // Proof 1: fast typing across commit keeps "h" composing on stale callback; committing "好" leaves "你好".
        val p1 = Harness()
        p1.engineComposition = "ni"; p1.apply(nextPreedit = "ni")
        p1.engineComposition = ""; p1.apply(committed = "你")
        p1.engineComposition = "h"; p1.apply(nextPreedit = "h")
        p1.onUpdateSelection(2, 2, 1, 1, -1, -1)
        assertTrue(p1.composing)
        assertTrue(p1.ic.hasComposingSpan)
        assertEquals("h", p1.preedit)
        assertEquals(0, p1.ic.finishComposingCalls)
        p1.engineComposition = ""; p1.apply(committed = "好")
        assertEquals("你好", p1.ic.text)

        // Proof 2: external tap in editor reporting candidatesStart=-1 clears "ni" without finishComposingText().
        val p2 = Harness("你好")
        p2.engineComposition = "ni"; p2.apply(nextPreedit = "ni")
        p2.ic.setSelection(0, 0)
        p2.onUpdateSelection(4, 4, 0, 0, -1, -1)
        assertEquals("你好", p2.ic.text)
        assertEquals(0, p2.ic.selStart)
        assertFalse(p2.composing)
        assertEquals(0, p2.ic.finishComposingCalls)

        // External range selection when editor already dropped span never deletes user's selection.
        val p2Sel = Harness("你好")
        p2Sel.engineComposition = "a"; p2Sel.apply(nextPreedit = "a")
        p2Sel.ic.commitText("") // editor removed composing span itself
        p2Sel.ic.dropSpanExternally()
        p2Sel.ic.setSelection(0, 2)
        p2Sel.onUpdateSelection(2, 2, 0, 2, -1, -1)
        assertEquals("你好", p2Sel.ic.text)
        assertEquals(0, p2Sel.ic.selStart)
        assertEquals(2, p2Sel.ic.selEnd)

        // Proof 3: live toggle OFF -> ON without librime reload keeps "ni" open and committable.
        val p3 = Harness("你好", PreeditPresentation.FLOATING_LABEL)
        p3.engineComposition = "ni"; p3.apply(nextPreedit = "ni")
        p3.migrate(PreeditPresentation.EDITOR_COMPOSING)
        assertEquals("你好ni", p3.ic.text)
        assertTrue(p3.ic.hasComposingSpan)
        assertEquals("ni", p3.engineComposition)
        p3.engineComposition = ""; p3.apply(committed = "世界")
        assertEquals("你好世界", p3.ic.text)

        // Proof 4: rejected Backspace when engine has no composition clears only open letters, never user text.
        val p4Off = Harness("你好", PreeditPresentation.FLOATING_LABEL)
        p4Off.preedit = "a"; p4Off.engineComposition = ""
        p4Off.handleBackspace()
        assertEquals("你好", p4Off.ic.text)

        val p4On = Harness("你好", PreeditPresentation.EDITOR_COMPOSING)
        p4On.apply(nextPreedit = "a"); p4On.engineComposition = ""
        p4On.handleBackspace()
        assertEquals("你好", p4On.ic.text)
        assertFalse(p4On.composing)
        assertFalse(p4On.ic.hasComposingSpan)
    }

    private fun backspace(
        hasComposition: Boolean = false,
        inputType: Int = InputType.TYPE_CLASS_TEXT,
        hasKnownCursor: Boolean = true,
        hasSelection: Boolean = false,
    ): BackspaceDecision = KeytaoEditorPolicy.resolveBackspaceDecision(
        hasComposition = hasComposition,
        inputType = inputType,
        hasKnownCursor = hasKnownCursor,
        hasSelection = hasSelection,
    )

    private fun resolve(
        hasComposition: Boolean = false,
        forceNewline: Boolean = false,
        inputType: Int,
        imeOptions: Int,
        actionId: Int = EditorInfo.IME_ACTION_UNSPECIFIED,
        hasActionLabel: Boolean = false,
    ): EnterDecision = KeytaoEditorPolicy.resolveEnterDecision(
        hasComposition = hasComposition,
        forceNewline = forceNewline,
        inputType = inputType,
        imeOptions = imeOptions,
        actionId = actionId,
        hasActionLabel = hasActionLabel,
    )
}
