import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:material_ui/material_ui.dart' show InputDecorator;
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/components/logo.dart' show LogoPainter;
import 'package:keytao/src/ui/components/status.dart' show LoadingPulse;

/// What a picture of the App shows, in the form that the export of the
/// prototype has too: every text, box and icon with its place and its look.
///
/// The render tree is painted a second time into a context without layers, so
/// only what is really painted counts, in the order it is painted. That moves
/// the layers of the real picture: take it first.
Map<String, Object> measure(Element root, RenderBox boundary) {
  final layers = <RenderObject, String>{}, pictures = <RenderObject, String>{};
  final previews = <RenderObject>{}, hints = <RenderObject>{};
  final dots = <RenderObject, Color>{};
  String? ground;
  void visit(Element element, String layer, bool preview) {
    final type = element.widget.runtimeType.toString();
    if (type == '_AmbientPaint') {
      final palette = AppPalette.of(element);
      ground = _gradient(glows: palette.ambientGlows, ground: palette.ground);
    }
    layer = switch (type) {
      '_SideNavigation' => 'nav',
      'PageNotices' => 'notice',
      '_Toast' => 'toast',
      'AnimatedModalBarrier' || 'FloatingLayer' => 'overlay',
      // Every page has one too, without a colour.
      'ModalBarrier' when (element.widget as ModalBarrier).color != null =>
        'overlay',
      'StickySlot' => 'page',
      'GlassSurface' when layer == 'page' => _glassLayer(element),
      'DecoratedBox' when _isFade(element.widget as DecoratedBox) => 'nav',
      _ => switch (element.widget.key) {
        const ValueKey('nav') => 'nav',
        const ValueKey('app-search-page') => 'overlay',
        _ => layer,
      },
    };
    preview =
        preview ||
        _previews.contains(type) ||
        // What a stage shows, scaled to fit. A segment in its bar scales its
        // name too.
        type == 'FittedBox' &&
            (element.widget as FittedBox).child is ConstrainedBox &&
            element.findAncestorWidgetOfExactType<PreviewStage>() != null &&
            element.findAncestorWidgetOfExactType<LoadingPulse>() == null;
    if (element is RenderObjectElement) {
      layers[element.renderObject] = layer;
      if (preview) previews.add(element.renderObject);
      if (type == 'RichText' &&
          element.findAncestorWidgetOfExactType<InputDecorator>() != null) {
        hints.add(element.renderObject);
      }
      if (type == 'RawImage') {
        pictures[element.renderObject] = 'logo';
      } else if (type == 'CustomPaint') {
        switch ((element.widget as CustomPaint).painter) {
          case StageDots(:final color):
            dots[element.renderObject] = color;
          case LogoPainter():
            pictures[element.renderObject] = 'logo';
        }
      }
    }
    element.visitChildren((child) => visit(child, layer, preview));
  }

  visit(root, 'page', false);
  final paper = _Paper(
    boundary,
    layers,
    previews,
    hints,
    pictures,
    dots,
    ground,
  );
  AppDecoration.debugCapture = paper.decoration;
  try {
    paper.paintChild(boundary, Offset.zero);
  } finally {
    AppDecoration.debugCapture = null;
    void repaint(RenderObject object) {
      object
        ..markNeedsPaint()
        ..visitChildren(repaint);
    }

    repaint(boundary);
  }
  return {
    'size': [boundary.size.width, boundary.size.height],
    'texts': paper.texts,
    'boxes': paper.boxes,
    'icons': paper.icons,
    'fonts': paper.fonts.toList()..sort(),
  };
}

/// Forui paints the surface of a menu, not a widget of ours.
final _floating = {
  for (final brightness in Brightness.values)
    for (final glass in [true, false])
      AppPalette.resolve(brightness, glass: glass).floatFill,
};

const _previews = {
  'MobileKeyboardPreview',
  'CandidatePanelPreview',
  'ThemeThumbnail',
  'MarketLoadedThumb',
};

