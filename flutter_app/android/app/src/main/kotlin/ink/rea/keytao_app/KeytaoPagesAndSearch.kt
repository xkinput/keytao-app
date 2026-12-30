package ink.rea.keytao_app

import android.view.KeyEvent
import android.view.inputmethod.InputConnection
import java.text.BreakIterator
import java.util.Locale
import kotlin.math.abs
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min

internal data class KeytaoPageTab(
    val label: String,
    val targetLayer: String,
    val spec: KeySpec,
)

internal data class KeytaoPageCell(
    val text: String,
    val spec: KeySpec,
    val column: Int,
    val row: Int,
    val left: Float,
    val top: Float,
    val right: Float,
    val bottom: Float,
    val isWide: Boolean,
    val isRecent: Boolean = false,
)

internal data class KeytaoPageVerticalMetrics(
    val headerTop: Float,
    val headerHeight: Float,
    val bodyTop: Float,
    val bodyBottom: Float,
    val footerTop: Float,
    val footerHeight: Float,
)

internal data class KeytaoPageBodyLayout(
    val recentColumns: Int,
    val recentWide: Boolean,
    val mainColumns: Int,
    val mainWide: Boolean,
    val cellHeight: Float,
    val recentLabelTop: Float?,
    val recentLabelBottom: Float?,
    val recentCells: List<KeytaoPageCell>,
    val dividerY: Float?,
    val mainCells: List<KeytaoPageCell>,
    val contentHeight: Float,
) {
    val allCells: List<KeytaoPageCell>
        get() = if (recentCells.isEmpty()) mainCells else recentCells + mainCells
}

internal data class KeytaoFooterItemLayout(
    val id: String,
    val label: String,
    val left: Float,
    val right: Float,
    val weight: Float,
    val isSegment: Boolean,
)

internal data class KeytaoSearchStripAndRowsLayout(
    val barInset: Float,
    val stripTop: Float,
    val stripHeight: Float,
    val stripBottom: Float,
    val letterStartY: Float,
    val letterRowHeight: Float,
    val letterRowGap: Float,
)

internal enum class KeytaoSearchStripHitKind { CELL, LETTER, EMPTY }

internal data class KeytaoSearchStripHit(
    val kind: KeytaoSearchStripHitKind,
    val index: Int? = null,
)

internal data class KeytaoSearchIndexEntry(
    val text: String,
    val keywords: List<String>,
    val tabLabels: List<String> = emptyList(),
)

internal class KeytaoPreparedSearchEntry(
    val text: String,
    val lowerText: String,
    val words: List<String>,
    val tabWords: List<String>,
    val names: List<String>,
    val dataOrder: Int,
)

internal class KeytaoPreparedSearchIndex(
    val entries: List<KeytaoPreparedSearchEntry>,
) {
    companion object {
        val EMPTY = KeytaoPreparedSearchIndex(emptyList())

        fun build(rawEntries: List<KeytaoSearchIndexEntry>): KeytaoPreparedSearchIndex {
            val seen = HashSet<String>(rawEntries.size)
            val prepared = ArrayList<KeytaoPreparedSearchEntry>(rawEntries.size)
            var order = 0
            for (entry in rawEntries) {
                if (entry.text.isBlank() || !seen.add(entry.text)) continue
                val words = ArrayList<String>(entry.keywords.size)
                for (kw in entry.keywords) {
                    val lowered = kw.trim().lowercase(Locale.ROOT)
                    if (lowered.isNotEmpty()) words.add(lowered)
                }
                val tabWords = ArrayList<String>(entry.tabLabels.size)
                for (tl in entry.tabLabels) {
                    val lowered = tl.trim().lowercase(Locale.ROOT)
                    if (lowered.isNotEmpty()) tabWords.add(lowered)
                }
                val names = KeytaoUnifiedSearch.extractNames(words)
                prepared.add(
                    KeytaoPreparedSearchEntry(
                        text = entry.text,
                        lowerText = entry.text.lowercase(Locale.ROOT),
                        words = words,
                        tabWords = tabWords,
                        names = names,
                        dataOrder = order++,
                    ),
                )
            }
            return KeytaoPreparedSearchIndex(prepared)
        }
    }
}

internal data class KeytaoSearchOrigin(
    val navigation: KeyboardNavigationState,
    val bodyScrollY: Float,
    val tabScrollX: Float,
)

internal data class KeytaoSearchLanguageToggle(
    val searchEnglishMode: Boolean,
    val dropComposition: Boolean,
    val keepQuery: Boolean = true,
)

internal class KeytaoSearchLanguageSession {
    var active: Boolean = false
        private set
    var searchEnglishMode: Boolean = false
        private set
    var savedKeyboardEnglishMode: Boolean = false
        private set

    fun enter(keyboardEnglishMode: Boolean) {
        active = true
        savedKeyboardEnglishMode = keyboardEnglishMode
        searchEnglishMode = keyboardEnglishMode
    }

    fun toggle(hasComposition: Boolean): KeytaoSearchLanguageToggle {
        searchEnglishMode = !searchEnglishMode
        return KeytaoSearchLanguageToggle(
            searchEnglishMode = searchEnglishMode,
            dropComposition = hasComposition,
            keepQuery = true,
        )
    }

    fun toggleWithChordRelease(
        hasComposition: Boolean,
        releaseChords: () -> Unit,
    ): KeytaoSearchLanguageToggle {
        if (active && !searchEnglishMode) {
            releaseChords()
        }
        return toggle(hasComposition)
    }

    fun exit(): Boolean {
        val restore = savedKeyboardEnglishMode
        active = false
        searchEnglishMode = restore
        return restore
    }
}

internal enum class KeytaoSearchLifecycleAction {
    KEEP_AND_SYNC,
    CLOSE,
    NO_OP,
}

internal object KeytaoUnifiedSearchLifecycle {
    fun onCreateInputView(searchActive: Boolean): KeytaoSearchLifecycleAction =
        if (searchActive) KeytaoSearchLifecycleAction.KEEP_AND_SYNC else KeytaoSearchLifecycleAction.NO_OP

