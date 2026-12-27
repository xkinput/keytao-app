import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/widgets.dart';

import 'theme/tokens.dart';

class ThemeReveal extends StatefulWidget {
  const ThemeReveal({super.key, required this.brightness, required this.child});

  final Brightness brightness;
  final Widget child;

  static Future<T> run<T>(
    BuildContext context,
    Future<T> Function() change,
  ) async {
    final state = context.findAncestorStateOfType<_ThemeRevealState>();
    if (state == null) return change();
    state._disarm();
    final arm = Object();
    state._arm = arm;
    try {
      return await change();
    } finally {
      if (identical(state._arm, arm)) {
        // The new brightness may arrive a moment after the setting is saved.
        state._armExpiry = Timer(const Duration(seconds: 1), state._disarm);
      }
    }
  }

  @override
  State<ThemeReveal> createState() => _ThemeRevealState();
}

class _ThemeRevealState extends State<ThemeReveal>
    with SingleTickerProviderStateMixin {
  Object? _arm;
  Timer? _armExpiry;
  Offset? _pointer;
  ui.Image? _image;
  Size _size = Size.zero;
  Offset _origin = Offset.zero;
  final _boundary = GlobalKey();
  late final AnimationController _progress =
      AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 450),
      )..addStatusListener((status) {
        if (status == AnimationStatus.completed) {
          setState(() {
            _image?.dispose();
            _image = null;
          });
        }
      });

  void _disarm() {
    _arm = null;
    _armExpiry?.cancel();
    _armExpiry = null;
  }

  @override
  void didUpdateWidget(ThemeReveal oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.brightness == widget.brightness || _arm == null) return;
    _disarm();
    _image?.dispose();
    _image = null;
    if (AppMotion.reduced(context) ||
        MediaQuery.accessibleNavigationOf(context)) {
      return;
    }
    final boundary =
        _boundary.currentContext?.findRenderObject() as RenderRepaintBoundary?;
    if (boundary == null || !boundary.hasSize || boundary.debugNeedsPaint) {
      return;
    }
    _size = boundary.size;
    _origin = _pointer ?? _size.center(Offset.zero);
    _image = boundary.toImageSync(
      pixelRatio: MediaQuery.devicePixelRatioOf(context),
    );
    _progress.forward(from: 0);
  }

  @override
  Widget build(BuildContext context) => Listener(
    behavior: HitTestBehavior.translucent,
    onPointerDown: (event) => _pointer = event.localPosition,
    child: Stack(
      fit: StackFit.expand,
      children: [
        RepaintBoundary(key: _boundary, child: widget.child),
        if (_image case final image?)
          Positioned.fill(
            child: IgnorePointer(
              child: CustomPaint(
                painter: _RevealPainter(image, _size, _origin, _progress),
              ),
            ),
          ),
      ],
    ),
  );

  @override
  void dispose() {
    _disarm();
    _progress.dispose();
    _image?.dispose();
    super.dispose();
  }
}

class _RevealPainter extends CustomPainter {
  _RevealPainter(this.image, this.size, this.origin, this.progress)
    : super(repaint: progress);

  final ui.Image image;
  final Size size;
  final Offset origin;
  final Animation<double> progress;

  @override
  void paint(Canvas canvas, Size _) {
    final reach = [
      Offset.zero,
      size.topRight(Offset.zero),
      size.bottomLeft(Offset.zero),
      size.bottomRight(Offset.zero),
    ].map((corner) => (corner - origin).distance).reduce(math.max);
    final bounds = Offset.zero & size;
    canvas.clipPath(
      Path()
        ..fillType = PathFillType.evenOdd
        ..addRect(bounds)
        ..addOval(
          Rect.fromCircle(
            center: origin,
            radius: Curves.easeInOut.transform(progress.value) * reach,
          ),
        ),
    );
    canvas.drawImageRect(
      image,
      Offset.zero & Size(image.width.toDouble(), image.height.toDouble()),
      bounds,
      Paint(),
    );
  }

  @override
  bool shouldRepaint(covariant _RevealPainter oldDelegate) =>
      oldDelegate.image != image;
}
