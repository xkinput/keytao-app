import 'package:flutter/services.dart';
import 'package:forui/forui.dart' show FFocusedOutline;
import 'package:material_ui/material_ui.dart';

import '../../components/components.dart';
import '../../components/controls.dart' show focusRing;
import 'switch_keys.dart';

export 'switch_keys.dart' hide isMetaKey;

/// 录制切换中英键: one modifier key, or a combination.
Future<String?> showEnglishSwitchKeyDialog(
  BuildContext context, {
  required String currentKey,
  required bool isMacOs,
  List<String> schemaKeys = const [],
}) {
  final alt = isMacOs ? 'Option' : 'Alt';
  return _record(
    context,
    title: '录制切换中英键',
    help:
        '直接按下并松开单个修饰键（左/右 Shift、Control、$alt'
        '${isMacOs ? '' : '、Caps Lock'}），'
        '或按下组合键（如 Ctrl+Space、$alt+Space、F2）。',
    currentKey: currentKey,
    isMacOs: isMacOs,
    modifiers: true,
    say: (key) =>
        englishSwitchKeyLabel(key, isMacOs: isMacOs, schemaKeys: schemaKeys),
  );
}

/// 录制方案选单快捷键: a function key or a combination, or none at all.
Future<String?> showSwitcherHotkeyDialog(
  BuildContext context, {
  required String currentKey,
  required bool isMacOs,
  List<String> schemaKeys = const [],
}) => _record(
  context,
  title: '录制方案选单快捷键',
  help:
      '按下功能键（如 F4、F8）或组合键（如 Ctrl+`、Ctrl+Shift+`、'
      '${isMacOs ? 'Option' : 'Alt'}+`），或点击「禁用」释放快捷键。',
  currentKey: currentKey,
  isMacOs: isMacOs,
  modifiers: false,
  say: (key) =>
      switcherHotkeyLabel(key, isMacOs: isMacOs, schemaKeys: schemaKeys),
);

Future<String?> _record(
  BuildContext context, {
  required String title,
  required String help,
  required String currentKey,
  required bool isMacOs,
  required bool modifiers,
  required String Function(String key) say,
}) {
  FocusManager.instance.primaryFocus?.unfocus();
  return showAppDialog<String>(
    context,
    builder: (_) => _KeyRecorder(
      title: title,
      help: help,
      currentKey: currentKey,
      isMacOs: isMacOs,
      modifiers: modifiers,
      say: say,
    ),
  );
}

class _KeyRecorder extends StatefulWidget {
  const _KeyRecorder({
    required this.title,
    required this.help,
    required this.currentKey,
    required this.isMacOs,
    required this.modifiers,
    required this.say,
  });
  final String title, help, currentKey;
  final bool isMacOs;

  /// One modifier key alone counts. Without it the key can be switched off,
  /// and the shortcuts of the system are refused.
  final bool modifiers;
  final String Function(String key) say;

  @override
  State<_KeyRecorder> createState() => _KeyRecorderState();
}

class _KeyRecorderState extends State<_KeyRecorder> {
  final _focus = FocusNode(debugLabel: 'key recorder');
  String? _captured, _pending, _hint;

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  void _refuse(String hint) => setState(() {
    _pending = null;
    _hint = hint;
  });

  void _take(String key) => setState(() {
    _captured = key;
    _pending = _hint = null;
  });

