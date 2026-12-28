import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../rust/api/core.dart' as core;
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/preview_stage.dart' show StageDots;
import '../../keyboard_texture.dart';
import '../../mobile_keyboard_preview.dart' show themePreviewGradient;
import '../../theme/palette.dart';
import 'candidate_panel_preview.dart';
import 'system_font_picker.dart';
import 'theme_background_preview.dart';

typedef ThemeLooks = ({Map<String, dynamic> light, Map<String, dynamic> dark});

/// The resolved themes behind the cards of the library. They load one after
/// another, when a card asks for them.
class ThemePictures extends ChangeNotifier {
  ThemePictures._(this._controller);
  static final _all = Expando<ThemePictures>();
  static ThemePictures of(AppController controller) =>
      _all[controller] ??= ThemePictures._(controller);

  final AppController _controller;
  final _looks = <String, ThemeLooks>{};
  final _notifiers = <String, ValueNotifier<ThemeLooks?>>{};
  final _fresh = <String>{};
  final _queue = <String>[];
  bool _loading = false;

  /// Asks for a theme that is not loaded, or may have changed.
  ThemeLooks? show(String id) {
    _request(id);
    return _looks[id];
  }

  /// Listens only to updates of [id] so loading one theme does not rebuild
  /// every other card on the page.
  ValueListenable<ThemeLooks?> watch(String id) {
    final notifier = _notifiers.putIfAbsent(
      id,
      () => ValueNotifier<ThemeLooks?>(_looks[id]),
    );
    _request(id);
    return notifier;
  }

  void _request(String id) {
    if (!_fresh.contains(id) && !_queue.contains(id)) {
      _queue.add(id);
      if (!_loading) unawaited(_load());
    }
  }

  /// [ids] may look different now. The old picture stays until the new one is
  /// there.
  void changed(Iterable<String> ids) {
    var added = false;
    for (final id in ids) {
      _fresh.remove(id);
      if (_notifiers.containsKey(id) && !_queue.contains(id)) {
        _queue.add(id);
        added = true;
      }
    }
    if (added && !_loading) unawaited(_load());
    notifyListeners();
  }

  Future<void> _load() async {
    _loading = true;
    // The caller is building.
    await Future<void>.delayed(Duration.zero);
    while (_queue.isNotEmpty) {
      final id = _queue.removeAt(0);
      _fresh.add(id);
      try {
        final theme = await core.exportTheme(id: id);
        final source = jsonDecode(theme.json) as Map<String, dynamic>;
        Map<String, dynamic> look(bool dark) =>
            _controller.resolveThemeEditorPreview(source: source, dark: dark);
        final resolved = (light: look(false), dark: look(true));
        _looks[id] = resolved;
        _notifiers[id]?.value = resolved;
        notifyListeners();
      } catch (failure) {
        // The card keeps the colours of the summary.
        debugPrint('Theme picture $id failed: ${errorText(failure)}');
      }
    }
    _loading = false;
  }
}

/// A picture of a theme, 160 by 104, scaled to the width it gets.
///
/// Mobile platforms show the phone keyboard (light left, dark right). Desktop
/// platforms show the horizontal candidate box (light top, dark bottom).
class ThemeThumbnail extends StatelessWidget {
  const ThemeThumbnail({
    super.key,
    required this.controller,
    required ThemeSummaryDto this.theme,
  }) : looks = null,
       lightColors = null,
       darkColors = null,
       centerCandidate = false;

  /// Draws from already-resolved [looks] (or fallback plain colors when
  /// [looks] is null), sharing the exact same painter for the online market.
  const ThemeThumbnail.resolved({
    super.key,
    required this.controller,
    required this.looks,
    this.lightColors = defaultLightColors,
    this.darkColors = defaultDarkColors,
    this.centerCandidate = false,
  }) : theme = null;

