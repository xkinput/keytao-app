import 'package:material_ui/material_ui.dart';

/// An elliptical glow: size and centre are fractions of the painted box.
typedef AppGlow = ({Size size, Offset center, Color color});

/// What the content stands on. It changes the muted text and, on tinted
/// cards, the fill of the controls.
enum _On { surface, glass, tint }

/// The fixed look of the App: one light and one dark set, each with glass
/// and with solid materials. Input themes never change it.
///
/// Fields named "Fill" are the material as it is painted and may be
/// translucent. The other surfaces are the opaque result on the ground.
@immutable
class AppPalette {
  factory AppPalette.resolve(Brightness brightness, {bool glass = true}) =>
      AppPalette._cached(brightness, glass, _On.surface);

  factory AppPalette._cached(Brightness brightness, bool glass, _On on) =>
      _cache[(brightness, glass, on)] ??= AppPalette._(
        brightness == Brightness.dark ? _dark : _light,
        brightness,
        glass,
        on,
      );

  AppPalette._(_Look look, this.brightness, this.glass, this._on)
    : ground = look.ground,
      surface = _over(look.ground, look.surface),
      hairline = _onCard(look, look.hairline),
      controlSurface = _onCard(look, look.control),
      ink = look.ink,
      muted = _on == _On.surface ? look.muted : look.glassMuted,
      mutedSecondary = look.mutedSecondary,
      unselected = look.disabled,
      controlBorder = _on == _On.tint ? look.glassMuted : look.controlBorder,
      accentUi = look.accentUi,
      accentText = look.accentText,
      accentSoft = _onCard(look, look.soft.$1),
      onAccentSoft = look.onAccentSoft,
      // The blue of a light hero card needs a darker red.
      error = _on == _On.tint && brightness == Brightness.light
          ? Color.lerp(look.errorText, const Color(0xFF000000), .14)!
          : look.errorText,
      errorSoft = _onCard(look, look.error),
      errorSoftHover = _onCard(look, look.errorHover),
      success = look.successText,
      successBackground = _onCard(look, look.success),
      successForeground = look.onSuccess,
      warning = look.warnUi,
      warningText = look.warnText,
      warningSoft = _onCard(look, look.warn),
      star = look.star,
      surfaceFill = glass ? look.surface : _over(look.ground, look.surface),
      chromeFill = glass ? look.chrome : _over(look.ground, look.chrome),
      floatFill = glass ? look.float : _onCard(look, look.float),
      fieldFill = glass ? look.field : _onCard(look, look.field),
      stageFill = glass ? look.stage : _over(look.ground, look.stage),
      infoFill = glass ? look.info : _over(look.ground, look.info),
      thumbFill = !glass
          ? _onCard(look, look.thumb)
          // The dark thumb is a light tint: weaker where the ground is bright.
          : _on == _On.surface || look.thumb.a == 1
          ? look.thumb
          : look.thumb.withValues(alpha: .16),
      control = look.control,
      controlHover = look.controlHover,
      controlPress = look.controlPress,
      hover = look.hover,
      track = look.track,
      tint = look.tint,
      line = look.hairline,
      highlight = look.highlight,
      edge = look.edge,
      dots = look.dots,
      softFill = glass
          ? look.soft
          : (_onCard(look, look.soft.$1), _onCard(look, look.soft.$2)),
      heroGround = look.heroGround,
      heroGlows = look.hero,
      ambientGlows = look.ambient,
      fade = _fade(
        _over(
          look.ground,
          look.ambient[2].color.withValues(alpha: look.ambient[2].color.a / 2),
        ),
      ),
      scrim = look.scrim,
      _shadow = look.shadow,
      _depth = look.depth;

  static AppPalette of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<PaletteScope>()?.palette ??
      AppPalette.resolve(Theme.of(context).brightness);

  static final _cache = <(Brightness, bool, _On), AppPalette>{};

  static Color _over(Color under, Color fill) => Color.alphaBlend(fill, under);
  static Color _onCard(_Look look, Color fill) =>
      _over(_over(look.ground, look.surface), fill);

