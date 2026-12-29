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
    fun `trap1 dinggong commit with new floating code accepts its own selection report`() {
        val initial = ExpectedSelectionState.initial(5, 5)
        val afterCommit = initial.recordCommit(insertedUtf16Length = 1)
        val decision = KeytaoEditorPolicy.reconcileSelectionUpdate(
            state = afterCommit,
            oldSel = EditorSelection(5, 5),
            newSel = EditorSelection(6, 6),
        )
        assertFalse(decision.isForeignMove)
        assertEquals(EditorSelection(6, 6), decision.nextState.expected)
        assertTrue(decision.nextState.pending.isEmpty())
    }

    @Test
    fun `trap1 fast typing belated reports and coalesced reports are not foreign`() {
        var state = ExpectedSelectionState.initial(0, 0)
            .recordCommit(1) // "你" -> 1
            .recordCommit(1) // "好" -> 2
            .recordCommit(1) // "吗" -> 3 (with new floating code open)

        // First belated report arrives: 0 -> 1 while expected is 3
        val d1 = KeytaoEditorPolicy.reconcileSelectionUpdate(state, EditorSelection(0, 0), EditorSelection(1, 1))
        assertFalse("First belated report must not drop floating code", d1.isForeignMove)
        assertEquals(EditorSelection(3, 3), d1.nextState.expected)
        state = d1.nextState

        // Second belated report arrives: 1 -> 2
        val d2 = KeytaoEditorPolicy.reconcileSelectionUpdate(state, EditorSelection(1, 1), EditorSelection(2, 2))
        assertFalse("Second belated report must not drop floating code", d2.isForeignMove)
        assertEquals(EditorSelection(3, 3), d2.nextState.expected)
        state = d2.nextState

        // Final report catches up: 2 -> 3
        val d3 = KeytaoEditorPolicy.reconcileSelectionUpdate(state, EditorSelection(2, 2), EditorSelection(3, 3))
        assertFalse("Final expected report must not drop floating code", d3.isForeignMove)
        assertEquals(EditorSelection(3, 3), d3.nextState.expected)
        assertTrue(d3.nextState.pending.isEmpty())

        // Coalesced report jumping directly from 0 -> 2 while expected is 3
        val burst = ExpectedSelectionState.initial(0, 0)
            .recordCommit(1)
            .recordCommit(1)
            .recordCommit(1)
        val coalesced = KeytaoEditorPolicy.reconcileSelectionUpdate(burst, EditorSelection(0, 0), EditorSelection(2, 2))
        assertFalse("Coalesced belated report must not drop floating code", coalesced.isForeignMove)
        assertEquals(EditorSelection(3, 3), coalesced.nextState.expected)
    }

    @Test
    fun `trap1 real tap elsewhere drops floating code even if target matches earlier position`() {
        // Case A: idle floating code at 5, user taps 2
        val idle = ExpectedSelectionState.initial(5, 5)
        val tapA = KeytaoEditorPolicy.reconcileSelectionUpdate(idle, EditorSelection(5, 5), EditorSelection(2, 2))
        assertTrue("Tap elsewhere must be foreign", tapA.isForeignMove)
        assertEquals(EditorSelection(2, 2), tapA.nextState.expected)

        // Case B: burst 0 -> 1 -> 2 -> 3, editor already reached 3 and user tapped back to 1
        val burst = ExpectedSelectionState.initial(0, 0)
            .recordCommit(1)
            .recordCommit(1)
            .recordCommit(1)
        val tapBack = KeytaoEditorPolicy.reconcileSelectionUpdate(burst, EditorSelection(3, 3), EditorSelection(1, 1))
        assertTrue("Move away from expected 3 back to 1 must be foreign", tapBack.isForeignMove)
        assertEquals(EditorSelection(1, 1), tapBack.nextState.expected)
        assertTrue(tapBack.nextState.pending.isEmpty())
    }

    @Test
    fun `trap1 unknown caret tolerates initial reveal and pending commit delta but catches real tap`() {
        val unknown = ExpectedSelectionState.initial(-1, -1)

        // Initial reveal (-1 -> 4) when field had initialSelStart = -1
        val reveal = KeytaoEditorPolicy.reconcileSelectionUpdate(unknown, EditorSelection.UNKNOWN, EditorSelection(4, 4))
        assertFalse("Initial caret reveal must not drop floating code", reveal.isForeignMove)
        assertEquals(EditorSelection(4, 4), reveal.nextState.expected)

        // Unknown caret with pending +1 commit, report shows 5 -> 6 (delta +1)
        val pendingUnknown = unknown.recordCommit(1).recordCommit(2)
        val d1 = KeytaoEditorPolicy.reconcileSelectionUpdate(pendingUnknown, EditorSelection(5, 5), EditorSelection(6, 6))
        assertFalse("Matching delta +1 on unknown caret must be expected", d1.isForeignMove)
        assertEquals(EditorSelection(8, 8), d1.nextState.expected)

        val d2 = KeytaoEditorPolicy.reconcileSelectionUpdate(d1.nextState, EditorSelection(6, 6), EditorSelection(8, 8))
        assertFalse("Second step after resolving unknown caret must be expected", d2.isForeignMove)
        assertTrue(d2.nextState.pending.isEmpty())

        // Unknown caret with no pending edits and caret actually moves 5 -> 2: foreign!
        val foreignOnUnknown = KeytaoEditorPolicy.reconcileSelectionUpdate(unknown, EditorSelection(5, 5), EditorSelection(2, 2))
        assertTrue("Real caret jump 5 -> 2 on unknown caret must be foreign", foreignOnUnknown.isForeignMove)

        // Unknown caret stays (-1, -1): cannot prove foreign move
        val stillUnknown = KeytaoEditorPolicy.reconcileSelectionUpdate(unknown, EditorSelection.UNKNOWN, EditorSelection.UNKNOWN)
        assertFalse("Invalid -1 selection must not drop floating code", stillUnknown.isForeignMove)
    }

    @Test
    fun `trap3 clearing floating code never emits empty commitText that would delete selection`() {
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
    fun `trap1 selection replacement advances expected caret from selection min`() {
        val selected = ExpectedSelectionState.initial(2, 6)
        val afterWord = selected.recordCommit(insertedUtf16Length = 1)
        assertEquals(EditorSelection(3, 3), afterWord.expected)
        val decision = KeytaoEditorPolicy.reconcileSelectionUpdate(
            state = afterWord,
            oldSel = EditorSelection(2, 6),
            newSel = EditorSelection(3, 3),
        )
        assertFalse(decision.isForeignMove)
        assertTrue(decision.nextState.pending.isEmpty())

        // Reversed selection (6..2) also collapses to min(6, 2) + len
        val reversed = ExpectedSelectionState.initial(6, 2).recordCommit(2)
        assertEquals(EditorSelection(4, 4), reversed.expected)
    }

    @Test
    fun `trap5 same field restart right after commit keeps floating code while field change drops it`() {
        val afterCommit = ExpectedSelectionState.initial(4, 4).recordCommit(1)
        assertTrue(
            KeytaoEditorPolicy.shouldKeepFloatingCompositionOnRestart(
                restarting = true,
                hasFloatingPreedit = true,
                sameEditor = true,
                selectionState = afterCommit,
                initialSel = EditorSelection(5, 5),
                msSinceLastCommit = 20L,
            ),
        )
        // WebView restart with unknown initialSelStart = -1 right after commit keeps code
        assertTrue(
            KeytaoEditorPolicy.shouldKeepFloatingCompositionOnRestart(
                restarting = true,
                hasFloatingPreedit = true,
                sameEditor = true,
                selectionState = afterCommit,
                initialSel = EditorSelection.UNKNOWN,
                msSinceLastCommit = 30L,
            ),
        )
        // Switching to a different input field drops code
        assertFalse(
            KeytaoEditorPolicy.shouldKeepFloatingCompositionOnRestart(
                restarting = false,
                hasFloatingPreedit = true,
                sameEditor = false,
                selectionState = afterCommit,
                initialSel = EditorSelection(0, 0),
                msSinceLastCommit = 20L,
            ),
        )
        // Restart in same WebView jumping to a different input (caret 0 != expected 5) drops code
        assertFalse(
            KeytaoEditorPolicy.shouldKeepFloatingCompositionOnRestart(
                restarting = true,
                hasFloatingPreedit = true,
                sameEditor = true,
                selectionState = afterCommit,
                initialSel = EditorSelection(0, 0),
                msSinceLastCommit = 20L,
            ),
        )
        // Unrelated restart with no recent commit drops code
        assertFalse(
            KeytaoEditorPolicy.shouldKeepFloatingCompositionOnRestart(
                restarting = true,
                hasFloatingPreedit = true,
                sameEditor = true,
                selectionState = ExpectedSelectionState.initial(4, 4),
                initialSel = EditorSelection(4, 4),
                msSinceLastCommit = 2_000L,
            ),
        )
    }

    @Test
    fun `trap1 sustained thirty key dinggong burst with delayed and coalesced reports never drops code`() {
        var state = ExpectedSelectionState.initial(0, 0)
        // Simulate 10 automatic 顶功 commits (30 keys total) arriving in 3 waves with coalesced reports
        repeat(4) { state = state.recordCommit(1) } // expected 4
        var d = KeytaoEditorPolicy.reconcileSelectionUpdate(state, EditorSelection(0, 0), EditorSelection(2, 2))
        assertFalse(d.isForeignMove)
        state = d.nextState

        repeat(3) { state = state.recordCommit(2) } // expected 10
        d = KeytaoEditorPolicy.reconcileSelectionUpdate(state, EditorSelection(2, 2), EditorSelection(4, 4))
        assertFalse(d.isForeignMove)
        state = d.nextState

        repeat(3) { state = state.recordCommit(1) } // expected 13
        d = KeytaoEditorPolicy.reconcileSelectionUpdate(state, EditorSelection(4, 4), EditorSelection(8, 8))
        assertFalse(d.isForeignMove)
        state = d.nextState

        d = KeytaoEditorPolicy.reconcileSelectionUpdate(state, EditorSelection(8, 8), EditorSelection(13, 13))
        assertFalse(d.isForeignMove)
        assertEquals(EditorSelection(13, 13), d.nextState.expected)
        assertTrue(d.nextState.pending.isEmpty())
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
