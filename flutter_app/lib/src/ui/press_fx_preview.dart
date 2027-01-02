part of 'mobile_keyboard_preview.dart';

const _pressFields = {
  'pressEffect',
  'pressOverlay',
  'pressNeighbors',
  'pressDuration',
  'pressEffectColor',
};
const _plainPressActions = {'input', 'rimeInput', 'directInput'};

bool _hasKeyboardPressFx(Map base, Map types, Map classes) =>
    _pressFields.any(base.containsKey) ||
    [
      ...types.values,
      ...classes.values,
    ].any((style) => style is Map && _pressFields.any(style.containsKey));

bool _isPressFxSymbolLayer(String layer) =>
    layer == 'symbols' || layer.startsWith('symbols_');

enum _PressBody {
  none,
  sink,
  scale,
  bounce,
  jelly,
  lift,
  glow,
  flash,
  ripple,
  outline,
  labelPop,
  colorCycle,
  shine,
  swing,
}

enum _PressOverlay {
  none,
  ring,
  sparkle,
  confetti,
  stars,
  bubble,
  wave,
  ink,
  charFly,
  firework,
  snow,
  petals,
  hearts,
  coins,
  lanterns,
  bolt,
  pixels,
}

enum _PressNeighbors {
  none,
  avoid,
  shrink,
  domino,
  shake,
  lightWave,
  rainbowWave,
}

class _PressFx {
  const _PressFx(
    this.body,
    this.overlay,
    this.neighbors,
    this.duration,
    this.color, {
    this.sinkDepth = 1,
  });

  static _PressFx? parse(
    Map<String, dynamic> style,
    Color Function(Map<String, dynamic>) rgba, {
    Color? fallbackColor,
    bool alwaysParse = false,
  }) {
    if (!alwaysParse && !_pressFields.any(style.containsKey)) return null;
    T read<T extends Enum>(List<T> values, String field, T fallback) =>
        values.where((value) => value.name == style[field]).firstOrNull ??
        fallback;
    final duration = style['pressDuration'];
    final color = style['pressEffectColor'];
    final parsedColor =
        color is Map<String, dynamic> &&
            const [
              'red',
              'green',
              'blue',
              'alpha',
            ].every((name) => color[name] is int)
        ? rgba(color)
        : null;
    final shadowBlur = (style['shadowBlur'] as num?)?.toDouble() ?? 0.0;
    final shadowOffsetY = math.max(
      0.0,
      (style['shadowOffsetY'] as num?)?.toDouble() ?? 0.0,
    );
    final sinkDepth = shadowBlur == 0 && shadowOffsetY > 0
        ? math.max(1.0, shadowOffsetY)
        : 1.0;
    return _PressFx(
      read(_PressBody.values, 'pressEffect', _PressBody.sink),
      read(_PressOverlay.values, 'pressOverlay', _PressOverlay.none),
      read(_PressNeighbors.values, 'pressNeighbors', _PressNeighbors.none),
      duration is num && !duration.isNaN
          ? duration.toDouble().clamp(0, 200)
          : 80,
      parsedColor ?? fallbackColor,
      sinkDepth: sinkDepth,
    );
  }

  final _PressBody body;
  final _PressOverlay overlay;
  final _PressNeighbors neighbors;
  final double duration;
  final Color? color;
  final double sinkDepth;

  double lifetime(double multiplier) => (duration * multiplier).clamp(120, 600);

  /// Particles that rise, fall or float need longer than a flash.
  double get flight => (5 * duration).clamp(480, 900);
}

double _progress(double time, double lifetime) => (time / lifetime).clamp(0, 1);
double _mix(double a, double b, double t) => a + (b - a) * t;
// Emphasized non-linear ease-out cubic-bezier(0.22, 1.0, 0.36, 1.0), matching
// Android KeytaoMotion.easeOut and iOS KeyTaoMotion.easeOut.
double _ease(double t) {
  if (t <= 0) return 0;
  if (t >= 1) return 1;
  const x1 = 0.22;
  const y1 = 1.0;
  const x2 = 0.36;
  const y2 = 1.0;
  var u = t;
  for (var i = 0; i < 6; i++) {
    final inv = 1 - u;
    final bx = 3 * inv * inv * u * x1 + 3 * inv * u * u * x2 + u * u * u;
    final dx =
        3 * inv * inv * x1 + 6 * inv * u * (x2 - x1) + 3 * u * u * (1 - x2);
    if (dx.abs() < 1e-6) break;
    u = (u - (bx - t) / dx).clamp(0.0, 1.0);
  }
  final inv = 1 - u;
  return (3 * inv * inv * u * y1 + 3 * inv * u * u * y2 + u * u * u).clamp(
    0.0,
    1.0,
  );
}
double _back(double t) => 1 + (2.70158 * (t - 1) + 1.70158) * (t - 1) * (t - 1);

double _keyframes(List<double> values, double t) {
  final position = t * (values.length - 1);
  final index = position.floor();
  return index == values.length - 1
      ? values.last
      : _mix(values[index], values[index + 1], position - index);
}

double _farthestCorner(Rect rect, Offset point) => Offset(
  math.max((rect.left - point.dx).abs(), (rect.right - point.dx).abs()),
  math.max((rect.top - point.dy).abs(), (rect.bottom - point.dy).abs()),
).distance;

Color _fade(Color color, double opacity) =>
    color.withValues(alpha: color.a * opacity);

class _PressStroke {
  _PressStroke(
    this.fx,
    this.origin,
    this.rect,
    this.radius,
    this.started,
    this.seed,
    this.instant,
    this.from,
  );

  final _PressFx fx;
  final Offset origin;
  final Rect rect;
  final double radius;
  final double started;
  final int seed;
  final bool instant;
  final double from;
  double? released;
  double releaseAmount = 0;
  bool chord = false;

  _PressBody get body => instant ? _PressBody.none : fx.body;

  double amount(double now) {
    if (instant) return released == null ? 1 : 0;
    final up = released;
    if (up == null) {
      return _mix(from, 1, _ease(_progress(now - started, fx.duration)));
    }
    final t = _progress(now - up, fx.duration);
    return releaseAmount *
        (1 - (body == _PressBody.bounce ? _back(t) : _ease(t)));
  }

  double get runDuration => switch (body) {
    _PressBody.jelly => (2 * fx.duration).clamp(200, 400),
    _PressBody.flash => fx.lifetime(1.6),
    _PressBody.labelPop => (2 * fx.duration).clamp(120, 400),
    _PressBody.shine => fx.lifetime(2.6),
    _PressBody.swing => (3 * fx.duration).clamp(240, 480),
    _ => 0,
  };

  double get releaseDuration => switch (body) {
    _PressBody.none ||
    _PressBody.jelly ||
    _PressBody.flash ||
    _PressBody.labelPop ||
    _PressBody.shine ||
    _PressBody.swing => 0,
    _PressBody.colorCycle => (3 * fx.duration).clamp(300, 600),
    _ => fx.duration,
  };

