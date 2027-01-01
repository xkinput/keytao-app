package ink.rea.keytao_app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.random.Random

class KeytaoCloudPredictionTest {
    @Test
    fun postCommitSuggestionsDoNotStartComposition() {
        val state = requireNotNull(KeytaoImeState.fromJson(
            """{"prediction":true,"cloud_start":null,"cloud_focused":true,"candidates":[{"text":"你好"}]}""",
        ))
        assertTrue(state.prediction)
        assertTrue(state.cloudFocused)
        assertNull(state.cloudStart)
        assertFalse(state.hasComposition)
        assertTrue(state.nativeCandidates.isEmpty())
        assertEquals(listOf(KeytaoCandidate(0, "你好")), state.cloudCandidates)
    }

    @Test
    fun composingSuggestionsKeepTheirFullPageIndexes() {
        val state = requireNotNull(KeytaoImeState.fromJson(
            """
            {
                "preedit":"ni","cloud_start":1,"cloud_focused":true,
                "candidates":[{"text":"你"},{"text":"你好"},{"text":"你好吗"}],
                "candidatePanel":{"candidates":[{"text":"你"},{"text":"你好"},{"text":"你好吗"}]}
            }
            """,
        ))
        assertTrue(state.hasComposition)
        assertFalse(state.prediction)
        assertTrue(state.cloudFocused)
        assertEquals(1, state.cloudStart)
        assertEquals(listOf("你"), state.nativeCandidates.map { it.text })
        assertEquals(listOf("你"), state.nativeCandidatePanel.candidates.map { it.text })
        assertEquals(listOf(1, 2), state.cloudCandidates.map { it.index })
    }

    @Test
    fun missingPredictionFieldsKeepLegacyCandidates() {
        val state = requireNotNull(KeytaoImeState.fromJson("""{"candidates":[{"text":"你"}]}"""))
        assertTrue(state.hasComposition)
        assertFalse(state.prediction)
        assertFalse(state.cloudFocused)
        assertNull(state.cloudStart)
        assertEquals(state.candidates, state.nativeCandidates)
        assertTrue(state.cloudCandidates.isEmpty())
    }

    private fun composingAiState(
        code: String,
        aiTexts: List<String>,
        nativeCount: Int = 2,
        cloudFocused: Boolean = false,
        highlighted: Int = 0,
        loading: Boolean = false,
    ): KeytaoImeState {
        val native = List(nativeCount) { KeytaoCandidate(it, "候$it") }
        val ai = aiTexts.mapIndexed { idx, text -> KeytaoCandidate(nativeCount + idx, text) }
        val all = native + ai
        return KeytaoImeState(
            preedit = code,
            candidates = all,
            highlightedCandidateIndex = highlighted,
            pageSize = nativeCount.coerceAtLeast(1),
            cloudStart = if (ai.isNotEmpty()) nativeCount else null,
            cloudFocused = cloudFocused,
            predictionLoading = loading,
        )
    }

    private fun postCommitAiState(aiTexts: List<String>): KeytaoImeState {
        val ai = aiTexts.mapIndexed { idx, text -> KeytaoCandidate(idx, text) }
        return KeytaoImeState(
            preedit = "",
            candidates = ai,
            highlightedCandidateIndex = 0,
            pageSize = ai.size.coerceAtLeast(1),
            prediction = true,
            cloudStart = null,
            cloudFocused = true,
        )
    }

    @Test
    fun reportedHeightAndInsetsStayIdenticalAcrossNoAiTypingAiAndPostCommitAi() {
        val hostWidth = 1080
        val hostHeight = 2400
        val keyboardTop = 1620
        val aiLiveBarHeight = 120

        // No AI
        val topNoAi = resolveEffectiveKeyboardTop(keyboardTop, aiLivePanelVisible = false, aiLiveBarTop = null, aiLiveBarHeight = aiLiveBarHeight)
        val insetsNoAi = resolveImeWindowInsets(
            mode = KeyboardLayoutMode.FULL,
            hostWidth = hostWidth,
            hostHeight = hostHeight,
            hasLaidOutKeyboard = true,
            keyboardTop = topNoAi,
            hostWindowY = 0,
            decorHeight = hostHeight,
        )

        // AI while typing (lives inside candidate row, does not move keyboardTop)
        val model = AiCandidateRowModel()
        model.onKey(nowMs = 100L, nextCode = "sj", hasComposition = true)
        model.syncFromEngineState(
            nowMs = 600L,
            state = composingAiState("sj", listOf("时间还没定"), nativeCount = 5),
            rowWidth = 900f,
            candidatesContentWidth = 1200f,
        )
        assertEquals(AiRowMode.OVERLAY_EXPANDED, model.resolveMode(900f, 1200f))
        val topTypingAi = resolveEffectiveKeyboardTop(keyboardTop, aiLivePanelVisible = false, aiLiveBarTop = null, aiLiveBarHeight = aiLiveBarHeight)
        val insetsTypingAi = resolveImeWindowInsets(
            mode = KeyboardLayoutMode.FULL,
            hostWidth = hostWidth,
            hostHeight = hostHeight,
            hasLaidOutKeyboard = true,
            keyboardTop = topTypingAi,
            hostWindowY = 0,
            decorHeight = hostHeight,
        )

        // AI after commit (replaces toolbar inside same candidate row)
        model.onCompositionEnded()
        model.syncFromEngineState(
            nowMs = 1000L,
            state = postCommitAiState(listOf("到了告诉你")),
            rowWidth = 1080f,
            candidatesContentWidth = 0f,
        )
        assertEquals(AiRowMode.POST_COMMIT, model.resolveMode(1080f, 0f))
        val topPostCommitAi = resolveEffectiveKeyboardTop(keyboardTop, aiLivePanelVisible = false, aiLiveBarTop = null, aiLiveBarHeight = aiLiveBarHeight)
        val insetsPostCommitAi = resolveImeWindowInsets(
            mode = KeyboardLayoutMode.FULL,
            hostWidth = hostWidth,
            hostHeight = hostHeight,
            hasLaidOutKeyboard = true,
            keyboardTop = topPostCommitAi,
            hostWindowY = 0,
            decorHeight = hostHeight,
        )

        assertEquals(keyboardTop, topNoAi)
        assertEquals(topNoAi, topTypingAi)
        assertEquals(topNoAi, topPostCommitAi)
        assertEquals(insetsNoAi, insetsTypingAi)
        assertEquals(insetsNoAi, insetsPostCommitAi)

        // Separate live polish/translate panel still lifts effective top as before.
        val topLivePanel = resolveEffectiveKeyboardTop(keyboardTop, aiLivePanelVisible = true, aiLiveBarTop = keyboardTop - aiLiveBarHeight, aiLiveBarHeight = aiLiveBarHeight)
        assertEquals(keyboardTop - aiLiveBarHeight, topLivePanel)
    }

