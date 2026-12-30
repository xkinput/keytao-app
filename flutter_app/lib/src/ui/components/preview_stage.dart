import 'dart:math' as math;
import 'dart:ui' show PointMode;

import 'package:flutter/foundation.dart' show precisionErrorTolerance;
import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';

import '../theme/palette.dart';
import '../theme/tokens.dart';
import 'status.dart' show LoadingPulse;
import 'surface.dart';

/// Tells a [PreviewStage] that it stays in view while the page scrolls.
class StickySlot extends InheritedWidget {
  const StickySlot({super.key, required this.scrolled, required super.child});

  /// Content lies behind the stage.
  final bool scrolled;

  @override
  bool updateShouldNotify(StickySlot oldWidget) =>
      scrolled != oldWidget.scrolled;
}

/// A preview of the keyboard or the candidate panel.
///
/// Its size never depends on what it shows: [child] is centred and scaled down
/// to fit, and [loading] keeps the place. In `PageScaffold.sticky` it becomes
/// glass.
class PreviewStage extends StatelessWidget {
  const PreviewStage.keyboard({
    super.key,
    this.label = '键盘预览',
    this.showLabel = true,
    this.controls = const [],
    this.controlSpacing = AppSpace.s4,
    this.loading = false,
    this.height = keyboardHeight,
    this.tallest,
    required this.child,
  }) : _keyboard = true,
       centerWaiting = true;

  const PreviewStage.candidate({
    super.key,
    this.label = '候选框预览',
    this.showLabel = true,
    this.controls = const [],
    this.controlSpacing = AppSpace.s4,
    this.loading = false,
    this.centerWaiting = true,
    required this.child,
  }) : _keyboard = false,
       height = candidateHeight,
       tallest = null;

  final String label;

  /// Off when a heading next to the stage already says it.
  final bool showLabel;
  final List<Widget> controls;

  /// Space between [controls] in the bar.
  final double controlSpacing;
  final bool loading;

  /// Centres the top loading block (`input.css:19`, `skin.css:14`). Set false
  /// only for the base gallery (`base.css:195`).
  final bool centerWaiting;

  final double height;

  /// The height of the tallest [child] there can be. Every child is then drawn
  /// at the scale of that one and stands on the ground, so that a taller one
  /// looks taller and not just narrower.
  final double? tallest;

  /// Null only while [loading].
  final Widget? child;
  final bool _keyboard;

