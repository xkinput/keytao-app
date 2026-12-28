import 'package:flutter/services.dart';

Map<String, String> englishSwitchKeyPresets({
  required bool isMacOs,
  List<String> schemaKeys = const [],
}) {
  final alt = isMacOs ? 'Option' : 'Alt';
  final schemaSummary = formatSchemaEnglishSwitchKeys(
    schemaKeys,
    isMacOs: isMacOs,
  );
  return {
    'schema': schemaSummary == null ? '跟随方案' : '跟随方案（$schemaSummary）',
    'Shift': '左右 Shift',
    'Shift_L': '左 Shift',
    'Shift_R': '右 Shift',
    'Control': '左右 Control',
    'Control_L': '左 Control',
    'Control_R': '右 Control',
    'Alt': '左右 $alt',
    'Alt_L': '左 $alt',
    'Alt_R': '右 $alt',
    if (!isMacOs) 'Caps_Lock': 'Caps Lock',
  };
}

String? formatSchemaEnglishSwitchKeys(
  List<String> keys, {
  required bool isMacOs,
}) {
  if (keys.isEmpty) return null;
  final alt = isMacOs ? 'Option' : 'Alt';
  final set = keys.toSet();
  final labels = <String>[];
  final consumed = <String>{};

  void addPair(
    String left,
    String right,
    String bothLabel,
    String lLabel,
    String rLabel,
  ) {
    final hasL = set.contains(left);
    final hasR = set.contains(right);
    if (hasL && hasR) {
      labels.add(bothLabel);
      consumed
        ..add(left)
        ..add(right);
    } else if (hasL) {
      labels.add(lLabel);
      consumed.add(left);
    } else if (hasR) {
      labels.add(rLabel);
      consumed.add(right);
    }
  }

  addPair('Shift_L', 'Shift_R', '左右 Shift', '左 Shift', '右 Shift');
  addPair('Control_L', 'Control_R', '左右 Control', '左 Control', '右 Control');
  addPair('Alt_L', 'Alt_R', '左右 $alt', '左 $alt', '右 $alt');
  for (final key in keys) {
    if (consumed.contains(key)) continue;
    labels.add(englishSwitchKeyLabel(key, isMacOs: isMacOs));
    consumed.add(key);
  }
  return labels.isEmpty ? null : labels.join(' / ');
}

String englishSwitchKeyLabel(
  String value, {
  required bool isMacOs,
  List<String> schemaKeys = const [],
}) {
  final trimmed = value.trim();
  if (trimmed.isEmpty || trimmed.toLowerCase() == 'schema') {
    final schemaSummary = formatSchemaEnglishSwitchKeys(
      schemaKeys,
      isMacOs: isMacOs,
    );
    return schemaSummary == null ? '跟随方案' : '跟随方案（$schemaSummary）';
  }
  final presets = englishSwitchKeyPresets(isMacOs: isMacOs);
  if (presets[trimmed] case final label?) return label;
  if (trimmed == 'Caps_Lock') return 'Caps Lock';
  final alt = isMacOs ? 'Option' : 'Alt';
  final parts = trimmed.split('+');
  return parts
      .map((part) {
        return switch (part) {
          'Control' => 'Ctrl',
          'Alt' => alt,
          'Shift' => 'Shift',
          'space' => 'Space',
          'grave' => '`',
          'minus' => '-',
          'equal' => '=',
          'bracketleft' => '[',
          'bracketright' => ']',
          'backslash' => '\\',
          'semicolon' => ';',
          'apostrophe' => "'",
          'comma' => ',',
          'period' => '.',
          'slash' => '/',
          'BackSpace' => 'Backspace',
          'Return' => 'Enter',
          'Escape' => 'Esc',
          'Tab' => 'Tab',
          _ when part.length == 1 => part.toUpperCase(),
          _ => part,
        };
      })
      .join(' + ');
}

