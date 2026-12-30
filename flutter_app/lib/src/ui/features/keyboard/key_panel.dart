import 'package:material_ui/material_ui.dart';

import '../../app_icons.dart';
import '../../components/components.dart';
import 'editor_parts.dart';
import 'key_commands.dart';
import 'keyboard_draft.dart';

enum KeyTab { show, act, hold, more }

/// Runs a change of the draft and draws the page anew.
typedef DraftEdit = void Function(void Function() change);

/// The settings of the selected key.
class KeyPanel extends StatelessWidget {
  const KeyPanel({
    super.key,
    required this.draft,
    required this.edit,
    required this.tab,
    required this.onTab,
    required this.open,
    required this.onOpen,
    this.tools = const [],
    required this.withActions,
    this.flickKeysEnabled = true,
  });

  final KeyboardDraft draft;
  final DraftEdit edit;
  final KeyTab tab;
  final ValueChanged<KeyTab> onTab;

  /// The command whose fields are open. One at a time.
  final String? open;
  final ValueChanged<String?> onOpen;

  /// Buttons to move, add and delete the key.
  final List<Widget> tools;

  /// Off on a wide page: the actions have their own place below the stage.
  final bool withActions;

  /// Whether downward flicks repeat the long-press action on the phone.
  final bool flickKeysEnabled;

  String _shared(String label) => draft.shared ? '$label（中英共用）' : label;

