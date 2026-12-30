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

        // 5. Floating keyboard in middle of screen + moved horizontally -> card follows both X and Y
        val floating = resolveQuickAddCardPlacement(
            windowHeight = 2000,
            safeTopInset = 60,
            anchorTopInWindow = 900,
            anchorHeight = 600,
            cardHeight = 140,
            marginPx = 16,
            windowWidth = 1080,
            anchorLeftInWindow = 320,
            anchorWidth = 680,
            cardWidth = 800,
        )
        assertEquals(884, floating.cardBottom)
        assertEquals(744, floating.cardTop)
        assertEquals(120, floating.xOffsetFromCenter)

        // Moved further left near edge -> clamped inside window margins
        val floatingLeft = resolveQuickAddCardPlacement(
            windowHeight = 2000,
            safeTopInset = 60,
            anchorTopInWindow = 1050,
            anchorHeight = 600,
            cardHeight = 140,
            marginPx = 16,
            windowWidth = 1080,
            anchorLeftInWindow = 20,
            anchorWidth = 680,
            cardWidth = 800,
        )
        assertEquals(1034, floatingLeft.cardBottom)
        assertEquals(-124, floatingLeft.xOffsetFromCenter)
    }

    @Test
    fun `hostInputGate blocks all host InputConnection writes while word card is open`() {
        val hostCalls = mutableListOf<String>()
        val hostIc = java.lang.reflect.Proxy.newProxyInstance(
            android.view.inputmethod.InputConnection::class.java.classLoader,
            arrayOf(android.view.inputmethod.InputConnection::class.java),
        ) { _, method, args ->
            hostCalls.add(method.name)
            when (method.returnType) {
                Boolean::class.javaPrimitiveType -> true
                else -> null
            }
        } as android.view.inputmethod.InputConnection

        var cardOpen = true
        var cardText = ""
        val gate = KeytaoHostInputGate(
            isSearchActive = { false },
            onSearchAppend = {},
            isWordCardActive = { cardOpen },
            onWordCardAppend = { cardText += it },
            onWordCardDeleteBefore = { n, orig ->
                cardText = KeytaoHostInputGate.applyDeleteBeforeToQuery(cardText, n, orig)
            },
        )

        assertNull(gate.hostConnection(hostIc))
        assertFalse(gate.allowsHostKeyEvent())
        assertTrue(gate.commitText(hostIc, "高铁站"))
        assertTrue(gate.commitSearchResult(hostIc, "🚄"))
        assertTrue(gate.applyEngineState(hostIc, 0, null, "好") { it.commitText("LEAK", 1) })
        assertTrue(gate.applyEngineState(hostIc, 1, "好", "站") { it.commitText("LEAK", 1) })
        assertFalse(gate.setVoiceComposingText(hostIc, "语音"))
        assertFalse(gate.commitVoiceText(hostIc, "语音"))
        assertFalse(gate.commitLineBreak(hostIc))
        assertFalse(gate.finishComposingText(hostIc))
        assertFalse(gate.deleteSurroundingText(hostIc, 1, 0))
        assertFalse(gate.deleteSurroundingTextInCodePoints(hostIc, 1, 0))
        assertFalse(gate.setSelection(hostIc, 0, 0))
        assertFalse(gate.performEditorAction(hostIc, 0))
        assertFalse(gate.performContextMenuAction(hostIc, 0))
        assertFalse(gate.clearMetaKeyStates(hostIc, 0))
        assertEquals("高铁站🚄站", cardText)
        assertTrue("Host InputConnection must receive zero calls while word card is open, got $hostCalls", hostCalls.isEmpty())

        cardOpen = false
        assertTrue(gate.allowsHostKeyEvent())
        assertTrue(gate.hostConnection(hostIc) === hostIc)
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

    @Test
    fun `word card owns all input via hostInputGate and closes on lifecycle and modal changes`() {
        val serviceSource = java.io.File("src/main/kotlin/ink/rea/keytao_app/KeytaoInputMethodService.kt").readText()
        // 1. Single gate: hostInputGate must know about quickAddPopup
        val gateDecl = serviceSource.substringAfter("private val hostInputGate = KeytaoHostInputGate(").substringBefore("override fun onCreate(")
        assertTrue("hostInputGate must gate quickAddPopup", gateDecl.contains("isWordCardActive"))

        // 2. Hardware keys, backspace gesture, chord, rime input, clipboard media must not leak to host
        val onKeyDownBody = serviceSource.substringAfter("override fun onKeyDown(").substringBefore("override fun onKeyUp(")
        assertTrue("onKeyDown must handle word card before passKeyDownToHost", onKeyDownBody.substringBefore("passKeyDownToHost").contains("quickAddPopup?.isShowing"))
        val gestureBody = serviceSource.substringAfter("private fun handleBackspaceGesture(").substringBefore("private fun updateBackspaceSelection(")
        assertTrue("handleBackspaceGesture must guard quickAddPopup", gestureBody.contains("quickAddPopup?.isShowing"))
        val allowsChordBody = serviceSource.substringAfter("override fun allowsChordInput()").substringBefore("private fun passKeyDownToHost(")
        assertTrue("allowsChordInput must exclude quickAddPopup?.isEditingCode", allowsChordBody.contains("quickAddPopup?.isEditingCode"))
        val rimeInputBody = serviceSource.substringAfter("private fun handleRimeInput(").substringBefore("private val rimeKeySink")
        assertTrue("handleRimeInput must route code edits to quickAddPopup", rimeInputBody.contains("quickAddPopup?.isEditingCode"))
        val editActionBody = serviceSource.substringAfter("private fun handleEditAction(").substringBefore("private fun handleCompositionEditAction(")
        assertTrue("handleEditAction must accept pasteText while quickAddPopup is showing", editActionBody.substringBefore("if (emojiSearchQuery != null)").contains("pasteText"))

        // 3. Opening search, AI panel, or voice closes the card
        val openAiBody = serviceSource.substringAfter("private fun openAiPanel(").substringBefore("override fun onKeyCommand(")
        assertTrue("openAiPanel must dismiss quickAddPopup", openAiBody.contains("dismissQuickAddPopup()"))
        val searchBody = serviceSource.substringAfter("override fun onEmojiSearchRequested(").substringBefore("override fun onUnifiedSearchClearQuery(")
        assertTrue("onEmojiSearchRequested(true) must dismiss quickAddPopup", searchBody.contains("dismissQuickAddPopup()"))
        val voiceBody = serviceSource.substringAfter("override fun onVoiceInputRequested(").substringBefore("private fun commitCompositionBeforeDirectInput(")
        assertTrue("onVoiceInputRequested must dismiss quickAddPopup", voiceBody.contains("dismissQuickAddPopup()"))

        // 4. Lifecycle: onStartInput, onFinishInput, onDestroy, onConfigurationChanged all close the card
        val onStartInputBody = serviceSource.substringAfter("override fun onStartInput(").substringBefore("private fun editorIdentity(")
        assertTrue("onStartInput must dismiss quickAddPopup on field change", onStartInputBody.contains("dismissQuickAddPopup()"))
        val onFinishInputBody = serviceSource.substringAfter("override fun onFinishInput(").substringBefore("override fun onEvaluateFullscreenMode(")
        assertTrue("onFinishInput must dismiss quickAddPopup", onFinishInputBody.contains("dismissQuickAddPopup()"))
        val onDestroyBody = serviceSource.substringAfter("override fun onDestroy(").substringBefore("override fun onCreateInputView(")
        assertTrue("onDestroy must dismiss quickAddPopup", onDestroyBody.contains("dismissQuickAddPopup()"))
        val onConfigBody = serviceSource.substringAfter("override fun onConfigurationChanged(").substringBefore("private fun markPresentationLoad(")
        assertTrue("onConfigurationChanged must dismiss quickAddPopup", onConfigBody.contains("dismissQuickAddPopup()"))
        assertTrue(
            "onConfigurationChanged must dismiss quickAddPopup before super.onConfigurationChanged (Small 4)",
            onConfigBody.indexOf("dismissQuickAddPopup()") in 0 until onConfigBody.indexOf("super.onConfigurationChanged"),
        )

        // 5. Small 1 & Small 7: pasteSuggestionText accepted and hardware Shift toggles language while word card is open
        val cardEditBranch = editActionBody.substringBefore("if (emojiSearchQuery != null)")
        assertTrue("handleEditAction must accept pasteSuggestionText while word card is open (Small 1)", cardEditBranch.contains("pasteSuggestionText"))
        val onKeyUpCardBranch = serviceSource
            .substringAfter("override fun onKeyUp(")
            .substringBefore("private fun logHardwareDevice(")
            .substringAfter("if (quickAddPopup?.isShowing == true) {")
            .substringBefore("if (emojiSearchQuery != null) {")
        assertTrue("onKeyUp must allow hardware Shift tap to toggle language while word card is open (Small 7)", onKeyUpCardBranch.contains("if (shift) handleMode(null)"))

        // 6. Decision 3: single shared close cleanup helper used by dismissQuickAddPopup, onDismissed, and failed show
        val dismissHelper = serviceSource.substringAfter("private fun dismissQuickAddPopup()").substringBefore("private fun drainPendingWordCardPlan()")
        val onDismissedCallback = serviceSource.substringAfter("onDismissed = {").substringBefore("popupRef = popup")
        assertTrue(dismissHelper.contains("clearCompositionAndFinishQuickAddDismiss"))
        assertTrue(onDismissedCallback.contains("clearCompositionAndFinishQuickAddDismiss"))
    }

    @Test
    fun `pending word card waits for same field visibility, drops on field change, and gate requires real visibility`() {
        val queue = PendingWordCardQueue<String>()
        val plan = WordCardActionPlan.OpenAddCard("keytao", "keytao", "高铁站", "gtz")

        // Asked while hidden -> waits while window stays hidden
        queue.enqueue(plan, "fieldA")
        assertTrue(queue.hasPending())
        assertNull(queue.drainIfReady(currentField = "fieldA", windowReallyVisible = false))
        assertTrue(queue.hasPending())

        // Window becomes really visible for the same field -> opens once
        assertEquals(plan, queue.drainIfReady(currentField = "fieldA", windowReallyVisible = true))
        assertFalse(queue.hasPending())

        // Asked while hidden, then field changes before window shows -> dropped
        queue.enqueue(plan, "fieldA")
        queue.onFieldChanged("fieldB")
        assertFalse(queue.hasPending())
        assertNull(queue.drainIfReady(currentField = "fieldB", windowReallyVisible = true))

        // Gate depends on real visibility, never a sticky flag alone
        assertTrue(isWordCardReallyVisible(popupShowing = true, isInputViewShown = true, anchorAttached = true, anchorShown = true, hasWindowToken = true))
        assertFalse(isWordCardReallyVisible(popupShowing = true, isInputViewShown = false, anchorAttached = true, anchorShown = true, hasWindowToken = true))
        assertFalse(isWordCardReallyVisible(popupShowing = true, isInputViewShown = true, anchorAttached = true, anchorShown = false, hasWindowToken = true))
        assertFalse(isWordCardReallyVisible(popupShowing = true, isInputViewShown = true, anchorAttached = false, anchorShown = true, hasWindowToken = true))
        assertFalse(isWordCardReallyVisible(popupShowing = true, isInputViewShown = true, anchorAttached = true, anchorShown = true, hasWindowToken = false))
    }

    @Test
    fun `floating anchor at top edge stays at top and status bar inset guards cursor avoidance`() {
        // Small 2: anchorTopInWindow == 0 must NOT jump to bottom of window
        val atTop = resolveQuickAddCardPlacement(
            windowHeight = 2000,
            safeTopInset = 80,
            anchorTopInWindow = 0,
            anchorHeight = 600,
            cardHeight = 140,
            marginPx = 16,
        )
        assertEquals(80, atTop.cardTop)
        assertEquals(220, atTop.cardBottom)

        // Small 3: cursor line near top with status bar/cutout inset (safeTopInset = 120) must not move card into cutout
        val nearStatusBar = resolveQuickAddCardPlacement(
            windowHeight = 2000,
            safeTopInset = 120,
            anchorTopInWindow = 1200,
            anchorHeight = 800,
            cardHeight = 150,
            marginPx = 16,
            cursorLineTop = 200,
            cursorLineBottom = 260,
        )
        assertFalse("Card must not move into status bar/cutout region", nearStatusBar.movedAboveCursorLine)
        assertTrue("Card top must stay at or below safeTopInset", nearStatusBar.cardTop >= 120)

        val popupSource = java.io.File("src/main/kotlin/ink/rea/keytao_app/KeytaoQuickAddPopup.kt").readText()
        assertTrue(
            "computePlacement must read status bar / display cutout insets (Small 3)",
            popupSource.contains("rootWindowInsets") && popupSource.contains("displayCutout"),
        )
    }
}