    fun onConfigurationChangedFinished(
        searchActive: Boolean,
        inputViewShown: Boolean,
        hasInputView: Boolean,
        windowHiddenDuringConfigChange: Boolean,
        enteredCandidateStripOnly: Boolean,
    ): KeytaoSearchLifecycleAction {
        if (!searchActive) return KeytaoSearchLifecycleAction.NO_OP
        if (!inputViewShown || !hasInputView || windowHiddenDuringConfigChange || enteredCandidateStripOnly) {
            return KeytaoSearchLifecycleAction.CLOSE
        }
        return KeytaoSearchLifecycleAction.KEEP_AND_SYNC
    }

    fun onEvaluateInputViewShown(
        searchActive: Boolean,
        wasCandidateStripOnly: Boolean,
        isCandidateStripOnly: Boolean,
    ): KeytaoSearchLifecycleAction {
        if (!searchActive) return KeytaoSearchLifecycleAction.NO_OP
        return if (!wasCandidateStripOnly && isCandidateStripOnly) {
            KeytaoSearchLifecycleAction.CLOSE
        } else {
            KeytaoSearchLifecycleAction.NO_OP
        }
    }

    fun onWindowHidden(
        searchActive: Boolean,
        configurationChanging: Boolean,
    ): KeytaoSearchLifecycleAction =
        if (searchActive && !configurationChanging) KeytaoSearchLifecycleAction.CLOSE else KeytaoSearchLifecycleAction.NO_OP

    fun onFinishInputView(
        searchActive: Boolean,
        configurationChanging: Boolean,
    ): KeytaoSearchLifecycleAction =
        if (searchActive && !configurationChanging) KeytaoSearchLifecycleAction.CLOSE else KeytaoSearchLifecycleAction.NO_OP

    fun onFinishInput(searchActive: Boolean): KeytaoSearchLifecycleAction =
        if (searchActive) KeytaoSearchLifecycleAction.CLOSE else KeytaoSearchLifecycleAction.NO_OP

    fun onStartInputView(
        searchActive: Boolean,
        resetNavigationForShow: Boolean,
    ): KeytaoSearchLifecycleAction {
        if (!searchActive) return KeytaoSearchLifecycleAction.NO_OP
        return if (resetNavigationForShow) KeytaoSearchLifecycleAction.CLOSE else KeytaoSearchLifecycleAction.KEEP_AND_SYNC
    }

    fun onPresentationReload(
        searchActive: Boolean,
        inputViewShown: Boolean,
        hasInputView: Boolean,
    ): KeytaoSearchLifecycleAction {
        if (!searchActive) return KeytaoSearchLifecycleAction.NO_OP
        return if (inputViewShown && hasInputView) {
            KeytaoSearchLifecycleAction.KEEP_AND_SYNC
        } else {
            KeytaoSearchLifecycleAction.CLOSE
        }
    }

    fun isSearchVisibleOrHostOpen(
        serviceSearchActive: Boolean,
        viewSearchActive: Boolean,
        inputViewShown: Boolean,
        hasInputView: Boolean,
        viewShowsCandidateStripOnly: Boolean,
    ): Boolean {
        if (!serviceSearchActive) return true
        return inputViewShown && hasInputView && viewSearchActive && !viewShowsCandidateStripOnly
    }
}

internal object KeytaoKeyPressLanguagePolicy {
    /**
     * Single canonical answer to "is this key press English" shared across
     * beginKeyTouch, onChordKey, hardware chord tracking, and text/rime input.
     * True whenever unified search is open in English, even if engine.asciiMode is false.
     */
    fun isKeyPressEnglish(
        searchActive: Boolean,
        searchEnglishMode: Boolean,
        keyboardEnglishMode: Boolean,
    ): Boolean = if (searchActive) searchEnglishMode else keyboardEnglishMode

    fun allowsChordComposer(
        chordComposer: Boolean,
        searchActive: Boolean,
        searchEnglishMode: Boolean,
        keyboardEnglishMode: Boolean,
        allowsChordInput: Boolean,
    ): Boolean = chordComposer &&
        !isKeyPressEnglish(searchActive, searchEnglishMode, keyboardEnglishMode) &&
        allowsChordInput
}

/**
 * Single host-InputConnection gate enforced while unified search is open.
 * Every IME write/delete/selection/key/action targeting the host app passes
 * through this gate so text is routed to the search query or dropped, never
 * leaking into the host text field. Only [commitSearchResult] writes to the
 * host app while search is open (Contract E).
 */
