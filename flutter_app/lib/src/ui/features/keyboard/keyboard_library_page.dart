import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/keyboard_variants.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../components/status.dart' show LoadingPulse;
import '../../shell_frame.dart';
import 'keyboard_actions.dart';
import 'keyboard_editor.dart';
import 'keyboard_pictures.dart';
import 'recommended_schemes_dialog.dart';

/// 键盘方案: every keyboard with a picture and what can be done with it.
Future<void> openKeyboardLibrary(
  BuildContext context,
  AppController controller,
) => openSubPage(
  context,
  controller,
  (_) => KeyboardLibraryPage(controller: controller),
  listenable: controller.skinPageListenable,
);

class KeyboardLibraryPage extends StatefulWidget {
  const KeyboardLibraryPage({super.key, required this.controller});
  final AppController controller;

  @override
  State<KeyboardLibraryPage> createState() => _KeyboardLibraryPageState();
}

class _KeyboardLibraryPageState extends State<KeyboardLibraryPage>
    with KeyboardActions {
  bool _importing = false;

  /// The keyboard that is being switched to.
  String? _applying;

  /// Previewed variant id per inactive keyboard.
  final _previewVariants = <String, String>{};

  /// An import that worked, but not in full.
  ({String title, String text})? _warning;

  @override
  AppController get controller => widget.controller;

  Future<void> _apply(
    KeyboardSummaryDto keyboard, {
    KeyboardVariantSummaryDto? variant,
  }) => perform(() async {
    final targetId = variant?.id ?? keyboard.id;
    final label = variant == null
        ? keyboard.name
        : keyboardVariantDisplayName(keyboard.name, variant.name);
    setState(() => _applying = keyboard.id);
    try {
      await applyKeyboard(targetId);
      say('已切换为 $label');
    } finally {
      if (mounted) setState(() => _applying = null);
    }
  });

  Future<void> _import(Future<String?> Function() read) async {
    if (working || controller.busy) return;
    setState(() {
      working = true;
      problem = null;
      _warning = null;
    });
    try {
      final text = await read();
      if (text == null || !mounted) return;
      final result = await importKeyboard(
        text,
        onBusy: (busy) {
          if (mounted) {
            setState(() {
              _importing = busy;
              working = busy;
            });
          }
        },
      );
      if (result == null || !mounted) return;
      final done = switch (result.disposition) {
        'copied' => '已另存为副本 ${result.name}',
        'overwritten' => '已覆盖 ${result.name}',
        _ => '已导入 ${result.name}',
      };
      if (result.warnings.isEmpty) return say(done);
      setState(
        () => _warning = (title: done, text: result.warnings.join('\n')),
      );
    } catch (failure) {
      if (mounted) setState(() => problem = errorText(failure));
    } finally {
      if (mounted) {
        setState(() {
          _importing = false;
          working = false;
        });
      }
    }
  }

  Future<void> _duplicate(KeyboardSummaryDto keyboard) => perform(() async {
    final copy = await controller.duplicateKeyboardProfile(keyboard.id);
    say('已创建副本「${copy.name}」');
  });

  @override
  Widget build(BuildContext context) {
    final free = !working && !controller.busy;
    final keyboards = controller.keyboards;
    final theme = keyboardPreviewTheme(context, controller);
    final schemeName = keyboardSchemeName(controller);
    final notice =
        problemBanner ??
        switch (_warning) {
          null => null,
          final warning => NoticeBanner(
            tone: Tone.warning,
            title: warning.title,
            description: warning.text,
            onDismiss: () => setState(() => _warning = null),
          ),
        };
    return PageScaffold(
      key: const ValueKey('keyboard-library-page'),
      title: '键盘方案',
      onBack: () => Navigator.maybePop(context),
      gap: AppSpace.s16,
      actions: [
        AppMenu(
          key: const ValueKey('keyboard-import-button'),
          trigger:
              (context, {required open, required toggle, required focusNode}) =>
                  AppButton(
                    '导入',
                    icon: AppIcons.download,
                    focusNode: focusNode,
                    expanded: open,
                    onPress: free ? toggle : null,
                  ),
          groups: [
            [
              MenuEntry(
                '粘贴导入',
                icon: AppIcons.clipboard,
                onPress: () => _import(clipboardText),
              ),
              MenuEntry(
                '导入文件',
                icon: AppIcons.folderOpen,
                onPress: () => _import(fileText),
              ),
            ],
          ],
        ),
      ],
      sliver: keyboards.length > 18
          ? _LibrarySliverGrid(
              count: keyboards.length,
              itemBuilder: (context, index, width) => _card(
                keyboards[index],
                width: width,
                theme: theme,
                schemeName: schemeName,
                free: free,
              ),
            )
          : null,
      children: [
        ?notice,
        if (_importing) const AppCard(children: [AppProgress(label: '正在导入')]),
        if (keyboards.length <= 18)
          _LibraryGrid(
            children: [
              if (keyboards.isEmpty)
                for (var i = 0; i < 6; i++)
                  (width) => _KeyboardCard(
                    key: ValueKey('keyboard-skeleton-$i'),
                    width: width,
                    picture: const _BlankPicture(),
                    title: const Skeleton(lines: 2, label: '正在加载键盘方案…'),
                  ),
              for (final keyboard in keyboards)
                (width) => _card(
                  keyboard,
                  width: width,
                  theme: theme,
                  schemeName: schemeName,
                  free: free,
                ),
            ],
          ),
      ],
    );
  }

  Widget _card(
    KeyboardSummaryDto keyboard, {
    required double width,
    required Map<String, dynamic> theme,
    required String schemeName,
    required bool free,
  }) {
    final KeyboardSummaryDto(:id, :name, :current, :variants) = keyboard;
    final shownVariant = variants.isEmpty
        ? null
        : current
        ? activeVariantOf(keyboard)
        : variantOf(keyboard, _previewVariants[id]);
    final shownSchemas =
        shownVariant?.recommendedSchemas ?? keyboard.recommendedSchemas;
    final recommendedItems = resolveRecommendedSchemeItems(
      controller,
      shownSchemas,
      targetKeyboardCurrent: shownVariant?.current ?? current,
    );
    final recommendedLine = formatRecommendedSummary(recommendedItems);
    void edit() => openKeyboardEditor(
      context,
      controller,
      id: shownVariant?.id ?? id,
      fromLibrary: true,
    );
    return _KeyboardCard(
      key: ValueKey('keyboard-library-card-$id'),
      width: width,
      selected: current,
      picture: KeyboardThumb(
        controller: controller,
        theme: theme,
        schemeName: schemeName,
        keyboard: keyboard,
        variant: shownVariant,
      ),
      title: Semantics(
        header: true,
        child: Text(
          name,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: AppType.title,
        ),
      ),
      tags: [
        if (current) const StatusBadge('使用中', tone: Tone.accent),
        if (!keyboard.builtIn) const StatusBadge('自定义'),
      ],
      variants: variants.isEmpty
          ? null
          : Segmented<String>(
              key: ValueKey('keyboard-variants-$id'),
              label: '$name变体',
              full: true,
              options: {for (final v in variants) v.id: v.name},
              value: shownVariant?.id,
              onChanged: !free
                  ? null
                  : (nextId) {
                      if (nextId == shownVariant?.id) return;
                      final next = variantOf(keyboard, nextId);
                      if (next == null) return;
                      if (current) {
                        _apply(keyboard, variant: next);
                      } else {
                        setState(() => _previewVariants[id] = next.id);
                      }
                    },
            ),
      recommended: recommendedLine.isEmpty
          ? null
          : _RecommendedButton(
              key: ValueKey('keyboard-recommended-$id'),
              text: recommendedLine,
              onPress: () => showRecommendedSchemesDialog(
                context,
                controller,
                keyboard,
                initialVariantId: shownVariant?.id,
              ),
            ),
      actions: [
        if (!current)
          AppButton(
            '使用',
            key: ValueKey('keyboard-use-$id'),
            semanticsLabel: '使用$name',
            busy: _applying == id,
            onPress: free
                ? () => _apply(keyboard, variant: shownVariant)
                : null,
          ),
        AppButton(
          '编辑',
          key: ValueKey('keyboard-edit-$id'),
          rank: current ? ButtonRank.secondary : ButtonRank.ghost,
          semanticsLabel: '编辑$name',
          onPress: free ? edit : null,
        ),
      ],
      more: AppMenuButton(
        key: ValueKey('keyboard-more-$id'),
        label: '$name，更多',
        groups: keyboardMenu(
          free: free,
          builtIn: keyboard.builtIn,
          onDuplicate: () => _duplicate(keyboard),
          onRename: () => perform(() => renameKeyboard(id, name)),
          onShareToMarket: () => shareKeyboardToMarket(id),
          onCopy: () => perform(() => exportKeyboard(id, copy: true)),
          onExport: () => perform(() => exportKeyboard(id)),
          onDelete: () => perform(() => deleteKeyboard(id, name)),
        ),
      ),
    );
  }
}