  @override
  Widget build(BuildContext context) {
    final key = draft.key;
    if (key == null) {
      return const AppCard(
        children: [EmptyState(icon: AppIcons.pointer, title: '点击键盘任意按键开始编辑')],
      );
    }
    final (row, column) = draft.selected!;
    final tabs = {
      KeyTab.show: '显示',
      if (withActions) KeyTab.act: '动作',
      KeyTab.hold: '长按候选',
      KeyTab.more: '槽位助记',
    };
    final shown = tabs.containsKey(tab) ? tab : KeyTab.show;
    final palette = AppPalette.of(context);
    return SurfaceCard(
      key: const ValueKey('keyboard-key-inspector'),
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(vertical: AppSpace.s16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: AppSpace.s12,
            children: [
              Padding(
                padding: EdgeInsets.only(
                  left: AppSpace.s16,
                  right: tools.isEmpty ? AppSpace.s16 : AppSpace.s4,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Semantics(
                            header: true,
                            child: Text(
                              '第 ${row + 1} 行 · 第 ${column + 1} 键'
                              '「${key['label'] ?? ''}」',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: AppType.title,
                            ),
                          ),
                          Text(
                            '行内 ${draft.rows[row].length} 键',
                            style: AppType.caption.copyWith(
                              color: palette.muted,
                            ),
                          ),
                        ],
                      ),
                    ),
                    ...tools,
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: AppSpace.s16),
                child: Segmented<KeyTab>(
                  key: const ValueKey('inspector-tabs'),
                  label: '按键设置',
                  full: true,
                  options: tabs,
                  value: shown,
                  onChanged: onTab,
                ),
              ),
            ],
          ),
        ),
        ...switch (shown) {
          KeyTab.show => [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpace.s16,
                0,
                AppSpace.s16,
                AppSpace.s16,
              ),
              child: _faces(key),
            ),
            Container(height: 1, color: palette.line),
            ..._withInsetDividers(palette, _looks(key)),
          ],
          KeyTab.act => commandRowList(
            palette,
            actionRows(
              draft: draft,
              edit: edit,
              open: open,
              onOpen: onOpen,
              flickKeysEnabled: flickKeysEnabled,
            ),
          ),
          KeyTab.hold => _alternates(palette),
          KeyTab.more => [
            _slots(key),
            Container(height: 1, color: palette.line),
            _mnemonic(key),
            Container(height: 1, color: palette.line),
            _symbols(key),
            ..._symbolHeight(key),
          ],
        },
      ],
    );
  }

  // ------------------------------------------------------------------- 显示

  Widget _faces(Map<String, dynamic> key) {
    final scope = draft.scope;
    final isSymbolLayer =
        draft.layer == 'symbols' || draft.layer.startsWith('symbols_');
    final rawAction = KeyboardDraft.commandOf(key['action']);
    final rawAsciiAction = KeyboardDraft.commandOf(key['asciiAction']);
    final keyValue =
        (key['value'] as String?) ?? (key['label'] as String?) ?? '';
    final hasBlockingAction = draft.english && !draft.ownEnglishLayer
        ? rawAsciiAction != null
        : draft.english && draft.ownEnglishLayer
        ? (rawAsciiAction != null || rawAction != null)
        : isExplicitAction(rawAction, keyValue);
    return FieldGrid(
      children: [
        DraftField(
          scope: '$scope-label',
          inputKey: const ValueKey('key-label-input'),
          label: '键面文字',
          value: (draft.value('label') as String?) ?? '',
          onChanged: (text) => edit(() => draft.setValue('label', text)),
        ),
        if (!hasBlockingAction)
          DraftField(
            scope: '$scope-value',
            inputKey: const ValueKey('key-value-input'),
            label: '输入值',
            value: (draft.value('value') as String?) ?? '',
            onChanged: (text) => edit(() => draft.setValue('value', text)),
          ),
        for (final (field, label, name) in [
          ('hint', _shared('上提示'), 'hint'),
          ('bottomHint', _shared('下提示'), 'bottom-hint'),
          if (!draft.english && !isSymbolLayer && !hasBlockingAction)
            ('rimeValue', 'Rime 编码值', 'rime'),
        ])
          DraftField(
            scope: '$scope-$field',
            inputKey: ValueKey('key-$name-input'),
            label: label,
            value: (key[field] as String?) ?? '',
            onChanged: (text) => edit(() => draft.setKey(field, text)),
          ),
      ],
    );
  }

  static double _safeGap(Object? raw) =>
      raw is num && raw.isFinite && raw > 0 && raw <= 3.0
      ? raw.toDouble()
      : 0.0;

  List<Widget> _looks(Map<String, dynamic> key) {
    final weight = ((key['weight'] as num?)?.toDouble() ?? 1).clamp(.5, 6.0);
    final gapLeft = _safeGap(key['gapLeft']);
    final gapRight = _safeGap(key['gapRight']);
    final rows = ((key['rowSpan'] as num?)?.toInt() ?? 1).clamp(1, 8);
    final tapType =
        resolveTapCommand(key, english: draft.english, layer: draft.layer)['type']
            as String?;
    final fnActionType = functionIconActionTypes.contains(tapType)
        ? tapType
        : [key['action'], key['asciiAction']]
              .whereType<Map>()
              .map((a) => a['type'] as String?)
              .firstWhere(
                functionIconActionTypes.contains,
                orElse: () => null,
              );
    final hasIcon = fnActionType != null;
    final supportsOutlineFilled =
        fnActionType == 'shift' || fnActionType == 'backspace';
    final rawLabel = (draft.value('label') as String?) ?? '';
    final rawIcon = key['icon'] as String?;
    final displayedIcon = switch (rawIcon) {
      'label' => 'label',
      'outline' || 'filled' when supportsOutlineFilled => rawIcon!,
      null when hasIcon && !isDefaultFunctionKeyLabel(fnActionType, rawLabel) =>
        'label',
      _ => '',
    };
    return [
      SettingTile.stacked(
        below: AppSlider(
          key: const ValueKey('key-weight'),
          label: _shared('键宽权重'),
          value: weight,
          min: .5,
          max: 6,
          step: .1,
          format: _short,
          onChanged: (value) {
            final rounded = (value * 100).round() / 100;
            edit(() => draft.setKey('weight', rounded == 1 ? null : rounded));
          },
        ),
      ),
      for (final (field, id, label, current) in [
        ('gapLeft', 'key-gap-left', '左侧留白', gapLeft),
        ('gapRight', 'key-gap-right', '右侧留白', gapRight),
      ])
        SettingTile.stacked(
          below: AppSlider(
            key: ValueKey(id),
            label: _shared(label),
            value: current,
            min: 0,
            max: 3,
            step: .1,
            format: _short,
            onChanged: (value) {
              final rounded = (value * 100).round() / 100;
              edit(() => draft.setKey(field, rounded <= 0 ? null : rounded));
            },
          ),
        ),
      SettingTile(
        label: _shared('跨行数'),
        control: AppSelect<int>(
          key: const ValueKey('key-row-span'),
          label: _shared('跨行数'),
          options: {for (var n = 1; n <= 8; n++) n: '$n 行'},
          value: rows,
          onChanged: (value) =>
              edit(() => draft.setKey('rowSpan', value == 1 ? null : value)),
        ),
      ),
      SettingTile(
        label: _shared('外观风格'),
        control: Segmented<String>(
          key: const ValueKey('key-style'),
          label: _shared('外观风格'),
          options: const {'': '默认', 'accent': '强调色'},
          value: (key['style'] as String?) ?? '',
          onChanged: (value) => edit(() => draft.setKey('style', value)),
        ),
      ),
      SettingTile(
        label: _shared('配色分组'),
        control: AppSelect<String>(
          key: const ValueKey('key-group'),
          label: _shared('配色分组'),
          options: {'': '默认', for (final name in draft.groups) name: name},
          value: (key['group'] as String?) ?? '',
          placeholder: (key['group'] as String?) ?? '',
          onChanged: (value) => edit(() => draft.setKey('group', value)),
        ),
      ),
      if (hasIcon)
        SettingTile(
          label: _shared('功能键图标'),
          control: AppSelect<String>(
            key: const ValueKey('key-icon-select'),
            label: _shared('功能键图标'),
            options: supportsOutlineFilled
                ? const {
                    '': '默认',
                    'outline': '线框',
                    'filled': '实心',
                    'label': '键面文字',
                  }
                : const {'': '默认', 'label': '键面文字'},
            value: displayedIcon,
            onChanged: (value) => edit(() {
              draft.setKey('icon', value);
              if (value.isEmpty &&
                  !isDefaultFunctionKeyLabel(fnActionType, rawLabel)) {
                draft.setValue('label', '');
              }
            }),
          ),
        ),
    ];
  }

  static String _short(double value) =>
      value.toStringAsFixed(2).replaceFirst(RegExp(r'\.?0+$'), '');

  // --------------------------------------------------------------- 长按候选

  List<Widget> _alternates(AppPalette palette) {
    final items = [
      if (draft.value('alternates') case final List list)
        for (final item in list)
          if (item is Map) Map<String, dynamic>.from(item),
    ];
    void save(List<Map<String, dynamic>> next, {String? open}) {
      edit(() => draft.setValue('alternates', next));
      onOpen(open);
    }

    Widget addButton({required bool block}) => AppButton(
      '添加候选',
      key: const ValueKey('alt-add'),
      icon: AppIcons.plus,
      block: block,
      onPress: () => save([
        ...items,
        {
          'label': '★',
          'action': {'type': 'input', 'value': '★'},
        },
      ], open: 'alt-${items.length}'),
    );
    if (items.isEmpty) {
      return [
        EmptyState(
          icon: AppIcons.handFinger,
          title: '未配置长按候选',
          actions: [addButton(block: false)],
        ),
      ];
    }
    return [
      ...commandRowList(palette, [
        for (final (index, item) in items.indexed)
          _alternate(items, index, item, save),
      ]),
      Container(height: 1, color: palette.line),
      Padding(
        padding: const EdgeInsets.all(AppSpace.s16),
        child: addButton(block: true),
      ),
    ];
  }

  CommandRow _alternate(
    List<Map<String, dynamic>> items,
    int index,
    Map<String, dynamic> item,
    void Function(List<Map<String, dynamic>> next, {String? open}) save,
  ) {
    final path = 'alt-$index';
    final label = (item['label'] as String?) ?? '';
    // Older files say what a candidate types without a command.
    final value = (item['value'] as String?) ?? label;
    final rime = (item['rimeValue'] as String?) ?? '';
    final action = KeyboardDraft.commandOf(item['action']);
    final command = ((action?['type'] as String?) ?? '').isNotEmpty
        ? action
        : {
            'type': rime.isEmpty ? 'input' : 'rimeInput',
            'value': rime.isEmpty ? value : rime,
            if (rime.isNotEmpty) 'fallbackValue': value,
          };
    void replace(Map<String, dynamic> next) =>
        save([...items]..[index] = next, open: path);
    void move(int to) => save(
      [...items]
        ..removeAt(index)
        ..insert(to, item),
      open: 'alt-$to',
    );

    return CommandRow(
      key: ValueKey('alt-row-$index'),
      label: label.isEmpty ? '候选' : label,
      open: open == path,
      onOpen: () => onOpen(open == path ? null : path),
      fields: CommandFields(
        scope: '${draft.scope}-$path',
        choices: keyChoices(draft),
        command: command,
        fallback: true,
        onChanged: (command) => replace(
          {...item, 'action': command}
            ..remove('value')
            ..remove('rimeValue'),
        ),
      ),
      head: DraftField(
        scope: '${draft.scope}-$path-label',
        inputKey: ValueKey('alt-label-$index'),
        label: '显示值',
        value: label,
        onChanged: (text) => replace({...item, 'label': text}),
      ),
      foot: Row(
        spacing: AppSpace.s8,
        children: [
          AppIconButton(
            AppIcons.chevronUp,
            key: ValueKey('alt-up-$index'),
            label: '上移候选',
            onPress: index == 0 ? null : () => move(index - 1),
          ),
          AppIconButton(
            AppIcons.chevronDown,
            key: ValueKey('alt-down-$index'),
            label: '下移候选',
            onPress: index == items.length - 1 ? null : () => move(index + 1),
          ),
          const Spacer(),
          AppIconButton(
            AppIcons.trash,
            key: ValueKey('alt-delete-$index'),
            label: '删除候选',
            onPress: () => save([...items]..removeAt(index)),
          ),
        ],
      ),
    );
  }

  // --------------------------------------------------------------- 槽位助记

  Widget _part(
    String title,
    List<Widget> children, {
    Widget? trailing,
    double topPadding = AppSpace.s16,
  }) => Padding(
    padding: EdgeInsets.fromLTRB(
      AppSpace.s16,
      topPadding,
      AppSpace.s16,
      AppSpace.s16,
    ),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s12,
      children: [
        ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 32),
          child: Row(
            spacing: AppSpace.s8,
            children: [
              Expanded(
                child: Semantics(
                  header: true,
                  child: Text(title, style: AppType.strong),
                ),
              ),
              ?trailing,
            ],
          ),
        ),
        ...children,
      ],
    ),
  );

  Widget _slots(Map<String, dynamic> key) {
    final slots = key['slots'] is Map ? key['slots'] as Map : const {};
    Widget field(String field, String label) => DraftField(
      scope: '${draft.scope}-slot-$field',
      inputKey: ValueKey('slot-$field'),
      label: label,
      value: (slots[field] as String?) ?? '',
      onChanged: (text) => edit(() => draft.setPart('slots', field, text)),
    );
    return _part(
      _shared('多槽位显示'),
      topPadding: 0,
      [
        FieldGrid(
          columns: 3,
          minWidth: 88,
          children: [
            field('topLeft', '左上'),
            field('topCenter', '中上'),
            field('topRight', '右上'),
          ],
        ),
        FieldGrid(
          columns: 2,
          children: [
            field('centerLeft', '中左'),
            field('centerRight', '中右'),
          ],
        ),
        FieldGrid(
          columns: 2,
          children: [field('labelSub', '副标题'), field('bottomCenter', '底部文字')],
        ),
      ],
    );
  }

  Widget _mnemonic(Map<String, dynamic> key) {
    final mnemonic = key['mnemonic'] is Map ? key['mnemonic'] as Map : const {};
    Widget field(
      String field,
      String label, {
      required String value,
      Object? Function(String text)? parse,
    }) => DraftField(
      scope: '${draft.scope}-mnemonic-$field',
      inputKey: ValueKey('mnemonic-$field'),
      label: label,
      value: value,
      onChanged: (text) => edit(
        () => draft.setPart('mnemonic', field, parse?.call(text) ?? text),
      ),
    );
    return _part('键面助记', [
      FieldGrid(
        columns: 2,
        children: [
          field('top', '顶部助记', value: (mnemonic['top'] as String?) ?? ''),
          field(
            'topBadge',
            '角标',
            value: (mnemonic['topBadge'] as String?) ?? '',
          ),
        ],
      ),
      field(
        'bottomLines',
        '底部助记行（用 | 分隔多行）',
        value: ((mnemonic['bottomLines'] as List?) ?? const []).join(' | '),
        parse: (text) => [
          for (final line in text.split('|'))
            if (line.trim().isNotEmpty) line.trim(),
        ],
      ),
    ]);
  }

  List<Map<String, dynamic>> _stack(Map<String, dynamic> key) => [
    if (key['stack'] case final List list)
      for (final item in list)
        if (item is Map) Map<String, dynamic>.from(item),
  ];

  Widget _symbols(Map<String, dynamic> key) {
    final stack = _stack(key);
    void save(List<Map<String, dynamic>> next) =>
        edit(() => draft.setKey('stack', next.isEmpty ? null : next));
    String readStackField(Map<String, dynamic> item, String field) {
      if (!draft.english) return (item[field] as String?) ?? '';
      final asciiField = field == 'label' ? 'asciiLabel' : 'asciiValue';
      final own = item[asciiField] as String?;
      if (draft.ownEnglishLayer) return own ?? (item[field] as String?) ?? '';
      return (own != null && own.isNotEmpty)
          ? own
          : ((item[field] as String?) ?? '');
    }

    Map<String, dynamic> writeStackField(
      Map<String, dynamic> item,
      String field,
      String text,
    ) {
      final updated = Map<String, dynamic>.from(item);
      final asciiField = field == 'label' ? 'asciiLabel' : 'asciiValue';
      if (draft.ownEnglishLayer) {
        updated.remove(asciiField);
        updated[field] = text;
      } else if (draft.english) {
        if (text.isEmpty) {
          updated.remove(asciiField);
        } else {
          updated[asciiField] = text;
        }
      } else {
        if (field == 'value') {
          final oldValue =
              (item['value'] as String?) ?? (item['label'] as String?) ?? '';
          if (updated['rimeValue'] == oldValue) {
            updated.remove('rimeValue');
          }
          final rawAction = KeyboardDraft.commandOf(updated['action']);
          if (rawAction != null && !isExplicitAction(rawAction, oldValue)) {
            updated.remove('action');
          }
        }
        updated[field] = text;
      }
      return updated;
    }

    return _part(
      '常用符号栏 · ${stack.length} 项',
      trailing: AppButton(
        '添加符号',
        key: const ValueKey('stack-add'),
        icon: AppIcons.plus,
        onPress: () => save([
          ...stack,
          {'label': '，', 'value': '，'},
        ]),
      ),
      [
        for (final (index, item) in stack.indexed)
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            spacing: AppSpace.s8,
            children: [
              for (final (field, label) in const [
                ('label', '显示文字'),
                ('value', '输入内容'),
              ])
                Expanded(
                  child: DraftField(
                    scope: '${draft.scope}-stack-$index-${stack.length}-$field',
                    inputKey: ValueKey('stack-$field-$index'),
                    label: label,
                    // The first line names the two columns.
                    hideLabel: index > 0,
                    value: readStackField(item, field),
                    onChanged: (text) => save(
                      [...stack]..[index] = writeStackField(item, field, text),
                    ),
                  ),
                ),
              AppIconButton(
                AppIcons.trash,
                key: ValueKey('stack-delete-$index'),
                label: '删除符号 ${item['label'] ?? ''}',
                onPress: () => save([...stack]..removeAt(index)),
              ),
            ],
          ),
      ],
    );
  }

  List<Widget> _symbolHeight(Map<String, dynamic> key) {
    if (_stack(key).isEmpty) return const [];
    final height = key['stackItemHeight'];
    return [
      SettingTile(
        label: '自定义符号项高度',
        control: AppSwitch(
          key: const ValueKey('stack-custom-height'),
          label: '自定义符号项高度',
          value: height is num,
          onChanged: (on) =>
              edit(() => draft.setKey('stackItemHeight', on ? 40 : null)),
        ),
      ),
      if (height is num)
        SettingTile.stacked(
          below: AppSlider(
            label: '每项高度',
            value: height.toDouble().clamp(24, 96),
            min: 24,
            max: 96,
            format: (value) => '${value.round()} dp',
            onChanged: (value) =>
                edit(() => draft.setKey('stackItemHeight', value.round())),
          ),
        ),
    ];
  }
}

