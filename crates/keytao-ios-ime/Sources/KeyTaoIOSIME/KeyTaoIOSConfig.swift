import Foundation
import CKeytaoCore

public enum KeyTaoCommandType {
    public static let input = "input"
    public static let directInput = "directInput"
    public static let rimeInput = "rimeInput"
    public static let backspace = "backspace"
    public static let backspaceGesture = "backspaceGesture"
    public static let enter = "enter"
    public static let space = "space"
    public static let shift = "shift"
    public static let mode = "mode"
    public static let openPage = "openPage"
    public static let keyboardPicker = "keyboardPicker"
    public static let nextInputMethod = "nextInputMethod"
    public static let dismissKeyboard = "dismissKeyboard"
    public static let keyboardMode = "keyboardMode"
    public static let nextCandidatePage = "nextCandidatePage"
    public static let previousCandidatePage = "previousCandidatePage"
    public static let reset = "reset"
    public static let rimeMenu = "rimeMenu"
    public static let rimeSchema = "rimeSchema"
    public static let rimeOption = "rimeOption"
    public static let edit = "edit"
    public static let panel = "panel"
    public static let floating = "floating"
    public static let oneHanded = "oneHanded"
    public static let setting = "setting"
    public static let handwriting = "handwriting"
}

public struct KeyTaoKeyCommand: Codable, Equatable {
    public var type: String
    public var value: String?
    public var fallbackValue: String?

    public init(type: String, value: String? = nil, fallbackValue: String? = nil) {
        self.type = type
        self.value = value
        self.fallbackValue = fallbackValue
    }

    private enum CodingKeys: String, CodingKey {
        case type, value, fallbackValue
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawType = try container.decode(String.self, forKey: .type)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawType.isEmpty else {
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: container,
                debugDescription: "Command type must not be empty"
            )
        }
        self.type = rawType
        self.value = try? container.decodeIfPresent(String.self, forKey: .value)
        self.fallbackValue = try? container.decodeIfPresent(String.self, forKey: .fallbackValue)
    }

    public static func input(_ value: String) -> KeyTaoKeyCommand {
        KeyTaoKeyCommand(type: KeyTaoCommandType.input, value: value, fallbackValue: nil)
    }

    public static func directInput(_ value: String) -> KeyTaoKeyCommand {
        KeyTaoKeyCommand(type: KeyTaoCommandType.directInput, value: value, fallbackValue: nil)
    }

    public static func edit(_ value: String, fallbackValue: String? = nil) -> KeyTaoKeyCommand {
        KeyTaoKeyCommand(type: KeyTaoCommandType.edit, value: value, fallbackValue: fallbackValue)
    }

    public static func panel(_ value: String) -> KeyTaoKeyCommand {
        KeyTaoKeyCommand(type: KeyTaoCommandType.panel, value: value, fallbackValue: nil)
    }
}

public struct KeyTaoToolbarButtonSpec: Codable, Equatable {
    public var id: String
    public var label: String
    public var action: KeyTaoKeyCommand?
    public var longPress: KeyTaoKeyCommand?
    public var icon: String?
    public var enabled: Bool