/// Row-major grid matching `.kb-lib`: 1 column on phones (12 gap), 2 on
/// medium, 3 on expanded (gutter gap), with equal row heights. Every card is
/// a direct child so its [Key] keeps state (such as an open menu) across
/// reorders.
class _LibraryGrid extends StatelessWidget {
  const _LibraryGrid({required this.children});
  final List<Widget Function(double width)> children;

  @override
  Widget build(BuildContext context) {
    final width = WidthClass.of(context);
    final columns = switch (width) {
      WidthClass.compact => 1,
      WidthClass.medium => 2,
      WidthClass.expanded || WidthClass.large => 3,
    };
    final gap = width == WidthClass.compact ? AppSpace.s12 : width.gutter;
    return LayoutBuilder(
      builder: (context, box) {
        final cellWidth = (box.maxWidth - gap * (columns - 1)) / columns;
        return _RowGrid(
          columns: columns,
          gap: gap,
          children: [for (final build in children) build(cellWidth)],
        );
      },
    );
  }
}

/// Lazy row-major sliver grid used when there are many custom keyboards (> 18).
class _LibrarySliverGrid extends StatelessWidget {
  const _LibrarySliverGrid({required this.count, required this.itemBuilder});
  final int count;
  final Widget Function(BuildContext context, int index, double width)
  itemBuilder;

