import 'dart:convert';

import 'package:forui/forui.dart';
import 'package:material_ui/material_ui.dart';

import '../app/controller.dart';
import 'app_icons.dart';
import 'mobile_keyboard_preview.dart';
import 'theme.dart';
import 'widgets.dart';

Future<void> showMobileToolbarEditor(
  BuildContext context, {
  required AppController controller,
  Map<String, dynamic>? previewTheme,
  String schemeName = '键道6',
}) => Navigator.of(context).push<void>(
  MaterialPageRoute(
    builder: (_) => MobileToolbarEditorPage(
      controller: controller,
      previewTheme: previewTheme,
      schemeName: schemeName,
    ),
  ),
);

const _toolbarCommandTypes = <(String, String)>[
  ('', '无 / 使用内置行为'),
  ('edit', '高级编辑命令 (edit)'),
  ('panel', '打开功能面板 (panel)'),
  ('keyboardMode', '切换键盘层 (keyboardMode)'),
  ('mode', '中英切换 (mode)'),
  ('input', '常规输入 (input)'),
  ('directInput', '直出上屏 (directInput)'),
  ('rimeInput', '发送编码 (rimeInput)'),
  ('oneHanded', '单手模式 (oneHanded)'),
  ('floating', '悬浮 / 分栏布局 (floating)'),
  ('dismissKeyboard', '收起键盘 (dismissKeyboard)'),
  ('backspace', '退格删除 (backspace)'),
  ('enter', '回车确认 (enter)'),
  ('space', '空格上屏 (space)'),
  ('reset', '清空编码 (reset)'),
  ('nextInputMethod', '切换输入法 (nextInputMethod)'),
  ('openPage', '打开应用页面 (openPage)'),
];

const _toolbarEditVerbs = <(String, String)>[
  ('undo', '撤销 (undo)'),
  ('redo', '重做 (redo)'),
  ('forwardDelete', '向后删除 (forwardDelete)'),
  ('paste', '粘贴 (paste)'),
  ('copy', '复制 (copy)'),
  ('cut', '剪切 (cut)'),
  ('selectAll', '全选 (selectAll)'),
  ('lineStart', '移至行首 (lineStart)'),
  ('lineEnd', '移至行尾 (lineEnd)'),
  ('cursorLeft', '光标左移 (cursorLeft)'),
  ('cursorRight', '光标右移 (cursorRight)'),
  ('cursorUp', '光标上移 (cursorUp)'),
  ('cursorDown', '光标下移 (cursorDown)'),
  ('selectLeft', '向左选择 (selectLeft)'),
  ('selectRight', '向右选择 (selectRight)'),
  ('toggleSelection', '切换选区模式 (toggleSelection)'),
  ('clearAll', '清空内容 (clearAll)'),
  ('tab', '制表符 Tab (tab)'),
  ('repeatCommit', '重复上次上屏 (repeatCommit)'),
];

const _toolbarPanelTargets = <(String, String)>[
  ('clipboard', '剪贴板历史 (clipboard)'),
  ('phrases', '常用短语 (phrases)'),
  ('rime', '方案与选项 (rime)'),
  ('settings', '键盘快捷设置 (settings)'),
  ('close', '关闭面板 (close)'),
];

const _toolbarLayerTargets = <(String, String)>[
  ('editor', '光标记选面板 (editor)'),
  ('emoji:last', '表情面板 (emoji:last)'),
  ('numbers', '数字层 (numbers)'),
  ('symbols:last', '符号层 (symbols:last)'),
  ('letters', '主字母层 (letters)'),
  ('back', '返回上一层 (back)'),
];

const _builtInToolbarLabels = <String, String>{
  'rime': '方案菜单 (Rime)',
  'language': '中英切换',
  'ai': 'AI',
  'editor': '光标记选面板',
  'clipboard': '剪贴板',
  'emoji': '表情 Emoji',
  'layout': '单手 / 悬浮布局',
  'phrases': '常用短语',
};