  bool isAnimating(double now) {
    if (runDuration > 0) return now < started + runDuration;
    final up = released;
    if (up != null) return now < up + releaseDuration;
    return body != _PressBody.none &&
        body != _PressBody.colorCycle &&
        now < started + fx.duration;
  }

  _PressFrame? frame(double now) {
    final up = released;
    if (runDuration > 0
        ? now >= started + runDuration
        : up != null && now >= up + releaseDuration) {
      return null;
    }
    return _PressFrame(this, now);
  }
}

typedef _PressRipple = ({Offset origin, double amount, Color color});

class _PressFrame {
  const _PressFrame(this.stroke, this.now);

  final _PressStroke stroke;
  final double now;

  _PressBody get body => stroke.body;
  double get sinkAmount => body == _PressBody.sink ? stroke.amount(now) : 0.0;
  bool get swapFill => switch (body) {
    _PressBody.none ||
    _PressBody.sink ||
    _PressBody.scale => stroke.released == null,
    _ => false,
  };
  bool get swapForeground => swapFill || body == _PressBody.ripple;
  bool get popsLabel => body == _PressBody.labelPop;
  bool get tintsFill =>
      body == _PressBody.colorCycle && stroke.fx.color != null;

  Color fill(Color background) {
    if (!tintsFill) return background;
    final hsv = HSVColor.fromColor(stroke.fx.color!);
    final tint = hsv.withHue((hsv.hue + 47 * stroke.seed) % 360).toColor();
    final up = stroke.released;
    return up == null
        ? tint
        : Color.lerp(
            tint,
            background,
            _progress(now - up, stroke.releaseDuration),
          )!;
  }

  BoxShadow? get shadow {
    final amount = stroke.amount(now);
    if (amount <= 0) return null;
    return switch (body) {
      _PressBody.lift => BoxShadow(
        color: const Color(0x40000000),
        offset: Offset(0, 3 * amount),
        blurRadius: 6,
      ),
      _PressBody.glow when stroke.fx.color != null => BoxShadow(
        color: _fade(stroke.fx.color!, amount),
        blurRadius: 8,
      ),
      _ => null,
    };
  }

  _PressRipple? ripple(Color pressedBackground) {
    if (body != _PressBody.ripple) return null;
    final up = stroke.released;
    final t = up == null ? 0.0 : _progress(now - up, stroke.releaseDuration);
    return (
      origin: stroke.origin - stroke.rect.topLeft,
      amount: up == null
          ? stroke.amount(now)
          : _mix(stroke.releaseAmount, 1, _ease(t)),
      color: _fade(pressedBackground, 1 - t),
    );
  }

  double get _run => _progress(now - stroke.started, stroke.runDuration);

  Widget label(Widget child, double width) {
    if (!popsLabel) return child;
    final k = math.sin(math.pi * _run);
    return Transform.translate(
      offset: Offset(0, -3 * k),
      transformHitTests: false,
      child: Transform.scale(
        scale: _mix(1, math.min(1.45, 1 + 12 / width), k),
        transformHitTests: false,
        child: child,
      ),
    );
  }

  Widget overKey(Widget child, BorderRadius radius) {
    final color = stroke.fx.color;
    if (color == null) return child;
    return switch (body) {
      _PressBody.flash => CustomPaint(
        foregroundPainter: _PressKeyPainter(
          radius,
          _fade(color, 0.6 * (1 - _run)),
          null,
        ),
        child: child,
      ),
      _PressBody.outline => CustomPaint(
        foregroundPainter: _PressKeyPainter(
          radius,
          color,
          2.5 * stroke.amount(now),
        ),
        child: child,
      ),
      _PressBody.shine => CustomPaint(
        foregroundPainter: _PressShinePainter(radius, color, _run),
        child: child,
      ),
      _ => child,
    };
  }

  /// Degrees around the centre of the key.
  double get turn => body == _PressBody.swing
      ? _keyframes(const [0, -6, 5, -3, 1.5, 0], _run)
      : 0;

  ({double x, double y, double dy}) get transform {
    final amount = stroke.amount(now);
    double cap(double scale, double size) => math.min(scale, 1 + 12 / size);
    final (x, y, dy) = switch (body) {
      _PressBody.sink => (1.0, 1.0, stroke.fx.sinkDepth * amount),
      _PressBody.scale => (1 - .08 * amount, 1 - .08 * amount, 0.0),
      _PressBody.bounce => (1 - .10 * amount, 1 - .10 * amount, 0.0),
      _PressBody.jelly => (
        _jellyAxis(_run, 1.18, .90, 1.05),
        _jellyAxis(_run, .82, 1.10, .95),
        0.0,
      ),
      _PressBody.lift => (1.0, 1.0, -3 * amount),
      _ => (1.0, 1.0, 0.0),
    };
    return (
      x: cap(x, stroke.rect.width),
      y: cap(y, stroke.rect.height),
      dy: dy,
    );
  }
}

double _jellyAxis(double t, double first, double second, double third) {
  if (t < .3) return _mix(1, first, t / .3);
  if (t < .5) return _mix(first, second, (t - .3) / .2);
  if (t < .7) return _mix(second, third, (t - .5) / .2);
  return _mix(third, 1, (t - .7) / .3);
}

class _PressRipplePainter extends BoxPainter {
  _PressRipplePainter(this.fill, this.radius, this.border, this.ripple);

  final BoxPainter fill;
  final BorderRadius radius;
  final BoxBorder? border;
  final _PressRipple ripple;

  @override
  void paint(Canvas canvas, Offset offset, ImageConfiguration configuration) {
    fill.paint(canvas, offset, configuration);
    final rect = offset & configuration.size!;
    final origin = offset + ripple.origin;
    canvas.save();
    canvas.clipRRect(radius.toRRect(rect));
    canvas.drawCircle(
      origin,
      _farthestCorner(rect, origin) * ripple.amount,
      Paint()..color = ripple.color,
    );
    canvas.restore();
    border?.paint(
      canvas,
      rect,
      borderRadius: radius,
      textDirection: configuration.textDirection,
    );
  }

  @override
  void dispose() {
    fill.dispose();
    super.dispose();
  }
}

/// A slanted band of light that crosses the key once.
class _PressShinePainter extends CustomPainter {
  const _PressShinePainter(this.radius, this.color, this.t);

  final BorderRadius radius;
  final Color color;
  final double t;

  @override
  void paint(Canvas canvas, Size size) {
    final band = math.max(14.0, size.width * .45);
    final x = _mix(-band, size.width + band, _ease(t));
    canvas.save();
    canvas.clipRRect(radius.toRRect(Offset.zero & size));
    canvas.translate(x, size.height / 2);
    canvas.skew(-.35, 0);
    final rect = Rect.fromCenter(
      center: Offset.zero,
      width: band,
      height: size.height,
    );
    canvas.drawRect(
      rect,
      Paint()
        ..shader = LinearGradient(
          colors: [_fade(color, 0), _fade(color, .75), _fade(color, 0)],
        ).createShader(rect),
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_PressShinePainter oldDelegate) =>
      t != oldDelegate.t ||
      color != oldDelegate.color ||
      radius != oldDelegate.radius;
}

class _PressKeyPainter extends CustomPainter {
  const _PressKeyPainter(this.radius, this.color, this.stroke);

