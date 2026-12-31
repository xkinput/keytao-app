package ink.rea.keytao_app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class KeytaoCodeSuggestModelTest {
    private val fanganku = KeytaoCodeSuggestionResult(
        suggestion = "fxko",
        codes = listOf(
            KeytaoCodeSuggestionItem("fxk", "复选框"),
            KeytaoCodeSuggestionItem("fxko", null),
            KeytaoCodeSuggestionItem("fxkoo", null),
            KeytaoCodeSuggestionItem("fxkooo", null),
        ),
    )

    private val gaotiezhan = KeytaoCodeSuggestionResult(
        suggestion = "gtqo",
        codes = listOf(
            KeytaoCodeSuggestionItem("gtq", "高铁站"),
            KeytaoCodeSuggestionItem("gtqo", null),
            KeytaoCodeSuggestionItem("gtqoi", null),
            KeytaoCodeSuggestionItem("gtqoio", null),
        ),
    )

    @Test
    fun `rule 1 and 2 - debounce 400ms, immediate on open, auto-fill selected, replace on type, remove on backspace, chip order`() {
        val model = KeytaoCodeSuggestModel(enabled = true)

        // Typing schedules 400ms debounce.
        val effect = model.onWordChanged("方案库")
        assertTrue(effect is CodeSuggestEffect.ScheduleDebounce)
        val sched = effect as CodeSuggestEffect.ScheduleDebounce
        assertEquals("方案库", sched.word)
        assertEquals(400L, sched.delayMs)

        // Debounce fires -> fetch now.
        val fetch = model.onDebounceFired(sched.token, sched.word)
        assertEquals(CodeSuggestEffect.FetchNow(sched.token, "方案库"), fetch)

        // Result fills first free code selected.
        model.onFetchResult(sched.token, "方案库", fanganku)
        assertEquals("fxko", model.codeText)
        assertTrue(model.isSuggestionSelected)

        // Chip order matches picture: free first, taken by other word last.
        val chips = model.chips()
        assertEquals(listOf("fxko", "fxkoo", "fxkooo", "fxk"), chips.map { it.code })
        assertTrue(chips[0].isSelected)
        assertFalse(chips[0].isTaken)
        assertNull(chips[0].secondaryLabel)
        assertTrue(chips[3].isTaken)
        assertEquals("复选框", chips[3].secondaryLabel)

        // First typed letter replaces the selected suggestion.
        model.onCodeAppend("a")
        assertEquals("a", model.codeText)
        assertFalse(model.isSuggestionSelected)

        // Emptying returns suggestion selected, then backspace removes it completely.
        model.onCodeDeleteLast { it.dropLast(1) }
        assertEquals("fxko", model.codeText)
        assertTrue(model.isSuggestionSelected)
        model.onCodeDeleteLast { it.dropLast(1) }
        assertEquals("", model.codeText)
        assertFalse(model.isSuggestionSelected)

        // Tapping any chip (including taken one) puts its code into the field.
        model.onChipSelected("fxk")
        assertEquals("fxk", model.codeText)
        assertFalse(model.isSuggestionSelected)
        assertTrue(model.chips().first { it.code == "fxk" }.isSelected)

        // Opening with a prefilled word fetches immediately (0ms) and puts 已收录 first.
        val prefilled = KeytaoCodeSuggestModel(enabled = true, initialWord = "高铁站")
        val openEffect = prefilled.onOpen()
        assertTrue(openEffect is CodeSuggestEffect.FetchNow)
        val openFetch = openEffect as CodeSuggestEffect.FetchNow
        prefilled.onFetchResult(openFetch.token, openFetch.word, gaotiezhan)
        assertEquals("gtqo", prefilled.codeText)
        assertTrue(prefilled.isSuggestionSelected)
        val gtzChips = prefilled.chips()
        assertEquals(listOf("gtq", "gtqo", "gtqoi", "gtqoio"), gtzChips.map { it.code })
        assertEquals("已收录", gtzChips[0].secondaryLabel)
        assertTrue(gtzChips[0].isTaken)
        assertTrue(gtzChips[1].isSelected)
    }

    @Test
    fun `rule 3 - user-typed code is never overwritten and emptying restores suggestion`() {
        val model = KeytaoCodeSuggestModel(enabled = true)
        model.onCodeAppend("fx")
        val sched = model.onWordChanged("方案库") as CodeSuggestEffect.ScheduleDebounce
        val fetch = model.onDebounceFired(sched.token, sched.word) as CodeSuggestEffect.FetchNow
        model.onFetchResult(fetch.token, fetch.word, fanganku)

        // Code stays user-typed, chips still show with none highlighted.
        assertEquals("fx", model.codeText)
        assertFalse(model.isSuggestionSelected)
        assertEquals(4, model.chips().size)
        assertTrue(model.chips().none { it.isSelected })

        // Emptying code field gives suggestion back (selected).
        model.onCodeDeleteLast { it.dropLast(1) }
        assertEquals("f", model.codeText)
        model.onCodeDeleteLast { it.dropLast(1) }
        assertEquals("fxko", model.codeText)
        assertTrue(model.isSuggestionSelected)

        // Edit mode never auto-fills even if emptied.
        val edit = KeytaoCodeSuggestModel(enabled = true, isEditMode = true, initialWord = "方案库", initialCode = "old")
        val editFetch = edit.onOpen() as CodeSuggestEffect.FetchNow
        edit.onFetchResult(editFetch.token, editFetch.word, fanganku)
        assertEquals("old", edit.codeText)
        assertEquals(4, edit.chips().size)
        edit.onCodeCleared()
        assertEquals("", edit.codeText)
    }

    @Test
    fun `rule 4 - only keytao package enables suggestions`() {
        assertTrue(isKeytaoSuggestPackage("keytao", "keytao"))
        assertTrue(isKeytaoSuggestPackage("keytao", "keytao-dz"))
        assertTrue(isKeytaoSuggestPackage("builtin/keytao", "keytao-yjl"))
        assertTrue(isKeytaoSuggestPackage(null, "keytao-bj"))
        assertFalse(isKeytaoSuggestPackage("xmjd", "xmjd"))
        assertFalse(isKeytaoSuggestPackage("local-keytao", "keytao"))
        assertFalse(isKeytaoSuggestPackage("txjx", "txjx"))

        val disabled = KeytaoCodeSuggestModel(enabled = false, initialWord = "方案库")
        assertEquals(CodeSuggestEffect.None, disabled.onOpen())
        assertEquals(CodeSuggestEffect.None, disabled.onWordChanged("高铁站"))
        assertTrue(disabled.chips().isEmpty())
    }

    @Test
    fun `rule 5 - offline error or empty codes yields empty chips without touching user code`() {
        val model = KeytaoCodeSuggestModel(enabled = true)
        val sched = model.onWordChanged("方案库") as CodeSuggestEffect.ScheduleDebounce
        val fetch = model.onDebounceFired(sched.token, sched.word) as CodeSuggestEffect.FetchNow
        model.onFetchResult(fetch.token, fetch.word, null)
        assertTrue(model.chips().isEmpty())
        assertEquals("", model.codeText)

        // Empty codes payload also leaves chips empty.
        model.onFetchResult(fetch.token, fetch.word, KeytaoCodeSuggestionResult.EMPTY)
        assertTrue(model.chips().isEmpty())
        assertEquals("", model.codeText)

        // Non-Han or >32-char words never trigger a request.
        assertEquals(CodeSuggestEffect.CancelPending, model.onWordChanged("english"))
        assertEquals(CodeSuggestEffect.None, model.onWordChanged("字".repeat(33)))
    }

    @Test
    fun `rule 6 - late answer dropped, same word answered from cache until card closes`() {
        val model = KeytaoCodeSuggestModel(enabled = true)
        val s1 = model.onWordChanged("高铁") as CodeSuggestEffect.ScheduleDebounce
        val f1 = model.onDebounceFired(s1.token, s1.word) as CodeSuggestEffect.FetchNow

        val s2 = model.onWordChanged("高铁站") as CodeSuggestEffect.ScheduleDebounce
        val f2 = model.onDebounceFired(s2.token, s2.word) as CodeSuggestEffect.FetchNow
        model.onFetchResult(f2.token, f2.word, gaotiezhan)
        assertEquals("gtqo", model.codeText)

        // Late answer for old word is dropped.
        model.onFetchResult(
            f1.token,
            f1.word,
            KeytaoCodeSuggestionResult("gt", listOf(KeytaoCodeSuggestionItem("gt", null))),
        )
        assertEquals("gtqo", model.codeText)
        assertEquals(listOf("gtq", "gtqo", "gtqoi", "gtqoio"), model.chips().map { it.code })

        // Switch to 方案库 (new fetch), then back to 高铁站 (cache hit -> Effect.None!).
        val s3 = model.onWordChanged("方案库") as CodeSuggestEffect.ScheduleDebounce
        val f3 = model.onDebounceFired(s3.token, s3.word) as CodeSuggestEffect.FetchNow
        model.onFetchResult(f3.token, f3.word, fanganku)
        assertEquals("fxko", model.codeText)

        val s4 = model.onWordChanged("高铁站") as CodeSuggestEffect.ScheduleDebounce
        assertEquals(CodeSuggestEffect.None, model.onDebounceFired(s4.token, s4.word))
        assertEquals("gtqo", model.codeText)

        // Closing card drops cache and ignores late results.
        model.close()
        assertTrue(model.chips().isEmpty())
        model.onFetchResult(s4.token, "高铁站", gaotiezhan)
        assertTrue(model.chips().isEmpty())
    }

    @Test
    fun `json parser matches rust output and degrades safely on damaged payloads`() {
        val raw = """{"suggestion":"fxko","codes":[{"code":"fxk","taken_by":"复选框"},{"code":"fxko","taken_by":null}]}"""
        val parsed = KeytaoCodeSuggestionResult.fromJson(raw)
        assertEquals("fxko", parsed.suggestion)
        assertEquals(2, parsed.codes.size)
        assertEquals("复选框", parsed.codes[0].takenBy)
        assertNull(parsed.codes[1].takenBy)

        assertEquals(KeytaoCodeSuggestionResult.EMPTY, KeytaoCodeSuggestionResult.fromJson(null))
        assertEquals(KeytaoCodeSuggestionResult.EMPTY, KeytaoCodeSuggestionResult.fromJson("not json"))
    }

    @Test
    fun `quick add popup integrates model for replace-on-type, backspace-remove, chip select, and background wiring`() {
        val scheduled = mutableListOf<Pair<Long, Runnable>>()
        val fetched = mutableListOf<String>()
        val submitted = mutableListOf<Pair<String, String>>()
        val popup = KeytaoQuickAddPopup(
            context = android.content.ContextWrapper(null),
            packageKey = "keytao",
            schemaId = "keytao-dz",
            initialWord = "",
            initialCode = "",
            onRequestPaste = { null },
            onSwitchField = {},
            onSubmit = { w, c -> submitted.add(w to c) },
            onFetchCodeSuggestions = { word, deliver ->
                fetched.add(word)
                deliver(fanganku)
            },
            scheduleDelayed = { delay, action -> scheduled.add(delay to action) },
            cancelDelayed = { action -> scheduled.removeAll { it.second === action } },
            onDismissed = {},
        )

        // Type word -> 400ms debounce scheduled, not yet fetched.
        popup.appendText("方案库")
        assertTrue(fetched.isEmpty())
        assertEquals(1, scheduled.size)
        assertEquals(400L, scheduled.first().first)

        // Fire debounce -> fetches and auto-fills fxko selected.
        scheduled.removeAt(0).second.run()
        assertEquals(listOf("方案库"), fetched)
        assertEquals("fxko", popup.currentCode)
        assertTrue(popup.isCodeSuggestionSelected)

        // Switch to code field: first typed letter replaces selected suggestion.
        popup.focusField(KeytaoQuickAddPopup.Field.CODE)
        popup.appendText("q")
        assertEquals("q", popup.currentCode)
        assertFalse(popup.isCodeSuggestionSelected)

        // Backspace empties user code -> restores suggestion selected; next backspace removes it.
        popup.deleteLastUnit { it.dropLast(1) }
        assertEquals("fxko", popup.currentCode)
        assertTrue(popup.isCodeSuggestionSelected)
        popup.deleteLastUnit { it.dropLast(1) }
        assertEquals("", popup.currentCode)
        assertFalse(popup.isCodeSuggestionSelected)

        // Select taken chip -> submits cleanly.
        popup.selectSuggestedChip("fxk")
        assertEquals("fxk", popup.currentCode)
        popup.submit()
        assertEquals(listOf("方案库" to "fxk"), submitted)

        // Verify Android service wires code suggestions on a background executor without starting engine.
        val serviceSource = java.io.File("src/main/kotlin/ink/rea/keytao_app/KeytaoInputMethodService.kt").readText()
        val fetchBlock = serviceSource
            .substringAfter("onFetchCodeSuggestions = {")
            .substringBefore("onDismissed = {")
        assertTrue("code suggestions must run off the main thread", fetchBlock.contains("codeSuggestExecutor.execute"))
        assertTrue("code suggestions must call KeytaoNativeBridge.suggestKeytaoCodes", fetchBlock.contains("KeytaoNativeBridge.suggestKeytaoCodes"))
        assertFalse("code suggestions must not start or call the Rime engine", fetchBlock.contains("engine."))
    }
}
