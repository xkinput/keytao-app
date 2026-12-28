import 'package:flutter/services.dart';
import 'package:forui/forui.dart' show FFocusedOutline;
import 'package:material_ui/material_ui.dart';

import '../../components/components.dart';
import '../../components/controls.dart' show focusRing;
import 'switch_keys.dart';

/// Records the key that switches between Chinese and English. Null when
/// cancelled, `schema` to follow the scheme again.
Future<String?> showEnglishSwitchKeyDialog(
  BuildContext context, {
  required String currentKey,
  required bool isMacOs,
  List<String> schemaKeys = const [],
  Map<String, String> takenKeys = const {},
}) {
  final alt = isMacOs ? 'Option' : 'Alt';
  return _record(
    context,
    (_) => _KeyRecorder(
      title: '录制切换中英键',
      help:
          '直接按下并松开单个修饰键（左/右 Shift、Control、$alt'
          '${isMacOs ? '' : '、Caps Lock'}），'
          '或按下组合键（如 Ctrl+Space、$alt+Space、F2）。',
      current: currentKey,
      byScheme: formatSchemaEnglishSwitchKeys(schemaKeys, isMacOs: isMacOs),
      isMacOs: isMacOs,
      single: true,
      takenKeys: takenKeys,
      label: (key) =>
          englishSwitchKeyLabel(key, isMacOs: isMacOs, schemaKeys: schemaKeys),
    ),
  );
}

/// Records the shortcut of the scheme menu. `disabled` frees the shortcut.
Future<String?> showSwitcherHotkeyDialog(
  BuildContext context, {
  required String currentKey,
  required bool isMacOs,
  List<String> schemaKeys = const [],
  Map<String, String> takenKeys = const {},
}) {
  final alt = isMacOs ? 'Option' : 'Alt';
  return _record(
    context,
    (_) => _KeyRecorder(
      title: '录制方案选单快捷键',
      help:
          '按下功能键（如 F4、F8）或组合键（如 Ctrl+`、Ctrl+Shift+`、$alt+`），'
          '或点击「禁用」释放快捷键。',
      current: currentKey,
      byScheme: formatSchemaSwitcherHotkeys(schemaKeys, isMacOs: isMacOs),
      isMacOs: isMacOs,
      single: false,
      takenKeys: takenKeys,
      label: (key) =>
          switcherHotkeyLabel(key, isMacOs: isMacOs, schemaKeys: schemaKeys),
    ),
  );
}

/// Records a desktop AI action shortcut.
Future<String?> showAiShortcutDialog(
  BuildContext context, {
  required String title,
  required String currentKey,
  required String defaultKey,
  bool isMacOs = false,
  Map<String, String> takenKeys = const {},
}) => _record(
  context,
  (_) => _KeyRecorder(
    title: title,
    help:
        '按下功能键（如 F8）或组合键（如 ${aiShortcutLabel(defaultKey, isMacOs: isMacOs).replaceAll(' + ', '+')}），'
        '或点击「禁用」关闭快捷键。',
    current: currentKey,
    isMacOs: isMacOs,
    single: false,
    resetValue: defaultKey,
    resetLabel: '恢复默认',
    takenKeys: takenKeys,
    label: (key) => aiShortcutLabel(key, isMacOs: isMacOs),
  ),
);

Future<String?> _record(BuildContext context, WidgetBuilder builder) {
  FocusManager.instance.primaryFocus?.unfocus();
  return showAppDialog<String>(context, builder: builder);
}

class _KeyRecorder extends StatefulWidget {
  const _KeyRecorder({
    required this.title,
    required this.help,
    required this.current,
    this.byScheme,
    required this.isMacOs,
    required this.single,
    this.resetValue = 'schema',
    this.resetLabel = '恢复跟随方案',
    this.takenKeys = const {},
    required this.label,
  });

  final String title;
  final String help;
  final String current;
  final String? byScheme;
  final bool isMacOs;

  /// Takes a modifier alone, and cannot be switched off.
  final bool single;
  final String resetValue;
  final String resetLabel;
  final Map<String, String> takenKeys;
  final String Function(String key) label;

  @override
  State<_KeyRecorder> createState() => _KeyRecorderState();
}

