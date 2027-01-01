import 'package:material_ui/material_ui.dart';

import '../../app_icons.dart';
import '../../components/components.dart';
import 'editor_parts.dart';

/// What a gesture on a key resolves to.
enum KeyGesture { tap, longPress, swipeUp, swipeDown, swipeLeft, swipeRight }

bool _isTextCommandType(String? type) =>
    type == 'input' || type == 'directInput' || type == 'rimeInput';

/// R2 partner table: equal strings, full-width U+FF01..FF5E against ASCII,
/// and the Chinese punctuation pairs shipped in built-in layouts.
bool isAsciiPartner(String value, String ascii) {
  if (value == ascii) return true;
  final vr = value.runes;
  final ar = ascii.runes;
  if (vr.length == 1 && ar.length == 1) {
    final v = vr.first;
    final a = ar.first;
    if (v >= 0xFF01 && v <= 0xFF5E && v - 0xFEE0 == a) return true;
  }
  return switch (value) {
    '。' => ascii == '.',
    '、' => ascii == '/' || ascii == r'\' || ascii == ',',
    '…' => ascii == '...' || ascii == '^',
    '……' => ascii == '^' || ascii == '...',
    '—' || '——' => ascii == '_' || ascii == '-',
    '·' => ascii == '`' || ascii == '.',
    '￥' || '¥' => ascii == r'$',
    '“' || '”' => ascii == '"',
    '‘' || '’' => ascii == "'",
    '《' || '〈' => ascii == '<',
    '》' || '〉' => ascii == '>',
    '「' || '『' || '【' => ascii == '[' || ascii == '{',
    '」' || '』' || '】' => ascii == ']' || ascii == '}',
    _ => false,
  };
}

bool areTextPartners(String a, String b) =>
    a == b || isAsciiPartner(a, b) || isAsciiPartner(b, a);

Map<String, dynamic>? _asCommand(Object? raw) =>
    raw is Map && ((raw['type'] as String?)?.isNotEmpty ?? false)
        ? Map<String, dynamic>.from(raw)
        : null;

bool isExplicitAction(Map<String, dynamic>? action, String keyValue) {
  if (action == null) return false;
  final type = action['type'] as String?;
  if (!_isTextCommandType(type)) return true;
  final value = action['value'] as String?;
  return value != null && value.isNotEmpty && value != keyValue;
}

bool isSingleAsciiLetter(String? text) {
  if (text == null || text.length != 1) return false;
  final c = text.codeUnitAt(0);
  return (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A);
}

bool isSingleHintScalar(String? hint) {
  if (hint == null || hint.trim().isEmpty) return false;
  var count = 0;
  for (final rune in hint.runes) {
    if (rune != 0xFE0E && rune != 0xFE0F) {
      count++;
      if (count > 1) return false;
    }
  }
  return count == 1;
}

const functionIconActionTypes = <String>{
  'enter',
  'mode',
  'shift',
  'backspace',
  'keyboardPicker',
  'dismissKeyboard',
};

const _defaultEnterLabels = <String>{
  '\u21B5',
  '\u21A9',
  '\u23CE',
  '换行',
  '回车',
  '确认',
  '发送',
};

const _defaultModeLabels = <String>{
  '中',
  '英',
  'En',
  'en',
  'EN',
  '中/英',
  '中/En',
};

String _stripVariationSelectors(String text) =>
    text.replaceAll('\uFE0E', '').replaceAll('\uFE0F', '').trim();

bool isDefaultEnterLabel(String label) {
  final cleaned = _stripVariationSelectors(label);
  if (cleaned.isEmpty || _defaultEnterLabels.contains(cleaned)) return true;
  final lower = cleaned.toLowerCase();
  return lower == 'return' || lower == 'enter';
}

bool isDefaultModeLabel(String label) {
  final cleaned = _stripVariationSelectors(label);
  return cleaned.isEmpty || _defaultModeLabels.contains(cleaned);
}