  final BorderRadius radius;
  final Color color;
  final double? stroke;

  @override
  void paint(Canvas canvas, Size size) {
    final shape = radius.toRRect(Offset.zero & size);
    final width = stroke;
    final paint = Paint()..color = color;
    if (width == null) {
      canvas.drawRRect(shape, paint);
    } else if (width > 0) {
      canvas.drawRRect(
        shape.deflate(width / 2),
        paint
          ..style = PaintingStyle.stroke
          ..strokeWidth = width,
      );
    }
  }

  @override
  bool shouldRepaint(_PressKeyPainter oldDelegate) =>
      radius != oldDelegate.radius ||
      color != oldDelegate.color ||
      stroke != oldDelegate.stroke;
}

class _PressFxHost extends StatefulWidget {
  const _PressFxHost({
    super.key,
    required this.barHeight,
    required this.font,
    required this.allowsNeighbors,
    this.demoNonce = 0,
    this.focusedPreviewKey,
    required this.child,
  });

  final double barHeight;
  final TextStyle font;
  final bool allowsNeighbors;
  final int demoNonce;
  final (int, int)? focusedPreviewKey;
  final Widget child;

  @override
  State<_PressFxHost> createState() => _PressFxHostState();
}

class _PressFxHostState extends State<_PressFxHost>
    with SingleTickerProviderStateMixin {
  late final _PressFxController controller = _PressFxController(this);

  @override
  void initState() {
    super.initState();
    if (widget.demoNonce > 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          controller.demoPress(preferredKey: widget.focusedPreviewKey);
        }
      });
    }
  }

  @override
  void didUpdateWidget(_PressFxHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.demoNonce != oldWidget.demoNonce && widget.demoNonce > 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          controller.demoPress(preferredKey: widget.focusedPreviewKey);
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    controller.barHeight = widget.barHeight;
    controller.font = widget.font;
    controller.allowsNeighbors = widget.allowsNeighbors;
    return _PressFxScope(controller, widget.child);
  }

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }
}

class _PressFxScope extends InheritedNotifier<_PressFxController> {
  const _PressFxScope(_PressFxController controller, Widget child)
    : super(notifier: controller, child: child);

  static _PressFxController? of(BuildContext context) =>
      context.getInheritedWidgetOfExactType<_PressFxScope>()?.notifier;
}

extension on Widget {
  Widget withPressFx(bool enabled) {
    if (!enabled) return this;
    return Builder(
      builder: (context) {
        final controller = _PressFxScope.of(context)!;
        return ListenableBuilder(
          listenable: controller.shake,
          child: CustomPaint(
            key: controller.surfaceKey,
            foregroundPainter: _PressOverlayPainter(controller),
            child: this,
          ),
          builder: (context, child) => Transform.translate(
            offset: Offset(controller.shake.value, 0),
            transformHitTests: false,
            child: child,
          ),
        );
      },
    );
  }
}

class _PressFxKeyBinding extends ChangeNotifier {
  _PressFxKeyBinding(this.controller, this.context) {
    controller.keys.add(this);
  }

  final _PressFxController controller;
  final BuildContext context;
  _PressFx? fx;
  double radius = 0;
  String? glyph;
  bool glyphIsEditIcon = false;
  bool plainTap = false;
  int? layerRow;
  int? layerCol;
  int? _pointer;
  _PressStroke? _released;
  int _pressedAtMs = 0;
  Timer? _minHoldReleaseTimer;

  void configure({
    _PressFx? fx,
    double radius = 0,
    String? glyph,
    bool glyphIsEditIcon = false,
    bool plainTap = false,
    int? layerRow,
    int? layerCol,
  }) {
    this.fx = fx;
    this.radius = radius;
    this.glyph = glyph;
    this.glyphIsEditIcon = glyphIsEditIcon;
    this.plainTap = plainTap;
    this.layerRow = layerRow;
    this.layerCol = layerCol;
  }

  Rect? rectIn(RenderBox surface) {
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return null;
    return box.localToGlobal(Offset.zero, ancestor: surface) & box.size;
  }

  Widget listen(
    Widget child,
    _PressFx? fx,
    double radius, {
    String? autoGlyph,
    int minVisualHoldMs = 0,
  }) => Listener(
    onPointerDown: (event) {
      if (_pointer != null) return;
      _minHoldReleaseTimer?.cancel();
      _minHoldReleaseTimer = null;
      _pointer = event.pointer;
      _pressedAtMs = DateTime.now().millisecondsSinceEpoch;
      _released = null;
      controller.press(
        this,
        fx,
        radius,
        event.position,
        MediaQuery.disableAnimationsOf(context),
      );
    },
    onPointerUp: (event) {
      if (event.pointer != _pointer) return;
      _pointer = null;
      final elapsed = DateTime.now().millisecondsSinceEpoch - _pressedAtMs;
      final holdRemaining = minVisualHoldMs - elapsed;
      if (minVisualHoldMs > 0 &&
          holdRemaining > 0 &&
          !MediaQuery.disableAnimationsOf(context)) {
        _minHoldReleaseTimer?.cancel();
        _minHoldReleaseTimer = Timer(
          Duration(milliseconds: holdRemaining),
          () {
            _minHoldReleaseTimer = null;
            if (!controller.keys.contains(this)) return;
            _released = controller.release(this);
            if (autoGlyph != null) showGlyph(autoGlyph);
          },
        );
        return;
      }
      _released = controller.release(this);
      if (autoGlyph != null) showGlyph(autoGlyph);
    },
    onPointerCancel: (event) {
      if (event.pointer != _pointer) return;
      _pointer = null;
      _minHoldReleaseTimer?.cancel();
      _minHoldReleaseTimer = null;
      controller.release(this);
    },
    child: child,
  );

  Widget buildKey(
    Widget idle,
    Widget Function(bool, [_PressFrame?]) buildChild,
  ) => ListenableBuilder(
    listenable: this,
    child: idle,
    builder: (context, child) {
      final frame = controller.frameFor(this);
      final matrix = controller.matrixFor(this, frame);
      final key = frame == null ? child! : buildChild(false, frame);
      return matrix == null
          ? key
          : Transform(
              alignment: Alignment.center,
              transform: matrix,
              transformHitTests: false,
              child: key,
            );
    },
  );

  void showGlyph(String? glyph) {
    if (glyph == null || glyph.characters.length != 1) return;
    final stroke = _released;
    if (stroke != null) {
      _released = null;
      controller.showGlyph(stroke, glyph, isEditIcon: glyphIsEditIcon);
    }
  }

  void refresh() => notifyListeners();

  @override
  void dispose() {
    _minHoldReleaseTimer?.cancel();
    _minHoldReleaseTimer = null;
    controller.remove(this);
    super.dispose();
  }
}

class _PressFxController extends ChangeNotifier {
  _PressFxController(TickerProvider provider) {
    _ticker = provider.createTicker(_tick);
  }

