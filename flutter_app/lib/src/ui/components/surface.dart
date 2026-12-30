import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals, visibleForTesting;
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../theme/palette.dart';
import '../theme/tokens.dart';
import '../features/search/search_reveal.dart' show SearchMark;

/// The one painter behind cards, buttons, thumbs, menus and glass.
///
/// [BoxDecoration] cannot do three things the look needs: a shadow that does
/// not show through a translucent fill, a 1px light along the inner top edge,
/// and a 135 degree gradient whose angle does not follow the box.
@immutable
class AppDecoration extends Decoration {
  const AppDecoration({
    this.color,
    this.gradient,
    this.glows = const [],
    this.border,
    this.insetRing,
    this.highlight,
    this.shadows = const [],
    this.radius = 0,
  });

  /// Painted first, below [glows] and [gradient].
  final Color? color;

  /// From the top left to the bottom right, always at 135 degrees.
  final (Color, Color)? gradient;

  /// The first glow is on top.
  final List<AppGlow> glows;
  final Color? border;

  /// A 1 px ring drawn inside [border], following [radius].
  final Color? insetRing;
  final Color? highlight;
  final List<BoxShadow> shadows;
  final double radius;

  RRect _shape(Rect rect) => RRect.fromRectAndRadius(
    rect,
    Radius.circular(radius.clamp(0, rect.shortestSide / 2)),
  );

  /// A [Container] adds the border to its padding, as CSS does.
  @override
  EdgeInsetsGeometry get padding =>
      EdgeInsets.all(border == null ? 0 : borderWidth);

  static const borderWidth = 1.0;

  /// Lets a test note every decoration instead of painting it.
  @visibleForTesting
  static bool Function(Canvas canvas, Rect rect, AppDecoration look)?
  debugCapture;

  @override
  Path getClipPath(Rect rect, TextDirection textDirection) =>
      Path()..addRRect(_shape(rect));

  @override
  AppDecoration? lerpFrom(Decoration? a, double t) =>
      a is AppDecoration? ? _lerp(a, this, t) : null;

  @override
  AppDecoration? lerpTo(Decoration? b, double t) =>
      b is AppDecoration? ? _lerp(this, b, t) : null;

  static AppDecoration _lerp(AppDecoration? a, AppDecoration? b, double t) {
    final from = a?.gradient, to = b?.gradient;
    return AppDecoration(
      color: Color.lerp(a?.color, b?.color, t),
      gradient: from == null && to == null
          ? null
          : (
              Color.lerp(from?.$1, to?.$1, t)!,
              Color.lerp(from?.$2, to?.$2, t)!,
            ),
      glows: (t < .5 ? a : b)?.glows ?? const [],
      border: Color.lerp(a?.border, b?.border, t),
      insetRing: Color.lerp(a?.insetRing, b?.insetRing, t),
      highlight: Color.lerp(a?.highlight, b?.highlight, t),
      shadows: BoxShadow.lerpList(a?.shadows, b?.shadows, t) ?? const [],
      radius: ui.lerpDouble(a?.radius ?? b?.radius, b?.radius ?? a?.radius, t)!,
    );
  }

  @override
  BoxPainter createBoxPainter([VoidCallback? onChanged]) =>
      _AppBoxPainter(this);

  @override
  bool operator ==(Object other) =>
      other is AppDecoration &&
      color == other.color &&
      gradient == other.gradient &&
      listEquals(glows, other.glows) &&
      border == other.border &&
      insetRing == other.insetRing &&
      highlight == other.highlight &&
      listEquals(shadows, other.shadows) &&
      radius == other.radius;

  @override
  int get hashCode => Object.hash(
    color,
    gradient,
    Object.hashAll(glows),
    border,
    insetRing,
    highlight,
    Object.hashAll(shadows),
    radius,
  );
}

class _AppBoxPainter extends BoxPainter {
  _AppBoxPainter(this.look);
  final AppDecoration look;

