import 'dart:math' as math;
import 'dart:ui' show PointMode;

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
  }) : _keyboard = false;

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
        height: _keyboard ? keyboardHeight : candidateHeight,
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
            child: Row(
              children: [
                Expanded(
                  child: showLabel
                      ? ExcludeSemantics(
                          child: Text(
                            label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppType.label.copyWith(color: palette.muted),
                          ),
                        )
                      : const SizedBox.shrink(),
                ),
                for (var i = 0; i < controls.length; i++) ...[
                  SizedBox(width: i == 0 ? AppSpace.s4 : controlSpacing),
                  controls[i],
                ],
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
          child: child,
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
