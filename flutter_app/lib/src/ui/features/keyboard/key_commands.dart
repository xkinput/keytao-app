import 'package:material_ui/material_ui.dart';

import '../../app_icons.dart';
import '../../components/components.dart';
import 'editor_parts.dart';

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
  final bool open;
  final VoidCallback onOpen;
  final CommandFields fields;
  final Widget? head, foot;

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      MergeSemantics(
        child: Semantics(
          expanded: open,
          child: SettingTile.action(
            icon: icon,
            label: label,
            value: fields.choices.describe(fields.command, none: says),
            endIcon: open ? AppIcons.chevronUp : AppIcons.chevronDown,
            onPress: onOpen,
          ),
        ),
      ),
      if (open)
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpace.s16,
            AppSpace.s4,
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
