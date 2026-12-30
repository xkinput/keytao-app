import 'package:flutter/services.dart';

/// Win32 `ERROR_HOTKEY_ALREADY_REGISTERED` (1409).
const int win32ErrorHotkeyAlreadyRegistered = 1409;

/// Win32 `RegisterHotKey` modifier flags (`winuser.h`).
const int winModAlt = 0x0001;
const int winModControl = 0x0002;
const int winModShift = 0x0004;
const int winModWin = 0x0008;

typedef WindowsHotkeySpec = ({int modifiers, int vk});

const _windowChannel = MethodChannel('ink.rea.keytao/window');

/// True only when Win32 `RegisterHotKey` failed with error 1409
/// (`ERROR_HOTKEY_ALREADY_REGISTERED`).
bool isHotkeyTakenWin32Error(int errorCode) =>
    errorCode == win32ErrorHotkeyAlreadyRegistered;

/// Parse a desktop shortcut string (e.g. `Control+Alt+r`, `Control+Shift+F9`,
/// or bare `F8`) into Win32 `RegisterHotKey` `(modifiers, vk)`. Returns `null`
/// for disabled, schema-default, or bare non-function keys.
WindowsHotkeySpec? parseWindowsHotkey(String spec) {
  final trimmed = spec.trim();
  if (trimmed.isEmpty) return null;
  final lower = trimmed.toLowerCase();
  if (lower == 'disabled' || lower == 'schema') return null;

  final parts = trimmed.split('+').where((p) => p.isNotEmpty).toList();
  if (parts.isEmpty) return null;

  var modifiers = 0;
  for (var i = 0; i < parts.length - 1; i++) {
    switch (parts[i].toLowerCase()) {
      case 'control':
      case 'ctrl':
        modifiers |= winModControl;
      case 'alt':
      case 'meta':
        modifiers |= winModAlt;
      case 'shift':
        modifiers |= winModShift;
      case 'super':
      case 'win':
        modifiers |= winModWin;
      default:
        return null;
    }
  }

  final vk = _parseWindowsVirtualKey(parts.last);
  if (vk == null) return null;
  // Bare F1-F24 are valid shortcuts; bare letters, digits, and symbols are not.
  final isFunctionKey = vk >= 0x70 && vk <= 0x87;
  if (modifiers == 0 && !isFunctionKey) return null;
  return (modifiers: modifiers, vk: vk);
}

int? _parseWindowsVirtualKey(String key) {
  if (key.length == 1) {
    final code = key.codeUnitAt(0);
    if (code >= 0x61 && code <= 0x7A) return code - 0x61 + 0x41; // a..z -> A..Z
    if (code >= 0x41 && code <= 0x5A) return code; // A..Z
    if (code >= 0x30 && code <= 0x39) return code; // 0..9
    return switch (key) {
      '-' || '_' => 0xBD, // VK_OEM_MINUS
      '=' || '+' => 0xBB, // VK_OEM_PLUS
      ',' || '<' => 0xBC, // VK_OEM_COMMA
      '.' || '>' => 0xBE, // VK_OEM_PERIOD
      ';' || ':' => 0xBA, // VK_OEM_1
      '/' || '?' => 0xBF, // VK_OEM_2
      '`' || '~' => 0xC0, // VK_OEM_3
      '[' || '{' => 0xDB, // VK_OEM_4
      '\\' || '|' => 0xDC, // VK_OEM_5
      ']' || '}' => 0xDD, // VK_OEM_6
      '\'' || '"' => 0xDE, // VK_OEM_7
      _ => null,
    };
  }
  final upper = key.toUpperCase();
  if (upper.startsWith('F') && upper.length <= 3) {
    final n = int.tryParse(upper.substring(1));
    if (n != null && n >= 1 && n <= 24) {
      return 0x70 + (n - 1); // VK_F1..VK_F24
    }
  }
  return switch (key.toLowerCase()) {
    'space' => 0x20,
    'return' || 'enter' => 0x0D,
    'tab' => 0x09,
    'backspace' => 0x08,
    'escape' || 'esc' => 0x1B,
    'delete' => 0x2E,
    'insert' => 0x2D,
    'home' => 0x24,
    'end' => 0x23,
    'left' => 0x25,
    'up' => 0x26,
    'right' => 0x27,
    'down' => 0x28,
    'prior' || 'page_up' || 'pageup' => 0x21,
    'next' || 'page_down' || 'pagedown' => 0x22,
    'grave' => 0xC0,
    'minus' => 0xBD,
    'equal' => 0xBB,
    'bracketleft' => 0xDB,
    'bracketright' => 0xDD,
    'backslash' => 0xDC,
    'semicolon' => 0xBA,
    'apostrophe' => 0xDE,
    'comma' => 0xBC,
    'period' => 0xBE,
    'slash' => 0xBF,
    _ => null,
  };
}

Future<bool> probeWindowsHotkeyTaken(String spec) async {
  final parsed = parseWindowsHotkey(spec);
  if (parsed == null) return false;
  try {
    final taken = await _windowChannel.invokeMethod<bool>('probeHotkeyTaken', {
      'modifiers': parsed.modifiers,
      'vk': parsed.vk,
    });
    return taken ?? false;
  } on MissingPluginException {
    return false;
  } on PlatformException {
    return false;
  }
}