    @Test
    fun freeRoomVsFiftyPercentOverlayRules() {
        val model = AiCandidateRowModel()
        model.onKey(nowMs = 0L, nextCode = "sjdm", hasComposition = true)
        model.syncFromEngineState(
            nowMs = 500L,
            state = composingAiState("sjdm", listOf("三点到站", "三点左右"), nativeCount = 2),
            rowWidth = 400f,
            candidatesContentWidth = 160f,
        )
        // Free room = 240 / 400 = 60% (> 30%) -> takes free room only, no shadow, no candidate covered.
        val freeGeo = model.computeGeometry(
            viewportLeft = 10f,
            viewportRight = 410f,
            candidatesContentWidth = 160f,
            handleWidthPx = 40f,
            closeWidthPx = 40f,
            freeGapPx = 4f,
        )
        assertEquals(AiRowMode.FREE_ROOM, freeGeo.mode)
        assertFalse(freeGeo.showShadow)
        assertFalse(freeGeo.opaqueBackdrop)
        assertEquals(174f, freeGeo.areaLeft, 0.01f)
        assertEquals(410f, freeGeo.areaRight, 0.01f)
        assertEquals(0f, freeGeo.extraCandidateTrailingSpace, 0.01f)
        // Tapping handle in free room does not shrink it.
        assertFalse(model.toggleHandle(400f, 160f))

        // Exactly 30% free (120 / 400) is NOT "more than 30%" -> 50% overlay with shadow and trailing space.
        assertFalse(AiCandidateRowModel.hasFreeRoom(400f, 280f))
        assertTrue(AiCandidateRowModel.hasFreeRoom(400f, 279f))
        val tightGeo = model.computeGeometry(
            viewportLeft = 10f,
            viewportRight = 410f,
            candidatesContentWidth = 280f,
            handleWidthPx = 40f,
            closeWidthPx = 40f,
            freeGapPx = 4f,
        )
        assertEquals(AiRowMode.OVERLAY_EXPANDED, tightGeo.mode)
        assertTrue(tightGeo.showShadow)
        assertTrue(tightGeo.opaqueBackdrop)
        assertEquals(200f, tightGeo.width, 0.01f)
        assertEquals(210f, tightGeo.areaLeft, 0.01f)
        assertEquals(200f, tightGeo.extraCandidateTrailingSpace, 0.01f)
    }

    @Test
    fun shrinkOnCandidateScrollAndStayShrunkUntilCompositionEnds() {
        val model = AiCandidateRowModel()
        model.onKey(nowMs = 0L, nextCode = "s", hasComposition = true)
        model.syncFromEngineState(
            nowMs = 400L,
            state = composingAiState("s", listOf("时间还没定"), nativeCount = 4),
            rowWidth = 400f,
            candidatesContentWidth = 500f,
        )
        assertEquals(AiRowMode.OVERLAY_EXPANDED, model.resolveMode(400f, 500f))

        // Candidate scroll shrinks at once to >= 40dp handle.
        assertTrue(model.onCandidateScrollStarted(400f, 500f))
        assertTrue(model.userShrunk)
        val shrunkGeo = model.computeGeometry(0f, 400f, 500f, handleWidthPx = 44f, closeWidthPx = 44f, freeGapPx = 4f)
        assertEquals(AiRowMode.OVERLAY_SHRUNK, shrunkGeo.mode)
        assertEquals(44f, shrunkGeo.width, 0.01f)
        assertEquals(44f, shrunkGeo.extraCandidateTrailingSpace, 0.01f)

        // Next key in same composition: hides stale suggestions, then new arrival stays shrunk!
        model.onKey(nowMs = 500L, nextCode = "sj", hasComposition = true)
        assertTrue(model.suggestions.isEmpty())
        assertTrue(model.userShrunk)
        model.syncFromEngineState(
            nowMs = 900L,
            state = composingAiState("sj", listOf("时间来得及"), nativeCount = 4),
            rowWidth = 400f,
            candidatesContentWidth = 500f,
        )
        assertEquals(AiRowMode.OVERLAY_SHRUNK, model.resolveMode(400f, 500f))

        // Tap handle opens it, tap again shrinks it.
        assertTrue(model.toggleHandle(400f, 500f))
        assertEquals(AiRowMode.OVERLAY_EXPANDED, model.resolveMode(400f, 500f))
        assertTrue(model.toggleHandle(400f, 500f))
        assertEquals(AiRowMode.OVERLAY_SHRUNK, model.resolveMode(400f, 500f))

        // Ending composition resets shrunk state for the next composition.
        model.onCompositionEnded()
        assertFalse(model.userShrunk)
        model.onKey(nowMs = 1100L, nextCode = "w", hasComposition = true)
        model.syncFromEngineState(
            nowMs = 1500L,
            state = composingAiState("w", listOf("我们"), nativeCount = 4),
            rowWidth = 400f,
            candidatesContentWidth = 500f,
        )
        assertEquals(AiRowMode.OVERLAY_EXPANDED, model.resolveMode(400f, 500f))
    }

    @Test
    fun pullHandleTracksFingerAndSnapsByPositionOrFlickVelocity() {
        val model = AiCandidateRowModel()
        model.onKey(nowMs = 0L, nextCode = "sj", hasComposition = true)
        model.syncFromEngineState(
            nowMs = 500L,
            state = composingAiState("sj", listOf("时间还没定"), nativeCount = 4),
            rowWidth = 400f,
            candidatesContentWidth = 600f,
        )
        model.onCandidateScrollStarted(400f, 600f)
        assertEquals(AiRowMode.OVERLAY_SHRUNK, model.resolveMode(400f, 600f))

        // Pull from right edge (handle width = 40, expanded = 200, midpoint = 120)
        assertTrue(model.beginHandleDrag(fingerX = 380f, viewportRight = 400f, rowWidth = 400f, candidatesContentWidth = 600f, handleWidth = 40f))
        assertEquals(AiRowMode.OVERLAY_DRAGGING, model.resolveMode(400f, 600f))
        val pulledPastHalf = model.updateHandleDrag(fingerX = 250f, viewportRight = 400f, rowWidth = 400f, handleWidth = 40f)
        assertEquals(170f, pulledPastHalf, 0.01f)
        // Slow release past midpoint -> snaps open.
        assertTrue(model.finishHandleDrag(velocityXPxPerSec = 0f, flickThresholdPxPerSec = 420f, rowWidth = 400f, handleWidth = 40f))
        assertEquals(AiRowMode.OVERLAY_EXPANDED, model.resolveMode(400f, 600f))

        // Pull open handle only slightly right, but fast right flick -> snaps closed!
        assertTrue(model.beginHandleDrag(fingerX = 220f, viewportRight = 400f, rowWidth = 400f, candidatesContentWidth = 600f, handleWidth = 40f))
        model.updateHandleDrag(fingerX = 240f, viewportRight = 400f, rowWidth = 400f, handleWidth = 40f)
        assertFalse(model.finishHandleDrag(velocityXPxPerSec = 600f, flickThresholdPxPerSec = 420f, rowWidth = 400f, handleWidth = 40f))
        assertEquals(AiRowMode.OVERLAY_SHRUNK, model.resolveMode(400f, 600f))

        // Pull closed handle slightly left, fast left flick -> snaps open!
        assertTrue(model.beginHandleDrag(fingerX = 380f, viewportRight = 400f, rowWidth = 400f, candidatesContentWidth = 600f, handleWidth = 40f))
        model.updateHandleDrag(fingerX = 365f, viewportRight = 400f, rowWidth = 400f, handleWidth = 40f)
        assertTrue(model.finishHandleDrag(velocityXPxPerSec = -600f, flickThresholdPxPerSec = 420f, rowWidth = 400f, handleWidth = 40f))
        assertEquals(AiRowMode.OVERLAY_EXPANDED, model.resolveMode(400f, 600f))
    }