  static const keyboardHeight = 304.0;
  static const candidateHeight = 200.0;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final slot = context.dependOnInheritedWidgetOfExactType<StickySlot>();
    final scrolled = slot?.scrolled ?? false;
    return Semantics(
      container: true,
      explicitChildNodes: true,
      label: label,
      child: SizedBox(
        height: height,
        child: slot == null
            ? Container(
                decoration: AppDecoration(
                  color: palette.stageFill,
                  border: palette.line,
                  highlight: palette.highlight,
                  radius: AppRadius.lg,
                ),
                child: _content(context),
              )
            : GlassSurface(
                radius: AppRadius.lg,
                border: scrolled ? palette.edge : palette.line,
                highlight: !scrolled,
                raised: scrolled,
                active: scrolled,
                child: Builder(builder: _content),
              ),
      ),
    );
  }

  Widget _content(BuildContext context) {
    final palette = AppPalette.of(context);
    final bar = showLabel || controls.isNotEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (bar)
          Container(
            constraints: BoxConstraints(
              minHeight: AppDensity.of(context).control,
            ),
            margin: const EdgeInsets.only(top: AppSpace.s4),
            padding: const EdgeInsets.only(
              left: AppSpace.s12,
              right: AppSpace.s4,
            ),
            child: controls.any((c) => c is Flexible)
                ? Row(
                    children: [
                      Expanded(
                        child: showLabel
                            ? ExcludeSemantics(
                                child: Text(
                                  label,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: AppType.label.copyWith(
                                    color: palette.muted,
                                  ),
                                ),
                              )
                            : const SizedBox.shrink(),
                      ),
                      for (var i = 0; i < controls.length; i++) ...[
                        SizedBox(width: i == 0 ? AppSpace.s4 : controlSpacing),
                        controls[i],
                      ],
                    ],
                  )
                : _StageBar(
                    hasLabel: showLabel,
                    controlSpacing: controlSpacing,
                    minHeight: AppDensity.of(context).control,
                    children: [
                      if (showLabel)
                        ExcludeSemantics(
                          child: Text(
                            label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppType.label.copyWith(color: palette.muted),
                          ),
                        ),
                      ...controls,
                    ],
                  ),
          ),
        Expanded(
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              AppSpace.s8,
              bar ? AppSpace.s4 : AppSpace.s8,
              AppSpace.s8,
              AppSpace.s8,
            ),
            child: CustomPaint(
              painter: StageDots(palette.dots),
              child: loading || child == null ? _waiting(palette) : _fitted(),
            ),
          ),
        ),
      ],
    );
  }

  Widget _fitted() => ClipRect(
    child: LayoutBuilder(
      builder: (context, constraints) => FittedBox(
        fit: BoxFit.scaleDown,
        child: ConstrainedBox(
          // A keyboard takes the width it gets, so the width must have an end.
          // No phone is wider than 480.
          constraints: _keyboard
              ? BoxConstraints(
                  minWidth: constraints.maxWidth,
                  maxWidth: math.max(constraints.maxWidth, 480),
                )
              : const BoxConstraints(),
          child: tallest == null
              ? child
              : SizedBox(
                  height: tallest,
                  child: Align(
                    alignment: Alignment.bottomCenter,
                    widthFactor: 1,
                    child: child,
                  ),
                ),
        ),
      ),
    ),
  );

  Widget _waiting(AppPalette palette) {
    Widget block([double? width, double? height]) => Container(
      width: width,
      height: height,
      decoration: AppDecoration(color: palette.control, radius: AppRadius.sm),
    );
    return Semantics(
      container: true,
      label: '加载中',
      child: LoadingPulse(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: AppSpace.s8,
          children: _keyboard
              ? [
                  for (final keys in const [6, 10, 9, 9, 5])
                    Expanded(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        spacing: AppSpace.s8,
                        children: [
                          for (var key = 0; key < keys; key++)
                            Expanded(child: block()),
                        ],
                      ),
                    ),
                ]
              : [
                  Padding(
                    padding: EdgeInsets.only(right: centerWaiting ? 0 : 176),
                    child: Center(child: block(48, 32)),
                  ),
                  Center(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Row(
                        spacing: AppSpace.s8,
                        children: [
                          for (var word = 0; word < 5; word++) block(48, 32),
                        ],
                      ),
                    ),
                  ),
                ],
        ),
      ),
    );
  }
}

/// The dotted ground of a [PreviewStage], for thumbnails too. The colour is
/// [AppPalette.dots].
class StageDots extends CustomPainter {
  const StageDots(this.color);
  final Color color;

  static const _step = 16.0;

  @override
  void paint(Canvas canvas, Size size) {
    double start(double length) => (length / 2) % _step;
    canvas.drawPoints(
      PointMode.points,
      [
        for (var y = start(size.height); y < size.height; y += _step)
          for (var x = start(size.width); x < size.width; x += _step)
            Offset(x, y),
      ],
      Paint()
        ..color = color
        ..strokeWidth = 2
        ..strokeCap = StrokeCap.round,
    );
  }

  @override
  bool shouldRepaint(StageDots old) => color != old.color;
}

/// Header bar of a [PreviewStage]: lays out the optional label on the left and
/// [controls] flush-right on a single line whenever they fit, and wraps cleanly
/// with each control constrained to [constraints.maxWidth] on narrow screens or
/// large text scales so trailing controls stay visible and tappable.
class _StageBar extends MultiChildRenderObjectWidget {
  const _StageBar({
    required this.hasLabel,
    required this.controlSpacing,
    required this.minHeight,
    required super.children,
  });

  final bool hasLabel;
  final double controlSpacing;
  final double minHeight;

  @override
  _RenderStageBar createRenderObject(BuildContext context) =>
      _RenderStageBar(this);

  @override
  void updateRenderObject(BuildContext context, _RenderStageBar renderObject) =>
      renderObject.widget = this;
}

class _StageBarParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderStageBar extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _StageBarParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _StageBarParentData> {
  _RenderStageBar(this._widget);

