import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../theme/breakpoints.dart';

/// Cards of different heights in as many columns as fit.
class Masonry extends StatelessWidget {
  const Masonry({
    super.key,
    this.minColumnWidth = 240,
    this.maxColumns = 4,
    required this.children,
  });
  final double minColumnWidth;
  final int maxColumns;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final gap = WidthClass.of(context).gutter;
      return MasonryLayout(
        columns: ((constraints.maxWidth + gap) / (minColumnWidth + gap))
            .floor()
            .clamp(1, maxColumns),
        gap: gap,
        children: children,
      );
    },
  );
}

/// Cells in columns: the next cell goes to the shortest one. With no [gap] a
/// [border] can part the cells.
class MasonryLayout extends MultiChildRenderObjectWidget {
  const MasonryLayout({
    super.key,
    required this.columns,
    this.columnSizing = const FlexColumnWidth(),
    this.border = BorderSide.none,
    this.gap = 0,
    required super.children,
  });

  final int columns;
  final TableColumnWidth columnSizing;
  final BorderSide border;
  final double gap;

  @override
  RenderMasonry createRenderObject(BuildContext context) =>
      RenderMasonry(columns, columnSizing, border, gap);

  @override
  void updateRenderObject(BuildContext context, RenderMasonry renderObject) =>
      renderObject.update(columns, columnSizing, border, gap);
}

/// A cell that grows to the height of its row.
class MasonryFillCell extends ParentDataWidget<_MasonryParentData> {
  const MasonryFillCell({super.key, required super.child});

  @override
  void applyParentData(RenderObject renderObject) {
    final data = renderObject.parentData! as _MasonryParentData;
    if (!data.fillRow) {
      data.fillRow = true;
      renderObject.parent?.markNeedsLayout();
    }
  }

  @override
  Type get debugTypicalAncestorWidgetClass => MasonryLayout;
}

class _MasonryParentData extends ContainerBoxParentData<RenderBox> {
  late int column;
  bool fillRow = false;
}

class RenderMasonry extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _MasonryParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _MasonryParentData> {
  RenderMasonry(this._columns, this._columnSizing, this._border, this._gap);

  static const _slotTolerance = 16.0;

  int _columns;
  TableColumnWidth _columnSizing;
  BorderSide _border;
  double _gap;
  late double _columnWidth;
  late List<double> _bottoms;

