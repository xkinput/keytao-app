import 'package:flutter/semantics.dart' show CustomSemanticsAction;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../mobile_keyboard_preview.dart';
import '../../shell_frame.dart' show LeaveGuard, openSubPage;
import 'editor_parts.dart';
import 'key_commands.dart';
import 'keyboard_pictures.dart';
import 'toolbar_buttons.dart';

/// 候选工具栏设置. Without [previewTheme] it shows the saved input theme.
Future<void> showMobileToolbarEditor(
  BuildContext context, {
  required AppController controller,
  Map<String, dynamic>? previewTheme,
  String? schemeName,
}) => openSubPage(
  context,
  controller,
  (_) => MobileToolbarEditorPage(
    controller: controller,
    previewTheme: previewTheme,
    schemeName: schemeName,
  ),
);

class MobileToolbarEditorPage extends StatefulWidget {
  const MobileToolbarEditorPage({
    super.key,
    required this.controller,
    this.previewTheme,
    this.schemeName,
  });

  final AppController controller;
  final Map<String, dynamic>? previewTheme;
  final String? schemeName;

  @override
  State<MobileToolbarEditorPage> createState() =>
      _MobileToolbarEditorPageState();
}

class _MobileToolbarEditorPageState extends State<MobileToolbarEditorPage> {
  late final _controller = widget.controller;
  late List<ToolbarButton> _buttons = _saved();
  final _grips = <String, FocusNode>{};
  String? _open;
  bool _dirty = false, _saving = false;
  String? _error;

  /// An empty list means the default buttons. They are shown one by one.
  List<ToolbarButton> _saved() {
    final saved = _controller.mobileToolbarButtons;
    return saved.isEmpty ? defaultMobileToolbarButtons() : copyToolbar(saved);
  }

  @override
  void dispose() {
    for (final node in _grips.values) {
      node.dispose();
    }
    super.dispose();
  }

  void _change(void Function(List<ToolbarButton> buttons) change) =>
      setState(() {
        change(_buttons = copyToolbar(_buttons));
        _dirty = true;
        _error = null;
      });

  void _edit(int index, void Function(ToolbarButton button) change) =>
      _change((buttons) => change(buttons[index]));

  void _move(int from, int to) =>
      _change((buttons) => buttons.insert(to, buttons.removeAt(from)));

  Future<bool> _save() async {
    if (_saving) return false;
    void update(VoidCallback change) {
      if (mounted) setState(change);
    }

    update(() {
      _saving = true;
      _error = null;
    });
    try {
      final sent = _buttons, plain = isDefaultToolbar(sent);
      if (!await _controller.saveMobileToolbarButtons(plain ? [] : sent)) {
        update(() => _error = _controller.error ?? '保存候选工具栏失败');
        return false;
      }
      // What changed meanwhile stays, and still has to be saved.
      if (identical(_buttons, sent)) {
        update(() {
          _buttons = _saved();
          _dirty = false;
        });
      }
      _controller.showToast(
        plain ? '已恢复默认候选工具栏（对所有键盘生效）' : '已保存候选工具栏（对所有键盘生效）',
      );
      return !_dirty;
    } catch (failure) {
      update(() => _error = errorText(failure));
      return false;
    } finally {
      update(() => _saving = false);
    }
  }

  void _add(ToolbarPreset preset) =>
      _change((buttons) => buttons.add(presetButton(preset)));

  void _addCustom() => _change((buttons) {
    final button = customButton(buttons);
    buttons.add(button);
    _open = idOf(button);
  });

  Future<void> _reset() async {
    if (await confirm(
      context,
      title: '恢复默认工具栏？',
      text: '当前的顺序、显示状态和自定义按钮会被替换，保存后生效。',
      ok: '恢复默认',
      danger: true,
    )) {
      _change((buttons) {
        buttons
          ..clear()
          ..addAll(defaultMobileToolbarButtons());
        _open = null;
      });
    }
  }