const _toolbarQuickPresets =
    <({String id, String label, Map<String, dynamic>? action})>[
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
      (
        id: 'select_all',
        label: '全选',
        action: {'type': 'edit', 'value': 'selectAll'},
      ),
      (
        id: 'phrases',
        label: '短语',
        action: {'type': 'panel', 'value': 'phrases'},
      ),
      (
        id: 'line_start',
        label: '行首',
        action: {'type': 'edit', 'value': 'lineStart'},
      ),
      (
        id: 'line_end',
        label: '行尾',
        action: {'type': 'edit', 'value': 'lineEnd'},
      ),
      (id: 'dismiss', label: '收起', action: {'type': 'dismissKeyboard'}),
    ];

List<Map<String, dynamic>> defaultMobileToolbarButtons() => [
  for (final id in const [
    'rime',
    'language',
    'ai',
    'editor',
    'clipboard',
    'emoji',
    'layout',
  ])
    <String, dynamic>{'id': id, 'enabled': true},
];

String mobileToolbarSummary(List<Map<String, dynamic>> buttons) {
  if (buttons.isEmpty) return '默认（方案、中英、AI、选择、剪贴板、表情、布局）';
  final enabled = buttons.where((b) => b['enabled'] != false).toList();
  final names = [
    for (final b in enabled.take(5))
      ((b['label'] as String?)?.trim().isNotEmpty == true)
          ? (b['label'] as String).trim()
          : (_builtInToolbarLabels[b['id']] ?? '${b['id'] ?? ''}'),
  ];
  final suffix = enabled.length > 5 ? ' 等 ${enabled.length} 项' : '';
  return '已自定义：${names.join('、')}$suffix';
}

class MobileToolbarEditorPage extends StatefulWidget {
  const MobileToolbarEditorPage({
    super.key,
    required this.controller,
    this.previewTheme,
    this.schemeName = '键道6',
  });

  final AppController controller;
  final Map<String, dynamic>? previewTheme;
  final String schemeName;

  @override
  State<MobileToolbarEditorPage> createState() =>
      _MobileToolbarEditorPageState();
}

class _MobileToolbarEditorPageState extends State<MobileToolbarEditorPage> {
  late List<Map<String, dynamic>> _buttons;
  String? _expandedId;
  bool _saving = false;
  bool _dirty = false;
  String? _status;
  String? _error;

  @override
  void initState() {
    super.initState();
    _buttons = _cloneList(widget.controller.mobileToolbarButtons);
  }

  List<Map<String, dynamic>> _cloneList(List<Map<String, dynamic>> source) => [
    for (final item in source)
      jsonDecode(jsonEncode(item)) as Map<String, dynamic>,
  ];

  void _updateButtons(List<Map<String, dynamic>> next) {
    setState(() {
      _buttons = next;
      _dirty = true;
      _status = null;
      _error = null;
    });
  }

  void _addPreset(
    ({String id, String label, Map<String, dynamic>? action}) preset,
  ) {
    final next = _buttons.isEmpty
        ? defaultMobileToolbarButtons()
        : _cloneList(_buttons);
    if (next.any((b) => b['id'] == preset.id)) {
      setState(() => _expandedId = preset.id);
      return;
    }
    final action = preset.action;
    next.add(<String, dynamic>{
      'id': preset.id,
      if (action != null) 'label': preset.label,
      if (action != null) 'action': Map<String, dynamic>.from(action),
      'enabled': true,
    });
    _updateButtons(next);
  }

