import CoreGraphics
import Foundation

enum KeyTaoRimeSwitchPanelEntry: Equatable {
    struct ChoiceOption: Equatable {
        let optionName: String
        let label: String
        let selected: Bool
        let action: String
    }

    case toggle(title: String, optionName: String, action: String, enabled: Bool)
    case choiceGroup(title: String, options: [ChoiceOption], allRawOptions: [String])
}

struct KeyTaoRadioCellPlacement: Equatable {
    let index: Int
    let left: CGFloat
    let top: CGFloat
    let width: CGFloat
    let height: CGFloat
}

struct KeyTaoChoiceGroupLayout: Equatable {
    let titleRect: CGRect
    let trackRect: CGRect?
    let cells: [KeyTaoRadioCellPlacement]
    let totalHeight: CGFloat
    let wrapped: Bool
}

enum KeyTaoRimeSwitchPanel {
    static let choicePrefix = "choice:"
    private static let optionSeparator = "\u{001F}"
    static let toggleRowHeight: CGFloat = 44
    static let radioHorizontalChrome: CGFloat = 24
    static let radioMinCellWidth: CGFloat = 56
    static let radioRowHeight: CGFloat = 44
    static let choiceTitleMaxFraction: CGFloat = 0.30
    static let choiceTitleGap: CGFloat = 10
    static let choiceTrackInset: CGFloat = 3
    static let choiceSegmentGap: CGFloat = 2
    static let choiceSegmentHorizontalPadding: CGFloat = 10
    static let wrappedTitleHeight: CGFloat = 20
    static let wrappedTitleBottomGap: CGFloat = 4

    static func resolveEntries(
        switches: [KeyTaoRimeSchemaSwitch],
        options: [String: Bool],
        hideAsciiMode: Bool
    ) -> [KeyTaoRimeSwitchPanelEntry] {
        var toggles: [KeyTaoRimeSwitchPanelEntry] = []
        var choices: [KeyTaoRimeSwitchPanelEntry] = []
        for schemaSwitch in switches {
            if hideAsciiMode && schemaSwitch.optionNames.contains("ascii_mode") {
                continue
            }
            let rawTitle = schemaSwitch.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let explicitTitle = rawTitle.isEmpty ? nil : rawTitle
            if schemaSwitch.options.isEmpty {
                let name = schemaSwitch.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !name.isEmpty, let rawOff = schemaSwitch.states.first else { continue }
                let off = rawOff.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !off.isEmpty else { continue }
                let on = schemaSwitch.states.count >= 2
                    ? schemaSwitch.states[1].trimmingCharacters(in: .whitespacesAndNewlines)
                    : ""
                let states = on.isEmpty ? [off] : [off, on]
                let enabled = options[name] == true
                if states.count >= 2 && schemaSwitch.toggle == false {
                    let title = explicitTitle ?? states.joined(separator: " / ")
                    choices.append(
                        .choiceGroup(
                            title: title,
                            options: [
                                KeyTaoRimeSwitchPanelEntry.ChoiceOption(
                                    optionName: name,
                                    label: states[0],
                                    selected: !enabled,
                                    action: "false"
                                ),
                                KeyTaoRimeSwitchPanelEntry.ChoiceOption(
                                    optionName: name,
                                    label: states[1],
                                    selected: enabled,
                                    action: "true"
                                ),
                            ],
                            allRawOptions: [name]
                        )
                    )
                } else {
                    let fallbackTitle = states.count >= 2 ? states[1] : states[0]
                    let title = explicitTitle ?? fallbackTitle
                    toggles.append(
                        .toggle(
                            title: title,
                            optionName: name,
                            action: String(!enabled),
                            enabled: enabled
                        )
                    )
                }
            } else {
                var labelled: [(String, String)] = []
                for (index, rawOption) in schemaSwitch.options.enumerated() {
                    let opt = rawOption.trimmingCharacters(in: .whitespacesAndNewlines)
                    let label = schemaSwitch.states.indices.contains(index)
                        ? schemaSwitch.states[index].trimmingCharacters(in: .whitespacesAndNewlines)
                        : ""
                    if !opt.isEmpty && !label.isEmpty {
                        labelled.append((opt, label))
                    }
                }
                guard !labelled.isEmpty else { continue }
                let activeIndex = labelled.firstIndex { options[$0.0] == true } ?? 0
                let allRawOptions = schemaSwitch.options
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                let groupAction = encodeRadioGroupAction(allRawOptions)
                if schemaSwitch.toggle == true && labelled.count == 2 {
                    let enabled = activeIndex == 1
                    let title = explicitTitle ?? labelled[1].1
                    let nextOption = enabled ? labelled[0].0 : labelled[1].0
                    toggles.append(
                        .toggle(
                            title: title,
                            optionName: nextOption,
                            action: groupAction,
                            enabled: enabled
                        )
                    )
                } else {
                    let title = explicitTitle ?? labelled.map(\.1).joined(separator: " / ")
                    choices.append(
                        .choiceGroup(
                            title: title,
                            options: labelled.enumerated().map { index, pair in
                                KeyTaoRimeSwitchPanelEntry.ChoiceOption(
                                    optionName: pair.0,
                                    label: pair.1,
                                    selected: index == activeIndex,
                                    action: groupAction
                                )
                            },
                            allRawOptions: allRawOptions
                        )
                    )
                }
            }
        }
        return toggles + choices
    }

