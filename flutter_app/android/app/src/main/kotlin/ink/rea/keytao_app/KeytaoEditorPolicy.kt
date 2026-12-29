package ink.rea.keytao_app

import android.text.InputType
import android.view.inputmethod.EditorInfo

internal enum class EnterDecisionType {
    CONFIRM_COMPOSITION,
    INSERT_NEWLINE,
    PERFORM_ACTION,
    SEND_ENTER_KEY,
}

internal enum class BackspaceDecision {
    ENGINE,
    DELETE_SELECTION,
    SEND_DEL_KEY,
    DELETE_BEFORE_CURSOR,
}

internal data class EnterDecision(
    val type: EnterDecisionType,
    val actionId: Int = EditorInfo.IME_ACTION_UNSPECIFIED,
)

internal data class TextUnitRange(
    val start: Int,
    val endExclusive: Int,
)

internal enum class PreeditPresentation {
    FLOATING_LABEL,
    EDITOR_COMPOSING,
}

internal data class EditorSelection(
    val start: Int = -1,
    val end: Int = -1,
) {
    val isKnown: Boolean get() = start >= 0 && end >= 0
    val isCollapsed: Boolean get() = isKnown && start == end
    val min: Int get() = minOf(start, end)
    val max: Int get() = maxOf(start, end)

    companion object {
        val UNKNOWN = EditorSelection(-1, -1)
    }
}

internal data class PendingSelectionStep(
    val expectedAfter: EditorSelection,
    val delta: Int?,
)

internal data class ExpectedSelectionState(
    val confirmed: EditorSelection = EditorSelection.UNKNOWN,
    val expected: EditorSelection = EditorSelection.UNKNOWN,
    val pending: List<PendingSelectionStep> = emptyList(),
) {
    fun recordCommit(insertedUtf16Length: Int, deletedBeforeUtf16Length: Int = 0): ExpectedSelectionState {
        val insertLen = insertedUtf16Length.coerceAtLeast(0)
        val deleteLen = deletedBeforeUtf16Length.coerceAtLeast(0)
        val delta = insertLen - deleteLen
        val nextExpected = if (expected.isKnown) {
            val pos = (expected.min - deleteLen + insertLen).coerceAtLeast(0)
            EditorSelection(pos, pos)
        } else {
            EditorSelection.UNKNOWN
        }
        val nextPending = (pending + PendingSelectionStep(nextExpected, delta)).takeLast(MAX_PENDING_STEPS)
        return copy(expected = nextExpected, pending = nextPending)
    }

    fun recordDeleteBefore(deletedUtf16Length: Int): ExpectedSelectionState {
        if (deletedUtf16Length <= 0) return this
        return recordCommit(insertedUtf16Length = 0, deletedBeforeUtf16Length = deletedUtf16Length)
    }

    fun recordSetSelection(start: Int, end: Int): ExpectedSelectionState {
        val target = EditorSelection(start, end)
        if (!target.isKnown) return recordUnknownMutation()
        val nextPending = (pending + PendingSelectionStep(target, delta = null)).takeLast(MAX_PENDING_STEPS)
        return copy(expected = target, pending = nextPending)
    }

    fun recordUnknownMutation(): ExpectedSelectionState {
        return copy(expected = EditorSelection.UNKNOWN, pending = emptyList())
    }

    companion object {
        const val MAX_PENDING_STEPS = 32

        fun initial(start: Int, end: Int): ExpectedSelectionState {
            val sel = if (start >= 0 && end >= 0) EditorSelection(start, end) else EditorSelection.UNKNOWN
            return ExpectedSelectionState(confirmed = sel, expected = sel, pending = emptyList())
        }
    }
}

internal data class SelectionUpdateDecision(
    val nextState: ExpectedSelectionState,
    val isForeignMove: Boolean,
)

internal data class EditorComposingAction(
    val commitText: String?,
    val clearHostComposing: Boolean,
    val setComposingText: String?,
    val nextHostComposing: Boolean,
)

