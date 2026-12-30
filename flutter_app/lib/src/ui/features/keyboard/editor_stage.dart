import 'package:flutter/services.dart';
import 'package:forui/forui.dart' show FFocusedOutline;
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../components/controls.dart' show focusRing;
import '../../mobile_keyboard_preview.dart';
import '../skin/candidate_panel_preview.dart';
import 'board_panel.dart' show BoardSizes;
import 'keyboard_actions.dart';
import 'keyboard_draft.dart';
import 'keyboard_pictures.dart';

/// The keyboard that is edited, with the layer and the look it is shown in.
class EditorStage extends StatefulWidget {
  const EditorStage({
    super.key,
    required this.controller,
    required this.draft,
    required this.mnemonics,
    required this.picking,
    required this.onSelect,
    required this.onEdit,
  });

  final AppController controller;

  /// Null while it loads.
  final KeyboardDraft? draft;

  /// Whether the mnemonics are shown at first.
  final bool mnemonics;

  /// A press on a key selects it.
  final bool picking;

  /// Another key, layer or language is edited.
  final void Function(VoidCallback change) onSelect;
  final void Function(VoidCallback change) onEdit;

  @override
  State<EditorStage> createState() => _EditorStageState();
}

class _EditorStageState extends State<EditorStage> {
  /// Null follows the saved theme.
  bool? _dark;
  bool _shifted = false, _focused = false, _mnemonics = false;