  void _addCustom() {
    final next = _buttons.isEmpty
        ? defaultMobileToolbarButtons()
        : _cloneList(_buttons);
    var index = 1;
    while (next.any((b) => b['id'] == 'custom_$index')) {
      index++;
    }
    final id = 'custom_$index';
    next.add(<String, dynamic>{
      'id': id,
      'label': '快捷$index',
      'action': <String, dynamic>{'type': 'edit', 'value': 'paste'},
      'enabled': true,
    });
    _expandedId = id;
    _updateButtons(next);
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _error = null;
      _status = null;
    });
    try {
      final ok = await widget.controller.saveMobileToolbarButtons(_buttons);
      if (!mounted) return;
      if (ok) {
        setState(() {
          _buttons = _cloneList(widget.controller.mobileToolbarButtons);
          _dirty = false;
          _status = _buttons.isEmpty
              ? '已恢复默认候选工具栏（对所有键盘生效）'
              : '已保存候选工具栏（对所有键盘生效）';
        });
      } else {
        setState(() => _error = widget.controller.error ?? '保存候选工具栏失败');
      }
    } catch (failure) {
      if (mounted) setState(() => _error = errorText(failure));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final accent = ChromeAccent.of(context);
    final isCustom = _buttons.isNotEmpty;
    final previewTheme = widget.previewTheme;

    return Scaffold(
      key: const ValueKey('mobile-toolbar-editor-page'),
      backgroundColor: palette.surface,
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: palette.hairline)),
              ),
              child: Row(
                spacing: 8,
                children: [
                  FButton.icon(
                    variant: FButtonVariant.ghost,
                    size: FButtonSizeVariant.sm,
                    onPress: () => Navigator.of(context).pop(),
                    child: const Icon(AppIcons.arrowLeft, size: 18),
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '候选工具栏设置',
                          style: context.theme.typography.body.md.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        Text(
                          '全局生效，切换任意键盘保持一致',
                          style: context.theme.typography.body.xs.copyWith(
                            color: palette.muted,
                          ),
                        ),
                      ],
                    ),
                  ),
                  ActionButton(
                    '保存',
                    key: const ValueKey('toolbar-save-button'),
                    primary: true,
                    loading: _saving,
                    onPress: _saving || !_dirty ? null : _save,
                  ),
                ],
              ),
            ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
                children: [
                  if (_status case final msg?) ...[
                    StatusMessage(msg, icon: AppIcons.circleCheck),
                    const SizedBox(height: 10),
                  ],
                  if (_error case final msg?) ...[
                    ErrorMessage(msg),
                    const SizedBox(height: 10),
                  ],
                  if (previewTheme != null) ...[
                    Container(
                      key: const ValueKey('mobile-toolbar-live-preview'),
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: palette.ground,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: palette.hairline),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        spacing: 8,
                        children: [
                          Text(
                            '实时预览（无候选词时显示在候选栏工具条）',
                            style: context.theme.typography.body.xs.copyWith(
                              color: palette.muted,
                            ),
                          ),
                          Center(
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(
                                maxWidth: 390,
                                maxHeight: 300,
                              ),
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                alignment: Alignment.topCenter,
                                child: SizedBox(
                                  width: 390,
                                  child: ClipRRect(
                                    borderRadius: BorderRadius.circular(10),
                                    child: MobileKeyboardPreview(
                                      userRoot:
                                          widget.controller.info.userRoot,
                                      theme: previewTheme,
                                      schemeName: widget.schemeName,
                                      layoutJsonOverride: widget
                                          .controller
                                          .androidSettings
                                          ?.keyboardLayoutJson,
                                      keyboardSettings:
                                          widget.controller.androidSettings,
                                      toolbarButtonsOverride: _buttons,
                                      showToolbar: true,
                                      fullHeight: true,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                  ],
                  Container(
                    key: const ValueKey('keyboard-toolbar-settings'),
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: palette.surface,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: palette.hairline),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 12,
                      children: [
                        Row(
                          spacing: 8,
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                spacing: 2,
                                children: [
                                  Text(
                                    '工具栏按钮列表',
                                    style: context.theme.typography.body.sm
                                        .copyWith(fontWeight: FontWeight.w600),
                                  ),
                                  Text(
                                    isCustom
                                        ? '已配置 ${_buttons.length} 个按钮（支持自由排序、显隐与自定义指令）'
                                        : '当前使用默认内置工具栏（方案、中英、选择、剪贴板、表情、布局）',
                                    style: context.theme.typography.body.xs
                                        .copyWith(color: palette.muted),
                                  ),
                                ],
                              ),
                            ),
                            if (isCustom)
                              _ToolbarChip(
                                key: const ValueKey('toolbar-reset-default'),
                                label: '恢复默认',
                                icon: AppIcons.arrowBackUp,
                                onTap: () {
                                  _expandedId = null;
                                  _updateButtons(const []);
                                },
                              )
                            else
                              ActionButton(
                                '开始自定义',
                                key: const ValueKey('toolbar-enable-custom'),
                                primary: true,
                                onPress: () => _updateButtons(
                                  defaultMobileToolbarButtons(),
                                ),
                              ),
                          ],
                        ),
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          spacing: 6,
                          children: [
                            Text(
                              '快捷添加常用动作',
                              style: context.theme.typography.body.xs.copyWith(
                                color: palette.muted,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              children: [
                                for (final preset in _toolbarQuickPresets)
                                  _ToolbarChip(
                                    key: ValueKey(
                                      'toolbar-preset-${preset.id}',
                                    ),
                                    label: '+ ${preset.label}',
                                    icon: AppIcons.plus,
                                    onTap: _buttons.any(
                                            (b) => b['id'] == preset.id,
                                          )
                                        ? null
                                        : () => _addPreset(preset),
                                  ),
                                _ToolbarChip(
                                  key: const ValueKey('toolbar-add-custom'),
                                  label: '自定义按钮',
                                  icon: AppIcons.pencil,
                                  onTap: _addCustom,
                                ),
                              ],
                            ),
                          ],
                        ),
                        if (isCustom)
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            spacing: 8,
                            children: [
                              for (var i = 0; i < _buttons.length; i++)
                                _buildButtonCard(context, palette, accent, i),
                            ],
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildButtonCard(
    BuildContext context,
    AppPalette palette,
    Color accent,
    int index,
  ) {
    final item = _buttons[index];
    final id = (item['id'] as String?) ?? '';
    final enabled = item['enabled'] != false;
    final label = (item['label'] as String?) ?? '';
    final action = item['action'] is Map
        ? Map<String, dynamic>.from(item['action'] as Map)
        : null;
    final longPress = item['longPress'] is Map
        ? Map<String, dynamic>.from(item['longPress'] as Map)
        : null;
    final isBuiltIn = _builtInToolbarLabels.containsKey(id) && action == null;
    final title = label.isNotEmpty
        ? label
        : (_builtInToolbarLabels[id] ?? id);
    final expanded = _expandedId == id;

    void updateItem(void Function(Map<String, dynamic> target) fn) {
      final next = _cloneList(_buttons);
      fn(next[index]);
      _updateButtons(next);
    }

    void moveBy(int delta) {
      final nextIndex = index + delta;
      if (nextIndex < 0 || nextIndex >= _buttons.length) return;
      final next = _cloneList(_buttons);
      final moved = next.removeAt(index);
      next.insert(nextIndex, moved);
      _updateButtons(next);
    }

    void removeItem() {
      final next = _cloneList(_buttons)..removeAt(index);
      if (_expandedId == id) _expandedId = null;
      _updateButtons(next);
    }

    return Container(
      key: ValueKey('toolbar-item-$id'),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: enabled
            ? palette.ground
            : palette.ground.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: expanded ? accent : palette.hairline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8,
        children: [
          Row(
            spacing: 6,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 2,
                  children: [
                    Row(
                      spacing: 6,
                      children: [
                        if (isBuiltIn && id == 'ai')
                          const Icon(Icons.auto_awesome, size: 14),
                        Flexible(
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: enabled ? palette.ink : palette.muted,
                            ),
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 1,
                          ),
                          decoration: BoxDecoration(
                            color: (isBuiltIn ? palette.muted : accent)
                                .withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            isBuiltIn ? '内置' : '自定义',
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w600,
                              color: isBuiltIn ? palette.muted : accent,
                            ),
                          ),
                        ),
                      ],
                    ),
                    Text(
                      action != null
                          ? 'id: $id · ${action['type']}${action['value'] != null ? ':${action['value']}' : ''}'
                          : id == 'ai'
                          ? 'AI 润色与翻译'
                          : 'id: $id · 系统内置行为',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: context.theme.typography.body.xs.copyWith(
                        color: palette.muted,
                      ),
                    ),
                  ],
                ),
              ),
              FTappable(
                key: ValueKey('toolbar-toggle-$id'),
                onPress: () => updateItem((t) => t['enabled'] = !enabled),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 5,
                  ),
                  decoration: BoxDecoration(
                    color: enabled
                        ? accent.withValues(alpha: 0.12)
                        : Colors.transparent,
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(
                      color: enabled ? accent : palette.hairline,
                    ),
                  ),
                  child: Text(
                    enabled ? '显示' : '隐藏',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: enabled ? accent : palette.muted,
                    ),
                  ),
                ),
              ),
              FButton.icon(
                key: ValueKey('toolbar-up-$id'),
                variant: FButtonVariant.ghost,
                size: FButtonSizeVariant.sm,
                onPress: index > 0 ? () => moveBy(-1) : null,
                child: const Icon(AppIcons.chevronUp, size: 15),
              ),
              FButton.icon(
                key: ValueKey('toolbar-down-$id'),
                variant: FButtonVariant.ghost,
                size: FButtonSizeVariant.sm,
                onPress: index < _buttons.length - 1 ? () => moveBy(1) : null,
                child: const Icon(AppIcons.chevronDown, size: 15),
              ),
              FButton.icon(
                key: ValueKey('toolbar-edit-$id'),
                variant: FButtonVariant.ghost,
                size: FButtonSizeVariant.sm,
                onPress: () =>
                    setState(() => _expandedId = expanded ? null : id),
                child: Icon(
                  expanded ? AppIcons.check : AppIcons.pencil,
                  size: 15,
                ),
              ),
              FButton.icon(
                key: ValueKey('toolbar-delete-$id'),
                variant: FButtonVariant.ghost,
                size: FButtonSizeVariant.sm,
                onPress: removeItem,
                child: const Icon(AppIcons.trash, size: 15),
              ),
            ],
          ),
          if (expanded) ...[
            _ToolbarTextField(
              fieldKey: 'toolbar-label-$id',
              inputKey: ValueKey('toolbar-label-input-$id'),
              label: isBuiltIn ? '自定义文字（留空保持内置图标/名称）' : '按钮显示文字',
              value: label,
              onChanged: (v) => updateItem((t) {
                if (v.trim().isEmpty) {
                  t.remove('label');
                } else {
                  t['label'] = v;
                }
              }),
            ),
            _ToolbarCommandEditor(
              keyPrefix: 'toolbar-action-$id',
              title: isBuiltIn ? '点击指令（留空使用内置行为）' : '点击指令 (action)',
              command: action,
              onChanged: (cmd) => updateItem((t) {
                if (cmd == null) {
                  t.remove('action');
                } else {
                  t['action'] = cmd;
                }
              }),
            ),
            _ToolbarCommandEditor(
              keyPrefix: 'toolbar-longpress-$id',
              title: '长按指令 (longPress，可选)',
              command: longPress,
              onChanged: (cmd) => updateItem((t) {
                if (cmd == null) {
                  t.remove('longPress');
                } else {
                  t['longPress'] = cmd;
                }
              }),
            ),
          ],
        ],
      ),
    );
  }
}