  KeyEventResult _onKey(FocusNode _, KeyEvent event) {
    final key = event.logicalKey, hardware = HardwareKeyboard.instance;
    final down = event is KeyDownEvent;
    if (isMetaKey(key) || hardware.isMetaPressed) {
      if (down) _refuse('不支持 Command / Win 系统保留键');
      return KeyEventResult.handled;
    }
    if (widget.isMacOs && key == LogicalKeyboardKey.capsLock) {
      if (down && widget.modifiers) {
        _refuse('macOS 下 Caps Lock 由系统输入法切换管理，请选择其它按键');
      }
      return KeyEventResult.handled;
    }
    final ctrl = hardware.isControlPressed, alt = hardware.isAltPressed;
    final shift = hardware.isShiftPressed;
    final modifier = modifierPresetForLogicalKey(key, isMacOs: widget.isMacOs);
    if (modifier != null) {
      if (!widget.modifiers) return KeyEventResult.handled;
      if (down) {
        final other =
            modifier.startsWith('Shift') && (ctrl || alt) ||
            modifier.startsWith('Control') && (shift || alt) ||
            modifier.startsWith('Alt') && (shift || ctrl);
        setState(() {
          _pending = other ? null : modifier;
          _hint = null;
        });
      } else if (event is KeyUpEvent && _pending == modifier) {
        _take(modifier);
      }
      return KeyEventResult.handled;
    }
    // Alone they leave the recorder, as everywhere else.
    if (!ctrl &&
        !alt &&
        (key == LogicalKeyboardKey.tab || key == LogicalKeyboardKey.escape)) {
      return KeyEventResult.ignored;
    }
    if (!down) return KeyEventResult.handled;

    final token = rimeKeyTokenForLogicalKey(key);
    if (token == null) {
      _refuse(
        widget.modifiers
            ? '暂不支持该按键，请改用修饰键或 Ctrl / Alt 组合键'
            : '暂不支持该按键，请使用功能键或 Ctrl / Alt 组合键',
      );
      return KeyEventResult.handled;
    }
    final function = RegExp(r'^F([1-9]|1[0-2])$').hasMatch(token);
    if (!ctrl && !alt && !function && !(shift && token == 'space')) {
      _refuse(
        widget.modifiers
            ? '请轻按单个修饰键，或使用 Ctrl / Alt 组合键、Shift+空格、F1–F12'
            : '请使用 Ctrl / Alt 组合键、Shift+空格 或功能键 F1–F12',
      );
      return KeyEventResult.handled;
    }
    final reserved =
        ctrl && !alt && !shift && token == 'space' ||
        ctrl && !alt && shift && token == 'Escape' ||
        alt && const {'F4', 'Tab', 'Escape', 'space'}.contains(token);
    if (!widget.modifiers && reserved) {
      _refuse('不支持系统保留快捷键');
      return KeyEventResult.handled;
    }
    _take(
      [
        if (ctrl) 'Control',
        if (alt) 'Alt',
        if (shift) 'Shift',
        token,
      ].join('+'),
    );
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final shown = _captured ?? widget.currentKey;
    return DialogPane(
      title: widget.title,
      actions: [
        if (shown != 'schema')
          AppButton(
            '恢复跟随方案',
            rank: ButtonRank.ghost,
            onPress: () => Navigator.pop(context, 'schema'),
          ),
        if (!widget.modifiers && shown != 'disabled')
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
        spacing: AppSpace.s16,
        children: [
          Text(widget.help),
          Focus(
            focusNode: _focus,
            autofocus: true,
            onFocusChange: (_) => setState(() {}),
            onKeyEvent: _onKey,
            child: GestureDetector(
              onTap: _focus.requestFocus,
              child: FFocusedOutline(
                focused: _focus.hasFocus,
                style: focusRing(context, AppRadius.md),
                child: _box(context),
              ),
            ),
          ),
          if (_hint case final hint?)
            Semantics(
              liveRegion: true,
              child: Text(
                hint,
                style: AppType.caption.copyWith(
                  color: AppPalette.of(context).error,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _box(BuildContext context) {
    final palette = AppPalette.of(context);
    final captured = _captured, pending = _pending;
    return Semantics(
      container: true,
      liveRegion: true,
      label: '按键录制区',
      child: Container(
        constraints: const BoxConstraints(minHeight: 96),
        padding: const EdgeInsets.all(AppSpace.s16),
        alignment: Alignment.center,
        decoration: AppDecoration(
          color: palette.fieldFill,
          border: captured == null ? palette.controlBorder : palette.accentUi,
          radius: AppRadius.md,
        ),
        child: captured != null && pending == null
            ? _caps(palette, widget.say(captured))
            : Text(
                pending != null
                    ? '松开以确认 ${widget.say(pending)}'
                    : '等待按键…（当前：${widget.say(widget.currentKey)}）',
                textAlign: TextAlign.center,
                style: pending != null
                    ? AppType.strong
                    : AppType.body.copyWith(color: palette.muted),
              ),
      ),
    );
  }

  /// Every key of the combination as a key.
  Widget _caps(AppPalette palette, String keys) => Semantics(
    label: keys,
    child: ExcludeSemantics(
      child: Wrap(
        alignment: WrapAlignment.center,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: AppSpace.s8,
        runSpacing: AppSpace.s8,
        children: [
          for (final (index, key) in keys.split(' + ').indexed) ...[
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
      ),
    ),
  );
}
