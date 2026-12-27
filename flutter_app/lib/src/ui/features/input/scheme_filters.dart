import 'dart:async' show unawaited;
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:forui/forui.dart' show FTooltip;
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../components/components.dart';

/// 全部/推荐 and the tags. A tag moves by drag, on touch after a long press so
/// that a swipe still scrolls, or with Alt and the arrow keys.
class SchemeFilters extends StatefulWidget {
  const SchemeFilters({
    super.key,
    required this.controller,
    required this.order,
    required this.onChanged,
  });
  final AppController controller;

  /// The tags that have something to show.
  final List<SchemeLibraryTag> order;
  final VoidCallback onChanged;

  @override
  State<SchemeFilters> createState() => _SchemeFiltersState();
}

class _SchemeFiltersState extends State<SchemeFilters> {
  /// Moves the strip while a tag is held at its end.
  EdgeDraggingAutoScroller? _edge;

  AppController get _c => widget.controller;

  void _change(VoidCallback change) {
    change();
    widget.onChanged();
    unawaited(_c.saveSchemeLibraryPreferences());
  }

  void _move(SchemeLibraryTag tag, SchemeLibraryTag target) => _change(() {
    final order = _c.schemeLibraryTagOrder;
    final index = order.indexOf(target);
    order.insert(index, order.removeAt(order.indexOf(tag)));
  });

  @override
  Widget build(BuildContext context) {
    final selected = _c.schemeLibraryTags;
    final recommended = widget.order.every(
      (tag) =>
          selected.contains(tag) == SchemeLibraryTag.recommended.contains(tag),
    );
    final mode = widget.order.every(selected.contains)
        ? 'all'
        : recommended
        ? 'recommended'
        : null;
    final chips = [
      Padding(
        padding: const EdgeInsets.only(right: AppSpace.s4),
        child: Segmented(
          key: const ValueKey('scheme-filter-mode'),
          label: '方案范围',
          options: const {'all': '全部', 'recommended': '推荐'},
          value: mode,
          onChanged: (value) => _change(
            () => selected
              ..clear()
              ..addAll(
                value == 'all'
                    ? SchemeLibraryTag.values
                    : SchemeLibraryTag.recommended,
              ),
          ),
        ),
      ),
      for (final (index, tag) in widget.order.indexed)
        _tag(context, tag, index),
    ];
    if (!AppDensity.of(context).isTouch) {
      return Wrap(
        spacing: AppSpace.s8,
        runSpacing: AppSpace.s8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: chips,
      );
    }
    // One strip from edge to edge of the page.
    final side = WidthClass.of(context).margin;
    return LayoutBuilder(
      builder: (context, box) => SizedBox(
        height: math.max(48, MediaQuery.textScalerOf(context).scale(20) + 16),
        child: OverflowBox(
          minWidth: box.maxWidth + 2 * side,
          maxWidth: box.maxWidth + 2 * side,
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: EdgeInsets.symmetric(horizontal: side),
            child: Row(spacing: AppSpace.s8, children: chips),
          ),
        ),
      ),
    );
  }

  Widget _tag(BuildContext context, SchemeLibraryTag tag, int index) {
    final selected = _c.schemeLibraryTags;
    final chip = AppFilterChip(
      key: ValueKey('scheme-tag-${tag.name}'),
      label: tag.label,
      selected: selected.contains(tag),
      onChanged: (value) =>
          _change(() => value ? selected.add(tag) : selected.remove(tag)),
    );
    final feedback = InheritedTheme.captureAll(
      context,
      Material(type: MaterialType.transparency, child: chip),
    );
    void step(int by) {
      final to = index + by;
      if (to >= 0 && to < widget.order.length) _move(tag, widget.order[to]);
    }

    return DragTarget<SchemeLibraryTag>(
      key: ValueKey(tag),
      onWillAcceptWithDetails: (details) => details.data != tag,
      onAcceptWithDetails: (details) => _move(details.data, tag),
      builder: (context, candidates, _) {
        final child = CallbackShortcuts(
          bindings: {
            const SingleActivator(
              LogicalKeyboardKey.arrowLeft,
              alt: true,
            ): () =>
                step(-1),
            const SingleActivator(
              LogicalKeyboardKey.arrowRight,
              alt: true,
            ): () =>
                step(1),
          },
          child: Opacity(opacity: candidates.isEmpty ? 1 : .55, child: chip),
        );
        final gone = Opacity(opacity: .35, child: chip);
        return AppDensity.of(context).isTouch
            ? LongPressDraggable(
                data: tag,
                feedback: feedback,
                childWhenDragging: gone,
                onDragStarted: () => _edge = EdgeDraggingAutoScroller(
                  Scrollable.of(context, axis: Axis.horizontal),
                  velocityScalar: 20,
                ),
                onDragUpdate: (details) => _edge?.startAutoScrollIfNecessary(
                  Rect.fromCenter(
                    center: details.globalPosition,
                    width: 64,
                    height: 1,
                  ),
                ),
                onDragEnd: (_) => _edge?.stopAutoScroll(),
                child: child,
              )
            : FTooltip(
                tipBuilder: (_, _) => const Text('拖动排序'),
                child: Draggable(
                  data: tag,
                  feedback: feedback,
                  childWhenDragging: gone,
                  child: child,
                ),
              );
      },
    );
  }
}
