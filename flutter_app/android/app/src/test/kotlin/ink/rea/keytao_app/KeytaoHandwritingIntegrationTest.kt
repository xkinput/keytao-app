package ink.rea.keytao_app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * Verifies Android wiring invariants for Rules 1–10 and Android-specific requirements
 * across `KeytaoKeyboardView.kt`, `KeytaoInputMethodService.kt`, and `KeytaoNativeBridge.kt`.
 */
class KeytaoHandwritingIntegrationTest {
    private fun viewSource(): String =
        File("src/main/kotlin/ink/rea/keytao_app/KeytaoKeyboardView.kt").readText()

    private fun serviceSource(): String =
        File("src/main/kotlin/ink/rea/keytao_app/KeytaoInputMethodService.kt").readText()

    private fun bridgeSource(): String =
        File("src/main/kotlin/ink/rea/keytao_app/KeytaoNativeBridge.kt").readText()

    @Test
    fun `rule 1 multiple pads only first writes and normal keyboards do only one draw check`() {
        val view = viewSource()
        val syncBody = view
            .substringAfter("private fun syncHandwritingPadSurface()")
            .substringBefore("private fun updateHandwritingGestureExclusion(")
        assertTrue(
            "only the first handwriting key index is active",
            syncBody.contains("keyRects.indexOfFirst { it.spec.action.type == KeyCommandTypes.HANDWRITING }"),
        )
        val drawKeyBody = view
            .substringAfter("private fun drawKey(")
            .substringBefore("private fun drawKeyContent(")
        assertTrue(
            "drawKey guards handwriting drawing behind single activeHandwritingPadIndex >= 0 check",
            drawKeyBody.contains("if (activeHandwritingPadIndex >= 0 && key.action.type == KeyCommandTypes.HANDWRITING)"),
        )
        val beginKeyTouchBody = view
            .substringAfter("private fun beginKeyTouch(")
            .substringBefore("private fun registerLongPress(")
        assertTrue(
            "beginKeyTouch rejects handwriting keys so no popup/sound/vibration/long-press occurs",
            beginKeyTouchBody.contains("if (key.spec.action.type == KeyCommandTypes.HANDWRITING) return false"),
        )
    }

    @Test
    fun `rule 2 historical points used on move and only dirty rect invalidated`() {
        val view = viewSource()
        val moveBody = view
            .substringAfter("private fun handleHandwritingPadMove(")
            .substringBefore("private fun handleHandwritingPadPointerUp(")
        assertTrue("uses event.historySize", moveBody.contains("event.historySize"))
        assertTrue("uses getHistoricalX", moveBody.contains("event.getHistoricalX("))
        assertTrue("uses getHistoricalY", moveBody.contains("event.getHistoricalY("))
        assertTrue("invalidates only dirty pad rect", moveBody.contains("invalidateDirtyHandwritingPadRect()"))
    }

    @Test
    fun `rule 3 ACTION_CANCEL maps to strokeCancel and systemGestureExclusionRects tracks pad visibility`() {
        val view = viewSource()
        val cancelBody = view
            .substringAfter("private fun handleHandwritingPadCancel()")
            .substringBefore("private fun invalidateHandwritingPad()")
        assertTrue("ACTION_CANCEL calls onHandwritingStrokeCancel", cancelBody.contains("onHandwritingStrokeCancel()"))
        assertTrue("systemGestureExclusionRects updated on API 29+", view.contains("systemGestureExclusionRects ="))
    }