  late final Ticker _ticker;
  final surfaceKey = GlobalKey();
  final shake = ValueNotifier(0.0);
  final keys = <_PressFxKeyBinding>{};
  final _held = <_PressFxKeyBinding>{};
  final _strokes = <_PressFxKeyBinding, _PressStroke>{};
  final _bursts = <_PressBurst>[];
  final _near = <_PressPulse>[];
  final _neighborFrames =
      <_PressFxKeyBinding, ({Offset shift, double scale})>{};
  final _lights = <_PressLight>[];
  _PressPulse? _wave;
  _PressPulse? _domino;
  ({double started, double duration})? _shake;
  double _epoch = 0;
  double _now = 0;
  int _counter = 0;
  double barHeight = 0;
  TextStyle font = const TextStyle(fontSize: 18);
  bool allowsNeighbors = true;
  Timer? _demoReleaseTimer;
  _PressFxKeyBinding? _demoTarget;

  RenderBox? get _surface =>
      surfaceKey.currentContext?.findRenderObject() as RenderBox?;

  void demoPress({(int, int)? preferredKey}) {
    _demoReleaseTimer?.cancel();
    _demoReleaseTimer = null;
    if (_demoTarget != null) {
      release(_demoTarget!);
      _demoTarget = null;
    }
    final surface = _surface;
    if (surface == null || !surface.hasSize || keys.isEmpty) return;
    _PressFxKeyBinding? preferred;
    if (preferredKey != null) {
      for (final candidate in keys) {
        if (candidate.fx != null &&
            candidate.layerRow == preferredKey.$1 &&
            candidate.layerCol == preferredKey.$2 &&
            candidate.rectIn(surface) != null) {
          preferred = candidate;
          break;
        }
      }
    }
    final desired = Offset(
      surface.size.width * 0.5,
      barHeight + (surface.size.height - barHeight) * 0.42,
    );
    _PressFxKeyBinding? bestPlain;
    double bestPlainDist = double.infinity;
    _PressFxKeyBinding? bestAny;
    double bestAnyDist = double.infinity;
    if (preferred == null) {
      for (final candidate in keys) {
        if (candidate.fx == null) continue;
        final rect = candidate.rectIn(surface);
        if (rect == null || rect.isEmpty) continue;
        final dist = (rect.center - desired).distanceSquared;
        if (dist < bestAnyDist) {
          bestAnyDist = dist;
          bestAny = candidate;
        }
        final g = candidate.glyph;
        if (candidate.plainTap && g != null && g.characters.length == 1) {
          if (dist < bestPlainDist) {
            bestPlainDist = dist;
            bestPlain = candidate;
          }
        }
      }
    }
    final target = preferred ?? bestPlain ?? bestAny;
    final fx = target?.fx;
    if (target == null || fx == null) return;
    final rect = target.rectIn(surface);
    if (rect == null) return;
    _demoTarget = target;
    final globalCenter = surface.localToGlobal(rect.center);
    press(target, fx, target.radius, globalCenter, false);
    final holdMs = fx.duration == 0
        ? 140
        : fx.duration.clamp(95, 190).round();
    _demoReleaseTimer = Timer(Duration(milliseconds: holdMs), () {
      _demoReleaseTimer = null;
      final active = _demoTarget;
      _demoTarget = null;
      if (active == null || !keys.contains(active)) return;
      final stroke = release(active);
      if (stroke != null) {
        final raw = active.glyph;
        final demoGlyph =
            raw != null && raw.characters.length == 1 ? raw : '键';
        showGlyph(
          stroke,
          demoGlyph,
          isEditIcon: raw != null && raw == demoGlyph && active.glyphIsEditIcon,
        );
      }
    });
  }

  void press(
    _PressFxKeyBinding key,
    _PressFx? fx,
    double radius,
    Offset position,
    bool reducedMotion,
  ) {
    final chord = _held.isNotEmpty;
    for (final other in _held) {
      _strokes[other]?.chord = true;
    }
    _held.add(key);
    final surface = _surface;
    if (fx == null || surface == null) return;
    final rect = key.rectIn(surface);
    if (rect == null) return;
    final origin = surface.globalToLocal(position);
    final stroke = _PressStroke(
      fx,
      origin,
      rect,
      radius,
      _now,
      ++_counter,
      reducedMotion || fx.duration == 0,
      fx.body == _PressBody.ripple
          ? 0
          : (_strokes[key]?.amount(_now) ?? 0).clamp(0, 1),
    )..chord = chord;
    _strokes[key] = stroke;
    if (!stroke.instant) {
      if (fx.color != null &&
          fx.overlay != _PressOverlay.bubble &&
          fx.overlay != _PressOverlay.charFly) {
        _spawn(stroke);
      }
      if (allowsNeighbors) _startNeighbors(stroke, surface);
    }
    key.refresh();
    _schedule();
  }

  _PressStroke? release(_PressFxKeyBinding key) {
    _held.remove(key);
    final stroke = _strokes[key];
    if (stroke == null || stroke.released != null) return null;
    stroke.releaseAmount = stroke.amount(_now);
    stroke.released = _now;
    if (stroke.frame(_now) == null) _strokes.remove(key);
    key.refresh();
    _schedule();
    return stroke;
  }

  void showGlyph(_PressStroke stroke, String glyph, {bool isEditIcon = false}) {
    if (stroke.instant || stroke.chord || stroke.fx.color == null) return;
    if (stroke.fx.overlay == _PressOverlay.bubble ||
        (stroke.fx.overlay == _PressOverlay.charFly && barHeight > 0)) {
      _spawn(stroke, glyph: glyph, isEditIcon: isEditIcon);
      _schedule();
    }
  }

  void _spawn(_PressStroke stroke, {String? glyph, bool isEditIcon = false}) {
    final overlay = stroke.fx.overlay;
    if (overlay == _PressOverlay.none) return;
    if (overlay == _PressOverlay.wave) {
      _bursts.removeWhere((burst) => burst.overlay == overlay);
    }
    if (_bursts.length == 6) {
      if (_bursts.removeAt(0).overlay == _PressOverlay.wave) _wave = null;
    }
    _bursts.add(_PressBurst(stroke, _now, glyph, isEditIcon: isEditIcon));
    notifyListeners();
  }