class _ToolbarChip extends StatelessWidget {
  const _ToolbarChip({
    super.key,
    required this.label,
    required this.icon,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return FTappable(
      onPress: onTap,
      child: Opacity(
        opacity: onTap == null ? 0.45 : 1.0,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: palette.hairline),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 4,
            children: [
              Icon(icon, size: 13, color: palette.ink),
              Text(label, style: TextStyle(fontSize: 12, color: palette.ink)),
            ],
          ),
        ),
      ),
    );
  }
}

class _ToolbarSelect extends StatelessWidget {
  const _ToolbarSelect({
    super.key,
    required this.label,
    required this.value,
    required this.options,
    required this.onChange,
  });

  final String label;
  final String value;
  final List<(String, String)> options;
  final ValueChanged<String> onChange;

  @override
  Widget build(BuildContext context) {
    final labels = {for (final (id, name) in options) id: name};
    return FSelect<String>.rich(
      label: Text(label),
      size: FTextFieldSizeVariant.sm,
      control: FSelectControl.lifted(
        value: labels.containsKey(value) ? value : options.first.$1,
        onChange: (next) {
          if (next != null) onChange(next);
        },
      ),
      format: (id) => labels[id] ?? id,
      children: [
        for (final entry in labels.entries)
          FSelectItem(value: entry.key, title: Text(entry.value)),
      ],
    );
  }
}