    @Test
    fun `rule 4 handwriting candidates supersede AI row and clipboard suggestions`() {
        val view = viewSource()
        val service = serviceSource()
        val barContent = view
            .substringAfter("private fun candidateBarContent(): CandidateBarContent")
            .substringBefore("private fun isSearchComposingChinese(): Boolean")
        val hwIdx = barContent.indexOf("handwritingCandidates.isNotEmpty() -> CandidateBarContent.CANDIDATES")
        val clipIdx = barContent.indexOf("CLIPBOARD_SUGGESTION")
        val aiIdx = barContent.indexOf("POST_COMMIT_AI")
        assertTrue("handwriting candidates precede clipboard suggestions", hwIdx in 0 until clipIdx)
        assertTrue("handwriting candidates precede post-commit AI", hwIdx in 0 until aiIdx)

        val canUseCloud = service
            .substringAfter("private fun canUseCloudBar(): Boolean")
            .substringBefore("private fun dismissPostCommitPrediction(")
        assertTrue(
            "canUseCloudBar suppresses AI while handwriting candidates or strokes are active",
            canUseCloud.contains("handwritingController.hasActiveCandidates || handwritingController.hasActiveStrokesOrWait"),
        )
    }

    @Test
    fun `rule 5 holding backspace pops strokes first then deletes text and keys route through beforeKeyCommit`() {
        val service = serviceSource()
        val bsBody = service
            .substringAfter("private fun handleBackspace()")
            .substringBefore("private fun handleBackspaceGesture(")
        assertTrue("handleBackspace consults handwritingController.onBackspace first", bsBody.contains("handwritingController.onBackspace()"))

        val bsGestureBody = service
            .substringAfter("private fun handleBackspaceGesture(")
            .substringBefore("private fun updateBackspaceSelection(")
        assertTrue(
            "holding backspace repeat (delete/deleteSegment) pops handwriting strokes before editor deletion",
            bsGestureBody.contains("handwritingController.hasActiveStrokesOrWait") &&
                bsGestureBody.contains("handwritingController.onBackspace()"),
        )

        val view = viewSource()
        val dispatchBody = view
            .substringAfter("private fun dispatchKeyCommand(")
            .substringBefore("private fun executeKeyCommandNow(")
        assertTrue("dispatchKeyCommand checks onBeforeHandwritingKeyAction", dispatchBody.contains("onBeforeHandwritingKeyAction"))
    }

    @Test
    fun `rule 6 own handwriting commits and replaces are recognized by hostComposingTracker while external moves invalidateReplace`() {
        // Prove KeytaoHostComposingTracker distinguishes our own commit & replace from an external cursor move.
        val tracker = KeytaoHostComposingTracker()
        tracker.reset(10, 10)

        // 1. Own handwriting commit of "你" (len 1): caret moves 10 -> 11
        tracker.onCommit(textLength = 1, deleteBefore = 0)
        val ownCommitOutcome = tracker.onUpdateSelection(
            oldSelStart = 10,
            oldSelEnd = 10,
            newSelStart = 11,
            newSelEnd = 11,
            candidatesStart = -1,
            candidatesEnd = -1,
            hostComposing = false,
        )
        assertEquals(HostSelectionUpdateOutcome.OWN_CURRENT, ownCommitOutcome)

        // 2. Own handwriting replace "你" -> "您好" (delete 1, insert 2): caret moves 11 -> 12
        tracker.onCommit(textLength = 2, deleteBefore = 1)
        val ownReplaceOutcome = tracker.onUpdateSelection(
            oldSelStart = 11,
            oldSelEnd = 11,
            newSelStart = 12,
            newSelEnd = 12,
            candidatesStart = -1,
            candidatesEnd = -1,
            hostComposing = false,
        )
        assertEquals(HostSelectionUpdateOutcome.OWN_CURRENT, ownReplaceOutcome)

        // 3. User taps elsewhere in field: caret jumps 12 -> 3 -> EXTERNAL -> calls invalidateReplace!
        val externalOutcome = tracker.onUpdateSelection(
            oldSelStart = 12,
            oldSelEnd = 12,
            newSelStart = 3,
            newSelEnd = 3,
            candidatesStart = -1,
            candidatesEnd = -1,
            hostComposing = false,
        )
        assertEquals(HostSelectionUpdateOutcome.EXTERNAL, externalOutcome)

        // Verify service wires onUpdateSelection EXTERNAL -> onExternalSelectionChanged,
        // and replaceHandwritingText records hostComposingTracker.onCommit
        val service = serviceSource()
        val selBody = service
            .substringAfter("override fun onUpdateSelection(")
            .substringBefore("private fun abandonCompositionAfterExternalEdit(")
        assertTrue(
            "onUpdateSelection calls handwritingController.onExternalSelectionChanged on EXTERNAL",
            selBody.contains("selectionOutcome == HostSelectionUpdateOutcome.EXTERNAL") &&
                selBody.contains("handwritingController.onExternalSelectionChanged()"),
        )
        val replaceBody = service
            .substringAfter("private fun replaceHandwritingText(")
            .substringBefore("private fun commitDirect(")
        assertTrue(
            "replaceHandwritingText updates hostComposingTracker.onCommit",
            replaceBody.contains("hostComposingTracker.onCommit(insertText.length, deletedUtf16)"),
        )
    }

