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
     * Password, URL, e-mail, number, and TYPE_NULL (no-composing) editors stay on
     * floating-label presentation even when embedded mode is turned on.
     */
    fun allowsEmbeddedComposition(inputType: Int): Boolean {
        if (isPasswordEditor(inputType) || isDirectInputEditor(inputType)) return false
        if (inputType and InputType.TYPE_MASK_CLASS != InputType.TYPE_CLASS_TEXT) return false
        val variation = inputType and InputType.TYPE_MASK_VARIATION
        return variation != InputType.TYPE_TEXT_VARIATION_URI &&
            variation != InputType.TYPE_TEXT_VARIATION_EMAIL_ADDRESS &&
            variation != InputType.TYPE_TEXT_VARIATION_WEB_EMAIL_ADDRESS
    }

    fun defaultPreeditPresentation(
        inputViewShown: Boolean,
        candidateStripOnly: Boolean,
        embeddedComposition: Boolean,
        editorAllowsEmbedded: Boolean = true,
    ): PreeditPresentation =
        if (inputViewShown && !candidateStripOnly && (!embeddedComposition || !editorAllowsEmbedded)) {
            PreeditPresentation.FLOATING_LABEL
        } else {
            PreeditPresentation.EDITOR_COMPOSING
        }

    fun shouldShowFloatingCode(
        inputViewShown: Boolean,
        editorUpdatePending: Boolean,
        emojiSearchActive: Boolean,
        quickAddShowing: Boolean,
        voiceActive: Boolean,
        aiPanelBlocking: Boolean,
        isPackageSwitcher: Boolean,
        preedit: String,
    ): Boolean =
        inputViewShown &&
            !editorUpdatePending &&
            !emojiSearchActive &&
            !quickAddShowing &&
            !voiceActive &&
            !aiPanelBlocking &&
            !isPackageSwitcher &&
            preedit.isNotEmpty()

    fun adjustOffsetAfterRemovingSpan(pos: Int, spanStart: Int, spanEnd: Int): Int {
        if (pos < 0 || spanStart < 0 || spanEnd <= spanStart) return pos
        return when {
            pos <= spanStart -> pos
            pos >= spanEnd -> pos - (spanEnd - spanStart)
            else -> spanStart
        }
    }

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
     * Decides whether an `onUpdateSelection` report should abandon an open composition.
     *
     * While the code is in the floating label (`hostComposing == false`), the code
     * belongs to the keyboard and a cursor report never drops it. While the code is
     * in the text field (`hostComposing == true`), it stays inside the composing
     * region and is dropped outside it.
     */
    fun shouldAbandonCompositionOnSelectionUpdate(
        hostComposing: Boolean,
        newSelStart: Int,
        newSelEnd: Int,
        candidatesStart: Int,
        candidatesEnd: Int,
    ): Boolean {
        if (!hostComposing) return false
        val insideComposition = candidatesStart >= 0 &&
            candidatesEnd >= candidatesStart &&
            newSelStart >= candidatesStart &&
            newSelEnd <= candidatesEnd
        return !insideComposition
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
     * Switches to [PreeditPresentation.EDITOR_COMPOSING] only when a non-modifier
     * hardware key was accepted; a rejected key or a modifier tap keeps the current
     * presentation so nothing is written into the field over selected text.
     */
    fun resolvePresentationAfterHardwareKey(
        current: PreeditPresentation,
        accepted: Boolean,
        isModifierTap: Boolean = false,
    ): PreeditPresentation {
        if (isModifierTap || !accepted) return current
        return PreeditPresentation.EDITOR_COMPOSING
    }

    /**
     * A restart of the same field while the keyboard is shown and holding a code in
     * the floating label keeps the code, without looking at time or cursor. Another
     * field, a non-restarting start, or a hidden keyboard drops it.
     */
    fun shouldKeepFloatingCompositionOnRestart(
        restarting: Boolean,
        hasFloatingPreedit: Boolean,
        sameEditor: Boolean,
        inputViewShown: Boolean,
    ): Boolean = restarting && hasFloatingPreedit && sameEditor && inputViewShown

    private fun rangesOverlap(left: TextUnitRange, right: TextUnitRange): Boolean {
        return left.start < right.endExclusive && right.start < left.endExclusive
    }
}

internal enum class HostSelectionUpdateOutcome {
    OWN_CURRENT,
    OWN_STALE,
    EXTERNAL,
}

