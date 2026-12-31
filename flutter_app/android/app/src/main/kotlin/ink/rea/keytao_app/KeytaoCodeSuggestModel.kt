package ink.rea.keytao_app

import org.json.JSONObject
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicLong

data class KeytaoCodeSuggestionItem(
    val code: String,
    val takenBy: String? = null,
)

data class KeytaoCodeSuggestionResult(
    val suggestion: String? = null,
    val codes: List<KeytaoCodeSuggestionItem> = emptyList(),
) {
    companion object {
        val EMPTY = KeytaoCodeSuggestionResult()

        /**
         * Parses Rust `suggest_codes_json` output (already in display chip order).
         * Returns `null` on failure (not cacheable) and [EMPTY] on valid empty result.
         */
        fun fromJson(raw: String?): KeytaoCodeSuggestionResult? {
            if (raw.isNullOrBlank()) return null
            return runCatching {
                val root = JSONObject(raw)
                val codesArr = root.optJSONArray("codes") ?: return null
                val items = buildList {
                    for (i in 0 until codesArr.length()) {
                        val obj = codesArr.optJSONObject(i) ?: continue
                        val code = obj.optString("code").trim().ifEmpty { continue }
                        val takenBy = if (obj.isNull("taken_by")) null else obj.optString("taken_by").trim().ifEmpty { null }
                        add(KeytaoCodeSuggestionItem(code = code, takenBy = takenBy))
                    }
                }
                if (items.isEmpty()) return EMPTY
                val suggestion = if (root.isNull("suggestion")) null else root.optString("suggestion").trim().ifEmpty { null }
                KeytaoCodeSuggestionResult(suggestion = suggestion, codes = items)
            }.getOrNull()
        }
    }
}

internal data class KeytaoCodeChip(
    val code: String,
    val secondaryLabel: String? = null,
    val isTaken: Boolean = false,
    val isSelected: Boolean = false,
)

internal sealed class CodeSuggestEffect {
    data object None : CodeSuggestEffect()
    data object CancelPending : CodeSuggestEffect()
    data class ScheduleDebounce(val token: Int, val word: String, val delayMs: Long) : CodeSuggestEffect()
    data class FetchNow(val token: Int, val word: String) : CodeSuggestEffect()
}

private val OFFICIAL_KEYTAO_SCHEMAS = setOf("keytao", "keytao-dz", "keytao-bj", "keytao-yjl")

internal fun isKeytaoSuggestPackage(packageKey: String?, schemaId: String?): Boolean {
    val pkg = packageKey?.trim()?.lowercase().orEmpty()
    return (pkg == "keytao" || pkg == "builtin/keytao") &&
        schemaId?.trim()?.lowercase().orEmpty() in OFFICIAL_KEYTAO_SCHEMAS
}

internal fun allowsCodeSuggestRequest(
    privacyMode: InputPrivacyMode,
    directInputEditor: Boolean,
): Boolean = privacyMode.allowsAi && !directInputEditor

internal fun isHanCodePoint(cp: Int): Boolean =
    cp == 0x3007 || cp in 0x3400..0x4DBF || cp in 0x4E00..0x9FFF || cp in 0xF900..0xFAFF ||
        cp in 0x20000..0x2A6DF || cp in 0x2A700..0x2B73F || cp in 0x2B740..0x2B81F ||
        cp in 0x2B820..0x2CEAF || cp in 0x2CEB0..0x2EBEF || cp in 0x2EBF0..0x2EE5F ||
        cp in 0x2F800..0x2FA1F || cp in 0x30000..0x323AF

internal fun normalizeCodeSuggestWord(raw: String): String? {
    val trimmed = raw.trim()
    if (trimmed.isEmpty()) return null
    var count = 0
    var hasHan = false
    var index = 0
    while (index < trimmed.length) {
        val cp = trimmed.codePointAt(index)
        index += Character.charCount(cp)
        if (++count > 32) return null
        if (isHanCodePoint(cp)) hasHan = true
    }
    return if (hasHan) trimmed else null
}

/**
 * Single-thread background runner for Android code suggestions.
 * Newest request, card close, schema switch, or shutdown cancels any running native request immediately.
 */