  @override
  void didUpdateWidget(EditorStage old) {
    super.didUpdateWidget(old);
    if (old.draft?.id != widget.draft?.id) _mnemonics = false;
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      // Large text leaves less room for the controls.
      final scaler = MediaQuery.textScalerOf(context);
      final room = box.maxWidth / (scaler.scale(16) / 16);
      final draft = widget.draft;
      return PaletteScope(
        palette: AppPalette.of(context).onGlass,
        child: PreviewStage.keyboard(
          key: const ValueKey('keyboard-detail-live-preview'),
          label: '实时预览',
          showLabel: room >= 356,
          controlSpacing: AppSpace.s8,
          controls: draft == null
              ? const []
              : _controls(
                  context,
                  draft,
                  language: room >= 340,
                  toggles:
                      room >= 420 &&
                      WidthClass.of(context) != WidthClass.compact,
                  menuWidth: scaler.scale(room >= 420 ? 160 : 112),
                ),
          loading: draft == null,
          // The sizes are edited here: room to see them grow and shrink.
          height: widget.picking
              ? PreviewStage.keyboardHeight
              : (MediaQuery.sizeOf(context).height * 0.45).clamp(
                  PreviewStage.keyboardHeight,
                  480,
                ),
          tallest: widget.picking ? null : BoardSizes.maxHeight,
          child: draft == null ? null : _keys(context, draft),
        ),
      );
    },
  );

  // --------------------------------------------------------------- controls

  List<Widget> _controls(
    BuildContext context,
    KeyboardDraft draft, {
    required bool language,
    required bool toggles,
    required double menuWidth,
  }) {
    final dark = _isDark(context);
    final looks = [
      ('深色', AppIcons.moon, dark, () => setState(() => _dark = !dark)),
      (
        'Shift',
        AppIcons.arrowBigUp,
        _shifted,
        () => setState(() => _shifted = !_shifted),
      ),
      if (draft.hasMnemonics)
        (
          '助记',
          AppIcons.book,
          _mnemonics,
          () => setState(() => _mnemonics = !_mnemonics),
        ),
    ];
    void speak(bool english) =>
        widget.onSelect(() => draft.setEnglish(english));
    return [
      ConstrainedBox(
        constraints: BoxConstraints(maxWidth: menuWidth),
        child: AppMenu(
          key: const ValueKey('keyboard-layer-menu'),
          groups: _layers(context, draft),
          trigger:
              (context, {required open, required toggle, required focusNode}) =>
                  _LayerTrigger(
                    label: layerLabel(draft.layer),
                    open: open,
                    focusNode: focusNode,
                    onPress: toggle,
                  ),
        ),
      ),
      if (language)
        Segmented<bool>(
          key: const ValueKey('keyboard-language'),
          label: '编辑语言',
          options: const {false: '中文', true: '英文'},
          value: draft.english,
          onChanged: speak,
        ),
      if (toggles)
        for (final (label, icon, on, toggle) in looks)
          AppIconButton(icon, label: label, toggled: on, onPress: toggle)
      else
        AppMenuButton(
          key: const ValueKey('keyboard-look-menu'),
          icon: AppIcons.adjustmentsHorizontal,
          label: '预览选项',
          groups: [
            if (!language)
              [
                for (final (label, english) in const [
                  ('中文', false),
                  ('英文', true),
                ])
                  MenuEntry(
                    label,
                    checked: draft.english == english,
                    onPress: () => speak(english),
                  ),
              ],
            [
              for (final (label, icon, on, toggle) in looks)
                MenuEntry(label, icon: icon, checked: on, onPress: toggle),
            ],
          ],
        ),
    ];
  }

  List<List<MenuEntry>> _layers(BuildContext context, KeyboardDraft draft) {
    final own = [
      for (final layer in draft.layers)
        if (!builtInLayers.containsKey(layer)) layer,
    ];
    return [
      [
        for (final layer in draft.layers)
          MenuEntry(
            layerLabel(layer),
            checked: draft.layer == layer,
            onPress: () => widget.onSelect(() => draft.openLayer(layer)),
          ),
      ],
      [MenuEntry('新建层', icon: AppIcons.plus, onPress: () => _addLayer(draft))],
      if (own.isNotEmpty)
        [
          for (final layer in own)
            MenuEntry(
              '删除 $layer',
              icon: AppIcons.trash,
              danger: true,
              onPress: () => _deleteLayer(draft, layer),
            ),
        ],
    ];
  }

  Future<void> _addLayer(KeyboardDraft draft) async {
    final name = await askText(
      context,
      title: '新建自定义键盘层',
      label: '层名称',
      placeholder: '例如 custom_symbols 或 numpad',
      ok: '创建',
      check: (name) => name.isEmpty
          ? '请填写层名称'
          : builtInLayers.containsKey(name)
          ? '不能与内置层名称冲突'
          : draft.layers.contains(name)
          ? '已有同名键盘层'
          : null,
    );
    if (name != null) widget.onEdit(() => draft.addLayer(name));
  }

  Future<void> _deleteLayer(KeyboardDraft draft, String layer) async {
    if (await confirm(
      context,
      title: '删除键盘层「$layer」？',
      text: '该层的所有按键会一起删除。',
      ok: '删除',
      danger: true,
    )) {
      widget.onEdit(() => draft.deleteLayer(layer));
    }
  }

  // ------------------------------------------------------------------- keys

  Map<String, dynamic> _theme(BuildContext context) =>
      keyboardPreviewTheme(context, widget.controller, dark: _dark);

  bool _isDark(BuildContext context) =>
      _dark ??
      (_theme(context)['ui'] as Map?)?['effectiveColorScheme'] == 'dark';

  /// A press selects a key, and so do the arrow keys.
  Widget _keys(BuildContext context, KeyboardDraft draft) {
    final palette = AppPalette.of(context);
    final keyboard = PhoneFrame(
      child: MobileKeyboardPreview(
        key: ValueKey('live-preview-${draft.id}-${draft.layer}'),
        userRoot: widget.controller.info.userRoot,
        theme: _theme(context),
        schemeName: keyboardSchemeName(widget.controller),
        layoutOverride: draft.preview,
        layerName: draft.layer,
        asciiMode: draft.english,
        shifted: _shifted,
        spaceVoiceAvailable: widget.controller.previewSpaceVoiceAvailable,
        mnemonicHintsOverride: _mnemonics,
        selectedKey: widget.picking ? draft.selected : null,
        selectedKeyColor: palette.accentUi,
        // The gaps show even where the theme draws no key faces.
        keyOutline: widget.picking
            ? null
            : palette.accentUi.withValues(alpha: 0.45),
        showToolbar: false,
        fullHeight: true,
        onKeyTap: widget.picking
            ? (row, column) => widget.onSelect(() => draft.select(row, column))
            : null,
        onLayerTap: (target) {
          if (draft.layers.contains(target)) {
            widget.onSelect(() => draft.openLayer(target));
          }
        },
        onAddFirstEntry: widget.picking
            ? () => widget.onEdit(draft.insertFirstEntry)
            : null,
      ),
    );
    if (!widget.picking) return keyboard;
    final at = draft.selected;
    return Semantics(
      container: true,
      explicitChildNodes: true,
      label: at == null
          ? '选择按键'
          : '选择按键，当前第 ${at.$1 + 1} 行第 ${at.$2 + 1} 键 '
                '${draft.key?['label'] ?? ''}',
      child: Focus(
        debugLabel: 'keyboard keys',
        onFocusChange: (focused) => setState(() => _focused = focused),
        onKeyEvent: (_, event) {
          final step = switch (event.logicalKey) {
            LogicalKeyboardKey.arrowLeft => (0, -1),
            LogicalKeyboardKey.arrowRight => (0, 1),
            LogicalKeyboardKey.arrowUp => (-1, 0),
            LogicalKeyboardKey.arrowDown => (1, 0),
            _ => null,
          };
          if (step == null || event is KeyUpEvent) {
            return KeyEventResult.ignored;
          }
          widget.onSelect(() => draft.moveSelection(step.$1, step.$2));
          return KeyEventResult.handled;
        },
        child: FFocusedOutline(
          focused: _focused,
          style: focusRing(context, AppRadius.md, inside: true),
          child: keyboard,
        ),
      ),
    );
  }
}

/// Layer menu trigger styled as `.k-select` with `min-width: 0`.
class _LayerTrigger extends StatelessWidget {
  const _LayerTrigger({
    required this.label,
    required this.open,
    required this.focusNode,
    required this.onPress,
  });

  final String label;
  final bool open;
  final FocusNode focusNode;
  final VoidCallback onPress;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);
    return Pressable(
      label: '键盘层：$label',
      radius: density.controlRadius,
      expanded: open,
      focusNode: focusNode,
      onPress: onPress,
      builder: (context, state) {
        final active = open || state == PressState.hovered;
        return AnimatedContainer(
          duration: AppMotion.of(context, AppMotion.fast),
          curve: AppMotion.ease,
          constraints: BoxConstraints(minHeight: density.control),
          padding: const EdgeInsets.only(
            left: AppSpace.s12,
            right: AppSpace.s8,
          ),
          decoration: AppDecoration(
            color: active || state == PressState.pressed
                ? palette.controlHover
                : palette.control,
            radius: density.controlRadius,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            spacing: AppSpace.s8,
            children: [
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                  style: AppType.body.copyWith(color: palette.ink),
                ),
              ),
              Icon(
                AppIcons.chevronDown,
                size: AppIconSize.small,
                color: palette.mutedControl,
              ),
            ],
          ),
        );
      },
    );
  }
}
