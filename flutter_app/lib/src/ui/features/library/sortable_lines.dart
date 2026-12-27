import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:material_ui/material_ui.dart';

import '../../app_icons.dart';
import '../../components/components.dart';

/// A short list that is sorted by the grips of its lines, or with the arrow
/// keys on a grip. It scrolls by itself, so that a line can be dragged past
/// its edge.
class SortableLines extends StatefulWidget {
  const SortableLines({
    super.key,
    required this.names,
    required this.onMove,
    this.selected,
    required this.line,
  });
  final List<String> names;

  /// Null means a fixed order without grips.
  final void Function(int from, int to)? onMove;

  /// The marked line.
  final int? selected;
  final Widget Function(BuildContext context, int index) line;

  @override
  State<SortableLines> createState() => _SortableLinesState();
}

class _SortableLinesState extends State<SortableLines> {
  final _grips = <int, FocusNode>{};

  @override
  void dispose() {
    for (final node in _grips.values) {
      node.dispose();
    }
    super.dispose();
  }

  void _step(int from, int to) {
    if (to < 0 || to >= widget.names.length) return;
    widget.onMove!(from, to);
    // The next arrow key moves the same line again.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _grips[to]?.requestFocus();
    });
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);
    final names = widget.names;
    final sorted = widget.onMove != null && names.length > 1;
    Widget line(BuildContext context, int index) => Container(
      // The same text can stand in the list twice.
      key: ValueKey((
        names[index],
        names.take(index).where((name) => name == names[index]).length,
      )),
      constraints: BoxConstraints(minHeight: density.row),
      decoration: AppDecoration(
        gradient: index == widget.selected ? palette.softFill : null,
      ),
      foregroundDecoration: index == 0
          ? null
          : BoxDecoration(
              border: Border(top: BorderSide(color: palette.line)),
            ),
      padding: EdgeInsets.only(
        left: sorted ? AppSpace.s4 : AppSpace.s16,
        right: AppSpace.s4,
      ),
      child: Row(
        spacing: AppSpace.s8,
        children: [
          if (sorted)
            ReorderableDragStartListener(
              index: index,
              child: CallbackShortcuts(
                bindings: {
                  const SingleActivator(LogicalKeyboardKey.arrowUp): () =>
                      _step(index, index - 1),
                  const SingleActivator(LogicalKeyboardKey.arrowDown): () =>
                      _step(index, index + 1),
                },
                child: Pressable(
                  label: '拖动排序，${names[index]}',
                  bounce: false,
                  focusNode: _grips[index] ??= FocusNode(),
                  onPress: () {},
                  builder: (context, _) => MouseRegion(
                    cursor: SystemMouseCursors.grab,
                    child: SizedBox.square(
                      dimension: density.control,
                      child: Icon(
                        AppIcons.gripVertical,
                        size: AppIconSize.normal,
                        color: palette.muted,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          Expanded(child: widget.line(context, index)),
        ],
      ),
    );
    return Container(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * .45,
      ),
      decoration: AppDecoration(
        color: palette.surfaceFill,
        border: palette.line,
        highlight: palette.highlight,
        radius: AppRadius.lg,
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(
          AppRadius.lg - AppDecoration.borderWidth,
        ),
        child: ReorderableListView.builder(
          shrinkWrap: true,
          primary: false,
          buildDefaultDragHandles: false,
          itemCount: names.length,
          onReorderItem: (from, to) => widget.onMove?.call(from, to),
          proxyDecorator: (child, _, _) => PaletteScope(
            palette: palette.opaque,
            child: Material(
              type: MaterialType.transparency,
              child: DecoratedBox(
                decoration: AppDecoration(
                  color: palette.opaque.floatFill,
                  shadows: palette.shadowFloat,
                  radius: AppRadius.sm,
                ),
                child: child,
              ),
            ),
          ),
          itemBuilder: line,
        ),
      ),
    );
  }
}