    public init(
        id: String,
        label: String = "",
        action: KeyTaoKeyCommand? = nil,
        longPress: KeyTaoKeyCommand? = nil,
        icon: String? = nil,
        enabled: Bool = true
    ) {
        self.id = id
        self.label = label
        self.action = action
        self.longPress = longPress
        self.icon = icon
        self.enabled = enabled
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case label
        case action
        case longPress
        case icon
        case enabled
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = ((try? container.decode(String.self, forKey: .id)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        label = ((try? container.decode(String.self, forKey: .label)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        action = try? container.decodeIfPresent(KeyTaoKeyCommand.self, forKey: .action)
        longPress = try? container.decodeIfPresent(KeyTaoKeyCommand.self, forKey: .longPress)
        let rawIcon = try? container.decodeIfPresent(String.self, forKey: .icon)
        let trimmedIcon = rawIcon?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        icon = trimmedIcon.isEmpty ? nil : trimmedIcon
        enabled = (try? container.decode(Bool.self, forKey: .enabled)) ?? true
    }
}

public struct KeyTaoKeyStackItem: Codable, Equatable {
    public var label: String
    public var value: String?
    public var asciiLabel: String?
    public var asciiValue: String?
    public var rimeValue: String?
    public var action: KeyTaoKeyCommand?
    public var asciiAction: KeyTaoKeyCommand?

    public init(
        label: String,
        value: String? = nil,
        asciiLabel: String? = nil,
        asciiValue: String? = nil,
        rimeValue: String? = nil,
        action: KeyTaoKeyCommand? = nil,
        asciiAction: KeyTaoKeyCommand? = nil
    ) {
        self.label = label
        self.value = value
        self.asciiLabel = asciiLabel
        self.asciiValue = asciiValue
        self.rimeValue = rimeValue
        self.action = action
        self.asciiAction = asciiAction
    }

    private enum CodingKeys: String, CodingKey {
        case label, value, asciiLabel, asciiValue, rimeValue, action, asciiAction
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.label = try container.decode(String.self, forKey: .label)
        self.value = try? container.decodeIfPresent(String.self, forKey: .value)
        self.asciiLabel = try? container.decodeIfPresent(String.self, forKey: .asciiLabel)
        self.asciiValue = try? container.decodeIfPresent(String.self, forKey: .asciiValue)
        self.rimeValue = try? container.decodeIfPresent(String.self, forKey: .rimeValue)
        self.action = try? container.decodeIfPresent(KeyTaoKeyCommand.self, forKey: .action)
        self.asciiAction = try? container.decodeIfPresent(KeyTaoKeyCommand.self, forKey: .asciiAction)
    }
}

public struct KeyTaoKeyAlternate: Codable, Equatable {
    public var label: String
    public var value: String?
    public var rimeValue: String?
    public var action: KeyTaoKeyCommand?

    public init(
        label: String,
        value: String? = nil,
        rimeValue: String? = nil,
        action: KeyTaoKeyCommand? = nil
    ) {
        self.label = label
        self.value = value
        self.rimeValue = rimeValue
        self.action = action
    }

    private enum CodingKeys: String, CodingKey {
        case label, value, rimeValue, action
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.label = try container.decode(String.self, forKey: .label)
        self.value = try? container.decodeIfPresent(String.self, forKey: .value)
        self.rimeValue = try? container.decodeIfPresent(String.self, forKey: .rimeValue)
        self.action = try? container.decodeIfPresent(KeyTaoKeyCommand.self, forKey: .action)
    }
}

public struct KeyTaoKeyGroupStyle: Codable, Equatable {
    public var background: String?
    public var foreground: String?
    public var hintForeground: String?
    public var borderColor: String?

    public init(
        background: String? = nil,
        foreground: String? = nil,
        hintForeground: String? = nil,
        borderColor: String? = nil
    ) {
        self.background = background
        self.foreground = foreground
        self.hintForeground = hintForeground
        self.borderColor = borderColor
    }

    private enum CodingKeys: String, CodingKey {
        case background, foreground, hintForeground, borderColor
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.background = try? container.decodeIfPresent(String.self, forKey: .background)
        self.foreground = try? container.decodeIfPresent(String.self, forKey: .foreground)
        self.hintForeground = try? container.decodeIfPresent(String.self, forKey: .hintForeground)
        self.borderColor = try? container.decodeIfPresent(String.self, forKey: .borderColor)
    }
}

public struct KeyTaoKeyGroup: Codable, Equatable {
    public var light: KeyTaoKeyGroupStyle?
    public var dark: KeyTaoKeyGroupStyle?

    public init(light: KeyTaoKeyGroupStyle? = nil, dark: KeyTaoKeyGroupStyle? = nil) {
        self.light = light
        self.dark = dark
    }

    private enum CodingKeys: String, CodingKey {
        case light, dark
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.light = try? container.decodeIfPresent(KeyTaoKeyGroupStyle.self, forKey: .light)
        self.dark = try? container.decodeIfPresent(KeyTaoKeyGroupStyle.self, forKey: .dark)
    }

    public func resolve(isDark: Bool) -> KeyTaoKeyGroupStyle? {
        isDark ? (dark ?? light) : (light ?? dark)
    }
}

public struct KeyTaoKeySlots: Codable, Equatable {
    public var topLeft: String?
    public var topCenter: String?
    public var topRight: String?
    public var centerLeft: String?
    public var centerRight: String?
    public var labelSub: String?
    public var bottomLeft: String?
    public var bottomCenter: String?
    public var bottomRight: String?
    public var bottomLines: [String]?

    public init(
        topLeft: String? = nil,
        topCenter: String? = nil,
        topRight: String? = nil,
        centerLeft: String? = nil,
        centerRight: String? = nil,
        labelSub: String? = nil,
        bottomLeft: String? = nil,
        bottomCenter: String? = nil,
        bottomRight: String? = nil,
        bottomLines: [String]? = nil
    ) {
        self.topLeft = topLeft
        self.topCenter = topCenter
        self.topRight = topRight
        self.centerLeft = centerLeft
        self.centerRight = centerRight
        self.labelSub = labelSub
        self.bottomLeft = bottomLeft
        self.bottomCenter = bottomCenter
        self.bottomRight = bottomRight
        self.bottomLines = bottomLines
    }

    private enum CodingKeys: String, CodingKey {
        case topLeft, topCenter, topRight, centerLeft, centerRight, labelSub,
             bottomLeft, bottomCenter, bottomRight, bottomLines
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.topLeft = try? container.decodeIfPresent(String.self, forKey: .topLeft)
        self.topCenter = try? container.decodeIfPresent(String.self, forKey: .topCenter)
        self.topRight = try? container.decodeIfPresent(String.self, forKey: .topRight)
        self.centerLeft = try? container.decodeIfPresent(String.self, forKey: .centerLeft)
        self.centerRight = try? container.decodeIfPresent(String.self, forKey: .centerRight)
        self.labelSub = try? container.decodeIfPresent(String.self, forKey: .labelSub)
        self.bottomLeft = try? container.decodeIfPresent(String.self, forKey: .bottomLeft)
        self.bottomCenter = try? container.decodeIfPresent(String.self, forKey: .bottomCenter)
        self.bottomRight = try? container.decodeIfPresent(String.self, forKey: .bottomRight)
        self.bottomLines = (try? container.decodeIfPresent(KeyTaoLossyArray<String>.self, forKey: .bottomLines))?.nonAllInvalidElements
    }

    public var resolvedBottomLines: [String] {
        if let lines = bottomLines, !lines.isEmpty {
            return lines
        }
        if let center = bottomCenter, !center.isEmpty {
            return [center]
        }
        return []
    }

    public var hasContent: Bool {
        !(topLeft?.isEmpty ?? true)
            || !(topCenter?.isEmpty ?? true)
            || !(topRight?.isEmpty ?? true)
            || !(centerLeft?.isEmpty ?? true)
            || !(centerRight?.isEmpty ?? true)
            || !(labelSub?.isEmpty ?? true)
            || !(bottomLeft?.isEmpty ?? true)
            || !(bottomCenter?.isEmpty ?? true)
            || !(bottomRight?.isEmpty ?? true)
            || !(bottomLines?.isEmpty ?? true)
    }
}

public struct KeyTaoKeyMnemonic: Codable, Equatable {
    public var top: String?
    public var topBadge: String?
    public var bottomLines: [String]?
    public var tone: String?
    public var group: String?
    public var hideRegularSlots: Bool?

    public init(
        top: String? = nil,
        topBadge: String? = nil,
        bottomLines: [String]? = nil,
        tone: String? = nil,
        group: String? = nil,
        hideRegularSlots: Bool? = nil
    ) {
        self.top = top
        self.topBadge = topBadge
        self.bottomLines = bottomLines
        self.tone = tone
        self.group = group
        self.hideRegularSlots = hideRegularSlots
    }

    private enum CodingKeys: String, CodingKey {
        case top, topBadge, bottomLines, tone, group, hideRegularSlots
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.top = try? container.decodeIfPresent(String.self, forKey: .top)
        self.topBadge = try? container.decodeIfPresent(String.self, forKey: .topBadge)
        self.bottomLines = (try? container.decodeIfPresent(KeyTaoLossyArray<String>.self, forKey: .bottomLines))?.nonAllInvalidElements
        self.tone = try? container.decodeIfPresent(String.self, forKey: .tone)
        self.group = try? container.decodeIfPresent(String.self, forKey: .group)
        self.hideRegularSlots = try? container.decodeIfPresent(Bool.self, forKey: .hideRegularSlots)
    }

    public var topText: String? {
        let parts = [top, topBadge].compactMap { $0?.isEmpty == false ? $0 : nil }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    public var resolvedBottomLines: [String] {
        bottomLines?.filter { !$0.isEmpty } ?? []
    }

    public var isNonEmpty: Bool {
        topText != nil || !resolvedBottomLines.isEmpty || !(group?.isEmpty ?? true)
    }
}

public struct KeyTaoKeySpec: Codable, Equatable {
    public var label: String
    public var accessibilityLabel: String?
    public var icon: String?
    public var value: String?
    public var rimeValue: String?
    public var hint: String?
    /// Bottom hint text; display only, never a gesture fallback.
    public var bottomHint: String?
    public var weight: CGFloat?
    public var gapLeft: CGFloat?
    public var gapRight: CGFloat?
    public var style: String?
    public var group: String?
    public var slots: KeyTaoKeySlots?
    public var mnemonic: KeyTaoKeyMnemonic?
    public var action: KeyTaoKeyCommand?
    public var swipeUp: KeyTaoKeyCommand?
    public var swipeDown: KeyTaoKeyCommand?
    public var swipeLeft: KeyTaoKeyCommand?
    public var swipeRight: KeyTaoKeyCommand?
    public var longPress: KeyTaoKeyCommand?
    public var asciiLongPress: KeyTaoKeyCommand?
    public var asciiLabel: String?
    public var asciiValue: String?
    public var asciiAction: KeyTaoKeyCommand?
    public var alternates: [KeyTaoKeyAlternate]?
    public var asciiAlternates: [KeyTaoKeyAlternate]?
    public var rowSpan: CGFloat?
    public var stack: [KeyTaoKeyStackItem]?
    public var stackItemHeight: CGFloat?
    /// The authored row index, stamped while parsing; nil on synthetic rows.
    public var row: Int?

    public init(
        label: String,
        accessibilityLabel: String? = nil,
        icon: String? = nil,
        value: String? = nil,
        rimeValue: String? = nil,
        hint: String? = nil,
        bottomHint: String? = nil,
        weight: CGFloat? = nil,
        gapLeft: CGFloat? = nil,
        gapRight: CGFloat? = nil,
        style: String? = nil,
        group: String? = nil,
        slots: KeyTaoKeySlots? = nil,
        mnemonic: KeyTaoKeyMnemonic? = nil,
        action: KeyTaoKeyCommand? = nil,
        swipeUp: KeyTaoKeyCommand? = nil,
        swipeDown: KeyTaoKeyCommand? = nil,
        swipeLeft: KeyTaoKeyCommand? = nil,
        swipeRight: KeyTaoKeyCommand? = nil,
        longPress: KeyTaoKeyCommand? = nil,
        asciiLongPress: KeyTaoKeyCommand? = nil,
        asciiLabel: String? = nil,
        asciiValue: String? = nil,
        asciiAction: KeyTaoKeyCommand? = nil,
        alternates: [KeyTaoKeyAlternate]? = nil,
        asciiAlternates: [KeyTaoKeyAlternate]? = nil,
        rowSpan: CGFloat? = nil,
        stack: [KeyTaoKeyStackItem]? = nil,
        stackItemHeight: CGFloat? = nil
    ) {
        self.label = label
        self.accessibilityLabel = accessibilityLabel
        self.icon = icon
        self.value = value
        self.rimeValue = rimeValue
        self.hint = hint
        self.bottomHint = bottomHint
        self.weight = weight
        self.gapLeft = KeyTaoIOSKeyboardSizing.sanitizedKeyGap(gapLeft)
        self.gapRight = KeyTaoIOSKeyboardSizing.sanitizedKeyGap(gapRight)
        self.style = style
        self.group = group
        self.slots = slots
        self.mnemonic = mnemonic
        self.action = action
        self.swipeUp = swipeUp
        self.swipeDown = swipeDown
        self.swipeLeft = swipeLeft
        self.swipeRight = swipeRight
        self.longPress = longPress
        self.asciiLongPress = asciiLongPress
        self.asciiLabel = asciiLabel
        self.asciiValue = asciiValue
        self.asciiAction = asciiAction
        self.alternates = alternates
        self.asciiAlternates = asciiAlternates
        self.rowSpan = rowSpan
        self.stack = stack
        self.stackItemHeight = stackItemHeight
    }

    private enum CodingKeys: String, CodingKey {
        case label, accessibilityLabel, icon, value, rimeValue, hint, bottomHint, weight, gapLeft, gapRight, style, group,
             slots, mnemonic, action, swipeUp, swipeDown, swipeLeft, swipeRight, longPress, asciiLongPress,
             asciiLabel, asciiValue, asciiAction, alternates, asciiAlternates, rowSpan, stack, stackItemHeight, row
    }

    private static func decodeLossyGap(
        from container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys
    ) -> CGFloat? {
        guard container.contains(key) else { return nil }
        if (try? container.decodeNil(forKey: key)) == true { return nil }
        if (try? container.decode(Bool.self, forKey: key)) != nil { return nil }
        if let value = try? container.decode(Double.self, forKey: key) {
            return KeyTaoIOSKeyboardSizing.sanitizedKeyGap(CGFloat(value))
        }
        return nil
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.label = try container.decode(String.self, forKey: .label)
        self.accessibilityLabel = try? container.decodeIfPresent(String.self, forKey: .accessibilityLabel)
        self.icon = try? container.decodeIfPresent(String.self, forKey: .icon)
        self.value = try? container.decodeIfPresent(String.self, forKey: .value)
        self.rimeValue = try? container.decodeIfPresent(String.self, forKey: .rimeValue)
        self.hint = try? container.decodeIfPresent(String.self, forKey: .hint)
        self.bottomHint = try? container.decodeIfPresent(String.self, forKey: .bottomHint)
        self.weight = try? container.decodeIfPresent(CGFloat.self, forKey: .weight)
        self.gapLeft = Self.decodeLossyGap(from: container, forKey: .gapLeft)
        self.gapRight = Self.decodeLossyGap(from: container, forKey: .gapRight)
        self.style = try? container.decodeIfPresent(String.self, forKey: .style)
        self.group = try? container.decodeIfPresent(String.self, forKey: .group)
        self.slots = try? container.decodeIfPresent(KeyTaoKeySlots.self, forKey: .slots)
        self.mnemonic = try? container.decodeIfPresent(KeyTaoKeyMnemonic.self, forKey: .mnemonic)
        self.action = try? container.decodeIfPresent(KeyTaoKeyCommand.self, forKey: .action)
        self.swipeUp = try? container.decodeIfPresent(KeyTaoKeyCommand.self, forKey: .swipeUp)
        self.swipeDown = try? container.decodeIfPresent(KeyTaoKeyCommand.self, forKey: .swipeDown)
        self.swipeLeft = try? container.decodeIfPresent(KeyTaoKeyCommand.self, forKey: .swipeLeft)
        self.swipeRight = try? container.decodeIfPresent(KeyTaoKeyCommand.self, forKey: .swipeRight)
        self.longPress = try? container.decodeIfPresent(KeyTaoKeyCommand.self, forKey: .longPress)
        self.asciiLongPress = try? container.decodeIfPresent(KeyTaoKeyCommand.self, forKey: .asciiLongPress)
        self.asciiLabel = try? container.decodeIfPresent(String.self, forKey: .asciiLabel)
        self.asciiValue = try? container.decodeIfPresent(String.self, forKey: .asciiValue)
        self.asciiAction = try? container.decodeIfPresent(KeyTaoKeyCommand.self, forKey: .asciiAction)
        self.alternates = (try? container.decodeIfPresent(KeyTaoLossyArray<KeyTaoKeyAlternate>.self, forKey: .alternates))?.elements
        self.asciiAlternates = (try? container.decodeIfPresent(KeyTaoLossyArray<KeyTaoKeyAlternate>.self, forKey: .asciiAlternates))?.elements
        self.rowSpan = try? container.decodeIfPresent(CGFloat.self, forKey: .rowSpan)
        self.stack = (try? container.decodeIfPresent(KeyTaoLossyArray<KeyTaoKeyStackItem>.self, forKey: .stack))?.elements
        self.stackItemHeight = try? container.decodeIfPresent(CGFloat.self, forKey: .stackItemHeight)
        self.row = try? container.decodeIfPresent(Int.self, forKey: .row)
    }

    /// Preview label taken from `slots` only for real four-way flick keys
    /// (horizontal swipe bindings plus at least one side slot).
    func fourWaySlotPreviewText(for direction: KeyTaoSwipeDirection, english: Bool) -> String? {
        guard !english,
              let slots,
              swipeLeft != nil || swipeRight != nil,
              slots.centerLeft?.isEmpty == false || slots.centerRight?.isEmpty == false else {
            return nil
        }
        switch direction {
        case .left where swipeLeft != nil:
            return slots.centerLeft?.isEmpty == false ? slots.centerLeft : nil
        case .up where swipeUp != nil:
            return slots.topCenter?.isEmpty == false ? slots.topCenter : nil
        case .right where swipeRight != nil:
            return slots.centerRight?.isEmpty == false ? slots.centerRight : nil
        case .down where swipeDown != nil:
            return slots.bottomCenter?.isEmpty == false ? slots.bottomCenter : nil
        default:
            return nil
        }
    }
}

public enum KeyTaoEnterKeyBehavior {
    public static let system = "system"
    public static let newline = "newline"

    public static func normalize(_ value: String?) -> String {
        switch value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "newline", "linebreak", "line_break":
            return newline
        default:
            return system
        }
    }
}

public enum KeyTaoDecodeCounters {
    public static var keyboardHeaderDecodes = 0
    public static var lazyLayerDecodes = 0
    public static var runtimeConfigDecodes = 0
    public static var themeDecodes = 0
    public static var stateDecodes = 0

    public static func reset() {
        keyboardHeaderDecodes = 0
        lazyLayerDecodes = 0
        runtimeConfigDecodes = 0
        themeDecodes = 0
        stateDecodes = 0
    }
}

/// Strict single-pass RFC 8259 UTF-8 JSON slicer for core-produced resolved keyboards.
/// Extracts raw slices for unopened `numberRows`, `symbolRows`, and `layers.*`.
/// At the first surprise (invalid syntax, >64 nesting, duplicate keys, escaped keys,
/// trailing bytes, `{"rows":...}` layers, or empty/unlabeled layer arrays), returns
/// `nil` so Foundation's full `JSONDecoder` takes over with identical semantics.
private enum KeyTaoRawJsonLayerExtractor {
    struct Extracted {
        let strippedHeader: Data
        let rawNumberRows: Data?
        let rawSymbolRows: Data?
        let rawCustomLayers: [String: Data]
    }

    static func extract(from data: Data) -> Extracted? {
        data.withUnsafeBytes { rawBuf -> Extracted? in
            let bytes = rawBuf.bindMemory(to: UInt8.self)
            let count = bytes.count
            var i = 0
            func skipWS() { while i < count && (bytes[i] == 0x20 || bytes[i] == 0x09 || bytes[i] == 0x0A || bytes[i] == 0x0D) { i += 1 } }
            func hexVal(_ b: UInt8) -> UInt16? {
                if b >= 0x30 && b <= 0x39 { return UInt16(b - 0x30) }
                if b >= 0x41 && b <= 0x46 { return UInt16(b - 0x41 + 10) }
                if b >= 0x61 && b <= 0x66 { return UInt16(b - 0x61 + 10) }
                return nil
            }
            func parseHex4(at idx: Int) -> UInt16? {
                guard idx + 3 < count,
                      let h0 = hexVal(bytes[idx]),
                      let h1 = hexVal(bytes[idx + 1]),
                      let h2 = hexVal(bytes[idx + 2]),
                      let h3 = hexVal(bytes[idx + 3]) else { return nil }
                return (h0 << 12) | (h1 << 8) | (h2 << 4) | h3
            }
            func scanString(allowEscape: Bool = true) -> (Int, Int)? {
                guard i < count, bytes[i] == 0x22 else { return nil }
                let s = i; i += 1
                while i < count {
                    let b = bytes[i]
                    if b < 0x20 { return nil }
                    if b == 0x22 { i += 1; return (s, i) }
                    if b == 0x5C {
                        guard allowEscape, i + 1 < count else { return nil }
                        let e = bytes[i + 1]
                        if e == 0x75 {
                            guard let u1 = parseHex4(at: i + 2) else { return nil }
                            if u1 >= 0xD800 && u1 <= 0xDBFF {
                                guard i + 11 < count, bytes[i + 6] == 0x5C, bytes[i + 7] == 0x75,
                                      let u2 = parseHex4(at: i + 8), u2 >= 0xDC00, u2 <= 0xDFFF else { return nil }
                                i += 12
                            } else if u1 >= 0xDC00 && u1 <= 0xDFFF {
                                return nil
                            } else {
                                i += 6
                            }
                        } else if e == 0x22 || e == 0x5C || e == 0x2F || e == 0x62 || e == 0x66 || e == 0x6E || e == 0x72 || e == 0x74 {
                            i += 2
                        } else { return nil }
                        continue
                    }
                    i += 1
                }
                return nil
            }
            func scanValue(depth: Int) -> (Int, Int)? {
                guard depth <= 64 else { return nil }
                skipWS(); guard i < count else { return nil }
                let s = i, b = bytes[i]
                if b == 0x22 { return scanString() }
                if b == 0x7B || b == 0x5B {
                    let close: UInt8 = b == 0x7B ? 0x7D : 0x5D
                    i += 1; skipWS()
                    if i < count && bytes[i] == close { i += 1; return (s, i) }
                    while true {
                        if b == 0x7B {
                            guard scanString() != nil else { return nil }
                            skipWS(); guard i < count, bytes[i] == 0x3A else { return nil }; i += 1
                        }
                        guard scanValue(depth: depth + 1) != nil else { return nil }
                        skipWS(); guard i < count else { return nil }
                        if bytes[i] == 0x2C { i += 1; skipWS(); continue }
                        if bytes[i] == close { i += 1; return (s, i) }
                        return nil
                    }
                }
                if b == 0x74 && i + 3 < count && bytes[i+1] == 0x72 && bytes[i+2] == 0x75 && bytes[i+3] == 0x65 { i += 4; return (s, i) }
                if b == 0x66 && i + 4 < count && bytes[i+1] == 0x61 && bytes[i+2] == 0x6C && bytes[i+3] == 0x73 && bytes[i+4] == 0x65 { i += 5; return (s, i) }
                if b == 0x6E && i + 3 < count && bytes[i+1] == 0x75 && bytes[i+2] == 0x6C && bytes[i+3] == 0x6C { i += 4; return (s, i) }
                if b == 0x2D { i += 1; guard i < count else { return nil } }
                var intDigits = 0
                if bytes[i] == 0x30 { i += 1; intDigits = 1 }
                else if bytes[i] >= 0x31 && bytes[i] <= 0x39 {
                    while i < count && bytes[i] >= 0x30 && bytes[i] <= 0x39 {
                        i += 1; intDigits += 1
                        if intDigits > 15 { return nil }
                    }
                }
                else { return nil }
                if i < count && bytes[i] == 0x2E {
                    i += 1; guard i < count && bytes[i] >= 0x30 && bytes[i] <= 0x39 else { return nil }
                    while i < count && bytes[i] >= 0x30 && bytes[i] <= 0x39 { i += 1 }
                }
                if i < count && (bytes[i] == 0x65 || bytes[i] == 0x45) {
                    // Exponents (including overflow/underflow forms) fall back to Foundation.
                    return nil
                }
                return (s, i)
            }
            func plainKey(_ r: (Int, Int)) -> String { String(decoding: UnsafeBufferPointer(rebasing: bytes[(r.0 + 1)..<(r.1 - 1)]), as: UTF8.self) }
            // Verifies a validated layer slice starts with `[[{...}]]` where the first key object has
            // a direct, unescaped, non-duplicate `"label"` key with a string value (guaranteed non-empty).
            func layerSliceHasLabeledKey(_ r: (Int, Int)) -> Bool {
                let saved = i; defer { i = saved }; i = r.0
                skipWS(); guard i < r.1, bytes[i] == 0x5B else { return false }; i += 1
                skipWS(); guard i < r.1, bytes[i] == 0x5B else { return false }; i += 1
                skipWS(); guard i < r.1, bytes[i] == 0x7B else { return false }; i += 1
                skipWS(); if i < r.1 && bytes[i] == 0x7D { return false }
                var seenKeys: Set<String> = []
                var hasStringLabel = false
                while true {
                    skipWS(); guard let kr = scanString(allowEscape: false), kr.1 <= r.1 else { return false }
                    let k = plainKey(kr)
                    guard seenKeys.insert(k).inserted else { return false }
                    skipWS(); guard i < r.1, bytes[i] == 0x3A else { return false }; i += 1
                    guard let vr = scanValue(depth: 5), vr.1 <= r.1 else { return false }
                    if k == "label" {
                        guard bytes[vr.0] == 0x22 else { return false }
                        hasStringLabel = true
                    }
                    skipWS(); guard i < r.1 else { return false }
                    if bytes[i] == 0x2C { i += 1; continue }
                    if bytes[i] == 0x7D { return hasStringLabel }
                    return false
                }
            }
            func parseLayers(_ r: (Int, Int)) -> [String: Data]? {
                let saved = i; defer { i = saved }; i = r.0
                skipWS(); guard i < r.1, bytes[i] == 0x7B else { return nil }; i += 1; skipWS()
                var map: [String: Data] = [:]; var seen: Set<String> = []
                if i < r.1 && bytes[i] == 0x7D { i += 1; return i == r.1 ? map : nil }
                while true {
                    skipWS(); guard let kr = scanString(allowEscape: false) else { return nil }
                    let rawKey = plainKey(kr)
                    let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !key.isEmpty, rawKey == key, seen.insert(key).inserted else { return nil }
                    skipWS(); guard i < r.1, bytes[i] == 0x3A else { return nil }; i += 1
                    guard let vr = scanValue(depth: 2), vr.1 <= r.1 else { return nil }
                    if key != "letters" && key != "numbers" && key != "symbols" {
                        // Any non-array (e.g. {"rows":...}) or empty/unlabeled array falls back to full JSONDecoder.
                        guard layerSliceHasLabeledKey(vr) else { return nil }
                        map[key] = data.subdata(in: vr.0..<vr.1)
                    }
                    skipWS(); guard i < r.1 else { return nil }
                    if bytes[i] == 0x2C { i += 1; continue }
                    if bytes[i] == 0x7D { i += 1; return i == r.1 ? map : nil }
                    return nil
                }
            }
            skipWS(); guard i < count, bytes[i] == 0x7B else { return nil }; i += 1
            var stripped = Data(); stripped.reserveCapacity(min(count, 16384)); stripped.append(0x7B)
            var firstKept = true; var seenTop: Set<String> = []
            var rawNumberRows: Data?; var rawSymbolRows: Data?; var rawCustomLayers: [String: Data] = [:]
            skipWS()
            if i < count && bytes[i] == 0x7D { i += 1 }
            else {
                while true {
                    skipWS(); guard let kr = scanString(allowEscape: false) else { return nil }
                    let key = plainKey(kr); guard seenTop.insert(key).inserted else { return nil }
                    skipWS(); guard i < count, bytes[i] == 0x3A else { return nil }; i += 1
                    guard let vr = scanValue(depth: 1) else { return nil }
                    if key == "numberRows" {
                        if bytes[vr.0] == 0x5B { rawNumberRows = data.subdata(in: vr.0..<vr.1) }
                        else if bytes[vr.0] != 0x6E { return nil }
                    } else if key == "symbolRows" {
                        if bytes[vr.0] == 0x5B { rawSymbolRows = data.subdata(in: vr.0..<vr.1) }
                        else if bytes[vr.0] != 0x6E { return nil }
                    } else if key == "layers" {
                        if bytes[vr.0] == 0x7B { guard let p = parseLayers(vr) else { return nil }; rawCustomLayers = p }
                        else if bytes[vr.0] != 0x6E { return nil }
                    } else {
                        if !firstKept { stripped.append(0x2C) }; firstKept = false
                        stripped.append(data.subdata(in: kr.0..<kr.1)); stripped.append(0x3A); stripped.append(data.subdata(in: vr.0..<vr.1))
                    }
                    skipWS(); guard i < count else { return nil }
                    if bytes[i] == 0x2C { i += 1; continue }
                    if bytes[i] == 0x7D { i += 1; break }
                    return nil
                }
            }
            skipWS(); guard i == count else { return nil }
            stripped.append(0x7D)
            return Extracted(strippedHeader: stripped, rawNumberRows: rawNumberRows, rawSymbolRows: rawSymbolRows, rawCustomLayers: rawCustomLayers)
        }
    }
}

/// Copy-on-write lazy backing for unopened keyboard layers (`numberRows`,
/// `symbolRows`, `customRows`). Keeps raw UTF-8 JSON slices until a layer is
/// actually opened, and allows releasing decoded layers on memory warnings.
final class KeyTaoLazyLayerStorage: Equatable {
    private let lock = NSLock()
    private var rawNumberRows: Data?
    private var decodedNumberRows: [[KeyTaoKeySpec]]?
    private var rawSymbolRows: Data?
    private var decodedSymbolRows: [[KeyTaoKeySpec]]?
    private var rawCustomLayers: [String: Data]
    private var decodedCustomLayers: [String: [[KeyTaoKeySpec]]]

    init(
        numberRows: [[KeyTaoKeySpec]],
        symbolRows: [[KeyTaoKeySpec]],
        customRows: [String: [[KeyTaoKeySpec]]]
    ) {
        self.rawNumberRows = nil
        self.decodedNumberRows = numberRows
        self.rawSymbolRows = nil
        self.decodedSymbolRows = symbolRows
        self.rawCustomLayers = [:]
        self.decodedCustomLayers = customRows
    }

    init(
        rawNumberRows: Data?,
        rawSymbolRows: Data?,
        rawCustomLayers: [String: Data]
    ) {
        self.rawNumberRows = rawNumberRows
        self.decodedNumberRows = rawNumberRows == nil ? [] : nil
        self.rawSymbolRows = rawSymbolRows
        self.decodedSymbolRows = rawSymbolRows == nil ? [] : nil
        self.rawCustomLayers = rawCustomLayers
        self.decodedCustomLayers = [:]
    }

    func copy() -> KeyTaoLazyLayerStorage {
        lock.lock()
        defer { lock.unlock() }
        let clone = KeyTaoLazyLayerStorage(
            rawNumberRows: rawNumberRows,
            rawSymbolRows: rawSymbolRows,
            rawCustomLayers: rawCustomLayers
        )
        clone.decodedNumberRows = decodedNumberRows
        clone.decodedSymbolRows = decodedSymbolRows
        clone.decodedCustomLayers = decodedCustomLayers
        return clone
    }

    func getNumberRows() -> [[KeyTaoKeySpec]] {
        lock.lock()
        defer { lock.unlock() }
        if let cached = decodedNumberRows { return cached }
        guard let raw = rawNumberRows else {
            decodedNumberRows = []
            return []
        }
        KeyTaoDecodeCounters.lazyLayerDecodes += 1
        let rows = (try? JSONDecoder().decode(KeyTaoLossyKeyMatrix.self, from: raw))?.rows ?? []
        let normalized = KeyTaoIOSImeConfig.normalizeNumberRows(rows)
        decodedNumberRows = normalized
        return normalized
    }

    func setNumberRows(_ rows: [[KeyTaoKeySpec]]) {
        lock.lock()
        defer { lock.unlock() }
        rawNumberRows = nil
        decodedNumberRows = rows
    }

    func getSymbolRows() -> [[KeyTaoKeySpec]] {
        lock.lock()
        defer { lock.unlock() }
        if let cached = decodedSymbolRows { return cached }
        guard let raw = rawSymbolRows else {
            decodedSymbolRows = []
            return []
        }
        KeyTaoDecodeCounters.lazyLayerDecodes += 1
        let rows = (try? JSONDecoder().decode(KeyTaoLossyKeyMatrix.self, from: raw))?.rows ?? []
        let normalized = KeyTaoIOSImeConfig.normalizeRows(rows)
        decodedSymbolRows = normalized
        return normalized
    }

    func setSymbolRows(_ rows: [[KeyTaoKeySpec]]) {
        lock.lock()
        defer { lock.unlock() }
        rawSymbolRows = nil
        decodedSymbolRows = rows
    }

    func hasCustomLayer(_ id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if decodedCustomLayers[id] != nil { return true }
        guard let raw = rawCustomLayers[id] else { return false }
        // Confirm non-empty if needed (rawCustomLayers already filtered empty arrays)
        return !raw.isEmpty
    }

    func customLayerKeys() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        if rawCustomLayers.isEmpty { return Array(decodedCustomLayers.keys) }
        var keys = Set(decodedCustomLayers.keys)
        keys.formUnion(rawCustomLayers.keys)
        return Array(keys)
    }

    func customLayerRows(_ id: String) -> [[KeyTaoKeySpec]]? {
        lock.lock()
        defer { lock.unlock() }
        if let cached = decodedCustomLayers[id] { return cached }
        guard let raw = rawCustomLayers[id] else { return nil }
        KeyTaoDecodeCounters.lazyLayerDecodes += 1
        let rows = (try? JSONDecoder().decode(KeyTaoLossyKeyMatrix.self, from: raw))?.rows ?? []
        let normalized = KeyTaoIOSImeConfig.normalizeRows(rows)
        if normalized.isEmpty {
            rawCustomLayers.removeValue(forKey: id)
            return nil
        }
        decodedCustomLayers[id] = normalized
        return normalized
    }

    func getAllCustomRows() -> [String: [[KeyTaoKeySpec]]] {
        lock.lock()
        defer { lock.unlock() }
        if !rawCustomLayers.isEmpty {
            for (id, raw) in rawCustomLayers where decodedCustomLayers[id] == nil {
                KeyTaoDecodeCounters.lazyLayerDecodes += 1
                let rows = (try? JSONDecoder().decode(KeyTaoLossyKeyMatrix.self, from: raw))?.rows ?? []
                let normalized = KeyTaoIOSImeConfig.normalizeRows(rows)
                if !normalized.isEmpty {
                    decodedCustomLayers[id] = normalized
                }
            }
        }
        return decodedCustomLayers
    }

    func setAllCustomRows(_ map: [String: [[KeyTaoKeySpec]]]) {
        lock.lock()
        defer { lock.unlock() }
        rawCustomLayers.removeAll()
        decodedCustomLayers = map
    }

    func releaseDecodedLayers(keeping layer: KeyTaoKeyboardLayer? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if rawNumberRows != nil, layer != .numbers { decodedNumberRows = nil }
        if rawSymbolRows != nil, layer != .symbols { decodedSymbolRows = nil }
        for id in rawCustomLayers.keys where layer?.id != id {
            decodedCustomLayers.removeValue(forKey: id)
        }
    }

    static func == (lhs: KeyTaoLazyLayerStorage, rhs: KeyTaoLazyLayerStorage) -> Bool {
        if lhs === rhs { return true }
        lhs.lock.lock()
        let lNumRaw = lhs.rawNumberRows
        let lNumDecEmpty = lhs.decodedNumberRows?.isEmpty == true
        let lSymRaw = lhs.rawSymbolRows
        let lSymDecEmpty = lhs.decodedSymbolRows?.isEmpty == true
        let lCustRaw = lhs.rawCustomLayers
        let lCustDecKeys = lhs.decodedCustomLayers.keys
        lhs.lock.unlock()
        rhs.lock.lock()
        let rNumRaw = rhs.rawNumberRows
        let rNumDecEmpty = rhs.decodedNumberRows?.isEmpty == true
        let rSymRaw = rhs.rawSymbolRows
        let rSymDecEmpty = rhs.decodedSymbolRows?.isEmpty == true
        let rCustRaw = rhs.rawCustomLayers
        let rCustDecKeys = rhs.decodedCustomLayers.keys
        rhs.lock.unlock()

        // Fast O(1) raw equality check when neither side was mutated away from raw slices.
        // Only short-circuit on equality; differing formatting still falls back to semantic comparison.
        let numSame = (lNumRaw != nil && lNumRaw == rNumRaw)
            || (lNumRaw == nil && rNumRaw == nil && lNumDecEmpty && rNumDecEmpty)
        let symSame = (lSymRaw != nil && lSymRaw == rSymRaw)
            || (lSymRaw == nil && rSymRaw == nil && lSymDecEmpty && rSymDecEmpty)
        if numSame && symSame
            && lCustDecKeys.allSatisfy({ lCustRaw[$0] != nil })
            && rCustDecKeys.allSatisfy({ rCustRaw[$0] != nil })
            && lCustRaw == rCustRaw {
            return true
        }
        return lhs.getNumberRows() == rhs.getNumberRows()
            && lhs.getSymbolRows() == rhs.getSymbolRows()
            && lhs.getAllCustomRows() == rhs.getAllCustomRows()
    }
}

public struct KeyTaoIOSImeConfig: Codable, Equatable {
    public var keyboardHeightDp: CGFloat
    var hasCustomKeyboardHeight = false
    public var candidateBarHeightDp: CGFloat
    public var clipboardRowHeightDp: CGFloat
    public var clipboardDeleteHitWidthDp: CGFloat
    public var keyboardBottomInsetDp: CGFloat
    public var horizontalGapDp: CGFloat
    public var verticalGapDp: CGFloat
    public var outerInsetDp: CGFloat
    public var maxKeyHeightDp: CGFloat
    public var floating: KeyTaoFloatingKeyboardConfig
    public var hapticsEnabled: Bool
    public var hapticIntensity: Int
    public var enterKeyBehavior: String
    public var keyPreviewEnabled: Bool
    public var longPressDelayMs: Int
    public var keyboardHeightScale: Int
    public var deleteSpeed: String
    public var englishMode: String
    public var backspaceGestureMode: String
    public var toolbarActionOrder: [String]
    public var toolbarPinnedCount: Int
    public var keySoundEnabled: Bool
    public var keySoundVolume: Int
    public var keySoundProfile: String
    public var keySoundCustomStandard: String?
    public var keySoundCustomDelete: String?
    public var keySoundCustomSpace: String?
    public var keySoundCustomReturn: String?
    public var keyHintVisible: Bool
    public var mnemonicHintsEnabled: Bool
    public var flickKeysEnabled: Bool
    public var numberRowEnabled: Bool
    public var candidateFontScale: CGFloat
    public var doubleSpacePeriodEnabled: Bool
    public var embeddedComposition: Bool
    public var symbolAutoReturn: Bool
    public var phrases: [String]
    public var toolbarButtons: [KeyTaoToolbarButtonSpec]
    public var clipboardHistoryEnabled: Bool
    public var clipboardHistoryLimit: Int
    public var clipboardSuggestionEnabled: Bool
    public var clipboardSuggestionTimeoutSec: Int
    public var clipboardReturnAfterPaste: Bool
    public var clipboardHideSensitive: Bool
    public var swipeThresholdDp: CGFloat
    public var rows: [[KeyTaoKeySpec]]
    public var asciiRows: [[KeyTaoKeySpec]]
    private var lazyLayers: KeyTaoLazyLayerStorage

    public var numberRows: [[KeyTaoKeySpec]] {
        get { lazyLayers.getNumberRows() }
        set {
            if !isKnownUniquelyReferenced(&lazyLayers) {
                lazyLayers = lazyLayers.copy()
            }
            lazyLayers.setNumberRows(newValue)
        }
    }

    public var symbolRows: [[KeyTaoKeySpec]] {
        get { lazyLayers.getSymbolRows() }
        set {
            if !isKnownUniquelyReferenced(&lazyLayers) {
                lazyLayers = lazyLayers.copy()
            }
            lazyLayers.setSymbolRows(newValue)
        }
    }

    public var customRows: [String: [[KeyTaoKeySpec]]] {
        get { lazyLayers.getAllCustomRows() }
        set {
            if !isKnownUniquelyReferenced(&lazyLayers) {
                lazyLayers = lazyLayers.copy()
            }
            lazyLayers.setAllCustomRows(newValue)
        }
    }

    public var customLayerKeys: [String] {
        lazyLayers.customLayerKeys()
    }

    public func customLayerRows(_ id: String) -> [[KeyTaoKeySpec]]? {
        lazyLayers.customLayerRows(id)
    }

    public func releaseDecodedLazyLayers(keeping layer: KeyTaoKeyboardLayer? = nil) {
        lazyLayers.releaseDecodedLayers(keeping: layer)
    }
    public var id: String
    public var variantId: String?
    public var name: String
    public var builtIn: Bool
    public var adaptiveHeight: Bool
    public var hasMnemonics: Bool
    public var numberRow: String
    public var keyGroups: [String: KeyTaoKeyGroup]
    /// Top hint position: left (default), center or right.
    public var hintAlign: String
    /// Bottom hint position: left, center or right (default).
    public var bottomHintAlign: String

    public var effectiveKeyboardHeightDp: CGFloat {
        keyboardHeightDp * numberRowHeightFactor * keyboardHeightScaleFactor
    }

    private var numberRowHeightFactor: CGFloat {
        if numberRowEnabled, numberRow == "auto", !rows.isEmpty {
            return CGFloat(rows.count + 1) / CGFloat(rows.count)
        }
        return 1
    }

    public var keyboardHeightScaleFactor: CGFloat {
        CGFloat(keyboardHeightScale) / 100
    }

    /// Whether updating to `other` changes the keyboard layout so in-flight
    /// touches, previews, and alternate panels must be cleared.
    public func requiresTouchReset(for other: KeyTaoIOSImeConfig) -> Bool {
        keyboardHeightScale != other.keyboardHeightScale
            || id != other.id
            || variantId != other.variantId
            || numberRowEnabled != other.numberRowEnabled
            || numberRow != other.numberRow
            || rows != other.rows
            || asciiRows != other.asciiRows
            || lazyLayers != other.lazyLayers
    }

    private enum CodingKeys: String, CodingKey {
        case keyboardHeightDp
        case candidateBarHeightDp
        case clipboardRowHeightDp
        case clipboardDeleteHitWidthDp
        case keyboardBottomInsetDp
        case horizontalGapDp
        case verticalGapDp
        case outerInsetDp
        case maxKeyHeightDp
        case floating
        case haptics
        case hapticsEnabled
        case hapticIntensity
        case enterKeyBehavior
        case keyPreviewEnabled
        case longPressDelayMs
        case keyboardHeightScale
        case deleteSpeed
        case englishMode
        case backspaceGestureMode
        case toolbarActionOrder
        case toolbarPinnedCount
        case keySoundEnabled
        case keySoundVolume
        case keySoundProfile
        case keySoundCustomStandard
        case keySoundCustomDelete
        case keySoundCustomSpace
        case keySoundCustomReturn
        case keyHintVisible
        case mnemonicHintsEnabled
        case flickKeysEnabled
        case numberRowEnabled
        case candidateFontScale
        case doubleSpacePeriodEnabled
        case embeddedComposition
        case symbolAutoReturn
        case phrases
        case toolbarButtons
        case clipboardHistoryEnabled
        case clipboardHistoryLimit
        case clipboardSuggestionEnabled
        case clipboardSuggestionTimeoutSec
        case clipboardReturnAfterPaste
        case clipboardHideSensitive
        case swipeThresholdDp
        case rows
        case asciiRows
        case numberRows
        case symbolRows
        case layers
        case pages
        case keyboards
        case id
        case variantId
        case name
        case builtIn
        case adaptiveHeight
        case hasMnemonics
        case numberRow
        case keyGroups
        case hintAlign
        case bottomHintAlign
    }

    private enum HapticsCodingKeys: String, CodingKey {
        case enabled
        case intensity
    }

    public init(
        keyboardHeightDp: CGFloat,
        candidateBarHeightDp: CGFloat,
        clipboardRowHeightDp: CGFloat = 44,
        clipboardDeleteHitWidthDp: CGFloat = 44,
        keyboardBottomInsetDp: CGFloat,
        horizontalGapDp: CGFloat,
        verticalGapDp: CGFloat,
        outerInsetDp: CGFloat,
        maxKeyHeightDp: CGFloat,
        floating: KeyTaoFloatingKeyboardConfig = .init(),
        hapticsEnabled: Bool,
        hapticIntensity: Int,
        enterKeyBehavior: String = KeyTaoEnterKeyBehavior.system,
        keyPreviewEnabled: Bool = true,
        longPressDelayMs: Int = KeyTaoIMEInteractionTuning.longPressDelayDefaultMs,
        keyboardHeightScale: Int = 100,
        deleteSpeed: String = KeyTaoDeleteSpeed.standard.rawValue,
        englishMode: String = "schema",
        backspaceGestureMode: String = "immediate",
        toolbarActionOrder: [String] = [],
        toolbarPinnedCount: Int = 5,
        keySoundEnabled: Bool = false,
        keySoundVolume: Int = 100,
        keySoundProfile: String = "system",
        keySoundCustomStandard: String? = nil,
        keySoundCustomDelete: String? = nil,
        keySoundCustomSpace: String? = nil,
        keySoundCustomReturn: String? = nil,
        keyHintVisible: Bool = true,
        mnemonicHintsEnabled: Bool = false,
        flickKeysEnabled: Bool = true,
        numberRowEnabled: Bool = false,
        candidateFontScale: CGFloat = 1,
        doubleSpacePeriodEnabled: Bool = true,
        embeddedComposition: Bool = false,
        symbolAutoReturn: Bool = false,
        phrases: [String] = ["谢谢", "好的", "收到", "稍等", "我在路上"],
        toolbarButtons: [KeyTaoToolbarButtonSpec] = [],
        clipboardHistoryEnabled: Bool = true,
        clipboardHistoryLimit: Int = 50,
        clipboardSuggestionEnabled: Bool = true,
        clipboardSuggestionTimeoutSec: Int = 30,
        clipboardReturnAfterPaste: Bool = true,
        clipboardHideSensitive: Bool = true,
        swipeThresholdDp: CGFloat,
        rows: [[KeyTaoKeySpec]],
        asciiRows: [[KeyTaoKeySpec]] = [],
        numberRows: [[KeyTaoKeySpec]],
        symbolRows: [[KeyTaoKeySpec]],
        customRows: [String: [[KeyTaoKeySpec]]] = [:],
        id: String = "keytao.qwerty26",
        variantId: String? = nil,
        name: String = "标准 26 键",
        builtIn: Bool = false,
        adaptiveHeight: Bool? = nil,
        hasMnemonics: Bool = false,
        numberRow: String = "auto",
        keyGroups: [String: KeyTaoKeyGroup] = [:],
        hintAlign: String = "left",
        bottomHintAlign: String = "right"
    ) {
        self.keyboardHeightDp = keyboardHeightDp
        self.candidateBarHeightDp = candidateBarHeightDp
        self.clipboardRowHeightDp = Self.clamp(clipboardRowHeightDp, min: 44, max: 44)
        self.clipboardDeleteHitWidthDp = Self.clamp(clipboardDeleteHitWidthDp, min: 44, max: 44)
        self.keyboardBottomInsetDp = keyboardBottomInsetDp
        self.horizontalGapDp = Self.clamp(horizontalGapDp, min: 0, max: 24)
        self.verticalGapDp = Self.clamp(verticalGapDp, min: 0, max: 24)
        self.outerInsetDp = Self.clamp(outerInsetDp, min: 0, max: 32)
        self.maxKeyHeightDp = Self.clamp(maxKeyHeightDp, min: 36, max: 84)
        self.floating = floating
        self.hapticsEnabled = hapticsEnabled
        self.hapticIntensity = hapticIntensity
        self.enterKeyBehavior = KeyTaoEnterKeyBehavior.normalize(enterKeyBehavior)
        self.keyPreviewEnabled = keyPreviewEnabled
        self.longPressDelayMs = Self.clampInt(
            longPressDelayMs,
            min: KeyTaoIMEInteractionTuning.longPressDelayMinMs,
            max: KeyTaoIMEInteractionTuning.longPressDelayMaxMs
        )
        self.keyboardHeightScale = Self.normalizeKeyboardHeightScale(keyboardHeightScale)
        self.deleteSpeed = KeyTaoDeleteSpeed(setting: deleteSpeed).rawValue
        self.englishMode = Self.normalizeEnglishMode(englishMode)
        self.backspaceGestureMode = KeyTaoBackspaceGestureMode(setting: backspaceGestureMode).rawValue
        self.toolbarActionOrder = Self.normalizeToolbarActionOrder(toolbarActionOrder)
        self.toolbarPinnedCount = Self.clampInt(toolbarPinnedCount, min: 1, max: 12)
        self.keySoundEnabled = keySoundEnabled
        self.keySoundVolume = Self.clampInt(keySoundVolume, min: 0, max: 100)
        self.keySoundProfile = Self.normalizeKeySoundProfile(keySoundProfile)
        self.keySoundCustomStandard = KeyTaoIOSKeySoundPlayer.sanitizeFilename(keySoundCustomStandard)
        self.keySoundCustomDelete = KeyTaoIOSKeySoundPlayer.sanitizeFilename(keySoundCustomDelete)
        self.keySoundCustomSpace = KeyTaoIOSKeySoundPlayer.sanitizeFilename(keySoundCustomSpace)
        self.keySoundCustomReturn = KeyTaoIOSKeySoundPlayer.sanitizeFilename(keySoundCustomReturn)
        self.keyHintVisible = keyHintVisible
        self.mnemonicHintsEnabled = mnemonicHintsEnabled
        self.flickKeysEnabled = flickKeysEnabled
        self.numberRowEnabled = numberRowEnabled
        self.candidateFontScale = Self.clamp(candidateFontScale, min: 0.8, max: 1.4)
        self.doubleSpacePeriodEnabled = doubleSpacePeriodEnabled
        self.embeddedComposition = embeddedComposition
        self.symbolAutoReturn = symbolAutoReturn
        self.phrases = phrases
        self.toolbarButtons = Self.normalizeToolbarButtons(toolbarButtons)
        self.clipboardHistoryEnabled = clipboardHistoryEnabled
        self.clipboardHistoryLimit = Self.clampInt(clipboardHistoryLimit, min: 10, max: 200)
        self.clipboardSuggestionEnabled = clipboardSuggestionEnabled
        self.clipboardSuggestionTimeoutSec = Self.clampInt(clipboardSuggestionTimeoutSec, min: 5, max: 120)
        self.clipboardReturnAfterPaste = clipboardReturnAfterPaste
        self.clipboardHideSensitive = clipboardHideSensitive
        self.swipeThresholdDp = swipeThresholdDp
        self.rows = Self.normalizeRows(rows)
        self.asciiRows = Self.normalizeRows(asciiRows)
        self.lazyLayers = KeyTaoLazyLayerStorage(
            numberRows: Self.normalizeNumberRows(numberRows),
            symbolRows: Self.normalizeRows(symbolRows),
            customRows: Self.normalizeCustomRows(customRows)
        )
        self.id = id.isEmpty ? "keytao.qwerty26" : id
        let trimmedVariantId = variantId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.variantId = trimmedVariantId.isEmpty ? nil : trimmedVariantId
        self.name = name.isEmpty ? "标准 26 键" : name
        self.builtIn = builtIn
        self.adaptiveHeight = adaptiveHeight ?? builtIn
        self.hasMnemonics = hasMnemonics || self.rows.contains { row in row.contains { $0.mnemonic?.isNonEmpty == true } }
        self.numberRow = ["auto", "embedded", "hidden"].contains(numberRow) ? numberRow : "auto"
        self.keyGroups = keyGroups
        self.hintAlign = Self.normalizeHintAlign(hintAlign, fallback: "left")
        self.bottomHintAlign = Self.normalizeHintAlign(bottomHintAlign, fallback: "right")
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let preferences = try? KeyTaoKeyboardPreferences(from: decoder)
        let haptics = try? container.nestedContainer(keyedBy: HapticsCodingKeys.self, forKey: .haptics)
        self.keyboardHeightDp = Self.clamp(
            (try? container.decode(CGFloat.self, forKey: .keyboardHeightDp)) ?? Self.fallback.keyboardHeightDp,
            min: 160,
            max: 420
        )
        self.candidateBarHeightDp = Self.clamp(
            (try? container.decode(CGFloat.self, forKey: .candidateBarHeightDp)) ?? Self.fallback.candidateBarHeightDp,
            min: 36,
            max: 96
        )
        self.clipboardRowHeightDp = Self.clamp(
            (try? container.decode(CGFloat.self, forKey: .clipboardRowHeightDp)) ?? Self.fallback.clipboardRowHeightDp,
            min: 44,
            max: 44
        )
        self.clipboardDeleteHitWidthDp = Self.clamp(
            (try? container.decode(CGFloat.self, forKey: .clipboardDeleteHitWidthDp)) ?? Self.fallback.clipboardDeleteHitWidthDp,
            min: 44,
            max: 44
        )
        self.keyboardBottomInsetDp = Self.clamp(
            (try? container.decode(CGFloat.self, forKey: .keyboardBottomInsetDp)) ?? Self.fallback.keyboardBottomInsetDp,
            min: 0,
            max: 80
        )
        self.horizontalGapDp = Self.clamp(
            (try? container.decode(CGFloat.self, forKey: .horizontalGapDp)) ?? Self.fallback.horizontalGapDp,
            min: 0,
            max: 24
        )
        self.verticalGapDp = Self.clamp(
            (try? container.decode(CGFloat.self, forKey: .verticalGapDp)) ?? Self.fallback.verticalGapDp,
            min: 0,
            max: 24
        )
        self.outerInsetDp = Self.clamp(
            (try? container.decode(CGFloat.self, forKey: .outerInsetDp)) ?? Self.fallback.outerInsetDp,
            min: 0,
            max: 32
        )
        self.maxKeyHeightDp = Self.clamp(
            (try? container.decode(CGFloat.self, forKey: .maxKeyHeightDp)) ?? Self.fallback.maxKeyHeightDp,
            min: 36,
            max: 84
        )
        self.floating = (try? container.decode(KeyTaoFloatingKeyboardConfig.self, forKey: .floating))
            ?? Self.fallback.floating
        self.hapticsEnabled = (try? haptics?.decode(Bool.self, forKey: .enabled))
            ?? (try? container.decode(Bool.self, forKey: .hapticsEnabled))
            ?? Self.fallback.hapticsEnabled
        self.hapticIntensity = Self.clampInt(
            Self.chosenHapticIntensity(
                (try? haptics?.decode(Int.self, forKey: .intensity))
                    ?? (try? container.decode(Int.self, forKey: .hapticIntensity))
            ) ?? Self.fallback.hapticIntensity,
            min: 1,
            max: 100
        )
        self.enterKeyBehavior = KeyTaoEnterKeyBehavior.normalize(
            try? container.decode(String.self, forKey: .enterKeyBehavior)
        )
        self.keyPreviewEnabled = (try? container.decode(Bool.self, forKey: .keyPreviewEnabled))
            ?? Self.fallback.keyPreviewEnabled
        self.longPressDelayMs = Self.clampInt(
            (try? container.decode(Int.self, forKey: .longPressDelayMs)) ?? Self.fallback.longPressDelayMs,
            min: KeyTaoIMEInteractionTuning.longPressDelayMinMs,
            max: KeyTaoIMEInteractionTuning.longPressDelayMaxMs
        )
        self.keyboardHeightScale = Self.normalizeKeyboardHeightScale(
            (try? container.decode(Int.self, forKey: .keyboardHeightScale)) ?? Self.fallback.keyboardHeightScale
        )
        self.deleteSpeed = KeyTaoDeleteSpeed(
            setting: try? container.decode(String.self, forKey: .deleteSpeed)
        ).rawValue
        self.englishMode = Self.normalizeEnglishMode(
            (try? container.decode(String.self, forKey: .englishMode)) ?? Self.fallback.englishMode
        )
        self.backspaceGestureMode = KeyTaoBackspaceGestureMode(
            setting: try? container.decode(String.self, forKey: .backspaceGestureMode)
        ).rawValue
        self.toolbarActionOrder = Self.normalizeToolbarActionOrder(
            (try? container.decode([String].self, forKey: .toolbarActionOrder)) ?? []
        )
        self.toolbarPinnedCount = Self.clampInt(
            (try? container.decode(Int.self, forKey: .toolbarPinnedCount)) ?? Self.fallback.toolbarPinnedCount,
            min: 1,
            max: 12
        )
        self.keySoundEnabled = (try? container.decode(Bool.self, forKey: .keySoundEnabled))
            ?? Self.fallback.keySoundEnabled
        self.keySoundVolume = Self.clampInt(
            (try? container.decode(Int.self, forKey: .keySoundVolume)) ?? Self.fallback.keySoundVolume,
            min: 0,
            max: 100
        )
        self.keySoundProfile = Self.normalizeKeySoundProfile(
            try? container.decode(String.self, forKey: .keySoundProfile)
        )
        self.keySoundCustomStandard = KeyTaoIOSKeySoundPlayer.sanitizeFilename(
            try? container.decode(String.self, forKey: .keySoundCustomStandard)
        )
        self.keySoundCustomDelete = KeyTaoIOSKeySoundPlayer.sanitizeFilename(
            try? container.decode(String.self, forKey: .keySoundCustomDelete)
        )
        self.keySoundCustomSpace = KeyTaoIOSKeySoundPlayer.sanitizeFilename(
            try? container.decode(String.self, forKey: .keySoundCustomSpace)
        )
        self.keySoundCustomReturn = KeyTaoIOSKeySoundPlayer.sanitizeFilename(
            try? container.decode(String.self, forKey: .keySoundCustomReturn)
        )
        self.keyHintVisible = (try? container.decode(Bool.self, forKey: .keyHintVisible))
            ?? Self.fallback.keyHintVisible
        self.mnemonicHintsEnabled = (try? container.decode(Bool.self, forKey: .mnemonicHintsEnabled))
            ?? Self.fallback.mnemonicHintsEnabled
        self.flickKeysEnabled = (try? container.decode(Bool.self, forKey: .flickKeysEnabled))
            ?? Self.fallback.flickKeysEnabled
        self.numberRowEnabled = (try? container.decode(Bool.self, forKey: .numberRowEnabled))
            ?? Self.fallback.numberRowEnabled
        self.candidateFontScale = Self.clamp(
            (try? container.decode(CGFloat.self, forKey: .candidateFontScale)) ?? Self.fallback.candidateFontScale,
            min: 0.8,
            max: 1.4
        )
        self.doubleSpacePeriodEnabled = (try? container.decode(Bool.self, forKey: .doubleSpacePeriodEnabled))
            ?? Self.fallback.doubleSpacePeriodEnabled
        self.embeddedComposition = preferences?.embeddedComposition ?? Self.fallback.embeddedComposition
        self.symbolAutoReturn = (try? container.decode(Bool.self, forKey: .symbolAutoReturn))
            ?? Self.fallback.symbolAutoReturn
        self.phrases = (try? container.decode(KeyTaoLossyArray<String>.self, forKey: .phrases))?.nonAllInvalidElements
            ?? Self.fallback.phrases
        self.toolbarButtons = Self.normalizeToolbarButtons(
            (try? container.decode([KeyTaoToolbarButtonSpec].self, forKey: .toolbarButtons)) ?? []
        )
        self.clipboardHistoryEnabled = preferences?.clipboardHistoryEnabled ?? Self.fallback.clipboardHistoryEnabled
        self.clipboardHistoryLimit = preferences?.clipboardHistoryLimit ?? Self.fallback.clipboardHistoryLimit
        self.clipboardSuggestionEnabled = preferences?.clipboardSuggestionEnabled ?? Self.fallback.clipboardSuggestionEnabled
        self.clipboardSuggestionTimeoutSec = preferences?.clipboardSuggestionTimeoutSec ?? Self.fallback.clipboardSuggestionTimeoutSec
        self.clipboardReturnAfterPaste = preferences?.clipboardReturnAfterPaste ?? Self.fallback.clipboardReturnAfterPaste
        self.clipboardHideSensitive = preferences?.clipboardHideSensitive ?? Self.fallback.clipboardHideSensitive
        self.swipeThresholdDp = Self.clamp(
            (try? container.decode(CGFloat.self, forKey: .swipeThresholdDp)) ?? Self.fallback.swipeThresholdDp,
            min: 12,
            max: 96
        )
        self.rows = Self.normalizeRows(
            (try? container.decode(KeyTaoLossyKeyMatrix.self, forKey: .rows))?.rows ?? Self.fallback.rows
        )
        let decodedAsciiRows = Self.normalizeRows(
            (try? container.decode(KeyTaoLossyKeyMatrix.self, forKey: .asciiRows))?.rows ?? []
        )
        self.asciiRows = decodedAsciiRows.isEmpty ? self.rows : decodedAsciiRows
        self.lazyLayers = KeyTaoLazyLayerStorage(
            numberRows: Self.normalizeNumberRows(
                (try? container.decode(KeyTaoLossyKeyMatrix.self, forKey: .numberRows))?.rows ?? Self.fallback.numberRows
            ),
            symbolRows: Self.normalizeRows(
                (try? container.decode(KeyTaoLossyKeyMatrix.self, forKey: .symbolRows))?.rows ?? Self.fallback.symbolRows
            ),
            customRows: Self.normalizeCustomRows(
                Self.decodeLayerRows(from: container, forKey: .layers)
                    ?? Self.decodeLayerRows(from: container, forKey: .pages)
                    ?? Self.decodeLayerRows(from: container, forKey: .keyboards)
                    ?? Self.fallback.customRows
            )
        )
        let decodedId = (try? container.decode(String.self, forKey: .id)) ?? ""
        self.id = decodedId.isEmpty ? "keytao.qwerty26" : decodedId
        let decodedVariantId = (try? container.decodeIfPresent(String.self, forKey: .variantId))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.variantId = decodedVariantId.isEmpty ? nil : decodedVariantId
        let decodedName = (try? container.decode(String.self, forKey: .name)) ?? ""
        self.name = decodedName.isEmpty ? "标准 26 键" : decodedName
        let decodedBuiltIn = (try? container.decode(Bool.self, forKey: .builtIn)) ?? false
        self.builtIn = decodedBuiltIn
        self.adaptiveHeight = (try? container.decode(Bool.self, forKey: .adaptiveHeight)) ?? decodedBuiltIn
        let decodedHasMnemonics = (try? container.decode(Bool.self, forKey: .hasMnemonics)) ?? false
        self.hasMnemonics = decodedHasMnemonics
            || self.rows.contains { row in row.contains { $0.mnemonic?.isNonEmpty == true } }
        let decodedNumberRow = (try? container.decode(String.self, forKey: .numberRow)) ?? "auto"
        self.numberRow = ["auto", "embedded", "hidden"].contains(decodedNumberRow) ? decodedNumberRow : "auto"
        self.keyGroups = (try? container.decode(KeyTaoLossyKeyGroups.self, forKey: .keyGroups))?.groups ?? [:]
        self.hintAlign = Self.normalizeHintAlign(try? container.decode(String.self, forKey: .hintAlign), fallback: "left")
        self.bottomHintAlign = Self.normalizeHintAlign(
            try? container.decode(String.self, forKey: .bottomHintAlign),
            fallback: "right"
        )
    }

    // theme.yaml no longer carries the mobile layout; keyboard.yaml resolved
    // through keytao_resolve_keyboard_json is the only layout source.
    public static func load(
        resolvedKeyboardJson: String? = nil,
        userConfigURL: URL?
    ) -> KeyTaoIOSImeConfig {
        let base: KeyTaoIOSImeConfig
        if let keyboardConfig = decodeKeyboard(json: resolvedKeyboardJson) {
            base = keyboardConfig
        } else if let userConfigURL, let config = decode(url: userConfigURL) {
            base = config
        } else {
            var bundled: KeyTaoIOSImeConfig?
            for url in [bundledConfigURL()].compactMap({ $0 }) {
                if let config = decode(url: url) {
                    bundled = config
                    break
                }
            }
            base = bundled ?? fallback
        }
        return applyRuntimeSettings(base, url: userConfigURL) ?? base
    }

    static func loadIfAvailable(
        resolvedKeyboardJson: String?,
        userConfigURL: URL?
    ) -> KeyTaoIOSImeConfig? {
        guard let base = decodeKeyboard(json: resolvedKeyboardJson) else { return nil }
        return applyRuntimeSettings(base, url: userConfigURL)
    }

    public func rows(for layer: KeyTaoKeyboardLayer, english: Bool = false) -> [[KeyTaoKeySpec]] {
        if layer == .letters {
            if english { return asciiRows.isEmpty ? rows : asciiRows }
            return rows
        }
        if layer == .numbers {
            return lazyLayers.getNumberRows()
        }
        if layer == .symbols {
            return lazyLayers.getSymbolRows()
        }
        return lazyLayers.customLayerRows(layer.id) ?? rows
    }

    public func hasLayer(_ layer: KeyTaoKeyboardLayer) -> Bool {
        layer == .letters || layer == .numbers || layer == .symbols || lazyLayers.hasCustomLayer(layer.id)
    }

    public func normalizedLayer(_ value: String?) -> KeyTaoKeyboardLayer {
        let target: String?
        switch value {
        case "symbols:last": target = "symbols"
        case "emoji:last": target = "symbols_emoji_face"
        default: target = value
        }
        let layer = KeyTaoKeyboardLayer(target?.isEmpty == false ? target! : KeyTaoKeyboardLayer.letters.id)
        return hasLayer(layer) ? layer : .letters
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(keyboardHeightDp, forKey: .keyboardHeightDp)
        try container.encode(candidateBarHeightDp, forKey: .candidateBarHeightDp)
        try container.encode(clipboardRowHeightDp, forKey: .clipboardRowHeightDp)
        try container.encode(clipboardDeleteHitWidthDp, forKey: .clipboardDeleteHitWidthDp)
        try container.encode(keyboardBottomInsetDp, forKey: .keyboardBottomInsetDp)
        try container.encode(horizontalGapDp, forKey: .horizontalGapDp)
        try container.encode(verticalGapDp, forKey: .verticalGapDp)
        try container.encode(outerInsetDp, forKey: .outerInsetDp)
        try container.encode(maxKeyHeightDp, forKey: .maxKeyHeightDp)
        try container.encode(floating, forKey: .floating)
        var haptics = container.nestedContainer(keyedBy: HapticsCodingKeys.self, forKey: .haptics)
        try haptics.encode(hapticsEnabled, forKey: .enabled)
        try haptics.encode(hapticIntensity, forKey: .intensity)
        try container.encode(enterKeyBehavior, forKey: .enterKeyBehavior)
        try container.encode(keyPreviewEnabled, forKey: .keyPreviewEnabled)
        try container.encode(longPressDelayMs, forKey: .longPressDelayMs)
        try container.encode(keyboardHeightScale, forKey: .keyboardHeightScale)
        try container.encode(deleteSpeed, forKey: .deleteSpeed)
        try container.encode(englishMode, forKey: .englishMode)
        try container.encode(backspaceGestureMode, forKey: .backspaceGestureMode)
        try container.encode(toolbarActionOrder, forKey: .toolbarActionOrder)
        try container.encode(toolbarPinnedCount, forKey: .toolbarPinnedCount)
        try container.encode(keySoundEnabled, forKey: .keySoundEnabled)
        try container.encode(keySoundVolume, forKey: .keySoundVolume)
        try container.encode(keySoundProfile, forKey: .keySoundProfile)
        try container.encodeIfPresent(keySoundCustomStandard, forKey: .keySoundCustomStandard)
        try container.encodeIfPresent(keySoundCustomDelete, forKey: .keySoundCustomDelete)
        try container.encodeIfPresent(keySoundCustomSpace, forKey: .keySoundCustomSpace)
        try container.encodeIfPresent(keySoundCustomReturn, forKey: .keySoundCustomReturn)
        try container.encode(keyHintVisible, forKey: .keyHintVisible)
        try container.encode(mnemonicHintsEnabled, forKey: .mnemonicHintsEnabled)
        try container.encode(flickKeysEnabled, forKey: .flickKeysEnabled)
        try container.encode(numberRowEnabled, forKey: .numberRowEnabled)
        try container.encode(candidateFontScale, forKey: .candidateFontScale)
        try container.encode(doubleSpacePeriodEnabled, forKey: .doubleSpacePeriodEnabled)
        try container.encode(embeddedComposition, forKey: .embeddedComposition)
        try container.encode(symbolAutoReturn, forKey: .symbolAutoReturn)
        try container.encode(phrases, forKey: .phrases)
        if !toolbarButtons.isEmpty {
            try container.encode(toolbarButtons, forKey: .toolbarButtons)
        }
        try container.encode(clipboardHistoryEnabled, forKey: .clipboardHistoryEnabled)
        try container.encode(clipboardHistoryLimit, forKey: .clipboardHistoryLimit)
        try container.encode(clipboardSuggestionEnabled, forKey: .clipboardSuggestionEnabled)
        try container.encode(clipboardSuggestionTimeoutSec, forKey: .clipboardSuggestionTimeoutSec)
        try container.encode(clipboardReturnAfterPaste, forKey: .clipboardReturnAfterPaste)
        try container.encode(clipboardHideSensitive, forKey: .clipboardHideSensitive)
        try container.encode(swipeThresholdDp, forKey: .swipeThresholdDp)
        try container.encode(rows, forKey: .rows)
        try container.encode(asciiRows, forKey: .asciiRows)
        try container.encode(numberRows, forKey: .numberRows)
        try container.encode(symbolRows, forKey: .symbolRows)
        if !customRows.isEmpty {
            try container.encode(customRows, forKey: .layers)
        }
        try container.encode(id, forKey: .id)
        try container.encodeIfPresent(variantId, forKey: .variantId)
        try container.encode(name, forKey: .name)
        try container.encode(builtIn, forKey: .builtIn)
        try container.encode(adaptiveHeight, forKey: .adaptiveHeight)
        try container.encode(hasMnemonics, forKey: .hasMnemonics)
        try container.encode(numberRow, forKey: .numberRow)
        if !keyGroups.isEmpty {
            try container.encode(keyGroups, forKey: .keyGroups)
        }
        try container.encode(hintAlign, forKey: .hintAlign)
        try container.encode(bottomHintAlign, forKey: .bottomHintAlign)
    }

    /// Strings, not an enum: an unknown value must fall back instead of failing the whole decode.
    static func normalizeHintAlign(_ value: String?, fallback: String) -> String {
        guard let value, ["left", "center", "right"].contains(value) else { return fallback }
        return value
    }

    private static func decode(url: URL) -> KeyTaoIOSImeConfig? {
        guard let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? JSONDecoder().decode(KeyTaoIOSImeConfig.self, from: data)
    }

    struct DecodedKeyboardProblem {
        let id: String
        let code: String
        let message: String
    }

    static var disableRawLayerExtractorForTesting = false

    static func decodeKeyboardWithProblem(json: String?) -> (config: KeyTaoIOSImeConfig?, problem: DecodedKeyboardProblem?) {
        guard let json, let data = json.data(using: .utf8) else {
            return (nil, nil)
        }
        let extracted = Self.disableRawLayerExtractorForTesting ? nil : KeyTaoRawJsonLayerExtractor.extract(from: data)
        let headerData = extracted?.strippedHeader ?? data
        KeyTaoDecodeCounters.keyboardHeaderDecodes += 1
        guard let keyboard = try? JSONDecoder().decode(KeyTaoThemeKeyboard.self, from: headerData) else {
            return (nil, nil)
        }
        let problem: DecodedKeyboardProblem? = keyboard.problem.map {
            DecodedKeyboardProblem(
                id: keyboard.id ?? "unknown",
                code: $0.code ?? "unknown",
                message: $0.message ?? "unknown"
            )
        }
        guard let decodedRows = keyboard.rows, !decodedRows.isEmpty else {
            return (nil, problem)
        }
        let preferences = keyboard.preferences
        let builtIn = keyboard.builtIn ?? false
        let lazyStorage: KeyTaoLazyLayerStorage
        if let extracted {
            lazyStorage = KeyTaoLazyLayerStorage(
                rawNumberRows: extracted.rawNumberRows,
                rawSymbolRows: extracted.rawSymbolRows,
                rawCustomLayers: extracted.rawCustomLayers
            )
        } else {
            lazyStorage = KeyTaoLazyLayerStorage(
                numberRows: Self.normalizeNumberRows(keyboard.numberRows ?? []),
                symbolRows: Self.normalizeRows(keyboard.symbolRows ?? []),
                customRows: Self.normalizeCustomRows(keyboard.layerRows ?? [:])
            )
        }
        // When a resolved layout is present, use it completely: never pull layers from the bundle.
        var config = KeyTaoIOSImeConfig(
            keyboardHeightDp: keyboard.height ?? Self.fallback.keyboardHeightDp,
            candidateBarHeightDp: keyboard.candidateBarHeight ?? Self.fallback.candidateBarHeightDp,
            clipboardRowHeightDp: keyboard.clipboardRowHeight ?? Self.fallback.clipboardRowHeightDp,
            clipboardDeleteHitWidthDp: keyboard.clipboardDeleteHitWidth ?? Self.fallback.clipboardDeleteHitWidthDp,
            keyboardBottomInsetDp: keyboard.bottomInset ?? Self.fallback.keyboardBottomInsetDp,
            horizontalGapDp: keyboard.horizontalGap ?? Self.fallback.horizontalGapDp,
            verticalGapDp: keyboard.verticalGap ?? Self.fallback.verticalGapDp,
            outerInsetDp: keyboard.outerInset ?? Self.fallback.outerInsetDp,
            maxKeyHeightDp: keyboard.maxKeyHeight ?? Self.fallback.maxKeyHeightDp,
            floating: keyboard.floating ?? Self.fallback.floating,
            hapticsEnabled: Self.fallback.hapticsEnabled,
            hapticIntensity: Self.fallback.hapticIntensity,
            enterKeyBehavior: Self.fallback.enterKeyBehavior,
            keyPreviewEnabled: Self.fallback.keyPreviewEnabled,
            longPressDelayMs: Self.fallback.longPressDelayMs,
            keyboardHeightScale: Self.fallback.keyboardHeightScale,
            deleteSpeed: Self.fallback.deleteSpeed,
            keySoundEnabled: Self.fallback.keySoundEnabled,
            keySoundVolume: Self.fallback.keySoundVolume,
            keyHintVisible: Self.fallback.keyHintVisible,
            mnemonicHintsEnabled: Self.fallback.mnemonicHintsEnabled,
            flickKeysEnabled: Self.fallback.flickKeysEnabled,
            numberRowEnabled: Self.fallback.numberRowEnabled,
            candidateFontScale: Self.fallback.candidateFontScale,
            doubleSpacePeriodEnabled: Self.fallback.doubleSpacePeriodEnabled,
            embeddedComposition: Self.fallback.embeddedComposition,
            symbolAutoReturn: preferences?.symbolAutoReturn ?? Self.fallback.symbolAutoReturn,
            phrases: preferences?.phrases ?? Self.fallback.phrases,
            toolbarButtons: keyboard.toolbarButtons ?? [],
            clipboardHistoryEnabled: preferences?.clipboardHistoryEnabled ?? Self.fallback.clipboardHistoryEnabled,
            clipboardHistoryLimit: preferences?.clipboardHistoryLimit ?? Self.fallback.clipboardHistoryLimit,
            clipboardSuggestionEnabled: preferences?.clipboardSuggestionEnabled ?? Self.fallback.clipboardSuggestionEnabled,
            clipboardSuggestionTimeoutSec: preferences?.clipboardSuggestionTimeoutSec ?? Self.fallback.clipboardSuggestionTimeoutSec,
            clipboardReturnAfterPaste: preferences?.clipboardReturnAfterPaste ?? Self.fallback.clipboardReturnAfterPaste,
            clipboardHideSensitive: preferences?.clipboardHideSensitive ?? Self.fallback.clipboardHideSensitive,
            swipeThresholdDp: Self.fallback.swipeThresholdDp,
            rows: decodedRows,
            asciiRows: (keyboard.asciiRows?.isEmpty == false) ? keyboard.asciiRows! : decodedRows,
            numberRows: [],
            symbolRows: [],
            customRows: [:],
            id: keyboard.id ?? Self.fallback.id,
            variantId: keyboard.variantId,
            name: keyboard.name ?? Self.fallback.name,
            builtIn: builtIn,
            adaptiveHeight: keyboard.adaptiveHeight ?? builtIn,
            hasMnemonics: keyboard.hasMnemonics ?? false,
            numberRow: keyboard.numberRow ?? "auto",
            keyGroups: keyboard.keyGroups ?? [:],
            hintAlign: keyboard.hintAlign ?? "left",
            bottomHintAlign: keyboard.bottomHintAlign ?? "right"
        )
        config.lazyLayers = lazyStorage
        return (config, problem)
    }

    private static func decodeKeyboard(json: String?) -> KeyTaoIOSImeConfig? {
        decodeKeyboardWithProblem(json: json).config
    }

    static func loadIfAvailableWithProblem(
        resolvedKeyboardJson: String?,
        userConfigURL: URL?
    ) -> (config: KeyTaoIOSImeConfig?, problem: DecodedKeyboardProblem?) {
        let decoded = decodeKeyboardWithProblem(json: resolvedKeyboardJson)
        guard let base = decoded.config else { return (nil, decoded.problem) }
        return (applyRuntimeSettings(base, url: userConfigURL), decoded.problem)
    }

    private static func bundledConfigURL() -> URL? {
        KeyTaoIOSBundle.url(forResource: "keytao_ios_ime", withExtension: "json")
    }

    public func scaledForFloating(
        _ profile: KeyTaoFloatingKeyboardProfile,
        heightScale: CGFloat? = nil
    ) -> KeyTaoIOSImeConfig {
        guard profile.enabled, profile.scale < 0.999 else {
            return self
        }
        let scale = profile.scale
        let verticalScale = heightScale ?? scale
        var next = self
        next.keyboardHeightDp = Swift.max(120, keyboardHeightDp * verticalScale)
        next.candidateBarHeightDp = Swift.max(32, candidateBarHeightDp * verticalScale)
        next.keyboardBottomInsetDp *= verticalScale
        next.horizontalGapDp *= scale
        next.verticalGapDp *= verticalScale
        next.outerInsetDp *= scale
        next.maxKeyHeightDp = Swift.max(30, maxKeyHeightDp * verticalScale)
        next.swipeThresholdDp = Swift.max(12, swipeThresholdDp * verticalScale)
        return next
    }

    func fittedToDefaultHeight(screenHeight: CGFloat, wide: Bool) -> KeyTaoIOSImeConfig {
        guard screenHeight > 0, !hasCustomKeyboardHeight, adaptiveHeight else { return self }
        let rowCount = max(rows.count, asciiRows.count) + (numberRowEnabled && numberRow == "auto" ? 1 : 0)
        let heights = KeyTaoIOSKeyboardSizing.defaultHeights(
            screenHeight: screenHeight,
            wide: wide,
            candidateBarHeight: candidateBarHeightDp,
            rowCount: rowCount,
            verticalGap: verticalGapDp,
            bottomInset: keyboardBottomInsetDp
        )
        var next = self
        next.keyboardHeightDp = max(160, heights.keyboard / numberRowHeightFactor)
        next.verticalGapDp = heights.verticalGap
        return next
    }

    func fittedToCompactLandscape(screenHeight: CGFloat) -> KeyTaoIOSImeConfig {
        var customRowCount = 0
        for key in customLayerKeys where key != "symbols" && !key.hasPrefix("symbols_") {
            if let layerRows = customLayerRows(key) {
                customRowCount = max(customRowCount, layerRows.count)
            }
        }
        let heights = KeyTaoIOSKeyboardSizing.compactLandscapeHeights(
            screenHeight: screenHeight,
            keyboardHeight: effectiveKeyboardHeightDp,
            candidateBarHeight: candidateBarHeightDp,
            rowCount: max(
                max(rows.count, asciiRows.count) + (numberRowEnabled && numberRow != "hidden" ? 1 : 0),
                numberRows.count,
                customRowCount
            ),
            verticalGap: verticalGapDp
        )
        let scale = heights.keyboard / effectiveKeyboardHeightDp
        var next = self
        next.keyboardHeightDp *= scale
        next.candidateBarHeightDp = heights.candidateBar
        next.keyboardBottomInsetDp *= scale
        next.verticalGapDp = heights.verticalGap
        next.maxKeyHeightDp = max(
            KeyTaoIOSKeyboardSizing.minimumLandscapeKeyHeight / keyboardHeightScaleFactor,
            maxKeyHeightDp * scale
        )
        return next
    }

    /// The App, the cloud and older versions store 42, the old default, for a strength nobody chose.
    /// It means the default of this platform, so the slider stores its neighbour.
    static let unchosenHapticIntensity = 42

    private static func chosenHapticIntensity(_ stored: Int?) -> Int? {
        stored == unchosenHapticIntensity ? nil : stored
    }

    private static func applyRuntimeSettings(
        _ config: KeyTaoIOSImeConfig,
        url: URL?
    ) -> KeyTaoIOSImeConfig? {
        guard let url else { return config }
        // A missing file means defaults; only an unreadable existing file is unknown.
        guard FileManager.default.fileExists(atPath: url.path) else { return config }
        guard let data = try? Data(contentsOf: url) else { return nil }
        KeyTaoDecodeCounters.runtimeConfigDecodes += 1
        guard let runtime = try? JSONDecoder().decode(KeyTaoIOSRuntimeSettings.self, from: data) else {
            return config
        }
        let preferences = runtime.preferences
        var next = config
        next.hapticsEnabled = runtime.haptics?.enabled ?? runtime.hapticsEnabled ?? next.hapticsEnabled
        next.hapticIntensity = Self.clampInt(
            Self.chosenHapticIntensity(runtime.haptics?.intensity ?? runtime.hapticIntensity) ?? next.hapticIntensity,
            min: 1,
            max: 100
        )
        if let enterKeyBehavior = runtime.enterKeyBehavior {
            next.enterKeyBehavior = KeyTaoEnterKeyBehavior.normalize(enterKeyBehavior)
        }
        if let keyPreviewEnabled = runtime.keyPreviewEnabled {
            next.keyPreviewEnabled = keyPreviewEnabled
        }
        if let longPressDelayMs = runtime.longPressDelayMs {
            next.longPressDelayMs = Self.clampInt(
                longPressDelayMs,
                min: KeyTaoIMEInteractionTuning.longPressDelayMinMs,
                max: KeyTaoIMEInteractionTuning.longPressDelayMaxMs
            )
        }
        if let keyboardHeightScale = runtime.keyboardHeightScale {
            next.keyboardHeightScale = Self.normalizeKeyboardHeightScale(keyboardHeightScale)
        }
        if let deleteSpeed = runtime.deleteSpeed {
            next.deleteSpeed = KeyTaoDeleteSpeed(setting: deleteSpeed).rawValue
        }
        if let englishMode = runtime.englishMode {
            next.englishMode = Self.normalizeEnglishMode(englishMode)
        }
        if let backspaceGestureMode = runtime.backspaceGestureMode {
            next.backspaceGestureMode = KeyTaoBackspaceGestureMode(setting: backspaceGestureMode).rawValue
        }
        if let toolbarActionOrder = runtime.toolbarActionOrder {
            next.toolbarActionOrder = Self.normalizeToolbarActionOrder(toolbarActionOrder)
        }
        if let toolbarButtons = runtime.toolbarButtons {
            next.toolbarButtons = Self.normalizeToolbarButtons(toolbarButtons)
        }
        if let toolbarPinnedCount = runtime.toolbarPinnedCount {
            next.toolbarPinnedCount = Self.clampInt(toolbarPinnedCount, min: 1, max: 12)
        }
        // Older versions stored the standard height with every other setting: it is no wish of the user.
        if let keyboardHeightDp = runtime.keyboardHeightDp, keyboardHeightDp != Self.fallback.keyboardHeightDp {
            next.keyboardHeightDp = Self.clamp(keyboardHeightDp, min: 160, max: 420)
            next.hasCustomKeyboardHeight = next.keyboardHeightDp != config.keyboardHeightDp
        }
        if let candidateBarHeightDp = runtime.candidateBarHeightDp {
            next.candidateBarHeightDp = Self.clamp(candidateBarHeightDp, min: 36, max: 96)
        }
        if let swipeThresholdDp = runtime.swipeThresholdDp {
            next.swipeThresholdDp = Self.clamp(swipeThresholdDp, min: 12, max: 96)
        }
        if let keySoundEnabled = runtime.keySoundEnabled {
            next.keySoundEnabled = keySoundEnabled
        }
        if let keySoundVolume = runtime.keySoundVolume {
            next.keySoundVolume = Self.clampInt(keySoundVolume, min: 0, max: 100)
        }
        if let keySoundProfile = runtime.keySoundProfile {
            next.keySoundProfile = Self.normalizeKeySoundProfile(keySoundProfile)
        }
        if let customStandard = runtime.keySoundCustomStandard {
            next.keySoundCustomStandard = KeyTaoIOSKeySoundPlayer.sanitizeFilename(customStandard)
        }
        if let customDelete = runtime.keySoundCustomDelete {
            next.keySoundCustomDelete = KeyTaoIOSKeySoundPlayer.sanitizeFilename(customDelete)
        }
        if let customSpace = runtime.keySoundCustomSpace {
            next.keySoundCustomSpace = KeyTaoIOSKeySoundPlayer.sanitizeFilename(customSpace)
        }
        if let customReturn = runtime.keySoundCustomReturn {
            next.keySoundCustomReturn = KeyTaoIOSKeySoundPlayer.sanitizeFilename(customReturn)
        }
        if let keyHintVisible = runtime.keyHintVisible {
            next.keyHintVisible = keyHintVisible
        }
        if let mnemonicHintsEnabled = runtime.mnemonicHintsEnabled {
            next.mnemonicHintsEnabled = mnemonicHintsEnabled
        }
        if let flickKeysEnabled = runtime.flickKeysEnabled {
            next.flickKeysEnabled = flickKeysEnabled
        }
        if let numberRowEnabled = runtime.numberRowEnabled {
            next.numberRowEnabled = numberRowEnabled
        }
        if let candidateFontScale = runtime.candidateFontScale {
            next.candidateFontScale = Self.clamp(candidateFontScale, min: 0.8, max: 1.4)
        }
        if let doubleSpacePeriodEnabled = runtime.doubleSpacePeriodEnabled {
            next.doubleSpacePeriodEnabled = doubleSpacePeriodEnabled
        }
        if let embeddedComposition = preferences?.embeddedComposition {
            next.embeddedComposition = embeddedComposition
        }
        if let symbolAutoReturn = preferences?.symbolAutoReturn {
            next.symbolAutoReturn = symbolAutoReturn
        }
        if let phrases = preferences?.phrases {
            next.phrases = phrases
        }
        if let enabled = preferences?.clipboardHistoryEnabled { next.clipboardHistoryEnabled = enabled }
        if let limit = preferences?.clipboardHistoryLimit { next.clipboardHistoryLimit = limit }
        if let enabled = preferences?.clipboardSuggestionEnabled { next.clipboardSuggestionEnabled = enabled }
        if let timeout = preferences?.clipboardSuggestionTimeoutSec { next.clipboardSuggestionTimeoutSec = timeout }
        if let enabled = preferences?.clipboardReturnAfterPaste { next.clipboardReturnAfterPaste = enabled }
        if let enabled = preferences?.clipboardHideSensitive { next.clipboardHideSensitive = enabled }
        if let floating = runtime.floating {
            next.floating.marginDp = Self.clamp(
                floating.margin ?? floating.marginDp ?? next.floating.marginDp,
                min: 0,
                max: 24
            )
            if let portrait = floating.portrait {
                next.floating.portrait = portrait.applying(
                    to: next.floating.portrait,
                    orientation: .portrait
                )
            }
            if let landscape = floating.landscape {
                next.floating.landscape = landscape.applying(
                    to: next.floating.landscape,
                    orientation: .landscape
                )
            }
        }
        return next
    }

    fileprivate static func normalizeNumberRows(_ rows: [[KeyTaoKeySpec]]) -> [[KeyTaoKeySpec]] {
        normalizeRows(rows).map { row in
            row.map { key in
                let uneditedValue = key.value == nil || key.value == "" || key.value == "#+="
                let uneditedAction = key.action == nil || (
                    key.action?.type == KeyTaoCommandType.input &&
                    (key.action?.value == nil || key.action?.value == "" || key.action?.value == "#+=")
                )
                guard key.label == "#+=", uneditedValue, uneditedAction else {
                    return key
                }
                var next = key
                next.value = nil
                next.action = KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: "symbols:last", fallbackValue: nil)
                return next
            }
        }
    }

    fileprivate static func normalizeRows(_ rows: [[KeyTaoKeySpec]]) -> [[KeyTaoKeySpec]] {
        rows.enumerated().map { index, row in
            row.map { source in
                var key = source
                key.row = index
                key.gapLeft = KeyTaoIOSKeyboardSizing.sanitizedKeyGap(key.gapLeft)
                key.gapRight = KeyTaoIOSKeyboardSizing.sanitizedKeyGap(key.gapRight)
                guard key.action == nil && (key.value == nil || key.value == key.label) else {
                    return key
                }
                switch key.label {
                case "，":
                    return key.withAsciiVariant(label: ",", value: ",")
                case "。":
                    return key.withAsciiVariant(label: ".", value: ".")
                default:
                    return key
                }
            }
        }
    }

    private static func normalizeCustomRows(_ rows: [String: [[KeyTaoKeySpec]]]) -> [String: [[KeyTaoKeySpec]]] {
        rows.sorted { $0.key < $1.key }.reduce(into: [:]) { result, entry in
            let name = entry.key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty,
                  name != KeyTaoKeyboardLayer.letters.id,
                  name != KeyTaoKeyboardLayer.numbers.id,
                  name != KeyTaoKeyboardLayer.symbols.id else {
                return
            }
            let normalized = normalizeRows(entry.value)
            if !normalized.isEmpty {
                result[name] = normalized
            }
        }
    }

    private static func decodeLayerRows(
        from container: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys
    ) -> [String: [[KeyTaoKeySpec]]]? {
        guard let decoded = try? container.decode(KeyTaoLossyLayerMap.self, forKey: key) else {
            return nil
        }
        return decoded.layers
    }

    private static func clamp(_ value: CGFloat, min minimum: CGFloat, max maximum: CGFloat) -> CGFloat {
        Swift.min(Swift.max(value, minimum), maximum)
    }

    private static func clampInt(_ value: Int, min minimum: Int, max maximum: Int) -> Int {
        Swift.min(Swift.max(value, minimum), maximum)
    }

    private static let keyboardHeightScaleMin = 85
    private static let keyboardHeightScaleMax = 130
    private static let keyboardHeightScaleStep = 5
    private static let keyboardHeightScaleDefault = 100
    private static func normalizeToolbarButtons(_ buttons: [KeyTaoToolbarButtonSpec]) -> [KeyTaoToolbarButtonSpec] {
        let builtInIDs: Set<String> = ["rime", "language", "ai", "editor", "clipboard", "emoji", "layout", "phrases"]
        var seen = Set<String>()
        var result: [KeyTaoToolbarButtonSpec] = []
        for button in buttons {
            guard result.count < 24 else { break }
            let id = button.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, seen.insert(id).inserted else { continue }
            guard button.action != nil || builtInIDs.contains(id) else { continue }
            var normalized = button
            normalized.id = id
            normalized.label = button.label.trimmingCharacters(in: .whitespacesAndNewlines)
            result.append(normalized)
        }
        return result
    }

    private static let excludedToolbarActionID = "settings"

    private static func normalizeKeyboardHeightScale(_ value: Int) -> Int {
        guard value >= keyboardHeightScaleMin,
              value <= keyboardHeightScaleMax,
              value % keyboardHeightScaleStep == 0 else {
            return keyboardHeightScaleDefault
        }
        return value
    }

    private static func normalizeEnglishMode(_ value: String?) -> String {
        value?.trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare("schema") == .orderedSame ? "schema" : "ascii"
    }

    private static func normalizeKeySoundProfile(_ value: String?) -> String {
        switch value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "custom":
            return "custom"
        case "mechanical_blue":
            return "mechanical_blue"
        case "mechanical_brown":
            return "mechanical_brown"
        case "mahjong_thock":
            return "mahjong_thock"
        case "typewriter":
            return "typewriter"
        case "waterdrop":
            return "waterdrop"
        default:
            return "system"
        }
    }

    private static func normalizeToolbarActionOrder(_ value: [String]) -> [String] {
        var seen: Set<String> = []
        var order: [String] = value.compactMap { raw in
            let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return !id.isEmpty && id != excludedToolbarActionID && seen.insert(id).inserted ? id : nil
        }
        if !order.isEmpty && !seen.contains("ai") {
            order.insert("ai", at: min(2, order.count))
        }
        return order
    }

    public static let fallback = KeyTaoIOSImeConfig(
        keyboardHeightDp: 238,
        candidateBarHeightDp: 50,
        keyboardBottomInsetDp: 0,
        horizontalGapDp: 4,
        verticalGapDp: 6,
        outerInsetDp: 6,
        maxKeyHeightDp: 54,
        floating: KeyTaoFloatingKeyboardConfig(),
        hapticsEnabled: true,
        hapticIntensity: 60,
        enterKeyBehavior: KeyTaoEnterKeyBehavior.system,
        keyPreviewEnabled: true,
        longPressDelayMs: KeyTaoIMEInteractionTuning.longPressDelayDefaultMs,
        keyboardHeightScale: 100,
        deleteSpeed: KeyTaoDeleteSpeed.standard.rawValue,
        keySoundEnabled: false,
        keySoundVolume: 100,
        keyHintVisible: true,
        mnemonicHintsEnabled: false,
        flickKeysEnabled: true,
        numberRowEnabled: false,
        candidateFontScale: 1,
        doubleSpacePeriodEnabled: true,
        embeddedComposition: false,
        swipeThresholdDp: 34,
        rows: [
            "qwertyuiop".map { KeyTaoKeySpec(label: String($0), value: String($0), rimeValue: nil, hint: nil, weight: nil, style: nil, action: nil, swipeUp: nil, swipeDown: nil, longPress: nil, asciiLongPress: nil, asciiLabel: nil, asciiValue: nil, asciiAction: nil) },
            "asdfghjkl".map { KeyTaoKeySpec(label: String($0), value: String($0), rimeValue: nil, hint: nil, weight: nil, style: nil, action: nil, swipeUp: nil, swipeDown: nil, longPress: nil, asciiLongPress: nil, asciiLabel: nil, asciiValue: nil, asciiAction: nil) },
            [
                KeyTaoKeySpec(label: "⇧", value: nil, rimeValue: nil, hint: nil, weight: 1.3, style: nil, action: KeyTaoKeyCommand(type: KeyTaoCommandType.shift, value: nil, fallbackValue: nil), swipeUp: nil, swipeDown: nil, longPress: nil, asciiLongPress: nil, asciiLabel: nil, asciiValue: nil, asciiAction: nil),
            ] + "zxcvbnm".map { KeyTaoKeySpec(label: String($0), value: String($0), rimeValue: nil, hint: nil, weight: nil, style: nil, action: nil, swipeUp: nil, swipeDown: nil, longPress: nil, asciiLongPress: nil, asciiLabel: nil, asciiValue: nil, asciiAction: nil) } + [
                KeyTaoKeySpec(label: "⌫", value: nil, rimeValue: nil, hint: nil, weight: 1.3, style: nil, action: KeyTaoKeyCommand(type: KeyTaoCommandType.backspace, value: nil, fallbackValue: nil), swipeUp: nil, swipeDown: nil, longPress: nil, asciiLongPress: nil, asciiLabel: nil, asciiValue: nil, asciiAction: nil),
            ],
            [
                KeyTaoKeySpec(label: "🌐", value: nil, rimeValue: nil, hint: nil, weight: 1.05, style: nil, action: KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardPicker, value: nil, fallbackValue: nil), swipeUp: nil, swipeDown: nil, longPress: nil, asciiLongPress: nil, asciiLabel: nil, asciiValue: nil, asciiAction: nil),
                KeyTaoKeySpec(label: "123", value: nil, rimeValue: nil, hint: nil, weight: 1.15, style: nil, action: KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: "numbers", fallbackValue: nil), swipeUp: nil, swipeDown: nil, longPress: nil, asciiLongPress: nil, asciiLabel: nil, asciiValue: nil, asciiAction: nil),
                KeyTaoKeySpec(label: "，", value: "，", asciiLabel: ",", asciiValue: ","),
                KeyTaoKeySpec(label: "空格", value: nil, rimeValue: nil, hint: nil, weight: 4.6, style: nil, action: KeyTaoKeyCommand(type: KeyTaoCommandType.space, value: nil, fallbackValue: nil), swipeUp: nil, swipeDown: nil, longPress: nil, asciiLongPress: nil, asciiLabel: nil, asciiValue: nil, asciiAction: nil),
                KeyTaoKeySpec(label: "。", value: "。", asciiLabel: ".", asciiValue: "."),
                KeyTaoKeySpec(label: "↵", value: nil, rimeValue: nil, hint: nil, weight: 1.45, style: nil, action: KeyTaoKeyCommand(type: KeyTaoCommandType.enter, value: nil, fallbackValue: nil), swipeUp: nil, swipeDown: nil, longPress: nil, asciiLongPress: nil, asciiLabel: nil, asciiValue: nil, asciiAction: nil),
            ],
        ],
        numberRows: [
            [
                KeyTaoKeySpec(
                    label: "+",
                    value: "+",
                    rowSpan: 3,
                    stack: ["+", "*", "-", "/", "=", "%", ".", ",", "(", ")"].map { KeyTaoKeyStackItem(label: $0, value: $0) }
                ),
                KeyTaoKeySpec(label: "1", value: "1"),
                KeyTaoKeySpec(label: "2", value: "2"),
                KeyTaoKeySpec(label: "3", value: "3"),
                KeyTaoKeySpec(label: "⌫", action: KeyTaoKeyCommand(type: KeyTaoCommandType.backspace, value: nil, fallbackValue: nil)),
            ],
            [
                KeyTaoKeySpec(label: "4", value: "4"),
                KeyTaoKeySpec(label: "5", value: "5"),
                KeyTaoKeySpec(label: "6", value: "6"),
                KeyTaoKeySpec(label: "·", value: "."),
            ],
            [
                KeyTaoKeySpec(label: "7", value: "7"),
                KeyTaoKeySpec(label: "8", value: "8"),
                KeyTaoKeySpec(label: "9", value: "9"),
                KeyTaoKeySpec(label: "=", value: "="),
            ],
            [
                KeyTaoKeySpec(label: "返回", action: KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: "back", fallbackValue: nil)),
                KeyTaoKeySpec(label: "#+=", action: KeyTaoKeyCommand(type: KeyTaoCommandType.keyboardMode, value: "symbols:last", fallbackValue: nil)),
                KeyTaoKeySpec(label: "0", value: "0"),
                KeyTaoKeySpec(label: "␣", action: KeyTaoKeyCommand(type: KeyTaoCommandType.space, value: nil, fallbackValue: nil)),
                KeyTaoKeySpec(label: "发送", action: KeyTaoKeyCommand(type: KeyTaoCommandType.enter, value: nil, fallbackValue: nil)),
            ],
        ],
        symbolRows: [],
        customRows: [:],
        builtIn: true,
        adaptiveHeight: true
    )
}

