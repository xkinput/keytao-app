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
    required this.schemes,
    required this.words,
    required this.onOpen,
    required this.onEdit,
  });
  final AppController controller;
  final Set<String> schemes;

  /// Schemes with unknown words are missing.
  final Map<String, List<UserWordDto>> words;
  final ValueChanged<String>? onOpen;
  final ValueChanged<UserWordDto>? onEdit;

  static const _columns = 3;

  String? _count(String scheme) => switch (words[scheme]) {
    final words? => '${words.length} 条',
    null => null,
  };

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
    final shown = WidthClass.of(context) == WidthClass.compact
        ? const <UserWordDto>[]
        : (words[active] ?? const []).take(_columns * _columns).toList();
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
                        style: WidthClass.of(context) == WidthClass.compact
                            ? AppType.pagePhone
                            : AppType.page,
                      ),
                      if (_count(active) case final count?)
                        Text(
                          count,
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
              if (shown.isNotEmpty)
                Column(
                  spacing: AppSpace.s8,
                  children: [
                    for (var row = 0; row < shown.length; row += _columns)
                      Row(
                        spacing: AppSpace.s8,
                        children: [
                          for (var i = row; i < row + _columns; i++)
                            Expanded(
                              child: i < shown.length
                                  ? _WordTile(
                                      shown[i],
                                      onPress: edit == null
                                          ? null
                                          : () => edit(shown[i]),
                                    )
                                  : const SizedBox.shrink(),
                            ),
                        ],
                      ),
                  ],
                ),
            ],
          ),
        ),
        ClipRRect(
          borderRadius: const BorderRadius.vertical(
            bottom: Radius.circular(AppRadius.xl - AppDecoration.borderWidth),
          ),
          child: Column(
            children: [
              for (final (index, scheme)
                  in schemes.where((scheme) => scheme != active).indexed) ...[
                Container(
                  height: 1,
                  margin: EdgeInsets.symmetric(
                    horizontal: index == 0 ? 0 : AppSpace.s16,
                  ),
                  color: palette.line,
                ),
                SettingTile.action(
                  label: c.packageDisplayName(scheme),
                  value: _count(scheme),
                  onPress: open == null ? null : () => open(scheme),
                ),
              ],
            ],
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