/**
 * Tracks `InputConnection` commits and composing-span mutations we initiated so
 * delayed Binder `onUpdateSelection` callbacks from our own edits are not
 * mistaken for external taps, and editors that omit `candidatesStart/End`
 * continue composing until the caret actually leaves our expected position.
 */
internal class KeytaoHostComposingTracker {
    private data class ExpectedSelectionUpdate(
        val selStart: Int,
        val selEnd: Int,
        val spanStart: Int,
        val spanEnd: Int,
        val delta: Int,
        val spanLength: Int,
        val composing: Boolean,
    )

    private var selStart: Int = -1
    private var selEnd: Int = -1
    var spanStart: Int = -1
        private set
    var spanEnd: Int = -1
        private set
    private val pending = ArrayDeque<ExpectedSelectionUpdate>()

    fun reset(initialSelStart: Int = -1, initialSelEnd: Int = -1) {
        selStart = initialSelStart
        selEnd = initialSelEnd
        spanStart = -1
        spanEnd = -1
        pending.clear()
    }

    fun onCommit(textLength: Int, deleteBefore: Int = 0) {
        val hadSpan = spanStart >= 0 && spanEnd >= spanStart
        val base = when {
            hadSpan -> spanStart
            selStart >= 0 && selEnd >= 0 -> minOf(selStart, selEnd)
            else -> -1
        }
        val oldCaret = when {
            selStart >= 0 -> selStart
            hadSpan -> spanEnd
            else -> -1
        }
        spanStart = -1
        spanEnd = -1
        if (base >= 0) {
            val newCaret = (base - deleteBefore + textLength).coerceAtLeast(0)
            val delta = if (oldCaret >= 0) newCaret - oldCaret else textLength - deleteBefore
            selStart = newCaret
            selEnd = newCaret
            enqueue(
                ExpectedSelectionUpdate(
                    selStart = newCaret,
                    selEnd = newCaret,
                    spanStart = -1,
                    spanEnd = -1,
                    delta = delta,
                    spanLength = 0,
                    composing = false,
                ),
            )
        } else {
            enqueue(
                ExpectedSelectionUpdate(
                    selStart = -1,
                    selEnd = -1,
                    spanStart = -1,
                    spanEnd = -1,
                    delta = textLength - deleteBefore,
                    spanLength = 0,
                    composing = false,
                ),
            )
        }
    }

    fun onClearComposing() = onCommit(textLength = 0)

    fun onSetComposing(textLength: Int, caretUtf16: Int = textLength) {
        val clampedCaret = caretUtf16.coerceIn(0, textLength)
        val hadSpan = spanStart >= 0 && spanEnd >= spanStart
        val base = when {
            hadSpan -> spanStart
            selStart >= 0 && selEnd >= 0 -> minOf(selStart, selEnd)
            else -> -1
        }
        val oldCaret = when {
            selStart >= 0 -> selStart
            hadSpan -> spanEnd
            else -> -1
        }
        if (base >= 0) {
            val newSpanEnd = base + textLength
            val newCaret = base + clampedCaret
            val delta = if (oldCaret >= 0) newCaret - oldCaret else clampedCaret
            spanStart = base
            spanEnd = newSpanEnd
            selStart = newCaret
            selEnd = newCaret
            enqueue(
                ExpectedSelectionUpdate(
                    selStart = newCaret,
                    selEnd = newCaret,
                    spanStart = base,
                    spanEnd = newSpanEnd,
                    delta = delta,
                    spanLength = textLength,
                    composing = true,
                ),
            )
        } else {
            enqueue(
                ExpectedSelectionUpdate(
                    selStart = -1,
                    selEnd = -1,
                    spanStart = -1,
                    spanEnd = -1,
                    delta = clampedCaret,
                    spanLength = textLength,
                    composing = true,
                ),
            )
        }
    }