bool isDefaultFunctionKeyLabel(String? actionType, String label) {
  final cleaned = _stripVariationSelectors(label);
  return switch (actionType) {
    'enter' => isDefaultEnterLabel(label),
    'mode' => isDefaultModeLabel(label),
    'shift' => cleaned.isEmpty || cleaned == '\u21E7' || cleaned == '\u21EA',
    'backspace' => cleaned.isEmpty || cleaned == '\u232B',
    'keyboardPicker' => cleaned.isEmpty || cleaned == '\u{1F310}',
    'dismissKeyboard' =>
      cleaned.isEmpty || cleaned == '\u25BE' || cleaned == '\u2304',
    _ => false,
  };
}

bool showsCustomFunctionKeyText(
  String? icon,
  String? actionType,
  String rawLabel,
) {
  if (icon == 'label') return true;
  if (icon == 'outline' || icon == 'filled') return false;
  return !isDefaultFunctionKeyLabel(actionType, rawLabel);
}

bool _isSymbolLayer(String layer) =>
    layer == 'symbols' || layer.startsWith('symbols_');

/// R1 + R2 + M5 tap resolution, matching Rust, Android, and iOS.
Map<String, dynamic> resolveTapCommand(
  Map<String, dynamic> key, {
  required bool english,
  String layer = 'letters',
}) {
  final label = (key['label'] as String?) ?? '';
  final keyValue = (key['value'] as String?) ?? label;
  final rawAction = _asCommand(key['action']);
  final isSym = _isSymbolLayer(layer);
  if (english) {
    final asciiAction = _asCommand(key['asciiAction']);
    if (asciiAction != null) return asciiAction;
    final asciiValue = key['asciiValue'] as String?;
    if (asciiValue != null && asciiValue.isNotEmpty) {
      return {'type': isSym ? 'directInput' : 'input', 'value': asciiValue};
    }
    if (isSym) {
      if (rawAction != null &&
          (!_isTextCommandType(rawAction['type'] as String?) ||
              isExplicitAction(rawAction, keyValue))) {
        return rawAction;
      }
      return {'type': 'directInput', 'value': keyValue};
    }
    if (rawAction != null) return rawAction;
    return {'type': 'input', 'value': keyValue};
  }
  final isTextKey =
      rawAction == null || _isTextCommandType(rawAction['type'] as String?);
  if (isSym && isTextKey) {
    if (rawAction != null && isExplicitAction(rawAction, keyValue)) {
      return rawAction;
    }
    return {'type': 'directInput', 'value': keyValue};
  }
  if (isExplicitAction(rawAction, keyValue)) return rawAction!;
  final rimeValue = key['rimeValue'] as String?;
  if (rimeValue != null && rimeValue.isNotEmpty) {
    return {'type': 'rimeInput', 'value': rimeValue, 'fallbackValue': keyValue};
  }
  final asciiValue = key['asciiValue'] as String?;
  if (asciiValue != null &&
      asciiValue.isNotEmpty &&
      asciiValue != keyValue &&
      isAsciiPartner(keyValue, asciiValue)) {
    return {'type': 'rimeInput', 'value': asciiValue, 'fallbackValue': keyValue};
  }
  if (rawAction != null && ((rawAction['value'] as String?)?.isNotEmpty ?? false)) {
    return rawAction;
  }
  return {'type': 'input', 'value': keyValue};
}

/// R1 + R2 + M5 stack-item resolution, matching Rust, Android, and iOS.
Map<String, dynamic> resolveStackItemCommand(
  Map<String, dynamic> item, {
  required bool english,
  String layer = 'letters',
}) => resolveTapCommand(item, english: english, layer: layer);

bool commandsMatchForAlternate(
  Map<String, dynamic> a,
  Map<String, dynamic> b,
) {
  final ta = a['type'] as String?;
  final tb = b['type'] as String?;
  if (_isTextCommandType(ta) && _isTextCommandType(tb)) {
    return areTextPartners(
      (a['value'] as String?) ?? '',
      (b['value'] as String?) ?? '',
    );
  }
  return ta == tb && a['value'] == b['value'];
}