internal class KeytaoHostInputGate(
    private val isSearchActive: () -> Boolean,
    private val onSearchAppend: (String) -> Unit,
    private val onSearchDeleteBefore: (deleteCodePoints: Int, replaceOriginal: String?) -> Unit = { _, _ -> },
    private val isWordCardActive: () -> Boolean = { false },
    private val onWordCardAppend: (String) -> Unit = {},
    private val onWordCardDeleteBefore: (deleteCodePoints: Int, replaceOriginal: String?) -> Unit = { _, _ -> },
) {
    private fun isModalOwnerActive(): Boolean = isWordCardActive() || isSearchActive()

    fun allowsHostKeyEvent(): Boolean = !isModalOwnerActive()

    fun hostConnection(connection: InputConnection?): InputConnection? =
        if (isModalOwnerActive()) null else connection

    fun commitSearchResult(connection: InputConnection?, text: String): Boolean {
        if (text.isEmpty()) return false
        if (isWordCardActive()) {
            onWordCardAppend(text)
            return true
        }
        if (connection == null) return false
        return connection.commitText(text, 1)
    }

    fun commitText(connection: InputConnection?, text: String, routeToSearch: Boolean = true): Boolean {
        if (text.isEmpty()) return false
        if (isWordCardActive()) {
            if (routeToSearch) onWordCardAppend(text)
            return true
        }
        if (isSearchActive()) {
            if (routeToSearch) onSearchAppend(text)
            return true
        }
        return connection?.commitText(text, 1) == true
    }

    fun setVoiceComposingText(connection: InputConnection?, text: String): Boolean {
        if (isModalOwnerActive()) return false
        return connection?.setComposingText(text, 1) == true
    }

    fun commitVoiceText(connection: InputConnection?, text: String): Boolean {
        if (text.isEmpty() || isModalOwnerActive()) return false
        return connection?.commitText(text, 1) == true
    }

    fun applyEngineState(
        connection: InputConnection?,
        deleteBefore: Int,
        replaceOriginal: String?,
        committed: String,
        onHost: (InputConnection) -> Unit,
    ): Boolean {
        if (isWordCardActive()) {
            if (deleteBefore > 0) {
                onWordCardDeleteBefore(deleteBefore, replaceOriginal)
            }
            if (committed.isNotEmpty()) {
                onWordCardAppend(committed)
            }
            return true
        }
        if (isSearchActive()) {
            if (deleteBefore > 0) {
                onSearchDeleteBefore(deleteBefore, replaceOriginal)
            }
            if (committed.isNotEmpty()) {
                onSearchAppend(committed)
            }
            return true
        }
        connection?.let(onHost)
        return false
    }

    fun commitLineBreak(connection: InputConnection?): Boolean {
        if (isModalOwnerActive()) return false
        return connection?.commitText("\n", 1) == true
    }

    fun finishComposingText(connection: InputConnection?): Boolean {
        if (isModalOwnerActive()) return false
        return connection?.finishComposingText() == true
    }

    fun deleteSurroundingText(connection: InputConnection?, beforeLength: Int, afterLength: Int): Boolean {
        if (isModalOwnerActive()) return false
        return connection?.deleteSurroundingText(beforeLength, afterLength) == true
    }

    fun deleteSurroundingTextInCodePoints(connection: InputConnection?, beforeLength: Int, afterLength: Int): Boolean {
        if (isModalOwnerActive()) return false
        return connection?.deleteSurroundingTextInCodePoints(beforeLength, afterLength) == true
    }

    fun setSelection(connection: InputConnection?, start: Int, end: Int): Boolean {
        if (isModalOwnerActive()) return false
        return connection?.setSelection(start, end) == true
    }

    fun sendKeyEvent(connection: InputConnection?, event: KeyEvent): Boolean {
        if (isModalOwnerActive()) return false
        return connection?.sendKeyEvent(event) == true
    }

    fun performEditorAction(connection: InputConnection?, actionId: Int): Boolean {
        if (isModalOwnerActive()) return false
        return connection?.performEditorAction(actionId) == true
    }

    fun performContextMenuAction(connection: InputConnection?, actionId: Int): Boolean {
        if (isModalOwnerActive()) return false
        return connection?.performContextMenuAction(actionId) == true
    }

    fun clearMetaKeyStates(connection: InputConnection?, states: Int): Boolean {
        if (isModalOwnerActive()) return false
        return connection?.clearMetaKeyStates(states) == true
    }

    companion object {
        fun applyDeleteBeforeToQuery(
            query: String,
            deleteCodePoints: Int,
            replaceOriginal: String?,
        ): String {
            if (query.isEmpty() || deleteCodePoints <= 0) return query
            if (!replaceOriginal.isNullOrEmpty() && query.endsWith(replaceOriginal)) {
                return query.dropLast(replaceOriginal.length)
            }
            var end = query.length
            var remaining = deleteCodePoints
            while (remaining > 0 && end > 0) {
                val cp = Character.codePointBefore(query, end)
                end -= Character.charCount(cp)
                remaining--
            }
            return query.substring(0, end)
        }
    }
}

internal object KeytaoRecentEntriesPolicy {
    const val DEFAULT_MAX_COUNT = 32

    fun record(
        existing: List<String>,
        entry: String,
        allowsLearning: Boolean,
        maxCount: Int = DEFAULT_MAX_COUNT,
    ): List<String> {
        if (!allowsLearning || entry.isBlank() || maxCount <= 0) return existing
        return (listOf(entry) + existing.filterNot { it == entry }).take(maxCount)
    }

    fun visible(
        stored: List<String>,
        allowsLearning: Boolean,
        maxCount: Int = DEFAULT_MAX_COUNT,
    ): List<String> {
        if (!allowsLearning || maxCount <= 0) return emptyList()
        return stored.asSequence().filter { it.isNotBlank() }.distinct().take(maxCount).toList()
    }
}

internal object KeytaoSymbolOpticalCenter {
    /**
     * Horizontal X offset (for Paint.Align.CENTER) that centers a symbol's ink bounds
     * inside its cell while keeping the common baseline unchanged.
     * Emoji, kaomoji / wide cells, empty ink bounds, and entries wider than the cell
     * stay at offset 0f.
     */
    fun horizontalOffsetPx(
        text: String,
        isEmoji: Boolean,
        isWide: Boolean,
        advanceWidthPx: Float,
        inkLeftPx: Float,
        inkRightPx: Float,
        cellWidthPx: Float,
    ): Float {
        if (isEmoji || isWide || text.isEmpty()) return 0f
        val inkWidth = inkRightPx - inkLeftPx
        if (advanceWidthPx <= 0f || inkWidth <= 0f || cellWidthPx <= 0f) return 0f
        if (advanceWidthPx > cellWidthPx || inkWidth > cellWidthPx) return 0f
        return advanceWidthPx * 0.5f - (inkLeftPx + inkRightPx) * 0.5f
    }
}

internal object KeytaoPageLayout {
    const val RECENT_LABEL_HEIGHT_DP = 20f
    const val CELL_HEIGHT_DP = 42f
    const val DIVIDER_MARGIN_DP = 4f
    const val DIVIDER_THICKNESS_DP = 1f
    const val DIVIDER_SLOT_HEIGHT_DP = DIVIDER_MARGIN_DP * 2f + DIVIDER_THICKNESS_DP
    const val DEFAULT_FOOTER_HEIGHT_DP = 44f
    const val MIN_FOOTER_HEIGHT_DP = 36f
    const val MIN_HEADER_HEIGHT_DP = 30f
    const val SEARCH_STRIP_HEIGHT_DP = 44f
    const val STANDARD_CELL_TARGET_WIDTH_DP = 56f
    const val WIDE_CELL_TARGET_WIDTH_DP = 112f
    const val TAB_HORIZONTAL_PADDING_DP = 11f
    const val TAB_GAP_DP = 2f
    const val HEADER_SIDE_GAP_DP = 4f
    const val RECENT_MAX_ROWS = 2