  static LinearGradient _fade(Color color) => LinearGradient(
    begin: Alignment.bottomCenter,
    end: Alignment.topCenter,
    stops: const [0, .34, .68, 1],
    colors: [
      for (final alpha in const [.94, .8, .4, 0.0])
        color.withValues(alpha: alpha),
    ],
  );

  final Brightness brightness;

  /// Whether translucent materials and blur are on.
  final bool glass;
  final _On _on;

  /// Opaque surfaces.
  final Color ground, surface, hairline, controlSurface;

  /// Text. [unselected] is for disabled text only.
  final Color ink, muted, mutedSecondary, unselected;

  /// Outline of fields, unselected chips and the switch that is off: 3:1.
  final Color controlBorder;

  /// The brand blue of the App. It does not follow the input theme.
  static const accent = Color(0xFF3B73D9);
  static const onAccent = Color(0xFFFFFFFF);

  /// Light along the top edge of an accent fill.
  static const accentLight = Color(0x42FFFFFF);

  /// 135 degree gradients. White text is 4.5:1 or better on every stop.
  static const accentFill = (accent, Color(0xFF5558DC));
  static final accentFillHover = _darker(.1);
  static final accentFillPress = _darker(.18);

  static (Color, Color) _darker(double amount) {
    const black = Color(0xFF000000);
    return (
      Color.lerp(accentFill.$1, black, amount)!,
      Color.lerp(accentFill.$2, black, amount)!,
    );
  }

  /// Accent for icons and markers, and for text.
  final Color accentUi, accentText;

  /// Focus ring: 3:1 on everything a control can stand on.
  Color get focus => plain ? accentUi : accentText;
  final Color accentSoft, onAccentSoft;

  /// Status text, and the flat tint with its text. [warning] is for icons
  /// and dots; text uses [warningText].
  final Color error, errorSoft, errorSoftHover;
  final Color success, successBackground, successForeground;
  final Color warning, warningText, warningSoft;
  final Color star;

  /// Materials.
  final Color surfaceFill, chromeFill, floatFill, fieldFill;
  final Color stageFill, infoFill, thumbFill;

  /// Tints of whatever they stand on, translucent in both modes.
  final Color control, controlHover, controlPress, hover, track, tint, line;

  /// Inner top light, outer edge of floating glass, dot grid of a stage.
  final Color highlight, edge, dots;

  final (Color, Color) softFill;
  final Color heroGround;
  final List<AppGlow> heroGlows, ambientGlows;

  /// Lets content fade out under the bottom navigation, 112 high.
  final LinearGradient fade;
  final Color scrim;

  final Color _shadow;
  final (double, double, double, double) _depth;

  Color _shade(double alpha) => _shadow.withValues(alpha: alpha);

  bool get isDark => brightness == Brightness.dark;

  /// The set for text on glass: muted text is one step stronger, because
  /// anything can scroll below it.
  AppPalette get onGlass => AppPalette._cached(brightness, glass, _On.glass);

  /// The set for hero cards, selected cards and banners, where controls are
  /// clear glass instead of grey.
  AppPalette get onTint => AppPalette._cached(brightness, glass, _On.tint);
  bool get tinted => _on == _On.tint;

  /// Ground, cards and lists: nothing bright or moving below the text.
  bool get plain => _on == _On.surface;

  /// The set without translucency, for glass that must not blur right now.
  AppPalette get opaque => AppPalette._cached(brightness, false, _on);

  /// Menu, popover, toast, raised navigation bar.
  List<BoxShadow> get shadowFloat => [
    BoxShadow(color: _shade(_depth.$1), spreadRadius: 1),
    _blur(_depth.$3, 2, 6),
    _blur(_depth.$2, 12, 32),
  ];

  /// Dialog and sheet.
  List<BoxShadow> get shadowModal => [
    BoxShadow(color: _shade(_depth.$1), spreadRadius: 1),
    _blur(_depth.$3, 4, 16),
    _blur(_depth.$4, 28, 72),
  ];