  Future<void> _remove(int index) async {
    final button = _buttons[index];
    if (await confirm(
      context,
      title: '移除「${toolbarName(button)}」？',
      ok: '移除',
      danger: true,
    )) {
      _change((buttons) {
        buttons.removeWhere((item) => item['id'] == button['id']);
        _open = null;
      });
    }
  }

  Future<void> _addDialog() => showAppDialog<void>(
    context,
    builder: (context) => StatefulBuilder(
      builder: (context, redraw) => DialogPane(
        title: '快捷添加常用动作',
        actions: [
          AppButton(
            '完成',
            rank: ButtonRank.primary,
            onPress: () => Navigator.pop(context),
          ),
        ],
        child: _presetBar(
          onAdd: (preset) {
            _add(preset);
            redraw(() {});
          },
          onCustom: () {
            Navigator.pop(context);
            _addCustom();
          },
        ),
      ),
    ),
  );

  Widget _presetBar({
    required void Function(ToolbarPreset preset) onAdd,
    required VoidCallback onCustom,
  }) {
    final ids = {for (final button in _buttons) button['id']};
    return ActionBar(
      children: [
        for (final preset in toolbarPresets(_buttons))
          AppButton(
            preset.label,
            key: ValueKey('toolbar-preset-${preset.id}'),
            icon: ids.contains(preset.id)
                ? AppIcons.check
                : toolbarIcon(presetButton(preset)) ?? AppIcons.sparkles,
            semanticsLabel: ids.contains(preset.id)
                ? '${preset.label}，已添加'
                : '添加${preset.label}',
            onPress: ids.contains(preset.id) ? null : () => onAdd(preset),
          ),
        AppButton(
          '自定义按钮',
          key: const ValueKey('toolbar-add-custom'),
          icon: AppIcons.pencil,
          onPress: onCustom,
        ),
      ],
    );
  }