    @Test
    fun tapWithin300msGraceWindowGoesToUnderlyingCandidateOrGapAndPointerFreezesUpdates() {
        val model = AiCandidateRowModel()
        model.onKey(nowMs = 1000L, nextCode = "sj", hasComposition = true)

        val aiState = composingAiState("sj", listOf("时间还没定"), nativeCount = 4)
        val ai = aiState.cloudCandidates.first()
        model.syncFromEngineState(
            nowMs = 1250L,
            state = aiState,
            rowWidth = 400f,
            candidatesContentWidth = 600f,
        )
        assertEquals(listOf(ai), model.suggestions)
        assertEquals(1250L, model.overlayAppearedAtMs)

        val geo = model.computeGeometry(0f, 400f, 600f, 40f, 40f, 4f)
        // Tap at x=280 inside overlay at 1400ms (150ms < 300ms) -> goes to underlying candidate #3!
        assertEquals(
            AiTapResult.CommitCandidate(3),
            model.resolveTap(nowMs = 1400L, x = 280f, geometry = geo, underlyingCandidateIndexAtX = 3, aiChipAtX = ai),
        )
        // Tap on a 6dp gap between native candidates (underlyingCandidateIndexAtX == null) within 300ms -> NEVER commits AI!
        assertEquals(
            AiTouchOwner.CANDIDATES,
            model.touchOwnerAt(x = 280f, geometry = geo, nowMs = 1400L, underlyingCandidateIndexAtX = null),
        )
        assertEquals(
            AiTapResult.None,
            model.resolveTap(nowMs = 1400L, x = 280f, geometry = geo, underlyingCandidateIndexAtX = null, aiChipAtX = ai),
        )
        // Tap at x=280 at 1550ms (300ms elapsed) -> commits AI suggestion!
        assertEquals(
            AiTapResult.CommitAi(ai),
            model.resolveTap(nowMs = 1550L, x = 280f, geometry = geo, underlyingCandidateIndexAtX = 3, aiChipAtX = ai),
        )
        // Touch active freezes suggestions under the finger until touch ends.
        model.beginAiTouch()
        val newerState = composingAiState("sj", listOf("时间改到下午"), nativeCount = 4)
        val newerAi = newerState.cloudCandidates.first()
        model.syncFromEngineState(
            nowMs = 1600L,
            state = newerState,
            rowWidth = 400f,
            candidatesContentWidth = 600f,
        )
        assertEquals(listOf(ai), model.suggestions)
        model.endAiTouch(nowMs = 1700L, rowWidth = 400f, candidatesContentWidth = 600f)
        assertEquals(listOf(newerAi), model.suggestions)

        // Pressing a key hides suggestions at once.
        model.onKey(nowMs = 1800L, nextCode = "sjd", hasComposition = true)
        assertTrue(model.suggestions.isEmpty())
    }

    @Test
    fun waitingShowsOnlyTheMovingSparkleAndLetsTapsThrough() {
        val model = AiCandidateRowModel()
        model.onKey(nowMs = 0L, nextCode = "sj", hasComposition = true)
        assertEquals(AiRowMode.HIDDEN, model.resolveMode(400f, 600f))
        model.setLoading(true)
        assertEquals(AiRowMode.FREE_ROOM, model.resolveMode(400f, 100f))
        assertEquals(AiRowMode.OVERLAY_SHRUNK, model.resolveMode(400f, 600f))
        assertTrue(model.shouldPulseSparkle(model.resolveMode(400f, 600f)))
        val waiting = model.computeGeometry(0f, 400f, 600f, 40f, 40f, 4f)
        assertEquals(40f, waiting.width, 0.01f)
        assertEquals(AiTouchOwner.CANDIDATES, model.touchOwnerAt(390f, waiting, 10L, 3))
        assertEquals(AiTapResult.CommitCandidate(3), model.resolveTap(10L, 390f, waiting, 3, null))
        model.setLoading(false)
        assertEquals(AiRowMode.HIDDEN, model.resolveMode(400f, 600f))

        // Once user shrunk an active overlay, the button is already there and may pulse while loading.
        model.syncFromEngineState(
            nowMs = 300L,
            state = composingAiState("sj", listOf("时间"), nativeCount = 4),
            rowWidth = 400f,
            candidatesContentWidth = 600f,
        )
        model.onCandidateScrollStarted(400f, 600f)
        model.onKey(nowMs = 400L, nextCode = "sjd", hasComposition = true)
        model.setLoading(true)
        val shrunkLoadingMode = model.resolveMode(400f, 600f)
        assertEquals(AiRowMode.OVERLAY_SHRUNK, shrunkLoadingMode)
        assertTrue(model.shouldPulseSparkle(shrunkLoadingMode))
    }

    @Test
    fun normalStartOrderAndPasswordSwitchKeepSingleAvailabilitySourceAccurate() {
        // 1. onCreateInputView -> onStartInput -> onStartInputView (editorUpdatePending=true, inputAvailable=false)
        var input = AiRowAvailabilityInput(
            inputViewShown = true,
            editorUpdatePending = true,
            inputAvailable = false,
            hasInputConnection = true,
            privacyAllowsAi = true,
        )
        assertFalse("AI must be off while editor update is pending", canShowAiSuggestions(input))
        val model = AiCandidateRowModel()
        model.setAiAllowed(canShowAiSuggestions(input))
        assertFalse(model.aiAllowed)

        // 2. Later ready message arrives (editorUpdatePending=false, inputAvailable=true)
        input = input.copy(editorUpdatePending = false, inputAvailable = true)
        assertTrue("AI must turn on once ready", canShowAiSuggestions(input))
        model.setAiAllowed(canShowAiSuggestions(input))

        // 3. Prediction arrives -> row shows it
        val predState = composingAiState("sj", listOf("时间还没定"), nativeCount = 5)
        model.syncFromEngineState(1000L, predState, rowWidth = 400f, candidatesContentWidth = 600f)
        assertTrue(model.hasVisibleSuggestions)
        assertEquals(AiRowMode.OVERLAY_EXPANDED, model.resolveMode(400f, 600f))

        // 4. Direct switch into password field (no onStartInputView) -> hides immediately
        input = input.copy(privacyAllowsAi = false)
        assertFalse(canShowAiSuggestions(input))
        model.setAiAllowed(canShowAiSuggestions(input))
        assertFalse(model.hasVisibleSuggestions)

        // 5. Direct switch back to normal field -> ready -> prediction arrives -> shows again
        input = input.copy(privacyAllowsAi = true)
        assertTrue(canShowAiSuggestions(input))
        model.setAiAllowed(canShowAiSuggestions(input))
        model.syncFromEngineState(2000L, predState, rowWidth = 400f, candidatesContentWidth = 600f)
        assertTrue(model.hasVisibleSuggestions)

        // 6. Word card, search, voice bar, AI panel, direct input editor all count as "no"
        assertFalse(canShowAiSuggestions(input.copy(wordCardOpen = true)))
        assertFalse(canShowAiSuggestions(input.copy(searchActive = true)))
        assertFalse(canShowAiSuggestions(input.copy(voiceBarOpen = true)))
        assertFalse(canShowAiSuggestions(input.copy(aiPanelOpen = true)))
        assertFalse(canShowAiSuggestions(input.copy(directInputEditor = true)))

        // 7. Service & view wiring contract: every readiness/state push queries canUseCloudBar()
        val serviceSource = java.io.File("src/main/kotlin/ink/rea/keytao_app/KeytaoInputMethodService.kt").readText()
        val viewSource = java.io.File("src/main/kotlin/ink/rea/keytao_app/KeytaoKeyboardView.kt").readText()
        assertTrue(
            "applyReadiness must re-sync cloud suggestions allowed",
            serviceSource.substringAfter("private fun applyReadiness(").substringBefore("private fun hardwareKeyboardActive(")
                .contains("canUseCloudBar()"),
        )
        assertTrue(
            "applyAvailability must re-sync cloud suggestions allowed",
            serviceSource.substringAfter("private fun applyAvailability(").substringBefore("private fun showDeploymentHint(")
                .contains("canUseCloudBar()"),
        )
        assertTrue(
            "KeytaoKeyboardView.updateState must query listener?.isCloudSuggestionsAllowed()",
            viewSource.substringAfter("fun updateState(fullState: KeytaoImeState)").substringBefore("private fun syncAiModelForCurrentLayout(")
                .contains("isCloudSuggestionsAllowed()"),
        )
    }