func withOptionalCString<Result>(
    _ value: String?,
    _ body: (UnsafePointer<CChar>?) -> Result
) -> Result {
    if let value {
        return value.withCString { body($0) }
    }
    return body(nil)
}

enum KeyTaoIOSKeyboardConfigResolver {
    static func resolveJson(userKeyboardPath: String?) -> String? {
        let ptr: UnsafeMutablePointer<CChar>? = withOptionalCString(userKeyboardPath) { userPtr in
            keytao_resolve_keyboard_json(nil, userPtr)
        }
        guard let ptr else {
            return nil
        }
        defer { keytao_free_string(ptr) }
        let json = String(cString: ptr)
        return json.isEmpty ? nil : json
    }
}

private struct KeyTaoThemeKeyboardProblem: Decodable {
    var code: String?
    var message: String?
}

private struct KeyTaoThemeKeyboard: Decodable {
    var id: String?
    var variantId: String?
    var name: String?
    var builtIn: Bool?
    var adaptiveHeight: Bool?
    var hasMnemonics: Bool?
    var numberRow: String?
    var keyGroups: [String: KeyTaoKeyGroup]?
    var hintAlign: String?
    var bottomHintAlign: String?
    var height: CGFloat?
    var candidateBarHeight: CGFloat?
    var clipboardRowHeight: CGFloat?
    var clipboardDeleteHitWidth: CGFloat?
    var bottomInset: CGFloat?
    var horizontalGap: CGFloat?
    var verticalGap: CGFloat?
    var outerInset: CGFloat?
    var maxKeyHeight: CGFloat?
    var floating: KeyTaoFloatingKeyboardConfig?
    var rows: [[KeyTaoKeySpec]]?
    var asciiRows: [[KeyTaoKeySpec]]?
    var numberRows: [[KeyTaoKeySpec]]?
    var symbolRows: [[KeyTaoKeySpec]]?
    var layers: [String: [[KeyTaoKeySpec]]]?
    var toolbarButtons: [KeyTaoToolbarButtonSpec]?
    var problem: KeyTaoThemeKeyboardProblem?
    var preferences: KeyTaoKeyboardPreferences?

