import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';

import '../../components/components.dart';

/// A text field on a value that lives elsewhere. It takes a new [value] when
/// something else changed it, and never disturbs what is being typed.
class DraftField extends StatefulWidget {
  const DraftField({
    super.key,
    required this.scope,
    this.inputKey,
    required this.label,
    this.hideLabel = false,
    required this.value,
    this.placeholder,
    this.error,
    this.trailing,
    required this.onChanged,
  });

  /// Names what is edited. With another one the field starts anew.
  final String scope;
  final Key? inputKey;
  final String label;
  final bool hideLabel;
  final String value;
  final String? placeholder, error;
  final Widget? trailing;
  final ValueChanged<String> onChanged;

  @override
  State<DraftField> createState() => _DraftFieldState();
}

class _DraftFieldState extends State<DraftField> {
  late final _text = TextEditingController(text: widget.value);
  late String _sent = widget.value;

  /// The next new value is the answer to what was typed here.
  bool _typed = false;

  @override
  void didUpdateWidget(DraftField old) {
    super.didUpdateWidget(old);
    final moved = old.scope != widget.scope;
    if (moved || !_typed && old.value != widget.value) {
      _sent = widget.value;
      if (_text.text != widget.value) {
        _text.value = TextEditingValue(
          text: widget.value,
          selection: TextSelection.collapsed(offset: widget.value.length),
        );
      }
    }
    _typed = false;
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AppTextField(
    key: widget.inputKey,
    label: widget.label,
    hideLabel: widget.hideLabel,
    controller: _text,
    placeholder: widget.placeholder,
    error: widget.error,
    trailing: widget.trailing,
    onChanged: (value) {
      if (value == _sent) return;
      _sent = value;
      _typed = true;
      widget.onChanged(value);
    },
  );
}

/// Fields side by side, matching `.kb-fields`: 2 columns on compact and
/// expanded (with a lone last item spanning full width), 3 columns on medium.
/// Pass explicit [columns] for `.kb-two` / `.kb-three`.
class FieldGrid extends StatelessWidget {
  const FieldGrid({
    super.key,
    this.columns,
    this.minWidth = 132,
    required this.children,
  });

  /// Explicit column cap, or null for responsive `.kb-fields` (2 / 3 / 2).
  final int? columns;
  final double minWidth;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final width = WidthClass.of(context);
    final maxColumns = columns ?? (width == WidthClass.medium ? 3 : 2);
    final spanLastOdd = columns == null && width != WidthClass.medium;
    return LayoutBuilder(
      builder: (context, box) {
        const gap = AppSpace.s12;
        final least = MediaQuery.textScalerOf(context).scale(minWidth);
        final count = ((box.maxWidth + gap) / (least + gap)).floor().clamp(
          1,
          maxColumns,
        );
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: gap,
          children: [
            for (var start = 0; start < children.length; start += count)
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: gap,
                children: [
                  for (var i = start; i < start + count; i++)
                    if (i < children.length)
                      Expanded(child: children[i])
                    else if (!spanLastOdd || count > 2)
                      const Spacer(),
                ],
              ),
          ],
        );
      },
    );
  }
}

/// Asks before the changes to [name] are lost. True when they may go, or when
/// [save] has saved them; it shows its own failure on the page.
Future<bool> mayLeave(
  BuildContext context,
  String name, {
  required Future<bool> Function() save,
}) async => switch (await showAppDialog<bool>(
  context,
  builder: (context) => DialogPane(
    title: '保存修改？',
    actions: [
      AppButton('取消', onPress: () => Navigator.pop(context)),
      AppButton(
        '放弃修改',
        rank: ButtonRank.danger,
        onPress: () => Navigator.pop(context, false),
      ),
      AppButton(
        '保存',
        rank: ButtonRank.primary,
        onPress: () => Navigator.pop(context, true),
      ),
    ],
    child: Text('「$name」有未保存的修改。'),
  ),
)) {
  null => false,
  true => await save(),
  false => true,
};

/// One side of [PageColumns] that stays in view while the other one scrolls,
/// like `position: sticky`. When it is taller than the window it stops as
/// soon as its end is visible.
class StickySide extends StatelessWidget {
  const StickySide({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => _Sticky(
    position: Scrollable.of(context).position,
    // The header of a page with columns is 72 high.
    top: MediaQuery.paddingOf(context).top + 72 + AppSpace.s8,
    child: child,
  );
}

class _Sticky extends SingleChildRenderObjectWidget {
  const _Sticky({
    required this.position,
    required this.top,
    required super.child,
  });
  final ScrollPosition position;
  final double top;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderSticky(position, top);

  @override
  void updateRenderObject(BuildContext context, _RenderSticky renderObject) =>
      renderObject
        ..position = position
        ..top = top;
}

class _RenderSticky extends RenderProxyBox {
  _RenderSticky(this._position, this._top);

  ScrollPosition _position;
  set position(ScrollPosition value) {
    if (value == _position) return;
    if (attached) {
      _position.removeListener(_moved);
      value.addListener(_moved);
    }
    _position = value;
    _moved();
  }

  double _top;
  set top(double value) {
    if (value == _top) return;
    _top = value;
    _moved();
  }

  void _moved() {
    markNeedsPaint();
    markNeedsSemanticsUpdate();
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _position.addListener(_moved);
  }

  @override
  void detach() {
    _position.removeListener(_moved);
    super.detach();
  }

  /// How far the child lies below its place, never beyond the other side.
  double get _shift {
    final row = parent, viewport = RenderAbstractViewport.maybeOf(this);
    if (row is! RenderBox || viewport == null) return 0;
    final room = row.size.height - size.height;
    if (room <= 0) return 0;
    final place = MatrixUtils.transformPoint(
      getTransformTo(viewport),
      Offset.zero,
    ).dy;
    final window = (viewport as RenderBox).size.height;
    final end = window - size.height - AppSpace.s16;
    return (math.min(_top, end) - place).clamp(0, room);
  }

  @override
  void paint(PaintingContext context, Offset offset) =>
      super.paint(context, offset.translate(0, _shift));

  @override
  void applyPaintTransform(RenderBox child, Matrix4 transform) =>
      transform.translateByDouble(0, _shift, 0, 1);

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) =>
      result.addWithPaintOffset(
        offset: Offset(0, _shift),
        position: position,
        hitTest: (result, position) =>
            super.hitTest(result, position: position),
      );
}