    @Test
    fun seededRandomWalkChecksInvariantsAcross250Walks() {
        val rng = Random(20261230L)
        val keyboardTop = 1600
        val rowWidths = floatArrayOf(260f, 320f, 360f, 411f)

        repeat(250) { walk ->
            val model = AiCandidateRowModel()
            val rowWidth = rowWidths[walk % rowWidths.size]
            val handleW = 40f
            val closeW = 40f
            var nowMs = 1000L
            var code = ""
            var composing = false
            var candidateWidths = emptyList<Float>()
            var candidateScrollX = 0f
            var expectedCodeForSuggestions = ""

            fun contentWidth(): Float = candidateWidths.sum() + (candidateWidths.size - 1).coerceAtLeast(0) * 6f

            fun candidateRects(scrollX: Float): List<Pair<Int, Pair<Float, Float>>> {
                var x = -scrollX
                return candidateWidths.mapIndexed { idx, w ->
                    val pair = idx to (x to (x + w))
                    x += w + 6f
                    pair
                }
            }

            fun checkInvariants(step: Int) {
                val cw = contentWidth()
                val geo = model.computeGeometry(0f, rowWidth, cw, handleW, closeW, 4f)

                // 1. Height / insets never change.
                val effTop = resolveEffectiveKeyboardTop(keyboardTop, aiLivePanelVisible = false, aiLiveBarTop = null, aiLiveBarHeight = 120)
                assertEquals("walk=$walk step=$step height changed", keyboardTop, effTop)

                // 2. Nothing stale is visible: if composing and suggestions visible, they match current code.
                if (composing && !model.isPostCommit && model.suggestions.isNotEmpty()) {
                    assertEquals("walk=$walk step=$step stale suggestion visible", code, expectedCodeForSuggestions)
                }

                // 3. No candidate unreachable: when scrolled to max scroll, every candidate can be placed fully inside [0, areaLeft].
                if (composing && candidateWidths.isNotEmpty()) {
                    val totalContent = cw + geo.extraCandidateTrailingSpace
                    val maxScroll = (totalContent - rowWidth).coerceAtLeast(0f)
                    val visibleLimit = if (geo.mode == AiRowMode.OVERLAY_EXPANDED || geo.mode == AiRowMode.OVERLAY_SHRUNK || geo.mode == AiRowMode.OVERLAY_DRAGGING) {
                        geo.areaLeft
                    } else if (geo.mode == AiRowMode.FREE_ROOM) {
                        geo.areaLeft
                    } else {
                        rowWidth
                    }
                    // Last candidate end position at maxScroll must be <= visibleLimit + 0.5f
                    val lastCandidateEndAtMax = cw - maxScroll
                    assertTrue(
                        "walk=$walk step=$step last candidate unreachable: end=$lastCandidateEndAtMax > limit=$visibleLimit (mode=${geo.mode}, cw=$cw, row=$rowWidth, extra=${geo.extraCandidateTrailingSpace})",
                        lastCandidateEndAtMax <= visibleLimit + 0.5f,
                    )
                    // First candidate start at scroll 0 is 0.
                    assertTrue("walk=$walk step=$step first candidate clipped", 0f <= visibleLimit)
                }

                // 4. Free room mode covers zero pixels of any candidate.
                if (geo.mode == AiRowMode.FREE_ROOM && candidateWidths.isNotEmpty()) {
                    assertTrue(
                        "walk=$walk step=$step free-room overlapped candidate: areaLeft=${geo.areaLeft} < cw=$cw",
                        geo.areaLeft >= cw,
                    )
                }
            }

            repeat(30) { step ->
                nowMs += rng.nextLong(20L, 450L)
                when (rng.nextInt(7)) {
                    0 -> { // Keystroke
                        code = if (composing && code.length < 6) code + ('a' + rng.nextInt(26)) else ('a' + rng.nextInt(26)).toString()
                        composing = true
                        val count = rng.nextInt(1, 9)
                        candidateWidths = List(count) { rng.nextFloat() * 60f + 42f }
                        candidateScrollX = 0f
                        model.onKey(nowMs, nextCode = code, hasComposition = true)
                        assertTrue("walk=$walk step=$step key must clear suggestions", model.suggestions.isEmpty())
                    }
                    1 -> { // Suggestions arrive via syncFromEngineState
                        val post = !composing
                        val arrivingTexts = List(rng.nextInt(1, 4)) { idx -> "词_${code}_$idx" }
                        if (!model.pointerActive) {
                            expectedCodeForSuggestions = code
                        }
                        val nextState = if (post) {
                            postCommitAiState(arrivingTexts)
                        } else {
                            composingAiState(code, arrivingTexts, nativeCount = candidateWidths.size.coerceAtLeast(1))
                        }
                        model.syncFromEngineState(
                            nowMs = nowMs,
                            state = nextState,
                            rowWidth = rowWidth,
                            candidatesContentWidth = contentWidth(),
                        )
                    }
                    2 -> { // Scroll candidates
                        if (composing && candidateWidths.isNotEmpty()) {
                            val cw = contentWidth()
                            model.onCandidateScrollStarted(rowWidth, cw)
                            val geo = model.computeGeometry(0f, rowWidth, cw, handleW, closeW, 4f)
                            val maxScroll = (cw + geo.extraCandidateTrailingSpace - rowWidth).coerceAtLeast(0f)
                            candidateScrollX = (rng.nextFloat() * maxScroll).coerceIn(0f, maxScroll)
                        }
                    }
                    3 -> { // Pull handle and release
                        val cw = contentWidth()
                        if (model.beginHandleDrag(rowWidth - 20f, rowWidth, rowWidth, cw, handleW)) {
                            model.updateHandleDrag(rowWidth * rng.nextFloat(), rowWidth, rowWidth, handleW)
                            val vel = (rng.nextFloat() - 0.5f) * 1200f
                            model.finishHandleDrag(vel, 420f, rowWidth, handleW)
                        }
                    }
                    4 -> { // Tap at random X and verify tap matches what was visible under finger
                        val cw = contentWidth()
                        val geo = model.computeGeometry(0f, rowWidth, cw, handleW, closeW, 4f)
                        val tapX = rng.nextFloat() * rowWidth
                        val underIdx = if (composing) {
                            candidateRects(candidateScrollX).firstOrNull { (_, r) -> tapX >= r.first && tapX < r.second }?.first
                        } else null
                        val aiChip = if (tapX >= geo.chipsLeft && tapX < geo.chipsRight) model.suggestions.firstOrNull() else null
                        val tap = model.resolveTap(nowMs, tapX, geo, underIdx, aiChip)
                        when (tap) {
                            is AiTapResult.CommitCandidate -> {
                                assertEquals(underIdx, tap.candidateIndex)
                                assertTrue(
                                    tapX < geo.areaLeft || model.isTapProtectedByGraceWindow(nowMs, geo.mode),
                                )
                            }
                            is AiTapResult.CommitAi -> {
                                assertFalse(model.isTapProtectedByGraceWindow(nowMs, geo.mode))
                                assertEquals(aiChip, tap.candidate)
                            }
                            AiTapResult.ToggleHandle -> {
                                assertTrue(tapX >= geo.handleLeft && tapX < geo.handleRight)
                                model.toggleHandle(rowWidth, cw)
                            }
                            AiTapResult.DismissPostCommit -> {
                                assertEquals(AiRowMode.POST_COMMIT, geo.mode)
                                model.onDismissPostCommit()
                            }
                            AiTapResult.None -> Unit
                        }
                    }
                    5 -> { // Commit / end composition
                        composing = false
                        code = ""
                        candidateWidths = emptyList()
                        candidateScrollX = 0f
                        expectedCodeForSuggestions = ""
                        model.onCompositionEnded()
                    }
                    6 -> { // Touch freeze test
                        if (model.pointerActive) {
                            model.endAiTouch(nowMs, rowWidth = rowWidth, candidatesContentWidth = contentWidth())
                            if (composing && model.suggestions.isNotEmpty()) {
                                expectedCodeForSuggestions = code
                            }
                        } else {
                            model.beginAiTouch()
                        }
                    }
                }
                checkInvariants(step)
            }
        }
    }