    const val FOOTER_WEIGHT_ABC = 1.15f
    const val FOOTER_WEIGHT_NUMBERS = 1.15f
    const val FOOTER_WEIGHT_SEGMENT = 2.3f
    const val FOOTER_WEIGHT_SPACE = 3.2f
    const val FOOTER_WEIGHT_BACKSPACE = 1.15f
    const val FOOTER_WEIGHT_ENTER = 1.25f

    const val LEGACY_EMOJI_RECENT_LAYER = "symbols_emoji_recent"
    const val DEFAULT_FIRST_EMOJI_LAYER = "symbols_emoji_face"

    fun isEmojiLayer(layer: String): Boolean = layer.startsWith("symbols_emoji_")

    fun isSymbolFamilyLayer(layer: String): Boolean = layer == "symbols" || layer.startsWith("symbols_")

    fun normalizePageLayer(
        layer: String,
        firstEmojiLayer: String = DEFAULT_FIRST_EMOJI_LAYER,
    ): String {
        if (layer == LEGACY_EMOJI_RECENT_LAYER) return firstEmojiLayer
        return layer
    }

    fun isTabbedPageRows(rows: List<List<KeySpec>>): Boolean {
        if (rows.size < 3) return false
        val header = rows.first()
        return header.isNotEmpty() && header.all { it.action.type == KeyCommandTypes.KEYBOARD_MODE }
    }

    fun extractPageTabs(
        rows: List<List<KeySpec>>,
        isEmojiPage: Boolean,
    ): List<KeytaoPageTab> {
        if (!isTabbedPageRows(rows)) return emptyList()
        return rows.first().mapNotNull { spec ->
            val target = spec.action.value?.trim().orEmpty()
            if (target.isEmpty()) return@mapNotNull null
            if (isEmojiPage) {
                if (target == LEGACY_EMOJI_RECENT_LAYER || spec.label.trim() == "最近") return@mapNotNull null
                if (target == "symbols:last" || (isSymbolFamilyLayer(target) && !isEmojiLayer(target))) {
                    return@mapNotNull null
                }
            } else {
                if (target == "emoji:last" || isEmojiLayer(target)) return@mapNotNull null
            }
            KeytaoPageTab(label = spec.label, targetLayer = target, spec = spec)
        }
    }

    fun extractTabEntries(rows: List<List<KeySpec>>): List<KeySpec> {
        val bodyRows = if (isTabbedPageRows(rows)) rows.drop(1).dropLast(1) else rows
        val result = ArrayList<KeySpec>()
        for (row in bodyRows) {
            for (spec in row) {
                val text = entryText(spec)
                if (text.isEmpty()) continue
                result.add(spec)
            }
        }
        return result
    }

    fun entryText(spec: KeySpec): String {
        val raw = spec.value.ifBlank { spec.label }
        return raw.trim()
    }

    fun visibleCharacterCount(text: String): Int {
        if (text.isEmpty()) return 0
        val iterator = BreakIterator.getCharacterInstance(Locale.ROOT)
        iterator.setText(text)
        var count = 0
        var start = iterator.first()
        var end = iterator.next()
        while (end != BreakIterator.DONE) {
            if (end > start) count++
            start = end
            end = iterator.next()
        }
        return count
    }

    fun isLongEntry(text: String, isEmojiPage: Boolean): Boolean {
        if (isEmojiPage) return false
        return visibleCharacterCount(text) > 3
    }

    fun gridColumns(bodyWidth: Float, wide: Boolean, density: Float = 1f): Int {
        val safeDensity = density.coerceAtLeast(0.5f)
        val widthDp = (bodyWidth / safeDensity).coerceAtLeast(0f)
        return if (wide) {
            max(4, floor((widthDp / WIDE_CELL_TARGET_WIDTH_DP).toDouble()).toInt())
        } else {
            max(8, floor((widthDp / STANDARD_CELL_TARGET_WIDTH_DP).toDouble()).toInt())
        }
    }

    fun computeVerticalMetrics(
        totalHeight: Float,
        barHeight: Float,
        verticalGap: Float,
        density: Float = 1f,
    ): KeytaoPageVerticalMetrics {
        val safeTotal = totalHeight.coerceAtLeast(0f)
        val safeGap = verticalGap.coerceAtLeast(0f)
        val minInset = KeytaoRowLayout.MIN_BAR_INSET_DP * density
        val minHeader = MIN_HEADER_HEIGHT_DP * density
        val inset = KeytaoRowLayout.barInset(
            barHeight = barHeight,
            verticalGap = safeGap,
            minInset = minInset,
            minControlHeight = minHeader,
        )
        val headerHeight = (barHeight - 2f * inset).coerceAtLeast(minHeader).coerceAtMost(safeTotal)
        val headerTop = inset.coerceAtMost((safeTotal - headerHeight).coerceAtLeast(0f))
        val desiredFooter = DEFAULT_FOOTER_HEIGHT_DP * density
        val minFooter = MIN_FOOTER_HEIGHT_DP * density
        val minBodyAllowance = CELL_HEIGHT_DP * density
        val bodyTop = (headerTop + headerHeight + safeGap).coerceAtMost(safeTotal)
        val roomBelowHeader = (safeTotal - bodyTop - 2f * safeGap).coerceAtLeast(0f)
        val footerHeight = if (roomBelowHeader - desiredFooter >= minBodyAllowance) {
            desiredFooter
        } else {
            (roomBelowHeader - minBodyAllowance).coerceIn(minFooter, desiredFooter)
                .coerceAtMost((safeTotal - bodyTop - safeGap).coerceAtLeast(0f))
        }
        val footerTop = (safeTotal - safeGap - footerHeight).coerceAtLeast(bodyTop)
        val bodyBottom = (footerTop - safeGap).coerceAtLeast(bodyTop)
        return KeytaoPageVerticalMetrics(
            headerTop = headerTop,
            headerHeight = headerHeight,
            bodyTop = bodyTop,
            bodyBottom = bodyBottom,
            footerTop = footerTop,
            footerHeight = footerHeight,
        )
    }