/// R5 + M4 alternates resolution, matching Rust, Android, and iOS.
List<Map<String, dynamic>> resolveExplicitAlternates(
  Map<String, dynamic> key, {
  required bool english,
  String layer = 'letters',
}) {
  final rawAsciiAlts = key['asciiAlternates'];
  final rawAlts = key['alternates'];
  final source =
      english && rawAsciiAlts is List && rawAsciiAlts.isNotEmpty
          ? rawAsciiAlts
          : (rawAlts is List ? rawAlts : const []);
  final configuredLp =
      (english ? _asCommand(key['asciiLongPress']) : null) ??
      _asCommand(key['longPress']);
  final tap = resolveTapCommand(key, english: english, layer: layer);
  final isBackspace = tap['type'] == 'backspace';
  if (source.isEmpty) {
    final hint = key['hint'] as String?;
    final hasLegacyLp =
        configuredLp != null ||
        (!isBackspace && hint != null && hint.trim().isNotEmpty);
    if (!hasLegacyLp) return const [];
    if (configuredLp != null) return [configuredLp];
    if (isSingleHintScalar(hint)) {
      return [
        {'type': 'input', 'value': hint},
      ];
    }
    return [tap];
  }
  final isSym = _isSymbolLayer(layer);
  final options = <Map<String, dynamic>>[];
  for (final item in source) {
    if (item is! Map) continue;
    final alt = Map<String, dynamic>.from(item);
    final action = _asCommand(alt['action']);
    final label = (alt['label'] as String?) ?? '';
    final value = alt['value'] as String?;
    final rimeValue = alt['rimeValue'] as String?;
    if (action != null) {
      options.add(action);
    } else if (!english && rimeValue != null && rimeValue.isNotEmpty) {
      options.add({
        'type': 'rimeInput',
        'value': rimeValue,
        'fallbackValue': value ?? label,
      });
    } else {
      final text = value ?? rimeValue ?? label;
      options.add({'type': isSym ? 'directInput' : 'input', 'value': text});
    }
  }
  if (configuredLp != null &&
      !options.any((cmd) => commandsMatchForAlternate(cmd, configuredLp))) {
    options.insert(0, configuredLp);
  }
  return options;
}

/// Returns the command that really runs on the phone for [key], [gesture],
/// [english] mode and [layer], or null when nothing happens (or backspace
/// repeats on long press).
Map<String, dynamic>? effectiveKeyCommand(
  Map<String, dynamic> key,
  KeyGesture gesture, {
  required bool english,
  String layer = 'letters',
  bool flickKeysEnabled = true,
}) {
  final tap = resolveTapCommand(key, english: english, layer: layer);
  final isBackspace = tap['type'] == 'backspace';
  final configuredLp =
      (english ? _asCommand(key['asciiLongPress']) : null) ??
      _asCommand(key['longPress']);
  final hint = key['hint'] as String?;
  Map<String, dynamic>? hintFallback() =>
      !isBackspace && isSingleHintScalar(hint)
          ? {'type': 'input', 'value': hint}
          : null;
  Map<String, dynamic>? swipeFallback() => configuredLp ?? hintFallback();

  return switch (gesture) {
    KeyGesture.tap => tap,
    KeyGesture.longPress => () {
      final alts = resolveExplicitAlternates(
        key,
        english: english,
        layer: layer,
      );
      if (alts.isNotEmpty) return alts.first;
      return configuredLp ?? hintFallback();
    }(),
    KeyGesture.swipeUp => _asCommand(key['swipeUp']) ?? (isBackspace ? null : swipeFallback()),
    KeyGesture.swipeDown =>
      _asCommand(key['swipeDown']) ??
          (!isBackspace && flickKeysEnabled ? swipeFallback() : null),
    KeyGesture.swipeLeft => _asCommand(key['swipeLeft']),
    KeyGesture.swipeRight => _asCommand(key['swipeRight']),
  };
}