/**
 * What the editor told us it does not want us to do with the text it receives.
 *
 * `password` comes from the inputType variations and requires direct input.
 * `noLearning` comes from `IME_FLAG_NO_PERSONALIZED_LEARNING` (incognito), and
 * `noSuggestions` from `TYPE_TEXT_FLAG_NO_SUGGESTIONS`; those two disable the
 * learning policy without disabling composition. Incognito additionally gates
 * clipboard history. This is safe for the bundled schemas because all of them
 * set `enable_user_dict:false`.
 */
internal data class InputPrivacyMode(
    val password: Boolean = false,
    val noLearning: Boolean = false,
    val noSuggestions: Boolean = false,
) {
    /**
     * Whether keys may build a Rime composition at all.
     *
     * Password variations are the only editors that refuse composition.
     * Incognito and no-suggestion fields keep normal Chinese input while
     * disabling learning; incognito also disables clipboard memory. Core cannot
     * enforce learning off while composing for a third-party schema with a user
     * dictionary; the bundled schemas disable their user dictionaries.
     */
    val allowsComposing: Boolean get() = !password

    /** Whether Rime may record what was typed into the user dictionary. */
    val allowsLearning: Boolean get() = !password && !noLearning && !noSuggestions

    /** Whether the user may explicitly edit a candidate's dictionary entry. */
    val allowsCandidateWordActions: Boolean get() = !password && !noLearning

    /** Whether clipboard contents may be remembered or previewed on the keyboard. */
    val allowsClipboard: Boolean get() = !password && !noLearning

    /**
     * Whether speech recognition may be offered for this editor.
     *
     * Password and incognito (`IME_FLAG_NO_PERSONALIZED_LEARNING`) fields stay
     * blocked, while `TYPE_TEXT_FLAG_NO_SUGGESTIONS` only disables spellcheck
     * and autocomplete and is widely set by ordinary apps (browsers, chat
     * search bars, WebViews, custom editors).
     */
    val allowsVoiceInput: Boolean get() = !password && !noLearning

    /**
     * Whether AI panel (polish/translate) and AI cloud prediction may run for
     * this editor.
     *
     * Matches [allowsVoiceInput]: password and incognito fields stay blocked,
     * while `TYPE_TEXT_FLAG_NO_SUGGESTIONS` (used by QQ, WeChat, browsers,
     * WebViews, etc. to hide system spellcheck underlines) does not block AI.
     */
    val allowsAi: Boolean get() = !password && !noLearning

    /** Whether committed text may be kept in memory for backspace restore. */
    val allowsTextRecall: Boolean get() = !password
}

internal object KeytaoEditorPolicy {
    /** `EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING`, inlined for minSdk 24. */
    private const val imeFlagNoPersonalizedLearning = 0x1000000

    /** Caption for an Enter key that carries no editor action. */
    private const val plainEnterLabel = "↵"

    fun resolvePrivacyMode(inputType: Int, imeOptions: Int): InputPrivacyMode {
        return InputPrivacyMode(
            password = isPasswordEditor(inputType),
            noLearning = imeOptions and imeFlagNoPersonalizedLearning != 0,
            noSuggestions = inputType and InputType.TYPE_MASK_CLASS == InputType.TYPE_CLASS_TEXT &&
                inputType and InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS != 0,
        )
    }

    fun isPasswordEditor(inputType: Int): Boolean {
        val variation = inputType and InputType.TYPE_MASK_VARIATION
        return when (inputType and InputType.TYPE_MASK_CLASS) {
            InputType.TYPE_CLASS_TEXT -> variation == InputType.TYPE_TEXT_VARIATION_PASSWORD ||
                variation == InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD ||
                variation == InputType.TYPE_TEXT_VARIATION_WEB_PASSWORD

            InputType.TYPE_CLASS_NUMBER -> variation == InputType.TYPE_NUMBER_VARIATION_PASSWORD
            else -> false
        }
    }

    /**
     * The layer an editor asks for through inputType, or null when it wants the
     * ordinary text keyboard. Numeric editors filter out anything Rime would
     * produce, so they must start on (and stay on) the digits layer.
     */
    fun resolveInitialLayer(inputType: Int): String? {
        return when (inputType and InputType.TYPE_MASK_CLASS) {
            InputType.TYPE_CLASS_NUMBER,
            InputType.TYPE_CLASS_PHONE,
            InputType.TYPE_CLASS_DATETIME,
            -> "numbers"

            else -> null
        }
    }