/// Of a page, the glass is its header, its bottom navigation bar, or a surface
/// in the page itself (pinned stage, submit bar).
String _glassLayer(Element glass) {
  String? layer;
  glass.visitAncestorElements((element) {
    if (element.widget is PreviewStage) layer = 'page';
    if (element.widget is PageScaffold) layer = 'header';
    return layer == null;
  });
  if (layer != null) return layer!;
  var nav = false;
  void findNav(Element element) {
    if (nav) return;
    final widget = element.widget;
    if (widget.runtimeType.toString() == '_NavigationItems' ||
        (widget is Text && widget.data == '导航')) {
      nav = true;
      return;
    }
    element.visitChildren(findNav);
  }

  glass.visitChildren(findNav);
  return nav ? 'nav' : 'page';
}

bool _isFade(DecoratedBox box) => switch (box.decoration) {
  BoxDecoration(gradient: LinearGradient(begin: Alignment.bottomCenter)) =>
    true,
  _ => false,
};

/// `AppIcons.arrowLeft` is `arrow-left` in the prototype.
final _iconNames = {
  for (final match in RegExp(
    r'static const (\w+) = IconData\((0x\w+)',
  ).allMatches(File('lib/src/ui/app_icons.dart').readAsStringSync()))
    int.parse(match[2]!): match[1]!.replaceAllMapped(
      RegExp('[A-Z]|(?<=[a-z])[0-9]+'),
      (part) => '-${part[0]!.toLowerCase()}',
    ),
};

String _css(Color color, [double strength = 1]) =>
    'rgba(${(color.r * 255).round()}, ${(color.g * 255).round()}, '
    '${(color.b * 255).round()}, ${(color.a * strength).toStringAsFixed(3)})';

/// The gradients of the App look, as the style sheet of the prototype has them.
String? _gradient({
  (Color, Color)? line,
  List<AppGlow> glows = const [],
  Color? ground,
}) {
  String part(double value) => '${(value * 100).round()}%';
  final all = [
    if (line case (final from, final to))
      'linear-gradient(135deg, ${_css(from)}, ${_css(to)})',
    for (final (:size, :center, :color) in glows)
      'radial-gradient(${part(size.width)} ${part(size.height)} at '
          '${part(center.dx)} ${part(center.dy)}, ${[
            for (final (strength, stop) in const [(1.0, 0), (.74, 22), (.38, 46), (.12, 72), (0.0, 100)]) '${_css(color, strength)} $stop%',
          ].join(', ')})',
    if (ground != null) 'linear-gradient(${_css(ground)}, ${_css(ground)})',
  ];
  return all.isEmpty ? null : all.join(', ');
}

String _straight(LinearGradient line) {
  final way = switch ((line.begin, line.end)) {
    (Alignment.bottomCenter, Alignment.topCenter) => 'to top, ',
    (Alignment.topCenter, Alignment.bottomCenter) => '',
    (Alignment.centerLeft, Alignment.centerRight) => 'to right, ',
    _ => null,
  };
  if (way == null) return 'gradient';
  final stops = line.stops;
  return 'linear-gradient($way${[for (final (index, color) in line.colors.indexed) _css(color) + (stops == null ? '' : ' ${(stops[index] * 100).round()}%')].join(', ')})';
}

typedef _Place = ({
  RenderObject object,
  Offset offset,
  Matrix4 base,
  Matrix4 toRoot,
});

class _Paper extends PaintingContext {
  _Paper(
    this.root,
    this.layers,
    this.previews,
    this.hints,
    this.pictures,
    this.dots,
    this.ground,
  ) : super(ContainerLayer(), Rect.largest) {
    canvas = _Pen(this);
    clip = Offset.zero & root.size;
  }

  final RenderBox root;
  final Map<RenderObject, String> layers, pictures;
  final Set<RenderObject> previews, hints;
  final Map<RenderObject, Color> dots;
  final String? ground;
  final texts = <Map<String, Object>>[], boxes = <Map<String, Object>>[];
  final icons = <Map<String, Object>>[];

  /// Every family that a text asks for.
  final fonts = <String>{};

