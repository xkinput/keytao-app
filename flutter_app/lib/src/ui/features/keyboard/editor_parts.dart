import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../components/controls.dart' show touchSlop;
import '../../shell_frame.dart';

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

/// Fields side by side, as many as fit. A last one that stands alone in two
/// columns takes both.
class FieldGrid extends StatelessWidget {
  const FieldGrid({
    super.key,
    this.columns = 3,
    this.minWidth = 132,
    required this.children,
  });

  /// At most.
  final int columns;
  final double minWidth;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      const gap = AppSpace.s12;
      final least = MediaQuery.textScalerOf(context).scale(minWidth);
      final count = ((box.maxWidth + gap) / (least + gap)).floor().clamp(
        1,
        columns,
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
                  else if (count > 2)
                    const Spacer(),
              ],
            ),
        ],
      );
    },
  );
}

/// A menu behind a button with text.
class TextMenu extends StatelessWidget {
  const TextMenu(
    this.text, {
    super.key,
    this.label,
    this.icon,
    this.enabled = true,
    required this.groups,
  });
  final String text;

  /// When [text] alone does not say what the menu is for.
  final String? label;
  final IconData? icon;
  final bool enabled;
  final List<List<MenuEntry>> groups;

  @override
  Widget build(BuildContext context) => AppMenu(
    groups: groups,
    trigger: (context, {required open, required toggle, required focusNode}) {
      final density = AppDensity.of(context);
      return Pressable(
        label: label ?? text,
        radius: density.controlRadius,
        expanded: open,
        focusNode: focusNode,
        onPress: enabled ? toggle : null,
        builder: (context, state) {
          final palette = AppPalette.of(context);
          final ink = state == PressState.disabled
              ? palette.unselected
              : palette.ink;
          return Padding(
            padding: touchSlop(context),
            child: Container(
              constraints: BoxConstraints(minHeight: density.control),
              padding: const EdgeInsets.symmetric(horizontal: AppSpace.s12),
              decoration: AppDecoration(
                color: palette.tinted
                    ? palette.tint
                    : open || state == PressState.hovered
                    ? palette.controlHover
                    : palette.control,
                radius: density.controlRadius,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: AppSpace.s8,
                children: [
                  if (icon case final icon?)
                    Icon(icon, size: density.icon, color: ink),
                  Flexible(
                    child: Text(
                      text,
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                      style: AppType.strong.copyWith(color: ink),
                    ),
                  ),
                  if (icon == null)
                    Icon(
                      AppIcons.chevronDown,
                      size: AppIconSize.small,
                      color: ink,
                    ),
                ],
              ),
            ),
          );
        },
      );
    },
  );
}

/// What an editor still holds. It outlives the page, because going to
/// another main page takes a sub-page away without asking.
class UnsavedWork {
  bool dirty = false;
  String name = '';

  /// Throws or returns false when the work could not be saved.
  Future<bool> Function()? save;
}

enum _Leave { drop, save }

Future<_Leave?> _ask(
  BuildContext context,
  UnsavedWork work, {
  required bool canStay,
  String? error,
}) => showAppDialog<_Leave>(
  context,
  dismissible: canStay,
  builder: (context) => DialogPane(
    title: '保存修改？',
    actions: [
      if (canStay) AppButton('取消', onPress: () => Navigator.pop(context)),
      AppButton(
        '放弃修改',
        rank: ButtonRank.danger,
        onPress: () => Navigator.pop(context, _Leave.drop),
      ),
      AppButton(
        '保存',
        rank: ButtonRank.primary,
        onPress: () => Navigator.pop(context, _Leave.save),
      ),
    ],
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s12,
      children: [
        Text('「${work.name}」有未保存的修改。'),
        if (error != null) NoticeBanner(tone: Tone.error, title: error),
      ],
    ),
  ),
);

/// Asks before the work is lost. True when the page may go. [save] reports
/// its own failure on the page.
Future<bool> mayLeave(BuildContext context, UnsavedWork work) async {
  if (!work.dirty) return true;
  switch (await _ask(context, work, canStay: true)) {
    case null:
      return false;
    case _Leave.drop:
      work.dirty = false;
      return true;
    case _Leave.save:
      return await work.save!();
  }
}

/// Opens an editor as a sub-page. When the navigation closes it with unsaved
/// work, the question comes afterwards.
Future<void> openEditor(
  BuildContext context,
  AppController controller,
  Widget Function(UnsavedWork work) builder,
) async {
  final work = UnsavedWork(), navigator = Navigator.of(context);
  await openSubPage(context, controller, (_) => builder(work));
  String? error;
  while (work.dirty && navigator.mounted) {
    // Its page is gone, so there is no way back to it.
    final answer = await _ask(
      // The loop checks that the navigator is still there.
      // ignore: use_build_context_synchronously
      navigator.context,
      work,
      canStay: false,
      error: error,
    );
    if (answer != _Leave.save) return;
    try {
      if (await work.save!()) return;
      error = controller.error ?? '保存失败';
    } catch (failure) {
      error = errorText(failure);
    }
  }
}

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

/// Keeps what it shows while a page covers it. Flutter 3.50 fails to update
/// the semantics of a scrolling page that changes below another one.
class StillWhenCovered extends StatefulWidget {
  const StillWhenCovered({super.key, required this.child});
  final Widget child;

  @override
  State<StillWhenCovered> createState() => _StillWhenCoveredState();
}

class _StillWhenCoveredState extends State<StillWhenCovered> {
  late Widget _shown = widget.child;

  @override
  Widget build(BuildContext context) {
    // A route stops the tickers of the pages it covers.
    if (TickerMode.valuesOf(context).enabled) _shown = widget.child;
    return _shown;
  }
}