  @override
  void paint(Canvas canvas, Offset offset, ImageConfiguration configuration) {
    final rect = offset & configuration.size!;
    if (rect.isEmpty) return;
    if (AppDecoration.debugCapture?.call(canvas, rect, look) ?? false) return;
    final shape = look._shape(rect);
    if (look.shadows.isNotEmpty) {
      canvas
        ..save()
        ..clipPath(
          Path()
            ..fillType = PathFillType.evenOdd
            // Far enough for the widest shadow: 28 down and 3 sigma of 36.
            ..addRect(rect.inflate(160))
            ..addRRect(shape),
        );
      for (final shadow in look.shadows.reversed) {
        final paint = Paint()..color = shadow.color;
        if (shadow.blurRadius > 0) {
          // CSS blur radius is two sigma.
          paint.maskFilter = MaskFilter.blur(
            BlurStyle.normal,
            shadow.blurRadius / 2,
          );
        }
        canvas.drawRRect(
          shape.inflate(shadow.spreadRadius).shift(shadow.offset),
          paint,
        );
      }
      canvas.restore();
    }
    if (look.color case final color?) {
      canvas.drawRRect(shape, Paint()..color = color);
    }
    if (look.glows.isNotEmpty) {
      canvas
        ..save()
        ..clipRRect(shape);
      paintGlows(canvas, rect, look.glows);
      canvas.restore();
    }
    if (look.gradient case (final from, final to)) {
      final reach = (rect.width + rect.height) / 4;
      final step = Offset(reach, reach);
      canvas.drawRRect(
        shape,
        Paint()
          ..shader = ui.Gradient.linear(
            rect.center - step,
            rect.center + step,
            [from, to],
          ),
      );
    }
    final inner = look.border == null
        ? shape
        : shape.deflate(AppDecoration.borderWidth);
    if (look.highlight case final light?) {
      canvas
        ..save()
        ..clipRRect(inner)
        ..drawDRRect(
          RRect.fromRectAndRadius(rect.inflate(4), Radius.zero),
          inner.shift(const Offset(0, 1)),
          Paint()..color = light,
        )
        ..restore();
    }
    if (look.insetRing case final ring?) {
      final inside = inner.deflate(AppDecoration.borderWidth);
      final paint = Paint()..color = ring;
      if (inside.width > 0 && inside.height > 0) {
        canvas.drawDRRect(inner, inside, paint);
      } else {
        canvas.drawRRect(inner, paint);
      }
    }
    if (look.border case final color?) {
      canvas.drawDRRect(shape, inner, Paint()..color = color);
    }
  }
}

/// Soft elliptical lights: fall off as the prototype does, without banding.
void paintGlows(Canvas canvas, Rect rect, List<AppGlow> glows) {
  const stops = [0.0, .22, .46, .72, 1.0];
  const strength = [1.0, .74, .38, .12, 0.0];
  for (final (:size, :center, :color) in glows.reversed) {
    canvas.drawRect(
      rect,
      Paint()
        ..shader = ui.Gradient.radial(
          Offset.zero,
          1,
          [for (final k in strength) color.withValues(alpha: color.a * k)],
          stops,
          TileMode.clamp,
          (Matrix4.translationValues(
                rect.left + center.dx * rect.width,
                rect.top + center.dy * rect.height,
                0,
              )..scaleByDouble(
                size.width * rect.width,
                size.height * rect.height,
                1,
                1,
              ))
              .storage,
        ),
    );
  }
}

/// The ground of the whole window: soft light that does not scroll.
///
/// Drawn once per size and mode into an image. It is also the group for the
/// blur of all static glass above it. A page that is pushed as its own route
/// needs its own.
class AmbientGround extends StatelessWidget {
  const AmbientGround({super.key, required this.child});
  final Widget child;

  static final _release = _AmbientReleaseSignal();
  static bool _suspended = false;

  /// Drops every cached full-window ambient background image so its GPU memory
  /// is returned while hidden; the next visible paint recreates it
  /// synchronously.
  static void setSuspended(bool suspended) {
    _suspended = suspended;
    if (suspended) _release.trigger();
  }

  static void releaseCachedImages() => _release.trigger();

  @override
  Widget build(BuildContext context) => _AmbientPaint(
    palette: AppPalette.of(context),
    child: BackdropGroup(child: child),
  );
}

class _AmbientReleaseSignal extends ChangeNotifier {
  void trigger() => notifyListeners();
}

class _AmbientPaint extends SingleChildRenderObjectWidget {
  const _AmbientPaint({required this.palette, super.child});
  final AppPalette palette;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderAmbient(palette);

  @override
  void updateRenderObject(BuildContext context, _RenderAmbient renderObject) =>
      renderObject.palette = palette;
}

class _RenderAmbient extends RenderProxyBox {
  _RenderAmbient(this._palette);

  AppPalette _palette;
  set palette(AppPalette value) {
    if (value == _palette) return;
    _palette = value;
    _drop();
    markNeedsPaint();
  }