  @override
  late final _Pen canvas;
  late Rect clip;
  final _clipRounds = <({Rect rect, double radius})>[];
  double opacity = 1;
  _Place? at;
  var _layer = 'page';
  bool _floats = false;
  int _order = 0;

  // ---------- where things are ----------

  Matrix4 get _toRoot {
    final place = at!;
    return place.toRoot.multiplied(
      Matrix4.translationValues(-place.offset.dx, -place.offset.dy, 0)
        ..multiply(place.base)
        ..multiply(canvas.matrix),
    );
  }

  Rect locate(Rect rect) => MatrixUtils.transformRect(_toRoot, rect);
  double get _scale => _toRoot.getMaxScaleOnAxis();

  @override
  void paintChild(RenderObject child, Offset offset) {
    final outer = at, layer = _layer, seen = opacity;
    if (child is RenderOpacity) opacity *= child.opacity;
    if (child is RenderAnimatedOpacityMixin) {
      opacity *= child.opacity.value;
    }
    at = (
      object: child,
      offset: offset,
      base: Matrix4.inverted(canvas.matrix),
      toRoot: child.getTransformTo(root),
    );
    // What is painted after a floating layer lies on it, except for toasts.
    final own = layers[child] ?? 'page';
    _floats |= own == 'overlay';
    _layer = own == 'toast'
        ? own
        : _floats
        ? 'overlay'
        : own;
    if (child is RenderParagraph) {
      _paragraph(child, offset);
    } else if (child is RenderEditable) {
      if (child.text case final text?) {
        _text(
          child,
          text,
          child.getBoxesForSelection,
          fieldLine: child.preferredLineHeight,
        );
      }
    } else if (child is RenderDecoratedBox) {
      if (child.decoration case final BoxDecoration look) {
        _box(offset & child.size, look);
      }
    }
    if (dots[child] case final color?) {
      box(
        offset & (child as RenderBox).size,
        image:
            'radial-gradient(circle, ${_css(color)} 0px, ${_css(color)} 1px, '
            'rgba(0, 0, 0, 0) 1px)',
      );
    }
    if (pictures[child] case final name?) _icon(offset, child, name, null);
    child.paint(this, offset);
    at = outer;
    _layer = layer;
    opacity = seen;
  }

  // ---------- what is there ----------

  static double _round(double value) => (value * 100).roundToDouble() / 100;

  List<num> _tone(Color color) => [
    (color.r * 255).round(),
    (color.g * 255).round(),
    (color.b * 255).round(),
    (color.a * opacity * 1000).round() / 1000,
  ];

  Map<String, Object> _entry(Rect rect) => {
    'x': _round(rect.left),
    'y': _round(rect.top),
    'w': _round(rect.width),
    'h': _round(rect.height),
    'layer': _layer,
    if (previews.contains(at!.object)) 'ime': 1,
    'z': _order++,
  };

  bool _seen(Rect rect) {
    final part = rect.intersect(clip);
    return opacity > 0 && part.width >= .5 && part.height >= .5;
  }

