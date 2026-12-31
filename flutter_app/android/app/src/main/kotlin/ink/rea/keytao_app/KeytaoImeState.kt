package ink.rea.keytao_app

import android.graphics.Bitmap
import org.json.JSONArray
import org.json.JSONObject

data class ClipboardEntry(
    val key: String,
    val text: String? = null,
    val mime: String? = null,
    val name: String? = null,
    val size: Long = 0,
    val width: Int = 0,
    val height: Int = 0,
    val thumb: Bitmap? = null,
    val timestamp: Long = 0L,
    val preview: String = text?.let(::buildClipboardPreview).orEmpty(),
)

data class ClipboardSuggestionChip(
    val id: String,
    val key: String,
    val text: String? = null,
    val timestamp: Long,
    val isMedia: Boolean = false,
    val thumb: Bitmap? = null,
    val preview: String = text?.let(::buildClipboardPreview).orEmpty(),
)

data class KeytaoCandidate(
    val index: Int = 0,
    val text: String,
    val comment: String? = null,
    val replace: String? = null,
    val deleteChars: Int? = null,
    val replaceTail: String? = null,
)

data class CandidateWordTarget(val packageKey: String?, val schema: String, val code: String, val word: String) {
    fun hasSameSource(other: CandidateWordTarget?): Boolean =
        other != null && packageKey == other.packageKey && schema == other.schema && code == other.code
}

data class KeytaoPanelCandidate(
    val index: Int,
    val label: String,
    val text: String,
    val comment: String? = null,
    val selected: Boolean = false,
    val replace: String? = null,
    val deleteChars: Int? = null,
    val replaceTail: String? = null,
)

data class KeytaoPanelNavigation(
    val canGoPrevious: Boolean = false,
    val canGoNext: Boolean = false,
)

data class KeytaoPanelModel(
    val preedit: String? = null,
    val candidates: List<KeytaoPanelCandidate> = emptyList(),
    val navigation: KeytaoPanelNavigation = KeytaoPanelNavigation(),
)

/**
 * `cursor`, `selStart` and `selEnd` are Unicode scalar offsets into [preedit],
 * the unit keytao-core publishes. `InputConnection` counts UTF-16 units, so
 * they have to go through `KeytaoNativeBridge.utf16OffsetFromChars` before they
 * reach the editor. `selStart`/`selEnd` delimit librime's active segment.
 */
