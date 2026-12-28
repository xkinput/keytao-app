package ink.rea.keytao_app

import java.text.BreakIterator
import java.util.Locale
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

internal data class KeytaoSearchIndexEntry(
    val text: String,
    val keywords: List<String>,
)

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

    fun exit(): Boolean {
        val restore = savedKeyboardEnglishMode
        active = false
        searchEnglishMode = restore
        return restore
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

    fun findNearestCellIndex(
        x: Float,
        y: Float,
        cells: List<KeytaoPageCell>,
        scrollY: Float,
        viewportTop: Float,
        viewportBottom: Float,
    ): Int? {
        if (cells.isEmpty() || y < viewportTop || y >= viewportBottom) return null
        val contentY = y - viewportTop + scrollY
        var bestIndex = -1
        var bestDistSq = Float.POSITIVE_INFINITY
        for (index in cells.indices) {
            val cell = cells[index]
            val screenTop = viewportTop + cell.top - scrollY
            val screenBottom = viewportTop + cell.bottom - scrollY
            if (screenBottom <= viewportTop || screenTop >= viewportBottom) continue
            val dx = when {
                x < cell.left -> cell.left - x
                x > cell.right -> x - cell.right
                else -> 0f
            }
            val dy = when {
                contentY < cell.top -> cell.top - contentY
                contentY > cell.bottom -> contentY - cell.bottom
                else -> 0f
            }
            val distSq = dx * dx + dy * dy
            if (distSq == 0f) return index
            if (distSq < bestDistSq) {
                bestDistSq = distSq
                bestIndex = index
            }
        }
        return bestIndex.takeIf { it >= 0 }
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

    fun rank(
        entries: List<KeytaoSearchIndexEntry>,
        query: String,
        recents: List<String>,
        limit: Int = DEFAULT_RESULT_LIMIT,
    ): List<String> {
        val count = limit.coerceAtLeast(0)
        if (count == 0) return emptyList()
        val terms = query.trim().lowercase(Locale.ROOT)
            .split(whitespaceSplitter)
            .filter { it.isNotEmpty() }
        if (terms.isEmpty()) {
            return recents.asSequence().filter { it.isNotBlank() }.distinct().take(count).toList()
        }
        val recentOrder = recents.asSequence()
            .filter { it.isNotBlank() }
            .distinct()
            .withIndex()
            .associate { it.value to it.index }

        data class RankedMatch(
            val text: String,
            val worstTier: Int,
            val sumTier: Int,
            val recentRank: Int,
            val dataOrder: Int,
        )

        val matches = ArrayList<RankedMatch>()
        val seen = HashSet<String>()
        for ((order, entry) in entries.withIndex()) {
            if (entry.text.isBlank() || !seen.add(entry.text)) continue
            val words = ArrayList<String>(entry.keywords.size + 1)
            words.add(entry.text.lowercase(Locale.ROOT))
            for (keyword in entry.keywords) {
                val trimmed = keyword.trim().lowercase(Locale.ROOT)
                if (trimmed.isNotEmpty()) words.add(trimmed)
            }
            var worstTier = 0
            var sumTier = 0
            var allMatched = true
            for (term in terms) {
                val termTier = bestTermTier(words, term)
                if (termTier == null) {
                    allMatched = false
                    break
                }
                if (termTier > worstTier) worstTier = termTier
                sumTier += termTier
            }
            if (allMatched) {
                matches.add(
                    RankedMatch(
                        text = entry.text,
                        worstTier = worstTier,
                        sumTier = sumTier,
                        recentRank = recentOrder[entry.text] ?: Int.MAX_VALUE,
                        dataOrder = order,
                    ),
                )
            }
        }
        matches.sortWith(
            compareBy<RankedMatch> { it.worstTier }
                .thenBy { it.sumTier }
                .thenBy { it.recentRank }
                .thenBy { it.dataOrder },
        )
        return matches.take(count).map { it.text }
    }

    private fun bestTermTier(normalizedWords: List<String>, term: String): Int? {
        val allowsContains = term.codePointCount(0, term.length) >= 2
        var best = Int.MAX_VALUE
        for (word in normalizedWords) {
            val tier = when {
                word == term -> 0
                word.startsWith(term) -> 1
                allowsContains && term in word -> 2
                else -> Int.MAX_VALUE
            }
            if (tier < best) {
                best = tier
                if (best == 0) return 0
            }
        }
        return if (best < Int.MAX_VALUE) best else null
    }

    fun buildSymbolSearchEntries(
        tabs: List<Pair<String, List<String>>>,
        keywordMap: Map<String, List<String>>,
    ): List<KeytaoSearchIndexEntry> {
        val ordered = LinkedHashMap<String, LinkedHashSet<String>>()
        for ((tabLabel, symbols) in tabs) {
            val cleanTabLabel = tabLabel.trim()
            for (rawSymbol in symbols) {
                val symbol = rawSymbol.trim()
                if (symbol.isEmpty()) continue
                val keywords = ordered.getOrPut(symbol) {
                    LinkedHashSet<String>().apply {
                        keywordMap[symbol]?.forEach { kw ->
                            val trimmed = kw.trim()
                            if (trimmed.isNotEmpty()) add(trimmed)
                        }
                    }
                }
                if (cleanTabLabel.isNotEmpty()) keywords.add(cleanTabLabel)
            }
        }
        return ordered.entries.map { (symbol, words) ->
            KeytaoSearchIndexEntry(text = symbol, keywords = words.toList())
        }
    }

    fun characterAccessibilityName(
        text: String,
        keywordMap: Map<String, List<String>>,
    ): String {
        val first = keywordMap[text]?.firstOrNull { it.isNotBlank() }?.trim()
        return first ?: text
    }
}