  void box(
    Rect rect, {
    Color? fill,
    String? image,
    Color? border,
    double borderWidth = 1,
    List<Map<String, Object>> shadows = const [],
    double radius = 0,
  }) {
    final place = locate(rect);
    if (!_seen(place)) return;
    if (fill != null && fill.a == 0) fill = null;
    if (border != null && border.a == 0) border = null;
    if (fill == null && image == null && border == null && shadows.isEmpty) {
      return;
    }
    // One box in several strokes: a field paints its fill, then its border,
    // and GlassSurface paints its shadow before its fill. Two boxes that each
    // paint a fill or image stay two boxes.
    if (boxes.lastOrNull case final last?
        when last['layer'] == _layer &&
            (last['z']! as int) == _order - 1 &&
            [
              ('x', place.left),
              ('y', place.top),
              ('w', place.width),
              ('h', place.height),
            ].every((side) => ((last[side.$1]! as num) - side.$2).abs() < .1) &&
            [
              ('fill', fill),
              ('image', image),
              ('border', border),
            ].every((part) => part.$2 == null || !last.containsKey(part.$1)) &&
            ((!last.containsKey('fill') &&
                    !last.containsKey('image') &&
                    !last.containsKey('border') &&
                    last.containsKey('shadow') &&
                    (fill != null || image != null)) ||
                (fill == null &&
                    image == null &&
                    border != null &&
                    shadows.isEmpty &&
                    !last.containsKey('border')))) {
      last.addAll({
        if (fill != null) 'fill': _tone(fill),
        'image': ?image,
        if (border != null) ...{
          'border': _tone(border),
          'bw': _round(borderWidth * _scale),
        },
        if (shadows.isNotEmpty)
          'shadow': [...?last['shadow'] as List?, ...shadows],
      });
      return;
    }
    final thin = place.width <= 1.01 || place.height <= 1.01;
    var effectiveRadius =
        radius >= 999 || radius * 2 >= rect.shortestSide && radius > 0
        ? 999.0
        : _round(radius * _scale);
    if (effectiveRadius == 0) {
      for (final rounded in _clipRounds.reversed) {
        if ((rounded.rect.left - place.left).abs() < .6 &&
            (rounded.rect.top - place.top).abs() < .6 &&
            (rounded.rect.right - place.right).abs() < .6 &&
            (rounded.rect.bottom - place.bottom).abs() < .6) {
          effectiveRadius = rounded.radius;
          break;
        }
      }
    }
    boxes.add({
      ..._entry(place),
      if (fill != null) 'fill': _tone(fill),
      'image': ?image,
      if (border != null) ...{
        'border': _tone(border),
        'bw': _round(borderWidth * _scale),
      },
      if (shadows.isNotEmpty) 'shadow': shadows,
      if (thin) 'line': 1,
      'radius': effectiveRadius == 999.0 ? 999 : effectiveRadius,
      if (place.intersect(clip) case final part
          when part.width < place.width - .6 || part.height < place.height - .6)
        'clip': [
          part.left,
          part.top,
          part.width,
          part.height,
        ].map(_round).toList(),
    });
  }

  Map<String, Object> _shadow(BoxShadow shadow) => {
    'x': shadow.offset.dx,
    'y': shadow.offset.dy,
    'blur': shadow.blurRadius,
    'spread': shadow.spreadRadius,
    'color': _tone(shadow.color),
    'inset': false,
  };

  /// Every [AppDecoration], also inside the painter of a control.
  bool decoration(Canvas target, Rect rect, AppDecoration look) {
    if (target != canvas) return false;
    if (_layer != 'toast' && _floating.contains(look.color)) {
      _floats = true;
      _layer = 'overlay';
    }
    box(
      rect,
      fill: look.color,
      image: _gradient(line: look.gradient, glows: look.glows),
      border: look.border,
      shadows: [
        for (final shadow in look.shadows) _shadow(shadow),
        if (look.insetRing case final ring? when ring.a > 0)
          {
            'x': 0,
            'y': 0,
            'blur': 0,
            'spread': 1,
            'color': _tone(ring),
            'inset': true,
          },
        if (look.highlight case final light? when light.a > 0)
          {
            'x': 0,
            'y': 1,
            'blur': 0,
            'spread': 0,
            'color': _tone(light),
            'inset': true,
          },
      ],
      radius: look.radius,
    );
    return true;
  }

  void _box(Rect rect, BoxDecoration look) {
    final border = look.border;
    final even = border is Border && border.isUniform;
    final width = even ? border.top.width : 0.0;
    box(
      rect,
      fill: look.color,
      image: switch (look.gradient) {
        final LinearGradient line => _straight(line),
        null when look.image == null => null,
        _ => 'gradient',
      },
      border: even && width > 0 ? border.top.color : null,
      borderWidth: width,
      shadows: [
        for (final shadow in look.boxShadow ?? const <BoxShadow>[])
          _shadow(shadow),
      ],
      radius: look.shape == BoxShape.circle
          ? 999
          : (look.borderRadius?.resolve(TextDirection.ltr).topLeft.x ?? 0),
    );
    if (border is! Border || even) return;
    for (final (side, line) in [
      (border.top, rect.topLeft & Size(rect.width, border.top.width)),
      (
        border.bottom,
        rect.bottomLeft - Offset(0, border.bottom.width) &
            Size(rect.width, border.bottom.width),
      ),
      (border.left, rect.topLeft & Size(border.left.width, rect.height)),
      (
        border.right,
        rect.topRight - Offset(border.right.width, 0) &
            Size(border.right.width, rect.height),
      ),
    ]) {
      if (side.style != BorderStyle.none && side.width > 0) {
        box(line, fill: side.color);
      }
    }
  }

