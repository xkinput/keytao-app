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