  List<BoxShadow> get shadowThumb => [
    _blur(isDark ? .4 : .22, 1, 3),
    BoxShadow(color: _shade(isDark ? .3 : .06), spreadRadius: 1),
  ];

  List<BoxShadow> get shadowAccent => [
    BoxShadow(
      color: accentFill.$2.withValues(alpha: .3),
      offset: const Offset(0, 1),
      blurRadius: 2,
    ),
    BoxShadow(
      color: accent.withValues(alpha: isDark ? .4 : .3),
      offset: const Offset(0, 4),
      blurRadius: 12,
    ),
  ];

  BoxShadow _blur(double alpha, double y, double radius) =>
      BoxShadow(color: _shade(alpha), offset: Offset(0, y), blurRadius: radius);
}

/// Sets the palette for a part of the page, such as glass or a hero card.
///
/// Not an [InheritedTheme]: a dialog opened from a hero card must not take
/// over the colours of that card.
class PaletteScope extends InheritedWidget {
  const PaletteScope({super.key, required this.palette, required super.child});

  final AppPalette palette;

  @override
  bool updateShouldNotify(PaletteScope oldWidget) =>
      palette != oldWidget.palette;
}

/// The hand-tuned values of one mode. Alpha is part of the material.
typedef _Look = ({
  Color ground,
  Color ink,
  Color muted,
  Color mutedSecondary,
  Color glassMuted,
  Color disabled,
  Color surface,
  Color chrome,
  Color float,
  Color field,
  Color stage,
  Color tint,
  Color info,
  Color hairline,
  Color highlight,
  Color edge,
  Color dots,
  Color control,
  Color controlHover,
  Color controlPress,
  Color hover,
  Color track,
  Color thumb,
  Color controlBorder,
  Color accentText,
  Color accentUi,
  Color onAccentSoft,
  (Color, Color) soft,
  Color error,
  Color errorHover,
  Color errorText,
  Color success,
  Color successText,
  Color onSuccess,
  Color warn,
  Color warnUi,
  Color warnText,
  Color star,
  List<AppGlow> ambient,
  Color heroGround,
  List<AppGlow> hero,
  Color shadow,
  (double, double, double, double) depth,
  Color scrim,
});

const _Look _light = (
  ground: Color(0xFFEBF0FA),
  ink: Color(0xFF131826),
  muted: Color(0xFF4C5469),
  mutedSecondary: Color(0xFF596178),
  glassMuted: Color(0xFF434B5F),
  disabled: Color(0xFF8A92A6),
  surface: Color(0xB8FFFFFF),
  chrome: Color(0xCCF7FAFF),
  float: Color(0xE6FCFDFF),
  field: Color(0xB3FFFFFF),
  stage: Color(0x0F33569F),
  tint: Color(0x9EFFFFFF),
  info: Color(0xCCD9E7FF),
  hairline: Color(0x1F1F3F86),
  highlight: Color(0xF2FFFFFF),
  edge: Color(0xCCFFFFFF),
  dots: Color(0x291F3F86),
  control: Color(0x1A33569F),
  controlHover: Color(0x2633569F),
  controlPress: Color(0x3333569F),
  hover: Color(0x0F33569F),
  track: Color(0x2E33569F),
  thumb: Color(0xFFFFFFFF),
  controlBorder: Color(0xFF6F7990),
  accentText: Color(0xFF2857B4),
  accentUi: Color(0xFF3B73D9),
  onAccentSoft: Color(0xFF1D4290),
  soft: (Color(0x334A8CFF), Color(0x2E7F70FF)),
  error: Color(0x1AC8412C),
  errorHover: Color(0x2BC8412C),
  errorText: Color(0xFFAE3220),
  success: Color(0x241F9D57),
  successText: Color(0xFF157A42),
  onSuccess: Color(0xFF125C34),
  warn: Color(0x26E08A12),
  warnUi: Color(0xFFB96509),
  warnText: Color(0xFF8A4B06),
  star: Color(0xFFA34B08),
  ambient: [
    (
      size: Size(0.9, 0.58),
      center: Offset(0.04, -0.08),
      color: Color(0x454A8CFF),
    ),
    (
      size: Size(0.8, 0.44),
      center: Offset(1.08, 0.26),
      color: Color(0x2927B7E0),
    ),
    (
      size: Size(0.9, 0.54),
      center: Offset(0.76, 1.08),
      color: Color(0x2E7A6BFF),
    ),
  ],
  heroGround: Color(0xFFF5F8FF),
  hero: [
    (size: Size(1.2, 1.5), center: Offset(0, 0), color: Color(0x663F80F2)),
    (
      size: Size(0.9, 1.4),
      center: Offset(1.04, -0.1),
      color: Color(0x577A66F2),
    ),
    (
      size: Size(0.9, 1.2),
      center: Offset(0.72, 1.22),
      color: Color(0x5722B4DE),
    ),
  ],
  shadow: Color(0xFF1C3068),
  depth: (0.1, 0.16, 0.1, 0.26),
  scrim: Color(0x421A2A56),
);