  void _icon(Offset offset, RenderObject object, String name, Color? color) {
    final rect = locate(offset & (object as RenderBox).size);
    if (!_seen(rect)) return;
    icons.add({
      'name': name,
      ..._entry(rect),
      'color': ?color == null ? null : _tone(color),
    });
  }

  void _paragraph(RenderParagraph object, Offset offset) {
    var shift = Offset.zero;
    if (hints.contains(object)) {
      // A placeholder shares the baseline of what is typed.
      double baseline(InlineSpan text) => (TextPainter(
        text: text,
        textDirection: TextDirection.ltr,
      )..layout()).computeDistanceToActualBaseline(TextBaseline.alphabetic);
      final typed = TextSpan(text: 'x', style: (object.text as TextSpan).style);
      shift = Offset(0, baseline(object.text) - baseline(typed));
    }
    if (object.text case TextSpan(:final text?, :final style?)
        when text.runes.length == 1 &&
            style.fontFamily != null &&
            _iconNames.containsKey(text.runes.single)) {
      _icon(offset, object, _iconNames[text.runes.single]!, style.color);
      return;
    }
    if (object.parent.runtimeType.toString().contains('Decoration')) {
      // A placeholder shares the baseline of what is typed.
      final own = TextPainter(
        text: TextSpan(text: 'x', style: (object.text as TextSpan).style),
        textDirection: TextDirection.ltr,
      )..layout();
      const line = TextBaseline.alphabetic;
      offset += Offset(
        0,
        object.getDistanceToBaseline(line, onlyReal: true)! -
            own.computeDistanceToActualBaseline(line),
      );
      own.dispose();
    }
    _text(
      object,
      object.text,
      (part) => object.getBoxesForSelection(
        part,
        boxHeightStyle: ui.BoxHeightStyle.max,
      ),
      cut: object.didExceedMaxLines,
      shift: shift,
    );
  }