/// A rounded surface card for panel sections with explicit divider control.
class SurfaceCard extends StatelessWidget {
  const SurfaceCard({super.key, required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Container(
      decoration: AppDecoration(
        color: palette.surfaceFill,
        border: palette.line,
        highlight: palette.highlight,
        radius: AppRadius.lg,
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(
          AppRadius.lg - AppDecoration.borderWidth,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        ),
      ),
    );
  }
}

List<Widget> _withInsetDividers(AppPalette palette, List<Widget> children) => [
  for (final (index, child) in children.indexed)
    index == 0
        ? child
        : Stack(
            children: [
              child,
              Positioned(
                left: AppSpace.s16,
                right: AppSpace.s16,
                top: 0,
                height: 1,
                child: ColoredBox(color: palette.line),
              ),
            ],
          ),
];

/// Places inset hairlines between closed rows and edge-to-edge hairlines after
/// an open [CommandRow], matching `.kb-open + .k-row`.
List<Widget> commandRowList(AppPalette palette, List<CommandRow> rows) => [
  for (var i = 0; i < rows.length; i++)
    if (i == 0)
      rows[i]
    else
      Stack(
        children: [
          rows[i],
          Positioned(
            left: rows[i - 1].open ? 0 : AppSpace.s16,
            right: rows[i - 1].open ? 0 : AppSpace.s16,
            top: 0,
            height: 1,
            child: ColoredBox(color: palette.line),
          ),
        ],
      ),
];

CommandChoices keyChoices(KeyboardDraft draft) => CommandChoices.forKeys({
  for (final layer in draft.layers) layer: layerLabel(layer),
});

/// What a press, a long press and each swipe on the key do.
List<CommandRow> actionRows({
  required KeyboardDraft draft,
  required DraftEdit edit,
  required String? open,
  required ValueChanged<String?> onOpen,
  bool flickKeysEnabled = true,
}) {
  final key = draft.key;
  if (key == null) return const [];
  final choices = keyChoices(draft);
  final effectiveTap = effectiveKeyCommand(
    key,
    KeyGesture.tap,
    english: draft.english,
    layer: draft.layer,
    flickKeysEnabled: flickKeysEnabled,
  );
  final tapType = effectiveTap?['type'] as String?;
  final isBackspace = tapType == 'backspace';
  final isSpace = tapType == 'space';
  CommandRow row(
    String field,
    String label,
    IconData icon, {
    String says = '无',
    String? summary,
    String none = '无',
    required Map<String, dynamic>? command,
    required ValueChanged<Map<String, dynamic>?> onChanged,
  }) => CommandRow(
    key: ValueKey('key-command-$field'),
    label: label,
    icon: icon,
    says: says,
    summary: summary,
    open: open == field,
    onOpen: () => onOpen(open == field ? null : field),
    fields: CommandFields(
      scope: '${draft.scope}-$field',
      choices: choices,
      command: command,
      none: none,
      fallback: true,
      onChanged: onChanged,
    ),
  );
  // Space and backspace keep their built-in horizontal drags.
  final horizontal = !isSpace && !isBackspace;
  final effectiveLongPress = effectiveKeyCommand(
    key,
    KeyGesture.longPress,
    english: draft.english,
    layer: draft.layer,
    flickKeysEnabled: flickKeysEnabled,
  );
  return [
    row(
      'action',
      draft.english ? '英文主动作' : '主动作',
      AppIcons.pointer,
      says: '跟随默认',
      summary: choices.describe(effectiveTap, none: '无'),
      none: '无 / 跟随默认',
      command: draft.command('action'),
      onChanged: (command) => edit(() => draft.setValue('action', command)),
    ),
    row(
      'longPress',
      '长按动作',
      AppIcons.handFinger,
      says: isBackspace ? '连续删除' : '无',
      summary: choices.describe(
        effectiveLongPress,
        none: isBackspace ? '连续删除' : '无',
      ),
      command: draft.command('longPress'),
      onChanged: (command) => edit(() => draft.setValue('longPress', command)),
    ),
    for (final (field, label, icon, gesture) in [
      ('swipeUp', '上滑动作', AppIcons.chevronUp, KeyGesture.swipeUp),
      ('swipeDown', '下滑动作', AppIcons.chevronDown, KeyGesture.swipeDown),
      if (horizontal) ...[
        ('swipeLeft', '左滑动作', AppIcons.chevronLeft, KeyGesture.swipeLeft),
        ('swipeRight', '右滑动作', AppIcons.chevronRight, KeyGesture.swipeRight),
      ],
    ])
      row(
        field,
        draft.shared ? '$label（中英共用）' : label,
        icon,
        summary: choices.describe(
          effectiveKeyCommand(
            key,
            gesture,
            english: draft.english,
            layer: draft.layer,
            flickKeysEnabled: flickKeysEnabled,
          ),
          none: '无',
        ),
        command: KeyboardDraft.commandOf(key[field]),
        onChanged: (command) => edit(() => draft.setSwipe(field, command)),
      ),
  ];
}