  ui.Image? _image;
  Size? _imageSize;

  void _drop() {
    _image?.dispose();
    _image = null;
  }

  void _onRelease() {
    _drop();
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    AmbientGround._release.addListener(_onRelease);
  }

  @override
  void detach() {
    AmbientGround._release.removeListener(_onRelease);
    _drop();
    super.detach();
  }

  /// One pixel per logical pixel: the glows are far wider than that.
  ui.Image _draw() {
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder), rect = Offset.zero & size;
    canvas.drawRect(rect, Paint()..color = _palette.ground);
    paintGlows(canvas, rect, _palette.ambientGlows);
    final picture = recorder.endRecording();
    final image = picture.toImageSync(size.width.ceil(), size.height.ceil());
    picture.dispose();
    return image;
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    if (!size.isEmpty) {
      if (AmbientGround._suspended) {
        _drop();
        context.canvas.drawRect(offset & size, Paint()..color = _palette.ground);
      } else {
        if (_imageSize != size) _drop();
        _imageSize = size;
        final image = _image ??= _draw();
        context.canvas.drawImageRect(
          image,
          Offset.zero & size,
          offset & size,
          Paint()..filterQuality = FilterQuality.low,
        );
      }
    }
    super.paint(context, offset);
  }

  @override
  void dispose() {
    _drop();
    super.dispose();
  }
}

/// The open menus, dialogs and sheets, bottom to top. Chrome glass goes solid
/// while any layer is open, and every floating surface below the top one
/// becomes opaque too (`base.css`: `[inert]` turns glass off).
final _floating = _FloatingStack();

class _FloatingStack extends ChangeNotifier {
  final _layers = <Object>[];

  bool get any => _layers.isNotEmpty;
  bool isTop(Object layer) => _layers.isEmpty || identical(_layers.last, layer);

  void push(Object layer) {
    _layers.add(layer);
    notifyListeners();
  }

  void remove(Object layer) {
    if (_layers.remove(layer)) notifyListeners();
  }
}

/// Marks its subtree as a floating layer for as long as it is mounted.
///
/// When [builder] is set, it also tells whether this layer is the top one.
class FloatingLayer extends StatefulWidget {
  const FloatingLayer({super.key, this.child, this.builder})
    : assert(
        (child == null) != (builder == null),
        'Pass either child or builder.',
      );

  final Widget? child;
  final Widget Function(BuildContext context, bool top)? builder;

  @override
  State<FloatingLayer> createState() => _FloatingLayerState();
}

class _FloatingLayerState extends State<FloatingLayer> {
  final _token = Object();

  @override
  void initState() {
    super.initState();
    // Mounting and unmounting happen while the tree is locked.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _floating.push(_token);
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.addPostFrameCallback((_) => _floating.remove(_token));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final builder = widget.builder;
    if (builder == null) return widget.child!;
    return ListenableBuilder(
      listenable: _floating,
      builder: (context, _) => builder(context, _floating.isTop(_token)),
    );
  }
}

/// Chrome glass: page header, bottom navigation, pinned preview.
///
/// Needs an [AmbientGround] above it. Use it only for bars that stay: nothing
/// that fades, and never for cards.
class GlassSurface extends StatelessWidget {
  const GlassSurface({
    super.key,
    this.radius = 0,
    this.border,
    this.highlight = false,
    this.raised = false,
    this.active = true,
    this.idleColor,
    required this.child,
  });

  final double radius;
  final Color? border;

  /// Light along the inner top edge.
  final bool highlight;
  final bool raised;

  /// False while nothing is behind the surface: no blur is spent then.
  final bool active;

  /// The fill while not [active]. Defaults to the glass fill.
  final Color? idleColor;
  final Widget child;