  final AppController controller;
  final ThemeSummaryDto? theme;
  final ThemeLooks? looks;
  final ThemePreviewColorsDto? lightColors;
  final ThemePreviewColorsDto? darkColors;

  /// Centers the desktop candidate box horizontally (used on market cards that
  /// have no corner menu button).
  final bool centerCandidate;

  static const ratio = 160 / 104;

  static const defaultLightColors = ThemePreviewColorsDto(
    background: '#FFFFFF',
    foreground: '#131826',
    accent: '#3B73D9',
  );
  static const defaultDarkColors = ThemePreviewColorsDto(
    background: '#1C2542',
    foreground: '#EEF2FC',
    accent: '#6D9CF5',
  );

  @override
  Widget build(BuildContext context) {
    if (theme case final summary?) {
      final pictures = ThemePictures.of(controller);
      return ValueListenableBuilder<ThemeLooks?>(
        valueListenable: pictures.watch(summary.id),
        builder: (context, resolved, _) => _ThemeThumbnailBody(
          controller: controller,
          looks: resolved,
          lightColors: summary.light,
          darkColors: summary.dark,
          centerCandidate: false,
        ),
      );
    }
    return _ThemeThumbnailBody(
      controller: controller,
      looks: looks,
      lightColors: lightColors ?? defaultLightColors,
      darkColors: darkColors ?? defaultDarkColors,
      centerCandidate: centerCandidate,
    );
  }
}

class _ThemeThumbnailBody extends StatefulWidget {
  const _ThemeThumbnailBody({
    required this.controller,
    required this.looks,
    required this.lightColors,
    required this.darkColors,
    required this.centerCandidate,
  });

  final AppController controller;
  final ThemeLooks? looks;
  final ThemePreviewColorsDto lightColors;
  final ThemePreviewColorsDto darkColors;
  final bool centerCandidate;

  @override
  State<_ThemeThumbnailBody> createState() => _ThemeThumbnailBodyState();
}

class _ThemeThumbnailBodyState extends State<_ThemeThumbnailBody> {
  static const _width = 160.0;
  static const _height = 104.0;
  static const _halfHeight = _height / 2;
  static const _boxLeft = 9.0;
  static const _boxRightClearance = 40.0;
  static const _boxVerticalInset = 6.0;
  static const _boxMaxHeight = _halfHeight - _boxVerticalInset * 2;
  static const _targetTextHeight = 11.0;

  ThemeLooks? _cachedLooks;
  ThemePreviewColorsDto? _cachedLight;
  ThemePreviewColorsDto? _cachedDark;
  bool? _cachedCentered;
  BridgePlatform? _cachedPlatform;
  String? _cachedUserRoot;
  Widget? _cachedDesktop;

  double get _boxRight =>
      widget.centerCandidate ? _boxLeft : _boxRightClearance;
  double get _boxMaxWidth => _width - _boxLeft - _boxRight;
  Alignment get _boxAlignment =>
      widget.centerCandidate ? Alignment.center : Alignment.centerLeft;