    static func encodeRadioGroupAction(_ allRawOptions: [String]) -> String {
        let cleaned = allRawOptions
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return choicePrefix + cleaned.joined(separator: optionSeparator)
    }

    static func decodeRadioGroupAction(_ action: String) -> [String]? {
        guard action.hasPrefix(choicePrefix) else { return nil }
        return String(action.dropFirst(choicePrefix.count))
            .components(separatedBy: optionSeparator)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    static func buildRadioOptionUpdates(
        selectedOption: String,
        allGroupOptions: [String]
    ) -> [(String, Bool)] {
        let selected = selectedOption.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !selected.isEmpty else { return [] }
        var seen = Set<String>()
        var updates: [(String, Bool)] = []
        for raw in allGroupOptions {
            let opt = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !opt.isEmpty && opt != selected && seen.insert(opt).inserted {
                updates.append((opt, false))
            }
        }
        updates.append((selected, true))
        return updates
    }

    static func choiceTitleColumnWidth(
        titles: [String],
        availableWidth: CGFloat,
        measureTitle: (String) -> CGFloat
    ) -> CGFloat {
        guard availableWidth > 0 else { return 0 }
        let longest = titles.map { ceil(measureTitle($0)) }.max() ?? 0
        guard longest > 0 else { return 0 }
        return min(floor(availableWidth * choiceTitleMaxFraction), longest)
    }

    static func layoutChoiceGroup(
        labels: [String],
        availableWidth: CGFloat,
        titleColumnWidth: CGFloat,
        titleGap: CGFloat = choiceTitleGap,
        rowHeight: CGFloat = radioRowHeight,
        wrappedTitleHeight: CGFloat = wrappedTitleHeight,
        wrappedTitleBottomGap: CGFloat = wrappedTitleBottomGap,
        gap: CGFloat,
        trackInset: CGFloat = choiceTrackInset,
        segmentGap: CGFloat = choiceSegmentGap,
        segmentHorizontalPadding: CGFloat = choiceSegmentHorizontalPadding,
        horizontalChrome: CGFloat = radioHorizontalChrome,
        minCellWidth: CGFloat = radioMinCellWidth,
        measureSegmentText: (String) -> CGFloat,
        measureWrappedText: (String) -> CGFloat
    ) -> KeyTaoChoiceGroupLayout {
        guard !labels.isEmpty, availableWidth > 0 else {
            return KeyTaoChoiceGroupLayout(
                titleRect: .zero,
                trackRect: nil,
                cells: [],
                totalHeight: 0,
                wrapped: false
            )
        }
        let segmentedX = titleColumnWidth > 0 ? titleColumnWidth + titleGap : 0
        let segmentedWidth = max(0, availableWidth - segmentedX)
        let totalSegmentGap = segmentGap * CGFloat(max(0, labels.count - 1))
        let innerWidth = max(0, segmentedWidth - 2 * trackInset - totalSegmentGap)
        let needed = labels.map { ceil(measureSegmentText($0)) + segmentHorizontalPadding }
        let equalWidth = innerWidth / CGFloat(labels.count)
        let segmentHeight = max(0, rowHeight - 2 * trackInset)

        if innerWidth > 0, needed.allSatisfy({ $0 <= equalWidth + 0.5 }) {
            let cells = labels.indices.map { index in
                KeyTaoRadioCellPlacement(
                    index: index,
                    left: segmentedX + trackInset + CGFloat(index) * (equalWidth + segmentGap),
                    top: trackInset,
                    width: equalWidth,
                    height: segmentHeight
                )
            }
            return KeyTaoChoiceGroupLayout(
                titleRect: CGRect(x: 0, y: 0, width: titleColumnWidth, height: rowHeight),
                trackRect: CGRect(x: segmentedX, y: 0, width: segmentedWidth, height: rowHeight),
                cells: cells,
                totalHeight: rowHeight,
                wrapped: false
            )
        }

        let sumNeeded = needed.reduce(0, +)
        if innerWidth > 0, sumNeeded <= innerWidth + 0.5 {
            let extra = max(0, innerWidth - sumNeeded) / CGFloat(labels.count)
            var x = segmentedX + trackInset
            var cells: [KeyTaoRadioCellPlacement] = []
            for index in labels.indices {
                let width = needed[index] + extra
                cells.append(
                    KeyTaoRadioCellPlacement(
                        index: index,
                        left: x,
                        top: trackInset,
                        width: width,
                        height: segmentHeight
                    )
                )
                x += width + segmentGap
            }
            return KeyTaoChoiceGroupLayout(
                titleRect: CGRect(x: 0, y: 0, width: titleColumnWidth, height: rowHeight),
                trackRect: CGRect(x: segmentedX, y: 0, width: segmentedWidth, height: rowHeight),
                cells: cells,
                totalHeight: rowHeight,
                wrapped: false
            )
        }

        let cellsTop = wrappedTitleHeight + wrappedTitleBottomGap
        let rawCells = layoutRadioGroupCells(
            labels: labels,
            availableWidth: availableWidth,
            gap: gap,
            rowHeight: rowHeight,
            horizontalChrome: horizontalChrome,
            minCellWidth: minCellWidth,
            measureText: measureWrappedText
        )
        let shiftedCells = rawCells.map { cell in
            KeyTaoRadioCellPlacement(
                index: cell.index,
                left: cell.left,
                top: cell.top + cellsTop,
                width: cell.width,
                height: cell.height
            )
        }
        let maxBottom = shiftedCells.map { $0.top + $0.height }.max() ?? wrappedTitleHeight
        return KeyTaoChoiceGroupLayout(
            titleRect: CGRect(x: 0, y: 0, width: availableWidth, height: wrappedTitleHeight),
            trackRect: nil,
            cells: shiftedCells,
            totalHeight: maxBottom,
            wrapped: true
        )
    }

    static func layoutRadioGroupCells(
        labels: [String],
        availableWidth: CGFloat,
        gap: CGFloat,
        rowHeight: CGFloat,
        horizontalChrome: CGFloat,
        minCellWidth: CGFloat,
        measureText: (String) -> CGFloat
    ) -> [KeyTaoRadioCellPlacement] {
        guard !labels.isEmpty, availableWidth > 0 else { return [] }
        let naturalWidths = labels.map { label -> CGFloat in
            let needed = ceil(measureText(label)) + horizontalChrome
            return min(availableWidth, max(minCellWidth, needed))
        }
        var rows: [[Int]] = []
        var currentRow: [Int] = []
        var currentRowWidth: CGFloat = 0
        for index in labels.indices {
            let w = naturalWidths[index]
            if !currentRow.isEmpty && currentRowWidth + gap + w > availableWidth + 0.5 {
                rows.append(currentRow)
                currentRow = [index]
                currentRowWidth = w
            } else {
                if !currentRow.isEmpty { currentRowWidth += gap }
                currentRow.append(index)
                currentRowWidth += w
            }
        }
        if !currentRow.isEmpty { rows.append(currentRow) }

        var placements: [KeyTaoRadioCellPlacement] = []
        var y: CGFloat = 0
        for row in rows {
            let sumNatural = row.reduce(CGFloat(0)) { $0 + naturalWidths[$1] }
            let totalGap = gap * CGFloat(row.count - 1)
            let extra = max(0, availableWidth - sumNatural - totalGap)
            let bonus = extra / CGFloat(row.count)
            var x: CGFloat = 0
            for index in row {
                let cellWidth = naturalWidths[index] + bonus
                placements.append(
                    KeyTaoRadioCellPlacement(
                        index: index,
                        left: x,
                        top: y,
                        width: cellWidth,
                        height: rowHeight
                    )
                )
                x += cellWidth + gap
            }
            y += rowHeight + gap
        }
        return placements
    }
}