/// What a key or a button of the toolbar can do.
const commandTypes = <String, String>{
  'input': '常规输入',
  'directInput': '直出上屏',
  'rimeInput': '发送编码',
  'backspace': '退格删除',
  'backspaceGesture': '退格手势',
  'enter': '回车确认',
  'space': '空格上屏',
  'shift': '大小写 Shift',
  'mode': '中英切换',
  'keyboardMode': '切换键盘层',
  'edit': '高级编辑命令',
  'panel': '打开功能面板',
  'floating': '悬浮键盘',
  'oneHanded': '单手模式',
  'dismissKeyboard': '收起键盘',
  'nextInputMethod': '切换输入法',
  'keyboardPicker': '键盘选择器',
  'previousCandidatePage': '候选上一页',
  'nextCandidatePage': '候选下一页',
  'reset': '清空编码',
  'rimeMenu': '方案选项面板',
  'rimeOption': '切换方案选项',
  'rimeSchema': '切换输入方案',
  'openPage': '打开应用页面',
  'setting': '快捷设置',
  'handwriting': '手写区',
};

const editVerbs = <String, String>{
  'cursorLeft': '光标左移',
  'cursorRight': '光标右移',
  'cursorUp': '光标上移',
  'cursorDown': '光标下移',
  'lineStart': '移至行首',
  'lineEnd': '移至行尾',
  'selectAll': '全选',
  'selectLeft': '向左选择',
  'selectRight': '向右选择',
  'toggleSelection': '切换选区模式',
  'copy': '复制',
  'cut': '剪切',
  'paste': '粘贴',
  'pasteText': '粘贴固定文本',
  'undo': '撤销',
  'redo': '重做',
  'forwardDelete': '向后删除',
  'clearAll': '清空内容',
  'tab': '制表符 Tab',
  'repeatCommit': '重复上次上屏',
};

/// The commands one of the two editors offers, with the targets it knows.
class CommandChoices {
  const CommandChoices({
    required this.types,
    required this.verbs,
    required this.panels,
    required this.layers,
    required this.takesValue,
    required this.first,
  });

  final Map<String, String> types, verbs, panels, layers;

  /// Types that read 参数值. The others ignore it.
  final Set<String> takesValue;

  /// The target a type starts with.
  final Map<String, String> first;

  static CommandChoices forKeys(Map<String, String> layers) => CommandChoices(
    types: commandTypes,
    verbs: editVerbs,
    panels: const {
      'clipboard': '剪贴板历史',
      'phrases': '常用短语',
      'rime': '方案与选项',
      'selection': '光标记选面板',
      'home': '返回主键盘',
      'close': '关闭面板',
    },
    layers: {
      ...layers,
      'back': '返回上一层',
      'symbols:last': '上次符号层',
      'emoji:last': '上次表情层',
    },
    takesValue: const {
      'input',
      'directInput',
      'rimeInput',
      'backspaceGesture',
      'mode',
      'floating',
      'oneHanded',
      'openPage',
      'rimeOption',
      'rimeSchema',
      'setting',
    },
    first: const {
      'edit': 'cursorLeft',
      'panel': 'clipboard',
      'keyboardMode': 'numbers',
    },
  );

  /// The second choice of a type, if it has one.
  (String, Map<String, String>)? targets(String type) => switch (type) {
    'edit' => ('编辑动作', verbs),
    'panel' => ('功能面板', panels),
    'keyboardMode' => ('目标键盘层', layers),
    _ => null,
  };

