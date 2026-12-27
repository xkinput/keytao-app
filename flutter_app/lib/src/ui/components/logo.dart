import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

/// The star of KeyTao. Its lines stay strong at small sizes, unlike those of
/// `assets/logo.png`.
class AppLogo extends StatelessWidget {
  const AppLogo({super.key, required this.size});
  final double size;

  @override
  Widget build(BuildContext context) =>
      CustomPaint(size: Size.square(size), painter: const LogoPainter());
}

class LogoPainter extends CustomPainter {
  const LogoPainter();

  /// Strokes in a square of 100, as in the file of the design: M, L and Q with
  /// absolute places.
  static final _strokes = [
    (
      7.0,
      _path(
        'M57 26L53 17Q49 9 45 17L37 33Q36 35 33 35L16 38Q8 40 14 46L25 57'
        'Q27 59 27 62L23 80Q22 88 30 84Q62 71 84 47Q89 40 81 38L76 37'
        'M53 78L69 85Q77 88 75 80L72 67',
      ),
    ),
    (
      4.5,
      _path(
        'M27 46Q34 40 53 39M40 41Q36 52 33 62Q31 66 36 64'
        'M50 49Q42 48 41 55Q41 60 46 57L51 49Q48 58 52 57Q56 54 58 50'
        'Q61 44 64 48Q65 55 60 56Q55 55 58 49M56 32Q70 24 73 31Q74 38 64 47',
      ),
    ),
  ];
  static final _ink = ui.Gradient.linear(
    const Offset(80, 14),
    const Offset(26, 90),
    const [Color(0xFF2BD0DC), Color(0xFF4B7FD6), Color(0xFFA93BE6)],
    const [0, .5, 1],
  );

  static Path _path(String data) {
    final path = Path();
    for (final step in RegExp('([MLQ])([^MLQ]+)').allMatches(data)) {
      final to = step[2]!.split(' ').map(double.parse).toList();
      switch (step[1]) {
        case 'M':
          path.moveTo(to[0], to[1]);
        case 'L':
          path.lineTo(to[0], to[1]);
        default:
          path.quadraticBezierTo(to[0], to[1], to[2], to[3]);
      }
    }
    return path;
  }

  @override
  void paint(Canvas canvas, Size size) {
    canvas
      ..save()
      ..scale(size.width / 100);
    for (final (width, path) in _strokes) {
      canvas.drawPath(
        path,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = width
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round
          ..shader = _ink,
      );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(LogoPainter oldDelegate) => false;
}