  /// One entry for each run of text with one style.
  void _text(
    RenderBox object,
    InlineSpan root,
    List<ui.TextBox> Function(TextSelection part) boxes, {
    bool cut = false,
    double? fieldLine,
    Offset shift = Offset.zero,
  }) {
    int spanLength(InlineSpan span) => span is TextSpan
        ? (span.text?.length ?? 0) +
              (span.children ?? const <InlineSpan>[])
                  .fold(0, (sum, child) => sum + spanLength(child))
        : 1;
    bool sameLine(Rect a, Rect b) => a.top < b.bottom && b.top < a.bottom;
    final total = spanLength(root);
    var from = 0;
    void walk(InlineSpan span, TextStyle outer) {
      if (span is! TextSpan) {
        from++;
        return;
      }
      final style = outer.merge(span.style), text = span.text ?? '';
      fonts.addAll([?style.fontFamily, ...?style.fontFamilyFallback]);
      final to = from + text.length;
      final clean = text.replaceAll(RegExp('[\u200B\u2060]'), '');
      if (clean.trim().isNotEmpty) {
        // Word by word: the space at the end of a line takes no room.
        final all = [
          for (final word in RegExp(r'\S+').allMatches(text))
            for (final box in boxes(
              TextSelection(
                baseOffset: from + word.start,
                extentOffset: from + word.end,
              ),
            ))
              if (box.right > box.left) box.toRect(),
        ];
        final rows = <double>[];
        for (final box in all) {
          if (!rows.any((row) => (row - box.top).abs() < 3)) rows.add(box.top);
        }
        if (all.isNotEmpty) {
          final firstWord = all.first, lastWord = all.last;
          // Spaces at the edge of an inline span still take room when they sit
          // next to another span on the same line.
          if (from > 0) {
            if (RegExp(r'^[ \t]+').firstMatch(text) case final lead?) {
              final prev = boxes(
                TextSelection(baseOffset: from - 1, extentOffset: from),
              );
              if (prev.isNotEmpty) {
                final prevRect = prev.last.toRect();
                for (final box in boxes(
                  TextSelection(
                    baseOffset: from,
                    extentOffset: from + lead.end,
                  ),
                )) {
                  final r = box.toRect();
                  if (r.right > r.left &&
                      sameLine(r, firstWord) &&
                      sameLine(r, prevRect)) {
                    all.add(r);
                  }
                }
              }
            }
          }
          if (to < total) {
            if (RegExp(r'[ \t]+$').firstMatch(text) case final trail?) {
              final next = boxes(
                TextSelection(baseOffset: to, extentOffset: to + 1),
              );
              if (next.isNotEmpty) {
                final nextRect = next.first.toRect();
                for (final box in boxes(
                  TextSelection(
                    baseOffset: from + trail.start,
                    extentOffset: to,
                  ),
                )) {
                  final r = box.toRect();
                  if (r.right > r.left &&
                      sameLine(r, lastWord) &&
                      sameLine(r, nextRect)) {
                    all.add(r);
                  }
                }
              }
            }
          }
          final size = style.fontSize ?? 14, high = size * (style.height ?? 1);
          final right = all.map((box) => box.right).reduce(math.max);
          final width = object.size.width;
          final first = rows.reduce(math.min);
          // A field keeps its lines apart itself.
          final top = fieldLine == null
              ? first + (firstWord.height - high) / 2
              : (first / fieldLine + .1).floor() * fieldLine;
          final left = all.map((box) => box.left).reduce(math.min);
          final rect = locate(
            Rect.fromLTRB(
              left,
              top,
              cut ? math.min(right, width) : right,
              top + rows.length * high,
            ).shift(at!.offset + shift),
          );
          if (_seen(rect)) {
            final part = rect.intersect(clip), scale = _scale;
            texts.add({
              't': fieldLine != null && clean.contains('\n')
                  ? clean.replaceAll('\r\n', '\n')
                  : clean.replaceAll(RegExp(r'\s+'), ' ').trim(),
              ..._entry(rect),
              'x': _round(part.left),
              'w': _round(part.width),
              'lines': rows.length,
              if (cut || part.width < rect.width - .6) 'cut': 1,
              'size': _round(size * scale),
              'weight': (style.fontWeight ?? FontWeight.normal).value,
              'lh': _round(high * scale),
              'color': _tone(
                style.foreground?.color ??
                    style.color ??
                    const Color(0xFF000000),
              ),
              if (fieldLine != null) 'field': 1,
            });
          }
        }
      }
      from = to;
      for (final child in span.children ?? const <InlineSpan>[]) {
        walk(child, style);
      }
    }

    walk(root, const TextStyle());
  }

  // ---------- the layers of a real context, flat ----------

  void _within(VoidCallback paint) {
    canvas.save();
    paint();
    canvas.restore();
  }

  @override
  void pushLayer(
    ContainerLayer childLayer,
    PaintingContextCallback painter,
    Offset offset, {
    Rect? childPaintBounds,
  }) => _within(() {
    if (childLayer case OpacityLayer(:final alpha?)) opacity *= alpha / 255;
    painter(this, offset);
  });

  @override
  ClipRectLayer? pushClipRect(
    bool needsCompositing,
    Offset offset,
    Rect clipRect,
    PaintingContextCallback painter, {
    Clip clipBehavior = Clip.antiAlias,
    ClipRectLayer? oldLayer,
  }) {
    _within(() {
      if (clipBehavior != Clip.none) canvas.clipRect(clipRect.shift(offset));
      painter(this, offset);
    });
    return oldLayer;
  }