    fun layoutBody(
        bodyLeft: Float,
        bodyWidth: Float,
        isEmojiPage: Boolean,
        isKaomojiLayer: Boolean,
        recents: List<KeySpec>,
        entries: List<KeySpec>,
        density: Float = 1f,
    ): KeytaoPageBodyLayout {
        val safeWidth = bodyWidth.coerceAtLeast(1f)
        val cellHeight = CELL_HEIGHT_DP * density
        val recentItemsClean = recents.filter { entryText(it).isNotEmpty() }
        val mainItemsClean = entries.filter { entryText(it).isNotEmpty() }

        val recentWide = !isEmojiPage && recentItemsClean.any { isLongEntry(entryText(it), false) }
        val recentColumns = gridColumns(safeWidth, wide = recentWide, density = density)
        val cappedRecents = recentItemsClean.take(recentColumns * RECENT_MAX_ROWS)

        val mainWide = !isEmojiPage && (isKaomojiLayer || mainItemsClean.any { isLongEntry(entryText(it), false) })
        val mainColumns = gridColumns(safeWidth, wide = mainWide, density = density)

        var y = 0f
        var recentLabelTop: Float? = null
        var recentLabelBottom: Float? = null
        var dividerY: Float? = null
        val recentCells = ArrayList<KeytaoPageCell>(cappedRecents.size)

        if (cappedRecents.isNotEmpty()) {
            recentLabelTop = y
            y += RECENT_LABEL_HEIGHT_DP * density
            recentLabelBottom = y
            val cellWidth = safeWidth / recentColumns
            cappedRecents.forEachIndexed { index, spec ->
                val col = index % recentColumns
                val row = index / recentColumns
                val cellLeft = bodyLeft + col * cellWidth
                val cellTop = y + row * cellHeight
                recentCells.add(
                    KeytaoPageCell(
                        text = entryText(spec),
                        spec = spec,
                        column = col,
                        row = row,
                        left = cellLeft,
                        top = cellTop,
                        right = cellLeft + cellWidth,
                        bottom = cellTop + cellHeight,
                        isWide = recentWide,
                        isRecent = true,
                    ),
                )
            }
            val recentRowCount = (cappedRecents.size + recentColumns - 1) / recentColumns
            y += recentRowCount * cellHeight
            dividerY = y + (DIVIDER_MARGIN_DP + DIVIDER_THICKNESS_DP * 0.5f) * density
            y += DIVIDER_SLOT_HEIGHT_DP * density
        }

        val mainCells = ArrayList<KeytaoPageCell>(mainItemsClean.size)
        if (mainItemsClean.isNotEmpty()) {
            val cellWidth = safeWidth / mainColumns
            mainItemsClean.forEachIndexed { index, spec ->
                val col = index % mainColumns
                val row = index / mainColumns
                val cellLeft = bodyLeft + col * cellWidth
                val cellTop = y + row * cellHeight
                mainCells.add(
                    KeytaoPageCell(
                        text = entryText(spec),
                        spec = spec,
                        column = col,
                        row = row,
                        left = cellLeft,
                        top = cellTop,
                        right = cellLeft + cellWidth,
                        bottom = cellTop + cellHeight,
                        isWide = mainWide,
                        isRecent = false,
                    ),
                )
            }
            val mainRowCount = (mainItemsClean.size + mainColumns - 1) / mainColumns
            y += mainRowCount * cellHeight
        }

        return KeytaoPageBodyLayout(
            recentColumns = recentColumns,
            recentWide = recentWide,
            mainColumns = mainColumns,
            mainWide = mainWide,
            cellHeight = cellHeight,
            recentLabelTop = recentLabelTop,
            recentLabelBottom = recentLabelBottom,
            recentCells = recentCells,
            dividerY = dividerY,
            mainCells = mainCells,
            contentHeight = y,
        )
    }

    fun layoutFooter(
        viewWidth: Float,
        outerInset: Float,
        horizontalGap: Float,
        hasPageSegment: Boolean,
    ): List<KeytaoFooterItemLayout> {
        val items = if (hasPageSegment) {
            listOf(
                Triple("abc", "ABC", FOOTER_WEIGHT_ABC),
                Triple("numbers", "123", FOOTER_WEIGHT_NUMBERS),
                Triple("segment", "表情|符号", FOOTER_WEIGHT_SEGMENT),
                Triple("space", "空格", FOOTER_WEIGHT_SPACE),
                Triple("backspace", "⌫", FOOTER_WEIGHT_BACKSPACE),
                Triple("enter", "↵", FOOTER_WEIGHT_ENTER),
            )
        } else {
            listOf(
                Triple("abc", "ABC", FOOTER_WEIGHT_ABC),
                Triple("numbers", "123", FOOTER_WEIGHT_NUMBERS),
                Triple("space", "空格", FOOTER_WEIGHT_SPACE + FOOTER_WEIGHT_SEGMENT),
                Triple("backspace", "⌫", FOOTER_WEIGHT_BACKSPACE),
                Triple("enter", "↵", FOOTER_WEIGHT_ENTER),
            )
        }
        val gapCount = (items.size - 1).coerceAtLeast(0)
        val totalWeight = items.sumOf { it.third.toDouble() }.toFloat().coerceAtLeast(1f)
        val usableWidth = (viewWidth - 2f * outerInset - gapCount * horizontalGap).coerceAtLeast(0f)
        val unitWidth = usableWidth / totalWeight
        var x = outerInset
        return items.map { (id, label, weight) ->
            val width = weight * unitWidth
            val item = KeytaoFooterItemLayout(
                id = id,
                label = label,
                left = x,
                right = x + width,
                weight = weight,
                isSegment = id == "segment",
            )
            x += width + horizontalGap
            item
        }
    }