String? rimeKeyTokenForLogicalKey(LogicalKeyboardKey key) {
  if (key == LogicalKeyboardKey.space) return 'space';
  if (key == LogicalKeyboardKey.backquote) return 'grave';
  if (key == LogicalKeyboardKey.minus) return 'minus';
  if (key == LogicalKeyboardKey.equal) return 'equal';
  if (key == LogicalKeyboardKey.bracketLeft) return 'bracketleft';
  if (key == LogicalKeyboardKey.bracketRight) return 'bracketright';
  if (key == LogicalKeyboardKey.backslash) return 'backslash';
  if (key == LogicalKeyboardKey.semicolon) return 'semicolon';
  if (key == LogicalKeyboardKey.quoteSingle) return 'apostrophe';
  if (key == LogicalKeyboardKey.comma) return 'comma';
  if (key == LogicalKeyboardKey.period) return 'period';
  if (key == LogicalKeyboardKey.slash) return 'slash';
  if (key == LogicalKeyboardKey.tab) return 'Tab';
  if (key == LogicalKeyboardKey.enter) return 'Return';
  if (key == LogicalKeyboardKey.backspace) return 'BackSpace';
  if (key == LogicalKeyboardKey.escape) return 'Escape';
  if (key == LogicalKeyboardKey.delete) return 'Delete';
  if (key == LogicalKeyboardKey.insert) return 'Insert';
  if (key == LogicalKeyboardKey.home) return 'Home';
  if (key == LogicalKeyboardKey.end) return 'End';
  if (key == LogicalKeyboardKey.pageUp) return 'Page_Up';
  if (key == LogicalKeyboardKey.pageDown) return 'Page_Down';
  final fKeys = <LogicalKeyboardKey, String>{
    LogicalKeyboardKey.f1: 'F1',
    LogicalKeyboardKey.f2: 'F2',
    LogicalKeyboardKey.f3: 'F3',
    LogicalKeyboardKey.f4: 'F4',
    LogicalKeyboardKey.f5: 'F5',
    LogicalKeyboardKey.f6: 'F6',
    LogicalKeyboardKey.f7: 'F7',
    LogicalKeyboardKey.f8: 'F8',
    LogicalKeyboardKey.f9: 'F9',
    LogicalKeyboardKey.f10: 'F10',
    LogicalKeyboardKey.f11: 'F11',
    LogicalKeyboardKey.f12: 'F12',
  };
  if (fKeys[key] case final fKey?) return fKey;
  final label = key.keyLabel;
  if (label.length == 1) {
    final code = label.codeUnitAt(0);
    if (code >= 0x41 && code <= 0x5a) return label.toLowerCase();
    if (code >= 0x61 && code <= 0x7a) return label;
    if (code >= 0x30 && code <= 0x39) return label;
  }
  return null;
}

String? modifierPresetForLogicalKey(
  LogicalKeyboardKey key, {
  required bool isMacOs,
}) {
  if (key == LogicalKeyboardKey.shiftLeft) return 'Shift_L';
  if (key == LogicalKeyboardKey.shiftRight) return 'Shift_R';
  if (key == LogicalKeyboardKey.controlLeft) return 'Control_L';
  if (key == LogicalKeyboardKey.controlRight) return 'Control_R';
  if (key == LogicalKeyboardKey.altLeft) return 'Alt_L';
  if (key == LogicalKeyboardKey.altRight) return 'Alt_R';
  if (!isMacOs && key == LogicalKeyboardKey.capsLock) return 'Caps_Lock';
  return null;
}

bool isMetaKey(LogicalKeyboardKey key) =>
    key == LogicalKeyboardKey.meta ||
    key == LogicalKeyboardKey.metaLeft ||
    key == LogicalKeyboardKey.metaRight ||
    key == LogicalKeyboardKey.superKey;

String? formatSchemaSwitcherHotkeys(
  List<String> keys, {
  required bool isMacOs,
}) {
  if (keys.isEmpty) return '禁用';
  final labels = <String>[];
  for (final key in keys) {
    final label = englishSwitchKeyLabel(key, isMacOs: isMacOs);
    if (!labels.contains(label)) labels.add(label);
  }
  return labels.isEmpty ? null : labels.join(' / ');
}

Map<String, String> switcherHotkeyPresets({
  required bool isMacOs,
  List<String> schemaKeys = const [],
}) {
  final schemaSummary = formatSchemaSwitcherHotkeys(
    schemaKeys,
    isMacOs: isMacOs,
  );
  return {
    'schema': schemaSummary == null ? '跟随方案' : '跟随方案（$schemaSummary）',
    'disabled': '禁用',
    'F4': 'F4',
    'Control+grave': 'Ctrl + `',
    'Control+Shift+grave': 'Ctrl + Shift + `',
  };
}