    /** Numeric editors drop non-digit text, so composition must not run there. */
    fun isDirectInputEditor(inputType: Int): Boolean = resolveInitialLayer(inputType) != null

    /**
     * What the Enter key should read, following `EditorInfo.actionLabel` first and
     * the `IME_ACTION_*` code second.
     *
     * Null means "keep whatever the layout says", which is only right when the
     * key really does insert a line break. Everywhere else the caption has to
     * come from the editor, otherwise a layout that hard-codes e.g. `发送` on its
     * digits layer would claim an action the editor never asked for.
     */
    fun resolveEnterLabel(
        inputType: Int,
        imeOptions: Int,
        actionLabel: CharSequence?,
        forceNewline: Boolean,
    ): String? {
        if (forceNewline || isMultilineTextEditor(inputType)) return null
        if (imeOptions and EditorInfo.IME_FLAG_NO_ENTER_ACTION != 0) return plainEnterLabel
        actionLabel?.toString()?.trim()?.takeIf { it.isNotEmpty() }?.let { return it }
        return when (imeOptions and EditorInfo.IME_MASK_ACTION) {
            EditorInfo.IME_ACTION_GO -> "前往"
            EditorInfo.IME_ACTION_SEARCH -> "搜索"
            EditorInfo.IME_ACTION_SEND -> "发送"
            EditorInfo.IME_ACTION_NEXT -> "下一项"
            EditorInfo.IME_ACTION_DONE -> "完成"
            EditorInfo.IME_ACTION_PREVIOUS -> "上一项"
            else -> plainEnterLabel
        }
    }

    fun resolveBackspaceDecision(
        hasComposition: Boolean,
        inputType: Int,
        hasKnownCursor: Boolean,
        hasSelection: Boolean,
    ): BackspaceDecision {
        if (hasComposition) return BackspaceDecision.ENGINE
        if (inputType and InputType.TYPE_MASK_CLASS == InputType.TYPE_NULL || !hasKnownCursor) {
            return BackspaceDecision.SEND_DEL_KEY
        }
        if (hasSelection) return BackspaceDecision.DELETE_SELECTION
        return BackspaceDecision.DELETE_BEFORE_CURSOR
    }

    /** A possible host-rendered token; this does not decide how much to delete. */
    fun trailingBracketTokenRange(text: CharSequence): TextUnitRange? {
        if (text.isEmpty() || text.last() != ']') return null
        val prefix = text.subSequence(0, text.lastIndex)
        val boundary = prefix.indexOfLast { it == ']' || it == '\r' || it == '\n' }
        val start = text.indexOf('[', startIndex = boundary + 1)
        if (start < 0 || text.length - start - 2 !in 1..12) return null
        if ((start + 1 until text.lastIndex).any {
                text[it] == '[' || text[it] == ']' || text[it] == '\r' || text[it] == '\n'
            }
        ) return null
        return TextUnitRange(start, text.length)
    }

    /** Selection offsets and context lengths are all UTF-16 code units. */
    fun reconcileHostBackspace(
        beforeCursor: String,
        oldSelStart: Int,
        newSelStart: Int,
        currentBeforeCursor: String?,
        currentAfterCursor: String?,
        outstandingDeletes: Int,
    ): String? {
        if (outstandingDeletes != 1 || newSelStart < 0 || oldSelStart <= newSelStart) return null
        if (currentBeforeCursor == null || currentAfterCursor == null ||
            beforeCursor.length > oldSelStart || currentBeforeCursor.length > newSelStart
        ) return null
        val deletedLength = oldSelStart - newSelStart
        if (deletedLength > beforeCursor.length) return null
        val remaining = beforeCursor.dropLast(deletedLength)
        val overlap = minOf(remaining.length, currentBeforeCursor.length)
        if (overlap == 0 && newSelStart != 0) return null
        if (remaining.takeLast(overlap) != currentBeforeCursor.takeLast(overlap)) return null
        val deleted = beforeCursor.takeLast(deletedLength)
        // A cursor move has the same remaining prefix as a deletion. Reject it
        // when the supposedly deleted suffix is still immediately after the caret.
        // Repeated text is ambiguous, so prefer losing recall to duplicating text.
        val afterOverlap = minOf(deleted.length, currentAfterCursor.length)
        if (afterOverlap > 0 && deleted.take(afterOverlap) == currentAfterCursor.take(afterOverlap)) {
            return null
        }
        return deleted
    }