  @override
  Widget build(BuildContext context) {
    final width = WidthClass.of(context);
    final columns = switch (width) {
      WidthClass.compact => 1,
      WidthClass.medium => 2,
      WidthClass.expanded || WidthClass.large => 3,
    };
    final gap = width == WidthClass.compact ? AppSpace.s12 : width.gutter;
    final rowCount = (count + columns - 1) ~/ columns;
    return SliverLayoutBuilder(
      builder: (context, constraints) {
        final cellWidth =
            (constraints.crossAxisExtent - gap * (columns - 1)) / columns;
        return SliverList.builder(
          itemCount: rowCount,
          itemBuilder: (context, row) {
            final start = row * columns;
            final end = math.min(start + columns, count);
            return Padding(
              padding: EdgeInsets.only(bottom: row == rowCount - 1 ? 0 : gap),
              child: _RowGrid(
                columns: columns,
                gap: gap,
                children: [
                  for (var i = start; i < end; i++)
                    itemBuilder(context, i, cellWidth),
                ],
              ),
            );
          },
        );
      },
    );
  }
}

class _RowGrid extends MultiChildRenderObjectWidget {
  const _RowGrid({
    required this.columns,
    required this.gap,
    required super.children,
  });
  final int columns;
  final double gap;

  @override
  _RenderRowGrid createRenderObject(BuildContext context) =>
      _RenderRowGrid(columns, gap);

  @override
  void updateRenderObject(BuildContext context, _RenderRowGrid renderObject) =>
      renderObject.update(columns, gap);
}

class _RowGridParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderRowGrid extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _RowGridParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _RowGridParentData> {
  _RenderRowGrid(this._columns, this._gap);
  int _columns;
  double _gap;

  void update(int columns, double gap) {
    if (_columns == columns && _gap == gap) return;
    _columns = columns;
    _gap = gap;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _RowGridParentData) {
      child.parentData = _RowGridParentData();
    }
  }

  @override
  void performLayout() {
    final width = constraints.maxWidth;
    final cellWidth = (width - _gap * (_columns - 1)) / _columns;
    final children = getChildrenAsList();
    var y = 0.0;
    for (var start = 0; start < children.length; start += _columns) {
      final end = math.min(start + _columns, children.length);
      var rowHeight = 0.0;
      for (var i = start; i < end; i++) {
        children[i].layout(
          BoxConstraints.tightFor(width: cellWidth),
          parentUsesSize: true,
        );
        rowHeight = math.max(rowHeight, children[i].size.height);
      }
      for (var i = start; i < end; i++) {
        if (children[i].size.height < rowHeight) {
          children[i].layout(
            BoxConstraints.tight(Size(cellWidth, rowHeight)),
            parentUsesSize: true,
          );
        }
        (children[i].parentData! as _RowGridParentData).offset = Offset(
          (i - start) * (cellWidth + _gap),
          y,
        );
      }
      y += rowHeight + (end < children.length ? _gap : 0);
    }
    size = constraints.constrain(Size(width, y));
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);

  @override
  void paint(PaintingContext context, Offset offset) =>
      defaultPaint(context, offset);
}