String switcherHotkeyLabel(
  String value, {
  required bool isMacOs,
  List<String> schemaKeys = const [],
}) {
  final trimmed = value.trim();
  if (trimmed.isEmpty || trimmed.toLowerCase() == 'schema') {
    final schemaSummary = formatSchemaSwitcherHotkeys(
      schemaKeys,
      isMacOs: isMacOs,
    );
    return schemaSummary == null ? '跟随方案' : '跟随方案（$schemaSummary）';
  }
  if (trimmed.toLowerCase() == 'disabled' ||
      trimmed.toLowerCase() == 'off' ||
      trimmed.toLowerCase() == 'none') {
    return '禁用';
  }
  final presets = switcherHotkeyPresets(isMacOs: isMacOs);
  if (presets[trimmed] case final label?) return label;
  return englishSwitchKeyLabel(trimmed, isMacOs: isMacOs);
}

const voiceHotkeyDefault = 'Control+Alt+r';

Map<String, String> voiceHotkeyPresets({bool isMacOs = false}) => {
  voiceHotkeyDefault: aiShortcutLabel(voiceHotkeyDefault, isMacOs: isMacOs),
  'disabled': '禁用',
};

String aiShortcutDefault(String action, {required bool isLinux}) =>
    switch (action) {
      'assistant' => 'Control+Alt+a',
      'live_translate' => isLinux ? 'Control+Alt+y' : 'Control+Alt+t',
      'live_polish' => 'Control+Alt+p',
      _ => 'disabled',
    };

String aiShortcutLabel(String value, {bool isMacOs = false}) {
  final trimmed = value.trim();
  if (trimmed.isEmpty ||
      trimmed.toLowerCase() == 'disabled' ||
      trimmed.toLowerCase() == 'off' ||
      trimmed.toLowerCase() == 'none') {
    return '禁用';
  }
  return englishSwitchKeyLabel(trimmed, isMacOs: isMacOs);
}

Map<String, String> aiShortcutPresets(
  String action, {
  required bool isLinux,
  bool isMacOs = false,
}) {
  final defaultKey = aiShortcutDefault(action, isLinux: isLinux);
  return {
    defaultKey: aiShortcutLabel(defaultKey, isMacOs: isMacOs),
    'disabled': '禁用',
  };
}

/// Compact display for inline copy, badges, and demo tags, or `null` when
/// disabled. macOS uses symbols (`⌃⌥A`, `⌃⇧K`, `F8`); Windows/Linux use
/// `Ctrl+Alt+A`, `Ctrl+Shift+K`, `F8`.
String? aiShortcutCompactLabel(String value, {required bool isMacOs}) {
  final trimmed = value.trim();
  if (trimmed.isEmpty) return null;
  final lower = trimmed.toLowerCase();
  if (lower == 'disabled' || lower == 'off' || lower == 'none') return null;
  final parts = trimmed
      .split('+')
      .map((p) => p.trim())
      .where((p) => p.isNotEmpty);
  if (isMacOs) {
    final buf = StringBuffer();
    for (final part in parts) {
      buf.write(switch (part) {
        'Control' => '⌃',
        'Alt' => '⌥',
        'Shift' => '⇧',
        'space' => 'Space',
        'grave' => '`',
        'minus' => '-',
        'equal' => '=',
        'bracketleft' => '[',
        'bracketright' => ']',
        'backslash' => '\\',
        'semicolon' => ';',
        'apostrophe' => "'",
        'comma' => ',',
        'period' => '.',
        'slash' => '/',
        'BackSpace' => '⌫',
        'Return' => '↩',
        'Escape' => '⎋',
        'Tab' => '⇥',
        'Delete' => '⌦',
        'Page_Up' => 'PageUp',
        'Page_Down' => 'PageDown',
        _ when part.length == 1 => part.toUpperCase(),
        _ => part,
      });
    }
    return buf.isEmpty ? null : buf.toString();
  }
  return parts
      .map(
        (part) => switch (part) {
          'Control' => 'Ctrl',
          'Alt' => 'Alt',
          'Shift' => 'Shift',
          'space' => 'Space',
          'grave' => '`',
          'minus' => '-',
          'equal' => '=',
          'bracketleft' => '[',
          'bracketright' => ']',
          'backslash' => '\\',
          'semicolon' => ';',
          'apostrophe' => "'",
          'comma' => ',',
          'period' => '.',
          'slash' => '/',
          'BackSpace' => 'Backspace',
          'Return' => 'Enter',
          'Escape' => 'Esc',
          'Tab' => 'Tab',
          'Page_Up' => 'PageUp',
          'Page_Down' => 'PageDown',
          _ when part.length == 1 => part.toUpperCase(),
          _ => part,
        },
      )
      .join('+');
}