    @Test
    fun `android memory limit onTrimMemory and onLowMemory unload model and download runs on dedicated worker`() {
        val service = serviceSource()
        val trimBody = service
            .substringAfter("override fun onTrimMemory(level: Int)")
            .substringBefore("override fun onLowMemory()")
        assertTrue("onTrimMemory unloads handwriting model", trimBody.contains("handwritingController.onMemoryWarning()"))

        val lowBody = service
            .substringAfter("override fun onLowMemory()")
            .substringBefore("private fun logStartInput(")
        assertTrue("onLowMemory unloads handwriting model", lowBody.contains("handwritingController.onMemoryWarning()"))

        assertTrue(
            "blocking download uses dedicated handwritingDownloadExecutor separate from status polling ioExecutor",
            service.contains("handwritingDownloadExecutor.execute") &&
                service.contains("KeytaoNativeBridge.handwritingModelDownload(dataDir)") &&
                service.contains("ioExecutor.execute") &&
                service.contains("KeytaoNativeBridge.handwritingModelStatus(dataDir)"),
        )
    }

    @Test
    fun `rule 10 screen reader exposes non-trapping pad and download button labels`() {
        val view = viewSource()
        val a11yBody = view
            .substringAfter("private fun buildAccessibilityTargets(): List<AccessibilityTarget>")
            .substringBefore("private fun flickAccessibilityActions(")
        assertTrue("pad node is non-clickable so TalkBack does not trap focus", a11yBody.contains("clickable = false"))
        assertTrue("download button uses contract accessibility label", a11yBody.contains("handwritingUiState.buttonAccessibilityLabel"))
        assertTrue("pad fallback accessibility label is 手写区", a11yBody.contains("\"手写区\""))
    }

    @Test
    fun `all 20 JNI handwriting declarations exist in KeytaoNativeBridge matching frozen contract`() {
        val bridge = bridgeSource()
        val expected = listOf(
            "nativeHandwritingLoadFile(",
            "nativeHandwritingLoadBytes(",
            "nativeHandwritingIsLoaded(",
            "nativeHandwritingUnload(",
            "nativeHandwritingRecognize(",
            "nativeHandwritingModelStatus(",
            "nativeHandwritingModelDownload(",
            "nativeHandwritingModelCancel(",
            "nativeHandwritingSessionCreate(",
            "nativeHandwritingSessionDestroy(",
            "nativeHandwritingSessionStrokeDown(",
            "nativeHandwritingSessionStrokeUp(",
            "nativeHandwritingSessionStrokeCancel(",
            "nativeHandwritingSessionRecognitionResult(",
            "nativeHandwritingSessionTimerFired(",
            "nativeHandwritingSessionSelectCandidate(",
            "nativeHandwritingSessionBackspace(",
            "nativeHandwritingSessionBeforeKeyCommit(",
            "nativeHandwritingSessionInvalidateReplace(",
            "nativeHandwritingSessionReset(",
            "nativeHandwritingSessionState(",
        )
        for (decl in expected) {
            assertTrue("missing JNI declaration: $decl", bridge.contains(decl))
        }
    }
}