    var layerRows: [String: [[KeyTaoKeySpec]]]? {
        layers
    }

    private enum CodingKeys: String, CodingKey {
        case id, variantId, name, builtIn, adaptiveHeight, hasMnemonics, numberRow, keyGroups,
             hintAlign, bottomHintAlign, height, candidateBarHeight, clipboardRowHeight,
             clipboardDeleteHitWidth, bottomInset, horizontalGap, verticalGap, outerInset,
             maxKeyHeight, floating, rows, asciiRows, numberRows, symbolRows, layers, toolbarButtons,
             problem
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try? container.decodeIfPresent(String.self, forKey: .id)
        variantId = try? container.decodeIfPresent(String.self, forKey: .variantId)
        name = try? container.decodeIfPresent(String.self, forKey: .name)
        builtIn = try? container.decodeIfPresent(Bool.self, forKey: .builtIn)
        adaptiveHeight = try? container.decodeIfPresent(Bool.self, forKey: .adaptiveHeight)
        hasMnemonics = try? container.decodeIfPresent(Bool.self, forKey: .hasMnemonics)
        numberRow = try? container.decodeIfPresent(String.self, forKey: .numberRow)
        keyGroups = (try? container.decodeIfPresent(KeyTaoLossyKeyGroups.self, forKey: .keyGroups))?.groups
        hintAlign = try? container.decodeIfPresent(String.self, forKey: .hintAlign)
        bottomHintAlign = try? container.decodeIfPresent(String.self, forKey: .bottomHintAlign)
        height = try? container.decodeIfPresent(CGFloat.self, forKey: .height)
        candidateBarHeight = try? container.decodeIfPresent(CGFloat.self, forKey: .candidateBarHeight)
        clipboardRowHeight = try? container.decodeIfPresent(CGFloat.self, forKey: .clipboardRowHeight)
        clipboardDeleteHitWidth = try? container.decodeIfPresent(CGFloat.self, forKey: .clipboardDeleteHitWidth)
        bottomInset = try? container.decodeIfPresent(CGFloat.self, forKey: .bottomInset)
        horizontalGap = try? container.decodeIfPresent(CGFloat.self, forKey: .horizontalGap)
        verticalGap = try? container.decodeIfPresent(CGFloat.self, forKey: .verticalGap)
        outerInset = try? container.decodeIfPresent(CGFloat.self, forKey: .outerInset)
        maxKeyHeight = try? container.decodeIfPresent(CGFloat.self, forKey: .maxKeyHeight)
        floating = try? container.decodeIfPresent(KeyTaoFloatingKeyboardConfig.self, forKey: .floating)
        rows = (try? container.decodeIfPresent(KeyTaoLossyKeyMatrix.self, forKey: .rows))?.rows
        asciiRows = (try? container.decodeIfPresent(KeyTaoLossyKeyMatrix.self, forKey: .asciiRows))?.rows
        numberRows = (try? container.decodeIfPresent(KeyTaoLossyKeyMatrix.self, forKey: .numberRows))?.rows
        symbolRows = (try? container.decodeIfPresent(KeyTaoLossyKeyMatrix.self, forKey: .symbolRows))?.rows
        layers = (try? container.decodeIfPresent(KeyTaoLossyLayerMap.self, forKey: .layers))?.layers
        toolbarButtons = (try? container.decodeIfPresent(KeyTaoLossyArray<KeyTaoToolbarButtonSpec>.self, forKey: .toolbarButtons))?.elements
        problem = try? container.decodeIfPresent(KeyTaoThemeKeyboardProblem.self, forKey: .problem)
        preferences = try? KeyTaoKeyboardPreferences(from: decoder)
    }
}