  _StageBar _widget;
  set widget(_StageBar value) {
    if (_widget.hasLabel == value.hasLabel &&
        _widget.controlSpacing == value.controlSpacing &&
        _widget.minHeight == value.minHeight) {
      return;
    }
    _widget = value;
    markNeedsLayout();
  }

  static const _labelGap = AppSpace.s4;
  static const _runSpacing = AppSpace.s4;

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _StageBarParentData) {
      child.parentData = _StageBarParentData();
    }
  }

  @override
  double computeMinIntrinsicHeight(double width) => _widget.minHeight;

  @override
  double computeMaxIntrinsicHeight(double width) => _widget.minHeight;

  @override
  void performLayout() {
    final maxW = constraints.maxWidth.isFinite
        ? constraints.maxWidth
        : double.infinity;
    final all = getChildrenAsList();
    final labelBox = _widget.hasLabel && all.isNotEmpty ? all.first : null;
    final controls = _widget.hasLabel && all.isNotEmpty ? all.sublist(1) : all;
    final spacing = _widget.controlSpacing;

    final loose = BoxConstraints(maxWidth: maxW);
    var controlsW = 0.0;
    for (var i = 0; i < controls.length; i++) {
      controls[i].layout(loose, parentUsesSize: true);
      if (i > 0) controlsW += spacing;
      controlsW += controls[i].size.width;
    }

    final labelGap = controls.isEmpty ? 0.0 : _labelGap;
    var singleLine = controlsW <= maxW + precisionErrorTolerance;
    if (singleLine && labelBox != null && controls.isNotEmpty) {
      final avail = maxW - controlsW - labelGap;
      final minLabel = math.min(
        labelBox.getMaxIntrinsicWidth(double.infinity),
        48.0,
      );
      singleLine = avail + precisionErrorTolerance >= minLabel;
    }

    if (singleLine) {
      if (labelBox != null) {
        final labelW = math.max(0.0, maxW - controlsW - labelGap);
        labelBox.layout(
          BoxConstraints.tightFor(width: labelW),
          parentUsesSize: true,
        );
      }
      var rowH = _widget.minHeight;
      for (final child in all) {
        if (child.size.height > rowH) rowH = child.size.height;
      }
      if (labelBox != null) {
        (labelBox.parentData! as _StageBarParentData).offset = Offset(
          0,
          (rowH - labelBox.size.height) / 2,
        );
      }
      var x = maxW.isFinite ? math.max(0.0, maxW - controlsW) : 0.0;
      for (final control in controls) {
        (control.parentData! as _StageBarParentData).offset = Offset(
          x,
          (rowH - control.size.height) / 2,
        );
        x += control.size.width + spacing;
      }
      size = constraints.constrain(
        Size(maxW.isFinite ? maxW : controlsW, rowH),
      );
      return;
    }

    // Wrap into multiple runs, keeping every control bounded by maxW.
    var y = 0.0;
    if (labelBox != null) {
      labelBox.layout(loose, parentUsesSize: true);
      (labelBox.parentData! as _StageBarParentData).offset = Offset.zero;
      y = labelBox.size.height + (controls.isEmpty ? 0 : _runSpacing);
    }

    final runs = <List<RenderBox>>[];
    final runWidths = <double>[];
    for (final control in controls) {
      final w = control.size.width;
      if (runs.isEmpty ||
          runWidths.last + spacing + w > maxW + precisionErrorTolerance) {
        runs.add([control]);
        runWidths.add(w);
      } else {
        runs.last.add(control);
        runWidths[runWidths.length - 1] += spacing + w;
      }
    }

    for (var r = 0; r < runs.length; r++) {
      final run = runs[r];
      final runW = runWidths[r];
      var runH = 0.0;
      for (final control in run) {
        if (control.size.height > runH) runH = control.size.height;
      }
      var x = maxW.isFinite ? math.max(0.0, maxW - runW) : 0.0;
      for (final control in run) {
        (control.parentData! as _StageBarParentData).offset = Offset(
          x,
          y + (runH - control.size.height) / 2,
        );
        x += control.size.width + spacing;
      }
      y += runH + (r < runs.length - 1 ? _runSpacing : 0.0);
    }

    size = constraints.constrain(
      Size(maxW.isFinite ? maxW : controlsW, math.max(_widget.minHeight, y)),
    );
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    defaultPaint(context, offset);
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);
}
