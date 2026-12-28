import CoreGraphics
import Foundation

enum KeyTaoRimeSwitchPanelEntry: Equatable {
    struct RadioOption: Equatable {
        let optionName: String
        let label: String
        let selected: Bool
    }

    case toggle(name: String, states: [String], enabled: Bool)
    case radioGroup(options: [RadioOption], allRawOptions: [String])
}

struct KeyTaoRadioCellPlacement: Equatable {
    let index: Int
    let left: CGFloat
    let top: CGFloat
    let width: CGFloat
    let height: CGFloat
}

enum KeyTaoRimeSwitchPanel {
    static let choicePrefix = "choice:"
    private static let optionSeparator = "\u{001F}"
    static let radioHorizontalChrome: CGFloat = 36
    static let radioMinCellWidth: CGFloat = 56
    static let radioRowHeight: CGFloat = 44

    static func toggleStateLabel(states: [String], enabled: Bool) -> String {
        if states.count >= 2 {
            return states[enabled ? 1 : 0]
        }
        return enabled ? "开" : "关"
    }

    static func resolveEntries(
        switches: [KeyTaoRimeSchemaSwitch],
        options: [String: Bool],
        hideAsciiMode: Bool
    ) -> [KeyTaoRimeSwitchPanelEntry] {
        var entries: [KeyTaoRimeSwitchPanelEntry] = []
        for schemaSwitch in switches {
            if hideAsciiMode && schemaSwitch.optionNames.contains("ascii_mode") {
                continue
            }
            if schemaSwitch.options.isEmpty {
                let name = schemaSwitch.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !name.isEmpty, let rawOff = schemaSwitch.states.first else { continue }
                let off = rawOff.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !off.isEmpty else { continue }
                let on = schemaSwitch.states.count >= 2
                    ? schemaSwitch.states[1].trimmingCharacters(in: .whitespacesAndNewlines)
                    : ""
                entries.append(
                    .toggle(
                        name: name,
                        states: on.isEmpty ? [off] : [off, on],
                        enabled: options[name] == true
                    )
                )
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
                entries.append(
                    .radioGroup(
                        options: labelled.enumerated().map { index, pair in
                            KeyTaoRimeSwitchPanelEntry.RadioOption(
                                optionName: pair.0,
                                label: pair.1,
                                selected: index == activeIndex
                            )
                        },
                        allRawOptions: allRawOptions
                    )
                )
            }
        }
        return entries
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
