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

    @Test
    fun swipeGrowRules1Through7InModel() {
        val handleW = 40f
        val closeW = 40f
        val freeGap = 4f
        val slop = 6f

        // Rule 1: open = today's width, reserve = min(firstCand + gap, 30%), widest = min(row - reserve, needed), >= open.
        run {
            val model = AiCandidateRowModel()
            model.onKey(nowMs = 100L, nextCode = "sj", hasComposition = true)
            model.syncFromEngineState(
                nowMs = 100L,
                state = composingAiState("sj", listOf("时间还没定", "时间来得及", "时间改到下午", "时间太赶了"), nativeCount = 6),
                rowWidth = 400f,
                candidatesContentWidth = 520f,
            )
            // First candidate + gap = 70 (< 30% = 120) -> reserve = 70, maxByReserve = 330.
            val g1 = model.computeGeometry(0f, 400f, 520f, handleW, closeW, freeGap, firstCandidateExtentPx = 70f, answersNeededWidthPx = 460f)
            assertEquals(200f, g1.openWidth, 0.01f)
            assertEquals(330f, g1.widestWidth, 0.01f)
            assertEquals(200f, g1.width, 0.01f)

            // Wide first candidate (160 > 30% = 120) -> reserve caps at 120 -> widest = 280.
            val g2 = model.computeGeometry(0f, 400f, 520f, handleW, closeW, freeGap, firstCandidateExtentPx = 160f, answersNeededWidthPx = 460f)
            assertEquals(280f, g2.widestWidth, 0.01f)

            // Medium answers (260 < 280) -> widest stops at room all answers need (260).
            val g3 = model.computeGeometry(0f, 400f, 520f, handleW, closeW, freeGap, firstCandidateExtentPx = 70f, answersNeededWidthPx = 260f)
            assertEquals(260f, g3.widestWidth, 0.01f)

            // Answers fit inside open (170 <= 200) -> widest == open, dragging left grows nothing.
            val g4 = model.computeGeometry(0f, 400f, 520f, handleW, closeW, freeGap, firstCandidateExtentPx = 70f, answersNeededWidthPx = 170f)
            assertEquals(200f, g4.widestWidth, 0.01f)
            assertTrue(model.beginAreaDrag(350f, g4.width, 400f, 520f, handleW, freeGap, 70f, 170f))
            assertTrue(model.updateAreaDrag(250f, slop, 400f, 520f, handleW, freeGap, 70f, 170f))
            assertEquals(200f, model.areaDragWidthPx, 0.01f)
            assertEquals(0f, model.aiScrollX, 0.01f)
            assertFalse(model.finishAreaDrag(400f, 520f, handleW, freeGap, 70f, 170f))
        }

        // Rule 2 & Rule 3: 1:1 left widen then scroll; right scroll back to 0 then narrow to open (never below);
        // release moved left or scrolled -> widest; moved right at start -> open.
        run {
            val model = AiCandidateRowModel()
            model.onKey(nowMs = 100L, nextCode = "sj", hasComposition = true)
            model.syncFromEngineState(
                nowMs = 100L,
                state = composingAiState("sj", listOf("时间还没定", "时间来得及", "时间改到下午", "时间太赶了"), nativeCount = 6),
                rowWidth = 400f,
                candidatesContentWidth = 520f,
            )
            // row = 400, open = 200, reserve = 80, widest = 320 (room = 120), needed = 460 (maxScroll = 140).
            assertTrue(model.beginAreaDrag(350f, 200f, 400f, 520f, handleW, freeGap, 80f, 460f))
            // Within touchSlop (5 <= 6) -> does not move yet.
            assertFalse(model.updateAreaDrag(345f, slop, 400f, 520f, handleW, freeGap, 80f, 460f))
            assertEquals(200f, model.areaDragWidthPx, 0.01f)
            assertEquals(0f, model.aiScrollX, 0.01f)

            // Drag left 50px -> width widens 1:1 to 250, scroll stays 0.
            assertTrue(model.updateAreaDrag(300f, slop, 400f, 520f, handleW, freeGap, 80f, 460f))
            assertEquals(250f, model.areaDragWidthPx, 0.01f)
            assertEquals(0f, model.aiScrollX, 0.01f)

            // Drag left total 150px (120 room + 30 scroll) -> width caps at 320, scroll = 30.
            assertTrue(model.updateAreaDrag(200f, slop, 400f, 520f, handleW, freeGap, 80f, 460f))
            assertEquals(320f, model.areaDragWidthPx, 0.01f)
            assertEquals(30f, model.aiScrollX, 0.01f)

            // Drag right 20px -> scroll drops 30 -> 10 first while width stays 320.
            assertTrue(model.updateAreaDrag(220f, slop, 400f, 520f, handleW, freeGap, 80f, 460f))
            assertEquals(320f, model.areaDragWidthPx, 0.01f)
            assertEquals(10f, model.aiScrollX, 0.01f)

            // Drag right 50px more -> scroll hits 0, width narrows by 40 to 280.
            assertTrue(model.updateAreaDrag(270f, slop, 400f, 520f, handleW, freeGap, 80f, 460f))
            assertEquals(280f, model.areaDragWidthPx, 0.01f)
            assertEquals(0f, model.aiScrollX, 0.01f)

            // Drag far right past start -> clamps at open (200), never below.
            assertTrue(model.updateAreaDrag(420f, slop, 400f, 520f, handleW, freeGap, 80f, 460f))
            assertEquals(200f, model.areaDragWidthPx, 0.01f)
            assertEquals(0f, model.aiScrollX, 0.01f)
            assertFalse(model.finishAreaDrag(400f, 520f, handleW, freeGap, 80f, 460f))
            assertFalse(model.draggingArea)
            assertFalse(model.userWidened)

            // Release mid-widen after moving left -> snaps to widest.
            assertTrue(model.beginAreaDrag(350f, 200f, 400f, 520f, handleW, freeGap, 80f, 460f))
            assertTrue(model.updateAreaDrag(300f, slop, 400f, 520f, handleW, freeGap, 80f, 460f))
            assertTrue(model.finishAreaDrag(400f, 520f, handleW, freeGap, 80f, 460f))
            assertTrue(model.userWidened)
            assertEquals(320f, model.targetTypingWidth(400f, 520f, handleW, freeGap, 80f, 460f), 0.01f)

            // Release while scrolled (even after moving right) -> stays at widest.
            model.aiScrollX = 80f
            assertTrue(model.beginAreaDrag(200f, 320f, 400f, 520f, handleW, freeGap, 80f, 460f))
            assertTrue(model.updateAreaDrag(230f, slop, 400f, 520f, handleW, freeGap, 80f, 460f))
            assertTrue(model.finishAreaDrag(400f, 520f, handleW, freeGap, 80f, 460f))
            assertTrue(model.userWidened)
            assertEquals(50f, model.aiScrollX, 0.01f)

            // Drag right from scroll 20 by 60 -> hits scroll 0 and narrows -> release goes to open!
            model.aiScrollX = 20f
            assertTrue(model.beginAreaDrag(200f, 320f, 400f, 520f, handleW, freeGap, 80f, 460f))
            assertTrue(model.updateAreaDrag(260f, slop, 400f, 520f, handleW, freeGap, 80f, 460f))
            assertEquals(280f, model.areaDragWidthPx, 0.01f)
            assertEquals(0f, model.aiScrollX, 0.01f)
            assertFalse(model.finishAreaDrag(400f, 520f, handleW, freeGap, 80f, 460f))
            assertFalse(model.userWidened)
            assertEquals(200f, model.targetTypingWidth(400f, 520f, handleW, freeGap, 80f, 460f), 0.01f)
        }

        // Rule 4: Back to open on next key, other code, commit, tap on ✦, candidate scroll, row hidden;
        // refresh with same answers keeps width; new answers under finger follow interaction lock.
        run {
            val model = AiCandidateRowModel()
            val batchA = composingAiState("sj", listOf("时间还没定", "时间来得及", "时间改到下午"), nativeCount = 6)
            val batchB = composingAiState("sj", listOf("事件发生", "事件处理", "事件经过"), nativeCount = 6)
            model.onKey(nowMs = 100L, nextCode = "sj", hasComposition = true)
            model.syncFromEngineState(100L, batchA, rowWidth = 400f, candidatesContentWidth = 520f)

            fun widenNow() {
                assertTrue(model.beginAreaDrag(350f, 200f, 400f, 520f, handleW, freeGap, 80f, 440f))
                assertTrue(model.updateAreaDrag(200f, slop, 400f, 520f, handleW, freeGap, 80f, 440f))
                assertTrue(model.finishAreaDrag(400f, 520f, handleW, freeGap, 80f, 440f))
                assertTrue(model.userWidened)
            }

            // Refresh with same answers keeps width & scroll!
            widenNow()
            val scrollBefore = model.aiScrollX
            model.syncFromEngineState(150L, batchA, rowWidth = 400f, candidatesContentWidth = 520f)
            assertTrue("R4: same answers refresh keeps widened", model.userWidened)
            assertEquals(scrollBefore, model.aiScrollX, 0.01f)

            // New answers under finger -> interaction lock defers until finger lifts!
            model.beginAiTouch()
            model.syncFromEngineState(180L, batchB, rowWidth = 400f, candidatesContentWidth = 520f)
            assertEquals(batchA.cloudCandidates, model.suggestions)
            assertTrue(model.userWidened)
            model.endAiTouch(200L, rowWidth = 400f, candidatesContentWidth = 520f)
            assertEquals(batchB.cloudCandidates, model.suggestions)
            assertFalse("R4: new answers after touch reset widened", model.userWidened)

            // Tap on ✦ while widened in overlay -> shrinks straight to collapsed ✦; next tap opens to open (50%)!
            widenNow()
            assertTrue(model.toggleHandle(400f, 520f))
            assertTrue("R4: overlay tap sparkle shrinks straight to collapsed", model.userShrunk)
            assertFalse(model.userWidened)
            assertEquals(0f, model.aiScrollX, 0.01f)
            assertTrue(model.toggleHandle(400f, 520f))
            assertFalse(model.userShrunk)
            assertFalse("R4: next tap opens to open, not widest", model.userWidened)

            // Candidates scrolled while widened -> shrinks to ✦ and clears widened.
            widenNow()
            assertTrue(model.onCandidateScrollStarted(400f, 520f))
            assertTrue(model.userShrunk && !model.userWidened)
            model.toggleHandle(400f, 520f)

            // Next key -> clears widened.
            widenNow()
            model.onKey(300L, nextCode = "sjd", hasComposition = true)
            assertFalse(model.userWidened)
            assertEquals(0f, model.aiScrollX, 0.01f)
            model.syncFromEngineState(300L, composingAiState("sjd", listOf("时间到", "时间段"), nativeCount = 6), 400f, 520f)

            // Other code via syncFromEngineState -> clears widened even if suggestions text happens to match!
            widenNow()
            model.syncFromEngineState(400L, composingAiState("nh", listOf("时间到", "时间段"), nativeCount = 6), 400f, 520f)
            assertFalse("R4: other code resets widened", model.userWidened)

            // Row hidden -> clears widened.
            widenNow()
            model.onRowHidden()
            assertFalse("R4: row hidden resets widened", model.userWidened)

            // Commit -> clears widened and postCommit fills whole row unchanged.
            widenNow()
            model.syncFromEngineState(500L, postCommitAiState(listOf("继续", "下一步")), rowWidth = 400f)
            assertFalse(model.userWidened)
            assertEquals(AiRowMode.POST_COMMIT, model.resolveMode(400f, 0f))
            assertFalse("R7: post-commit rejects area drag", model.beginAreaDrag(250f, 400f, 400f, 0f, handleW, 0f, 0f, 500f))
        }

        // Rule 5 & Rule 6: Free room widened has overlay panel look (shadow + opaqueBackdrop), trailing padding stays that of open;
        // widened part belongs to AI for taps, left belongs to candidates, 300ms grace stays intact.
        run {
            val model = AiCandidateRowModel()
            val freeState = composingAiState("sj", listOf("时间还没定", "时间来得及", "时间改到下午"), nativeCount = 2)
            model.onKey(100L, nextCode = "sj", hasComposition = true)
            model.syncFromEngineState(100L, freeState, rowWidth = 400f, candidatesContentWidth = 180f)
            // Free room: open = 400 - 180 - 4 = 216, reserve = 80, widest = min(320, 420) = 320.
            val openFree = model.computeGeometry(0f, 400f, 180f, handleW, closeW, freeGap, firstCandidateExtentPx = 80f, answersNeededWidthPx = 420f)
            assertEquals(AiRowMode.FREE_ROOM, openFree.mode)
            assertFalse(openFree.showShadow)
            assertFalse(openFree.opaqueBackdrop)
            assertEquals(0f, openFree.extraCandidateTrailingSpace, 0.01f)

            assertTrue(model.beginAreaDrag(350f, openFree.width, 400f, 180f, handleW, freeGap, 80f, 420f))
            assertTrue(model.updateAreaDrag(300f, slop, 400f, 180f, handleW, freeGap, 80f, 420f))
            val midFree = model.computeGeometry(0f, 400f, 180f, handleW, closeW, freeGap, firstCandidateExtentPx = 80f, answersNeededWidthPx = 420f)
            assertTrue("R5: widened freeRoom shows shadow", midFree.showShadow)
            assertTrue("R5: widened freeRoom shows opaqueBackdrop", midFree.opaqueBackdrop)
            assertEquals("R5: freeRoom trailing padding stays 0", 0f, midFree.extraCandidateTrailingSpace, 0.01f)

            assertTrue(model.finishAreaDrag(400f, 180f, handleW, freeGap, 80f, 420f))
            val wideFree = model.computeGeometry(0f, 400f, 180f, handleW, closeW, freeGap, firstCandidateExtentPx = 80f, answersNeededWidthPx = 420f)
            assertEquals(320f, wideFree.width, 0.01f)
            assertTrue(wideFree.showShadow && wideFree.opaqueBackdrop)

            // R6: widened part [80, 184) belongs to AI; [0, 80) belongs to candidate 0!
            val firstAi = freeState.cloudCandidates.first()
            assertEquals(AiTouchOwner.CANDIDATES, model.touchOwnerAt(40f, wideFree, 500L, 0))
            assertEquals(AiTapResult.CommitCandidate(0), model.resolveTap(500L, 40f, wideFree, 0, null))
            assertEquals(AiTouchOwner.AI_HANDLE, model.touchOwnerAt(95f, wideFree, 500L, 1))
            assertEquals(AiTapResult.ToggleHandle, model.resolveTap(500L, 95f, wideFree, 1, null))
            assertEquals(AiTouchOwner.AI_CHIPS, model.touchOwnerAt(140f, wideFree, 500L, 1))
            assertEquals(AiTapResult.CommitAi(firstAi), model.resolveTap(500L, 140f, wideFree, 1, firstAi))

            // Tap ✦ while widened in freeRoom -> returns to open (no shadow/backdrop)!
            assertTrue(model.toggleHandle(400f, 180f))
            val backFree = model.computeGeometry(0f, 400f, 180f, handleW, closeW, freeGap, firstCandidateExtentPx = 80f, answersNeededWidthPx = 420f)
            assertEquals(openFree.width, backFree.width, 0.01f)
            assertFalse(backFree.showShadow)
            assertFalse(backFree.opaqueBackdrop)

            // Overlay widened: extraCandidateTrailingSpace stays openWidth (200), NOT widestWidth (320)!
            val overlayState = composingAiState("sj", listOf("时间还没定", "时间来得及", "时间改到下午"), nativeCount = 6)
            model.onKey(1000L, nextCode = "sj", hasComposition = true)
            model.syncFromEngineState(1000L, overlayState, rowWidth = 400f, candidatesContentWidth = 520f)
            val openOv = model.computeGeometry(0f, 400f, 520f, handleW, closeW, freeGap, firstCandidateExtentPx = 80f, answersNeededWidthPx = 420f)
            // 300ms grace intact before drag
            assertEquals(AiTouchOwner.CANDIDATES, model.touchOwnerAt(250f, openOv, 1100L, 3))
            assertTrue(model.beginAreaDrag(350f, openOv.width, 400f, 520f, handleW, freeGap, 80f, 420f))
            assertTrue(model.updateAreaDrag(220f, slop, 400f, 520f, handleW, freeGap, 80f, 420f))
            assertTrue(model.finishAreaDrag(400f, 520f, handleW, freeGap, 80f, 420f))
            val wideOv = model.computeGeometry(0f, 400f, 520f, handleW, closeW, freeGap, firstCandidateExtentPx = 80f, answersNeededWidthPx = 420f)
            assertEquals(320f, wideOv.width, 0.01f)
            assertEquals("R5: overlay trailing space stays openWidth", 200f, wideOv.extraCandidateTrailingSpace, 0.01f)
            // Immediate tap on widened part commits AI (grace cleared by explicit user drag).
            assertEquals(AiTouchOwner.AI_CHIPS, model.touchOwnerAt(140f, wideOv, 1150L, 1))
            assertEquals(AiTapResult.CommitAi(overlayState.cloudCandidates.first()), model.resolveTap(1150L, 140f, wideOv, 1, overlayState.cloudCandidates.first()))
        }

        // Rule 7: Waiting ✦ without answers rejects area drag.
        run {
            val model = AiCandidateRowModel()
            model.onKey(100L, nextCode = "sj", hasComposition = true)
            model.setLoading(true)
            assertFalse(model.beginAreaDrag(380f, 40f, 400f, 520f, handleW, freeGap, 80f, 0f))
            val waiting = model.computeGeometry(0f, 400f, 520f, handleW, closeW, freeGap, firstCandidateExtentPx = 80f, answersNeededWidthPx = 0f)
            assertEquals(40f, waiting.width, 0.01f)
        }
    }

    @Test
    fun swipeGrowRandom10000SequencesInvariants() {
        val rng = Random(202701010359L)
        val rowWidths = floatArrayOf(320f, 360f, 390f, 411f, 430f)
        val codes = arrayOf("s", "sj", "sjd", "nh", "zg", "wm")
        val handleW = 40f
        val closeW = 40f
        val freeGap = 4f
        val slop = 6f

        repeat(10_000) { seq ->
            val model = AiCandidateRowModel()
            var nowMs = 1000L
            val rowWidth = rowWidths[rng.nextInt(rowWidths.size)]
            var firstCandExtent = 0f
            var candContentW = 0f
            var answersNeeded = 0f
            var code = codes[rng.nextInt(codes.size)]

            fun setupTyping() {
                val candCount = rng.nextInt(1, 10)
                val c0 = rng.nextFloat() * 68f + 42f
                firstCandExtent = c0 + 6f
                candContentW = firstCandExtent + (candCount - 1) * (rng.nextFloat() * 30f + 42f)
                answersNeeded = rng.nextFloat() * 520f + 100f
                model.onKey(nowMs, nextCode = code, hasComposition = true)
                if (rng.nextInt(5) != 0) {
                    val aiCount = rng.nextInt(1, 6)
                    val texts = List(aiCount) { "答_${code}_$it" }
                    model.syncFromEngineState(
                        nowMs,
                        composingAiState(code, texts, nativeCount = candCount),
                        rowWidth = rowWidth,
                        candidatesContentWidth = candContentW,
                    )
                } else {
                    model.setLoading(true)
                }
            }

            setupTyping()

            repeat(12) { step ->
                nowMs += rng.nextLong(15L, 200L)
                when (rng.nextInt(10)) {
                    0, 1, 2 -> { // Full area swipe gesture (down -> move(s) -> up/cancel)
                        val geo = model.computeGeometry(0f, rowWidth, candContentW, handleW, closeW, freeGap, firstCandidateExtentPx = firstCandExtent, answersNeededWidthPx = answersNeeded)
                        val startX = rowWidth * 0.3f + rng.nextFloat() * (rowWidth * 0.7f)
                        if (model.beginAreaDrag(startX, geo.width, rowWidth, candContentW, handleW, freeGap, firstCandExtent, answersNeeded)) {
                            repeat(rng.nextInt(1, 5)) {
                                val nextX = -80f + rng.nextFloat() * (rowWidth + 160f)
                                model.updateAreaDrag(nextX, slop, rowWidth, candContentW, handleW, freeGap, firstCandExtent, answersNeeded)
                                val mid = model.computeGeometry(0f, rowWidth, candContentW, handleW, closeW, freeGap, firstCandidateExtentPx = firstCandExtent, answersNeededWidthPx = answersNeeded)
                                val minAllowed = minOf(AiCandidateRowModel.minHandleWidth(rowWidth, handleW), mid.openWidth)
                                assertTrue(
                                    "seq=$seq step=$step mid-drag width ${mid.width} outside [$minAllowed, ${mid.widestWidth}]",
                                    mid.width >= minAllowed - 0.01f && mid.width <= mid.widestWidth + 0.01f,
                                )
                            }
                            if (rng.nextInt(8) == 0) {
                                model.cancelAreaDrag()
                            } else {
                                model.finishAreaDrag(rowWidth, candContentW, handleW, freeGap, firstCandExtent, answersNeeded)
                            }
                            assertFalse("seq=$seq step=$step stuck in draggingArea", model.draggingArea)
                        }
                    }
                    3 -> { // Handle drag
                        val startX = rowWidth * 0.3f + rng.nextFloat() * (rowWidth * 0.7f)
                        if (model.beginHandleDrag(startX, rowWidth, rowWidth, candContentW, handleW, freeGap, firstCandExtent, answersNeeded)) {
                            model.updateHandleDrag(rng.nextFloat() * rowWidth, rowWidth, rowWidth, handleW, candContentW, freeGap, firstCandExtent, answersNeeded)
                            val vel = (rng.nextFloat() - 0.5f) * 1400f
                            model.finishHandleDrag(vel, 420f, rowWidth, handleW, candContentW, freeGap, firstCandExtent, answersNeeded)
                            assertFalse("seq=$seq step=$step stuck in draggingHandle", model.draggingHandle)
                        }
                    }
                    4 -> model.toggleHandle(rowWidth, candContentW)
                    5 -> model.onCandidateScrollStarted(rowWidth, candContentW)
                    6 -> {
                        code = codes[rng.nextInt(codes.size)]
                        setupTyping()
                    }
                    7 -> { // Refresh same or new answers
                        val same = rng.nextBoolean() && model.suggestions.isNotEmpty()
                        val texts = if (same) model.suggestions.map { it.text } else List(rng.nextInt(1, 5)) { "新_${code}_$it" }
                        if (!same) answersNeeded = rng.nextFloat() * 520f + 100f
                        model.syncFromEngineState(
                            nowMs,
                            composingAiState(code, texts, nativeCount = 3),
                            rowWidth = rowWidth,
                            candidatesContentWidth = candContentW,
                        )
                    }
                    8 -> {
                        if (rng.nextBoolean()) {
                            model.onRowHidden()
                        } else {
                            model.syncFromEngineState(nowMs, postCommitAiState(listOf("后1", "后2")), rowWidth = rowWidth)
                        }
                    }
                    else -> {
                        if (model.pointerActive) {
                            model.endAiTouch(nowMs, rowWidth, candContentW)
                        } else {
                            model.beginAiTouch()
                        }
                    }
                }

                val geo = model.computeGeometry(0f, rowWidth, candContentW, handleW, closeW, freeGap, firstCandidateExtentPx = firstCandExtent, answersNeededWidthPx = answersNeeded)
                if (geo.visible) {
                    val minAllowed = minOf(AiCandidateRowModel.minHandleWidth(rowWidth, handleW), geo.openWidth)
                    assertTrue(
                        "seq=$seq step=$step width ${geo.width} outside [$minAllowed, ${geo.widestWidth}]",
                        geo.width >= minAllowed - 0.01f && geo.width <= geo.widestWidth + 0.01f,
                    )
                    if (geo.mode == AiRowMode.OVERLAY_EXPANDED || geo.mode == AiRowMode.OVERLAY_SHRUNK ||
                        geo.mode == AiRowMode.OVERLAY_DRAGGING || geo.mode == AiRowMode.FREE_ROOM
                    ) {
                        val reserve = AiCandidateRowModel.firstCandidateReserve(rowWidth, firstCandExtent)
                        if (geo.openWidth <= rowWidth - reserve + 0.01f) {
                            assertTrue(
                                "seq=$seq step=$step first candidate covered: areaLeft=${geo.areaLeft} < reserve=$reserve (row=$rowWidth, w=${geo.width}, open=${geo.openWidth}, widest=${geo.widestWidth})",
                                geo.areaLeft >= reserve - 0.05f,
                            )
                        }
                    }
                }
                assertFalse("seq=$seq step=$step stuck in draggingArea", model.draggingArea)
                assertFalse("seq=$seq step=$step stuck in draggingHandle", model.draggingHandle)
            }
        }
    }

    @Test
    fun mf1MidGlideTapPreservesDisplayedRectsAndCancelsSafely() {
        val model = AiCandidateRowModel()
        model.onKey(nowMs = 100L, nextCode = "sj", hasComposition = true)
        model.syncFromEngineState(
            nowMs = 100L,
            state = composingAiState("sj", listOf("时间还没定", "时间来得及", "时间改到下午"), nativeCount = 6),
            rowWidth = 400f,
            candidatesContentWidth = 520f,
        )
        // Start a widen to 320, then sample mid-glide at animatedOverlayWidthPx = 210.
        assertTrue(model.beginAreaDrag(350f, 200f, 400f, 520f, 40f, 4f, 80f, 460f))
        assertTrue(model.updateAreaDrag(290f, 6f, 400f, 520f, 40f, 4f, 80f, 460f))
        assertTrue(model.finishAreaDrag(400f, 520f, 40f, 4f, 80f, 460f))
        val midGlide = model.computeGeometry(0f, 400f, 520f, 40f, 40f, 4f, animatedOverlayWidthPx = 210f, firstCandidateExtentPx = 80f, answersNeededWidthPx = 460f)
        // Finger lands on AI chips mid-glide at 210: beginAreaDrag keeps chipsLeft identical (no 110px jump).
        assertTrue(model.beginAreaDrag(300f, midGlide.width, 400f, 520f, 40f, 4f, 80f, 460f))
        val afterDown = model.computeGeometry(0f, 400f, 520f, 40f, 40f, 4f, animatedOverlayWidthPx = null, firstCandidateExtentPx = 80f, answersNeededWidthPx = 460f)
        assertEquals("MF1: mid-glide touch must not shift chipsLeft", midGlide.chipsLeft, afterDown.chipsLeft, 0.01f)
        model.cancelAreaDrag()

        // Handle drag mid-glide must also start from displayed width 210, not snap to 320.
        assertTrue(model.beginHandleDrag(200f, 400f, 400f, 520f, 40f, 4f, 80f, 460f, currentDisplayedWidth = 210f))
        assertEquals("MF1: mid-glide handle drag starts at displayed width", 210f, model.dragWidthPx, 0.01f)
        model.cancelHandleDrag()

        // View contract: every animator cancel goes through cancelAiWidthAnimator (which nulls reference before cancel),
        // and ACTION_DOWN freezes both AI_HANDLE and AI_CHIPS without clearing animatedOverlayWidthPx prematurely.
        val viewSrc = java.io.File("src/main/kotlin/ink/rea/keytao_app/KeytaoKeyboardView.kt").readText()
        assertFalse(
            "MF1: no raw aiWidthAnimator?.cancel() calls may remain in KeytaoKeyboardView.kt",
            viewSrc.contains("aiWidthAnimator?.cancel()"),
        )
        val cancelHelper = viewSrc
            .substringAfter("private fun cancelAiWidthAnimator(")
            .substringBefore("private fun animateAiOverlayWidth(")
        assertTrue(
            "MF1: cancelAiWidthAnimator must null aiWidthAnimator before calling anim?.cancel()",
            cancelHelper.indexOf("aiWidthAnimator = null") in 0 until cancelHelper.indexOf("anim?.cancel()"),
        )
        val downBlock = viewSrc
            .substringAfter("if (owner == AiTouchOwner.AI_HANDLE || owner == AiTouchOwner.AI_CHIPS)")
            .substringBefore("aiRowModel.beginAiTouch()")
        assertTrue(
            "MF1/S6: ACTION_DOWN for both AI_HANDLE and AI_CHIPS cancels glide via cancelAiWidthAnimator(clearAnimatedWidth = false)",
            downBlock.contains("cancelAiWidthAnimator(clearAnimatedWidth = false)") &&
                downBlock.indexOf("cancelAiWidthAnimator(clearAnimatedWidth = false)") < downBlock.indexOf("if (owner == AiTouchOwner.AI_CHIPS && !aiRowModel.isPostCommit)"),
        )
    }

    @Test
    fun mf5ClampReanchorReleaseDirectionFollowsLastRealMovement() {
        val model = AiCandidateRowModel()
        val handleW = 40f
        val freeGap = 4f
        val slop = 6f
        model.onKey(nowMs = 100L, nextCode = "sj", hasComposition = true)
        model.syncFromEngineState(
            nowMs = 100L,
            state = composingAiState("sj", listOf("时间还没定", "时间来得及", "时间改到下午", "时间太赶了"), nativeCount = 6),
            rowWidth = 400f,
            candidatesContentWidth = 520f,
        )

        // Case A: Start at open (200), drag right +40 (clamped & re-anchored), then drag left -35 (widening to 235) -> must widen!
        assertTrue(model.beginAreaDrag(300f, 200f, 400f, 520f, handleW, freeGap, 80f, 460f))
        assertTrue(model.updateAreaDrag(340f, slop, 400f, 520f, handleW, freeGap, 80f, 460f))
        assertTrue(model.updateAreaDrag(305f, slop, 400f, 520f, handleW, freeGap, 80f, 460f))
        assertEquals(235f, model.areaDragWidthPx, 0.01f)
        assertEquals(0f, model.aiScrollX, 0.01f)
        assertTrue(model.updateAreaDrag(307f, slop, 400f, 520f, handleW, freeGap, 80f, 460f)) // the finger trembles while it lifts
        assertTrue("MF5-A: release after leftward move from clamp must widen", model.finishAreaDrag(400f, 520f, handleW, freeGap, 80f, 460f))
        assertTrue(model.userWidened)

        // Case B: Start at widest (320) with scroll 100, drag left past maxScroll (140), then drag right back to scroll 0 & width 280
        // while still left of startX -> must close to open!
        model.aiScrollX = 100f
        assertTrue(model.beginAreaDrag(350f, 320f, 400f, 520f, handleW, freeGap, 80f, 460f))
        assertTrue(model.updateAreaDrag(150f, slop, 400f, 520f, handleW, freeGap, 80f, 460f))
        assertTrue(model.updateAreaDrag(330f, slop, 400f, 520f, handleW, freeGap, 80f, 460f))
        assertEquals(280f, model.areaDragWidthPx, 0.01f)
        assertEquals(0f, model.aiScrollX, 0.01f)
        assertFalse("MF5-B: release after rightward move from maxScroll clamp must return to open", model.finishAreaDrag(400f, 520f, handleW, freeGap, 80f, 460f))
        assertFalse(model.userWidened)
    }

    @Test
    fun mf6WaitingMarkNeverTakesOpenWidthAndKeyOrSecondFingerEndsDrag() {
        val model = AiCandidateRowModel()
        model.onKey(nowMs = 100L, nextCode = "sj", hasComposition = true)
        model.syncFromEngineState(
            nowMs = 100L,
            state = composingAiState("sj", listOf("时间还没定", "时间来得及", "时间改到下午"), nativeCount = 6),
            rowWidth = 400f,
            candidatesContentWidth = 520f,
        )
        // Finger is actively dragging AI area when second thumb types next key.
        assertTrue(model.beginAreaDrag(350f, 200f, 400f, 520f, 40f, 4f, 80f, 460f))
        assertTrue(model.updateAreaDrag(270f, 6f, 400f, 520f, 40f, 4f, 80f, 460f))
        model.beginAiTouch()
        assertTrue(model.pointerActive && model.draggingArea)

        model.onKey(nowMs = 200L, nextCode = "sjd", hasComposition = true)
        model.setLoading(true)
        assertFalse("MF6: onKey must clear pointerActive", model.pointerActive)
        assertFalse("MF6: onKey must clear draggingArea", model.draggingArea)
        assertEquals(AiRowMode.OVERLAY_SHRUNK, model.resolveMode(400f, 520f))
        assertEquals(
            "MF6: waiting sparkle without answers must return handle width (40), never open (200)",
            40f,
            model.targetTypingWidth(400f, 520f, 40f, 4f, 80f, 0f),
            0.01f,
        )
        assertEquals(
            "MF6: computeGeometry for waiting sparkle must ignore stale animated width and stay at 40",
            40f,
            model.computeGeometry(0f, 400f, 520f, 40f, 40f, 4f, animatedOverlayWidthPx = 200f).width,
            0.01f,
        )

        // Next code's answers must NOT be blocked by stale pointerActive.
        model.syncFromEngineState(
            nowMs = 250L,
            state = composingAiState("sjd", listOf("时间到"), nativeCount = 6),
            rowWidth = 400f,
            candidatesContentWidth = 520f,
        )
        assertEquals(listOf("时间到"), model.suggestions.map { it.text })

        // View contract: notifyTypingKeyPressed and ACTION_POINTER_DOWN reset AI touch/drag state.
        val viewSrc = java.io.File("src/main/kotlin/ink/rea/keytao_app/KeytaoKeyboardView.kt").readText()
        val keyBlock = viewSrc
            .substringAfter("internal fun notifyTypingKeyPressed()")
            .substringBefore("internal fun setAiPanelWorking(")
        assertTrue("MF6: notifyTypingKeyPressed must call resetAiTouch(cancelled = true)", keyBlock.contains("resetAiTouch(cancelled = true)"))
        val pointerDownBlock = viewSrc
            .substringAfter("MotionEvent.ACTION_POINTER_DOWN ->")
            .substringBefore("MotionEvent.ACTION_MOVE ->")
        assertTrue("MF6: ACTION_POINTER_DOWN must reset active AI touch", pointerDownBlock.contains("aiTouchOwner != AiTouchOwner.NONE") && pointerDownBlock.contains("resetAiTouch(cancelled = true)"))
    }

    @Test
    fun smallFixesSingleChipMeasureWindowVisibilityAndFreeRoomTalkBack() {
        val viewSrc = java.io.File("src/main/kotlin/ink/rea/keytao_app/KeytaoKeyboardView.kt").readText()
        // Small 2: refreshAiAreaDragFrame reuses measurements and passes chipsMeasured = true to buildAiChipRects.
        val dragFrameFn = viewSrc
            .substringAfter("private fun refreshAiAreaDragFrame(")
            .substringBefore("private fun refreshAiChipScrollFrame(")
        assertFalse("S2: refreshAiAreaDragFrame must not re-measure via aiAnswersNeededWidthPx", dragFrameFn.contains("aiAnswersNeededWidthPx"))
        assertTrue("S2: refreshAiAreaDragFrame must pass chipsMeasured = true", dragFrameFn.contains("chipsMeasured = true"))

        // Small 5: onWindowVisibilityChanged resets AI touch.
        val visBlock = viewSrc
            .substringAfter("override fun onWindowVisibilityChanged(")
            .substringBefore("private fun showPointerCandidateMenu(")
        assertTrue("S5: onWindowVisibilityChanged must call resetAiTouch(cancelled = true)", visBlock.contains("resetAiTouch(cancelled = true)"))

        // Small 7: TalkBack label/hint for widened FREE_ROOM announces expanded/collapse.
        val a11yBlock = viewSrc
            .substringAfter("val isWidenedFreeRoom =")
            .substringBefore("aiChipRects.forEachIndexed")
        assertTrue("S7: widened FREE_ROOM handle must announce expanded/collapse", a11yBlock.contains("isWidenedFreeRoom -> \"AI 联想，已展开\"") && a11yBlock.contains("isWidenedFreeRoom -> \"收起\""))
    }
}
