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
    fun `rule 4 - only official keytao package and four official schemas enable suggestions`() {
        assertTrue(isKeytaoSuggestPackage("keytao", "keytao"))
        assertTrue(isKeytaoSuggestPackage("keytao", "keytao-dz"))
        assertTrue(isKeytaoSuggestPackage("builtin/keytao", "keytao-bj"))
        assertTrue(isKeytaoSuggestPackage("builtin/keytao", "keytao-yjl"))
        assertFalse(isKeytaoSuggestPackage(null, "keytao-bj"))
        assertFalse(isKeytaoSuggestPackage(null, "keytao-market"))
        assertFalse(isKeytaoSuggestPackage("keytao", "easy_en"))
        assertFalse(isKeytaoSuggestPackage("builtin/keytao", "keytao-custom"))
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

        // Switch to 方案库 (new fetch), then back to 高铁站 (immediate cache hit -> CancelPending, no fetch!).
        val s3 = model.onWordChanged("方案库") as CodeSuggestEffect.ScheduleDebounce
        val f3 = model.onDebounceFired(s3.token, s3.word) as CodeSuggestEffect.FetchNow
        model.onFetchResult(f3.token, f3.word, fanganku)
        assertEquals("fxko", model.codeText)

        assertEquals(CodeSuggestEffect.CancelPending, model.onWordChanged("高铁站"))
        assertEquals("gtqo", model.codeText)

        // Closing card drops cache and ignores late results.
        model.close()
        assertTrue(model.chips().isEmpty())
        model.onFetchResult(f3.token, "高铁站", gaotiezhan)
        assertTrue(model.chips().isEmpty())
    }

    @Test
    fun `json parser distinguishes failed null from empty result and degrades safely`() {
        val raw = """{"suggestion":"fxko","codes":[{"code":"fxk","taken_by":"复选框"},{"code":"fxko","taken_by":null}]}"""
        val parsed = KeytaoCodeSuggestionResult.fromJson(raw)!!
        assertEquals("fxko", parsed.suggestion)
        assertEquals(2, parsed.codes.size)
        assertEquals("复选框", parsed.codes[0].takenBy)
        assertNull(parsed.codes[1].takenBy)

        // Valid empty result ("nothing found") returns EMPTY (cacheable).
        assertEquals(
            KeytaoCodeSuggestionResult.EMPTY,
            KeytaoCodeSuggestionResult.fromJson("""{"suggestion":null,"codes":[]}"""),
        )
        // Null, blank, or malformed payload returns null (failed, not cacheable).
        assertNull(KeytaoCodeSuggestionResult.fromJson(null))
        assertNull(KeytaoCodeSuggestionResult.fromJson(""))
        assertNull(KeytaoCodeSuggestionResult.fromJson("not json"))
    }

    @Test
    fun `shared parity fixture C1 to C14 matches Rust reference`() {
        val fixture = JSONObject(
            File("../../../crates/keytao-app-core/fixtures/code_suggest_parity.json").readText(),
        )

        // C1-C6: normalized Rust result -> suggestion and chip order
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

        // C7: word validation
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

        // C10 + C9
        m8.onCodeDeleteLast { it.dropLast(1) }
        assertEquals(interactions.getJSONObject("C10").getString("expectedAfterClear"), m8.codeText)
        assertTrue(m8.isSuggestionSelected)
        m8.onCodeDeleteLast { it.dropLast(1) }
        assertEquals(interactions.getJSONObject("C9").getString("expectedAfterBackspace"), m8.codeText)
        assertFalse(m8.isSuggestionSelected)

        // C13-C14: scheme checks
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

        // Changing word to 方案库 immediately clears stale preselected code and chips; submit is blocked.
        popup.appendText("库")
        assertEquals("", popup.currentCode)
        assertFalse(popup.isCodeSuggestionSelected)
        assertTrue(popup.suggestModel.chips().isEmpty())
        popup.submit()
        assertTrue("Must not submit stale code for new word", submitted.isEmpty())

        // Failed fetch leaves both empty and is NOT cached.
        failNext = true
        scheduled.removeAt(0).second.run()
        assertEquals("", popup.currentCode)
        assertTrue(popup.suggestModel.chips().isEmpty())

        // Switching back to 方案 (cached immediately!) and then to 方案库 retries network because failure was not cached.
        failNext = false
        popup.focusField(KeytaoQuickAddPopup.Field.WORD)
        popup.deleteLastUnit { it.dropLast(1) }
        assertEquals("fa", popup.currentCode)
        popup.appendText("库")
        scheduled.removeAt(0).second.run()
        assertEquals("fxko", popup.currentCode)
        assertEquals(2, fetched.count { it == "方案库" })

        // User-typed code is never touched when changing word.
        popup.focusField(KeytaoQuickAddPopup.Field.CODE)
        popup.appendText("mycd")
        popup.focusField(KeytaoQuickAddPopup.Field.WORD)
        popup.appendText("房")
        assertEquals("mycd", popup.currentCode)
        assertTrue(popup.suggestModel.chips().isEmpty())
    }

    @Test
    fun `submit cancels pending suggest timer, ignores late answers while busy, and commits open composition first`() {
        val scheduled = mutableListOf<Pair<Long, Runnable>>()
        val submitted = mutableListOf<Pair<String, String>>()
        var pendingDeliver: ((KeytaoCodeSuggestionResult?) -> Unit)? = null
        var committedText: String? = "库"
        val popup = KeytaoQuickAddPopup(
            context = android.content.ContextWrapper(null),
            packageKey = "keytao",
            schemaId = "keytao",
            onRequestPaste = { null },
            onSwitchField = {},
            onSubmit = { w, c -> submitted.add(w to c) },
            onCommitComposition = {
                val out = committedText
                committedText = null
                out
            },
            onFetchCodeSuggestions = { _, deliver -> pendingDeliver = deliver },
            scheduleDelayed = { delay, action -> scheduled.add(delay to action) },
            cancelDelayed = { action -> scheduled.removeAll { it.second === action } },
            onDismissed = {},
        )

        // Small 2: user types '方案', sets custom code 'mycd', returns to word with open composition '库', taps 添加.
        popup.appendText("方案")
        popup.focusField(KeytaoQuickAddPopup.Field.CODE)
        popup.appendText("mycd")
        popup.focusField(KeytaoQuickAddPopup.Field.WORD)
        popup.setPreedit("ku")
        // Pending debounce timer is scheduled; submit must commit '库', cancel pending timer, and submit ('方案库', 'mycd').
        popup.submit()
        assertEquals(listOf("方案库" to "mycd"), submitted)
        assertTrue("Pending debounce timer must be cancelled on submit", scheduled.isEmpty())

        // Reset via showError, start an in-flight request, then submit and deliver while busy -> must not mutate code/chips.
        popup.showError("retry")
        popup.appendText("台")
        scheduled.removeAt(0).second.run()
        popup.submit()
        pendingDeliver?.invoke(fanganku)
        assertEquals("mycd", popup.currentCode)
        assertTrue(popup.suggestModel.chips().isEmpty())
    }

    @Test
    fun `dispatcher does not wait behind an abandoned blocked request and drops waiting requests on card close`() {
        val blockedStarted = CountDownLatch(1)
        val releaseBlocked = CountDownLatch(1)
        val secondDelivered = CountDownLatch(1)
        val nativeCalls = Collections.synchronizedList(mutableListOf<String>())
        val delivered = Collections.synchronizedList(mutableListOf<String>())

        val dispatcher = KeytaoCodeSuggestDispatcher(
            maxConcurrent = 2,
            deliverOnMain = { it() },
            fetchBlocking = { word ->
                nativeCalls.add(word)
                if (word.startsWith("阻塞")) {
                    blockedStarted.countDown()
                    releaseBlocked.await(5, TimeUnit.SECONDS)
                }
                KeytaoCodeSuggestionResult(
                    suggestion = "ok",
                    codes = listOf(KeytaoCodeSuggestionItem("ok", null)),
                )
            },
        )
        try {
            val cardGen = dispatcher.openCard()

            // 1. First request blocks; second request must run immediately without waiting behind it.
            dispatcher.submit(cardGen, "阻塞一") { delivered.add("阻塞一") }
            assertTrue(blockedStarted.await(2, TimeUnit.SECONDS))
            dispatcher.submit(cardGen, "新词") {
                delivered.add("新词")
                secondDelivered.countDown()
            }
            assertTrue("New word must not wait behind abandoned blocked request", secondDelivered.await(2, TimeUnit.SECONDS))
            assertEquals(listOf("新词"), delivered.toList())
            releaseBlocked.countDown()

            // 2. Fill both worker slots with blocking requests, queue a waiting word, then close the card.
            val bothBlocked = CountDownLatch(2)
            val releaseAll = CountDownLatch(1)
            val afterCloseCalls = AtomicInteger(0)
            val deliveredAfterClose = AtomicInteger(0)
            val dispatcher2 = KeytaoCodeSuggestDispatcher(
                maxConcurrent = 2,
                deliverOnMain = { it() },
                fetchBlocking = { word ->
                    if (word.startsWith("占槽")) {
                        bothBlocked.countDown()
                        releaseAll.await(5, TimeUnit.SECONDS)
                    } else {
                        afterCloseCalls.incrementAndGet()
                    }
                    fanganku
                },
            )
            try {
                val gen2 = dispatcher2.openCard()
                dispatcher2.submit(gen2, "占槽一") { deliveredAfterClose.incrementAndGet() }
                dispatcher2.submit(gen2, "占槽二") { deliveredAfterClose.incrementAndGet() }
                assertTrue(bothBlocked.await(2, TimeUnit.SECONDS))

                // Queue waiting word while pool is full, then close the card before releasing workers.
                dispatcher2.submit(gen2, "关闭后绝不能发出") { deliveredAfterClose.incrementAndGet() }
                dispatcher2.closeCard(gen2)
                releaseAll.countDown()
                Thread.sleep(100)

                assertEquals("Waiting request must never reach native after card closes", 0, afterCloseCalls.get())
                assertEquals("Nothing may deliver after card closes", 0, deliveredAfterClose.get())
            } finally {
                dispatcher2.shutdown()
            }
        } finally {
            dispatcher.shutdown()
        }
    }

    @Test
    fun `privacy gate blocks password, private, and number fields while card stays usable`() {
        assertTrue(allowsCodeSuggestRequest(InputPrivacyMode(), directInputEditor = false))
        assertTrue(allowsCodeSuggestRequest(InputPrivacyMode(noSuggestions = true), directInputEditor = false))
        assertFalse(allowsCodeSuggestRequest(InputPrivacyMode(password = true), directInputEditor = false))
        assertFalse(allowsCodeSuggestRequest(InputPrivacyMode(noLearning = true), directInputEditor = false))
        assertFalse(allowsCodeSuggestRequest(InputPrivacyMode(), directInputEditor = true))

        val nativeCount = AtomicInteger(0)
        val allow = AtomicBoolean(false)
        val dispatcher = KeytaoCodeSuggestDispatcher(
            maxConcurrent = 2,
            deliverOnMain = { it() },
            fetchBlocking = {
                nativeCount.incrementAndGet()
                fanganku
            },
        )
        try {
            val gen = dispatcher.openCard()
            dispatcher.submit(gen, "方案库", canSend = { allow.get() }) {}
            Thread.sleep(60)
            assertEquals("Privacy-blocked field must never invoke native suggest", 0, nativeCount.get())
        } finally {
            dispatcher.shutdown()
        }
    }

    @Test
    fun `selected chip text, border, and save button ink meet contrast requirements on every day and night accent`() {
        val accents = listOf(
            KeytaoRgba(0x3F, 0x6F, 0xD8, 255), // default day blue
            KeytaoRgba(0x6E, 0xA8, 0xFF, 255), // default night blue
            KeytaoRgba(0xFA, 0xCC, 0x15, 255), // bright day yellow
            KeytaoRgba(0x1E, 0x3A, 0x8A, 255), // dark night navy
            KeytaoRgba(0xFF, 0xFF, 0xFF, 255), // pure white
            KeytaoRgba(0x00, 0x00, 0x00, 255), // pure black
            KeytaoRgba(0x80, 0x80, 0x80, 255), // mid grey
            KeytaoRgba(0x1E, 0x3A, 0x8A, 64),  // translucent dark accent
            KeytaoRgba(0xFA, 0xCC, 0x15, 64),  // translucent bright accent
            KeytaoRgba(0x00, 0x00, 0x00, 0),   // transparent accent
        )
        for (dark in listOf(false, true)) {
            for (accent in accents) {
                val p = resolveQuickAddPaletteColors(accent, dark)
                val codeRatio = KeytaoColorMath.contrastRatio(p.selectedChipCodeInk, p.selectedChipBgComposited)
                val secRatio = KeytaoColorMath.contrastRatio(p.selectedChipSecondaryInk, p.selectedChipBgComposited)
                val borderRatio = KeytaoColorMath.contrastRatio(p.selectedChipBorder, p.selectedChipBgComposited)
                val saveBg = KeytaoColorMath.compositeOver(accent, p.cardBg)
                val saveRatio = KeytaoColorMath.contrastRatio(p.saveInk, saveBg)

                assertTrue("dark=$dark accent=$accent code contrast=$codeRatio < 4.5", codeRatio >= 4.5)
                assertTrue("dark=$dark accent=$accent secondary contrast=$secRatio < 4.5", secRatio >= 4.5)
                assertTrue("dark=$dark accent=$accent border contrast=$borderRatio < 3.0", borderRatio >= 3.0)
                assertTrue("dark=$dark accent=$accent save ink contrast=$saveRatio < 4.5", saveRatio >= 4.5)
            }
        }
    }

    @Test
    fun `quick add popup integrates model and service wires dispatcher, privacy, and scheme-switch dismiss`() {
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

        // Verify Android service wiring: bounded dispatcher, privacy check in onFetchCodeSuggestions (not blocking add-word),
        // closeCard on dismiss, and dismissQuickAddPopup on scheme/package switch.
        val serviceSource = File("src/main/kotlin/ink/rea/keytao_app/KeytaoInputMethodService.kt").readText()
        val fetchBlock = serviceSource
            .substringAfter("onFetchCodeSuggestions = {")
            .substringBefore("onDismissed = {")
        assertTrue("onFetchCodeSuggestions must guard privacy", fetchBlock.contains("allowsCodeSuggestRequest(privacyMode, directInputEditor)"))
        assertTrue("onFetchCodeSuggestions must dispatch through bounded dispatcher", fetchBlock.contains("codeSuggestDispatcher.submit("))
        assertFalse("onFetchCodeSuggestions must not start or call the Rime engine", fetchBlock.contains("engine."))

        val selectPkgBlock = serviceSource
            .substringAfter("private fun selectRimePackageSchema(")
            .substringBefore("private fun selectRimeSchema(")
        val selectSchemaBlock = serviceSource
            .substringAfter("private fun selectRimeSchema(")
            .substringBefore("private fun setRimeOption(")
        assertTrue("selectRimePackageSchema must dismiss quickAddPopup", selectPkgBlock.contains("dismissQuickAddPopup()"))
        assertTrue("selectRimeSchema must dismiss quickAddPopup", selectSchemaBlock.contains("dismissQuickAddPopup()"))
    }
}
