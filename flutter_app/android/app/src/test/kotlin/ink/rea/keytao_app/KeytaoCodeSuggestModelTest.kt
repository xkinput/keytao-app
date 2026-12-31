package ink.rea.keytao_app

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.util.Collections
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

class KeytaoCodeSuggestModelTest {
    private val fangan = KeytaoCodeSuggestionResult(
        suggestion = "fa",
        codes = listOf(KeytaoCodeSuggestionItem("fa", null)),
    )
    private val fanganku = KeytaoCodeSuggestionResult(
        suggestion = "fxko",
        codes = listOf(
            KeytaoCodeSuggestionItem("fxko", null),
            KeytaoCodeSuggestionItem("fxkoo", null),
            KeytaoCodeSuggestionItem("fxkooo", null),
            KeytaoCodeSuggestionItem("fxk", "复选框"),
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

        val effect = model.onWordChanged("方案库")
        assertTrue(effect is CodeSuggestEffect.ScheduleDebounce)
        val sched = effect as CodeSuggestEffect.ScheduleDebounce
        assertEquals("方案库", sched.word)
        assertEquals(400L, sched.delayMs)

        val fetch = model.onDebounceFired(sched.token, sched.word)
        assertEquals(CodeSuggestEffect.FetchNow(sched.token, "方案库"), fetch)

        model.onFetchResult(sched.token, "方案库", fanganku)
        assertEquals("fxko", model.codeText)
        assertTrue(model.isSuggestionSelected)

        val chips = model.chips()
        assertEquals(listOf("fxko", "fxkoo", "fxkooo", "fxk"), chips.map { it.code })
        assertTrue(chips[0].isSelected)
        assertFalse(chips[0].isTaken)
        assertNull(chips[0].secondaryLabel)
        assertTrue(chips[3].isTaken)
        assertEquals("复选框", chips[3].secondaryLabel)

        model.onCodeAppend("a")
        assertEquals("a", model.codeText)
        assertFalse(model.isSuggestionSelected)

        model.onCodeDeleteLast { it.dropLast(1) }
        assertEquals("fxko", model.codeText)
        assertTrue(model.isSuggestionSelected)
        model.onCodeDeleteLast { it.dropLast(1) }
        assertEquals("", model.codeText)
        assertFalse(model.isSuggestionSelected)

        model.onChipSelected("fxk")
        assertEquals("fxk", model.codeText)
        assertFalse(model.isSuggestionSelected)
        assertTrue(model.chips().first { it.code == "fxk" }.isSelected)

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

        assertEquals("fx", model.codeText)
        assertFalse(model.isSuggestionSelected)
        assertEquals(4, model.chips().size)
        assertTrue(model.chips().none { it.isSelected })

        model.onCodeDeleteLast { it.dropLast(1) }
        assertEquals("f", model.codeText)
        model.onCodeDeleteLast { it.dropLast(1) }
        assertEquals("fxko", model.codeText)
        assertTrue(model.isSuggestionSelected)

        val edit = KeytaoCodeSuggestModel(enabled = true, isEditMode = true, initialWord = "方案库", initialCode = "old")
        val editFetch = edit.onOpen() as CodeSuggestEffect.FetchNow
        edit.onFetchResult(editFetch.token, editFetch.word, fanganku)
        assertEquals("old", edit.codeText)
        assertEquals(4, edit.chips().size)
        edit.onCodeCleared()
        assertEquals("", edit.codeText)
    }

    @Test
    fun `rule 4 and 5 - disabled model, offline failure, empty result, and invalid words stay silent`() {
        val disabled = KeytaoCodeSuggestModel(enabled = false, initialWord = "方案库")
        assertEquals(CodeSuggestEffect.None, disabled.onOpen())
        assertEquals(CodeSuggestEffect.None, disabled.onWordChanged("高铁站"))
        assertTrue(disabled.chips().isEmpty())

        val model = KeytaoCodeSuggestModel(enabled = true)
        val sched = model.onWordChanged("方案库") as CodeSuggestEffect.ScheduleDebounce
        val fetch = model.onDebounceFired(sched.token, sched.word) as CodeSuggestEffect.FetchNow
        model.onFetchResult(fetch.token, fetch.word, null)
        assertTrue(model.chips().isEmpty())
        assertEquals("", model.codeText)

        model.onFetchResult(fetch.token, fetch.word, KeytaoCodeSuggestionResult.EMPTY)
        assertTrue(model.chips().isEmpty())
        assertEquals("", model.codeText)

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

        model.onFetchResult(
            f1.token,
            f1.word,
            KeytaoCodeSuggestionResult("gt", listOf(KeytaoCodeSuggestionItem("gt", null))),
        )
        assertEquals("gtqo", model.codeText)
        assertEquals(listOf("gtq", "gtqo", "gtqoi", "gtqoio"), model.chips().map { it.code })

        val s3 = model.onWordChanged("方案库") as CodeSuggestEffect.ScheduleDebounce
        val f3 = model.onDebounceFired(s3.token, s3.word) as CodeSuggestEffect.FetchNow
        model.onFetchResult(f3.token, f3.word, fanganku)
        assertEquals("fxko", model.codeText)

        assertEquals(CodeSuggestEffect.CancelPending, model.onWordChanged("高铁站"))
        assertEquals("gtqo", model.codeText)

        model.close()
        assertTrue(model.chips().isEmpty())
        model.onFetchResult(f3.token, "高铁站", gaotiezhan)
        assertTrue(model.chips().isEmpty())
    }

    @Test
    fun `json parser distinguishes failed null from empty result and degrades safely`() {
        val raw = """{"suggestion":"fxko","codes":[{"code":"fxko","taken_by":null},{"code":"fxk","taken_by":"复选框"}]}"""
        val parsed = KeytaoCodeSuggestionResult.fromJson(raw)!!
        assertEquals("fxko", parsed.suggestion)
        assertEquals(2, parsed.codes.size)
        assertNull(parsed.codes[0].takenBy)
        assertEquals("复选框", parsed.codes[1].takenBy)

        assertEquals(
            KeytaoCodeSuggestionResult.EMPTY,
            KeytaoCodeSuggestionResult.fromJson("""{"suggestion":null,"codes":[]}"""),
        )
        assertNull(KeytaoCodeSuggestionResult.fromJson(null))
        assertNull(KeytaoCodeSuggestionResult.fromJson(""))
        assertNull(KeytaoCodeSuggestionResult.fromJson("not json"))
    }

    @Test
    fun `shared parity fixture C1 to C14 matches Rust reference`() {
        val fixture = JSONObject(
            File("../../../crates/keytao-app-core/fixtures/code_suggest_parity.json").readText(),
        )

        val parseCases = fixture.getJSONArray("parseCases")
        for (i in 0 until parseCases.length()) {
            val c = parseCases.getJSONObject(i)
            val id = c.getString("id")
            val word = c.getString("word")
            val normJson = c.getJSONObject("normalizedResult").toString()
            val parsed = KeytaoCodeSuggestionResult.fromJson(normJson)!!

            val model = KeytaoCodeSuggestModel(enabled = true)
            val s = model.onWordChanged(word) as CodeSuggestEffect.ScheduleDebounce
            val f = model.onDebounceFired(s.token, s.word) as CodeSuggestEffect.FetchNow
            model.onFetchResult(f.token, f.word, parsed)

            val expectedSug = if (c.isNull("expectedSuggestion")) null else c.getString("expectedSuggestion")
            assertEquals("$id: auto-filled suggestion", expectedSug ?: "", model.codeText)

            val expectedChips = c.getJSONArray("expectedChips")
            val actualChips = model.chips()
            assertEquals("$id: chip count", expectedChips.length(), actualChips.size)
            for (j in 0 until expectedChips.length()) {
                val ec = expectedChips.getJSONObject(j)
                val ac = actualChips[j]
                assertEquals("$id chip[$j] code", ec.getString("code"), ac.code)
                val expSec = if (ec.isNull("secondary")) null else ec.getString("secondary")
                assertEquals("$id chip[$j] secondary", expSec, ac.secondaryLabel)
                assertEquals("$id chip[$j] taken", ec.getBoolean("taken"), ac.isTaken)
            }
        }

        val wordCases = fixture.getJSONArray("wordValidationCases")
        for (i in 0 until wordCases.length()) {
            val c = wordCases.getJSONObject(i)
            val id = c.getString("id")
            val expected = if (c.isNull("expected")) null else c.getString("expected")
            assertEquals(id, expected, normalizeCodeSuggestWord(c.getString("input")))
        }

        // C8-C12: interaction state transitions
        val interactions = fixture.getJSONObject("interactionCases")
        val c8 = interactions.getJSONObject("C8")
        val m8 = KeytaoCodeSuggestModel(enabled = true)
        val s8 = m8.onWordChanged(c8.getString("word")) as CodeSuggestEffect.ScheduleDebounce
        val f8 = m8.onDebounceFired(s8.token, s8.word) as CodeSuggestEffect.FetchNow
        m8.onFetchResult(f8.token, f8.word, fanganku)
        assertEquals(c8.getString("initialSuggestion"), m8.codeText)
        m8.onCodeAppend(c8.getString("typed"))
        assertEquals(c8.getString("expectedCode"), m8.codeText)
        assertEquals(c8.getBoolean("expectedSelected"), m8.isSuggestionSelected)

        m8.onCodeDeleteLast { it.dropLast(1) }
        assertEquals(interactions.getJSONObject("C10").getString("expectedAfterClear"), m8.codeText)
        assertTrue(m8.isSuggestionSelected)
        m8.onCodeDeleteLast { it.dropLast(1) }
        assertEquals(interactions.getJSONObject("C9").getString("expectedAfterBackspace"), m8.codeText)
        assertFalse(m8.isSuggestionSelected)

        // C11 & C12: word change clears stale suggestion and failure leaves empty
        val c11 = interactions.getJSONObject("C11")
        val c12 = interactions.getJSONObject("C12")
        val m11 = KeytaoCodeSuggestModel(enabled = true)
        val s11 = m11.onWordChanged(c11.getString("firstWord")) as CodeSuggestEffect.ScheduleDebounce
        val f11 = m11.onDebounceFired(s11.token, s11.word) as CodeSuggestEffect.FetchNow
        val firstSug = c11.getString("firstSuggestion")
        m11.onFetchResult(
            f11.token,
            f11.word,
            KeytaoCodeSuggestionResult(firstSug, listOf(KeytaoCodeSuggestionItem(firstSug, null))),
        )
        val s12 = m11.onWordChanged(c11.getString("secondWord")) as CodeSuggestEffect.ScheduleDebounce
        assertEquals(c11.getString("expectedCodeBeforeReply"), m11.codeText)
        assertTrue(m11.chips().isEmpty())
        val f12 = m11.onDebounceFired(s12.token, s12.word) as CodeSuggestEffect.FetchNow
        m11.onFetchResult(f12.token, f12.word, null, cacheable = false)
        assertEquals(c12.getString("expectedCodeAfterFailure"), m11.codeText)

        val schemeChecks = fixture.getJSONArray("schemeChecks")
        for (i in 0 until schemeChecks.length()) {
            val c = schemeChecks.getJSONObject(i)
            val id = c.getString("id")
            val pkg = if (c.isNull("packageKey")) null else c.getString("packageKey")
            val schema = if (c.isNull("schemaId")) null else c.getString("schemaId")
            assertEquals(id, c.getBoolean("expected"), isKeytaoSuggestPackage(pkg, schema))
        }
    }

    @Test
    fun `word change clears stale preselected code and chips immediately, keeps user code, and does not cache failures`() {
        val scheduled = mutableListOf<Pair<Long, Runnable>>()
        val submitted = mutableListOf<Pair<String, String>>()
        val fetched = mutableListOf<String>()
        var failNext = false
        val popup = KeytaoQuickAddPopup(
            context = android.content.ContextWrapper(null),
            packageKey = "keytao",
            schemaId = "keytao",
            onRequestPaste = { null },
            onSwitchField = {},
            onSubmit = { w, c -> submitted.add(w to c) },
            onFetchCodeSuggestions = { word, deliver ->
                fetched.add(word)
                if (failNext) {
                    deliver(null)
                } else {
                    deliver(if (word == "方案") fangan else fanganku)
                }
            },
            scheduleDelayed = { delay, action -> scheduled.add(delay to action) },
            cancelDelayed = { action -> scheduled.removeAll { it.second === action } },
            onDismissed = {},
        )

        popup.appendText("方案")
        scheduled.removeAt(0).second.run()
        assertEquals("fa", popup.currentCode)
        assertTrue(popup.isCodeSuggestionSelected)

        popup.appendText("库")
        assertEquals("", popup.currentCode)
        assertFalse(popup.isCodeSuggestionSelected)
        assertTrue(popup.suggestModel.chips().isEmpty())
        popup.submit()
        assertTrue("Must not submit stale code for new word", submitted.isEmpty())

        failNext = true
        scheduled.removeAt(0).second.run()
        assertEquals("", popup.currentCode)
        assertTrue(popup.suggestModel.chips().isEmpty())

        failNext = false
        popup.focusField(KeytaoQuickAddPopup.Field.WORD)
        popup.deleteLastUnit { it.dropLast(1) }
        assertEquals("fa", popup.currentCode)
        popup.appendText("库")
        scheduled.removeAt(0).second.run()
        assertEquals("fxko", popup.currentCode)
        assertEquals(2, fetched.count { it == "方案库" })

        popup.focusField(KeytaoQuickAddPopup.Field.CODE)
        popup.appendText("mycd")
        popup.focusField(KeytaoQuickAddPopup.Field.WORD)
        popup.appendText("房")
        assertEquals("mycd", popup.currentCode)
        assertTrue(popup.suggestModel.chips().isEmpty())
    }

    @Test
    fun `MF4 and MF6 - failed save reschedules suggestions, composing submit commits and stays open, 0-candidate preserves preedit`() {
        val scheduled = mutableListOf<Pair<Long, Runnable>>()
        val submitted = mutableListOf<Pair<String, String>>()
        var pendingDeliver: ((KeytaoCodeSuggestionResult?) -> Unit)? = null
        var compositionResponse: Pair<String, String>? = null
        val popup = KeytaoQuickAddPopup(
            context = android.content.ContextWrapper(null),
            packageKey = "keytao",
            schemaId = "keytao",
            onRequestPaste = { null },
            onSwitchField = {},
            onSubmit = { w, c -> submitted.add(w to c) },
            onCommitComposition = {
                val out = compositionResponse
                compositionResponse = null
                out
            },
            onFetchCodeSuggestions = { _, deliver -> pendingDeliver = deliver },
            scheduleDelayed = { delay, action -> scheduled.add(delay to action) },
            cancelDelayed = { action -> scheduled.removeAll { it.second === action } },
            onDismissed = {},
        )

        // MF6 (0 candidates): raw letters stay visible in card, nothing is saved.
        popup.appendText("方案")
        popup.focusField(KeytaoQuickAddPopup.Field.CODE)
        popup.appendText("mycd")
        popup.focusField(KeytaoQuickAddPopup.Field.WORD)
        popup.setPreedit("zzzz")
        compositionResponse = "" to "zzzz"
        popup.submit()
        assertTrue("0-candidate submit must not save", submitted.isEmpty())
        assertEquals("zzzz", popup.currentPreedit)
        assertEquals("方案", popup.currentWord)

        // MF6 (candidate available): commits into word field and stays open with fresh suggestions; next tap saves.
        popup.setPreedit("ku")
        compositionResponse = "库" to ""
        popup.submit()
        assertTrue("First tap commits composition and keeps card open", submitted.isEmpty())
        assertEquals("方案库", popup.currentWord)
        assertEquals("", popup.currentPreedit)
        assertEquals(1, scheduled.size)

        // Second tap submits and cancels pending timer.
        popup.submit()
        assertEquals(listOf("方案库" to "mycd"), submitted)
        assertTrue("Pending debounce timer must be cancelled on submit", scheduled.isEmpty())

        // Late answer while busy does not mutate code or chips.
        pendingDeliver?.invoke(fanganku)
        assertEquals("mycd", popup.currentCode)
        assertTrue(popup.suggestModel.chips().isEmpty())

        // MF4: failed save unlocks card and reschedules suggestions for current word.
        popup.showError("已存在")
        assertEquals("Failed save must reschedule suggestions for 方案库", 1, scheduled.size)
        scheduled.removeAt(0).second.run()
        pendingDeliver?.invoke(fanganku)
        assertEquals(listOf("fxko", "fxkoo", "fxkooo", "fxk"), popup.suggestModel.chips().map { it.code })
    }

    @Test
    fun `MF1 and MF2 - single-thread dispatcher recovers from exceptions and cancels slow requests immediately`() {
        val shouldThrow = AtomicBoolean(true)
        val throwCount = AtomicInteger(0)
        val throwGate = java.util.concurrent.atomic.AtomicReference<CountDownLatch?>(null)
        val recovered = CountDownLatch(1)
        val slowGate = java.util.concurrent.atomic.AtomicReference<CountDownLatch?>(null)
        val slowStarted = CountDownLatch(1)
        val fastDelivered = CountDownLatch(1)
        val cancelCalls = AtomicInteger(0)

        val dispatcher = KeytaoCodeSuggestDispatcher(
            deliverOnMain = { it() },
            cancelNative = {
                cancelCalls.incrementAndGet()
                slowGate.getAndSet(null)?.countDown()
            },
            fetchBlocking = { word ->
                if (word.startsWith("错词") && shouldThrow.get()) {
                    throwCount.incrementAndGet()
                    throwGate.getAndSet(null)?.countDown()
                    throw RuntimeException("simulated JNI failure")
                }
                if (word.startsWith("慢")) {
                    val latch = CountDownLatch(1)
                    slowGate.set(latch)
                    slowStarted.countDown()
                    latch.await(5, TimeUnit.SECONDS)
                    return@KeytaoCodeSuggestDispatcher null
                }
                fanganku
            },
        )
        try {
            // Proof R2-A1: 3 thrown exceptions never leak workers or wedge dispatcher.
            dispatcher.openCard()
            for (i in 0 until 3) {
                val done = CountDownLatch(1)
                throwGate.set(done)
                dispatcher.submit("错词$i") {}
                assertTrue("Throw $i must execute", done.await(2, TimeUnit.SECONDS))
            }
            assertEquals(3, throwCount.get())
            dispatcher.closeCard()
            shouldThrow.set(false)
            dispatcher.openCard()
            dispatcher.submit("方案库") { res ->
                if (res != null) recovered.countDown()
            }
            assertTrue("Dispatcher must recover after exceptions", recovered.await(1, TimeUnit.SECONDS))

            // Proof R2-A2: slow request is cancelled immediately on closeCard, so reopened card's fast word delivers promptly.
            dispatcher.submit("慢词") {}
            assertTrue(slowStarted.await(2, TimeUnit.SECONDS))
            dispatcher.closeCard()
            dispatcher.openCard()
            dispatcher.submit("快词") { res ->
                if (res != null) fastDelivered.countDown()
            }
            assertTrue("Reopened card must not wait behind cancelled slow request", fastDelivered.await(500, TimeUnit.MILLISECONDS))
            assertTrue("cancelNative must be invoked on submit/close", cancelCalls.get() > 0)
        } finally {
            dispatcher.shutdown()
        }
    }

    @Test
    fun `coordinator enforces privacy, dismisses on every schema switch, routes reopen cleanly, and shuts down`() {
        var privacy = InputPrivacyMode(password = true)
        var directInput = false
        var dismissed = 0
        val nativeCalls = Collections.synchronizedList(mutableListOf<String>())
        val delivered = Collections.synchronizedList(mutableListOf<String>())
        val firstStarted = CountDownLatch(1)
        val inflightGate = java.util.concurrent.atomic.AtomicReference<CountDownLatch?>(null)
        val secondDone = CountDownLatch(1)
        val shutdownCancelled = AtomicInteger(0)

        lateinit var dispatcher: KeytaoCodeSuggestDispatcher
        dispatcher = KeytaoCodeSuggestDispatcher(
            deliverOnMain = { it() },
            cancelNative = {
                shutdownCancelled.incrementAndGet()
                inflightGate.getAndSet(null)?.countDown()
            },
            fetchBlocking = { word ->
                nativeCalls.add(word)
                if (word == "旧词") {
                    val latch = CountDownLatch(1)
                    inflightGate.set(latch)
                    firstStarted.countDown()
                    latch.await(5, TimeUnit.SECONDS)
                }
                fanganku
            },
            canSend = { allowsCodeSuggestRequest(privacy, directInput) },
            dismissCard = {
                dismissed++
                dispatcher.closeCard()
            },
        )
        try {
            // (a) Privacy / direct input blocks fetch while card stays open.
            dispatcher.openCard()
            dispatcher.submit("方案库") { delivered.add("blocked-pw") }
            privacy = InputPrivacyMode(noLearning = true)
            dispatcher.submit("方案库") { delivered.add("blocked-incognito") }
            privacy = InputPrivacyMode()
            directInput = true
            dispatcher.submit("方案库") { delivered.add("blocked-number") }
            Thread.sleep(60)
            assertTrue("Privacy-blocked editors must invoke fetch 0 times", nativeCalls.isEmpty())

            // (b) Package / schema / easy_en mode switch dismisses card and cancels waiting request.
            directInput = false
            dispatcher.submit("旧词") { delivered.add("old") }
            assertTrue(firstStarted.await(2, TimeUnit.SECONDS))
            dispatcher.onSchemaSwitch()
            assertEquals(1, dismissed)

            // (c) Close -> reopen routes results only to the new card.
            dispatcher.openCard()
            dispatcher.submit("新词") {
                delivered.add("new")
                secondDone.countDown()
            }
            assertTrue(secondDone.await(1, TimeUnit.SECONDS))
            assertEquals(listOf("new"), delivered.toList())
        } finally {
            // (d) Shutdown cancels native and closes dispatcher.
            val before = shutdownCancelled.get()
            dispatcher.shutdown()
            assertTrue(shutdownCancelled.get() > before)
        }
    }

    @Test
    fun `selected chip text, border, and save button ink meet contrast requirements on every day and night accent`() {
        val accents = listOf(
            KeytaoRgba(0x3F, 0x6F, 0xD8, 255),
            KeytaoRgba(0x6E, 0xA8, 0xFF, 255),
            KeytaoRgba(0xFA, 0xCC, 0x15, 255),
            KeytaoRgba(0x1E, 0x3A, 0x8A, 255),
            KeytaoRgba(0xFF, 0xFF, 0xFF, 255),
            KeytaoRgba(0x00, 0x00, 0x00, 255),
            KeytaoRgba(0x80, 0x80, 0x80, 255),
            KeytaoRgba(0x1E, 0x3A, 0x8A, 64),
            KeytaoRgba(0xFA, 0xCC, 0x15, 64),
            KeytaoRgba(0x00, 0x00, 0x00, 0),
        )
        for (dark in listOf(false, true)) {
            for (accent in accents) {
                val p = resolveQuickAddPaletteColors(accent, dark)
                val selectedBg = KeytaoColorMath.compositeOver(p.selectedChipBgOverlay, p.cardBg)
                val codeRatio = KeytaoColorMath.contrastRatio(p.selectedChipCodeInk, selectedBg)
                val secRatio = KeytaoColorMath.contrastRatio(p.selectedChipSecondaryInk, selectedBg)
                val borderRatio = KeytaoColorMath.contrastRatio(p.selectedChipBorder, selectedBg)
                val saveBg = KeytaoColorMath.compositeOver(accent, p.cardBg)
                val saveRatio = KeytaoColorMath.contrastRatio(p.saveInk, saveBg)

                assertTrue("dark=$dark accent=$accent code contrast=$codeRatio < 4.5", codeRatio >= 4.5)
                assertTrue("dark=$dark accent=$accent secondary contrast=$secRatio < 4.5", secRatio >= 4.5)
                assertTrue("dark=$dark accent=$accent border contrast=$borderRatio < 3.0", borderRatio >= 3.0)
                assertTrue("dark=$dark accent=$accent save ink contrast=$saveRatio < 4.5", saveRatio >= 4.5)
            }
        }
    }
}