private struct KeyTaoIOSRuntimeHaptics: Decodable {
    var enabled: Bool?
    var intensity: Int?

    private enum CodingKeys: String, CodingKey {
        case enabled, intensity
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try? container.decodeIfPresent(Bool.self, forKey: .enabled)
        intensity = try? container.decodeIfPresent(Int.self, forKey: .intensity)
    }
}

private struct KeyTaoKeyboardPreferences: Decodable {
    var embeddedComposition: Bool?
    var symbolAutoReturn: Bool?
    var phrases: [String]?
    var clipboardHistoryEnabled: Bool?
    var clipboardHistoryLimit: Int?
    var clipboardSuggestionEnabled: Bool?
    var clipboardSuggestionTimeoutSec: Int?
    var clipboardReturnAfterPaste: Bool?
    var clipboardHideSensitive: Bool?

    private enum CodingKeys: String, CodingKey {
        case embeddedComposition
        case symbolAutoReturn
        case phrases
        case toolbarButtons
        case clipboardHistoryEnabled
        case clipboardHistoryLimit
        case clipboardSuggestionEnabled
        case clipboardSuggestionTimeoutSec
        case clipboardReturnAfterPaste
        case clipboardHideSensitive
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        embeddedComposition = container.contains(.embeddedComposition)
            ? ((try? container.decode(Bool.self, forKey: .embeddedComposition)) ?? false)
            : nil
        symbolAutoReturn = try? container.decode(Bool.self, forKey: .symbolAutoReturn)
        phrases = (try? container.decodeIfPresent(KeyTaoLossyArray<String>.self, forKey: .phrases))?.nonAllInvalidElements
        func boolean(_ key: CodingKeys) -> Bool? {
            container.contains(key) ? ((try? container.decode(Bool.self, forKey: key)) ?? true) : nil
        }
        func integer(_ key: CodingKeys, defaultValue: Int, minimum: Int, maximum: Int) -> Int? {
            guard container.contains(key) else { return nil }
            guard let value = try? container.decode(Double.self, forKey: key),
                  value.isFinite, value.rounded(.towardZero) == value else { return defaultValue }
            return Int(Swift.max(Double(minimum), Swift.min(Double(maximum), value)))
        }
        clipboardHistoryEnabled = boolean(.clipboardHistoryEnabled)
        clipboardHistoryLimit = integer(.clipboardHistoryLimit, defaultValue: 50, minimum: 10, maximum: 200)
        clipboardSuggestionEnabled = boolean(.clipboardSuggestionEnabled)
        clipboardSuggestionTimeoutSec = integer(.clipboardSuggestionTimeoutSec, defaultValue: 30, minimum: 5, maximum: 120)
        clipboardReturnAfterPaste = boolean(.clipboardReturnAfterPaste)
        clipboardHideSensitive = boolean(.clipboardHideSensitive)
    }
}