const _Look _dark = (
  ground: Color(0xFF080C17),
  ink: Color(0xFFEEF2FC),
  muted: Color(0xFFA5AFC8),
  mutedSecondary: Color(0xFF949EB9),
  glassMuted: Color(0xFFB7C0D6),
  disabled: Color(0xFF66708B),
  surface: Color(0x8C233260),
  chrome: Color(0xCC131A2E),
  float: Color(0xDB1C2542),
  field: Color(0x80050914),
  stage: Color(0x129DB8FF),
  tint: Color(0x24C6D6FF),
  info: Color(0x9E223F80),
  hairline: Color(0x26A9C0FF),
  highlight: Color(0x0FD2E0FF),
  edge: Color(0x33B4CAFF),
  dots: Color(0x29B4CAFF),
  control: Color(0x219DB8FF),
  controlHover: Color(0x309DB8FF),
  controlPress: Color(0x409DB8FF),
  hover: Color(0x129DB8FF),
  track: Color(0x389DB8FF),
  thumb: Color(0x3DB9CBFF),
  controlBorder: Color(0xFF7682A3),
  accentText: Color(0xFF93B7FB),
  accentUi: Color(0xFF6D9CF5),
  onAccentSoft: Color(0xFFCADBFF),
  soft: (Color(0x524A82F0), Color(0x4D7466F0)),
  error: Color(0x9E64202E),
  errorHover: Color(0xBD7A2835),
  errorText: Color(0xFFFFA291),
  success: Color(0x2E3ECB82),
  successText: Color(0xFF62D29A),
  onSuccess: Color(0xFFA9EBC7),
  warn: Color(0xCC4A2F05),
  warnUi: Color(0xFFF0A740),
  warnText: Color(0xFFFFC677),
  star: Color(0xFFF2C94C),
  ambient: [
    (
      size: Size(0.8, 0.64),
      center: Offset(0.04, -0.08),
      color: Color(0x473C79F2),
    ),
    (
      size: Size(0.58, 0.5),
      center: Offset(1.06, 0.26),
      color: Color(0x2B1BA6D2),
    ),
    (
      size: Size(0.84, 0.62),
      center: Offset(0.8, 1.1),
      color: Color(0x3B6E57EE),
    ),
  ],
  heroGround: Color(0xFF141D38),
  hero: [
    (size: Size(1.2, 1.5), center: Offset(0, 0), color: Color(0x803370E6)),
    (
      size: Size(0.9, 1.4),
      center: Offset(1.04, -0.1),
      color: Color(0x7A6D53E8),
    ),
    (
      size: Size(0.9, 1.2),
      center: Offset(0.72, 1.22),
      color: Color(0x661597C4),
    ),
  ],
  shadow: Color(0xFF010309),
  depth: (0.3, 0.5, 0.3, 0.66),
  scrim: Color(0x9403060F),
);
