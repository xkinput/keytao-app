import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import 'library_widgets.dart';

/// 自造词 on the overview: the scheme in use with some of its words, and a
/// line for each other scheme.
class MyWordsCard extends StatelessWidget {
  const MyWordsCard({
    super.key,
    required this.controller,
    required this.count,
    required this.words,
    this.otherCounts = const {},
    required this.onOpen,
    required this.onEdit,
  });
  final AppController controller;

  /// Of the scheme in use. Null while unknown.
  final int? count;

  /// The first [shown] of them.
  final List<UserWordDto> words;

  /// Counts of the other installed schemes.
  final Map<String, int> otherCounts;
  final ValueChanged<String>? onOpen;
  final ValueChanged<UserWordDto>? onEdit;

  static const shown = 9;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    // An AppCard keeps a margin around all of its content. The lines of the
    // other schemes go from edge to edge.
    return Semantics(
      container: true,
      child: Container(
        decoration: AppDecoration(
          color: palette.heroGround,
          glows: palette.heroGlows,
          border: palette.line,
          highlight: palette.highlight,
          radius: AppRadius.xl,
        ),
        child: PaletteScope(
          palette: palette.onTint,
          child: Builder(builder: _content),
        ),
      ),
    );
  }

  Widget _content(BuildContext context) {
    final palette = AppPalette.of(context);
    final c = controller;
    final active = c.activeSchemeKey;
    final open = onOpen, edit = onEdit;
    final others = [
      for (final package in c.installedPackages)
        if (package.schemeKey != active) package.schemeKey,
    ];
    final compact = WidthClass.of(context) == WidthClass.compact;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.all(AppSpace.s16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: AppSpace.s16,
            children: [
              const SectionHeader(title: '自造词', minHeight: 24),
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.end,
                spacing: AppSpace.s16,
                runSpacing: AppSpace.s16,
                children: [
                  Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        c.packageDisplayName(active),
                        style: AppType.pagePhone,
                      ),
                      if (count case final count?)
                        Text(
                          '$count 条',
                          style: AppType.body
                              .merge(AppType.tabular)
                              .copyWith(color: palette.muted),
                        ),
                    ],
                  ),
                  AppButton(
                    '查看自造词',
                    icon: AppIcons.book,
                    rank: ButtonRank.primary,
                    onPress: open == null ? null : () => open(active),
                  ),
                ],
              ),
              if (!compact && words.isNotEmpty)
                LayoutBuilder(
                  builder: (context, box) {
                    // A line has three words of four characters, or two.
                    final word =
                        MediaQuery.textScalerOf(context).scale(4 * 16) +
                        2 * AppSpace.s12;
                    final columns = box.maxWidth >= 3 * word + 2 * AppSpace.s8
                        ? 3
                        : 2;
                    final tiles = words.take(columns == 3 ? shown : 8).toList();
                    return Column(
                      spacing: AppSpace.s8,
                      children: [
                        for (var row = 0; row < tiles.length; row += columns)
                          Row(
                            spacing: AppSpace.s8,
                            children: [
                              for (var i = row; i < row + columns; i++)
                                Expanded(
                                  child: i < tiles.length
                                      ? _WordTile(
                                          tiles[i],
                                          onPress: edit == null
                                              ? null
                                              : () => edit(tiles[i]),
                                        )
                                      : const SizedBox.shrink(),
                                ),
                            ],
                          ),
                      ],
                    );
                  },
                ),
            ],
          ),
        ),
        ClipRRect(
          borderRadius: const BorderRadius.vertical(
            bottom: Radius.circular(AppRadius.xl - AppDecoration.borderWidth),
          ),
          child: PaletteScope(
            palette: palette.onGlass,
            child: Column(
              children: [
                if (others.isNotEmpty)
                  Container(height: 1, color: palette.line),
                for (final (index, scheme) in others.indexed)
                  Stack(
                    children: [
                      SettingTile.action(
                        label: c.packageDisplayName(scheme),
                        value: otherCounts[scheme] == null
                            ? null
                            : '${otherCounts[scheme]} 条',
                        onPress: open == null ? null : () => open(scheme),
                      ),
                      if (index > 0)
                        Positioned(
                          top: 0,
                          left: AppSpace.s16,
                          right: AppSpace.s16,
                          child: Container(height: 1, color: palette.line),
                        ),
                    ],
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _WordTile extends StatelessWidget {
  const _WordTile(this.word, {required this.onPress});
  final UserWordDto word;
  final VoidCallback? onPress;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Pressable(
      label: '编辑 ${word.word}，${word.code}',
      radius: AppRadius.md,
      onPress: onPress,
      builder: (context, state) => Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpace.s12,
          vertical: AppSpace.s8,
        ),
        decoration: AppDecoration(
          color: palette.tint,
          highlight: palette.highlight,
          radius: AppRadius.md,
        ),
        foregroundDecoration: state == PressState.hovered
            ? AppDecoration(color: palette.hover, radius: AppRadius.md)
            : null,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              word.word,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppType.strong,
            ),
            Text(
              word.code,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: codeStyle(context),
            ),
          ],
        ),
      ),
    );
  }
}