private struct KeyTaoIOSRuntimeSettings: Decodable {
    var haptics: KeyTaoIOSRuntimeHaptics?
    var hapticsEnabled: Bool?
    var hapticIntensity: Int?
    var enterKeyBehavior: String?
    var keyPreviewEnabled: Bool?
    var longPressDelayMs: Int?
    var keyboardHeightScale: Int?
    var deleteSpeed: String?
    var englishMode: String?
    var backspaceGestureMode: String?
    var toolbarActionOrder: [String]?
    var toolbarPinnedCount: Int?
    var toolbarButtons: [KeyTaoToolbarButtonSpec]?
    var keyboardHeightDp: CGFloat?
    var candidateBarHeightDp: CGFloat?
    var swipeThresholdDp: CGFloat?
    var keySoundEnabled: Bool?
    var keySoundVolume: Int?
    var keySoundProfile: String?
    var keySoundCustomStandard: String?
    var keySoundCustomDelete: String?
    var keySoundCustomSpace: String?
    var keySoundCustomReturn: String?
    var keyHintVisible: Bool?
    var mnemonicHintsEnabled: Bool?
    var flickKeysEnabled: Bool?
    var numberRowEnabled: Bool?
    var candidateFontScale: CGFloat?
    var doubleSpacePeriodEnabled: Bool?
    var floating: KeyTaoPartialFloatingConfig?
    var preferences: KeyTaoKeyboardPreferences?

