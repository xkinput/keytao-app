import Carbon
import Cocoa
import Foundation

enum AiLiveMode: Int {
    case polish = 0
    case translate = 1
}

struct KeyTaoAiKeyEvent {
    let isKeyDown: Bool
    let keyCode: UInt16
    let modifierFlags: NSEvent.ModifierFlags
    let characters: String?
    let charactersIgnoringModifiers: String?

    init(
        isKeyDown: Bool,
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags,
        characters: String? = nil,
        charactersIgnoringModifiers: String? = nil
    ) {
        self.isKeyDown = isKeyDown
        self.keyCode = keyCode
        self.modifierFlags = modifierFlags
        self.characters = characters
        self.charactersIgnoringModifiers = charactersIgnoringModifiers
    }

    init(_ event: NSEvent) {
        self.isKeyDown = event.type == .keyDown
        self.keyCode = event.keyCode
        self.modifierFlags = event.modifierFlags
        self.characters = event.type == .keyDown ? event.characters : nil
        self.charactersIgnoringModifiers = event.type == .keyDown ? event.charactersIgnoringModifiers : nil
    }
}

struct KeyTaoAiShortcutBinding: Decodable, Equatable {
    let isDefault: Bool
    let spec: String
    let display: String
    let key: UInt32
    let modifiers: UInt32
}

struct KeyTaoAiShortcuts: Decodable, Equatable {
    private static let rimeModifierShift: UInt32 = 0x0001
    private static let rimeModifierControl: UInt32 = 0x0004
    private static let rimeModifierAlt: UInt32 = 0x0008
    private static let rimeModifierSuper: UInt32 = 1 << 26
    private static let chordModifiers: NSEvent.ModifierFlags = [.command, .control, .option]

    var assistant: KeyTaoAiShortcutBinding?
    var liveTranslate: KeyTaoAiShortcutBinding?
    var livePolish: KeyTaoAiShortcutBinding?
    var voice: KeyTaoAiShortcutBinding?

    static let defaults = KeyTaoAiShortcuts(
        assistant: KeyTaoAiShortcutBinding(
            isDefault: true,
            spec: "Control+Alt+a",
            display: "⌃⌥A",
            key: 0x61,
            modifiers: rimeModifierControl | rimeModifierAlt
        ),
        liveTranslate: KeyTaoAiShortcutBinding(
            isDefault: true,
            spec: "Control+Alt+t",
            display: "⌃⌥T",
            key: 0x74,
            modifiers: rimeModifierControl | rimeModifierAlt
        ),
        livePolish: KeyTaoAiShortcutBinding(
            isDefault: true,
            spec: "Control+Alt+p",
            display: "⌃⌥P",
            key: 0x70,
            modifiers: rimeModifierControl | rimeModifierAlt
        ),
        voice: KeyTaoAiShortcutBinding(
            isDefault: true,
            spec: "Control+Alt+r",
            display: "⌃⌥R",
            key: 0x72,
            modifiers: rimeModifierControl | rimeModifierAlt
        )
    )

    static func decode(json: String) -> KeyTaoAiShortcuts? {
        guard let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(KeyTaoAiShortcuts.self, from: data)
    }

    func matchesAssistant(_ event: NSEvent) -> Bool {
        matchesAssistant(KeyTaoAiKeyEvent(event))
    }

    func matchesAssistant(_ event: KeyTaoAiKeyEvent) -> Bool {
        guard let binding = assistant else { return false }
        return Self.matches(binding, defaultKeyCode: kVK_ANSI_A, event: event)
    }

    func liveToggleMode(_ event: NSEvent) -> AiLiveMode? {
        liveToggleMode(KeyTaoAiKeyEvent(event))
    }

    func liveToggleMode(_ event: KeyTaoAiKeyEvent) -> AiLiveMode? {
        if let binding = liveTranslate,
           Self.matches(binding, defaultKeyCode: kVK_ANSI_T, event: event) {
            return .translate
        }
        if let binding = livePolish,
           Self.matches(binding, defaultKeyCode: kVK_ANSI_P, event: event) {
            return .polish
        }
        return nil
    }

    func matchesVoice(_ event: NSEvent) -> Bool {
        matchesVoice(KeyTaoAiKeyEvent(event))
    }

    func matchesVoice(_ event: KeyTaoAiKeyEvent) -> Bool {
        guard let binding = voice else { return false }
        return Self.matches(binding, defaultKeyCode: kVK_ANSI_R, event: event)
    }

    func menuTitle(base: String, binding: KeyTaoAiShortcutBinding?) -> String {
        guard let display = binding?.display, !display.isEmpty else {
            return base
        }
        return "\(base) (\(display))"
    }