/// The "…" menu of a keyboard. Built-in ones keep their name and stay.
List<List<MenuEntry>> keyboardMenu({
  required bool free,
  required bool builtIn,
  required VoidCallback onDuplicate,
  required VoidCallback onRename,
  VoidCallback? onShareToMarket,
  required VoidCallback onCopy,
  required VoidCallback onExport,
  required VoidCallback onDelete,
  List<MenuEntry> extra = const [],
}) => [
  [
    MenuEntry(
      '复制副本',
      icon: AppIcons.filePlus,
      onPress: free ? onDuplicate : null,
    ),
    if (!builtIn)
      MenuEntry('重命名', icon: AppIcons.pencil, onPress: free ? onRename : null),
  ],
  [
    if (!builtIn && onShareToMarket != null)
      MenuEntry(
        '分享到在线市场',
        icon: AppIcons.buildingStore,
        onPress: free ? onShareToMarket : null,
      ),
    MenuEntry('复制分享串', icon: AppIcons.copy, onPress: free ? onCopy : null),
    MenuEntry('导出文件', icon: AppIcons.upload, onPress: free ? onExport : null),
  ],
  if (extra.isNotEmpty) extra,
  if (!builtIn)
    [
      MenuEntry(
        '删除',
        icon: AppIcons.trash,
        danger: true,
        onPress: free ? onDelete : null,
      ),
    ],
];

/// Picture above the title, optional variant control, recommended schemes line,
/// and action bar.
class _KeyboardCard extends StatelessWidget {
  const _KeyboardCard({
    super.key,
    required this.width,
    this.selected = false,
    required this.picture,
    required this.title,
    this.tags = const [],
    this.variants,
    this.recommended,
    this.actions = const [],
    this.more,
  });
  final double width;
  final bool selected;
  final Widget picture, title;
  final List<Widget> tags, actions;
  final Widget? variants, recommended, more;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final scaler = MediaQuery.textScalerOf(context);
    const padding = AppSpace.s16;
    final innerWidth = width - 2 * padding - 2 * AppDecoration.borderWidth;
    final thumb = ClipRRect(
      borderRadius: BorderRadius.circular(AppRadius.md),
      child: SizedBox(width: double.infinity, height: 176, child: picture),
    );
    final buttons = more == null
        ? null
        : Row(
            children: [
              Expanded(
                child: Wrap(
                  spacing: AppSpace.s8,
                  runSpacing: AppSpace.s4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: actions,
                ),
              ),
              more!,
            ],
          );
    final badges = tags.isEmpty
        ? null
        : innerWidth >= scaler.scale(230)
        ? Row(
            mainAxisSize: MainAxisSize.min,
            spacing: AppSpace.s4,
            children: tags,
          )
        : Wrap(spacing: AppSpace.s4, runSpacing: AppSpace.s4, children: tags);
    final body = Column(
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s12,
      children: [
        Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: AppSpace.s12,
          children: [
            thumb,
            if (more == null)
              ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 76),
                child: Center(child: title),
              )
            else if (innerWidth >= scaler.scale(230))
              ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 24),
                child: Row(
                  spacing: AppSpace.s8,
                  children: [
                    Expanded(child: title),
                    ?badges,
                  ],
                ),
              )
            else ...[
              title,
              ?badges,
            ],
            ?variants,
            ?recommended,
          ],
        ),
        ?buttons,
      ],
    );
    return Semantics(
      container: true,
      child: Container(
        padding: const EdgeInsets.all(padding),
        decoration: AppDecoration(
          color: palette.surfaceFill,
          gradient: selected ? palette.softFill : null,
          border: selected ? palette.accentUi : palette.line,
          highlight: palette.highlight,
          radius: AppRadius.lg,
        ),
        child: selected
            ? PaletteScope(palette: palette.onTint, child: body)
            : body,
      ),
    );
  }
}

class _RecommendedButton extends StatelessWidget {
  const _RecommendedButton({
    super.key,
    required this.text,
    required this.onPress,
  });

  final String text;
  final VoidCallback onPress;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);
    final color = palette.tinted ? palette.onAccentSoft : palette.accentText;
    return Pressable(
      label: '$text，查看推荐方案',
      radius: AppRadius.sm,
      bounce: false,
      onPress: onPress,
      builder: (context, state) => AnimatedContainer(
        duration: AppMotion.of(context, AppMotion.fast),
        curve: AppMotion.ease,
        constraints: BoxConstraints(minHeight: density.isTouch ? 36 : 26),
        padding: const EdgeInsets.symmetric(vertical: AppSpace.s4),
        decoration: AppDecoration(
          color: switch (state) {
            PressState.pressed => palette.control,
            PressState.hovered => palette.hover,
            _ => null,
          },
          radius: AppRadius.sm,
        ),
        child: Row(
          spacing: AppSpace.s4,
          children: [
            Expanded(
              child: Text(
                text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppType.caption.copyWith(color: color),
              ),
            ),
            Icon(AppIcons.chevronRight, size: AppIconSize.small, color: color),
          ],
        ),
      ),
    );
  }
}

class _BlankPicture extends StatelessWidget {
  const _BlankPicture();

  @override
  Widget build(BuildContext context) => LoadingPulse(
    child: DecoratedBox(
      decoration: AppDecoration(
        color: AppPalette.of(context).control,
        radius: AppRadius.md,
      ),
    ),
  );
}