  @override
  ClipRRectLayer? pushClipRRect(
    bool needsCompositing,
    Offset offset,
    Rect bounds,
    RRect clipRRect,
    PaintingContextCallback painter, {
    Clip clipBehavior = Clip.antiAlias,
    ClipRRectLayer? oldLayer,
  }) {
    _within(() {
      if (clipBehavior != Clip.none) {
        canvas.clipRRect(clipRRect.shift(offset));
      }
      painter(this, offset);
    });
    return oldLayer;
  }

  @override
  ClipRSuperellipseLayer? pushClipRSuperellipse(
    bool needsCompositing,
    Offset offset,
    Rect bounds,
    RSuperellipse clipRSuperellipse,
    PaintingContextCallback painter, {
    Clip clipBehavior = Clip.antiAlias,
    ClipRSuperellipseLayer? oldLayer,
  }) {
    _within(() {
      if (clipBehavior != Clip.none) {
        canvas.clipRSuperellipse(clipRSuperellipse.shift(offset));
      }
      painter(this, offset);
    });
    return oldLayer;
  }

  @override
  ClipPathLayer? pushClipPath(
    bool needsCompositing,
    Offset offset,
    Rect bounds,
    Path clipPath,
    PaintingContextCallback painter, {
    Clip clipBehavior = Clip.antiAlias,
    ClipPathLayer? oldLayer,
  }) {
    _within(() {
      if (clipBehavior != Clip.none) {
        canvas.clipRect(clipPath.getBounds().shift(offset));
      }
      painter(this, offset);
    });
    return oldLayer;
  }

  @override
  ColorFilterLayer pushColorFilter(
    Offset offset,
    ColorFilter colorFilter,
    PaintingContextCallback painter, {
    ColorFilterLayer? oldLayer,
  }) {
    _within(() => painter(this, offset));
    return oldLayer ?? ColorFilterLayer(colorFilter: colorFilter);
  }

  @override
  TransformLayer? pushTransform(
    bool needsCompositing,
    Offset offset,
    Matrix4 transform,
    PaintingContextCallback painter, {
    TransformLayer? oldLayer,
  }) {
    _within(() {
      canvas
        ..translate(offset.dx, offset.dy)
        ..transform(transform.storage)
        ..translate(-offset.dx, -offset.dy);
      painter(this, offset);
    });
    return oldLayer;
  }

  @override
  OpacityLayer pushOpacity(
    Offset offset,
    int alpha,
    PaintingContextCallback painter, {
    OpacityLayer? oldLayer,
  }) {
    _within(() {
      opacity *= alpha / 255;
      painter(this, offset);
    });
    return oldLayer ?? OpacityLayer(alpha: alpha);
  }

  @override
  void addLayer(Layer layer) {}
  @override
  void setIsComplexHint() {}
  @override
  void setWillChangeHint() {}
  @override
  VoidCallback addCompositionCallback(CompositionCallback callback) => () {};
}

/// Notes the shapes of painters that draw without a decoration.
class _Pen implements Canvas {
  _Pen(this.paper) {
    _real = Canvas(ui.PictureRecorder());
  }
  final _Paper paper;
  late final Canvas _real;
  final _states = <(Rect, double, Rect?, int)>[];

  /// The dot that is being filled, as for a colour to choose.
  Rect? _dot;

  Matrix4 get matrix => Matrix4.fromFloat64List(_real.getTransform());

  @override
  void save() {
    _real.save();
    _states.add((paper.clip, paper.opacity, _dot, paper._clipRounds.length));
  }

  @override
  void saveLayer(Rect? bounds, Paint paint) {
    save();
    paper.opacity *= paint.color.a;
  }

  @override
  void restore() {
    if (_states.isEmpty) return;
    _real.restore();
    final (clip, opacity, dot, clipRounds) = _states.removeLast();
    _dot = dot;
    paper
      ..clip = clip
      ..opacity = opacity;
    paper._clipRounds.length = clipRounds;
  }

  @override
  int getSaveCount() => _states.length + 1;
  @override
  void restoreToCount(int count) {
    while (getSaveCount() > count) {
      restore();
    }
  }

