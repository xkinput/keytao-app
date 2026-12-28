import 'dart:convert';

import 'package:flutter/widgets.dart' show IconData;

import '../../app_icons.dart';
import '../../mobile_keyboard_preview.dart'
    show
        isNonTypingKeyAction,
        keyIconForSign,
        toolbarActionIconFor,
        toolbarEditIconFor;
import 'key_commands.dart';

typedef ToolbarButton = Map<String, dynamic>;

const _builtIn = <String, (String, IconData)>{
  'rime': ('方案菜单 (Rime)', AppIcons.gridDots),
  'language': ('中英切换', AppIcons.language),
  // Drawn as the AI symbol.
  'ai': ('AI', AppIcons.message),
  'editor': ('光标记选面板', AppIcons.cursorText),
  'clipboard': ('剪贴板', AppIcons.clipboard),
  'emoji': ('表情 Emoji', AppIcons.moodSmile),
  'layout': ('单手 / 悬浮布局', AppIcons.layoutSidebar),
  'phrases': ('常用短语', AppIcons.message),
};

typedef ToolbarPreset = ({String id, String label, ToolbarButton? action});

const _presets = <ToolbarPreset>[
  (id: 'ai', label: 'AI', action: null),
  (id: 'undo', label: '撤销', action: {'type': 'edit', 'value': 'undo'}),
  (id: 'redo', label: '重做', action: {'type': 'edit', 'value': 'redo'}),
  (
    id: 'forward_delete',
    label: '向后删',
    action: {'type': 'edit', 'value': 'forwardDelete'},
  ),
  (id: 'paste', label: '粘贴', action: {'type': 'edit', 'value': 'paste'}),
  (id: 'copy', label: '复制', action: {'type': 'edit', 'value': 'copy'}),
  (id: 'cut', label: '剪切', action: {'type': 'edit', 'value': 'cut'}),
  (
    id: 'select_all',
    label: '全选',
    action: {'type': 'edit', 'value': 'selectAll'},
  ),
  (id: 'phrases', label: '短语', action: {'type': 'panel', 'value': 'phrases'}),
  (
    id: 'line_start',
    label: '行首',
    action: {'type': 'edit', 'value': 'lineStart'},
  ),
  (id: 'line_end', label: '行尾', action: {'type': 'edit', 'value': 'lineEnd'}),
  (id: 'dismiss', label: '收起', action: {'type': 'dismissKeyboard'}),
];

const toolbarChoices = CommandChoices(
  types: {
    'edit': '高级编辑命令',
    'panel': '打开功能面板',
    'keyboardMode': '切换键盘层',
    'mode': '中英切换',
    'input': '常规输入',
    'directInput': '直出上屏',
    'rimeInput': '发送编码',
    'oneHanded': '单手模式',
    'floating': '悬浮 / 分栏布局',
    'dismissKeyboard': '收起键盘',
    'backspace': '退格删除',
    'enter': '回车确认',
    'space': '空格上屏',
    'reset': '清空编码',
    'nextInputMethod': '切换输入法',
    'openPage': '打开应用页面',
  },
  verbs: {
    'undo': '撤销',
    'redo': '重做',
    'forwardDelete': '向后删除',
    'paste': '粘贴',
    'copy': '复制',
    'cut': '剪切',
    'selectAll': '全选',
    'lineStart': '移至行首',
    'lineEnd': '移至行尾',
    'cursorLeft': '光标左移',
    'cursorRight': '光标右移',
    'cursorUp': '光标上移',
    'cursorDown': '光标下移',
    'selectLeft': '向左选择',
    'selectRight': '向右选择',
    'toggleSelection': '切换选区模式',
    'clearAll': '清空内容',
    'tab': '制表符 Tab',
    'repeatCommit': '重复上次上屏',
  },
  panels: {
    'clipboard': '剪贴板历史',
    'phrases': '常用短语',
    'rime': '方案与选项',
    'settings': '键盘快捷设置',
    'close': '关闭面板',
  },
  layers: {
    'editor': '光标记选面板',
    'emoji:last': '表情面板',
    'numbers': '数字层',
    'symbols:last': '符号层',
    'letters': '主字母层',
    'back': '返回上一层',
  },
  takesValue: {'mode', 'input', 'directInput', 'rimeInput', 'openPage'},
  first: {'edit': 'undo', 'panel': 'clipboard', 'keyboardMode': 'editor'},
);

List<ToolbarButton> defaultMobileToolbarButtons() => [
  for (final id in const [
    'rime',
    'language',
    'ai',
    'editor',
    'clipboard',
    'emoji',
    'layout',
  ])
    {'id': id, 'enabled': true},
];

bool isDefaultToolbar(List<ToolbarButton> buttons) =>
    jsonEncode(buttons) == jsonEncode(defaultMobileToolbarButtons());