internal class KeytaoCodeSuggestDispatcher(
    private val executor: ExecutorService = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "KeyTao-CodeSuggest").apply { isDaemon = true }
    },
    private val deliverOnMain: (() -> Unit) -> Unit,
    private val cancelNative: () -> Unit = { KeytaoNativeBridge.cancelKeytaoCodeSuggest() },
    private val fetchBlocking: (String) -> KeytaoCodeSuggestionResult?,
    private val canSend: () -> Boolean = { true },
    private val dismissCard: () -> Unit = {},
) {
    private val generation = AtomicLong(0L)
    @Volatile private var cardOpen = false
    @Volatile private var closed = false

    fun openCard(): Long {
        if (closed) return -1L
        cardOpen = true
        return generation.incrementAndGet()
    }

    fun closeCard() {
        cardOpen = false
        cancelPending()
    }

    fun cancelPending() {
        generation.incrementAndGet()
        runCatching { cancelNative() }
    }

    fun onSchemaSwitch() = dismissCard()

    fun submit(
        word: String,
        deliver: (KeytaoCodeSuggestionResult?) -> Unit,
    ) {
        if (closed || !cardOpen || !canSend()) return
        val reqGen = generation.incrementAndGet()
        runCatching { cancelNative() }
        runCatching {
            executor.execute {
                if (closed || !cardOpen || generation.get() != reqGen || !canSend()) return@execute
                val result = try { fetchBlocking(word) } catch (_: Throwable) { null }
                if (!closed && cardOpen && generation.get() == reqGen) {
                    deliverOnMain {
                        if (!closed && cardOpen && generation.get() == reqGen) deliver(result)
                    }
                }
            }
        }
    }

    fun shutdown() {
        closed = true
        closeCard()
        executor.shutdownNow()
    }
}

/**
 * Pure state machine for KeyTao 6 code suggestions inside the Android quick-add card.
 */