  Widget _stage() => PreviewStage.keyboard(
    key: const ValueKey('mobile-toolbar-live-preview'),
    label: '实时预览',
    child: PhoneFrame(
      deviceHeight: true,
      child: MobileKeyboardPreview(
        userRoot: _controller.info.userRoot,
        theme:
            widget.previewTheme ?? keyboardPreviewTheme(context, _controller),
        schemeName: widget.schemeName ?? keyboardSchemeName(_controller),
        layoutJsonOverride: _controller.androidSettings?.keyboardLayoutJson,
        keyboardSettings: _controller.androidSettings,
        toolbarButtonsOverride: isDefaultToolbar(_buttons)
            ? const []
            : _buttons,
        showToolbar: true,
        fullHeight: true,
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final width = WidthClass.of(context);
    final wide = width >= WidthClass.expanded;
    final phone = width == WidthClass.compact;
    final stage = _stage();
    final presets = PageSection(
      title: '快捷添加常用动作',
      children: [_presetBar(onAdd: _add, onCustom: _addCustom)],
    );
    final list = SliverMainAxisGroup(
      slivers: [
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.only(bottom: AppSpace.s8),
            child: SectionHeader(
              title: '工具栏按钮列表',
              trailing: [
                AppButton(
                  '恢复默认',
                  key: const ValueKey('toolbar-reset-default'),
                  rank: ButtonRank.ghost,
                  onPress: isDefaultToolbar(_buttons) ? null : _reset,
                ),
                if (phone)
                  AppButton(
                    '添加',
                    key: const ValueKey('toolbar-add'),
                    icon: AppIcons.plus,
                    onPress: _addDialog,
                  ),
              ],
            ),
          ),
        ),
        _rows(),
      ],
    );
    final errorBanner = switch (_error) {
      null => null,
      final error => NoticeBanner(
        tone: Tone.error,
        title: error,
        onDismiss: () => setState(() => _error = null),
      ),
    };
    return LeaveGuard(
      dirty: () => _dirty || _saving,
      ask: () async =>
          !_saving && await mayLeave(context, '候选工具栏', save: _save),
      child: PageScaffold(
        key: const ValueKey('mobile-toolbar-editor-page'),
        title: '候选工具栏设置',
        onBack: () => Navigator.maybePop(context),
        gap: phone ? AppSpace.s16 : AppSpace.s24,
        actions: [
          AppButton(
            '保存',
            key: const ValueKey('toolbar-save-button'),
            rank: ButtonRank.primary,
            busy: _saving,
            onPress: _dirty ? _save : null,
          ),
        ],
        banner: wide ? null : errorBanner,
        sticky: wide ? null : stage,
        sliver: !wide
            ? list
            : SliverMainAxisGroup(
                slivers: [
                  if (errorBanner != null)
                    SliverPadding(
                      padding: const EdgeInsets.only(bottom: AppSpace.s16),
                      sliver: SliverToBoxAdapter(child: errorBanner),
                    ),
                  SliverCrossAxisGroup(
                    slivers: [
                      // Stays while the list scrolls.
                      PinnedHeaderSliver(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          spacing: AppSpace.s32,
                          children: [stage, presets],
                        ),
                      ),
                      SliverConstrainedCrossAxis(
                        maxExtent: width.gutter,
                        sliver: const SliverToBoxAdapter(
                          child: SizedBox.shrink(),
                        ),
                      ),
                      list,
                    ],
                  ),
                ],
              ),
        children: [if (!wide && !phone) presets],
      ),
    );
  }

  Widget _rows() {
    final palette = AppPalette.of(context);
    return DecoratedSliver(
      key: const ValueKey('keyboard-toolbar-settings'),
      decoration: AppDecoration(
        color: palette.surfaceFill,
        border: palette.line,
        highlight: palette.highlight,
        radius: AppRadius.lg,
      ),
      sliver: SliverPadding(
        padding: const EdgeInsets.all(AppDecoration.borderWidth),
        sliver: SliverReorderableList(
          itemCount: _buttons.length,
          onReorderItem: _move,
          proxyDecorator: (child, _, _) => Container(
            decoration: AppDecoration(
              color: palette.surface,
              border: palette.line,
              shadows: palette.shadowFloat,
              radius: AppRadius.lg,
            ),
            child: child,
          ),
          itemBuilder: _row,
        ),
      ),
    );
  }

  Widget _row(BuildContext context, int index) {
    final palette = AppPalette.of(context);
    final button = _buttons[index];
    final id = idOf(button), name = toolbarName(button);
    final open = _open == id;
    return Column(
      key: ValueKey('toolbar-item-$id'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (index > 0) Container(height: 1, color: palette.line),
        Padding(
          padding: const EdgeInsets.only(
            left: AppSpace.s4,
            right: AppSpace.s16,
          ),
          child: Row(
            children: [
              _grip(index, id, name),
              Expanded(
                child: _RowButton(
                  key: ValueKey('toolbar-edit-$id'),
                  button: button,
                  open: open,
                  onPress: () => setState(() => _open = open ? null : id),
                ),
              ),
              AppSwitch(
                key: ValueKey('toolbar-toggle-$id'),
                label: '显示 $name',
                value: isShown(button),
                onChanged: (value) =>
                    _edit(index, (button) => button['enabled'] = value),
              ),
            ],
          ),
        ),
        if (open) _panel(index, button, id),
      ],
    );
  }

  /// Drag it, or press the arrow keys on it.
  Widget _grip(int index, String id, String name) {
    void move(int by) {
      final to = index + by;
      if (to < 0 || to >= _buttons.length) return;
      _move(index, to);
      // The list builds the row anew at its new place.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _grips[id]?.requestFocus();
      });
    }

    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) {
        final by = switch (event.logicalKey) {
          LogicalKeyboardKey.arrowUp => -1,
          LogicalKeyboardKey.arrowDown => 1,
          _ => 0,
        };
        if (by == 0 || event is KeyUpEvent) return KeyEventResult.ignored;
        move(by);
        return KeyEventResult.handled;
      },
      child: Semantics(
        customSemanticsActions: {
          if (index > 0)
            const CustomSemanticsAction(label: '上移'): () => move(-1),
          if (index < _buttons.length - 1)
            const CustomSemanticsAction(label: '下移'): () => move(1),
        },
        child: ReorderableDragStartListener(
          index: index,
          child: AppIconButton(
            AppIcons.gripVertical,
            key: ValueKey('toolbar-grip-$id'),
            label: '调整顺序：$name，第 ${index + 1} 个，共 ${_buttons.length} 个',
            focusNode: _grips[id] ??= FocusNode(debugLabel: 'grip $id'),
            onPress: () {},
          ),
        ),
      ),
    );
  }

  Widget _panel(int index, ToolbarButton button, String id) {
    void set(String field, Object? value) => _edit(index, (button) {
      if (value == null || value is String && value.trim().isEmpty) {
        button.remove(field);
      } else {
        button[field] = value;
      }
    });
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpace.s16,
        AppSpace.s4,
        AppSpace.s16,
        AppSpace.s16,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpace.s16,
        children: [
          DraftField(
            scope: 'toolbar-label-$id',
            inputKey: ValueKey('toolbar-label-input-$id'),
            label: '自定义文字（留空显示图标）',
            value: toolbarWords(button) ?? '',
            onChanged: (value) => set('label', value),
          ),
          CommandFields(
            scope: 'toolbar-action-$id',
            label: '点击指令',
            choices: toolbarChoices,
            command: toolbarCommand(button, 'action'),
            none: isKnown(button) ? '使用内置行为' : null,
            onChanged: (command) => _edit(index, (button) {
              // A name KeyTao saved belongs to the action before.
              if (toolbarWords(button) == null) button.remove('label');
              if (command == null) {
                button.remove('action');
              } else {
                button['action'] = command;
              }
            }),
          ),
          CommandFields(
            scope: 'toolbar-longpress-$id',
            label: '长按指令（可选）',
            choices: toolbarChoices,
            command: toolbarCommand(button, 'longPress'),
            none: '无',
            onChanged: (command) => set('longPress', command),
          ),
          Row(
            children: [
              Expanded(
                child: ActionBar(
                  children: [
                    AppButton(
                      '上移',
                      key: ValueKey('toolbar-up-$id'),
                      icon: AppIcons.chevronUp,
                      onPress: index > 0 ? () => _move(index, index - 1) : null,
                    ),
                    AppButton(
                      '下移',
                      key: ValueKey('toolbar-down-$id'),
                      icon: AppIcons.chevronDown,
                      onPress: index < _buttons.length - 1
                          ? () => _move(index, index + 1)
                          : null,
                    ),
                  ],
                ),
              ),
              AppButton(
                '移除',
                key: ValueKey('toolbar-delete-$id'),
                rank: ButtonRank.danger,
                onPress: _buttons.length > 1 ? () => _remove(index) : null,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// The name of a button; a press opens its settings.
class _RowButton extends StatelessWidget {
  const _RowButton({
    super.key,
    required this.button,
    required this.open,
    required this.onPress,
  });
  final ToolbarButton button;
  final bool open;
  final VoidCallback onPress;

  @override
  Widget build(BuildContext context) {
    final name = toolbarName(button), detail = toolbarDetail(button);
    return Pressable(
      label: detail == null ? name : '$name，$detail',
      expanded: open,
      bounce: false,
      onPress: onPress,
      builder: (context, state) {
        final palette = AppPalette.of(context);
        final density = AppDensity.of(context);
        return Container(
          constraints: BoxConstraints(minHeight: density.rowTall),
          padding: const EdgeInsets.fromLTRB(
            AppSpace.s4,
            AppSpace.s4,
            AppSpace.s12,
            AppSpace.s4,
          ),
          child: Row(
            spacing: AppSpace.s12,
            children: [
              Icon(
                toolbarIcon(button) ?? AppIcons.sparkles,
                size: AppIconSize.normal,
                color: palette.muted,
              ),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: density.labelStyle.copyWith(
                        color: isShown(button) ? palette.ink : palette.muted,
                      ),
                    ),
                    if (detail != null)
                      Text(
                        detail,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppType.caption.copyWith(color: palette.muted),
                      ),
                  ],
                ),
              ),
              Icon(
                open ? AppIcons.chevronUp : AppIcons.chevronDown,
                size: AppIconSize.small,
                color: palette.muted,
              ),
            ],
          ),
        );
      },
    );
  }
}