class _ToolbarCommandEditor extends StatelessWidget {
  const _ToolbarCommandEditor({
    required this.keyPrefix,
    required this.title,
    required this.command,
    required this.onChanged,
  });

  final String keyPrefix;
  final String title;
  final Map<String, dynamic>? command;
  final ValueChanged<Map<String, dynamic>?> onChanged;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final type = (command?['type'] as String?) ?? '';
    final value = (command?['value'] as String?) ?? '';

    void update({String? nextType, String? nextValue}) {
      final t = nextType ?? type;
      if (t.isEmpty) {
        onChanged(null);
        return;
      }
      final v = nextValue ?? value;
      onChanged(<String, dynamic>{'type': t, if (v.isNotEmpty) 'value': v});
    }

    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: palette.hairline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8,
        children: [
          Text(
            title,
            style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 12),
          ),
          _ToolbarSelect(
            key: ValueKey('$keyPrefix-type-$type'),
            label: '指令类型',
            value: type,
            options: _toolbarCommandTypes,
            onChange: (next) {
              final defaultVal = switch (next) {
                'edit' => 'undo',
                'panel' => 'clipboard',
                'keyboardMode' => 'editor',
                _ => '',
              };
              update(nextType: next, nextValue: defaultVal);
            },
          ),
          if (type == 'edit')
            _ToolbarSelect(
              key: ValueKey('$keyPrefix-edit-$value'),
              label: '编辑动作',
              value: value,
              options: _toolbarEditVerbs,
              onChange: (v) => update(nextValue: v),
            )
          else if (type == 'panel')
            _ToolbarSelect(
              key: ValueKey('$keyPrefix-panel-$value'),
              label: '功能面板',
              value: value,
              options: _toolbarPanelTargets,
              onChange: (v) => update(nextValue: v),
            )
          else if (type == 'keyboardMode')
            _ToolbarSelect(
              key: ValueKey('$keyPrefix-layer-$value'),
              label: '目标键盘层',
              value: value,
              options: _toolbarLayerTargets,
              onChange: (v) => update(nextValue: v),
            )
          else if (type.isNotEmpty &&
              type != 'dismissKeyboard' &&
              type != 'oneHanded' &&
              type != 'floating' &&
              type != 'backspace' &&
              type != 'enter' &&
              type != 'space' &&
              type != 'reset' &&
              type != 'nextInputMethod')
            _ToolbarTextField(
              fieldKey: '$keyPrefix-val-$type',
              label: '参数值 (value)',
              value: value,
              onChanged: (v) => update(nextValue: v),
            ),
        ],
      ),
    );
  }
}

class _ToolbarTextField extends StatefulWidget {
  const _ToolbarTextField({
    required this.fieldKey,
    this.inputKey,
    required this.label,
    required this.value,
    required this.onChanged,
  });

  final String fieldKey;
  final Key? inputKey;
  final String label;
  final String value;
  final ValueChanged<String> onChanged;

  @override
  State<_ToolbarTextField> createState() => _ToolbarTextFieldState();
}

class _ToolbarTextFieldState extends State<_ToolbarTextField> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.value);
  }

  @override
  void didUpdateWidget(covariant _ToolbarTextField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.fieldKey != widget.fieldKey ||
        (oldWidget.value != widget.value && _controller.text != widget.value)) {
      _controller.value = TextEditingValue(
        text: widget.value,
        selection: TextSelection.collapsed(offset: widget.value.length),
      );
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FTextField(
    key: widget.inputKey,
    size: FTextFieldSizeVariant.sm,
    label: Text(widget.label),
    control: FTextFieldControl.managed(
      controller: _controller,
      onChange: (value) {
        if (value.text != widget.value) widget.onChanged(value.text);
      },
    ),
  );
}
