package ink.rea.keytao_app

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

class KeytaoCodeSuggestReviewProofTest {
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

    @Test
    fun `parity table - common cases C1 C2 C3 C4 C7 C8 C9 C10`() {
        // C3: suggestion 'c' is not first free -> Kotlin promotes 'c' before 'b'
        val model = KeytaoCodeSuggestModel(enabled = true)
        val s3 = model.onWordChanged("测词") as CodeSuggestEffect.ScheduleDebounce
        val f3 = model.onDebounceFired(s3.token, s3.word) as CodeSuggestEffect.FetchNow
        model.onFetchResult(
            f3.token,
            f3.word,
            KeytaoCodeSuggestionResult(
                suggestion = "c",
                codes = listOf(
                    KeytaoCodeSuggestionItem("a", "甲"),
                    KeytaoCodeSuggestionItem("b", null),
                    KeytaoCodeSuggestionItem("c", null),
                ),
            ),
        )
        assertEquals("c", model.codeText)
        assertEquals(listOf("c", "b", "a"), model.chips().map { it.code })

        // C4: empty codes with suggestion -> null
        val c4 = KeytaoCodeSuggestionResult.fromJson("""{"codes":[],"suggestion":"x"}""")
        assertNull(c4.suggestion)
        assertTrue(c4.codes.isEmpty())

        // C7: Han + emoji + length boundaries
        assertEquals("〇", normalizeCodeSuggestWord("〇"))
        assertEquals("\uD87A\uDFF0", normalizeCodeSuggestWord("\uD87A\uDFF0")) // U+2EBF0
        assertEquals("高\uD83D\uDE00", normalizeCodeSuggestWord("高\uD83D\uDE00"))
        assertNull(normalizeCodeSuggestWord("\uD83D\uDE00"))
        assertNull(normalizeCodeSuggestWord("hello"))
        assertEquals("AI助手", normalizeCodeSuggestWord("AI助手"))
        val maxOk = "高" + "\uD83D\uDE00".repeat(31)
        val tooLong = "高" + "\uD83D\uDE00".repeat(32)
        assertEquals(maxOk, normalizeCodeSuggestWord(maxOk))
        assertNull(normalizeCodeSuggestWord(tooLong))

        // C8, C9, C10: typed letter replaces, backspace removes, empty user code restores then backspace removes
        val m = KeytaoCodeSuggestModel(enabled = true)
        val s = m.onWordChanged("方案库") as CodeSuggestEffect.ScheduleDebounce
        val f = m.onDebounceFired(s.token, s.word) as CodeSuggestEffect.FetchNow
        m.onFetchResult(f.token, f.word, fanganku)
        assertEquals("fxko", m.codeText)
        assertTrue(m.isSuggestionSelected)
        m.onCodeAppend("g")
        assertEquals("g", m.codeText)
        assertFalse(m.isSuggestionSelected)
        m.onCodeDeleteLast { it.dropLast(1) }
        assertEquals("fxko", m.codeText)
        assertTrue(m.isSuggestionSelected)
        m.onCodeDeleteLast { it.dropLast(1) }
        assertEquals("", m.codeText)
        assertFalse(m.isSuggestionSelected)
    }

    @Test
    fun `PROOF A1 - fast typing word change plus submit within 400ms must NOT submit stale code of old word`() {
        val scheduled = mutableListOf<Pair<Long, Runnable>>()
        val submitted = mutableListOf<Pair<String, String>>()
        val popup = KeytaoQuickAddPopup(
            context = android.content.ContextWrapper(null),
            packageKey = "keytao",
            schemaId = "keytao",
            onRequestPaste = { null },
            onSwitchField = {},
            onSubmit = { w, c -> submitted.add(w to c) },
            onFetchCodeSuggestions = { word, deliver ->
                if (word == "方案") deliver(fangan) else deliver(fanganku)
            },
            scheduleDelayed = { delay, action -> scheduled.add(delay to action) },
            cancelDelayed = { action -> scheduled.removeAll { it.second === action } },
            onDismissed = {},
        )

        popup.appendText("方案")
        scheduled.removeAt(0).second.run()
        assertEquals("fa", popup.currentCode)
        assertTrue(popup.isCodeSuggestionSelected)

        // User continues typing '库' -> word is '方案库', taps 添加 before 400ms debounce fires.
        popup.appendText("库")
        popup.submit()

        assertTrue(
            "Must not submit old word's auto-filled code 'fa' for new word '方案库', got: $submitted",
            submitted.isEmpty(),
        )
    }

    @Test
    fun `PROOF A2 - offline or null fetch after word change must clear previous auto-filled code`() {
        val model = KeytaoCodeSuggestModel(enabled = true)
        val s1 = model.onWordChanged("方案") as CodeSuggestEffect.ScheduleDebounce
        val f1 = model.onDebounceFired(s1.token, s1.word) as CodeSuggestEffect.FetchNow
        model.onFetchResult(f1.token, f1.word, fangan)
        assertEquals("fa", model.codeText)

        val s2 = model.onWordChanged("方案库") as CodeSuggestEffect.ScheduleDebounce
        val f2 = model.onDebounceFired(s2.token, s2.word) as CodeSuggestEffect.FetchNow
        model.onFetchResult(f2.token, f2.word, null, cacheable = false)

        assertEquals(
            "Stale auto-filled code 'fa' must be cleared when new word fetch fails",
            "",
            model.codeText,
        )
    }