    private enum CodingKeys: String, CodingKey {
        case haptics, hapticsEnabled, hapticIntensity, enterKeyBehavior, keyPreviewEnabled,
             longPressDelayMs, keyboardHeightScale, deleteSpeed, englishMode, backspaceGestureMode,
             toolbarActionOrder, toolbarPinnedCount, toolbarButtons, keyboardHeightDp,
             candidateBarHeightDp, swipeThresholdDp, keySoundEnabled, keySoundVolume,
             keySoundProfile, keySoundCustomStandard, keySoundCustomDelete, keySoundCustomSpace,
             keySoundCustomReturn, keyHintVisible, mnemonicHintsEnabled, flickKeysEnabled,
             numberRowEnabled, candidateFontScale, doubleSpacePeriodEnabled, floating
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        haptics = try? container.decodeIfPresent(KeyTaoIOSRuntimeHaptics.self, forKey: .haptics)
        hapticsEnabled = try? container.decodeIfPresent(Bool.self, forKey: .hapticsEnabled)
        hapticIntensity = try? container.decodeIfPresent(Int.self, forKey: .hapticIntensity)
        enterKeyBehavior = try? container.decodeIfPresent(String.self, forKey: .enterKeyBehavior)
        keyPreviewEnabled = try? container.decodeIfPresent(Bool.self, forKey: .keyPreviewEnabled)
        longPressDelayMs = try? container.decodeIfPresent(Int.self, forKey: .longPressDelayMs)
        keyboardHeightScale = try? container.decodeIfPresent(Int.self, forKey: .keyboardHeightScale)
        deleteSpeed = try? container.decodeIfPresent(String.self, forKey: .deleteSpeed)
        englishMode = try? container.decodeIfPresent(String.self, forKey: .englishMode)
        backspaceGestureMode = try? container.decodeIfPresent(String.self, forKey: .backspaceGestureMode)
        toolbarActionOrder = (try? container.decodeIfPresent(KeyTaoLossyArray<String>.self, forKey: .toolbarActionOrder))?.elements
        toolbarPinnedCount = try? container.decodeIfPresent(Int.self, forKey: .toolbarPinnedCount)
        toolbarButtons = (try? container.decodeIfPresent(KeyTaoLossyArray<KeyTaoToolbarButtonSpec>.self, forKey: .toolbarButtons))?.elements
        keyboardHeightDp = try? container.decodeIfPresent(CGFloat.self, forKey: .keyboardHeightDp)
        candidateBarHeightDp = try? container.decodeIfPresent(CGFloat.self, forKey: .candidateBarHeightDp)
        swipeThresholdDp = try? container.decodeIfPresent(CGFloat.self, forKey: .swipeThresholdDp)
        keySoundEnabled = try? container.decodeIfPresent(Bool.self, forKey: .keySoundEnabled)
        keySoundVolume = try? container.decodeIfPresent(Int.self, forKey: .keySoundVolume)
        keySoundProfile = try? container.decodeIfPresent(String.self, forKey: .keySoundProfile)
        keySoundCustomStandard = try? container.decodeIfPresent(String.self, forKey: .keySoundCustomStandard)
        keySoundCustomDelete = try? container.decodeIfPresent(String.self, forKey: .keySoundCustomDelete)
        keySoundCustomSpace = try? container.decodeIfPresent(String.self, forKey: .keySoundCustomSpace)
        keySoundCustomReturn = try? container.decodeIfPresent(String.self, forKey: .keySoundCustomReturn)
        keyHintVisible = try? container.decodeIfPresent(Bool.self, forKey: .keyHintVisible)
        mnemonicHintsEnabled = try? container.decodeIfPresent(Bool.self, forKey: .mnemonicHintsEnabled)
        flickKeysEnabled = try? container.decodeIfPresent(Bool.self, forKey: .flickKeysEnabled)
        numberRowEnabled = try? container.decodeIfPresent(Bool.self, forKey: .numberRowEnabled)
        candidateFontScale = try? container.decodeIfPresent(CGFloat.self, forKey: .candidateFontScale)
        doubleSpacePeriodEnabled = try? container.decodeIfPresent(Bool.self, forKey: .doubleSpacePeriodEnabled)
        floating = try? container.decodeIfPresent(KeyTaoPartialFloatingConfig.self, forKey: .floating)
        preferences = try? KeyTaoKeyboardPreferences(from: decoder)
    }
}

/// Decodes an array element-by-element, skipping only individual damaged items
/// so one bad key, alternate, stack item, or button never drops its siblings.
private struct KeyTaoLossyArray<Element: Decodable>: Decodable {
    let elements: [Element]
    let rawCount: Int

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var out: [Element] = []
        var count = 0
        while !container.isAtEnd {
            count += 1
            if let item = try? container.decode(Element.self) {
                out.append(item)
            } else {
                _ = try? container.decode(KeyTaoAnyDecodable.self)
            }
        }
        self.elements = out
        self.rawCount = count
    }

    var nonAllInvalidElements: [Element]? {
        (rawCount > 0 && elements.isEmpty) ? nil : elements
    }
}

private struct KeyTaoLossyKeyMatrix: Decodable {
    let rows: [[KeyTaoKeySpec]]

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var result: [[KeyTaoKeySpec]] = []
        while !container.isAtEnd {
            if let row = try? container.decode(KeyTaoLossyArray<KeyTaoKeySpec>.self) {
                if !row.elements.isEmpty {
                    result.append(row.elements)
                }
            } else {
                _ = try? container.decode(KeyTaoAnyDecodable.self)
            }
        }
        self.rows = result
    }
}

private struct KeyTaoAnyDecodable: Decodable {
    init(from decoder: Decoder) throws {
        if let container = try? decoder.singleValueContainer() {
            if container.decodeNil() { return }
            if (try? container.decode(Bool.self)) != nil { return }
            if (try? container.decode(Double.self)) != nil { return }
            if (try? container.decode(String.self)) != nil { return }
        }
        if var unkeyed = try? decoder.unkeyedContainer() {
            while !unkeyed.isAtEnd {
                _ = try? unkeyed.decode(KeyTaoAnyDecodable.self)
            }
            return
        }
        if let keyed = try? decoder.container(keyedBy: KeyTaoDynamicCodingKey.self) {
            for key in keyed.allKeys {
                _ = try? keyed.decode(KeyTaoAnyDecodable.self, forKey: key)
            }
        }
    }
}

private struct KeyTaoDynamicCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int?
    init?(stringValue: String) { self.stringValue = stringValue; self.intValue = nil }
    init?(intValue: Int) { self.stringValue = "\(intValue)"; self.intValue = intValue }
}

private struct KeyTaoLossyLayerMap: Decodable {
    let layers: [String: [[KeyTaoKeySpec]]]

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: KeyTaoDynamicCodingKey.self)
        var result: [String: [[KeyTaoKeySpec]]] = [:]
        for key in container.allKeys {
            if let layer = try? container.decode(KeyTaoLayerRows.self, forKey: key), !layer.rows.isEmpty {
                result[key.stringValue] = layer.rows
            }
        }
        self.layers = result
    }
}

private struct KeyTaoLossyKeyGroups: Decodable {
    let groups: [String: KeyTaoKeyGroup]

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: KeyTaoDynamicCodingKey.self)
        var result: [String: KeyTaoKeyGroup] = [:]
        for key in container.allKeys {
            if let group = try? container.decode(KeyTaoKeyGroup.self, forKey: key) {
                result[key.stringValue] = group
            }
        }
        self.groups = result
    }
}

private struct KeyTaoLayerRows: Decodable {
    var rows: [[KeyTaoKeySpec]]

    private enum CodingKeys: String, CodingKey {
        case rows
    }

    init(from decoder: Decoder) throws {
        if let matrix = try? KeyTaoLossyKeyMatrix(from: decoder) {
            self.rows = matrix.rows
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.rows = try container.decode(KeyTaoLossyKeyMatrix.self, forKey: .rows).rows
    }
}

private extension KeyTaoKeySpec {
    func withAsciiVariant(label: String, value: String) -> KeyTaoKeySpec {
        if asciiLabel != nil || asciiValue != nil || asciiAction != nil {
            return self
        }
        var next = self
        next.asciiLabel = label
        next.asciiValue = value
        return next
    }
}

public func keyTaoIsTextCommandType(_ type: String) -> Bool {
    type == KeyTaoCommandType.input
        || type == KeyTaoCommandType.directInput
        || type == KeyTaoCommandType.rimeInput
}

/// R2 partner table: equal strings, full-width U+FF01..FF5E against ASCII, and
/// the Chinese punctuation pairs shipped in built-in layouts.
public func keyTaoIsAsciiPartner(_ value: String, ascii: String) -> Bool {
    if value == ascii { return true }
    let vs = value.unicodeScalars
    let as_ = ascii.unicodeScalars
    if vs.count == 1, as_.count == 1, let v = vs.first?.value, let a = as_.first?.value {
        if v >= 0xFF01 && v <= 0xFF5E && v - 0xFEE0 == a {
            return true
        }
    }
    switch (value, ascii) {
    case ("。", "."): return true
    case ("、", "/"), ("、", "\\"), ("、", ","): return true
    case ("…", "..."), ("…", "^"): return true
    case ("……", "^"), ("……", "..."): return true
    case ("—", "_"), ("—", "-"), ("——", "_"), ("——", "-"): return true
    case ("·", "`"), ("·", "."): return true
    case ("￥", "$"), ("¥", "$"): return true
    case ("“", "\""), ("”", "\""): return true
    case ("‘", "'"), ("’", "'"): return true
    case ("《", "<"), ("〈", "<"): return true
    case ("》", ">"), ("〉", ">"): return true
    case ("「", "["), ("「", "{"), ("『", "["), ("『", "{"), ("【", "["), ("【", "{"): return true
    case ("」", "]"), ("」", "}"), ("』", "]"), ("』", "}"), ("】", "]"), ("】", "}"): return true
    default: return false
    }
}

public func keyTaoAreTextPartners(_ a: String, _ b: String) -> Bool {
    a == b || keyTaoIsAsciiPartner(a, ascii: b) || keyTaoIsAsciiPartner(b, ascii: a)
}

public func keyTaoIsExplicitAction(_ action: KeyTaoKeyCommand?, keyValue: String) -> Bool {
    guard let action else { return false }
    if !keyTaoIsTextCommandType(action.type) { return true }
    guard let v = action.value, !v.isEmpty else { return false }
    return v != keyValue
}

public func keyTaoIsSingleAsciiLetter(_ text: String?) -> Bool {
    guard let text else { return false }
    var it = text.unicodeScalars.makeIterator()
    guard let scalar = it.next(), it.next() == nil else { return false }
    let v = scalar.value
    return (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A)
}

public func keyTaoIsSingleHintScalar(_ hint: String?) -> Bool {
    guard let hint, !hint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        return false
    }
    var count = 0
    for scalar in hint.unicodeScalars {
        if scalar.value != 0xFE0E && scalar.value != 0xFE0F {
            count += 1
            if count > 1 { return false }
        }
    }
    return count == 1
}

public func keyTaoNormalizeDispatchedCommand(
    _ command: KeyTaoKeyCommand,
    isBackspaceKey: Bool
) -> KeyTaoKeyCommand {
    if isBackspaceKey, command.type == KeyTaoCommandType.edit, command.value == "clearAll" {
        return KeyTaoKeyCommand(type: KeyTaoCommandType.backspaceGesture, value: "deleteAll", fallbackValue: "1")
    }
    return command
}