  void _startNeighbors(_PressStroke stroke, RenderBox surface) {
    final effect = stroke.fx.neighbors;
    if (effect == _PressNeighbors.shake) {
      shake.value = 0;
      _shake = (
        started: _now,
        duration: (1.6 * stroke.fx.duration).clamp(180, 600),
      );
    }
    if (stroke.fx.color != null &&
        (effect == _PressNeighbors.lightWave ||
            effect == _PressNeighbors.rainbowWave)) {
      if (_lights.length == 2) _lights.removeAt(0);
      _lights.add(
        _PressLight(
          stroke,
          _farthestCorner(Offset.zero & surface.size, stroke.origin),
          [
            for (final other in keys)
              if (other.rectIn(surface) case final rect?)
                RRect.fromRectAndRadius(rect, Radius.circular(other.radius)),
          ],
        ),
      );
      notifyListeners();
      return;
    }
    final wave =
        stroke.fx.overlay == _PressOverlay.wave && stroke.fx.color != null;
    if (!wave &&
        (effect == _PressNeighbors.none || effect == _PressNeighbors.shake)) {
      return;
    }
    final geometry = {
      for (final other in keys)
        if (!_held.contains(other))
          if (other.rectIn(surface) case final rect?) other: rect.center,
    };
    final diagonal = _farthestCorner(Offset.zero & surface.size, stroke.origin);
    if (wave) _wave = _PressPulse.wave(stroke, geometry, diagonal);
    if (effect == _PressNeighbors.domino) {
      _domino = _PressPulse.domino(stroke, geometry, diagonal);
    }
    if (effect == _PressNeighbors.avoid || effect == _PressNeighbors.shrink) {
      if (_near.length == 2) _near.removeAt(0);
      _near.add(_PressPulse.near(stroke, geometry));
    }
  }

  _PressFrame? frameFor(_PressFxKeyBinding key) => _strokes[key]?.frame(_now);

  Matrix4? matrixFor(_PressFxKeyBinding key, _PressFrame? frame) {
    final body = frame?.transform;
    final neighbor = _held.contains(key) ? null : _neighborFrames[key];
    final x = neighbor?.shift.dx ?? 0.0;
    final y = (body?.dy ?? 0) + (neighbor?.shift.dy ?? 0);
    final sx = (body?.x ?? 1) * (neighbor?.scale ?? 1);
    final sy = (body?.y ?? 1) * (neighbor?.scale ?? 1);
    final turn = frame?.turn ?? 0;
    if (x == 0 && y == 0 && sx == 1 && sy == 1 && turn == 0) return null;
    final matrix = Matrix4.diagonal3Values(sx, sy, 1)
      ..setTranslationRaw(x, y, 0);
    return turn == 0 ? matrix : (matrix..rotateZ(turn * math.pi / 180));
  }

  bool get _moving =>
      _bursts.isNotEmpty ||
      _lights.isNotEmpty ||
      _near.isNotEmpty ||
      _wave != null ||
      _domino != null ||
      _shake != null ||
      _strokes.values.any((stroke) => stroke.isAnimating(_now));

  void _schedule() {
    if (_moving && !_ticker.isActive) {
      _epoch = _now;
      _ticker.start();
    }
  }

  void _tick(Duration elapsed) {
    final oldTime = _now;
    _now =
        _epoch + elapsed.inMicroseconds / Duration.microsecondsPerMillisecond;
    final changes = <_PressFxKeyBinding>{..._neighborFrames.keys};
    _strokes.removeWhere((key, stroke) {
      if (stroke.isAnimating(oldTime) || stroke.isAnimating(_now)) {
        changes.add(key);
      }
      return stroke.released != null && stroke.frame(_now) == null;
    });
    final hadBursts = _bursts.isNotEmpty || _lights.isNotEmpty;
    _lights.removeWhere((light) => _now - light.started >= light.duration);
    _bursts.removeWhere((burst) => _now - burst.started >= burst.duration);
    _near.removeWhere((pulse) => pulse.isDone(_now));
    if (_wave?.isDone(_now) == true) _wave = null;
    if (_domino?.isDone(_now) == true) _domino = null;
    _neighborFrames.clear();
    for (final pulse in [..._near, ?_wave, ?_domino]) {
      pulse.apply(_now, _neighborFrames, _held);
    }
    changes.addAll(_neighborFrames.keys);
    for (final key in changes) {
      key.refresh();
    }
    final timeline = _shake;
    if (timeline != null) {
      final t = _progress(_now - timeline.started, timeline.duration);
      shake.value = _keyframes(const [0, -4, 4, -3, 2, 0], t);
      if (t == 1) _shake = null;
    }
    if (hadBursts) notifyListeners();
    if (!_moving) _ticker.stop();
  }

  void remove(_PressFxKeyBinding key) {
    keys.remove(key);
    _held.remove(key);
    _strokes.remove(key);
    _neighborFrames.remove(key);
    for (final pulse in [..._near, ?_wave, ?_domino]) {
      pulse.targets.remove(key);
    }
  }

  @override
  void dispose() {
    _demoReleaseTimer?.cancel();
    _demoReleaseTimer = null;
    _demoTarget = null;
    _ticker.dispose();
    shake.dispose();
    super.dispose();
  }
}

typedef _PressTarget = ({Offset direction, double falloff, double delay});
typedef _NeighborFrame = ({Offset shift, double scale});

class _PressPulse {
  _PressPulse(
    this.started,
    this.duration,
    this.targets,
    this._sample, {
    this.limitsShift = false,
  });

  factory _PressPulse.near(
    _PressStroke stroke,
    Map<_PressFxKeyBinding, Offset> geometry,
  ) {
    final center = stroke.origin;
    final range = 2.1 * math.min(stroke.rect.width, stroke.rect.height);
    final targets = <_PressFxKeyBinding, _PressTarget>{};
    for (final entry in geometry.entries) {
      final vector = entry.value - center;
      final distance = vector.distance;
      if (distance > 0 && distance < range) {
        targets[entry.key] = (
          direction: vector / distance,
          falloff: 1 - distance / range,
          delay: 0,
        );
      }
    }
    final out = math.max(stroke.fx.duration, 60.0);
    return _PressPulse(stroke.started, out + stroke.fx.duration, targets, (
      elapsed,
      target,
    ) {
      final motion = elapsed < out
          ? _ease(_progress(elapsed, out))
          : 1 - _ease(_progress(elapsed - out, stroke.fx.duration));
      final amount = motion * target.falloff;
      return stroke.fx.neighbors == _PressNeighbors.avoid
          ? (shift: target.direction * (7 * amount), scale: 1)
          : (shift: Offset.zero, scale: 1 - .12 * amount);
    }, limitsShift: true);
  }

  factory _PressPulse.wave(
    _PressStroke stroke,
    Map<_PressFxKeyBinding, Offset> geometry,
    double diagonal,
  ) {
    final life = stroke.fx.lifetime(3);
    return _PressPulse(
      stroke.started,
      math.max(life, 180),
      _delayed(stroke, geometry, diagonal, math.max(0, life - 180)),
      (elapsed, _) {
        final t = elapsed <= 90 ? elapsed / 90 : 2 - elapsed / 90;
        return (shift: Offset.zero, scale: 1 - .06 * t.clamp(0, 1));
      },
    );
  }

  factory _PressPulse.domino(
    _PressStroke stroke,
    Map<_PressFxKeyBinding, Offset> geometry,
    double diagonal,
  ) {
    final life = (3 * stroke.fx.duration).clamp(160.0, 600.0);
    return _PressPulse(
      stroke.started,
      life,
      _delayed(stroke, geometry, diagonal, .6 * life),
      (elapsed, _) {
        final t = _progress(elapsed, .4 * life);
        final y = t < .4 ? -6 * t / .4 : -6 * (1 - t) / .6;
        return (shift: Offset(0, y), scale: 1);
      },
    );
  }

