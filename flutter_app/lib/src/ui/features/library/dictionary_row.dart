import 'package:material_ui/material_ui.dart';

import '../../../rust/api/core.dart' show DictionaryRowDto;
import '../../app_icons.dart';
import '../../components/components.dart';
import 'library_widgets.dart';

/// The parts of a line, from the word to the arrow at the end.
class _Columns extends StatelessWidget {
  const _Columns({
    required this.word,
    required this.code,
    required this.table,
    required this.weight,
    this.end,
  });
  final Widget word, code, table, weight;
  final Widget? end;

  @override
  Widget build(BuildContext context) => Row(
    spacing: AppSpace.s16,
    children: [
      Expanded(flex: 4, child: word),
      Expanded(flex: 2, child: code),
      Expanded(flex: 3, child: table),
      SizedBox(
        width: MediaQuery.textScalerOf(context).scale(56),
        child: weight,
      ),
      SizedBox(width: AppIconSize.small, child: end),
    ],
  );
}

/// How many words there are, and the names of the columns.
class DictionaryHead extends StatelessWidget {
  const DictionaryHead({
    super.key,
    required this.total,
    required this.columns,
    required this.action,
  });

  /// Null while it is not known.
  final int? total;
  final bool columns;
  final Widget? action;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: AppSpace.s16),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ConstrainedBox(
          constraints: BoxConstraints(
            minHeight: AppDensity.of(context).control + AppSpace.s24,
          ),
          child: Row(
            spacing: AppSpace.s8,
            children: [
              Expanded(
                child: Wrap(
                  spacing: AppSpace.s8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Semantics(
                      header: true,
                      child: const Text('词条', style: AppType.title),
                    ),
                    if (total case final total?)
                      Text(
                        '共 $total 条',
                        style: AppType.body
                            .merge(AppType.tabular)
                            .copyWith(color: AppPalette.of(context).muted),
                      ),
                  ],
                ),
              ),
              ?action,
            ],
          ),
        ),
        if (columns)
          const Padding(
            padding: EdgeInsets.only(bottom: AppSpace.s8),
            child: _Columns(
              word: ColumnName('词语'),
              code: ColumnName('编码'),
              table: ColumnName('来源词表'),
              weight: ColumnName('权重', align: TextAlign.end),
            ),
          ),
      ],
    ),
  );
}

/// One word of a scheme. Pressing it opens its code.
class DictionaryRow extends StatelessWidget {
  const DictionaryRow({
    super.key,
    required this.row,
    required this.columns,
    required this.onPress,
  });
  final DictionaryRowDto row;

  /// All parts side by side.
  final bool columns;
  final VoidCallback? onPress;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);
    final muted = AppType.body.copyWith(color: palette.muted);
    final word = Wrap(
      spacing: AppSpace.s8,
      runSpacing: AppSpace.s2,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Text(
          row.word,
          style: density.labelStyle.copyWith(fontWeight: FontWeight.w600),
        ),
        if (row.overridden) const StatusBadge('已修改', tone: Tone.accent),
      ],
    );
    final code = Text(
      row.code,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: codeStyle(context, muted),
    );
    final arrow = Icon(
      AppIcons.chevronRight,
      size: AppIconSize.small,
      color: palette.muted,
    );
    return Pressable(
      label: [
        row.word,
        row.code,
        row.table,
        if (row.weight.isNotEmpty) '权重 ${row.weight}',
        if (row.overridden) '已修改',
      ].join('，'),
      ringInside: true,
      bounce: false,
      onPress: onPress,
      builder: (context, state) => Container(
        color: switch (state) {
          PressState.hovered => palette.hover,
          PressState.pressed => palette.control,
          _ => null,
        },
        constraints: BoxConstraints(
          minHeight: columns ? density.row : density.rowTall,
        ),
        alignment: AlignmentDirectional.centerStart,
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpace.s16,
          vertical: AppSpace.s4,
        ),
        child: columns
            ? _Columns(
                word: word,
                code: code,
                table: Text(
                  row.table,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: muted,
                ),
                weight: Text(
                  row.weight.isEmpty ? '—' : row.weight,
                  textAlign: TextAlign.end,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: muted.merge(AppType.tabular),
                ),
                end: arrow,
              )
            : Row(
                spacing: AppSpace.s8,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        word,
                        Row(
                          spacing: AppSpace.s8,
                          children: [
                            Expanded(flex: 2, child: code),
                            Expanded(
                              flex: 3,
                              child: Text(
                                [
                                  row.table,
                                  if (row.weight.isNotEmpty) '权重 ${row.weight}',
                                ].join(' · '),
                                textAlign: TextAlign.end,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: AppType.caption.copyWith(
                                  color: palette.muted,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  arrow,
                ],
              ),
      ),
    );
  }
}