    fun resolveEnterDecision(
        hasComposition: Boolean,
        forceNewline: Boolean,
        inputType: Int,
        imeOptions: Int,
        actionId: Int,
        hasActionLabel: Boolean,
    ): EnterDecision {
        if (hasComposition) {
            return EnterDecision(EnterDecisionType.CONFIRM_COMPOSITION)
        }
        if (forceNewline || isMultilineTextEditor(inputType)) {
            return EnterDecision(EnterDecisionType.INSERT_NEWLINE)
        }
        if (
            inputType and InputType.TYPE_MASK_CLASS == InputType.TYPE_NULL ||
            imeOptions and EditorInfo.IME_FLAG_NO_ENTER_ACTION != 0
        ) {
            return EnterDecision(EnterDecisionType.SEND_ENTER_KEY)
        }
        if (hasActionLabel && actionId != EditorInfo.IME_ACTION_UNSPECIFIED) {
            return EnterDecision(EnterDecisionType.PERFORM_ACTION, actionId)
        }
        val action = imeOptions and EditorInfo.IME_MASK_ACTION
        return when (action) {
            EditorInfo.IME_ACTION_NONE,
            EditorInfo.IME_ACTION_UNSPECIFIED,
            -> EnterDecision(EnterDecisionType.SEND_ENTER_KEY)

            else -> EnterDecision(EnterDecisionType.PERFORM_ACTION, action)
        }
    }

    /**
     * Where the caret belongs inside the preedit, in Unicode scalar offsets, or
     * null when it already sits at the end — which is where
     * `setComposingText(text, 1)` leaves it, so nothing has to be done.
     *
     * `selStart`/`selEnd` are librime's active segment, not a caret: for an
     * ordinary unconverted composition they span the whole preedit. They only
     * move the caret when the schema put it outside them, which is how a
     * schema signals "the caret is not at the end".
     */
    fun resolveComposingCaret(
        preeditCharCount: Int,
        cursor: Int,
        selStart: Int,
        selEnd: Int,
    ): Int? {
        if (preeditCharCount <= 0) return null
        val caret = when {
            cursor in 0..preeditCharCount -> cursor
            selStart in 0..preeditCharCount && selStart == selEnd -> selStart
            else -> return null
        }
        if (caret >= preeditCharCount) return null
        return caret
    }

    fun mergeAtomicTextRanges(
        graphemeRanges: List<TextUnitRange>,
        styledRanges: List<TextUnitRange>,
    ): List<TextUnitRange> {
        if (graphemeRanges.isEmpty() || styledRanges.isEmpty()) return graphemeRanges

        val textStart = graphemeRanges.first().start
        val textEnd = graphemeRanges.last().endExclusive
        val merged = graphemeRanges.toMutableList()
        styledRanges
            .asSequence()
            .map {
                TextUnitRange(
                    start = it.start.coerceIn(textStart, textEnd),
                    endExclusive = it.endExclusive.coerceIn(textStart, textEnd),
                )
            }
            .filter { it.start < it.endExclusive }
            .sortedBy(TextUnitRange::start)
            .forEach { styledRange ->
                val firstIndex = merged.indexOfFirst { range -> rangesOverlap(range, styledRange) }
                if (firstIndex < 0) return@forEach
                val lastIndex = merged.indexOfLast { range -> rangesOverlap(range, styledRange) }
                val combined = TextUnitRange(
                    start = minOf(merged[firstIndex].start, styledRange.start),
                    endExclusive = maxOf(merged[lastIndex].endExclusive, styledRange.endExclusive),
                )
                repeat(lastIndex - firstIndex + 1) {
                    merged.removeAt(firstIndex)
                }
                merged.add(firstIndex, combined)
            }
        return merged
    }