  void update(
    int columns,
    TableColumnWidth columnSizing,
    BorderSide border,
    double gap,
  ) {
    if (_columns != columns || _columnSizing != columnSizing || _gap != gap) {
      _columns = columns;
      _columnSizing = columnSizing;
      _gap = gap;
      markNeedsLayout();
    }
    if (_border != border) {
      _border = border;
      markNeedsPaint();
    }
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _MasonryParentData) {
      child.parentData = _MasonryParentData();
    }
  }

  Iterable<RenderBox> get _cells sync* {
    for (var child = firstChild; child != null; child = childAfter(child)) {
      yield child;
    }
  }

  double _widthFor(BoxConstraints constraints) => constraints.hasBoundedWidth
      ? (constraints.maxWidth - _gap * (_columns - 1)) / _columns
      : constraints.constrainWidth(computeMaxIntrinsicWidth(double.infinity));

  List<double> _stack(
    double Function(RenderBox child, int column, double top) place,
  ) {
    final bottoms = List<double>.filled(_columns, 0);
    for (final child in _cells) {
      // ponytail: Align near-equal slot ends and fill the band from the left.
      final limit = bottoms.reduce(math.min) + _slotTolerance;
      final band = [
        for (var column = 0; column < _columns; column++)
          if (bottoms[column] <= limit) column,
      ];
      final column = band.first;
      var top = bottoms[column];
      // Lines must meet; cards with a gap keep that gap instead.
      if (_gap == 0) {
        top = band.map((column) => bottoms[column]).reduce(math.max);
        for (final column in band) {
          bottoms[column] = top;
        }
      }
      bottoms[column] = top + place(child, column, top) + _gap;
    }
    if (_gap > 0) return [for (final bottom in bottoms) bottom - _gap];
    if (_columns == 1) return bottoms;
    final columnsByBottom = List<int>.generate(_columns, (column) => column)
      ..sort((a, b) => bottoms[b].compareTo(bottoms[a]));
    var previousBottom = bottoms[columnsByBottom.first];
    var groupMax = previousBottom;
    for (final column in columnsByBottom.skip(1)) {
      final bottom = bottoms[column];
      if (previousBottom - bottom > _slotTolerance) groupMax = bottom;
      bottoms[column] = groupMax;
      previousBottom = bottom;
    }
    return bottoms;
  }

  double _fillTargetHeight(
    List<({RenderBox child, int column, double top, double height})> placed,
    double top,
    double currentHeight,
  ) {
    var sameRow = 0.0;
    var anyRow = 0.0;
    for (final entry in placed) {
      if ((entry.child.parentData! as _MasonryParentData).fillRow) continue;
      if (entry.height > anyRow) anyRow = entry.height;
      if ((entry.top - top).abs() <= _slotTolerance && entry.height > sameRow) {
        sameRow = entry.height;
      }
    }
    return math.max(currentHeight, sameRow > 0 ? sameRow : anyRow);
  }

  @override
  void performLayout() {
    _columnWidth = _widthFor(constraints);
    final childConstraints = BoxConstraints.tightFor(width: _columnWidth);
    final placed =
        <({RenderBox child, int column, double top, double height})>[];
    _bottoms = _stack((child, column, top) {
      child.layout(childConstraints, parentUsesSize: true);
      (child.parentData! as _MasonryParentData)
        ..column = column
        ..offset = Offset(column * (_columnWidth + _gap), top);
      placed.add((
        child: child,
        column: column,
        top: top,
        height: child.size.height,
      ));
      return child.size.height;
    });
    for (final entry in placed) {
      if (!(entry.child.parentData! as _MasonryParentData).fillRow) continue;
      final targetHeight = _fillTargetHeight(placed, entry.top, entry.height);
      if (targetHeight > entry.height) {
        entry.child.layout(
          BoxConstraints.tightFor(width: _columnWidth, height: targetHeight),
          parentUsesSize: true,
        );
        _bottoms[entry.column] = math.max(
          _bottoms[entry.column],
          entry.top + targetHeight,
        );
      }
    }
    size = constraints.constrain(
      Size(
        _columnWidth * _columns + _gap * (_columns - 1),
        math.max(0, _bottoms.reduce(math.max)),
      ),
    );
  }

  @override
  Size computeDryLayout(BoxConstraints constraints) {
    final width = _widthFor(constraints);
    final childConstraints = BoxConstraints.tightFor(width: width);
    final placed =
        <({RenderBox child, int column, double top, double height})>[];
    final bottoms = _stack((child, column, top) {
      final height = child.getDryLayout(childConstraints).height;
      placed.add((child: child, column: column, top: top, height: height));
      return height;
    });
    for (final entry in placed) {
      if (!(entry.child.parentData! as _MasonryParentData).fillRow) continue;
      final targetHeight = _fillTargetHeight(placed, entry.top, entry.height);
      if (targetHeight > entry.height) {
        bottoms[entry.column] = math.max(
          bottoms[entry.column],
          entry.top + targetHeight,
        );
      }
    }
    return constraints.constrain(
      Size(
        width * _columns + _gap * (_columns - 1),
        math.max(0, bottoms.reduce(math.max)),
      ),
    );
  }

  @override
  double computeMinIntrinsicWidth(double height) =>
      _columnSizing.minIntrinsicWidth(_cells, double.infinity);

  @override
  double computeMaxIntrinsicWidth(double height) =>
      _columnSizing.maxIntrinsicWidth(_cells, double.infinity);

  @override
  double computeMinIntrinsicHeight(double width) =>
      computeMaxIntrinsicHeight(width);

  @override
  double computeMaxIntrinsicHeight(double width) {
    final columnWidth = _widthFor(BoxConstraints.tightForFinite(width: width));
    return _stack((child, _, _) => child.getMaxIntrinsicHeight(columnWidth))
        .reduce(math.max);
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);

  bool _isNestedGrid(RenderBox? child) => switch (child) {
    RenderMasonry() => true,
    RenderAbstractLayoutBuilderMixin<BoxConstraints, RenderBox>(:final child) =>
      _isNestedGrid(child),
    _ => false,
  };

  @override
  void paint(PaintingContext context, Offset offset) {
    defaultPaint(context, offset);
    if (_border.style == BorderStyle.none) return;
    final canvas = context.canvas;
    if (_columns == 1) {
      // TableBorder centers inside strokes and insets the final stroke.
      TableBorder(
        horizontalInside: _border,
        bottom: _isNestedGrid(lastChild) ? BorderSide.none : _border,
      ).paint(
        canvas,
        offset & Size(_columnWidth, _bottoms.single),
        columns: const [],
        rows: [
          for (final child in _cells)
            if (child != lastChild && !_isNestedGrid(child))
              (child.parentData! as _MasonryParentData).offset.dy +
                  child.size.height,
        ],
      );
      return;
    }

    final paint = _border.toPaint();
    for (var column = 1; column < _columns; column++) {
      final x = column * _columnWidth;
      canvas.drawLine(
        offset + Offset(x, 0),
        offset + Offset(x, math.max(_bottoms[column - 1], _bottoms[column])),
        paint,
      );
    }
    // Each slot ends at the next cell's top or the final column bottom.
    final slotEnds = _bottoms.toList();
    for (var child = lastChild; child != null; child = childBefore(child)) {
      final data = child.parentData! as _MasonryParentData;
      final slotEnd = slotEnds[data.column];
      slotEnds[data.column] = data.offset.dy;
      if (_isNestedGrid(child)) continue;
      final start = offset + Offset(data.offset.dx, slotEnd);
      canvas.drawLine(start, start + Offset(_columnWidth, 0), paint);
    }
  }
}