    @Test
    fun `PROOF A3 - answer arriving while popup is busy saving must not mutate code`() {
        val scheduled = mutableListOf<Pair<Long, Runnable>>()
        var pendingDeliver: ((KeytaoCodeSuggestionResult?) -> Unit)? = null
        val popup = KeytaoQuickAddPopup(
            context = android.content.ContextWrapper(null),
            packageKey = "keytao",
            schemaId = "keytao",
            onRequestPaste = { null },
            onSwitchField = {},
            onSubmit = { _, _ -> },
            onFetchCodeSuggestions = { word, deliver ->
                if (word == "方案") deliver(fangan) else pendingDeliver = deliver
            },
            scheduleDelayed = { delay, action -> scheduled.add(delay to action) },
            cancelDelayed = { action -> scheduled.removeAll { it.second === action } },
            onDismissed = {},
        )

        popup.appendText("方案")
        scheduled.removeAt(0).second.run()
        popup.appendText("库")
        scheduled.removeAt(0).second.run()
        popup.submit() // busy = true

        pendingDeliver?.invoke(fanganku)
        assertEquals(
            "Code must not be mutated while submit is in flight (busy == true)",
            "fa",
            popup.currentCode,
        )
    }

    @Test
    fun `PROOF A4 - Android service guards privacy, cancels queued requests, and dismisses card on scheme switch`() {
        val service = File("src/main/kotlin/ink/rea/keytao_app/KeytaoInputMethodService.kt").readText()

        // 1. Privacy: openAppPage("add-word") and onFetchCodeSuggestions must check privacyMode / directInputEditor.
        val openAddWordBlock = service
            .substringAfter("""if (page == "add-word") {""")
            .substringBefore("return")
        val fetchBlock = service
            .substringAfter("onFetchCodeSuggestions = {")
            .substringBefore("onDismissed = {")
        assertTrue(
            "add-word / onFetchCodeSuggestions must block private/password/number fields",
            openAddWordBlock.contains("privacyMode") || fetchBlock.contains("privacyMode"),
        )

        // 2. Single-thread executor queueing / post-close leak: must cancel previous queued task or guard before JNI call.
        assertTrue(
            "Must cancel queued tasks or verify card still open & request current before calling native JNI",
            fetchBlock.contains(".cancel(") || fetchBlock.substringBefore("suggestKeytaoCodes").contains("isShowing"),
        )

        // 3. Switching scheme while card open must dismiss quickAddPopup.
        val selectPkgBlock = service
            .substringAfter("private fun selectRimePackageSchema(")
            .substringBefore("private fun selectRimeSchema(")
        assertTrue(
            "selectRimePackageSchema must dismiss quickAddPopup when switching schemes",
            selectPkgBlock.contains("dismissQuickAddPopup"),
        )
    }

    @Test
    fun `PROOF A5 - scheme check rejects third-party keytao-prefixed fallback and matches iOS on easy_en`() {
        assertFalse(
            "Third-party market schema 'keytao-market' must not match when packageKey is null",
            isKeytaoSuggestPackage(null, "keytao-market"),
        )
        assertFalse(
            "easy_en inside keytao package must disable suggest (matching iOS)",
            isKeytaoSuggestPackage("keytao", "easy_en"),
        )
    }

    @Test
    fun `PROOF A6 - selected chip secondary label contrast fails on bright day accent and dark night accent`() {
        // Mirrors KeytaoQuickAddPopup.kt:1076-1096:
        // selectedBg = Color.argb(if (dark) 72 else 40, r, g, b) over cardBg (#FCFDFF / #1E2430)
        // secondaryInk = raw accent!
        val dayCardBg = KeytaoRgba(0xFC, 0xFD, 0xFF, 255)
        val brightDayAccent = KeytaoRgba(0xFA, 0xCC, 0x15, 255) // Tailwind yellow-400
        val daySelectedChipBg = KeytaoColorMath.compositeOver(brightDayAccent.copy(alpha = 40), dayCardBg)
        val dayRatio = KeytaoColorMath.contrastRatio(brightDayAccent, daySelectedChipBg)

        val nightCardBg = KeytaoRgba(0x1E, 0x24, 0x30, 255)
        val darkNightAccent = KeytaoRgba(0x1E, 0x3A, 0x8A, 255) // Tailwind blue-900
        val nightSelectedChipBg = KeytaoColorMath.compositeOver(darkNightAccent.copy(alpha = 72), nightCardBg)
        val nightRatio = KeytaoColorMath.contrastRatio(darkNightAccent, nightSelectedChipBg)

        // Check actual source uses raw `accent` without readableForeground/readableAccent.
        val popupSrc = File("src/main/kotlin/ink/rea/keytao_app/KeytaoQuickAddPopup.kt").readText()
        val usesRawSecondary = popupSrc.contains("val secondaryInk = if (chip.isSelected) accent else mutedInk")

        assertFalse(
            "Selected chip secondary label uses raw accent -> day bright accent contrast=%.2f:1, night dark accent contrast=%.2f:1 (both < 3.0:1)"
                .format(dayRatio, nightRatio),
            usesRawSecondary && (dayRatio < 3.0 || nightRatio < 3.0),
        )
    }
}