    fun isMultilineTextEditor(inputType: Int): Boolean {
        return inputType and InputType.TYPE_MASK_CLASS == InputType.TYPE_CLASS_TEXT &&
            inputType and InputType.TYPE_TEXT_FLAG_MULTI_LINE != 0
    }

    /**
     * Reconciles an asynchronous `onUpdateSelection` report against our own pending
     * editor mutations when no composing region exists in the text field.
     *
     * Modeled after LatinIME's `RichInputConnection.isBelatedExpectedUpdate`:
     * belated or coalesced reports from our own earlier commits (such as 顶功
     * commit+preedit or fast multi-commit bursts) are consumed without marking the
     * move foreign, while a move away from `expected` or an unexpected caret jump
     * drops the open floating code.
     */
    fun reconcileSelectionUpdate(
        state: ExpectedSelectionState,
        oldSel: EditorSelection,
        newSel: EditorSelection,
    ): SelectionUpdateDecision {
        if (!newSel.isKnown) {
            return SelectionUpdateDecision(nextState = state, isForeignMove = false)
        }
        // Moving away from our already-reached expected position is always foreign,
        // even if the destination happens to match an earlier pending offset.
        if (state.expected.isKnown && oldSel == state.expected && newSel != state.expected) {
            return SelectionUpdateDecision(
                nextState = ExpectedSelectionState(confirmed = newSel, expected = newSel, pending = emptyList()),
                isForeignMove = true,
            )
        }
        // Caught up to our latest expected selection.
        if (state.expected.isKnown && newSel == state.expected) {
            return SelectionUpdateDecision(
                nextState = ExpectedSelectionState(confirmed = newSel, expected = newSel, pending = emptyList()),
                isForeignMove = false,
            )
        }
        if (state.expected.isKnown) {
            val matchIndex = state.pending.indexOfFirst { it.expectedAfter == newSel }
            if (matchIndex >= 0) {
                return SelectionUpdateDecision(
                    nextState = state.copy(
                        confirmed = newSel,
                        pending = state.pending.drop(matchIndex + 1),
                    ),
                    isForeignMove = false,
                )
            }
            // A duplicate report of the pre-edit selection arriving while our edits are still in flight.
            if (state.pending.isNotEmpty() && newSel == state.confirmed && oldSel == state.confirmed) {
                return SelectionUpdateDecision(nextState = state, isForeignMove = false)
            }
            return SelectionUpdateDecision(
                nextState = ExpectedSelectionState(confirmed = newSel, expected = newSel, pending = emptyList()),
                isForeignMove = true,
            )
        }
        // Expected selection is unknown (e.g. initialSelStart == -1 or after an untrackable host key).
        if (!oldSel.isKnown) {
            // First reveal of the caret position.
            val resolved = rebasePendingSteps(newSel, emptyList())
            return SelectionUpdateDecision(nextState = resolved, isForeignMove = false)
        }
        if (state.pending.isNotEmpty()) {
            if (newSel == oldSel) {
                return SelectionUpdateDecision(
                    nextState = rebasePendingSteps(newSel, state.pending),
                    isForeignMove = false,
                )
            }
            if (newSel.isCollapsed) {
                var cumulativeDelta = 0
                for (index in state.pending.indices) {
                    val delta = state.pending[index].delta ?: break
                    cumulativeDelta += delta
                    val candidatePos = (oldSel.min + cumulativeDelta).coerceAtLeast(0)
                    if (candidatePos == newSel.start) {
                        return SelectionUpdateDecision(
                            nextState = rebasePendingSteps(newSel, state.pending.drop(index + 1)),
                            isForeignMove = false,
                        )
                    }
                }
            }
            return SelectionUpdateDecision(
                nextState = ExpectedSelectionState(confirmed = newSel, expected = newSel, pending = emptyList()),
                isForeignMove = true,
            )
        }
        // Unknown expected selection with no pending edits: unchanged old==new just reveals the caret;
        // a real move (old != new) is foreign.
        return SelectionUpdateDecision(
            nextState = ExpectedSelectionState(confirmed = newSel, expected = newSel, pending = emptyList()),
            isForeignMove = newSel != oldSel,
        )
    }