data class KeytaoImeState(
    val preedit: String = "",
    val cursor: Int = 0,
    val selStart: Int = 0,
    val selEnd: Int = 0,
    val candidates: List<KeytaoCandidate> = emptyList(),
    val highlightedCandidateIndex: Int = 0,
    val pageSize: Int = 0,
    val page: Int = 0,
    val isLastPage: Boolean = true,
    val committed: String = "",
    val deleteBefore: Int = 0,
    val replaceOriginal: String? = null,
    val selectKeys: String = "",
    val asciiMode: Boolean = false,
    val chordComposer: Boolean = false,
    val schemaId: String = "",
    val schemaName: String = "",
    val accepted: Boolean = false,
    val candidatePanel: KeytaoPanelModel = KeytaoPanelModel(),
    val modifierTapKeys: List<Int> = emptyList(),
    val switchHint: String? = null,
    val prediction: Boolean = false,
    val predictionSource: String? = null,
    val predictionLoading: Boolean = false,
    val cloudStart: Int? = null,
    val cloudFocused: Boolean = false,
) {
    val hasComposition: Boolean
        get() = !prediction && (preedit.isNotEmpty() || candidates.isNotEmpty())

    val hasVisiblePrediction: Boolean
        get() = prediction || predictionLoading

    val nativeCandidates: List<KeytaoCandidate>
        get() = when {
            prediction -> emptyList()
            cloudStart != null -> candidates.take(cloudStart)
            else -> candidates
        }

    val cloudCandidates: List<KeytaoCandidate>
        get() = when {
            prediction -> candidates
            cloudStart != null -> candidates.drop(cloudStart)
            else -> emptyList()
        }

    val nativeCandidatePanel: KeytaoPanelModel
        get() = when {
            prediction -> KeytaoPanelModel()
            cloudStart != null -> candidatePanel.copy(candidates = candidatePanel.candidates.take(cloudStart))
            else -> candidatePanel
        }

    val isPackageSwitcher: Boolean
        get() = schemaId == ".keytao_packages"

    fun withoutTransientCommit() = copy(committed = "", deleteBefore = 0, replaceOriginal = null, accepted = false, switchHint = null)

    companion object {
        fun empty(asciiMode: Boolean = false) = KeytaoImeState(asciiMode = asciiMode)

        fun fromJson(json: String?): KeytaoImeState? {
            if (json.isNullOrBlank()) return null
            return runCatching {
                val root = JSONObject(json)
                val candidates = parseCandidateArray(root.optJSONArray("candidates"))

                KeytaoImeState(
                    preedit = root.safeString("preedit"),
                    cursor = root.optInt("cursor"),
                    selStart = root.optInt("selStart"),
                    selEnd = root.optInt("selEnd"),
                    candidates = candidates,
                    highlightedCandidateIndex = root.optInt("highlightedCandidateIndex"),
                    pageSize = root.optInt("pageSize"),
                    page = root.optInt("page"),
                    isLastPage = root.optBoolean("isLastPage", true),
                    committed = root.safeString("committed"),
                    deleteBefore = root.optInt("delete_before"),
                    replaceOriginal = root.optionalString("replace_original"),
                    selectKeys = root.safeString("selectKeys"),
                    asciiMode = root.optBoolean("asciiMode"),
                    chordComposer = root.optBoolean("chordComposer"),
                    schemaId = root.safeString("schemaId"),
                    schemaName = root.safeString("schemaName"),
                    accepted = root.optBoolean("accepted"),
                    candidatePanel = parsePanelModel(root.optJSONObject("candidatePanel")),
                    modifierTapKeys = root.optJSONArray("modifierTapKeys")?.let { keys ->
                        List(keys.length()) { keys.optInt(it) }
                    }.orEmpty(),
                    switchHint = root.optionalString("switchHint"),
                    prediction = root.optBoolean("prediction"),
                    predictionSource = root.optionalString("prediction_source"),
                    predictionLoading = root.optBoolean("prediction_loading"),
                    cloudStart = root.optInt("cloud_start", -1).takeIf { it >= 0 },
                    cloudFocused = root.optBoolean("cloud_focused"),
                )
            }.getOrNull()
        }

        fun parseCandidateArray(json: String?): List<KeytaoCandidate> {
            if (json.isNullOrBlank()) return emptyList()
            return runCatching { parseCandidateArray(JSONArray(json)) }.getOrDefault(emptyList())
        }

        fun parseCandidateArray(array: JSONArray?): List<KeytaoCandidate> {
            return buildList {
                if (array == null) return@buildList
                for (index in 0 until array.length()) {
                    val candidate = array.optJSONObject(index) ?: continue
                    add(
                        KeytaoCandidate(
                            index = index,
                            text = candidate.safeString("text"),
                            comment = candidate.optionalString("comment"),
                            replace = candidate.optionalString("replace"),
                            deleteChars = candidate.optInt("delete_chars").takeIf { it > 0 },
                            replaceTail = candidate.optionalString("replace_tail"),
                        )
                    )
                }
            }
        }

        private fun parsePanelModel(json: JSONObject?): KeytaoPanelModel {
            if (json == null) return KeytaoPanelModel()
            val candidates = buildList {
                val array = json.optJSONArray("candidates")
                if (array != null) {
                    for (index in 0 until array.length()) {
                        val candidate = array.optJSONObject(index) ?: continue
                        add(
                            KeytaoPanelCandidate(
                                index = candidate.optInt("index", index),
                                label = candidate.safeString("label"),
                                text = candidate.safeString("text"),
                                comment = candidate.optionalString("comment"),
                                selected = candidate.optBoolean("selected"),
                                replace = candidate.optionalString("replace"),
                                deleteChars = candidate.optInt("deleteChars").takeIf { it > 0 },
                                replaceTail = candidate.optionalString("replaceTail"),
                            )
                        )
                    }
                }
            }
            val navigationJson = json.optJSONObject("navigation")
            return KeytaoPanelModel(
                preedit = json.optionalString("preedit"),
                candidates = candidates,
                navigation = KeytaoPanelNavigation(
                    canGoPrevious = navigationJson?.optBoolean("canGoPrevious") ?: false,
                    canGoNext = navigationJson?.optBoolean("canGoNext") ?: false,
                ),
            )
        }

        private fun JSONObject.safeString(name: String): String {
            return optionalString(name).orEmpty()
        }

        private fun JSONObject.optionalString(name: String): String? {
            if (!has(name) || isNull(name)) return null
            return optString(name).takeIf { it.isNotBlank() && it != "null" }
        }
    }
}
