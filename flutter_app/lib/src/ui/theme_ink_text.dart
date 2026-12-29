import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Cached vertical ink bounds (normalized to 1.0 em, top-down relative to the
/// alphabetic baseline `0.0`) measured from real rendered pixels of `"国"` and
/// `"国AgypÉ"`, completely independent of font-file `hhea`/`OS/2` claims.
class ThemeFontInkMetrics {
  const ThemeFontInkMetrics({
    required this.refTopEm,
    required this.refBottomEm,
    required this.inkTopEm,
    required this.inkBottomEm,
    this.paraTopEm = -0.82,
    this.paraBotEm = 0.18,
    this.measured = false,
  });

  /// Safe default used synchronously before the first one-time pixel probe
  /// completes; anomalous font-table metrics are still caught synchronously in
  /// [RenderThemeInkBox] via `getDistanceToBaseline(TextBaseline.alphabetic)`.
  static const standard = ThemeFontInkMetrics(
    refTopEm: -0.78,
    refBottomEm: 0.10,
    inkTopEm: -0.94,
    inkBottomEm: 0.24,
    paraTopEm: -0.82,
    paraBotEm: 0.18,
    measured: false,
  );

  final double refTopEm;
  final double refBottomEm;
  final double inkTopEm;
  final double inkBottomEm;
  final double paraTopEm;
  final double paraBotEm;
  final bool measured;

  double get refMidEm => (refTopEm + refBottomEm) * 0.5;
  double get inkHeightEm => math.max(0.5, inkBottomEm - inkTopEm);

  /// Whether the font's own `hhea`/`OS/2` box clips its real glyph ink
  /// (for instance `flat`, `high`, `low`, or tall accents like `É`).
  bool get needsSafeLineHeight =>
      measured &&
      (paraTopEm > inkTopEm + 0.015 || paraBotEm < inkBottomEm - 0.015);

  /// True when the font's natural paragraph box already contains all real ink
  /// (no `needsSafeLineHeight`), is neither bloated nor crushed, and centers
  /// `"国"` within 5.5% of em — so built-in well-behaved fonts stay pixel-stable
  /// (`0 px` jump) without overriding their natural line box.
  bool get isWellBehaved {
    if (!measured) return false;
    final paraHeightEm = paraBotEm - paraTopEm;
    final paraMidEm = (paraTopEm + paraBotEm) * 0.5;
    return !needsSafeLineHeight &&
        paraHeightEm >= 0.95 &&
        paraHeightEm <= 1.55 &&
        (paraMidEm - refMidEm).abs() <= 0.055;
  }

  /// Clean single-line box height sized purely from real glyph ink.
  double lineHeightFor(double fontSize) {
    final size = fontSize.isFinite && fontSize > 0 ? fontSize : 14.0;
    final pad = math.max(1.5, size * 0.08);
    return math.max(inkHeightEm * size + pad, size * 1.12).ceilToDouble();
  }

  /// Alphabetic baseline Y inside `[0, boxHeight]` that centers `"国"` while
  /// keeping full `"国AgypÉ"` ink inside `[0, boxHeight]` whenever it fits.
  double centeredBaseline(double boxHeight, double fontSize) {
    final size = fontSize.isFinite && fontSize > 0 ? fontSize : 14.0;
    final ideal = boxHeight * 0.5 - refMidEm * size;
    final minBase = -inkTopEm * size;
    final maxBase = boxHeight - inkBottomEm * size;
    if (minBase <= maxBase) {
      return ideal.clamp(minBase, maxBase);
    }
    return boxHeight * 0.5 - (inkTopEm + inkBottomEm) * 0.5 * size;
  }

  /// Minimum box height so `"国"` stays centered within `<= 6%` and full
  /// `"国AgypÉ"` ink stays inside `[minPad, boxHeight - minPad]`.
  double requiredCenteredHeight(double fontSize, {double minPad = 1.0}) {
    final size = fontSize.isFinite && fontSize > 0 ? fontSize : 14.0;
    final maxShift = size * 0.055;
    final upper = math.max(0.0, (refMidEm - inkTopEm) * size - maxShift);
    final lower = math.max(0.0, (inkBottomEm - refMidEm) * size - maxShift);
    return math.max(inkHeightEm * size, math.max(upper, lower) * 2.0) +
        minPad * 2.0;
  }

  /// Fits [desiredSize] inside [boxHeight] only when ink would otherwise clip.
  double fittedFontSize(
    double desiredSize,
    double boxHeight, {
    double minPad = 1.0,
    double minFontSize = 7.0,
  }) {
    if (!boxHeight.isFinite || boxHeight <= 0 || desiredSize <= minFontSize) {
      return desiredSize;
    }
    final needed = requiredCenteredHeight(desiredSize, minPad: minPad);
    if (needed <= boxHeight + 0.5) return desiredSize;
    final avail = math.max(4.0, boxHeight - minPad * 2.0);
    final ratio = avail / math.max(1.0, needed - minPad * 2.0);
    final scaled = ((desiredSize * ratio * 2.0).floor() / 2.0).clamp(
      minFontSize,
      desiredSize,
    );
    return scaled;
  }

  @override
  bool operator ==(Object other) =>
      other is ThemeFontInkMetrics &&
      refTopEm == other.refTopEm &&
      refBottomEm == other.refBottomEm &&
      inkTopEm == other.inkTopEm &&
      inkBottomEm == other.inkBottomEm &&
      paraTopEm == other.paraTopEm &&
      paraBotEm == other.paraBotEm &&
      measured == other.measured;

  @override
  int get hashCode => Object.hash(
    refTopEm,
    refBottomEm,
    inkTopEm,
    inkBottomEm,
    paraTopEm,
    paraBotEm,
    measured,
  );
}

typedef _InkCacheKey = (String?, String);

/// Process-wide cache of [ThemeFontInkMetrics] keyed by `(fontFamily, fallback)`.
/// Measures each typeface at most once offscreen (never per frame).
class ThemeFontInkCache extends ChangeNotifier {
  ThemeFontInkCache._();

  static final ThemeFontInkCache instance = ThemeFontInkCache._();

  final _cache = <_InkCacheKey, ThemeFontInkMetrics>{};
  final _pending = <_InkCacheKey, Future<ThemeFontInkMetrics>>{};

  static _InkCacheKey _keyOf(TextStyle style) => (
    style.fontFamily,
    style.fontFamilyFallback?.join(',') ?? '',
  );

  /// Returns cached ink metrics synchronously if measured, or schedules a
  /// single offscreen probe and returns [ThemeFontInkMetrics.standard] for now.
  ThemeFontInkMetrics lookup(TextStyle style) {
    final key = _keyOf(style);
    final hit = _cache[key];
    if (hit != null) return hit;
    if (!_pending.containsKey(key)) {
      _pending[key] = _measure(style).then((metrics) {
        _cache[key] = metrics;
        _pending.remove(key);
        notifyListeners();
        return metrics;
      }, onError: (_) {
        _pending.remove(key);
        return ThemeFontInkMetrics.standard;
      });
    }
    return ThemeFontInkMetrics.standard;
  }

  /// Explicitly waits for the pixel ink measurement of [style] to enter the
  /// cache (used by tests and after `FontLoader.load()`).
  Future<ThemeFontInkMetrics> prewarm(TextStyle style) {
    final key = _keyOf(style);
    final hit = _cache[key];
    if (hit != null) return Future.value(hit);
    lookup(style);
    return _pending[key] ?? Future.value(_cache[key] ?? ThemeFontInkMetrics.standard);
  }

  /// Registers known metrics directly (e.g. from unit tests).
  void register(TextStyle style, ThemeFontInkMetrics metrics) {
    final key = _keyOf(style);
    if (_cache[key] == metrics) return;
    _cache[key] = metrics;
    notifyListeners();
  }

  static Future<({double topEm, double bottomEm, double paraTopEm, double paraBotEm})>
  _probeTextEm(
    String text,
    TextStyle baseStyle,
  ) async {
    const sampleSize = 48.0;
    const canvasSize = 256;
    const baselineY = 128.0;
    final probeStyle = TextStyle(
      inherit: false,
      fontFamily: baseStyle.fontFamily,
      fontFamilyFallback: baseStyle.fontFamilyFallback,
      fontWeight: FontWeight.w400,
      fontSize: sampleSize,
      color: const Color(0xFFFFFFFF),
    );
    final tp = TextPainter(
      text: TextSpan(text: text, style: probeStyle),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();
    final tpBase = tp.computeDistanceToActualBaseline(TextBaseline.alphabetic);
    final paraTopEm = -tpBase / sampleSize;
    final paraBotEm = (tp.height - tpBase) / sampleSize;

    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    tp.paint(canvas, Offset(16, baselineY - tpBase));
    final picture = recorder.endRecording();
    final image = await picture.toImage(canvasSize, canvasSize);
    final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    image.dispose();
    picture.dispose();
    tp.dispose();

    if (data == null) {
      return (
        topEm: -0.80,
        bottomEm: 0.14,
        paraTopEm: paraTopEm,
        paraBotEm: paraBotEm,
      );
    }
    var minY = canvasSize;
    var maxY = -1;
    final bytes = data.buffer.asUint8List();
    for (var y = 0; y < canvasSize; y++) {
      final row = y * canvasSize * 4;
      for (var x = 0; x < canvasSize; x++) {
        if (bytes[row + x * 4 + 3] > 16) {
          if (y < minY) minY = y;
          if (y > maxY) maxY = y;
          break;
        }
      }
    }
    if (maxY < minY) {
      return (
        topEm: -0.80,
        bottomEm: 0.14,
        paraTopEm: paraTopEm,
        paraBotEm: paraBotEm,
      );
    }
    return (
      topEm: (minY - baselineY) / sampleSize,
      bottomEm: (maxY + 1 - baselineY) / sampleSize,
      paraTopEm: paraTopEm,
      paraBotEm: paraBotEm,
    );
  }

  static Future<ThemeFontInkMetrics> _measure(TextStyle style) async {
    final ref = await _probeTextEm('国', style);
    final env = await _probeTextEm('国AgypÉ', style);
    return ThemeFontInkMetrics(
      refTopEm: ref.topEm,
      refBottomEm: ref.bottomEm,
      inkTopEm: math.min(ref.topEm, env.topEm),
      inkBottomEm: math.max(ref.bottomEm, env.bottomEm),
      paraTopEm: env.paraTopEm,
      paraBotEm: env.paraBotEm,
      measured: true,
    );
  }
}

/// Drop-in text widget for theme-font previews and imported font pickers.
/// Wraps a real [Text] / [Text.rich] inside a [RenderThemeInkBox] so
/// `find.text(...)`, semantics, ellipsis, and rich spans keep working, while
/// height and baseline come strictly from cached glyph ink metrics instead of
/// font-file `hhea`/`OS/2` ascent, descent, or line-gap values.
class ThemeInkText extends StatefulWidget {
  const ThemeInkText(
    this.data, {
    super.key,
    this.textKey,
    required this.style,
    this.textAlign,
    this.overflow,
    this.maxLines = 1,
    this.semanticsLabel,
    this.minPad = 1.0,
    this.maxHeight,
    this.overrideHeight,
  }) : textSpan = null;

  const ThemeInkText.rich(
    InlineSpan this.textSpan, {
    super.key,
    this.textKey,
    required this.style,
    this.textAlign,
    this.overflow,
    this.maxLines = 1,
    this.semanticsLabel,
    this.minPad = 1.0,
    this.maxHeight,
    this.overrideHeight,
  }) : data = null;

  final String? data;
  final InlineSpan? textSpan;

  /// Optional key placed directly on the inner [Text] / [Text.rich] widget so
  /// callers and widget tests that inspect `tester.widget<Text>(find.byKey(k))`
  /// keep finding the [Text] node directly.
  final Key? textKey;
  final TextStyle style;
  final TextAlign? textAlign;
  final TextOverflow? overflow;
  final int? maxLines;
  final String? semanticsLabel;
  final double minPad;

  /// Optional maximum box height available from an enclosing fixed-height
  /// container; scales the font down only when real ink would otherwise clip.
  final double? maxHeight;

  /// Optional explicit box height (e.g. fixed line boxes or rows).
  final double? overrideHeight;

  @override
  State<ThemeInkText> createState() => _ThemeInkTextState();
}

class _ThemeInkTextState extends State<ThemeInkText> {
  @override
  void initState() {
    super.initState();
    ThemeFontInkCache.instance.addListener(_onMetricsChanged);
  }

  @override
  void dispose() {
    ThemeFontInkCache.instance.removeListener(_onMetricsChanged);
    super.dispose();
  }

  void _onMetricsChanged() {
    if (mounted) setState(() {});
  }

  TextStyle _sanitizedStyle(
    double fontSize, {
    required double? heightFactor,
    required TextLeadingDistribution? leadingDistribution,
  }) {
    return TextStyle(
      inherit: false,
      color: widget.style.foreground == null ? widget.style.color : null,
      foreground: widget.style.foreground,
      backgroundColor: widget.style.backgroundColor,
      fontSize: fontSize,
      height: heightFactor,
      leadingDistribution: leadingDistribution,
      fontWeight: widget.style.fontWeight,
      fontStyle: widget.style.fontStyle,
      letterSpacing: widget.style.letterSpacing,
      wordSpacing: widget.style.wordSpacing,
      textBaseline: widget.style.textBaseline,
      fontFamily: widget.style.fontFamily,
      fontFamilyFallback: widget.style.fontFamilyFallback,
      decoration: widget.style.decoration,
      decorationColor: widget.style.decorationColor,
      decorationStyle: widget.style.decorationStyle,
      decorationThickness: widget.style.decorationThickness,
      shadows: widget.style.shadows,
    );
  }

  Widget _buildInner(TextStyle effectiveStyle) {
    if (widget.textSpan != null) {
      final span = widget.textSpan!;
      final adjusted = span is TextSpan
          ? TextSpan(
              text: span.text,
              style: effectiveStyle,
              children: span.children,
            )
          : span;
      return Text.rich(
        adjusted,
        key: widget.textKey,
        style: effectiveStyle,
        textAlign: widget.textAlign,
        overflow: widget.overflow,
        maxLines: widget.maxLines,
        semanticsLabel: widget.semanticsLabel,
        textScaler: TextScaler.noScaling,
      );
    }
    return Text(
      widget.data ?? '',
      key: widget.textKey,
      style: effectiveStyle,
      textAlign: widget.textAlign,
      overflow: widget.overflow,
      maxLines: widget.maxLines,
      semanticsLabel: widget.semanticsLabel,
      textScaler: TextScaler.noScaling,
    );
  }

  @override
  Widget build(BuildContext context) {
    final metrics = ThemeFontInkCache.instance.lookup(widget.style);
    final desiredSize = widget.style.fontSize ?? 14.0;
    final limitH = widget.overrideHeight ?? widget.maxHeight;
    final needsShrink =
        metrics.measured &&
        limitH != null &&
        limitH.isFinite &&
        limitH > 0 &&
        metrics.requiredCenteredHeight(desiredSize, minPad: widget.minPad) >
            limitH + 0.5;
    final activeMeasured =
        metrics.measured && (!metrics.isWellBehaved || needsShrink);
    if (widget.maxLines != 1) {
      final lineH = activeMeasured
          ? metrics.lineHeightFor(desiredSize) * 1.15
          : null;
      final style = _sanitizedStyle(
        desiredSize,
        heightFactor: lineH != null
            ? lineH / math.max(1.0, desiredSize)
            : widget.style.height,
        leadingDistribution: lineH != null
            ? TextLeadingDistribution.even
            : widget.style.leadingDistribution,
      );
      return _buildInner(style);
    }
    final fitted = needsShrink
        ? metrics.fittedFontSize(desiredSize, limitH, minPad: widget.minPad)
        : desiredSize;
    final tightHeightOverride =
        activeMeasured &&
        widget.style.height != null &&
        widget.style.height! < metrics.inkHeightEm + 0.02;
    final expandLineBox = metrics.needsSafeLineHeight || tightHeightOverride;
    final heightFactor = expandLineBox
        ? math.max(2.6, metrics.inkHeightEm + 1.4)
        : widget.style.height;
    final leading = expandLineBox
        ? TextLeadingDistribution.even
        : widget.style.leadingDistribution;
    return _ThemeInkBox(
      metrics: metrics,
      fontSize: fitted,
      forceInkLayout: activeMeasured,
      overrideHeight: widget.overrideHeight,
      child: _buildInner(
        _sanitizedStyle(
          fitted,
          heightFactor: heightFactor,
          leadingDistribution: leading,
        ),
      ),
    );
  }
}

class _ThemeInkBox extends SingleChildRenderObjectWidget {
  const _ThemeInkBox({
    required this.metrics,
    required this.fontSize,
    required this.forceInkLayout,
    this.overrideHeight,
    required super.child,
  });

  final ThemeFontInkMetrics metrics;
  final double fontSize;
  final bool forceInkLayout;
  final double? overrideHeight;

  @override
  RenderThemeInkBox createRenderObject(BuildContext context) =>
      RenderThemeInkBox(
        metrics: metrics,
        fontSize: fontSize,
        forceInkLayout: forceInkLayout,
        overrideHeight: overrideHeight,
      );

  @override
  void updateRenderObject(
    BuildContext context,
    RenderThemeInkBox renderObject,
  ) {
    renderObject
      ..metrics = metrics
      ..fontSize = fontSize
      ..forceInkLayout = forceInkLayout
      ..overrideHeight = overrideHeight;
  }
}

/// Positions its single [RenderParagraph] child by cancelling its font-table
/// ascent (`getDistanceToBaseline`) and placing the alphabetic baseline at
/// [ThemeFontInkMetrics.centeredBaseline] inside an ink-sized box.
class RenderThemeInkBox extends RenderShiftedBox {
  RenderThemeInkBox({
    required this._metrics,
    required this._fontSize,
    required this._forceInkLayout,
    this._overrideHeight,
    RenderBox? child,
  }) : super(child);

  ThemeFontInkMetrics _metrics;
  double _fontSize;
  bool _forceInkLayout;
  double? _overrideHeight;
  double _drawnBaselineY = 0;

  ThemeFontInkMetrics get metrics => _metrics;
  set metrics(ThemeFontInkMetrics value) {
    if (_metrics == value) return;
    _metrics = value;
    markNeedsLayout();
  }

  double get fontSize => _fontSize;
  set fontSize(double value) {
    if (_fontSize == value) return;
    _fontSize = value;
    markNeedsLayout();
  }

  bool get forceInkLayout => _forceInkLayout;
  set forceInkLayout(bool value) {
    if (_forceInkLayout == value) return;
    _forceInkLayout = value;
    markNeedsLayout();
  }

  double? get overrideHeight => _overrideHeight;
  set overrideHeight(double? value) {
    if (_overrideHeight == value) return;
    _overrideHeight = value;
    markNeedsLayout();
  }

  double get drawnBaselineY => _drawnBaselineY;

  double _targetHeight(BoxConstraints constraints) {
    final desired = _overrideHeight ?? _metrics.lineHeightFor(_fontSize);
    return constraints.constrainHeight(desired);
  }

  @override
  double computeMinIntrinsicWidth(double height) =>
      child?.getMinIntrinsicWidth(double.infinity) ?? 0.0;

  @override
  double computeMaxIntrinsicWidth(double height) =>
      child?.getMaxIntrinsicWidth(double.infinity) ?? 0.0;

  bool _isAnomalousUnmeasured(double childH, double childBaseline) {
    if (_fontSize <= 0) return false;
    final heightRatio = childH / _fontSize;
    final baseRatio = childH > 0 ? childBaseline / childH : 0.8;
    return heightRatio > 1.65 ||
        heightRatio < 0.90 ||
        baseRatio < 0.62 ||
        baseRatio > 0.92;
  }

  bool get _useMeasuredInk => _forceInkLayout;

  @override
  double computeMinIntrinsicHeight(double width) {
    if (!_useMeasuredInk && _overrideHeight == null && child != null) {
      return child!.getMinIntrinsicHeight(width);
    }
    return _overrideHeight ?? _metrics.lineHeightFor(_fontSize);
  }

  @override
  double computeMaxIntrinsicHeight(double width) {
    if (!_useMeasuredInk && _overrideHeight == null && child != null) {
      return child!.getMaxIntrinsicHeight(width);
    }
    return _overrideHeight ?? _metrics.lineHeightFor(_fontSize);
  }

  @override
  Size computeDryLayout(BoxConstraints constraints) {
    final childSize = child == null
        ? Size.zero
        : child!.getDryLayout(
            BoxConstraints(
              minWidth: 0,
              maxWidth: constraints.maxWidth,
              minHeight: 0,
              maxHeight: double.infinity,
            ),
          );
    final h = !_useMeasuredInk && _overrideHeight == null
        ? constraints.constrainHeight(childSize.height)
        : _targetHeight(constraints);
    return Size(constraints.constrainWidth(childSize.width), h);
  }

  @override
  double? computeDistanceToActualBaseline(TextBaseline baseline) =>
      _drawnBaselineY;

  @override
  void performLayout() {
    if (child == null) {
      final targetH = _targetHeight(constraints);
      size = Size(constraints.constrainWidth(0), targetH);
      _drawnBaselineY = _metrics.centeredBaseline(size.height, _fontSize);
      return;
    }
    child!.layout(
      BoxConstraints(
        minWidth: 0,
        maxWidth: constraints.maxWidth,
        minHeight: 0,
        maxHeight: double.infinity,
      ),
      parentUsesSize: true,
    );
    final w = constraints.constrainWidth(child!.size.width);
    final childH = child!.size.height;
    final childBaseline =
        child!.getDistanceToBaseline(TextBaseline.alphabetic) ?? (childH * 0.8);
    final parentData = child!.parentData! as BoxParentData;

    if (!_useMeasuredInk && !_isAnomalousUnmeasured(childH, childBaseline)) {
      final h = constraints.constrainHeight(_overrideHeight ?? childH);
      size = Size(w, h);
      final dy = (h - childH) * 0.5;
      _drawnBaselineY = dy + childBaseline;
      parentData.offset = Offset(0, dy);
      return;
    }

    final targetH = _targetHeight(constraints);
    size = Size(w, targetH);
    _drawnBaselineY = _metrics.centeredBaseline(size.height, _fontSize);
    parentData.offset = Offset(0, _drawnBaselineY - childBaseline);
  }
}

/// Measures single-line width + ink-based height for a [TextStyle] without
/// trusting the font's `hhea`/`OS/2` line height.
Size measureThemeInkText(InlineSpan span, TextStyle style) {
  final painter = TextPainter(
    text: span,
    textDirection: TextDirection.ltr,
    maxLines: 1,
  )..layout();
  final rawSize = painter.size;
  painter.dispose();
  final metrics = ThemeFontInkCache.instance.lookup(style);
  if (!metrics.measured) return rawSize;
  final height = metrics.lineHeightFor(style.fontSize ?? 14.0);
  return Size(rawSize.width, height);
}