  /// What [command] does, in a few words, or [none].
  String describe(Map<String, dynamic>? command, {String none = '无'}) {
    final type = (command?['type'] as String?) ?? '';
    final value = (command?['value'] as String?) ?? '';
    if (type.isEmpty) return none;
    final name = types[type] ?? commandTypes[type] ?? type;
    if (value.isEmpty) return name;
    if (targets(type) case (_, final options)) return options[value] ?? value;
    return switch (type) {
      'input' => '输入 $value',
      'directInput' => '上屏 $value',
      'rimeInput' => '编码 $value',
      'openPage' when value == 'add-word' => '快捷加词',
      _ => name,
    };
  }
}

/// The fields of one command. Null means no command.
class CommandFields extends StatelessWidget {
  const CommandFields({
    super.key,
    required this.scope,
    this.label = '指令类型',
    required this.choices,
    required this.command,
    this.none,
    this.fallback = false,
    required this.onChanged,
  });

  /// Tells this command from the others, for the text fields.
  final String scope;
  final String label;
  final CommandChoices choices;
  final Map<String, dynamic>? command;

  /// The choice that removes the command. Without it there must be one.
  final String? none;

  /// Also offers 回退值.
  final bool fallback;
  final ValueChanged<Map<String, dynamic>?> onChanged;

  @override
  Widget build(BuildContext context) {
    final type = (command?['type'] as String?) ?? '';
    final value = (command?['value'] as String?) ?? '';
    final spare = (command?['fallbackValue'] as String?) ?? '';

    void update({String? nextType, String? nextValue, String? nextSpare}) {
      final type_ = nextType ?? type;
      if (type_.isEmpty) return onChanged(null);
      final value_ = nextValue ?? value, spare_ = nextSpare ?? spare;
      onChanged({
        'type': type_,
        if (value_.isNotEmpty) 'value': value_,
        if (spare_.isNotEmpty) 'fallbackValue': spare_,
      });
    }

    return FieldGrid(
      children: [
        AppSelect<String>(
          key: ValueKey('$scope-type'),
          label: label,
          showLabel: true,
          options: {'': ?none, ...choices.types},
          value: type,
          // A type of a newer keyboard file.
          placeholder: type,
          onChanged: (next) =>
              update(nextType: next, nextValue: choices.first[next] ?? ''),
        ),
        if (choices.targets(type) case (final name, final options))
          AppSelect<String>(
            key: ValueKey('$scope-target'),
            label: name,
            showLabel: true,
            options: options,
            value: value,
            placeholder: value,
            onChanged: (next) => update(nextValue: next),
          )
        else if (choices.takesValue.contains(type))
          DraftField(
            scope: '$scope-value-$type',
            label: '参数值',
            value: value,
            onChanged: (next) => update(nextValue: next),
          ),
        if (fallback && type.isNotEmpty)
          DraftField(
            scope: '$scope-fallback-$type',
            label: '回退值（可选）',
            value: spare,
            onChanged: (next) => update(nextSpare: next),
          ),
      ],
    );
  }
}

/// A line that says what a gesture does and opens its fields.
class CommandRow extends StatelessWidget {
  const CommandRow({
    super.key,
    required this.label,
    this.icon,
    this.says = '无',
    this.summary,
    required this.open,
    required this.onOpen,
    required this.fields,
    this.head,
    this.foot,
  });
  final String label;
  final IconData? icon;

  /// Stands for "no command" on the line.
  final String says;

  /// Overrides the collapsed line description with the real effective command.
  final String? summary;
  final bool open;
  final VoidCallback onOpen;
  final CommandFields fields;
  final Widget? head, foot;

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      SettingTile.action(
        icon: icon,
        label: label,
        value: summary ?? fields.choices.describe(fields.command, none: says),
        endIcon: open ? AppIcons.chevronUp : AppIcons.chevronDown,
        expanded: open,
        onPress: onOpen,
      ),
      if (open)
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpace.s16,
            0,
            AppSpace.s16,
            AppSpace.s16,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: AppSpace.s12,
            children: [?head, fields, ?foot],
          ),
        ),
    ],
  );
}