  static const blur = 24.0;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return ListenableBuilder(
      listenable: _floating,
      child: PaletteScope(palette: palette.onGlass, child: child),
      builder: (context, child) {
        final blurs = active && palette.glass && !_floating.any;
        return DecoratedBox(
          decoration: AppDecoration(
            shadows: raised ? palette.shadowFloat : const [],
            radius: radius,
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(radius),
            // Switched off, not removed: the child keeps its state.
            child: BackdropFilter.grouped(
              enabled: blurs,
              filter: ui.ImageFilter.blur(sigmaX: blur, sigmaY: blur),
              child: AnimatedContainer(
                duration: AppMotion.of(context, AppMotion.mid),
                decoration: AppDecoration(
                  // Without blur text behind the fill would show through.
                  color: !active
                      ? idleColor ?? palette.chromeFill
                      : blurs
                      ? palette.chromeFill
                      : palette.opaque.chromeFill,
                  border: border,
                  highlight: highlight ? palette.highlight : null,
                  radius: radius,
                ),
                child: child,
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Floating glass for dialogs and sheets. [animation] fades it in without
/// breaking the blur: a [BackdropFilter] below a fade does not blend.
class FloatingSurface extends StatelessWidget {
  const FloatingSurface({
    super.key,
    this.animation,
    this.fullPage = false,
    required this.child,
  });
  final Animation<double>? animation;

  /// Fills the viewport edge to edge with no border or shadow, for phone
  /// full-page sheets.
  final bool fullPage;
  final Widget child;

  static const blur = 32.0;

  /// The same material for a menu: Forui paints its blur itself.
  static AppDecoration decoration(
    AppPalette palette, {
    bool modal = false,
    bool opaque = false,
  }) => AppDecoration(
    color: opaque ? palette.opaque.floatFill : palette.floatFill,
    border: palette.edge,
    shadows: modal ? palette.shadowModal : palette.shadowFloat,
    radius: modal ? AppRadius.xl : AppRadius.md,
  );

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context).onGlass;
    final animation = this.animation ?? kAlwaysCompleteAnimation;
    const radius = BorderRadius.all(Radius.circular(AppRadius.xl));
    return FloatingLayer(
      builder: (context, top) {
        final blurs = palette.glass && top;
        final content = fullPage
            ? ColoredBox(
                color: top ? palette.floatFill : palette.opaque.floatFill,
                child: child,
              )
            : Container(
                decoration: decoration(palette, modal: true, opaque: !top),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(
                    AppRadius.xl - AppDecoration.borderWidth,
                  ),
                  child: child,
                ),
              );
        return Stack(
          fit: StackFit.passthrough,
          children: [
            if (blurs)
              Positioned.fill(
                child: ClipRRect(
                  borderRadius: fullPage ? BorderRadius.zero : radius,
                  child: AnimatedBuilder(
                    animation: animation,
                    builder: (context, _) {
                      final sigma = blur * animation.value;
                      if (sigma <= 0.1) return const SizedBox.shrink();
                      return BackdropFilter(
                        filter: ui.ImageFilter.blur(
                          sigmaX: sigma,
                          sigmaY: sigma,
                        ),
                        child: const SizedBox.expand(),
                      );
                    },
                  ),
                ),
              ),
            FadeTransition(
              opacity: animation,
              child: PaletteScope(palette: palette, child: content),
            ),
          ],
        );
      },
    );
  }
}

/// A row with a title: above a list, or as the first line of a card.
class SectionHeader extends StatelessWidget {
  const SectionHeader({
    super.key,
    required this.title,
    this.titleWidget,
    this.description,
    this.icon,
    this.leading,
    this.trailing = const [],
    this.minHeight = 32,
  });

  final String title;

  /// Drawn in place of [title], such as a name with a badge. [title] stays the
  /// name for screen readers.
  final Widget? titleWidget;
  final String? description;
  final IconData? icon;

  /// An [IconTile] or a logo, in place of [icon].
  final Widget? leading;
  final List<Widget> trailing;
  final double minHeight;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return ConstrainedBox(
      constraints: BoxConstraints(minHeight: minHeight),
      child: Row(
        spacing: AppSpace.s8,
        children: [
          if (icon case final icon?)
            Icon(icon, size: AppIconSize.normal, color: palette.muted),
          ?leading,
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Semantics(
                  header: true,
                  label: titleWidget == null ? null : title,
                  excludeSemantics: titleWidget != null,
                  child: titleWidget == null
                      ? Text(title, style: AppType.title)
                      : DefaultTextStyle.merge(
                          style: AppType.title,
                          child: titleWidget!,
                        ),
                ),
                if (description case final text? when text.isNotEmpty)
                  Text(
                    text,
                    style: AppType.caption.copyWith(color: palette.muted),
                  ),
              ],
            ),
          ),
          ...trailing,
        ],
      ),
    );
  }
}

/// A part of the page: a [SectionHeader] and what belongs to it.
class PageSection extends StatelessWidget {
  const PageSection({
    super.key,
    required this.title,
    this.description,
    this.icon,
    this.trailing = const [],
    required this.children,
  });