    fun scrollTabIntoView(
        currentScrollX: Float,
        tabLeftInContent: Float,
        tabRightInContent: Float,
        viewportWidth: Float,
        contentWidth: Float,
    ): Float {
        val maxScroll = (contentWidth - viewportWidth).coerceAtLeast(0f)
        var next = currentScrollX.coerceIn(0f, maxScroll)
        if (tabLeftInContent < next) {
            next = tabLeftInContent
        } else if (tabRightInContent > next + viewportWidth) {
            next = tabRightInContent - viewportWidth
        }
        return next.coerceIn(0f, maxScroll)
    }

    private const val CELL_EDGE_EPS = 0.5f
    private const val CELL_BOUND_EPS = 1e-3f

    /**
     * Bounded hit-test for cells in the search result row or the emoji/symbol page body.
     *
     * A point (x, y) must lie inside [surface] (all four sides) and either inside a cell
     * (with floating-point epsilon so contiguous neighbouring cells leave no dead point)
     * or inside the outer keyboard margin adjacent to a cell touching [contentLeft] or
     * [contentRight] (keeping the cell's vertical bounds).
     */
    fun findBoundedCellIndex(
        x: Float,
        y: Float,
        boxes: List<KeyHitBox>,
        contentLeft: Float,
        contentRight: Float,
        surface: KeyTouchSurface,
    ): Int? {
        if (boxes.isEmpty() || !surface.contains(x, y)) return null
        val limit = CELL_BOUND_EPS
        for (index in boxes.indices) {
            if (boxes[index].contains(x, y)) return index
        }
        var bestIndex = -1
        var bestDistSq = Float.POSITIVE_INFINITY
        var bestCenterDistSq = Float.POSITIVE_INFINITY
        for (index in boxes.indices) {
            val box = boxes[index]
            val atOuterLeft = box.left <= contentLeft + CELL_EDGE_EPS
            val atOuterRight = box.right >= contentRight - CELL_EDGE_EPS
            val minX = if (atOuterLeft) surface.left else box.left - limit
            val maxX = if (atOuterRight) surface.right else box.right + limit
            val minY = box.top - limit
            val maxY = box.bottom + limit
            if (x < minX || x > maxX || y < minY || y > maxY) continue
            val dx = when {
                x < box.left -> box.left - x
                x > box.right -> x - box.right
                else -> 0f
            }
            val dy = when {
                y < box.top -> box.top - y
                y > box.bottom -> y - box.bottom
                else -> 0f
            }
            val distSq = dx * dx + dy * dy
            val cx = (box.left + box.right) * 0.5f
            val cy = (box.top + box.bottom) * 0.5f
            val centerDistSq = (x - cx) * (x - cx) + (y - cy) * (y - cy)
            if (
                distSq < bestDistSq - 0.001f ||
                (abs(distSq - bestDistSq) <= 0.001f && centerDistSq < bestCenterDistSq)
            ) {
                bestDistSq = distSq
                bestCenterDistSq = centerDistSq
                bestIndex = index
            }
        }
        return bestIndex.takeIf { it >= 0 }
    }

    fun isInEmptySearchStripLetterReach(
        y: Float,
        letterStartY: Float,
        letterRowGap: Float,
    ): Boolean {
        val halfRowGap = (letterRowGap * 0.5f).coerceAtLeast(0f)
        return y >= letterStartY - halfRowGap
    }

    fun resolveSearchStripTouch(
        x: Float,
        y: Float,
        stripBoxes: List<KeyHitBox>,
        stripViewportLeft: Float,
        stripViewportTop: Float,
        stripViewportRight: Float,
        stripViewportBottom: Float,
        outerLeft: Float,
        outerRight: Float,
        letterStartY: Float,
        letterRowGap: Float,
        keyBoxes: List<KeyHitBox>,
        keySurfaceBottom: Float,
    ): KeytaoSearchStripHit {
        if (x < outerLeft || x >= outerRight) {
            return KeytaoSearchStripHit(KeytaoSearchStripHitKind.EMPTY, null)
        }
        val stripSurface = KeyTouchSurface(
            left = outerLeft,
            top = stripViewportTop,
            right = outerRight,
            bottom = stripViewportBottom,
        )
        if (stripViewportRight > stripViewportLeft && stripSurface.contains(x, y)) {
            val cellIndex = findBoundedCellIndex(
                x = x,
                y = y,
                boxes = stripBoxes,
                contentLeft = stripViewportLeft,
                contentRight = stripViewportRight,
                surface = stripSurface,
            )
            if (cellIndex != null) {
                return KeytaoSearchStripHit(KeytaoSearchStripHitKind.CELL, cellIndex)
            }
        }
        val keySurfaceTop = min(stripViewportBottom, letterStartY - (letterRowGap * 0.5f).coerceAtLeast(0f))
        val keySurface = KeyTouchSurface(
            left = outerLeft,
            top = keySurfaceTop,
            right = outerRight,
            bottom = keySurfaceBottom,
        )
        if (y >= stripViewportBottom || isInEmptySearchStripLetterReach(y, letterStartY, letterRowGap)) {
            val keyIndex = KeytaoRowLayout.findNearestKeyIndex(x, y, keyBoxes, keySurface)
            if (keyIndex != null) {
                return KeytaoSearchStripHit(KeytaoSearchStripHitKind.LETTER, keyIndex)
            }
        }
        return KeytaoSearchStripHit(KeytaoSearchStripHitKind.EMPTY, null)
    }

