import AppKit
import Carbon
import Foundation

func keyEvent(
    isKeyDown: Bool = true,
    keyCode: Int,
    flags: NSEvent.ModifierFlags = [],
    characters: String? = nil,
    ignoring: String? = nil
) -> KeyTaoAiKeyEvent {
    KeyTaoAiKeyEvent(
        isKeyDown: isKeyDown,
        keyCode: UInt16(keyCode),
        modifierFlags: flags,
        characters: characters,
        charactersIgnoringModifiers: ignoring
    )
}

// 1. Defaults match by physical keyCode (even when layout characters differ) and ignore Caps Lock.
let defaults = KeyTaoAiShortcuts.defaults
assert(defaults.matchesAssistant(keyEvent(keyCode: kVK_ANSI_A, flags: [.control, .option], ignoring: "å")))
assert(defaults.matchesAssistant(keyEvent(keyCode: kVK_ANSI_A, flags: [.control, .option, .capsLock], ignoring: "A")))
assert(!defaults.matchesAssistant(keyEvent(keyCode: kVK_ANSI_A, flags: [.control, .option, .shift], ignoring: "A")),
       "extra Shift must not match default Control+Option+A")
assert(!defaults.matchesAssistant(keyEvent(keyCode: kVK_ANSI_A, flags: [.control, .option, .command], ignoring: "a")),
       "Command must not match default Control+Option+A")
assert(!defaults.matchesAssistant(keyEvent(keyCode: kVK_ANSI_A, flags: [.control], ignoring: "a")))
assert(!defaults.matchesAssistant(keyEvent(isKeyDown: false, keyCode: kVK_ANSI_A, flags: [.control, .option], ignoring: "a")),
       "keyUp must not trigger assistant")

assert(defaults.liveToggleMode(keyEvent(keyCode: kVK_ANSI_T, flags: [.control, .option], ignoring: "†")) == .translate)
assert(defaults.liveToggleMode(keyEvent(keyCode: kVK_ANSI_T, flags: [.control, .option, .capsLock], ignoring: "T")) == .translate)
assert(defaults.liveToggleMode(keyEvent(keyCode: kVK_ANSI_P, flags: [.control, .option], ignoring: "π")) == .polish)
assert(defaults.liveToggleMode(keyEvent(keyCode: kVK_ANSI_P, flags: [.control, .option, .capsLock], ignoring: "P")) == .polish)
assert(defaults.liveToggleMode(keyEvent(keyCode: kVK_ANSI_T, flags: [.control, .option, .shift], ignoring: "T")) == nil)
assert(defaults.liveToggleMode(keyEvent(keyCode: kVK_ANSI_K, flags: [.control, .option], ignoring: "k")) == nil)

// Default menu titles match existing macOS labels.
assert(defaults.menuTitle(base: "AI 润色与翻译", binding: defaults.assistant) == "AI 润色与翻译 (⌃⌥A)")
assert(defaults.menuTitle(base: "边输边译", binding: defaults.liveTranslate) == "边输边译 (⌃⌥T)")
assert(defaults.menuTitle(base: "边输边润色", binding: defaults.livePolish) == "边输边润色 (⌃⌥P)")
assert(defaults.menuTitle(base: "展开完整 AI 面板", binding: defaults.assistant) == "展开完整 AI 面板 (⌃⌥A)")

// 2. Recorded keys decoded from JSON match the same way the scheme menu key does on macOS.
let customJson = """
{
  "assistant": {"isDefault": false, "spec": "Control+Shift+k", "display": "⌃⇧K", "key": 107, "modifiers": 5},
  "liveTranslate": {"isDefault": false, "spec": "F8", "display": "F8", "key": 65477, "modifiers": 0},
  "livePolish": null
}
"""
let custom = KeyTaoAiShortcuts.decode(json: customJson)!

// Old default ⌃⌥A and disabled ⌃⌥P pass through.
assert(!custom.matchesAssistant(keyEvent(keyCode: kVK_ANSI_A, flags: [.control, .option], ignoring: "a")))
assert(custom.liveToggleMode(keyEvent(keyCode: kVK_ANSI_T, flags: [.control, .option], ignoring: "t")) == nil)
assert(custom.liveToggleMode(keyEvent(keyCode: kVK_ANSI_P, flags: [.control, .option], ignoring: "p")) == nil)