public func keyTaoResolveTapCommand(
    _ key: KeyTaoKeySpec,
    english: Bool,
    isSymbolLayer: Bool
) -> KeyTaoKeyCommand {
    let keyValue = key.value ?? key.label
    if english {
        if let asciiAction = key.asciiAction {
            return asciiAction
        }
        if let asciiValue = key.asciiValue, !asciiValue.isEmpty {
            return isSymbolLayer ? .directInput(asciiValue) : .input(asciiValue)
        }
        if isSymbolLayer {
            if let action = key.action,
               !keyTaoIsTextCommandType(action.type) || keyTaoIsExplicitAction(action, keyValue: keyValue) {
                return action
            }
            return .directInput(keyValue)
        }
        return key.action ?? .input(keyValue)
    }
    let isTextKey = key.action.map { keyTaoIsTextCommandType($0.type) } ?? true
    if isSymbolLayer && isTextKey {
        if let action = key.action, keyTaoIsExplicitAction(action, keyValue: keyValue) {
            return action
        }
        return .directInput(keyValue)
    }
    if let action = key.action, keyTaoIsExplicitAction(action, keyValue: keyValue) {
        return action
    }
    if let rimeValue = key.rimeValue, !rimeValue.isEmpty {
        return KeyTaoKeyCommand(type: KeyTaoCommandType.rimeInput, value: rimeValue, fallbackValue: keyValue)
    }
    if let asciiValue = key.asciiValue, !asciiValue.isEmpty, asciiValue != keyValue,
       keyTaoIsAsciiPartner(keyValue, ascii: asciiValue) {
        return KeyTaoKeyCommand(type: KeyTaoCommandType.rimeInput, value: asciiValue, fallbackValue: keyValue)
    }
    if let action = key.action, let v = action.value, !v.isEmpty {
        return action
    }
    return .input(keyValue)
}

public func keyTaoResolveStackItemCommand(
    _ item: KeyTaoKeyStackItem,
    english: Bool,
    isSymbolLayer: Bool
) -> KeyTaoKeyCommand {
    let itemValue = item.value ?? item.label
    if english {
        if let asciiAction = item.asciiAction {
            return asciiAction
        }
        if let asciiValue = item.asciiValue, !asciiValue.isEmpty {
            return isSymbolLayer ? .directInput(asciiValue) : .input(asciiValue)
        }
        if isSymbolLayer {
            if let action = item.action,
               !keyTaoIsTextCommandType(action.type) || keyTaoIsExplicitAction(action, keyValue: itemValue) {
                return action
            }
            return .directInput(itemValue)
        }
        return item.action ?? .input(itemValue)
    }
    let isTextItem = item.action.map { keyTaoIsTextCommandType($0.type) } ?? true
    if isSymbolLayer && isTextItem {
        if let action = item.action, keyTaoIsExplicitAction(action, keyValue: itemValue) {
            return action
        }
        return .directInput(itemValue)
    }
    if let action = item.action, keyTaoIsExplicitAction(action, keyValue: itemValue) {
        return action
    }
    if let rimeValue = item.rimeValue, !rimeValue.isEmpty {
        return KeyTaoKeyCommand(type: KeyTaoCommandType.rimeInput, value: rimeValue, fallbackValue: itemValue)
    }
    if let asciiValue = item.asciiValue, !asciiValue.isEmpty, asciiValue != itemValue,
       keyTaoIsAsciiPartner(itemValue, ascii: asciiValue) {
        return KeyTaoKeyCommand(type: KeyTaoCommandType.rimeInput, value: asciiValue, fallbackValue: itemValue)
    }
    if let action = item.action, let v = action.value, !v.isEmpty {
        return action
    }
    return .input(itemValue)
}

public func keyTaoCommandsMatchForAlternate(_ a: KeyTaoKeyCommand, _ b: KeyTaoKeyCommand) -> Bool {
    if keyTaoIsTextCommandType(a.type) && keyTaoIsTextCommandType(b.type) {
        return keyTaoAreTextPartners(a.value ?? "", b.value ?? "")
    }
    return a.type == b.type && a.value == b.value
}

public func keyTaoApplyShift(
    _ command: KeyTaoKeyCommand,
    shiftActive: Bool,
    chordComposer: Bool
) -> KeyTaoKeyCommand {
    guard shiftActive,
          command.type == KeyTaoCommandType.input || (chordComposer && command.type == KeyTaoCommandType.rimeInput),
          let value = command.value,
          keyTaoIsSingleAsciiLetter(value) else {
        return command
    }
    var shifted = command
    shifted.value = value.uppercased()
    if chordComposer, command.type == KeyTaoCommandType.rimeInput,
       let fallback = command.fallbackValue,
       keyTaoIsSingleAsciiLetter(fallback) {
        shifted.fallbackValue = fallback.uppercased()
    }
    return shifted
}

public func keyTaoEditAlternateLabel(_ command: KeyTaoKeyCommand) -> String? {
    guard command.type == KeyTaoCommandType.edit else { return nil }
    switch command.value {
    case "selectAll": return "全选"
    case "toggleSelection": return "切换选区"
    case "copy": return "复制"
    case "cut": return "剪切"
    case "paste": return "粘贴"
    case "lineStart": return "移至行首"
    case "lineEnd": return "移至行尾"
    case "cursorLeft": return "光标左移"
    case "cursorRight": return "光标右移"
    case "cursorUp": return "光标上移"
    case "cursorDown": return "光标下移"
    case "clearAll": return "清空内容"
    case "tab": return "制表符"
    default: return nil
    }
}

public func keyTaoResolveExplicitAlternates(
    _ key: KeyTaoKeySpec,
    english: Bool,
    isSymbolLayer: Bool,
    shiftActive: Bool = false,
    chordComposer: Bool = false,
    fallbackLabel: String? = nil
) -> [(label: String, command: KeyTaoKeyCommand)] {
    let source: [KeyTaoKeyAlternate]
    if english, let asciiAlternates = key.asciiAlternates, !asciiAlternates.isEmpty {
        source = asciiAlternates
    } else {
        source = key.alternates ?? []
    }
    let configuredLp = (english ? key.asciiLongPress : nil) ?? key.longPress
    let modeAction = keyTaoResolveTapCommand(key, english: english, isSymbolLayer: isSymbolLayer)
    let fallback = fallbackLabel ?? key.label
    if source.isEmpty {
        let isBackspace = modeAction.type == KeyTaoCommandType.backspace
        let hasHint = key.hint?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let hasLegacyLongPress = configuredLp != nil || (!isBackspace && hasHint)
        guard hasLegacyLongPress else {
            return []
        }
        let rawCommand: KeyTaoKeyCommand
        if let configuredLp {
            rawCommand = configuredLp
        } else if let hint = key.hint, keyTaoIsSingleHintScalar(hint) {
            rawCommand = .input(hint)
        } else {
            rawCommand = modeAction
        }
        let command = keyTaoApplyShift(rawCommand, shiftActive: shiftActive, chordComposer: chordComposer)
        let label = keyTaoEditAlternateLabel(command)
            ?? command.value.flatMap { $0.isEmpty ? nil : $0 }
            ?? key.hint ?? fallback
        return [(label: label, command: command)]
    }
    var options: [(label: String, command: KeyTaoKeyCommand)] = source.map { alternate in
        let command: KeyTaoKeyCommand
        if let action = alternate.action {
            command = action
        } else if !english, let rimeValue = alternate.rimeValue, !rimeValue.isEmpty {
            command = KeyTaoKeyCommand(
                type: KeyTaoCommandType.rimeInput,
                value: rimeValue,
                fallbackValue: alternate.value ?? alternate.label
            )
        } else if isSymbolLayer {
            command = .directInput(alternate.value ?? alternate.rimeValue ?? alternate.label)
        } else {
            command = .input(alternate.value ?? alternate.rimeValue ?? alternate.label)
        }
        return (label: alternate.label, command: keyTaoApplyShift(command, shiftActive: shiftActive, chordComposer: chordComposer))
    }
    if let configuredLp {
        let lpCommand = keyTaoApplyShift(configuredLp, shiftActive: shiftActive, chordComposer: chordComposer)
        if !options.contains(where: { keyTaoCommandsMatchForAlternate($0.command, lpCommand) }) {
            let label = keyTaoEditAlternateLabel(lpCommand)
                ?? lpCommand.value.flatMap { $0.isEmpty ? nil : $0 }
                ?? key.hint ?? fallback
            options.insert((label: label, command: lpCommand), at: 0)
        }
    }
    return options
}

public func keyTaoHasConfiguredBackspaceLongPress(_ key: KeyTaoKeySpec, english: Bool) -> Bool {
    (english && key.asciiLongPress != nil)
        || key.longPress != nil
        || (key.alternates?.isEmpty == false)
        || (english && key.asciiAlternates?.isEmpty == false)
}

public func keyTaoHasConfiguredLongPress(_ key: KeyTaoKeySpec, english: Bool) -> Bool {
    key.longPress != nil
        || (english && key.asciiLongPress != nil)
        || (key.hint?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
        || (key.alternates?.isEmpty == false)
        || (english && key.asciiAlternates?.isEmpty == false)
}

public func keyTaoLabelForMode(_ key: KeyTaoKeySpec, english: Bool) -> String {
    if english, let asciiLabel = key.asciiLabel, !asciiLabel.isEmpty {
        return asciiLabel
    }
    return key.label
}

public func keyTaoIsDefaultSpaceLabel(_ label: String, weight: CGFloat) -> Bool {
    let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty || trimmed == "空格" || trimmed == "スペース" || trimmed.lowercased() == "space" {
        return true
    }
    return trimmed == "空白" && weight >= 1.5
}

private func keyTaoStripVariationSelectors(_ text: String) -> String {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmed.unicodeScalars.contains(where: { $0.value == 0xFE0E || $0.value == 0xFE0F }) {
        return trimmed
    }
    return String(trimmed.unicodeScalars.filter { $0.value != 0xFE0E && $0.value != 0xFE0F })
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

public func keyTaoIsDefaultEnterLabel(_ label: String) -> Bool {
    let cleaned = keyTaoStripVariationSelectors(label)
    switch cleaned {
    case "", "\u{21B5}", "\u{21A9}", "\u{23CE}", "换行", "回车", "确认", "发送":
        return true
    default:
        let lower = cleaned.lowercased()
        return lower == "return" || lower == "enter"
    }
}

public func keyTaoIsDefaultModeLabel(_ label: String) -> Bool {
    let cleaned = keyTaoStripVariationSelectors(label)
    switch cleaned {
    case "", "中", "英", "En", "en", "EN", "中/英", "中/En":
        return true
    default:
        return false
    }
}

public func keyTaoIsDefaultFunctionKeyLabel(actionType: String, label: String) -> Bool {
    let cleaned = keyTaoStripVariationSelectors(label)
    switch actionType {
    case KeyTaoCommandType.enter:
        return keyTaoIsDefaultEnterLabel(label)
    case KeyTaoCommandType.mode:
        return keyTaoIsDefaultModeLabel(label)
    case KeyTaoCommandType.shift:
        return cleaned.isEmpty || cleaned == "\u{21E7}" || cleaned == "\u{21EA}"
    case KeyTaoCommandType.backspace:
        return cleaned.isEmpty || cleaned == "\u{232B}"
    case KeyTaoCommandType.keyboardPicker:
        return cleaned.isEmpty || cleaned == "\u{1F310}"
    case KeyTaoCommandType.dismissKeyboard:
        return cleaned.isEmpty || cleaned == "\u{25BE}" || cleaned == "\u{2304}"
    default:
        return false
    }
}

public func keyTaoShowsCustomFunctionKeyText(
    _ key: KeyTaoKeySpec,
    actionType: String,
    rawLabel: String
) -> Bool {
    if key.icon == "label" { return true }
    if key.icon == "outline" || key.icon == "filled" { return false }
    return !keyTaoIsDefaultFunctionKeyLabel(actionType: actionType, label: rawLabel)
}

public func keyTaoShouldUseShiftIcon(_ key: KeyTaoKeySpec, label: String) -> Bool {
    !keyTaoShowsCustomFunctionKeyText(key, actionType: KeyTaoCommandType.shift, rawLabel: label)
}

public func keyTaoShouldUseBackspaceIcon(_ key: KeyTaoKeySpec, label: String) -> Bool {
    !keyTaoShowsCustomFunctionKeyText(key, actionType: KeyTaoCommandType.backspace, rawLabel: label)
}

public func keyTaoDisplayLabel(
    _ key: KeyTaoKeySpec,
    command: KeyTaoKeyCommand,
    english: Bool,
    shiftState: KeyTaoShiftState,
    schemaName: String,
    returnKeyLabel: String?,
    categorizedSymbolKeyboard: Bool,
    emojiSearchEnglish: Bool,
    modeHintEnglishText: String,
    modeHintChineseText: String,
    chordComposer: Bool = false
) -> String {
    let rawLabel = keyTaoLabelForMode(key, english: english)
    if command.type == KeyTaoCommandType.shift {
        if !keyTaoShowsCustomFunctionKeyText(key, actionType: KeyTaoCommandType.shift, rawLabel: rawLabel) {
            let cleaned = keyTaoStripVariationSelectors(rawLabel)
            if cleaned == "\u{21E7}" || cleaned == "\u{21EA}" {
                return shiftState == .locked ? "\u{21EA}" : rawLabel
            }
        }
        return rawLabel
    }
    if command.type == KeyTaoCommandType.enter {
        if let returnKeyLabel,
           !keyTaoShowsCustomFunctionKeyText(key, actionType: KeyTaoCommandType.enter, rawLabel: rawLabel) {
            return returnKeyLabel
        }
        return rawLabel
    }
    if command.type == KeyTaoCommandType.space {
        if categorizedSymbolKeyboard { return rawLabel.isEmpty ? "空格" : rawLabel }
        if emojiSearchEnglish { return "English" }
        let weight = key.weight ?? 1.0
        if keyTaoIsDefaultSpaceLabel(rawLabel, weight: weight) {
            return schemaName.isEmpty ? rawLabel : schemaName
        }
        return rawLabel
    }
    if command.type == KeyTaoCommandType.mode {
        if keyTaoShowsCustomFunctionKeyText(key, actionType: KeyTaoCommandType.mode, rawLabel: rawLabel),
           !rawLabel.isEmpty {
            return rawLabel
        }
        let fixedEnglish: Bool?
        switch command.value?.lowercased() {
        case "chinese": fixedEnglish = false
        case "ascii", "english": fixedEnglish = true
        default: fixedEnglish = nil
        }
        let targetEnglish = fixedEnglish ?? english
        let modeText = targetEnglish ? modeHintEnglishText : modeHintChineseText
        return modeText.isEmpty ? (targetEnglish ? "英" : "中") : modeText
    }
    let canCaseFold = command.type == KeyTaoCommandType.input
        || (chordComposer && command.type == KeyTaoCommandType.rimeInput)
    if shiftState != .off, canCaseFold, keyTaoIsSingleAsciiLetter(command.value) {
        return rawLabel.uppercased()
    }
    return rawLabel
}

public func keyTaoAccessibilityLabel(
    _ key: KeyTaoKeySpec,
    command: KeyTaoKeyCommand,
    displayLabel: String,
    english: Bool,
    shiftState: KeyTaoShiftState,
    temporaryEnglishActive: Bool,
    returnKeyLabel: String?
) -> String {
    let explicit = key.accessibilityLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
    let resolvedExplicit = (explicit?.isEmpty == false) ? explicit : nil
    let rawLabel = keyTaoLabelForMode(key, english: english)
    let trimmedRaw = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
    let customFnText = keyTaoShowsCustomFunctionKeyText(key, actionType: command.type, rawLabel: rawLabel)
        && !trimmedRaw.isEmpty
    switch command.type {
    case KeyTaoCommandType.dismissKeyboard:
        return customFnText ? (resolvedExplicit ?? rawLabel) : (resolvedExplicit ?? "收起键盘")
    case KeyTaoCommandType.keyboardPicker:
        return customFnText ? (resolvedExplicit ?? rawLabel) : (resolvedExplicit ?? "切换键盘")
    case KeyTaoCommandType.backspace:
        return customFnText ? (resolvedExplicit ?? rawLabel) : (resolvedExplicit ?? "删除")
    case KeyTaoCommandType.enter:
        return customFnText ? (resolvedExplicit ?? rawLabel) : (returnKeyLabel ?? resolvedExplicit ?? "换行")
    case KeyTaoCommandType.shift:
        if customFnText { return resolvedExplicit ?? rawLabel }
        if shiftState == .locked { return "大写锁定" }
        if shiftState == .off && temporaryEnglishActive { return "临时英文输入中" }
        return resolvedExplicit ?? "上档"
    case KeyTaoCommandType.space:
        if let resolvedExplicit { return resolvedExplicit }
        let weight = key.weight ?? 1.0
        if !keyTaoIsDefaultSpaceLabel(rawLabel, weight: weight), !trimmedRaw.isEmpty {
            return rawLabel
        }
        return "空格"
    case KeyTaoCommandType.mode:
        if customFnText { return resolvedExplicit ?? rawLabel }
        if let resolvedExplicit { return resolvedExplicit }
        let targetEnglish: Bool
        switch command.value?.lowercased() {
        case "chinese": targetEnglish = false
        case "ascii", "english": targetEnglish = true
        default: targetEnglish = english
        }
        return targetEnglish ? "英文" : "中文"
    default:
        return resolvedExplicit ?? displayLabel
    }
}

public struct KeyTaoResolvedKeyDrawState {
    public let tapCommand: KeyTaoKeyCommand
    public let displayLabel: String
    public let symbolGlyph: String?
    public let isKeyboardPickerIcon: Bool
    public let isCharacterKey: Bool
    public let isBackspaceKey: Bool
    public let isSpaceKey: Bool
    public let hasConfiguredLongPress: Bool

    public init(
        tapCommand: KeyTaoKeyCommand,
        displayLabel: String,
        symbolGlyph: String?,
        isKeyboardPickerIcon: Bool,
        isCharacterKey: Bool,
        isBackspaceKey: Bool,
        isSpaceKey: Bool,
        hasConfiguredLongPress: Bool
    ) {
        self.tapCommand = tapCommand
        self.displayLabel = displayLabel
        self.symbolGlyph = symbolGlyph
        self.isKeyboardPickerIcon = isKeyboardPickerIcon
        self.isCharacterKey = isCharacterKey
        self.isBackspaceKey = isBackspaceKey
        self.isSpaceKey = isSpaceKey
        self.hasConfiguredLongPress = hasConfiguredLongPress
    }
}
