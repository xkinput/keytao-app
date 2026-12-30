package ink.rea.keytao_app

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * Failing proof tests for the second review of `feat/android-ai-row` (after merging `integration/next`).
 * Proofs 1-3 and 5 are taken verbatim from the second review; proof 4 is updated for real visibility
 * (`isInputViewShown` + anchor shown) and proof 6 is updated for Main Session Decision 6 (clipboard vs AI).
 */
class KeytaoAiRowSecondReviewProofTest {
    private fun viewSource(): String =
        File("src/main/kotlin/ink/rea/keytao_app/KeytaoKeyboardView.kt").readText()

    private fun serviceSource(): String =
        File("src/main/kotlin/ink/rea/keytao_app/KeytaoInputMethodService.kt").readText()

    private fun popupSource(): String =
        File("src/main/kotlin/ink/rea/keytao_app/KeytaoQuickAddPopup.kt").readText()

    private fun themeSource(): String =
        File("src/main/kotlin/ink/rea/keytao_app/KeytaoTheme.kt").readText()

    @Test
    fun proof1_textWidthCachesInvalidateOnCandidateFontScaleAndSystemFontScale() {
        val view = viewSource()
        val ensureInline = view
            .substringAfter("private fun ensureInlineCandidateMeasurements(")
            .substringBefore("private fun inlineCandidateLayout(")
        val ensureAi = view
            .substringAfter("private fun ensureAiChipMeasurements(")
            .substringBefore("private fun buildAiChipRects(")
        val updateConfig = view
            .substringAfter("fun updateConfig(")
            .substringBefore("fun currentConfig(")

        // 1a. Inline candidate measurement cache must account for config.candidateFontScale and system scaledDensity
        //     (or updateConfig must invalidate cachedInlineCandSignature/cachedInlineCandItems).
        val inlineTracksConfigScale = ensureInline.contains("candidateFontScale") ||
            updateConfig.contains("cachedInlineCand")
        assertTrue(
            "ensureInlineCandidateMeasurements goes stale when config.candidateFontScale changes in updateConfig",
            inlineTracksConfigScale,
        )
        assertTrue(
            "ensureInlineCandidateMeasurements must key on scaledDensity (system larger text)",
            ensureInline.contains("scaledDensity"),
        )

        // 1b. AI chip measurement cache must key on scaledDensity (system larger text), because KeytaoThemeResolver
        //     returns the same cached KeytaoImeTheme instance across fontScale changes and chipH uses dp, not sp.
        val theme = themeSource()
        val themeSig = theme
            .substringAfter("private fun resolveLocked(")
            .substringBefore("fun invalidate(")
        val aiTracksSystemFontScale = ensureAi.contains("scaledDensity") || themeSig.contains("fontScale")
        assertTrue(
            "ensureAiChipMeasurements goes stale when Android system fontScale / scaledDensity changes",
            aiTracksSystemFontScale,
        )
    }

    @Test
    fun proof2_candidateHorizontalScrollKeepsNextPageButtonAndVisibleIndexesUpdated() {
        val view = viewSource()
        val refreshScroll = view
            .substringAfter("private fun refreshCandidateScrollFrame()")
            .substringBefore("/** Zero-allocation in-place refresh for AI handle drag")
        val candidateUp = view
            .substringAfter("if (candidateTouchActive) {")
            .substringBefore("if (keyboardScrollTouchActive) {")

        // Scrolling right to the end of a multi-page candidate list must still reveal the inline Next Page button
        // (`toolbarRects` / `nextLeft`) and keep `visibleCandidateGlobalIndexes` accurate for expanding the panel.
        val updatesPageButton = refreshScroll.contains("toolbarRects") ||
            refreshScroll.contains("nextLeft") ||
            candidateUp.contains("rebuildInteractiveRects()")
        assertTrue(
            "Horizontal candidate scroll never updates toolbarRects/nextLeft, so the Next Page button never appears after scrolling",
            updatesPageButton,
        )
        val updatesVisibleIndexes = refreshScroll.contains("visibleCandidateGlobalIndexes") ||
            candidateUp.contains("rebuildInteractiveRects()")
        assertTrue(
            "Horizontal candidate scroll leaves visibleCandidateGlobalIndexes stale for the expanded candidate panel",
            updatesVisibleIndexes,
        )
    }

    @Test
    fun proof3_closingWordCardViaCloseButtonClearsOpenRimeComposition() {
        val popup = popupSource()
        val service = serviceSource()

        // Confirm the close button in KeytaoQuickAddPopup calls dismiss() -> onDismissed callback.
        assertTrue(
            "Word card close button triggers dismiss() -> onDismissed",
            popup.contains("setOnClickListener { if (!busy) dismiss() }"),
        )
        val onDismissedBody = service
            .substringAfter("onDismissed = {")
            .substringBefore("popupRef = popup")

        // When the user taps × on the word card while composing Chinese in 词条, onDismissed must clear
        // the open Rime composition so it cannot leak into the host App on the next keystroke.
        assertTrue(
            "showQuickAddPopup's onDismissed callback must clear open Rime composition (engine.clearComposition)",
            onDismissedBody.contains("clearComposition"),
        )
    }

