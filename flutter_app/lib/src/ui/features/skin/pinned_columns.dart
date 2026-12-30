import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../../components/components.dart';
import '../../components/preview_stage.dart' show StickySlot;

/// One column of [PinnedColumns]: [pinned] stays below the header while
/// [body] scrolls away under it.
typedef PinnedColumn = ({int flex, Widget? pinned, Widget? body});

/// The columns of a wide page, each with its own pinned preview, for
/// `PageScaffold.sliver`.
///
/// The columns count as equally high, so a preview stays until the end of the
/// page, also next to a longer column. Slivers cannot do that: a pinned header
/// leaves with its own group.
class PinnedColumns extends StatefulWidget {
  const PinnedColumns({
    super.key,
    required this.columns,
    this.glass = true,
    this.grid = false,
  });
  final List<PinnedColumn> columns;

  /// Whether pinned previews use the glass stage treatment.
  final bool glass;

  /// Uses 12-column CSS grid shares (`(width + gutter) * flex / parts - gutter`)
  /// instead of `fr` shares (`(width - gutter * (n - 1)) * flex / parts`).
  final bool grid;

  @override
  State<PinnedColumns> createState() => _PinnedColumnsState();
}

class _PinnedColumnsState extends State<PinnedColumns> {
  final _render = GlobalKey();
  final _scrolled = ValueNotifier<bool>(false);
  ScrollPosition? _position;
  bool _pinned = false;

  @override
  void initState() {
    super.initState();
    FocusManager.instance.addListener(_showFocus);
  }

  void _syncScrolled() {
    final pos = _position;
    final next = _pinned && pos != null && pos.hasPixels && pos.pixels > 4;
    if (_scrolled.value != next) _scrolled.value = next;
  }

  void _attachPosition(ScrollPosition position, bool pinned) {
    _pinned = pinned;
    if (!identical(_position, position)) {
      _position?.removeListener(_syncScrolled);
      _position = position;
      _position!.addListener(_syncScrolled);
    }
    final next = _pinned && position.hasPixels && position.pixels > 4;
    if (_scrolled.value != next) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _syncScrolled();
      });
    }
  }

  @override
  void dispose() {
    _position?.removeListener(_syncScrolled);
    _scrolled.dispose();
    FocusManager.instance.removeListener(_showFocus);
    super.dispose();
  }

  /// The scroll view knows nothing about the previews in here: moving the
  /// focus up would leave the field behind one.
  void _showFocus() => WidgetsBinding.instance.addPostFrameCallback((_) {
    final focus = FocusManager.instance.primaryFocus?.context;
    final field = focus?.findRenderObject();
    final render = _render.currentContext?.findRenderObject();
    if (!mounted || field is! RenderBox || render is! _RenderPinnedColumns) {
      return;
    }
    final covered = render.coveredBy(field);
    if (covered <= 0) return;
    final position = Scrollable.of(context).position;
    position.jumpTo(math.max(0, position.pixels - covered - AppSpace.s8));
  });

  @override
  Widget build(BuildContext context) {
    final height = MediaQuery.sizeOf(context).height;
    // As in PageScaffold: a low window needs the room for the page.
    final pinned = height >= 600;
    final position = Scrollable.of(context).position;
    _attachPosition(position, pinned);
    final children = [
      for (final column in widget.columns) ...[
        column.pinned == null
            ? null
            : widget.glass
            ? ValueListenableBuilder<bool>(
                valueListenable: _scrolled,
                builder: (context, scrolled, child) => StickySlot(
                  scrolled: scrolled,
                  child: child!,
                ),
                child: column.pinned,
              )
            : column.pinned,
        column.body,
      ],
    ];
    // The focus goes down one column and then the next. By position it would
    // jump between them.
    return FocusTraversalGroup(
      policy: OrderedTraversalPolicy(),
      child: _PinnedColumns(
        key: _render,
        flex: [for (final column in widget.columns) column.flex],
        gutter: WidthClass.of(context).gutter,
        grid: widget.grid,
        header: pinned ? MediaQuery.paddingOf(context).top + 72 : null,
        children: [
          for (final (slot, child) in children.indexed)
            child == null
                ? null
                : FocusTraversalOrder(
                    order: NumericFocusOrder(slot.toDouble()),
                    child: FocusTraversalGroup(child: child),
                  ),
        ],
      ),
    );
  }
}