// Custom Control+Shift+k matches regardless of Caps Lock, rejects extra modifiers.
assert(custom.matchesAssistant(keyEvent(keyCode: kVK_ANSI_K, flags: [.control, .shift], ignoring: "K")))
assert(custom.matchesAssistant(keyEvent(keyCode: kVK_ANSI_K, flags: [.control, .shift, .capsLock], ignoring: "k")))
assert(!custom.matchesAssistant(keyEvent(keyCode: kVK_ANSI_K, flags: [.control, .shift, .option], ignoring: "K")))

// Custom F8 ignores .function and .capsLock, rejects Shift+F8.
let f8Char = String(UnicodeScalar(NSF8FunctionKey)!)
assert(custom.liveToggleMode(keyEvent(keyCode: kVK_F8, flags: [.function], characters: f8Char, ignoring: f8Char)) == .translate)
assert(custom.liveToggleMode(keyEvent(keyCode: kVK_F8, flags: [.function, .capsLock], characters: f8Char, ignoring: f8Char)) == .translate)
assert(custom.liveToggleMode(keyEvent(keyCode: kVK_F8, flags: [.function, .shift], characters: f8Char, ignoring: f8Char)) == nil)

// Custom menu titles show updated keys and omit disabled ones.
assert(custom.menuTitle(base: "AI 润色与翻译", binding: custom.assistant) == "AI 润色与翻译 (⌃⇧K)")
assert(custom.menuTitle(base: "边输边译", binding: custom.liveTranslate) == "边输边译 (F8)")
assert(custom.menuTitle(base: "边输边润色", binding: custom.livePolish) == "边输边润色")
assert(custom.menuTitle(base: "展开完整 AI 面板", binding: custom.assistant) == "展开完整 AI 面板 (⌃⇧K)")

// 3. Shift+space and Control+Shift+grave recorded keys match as switcher hotkeys do.
let specialJson = """
{
  "assistant": {"isDefault": false, "spec": "Shift+space", "display": "⇧Space", "key": 32, "modifiers": 1},
  "liveTranslate": {"isDefault": false, "spec": "Control+Shift+grave", "display": "⌃⇧`", "key": 96, "modifiers": 5},
  "livePolish": {"isDefault": false, "spec": "F4", "display": "F4", "key": 65473, "modifiers": 0}
}
"""
let special = KeyTaoAiShortcuts.decode(json: specialJson)!
assert(special.matchesAssistant(keyEvent(keyCode: kVK_Space, flags: [.shift], characters: " ", ignoring: " ")))
assert(!special.matchesAssistant(keyEvent(keyCode: kVK_Space, flags: [], characters: " ", ignoring: " ")))
assert(special.liveToggleMode(keyEvent(keyCode: kVK_ANSI_Grave, flags: [.control, .shift], ignoring: "~")) == .translate)
assert(special.liveToggleMode(keyEvent(keyCode: kVK_ANSI_Grave, flags: [.control, .shift], ignoring: "`")) == .translate)
assert(special.liveToggleMode(keyEvent(keyCode: kVK_F4, flags: [.function])) == .polish)

// 4. All disabled -> nothing matches, menu titles omit shortcut parens.
let allOff = KeyTaoAiShortcuts.decode(json: #"{"assistant":null,"liveTranslate":null,"livePolish":null}"#)!
assert(!allOff.matchesAssistant(keyEvent(keyCode: kVK_ANSI_A, flags: [.control, .option], ignoring: "a")))
assert(allOff.liveToggleMode(keyEvent(keyCode: kVK_ANSI_T, flags: [.control, .option], ignoring: "t")) == nil)
assert(allOff.liveToggleMode(keyEvent(keyCode: kVK_ANSI_P, flags: [.control, .option], ignoring: "p")) == nil)
assert(allOff.menuTitle(base: "展开完整 AI 面板", binding: allOff.assistant) == "展开完整 AI 面板")

// 5. Invalid JSON returns nil (store keeps fallback/defaults).
assert(KeyTaoAiShortcuts.decode(json: "{bad") == nil)

print("ai shortcut policy tests passed")
