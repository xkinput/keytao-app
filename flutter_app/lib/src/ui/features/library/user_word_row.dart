import 'package:material_ui/material_ui.dart';

import '../../../rust/api/types.dart';
import '../../components/components.dart';
import 'library_widgets.dart';

bool hasConflict(UserWordComparisonDto comparison) =>
    comparison.status == 'code_taken' || comparison.status == 'word_has_code';

/// Where every line starts its word, with room for the box to tick.
double _start(BuildContext context, bool ticks) => ticks
    ? AppSpace.s4 + AppDensity.of(context).control + AppSpace.s4
    : AppSpace.s16;

double _actionWidth(BuildContext context) =>
    AppDensity.of(context).isTouch ? 72 : 56;

double _height(BuildContext context, bool columns) =>
    columns ? AppDensity.of(context).row : AppDensity.of(context).rowTall;

double _codeWidth(BuildContext context) =>
    MediaQuery.textScalerOf(context).scale(120);

class UserWordsHead extends StatelessWidget {
  const UserWordsHead({super.key, required this.ticks});
  final bool ticks;

  @override
  Widget build(BuildContext context) => Padding(
    padding: EdgeInsets.only(
      left: _start(context, ticks),
      right: AppSpace.s12 + _actionWidth(context) + AppSpace.s4,
      top: AppSpace.s8,
      bottom: AppSpace.s8,
    ),
    child: Row(
      spacing: AppSpace.s16,
      children: [
        const Expanded(child: ColumnName('词语')),
        SizedBox(width: _codeWidth(context), child: const ColumnName('编码')),
      ],
    ),
  );
}

/// One word. The line opens it; the box and [action] stand for themselves.
class UserWordRow extends StatelessWidget {
  const UserWordRow({
    super.key,
    required this.entry,
    required this.columns,
    required this.ticks,
    required this.selected,
    required this.onSelect,
    required this.badges,
    required this.onEdit,
    required this.action,
    this.wordTextStyle,
    this.codeTextStyle,
    this.codeWidth,
    this.palette,
    this.density,
  });
  final UserWordDto entry;

  /// Word and code side by side.
  final bool columns;

  /// Whether some line of the list has a box to tick.
  final bool ticks;

  /// Null for a word that cannot be ticked.
  final bool? selected;
  final ValueChanged<bool>? onSelect;
  final List<StatusBadge> badges;
  final VoidCallback? onEdit;
  final Widget action;
  final TextStyle? wordTextStyle;
  final TextStyle? codeTextStyle;
  final double? codeWidth;
  final AppPalette? palette;
  final AppDensity? density;

  @override
  Widget build(BuildContext context) {
    final palette = this.palette ?? AppPalette.of(context);
    final density = this.density ?? AppDensity.of(context);
    final rowHeight = columns ? density.row : density.rowTall;
    final startInset = ticks
        ? AppSpace.s4 + density.control + AppSpace.s4
        : AppSpace.s16;
    final actionWidth = density.isTouch ? 72.0 : 56.0;
    final wordText = Text(
      entry.word,
      style:
          wordTextStyle ??
          density.labelStyle.copyWith(fontWeight: FontWeight.w600),
    );
    final word = badges.isEmpty
        ? wordText
        : Wrap(
            spacing: AppSpace.s8,
            runSpacing: AppSpace.s2,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [wordText, ...badges],
          );
    final code = Text(
      entry.code,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: codeTextStyle ?? codeStyle(context).copyWith(color: palette.muted),
    );
    final line = Padding(
      padding: EdgeInsets.fromLTRB(
        selected == null ? startInset : AppSpace.s4,
        AppSpace.s4,
        AppSpace.s12,
        AppSpace.s4,
      ),
      child: columns
          ? Row(
              spacing: AppSpace.s16,
              children: [
                Expanded(child: word),
                SizedBox(width: codeWidth ?? _codeWidth(context), child: code),
              ],
            )
          : Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [word, code],
            ),
    );
    final name = badges.isEmpty
        ? '${entry.word}，${entry.code}'
        : [
            entry.word,
            entry.code,
            for (final badge in badges) badge.label,
          ].join('，');
    return ConstrainedBox(
      constraints: BoxConstraints(minHeight: rowHeight),
      child: Stack(
        alignment: AlignmentDirectional.centerStart,
        children: [
          if (onEdit case final onEdit?)
            Positioned.fill(
              child: Pressable(
                label: name,
                ringInside: true,
                bounce: false,
                onPress: onEdit,
                builder: (context, state) => ColoredBox(
                  color: switch (state) {
                    PressState.hovered => palette.hover,
                    PressState.pressed => palette.control,
                    _ => const Color(0x00000000),
                  },
                ),
              ),
            ),
          Row(
            children: [
              if (selected case final value?)
                Padding(
                  padding: const EdgeInsets.only(left: AppSpace.s4),
                  child: TickBox(
                    label: '选择 ${entry.word}',
                    value: value,
                    onChanged: onSelect,
                  ),
                ),
              Expanded(
                child: IgnorePointer(
                  child: Semantics(
                    label: onEdit == null ? name : null,
                    child: ExcludeSemantics(child: line),
                  ),
                ),
              ),
              Container(
                constraints: BoxConstraints(
                  minWidth: columns ? actionWidth : 0,
                ),
                margin: const EdgeInsets.only(right: AppSpace.s4),
                alignment: AlignmentDirectional.centerEnd,
                // As high as the line, not as the list.
                height: rowHeight,
                child: action,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Stands in the place of a deleted word while it can come back.
class DeletedWordRow extends StatelessWidget {
  const DeletedWordRow({
    super.key,
    required this.word,
    required this.columns,
    required this.onUndo,
  });
  final String word;
  final bool columns;
  final VoidCallback? onUndo;

  @override
  Widget build(BuildContext context) => Semantics(
    container: true,
    liveRegion: true,
    child: ConstrainedBox(
      constraints: BoxConstraints(minHeight: _height(context, columns)),
      child: Padding(
        padding: const EdgeInsets.only(left: AppSpace.s16, right: AppSpace.s4),
        child: Row(
          spacing: AppSpace.s8,
          children: [
            Expanded(
              child: Text(
                '已删除 $word',
                style: AppType.body.copyWith(
                  color: AppPalette.of(context).muted,
                ),
              ),
            ),
            AppButton('撤销', rank: ButtonRank.ghost, onPress: onUndo),
          ],
        ),
      ),
    ),
  );
}