    func applyMenuTitles(
        to menu: NSMenu,
        assistantAction: Selector,
        liveTranslateAction: Selector,
        livePolishAction: Selector,
        voiceAction: Selector? = nil,
        voiceAvailable: Bool = true,
        voiceTarget: AnyObject? = nil
    ) {
        var livePolishIndex: Int?
        var livePolishTarget: AnyObject?
        var voiceItem: NSMenuItem?

        for (index, item) in menu.items.enumerated() {
            switch item.action {
            case assistantAction:
                item.title = menuTitle(base: "AI 润色与翻译", binding: assistant)
            case liveTranslateAction:
                item.title = menuTitle(base: "边输边译", binding: liveTranslate)
            case livePolishAction:
                item.title = menuTitle(base: "边输边润色", binding: livePolish)
                livePolishIndex = index
                livePolishTarget = item.target
            case let action where voiceAction != nil && action == voiceAction:
                voiceItem = item
            default:
                break
            }
        }

        guard let voiceAction else { return }
        if voiceAvailable {
            let title = menuTitle(base: "语音输入", binding: voice)
            if let voiceItem {
                voiceItem.title = title
            } else {
                let item = NSMenuItem(title: title, action: voiceAction, keyEquivalent: "")
                item.target = voiceTarget ?? livePolishTarget
                item.isEnabled = true
                if let livePolishIndex {
                    menu.insertItem(item, at: livePolishIndex + 1)
                } else if let separatorIndex = menu.items.firstIndex(where: { $0.isSeparatorItem }) {
                    menu.insertItem(item, at: separatorIndex)
                } else {
                    menu.addItem(item)
                }
            }
        } else if let voiceItem {
            menu.removeItem(voiceItem)
        }
    }

    private static func matches(
        _ binding: KeyTaoAiShortcutBinding,
        defaultKeyCode: Int,
        event: KeyTaoAiKeyEvent
    ) -> Bool {
        guard event.isKeyDown else { return false }
        guard exactRimeModifiers(from: event.modifierFlags) == binding.modifiers else {
            return false
        }
        if binding.isDefault {
            return Int(event.keyCode) == defaultKeyCode
        }
        let actualKey = rimeKeyValue(from: event)
        return actualKey != 0 && keysMatch(expected: binding.key, actual: actualKey, modifiers: binding.modifiers)
    }

    /// Exact Shift/Control/Option/Command bits, ignoring Caps Lock, Fn and numeric-pad flags.
    static func exactRimeModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var mask: UInt32 = 0
        if flags.contains(.shift) { mask |= rimeModifierShift }
        if flags.contains(.control) { mask |= rimeModifierControl }
        if flags.contains(.option) { mask |= rimeModifierAlt }
        if flags.contains(.command) { mask |= rimeModifierSuper }
        return mask
    }

    /// Mirrors `KeyTaoInputController.rimeKeyValue(from:)` so recorded shortcuts
    /// match identically to the scheme menu hotkey on macOS.
    static func rimeKeyValue(from event: KeyTaoAiKeyEvent) -> UInt32 {
        switch Int(event.keyCode) {
        case kVK_Return:           return 0xff0d
        case kVK_ANSI_KeypadEnter: return 0xff8d
        case kVK_ANSI_KeypadDecimal: return 0xffae
        case kVK_Delete:           return 0xff08
        case kVK_ForwardDelete:    return 0xffff
        case kVK_Escape:           return 0xff1b
        case kVK_Space:            return 0x0020
        case kVK_LeftArrow:        return 0xff51
        case kVK_RightArrow:       return 0xff53
        case kVK_UpArrow:          return 0xff52
        case kVK_DownArrow:        return 0xff54
        case kVK_Home:             return 0xff50
        case kVK_End:              return 0xff57
        case kVK_PageUp:           return 0xff55
        case kVK_PageDown:         return 0xff56
        case kVK_Tab:              return 0xff09
        case kVK_F4:               return 0xffc1
        default:
            if let scalar = event.charactersIgnoringModifiers?.unicodeScalars.first?.value,
               (UInt32(NSF1FunctionKey)...UInt32(NSF35FunctionKey)).contains(scalar) {
                return 0xffbe + scalar - UInt32(NSF1FunctionKey)
            }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let text: String
            if flags.isDisjoint(with: chordModifiers), let characters = event.characters, !characters.isEmpty {
                text = characters
            } else {
                text = event.charactersIgnoringModifiers ?? event.characters ?? ""
            }
            return keysymForText(text)
        }
    }

    private static func keysymForText(_ text: String) -> UInt32 {
        var scalars = text.unicodeScalars.makeIterator()
        guard let first = scalars.next(), scalars.next() == nil else { return 0 }
        let cp = first.value
        if cp < 0x20 || cp == 0x7f || (0x80...0x9f).contains(cp) { return 0 }
        return cp <= 0x00ff ? cp : (0x0100_0000 | cp)
    }

    private static func keysMatch(expected: UInt32, actual: UInt32, modifiers: UInt32) -> Bool {
        if expected <= 0x7f, isAsciiLetter(expected) {
            return actual <= 0x7f && asciiLower(expected) == asciiLower(actual)
        }
        return expected == actual
            || (expected == 0x60 && actual == 0x7e && (modifiers & rimeModifierShift) != 0)
    }

    private static func isAsciiLetter(_ code: UInt32) -> Bool {
        (0x41...0x5a).contains(code) || (0x61...0x7a).contains(code)
    }

    private static func asciiLower(_ code: UInt32) -> UInt32 {
        (0x41...0x5a).contains(code) ? (code + 32) : code
    }
}