    fun computeSearchStripAndRows(
        barHeight: Float,
        keyboardBottom: Float,
        rowCount: Int,
        verticalGap: Float,
        density: Float = 1f,
    ): KeytaoSearchStripAndRowsLayout {
        val safeRows = rowCount.coerceAtLeast(1)
        val safeGap = verticalGap.coerceAtLeast(0f)
        val minBarInset = KeytaoRowLayout.MIN_BAR_INSET_DP * density
        val minBarControl = KeytaoRowLayout.MIN_BAR_CONTROL_HEIGHT_DP * density
        val barInset = KeytaoRowLayout.barInset(
            barHeight = barHeight,
            verticalGap = safeGap,
            minInset = minBarInset,
            minControlHeight = minBarControl,
        )
        val startOffset = max(0f, safeGap - barInset)
        val stripTop = barHeight + startOffset
        val stripHeight = SEARCH_STRIP_HEIGHT_DP * density
        val stripBottom = stripTop + stripHeight
        val remainingBelowStrip = (keyboardBottom - stripBottom).coerceAtLeast(0f)
        val minKeyHeight = KeytaoRowLayout.MIN_KEY_HEIGHT_DP * density
        val minShrunkGap = KeytaoRowLayout.MIN_SHRUNK_GAP_DP * density
        val gapSlots = safeRows + 1 // gap below strip + (safeRows - 1) between rows + bottom gap
        val baseRowHeight = (remainingBelowStrip - gapSlots * safeGap) / safeRows
        val resolvedGap: Float
        val resolvedRowHeight: Float
        if (baseRowHeight >= minKeyHeight) {
            resolvedGap = safeGap
            resolvedRowHeight = baseRowHeight
        } else {
            val targetShrunkGap = min(safeGap, minShrunkGap)
            val candidateGap = (remainingBelowStrip - safeRows * minKeyHeight) / gapSlots
            resolvedGap = candidateGap.coerceIn(targetShrunkGap, safeGap)
            resolvedRowHeight = ((remainingBelowStrip - gapSlots * resolvedGap) / safeRows).coerceAtLeast(0f)
        }
        return KeytaoSearchStripAndRowsLayout(
            barInset = barInset,
            stripTop = stripTop,
            stripHeight = stripHeight,
            stripBottom = stripBottom,
            letterStartY = stripBottom + resolvedGap,
            letterRowHeight = resolvedRowHeight,
            letterRowGap = resolvedGap,
        )
    }
}

internal object KeytaoUnifiedSearch {
    const val DEFAULT_RESULT_LIMIT = 40
    private val whitespaceSplitter = Regex("\\s+")

    internal fun hasHan(word: String): Boolean {
        var i = 0
        while (i < word.length) {
            val cp = Character.codePointAt(word, i)
            if (cp > 0x2E7F) return true
            i += Character.charCount(cp)
        }
        return false
    }

    private fun hasTwoConsecutiveLatinLetters(word: String): Boolean {
        var prevLatin = false
        for (i in word.indices) {
            val c = word[i]
            val isLatin = c in 'a'..'z'
            if (isLatin && prevLatin) return true
            prevLatin = isLatin
        }
        return false
    }

    internal fun extractNames(lowercasedWords: List<String>): List<String> {
        var firstHan: String? = null
        var firstLatin: String? = null
        for (w in lowercasedWords) {
            if (firstHan == null && hasHan(w)) {
                firstHan = w
            } else if (firstLatin == null && !hasHan(w) && hasTwoConsecutiveLatinLetters(w)) {
                firstLatin = w
            }
            if (firstHan != null && firstLatin != null) break
        }
        return when {
            firstHan != null && firstLatin != null -> listOf(firstHan, firstLatin)
            firstHan != null -> listOf(firstHan)
            firstLatin != null -> listOf(firstLatin)
            else -> emptyList()
        }
    }

    fun rank(
        entries: List<KeytaoSearchIndexEntry>,
        query: String,
        recents: List<String>,
        limit: Int = DEFAULT_RESULT_LIMIT,
    ): List<String> {
        return rankPrepared(KeytaoPreparedSearchIndex.build(entries), query, recents, limit)
    }

    fun rankPrepared(
        index: KeytaoPreparedSearchIndex,
        query: String,
        recents: List<String>,
        limit: Int = DEFAULT_RESULT_LIMIT,
    ): List<String> {
        val count = limit.coerceAtLeast(0)
        if (count == 0) return emptyList()
        val trimmed = query.trim().lowercase(Locale.ROOT)
        if (trimmed.isEmpty()) {
            return recents.asSequence().filter { it.isNotBlank() }.distinct().take(count).toList()
        }
        val terms = trimmed.split(whitespaceSplitter).filter { it.isNotEmpty() }
        if (terms.isEmpty()) {
            return recents.asSequence().filter { it.isNotBlank() }.distinct().take(count).toList()
        }
        val termAllowsInside = BooleanArray(terms.size) { idx ->
            val t = terms[idx]
            hasHan(t) || t.codePointCount(0, t.length) > 1
        }
        val recentOrder = if (recents.isEmpty()) {
            emptyMap()
        } else {
            val map = HashMap<String, Int>(recents.size * 2)
            var idx = 0
            for (r in recents) {
                if (r.isNotBlank() && r !in map) {
                    map[r] = idx++
                }
            }
            map
        }

        data class RankedMatch(
            val text: String,
            val rank: Int,
            val recentRank: Int,
            val wordLength: Int,
            val startsFlag: Int,
            val dataOrder: Int,
        )

        val matches = ArrayList<RankedMatch>()
        for (entry in index.entries) {
            var worstRank = -1
            var worstLen = 0
            var worstStarts = 0
            var allMatched = true
            for (tIdx in terms.indices) {
                val term = terms[tIdx]
                val inside = termAllowsInside[tIdx]
                val packed = bestTermScore(entry, term, inside)
                if (packed == Long.MAX_VALUE) {
                    allMatched = false
                    break
                }
                val r = (packed ushr 32).toInt()
                val wl = ((packed ushr 1) and 0x7FFF_FFFFL).toInt()
                val sf = (packed and 1L).toInt()
                if (worstRank < 0 || r > worstRank ||
                    (r == worstRank && (wl > worstLen || (wl == worstLen && sf > worstStarts)))
                ) {
                    worstRank = r
                    worstLen = wl
                    worstStarts = sf
                }
            }
            if (allMatched && worstRank >= 0) {
                matches.add(
                    RankedMatch(
                        text = entry.text,
                        rank = worstRank,
                        recentRank = recentOrder[entry.text] ?: Int.MAX_VALUE,
                        wordLength = worstLen,
                        startsFlag = worstStarts,
                        dataOrder = entry.dataOrder,
                    ),
                )
            }
        }
        matches.sortWith(
            compareBy<RankedMatch> { it.rank }
                .thenBy { it.recentRank }
                .thenBy { it.wordLength }
                .thenBy { it.startsFlag }
                .thenBy { it.dataOrder },
        )
        val out = ArrayList<String>(min(count, matches.size))
        for (i in 0 until min(count, matches.size)) {
            out.add(matches[i].text)
        }
        return out
    }