  static Map<_PressFxKeyBinding, _PressTarget> _delayed(
    _PressStroke stroke,
    Map<_PressFxKeyBinding, Offset> geometry,
    double diagonal,
    double delay,
  ) => {
    for (final entry in geometry.entries)
      entry.key: (
        direction: Offset.zero,
        falloff: 0,
        delay: (entry.value - stroke.origin).distance / diagonal * delay,
      ),
  };

  final double started;
  final double duration;
  final Map<_PressFxKeyBinding, _PressTarget> targets;
  final _NeighborFrame Function(double, _PressTarget) _sample;
  final bool limitsShift;

  bool isDone(double now) => targets.isEmpty || now - started >= duration;

  void apply(
    double now,
    Map<_PressFxKeyBinding, _NeighborFrame> frames,
    Set<_PressFxKeyBinding> held,
  ) {
    for (final entry in targets.entries) {
      final key = entry.key;
      final elapsed = now - started - entry.value.delay;
      if (elapsed <= 0 || held.contains(key)) continue;
      final sample = _sample(elapsed, entry.value);
      if (sample.shift == Offset.zero && sample.scale == 1) continue;
      final previous = frames[key];
      var shift = sample.shift + (previous?.shift ?? Offset.zero);
      if (limitsShift && shift.distanceSquared > 49) {
        shift *= 7 / shift.distance;
      }
      final scale = math.max(.88, sample.scale * (previous?.scale ?? 1));
      frames[key] = (shift: shift, scale: scale);
    }
  }
}

/// Light that runs from the key over the keyboard, like a backlit keyboard.
class _PressLight {
  _PressLight(this.stroke, this.reach, this.keys) : started = stroke.started;

  final _PressStroke stroke;
  final double reach;
  final List<RRect> keys;
  final double started;

  double get duration => (5 * stroke.fx.duration).clamp(400, 900);

  void paint(Canvas canvas, double now) {
    final rainbow = stroke.fx.neighbors == _PressNeighbors.rainbowWave;
    final fill = Paint();
    final edge = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    for (final key in keys) {
      final d = ((key.center - stroke.origin).distance / reach).clamp(0.0, 1.0);
      final k = (now - started - d * .6 * duration) / (.4 * duration);
      if (k <= 0 || k >= 1) continue;
      final amount = math.sin(math.pi * k) * (1 - .45 * d);
      final color = rainbow
          ? HSVColor.fromAHSV(
              1,
              (330 * d + 47 * stroke.seed) % 360,
              .78,
              1,
            ).toColor()
          : stroke.fx.color!;
      canvas.drawRRect(key, fill..color = _fade(color, .34 * amount));
      canvas.drawRRect(key.deflate(.75), edge..color = _fade(color, amount));
    }
  }
}

const _pressJitter = [
  .12,
  .83,
  .45,
  .67,
  .29,
  .91,
  .05,
  .58,
  .36,
  .74,
  .18,
  .97,
];
const _confetti = [
  Color(0xffff6fa5),
  Color(0xff3ccfa8),
  Color(0xffffc93c),
  Color(0xff6c8cff),
  Color(0xffb98cff),
];
final _fourPointStar = Path()
  ..moveTo(0, -.5)
  ..lineTo(.12, -.12)
  ..lineTo(.5, 0)
  ..lineTo(.12, .12)
  ..lineTo(0, .5)
  ..lineTo(-.12, .12)
  ..lineTo(-.5, 0)
  ..lineTo(-.12, -.12)
  ..close();

final _snowflake = () {
  final path = Path();
  for (var i = 0; i < 6; i++) {
    final a = i * math.pi / 3;
    Offset at(double r, double side) =>
        Offset(math.cos(a), math.sin(a)) * r +
        Offset(-math.sin(a), math.cos(a)) * side;
    void line(Offset from, Offset to) => path
      ..moveTo(from.dx, from.dy)
      ..lineTo(to.dx, to.dy);
    line(Offset.zero, at(1, 0));
    for (final side in const [-1.0, 1.0]) {
      line(at(.5, 0), at(.76, .26 * side));
    }
  }
  return path;
}();
final _petal = Path()
  ..moveTo(0, .5)
  ..cubicTo(-.62, .15, -.5, -.45, -.14, -.5)
  ..lineTo(0, -.36)
  ..lineTo(.14, -.5)
  ..cubicTo(.5, -.45, .62, .15, 0, .5)
  ..close();
final _heart = Path()
  ..moveTo(0, .46)
  ..cubicTo(-.75, -.06, -.48, -.56, -.2, -.46)
  ..cubicTo(-.08, -.42, 0, -.3, 0, -.22)
  ..cubicTo(0, -.3, .08, -.42, .2, -.46)
  ..cubicTo(.48, -.56, .75, -.06, 0, .46)
  ..close();
// An old coin: rim, gap, face and the square hole.
final _coin = Path()
  ..fillType = PathFillType.evenOdd
  ..addOval(Rect.fromCircle(center: Offset.zero, radius: .5))
  ..addOval(Rect.fromCircle(center: Offset.zero, radius: .41))
  ..addOval(Rect.fromCircle(center: Offset.zero, radius: .36))
  ..addRect(const Rect.fromLTRB(-.13, -.13, .13, .13));
final _lantern = Path()
  ..addRect(const Rect.fromLTRB(-.2, -.5, .2, -.38))
  ..addOval(const Rect.fromLTRB(-.5, -.4, .5, .32))
  ..addRect(const Rect.fromLTRB(-.2, .3, .2, .42))
  ..addRect(const Rect.fromLTRB(-.04, .42, .04, .72));

Color _tone(Color color, double turn, [double white = 0]) {
  final hsv = HSVColor.fromColor(color);
  final turned = turn == 0
      ? color
      : hsv.withHue((hsv.hue + turn) % 360).toColor();
  return Color.lerp(turned, const Color(0xffffffff), white)!;
}

class _PressBurst {
  const _PressBurst(
    this.stroke,
    this.started,
    this.glyph, {
    this.isEditIcon = false,
  });

  final _PressStroke stroke;
  final double started;
  final String? glyph;
  final bool isEditIcon;

  _PressOverlay get overlay => stroke.fx.overlay;
  double get starLife => math.max(120, stroke.fx.lifetime(2.4) - 160);
  double get duration => switch (overlay) {
    _PressOverlay.none => 0,
    _PressOverlay.ring => stroke.fx.lifetime(1.8),
    _PressOverlay.sparkle || _PressOverlay.confetti => stroke.fx.lifetime(2.2),
    _PressOverlay.stars => starLife + 160,
    _PressOverlay.bubble ||
    _PressOverlay.wave ||
    _PressOverlay.ink => stroke.fx.lifetime(3),
    _PressOverlay.charFly => stroke.fx.lifetime(2.5),
    _PressOverlay.firework ||
    _PressOverlay.snow ||
    _PressOverlay.petals ||
    _PressOverlay.hearts ||
    _PressOverlay.coins ||
    _PressOverlay.lanterns => stroke.fx.flight,
    _PressOverlay.bolt => (2 * stroke.fx.duration).clamp(200, 360),
    _PressOverlay.pixels => stroke.fx.lifetime(3),
  };