/// Slots: two for each column, first what is pinned, then the body.
class _PinnedColumns
    extends SlottedMultiChildRenderObjectWidget<int, RenderBox> {
  const _PinnedColumns({
    super.key,
    required this.flex,
    required this.gutter,
    required this.grid,
    required this.header,
    required this.children,
  });
  final List<int> flex;
  final double gutter;
  final bool grid;
  final double? header;
  final List<Widget?> children;

  @override
  Iterable<int> get slots => Iterable.generate(children.length);

  @override
  Widget? childForSlot(int slot) => children[slot];

  @override
  _RenderPinnedColumns createRenderObject(BuildContext context) =>
      _RenderPinnedColumns(this);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderPinnedColumns renderObject,
  ) => renderObject.widget = this;
}

class _RenderPinnedColumns extends RenderSliver
    with
        SlottedContainerRenderObjectMixin<int, RenderBox>,
        RenderSliverHelpers {
  _RenderPinnedColumns(this._widget);

  _PinnedColumns _widget;
  set widget(_PinnedColumns value) {
    final sameLayout =
        _widget.gutter == value.gutter &&
        _widget.grid == value.grid &&
        _widget.header == value.header &&
        _widget.flex.length == value.flex.length &&
        [
          for (var i = 0; i < value.flex.length; i++)
            _widget.flex[i] == value.flex[i],
        ].every((e) => e);
    _widget = value;
    if (!sameLayout) markNeedsLayout();
  }

  /// Between a preview and what follows it, and between header and preview.
  static const _gap = AppSpace.s16, _below = AppSpace.s8;

  final _clips = <int, LayerHandle<ClipRectLayer>>{};
  final _left = <int, double>{};
  int get _count => _widget.flex.length;

  @override
  void setupParentData(RenderObject child) {
    if (child.parentData is! SliverPhysicalParentData) {
      child.parentData = SliverPhysicalParentData();
    }
  }

  int _slotOf(RenderBox child) =>
      Iterable<int>.generate(_count * 2)
          .firstWhere((slot) => childForSlot(slot) == child);

  @override
  void performLayout() {
    final width = constraints.crossAxisExtent, gutter = _widget.gutter;
    final parts = _widget.flex.fold(0, (sum, part) => sum + part);
    var left = 0.0, height = 0.0;
    final available = width - gutter * (_count - 1);
    for (var column = 0; column < _count; column++) {
      // Matches CSS grid-template-columns: <flex>fr (or 12-col span when grid).
      final own = _widget.grid
          ? (width + gutter) * _widget.flex[column] / parts - gutter
          : available * _widget.flex[column] / parts;
      _left[column] = left;
      left += own + gutter;
      for (final slot in [column * 2, column * 2 + 1]) {
        childForSlot(slot)
            ?.layout(BoxConstraints.tightFor(width: own), parentUsesSize: true);
      }
      final body = childForSlot(column * 2 + 1);
      height = math.max(
        height,
        body == null
            ? childForSlot(column * 2)?.size.height ?? 0
            : _bodyTop(column) + body.size.height,
      );
    }
    final painted = calculatePaintOffset(constraints, from: 0, to: height);
    geometry = SliverGeometry(
      scrollExtent: height,
      paintExtent: painted,
      maxPaintExtent: height,
      cacheExtent: calculateCacheOffset(constraints, from: 0, to: height),
      hasVisualOverflow: true,
    );
  }

  double _bodyTop(int column) {
    final pinned = childForSlot(column * 2);
    return pinned == null ? 0 : pinned.size.height + _gap;
  }

  /// Where the preview lies, counted from the top of the sliver.
  double _pinnedTop(int column) {
    final header = _widget.header;
    final size = childForSlot(column * 2)!.size.height;
    final view = constraints.viewportMainAxisExtent;
    if (header == null || header + _below + size > view) return 0;
    final top = view - constraints.remainingPaintExtent;
    final wanted = constraints.scrollOffset + header + _below - top;
    return wanted.clamp(0, math.max(0, geometry!.scrollExtent - size));
  }

  /// How far [field] lies behind the preview of its column.
  double coveredBy(RenderBox field) {
    for (var column = 0; column < _count; column++) {
      final body = childForSlot(column * 2 + 1);
      if (body == null || childForSlot(column * 2) == null) continue;
      RenderObject? node = field;
      while (node != null && node != body) {
        node = node.parent;
      }
      if (node == null || !field.attached || !field.hasSize) continue;
      final top = field.localToGlobal(Offset.zero, ancestor: body).dy;
      final edge = _pinnedTop(column) + childForSlot(column * 2)!.size.height;
      return edge - _bodyTop(column) - top;
    }
    return 0;
  }

  @override
  double childMainAxisPosition(RenderBox child) =>
      childScrollOffset(child) - constraints.scrollOffset;

  @override
  double childCrossAxisPosition(RenderBox child) => _left[_slotOf(child) ~/ 2]!;

  @override
  double childScrollOffset(RenderBox child) {
    final slot = _slotOf(child);
    return slot.isEven ? _pinnedTop(slot ~/ 2) : _bodyTop(slot ~/ 2);
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    if (!geometry!.visible) return;
    Offset at(RenderBox child) =>
        offset +
        Offset(childCrossAxisPosition(child), childMainAxisPosition(child));
    for (var column = 0; column < _count; column++) {
      final body = childForSlot(column * 2 + 1);
      if (body == null) continue;
      final pinned = childForSlot(column * 2);
      if (pinned == null) {
        context.paintChild(body, at(body));
        continue;
      }
      // Nothing shows between the header and the preview.
      final top = childMainAxisPosition(pinned) + AppRadius.lg;
      final clip = _clips[column] ??= LayerHandle<ClipRectLayer>();
      clip.layer = context.pushClipRect(
        needsCompositing,
        offset,
        Rect.fromLTRB(
          -AppSpace.s48,
          top,
          constraints.crossAxisExtent + AppSpace.s48,
          math.max(top, constraints.viewportMainAxisExtent),
        ),
        (context, _) => context.paintChild(body, at(body)),
        oldLayer: clip.layer,
      );
    }
    for (var column = 0; column < _count; column++) {
      final pinned = childForSlot(column * 2);
      if (pinned != null) context.paintChild(pinned, at(pinned));
    }
  }

  @override
  void applyPaintTransform(RenderBox child, Matrix4 transform) =>
      applyPaintTransformForBoxChild(child, transform);

  @override
  bool hitTestChildren(
    SliverHitTestResult result, {
    required double mainAxisPosition,
    required double crossAxisPosition,
  }) {
    for (var column = 0; column < _count; column++) {
      for (final slot in [column * 2, column * 2 + 1]) {
        final child = childForSlot(slot);
        if (child == null) continue;
        final left = childCrossAxisPosition(child);
        if (crossAxisPosition < left ||
            crossAxisPosition >= left + child.size.width) {
          continue;
        }
        if (hitTestBoxChild(
          BoxHitTestResult.wrap(result),
          child,
          mainAxisPosition: mainAxisPosition,
          crossAxisPosition: crossAxisPosition,
        )) {
          return true;
        }
        // Behind the preview and above it nothing can be pressed.
        if (slot.isEven &&
            mainAxisPosition <
                childMainAxisPosition(child) + child.size.height) {
          break;
        }
      }
    }
    return false;
  }

  @override
  void dispose() {
    for (final clip in _clips.values) {
      clip.layer = null;
    }
    super.dispose();
  }
}