    /**
     * Packs (rank: Int, wordCodePointLen: Int, startsFlag: 0|1) into a Long for
     * allocation-free comparison in the hot loop. Returns [Long.MAX_VALUE] on miss.
     */
    private fun bestTermScore(entry: KeytaoPreparedSearchEntry, term: String, inside: Boolean): Long {
        var best = Long.MAX_VALUE
        val names = entry.names
        if (entry.lowerText == term) {
            val len = entry.lowerText.codePointCount(0, entry.lowerText.length)
            best = packScore(0, len, 0)
        }
        for (i in entry.words.indices) {
            val w = entry.words[i]
            val starts = w.startsWith(term)
            val has = starts || (inside && term in w)
            if (!has) continue
            val inOwn = w in names
            val r = when {
                w == term -> when {
                    inOwn -> 0
                    inside && names.any { term in it } -> 1
                    else -> 2
                }
                inOwn -> 3
                starts -> 4
                else -> 5
            }
            val len = w.codePointCount(0, w.length)
            val candidate = packScore(r, len, if (starts) 0 else 1)
            if (candidate < best) best = candidate
        }
        for (i in entry.tabWords.indices) {
            val tw = entry.tabWords[i]
            val starts = tw.startsWith(term)
            val has = starts || (inside && term in tw)
            if (!has) continue
            val len = tw.codePointCount(0, tw.length)
            val candidate = packScore(5, len, if (starts) 0 else 1)
            if (candidate < best) best = candidate
        }
        return best
    }

    private fun packScore(rank: Int, wordLen: Int, startsFlag: Int): Long {
        return (rank.toLong() shl 32) or ((wordLen.toLong() and 0x7FFF_FFFFL) shl 1) or (startsFlag.toLong() and 1L)
    }

    fun buildSymbolSearchEntries(
        tabs: List<Pair<String, List<String>>>,
        keywordMap: Map<String, List<String>>,
    ): List<KeytaoSearchIndexEntry> {
        val ordered = LinkedHashMap<String, Pair<LinkedHashSet<String>, LinkedHashSet<String>>>()
        for ((tabLabel, symbols) in tabs) {
            val cleanTabLabel = tabLabel.trim()
            for (rawSymbol in symbols) {
                val symbol = rawSymbol.trim()
                if (symbol.isEmpty()) continue
                val pair = ordered.getOrPut(symbol) {
                    val keywords = LinkedHashSet<String>().apply {
                        keywordMap[symbol]?.forEach { kw ->
                            val trimmed = kw.trim()
                            if (trimmed.isNotEmpty()) add(trimmed)
                        }
                    }
                    keywords to LinkedHashSet()
                }
                if (cleanTabLabel.isNotEmpty()) pair.second.add(cleanTabLabel)
            }
        }
        return ordered.entries.map { (symbol, pair) ->
            KeytaoSearchIndexEntry(
                text = symbol,
                keywords = pair.first.toList(),
                tabLabels = pair.second.toList(),
            )
        }
    }

    fun characterAccessibilityName(
        text: String,
        keywordMap: Map<String, List<String>>,
    ): String {
        val first = keywordMap[text]?.firstOrNull { it.isNotBlank() }?.trim()
        return first ?: text
    }

    /**
     * Parses a flat JSON object mapping String -> Array<String> while preserving
     * exact source key order on both Android and JVM (where org.json uses HashMap).
     */
    fun parseKeywordJson(raw: String): LinkedHashMap<String, List<String>> {
        val result = LinkedHashMap<String, List<String>>()
        val n = raw.length
        var i = 0

        fun skipWs() {
            while (i < n && raw[i] <= ' ') i++
        }

        fun readString(): String? {
            skipWs()
            if (i >= n || raw[i] != '"') return null
            i++
            val sb = StringBuilder()
            while (i < n) {
                val c = raw[i++]
                if (c == '"') return sb.toString()
                if (c == '\\' && i < n) {
                    when (val esc = raw[i++]) {
                        '"', '\\', '/' -> sb.append(esc)
                        'b' -> sb.append('\b')
                        'f' -> sb.append('\u000C')
                        'n' -> sb.append('\n')
                        'r' -> sb.append('\r')
                        't' -> sb.append('\t')
                        'u' -> if (i + 4 <= n) {
                            val code = raw.substring(i, i + 4).toIntOrNull(16)
                            if (code != null) sb.append(code.toChar())
                            i += 4
                        }
                        else -> sb.append(esc)
                    }
                } else {
                    sb.append(c)
                }
            }
            return null
        }

        skipWs()
        if (i >= n || raw[i] != '{') return result
        i++
        while (i < n) {
            skipWs()
            if (i < n && raw[i] == '}') break
            val key = readString() ?: break
            skipWs()
            if (i >= n || raw[i] != ':') break
            i++
            skipWs()
            if (i >= n || raw[i] != '[') break
            i++
            val words = ArrayList<String>()
            while (i < n) {
                skipWs()
                if (i < n && raw[i] == ']') {
                    i++
                    break
                }
                val w = readString() ?: break
                if (w.isNotBlank()) words.add(w)
                skipWs()
                if (i < n && raw[i] == ',') i++
            }
            result[key] = words
            skipWs()
            if (i < n && raw[i] == ',') i++
        }
        return result
    }
}