    fun onUpdateSelection(
        oldSelStart: Int,
        oldSelEnd: Int,
        newSelStart: Int,
        newSelEnd: Int,
        candidatesStart: Int,
        candidatesEnd: Int,
        hostComposing: Boolean,
    ): HostSelectionUpdateOutcome {
        var matchIndex = pending.indexOfFirst { expected ->
            matches(expected, oldSelStart, oldSelEnd, newSelStart, newSelEnd, candidatesStart, candidatesEnd)
        }
        if (matchIndex < 0 &&
            newSelStart >= 0 &&
            newSelStart == newSelEnd &&
            oldSelStart >= 0 &&
            oldSelStart == oldSelEnd &&
            !(candidatesStart >= 0 && candidatesEnd > candidatesStart)
        ) {
            val observedDelta = newSelStart - oldSelStart
            var cumulativeDelta = 0
            for (i in pending.indices) {
                val expected = pending[i]
                if (expected.composing || expected.selStart >= 0) break
                cumulativeDelta += expected.delta
                if (i > 0 && cumulativeDelta == observedDelta) {
                    matchIndex = i
                    break
                }
            }
        }
        if (matchIndex >= 0) {
            val matched = pending[matchIndex]
            repeat(matchIndex + 1) { pending.removeFirst() }
            if (pending.isNotEmpty()) {
                return HostSelectionUpdateOutcome.OWN_STALE
            }
            selStart = newSelStart
            selEnd = newSelEnd
            if (hostComposing) {
                if (candidatesStart >= 0 && candidatesEnd >= candidatesStart) {
                    spanStart = candidatesStart
                    spanEnd = candidatesEnd
                } else if (matched.composing && matched.spanStart >= 0 && newSelStart < matched.spanEnd) {
                    // Editor (e.g. InputFilter) rejected or truncated composing text without moving caret out.
                    spanStart = matched.spanStart
                    spanEnd = newSelStart.coerceAtLeast(matched.spanStart)
                }
            } else {
                spanStart = -1
                spanEnd = -1
            }
            return HostSelectionUpdateOutcome.OWN_CURRENT
        }
        if (!hostComposing) {
            pending.clear()
            selStart = newSelStart
            selEnd = newSelEnd
            spanStart = -1
            spanEnd = -1
            return HostSelectionUpdateOutcome.EXTERNAL
        }
        if (!KeytaoEditorPolicy.shouldAbandonCompositionOnSelectionUpdate(
                hostComposing = true,
                newSelStart = newSelStart,
                newSelEnd = newSelEnd,
                candidatesStart = candidatesStart,
                candidatesEnd = candidatesEnd,
            )
        ) {
            pending.clear()
            selStart = newSelStart
            selEnd = newSelEnd
            spanStart = candidatesStart
            spanEnd = candidatesEnd
            return HostSelectionUpdateOutcome.OWN_CURRENT
        }
        pending.clear()
        return HostSelectionUpdateOutcome.EXTERNAL
    }

    private fun enqueue(update: ExpectedSelectionUpdate) {
        if (pending.size >= 32) pending.removeFirst()
        pending.addLast(update)
    }

    private fun matches(
        expected: ExpectedSelectionUpdate,
        oldSelStart: Int,
        oldSelEnd: Int,
        newSelStart: Int,
        newSelEnd: Int,
        candidatesStart: Int,
        candidatesEnd: Int,
    ): Boolean {
        if (newSelStart < 0 || newSelStart != newSelEnd) return false
        if (!expected.composing) {
            if (candidatesStart >= 0 && candidatesEnd > candidatesStart) return false
            return if (expected.selStart >= 0) {
                newSelStart == expected.selStart
            } else {
                oldSelStart >= 0 && oldSelStart == oldSelEnd && (newSelStart - oldSelStart) == expected.delta
            }
        }
        if (candidatesStart >= 0 && candidatesEnd >= candidatesStart) {
            if (newSelStart !in candidatesStart..candidatesEnd) return false
            if (expected.spanStart >= 0 && candidatesStart != expected.spanStart) return false
            return (candidatesEnd - candidatesStart) == expected.spanLength ||
                (expected.selStart >= 0 && newSelStart == expected.selStart)
        }
        if (expected.selStart >= 0 && newSelStart == expected.selStart) return true
        if (expected.selStart < 0 && oldSelStart >= 0 && oldSelStart == oldSelEnd &&
            (newSelStart - oldSelStart) == expected.delta
        ) {
            return true
        }
        // InputFilter or custom editor that omits candidate spans and leaves the caret
        // unchanged inside our composing span.
        return expected.spanStart >= 0 &&
            oldSelStart == newSelStart &&
            oldSelEnd == newSelEnd &&
            newSelStart in expected.spanStart..expected.spanEnd
    }
}