List<ToolbarButton> copyToolbar(List<ToolbarButton> buttons) => [
  for (final button in buttons)
    jsonDecode(jsonEncode(button)) as Map<String, dynamic>,
];

/// The toolbar in one line. An empty list is the default one.
String mobileToolbarSummary(List<ToolbarButton> buttons) {
  if (buttons.isEmpty) return '默认（方案、中英、AI、选择、剪贴板、表情、布局）';
  final enabled = buttons.where(isShown).toList();
  final names = [
    for (final button in enabled.take(5)) toolbarName(button),
  ];
  final more = enabled.length > 5 ? ' 等 ${enabled.length} 项' : '';
  return '已自定义：${names.join('、')}$more';
}

String idOf(ToolbarButton button) => (button['id'] as String?) ?? '';
bool isShown(ToolbarButton button) => button['enabled'] != false;
String _label(ToolbarButton button) =>
    ((button['label'] as String?) ?? '').trim();

ToolbarButton? toolbarCommand(ToolbarButton button, String field) =>
    button[field] is Map
    ? Map<String, dynamic>.from(button[field] as Map)
    : null;

/// A button KeyTao brings, with what it does on its own.
bool isKnown(ToolbarButton button) => _builtIn.containsKey(button['id']);

/// Whether the button still does what KeyTao made it for.
bool keepsBuiltIn(ToolbarButton button) =>
    isKnown(button) && button['action'] is! Map;

String toolbarName(ToolbarButton button) {
  if (_label(button).isNotEmpty) return _label(button);
  if (keepsBuiltIn(button)) return _builtIn[button['id']]!.$1;
  final action = toolbarChoices.describe(
    toolbarCommand(button, 'action'),
    none: '',
  );
  return action.isEmpty ? idOf(button) : action;
}

/// Whether the button's action has a built-in toolbar edit icon when unlabelled.
bool hasEditToolbarIcon(ToolbarButton button) {
  final action = toolbarCommand(button, 'action');
  return action?['type'] == 'edit' &&
      toolbarEditIconFor(action?['value'] as String?) != null;
}

/// Null for the AI button, which has a symbol of its own.
IconData? toolbarIcon(ToolbarButton button) {
  final label = _label(button);
  final action = toolbarCommand(button, 'action');
  final actionType = action?['type'] as String?;
  final actionValue = action?['value'] as String?;
  if (label.isNotEmpty) {
    final signIcon = keyIconForSign(
      label,
      isIconContext: isNonTypingKeyAction(actionType),
    );
    return signIcon ?? AppIcons.typography;
  }
  if (keepsBuiltIn(button)) {
    return button['id'] == 'ai' ? null : _builtIn[button['id']]!.$2;
  }
  final actionIcon = toolbarActionIconFor(actionType, actionValue);
  if (actionIcon != null) return actionIcon.icon;
  return AppIcons.typography;
}

/// What the name does not say.
String? toolbarDetail(ToolbarButton button) {
  final action = toolbarChoices.describe(
    toolbarCommand(button, 'action'),
    none: '',
  );
  final hold = toolbarChoices.describe(
    toolbarCommand(button, 'longPress'),
    none: '',
  );
  final parts = [
    if (action.isNotEmpty && !action.contains(toolbarName(button)))
      '点击：$action',
    if (keepsBuiltIn(button) && button['id'] == 'ai') 'AI 润色与翻译',
    if (hold.isNotEmpty) '长按：$hold',
  ];
  return parts.isEmpty ? null : parts.join(' · ');
}

/// What can be added: first the default buttons that were removed.
List<ToolbarPreset> toolbarPresets(List<ToolbarButton> buttons) {
  final ids = {for (final button in buttons) button['id']};
  return [
    for (final button in defaultMobileToolbarButtons())
      if (button['id'] != 'ai' && !ids.contains(button['id']))
        (id: idOf(button), label: _builtIn[button['id']]!.$1, action: null),
    ..._presets,
  ];
}

ToolbarButton presetButton(ToolbarPreset preset) {
  final action = preset.action;
  final usesEditIcon =
      action?['type'] == 'edit' &&
      toolbarEditIconFor(action?['value'] as String?) != null;
  return {
    'id': preset.id,
    if (action != null) ...{
      if (!usesEditIcon) 'label': preset.label,
      'action': {...action},
    },
    'enabled': true,
  };
}

ToolbarButton customButton(List<ToolbarButton> buttons) {
  var index = 1;
  while (buttons.any((button) => button['id'] == 'custom_$index')) {
    index++;
  }
  return {
    'id': 'custom_$index',
    'label': '快捷$index',
    'action': {'type': 'edit', 'value': 'paste'},
    'enabled': true,
  };
}
