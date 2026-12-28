package ink.rea.keytao_app

import kotlin.math.ceil
import kotlin.math.max
import kotlin.math.min

internal sealed class KeytaoRimeSwitchPanelEntry {
    data class Toggle(
        val name: String,
        val states: List<String>,
        val enabled: Boolean,
    ) : KeytaoRimeSwitchPanelEntry() {
        val label: String get() = states.take(2).joinToString(" / ")
        val stateLabel: String
            get() = if (states.size >= 2) {
                states[if (enabled) 1 else 0]
            } else {
                if (enabled) "开" else "关"
            }
    }

    data class RadioOption(
        val optionName: String,
        val label: String,
        val selected: Boolean,
    )

    data class RadioGroup(
        val options: List<RadioOption>,
        val allRawOptions: List<String>,
    ) : KeytaoRimeSwitchPanelEntry()
}

internal data class KeytaoRadioCellPlacement(
    val index: Int,
    val left: Float,
    val top: Float,
    val width: Float,
    val height: Float,
)

internal object KeytaoRimeSwitchPanel {
    const val CHOICE_PREFIX = "choice:"
    private const val OPTION_SEPARATOR = "\u001F"
    const val RADIO_HORIZONTAL_CHROME_DP = 36f
    const val RADIO_MIN_CELL_WIDTH_DP = 56f
    const val RADIO_ROW_HEIGHT_DP = 44f

    fun resolveEntries(
        switches: List<KeytaoRimeSchemaSwitch>,
        options: Map<String, Boolean>,
        hideAsciiMode: Boolean,
    ): List<KeytaoRimeSwitchPanelEntry> {
        val entries = mutableListOf<KeytaoRimeSwitchPanelEntry>()
        for (schemaSwitch in switches) {
            if (hideAsciiMode && schemaSwitch.optionNames.contains("ascii_mode")) {
                continue
            }
            if (schemaSwitch.options.isEmpty()) {
                val name = schemaSwitch.name?.trim()?.takeIf(String::isNotEmpty) ?: continue
                val off = schemaSwitch.states.getOrNull(0)?.trim()?.takeIf(String::isNotEmpty) ?: continue
                val on = schemaSwitch.states.getOrNull(1)?.trim()?.takeIf(String::isNotEmpty)
                entries.add(
                    KeytaoRimeSwitchPanelEntry.Toggle(
                        name = name,
                        states = if (on != null) listOf(off, on) else listOf(off),
                        enabled = options[name] == true,
                    )
                )
            } else {
                val labelled = buildList {
                    schemaSwitch.options.forEachIndexed { index, rawOption ->
                        val opt = rawOption.trim()
                        val label = schemaSwitch.states.getOrNull(index)?.trim().orEmpty()
                        if (opt.isNotEmpty() && label.isNotEmpty()) {
                            add(opt to label)
                        }
                    }
                }
                if (labelled.isEmpty()) continue
                val activeIndex = labelled.indexOfFirst { (opt, _) -> options[opt] == true }
                    .let { if (it >= 0) it else 0 }
                val allRawOptions = schemaSwitch.options
                    .map(String::trim)
                    .filter(String::isNotEmpty)
                entries.add(
                    KeytaoRimeSwitchPanelEntry.RadioGroup(
                        options = labelled.mapIndexed { index, (opt, label) ->
                            KeytaoRimeSwitchPanelEntry.RadioOption(
                                optionName = opt,
                                label = label,
                                selected = index == activeIndex,
                            )
                        },
                        allRawOptions = allRawOptions,
                    )
                )
            }
        }
        return entries
    }

    fun encodeRadioGroupAction(allRawOptions: List<String>): String {
        return CHOICE_PREFIX + allRawOptions.filter(String::isNotBlank).joinToString(OPTION_SEPARATOR)
    }

    fun decodeRadioGroupAction(action: String): List<String>? {
        if (!action.startsWith(CHOICE_PREFIX)) return null
        return action
            .removePrefix(CHOICE_PREFIX)
            .split(OPTION_SEPARATOR)
            .map(String::trim)
            .filter(String::isNotEmpty)
    }

    fun buildRadioOptionUpdates(
        selectedOption: String,
        allGroupOptions: List<String>,
    ): List<Pair<String, Boolean>> {
        val selected = selectedOption.trim()
        if (selected.isEmpty()) return emptyList()
        val seen = LinkedHashSet<String>()
        val updates = mutableListOf<Pair<String, Boolean>>()
        for (raw in allGroupOptions) {
            val opt = raw.trim()
            if (opt.isNotEmpty() && opt != selected && seen.add(opt)) {
                updates.add(opt to false)
            }
        }
        updates.add(selected to true)
        return updates
    }

    fun layoutRadioGroupCells(
        labels: List<String>,
        availableWidth: Float,
        gap: Float,
        rowHeight: Float,
        horizontalChrome: Float,
        minCellWidth: Float,
        measureText: (String) -> Float,
    ): List<KeytaoRadioCellPlacement> {
        if (labels.isEmpty() || availableWidth <= 0f) return emptyList()
        val naturalWidths = labels.map { label ->
            val needed = ceil(measureText(label)) + horizontalChrome
            min(availableWidth, max(minCellWidth, needed))
        }
        val rows = mutableListOf<MutableList<Int>>()
        var currentRow = mutableListOf<Int>()
        var currentRowWidth = 0f
        for (index in labels.indices) {
            val w = naturalWidths[index]
            if (currentRow.isNotEmpty() && currentRowWidth + gap + w > availableWidth + 0.5f) {
                rows.add(currentRow)
                currentRow = mutableListOf(index)
                currentRowWidth = w
            } else {
                if (currentRow.isNotEmpty()) currentRowWidth += gap
                currentRow.add(index)
                currentRowWidth += w
            }
        }
        if (currentRow.isNotEmpty()) rows.add(currentRow)

        val placements = mutableListOf<KeytaoRadioCellPlacement>()
        var y = 0f
        for (row in rows) {
            val sumNatural = row.sumOf { naturalWidths[it].toDouble() }.toFloat()
            val totalGap = gap * (row.size - 1)
            val extra = max(0f, availableWidth - sumNatural - totalGap)
            val bonus = extra / row.size
            var x = 0f
            for (index in row) {
                val cellWidth = naturalWidths[index] + bonus
                placements.add(
                    KeytaoRadioCellPlacement(
                        index = index,
                        left = x,
                        top = y,
                        width = cellWidth,
                        height = rowHeight,
                    )
                )
                x += cellWidth + gap
            }
            y += rowHeight + gap
        }
        return placements
    }

    fun clipVerticalRange(
        top: Float,
        bottom: Float,
        minTop: Float,
        maxBottom: Float,
    ): Pair<Float, Float>? {
        val clippedTop = max(top, minTop)
        val clippedBottom = min(bottom, maxBottom)
        return if (clippedBottom > clippedTop) clippedTop to clippedBottom else null
    }

    fun expandedPanelAccessibilitySignature(
        expandedScrollY: Int,
        items: List<Pair<String, Boolean>>,
        rimeSchemaId: String?,
        rimeOptions: Map<String, Boolean>,
    ): String = buildString {
        append(expandedScrollY).append('|')
        for ((label, selected) in items) {
            append(label).append('=').append(if (selected) '1' else '0').append(';')
        }
        append('|').append(rimeSchemaId.orEmpty()).append('|')
        rimeOptions.entries.sortedBy { it.key }.forEach { (key, value) ->
            append(key).append('=').append(if (value) '1' else '0').append(',')
        }
    }
}
