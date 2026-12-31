package ink.rea.keytao_app

import org.json.JSONObject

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

        fun fromJson(raw: String?): KeytaoCodeSuggestionResult {
            if (raw.isNullOrBlank()) return EMPTY
            return runCatching {
                val root = JSONObject(raw)
                val codesArr = root.optJSONArray("codes") ?: return EMPTY
                val items = buildList {
                    for (i in 0 until codesArr.length()) {
                        val obj = codesArr.optJSONObject(i) ?: continue
                        val code = obj.optString("code").trim()
                        if (code.isEmpty()) continue
                        val takenBy = if (obj.isNull("taken_by")) {
                            null
                        } else {
                            obj.optString("taken_by").trim().ifEmpty { null }
                        }
                        add(KeytaoCodeSuggestionItem(code = code, takenBy = takenBy))
                    }
                }
                if (items.isEmpty()) return EMPTY
                val rawSuggestion = if (root.isNull("suggestion")) {
                    null
                } else {
                    root.optString("suggestion").trim().ifEmpty { null }
                }
                val suggestion = rawSuggestion
                    ?.takeIf { candidate -> items.none { it.code == candidate && it.takenBy != null } }
                    ?: items.firstOrNull { it.takenBy == null }?.code
                KeytaoCodeSuggestionResult(suggestion = suggestion, codes = items)
            }.getOrDefault(EMPTY)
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

internal fun isKeytaoSuggestPackage(packageKey: String?, schemaId: String?): Boolean {
    val pkg = packageKey?.trim().orEmpty()
    if (pkg.isNotEmpty()) {
        return pkg.removePrefix("builtin/") == "keytao"
    }
    val schema = schemaId?.trim().orEmpty()
    return schema == "keytao" || schema.startsWith("keytao-")
}

internal fun isHanCodePoint(cp: Int): Boolean =
    cp == 0x3007 ||
        cp in 0x3400..0x4DBF ||
        cp in 0x4E00..0x9FFF ||
        cp in 0xF900..0xFAFF ||
        cp in 0x20000..0x2A6DF ||
        cp in 0x2A700..0x2B73F ||
        cp in 0x2B740..0x2B81F ||
        cp in 0x2B820..0x2CEAF ||
        cp in 0x2CEB0..0x2EBEF ||
        cp in 0x2EBF0..0x2EE5F ||
        cp in 0x2F800..0x2FA1F ||
        cp in 0x30000..0x3134F ||
        cp in 0x31350..0x323AF

internal fun normalizeCodeSuggestWord(raw: String): String? {
    val trimmed = raw.trim()
    if (trimmed.isEmpty()) return null
    var count = 0
    var hasHan = false
    var index = 0
    while (index < trimmed.length) {
        val cp = trimmed.codePointAt(index)
        index += Character.charCount(cp)
        count++
        if (count > 32) return null
        if (isHanCodePoint(cp)) hasHan = true
    }
    return if (hasHan) trimmed else null
}

internal fun pickFirstFreeCode(result: KeytaoCodeSuggestionResult?): String? {
    if (result == null || result.codes.isEmpty()) return null
    val suggested = result.suggestion?.trim()
    if (!suggested.isNullOrEmpty()) {
        val taken = result.codes.any { it.code == suggested && it.takenBy != null }
        if (!taken) return suggested
    }
    return result.codes.firstOrNull { it.takenBy == null }?.code
}

/**
 * Pure state machine for KeyTao 6 code suggestions inside the Android quick-add card.
 * Keeps no Android view or thread references so every rule is unit-testable on JVM.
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
        val normalized = normalizeCodeSuggestWord(wordText) ?: return CodeSuggestEffect.None
        activeWord = normalized
        val token = ++generation
        return CodeSuggestEffect.FetchNow(token, normalized)
    }

    fun onWordChanged(newWord: String): CodeSuggestEffect {
        wordText = newWord
        if (!enabled || closed) return CodeSuggestEffect.None
        val normalized = normalizeCodeSuggestWord(newWord)
        if (normalized == activeWord) return CodeSuggestEffect.None
        activeWord = normalized
        suggestionDismissedForWord = false
        val token = ++generation
        if (normalized == null) {
            currentResult = null
            resultWord = null
            if (isSuggestionSelected) {
                codeText = ""
                isSuggestionSelected = false
            }
            return CodeSuggestEffect.CancelPending
        }
        return CodeSuggestEffect.ScheduleDebounce(token, normalized, DEBOUNCE_MS)
    }

    fun onDebounceFired(token: Int, word: String): CodeSuggestEffect {
        if (!enabled || closed || token != generation || word != activeWord) {
            return CodeSuggestEffect.None
        }
        val cached = cache[word]
        if (cached != null) {
            applyResult(word, cached)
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
            currentResult = null
            resultWord = null
            return
        }
        if (cacheable) {
            cache[word] = result
        }
        applyResult(word, result)
    }

    private fun applyResult(word: String, result: KeytaoCodeSuggestionResult) {
        val effective = result.takeIf { it.codes.isNotEmpty() }
        currentResult = effective
        resultWord = if (effective != null) word else null
        if (!isEditMode && !userEditedCode && !suggestionDismissedForWord) {
            val free = pickFirstFreeCode(effective)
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
        if (isSuggestionSelected) {
            codeText = filtered
            isSuggestionSelected = false
        } else {
            codeText += filtered
        }
        userEditedCode = true
        suggestionDismissedForWord = false
    }

    fun onCodeDeleteLast(dropUnit: (String) -> String) {
        if (isSuggestionSelected) {
            codeText = ""
            isSuggestionSelected = false
            suggestionDismissedForWord = true
            userEditedCode = false
            return
        }
        if (codeText.isEmpty()) return
        codeText = dropUnit(codeText)
        restoreSuggestionIfEmptied()
    }

    fun onCodeDeleteBefore(deleteCodePoints: Int, replaceOriginal: String?) {
        if (deleteCodePoints <= 0) return
        if (isSuggestionSelected) {
            codeText = ""
            isSuggestionSelected = false
            suggestionDismissedForWord = true
            userEditedCode = false
            return
        }
        codeText = KeytaoHostInputGate.applyDeleteBeforeToQuery(codeText, deleteCodePoints, replaceOriginal)
        restoreSuggestionIfEmptied()
    }

    fun onCodeCleared() {
        if (isSuggestionSelected) {
            codeText = ""
            isSuggestionSelected = false
            suggestionDismissedForWord = true
            userEditedCode = false
            return
        }
        if (codeText.isEmpty()) return
        codeText = ""
        restoreSuggestionIfEmptied()
    }

    private fun restoreSuggestionIfEmptied() {
        if (codeText.isEmpty() && userEditedCode) {
            userEditedCode = false
            suggestionDismissedForWord = false
            if (!isEditMode && resultWord == activeWord) {
                val free = pickFirstFreeCode(currentResult)
                if (free != null) {
                    codeText = free.lowercase()
                    isSuggestionSelected = true
                }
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
        val sameWord = mutableListOf<KeytaoCodeSuggestionItem>()
        val free = mutableListOf<KeytaoCodeSuggestionItem>()
        val takenOther = mutableListOf<KeytaoCodeSuggestionItem>()
        for (item in res.codes) {
            when (val owner = item.takenBy) {
                null -> free.add(item)
                word -> sameWord.add(item)
                else -> takenOther.add(item)
            }
        }
        val preferred = pickFirstFreeCode(res)
        if (preferred != null) {
            val idx = free.indexOfFirst { it.code == preferred }
            if (idx > 0) {
                val chosen = free.removeAt(idx)
                free.add(0, chosen)
            }
        }
        val current = codeText.trim().lowercase()
        val ordered = sameWord + free + takenOther
        return ordered.map { item ->
            val owner = item.takenBy
            val secondary = when {
                owner == null -> null
                owner == word -> "已收录"
                else -> owner
            }
            KeytaoCodeChip(
                code = item.code,
                secondaryLabel = secondary,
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