    @Test
    fun aiRowColorsAreOpaqueAndReadableAcrossLightDarkAndImageThemes() {
        data class Sample(
            val name: String,
            val isDark: Boolean,
            val panelBg: KeytaoRgba,
            val barBg: KeytaoRgba?,
            val candBg: KeytaoRgba,
            val candFg: KeytaoRgba,
            val selBg: KeytaoRgba,
            val selFg: KeytaoRgba,
            val keyBg: KeytaoRgba,
            val keyFg: KeytaoRgba,
            val accent: KeytaoRgba,
        )

        val samples = listOf(
            Sample("keycap-light", false, KeytaoRgba(0xC8, 0xC0, 0xAD), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0x35, 0x33, 0x2F), KeytaoRgba(0xC2, 0x48, 0x15), KeytaoRgba(0xFF, 0xFF, 0xFF), KeytaoRgba(0xF4, 0xEE, 0xE0), KeytaoRgba(0x35, 0x33, 0x2F), KeytaoRgba(0xC2, 0x48, 0x15)),
            Sample("blank-light", false, KeytaoRgba(0xF5, 0xF5, 0xF2), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0x1C, 0x1C, 0x1A), KeytaoRgba(0x3F, 0x6F, 0xD8), KeytaoRgba(0xFF, 0xFF, 0xFF), KeytaoRgba(0xFF, 0xFF, 0xFF), KeytaoRgba(0x1C, 0x1C, 0x1A), KeytaoRgba(0x3F, 0x6F, 0xD8)),
            Sample("blank-dark", true, KeytaoRgba(0x11, 0x11, 0x10), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0xF1, 0xF0, 0xEC), KeytaoRgba(0x4F, 0x7F, 0xE8), KeytaoRgba(0xFF, 0xFF, 0xFF), KeytaoRgba(0x28, 0x28, 0x26), KeytaoRgba(0xF1, 0xF0, 0xEC), KeytaoRgba(0x6E, 0xA8, 0xFF)),
            Sample("ridge-light", false, KeytaoRgba(0xEF, 0xE9, 0xDB), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0x2C, 0x26, 0x20), KeytaoRgba(0xA9, 0x2C, 0x1D), KeytaoRgba(0xFB, 0xF4, 0xE6), KeytaoRgba(0xFB, 0xF7, 0xEC, 0xCC), KeytaoRgba(0x2C, 0x26, 0x20), KeytaoRgba(0xA9, 0x2C, 0x1D)),
            Sample("ridge-dark", true, KeytaoRgba(0x12, 0x1A, 0x30), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0xEB, 0xDD, 0xBB), KeytaoRgba(0xC8, 0x9B, 0x3C), KeytaoRgba(0x12, 0x1A, 0x30), KeytaoRgba(0x1D, 0x28, 0x45, 0xC8), KeytaoRgba(0xEB, 0xDD, 0xBB), KeytaoRgba(0xE4, 0xC2, 0x7A)),
            Sample("sky-light", false, KeytaoRgba(0xBF, 0xE0, 0xFA), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0x12, 0x33, 0x5F), KeytaoRgba(0x1E, 0x6B, 0xFC), KeytaoRgba(0xFF, 0xFF, 0xFF), KeytaoRgba(0xFF, 0xFF, 0xFF, 0xCC), KeytaoRgba(0x12, 0x33, 0x5F), KeytaoRgba(0x1E, 0x6B, 0xFC)),
            Sample("sky-dark", true, KeytaoRgba(0x1E, 0x1A, 0x4A), KeytaoRgba(0x0D, 0x0B, 0x24, 0x70), KeytaoRgba(0, 0, 0, 0), KeytaoRgba(0xED, 0xE8, 0xFF), KeytaoRgba(0x6D, 0x5B, 0xE6), KeytaoRgba(0xFF, 0xFF, 0xFF), KeytaoRgba(0x2D, 0x28, 0x63, 0xB8), KeytaoRgba(0xED, 0xE8, 0xFF), KeytaoRgba(0x9C, 0x8A, 0xFF)),
        )
        for (s in samples) {
            val colors = resolveAiRowColors(
                isDark = s.isDark,
                panelBackground = s.panelBg,
                candidateBarBackground = s.barBg,
                toolbarBackground = null,
                candidateBackground = s.candBg,
                candidateForeground = s.candFg,
                candidateBorder = null,
                candidateSelectedBackground = s.selBg,
                candidateSelectedForeground = s.selFg,
                candidateSelectedBorder = null,
                keyBackground = s.keyBg,
                keyForeground = s.keyFg,
                accentColor = s.accent,
                selectedLabelColor = s.accent,
                toolbarForeground = null,
                toolbarSelectedBackground = null,
                toolbarSelectedForeground = null,
                toolbarActiveBackground = null,
                toolbarActiveBorder = null,
                toolbarButtonBackground = null,
                toolbarButtonBorder = null,
            )
            assertEquals("${s.name} overlay must be opaque", 255, colors.overlayBackground.alpha)
            assertEquals("${s.name} chip bg must be opaque", 255, colors.chipBackground.alpha)
            assertEquals("${s.name} selected chip bg must be opaque", 255, colors.selectedChipBackground.alpha)
            assertEquals("${s.name} first chip bg must be opaque", 255, colors.firstChipBackground.alpha)
            assertTrue(
                "${s.name} passive first AI chip must use light accent, not strong selected fill",
                colors.firstChipBackground != colors.selectedChipBackground,
            )
            assertTrue(
                "${s.name} first chip contrast must be >= 4.5",
                KeytaoColorMath.contrastRatio(colors.firstChipForeground, colors.firstChipBackground) >= 4.5,
            )
            assertTrue(
                "${s.name} selected chip contrast must be >= 4.5",
                KeytaoColorMath.contrastRatio(colors.selectedChipForeground, colors.selectedChipBackground) >= 4.5,
            )
            assertTrue(
                "${s.name} chip contrast must be >= 4.5",
                KeytaoColorMath.contrastRatio(colors.chipForeground, colors.chipBackground) >= 4.5,
            )
            assertEquals("${s.name} AI mark keeps the theme colour", s.accent, colors.accent)
        }
    }

    @Test
    fun fixedHeightTextFitsAndCentersSerifAndScaledMetricsWithoutClipping() {
        val density = 3f
        val chipHeightPx = 30f * density // 90 px
        fun metrics(size: Float, top: Float, ascent: Float, descent: Float, bottom: Float) =
            FixedHeightFontMetrics(
                top = top * size,
                ascent = ascent * size,
                descent = descent * size,
                bottom = bottom * size,
            )

        // Serif-like metrics (ridge / Noto Serif CJK): top -1.8, ascent -1.15, descent 0.29, bottom 1.0
        for (candidateScale in listOf(0.85f, 1.0f, 1.1f, 1.5f)) {
            for (systemScale in listOf(1.0f, 1.3f, 2.0f)) {
                val desiredPx = 20f * 0.88f * candidateScale * density * systemScale
                val layout = fitFixedHeightText(
                    desiredTextSizePx = desiredPx,
                    boxHeightPx = chipHeightPx,
                    metricsAtDesiredSize = metrics(desiredPx, -1.8f, -1.15f, 0.29f, 1.0f),
                )
                assertFalse("Font padding must be off so huge top/bottom do not overflow", layout.includeFontPadding)
                assertTrue(
                    "Serif line height ${layout.lineHeightPx} must fit inside $chipHeightPx (c=$candidateScale, s=$systemScale)",
                    layout.lineHeightPx <= chipHeightPx * 0.90f,
                )
                assertTrue("Text top offset ${layout.topOffsetPx} must stay inside chip", layout.topOffsetPx > 0f)
                assertTrue("Text bottom ${layout.bottomOffsetPx} must stay inside chip", layout.bottomOffsetPx < chipHeightPx)
                assertEquals(
                    "Line box must be vertically centered",
                    chipHeightPx / 2f,
                    (layout.topOffsetPx + layout.bottomOffsetPx) / 2f,
                    0.5f,
                )
                // Em-box glyph bounds [-0.88, +0.12] around baseline must stay inside the chip.
                val glyphTop = layout.baselinePx - 0.88f * layout.textSizePx
                val glyphBottom = layout.baselinePx + 0.12f * layout.textSizePx
                assertTrue("Glyph top $glyphTop must be inside chip", glyphTop > 4f)
                assertTrue("Glyph bottom $glyphBottom must be inside chip", glyphBottom < chipHeightPx - 4f)
            }
        }

        // Standard sans metrics at 1.0x must keep their exact original size (no design change).
        val standardDesiredPx = 20f * 0.88f * 1.0f * density
        val standard = fitFixedHeightText(
            desiredTextSizePx = standardDesiredPx,
            boxHeightPx = chipHeightPx,
            metricsAtDesiredSize = metrics(standardDesiredPx, -1.056f, -0.928f, 0.244f, 0.271f),
        )
        assertEquals(standardDesiredPx, standard.textSizePx, 0.01f)
        assertEquals(chipHeightPx / 2f, (standard.topOffsetPx + standard.bottomOffsetPx) / 2f, 0.5f)

        // Large system scale (2.0x) on sans and unusual imported font metrics must shrink to fit.
        val scaledSansPx = standardDesiredPx * 2.0f
        val scaledSans = fitFixedHeightText(
            desiredTextSizePx = scaledSansPx,
            boxHeightPx = chipHeightPx,
            metricsAtDesiredSize = metrics(scaledSansPx, -1.056f, -0.928f, 0.244f, 0.271f),
        )
        assertTrue(scaledSans.textSizePx < scaledSansPx)
        assertTrue(scaledSans.lineHeightPx <= chipHeightPx * 0.90f)
        assertEquals(chipHeightPx / 2f, (scaledSans.topOffsetPx + scaledSans.bottomOffsetPx) / 2f, 0.5f)

        val extremeImported = fitFixedHeightText(
            desiredTextSizePx = standardDesiredPx,
            boxHeightPx = chipHeightPx,
            metricsAtDesiredSize = metrics(standardDesiredPx, -2.4f, -1.9f, 0.6f, 1.5f),
        )
        assertTrue(extremeImported.textSizePx < standardDesiredPx)
        assertTrue(extremeImported.lineHeightPx <= chipHeightPx * 0.90f)
        assertEquals(chipHeightPx / 2f, (extremeImported.topOffsetPx + extremeImported.bottomOffsetPx) / 2f, 0.5f)
    }

    @Test
    fun candidateRowMeasureKeyChangesOnEveryWidthDependency() {
        val base = CandidateRowMeasureKey(
            density = 3f,
            scaledDensity = 3f,
            configCandidateFontScale = 1f,
            barHeightPx = 132f,
            controlHeightPx = 108f,
            typefaceIdentity = 101,
            themeCandidateFontScale = 1f,
            candidateLabelFontSize = 14f,
            candidateCommentFontSize = null,
            showComment = true,
            commentBelow = false,
            candidatePaddingXDp = 10f,
            candidateInlineGapDp = 4f,
            candidateLabelFormat = "1.",
        )
        val mutated = listOf(
            base.copy(density = 2.75f),
            base.copy(scaledDensity = 3.9f),
            base.copy(configCandidateFontScale = 1.25f),
            base.copy(barHeightPx = 150f),
            base.copy(controlHeightPx = 120f),
            base.copy(typefaceIdentity = 202),
            base.copy(themeCandidateFontScale = 1.15f),
            base.copy(candidateLabelFontSize = 16f),
            base.copy(candidateCommentFontSize = 11f),
            base.copy(showComment = false),
            base.copy(commentBelow = true),
            base.copy(candidatePaddingXDp = 14f),
            base.copy(candidateInlineGapDp = 6f),
            base.copy(candidateLabelFormat = "1 "),
        )
        mutated.forEach { variant ->
            assertFalse("CandidateRowMeasureKey must change for $variant", base == variant)
        }
    }

    @Test
    fun clipboardSuggestionsSuppressAiRowAndDismissedPostCommitAiDoesNotResurface() {
        val base = AiRowAvailabilityInput(
            inputViewShown = true,
            editorUpdatePending = false,
            inputAvailable = true,
            hasInputConnection = true,
            privacyAllowsAi = true,
        )
        assertTrue(canShowAiSuggestions(base))
        assertFalse(canShowAiSuggestions(base.copy(clipboardSuggestionsVisible = true)))

        val model = AiCandidateRowModel()
        model.setAiAllowed(true)
        model.syncFromEngineState(1_000L, postCommitAiState(listOf("你好", "不错")), rowWidth = 900f)
        assertTrue(model.isPostCommitVisible())

        // A new copy ends the post-commit AI row; later re-allowing AI does not bring it back.
        model.onDismissPostCommit()
        model.setAiAllowed(false)
        assertFalse(model.isPostCommitVisible())
        model.setAiAllowed(true)
        assertFalse(model.isPostCommitVisible())
        assertTrue(model.suggestions.isEmpty())
    }

    @Test
    fun aiChipTextScalesWithConfigAndTalkBackHandleOnlyClickableInOverlayModes() {
        val view = java.io.File("src/main/kotlin/ink/rea/keytao_app/KeytaoKeyboardView.kt").readText()
        val ensureAi = view
            .substringAfter("private fun ensureAiChipMeasurements(")
            .substringBefore("private fun buildAiChipRects(")
        assertTrue(
            "AI chip text size must multiply by config.candidateFontScale (Small 5)",
            ensureAi.contains("config.candidateFontScale * theme.candidateFontScale"),
        )
        val a11yHandle = view
            .substringAfter("val handleInteractive =")
            .substringBefore("aiChipRects.forEachIndexed")
        assertTrue(
            "TalkBack AI sparkle handle must only be clickable in overlay modes, not FREE_ROOM/POST_COMMIT (Small 6)",
            a11yHandle.contains("AiRowMode.OVERLAY_EXPANDED") &&
                a11yHandle.contains("AiRowMode.OVERLAY_SHRUNK") &&
                a11yHandle.contains("clickable = handleInteractive"),
        )
    }

    @Test
    fun inputHabitsIconByPredictionSource() {
        val model = AiCandidateRowModel()
        model.setAiAllowed(true)

        // 1. Habit still (no AI running): soft grey #8B93A1 sparkle, not pulsing,
        //    and passive first-chip tint (highlightedIndex == null despite cloudFocused == true).
        val habitStill = postCommitAiState(listOf("下午", "开会", "见"))
            .copy(predictionSource = "habit", predictionLoading = false)
        assertTrue(habitStill.cloudFocused)
        model.syncFromEngineState(900L, habitStill, rowWidth = 900f)
        assertTrue(model.isPostCommitVisible())
        assertTrue(model.usesHabitSparkleColor)
        assertTrue(model.canForgetSuggestion)
        assertNull(model.highlightedIndex)
        assertFalse(model.shouldPulseSparkle(AiRowMode.POST_COMMIT))

        // 2. Habit while AI is thinking: theme AI colour sparkle, pulsing, still passive tint.
        val habitLoading = habitStill.copy(predictionLoading = true)
        model.syncFromEngineState(1_000L, habitLoading, rowWidth = 900f, isAsyncPredictionUpdate = true)
        assertFalse(model.usesHabitSparkleColor)
        assertTrue(model.canForgetSuggestion)
        assertNull(model.highlightedIndex)
        assertTrue(model.shouldPulseSparkle(AiRowMode.POST_COMMIT))

        // 3. Mixed answer: theme AI colour sparkle, still, long-press forget still enabled, passive tint.
        val mixedState = postCommitAiState(listOf("下午三点", "开会", "都可以"))
            .copy(predictionSource = "mixed", predictionLoading = false)
        assertTrue(mixedState.cloudFocused)
        model.syncFromEngineState(1_100L, mixedState, rowWidth = 900f, isAsyncPredictionUpdate = true)
        assertFalse(model.usesHabitSparkleColor)
        assertTrue(model.canForgetSuggestion)
        assertNull(model.highlightedIndex)
        assertFalse(model.shouldPulseSparkle(AiRowMode.POST_COMMIT))

        // 4. AI-only loading: theme AI colour sparkle, pulsing, no habit forget, passive tint.
        val aiState = postCommitAiState(listOf("好的", "收到"))
            .copy(predictionSource = "ai", predictionLoading = true)
        assertTrue(aiState.cloudFocused)
        model.syncFromEngineState(1_200L, aiState, rowWidth = 900f)
        assertFalse(model.usesHabitSparkleColor)
        assertFalse(model.canForgetSuggestion)
        assertNull(model.highlightedIndex)
        assertTrue(model.shouldPulseSparkle(AiRowMode.POST_COMMIT))

        // 5. Composing cloud-focused state (where Space/Enter confirms) keeps solid selection fill.
        val composingFocused = composingAiState("mt", listOf("明天见"), nativeCount = 2, cloudFocused = true, highlighted = 2)
        model.onKey(nowMs = 1_300L, nextCode = "mt", hasComposition = true)
        model.syncFromEngineState(1_350L, composingFocused, rowWidth = 900f, candidatesContentWidth = 400f)
        assertEquals(2, model.highlightedIndex)

        // Verify Android constant matches keytao-theme HABIT_SPARKLE_COLOR (#8B93A1).
        val themeCardSrc = java.io.File("../../../crates/keytao-theme/src/ai_card.rs").readText()
        val themeMatch = Regex(
            """HABIT_SPARKLE_COLOR:\s*RgbaColor\s*=\s*RgbaColor\s*\{\s*red:\s*0x([0-9A-Fa-f]{2}),\s*green:\s*0x([0-9A-Fa-f]{2}),\s*blue:\s*0x([0-9A-Fa-f]{2}),\s*alpha:\s*0x([0-9A-Fa-f]{2}),?\s*\}""",
        ).find(themeCardSrc)
        assertTrue("Expected HABIT_SPARKLE_COLOR in keytao-theme/src/ai_card.rs", themeMatch != null)
        val (rHex, gHex, bHex, aHex) = themeMatch!!.destructured
        val expectedArgb = (aHex.toInt(16) shl 24) or (rHex.toInt(16) shl 16) or (gHex.toInt(16) shl 8) or bHex.toInt(16)
        assertEquals(expectedArgb, AiCandidateRowModel.HABIT_SPARKLE_COLOR_ARGB)
        assertEquals(0xFF8B93A1.toInt(), AiCandidateRowModel.HABIT_SPARKLE_COLOR_ARGB)
        val view = java.io.File("src/main/kotlin/ink/rea/keytao_app/KeytaoKeyboardView.kt").readText()
        assertTrue(
            "KeytaoKeyboardView must draw sparkle with HABIT_SPARKLE_COLOR_ARGB when usesHabitSparkleColor",
            view.contains("aiRowModel.usesHabitSparkleColor") &&
                view.contains("AiCandidateRowModel.HABIT_SPARKLE_COLOR_ARGB"),
        )
    }

    @Test
    fun inputHabitsTouchStopsAsyncSwapAndScrollResetsToStart() {
        val model = AiCandidateRowModel()
        model.setAiAllowed(true)

        val habitState = postCommitAiState(listOf("下午", "开会", "见", "再联系"))
            .copy(predictionSource = "habit")
        model.syncFromEngineState(1_000L, habitState, rowWidth = 900f)
        model.aiScrollX = 140f

        // Before any touch: async AI arrival swaps once and resets scroll to start.
        val mixedState = postCommitAiState(listOf("下午三点", "开会", "都可以"))
            .copy(predictionSource = "mixed")
        model.syncFromEngineState(1_200L, mixedState, rowWidth = 900f, isAsyncPredictionUpdate = true)
        assertEquals(listOf("下午三点", "开会", "都可以"), model.suggestions.map { it.text })
        assertEquals("mixed", model.predictionSource)
        assertEquals(0f, model.aiScrollX, 0.001f)

        // Fresh commit resets predictionInUse and shows habit suggestions again.
        model.syncFromEngineState(2_000L, habitState, rowWidth = 900f, isAsyncPredictionUpdate = false)
        assertFalse(model.predictionInUse)
        assertTrue(model.usesHabitSparkleColor)

        // First touch down marks prediction in use; even after finger lifts, async AI arrival must not swap.
        assertTrue(model.markPredictionInUse())
        assertFalse(model.markPredictionInUse())
        model.beginAiTouch()
        model.aiScrollX = 95f
        model.endAiTouch(2_050L, rowWidth = 900f)
        assertFalse(model.pointerActive)

        model.syncFromEngineState(2_300L, mixedState, rowWidth = 900f, isAsyncPredictionUpdate = true)
        assertEquals(listOf("下午", "开会", "见", "再联系"), model.suggestions.map { it.text })
        assertEquals("habit", model.predictionSource)
        assertTrue(model.usesHabitSparkleColor)
        assertEquals(95f, model.aiScrollX, 0.001f)

        // Forget or next commit (non-async) updates the row immediately.
        val afterForget = postCommitAiState(listOf("开会", "见", "再联系")).copy(predictionSource = "habit")
        model.syncFromEngineState(2_400L, afterForget, rowWidth = 900f, isAsyncPredictionUpdate = false)
        assertEquals(listOf("开会", "见", "再联系"), model.suggestions.map { it.text })
    }

    @Test
    fun inputHabitsPrivateFieldEnglishModePanelWordCardAndDismissalWiring() {
        val base = AiRowAvailabilityInput(
            inputViewShown = true,
            editorUpdatePending = false,
            inputAvailable = true,
            hasInputConnection = true,
            privacyAllowsAi = true,
        )
        assertTrue(canShowAiSuggestions(base))
        assertFalse(canShowAiSuggestions(base.copy(privacyAllowsAi = false)))
        assertFalse(canShowAiSuggestions(base.copy(englishMode = true)))
        assertFalse(canShowAiSuggestions(base.copy(aiPanelOpen = true)))
        assertFalse(canShowAiSuggestions(base.copy(wordCardOpen = true)))
        assertFalse(canShowAiSuggestions(base.copy(clipboardSuggestionsVisible = true)))
        assertFalse(canShowAiSuggestions(base.copy(voiceBarOpen = true)))
        assertFalse(canShowAiSuggestions(base.copy(searchActive = true)))

        val service = java.io.File("src/main/kotlin/ink/rea/keytao_app/KeytaoInputMethodService.kt").readText()
        val dismissFn = service
            .substringAfter("private fun dismissPostCommitPrediction()")
            .substringBefore("private fun discardPredictionAfterHostDelete()")
        assertTrue(
            "Android dismissPostCommitPrediction must clear overlay without breaking habit chain",
            dismissFn.contains("engine.clearComposition()") &&
                !dismissFn.contains("invalidatePredictionContext") &&
                !dismissFn.contains("discardPredictionAfterDelete"),
        )
        assertTrue(
            "Android onWindowShown must sync input habits off the key path",
            service.substringAfter("override fun onWindowShown()")
                .substringBefore("override fun onWindowHidden()")
                .contains("engine.syncInputHabits()"),
        )
        assertTrue(
            "Android service must wire markPredictionInUse and forgetHabitSuggestion",
            service.contains("engine.markPredictionInUse()") && service.contains("engine.forgetHabitSuggestion(text)"),
        )
        val engineSrc = java.io.File("src/main/kotlin/ink/rea/keytao_app/KeytaoImeEngine.kt").readText()
        val channelSrc = java.io.File("src/main/kotlin/ink/rea/keytao_app/KeytaoAndroidChannel.kt").readText()
        val deploySrc = java.io.File("src/main/kotlin/ink/rea/keytao_app/KeytaoRimeDeployWorkerService.kt").readText()
        assertTrue(engineSrc.contains("setInputHabitsDir(appContext.noBackupFilesDir.absolutePath)"))
        assertTrue(channelSrc.contains("setInputHabitsDir(inputHabitsDir)") && channelSrc.contains("\"inputHabitsDir\""))
        assertTrue(deploySrc.contains("setInputHabitsDir(applicationContext.noBackupFilesDir.absolutePath)"))
        val viewSrc = java.io.File("src/main/kotlin/ink/rea/keytao_app/KeytaoKeyboardView.kt").readText()
        assertTrue(
            "Android long press on habit suggestion must offer single action 忘记 and call onForgetHabitSuggestion",
            viewSrc.contains("listOf(\"forget_habit\")") &&
                viewSrc.contains("\"忘记\"") &&
                viewSrc.contains("onForgetHabitSuggestion(menu.text)"),
        )
    }

    @Test
    fun waitingSparkleDoesNotClipCandidateAccessibilityTouchRect() {
        val model = AiCandidateRowModel()
        model.onKey(nowMs = 100L, nextCode = "sj", hasComposition = true)
        model.setLoading(true)

        // Full candidate row while waiting: opaque backdrop is shown behind ✦, but no suggestions exist,
        // so TalkBack must keep candidates' full touch rects instead of clipping a 40dp dead zone.
        val waitingGeo = model.computeGeometry(0f, 400f, 600f, 40f, 40f, 4f)
        assertEquals(AiRowMode.OVERLAY_SHRUNK, waitingGeo.mode)
        assertTrue(waitingGeo.visible && waitingGeo.opaqueBackdrop)
        assertFalse(model.hasVisibleSuggestions)
        assertFalse(
            "waiting sparkle must not clip candidate TalkBack touch rects",
            model.clipsCandidateAccessibilityTouch(waitingGeo),
        )

        // Once suggestions arrive in overlay mode, TalkBack exposes AI handle/chips and clips underlying candidates.
        model.syncFromEngineState(
            nowMs = 300L,
            state = composingAiState("sj", listOf("时间还没定"), nativeCount = 5),
            rowWidth = 400f,
            candidatesContentWidth = 600f,
        )
        val expandedGeo = model.computeGeometry(0f, 400f, 600f, 40f, 40f, 4f)
        assertEquals(AiRowMode.OVERLAY_EXPANDED, expandedGeo.mode)
        assertTrue(model.clipsCandidateAccessibilityTouch(expandedGeo))

        // Shrunk overlay with real suggestions still exposes the expandable handle and clips beneath it.
        model.onCandidateScrollStarted(400f, 600f)
        val shrunkWithSuggestionsGeo = model.computeGeometry(0f, 400f, 600f, 40f, 40f, 4f)
        assertEquals(AiRowMode.OVERLAY_SHRUNK, shrunkWithSuggestionsGeo.mode)
        assertTrue(model.clipsCandidateAccessibilityTouch(shrunkWithSuggestionsGeo))

        // Free-room mode never overlaps candidates so it never clips them.
        val freeRoomGeo = model.computeGeometry(0f, 400f, 100f, 40f, 40f, 4f)
        assertEquals(AiRowMode.FREE_ROOM, freeRoomGeo.mode)
        assertFalse(model.clipsCandidateAccessibilityTouch(freeRoomGeo))
    }

    @Test
    fun isTypingVisibleFollowsSameRuleAsResolveModeWhileWaiting() {
        val model = AiCandidateRowModel()
        // Inline English / 0 native candidates while composing and AI is working.
        model.onKey(nowMs = 100L, nextCode = "Documetn", hasComposition = true)
        assertFalse(model.isTypingVisible())
        assertEquals(AiRowMode.HIDDEN, model.resolveMode(rowWidth = 400f, candidatesContentWidth = 0f))

        model.setLoading(true)
        assertEquals(AiRowMode.FREE_ROOM, model.resolveMode(rowWidth = 400f, candidatesContentWidth = 0f))
        assertTrue(
            "isTypingVisible() must be true while waiting in composing even when userShrunk is false",
            model.isTypingVisible(),
        )
        assertEquals(AiRowMode.OVERLAY_SHRUNK, model.resolveMode(rowWidth = 400f, candidatesContentWidth = 600f))
        assertTrue(model.isTypingVisible())

        model.setLoading(false)
        assertFalse(model.isTypingVisible())
        assertEquals(AiRowMode.HIDDEN, model.resolveMode(rowWidth = 400f, candidatesContentWidth = 0f))

        // Disallowed must hide both.
        model.setLoading(true)
        model.setAiAllowed(false)
        assertFalse(model.isTypingVisible())
        assertEquals(AiRowMode.HIDDEN, model.resolveMode(rowWidth = 400f, candidatesContentWidth = 0f))
    }

    @Test
    fun waitingAddsNoExtraCandidateTrailingSpace() {
        val model = AiCandidateRowModel()
        model.onKey(nowMs = 100L, nextCode = "sj", hasComposition = true)
        model.setLoading(true)
        val waiting = model.computeGeometry(0f, 400f, 600f, 40f, 40f, 4f)
        assertEquals(AiRowMode.OVERLAY_SHRUNK, waiting.mode)
        assertEquals(
            "waiting sparkle must not add extra candidate trailing space that snaps when AI ends empty",
            0f,
            waiting.extraCandidateTrailingSpace,
            0.001f,
        )
        // Once real suggestions arrive, overlay reserves trailing space so scrolled candidates remain reachable.
        model.syncFromEngineState(
            nowMs = 300L,
            state = composingAiState("sj", listOf("时间还没定"), nativeCount = 5),
            rowWidth = 400f,
            candidatesContentWidth = 600f,
        )
        val expanded = model.computeGeometry(0f, 400f, 600f, 40f, 40f, 4f)
        assertEquals(AiRowMode.OVERLAY_EXPANDED, expanded.mode)
        assertEquals(expanded.width, expanded.extraCandidateTrailingSpace, 0.01f)
    }
}
