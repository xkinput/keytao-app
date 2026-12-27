import 'dart:math' as math;

import 'package:flutter/rendering.dart';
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
      Expanded(flex: 2, child: word),
      Expanded(flex: 1, child: code),
      Expanded(flex: 1, child: table),
      SizedBox(
        width: MediaQuery.textScalerOf(context).scale(48),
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
          ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 32),
            child: const Center(
              child: _Columns(
                word: ColumnName('词语'),
                code: ColumnName('编码'),
                table: ColumnName('来源词表'),
                weight: ColumnName('权重', align: TextAlign.end),
              ),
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
        padding: EdgeInsets.symmetric(
          horizontal: AppSpace.s16,
          vertical: columns ? AppSpace.s4 : AppSpace.s8,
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
            : _phoneRow(context, palette, word, code, arrow),
      ),
    );
  }

  Widget _phoneRow(
    BuildContext context,
    AppPalette palette,
    Widget word,
    Widget code,
    Widget arrow,
  ) {
    final meta = AppType.caption.copyWith(
      height: 20 / 12,
      color: palette.muted,
    );
    final weightText = row.weight.isEmpty ? '—' : row.weight;
    final table = Text(
      row.table,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: meta,
    );
    final weight = Text.rich(
      TextSpan(
        children: [
          TextSpan(text: '权重 ', style: meta),
          TextSpan(text: weightText, style: meta.merge(AppType.tabular)),
        ],
      ),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
    return Row(
      spacing: AppSpace.s8,
      children: [
        Expanded(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              word,
              _PhoneMetaLine(
                gap: AppSpace.s8,
                code: code,
                source: table,
                weight: weight,
              ),
            ],
          ),
        ),
        SizedBox(
          width: 20,
          child: Align(alignment: AlignmentDirectional.centerEnd, child: arrow),
        ),
      ],
    );
  }
}

/// Lays out `[code, source, weight]` on one line: normal data matches the
/// prototype grid (`1fr auto auto`), while tight widths keep [code] visible
/// and shorten [source] before [weight] without overflowing.
class _PhoneMetaLine extends MultiChildRenderObjectWidget {
  _PhoneMetaLine({
    required this.gap,
    required Widget code,
    required Widget source,
    required Widget weight,
  }) : super(children: [code, source, weight]);

  final double gap;

  @override
  _RenderPhoneMetaLine createRenderObject(BuildContext context) =>
      _RenderPhoneMetaLine(gap: gap);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderPhoneMetaLine renderObject,
  ) => renderObject.gap = gap;
}

class _MetaParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderPhoneMetaLine extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _MetaParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _MetaParentData> {
  _RenderPhoneMetaLine({required double gap}) : _gap = gap;

  double _gap;
  set gap(double value) {
    if (value == _gap) return;
    _gap = value;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _MetaParentData) {
      child.parentData = _MetaParentData();
    }
  }

  @override
  void performLayout() {
    final code = firstChild!;
    final source = childAfter(code)!;
    final weight = childAfter(source)!;
    final maxWidth = constraints.maxWidth;
    final avail = math.max(0.0, maxWidth - _gap * 2);
    final codeW = code.getMaxIntrinsicWidth(double.infinity);
    final sourceW = source.getMaxIntrinsicWidth(double.infinity);
    final weightW = weight.getMaxIntrinsicWidth(double.infinity);

    double codeAlloc, sourceAlloc, weightAlloc;
    if (codeW + sourceW + weightW <= avail) {
      sourceAlloc = sourceW;
      weightAlloc = weightW;
      codeAlloc = avail - sourceAlloc - weightAlloc;
    } else {
      codeAlloc = math.min(codeW, avail * 0.45);
      final rem = math.max(0.0, avail - codeAlloc);
      final minSource = math.min(sourceW, math.min(40.0, rem * 0.35));
      if (weightW + minSource <= rem) {
        weightAlloc = weightW;
        sourceAlloc = math.min(sourceW, rem - weightAlloc);
      } else {
        sourceAlloc = minSource;
        weightAlloc = math.max(0.0, rem - sourceAlloc);
      }
      codeAlloc = math.max(0.0, avail - sourceAlloc - weightAlloc);
    }

    code.layout(
      BoxConstraints(minWidth: 0, maxWidth: codeAlloc),
      parentUsesSize: true,
    );
    source.layout(
      BoxConstraints(minWidth: 0, maxWidth: sourceAlloc),
      parentUsesSize: true,
    );
    weight.layout(
      BoxConstraints(minWidth: 0, maxWidth: weightAlloc),
      parentUsesSize: true,
    );

    final height = math.max(
      code.size.height,
      math.max(source.size.height, weight.size.height),
    );
    size = constraints.constrain(Size(maxWidth, height));

    final weightX = math.max(0.0, size.width - weight.size.width);
    final sourceX = math.max(
      code.size.width + _gap,
      weightX - _gap - source.size.width,
    );
    (code.parentData! as _MetaParentData).offset = Offset(
      0,
      (size.height - code.size.height) / 2,
    );
    (source.parentData! as _MetaParentData).offset = Offset(
      sourceX,
      (size.height - source.size.height) / 2,
    );
    (weight.parentData! as _MetaParentData).offset = Offset(
      weightX,
      (size.height - weight.size.height) / 2,
    );
  }

  @override
  void paint(PaintingContext context, Offset offset) =>
      defaultPaint(context, offset);

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);
}