    @Test
    fun proof4_wordCardClosesOnWindowHiddenAndGatesOnRealWindowVisibility() {
        val service = serviceSource()
        val onWindowHiddenBody = service
            .substringAfter("override fun onWindowHidden()")
            .substringBefore("override fun onTrimMemory(")
        val onWindowShownBody = service
            .substringAfter("override fun onWindowShown()")
            .substringBefore("override fun onWindowHidden(")
        val showOrQueueBody = service
            .substringAfter("private fun showOrQueueWordCard(")
            .substringBefore("private fun showQuickAddPopup(")
        val wordCardGateSection = service
            .substringAfter("private fun isWordCardAnchorVisible(", missingDelimiterValue = "")
            .substringBefore("private fun dismissQuickAddPopup(", missingDelimiterValue = "")

        // 4a. onWindowHidden must close quickAddPopup so hostInputGate cannot remain closed while keyboard is hidden.
        assertTrue(
            "onWindowHidden must call dismissQuickAddPopup() so hostInputGate cannot stay closed",
            onWindowHiddenBody.contains("dismissQuickAddPopup()"),
        )

        // 4b. The word card visibility gate must depend on real visibility (`isInputViewShown` and anchor `isShown`),
        //     not only `windowToken` or the sticky `inputViewShown` flag.
        val combinedGate = showOrQueueBody + "\n" + wordCardGateSection
        assertTrue(
            "Word card visibility gate must check real isInputViewShown",
            combinedGate.contains("isInputViewShown"),
        )
        assertTrue(
            "Word card visibility gate must check that the anchor view is really shown (isShown)",
            combinedGate.contains("isShown"),
        )

        // 4c. A card queued while hidden waits until onWindowShown for the same field.
        assertTrue(
            "onWindowShown must drain a pending word card queued while the window was hidden",
            onWindowShownBody.contains("drainPendingWordCardPlan()"),
        )
    }

    @Test
    fun proof5_predictionUpdateDoesNotWipeStatusUndoBannerOrLeakStaleUndoAction() {
        val view = viewSource()
        val updateStateBody = view
            .substringAfter("fun updateState(fullState: KeytaoImeState)")
            .substringBefore("private fun syncAiModelForCurrentLayout(")
        val updateAvailabilityBody = view
            .substringAfter("fun updateAvailability(ready: Boolean, message: String)")
            .substringBefore("fun updateDeploymentHint(")

        // 5a. updateState must not unconditionally wipe statusMessage on idle/post-commit prediction updates
        //     (such as engine.onPredictionChanged delivering AI suggestions 100ms after pin/hide's 4.5s undo banner).
        val unconditionalStatusClear = Regex(
            """if\s*\(\s*schemaReady\s*\)\s*\{\s*removeCallbacks\(hideStatusMessage\)\s*statusMessage\s*=\s*null\s*\}""",
        ).containsMatchIn(updateStateBody)
        assertFalse(
            "updateState unconditionally clears statusMessage on prediction updates, destroying '已置顶 [撤销]' banners",
            unconditionalStatusClear,
        )

        // 5b. Clearing statusMessage in updateState or updateAvailability must also clear statusMessageActionLabel/Callback
        //     (e.g. via dismissStatusMessage()) so a stale '撤销' action never reappears on an unrelated banner.
        assertTrue(
            "updateAvailability must clear statusMessageActionLabel/Callback when overwriting statusMessage",
            updateAvailabilityBody.contains("statusMessageActionLabel = null") ||
                updateAvailabilityBody.contains("dismissStatusMessage()"),
        )
    }

    @Test
    fun proof6_clipboardSuggestionsAndAiRowFollowDecision6Rule() {
        val view = viewSource()
        val service = serviceSource()
        val barContentBody = view
            .substringAfter("private fun candidateBarContent(): CandidateBarContent")
            .substringBefore("private fun isSearchComposingChinese(): Boolean")
        val showClipboardBody = view
            .substringAfter("fun showRecentClipboardSuggestions(")
            .substringBefore("fun clearRecentClipboardSuggestion(")
        val canUseCloudBarBody = service
            .substringAfter("private fun canUseCloudBar(): Boolean")
            .substringBefore("private fun dismissPostCommitPrediction(")
        val commitDirectBody = service
            .substringAfter("private fun commitDirect(")
            .substringBefore("private fun sharedCodePointPrefixLength(")
        val commitVoiceBody = service
            .substringAfter("private fun commitVoiceFinal(")
            .substringBefore("private fun commitDirect(")

        // 6a. Clipboard suggestions take precedence and no AI row is shown while entries are there.
        val clipboardIdx = barContentBody.indexOf("CLIPBOARD_SUGGESTION")
        val aiIdx = barContentBody.indexOf("POST_COMMIT_AI")
        assertTrue(
            "CLIPBOARD_SUGGESTION must precede POST_COMMIT_AI so no AI row shows while entries remain",
            clipboardIdx in 0 until aiIdx,
        )
        assertTrue(
            "canUseCloudBar must suppress AI while clipboard suggestions are present",
            canUseCloudBarBody.contains("clipboardSuggestionsVisible") ||
                canUseCloudBarBody.contains("hasRecentClipboardSuggestions"),
        )

        // 6b. A new copy ends an active AI row so it does not come back after clipboard chips dismiss/expire.
        assertTrue(
            "showRecentClipboardSuggestions must dismiss any active post-commit AI row so it does not resurface",
            showClipboardBody.contains("onDismissPostCommit") &&
                showClipboardBody.contains("onDismissCloudPrediction"),
        )

        // 6c. Writing something else (direct commit, voice) clears clipboard suggestions (while tapping one entry keeps others).
        assertTrue(
            "commitDirect must clear recent clipboard suggestions for non-suggestion direct commits",
            commitDirectBody.contains("clearRecentClipboardSuggestion()"),
        )
        assertTrue(
            "commitVoiceFinal must clear recent clipboard suggestions when voice commits",
            commitVoiceBody.contains("clearRecentClipboardSuggestion()"),
        )
    }
}
