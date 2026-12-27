import 'dart:math' as math;

import 'package:flutter/foundation.dart' show precisionErrorTolerance;
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../theme/breakpoints.dart';

/// Cards of different heights in as many columns as fit. By default they read
/// down the first column, then down the next one; with [shortestFirst] each
/// card goes to the shortest column so the first row reads left to right.
class Masonry extends StatelessWidget {
  const Masonry({
    super.key,
    this.minColumnWidth = 240,
    this.maxColumns = 4,
    this.gap,
    this.shortestFirst = false,
    required this.children,
  });
  final double minColumnWidth;
  final int maxColumns;
  final double? gap;
  final bool shortestFirst;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final gap = this.gap ?? WidthClass.of(context).gutter;
    return LayoutBuilder(
      builder: (context, constraints) => MasonryLayout(
        columns: ((constraints.maxWidth + gap) / (minColumnWidth + gap))
            .floor()
            .clamp(1, maxColumns),
        gap: gap,
        shortestFirst: shortestFirst,
        children: children,
      ),
    );
  }
}

/// Cells in columns. By default with a [gap] they keep their order and the
/// columns are as even as that allows; with [shortestFirst] (the default when
/// [gap] is 0) the next cell goes to the shortest column, and a [border] can
/// part them.
class MasonryLayout extends MultiChildRenderObjectWidget {
  const MasonryLayout({
    super.key,
    required this.columns,
    this.columnSizing = const FlexColumnWidth(),
    this.border = BorderSide.none,
    this.gap = 0,
    bool? shortestFirst,
    required super.children,
  }) : shortestFirst = shortestFirst ?? gap == 0;

  final int columns;
  final TableColumnWidth columnSizing;
  final BorderSide border;
  final double gap;
  final bool shortestFirst;

  @override
  RenderMasonry createRenderObject(BuildContext context) =>
      RenderMasonry(columns, columnSizing, border, gap, shortestFirst);

  @override
  void updateRenderObject(BuildContext context, RenderMasonry renderObject) =>
      renderObject.update(columns, columnSizing, border, gap, shortestFirst);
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
  RenderMasonry(
    this._columns,
    this._columnSizing,
    this._border,
    this._gap,
    this._shortestFirst,
  );

  static const _slotTolerance = 16.0;

  int _columns;
  TableColumnWidth _columnSizing;
  BorderSide _border;
  double _gap;
  bool _shortestFirst;
  late double _columnWidth;
  late List<double> _bottoms;

  void update(
    int columns,
    TableColumnWidth columnSizing,
    BorderSide border,
    double gap,
    bool shortestFirst,
  ) {
    if (_columns != columns ||
        _columnSizing != columnSizing ||
        _gap != gap ||
        _shortestFirst != shortestFirst) {
      _columns = columns;
      _columnSizing = columnSizing;
      _gap = gap;
      _shortestFirst = shortestFirst;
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

  /// Where cells with these [heights] go, and where each column ends.
  (List<(int column, double top)>, List<double> bottoms) _stack(
    List<double> heights,
  ) => !_shortestFirst
      ? _balanced(heights)
      : _gap > 0
      ? _shortestFirstWithGap(heights)
      : _shortestFirstJoined(heights);

  (List<(int, double)>, List<double>) _shortestFirstWithGap(
    List<double> heights,
  ) {
    final places = <(int, double)>[];
    final bottoms = List<double>.filled(_columns, 0);
    for (final height in heights) {
      var best = 0;
      for (var column = 1; column < _columns; column++) {
        if (bottoms[column] + precisionErrorTolerance < bottoms[best]) {
          best = column;
        }
      }
      final top = bottoms[best] > 0 ? bottoms[best] + _gap : 0.0;
      places.add((best, top));
      bottoms[best] = top + height;
    }
    return (places, bottoms);
  }

  (List<(int, double)>, List<double>) _balanced(List<double> heights) {
    // Every run of cells is a height that a column can have. The lowest one
    // with which all cells find a place wins.
    final limits = <double>{};
    for (var from = 0; from < heights.length; from++) {
      var high = -_gap;
      for (var to = from; to < heights.length; to++) {
        limits.add(high += heights[to] + _gap);
      }
    }
    for (final sum in limits.toList()..sort()) {
      final limit = sum + precisionErrorTolerance;
      final places = <(int, double)>[];
      final bottoms = List<double>.filled(_columns, 0);
      var column = 0, top = 0.0;
      for (final height in heights) {
        if (top > 0 && top + height > limit) {
          column++;
          top = 0;
        }
        if (column == _columns || height > limit) break;
        places.add((column, top));
        bottoms[column] = top + height;
        top += height + _gap;
      }
      if (places.length == heights.length) return (places, bottoms);
    }
    return (const [], List<double>.filled(_columns, 0));
  }

  (List<(int, double)>, List<double>) _shortestFirstJoined(
    List<double> heights,
  ) {
    final places = <(int, double)>[];
    final bottoms = List<double>.filled(_columns, 0);
    for (final height in heights) {
      // ponytail: Align near-equal slot ends and fill the band from the left.
      final limit = bottoms.reduce(math.min) + _slotTolerance;
      final band = [
        for (var column = 0; column < _columns; column++)
          if (bottoms[column] <= limit) column,
      ];
      // Lines must meet.
      final top = band.map((column) => bottoms[column]).reduce(math.max);
      for (final column in band) {
        bottoms[column] = top;
      }
      places.add((band.first, top));
      bottoms[band.first] = top + height;
    }
    if (_columns == 1) return (places, bottoms);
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
    return (places, bottoms);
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
    final cells = _cells.toList();
    for (final child in cells) {
      child.layout(childConstraints, parentUsesSize: true);
    }
    final (places, bottoms) = _stack([
      for (final cell in cells) cell.size.height,
    ]);
    _bottoms = bottoms;
    final placed =
        <({RenderBox child, int column, double top, double height})>[];
    for (final (index, (column, top)) in places.indexed) {
      final child = cells[index];
      (child.parentData! as _MasonryParentData)
        ..column = column
        ..offset = Offset(column * (_columnWidth + _gap), top);
      placed.add((
        child: child,
        column: column,
        top: top,
        height: child.size.height,
      ));
    }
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
    final cells = _cells.toList();
    final heights = [
      for (final cell in cells) cell.getDryLayout(childConstraints).height,
    ];
    final (places, bottoms) = _stack(heights);
    final placed = [
      for (final (index, (column, top)) in places.indexed)
        (child: cells[index], column: column, top: top, height: heights[index]),
    ];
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
    return _stack([
      for (final cell in _cells) cell.getMaxIntrinsicHeight(columnWidth),
    ]).$2.reduce(math.max);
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