internal class KeytaoCodeSuggestModel(
    val enabled: Boolean,
    val isEditMode: Boolean = false,
    initialWord: String = "",
    initialCode: String = "",
) {
    companion object {
        const val DEBOUNCE_MS: Long = 400L
    }

    var wordText: String = initialWord
        private set
    var codeText: String = initialCode.lowercase()
        private set
    var isSuggestionSelected: Boolean = false
        private set

    private var userEditedCode: Boolean = isEditMode || initialCode.isNotEmpty()
    private var suggestionDismissedForWord: Boolean = false
    private var closed: Boolean = false
    private var generation: Int = 0
    private var activeWord: String? = null
    private var resultWord: String? = null
    private var currentResult: KeytaoCodeSuggestionResult? = null
    private val cache = HashMap<String, KeytaoCodeSuggestionResult>()

    fun onOpen(): CodeSuggestEffect {
        if (!enabled || closed) return CodeSuggestEffect.None
        normalizeCodeSuggestWord(wordText) ?: return CodeSuggestEffect.None
        return scheduleForCurrentWord(immediate = true)
    }

    fun onWordChanged(newWord: String): CodeSuggestEffect {
        wordText = newWord
        if (!enabled || closed || normalizeCodeSuggestWord(newWord) == activeWord) {
            return CodeSuggestEffect.None
        }
        suggestionDismissedForWord = false
        return scheduleForCurrentWord(immediate = false)
    }

    fun onDebounceFired(token: Int, word: String): CodeSuggestEffect {
        if (!enabled || closed || token != generation || word != activeWord) return CodeSuggestEffect.None
        cache[word]?.let {
            applyResult(word, it)
            return CodeSuggestEffect.None
        }
        return CodeSuggestEffect.FetchNow(token, word)
    }

    fun onFetchResult(
        token: Int,
        word: String,
        result: KeytaoCodeSuggestionResult?,
        cacheable: Boolean = true,
    ) {
        if (!enabled || closed || token != generation || word != activeWord) return
        if (result == null) {
            clearCurrentSuggestion()
            return
        }
        if (cacheable) cache[word] = result
        applyResult(word, result)
    }

    fun onSubmitStarted() {
        generation++
        if (currentResult == null) activeWord = null
    }

    fun onSubmitFailed(): CodeSuggestEffect {
        if (!enabled || closed) return CodeSuggestEffect.None
        val normalized = normalizeCodeSuggestWord(wordText) ?: return CodeSuggestEffect.None
        if (currentResult != null && resultWord == normalized) return CodeSuggestEffect.None
        return scheduleForCurrentWord(immediate = false)
    }

    private fun scheduleForCurrentWord(immediate: Boolean): CodeSuggestEffect {
        val normalized = normalizeCodeSuggestWord(wordText)
        activeWord = normalized
        val token = ++generation
        clearCurrentSuggestion()
        if (normalized == null) return CodeSuggestEffect.CancelPending
        cache[normalized]?.let {
            applyResult(normalized, it)
            return CodeSuggestEffect.CancelPending
        }
        return if (immediate) {
            CodeSuggestEffect.FetchNow(token, normalized)
        } else {
            CodeSuggestEffect.ScheduleDebounce(token, normalized, DEBOUNCE_MS)
        }
    }

    private fun clearCurrentSuggestion() {
        currentResult = null
        resultWord = null
        if (isSuggestionSelected) {
            codeText = ""
            isSuggestionSelected = false
        }
    }

    private fun applyResult(word: String, result: KeytaoCodeSuggestionResult) {
        val effective = result.takeIf { it.codes.isNotEmpty() }
        currentResult = effective
        resultWord = if (effective != null) word else null
        if (!isEditMode && !userEditedCode && !suggestionDismissedForWord) {
            val free = effective?.suggestion?.takeIf { it.isNotEmpty() }
            if (free != null) {
                codeText = free.lowercase()
                isSuggestionSelected = true
            } else if (isSuggestionSelected) {
                codeText = ""
                isSuggestionSelected = false
            }
        }
    }

    fun onCodeAppend(rawText: String) {
        val filtered = rawText.lowercase().filter { !it.isWhitespace() }
        if (filtered.isEmpty()) return
        codeText = if (isSuggestionSelected) filtered else codeText + filtered
        isSuggestionSelected = false
        userEditedCode = true
        suggestionDismissedForWord = false
    }

    private fun dismissSelectedSuggestion(): Boolean {
        if (!isSuggestionSelected) return false
        codeText = ""
        isSuggestionSelected = false
        suggestionDismissedForWord = true
        userEditedCode = false
        return true
    }

    fun onCodeDeleteLast(dropUnit: (String) -> String) {
        if (dismissSelectedSuggestion() || codeText.isEmpty()) return
        codeText = dropUnit(codeText)
        restoreSuggestionIfEmptied()
    }

    fun onCodeDeleteBefore(deleteCodePoints: Int, replaceOriginal: String?) {
        if (deleteCodePoints <= 0 || dismissSelectedSuggestion()) return
        codeText = KeytaoHostInputGate.applyDeleteBeforeToQuery(codeText, deleteCodePoints, replaceOriginal)
        restoreSuggestionIfEmptied()
    }

    fun onCodeCleared() {
        if (dismissSelectedSuggestion() || codeText.isEmpty()) return
        codeText = ""
        restoreSuggestionIfEmptied()
    }

    private fun restoreSuggestionIfEmptied() {
        if (codeText.isEmpty() && userEditedCode) {
            userEditedCode = false
            suggestionDismissedForWord = false
            val free = if (!isEditMode && resultWord == activeWord) {
                currentResult?.takeIf { it.codes.isNotEmpty() }?.suggestion?.takeIf { it.isNotEmpty() }
            } else null
            if (free != null) {
                codeText = free.lowercase()
                isSuggestionSelected = true
            }
        }
    }

    fun onChipSelected(code: String) {
        val normalized = code.trim().lowercase()
        if (normalized.isEmpty()) return
        codeText = normalized
        isSuggestionSelected = false
        userEditedCode = true
        suggestionDismissedForWord = false
    }

    fun chips(): List<KeytaoCodeChip> {
        if (!enabled) return emptyList()
        val res = currentResult ?: return emptyList()
        val word = resultWord ?: return emptyList()
        val current = codeText.trim().lowercase()
        return res.codes.map { item ->
            val owner = item.takenBy
            KeytaoCodeChip(
                code = item.code,
                secondaryLabel = when (owner) { null -> null; word -> "已收录"; else -> owner },
                isTaken = owner != null,
                isSelected = current.isNotEmpty() && current == item.code.lowercase(),
            )
        }
    }

    fun close() {
        closed = true
        generation++
        cache.clear()
        currentResult = null
        resultWord = null
    }
}