  Widget _desktopContent(ThemeLooks? looks) {
    final platform = widget.controller.info.platform;
    final userRoot = widget.controller.info.userRoot;
    if (_cachedDesktop != null &&
        identical(_cachedLooks, looks) &&
        _cachedLight == widget.lightColors &&
        _cachedDark == widget.darkColors &&
        _cachedCentered == widget.centerCandidate &&
        _cachedPlatform == platform &&
        _cachedUserRoot == userRoot) {
      return _cachedDesktop!;
    }
    _cachedLooks = looks;
    _cachedLight = widget.lightColors;
    _cachedDark = widget.darkColors;
    _cachedCentered = widget.centerCandidate;
    _cachedPlatform = platform;
    _cachedUserRoot = userRoot;
    return _cachedDesktop = ExcludeSemantics(
      child: Column(
        key: const ValueKey('theme-thumb-candidate'),
        children: [
          _candidateHalf(looks?.light, widget.lightColors, dark: false),
          _candidateHalf(looks?.dark, widget.darkColors, dark: true),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final mobile = widget.controller.isMobile;
    final looks = widget.looks;
    return RepaintBoundary(
      child: AspectRatio(
        aspectRatio: ThemeThumbnail.ratio,
        child: FittedBox(
          child: SizedBox(
            width: _width,
            height: _height,
            child: mobile
                ? Row(
                    key: const ValueKey('theme-thumb-keyboard'),
                    children: [
                      _keyboardHalf(
                        context,
                        looks?.light,
                        widget.lightColors,
                        dark: false,
                      ),
                      _keyboardHalf(
                        context,
                        looks?.dark,
                        widget.darkColors,
                        dark: true,
                      ),
                    ],
                  )
                : _desktopContent(looks),
          ),
        ),
      ),
    );
  }

  Widget _candidateHalf(
    Map<String, dynamic>? look,
    ThemePreviewColorsDto colors, {
    required bool dark,
  }) {
    final palette = AppPalette.resolve(
      dark ? Brightness.dark : Brightness.light,
      glass: false,
    );
    return SizedBox(
      width: _width,
      height: _halfHeight,
      child: ClipRect(
        child: Stack(
          fit: StackFit.expand,
          children: [
            ColoredBox(color: palette.stageFill),
            CustomPaint(painter: StageDots(palette.dots)),
            Padding(
              padding: EdgeInsets.fromLTRB(
                _boxLeft,
                _boxVerticalInset,
                _boxRight,
                _boxVerticalInset,
              ),
              child: Align(
                alignment: _boxAlignment,
                child: look == null
                    ? CustomPaint(
                        key: const ValueKey('theme-thumb-candidate-summary'),
                        size: const Size(106, 28),
                        painter: _CandidateSummaryPainter(colors),
                      )
                    : _scaledCandidateBox(look),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _scaledCandidateBox(Map<String, dynamic> look) {
    final fontSize =
        ((look['font'] as Map?)?['size'] as num?)?.toDouble() ?? 16.0;
    final targetScale = (_targetTextHeight / fontSize.clamp(10.0, 36.0)).clamp(
      0.25,
      1.0,
    );
    final alignment = _boxAlignment;
    final maxWidth = _boxMaxWidth;
    return SizedBox(
      width: maxWidth,
      height: _boxMaxHeight,
      child: FittedBox(
        fit: BoxFit.contain,
        alignment: alignment,
        child: SizedBox(
          width: maxWidth / targetScale,
          height: _boxMaxHeight / targetScale,
          child: Align(
            alignment: alignment,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: alignment,
              child: CandidatePanelPreview(
                theme: look,
                userRoot: widget.controller.info.userRoot,
                fontCatalog: SystemFontCatalog.forController(widget.controller),
                orientation: PanelOrientationDto.horizontal,
                showPreedit: false,
                showNavigation: false,
                candidateCount: 3,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _keyboardHalf(
    BuildContext context,
    Map<String, dynamic>? look,
    ThemePreviewColorsDto colors, {
    required bool dark,
  }) {
    final keyboard = ((look?['mobile'] as Map?)?['keyboard'] as Map?)
        ?.cast<String, dynamic>();
    final ground = keyboard == null ? null : _rgba(keyboard['background']);
    final base = dark ? const Color(0xFF14161A) : const Color(0xFFFFFFFF);
    return Expanded(
      child: ClipRect(
        child: Stack(
          fit: StackFit.expand,
          children: [
            ColoredBox(color: base),
            if (ground != null)
              ?themePreviewImage(
                widget.controller.info.userRoot,
                keyboard!['backgroundImage'],
                ground,
              ),
            CustomPaint(
              painter: _HalfPainter(
                look,
                colors,
                DefaultTextStyle.of(context).style.fontFamily,
                keyboard == null
                    ? null
                    : keyboardTexturePainter(context, keyboard),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _CandidateSummaryPainter extends CustomPainter {
  const _CandidateSummaryPainter(this.colors);
  final ThemePreviewColorsDto colors;

  @override
  void paint(Canvas canvas, Size size) {
    final bg = _hex(colors.background);
    final fg = _hex(colors.foreground);
    final accent = _hex(colors.accent);
    final outer = RRect.fromRectAndRadius(
      Offset.zero & size,
      const Radius.circular(7),
    );
    canvas.drawRRect(outer, Paint()..color = bg);
    canvas.drawRRect(
      outer.deflate(0.5),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..color = fg.withValues(alpha: 0.16),
    );
    const pad = 4.0;
    const gap = 4.0;
    final itemW = (size.width - pad * 2 - gap * 2) / 3;
    final itemH = size.height - pad * 2;
    for (var i = 0; i < 3; i++) {
      final left = pad + i * (itemW + gap);
      final rect = Rect.fromLTWH(left, pad, itemW, itemH);
      if (i == 0) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(rect, const Radius.circular(4.5)),
          Paint()..color = accent.withValues(alpha: 0.24),
        );
      }
      final barColor = (i == 0 ? accent : fg).withValues(alpha: i == 0 ? 0.9 : 0.55);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromCenter(
            center: rect.center,
            width: itemW * 0.62,
            height: 6,
          ),
          const Radius.circular(3),
        ),
        Paint()..color = barColor,
      );
    }
  }

  @override
  bool shouldRepaint(_CandidateSummaryPainter old) => colors != old.colors;
}

Color _rgba(Object? value) => switch (value) {
  {
    'alpha': final int alpha,
    'red': final int red,
    'green': final int green,
    'blue': final int blue,
  } =>
    Color.fromARGB(alpha, red, green, blue),
  _ => const Color(0x00000000),
};

/// #RRGGBB or #RRGGBBAA, as in the summary of a theme.
Color _hex(String text) {
  final hex = text.startsWith('#') ? text.substring(1) : text;
  final value = int.tryParse(hex, radix: 16) ?? 0;
  return hex.length <= 6
      ? Color(0xFF000000 | value)
      : Color(((value & 0xff) << 24) | (value >> 8));
}

class _HalfPainter extends CustomPainter {
  const _HalfPainter(this.look, this.colors, this.appFont, this.texture);

  /// Null until the theme is resolved, or when that failed.
  final Map<String, dynamic>? look;
  final ThemePreviewColorsDto colors;

  /// For themes without a font of their own.
  final String? appFont;
  final CustomPainter? texture;

  @override
  void paint(Canvas canvas, Size size) {
    final look = this.look;
    if (look == null) {
      _paintSummary(canvas, size);
    } else {
      _paintLook(canvas, size, look);
    }
  }

  void _paintLook(Canvas canvas, Size size, Map<String, dynamic> look) {
    final mobile = look['mobile'] as Map<String, dynamic>;
    final keyboard = mobile['keyboard'] as Map<String, dynamic>;
    final bar = mobile['candidateBar'] as Map<String, dynamic>;
    final family =
        (look['font'] as Map?)?['effectiveFamily'] as String? ?? appFont;
    final area = Offset.zero & size;
    if (keyboard['backgroundImage'] == null) {
      canvas.drawRect(area, _paint(area, keyboard));
    }
    texture?.paint(canvas, size);

    final top = Rect.fromLTWH(0, 0, size.width, 25);
    canvas.drawRect(top, Paint()..color = _rgba(bar['background']));
    final radius = _number(bar, 'cornerRadius') * .6;
    final chosen = RRect.fromRectAndRadius(
      const Rect.fromLTWH(5, 4, 27, 17),
      Radius.circular(math.min(radius, 8.5)),
    );
    canvas.drawRRect(
      chosen,
      _paint(chosen.outerRect, bar, 'selectedBackground'),
    );
    final border = _number(bar, 'selectedBorderWidth') * .8;
    if (border > 0) {
      canvas.drawRRect(
        chosen,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = border
          ..color = _rgba(bar['selectedBorderColor']),
      );
    }
    if (bar['selectedIndicatorColor'] case final Object mark) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          const Rect.fromLTWH(6.5, 9, 1.8, 8),
          const Radius.circular(1),
        ),
        Paint()..color = _rgba(mark),
      );
    }
    _text(
      canvas,
      '键',
      chosen.center,
      11,
      _rgba(bar['selectedForeground']),
      FontWeight.w600,
      family,
    );
    _text(
      canvas,
      '道',
      const Offset(47, 13),
      11,
      _rgba(bar['foreground']),
      FontWeight.w500,
      family,
    );

    final types = keyboard['keyTypes'] as Map<String, dynamic>;
    final rows = keyboard['keyRows'], ids = keyboard['keyIds'];
    // The same order as in the keyboard: later styles win.
    Map<String, dynamic> style(
      String type, {
      String? action,
      int? row,
      String? id,
    }) => {
      ...keyboard['key'] as Map<String, dynamic>,
      ...types[type] as Map<String, dynamic>,
      if (row != null && rows is Map && rows['$row'] is Map)
        ...(rows['$row'] as Map).cast<String, dynamic>(),
      if (action != null) ...types[action] as Map<String, dynamic>,
      if (id != null && ids is Map && ids[id] is Map)
        ...(ids[id] as Map).cast<String, dynamic>(),
    };
    const gap = 4.0;
    final rowHeight = (size.height - 25 - 3 * gap) / 3;
    for (final (row, letters) in const ['qwer', 'asdf'].indexed) {
      for (final (column, letter) in letters.split('').indexed) {
        final rect = Rect.fromLTWH(
          4.5 + column * 18.2,
          25 + row * (rowHeight + gap),
          16.2,
          rowHeight,
        );
        final key = style('character', row: row, id: letter);
        _key(canvas, rect, key);
        _text(
          canvas,
          letter,
          rect.center,
          9.5,
          _rgba(key['foreground']),
          _weight(key['fontWeight']),
          family,
        );
      }
    }
    final foot = 25 + 2 * (rowHeight + gap);
    _key(
      canvas,
      Rect.fromLTWH(4.5, foot, 16.2, rowHeight),
      style('function', id: 'numbers'),
    );
    _key(
      canvas,
      Rect.fromLTWH(22.7, foot, 34.4, rowHeight),
      style('function', action: 'space', id: 'space'),
    );
    final enter = Rect.fromLTWH(59.1, foot, 16.4, rowHeight);
    final key = style('function', action: 'enter', id: 'enter');
    _key(canvas, enter, key);
    _icon(canvas, AppIcons.cornerDownLeft, enter, _rgba(key['foreground']));
  }

  void _key(Canvas canvas, Rect rect, Map<String, dynamic> style) {
    final shape = RRect.fromRectAndRadius(
      rect,
      Radius.circular(
        math.min(_number(style, 'cornerRadius') / 2, rect.height / 2),
      ),
    );
    void shadow(Object? color, double dx, double dy, double blur) {
      final shade = _rgba(color);
      if (shade.a == 0 || dx == 0 && dy == 0 && blur == 0) return;
      canvas.drawRRect(
        shape.shift(Offset(dx / 2, dy / 2)),
        Paint()
          ..color = shade
          ..maskFilter = blur == 0
              ? null
              : MaskFilter.blur(
                  BlurStyle.normal,
                  Shadow.convertRadiusToSigma(blur / 2),
                ),
      );
    }

    shadow(
      style['highlightColor'],
      _number(style, 'highlightOffsetX'),
      _number(style, 'highlightOffsetY'),
      _number(style, 'highlightBlur'),
    );
    shadow(
      style['shadowColor'],
      _number(style, 'shadowOffsetX'),
      math.max(0, _number(style, 'shadowOffsetY')),
      _number(style, 'shadowBlur'),
    );
    canvas.drawRRect(shape, _paint(rect, style));
    final border = _number(style, 'borderWidth') * .6;
    if (border > 0) {
      canvas.drawRRect(
        shape.deflate(border / 2),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = border
          ..color = _rgba(style['borderColor']),
      );
    }
  }

  /// Only the three colours of the summary: a board without keys of its own.
  void _paintSummary(Canvas canvas, Size size) {
    final ink = _hex(colors.foreground);
    canvas.drawRect(
      Offset.zero & size,
      Paint()..color = _hex(colors.background),
    );
    void box(Rect rect, Color color) => canvas.drawRRect(
      RRect.fromRectAndRadius(rect, const Radius.circular(4)),
      Paint()..color = color,
    );
    box(const Rect.fromLTWH(5, 4, 27, 17), _hex(colors.accent));
    final key = ink.withValues(alpha: .1);
    const gap = 4.0;
    final rowHeight = (size.height - 25 - 3 * gap) / 3;
    for (var row = 0; row < 2; row++) {
      for (var column = 0; column < 4; column++) {
        box(
          Rect.fromLTWH(
            4.5 + column * 18.2,
            25 + row * (rowHeight + gap),
            16.2,
            rowHeight,
          ),
          key,
        );
      }
    }
    final foot = 25 + 2 * (rowHeight + gap);
    box(Rect.fromLTWH(4.5, foot, 16.2, rowHeight), key);
    box(Rect.fromLTWH(22.7, foot, 34.4, rowHeight), key);
    box(Rect.fromLTWH(59.1, foot, 16.4, rowHeight), _hex(colors.accent));
  }

  static double _number(Map<String, dynamic> style, String name) =>
      (style[name] as num?)?.toDouble() ?? 0;

  static Paint _paint(
    Rect rect,
    Map<String, dynamic> section, [
    String field = 'background',
  ]) {
    final gradient = themePreviewGradient(section, field);
    // The alpha of the color would dim the gradient.
    return Paint()
      ..color = gradient == null
          ? _rgba(section[field])
          : const Color(0xFF000000)
      ..shader = gradient?.createShader(rect);
  }

  static FontWeight _weight(Object? name) => switch (name) {
    'ultralight' || 'thin' || 'light' => FontWeight.w300,
    'medium' => FontWeight.w500,
    'semibold' => FontWeight.w600,
    'bold' || 'heavy' || 'black' => FontWeight.w700,
    _ => FontWeight.w400,
  };

  static void _text(
    Canvas canvas,
    String text,
    Offset center,
    double size,
    Color color,
    FontWeight weight,
    String? family,
  ) => _draw(
    canvas,
    TextSpan(
      text: text,
      style: TextStyle(
        fontFamily: family,
        fontFamilyFallback: const ['PingFang SC', 'Microsoft YaHei UI'],
        fontSize: size,
        height: 1,
        color: color,
        fontWeight: weight,
      ),
    ),
    center,
  );

  static void _icon(Canvas canvas, IconData icon, Rect rect, Color color) =>
      _draw(
        canvas,
        TextSpan(
          text: String.fromCharCode(icon.codePoint),
          style: TextStyle(
            fontFamily: icon.fontFamily,
            package: icon.fontPackage,
            fontSize: 10,
            height: 1,
            color: color,
          ),
        ),
        rect.center,
      );

  static void _draw(Canvas canvas, TextSpan span, Offset center) {
    final text = TextPainter(text: span, textDirection: TextDirection.ltr)
      ..layout();
    text.paint(canvas, center - Offset(text.width, text.height) / 2);
    text.dispose();
  }

  @override
  bool shouldRepaint(_HalfPainter old) =>
      !identical(look, old.look) || colors != old.colors;
}