class _KeyRecorderState extends State<_KeyRecorder> {
  final _focus = FocusNode(debugLabel: 'key recorder');
  String? _captured;
  String? _pendingModifier;
  String? _hint;

  static final _functionKey = RegExp(r'^F([1-9]|1[0-2])$');

  @override
  void initState() {
    super.initState();
    _focus.addListener(_left);
  }

  /// The release of a modifier that is still down goes to what has the focus
  /// then.
  void _left() {
    if (_focus.hasFocus || _pendingModifier == null) return;
    setState(() => _pendingModifier = null);
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  void _refuse(String hint) => setState(() {
    _pendingModifier = null;
    _hint = hint;
  });

  KeyEventResult _handleKey(FocusNode _, KeyEvent event) {
    final key = event.logicalKey;
    final hardware = HardwareKeyboard.instance;
    final down = event is KeyDownEvent;
    final ctrl = hardware.isControlPressed;
    final alt = hardware.isAltPressed;
    final shift = hardware.isShiftPressed;
    // Alone they leave the dialog or go to its buttons.
    if (!ctrl &&
        !alt &&
        !hardware.isMetaPressed &&
        (key == LogicalKeyboardKey.escape || key == LogicalKeyboardKey.tab)) {
      return KeyEventResult.ignored;
    }

    if (isMetaKey(key) || hardware.isMetaPressed) {
      if (down) _refuse('不支持 Command / Win 系统保留键');
      return KeyEventResult.handled;
    }

    if (widget.single && widget.isMacOs && key == LogicalKeyboardKey.capsLock) {
      if (down) _refuse('macOS 下 Caps Lock 由系统输入法切换管理，请选择其它按键');
      return KeyEventResult.handled;
    }

    final modifier = modifierPresetForLogicalKey(key, isMacOs: widget.isMacOs);
    if (modifier != null || key == LogicalKeyboardKey.capsLock) {
      if (widget.single) _handleModifier(event, modifier!);
      return KeyEventResult.handled;
    }

    if (!down) return KeyEventResult.handled;

    _pendingModifier = null;
    final altName = widget.isMacOs ? 'Option' : 'Alt';
    final token = rimeKeyTokenForLogicalKey(key);
    if (token == null) {
      _refuse(
        widget.single
            ? '暂不支持该按键，请改用修饰键或 Ctrl / $altName 组合键'
            : '暂不支持该按键，请使用功能键或 Ctrl / $altName 组合键',
      );
      return KeyEventResult.handled;
    }
    final isFunctionKey = _functionKey.hasMatch(token);
    final isShiftSafe =
        shift && !ctrl && !alt && (token == 'space' || isFunctionKey);
    if (!ctrl && !alt && !isShiftSafe && !isFunctionKey) {
      _refuse(
        widget.single
            ? '请轻按单个修饰键，或使用 Ctrl / $altName 组合键、Shift+空格、F1–F12'
            : '请使用 Ctrl / $altName 组合键、Shift+空格 或功能键 F1–F12',
      );
      return KeyEventResult.handled;
    }
    final isReserved =
        (ctrl && !alt && !shift && token == 'space') ||
        (ctrl && !alt && shift && token == 'Escape') ||
        (ctrl && alt && !shift && token == 'Delete') ||
        (alt && const {'F4', 'Tab', 'Escape', 'space'}.contains(token));
    if (!widget.single && isReserved) {
      _refuse('不支持系统保留快捷键');
      return KeyEventResult.handled;
    }
    final candidate = [
      if (ctrl) 'Control',
      if (alt) 'Alt',
      if (shift) 'Shift',
      token,
    ].join('+');
    final normalized = normalizeShortcutChord(candidate);
    if (normalized != null) {
      if (widget.takenKeys[normalized] case final owner?) {
        _refuse('已用于「$owner」');
        return KeyEventResult.handled;
      }
    }
    setState(() {
      _captured = candidate;
      _hint = null;
    });
    return KeyEventResult.handled;
  }

  /// A modifier counts when it is released with no other key in between.
  void _handleModifier(KeyEvent event, String modifier) {
    final hardware = HardwareKeyboard.instance;
    if (event is KeyDownEvent) {
      final otherPressed =
          (modifier.startsWith('Shift') &&
              (hardware.isControlPressed || hardware.isAltPressed)) ||
          (modifier.startsWith('Control') &&
              (hardware.isShiftPressed || hardware.isAltPressed)) ||
          (modifier.startsWith('Alt') &&
              (hardware.isShiftPressed || hardware.isControlPressed));
      setState(() {
        _pendingModifier = otherPressed ? null : modifier;
        _hint = null;
      });
    } else if (event is KeyUpEvent && _pendingModifier == modifier) {
      setState(() {
        _captured = modifier;
        _pendingModifier = null;
        _hint = null;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final shown = _captured ?? widget.current;
    return DialogPane(
      title: widget.title,
      actions: [
        if (shown != widget.resetValue)
          AppButton(
            widget.resetLabel,
            rank: ButtonRank.ghost,
            onPress: () {
              final normalized = normalizeShortcutChord(widget.resetValue);
              if (normalized != null) {
                if (widget.takenKeys[normalized] case final owner?) {
                  _refuse('已用于「$owner」');
                  return;
                }
              }
              Navigator.pop(context, widget.resetValue);
            },
          ),
        if (!widget.single && shown != 'disabled')
          AppButton(
            '禁用',
            rank: ButtonRank.ghost,
            onPress: () => Navigator.pop(context, 'disabled'),
          ),
        AppButton('取消', onPress: () => Navigator.pop(context)),
        AppButton(
          '确定',
          rank: ButtonRank.primary,
          onPress: _captured == null
              ? null
              : () => Navigator.pop(context, _captured),
        ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(widget.help),
          const SizedBox(height: AppSpace.s16),
          Focus(
            focusNode: _focus,
            autofocus: true,
            onKeyEvent: _handleKey,
            child: ListenableBuilder(
              listenable: _focus,
              builder: (context, child) => FFocusedOutline(
                focused: _focus.hasFocus,
                style: focusRing(context, AppRadius.md),
                child: child!,
              ),
              child: GestureDetector(
                onTap: _focus.requestFocus,
                child: _capture(palette),
              ),
            ),
          ),
          const SizedBox(height: AppSpace.s8),
          Semantics(
            liveRegion: true,
            child: Text(
              _hint ?? '',
              style: AppType.caption.copyWith(color: palette.error),
            ),
          ),
        ],
      ),
    );
  }

  Widget _capture(AppPalette palette) {
    final captured = _pendingModifier == null ? _captured : null;
    final current = widget.current == 'schema'
        ? (widget.byScheme ?? '跟随方案')
        : widget.label(widget.current);
    final text = _pendingModifier != null
        ? '松开以确认 ${widget.label(_pendingModifier!)}'
        : captured != null
        ? widget.label(captured)
        : '等待按键…（当前：$current）';
    return Semantics(
      container: true,
      liveRegion: true,
      label: text,
      excludeSemantics: true,
      child: Container(
        constraints: const BoxConstraints(minHeight: 96),
        padding: const EdgeInsets.all(AppSpace.s16),
        alignment: Alignment.center,
        decoration: AppDecoration(
          color: palette.fieldFill,
          border: captured == null ? palette.controlBorder : palette.accentUi,
          radius: AppRadius.md,
        ),
        child: captured == null
            ? Text(
                text,
                textAlign: TextAlign.center,
                style: _pendingModifier == null
                    ? AppType.body.copyWith(color: palette.muted)
                    : AppType.strong,
              )
            : _keyCaps(palette, text.split(' + ')),
      ),
    );
  }

  Widget _keyCaps(AppPalette palette, List<String> keys) => Wrap(
    alignment: WrapAlignment.center,
    crossAxisAlignment: WrapCrossAlignment.center,
    spacing: AppSpace.s8,
    runSpacing: AppSpace.s8,
    children: [
      for (final (index, key) in keys.indexed) ...[
        if (index > 0)
          Text('+', style: AppType.body.copyWith(color: palette.muted)),
        Container(
          constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
          padding: const EdgeInsets.symmetric(horizontal: AppSpace.s12),
          decoration: AppDecoration(
            color: palette.thumbFill,
            highlight: palette.highlight,
            shadows: palette.shadowThumb,
            radius: AppRadius.sm,
          ),
          child: Center(
            widthFactor: 1,
            heightFactor: 1,
            child: Text(key, style: AppType.title),
          ),
        ),
      ],
    ],
  );
}
