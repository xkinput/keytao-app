package ink.rea.keytao_app

import org.json.JSONArray
import org.json.JSONObject
import kotlin.math.ceil
import kotlin.math.max
import kotlin.math.min

internal sealed class KeytaoKeyboardPanelEntry {
    data class Tile(
        val option: KeytaoKeyboardOption,
        val targetId: String,
    ) : KeytaoKeyboardPanelEntry()

    data class VariantRow(
        val keyboardId: String,
        val title: String,
        val variants: List<KeytaoKeyboardVariantOption>,
    ) : KeytaoKeyboardPanelEntry()
}

internal sealed class KeytaoRimeSwitchPanelEntry {
    data class Toggle(
        val name: String,
        val title: String,
        val states: List<String>,
        val enabled: Boolean,
        val commandOptionName: String = name,
        val commandAction: String = (!enabled).toString(),
    ) : KeytaoRimeSwitchPanelEntry() {
        val label: String get() = title
    }

    data class RadioOption(
        val optionName: String,
        val label: String,
        val selected: Boolean,
        val action: String,
    )

    data class RadioGroup(
        val title: String,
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

internal data class KeytaoChoiceGroupLayout(
    val inlineTitle: Boolean,
    val titleLeft: Float,
    val titleTop: Float,
    val titleWidth: Float,
    val titleHeight: Float,
    val trackLeft: Float,
    val trackTop: Float,
    val trackWidth: Float,
    val trackHeight: Float,
    val cells: List<KeytaoRadioCellPlacement>,
    val totalHeight: Float,
)

internal object KeytaoRimeSwitchPanel {
    const val CHOICE_PREFIX = "choice:"
    private const val OPTION_SEPARATOR = "\u001F"
    const val TOGGLE_ROW_HEIGHT_DP = 42f
    const val RADIO_HORIZONTAL_CHROME_DP = 36f
    const val RADIO_MIN_CELL_WIDTH_DP = 56f
    const val RADIO_ROW_HEIGHT_DP = 42f
    const val CHOICE_TITLE_MAX_FRACTION = 0.30f
    const val CHOICE_TITLE_GAP_DP = 10f
    const val CHOICE_TRACK_PADDING_DP = 3f
    const val CHOICE_SEGMENT_GAP_DP = 2f
    const val CHOICE_SEGMENT_HORIZONTAL_PADDING_DP = 10f
    const val CHOICE_WRAPPED_TITLE_HEIGHT_DP = 22f
    const val CHOICE_WRAPPED_TITLE_GAP_DP = 4f

    fun resolveEntries(
        switches: List<KeytaoRimeSchemaSwitch>,
        options: Map<String, Boolean>,
        hideAsciiMode: Boolean,
    ): List<KeytaoRimeSwitchPanelEntry> {
        val toggles = mutableListOf<KeytaoRimeSwitchPanelEntry.Toggle>()
        val choices = mutableListOf<KeytaoRimeSwitchPanelEntry.RadioGroup>()
        for (schemaSwitch in switches) {
            if (hideAsciiMode && schemaSwitch.optionNames.contains("ascii_mode")) {
                continue
            }
            val explicitTitle = schemaSwitch.title?.trim()?.takeIf(String::isNotEmpty)
            if (schemaSwitch.options.isEmpty()) {
                val name = schemaSwitch.name?.trim()?.takeIf(String::isNotEmpty) ?: continue
                val off = schemaSwitch.states.getOrNull(0)?.trim()?.takeIf(String::isNotEmpty) ?: continue
                val on = schemaSwitch.states.getOrNull(1)?.trim()?.takeIf(String::isNotEmpty)
                val enabled = options[name] == true
                val isToggle = if (schemaSwitch.toggle == false && on != null) false else true
                if (isToggle) {
                    val title = explicitTitle ?: on ?: off
                    toggles.add(
                        KeytaoRimeSwitchPanelEntry.Toggle(
                            name = name,
                            title = title,
                            states = if (on != null) listOf(off, on) else listOf(off),
                            enabled = enabled,
                        )
                    )
                } else {
                    val onLabel = on!!
                    val title = explicitTitle ?: "$off / $onLabel"
                    choices.add(
                        KeytaoRimeSwitchPanelEntry.RadioGroup(
                            title = title,
                            options = listOf(
                                KeytaoRimeSwitchPanelEntry.RadioOption(
                                    optionName = name,
                                    label = off,
                                    selected = !enabled,
                                    action = "false",
                                ),
                                KeytaoRimeSwitchPanelEntry.RadioOption(
                                    optionName = name,
                                    label = onLabel,
                                    selected = enabled,
                                    action = "true",
                                ),
                            ),
                            allRawOptions = listOf(name),
                        )
                    )
                }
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
                val action = encodeRadioGroupAction(allRawOptions)
                val isToggle = schemaSwitch.toggle == true && labelled.size == 2
                if (isToggle) {
                    val enabled = activeIndex == 1
                    val title = explicitTitle ?: labelled[1].second
                    toggles.add(
                        KeytaoRimeSwitchPanelEntry.Toggle(
                            name = labelled[1].first,
                            title = title,
                            states = labelled.map { it.second },
                            enabled = enabled,
                            commandOptionName = labelled[if (enabled) 0 else 1].first,
                            commandAction = action,
                        )
                    )
                } else {
                    val title = explicitTitle ?: labelled.joinToString(" / ") { it.second }
                    choices.add(
                        KeytaoRimeSwitchPanelEntry.RadioGroup(
                            title = title,
                            options = labelled.mapIndexed { index, (opt, label) ->
                                KeytaoRimeSwitchPanelEntry.RadioOption(
                                    optionName = opt,
                                    label = label,
                                    selected = index == activeIndex,
                                    action = action,
                                )
                            },
                            allRawOptions = allRawOptions,
                        )
                    )
                }
            }
        }
        return toggles + choices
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

    fun choiceTitleColumnWidth(
        titles: List<String>,
        availableWidth: Float,
        measureTitle: (String) -> Float,
    ): Float {
        if (titles.isEmpty() || availableWidth <= 0f) return 0f
        val longest = titles.maxOfOrNull { ceil(measureTitle(it)) } ?: 0f
        return min(longest, availableWidth * CHOICE_TITLE_MAX_FRACTION)
    }

    fun layoutChoiceGroup(
        title: String,
        labels: List<String>,
        availableWidth: Float,
        titleColumnWidth: Float,
        titleGap: Float,
        rowHeight: Float,
        trackPadding: Float,
        segmentGap: Float,
        segmentHorizontalPadding: Float,
        wrappedTitleHeight: Float,
        wrappedTitleGap: Float,
        wrappedCellGap: Float,
        wrappedHorizontalChrome: Float,
        wrappedMinCellWidth: Float,
        measureChoice: (String) -> Float,
    ): KeytaoChoiceGroupLayout {
        if (labels.isEmpty() || availableWidth <= 0f) {
            return KeytaoChoiceGroupLayout(
                inlineTitle = true,
                titleLeft = 0f,
                titleTop = 0f,
                titleWidth = 0f,
                titleHeight = 0f,
                trackLeft = 0f,
                trackTop = 0f,
                trackWidth = 0f,
                trackHeight = 0f,
                cells = emptyList(),
                totalHeight = 0f,
            )
        }
        val hasTitle = title.isNotBlank() && titleColumnWidth > 0f
        val trackLeft = if (hasTitle) titleColumnWidth + titleGap else 0f
        val trackWidth = (availableWidth - trackLeft).coerceAtLeast(0f)
        val innerWidth = trackWidth - 2f * trackPadding - segmentGap * (labels.size - 1).coerceAtLeast(0)
        val neededWidths = labels.map { ceil(measureChoice(it)) + segmentHorizontalPadding }
        val cellHeight = (rowHeight - 2f * trackPadding).coerceAtLeast(0f)

        val equalWidth = innerWidth / labels.size
        if (innerWidth > 0f && neededWidths.all { it <= equalWidth + 0.5f }) {
            val cells = labels.indices.map { idx ->
                KeytaoRadioCellPlacement(
                    index = idx,
                    left = trackLeft + trackPadding + idx * (equalWidth + segmentGap),
                    top = trackPadding,
                    width = equalWidth,
                    height = cellHeight,
                )
            }
            return KeytaoChoiceGroupLayout(
                inlineTitle = true,
                titleLeft = 0f,
                titleTop = 0f,
                titleWidth = if (hasTitle) titleColumnWidth else 0f,
                titleHeight = rowHeight,
                trackLeft = trackLeft,
                trackTop = 0f,
                trackWidth = trackWidth,
                trackHeight = rowHeight,
                cells = cells,
                totalHeight = rowHeight,
            )
        }

        val neededSum = neededWidths.sum()
        if (innerWidth > 0f && neededSum <= innerWidth + 0.5f) {
            val bonus = ((innerWidth - neededSum) / labels.size).coerceAtLeast(0f)
            var x = trackLeft + trackPadding
            val cells = labels.indices.map { idx ->
                val width = neededWidths[idx] + bonus
                val cell = KeytaoRadioCellPlacement(
                    index = idx,
                    left = x,
                    top = trackPadding,
                    width = width,
                    height = cellHeight,
                )
                x += width + segmentGap
                cell
            }
            return KeytaoChoiceGroupLayout(
                inlineTitle = true,
                titleLeft = 0f,
                titleTop = 0f,
                titleWidth = if (hasTitle) titleColumnWidth else 0f,
                titleHeight = rowHeight,
                trackLeft = trackLeft,
                trackTop = 0f,
                trackWidth = trackWidth,
                trackHeight = rowHeight,
                cells = cells,
                totalHeight = rowHeight,
            )
        }

        // Choices do not fit in one line: place title above and wrap choices below.
        val titleHeight = if (title.isNotBlank()) wrappedTitleHeight else 0f
        val cellsTop = if (title.isNotBlank()) titleHeight + wrappedTitleGap else 0f
        val wrapped = layoutRadioGroupCells(
            labels = labels,
            availableWidth = availableWidth,
            gap = wrappedCellGap,
            rowHeight = rowHeight,
            horizontalChrome = wrappedHorizontalChrome,
            minCellWidth = wrappedMinCellWidth,
            measureText = measureChoice,
        ).map { cell -> cell.copy(top = cell.top + cellsTop) }
        val totalHeight = wrapped.maxOfOrNull { it.top + it.height } ?: cellsTop
        return KeytaoChoiceGroupLayout(
            inlineTitle = false,
            titleLeft = 0f,
            titleTop = 0f,
            titleWidth = availableWidth,
            titleHeight = titleHeight,
            trackLeft = 0f,
            trackTop = 0f,
            trackWidth = 0f,
            trackHeight = 0f,
            cells = wrapped,
            totalHeight = totalHeight,
        )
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

    fun choiceAccessibilityLabel(title: String, optionLabel: String): String {
        val cleanTitle = title.trim()
        val cleanOption = optionLabel.trim()
        return when {
            cleanTitle.isEmpty() -> cleanOption
            cleanOption.isEmpty() -> cleanTitle
            else -> "$cleanTitle：$cleanOption"
        }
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

    fun parseKeyboardOptions(listJson: String?, schemaId: String?): List<KeytaoKeyboardOption> {
        if (listJson.isNullOrBlank()) return emptyList()
        val normalizedSchema = schemaId?.trim().orEmpty()
        return runCatching {
            val arr = JSONArray(listJson)
            buildList {
                for (i in 0 until arr.length()) {
                    val obj = arr.optJSONObject(i) ?: continue
                    val id = obj.optString("id").trim()
                    val name = obj.optString("name").trim()
                    if (id.isEmpty() || name.isEmpty()) continue
                    val kbRecs = readStringArray(obj.optJSONArray("recommendedSchemas"))
                    val variantsArr = obj.optJSONArray("variants")
                    val variants = buildList {
                        if (variantsArr != null) {
                            for (j in 0 until variantsArr.length()) {
                                val vObj = variantsArr.optJSONObject(j) ?: continue
                                val vId = vObj.optString("id").trim()
                                val vName = vObj.optString("name").trim()
                                if (vId.isEmpty() || vName.isEmpty()) continue
                                val vRecs = readStringArray(vObj.optJSONArray("recommendedSchemas"))
                                add(
                                    KeytaoKeyboardVariantOption(
                                        id = vId,
                                        name = vName,
                                        current = vObj.optBoolean("current", false),
                                        recommended = matchesSchema(vRecs, normalizedSchema),
                                    ),
                                )
                            }
                        }
                    }
                    val lastVariantId = obj.optString("previewLayoutJson")
                        .takeIf { it.isNotBlank() }
                        ?.let { raw -> runCatching { JSONObject(raw).optString("variantId") }.getOrNull() }
                        ?.takeIf { it.isNotBlank() && it != "null" }
                    val recommended = matchesSchema(kbRecs, normalizedSchema) || variants.any { it.recommended }
                    add(
                        KeytaoKeyboardOption(
                            id = id,
                            name = name,
                            current = obj.optBoolean("current", false),
                            recommended = recommended,
                            variants = variants,
                            lastVariantId = lastVariantId,
                        ),
                    )
                }
            }
        }.getOrDefault(emptyList())
    }

    fun tapTargetForKeyboard(option: KeytaoKeyboardOption): String {
        if (option.variants.isEmpty() || option.current) return option.id
        val recommendedVariants = option.variants.filter { it.recommended }
        if (recommendedVariants.isEmpty()) return option.id
        val lastId = option.lastVariantId?.let { "${option.id}#$it" }
        if (lastId != null && recommendedVariants.any { it.id == lastId }) return option.id
        if (recommendedVariants.size == option.variants.size) return option.id
        return recommendedVariants.first().id
    }

    fun buildKeyboardPanelEntries(
        keyboards: List<KeytaoKeyboardOption>,
        columns: Int = 2,
    ): List<KeytaoKeyboardPanelEntry> {
        if (keyboards.isEmpty()) return emptyList()
        val rowSize = columns.coerceAtLeast(1)
        return buildList {
            var rowStart = 0
            while (rowStart < keyboards.size) {
                val rowEnd = min(rowStart + rowSize, keyboards.size)
                var activeWithVariants: KeytaoKeyboardOption? = null
                for (i in rowStart until rowEnd) {
                    val kb = keyboards[i]
                    add(KeytaoKeyboardPanelEntry.Tile(kb, tapTargetForKeyboard(kb)))
                    if (kb.current && kb.variants.size > 1 && activeWithVariants == null) {
                        activeWithVariants = kb
                    }
                }
                if (activeWithVariants != null) {
                    add(
                        KeytaoKeyboardPanelEntry.VariantRow(
                            keyboardId = activeWithVariants.id,
                            title = "${activeWithVariants.name} 变体",
                            variants = activeWithVariants.variants,
                        ),
                    )
                }
                rowStart = rowEnd
            }
        }
    }

    private fun matchesSchema(recommendedSchemas: List<String>, normalizedSchema: String): Boolean {
        if (normalizedSchema.isEmpty()) return false
        return recommendedSchemas.any { it.equals(normalizedSchema, ignoreCase = true) }
    }

    private fun readStringArray(array: JSONArray?): List<String> {
        if (array == null) return emptyList()
        return buildList {
            for (i in 0 until array.length()) {
                array.optString(i).trim().takeIf(String::isNotEmpty)?.let(::add)
            }
        }
    }
}