  double jitter(int particle) =>
      _pressJitter[(particle + stroke.seed) % _pressJitter.length];
}

class _PressOverlayPainter extends CustomPainter {
  _PressOverlayPainter(this.controller) : super(repaint: controller);

  final _PressFxController controller;
  final _paint = Paint();

  @override
  void paint(Canvas canvas, Size size) {
    for (final light in controller._lights) {
      light.paint(canvas, controller._now);
    }
    for (final burst in controller._bursts) {
      _draw(canvas, size, burst, controller._now - burst.started);
    }
  }

  void _draw(Canvas canvas, Size size, _PressBurst burst, double age) {
    final stroke = burst.stroke;
    final color = stroke.fx.color!;
    final rect = stroke.rect;
    final center = rect.center;
    final t = _progress(age, burst.duration);
    _paint.style = PaintingStyle.fill;
    _paint.color = _fade(color, 1 - t);
    switch (burst.overlay) {
      case _PressOverlay.none:
        break;
      case _PressOverlay.ring:
        final k = _mix(1, 1.7, t);
        final outline = Rect.fromCenter(
          center: center,
          width: rect.width * k,
          height: rect.height * k,
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(outline, Radius.circular(stroke.radius * k)),
          _paint
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2
            ..color = _fade(color, .9 * (1 - t)),
        );
      case _PressOverlay.sparkle:
        for (var i = 0; i < 8; i++) {
          final j = burst.jitter(i);
          final angle = i * math.pi / 4 + .5 * j;
          final pos =
              stroke.origin +
              Offset.fromDirection(angle, (30 + 22 * j) * _ease(t));
          canvas.drawCircle(pos, 3 * _mix(1, .5, t), _paint);
        }
      case _PressOverlay.confetti:
        for (var i = 0; i < 12; i++) {
          final j = burst.jitter(i);
          final angle = i * math.pi / 6 + .5 * j;
          final pos =
              stroke.origin +
              Offset.fromDirection(angle, (30 + 22 * j) * _ease(t)) +
              Offset(0, 18 * t * t);
          canvas.save();
          canvas.translate(pos.dx, pos.dy);
          canvas.rotate(j * 2 * math.pi * t);
          canvas.drawRect(
            const Rect.fromLTWH(-2.5, -4.5, 5, 9),
            _paint..color = _fade(_confetti[i % _confetti.length], 1 - t),
          );
          canvas.restore();
        }
      case _PressOverlay.stars:
        for (var i = 0; i < 5; i++) {
          final ageOfStar = age - 40 * i;
          if (ageOfStar < 0 || ageOfStar >= burst.starLife) continue;
          final p = ageOfStar / burst.starLife;
          final j = burst.jitter(i);
          final pos =
              center +
              Offset(
                (j - .5) * 1.8 * rect.width,
                (burst.jitter(2 * i + 8) - .5) * 1.6 * rect.height,
              );
          canvas.save();
          canvas.translate(pos.dx, pos.dy);
          canvas.rotate(math.pi / 2 * p);
          canvas.scale((10 + 8 * j) * _mix(.2, 1, p));
          canvas.drawPath(
            _fourPointStar,
            _paint..color = _fade(color, p < .3 ? p / .3 : (1 - p) / .7),
          );
          canvas.restore();
        }
      case _PressOverlay.bubble:
        _text(
          canvas,
          burst.glyph!,
          center - Offset(0, 40 * t),
          _mix(1, 1.4, t),
          _paint.color,
          isEditIcon: burst.isEditIcon,
        );
      case _PressOverlay.wave:
        canvas.drawCircle(
          stroke.origin,
          _farthestCorner(Offset.zero & size, stroke.origin) * t,
          _paint
            ..style = PaintingStyle.stroke
            ..strokeWidth = 3
            ..color = _fade(color, .8 * (1 - t)),
        );
      case _PressOverlay.ink:
        for (var i = 0; i < 3; i++) {
          final j = burst.jitter(i);
          final width = rect.width * (.9 + .7 * j);
          final scale = _mix(.2, 1.3, _progress(age, stroke.fx.lifetime(2.4)));
          canvas.save();
          canvas.translate(stroke.origin.dx, stroke.origin.dy);
          canvas.rotate(j * math.pi * 2);
          canvas.scale(scale);
          canvas.drawOval(
            Rect.fromCenter(
              center: Offset.zero,
              width: width,
              height: width * (.8 + .4 * j),
            ),
            _paint..color = _fade(color, .35 * (1 - t)),
          );
          canvas.restore();
        }
      case _PressOverlay.charFly:
        final anchor = Offset(20, controller.barHeight / 2);
        _text(
          canvas,
          burst.glyph!,
          Offset.lerp(center, anchor, _ease(t))!,
          _mix(1, .6, t),
          _paint.color,
          isEditIcon: burst.isEditIcon,
        );
      case _PressOverlay.firework:
        final apex = Offset(stroke.origin.dx, math.max(18, stroke.origin.dy - 54));
        if (t < .26) {
          final up = _ease(t / .26);
          final head = Offset.lerp(stroke.origin, apex, up)!;
          canvas.drawLine(
            head + Offset(0, 14 * (1 - up) + 3),
            head,
            _line(2.4, _tone(color, 0, .4)),
          );
          break;
        }
        final q = (t - .26) / .74;
        for (var i = 0; i < 12; i++) {
          final j = burst.jitter(i);
          final ray = Offset.fromDirection(i * math.pi / 6 + .35 * j);
          final far = (30 + 20 * j) * _ease(q);
          final drop = Offset(0, 12 * q * q);
          canvas.drawLine(
            apex + ray * far * _mix(.25, .8, q) + drop,
            apex + ray * far + drop,
            _line(
              _mix(2.8, 1, q),
              _fade(
                _tone(color, const [0.0, 0.0, 42.0][i % 3], const [0.0, .5, .1][i % 3]),
                1 - q * q,
              ),
            ),
          );
        }
      case _PressOverlay.snow:
        for (var i = 0; i < 8; i++) {
          final j = burst.jitter(i);
          // Flakes start one after the other, left and right in turn.
          final p = (t - .05 * (3 * i % 8)) / .65;
          if (p <= 0 || p >= 1) continue;
          final size = 5 + 7 * burst.jitter(3 * i + 4);
          _stamp(
            canvas,
            _snowflake,
            stroke.origin +
                Offset(
                  (i / 7 - .5) * 104 + 12 * (j - .5) + 5 * math.sin(2 * math.pi * (p + j)),
                  -34 + 26 * burst.jitter(2 * i + 5) + (40 + 26 * j) * p,
                ),
            size,
            size,
            j * math.pi + 1.2 * p,
            _line(
              1.5 / size,
              _fade(color, p < .2 ? p / .2 : math.min(1, (1 - p) / .4)),
            ),
          );
        }
      case _PressOverlay.petals:
        for (var i = 0; i < 8; i++) {
          final j = burst.jitter(i);
          final size = 10 + 5 * burst.jitter(3 * i + 4);
          final flip = math.cos(2 * math.pi * (1.1 * t + j));
          _stamp(
            canvas,
            _petal,
            stroke.origin +
                Offset.fromDirection(
                  i * math.pi / 4 + .6 * j,
                  (20 + 22 * j) * _ease(math.min(1, 2.2 * t)),
                ) +
                Offset(26 * t, 46 * t * t + 4 * math.sin(2 * math.pi * (t + j))),
            size * (flip.abs() < .3 ? .3 : flip),
            size,
            j * 2 * math.pi + 2.6 * t,
            _paint
              ..color = _fade(
                _tone(color, 0, const [0.0, .35, .15][i % 3]),
                t < .6 ? 1 : (1 - t) / .4,
              ),
          );
        }
      case _PressOverlay.hearts:
        for (var i = 0; i < 6; i++) {
          final p = _progress(age - 40 * i, burst.duration - 200);
          if (p <= 0 || p >= 1) continue;
          final j = burst.jitter(i);
          final size =
              (11 + 8 * burst.jitter(3 * i + 4)) *
              _back(math.min(1, p / .3)).clamp(0, 1.3);
          _stamp(
            canvas,
            _heart,
            stroke.origin +
                Offset(
                  (i / 5 - .5) * 70 + 5 * math.sin(2 * math.pi * (p + j)),
                  -6 - (34 + 30 * j) * _ease(p),
                ),
            size,
            size,
            (j - .5) * .8,
            _paint
              ..color = _fade(
                _tone(color, 0, const [0.0, .3][i % 2]),
                p < .55 ? 1 : (1 - p) / .45,
              ),
          );
        }
      case _PressOverlay.coins:
        for (var i = 0; i < 5; i++) {
          final j = burst.jitter(i);
          final size = 17 + 5 * burst.jitter(3 * i + 4);
          final arc = (t - .4) / .4;
          final flip = math.cos(2 * math.pi * (1.6 * t + j));
          _stamp(
            canvas,
            _coin,
            stroke.origin +
                Offset(
                  ((i / 4 - .5) * 128 + 14 * (j - .5)) * _ease(math.min(1, 1.3 * t)),
                  -(30 + 30 * j) * (1 - arc * arc),
                ),
            size * (flip.abs() < .18 ? .18 : flip.abs()),
            size,
            (j - .5) * .7,
            _paint
              ..color = _fade(
                _tone(color, 0, flip > 0 ? .25 : 0),
                t < .65 ? 1 : (1 - t) / .35,
              ),
          );
        }
      case _PressOverlay.lanterns:
        for (var i = 0; i < 3; i++) {
          final j = burst.jitter(i);
          final size = 19 + 7 * burst.jitter(3 * i + 4);
          final alpha = t < .15 ? t / .15 : (t < .6 ? 1.0 : (1 - t) / .4);
          final at =
              stroke.origin +
              Offset(
                (i / 2 - .5) * 78 + 3 * math.sin(2 * math.pi * (t + j)),
                -4 - (30 + 32 * j) * _ease(t),
              );
          final sway = .12 * math.sin(2 * math.pi * (t + j));
          for (final radius in const [1.15, .8]) {
            canvas.drawCircle(
              at,
              size * radius,
              _paint..color = _fade(_tone(color, 25, .2), .12 * alpha),
            );
          }
          _stamp(canvas, _lantern, at, size, size, sway,
              _paint..color = _fade(color, alpha));
          canvas.drawOval(
            Rect.fromCenter(
              center: at - Offset(0, size * .04),
              width: size * .42,
              height: size * .5,
            ),
            _paint..color = _fade(_tone(color, 30, .6), .75 * alpha),
          );
        }
      case _PressOverlay.bolt:
        final step = age ~/ 55;
        final flicker = const [1.0, .45, .95, .3, .7, .4, .2][math.min(step, 6)];
        for (var i = 0; i < 4; i++) {
          final heading = i * math.pi / 2 + 1.1 * burst.jitter(i + step);
          final ray = Offset.fromDirection(heading);
          final side = Offset(-ray.dy, ray.dx);
          final reach = 34 + 26 * burst.jitter(2 * i + step + 1);
          final path = Path()
            ..moveTo(stroke.origin.dx, stroke.origin.dy);
          for (var k = 1; k <= 5; k++) {
            final p =
                stroke.origin +
                ray * reach * (k / 5) +
                side *
                    (k == 5 ? 0 : (k.isOdd ? 1 : -1) * (3 + 6 * burst.jitter(i + k + step)));
            path.lineTo(p.dx, p.dy);
          }
          canvas.drawPath(path, _line(6, _fade(color, .32 * flicker)));
          canvas.drawPath(path, _line(2, _fade(_tone(color, 0, .65), flicker)));
        }
      case _PressOverlay.pixels:
        for (var i = 0; i < 12; i++) {
          final j = burst.jitter(i);
          final at =
              stroke.origin +
              Offset.fromDirection(
                i * math.pi / 6 + .5 * j,
                (28 + 26 * j) * _ease(t),
              ) +
              Offset(0, 16 * t * t);
          final size = j > .5 ? 8.0 : 5.0;
          canvas.drawRect(
            Rect.fromLTWH(
              (at.dx / 4).round() * 4 - size / 2,
              (at.dy / 4).round() * 4 - size / 2,
              size,
              size,
            ),
            _paint
              ..color = _fade(
                _tone(color, const [0.0, 60.0, 180.0, -60.0][i % 4]),
                1 - (4 * t).floor() / 4,
              ),
          );
        }
    }
  }

  Paint _line(double width, Color color) => _paint
    ..style = PaintingStyle.stroke
    ..strokeCap = StrokeCap.round
    ..strokeJoin = StrokeJoin.round
    ..strokeWidth = width
    ..color = color;

  void _stamp(
    Canvas canvas,
    Path shape,
    Offset at,
    double width,
    double height,
    double turn,
    Paint paint,
  ) {
    canvas.save();
    canvas.translate(at.dx, at.dy);
    canvas.rotate(turn);
    canvas.scale(width, height);
    canvas.drawPath(shape, paint);
    canvas.restore();
  }

  void _text(
    Canvas canvas,
    String glyph,
    Offset center,
    double scale,
    Color color, {
    bool isEditIcon = false,
  }) {
    final baseStyle = controller.font.copyWith(color: color);
    final text = TextPainter(
      text: TextSpan(
        text: glyph,
        style: isEditIcon ? editIconStyle(baseStyle) : baseStyle,
      ),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();
    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.scale(scale);
    text.paint(canvas, Offset(-text.width / 2, -text.height / 2));
    canvas.restore();
    text.dispose();
  }

  @override
  bool shouldRepaint(_PressOverlayPainter oldDelegate) =>
      controller != oldDelegate.controller;
}