final class KeyTaoAiShortcutsStore {
    static let shared = KeyTaoAiShortcutsStore()

    private let lock = NSLock()
    private var shortcuts: KeyTaoAiShortcuts = .defaults

    private init() {}

    var current: KeyTaoAiShortcuts {
        lock.lock()
        defer { lock.unlock() }
        return shortcuts
    }

    @discardableResult
    func update(_ next: KeyTaoAiShortcuts) -> Bool {
        lock.lock()
        let changed = shortcuts != next
        shortcuts = next
        lock.unlock()
        return changed
    }
}

enum KeyTaoVoiceEngine: String, Equatable {
    case system = "system"
    case senseVoice = "sensevoice"
    case tinyasr = "tinyasr"

    var isOffline: Bool {
        switch self {
        case .system:
            return false
        case .senseVoice, .tinyasr:
            return true
        }
    }

    var missingModelText: String? {
        switch self {
        case .system:
            return nil
        case .senseVoice:
            return "还没有 SenseVoice 模型"
        case .tinyasr:
            return "还没有 TinyASR 模型"
        }
    }

    static func fromSetting(_ raw: String?) -> KeyTaoVoiceEngine {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            return .system
        }
        switch trimmed {
        case "sensevoice":
            return .senseVoice
        case "tinyasr":
            return .tinyasr
        default:
            return .system
        }
    }

    static func read(fromUserDir userDir: String) -> KeyTaoVoiceEngine {
        let url = URL(fileURLWithPath: userDir).appendingPathComponent("keytao-ime.json")
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true,
              values.isSymbolicLink != true,
              let size = values.fileSize,
              size > 0, size <= 256 * 1024,
              let data = try? Data(contentsOf: url),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else {
            return .system
        }
        return fromSetting(object["voiceEngine"] as? String)
    }
}

final class KeyTaoVoiceEngineStore {
    static let shared = KeyTaoVoiceEngineStore()

    private struct FileStamp {
        let path: String
        let mtime: Date?
        let size: Int?
        let fileID: NSObject?

        func matches(path: String, mtime: Date?, size: Int?, fileID: NSObject?) -> Bool {
            guard self.path == path, self.mtime == mtime, self.size == size else {
                return false
            }
            switch (self.fileID, fileID) {
            case (nil, nil):
                return true
            case let (lhs?, rhs?):
                return lhs.isEqual(rhs)
            default:
                return false
            }
        }
    }

    private let lock = NSLock()
    private var engine: KeyTaoVoiceEngine = .system
    private var lastStamp: FileStamp?

    private init() {}

    var current: KeyTaoVoiceEngine {
        lock.lock()
        defer { lock.unlock() }
        return engine
    }

    @discardableResult
    func update(_ next: KeyTaoVoiceEngine) -> Bool {
        lock.lock()
        let changed = engine != next
        engine = next
        lock.unlock()
        return changed
    }

    @discardableResult
    func refresh(userDir: String) -> KeyTaoVoiceEngine {
        let path = (userDir as NSString).appendingPathComponent("keytao-ime.json")
        let url = URL(fileURLWithPath: path)
        let values = try? url.resourceValues(
            forKeys: [.contentModificationDateKey, .fileSizeKey, .fileResourceIdentifierKey]
        )
        let mtime = values?.contentModificationDate
        let size = values?.fileSize
        let fileID = values?.fileResourceIdentifier as? NSObject

        lock.lock()
        if let stamp = lastStamp,
           stamp.matches(path: path, mtime: mtime, size: size, fileID: fileID) {
            let cached = engine
            lock.unlock()
            return cached
        }
        lock.unlock()

        let resolved = KeyTaoVoiceEngine.read(fromUserDir: userDir)
        lock.lock()
        engine = resolved
        lastStamp = FileStamp(path: path, mtime: mtime, size: size, fileID: fileID)
        lock.unlock()
        return resolved
    }
}

struct KeyTaoSchemaChangeTracker {
    private(set) var lastSchemaId: String?
    private var sawPackageSwitcher = false

    /// Records an observed schema ID from `KeyTaoImeState`.
    /// Ignores empty IDs and the synthetic package-switcher menu schema.
    /// Returns `true` when the active schema switched so AI shortcuts and
    /// menus are reloaded just like after a reload request.
    mutating func observe(schemaId: String, isPackageSwitcher: Bool) -> Bool {
        if isPackageSwitcher || schemaId == ".keytao_packages" {
            sawPackageSwitcher = true
            return false
        }
        guard !schemaId.isEmpty else {
            return false
        }
        let changed: Bool
        if let previous = lastSchemaId {
            changed = previous != schemaId
        } else {
            changed = sawPackageSwitcher
        }
        lastSchemaId = schemaId
        sawPackageSwitcher = false
        return changed
    }
}