    private fun rebasePendingSteps(
        confirmed: EditorSelection,
        remaining: List<PendingSelectionStep>,
    ): ExpectedSelectionState {
        var cursor = confirmed
        val rebased = ArrayList<PendingSelectionStep>(remaining.size)
        for (step in remaining) {
            cursor = when {
                step.delta != null && cursor.isKnown -> {
                    val pos = (cursor.min + step.delta).coerceAtLeast(0)
                    EditorSelection(pos, pos)
                }
                step.expectedAfter.isKnown -> step.expectedAfter
                else -> EditorSelection.UNKNOWN
            }
            rebased.add(PendingSelectionStep(expectedAfter = cursor, delta = step.delta))
        }
        return ExpectedSelectionState(
            confirmed = confirmed,
            expected = cursor,
            pending = rebased,
        )
    }

    /**
     * Decides what `InputConnection` edits `applyState` may perform.
     *
     * In [PreeditPresentation.FLOATING_LABEL] mode the code never enters the text
     * field: no `setComposingText` is emitted, and clearing an empty code never
     * emits `commitText("", 1)` unless an old host composing span is still active
     * (e.g. after switching from a hardware keyboard). A user selection is therefore
     * only ever replaced by a real committed word.
     */
    fun resolveEditorComposingAction(
        presentation: PreeditPresentation,
        hostComposing: Boolean,
        committed: String,
        preedit: String,
        isPackageSwitcher: Boolean,
    ): EditorComposingAction {
        val commitText = committed.takeIf { it.isNotEmpty() }
        val composingAfterCommit = hostComposing && commitText == null
        if (isPackageSwitcher) {
            return EditorComposingAction(
                commitText = commitText,
                clearHostComposing = false,
                setComposingText = null,
                nextHostComposing = composingAfterCommit,
            )
        }
        return when (presentation) {
            PreeditPresentation.FLOATING_LABEL -> EditorComposingAction(
                commitText = commitText,
                clearHostComposing = composingAfterCommit,
                setComposingText = null,
                nextHostComposing = false,
            )
            PreeditPresentation.EDITOR_COMPOSING -> if (preedit.isNotEmpty()) {
                EditorComposingAction(
                    commitText = commitText,
                    clearHostComposing = false,
                    setComposingText = preedit,
                    nextHostComposing = true,
                )
            } else {
                EditorComposingAction(
                    commitText = commitText,
                    clearHostComposing = composingAfterCommit,
                    setComposingText = null,
                    nextHostComposing = false,
                )
            }
        }
    }

    /**
     * Some apps and WebViews call `restartInput` right after a `commitText`.
     * When a 顶功 key both commits a word and opens the next floating code, a
     * same-field restart caused by that commit must not wipe the new floating code.
     */
    fun shouldKeepFloatingCompositionOnRestart(
        restarting: Boolean,
        hasFloatingPreedit: Boolean,
        sameEditor: Boolean,
        selectionState: ExpectedSelectionState,
        initialSel: EditorSelection,
        msSinceLastCommit: Long,
    ): Boolean {
        if (!restarting || !hasFloatingPreedit || !sameEditor) return false
        val causedByRecentCommit = selectionState.pending.isNotEmpty() || msSinceLastCommit in 0L..350L
        if (!causedByRecentCommit) return false
        if (!initialSel.isKnown) return true
        if (selectionState.expected.isKnown) {
            if (initialSel == selectionState.expected) return true
            if (selectionState.pending.any { it.expectedAfter == initialSel }) return true
            if (selectionState.pending.isNotEmpty() && initialSel == selectionState.confirmed) return true
            return false
        }
        return true
    }

    private fun rangesOverlap(left: TextUnitRange, right: TextUnitRange): Boolean {
        return left.start < right.endExclusive && right.start < left.endExclusive
    }
}