/// Canonical chord key for conflict comparisons (`Control+Alt+A` == `Control+Alt+a`).
String? normalizeShortcutChord(String value) {
  final trimmed = value.trim();
  if (trimmed.isEmpty) return null;
  final lower = trimmed.toLowerCase();
  if (lower == 'schema' ||
      lower == 'disabled' ||
      lower == 'off' ||
      lower == 'none' ||
      lower == 'default') {
    return null;
  }
  final parts = trimmed.split('+').map((p) => p.trim()).toList();
  if (parts.isEmpty || parts.any((p) => p.isEmpty)) return null;
  final keyToken = parts.last;
  var ctrl = false;
  var alt = false;
  var shift = false;
  for (final mod in parts.take(parts.length - 1)) {
    switch (mod.toLowerCase()) {
      case 'control':
      case 'ctrl':
        ctrl = true;
      case 'alt':
      case 'mod1':
      case 'option':
        alt = true;
      case 'shift':
        shift = true;
      default:
        return null;
    }
  }
  final fMatch = RegExp(r'^[fF]([1-9]|1\d|2[0-4])$').firstMatch(keyToken);
  final normalizedKey = fMatch != null
      ? 'F${fMatch.group(1)}'
      : (keyToken.length == 1 && RegExp(r'^[A-Za-z]$').hasMatch(keyToken))
      ? keyToken.toLowerCase()
      : keyToken;
  return [
    if (ctrl) 'Control',
    if (alt) 'Alt',
    if (shift) 'Shift',
    normalizedKey,
  ].join('+');
}

/// Builds a map of canonical chord -> Chinese feature name for keys already
/// assigned to other shortcuts.
Map<String, String> buildShortcutConflicts({
  required String englishSwitchKey,
  required List<String> schemaEnglishSwitchKeys,
  required String switcherHotkey,
  required List<String> schemaSwitcherHotkeys,
  required bool includeAiShortcuts,
  required String aiAssistantHotkey,
  required String aiLiveTranslateHotkey,
  required String aiLivePolishHotkey,
  String? voiceHotkey,
  String? excludeOwner,
}) {
  final taken = <String, String>{};
  void add(String raw, String owner) {
    if (owner == excludeOwner) return;
    final chord = normalizeShortcutChord(raw);
    if (chord != null) taken.putIfAbsent(chord, () => owner);
  }

  if (switcherHotkey.trim().isEmpty ||
      switcherHotkey.trim().toLowerCase() == 'schema') {
    for (final key in schemaSwitcherHotkeys) {
      add(key, '方案选单快捷键');
    }
  } else {
    add(switcherHotkey, '方案选单快捷键');
  }
  final fKeyPattern = RegExp(r'^[fF]([1-9]|1\d|2[0-4])$');
  if (englishSwitchKey.trim().isEmpty ||
      englishSwitchKey.trim().toLowerCase() == 'schema') {
    for (final key in schemaEnglishSwitchKeys) {
      if (key.contains('+') || fKeyPattern.hasMatch(key.trim())) {
        add(key, '切换中英键');
      }
    }
  } else if (englishSwitchKey.contains('+') ||
      fKeyPattern.hasMatch(englishSwitchKey.trim())) {
    add(englishSwitchKey, '切换中英键');
  }
  if (includeAiShortcuts) {
    add(aiAssistantHotkey, 'AI 润色与翻译');
    add(aiLiveTranslateHotkey, '边输边译');
    add(aiLivePolishHotkey, '边输边润色');
  }
  if (voiceHotkey != null) {
    add(voiceHotkey, '语音输入');
  }
  return taken;
}