  @override
  void translate(double dx, double dy) => _real.translate(dx, dy);
  @override
  void scale(double sx, [double? sy]) => _real.scale(sx, sy);
  @override
  void rotate(double radians) => _real.rotate(radians);
  @override
  void skew(double sx, double sy) => _real.skew(sx, sy);
  @override
  void transform(Float64List matrix4) => _real.transform(matrix4);
  @override
  Float64List getTransform() => _real.getTransform();
  @override
  Rect getLocalClipBounds() => Rect.largest;
  @override
  Rect getDestinationClipBounds() => Rect.largest;

  void _clip(Rect rect) =>
      paper.clip = paper.clip.intersect(paper.locate(rect));
  void _clipRound(Rect rect, double radius) {
    final placed = paper.locate(rect);
    paper.clip = paper.clip.intersect(placed);
    if (radius > 0) {
      final scaled = radius >= 999 || radius * 2 >= rect.shortestSide
          ? 999.0
          : _Paper._round(radius * paper._scale);
      paper._clipRounds.add((rect: placed, radius: scaled));
    }
  }

  @override
  void clipRect(
    Rect rect, {
    ui.ClipOp clipOp = ui.ClipOp.intersect,
    bool doAntiAlias = true,
  }) {
    if (clipOp == ui.ClipOp.intersect) _clip(rect);
  }

  @override
  void clipRRect(RRect rrect, {bool doAntiAlias = true}) =>
      _clipRound(rrect.outerRect, rrect.tlRadiusX);
  @override
  void clipRSuperellipse(RSuperellipse shape, {bool doAntiAlias = true}) =>
      _clipRound(shape.outerRect, shape.tlRadiusX);
  @override
  void clipPath(Path path, {bool doAntiAlias = true}) {
    final bounds = path.getBounds();
    _clip(bounds);
    if (!path.contains(bounds.topLeft + const Offset(1, 1))) _dot = bounds;
  }

  @override
  void drawColor(Color color, BlendMode blendMode) {
    if (_dot case final dot?) _shape(dot, Paint()..color = color, 999);
  }

  void _shape(Rect rect, Paint paint, double radius) {
    // Its decoration is noted already.
    if (paper.at?.object is RenderDecoratedBox) return;
    final stroke = paint.style == PaintingStyle.stroke;
    final hazy = paint.maskFilter != null;
    if (hazy) return;
    paper.box(
      stroke ? rect.inflate(paint.strokeWidth / 2) : rect,
      fill: stroke || paint.shader != null ? null : paint.color,
      image: paint.shader == null ? null : 'gradient',
      border: stroke ? paint.color : null,
      borderWidth: paint.strokeWidth,
      radius: radius,
    );
  }

  @override
  void drawRect(Rect rect, Paint paint) {
    // The pattern behind a translucent dot is no box.
    if (_dot == null) _shape(rect, paint, 0);
  }

  @override
  void drawRRect(RRect rrect, Paint paint) =>
      _shape(rrect.outerRect, paint, rrect.tlRadiusX);
  @override
  void drawRSuperellipse(RSuperellipse shape, Paint paint) =>
      _shape(shape.outerRect, paint, shape.tlRadiusX);
  @override
  void drawOval(Rect rect, Paint paint) => _shape(rect, paint, 999);
  @override
  void drawCircle(Offset c, double radius, Paint paint) =>
      _shape(Rect.fromCircle(center: c, radius: radius), paint, 999);
  @override
  void drawLine(Offset p1, Offset p2, Paint paint) => _shape(
    Rect.fromPoints(p1, p2).inflate(paint.strokeWidth / 2),
    Paint()..color = paint.color,
    0,
  );
  @override
  void drawImageRect(ui.Image image, Rect src, Rect dst, Paint paint) {
    if (paper.at!.object.runtimeType.toString() != '_RenderAmbient') return;
    paper._layer = 'ground';
    paper.box(dst, image: paper.ground);
    paper._layer = 'page';
  }

  /// Everything else says nothing about the look of a box.
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