  final String title;
  final String? description;
  final IconData? icon;
  final List<Widget> trailing;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: AppSpace.s12,
    children: [
      SectionHeader(
        title: title,
        description: description,
        icon: icon,
        trailing: trailing,
      ),
      ...children,
    ],
  );
}

enum CardLook {
  plain,

  /// The chosen one of a list.
  selected,

  /// Mesh of accent colours. At most one per page.
  hero,
}

/// A card: optional header, content, actions at the bottom.
class AppCard extends StatelessWidget {
  const AppCard({
    super.key,
    this.look = CardLook.plain,
    this.title,
    this.titleWidget,
    this.description,
    this.icon,
    this.leading,
    this.trailing = const [],
    this.actions = const [],
    this.children = const [],
  });

  final CardLook look;
  final String? title;

  /// As in [SectionHeader]. Needs a [title].
  final Widget? titleWidget;
  final String? description;
  final IconData? icon;
  final Widget? leading;
  final List<Widget> trailing;

  /// Stay at the bottom when the card is taller than its content.
  final List<Widget> actions;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final hero = look == CardLook.hero;
    final trailingBar =
        actions.isEmpty && children.isNotEmpty && children.last is ActionBar
        ? children.last as ActionBar
        : null;
    final body = trailingBar == null
        ? children
        : children.sublist(0, children.length - 1);
    final footer = actions.isNotEmpty
        ? ActionBar(children: actions)
        : trailingBar;
    final column = Column(
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s12,
      children: [
        Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: AppSpace.s12,
          children: [
            if (title case final title?)
              SectionHeader(
                title: title,
                titleWidget: titleWidget,
                description: description,
                icon: icon,
                leading: leading,
                trailing: trailing,
                minHeight: 24,
              ),
            ...body,
          ],
        ),
        if (footer != null)
          Padding(
            padding: const EdgeInsets.only(top: AppSpace.s4),
            child: footer,
          ),
      ],
    );
    final card = Semantics(
      container: true,
      child: Container(
        padding: const EdgeInsets.all(AppSpace.s16),
        decoration: AppDecoration(
          color: hero ? palette.heroGround : palette.surfaceFill,
          glows: hero ? palette.heroGlows : const [],
          gradient: look == CardLook.selected ? palette.softFill : null,
          border: look == CardLook.selected ? palette.accentUi : palette.line,
          highlight: palette.highlight,
          radius: hero ? AppRadius.xl : AppRadius.lg,
        ),
        child: look == CardLook.plain
            ? column
            : PaletteScope(palette: palette.onTint, child: column),
      ),
    );
    if (title == null) return card;
    return SearchMark(
      label: title,
      radius: hero ? AppRadius.xl : AppRadius.lg,
      inset: EdgeInsets.zero,
      child: card,
    );
  }
}

/// Buttons and badges in a row that wraps.
class ActionBar extends StatelessWidget {
  const ActionBar({
    super.key,
    this.alignment = WrapAlignment.start,
    required this.children,
  });
  final WrapAlignment alignment;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Wrap(
    spacing: AppSpace.s8,
    runSpacing: AppSpace.s8,
    alignment: alignment,
    crossAxisAlignment: WrapCrossAlignment.center,
    children: children,
  );
}

/// A square with an icon or a short text that stands for an item.
class IconTile extends StatelessWidget {
  const IconTile.icon(IconData this.icon, {super.key, this.size = 40})
    : label = null;
  const IconTile.text(String this.label, {super.key, this.size = 40})
    : icon = null;
  final IconData? icon;
  final String? label;
  final double size;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final tiny = size <= 30;
    final large = size >= 52;
    return ExcludeSemantics(
      child: Container(
        width: size,
        height: size,
        alignment: Alignment.center,
        decoration: AppDecoration(
          color: palette.tinted ? palette.tint : null,
          gradient: palette.tinted ? null : palette.softFill,
          highlight: palette.highlight,
          radius: tiny
              ? AppRadius.sm
              : large
              ? AppRadius.lg
              : AppRadius.md,
        ),
        child: icon == null
            ? Text(
                label!,
                maxLines: 1,
                textScaler: size < 40 ? TextScaler.noScaling : null,
                style: (tiny
                        ? AppType.label
                        : large
                        ? AppType.title
                        : AppType.strong)
                    .copyWith(color: palette.onAccentSoft),
              )
            : Icon(
                icon,
                size: tiny ? AppIconSize.small : AppIconSize.normal,
                color: palette.onAccentSoft,
              ),
      ),
    );
  }
}
