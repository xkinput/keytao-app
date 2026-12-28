import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';

import '../rust/api/types.dart';
import 'app_icons.dart';
import 'features/skin/theme_background_preview.dart';
import 'keyboard_texture.dart';
import 'theme.dart';

part 'press_fx_preview.dart';

Border? themePreviewBorder(bool highlighted) =>
    highlighted ? Border.all(color: const Color(0xFFE02020), width: 0.5) : null;

Widget themePreviewOutline(Widget child, bool highlighted) => DecoratedBox(
  position: DecorationPosition.foreground,
  decoration: BoxDecoration(border: themePreviewBorder(highlighted)),
  child: child,
);

CustomPainter? themePreviewCandidateIndicator(Object? color, double paddingX) {
  if (color is! Map<String, dynamic> || color['alpha'] == 0 || paddingX <= 0) {
    return null;
  }
  return _CandidateIndicatorPainter(
    Color.fromARGB(
      color['alpha'] as int,
      color['red'] as int,
      color['green'] as int,
      color['blue'] as int,
    ),
    paddingX,
  );
}

Color themePreviewColor(Map<String, dynamic> value) => Color.fromARGB(
  value['alpha'] as int,
  value['red'] as int,
  value['green'] as int,
  value['blue'] as int,
);

/// The gradient that a part of a theme has beside its solid [field]. Draw it
/// instead of the color, whose alpha would dim it.
Gradient? themePreviewGradient(
  Map<String, dynamic> section, [
  String field = 'background',
]) {
  final stops = section['${field}Gradient'];
  if (stops is! List || stops.length < 2) return null;
  final angle = (section['${field}GradientAngle'] as num?) ?? 180;
  return _AngleGradient(angle.toDouble(), [
    for (final stop in stops) themePreviewColor(stop as Map<String, dynamic>),
  ]);
}

/// The angles of CSS: 180 runs down, 90 to the right. The length follows the
/// box, so it is known only when the box is painted.
class _AngleGradient extends LinearGradient {
  const _AngleGradient(this.angle, List<Color> colors) : super(colors: colors);

  final double angle;

  @override
  Shader createShader(Rect rect, {TextDirection? textDirection}) {
    final turn = angle * math.pi / 180;
    final way = Offset(math.sin(turn), -math.cos(turn));
    final reach =
        way * ((rect.width * way.dx).abs() + (rect.height * way.dy).abs()) / 2;
    return ui.Gradient.linear(
      rect.center - reach,
      rect.center + reach,
      colors,
      [for (var i = 0; i < colors.length; i++) i / (colors.length - 1)],
    );
  }

  @override
  bool operator ==(Object other) =>
      other is _AngleGradient && angle == other.angle && super == other;

  @override
  int get hashCode => Object.hash(super.hashCode, angle);
}

/// `shadowLayers` of a theme, or the one or two layers of a `shadowStyle`.
List<BoxShadow> themePreviewShadows(Object? value) => [
  for (final layer
      in value is List ? value : [value, (value as Map?)?['contact']])
    if (layer is Map<String, dynamic>)
      BoxShadow(
        color: themePreviewColor(layer['color'] as Map<String, dynamic>),
        blurRadius: (layer['blurRadius'] as num).toDouble(),
        offset: Offset(0, (layer['offsetY'] as num).toDouble()),
      ),
];

class _CandidateIndicatorPainter extends CustomPainter {
  const _CandidateIndicatorPainter(this.color, this.paddingX);

  final Color color;
  final double paddingX;

  @override
  void paint(Canvas canvas, Size size) {
    final width = math.min(3.0, math.min(paddingX, size.width / 2) / 3);
    final height = math.min(20.0, size.height * 0.55);
    final mark = Rect.fromLTWH(
      width,
      (size.height - height) / 2,
      width,
      height,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(mark, Radius.circular(width / 2)),
      Paint()..color = color,
    );
  }

  @override
  bool shouldRepaint(_CandidateIndicatorPainter oldDelegate) =>
      color != oldDelegate.color || paddingX != oldDelegate.paddingX;
}

class _SelectedKeyRingPainter extends CustomPainter {
  const _SelectedKeyRingPainter({required this.color, required this.radius});

  final Color color;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    const offset = 2.0;
    const width = 2.0;
    final inflate = offset + width / 2;
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        (Offset.zero & size).inflate(inflate),
        Radius.circular(radius + inflate),
      ),
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = width,
    );
  }

  @override
  bool shouldRepaint(_SelectedKeyRingPainter oldDelegate) =>
      color != oldDelegate.color || radius != oldDelegate.radius;
}

class _KeySurfaceDecoration extends BoxDecoration {
  _KeySurfaceDecoration({
    super.color,
    super.border,
    required BorderRadius super.borderRadius,
    super.gradient,
    ({List<BoxShadow> layers, bool legacy})? shadows,
    this.ripple,
  }) : _legacyShadows = shadows?.legacy ?? true,
       super(
         boxShadow: shadows == null || shadows.layers.isEmpty
             ? null
             : shadows.layers,
       );

  final bool _legacyShadows;
  final _PressRipple? ripple;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _KeySurfaceDecoration &&
          super == other &&
          _legacyShadows == other._legacyShadows &&
          ripple == other.ripple;

  @override
  int get hashCode => Object.hash(super.hashCode, _legacyShadows, ripple);

  @override
  BoxPainter createBoxPainter([VoidCallback? onChanged]) {
    final layers = boxShadow;
    final glow = !_legacyShadows && layers != null && layers.isNotEmpty;
    final effect = ripple;
    if (!glow && effect == null) return super.createBoxPainter(onChanged);
    final radius = borderRadius as BorderRadius;
    final surface = copyWith(
      border: effect == null ? border : const Border(),
      boxShadow: glow ? const [] : layers,
    ).createBoxPainter(onChanged);
    final fill = glow ? _KeyGlowPainter(radius, layers, surface) : surface;
    return effect == null
        ? fill
        : _PressRipplePainter(fill, radius, border, effect);
  }
}

class _KeyGlowPainter extends BoxPainter {
  _KeyGlowPainter(this.radius, this.layers, this.surface);

  final BorderRadius radius;
  final List<BoxShadow> layers;
  final BoxPainter surface;

  @override
  void paint(Canvas canvas, Offset offset, ImageConfiguration configuration) {
    final rect = offset & configuration.size!;
    final body = radius.toRRect(rect);
    for (final shadow in layers) {
      final shifted = body.shift(shadow.offset);
      final glowBounds = rect.expandToInclude(shifted.outerRect);
      final clip = Path()
        ..fillType = PathFillType.evenOdd
        ..addRect(glowBounds.inflate(3 * shadow.blurSigma + 1))
        ..addRRect(body);
      // The key fill may be translucent, so exclude the unshifted body.
      canvas.save();
      canvas.clipPath(clip);
      canvas.drawRRect(shifted, shadow.toPaint());
      canvas.restore();
    }
    surface.paint(canvas, offset, configuration);
  }

  @override
  void dispose() {
    surface.dispose();
    super.dispose();
  }
}

/// Row geometry for a non-scrolling mobile keyboard layer (Contract A).
@immutable
class MobileKeyboardRowMetrics {
  const MobileKeyboardRowMetrics({
    required this.rowHeight,
    required this.verticalGap,
    required this.barInset,
    required this.rowStart,
  });

  final double rowHeight;
  final double verticalGap;
  final double barInset;
  final double rowStart;

  double barItemHeight(double barHeight) =>
      math.max(0.0, barHeight - 2 * barInset);
}

/// Computes row height, vertical gap, bar inset and first-row offset.
MobileKeyboardRowMetrics computeMobileKeyboardRowMetrics({
  required double keyboardHeight,
  required double barHeight,
  required int rows,
  required double configuredGap,
  required double minKeyHeight,
}) {
  final safeRows = math.max(1, rows);
  final safeGap = math.max(0.0, configuredGap);
  double barInsetFor(double gap) {
    final maxInset = math.max(0.0, (barHeight - 30.0) / 2.0);
    final minInset = math.min(4.0, maxInset);
    return gap.clamp(minInset, maxInset);
  }

  var gap = safeGap;
  var inset = barInsetFor(gap);
  var start = math.max(0.0, gap - inset);
  var rowHeight = (keyboardHeight - start - safeRows * gap) / safeRows;
  if (rowHeight < minKeyHeight) {
    final lower = math.min(2.0, safeGap);
    gap = ((keyboardHeight - safeRows * minKeyHeight) / safeRows).clamp(
      lower,
      safeGap,
    );
    inset = barInsetFor(gap);
    start = math.max(0.0, gap - inset);
    rowHeight = (keyboardHeight - start - safeRows * gap) / safeRows;
  }
  return MobileKeyboardRowMetrics(
    rowHeight: math.max(0.0, rowHeight),
    verticalGap: gap,
    barInset: inset,
    rowStart: start,
  );
}

class MobileKeyboardPreview extends StatelessWidget {
  const MobileKeyboardPreview({
    super.key,
    required this.theme,
    this.userRoot,
    required this.schemeName,
    this.logo,
    this.candidates = const [],
    this.showCandidates = false,
    this.editorPreview = false,
    this.showToolbar = true,
    this.fullHeight = false,
    this.layoutOverride,
    this.layoutJsonOverride,
    this.toolbarButtonsOverride,
    this.layerName = 'letters',
    this.asciiMode = false,
    this.shifted = false,
    this.spaceVoiceAvailable = false,
    this.selectedKey,
    this.selectedKeyColor,
    this.onKeyTap,
    this.mnemonicHintsOverride,
    this.fontFamily,
    this.highlightPath,
    this.keyboardSettings,
    this.onEditField,
    this.pressFxDemoNonce = 0,
    this.focusedPreviewKey,
    this.onFocusPreviewKey,
    this.pressedKey,
  });

  final Map<String, dynamic> theme;
  final String? userRoot;
  final String schemeName;
  final Widget? logo;
  final List<({String text, String comment})> candidates;
  final bool showCandidates;
  final bool editorPreview;
  final bool showToolbar;
  final bool fullHeight;
  final Map<String, dynamic>? layoutOverride;
  final String? layoutJsonOverride;
  final List<Map<String, dynamic>>? toolbarButtonsOverride;
  final String layerName;
  final bool asciiMode;
  final bool shifted;
  final bool spaceVoiceAvailable;
  final (int, int)? selectedKey;
  final Color? selectedKeyColor;
  final void Function(int row, int col)? onKeyTap;
  final bool? mnemonicHintsOverride;
  final String? fontFamily;
  final String? highlightPath;
  final AndroidImeInputSettingsDto? keyboardSettings;
  final ValueChanged<String>? onEditField;
  final int pressFxDemoNonce;
  final (int, int)? focusedPreviewKey;
  final void Function(int row, int col)? onFocusPreviewKey;

  /// The value of a letter key that is shown pressed, with its bubble.
  final String? pressedKey;

  static const _editHintGlyphs = {'☑', '✂', '❐', '▣'};

  static const _letterRows = [
    ('qwertyuiop', '1234567890'),
    ('asdfghjkl', r'☑#$%&*()_'),
    ('zxcvbnm', "-✂❐▣\"'="),
  ];
  static const _candidates = [
    (text: '这', comment: 'zhè'),
    (text: '之', comment: 'zhī'),
    (text: '支', comment: 'zhī'),
    (text: '只能', comment: 'zhǐ néng'),
  ];
  static const _adaptiveHeightLayouts = {
    'keytao.qwerty26',
    'keytao.keytao26',
    'keytao.keytao30',
    'keytao.keydo30',
    'keytao.pinyin9',
    'keytao.lssp_3x5',
    'keytao.lssp_4x4',
  };
  static final _cjk = RegExp(r'[\u3400-\u9fff]');
  static final _layoutCache = Expando<Map<String, dynamic>>();
  static final _overrideLayoutCache = <String, Map<String, dynamic>>{};

  static final _bundledRows = <List<_PreviewKey>>[
    for (final (index, (labels, hints)) in _letterRows.indexed)
      [
        if (index == 2) const _PreviewKey('⇧', action: 'shift', weight: 1.3),
        for (final (index, label) in labels.split('').indexed)
          _PreviewKey(label, hint: hints[index]),
        if (index == 2)
          const _PreviewKey('⌫', action: 'backspace', weight: 1.3),
      ],
    const [
      _PreviewKey('123', action: 'keyboardMode', weight: 1.15),
      _PreviewKey('，', asciiLabel: ',', hint: '!'),
      _PreviewKey('空格', action: 'space', weight: 4.2),
      _PreviewKey('。', asciiLabel: '.', hint: '?'),
      _PreviewKey('换行', asciiLabel: 'Return', action: 'enter', weight: 1.3),
    ],
  ];

  Map<String, dynamic>? _layout() {
    if (layoutOverride != null) return layoutOverride;
    final override = layoutJsonOverride;
    if (override != null && override.isNotEmpty) {
      if (_overrideLayoutCache.length > 32) {
        _overrideLayoutCache.clear();
      }
      return _overrideLayoutCache[override] ??=
          jsonDecode(override) as Map<String, dynamic>;
    }
    final settings = keyboardSettings;
    final json = settings?.keyboardLayoutJson;
    if (json == null || json.isEmpty) return null;
    return _layoutCache[settings!] ??= jsonDecode(json) as Map<String, dynamic>;
  }

  List<dynamic>? _rawLayerRows(Map<String, dynamic>? layout) {
    if (layout == null) return null;
    return switch (layerName) {
      'letters' => layout['rows'] as List<dynamic>?,
      'numbers' => layout['numberRows'] as List<dynamic>?,
      'symbols' => layout['symbolRows'] as List<dynamic>?,
      _ =>
        (layout['layers'] as Map<String, dynamic>?)?[layerName]
            as List<dynamic>?,
    };
  }

  Color? _parseHexColor(String? value) {
    if (value == null) return null;
    final hex = value.trim().replaceFirst('#', '');
    if (hex.length != 6 && hex.length != 8) return null;
    final parsed = int.tryParse(hex, radix: 16);
    if (parsed == null) return null;
    if (hex.length == 8) {
      final r = (parsed >> 24) & 0xFF;
      final g = (parsed >> 16) & 0xFF;
      final b = (parsed >> 8) & 0xFF;
      final a = parsed & 0xFF;
      return Color.fromARGB(a, r, g, b);
    }
    return Color(0xFF000000 | parsed);
  }

  double _metric(Map<String, dynamic> section, String name) =>
      (section[name] as num).toDouble();

  Color _color(Map<String, dynamic> section, String key) =>
      _rgbaColor(section[key] as Map<String, dynamic>);

  Color _rgbaColor(Map<String, dynamic> value) => themePreviewColor(value);

  ({List<BoxShadow> layers, bool legacy}) _keyShadows(
    Map<String, dynamic> style, {
    bool pressed = false,
    double sinkAmount = 0.0,
    BoxShadow? extra,
  }) {
    final color = _color(
      style,
      pressed && style['pressedShadowColor'] != null
          ? 'pressedShadowColor'
          : 'shadowColor',
    );
    double number(String name) => (style[name] as num?)?.toDouble() ?? 0.0;
    final dx = number('shadowOffsetX');
    final offset = math.max(0.0, _metric(style, 'shadowOffsetY'));
    final blur = number('shadowBlur');
    final hardSink = sinkAmount > 0 && blur == 0 && offset > 0;
    final effectiveDx = hardSink ? dx * (1 - sinkAmount) : dx;
    final effectiveOffset = hardSink ? offset * (1 - sinkAmount) : offset;
    final hasShadow =
        (!hardSink || sinkAmount < 0.999) &&
        (effectiveDx != 0 || effectiveOffset != 0 || blur != 0) &&
        color.a != 0;
    final highlightValue = style['highlightColor'] as Map<String, dynamic>?;
    final highlightColor = highlightValue == null
        ? null
        : _rgbaColor(highlightValue);
    final highlightOffset = Offset(
      number('highlightOffsetX'),
      number('highlightOffsetY'),
    );
    final highlightBlur = number('highlightBlur');
    // The highlight sits on the raised key only (D2).
    final highlight =
        !pressed &&
            highlightColor != null &&
            highlightColor.a != 0 &&
            (highlightOffset != Offset.zero || highlightBlur != 0)
        ? BoxShadow(
            color: highlightColor,
            offset: highlightOffset,
            blurRadius: highlightBlur,
          )
        : null;
    return (
      layers: [
        ?highlight,
        if (hasShadow)
          BoxShadow(
            color: color,
            offset: Offset(effectiveDx, effectiveOffset),
            blurRadius: blur,
          ),
        ?extra,
      ],
      legacy:
          extra == null &&
          highlight == null &&
          (!hasShadow || blur == 0 && effectiveDx == 0),
    );
  }

  FontWeight _weight(dynamic value) => switch (value) {
    'ultralight' => FontWeight.w100,
    'thin' => FontWeight.w200,
    'light' => FontWeight.w300,
    'medium' => FontWeight.w500,
    'semibold' => FontWeight.w600,
    'bold' => FontWeight.w700,
    'heavy' => FontWeight.w800,
    'black' => FontWeight.w900,
    _ => FontWeight.w400,
  };

  // Inner scrollables must not share the host page's PageStorageKey slot.
  static final _noPageStorage = PageStorageBucket();

  @override
  Widget build(BuildContext context) =>
      PageStorage(bucket: _noPageStorage, child: _build(context));

  Widget _build(BuildContext context) {
    final mobile = theme['mobile'] as Map<String, dynamic>;
    final keyboard = mobile['keyboard'] as Map<String, dynamic>;
    final candidateBar = mobile['candidateBar'] as Map<String, dynamic>;
    final toolbar = keyboard['toolbar'] as Map<String, dynamic>;
    final types = keyboard['keyTypes'] as Map<String, dynamic>;
    final classes = keyboard['keyClasses'] as Map<String, dynamic>;
    final states = keyboard['keyStates'] as Map<String, dynamic>;
    final keyRows = keyboard['keyRows'];
    final keyIds = keyboard['keyIds'];
    final baseKey = keyboard['key'] as Map<String, dynamic>;
    final glassHighlight = candidateBar['material'] == 'liquid'
        ? const LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Color(0x4DFFFFFF), Color(0x00FFFFFF), Color(0x18000000)],
            stops: [0, 0.52, 1],
          )
        : null;
    final layout = _layout();
    final platform = Theme.of(context).platform;
    final ios = platform == TargetPlatform.iOS;
    final android = platform == TargetPlatform.android;
    final mobilePreview = ios || android;
    final screen = MediaQuery.sizeOf(context);
    final width = mobilePreview && screen.width > 0 ? screen.width : 390.0;
    final wide = screen.shortestSide >= 600 && screen.width >= 600;
    final compactLandscape =
        mobilePreview && screen.width > screen.height && !wide;
    final isDarkTheme =
        (theme['ui'] as Map<String, dynamic>?)?['effectiveColorScheme'] ==
        'dark';
    final rawKeyGroups =
        (layout?['keyGroups'] as Map<String, dynamic>?) ?? const {};
    final layoutHasMnemonics =
        layout?['hasMnemonics'] == true ||
        (layout?['rows'] as List<dynamic>?)?.any(
              (r) =>
                  r is List &&
                  r.any(
                    (k) =>
                        k is Map &&
                        k['mnemonic'] is Map &&
                        ((k['mnemonic']['top'] as String?)?.isNotEmpty ==
                                true ||
                            (k['mnemonic']['bottomLines'] as List?)
                                    ?.isNotEmpty ==
                                true),
                  ),
            ) ==
            true;
    final showMnemonics =
        !asciiMode &&
        layoutHasMnemonics &&
        (mnemonicHintsOverride ??
            keyboardSettings?.mnemonicHintsEnabled ??
            false);
    final numberRowMode = (layout?['numberRow'] as String?) ?? 'auto';
    String hintPosition(Object? value, String fallback) =>
        const {'left', 'center', 'right'}.contains(value)
        ? value as String
        : fallback;
    final hintAlign = hintPosition(layout?['hintAlign'], 'left');
    final bottomHintAlign = hintPosition(layout?['bottomHintAlign'], 'right');
    final nativeRows = _rawLayerRows(layout);
    final letterRows = nativeRows == null || nativeRows.isEmpty
        ? _bundledRows
        : [
            for (final row in nativeRows.cast<List<dynamic>>())
              row
                  .cast<Map<String, dynamic>>()
                  .map(_PreviewKey.fromJson)
                  .toList(),
          ];
    final numberRowEnabled =
        numberRowMode == 'auto' && keyboardSettings?.numberRowEnabled == true;
    final includeNumberRow =
        showToolbar && layerName == 'letters' && numberRowEnabled;
    final rowOffset = includeNumberRow ? 1 : 0;
    final rows = [
      if (includeNumberRow)
        [
          for (var index = 0; index < 10; index++)
            _PreviewKey('1234567890'[index], hint: r'!@#$%^&*()'[index]),
        ],
      ...letterRows,
    ];
    final layoutHeight = (layout?['height'] as num?)?.toDouble() ?? 238.0;
    final hasLayoutOverride =
        layoutOverride != null || layoutJsonOverride?.isNotEmpty == true;
    final heightScale = (keyboardSettings?.keyboardHeightScale ?? 100) / 100;
    var baseHeight = hasLayoutOverride
        ? layoutHeight
        : keyboardSettings?.keyboardHeightDp.toDouble() ?? layoutHeight;
    var configuredBarHeight =
        (hasLayoutOverride
            ? null
            : keyboardSettings?.candidateBarHeightDp.toDouble()) ??
        (layout?['candidateBarHeight'] as num?)?.toDouble() ??
        50.0;
    var gapFloor = (layout?['verticalGap'] as num?)?.toDouble() ?? 6.0;
    final baseRowCount =
        (layout?['rows'] as List?)?.length ?? _bundledRows.length;
    final asciiRowCount =
        (layout?['asciiRows'] as List?)?.length ?? baseRowCount;
    final numberFactor = numberRowEnabled && baseRowCount > 0
        ? (baseRowCount + 1) / baseRowCount
        : 1.0;
    final layoutId = layout == null ? 'keytao.qwerty26' : layout['id'];
    final hasCustomHeight =
        baseHeight != layoutHeight.roundToDouble() && baseHeight != 238;
    // Match the docked keyboard's device sizing before fitting the preview.
    if (mobilePreview &&
        !compactLandscape &&
        screen.height > 0 &&
        !hasCustomHeight &&
        _adaptiveHeightLayouts.contains(layoutId)) {
      final total = (screen.height * 0.15 + 152).round().clamp(
        wide ? 280 : 240,
        wide ? 324 : 280,
      );
      final rowCount =
          math.max(1, math.max(baseRowCount, asciiRowCount)) +
          (numberRowEnabled ? 1 : 0);
      final minimum =
          (rowCount <= 4 ? (ios ? 44.0 : 48.0) : 36.0) * rowCount +
          ((layout?['bottomInset'] as num?)?.toDouble() ?? 0);
      final fittedHeight = math.max(total - configuredBarHeight, minimum);
      final fittedBase = fittedHeight / numberFactor;
      baseHeight = math.max(
        160.0,
        android ? fittedBase.roundToDouble() : fittedBase,
      );
      gapFloor = math.min(gapFloor, (fittedHeight - minimum) / rowCount);
    }
    var configuredHeight = baseHeight * heightScale * numberFactor;
    if (compactLandscape && screen.height > 0) {
      final total = configuredHeight + configuredBarHeight;
      final target = math.min(total, screen.height * 0.55);
      if (target < total) {
        final scaledBar = configuredBarHeight * target / total;
        configuredBarHeight = math.min(
          configuredBarHeight,
          math.max(32.0, android ? scaledBar.roundToDouble() : scaledBar),
        );
        final rowCount = math.max(
          math.max(baseRowCount + (numberRowEnabled ? 1 : 0), asciiRowCount),
          (layout?['numberRows'] as List?)?.length ?? 0,
        );
        final minimum = (ios ? 32.0 : 36.0) * rowCount;
        final fittedHeight = math.max(target - configuredBarHeight, minimum);
        final scale = fittedHeight / configuredHeight;
        gapFloor = math.min(
          gapFloor * scale,
          (fittedHeight - minimum) / rowCount,
        );
        configuredHeight = android
            ? (baseHeight * scale).roundToDouble() * heightScale * numberFactor
            : fittedHeight;
      }
    }
    final barHeight = showToolbar ? configuredBarHeight : 0.0;
    final outerInset = (layout?['outerInset'] as num?)?.toDouble() ?? 6.0;
    final rowMetrics = computeMobileKeyboardRowMetrics(
      keyboardHeight: configuredHeight,
      barHeight: configuredBarHeight,
      rows: rows.length,
      configuredGap: gapFloor,
      minKeyHeight: ios && compactLandscape ? 32.0 : 36.0,
    );
    final keyHeight = rowMetrics.rowHeight;
    final verticalGap = rowMetrics.verticalGap;
    final rowStart = rowMetrics.rowStart;
    final barItemHeight = rowMetrics.barItemHeight(configuredBarHeight);
    final height = barHeight + configuredHeight;
    final fadeStart = barHeight + rowStart + keyHeight + verticalGap;
    final showFull = mobilePreview || editorPreview || fullHeight;
    final visibleHeight = showFull
        ? height
        : math.min(height, fadeStart + keyHeight);
    double rowWeight(List<_PreviewKey> row) =>
        row.fold(0.0, (weight, key) => weight + key.spanWeight);
    final referenceRow = rows.reduce((a, b) {
      if (a.length != b.length) return a.length > b.length ? a : b;
      return rowWeight(a) >= rowWeight(b) ? a : b;
    });
    final maximumRowWidth = math.max(1.0, width - 2 * outerInset);
    final requestedGap = (layout?['horizontalGap'] as num?)?.toDouble() ?? 4.0;
    final horizontalGap = math.min(
      requestedGap,
      maximumRowWidth / math.max(1, 2 * (referenceRow.length - 1)),
    );
    final referenceUnitWidth =
        (maximumRowWidth - horizontalGap * (referenceRow.length - 1)) /
        rowWeight(referenceRow);
    final path = highlightPath ?? '';
    final stateSample = letterRows
        .expand((row) => row)
        .where(
          (key) =>
              (key.action == null ||
                  key.action == 'input' ||
                  key.action == 'rimeInput') &&
              !key.accent &&
              key.stack.isEmpty,
        )
        .firstOrNull;
    final groupOpacity =
        (keyboard['backgroundOpacity'] as num?)?.toDouble() ?? 1.0;
    const toolbarPath = 'mobile.keyboard.toolbar.';
    const candidatePath = 'mobile.candidateBar.';
    final toolbarField = path.startsWith(toolbarPath)
        ? path.substring(toolbarPath.length)
        : null;
    final candidateField = path.startsWith(candidatePath)
        ? path.substring(candidatePath.length)
        : null;
    final fxActive =
        (onEditField != null || pressFxDemoNonce > 0) &&
        candidateField != 'expandedBackground' &&
        (onEditField != null || _hasKeyboardPressFx(baseKey, types, classes));
    final fallbackFxColor = switch (theme['ui']?['accentColor']) {
      final Map<String, dynamic> c
          when const [
            'red',
            'green',
            'blue',
            'alpha',
          ].every((name) => c[name] is int) =>
        _rgbaColor(c),
      _ => _color(baseKey, 'pressedBackground'),
    };
    final surfaceShadow = _keyShadows(baseKey);
    final accentField = path.startsWith('mobile.keyboard.keyClasses.accent.');
    final sampleAccent =
        accentField && !rows.expand((row) => row).any((key) => key.accent);
    String targetForSpec(_PreviewKey spec, {bool accentSampleFlag = false}) {
      final act = asciiMode ? (spec.asciiAction ?? spec.action) : spec.action;
      final fn = const {
        'mode',
        'keyboardMode',
        'space',
        'enter',
        'backspace',
      }.contains(act);
      return switch ((spec.accent || accentSampleFlag, act)) {
        (true, _) => 'mobile.keyboard.keyClasses.accent.',
        (_, 'space') => 'mobile.keyboard.keyTypes.space.',
        (_, 'enter') => 'mobile.keyboard.keyTypes.enter.',
        (_, 'backspace') => 'mobile.keyboard.keyTypes.backspace.',
        (_, 'shift') => 'mobile.keyboard.keyTypes.shift.',
        _ when fn => 'mobile.keyboard.keyTypes.function.',
        _ => 'mobile.keyboard.key.',
      };
    }

    _PreviewKey? focusedSpec;
    String? focusedTarget;
    bool focusedIsPlain = false;
    if (focusedPreviewKey case (final fRow, final fCol)) {
      final rowIndex = fRow + rowOffset;
      if (rowIndex >= 0 &&
          rowIndex < rows.length &&
          fCol >= 0 &&
          fCol < rows[rowIndex].length) {
        final cand = rows[rowIndex][fCol];
        focusedSpec = cand;
        focusedTarget = targetForSpec(
          cand,
          accentSampleFlag: sampleAccent && cand.label == '，',
        );
        focusedIsPlain =
            (cand.action == null ||
                cand.action == 'input' ||
                cand.action == 'rimeInput') &&
            !cand.accent &&
            cand.stack.isEmpty;
      }
    }
    final activePlainSample = focusedIsPlain && focusedSpec != null
        ? focusedSpec
        : stateSample;

    Widget edit(
      Widget child,
      String field,
      String label, {
      int? focusRow,
      int? focusCol,
    }) {
      final callback = onEditField;
      if (callback == null) return child;
      return Semantics(
        button: true,
        label: label,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () {
            if (focusRow != null && focusCol != null) {
              onFocusPreviewKey?.call(focusRow, focusCol);
            }
            callback(field);
          },
          child: child,
        ),
      );
    }

    final fallback = appFontFallback(context);
    final family = fontFamily ?? theme['font']['effectiveFamily'] as String?;
    TextStyle textStyle(double size, Color color, FontWeight weight) =>
        TextStyle(
          fontFamily: family == 'serif' && !android ? 'Georgia' : family,
          fontFamilyFallback: fallback,
          fontSize: size,
          fontWeight: weight,
          height: 1,
          color: color,
        );

    Map<String, dynamic>? resolveGroup(String? groupName) {
      if (groupName == null || groupName.isEmpty) return null;
      final group = rawKeyGroups[groupName];
      if (group is! Map<String, dynamic>) return null;
      final preferred = group[isDarkTheme ? 'dark' : 'light'];
      if (preferred is Map<String, dynamic>) return preferred;
      final fallback = group[isDarkTheme ? 'light' : 'dark'];
      return fallback is Map<String, dynamic> ? fallback : null;
    }

    Widget wrapInteractiveKey(
      Widget Function(bool, [_PressFrame?]) buildKey,
      int? layerRow,
      int? layerCol, {
      bool pressFxKey = false,
      _PressFx? fx,
      String? glyph,
      bool plainTap = false,
      double pressRadius = 0,
    }) {
      if (layerRow == null || layerCol == null) {
        if (pressFxKey) {
          return _PressFxPreviewKey(
            buildChild: buildKey,
            fx: fx,
            glyph: glyph,
            plainTap: plainTap,
            pressRadius: pressRadius,
            minVisualHoldMs: onEditField != null ? 120 : 0,
          );
        }
        return buildKey(false);
      }
      final isSelected =
          selectedKey != null &&
          selectedKey!.$1 == layerRow &&
          selectedKey!.$2 == layerCol;
      Widget buildChild(bool pressed, [_PressFrame? frame]) {
        final child = buildKey(pressed, frame);
        if (!isSelected) return child;
        final highlight = selectedKeyColor ?? const Color(0xFF0A84FF);
        final ringRadius =
            pressRadius > 0 ? pressRadius : _metric(baseKey, 'cornerRadius');
        return CustomPaint(
          foregroundPainter: _SelectedKeyRingPainter(
            color: highlight,
            radius: ringRadius,
          ),
          child: child,
        );
      }

      if (pressFxKey) {
        final previewKey = _PressFxPreviewKey(
          key: ValueKey('keyboard-fx-preview-key-$layerRow-$layerCol'),
          buildChild: buildChild,
          fx: fx,
          glyph: glyph,
          plainTap: plainTap,
          pressRadius: pressRadius,
          layerRow: layerRow,
          layerCol: layerCol,
          minVisualHoldMs: onEditField != null ? 120 : 0,
        );
        if (onKeyTap != null) {
          return GestureDetector(
            key: ValueKey('keyboard-editable-key-$layerRow-$layerCol'),
            behavior: HitTestBehavior.opaque,
            onTap: () => onKeyTap!(layerRow, layerCol),
            child: previewKey,
          );
        }
        return previewKey;
      }
      final child = buildChild(false);
      if (onKeyTap != null) {
        return GestureDetector(
          key: ValueKey('keyboard-editable-key-$layerRow-$layerCol'),
          behavior: HitTestBehavior.opaque,
          onTap: () => onKeyTap!(layerRow, layerCol),
          child: child,
        );
      }
      return child;
    }

    bool isPressed(_PreviewKey spec) =>
        spec == activePlainSample &&
            path == 'mobile.keyboard.key.pressedBackground' ||
        pressedKey != null && (spec.value ?? spec.label) == pressedKey;
    final insetX = (keyboard['keyInsetX'] as num?)?.toDouble() ?? 0;
    final insetY = (keyboard['keyInsetY'] as num?)?.toDouble() ?? 0;

    String labelOf(_PreviewKey spec) {
      final label = asciiMode && spec.asciiLabel != null
          ? spec.asciiLabel!
          : spec.label;
      return shifted && RegExp(r'^[a-z]$').hasMatch(label)
          ? label.toUpperCase()
          : label;
    }

    // The same place and size as on the phone, over the bar where it has to be.
    Widget bubble(_PreviewKey spec, Rect key) {
      final style = {...baseKey, ...types['character'] as Map<String, dynamic>};
      final own = keyboard['bubble'] as Map<String, dynamic>?;
      double number(String name, double fallback) =>
          (own?[name] as num?)?.toDouble() ?? fallback;
      Color color(String name, String plain) =>
          own?[name] == null ? _color(style, plain) : _color(own!, name);
      double size(String name, double fallback) {
        final value = number(name, 0);
        return value > 0 ? value : fallback;
      }

      final w = size('width', math.max(48, key.width * 1.08));
      final h = size('height', (key.height * 1.12).clamp(48, 64));
      final borderColor = color('borderColor', 'borderColor');
      final borderWidth = own == null
          ? _metric(style, 'borderWidth')
          : borderColor.a > 0
          ? 1.0
          : 0.0;
      return Positioned(
        left: (key.center.dx - w / 2).clamp(4, math.max(4, width - w - 4)),
        top: math.max(
          (own == null ? 4 : 2) - barHeight,
          key.top - h - number('gap', -6),
        ),
        width: w,
        height: h,
        child: Container(
          key: const ValueKey('keyboard-preview-bubble'),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: color('background', 'pressedBackground'),
            gradient: own == null ? null : themePreviewGradient(own),
            borderRadius: BorderRadius.circular(
              number('cornerRadius', _metric(style, 'cornerRadius')),
            ),
            border: borderWidth > 0
                ? Border.all(color: borderColor, width: borderWidth)
                : null,
            boxShadow: own == null
                ? null
                : themePreviewShadows(own['shadowLayers']),
          ),
          child: Text(
            labelOf(spec),
            textScaler: TextScaler.noScaling,
            style: textStyle(
              number('fontSize', 28 * _metric(style, 'fontScale')),
              color('foreground', 'pressedForeground'),
              _weight(style['fontWeight']),
            ),
          ),
        ),
      );
    }

    Widget key(
      _PreviewKey spec, {
      required double width,
      double? heightOverride,
      bool accentSample = false,
      int? layerRow,
      int? layerCol,
    }) {
      final effectiveHeight = heightOverride ?? keyHeight;
      final action = asciiMode
          ? (spec.asciiAction ?? spec.action)
          : spec.action;
      final shiftedLabel = labelOf(spec);
      final function = const {
        'mode',
        'keyboardMode',
        'space',
        'enter',
        'backspace',
      }.contains(action);
      final label = switch (action) {
        'space' when schemeName.isNotEmpty => schemeName,
        'mode' =>
          asciiMode
              ? (theme['modeHint']['englishText'] as String? ?? '英')
              : (theme['modeHint']['chineseText'] as String? ??
                    (shiftedLabel.isNotEmpty ? shiftedLabel : '中')),
        _ => shiftedLabel,
      };
      final activeMnemonic = showMnemonics ? spec.mnemonic : null;
      final groupStyle = resolveGroup(activeMnemonic?.group ?? spec.group);
      final pressed = isPressed(spec);
      final selected =
          spec == activePlainSample &&
          path == 'mobile.keyboard.keyStates.selected.background';
      final shiftOn =
          action == 'shift' &&
          (shifted || path == 'mobile.keyboard.keyStates.shiftOn.background');
      final icon = switch ((action, spec.icon)) {
        ('enter', 'label') => null,
        ('enter', _)
            when const {'↵', '↩', '⏎'}.contains(label) ||
                keyboard['enterIcon'] == true &&
                    const {'换行', 'Return'}.contains(label) =>
          AppIcons.cornerDownLeft,
        ('backspace', 'label') || ('shift', 'label') => null,
        ('backspace', 'filled') => AppIcons.backspaceFilled,
        ('backspace', _) => AppIcons.backspace,
        ('shift', _) => AppIcons.arrowBigUp,
        _ => null,
      };
      final keyId = asciiMode
          ? spec.asciiValue ?? spec.value ?? spec.label
          : spec.value ?? spec.label;
      // D11: rows tint the keyIds domain only, so ，。 and arrows keep their look.
      final rowStyle =
          keyRows is Map<String, dynamic> &&
              layerRow != null &&
              layerName == 'letters' &&
              !function &&
              action != 'shift' &&
              RegExp(r'^[a-z0-9]$').hasMatch(keyId)
          ? keyRows['$layerRow']
          : null;
      final idStyle = keyIds is Map<String, dynamic> ? keyIds[keyId] : null;
      final style = {
        ...baseKey,
        ...types[function ? 'function' : 'character'] as Map<String, dynamic>,
        if (rowStyle is Map<String, dynamic>) ...rowStyle,
        if (const {'space', 'enter', 'backspace', 'shift'}.contains(action))
          ...types[action] as Map<String, dynamic>,
        if (spec.accent || accentSample)
          ...classes['accent'] as Map<String, dynamic>,
        if (idStyle is Map<String, dynamic>) ...idStyle,
        if (selected) ...states['selected'] as Map<String, dynamic>,
        if (shiftOn) ...states['shiftOn'] as Map<String, dynamic>,
      };
      final fontScale = _metric(style, 'fontScale');
      // Layout colors are separate from the resolved theme color palette.
      final groupBg = _parseHexColor(groupStyle?['background'] as String?);
      final bgColor = pressed
          ? _color(style, 'pressedBackground')
          : groupBg?.withValues(alpha: groupBg.a * groupOpacity) ??
                _color(style, 'background');
      // A raised key may show a gradient face; a pressed key stays solid (D2).
      final stops = style['backgroundGradient'];
      final keyGradient =
          !pressed &&
              groupBg == null &&
              glassHighlight == null &&
              stops is List &&
              stops.length >= 2 &&
              stops.length <= 3
          ? themePreviewGradient(style)
          : null;
      final foreground = pressed
          ? _color(style, 'pressedForeground')
          : _parseHexColor(groupStyle?['foreground'] as String?) ??
                _color(style, 'foreground');
      Widget drawIcon(double size, Color color) =>
          action == 'shift' && (spec.icon == 'filled' || shiftOn)
          ? Icon(AppIcons.arrowBigUpFilled, color: color, size: size)
          : Icon(icon, color: color, size: size);
      final groupHintColor = _parseHexColor(
        groupStyle?['hintForeground'] as String?,
      );
      final hintColor = groupHintColor ?? _color(style, 'hintForeground');
      // 1-character hints use the swipe hint style, as on the runtimes.
      final swipeHintStyle = style['swipeHintForeground'];
      final swipeHintColor =
          groupHintColor ??
          (swipeHintStyle is Map<String, dynamic>
              ? _rgbaColor(swipeHintStyle)
              : hintColor);
      String? visibleHint(String? text) =>
          text == null ||
              keyboardSettings?.keyHintVisible == false ||
              text.length == 1 && style['swipeHintVisible'] == false
          ? null
          : text;
      final hint = visibleHint(spec.slots?.topRight ?? spec.hint);
      final bottomHint = visibleHint(spec.bottomHint);
      final borderColor =
          _parseHexColor(groupStyle?['borderColor'] as String?) ??
          _color(style, 'borderColor');
      final borderWidth = groupStyle?['borderColor'] != null
          ? math.max(1.0, _metric(style, 'borderWidth'))
          : _metric(style, 'borderWidth');
      if (spec.stack.isNotEmpty) {
        final itemHeight =
            spec.stackItemHeight ??
            math.max(
              24.0,
              (effectiveHeight - 2 * borderWidth) /
                  math.min(4, spec.stack.length),
            );
        return wrapInteractiveKey(
          (touchPressed, [_]) => Container(
            key: ValueKey('keyboard-preview-key-${spec.label}'),
            width: width,
            height: effectiveHeight,
            clipBehavior: Clip.antiAlias,
            decoration: _KeySurfaceDecoration(
              color: keyGradient == null || touchPressed ? bgColor : null,
              gradient: touchPressed
                  ? glassHighlight
                  : keyGradient ?? glassHighlight,
              borderRadius: BorderRadius.circular(
                _metric(style, 'cornerRadius'),
              ),
              border: Border.all(
                color: borderColor,
                width: borderWidth,
                style: borderWidth > 0 ? BorderStyle.solid : BorderStyle.none,
              ),
              shadows: _keyShadows(style, pressed: pressed || touchPressed),
            ),
            child: ListView.builder(
              key: ValueKey((layout?['id'], layerName, layerRow, layerCol)),
              primary: false,
              padding: EdgeInsets.zero,
              physics: const ClampingScrollPhysics(),
              itemExtent: itemHeight,
              itemCount: spec.stack.length,
              itemBuilder: (_, index) {
                final item = spec.stack[index];
                final label =
                    (asciiMode ? item['asciiLabel'] : null) ?? item['label'];
                return Center(
                  child: Text(
                    label as String,
                    textScaler: TextScaler.noScaling,
                    style: textStyle(
                      15 * fontScale,
                      foreground,
                      _weight(style['fontWeight']),
                    ),
                  ),
                );
              },
            ),
          ),
          layerRow,
          layerCol,
        );
      }
      final target = targetForSpec(spec, accentSampleFlag: accentSample);
      final isFocusedKey =
          focusedPreviewKey != null &&
          layerRow != null &&
          layerCol != null &&
          focusedPreviewKey!.$1 == layerRow &&
          focusedPreviewKey!.$2 == layerCol;
      final defaultSample =
          spec.label == 'q' ||
          spec.label == '，' ||
          action == 'space' ||
          action == 'enter' ||
          action == 'keyboardMode' ||
          spec.accent ||
          accentSample;
      final sample = focusedTarget == target ? isFocusedKey : defaultSample;
      final isPlainSample = spec == activePlainSample;
      final backgroundTarget = switch (action) {
        'shift' when shiftOn => 'mobile.keyboard.keyStates.shiftOn.background',
        'backspace' || 'shift' when !spec.accent =>
          'mobile.keyboard.keyTypes.$action.background',
        _ when path.isNotEmpty && (pressed || selected) => path,
        _ => '${target}background',
      };
      final field = sample && path.startsWith(target)
          ? path.substring(target.length)
          : null;
      final legend =
          field == 'foreground' ||
          field == 'fontScale' ||
          isPlainSample && path.startsWith('common.font.');
      final hintHighlighted =
          field == 'hintForeground' || field == 'hintFontScale';
      Widget placeHint(String text, String align, {required bool top}) {
        final isIconHint = _editHintGlyphs.contains(text);
        final baseStyle = textStyle(
          10 * _metric(style, 'hintFontScale'),
          text.length == 1 ? swipeHintColor : hintColor,
          isIconHint ? FontWeight.w400 : _weight(style['fontWeight']),
        );
        final child = edit(
          themePreviewOutline(
            Text(
              text,
              textScaler: TextScaler.noScaling,
              style: isIconHint
                  ? baseStyle.copyWith(
                      fontFamily: 'KeyTaoIcons',
                      fontFamilyFallback: const [],
                    )
                  : baseStyle,
            ),
            hintHighlighted,
          ),
          'mobile.keyboard.key.hintForeground',
          '$label 提示字色',
          focusRow: layerRow,
          focusCol: layerCol,
        );
        final insetExtra = math.max(
          0.0,
          math.min(_metric(style, 'cornerRadius'), width / 2) - 8.0,
        );
        final hintX = 5.0 + insetExtra * 0.45;
        final hintY = 3.0 + insetExtra * 0.18;
        return Positioned(
          left: switch (align) {
            'right' => null,
            'center' => 0,
            _ => hintX,
          },
          right: switch (align) {
            'left' => null,
            'center' => 0,
            _ => hintX,
          },
          top: top ? hintY : null,
          bottom: top ? null : hintY,
          child: align == 'center' ? Center(child: child) : child,
        );
      }

      Widget buildBody(Color foreground, _PressFrame? frame) {
        Widget legendMotion(Widget child) =>
            frame?.label(child, width) ?? child;
        if (activeMnemonic != null && activeMnemonic.hasText) {
          final topText = activeMnemonic.topText;
          return Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Expanded(
                  flex: 6,
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Flexible(
                        child: legendMotion(
                          FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                              label,
                              textScaler: TextScaler.noScaling,
                              style: textStyle(
                                15 * fontScale,
                                foreground,
                                _weight(style['fontWeight']),
                              ),
                            ),
                          ),
                        ),
                      ),
                      if (topText != null) ...[
                        const SizedBox(width: 2),
                        Flexible(
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                              topText,
                              textScaler: TextScaler.noScaling,
                              style: textStyle(
                                9 * _metric(style, 'hintFontScale'),
                                hintColor,
                                _weight(style['fontWeight']),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                for (final line in activeMnemonic.bottomLines)
                  Expanded(
                    flex: 4,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        line,
                        textScaler: TextScaler.noScaling,
                        style: textStyle(
                          8.5 * _metric(style, 'hintFontScale'),
                          hintColor,
                          _weight(style['fontWeight']),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          );
        } else if (!asciiMode && spec.slots != null && spec.slots!.hasContent) {
          final slots = spec.slots!;
          final mainText = slots.labelSub != null
              ? '$label ${slots.labelSub}'
              : label;
          return Padding(
            padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 2),
            child: Column(
              children: [
                if (slots.hasTop)
                  SizedBox(
                    height: effectiveHeight * 0.24,
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        if (slots.topLeft != null)
                          Flexible(
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                slots.topLeft!,
                                textScaler: TextScaler.noScaling,
                                style: textStyle(
                                  8.5,
                                  hintColor,
                                  FontWeight.w500,
                                ),
                              ),
                            ),
                          ),
                        if (slots.topCenter != null)
                          Expanded(
                            child: Center(
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(
                                  slots.topCenter!,
                                  textScaler: TextScaler.noScaling,
                                  style: textStyle(
                                    8.5,
                                    hintColor,
                                    FontWeight.w500,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        if (slots.topRight != null)
                          Flexible(
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                slots.topRight!,
                                textScaler: TextScaler.noScaling,
                                style: _editHintGlyphs.contains(slots.topRight!)
                                    ? textStyle(
                                        8.5,
                                        hintColor,
                                        FontWeight.w400,
                                      ).copyWith(
                                        fontFamily: 'KeyTaoIcons',
                                        fontFamilyFallback: const [],
                                      )
                                    : textStyle(
                                        8.5,
                                        hintColor,
                                        FontWeight.w500,
                                      ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                Expanded(
                  child: Center(
                    child: legendMotion(
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        child: icon == null
                            ? Text(
                                mainText,
                                textScaler: TextScaler.noScaling,
                                style: textStyle(
                                  (mainText.length > 2 ? 13 : 17) * fontScale,
                                  foreground,
                                  _weight(style['fontWeight']),
                                ),
                              )
                            : drawIcon(20 * fontScale, foreground),
                      ),
                    ),
                  ),
                ),
                if (slots.bottomLines.isNotEmpty)
                  SizedBox(
                    height: effectiveHeight * 0.26,
                    child: Center(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          slots.bottomLines.first,
                          textScaler: TextScaler.noScaling,
                          style: textStyle(8.5, hintColor, FontWeight.w400),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          );
        } else {
          return Stack(
            children: [
              Center(
                child: legendMotion(
                  edit(
                    icon == null
                        ? Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 4),
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: themePreviewOutline(
                                Text(
                                  label,
                                  textScaler: TextScaler.noScaling,
                                  style: textStyle(
                                    (label.length > 2 || _cjk.hasMatch(label)
                                            ? 15
                                            : 20) *
                                        fontScale,
                                    foreground,
                                    _weight(style['fontWeight']),
                                  ),
                                ),
                                legend,
                              ),
                            ),
                          )
                        : themePreviewOutline(
                            drawIcon(24 * fontScale, foreground),
                            legend,
                          ),
                    (action == 'shift' || action == 'backspace') && !spec.accent
                        ? backgroundTarget
                        : '${target}foreground',
                    '$label 字色',
                    focusRow: layerRow,
                    focusCol: layerCol,
                  ),
                ),
              ),
              if (action == 'space' &&
                  spaceVoiceAvailable &&
                  !showCandidates &&
                  !spec.hasLongPressBinding &&
                  width >= 72)
                Positioned.fill(
                  right: 8,
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: Icon(
                      AppIcons.microphone,
                      size: 14,
                      color: hintColor,
                    ),
                  ),
                ),
              if (hint != null)
                placeHint(
                  hint,
                  spec.slots?.topRight != null ? 'right' : hintAlign,
                  top: true,
                ),
              if (bottomHint != null)
                placeHint(bottomHint, bottomHintAlign, top: false),
            ],
          );
        }
      }

      final idleBody = buildBody(foreground, null);
      final fx = fxActive
          ? _PressFx.parse(
              style,
              _rgbaColor,
              fallbackColor: fallbackFxColor,
              alwaysParse: onEditField != null,
            )
          : null;
      final highlightBorder = themePreviewBorder(
        field != null && !legend && !hintHighlighted ||
            isPlainSample && pressed ||
            selected ||
            (action == 'backspace' || action == 'shift') &&
                path == backgroundTarget ||
            isPlainSample && path == 'common.cornerRadius',
      );
      return wrapInteractiveKey(
        (touchPressed, [frame]) {
          final swap = frame?.swapFill ?? false;
          final face =
              (frame?.swapFill ?? touchPressed) || frame?.tintsFill == true
              ? null
              : keyGradient;
          final radius = BorderRadius.circular(_metric(style, 'cornerRadius'));
          final child = edit(
            Container(
              key: ValueKey('keyboard-preview-key-${spec.label}'),
              width: width,
              height: effectiveHeight,
              decoration: _KeySurfaceDecoration(
                color: swap
                    ? _color(style, 'pressedBackground')
                    : face != null
                    ? null
                    : frame?.fill(bgColor) ?? bgColor,
                gradient: swap || frame?.tintsFill == true
                    ? null
                    : face ?? glassHighlight,
                borderRadius: radius,
                border: Border.all(
                  color: borderColor,
                  width: borderWidth,
                  style: borderWidth > 0 ? BorderStyle.solid : BorderStyle.none,
                ),
                shadows: _keyShadows(
                  style,
                  pressed: pressed || (frame?.swapFill ?? touchPressed),
                  sinkAmount: frame?.sinkAmount ?? 0.0,
                  extra: frame?.shadow,
                ),
                ripple: frame?.ripple(_color(style, 'pressedBackground')),
              ),
              foregroundDecoration: BoxDecoration(border: highlightBorder),
              child: frame?.swapForeground == true || frame?.popsLabel == true
                  ? buildBody(
                      frame!.swapForeground
                          ? _color(style, 'pressedForeground')
                          : foreground,
                      frame,
                    )
                  : idleBody,
            ),
            backgroundTarget,
            '${spec.label} 底色',
            focusRow: layerRow,
            focusCol: layerCol,
          );
          return frame?.overKey(child, radius) ?? child;
        },
        layerRow,
        layerCol,
        pressFxKey: fxActive,
        fx: fx,
        glyph: fx == null ? null : label,
        plainTap:
            fx != null &&
            (action == null || _plainPressActions.contains(action)),
        pressRadius: fxActive ? _metric(style, 'cornerRadius') : 0,
      );
    }

    double rowWidthFor(List<_PreviewKey> row, int index) {
      final gapWidth = horizontalGap * (row.length - 1);
      final fillsWidth =
          index == 0 ||
          index == rows.length - 1 ||
          row.length <= 5 ||
          row.any((key) => key.action == 'shift' || key.action == 'backspace');
      return fillsWidth
          ? maximumRowWidth
          : math.min(
              maximumRowWidth,
              referenceUnitWidth * rowWeight(row) + gapWidth,
            );
    }

    double rowUnitWidth(List<_PreviewKey> row, double rowWidth) =>
        (rowWidth - horizontalGap * (row.length - 1)) / rowWeight(row);

    Rect keyRect(List<_PreviewKey> row, int index, int column) {
      final rowWidth = rowWidthFor(row, index);
      final unit = rowUnitWidth(row, rowWidth);
      final spec = row[column];
      return Rect.fromLTWH(
        (width - rowWidth) / 2 +
            unit * (rowWeight(row.sublist(0, column)) + spec.gapLeft) +
            horizontalGap * column,
        rowStart + index * (keyHeight + verticalGap) + insetY,
        unit * spec.weight,
        keyHeight,
      );
    }

    Widget keyRow(List<_PreviewKey> row, int index) {
      if (row.isEmpty) return SizedBox(height: keyHeight);
      final unitWidth = rowUnitWidth(row, rowWidthFor(row, index));
      final layerRow = index >= rowOffset ? index - rowOffset : null;
      return Row(
        mainAxisAlignment: MainAxisAlignment.center,
        spacing: horizontalGap,
        children: [
          for (final (colIndex, spec) in row.indexed)
            Padding(
              padding: EdgeInsets.only(
                left: unitWidth * spec.gapLeft + insetX,
                right: unitWidth * spec.gapRight + insetX,
                top: insetY,
                bottom: insetY,
              ),
              child: key(
                spec,
                width: math.max(0.0, unitWidth * spec.weight - 2 * insetX),
                heightOverride: math.max(0.0, keyHeight - 2 * insetY),
                accentSample: sampleAccent && spec.label == '，',
                layerRow: layerRow,
                layerCol: layerRow == null ? null : colIndex,
              ),
            ),
        ],
      );
    }

    Widget buildRowsSurface() {
      final hasSpans = rows.any((row) => row.any((k) => k.rowSpan > 1));
      if (!hasSpans) {
        return SizedBox(
          height: configuredHeight,
          width: width,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              for (final (index, row) in rows.indexed)
                Positioned(
                  left: 0,
                  right: 0,
                  top: rowStart + index * (keyHeight + verticalGap),
                  child: keyRow(row, index),
                ),
              for (final (index, row) in rows.indexed)
                for (final (column, spec) in row.indexed)
                  if (spec.stack.isEmpty && isPressed(spec))
                    bubble(spec, keyRect(row, index, column)),
            ],
          ),
        );
      }
      final positioned = <Widget>[], raised = <Widget>[];
      var activeSpans = <({double weight, int remaining})>[];
      for (var rowIndex = 0; rowIndex < rows.length; rowIndex++) {
        final row = rows[rowIndex];
        final layerRow = rowIndex >= rowOffset ? rowIndex - rowOffset : null;
        final spanCount = activeSpans.length;
        final spanWeight = activeSpans.fold(0.0, (sum, s) => sum + s.weight);
        final totalCount = spanCount + row.length;
        final totalWeight = spanWeight + rowWeight(row);
        final gapWidth = horizontalGap * math.max(0, totalCount - 1);
        final unitWidth =
            (maximumRowWidth - gapWidth) / math.max(1, totalWeight);
        var x = outerInset;
        for (final span in activeSpans) {
          x += unitWidth * span.weight + horizontalGap;
        }
        final top = rowStart + rowIndex * (keyHeight + verticalGap);
        final nextSpans = <({double weight, int remaining})>[
          for (final s in activeSpans)
            if (s.remaining > 1) (weight: s.weight, remaining: s.remaining - 1),
        ];
        for (final (colIndex, spec) in row.indexed) {
          final w = unitWidth * spec.weight;
          final placeW = unitWidth * spec.spanWeight;
          final keyLeft = x + unitWidth * spec.gapLeft;
          final spanRows = math.min(spec.rowSpan, rows.length - rowIndex);
          final h = keyHeight * spanRows + verticalGap * (spanRows - 1);
          if (spec.stack.isEmpty && isPressed(spec)) {
            raised.add(bubble(spec, Rect.fromLTWH(keyLeft, top + insetY, w, h)));
          }
          positioned.add(
            Positioned(
              left: keyLeft + insetX,
              top: top + insetY,
              child: key(
                spec,
                width: math.max(0.0, w - 2 * insetX),
                heightOverride: math.max(0.0, h - 2 * insetY),
                accentSample: sampleAccent && spec.label == '，',
                layerRow: layerRow,
                layerCol: layerRow == null ? null : colIndex,
              ),
            ),
          );
          if (spanRows > 1) {
            nextSpans.add((weight: spec.spanWeight, remaining: spanRows - 1));
          }
          x += placeW + horizontalGap;
        }
        activeSpans = nextSpans;
      }
      return SizedBox(
        width: width,
        height: configuredHeight,
        child: Stack(
          clipBehavior: Clip.none,
          children: [...positioned, ...raised],
        ),
      );
    }

    Widget tile(
      Widget child, {
      bool active = false,
      String? background,
      bool highlighted = false,
    }) => edit(
      Container(
        height: barItemHeight,
        alignment: Alignment.center,
        decoration: _KeySurfaceDecoration(
          color: _color(
            toolbar,
            background ?? (active ? 'activeBackground' : 'buttonBackground'),
          ),
          border: Border.all(
            color: _color(
              toolbar,
              active ? 'activeBorderColor' : 'buttonBorderColor',
            ),
            width: _metric(toolbar, 'buttonBorderWidth'),
            style: _metric(toolbar, 'buttonBorderWidth') > 0
                ? BorderStyle.solid
                : BorderStyle.none,
          ),
          borderRadius: BorderRadius.circular(
            _metric(toolbar, 'buttonCornerRadius'),
          ),
          shadows: surfaceShadow,
        ),
        foregroundDecoration: BoxDecoration(
          border: themePreviewBorder(highlighted),
        ),
        child: child,
      ),
      '$toolbarPath${active ? 'activeBackground' : 'buttonBackground'}',
      '工具栏按钮底色',
    );
    const keyboardHideIcon = IconData(0xec7f, fontFamily: 'KeyTaoIcons');
    final editingPlainToolbar = switch (toolbarField) {
      'buttonBackground' ||
      'buttonBorderColor' ||
      'buttonBorderWidth' ||
      'buttonCornerRadius' => true,
      _ => false,
    };
    Widget toolbarIcon(
      IconData icon,
      String label, {
      bool active = true,
      double width = 46,
      double iconSize = 22,
    }) {
      final activeSample = icon == AppIcons.gridDots;
      final plainSample = icon == AppIcons.layoutSidebar;
      return SizedBox(
        width: width,
        child: tile(
          edit(
            Icon(
              icon,
              size: iconSize,
              color: _color(
                toolbar,
                activeSample && toolbarField == 'selectedForeground'
                    ? 'selectedForeground'
                    : 'foreground',
              ),
            ),
            '${toolbarPath}foreground',
            '$label 图标字色',
          ),
          active: plainSample && editingPlainToolbar ? false : active,
          background:
              activeSample &&
                  (toolbarField == 'selectedBackground' ||
                      toolbarField == 'pressedBackground')
              ? toolbarField
              : null,
          highlighted:
              activeSample &&
                  switch (toolbarField) {
                    'activeBackground' ||
                    'activeBorderColor' ||
                    'selectedBackground' ||
                    'selectedForeground' ||
                    'pressedBackground' => true,
                    _ => false,
                  } ||
              plainSample &&
                  switch (toolbarField) {
                    'foreground' ||
                    'buttonBackground' ||
                    'buttonBorderColor' ||
                    'buttonBorderWidth' ||
                    'buttonCornerRadius' => true,
                    _ => false,
                  },
        ),
      );
    }

    final previewCandidates = candidates.isEmpty ? _candidates : candidates;
    final candidateScale =
        _metric(candidateBar, 'fontScale') *
        (keyboardSettings?.candidateFontScale ?? 1);
    final candidateWeight = _weight(theme['font']['weight']);
    final showComment = candidateBar['showComment'] as bool;
    final commentsBelow = candidateBar['commentPosition'] == 'below';
    final annotationIndex = switch (candidateField) {
      'commentColor' when previewCandidates.length > 1 => 1,
      'commentColor' || 'selectedCommentColor' || 'commentFontSize' => 0,
      _ => null,
    };
    String commentFor(int index) {
      final comment = previewCandidates[index].comment;
      return showComment && index == annotationIndex && comment.trim().isEmpty
          ? '注释'
          : comment;
    }

    final alignStackedRow =
        commentsBelow &&
        showComment &&
        previewCandidates.asMap().keys.any(
          (index) => commentFor(index).trim().isNotEmpty,
        );
    final candidateHeight = barItemHeight;
    final commentFontSize =
        (candidateBar['commentFontSize'] as num?)?.toDouble() ??
        12 * candidateScale;
    Widget candidateContents(int index) {
      final candidate = previewCandidates[index];
      final comment = commentFor(index);
      final hasComment = showComment && comment.trim().isNotEmpty;
      final normalSample = index == 1 || previewCandidates.length == 1;
      Widget styled(
        String value,
        double size,
        String field,
        String selectedField,
        bool highlighted,
        String description,
      ) => edit(
        themePreviewOutline(
          Text(
            value,
            textScaler: TextScaler.noScaling,
            style: textStyle(
              size,
              _color(candidateBar, index == 0 ? selectedField : field),
              candidateWeight,
            ),
          ),
          highlighted,
        ),
        '$candidatePath${index == 0 ? selectedField : field}',
        description,
      );
      final label = styled(
        '${index + 1}${candidateBar['labelSuffix'] ?? '.'}',
        ((candidateBar['labelFontSize'] as num?)?.toDouble() ?? 14) *
            candidateScale,
        'labelColor',
        'selectedLabelColor',
        candidateField == 'labelColor' && normalSample ||
            candidateField == 'selectedLabelColor' && index == 0,
        '候选序号字色',
      );
      final word = styled(
        candidate.text,
        20 * candidateScale,
        'foreground',
        'selectedForeground',
        candidateField == 'foreground' && normalSample ||
            (candidateField == 'selectedForeground' ||
                    candidateField == 'fontScale') &&
                index == 0,
        '候选字色',
      );
      final annotation = styled(
        comment,
        commentFontSize,
        'commentColor',
        'selectedCommentColor',
        index == annotationIndex,
        '候选注释字色',
      );
      final row = Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: alignStackedRow
            ? CrossAxisAlignment.start
            : CrossAxisAlignment.center,
        spacing: _metric(candidateBar, 'inlineGap'),
        children: [
          if (alignStackedRow)
            Padding(
              padding: EdgeInsets.only(top: 3 * candidateScale),
              child: label,
            )
          else
            label,
          if (alignStackedRow)
            Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 1,
              children: [
                word,
                SizedBox(
                  height: commentFontSize,
                  child: hasComment ? annotation : null,
                ),
              ],
            )
          else ...[
            word,
            if (hasComment) annotation,
          ],
        ],
      );
      return alignStackedRow
          ? FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.topLeft,
              child: row,
            )
          : row;
    }

    // A line in the middle of the gap, but not beside the selected candidate.
    final separator = candidateBar['separatorColor'] as Map<String, dynamic>?;
    Widget divided(int index, Widget child) => separator == null || index < 2
        ? child
        : Stack(
            clipBehavior: Clip.none,
            children: [
              child,
              Positioned(
                left: -3.5,
                top: (candidateHeight - 22) / 2,
                width: 1,
                height: 22,
                child: ColoredBox(color: _rgbaColor(separator)),
              ),
            ],
          );

    final selectedGradient = themePreviewGradient(
      candidateBar,
      'selectedBackground',
    );
    final background = _color(keyboard, 'background');
    final image = themePreviewImage(
      userRoot,
      keyboard['backgroundImage'],
      background,
    );
    final gradient = image == null && candidateField != 'expandedBackground'
        ? themePreviewGradient(keyboard)
        : null;
    final texture = candidateField == 'expandedBackground'
        ? null
        : keyboardTexturePainter(context, keyboard);
    Widget keyboardSurface = edit(
      Container(
        key: const ValueKey('mobile-keyboard-preview'),
        width: width,
        height: height,
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: image == null && gradient == null ? background : null,
          gradient: gradient,
        ),
        foregroundDecoration: BoxDecoration(
          border: themePreviewBorder(
            path == 'mobile.keyboard.background' ||
                path == 'common.backgroundColor' ||
                path == 'mobile.keyboard.backgroundImage' ||
                path == 'mobile.keyboard.backgroundOpacity',
          ),
        ),
        child: Column(
          children: [
            if (showToolbar &&
                candidateField != 'expandedBackground' &&
                (showCandidates || candidateField != null))
              edit(
                Container(
                  key: const ValueKey('mobile-candidate-bar-preview'),
                  height: barHeight,
                  decoration: BoxDecoration(
                    color: _color(candidateBar, 'background'),
                  ),
                  foregroundDecoration: BoxDecoration(
                    border: themePreviewBorder(
                      candidateField == 'background' ||
                          candidateField == 'showComment' ||
                          !showComment && annotationIndex != null,
                    ),
                  ),
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: Row(
                    spacing: 6,
                    children: [
                      Expanded(
                        child: ShaderMask(
                          blendMode: BlendMode.dstIn,
                          shaderCallback: (bounds) {
                            const fadeWidth = 18.0;
                            final fadeStart = bounds.width <= fadeWidth
                                ? 0.0
                                : (bounds.width - fadeWidth) / bounds.width;
                            return LinearGradient(
                              begin: Alignment.centerLeft,
                              end: Alignment.centerRight,
                              colors: const [
                                Color(0xFF000000),
                                Color(0xFF000000),
                                Color(0x00000000),
                              ],
                              stops: [0.0, fadeStart, 1.0],
                            ).createShader(bounds);
                          },
                          child: UnconstrainedBox(
                            alignment: AlignmentDirectional.centerStart,
                            constrainedAxis: Axis.vertical,
                            clipBehavior: Clip.hardEdge,
                            child: Row(
                              spacing: 6,
                              children: [
                                for (
                                  var index = 0;
                                  index < previewCandidates.length;
                                  index++
                                )
                                  divided(
                                    index,
                                    edit(
                                      CustomPaint(
                                        foregroundPainter: index == 0
                                            ? themePreviewCandidateIndicator(
                                                candidateBar['selectedIndicatorColor'],
                                                _metric(
                                                  candidateBar,
                                                  'paddingX',
                                                ),
                                              )
                                            : null,
                                        child: Container(
                                          key: ValueKey(
                                            'mobile-candidate-preview-item-$index',
                                          ),
                                          height: candidateHeight,
                                          padding: EdgeInsets.symmetric(
                                            horizontal: _metric(
                                              candidateBar,
                                              'paddingX',
                                            ),
                                            vertical: alignStackedRow ? 3 : 0,
                                          ),
                                          decoration: _KeySurfaceDecoration(
                                            color:
                                                index == 0 &&
                                                    selectedGradient != null
                                                ? null
                                                : _color(
                                                    candidateBar,
                                                    index == 0
                                                        ? 'selectedBackground'
                                                        : 'itemBackground',
                                                  ),
                                            gradient: index == 0
                                                ? selectedGradient
                                                : null,
                                            borderRadius: BorderRadius.circular(
                                              _metric(
                                                candidateBar,
                                                'cornerRadius',
                                              ),
                                            ),
                                            shadows: index == 0
                                                ? surfaceShadow
                                                : null,
                                          ),
                                          foregroundDecoration: BoxDecoration(
                                            border:
                                                themePreviewBorder(
                                                  switch (candidateField) {
                                                    'itemBackground' ||
                                                    'borderColor' ||
                                                    'borderWidth' =>
                                                      index == 1 ||
                                                          previewCandidates
                                                                  .length ==
                                                              1,
                                                    'selectedBackground' ||
                                                    'selectedBorderColor' ||
                                                    'selectedBorderWidth' ||
                                                    'cornerRadius' ||
                                                    'paddingX' ||
                                                    'inlineGap' ||
                                                    'commentPosition' =>
                                                      index == 0,
                                                    _ => index == 0 && path == 'common.accentColor',
                                                  },
                                                ) ??
                                                Border.all(
                                                  color: _color(
                                                    candidateBar,
                                                    index == 0
                                                        ? 'selectedBorderColor'
                                                        : 'borderColor',
                                                  ),
                                                  width: _metric(
                                                    candidateBar,
                                                    index == 0
                                                        ? 'selectedBorderWidth'
                                                        : 'borderWidth',
                                                  ),
                                                  style:
                                                      _metric(
                                                            candidateBar,
                                                            index == 0
                                                                ? 'selectedBorderWidth'
                                                                : 'borderWidth',
                                                          ) >
                                                          0
                                                      ? BorderStyle.solid
                                                      : BorderStyle.none,
                                                ),
                                            borderRadius: BorderRadius.circular(
                                              _metric(
                                                candidateBar,
                                                'cornerRadius',
                                              ),
                                            ),
                                          ),
                                          child: candidateContents(index),
                                        ),
                                      ),
                                      index == 0
                                          ? '${candidatePath}selectedBackground'
                                          : '${candidatePath}itemBackground',
                                      '候选底色',
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      SizedBox(
                        width: 38,
                        child: tile(
                          Icon(
                            AppIcons.chevronDown,
                            size: 22,
                            color: _color(toolbar, 'foreground'),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                '${candidatePath}background',
                '候选栏背景',
              )
            else if (showToolbar)
              () {
                Widget buildLanguageTile(double tileWidth) {
                  final fontSize =
                      18.0 * (barItemHeight / 38.0).clamp(0.75, 1.2);
                  return SizedBox(
                    width: tileWidth,
                    child: tile(
                      Semantics(
                        label: asciiMode ? '英文' : '中文',
                        hint: asciiMode ? '点按切换到中文' : '点按切换到英文',
                        excludeSemantics: true,
                        child: edit(
                          Text(
                            asciiMode ? '英' : '中',
                            key: const ValueKey('mobile-toolbar-language'),
                            textScaler: TextScaler.noScaling,
                            style: textStyle(
                              fontSize,
                              _color(toolbar, 'foreground'),
                              FontWeight.w600,
                            ),
                          ),
                          '${toolbarPath}foreground',
                          '中英切换字色',
                        ),
                      ),
                      active: true,
                    ),
                  );
                }
                Widget buildTextChip(String text, double minWidth) =>
                    ConstrainedBox(
                      constraints: BoxConstraints(minWidth: minWidth),
                      child: tile(
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          child: Text(
                            text,
                            maxLines: 1,
                            textScaler: TextScaler.noScaling,
                            style: textStyle(
                              12,
                              _color(toolbar, 'foreground'),
                              _weight(baseKey['fontWeight']),
                            ),
                          ),
                        ),
                        active: true,
                      ),
                    );
                double textChipNaturalWidth(String text) =>
                    math.max(38.0, text.length * 12.0 + 16.0);
                final specs =
                    <
                      ({
                        double width,
                        bool fixed,
                        Widget Function(double) build,
                      })
                    >[];
                void addIcon(IconData icon, String label) => specs.add((
                  width: 46.0,
                  fixed: true,
                  build: (w) => toolbarIcon(icon, label, width: w),
                ));
                void addLanguage() => specs.add((
                  width: 46.0,
                  fixed: true,
                  build: buildLanguageTile,
                ));
                void addText(String text) => specs.add((
                  width: textChipNaturalWidth(text),
                  fixed: false,
                  build: (w) => buildTextChip(text, w),
                ));
                final rawCustom =
                    (toolbarButtonsOverride != null &&
                        toolbarButtonsOverride!.isNotEmpty)
                    ? toolbarButtonsOverride
                    : layout?['toolbarButtons'];
                if (rawCustom is List && rawCustom.isNotEmpty) {
                  for (final entry in rawCustom) {
                    if (entry is! Map) continue;
                    if (entry['enabled'] == false) continue;
                    final id = (entry['id'] as String?)?.trim() ?? '';
                    if (id.isEmpty) continue;
                    final label = (entry['label'] as String?)?.trim() ?? '';
                    final action = entry['action'];
                    if (action is! Map) {
                      switch (id) {
                        case 'rime':
                          if (label.isNotEmpty) {
                            addText(label);
                          } else {
                            addIcon(AppIcons.gridDots, '方案');
                          }
                        case 'language':
                          if (label.isNotEmpty) {
                            addText(label);
                          } else {
                            addLanguage();
                          }
                        case 'ai':
                          if (label.isNotEmpty) {
                            addText(label);
                          } else {
                            addIcon(AppIcons.sparkles, 'AI');
                          }
                        case 'editor':
                          if (label.isNotEmpty) {
                            addText(label);
                          } else {
                            addIcon(AppIcons.cursorText, '选择');
                          }
                        case 'clipboard':
                          if (keyboardSettings?.clipboardHistoryEnabled !=
                              false) {
                            if (label.isNotEmpty) {
                              addText(label);
                            } else {
                              addIcon(AppIcons.clipboard, '剪贴板');
                            }
                          }
                        case 'emoji':
                          if (label.isNotEmpty) {
                            addText(label);
                          } else {
                            addIcon(AppIcons.moodSmile, '表情');
                          }
                        case 'layout':
                          addIcon(AppIcons.layoutSidebar, '布局');
                          if (android) {
                            addIcon(AppIcons.pictureInPicture, '悬浮');
                          }
                        case 'phrases':
                          addText(label.isNotEmpty ? label : '短语');
                      }
                      continue;
                    }
                    final display = label.isNotEmpty
                        ? label
                        : ((action['value'] as String?) ??
                              (action['type'] as String?) ??
                              id);
                    addText(display);
                  }
                } else {
                  addIcon(AppIcons.gridDots, '方案');
                  addLanguage();
                  addIcon(AppIcons.sparkles, 'AI');
                  addIcon(AppIcons.cursorText, '选择');
                  if (keyboardSettings?.clipboardHistoryEnabled != false) {
                    addIcon(AppIcons.clipboard, '剪贴板');
                  }
                  addIcon(AppIcons.moodSmile, '表情');
                  addIcon(AppIcons.layoutSidebar, '布局');
                  if (android) {
                    addIcon(AppIcons.pictureInPicture, '悬浮');
                  }
                }
                final gapCount = math.max(0, specs.length - 1);
                final naturalChips =
                    specs.fold(0.0, (sum, item) => sum + item.width) +
                    6.0 * gapCount;
                final trailingWidth = ios ? 44.0 : (logo != null ? 38.0 : 0.0);
                final availableWidth = math.max(
                  0.0,
                  width - 16.0 - (ios ? trailingWidth : 0.0),
                );
                final naturalTotal = naturalChips + (ios ? 0.0 : trailingWidth);
                final compression = naturalTotal > 0
                    ? (availableWidth / naturalTotal).clamp(0.85, 1.0)
                    : 1.0;
                final chipGap = ios
                    ? 6.0 * compression
                    : math.max(2.0, 6.0 * compression);
                final logoSize = math.max(18.0, 30.0 * compression);
                final logoGap = ios ? 4.0 : math.max(2.0, 8.0 * compression);
                return edit(
                  Container(
                    height: barHeight,
                    decoration: BoxDecoration(
                      color: _color(toolbar, 'background'),
                    ),
                    foregroundDecoration: BoxDecoration(
                      border: themePreviewBorder(toolbarField == 'background'),
                    ),
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    child: Row(
                      spacing: logoGap,
                      children: [
                        Expanded(
                          child: SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            child: Row(
                              spacing: chipGap,
                              children: [
                                for (final item in specs)
                                  item.build(
                                    ios && item.fixed
                                        ? math.max(
                                            44.0,
                                            item.width * compression,
                                          )
                                        : item.fixed
                                        ? item.width * compression
                                        : math.min(
                                            38.0,
                                            item.width * compression,
                                          ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                        if (ios)
                          toolbarIcon(
                            keyboardHideIcon,
                            '收起键盘',
                            width: 36,
                            iconSize: 18,
                          )
                        else if (logo != null)
                          SizedBox.square(dimension: logoSize, child: logo),
                      ],
                    ),
                  ),
                  '${toolbarPath}background',
                  '工具栏背景',
                );
              }(),
            if (candidateField == 'expandedBackground')
              Expanded(
                child: edit(
                  Container(
                    key: const ValueKey('mobile-expanded-candidates-preview'),
                    width: double.infinity,
                    decoration: BoxDecoration(
                      color: _color(candidateBar, 'expandedBackground'),
                      border: themePreviewBorder(true),
                    ),
                    padding: const EdgeInsets.all(8),
                    child: SingleChildScrollView(
                      child: Wrap(
                        spacing: 12,
                        runSpacing: 8,
                        children: [
                          for (
                            var index = 0;
                            index < previewCandidates.length;
                            index++
                          )
                            candidateContents(index),
                        ],
                      ),
                    ),
                  ),
                  '${candidatePath}expandedBackground',
                  '展开候选栏背景',
                ),
              )
            else
              buildRowsSurface(),
          ],
        ).withPressFx(fxActive).withKeyboardTexture(texture).withThemeBackground(image),
      ),
      'mobile.keyboard.background',
      '键盘背景',
    );
    if (fxActive) {
      keyboardSurface = _PressFxHost(
        key: ValueKey(('press-fx-host', layerName)),
        barHeight: showToolbar ? barHeight : 0,
        font: textStyle(18, Colors.black, FontWeight.w400),
        allowsNeighbors:
            !_isPressFxSymbolLayer(layerName) || letterRows.length < 3,
        demoNonce: pressFxDemoNonce,
        focusedPreviewKey: focusedPreviewKey,
        child: keyboardSurface,
      );
    }
    Widget content = AspectRatio(
      aspectRatio: width / visibleHeight,
      child: FittedBox(
        fit: BoxFit.contain,
        child: showFull
            ? keyboardSurface
            : ClipRect(
                key: const ValueKey('mobile-keyboard-preview-viewport'),
                child: Align(
                  alignment: Alignment.topCenter,
                  heightFactor: visibleHeight / height,
                  child: keyboardSurface,
                ),
              ),
      ),
    );
    if (!showFull) {
      content = ShaderMask(
        blendMode: BlendMode.dstIn,
        shaderCallback: (bounds) => LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: const [
            Color(0xFFFFFFFF),
            Color(0xFFFFFFFF),
            Color(0x00FFFFFF),
          ],
          stops: [0, fadeStart / visibleHeight, 1],
        ).createShader(bounds),
        child: content,
      );
    }
    final interactive = onEditField != null || onKeyTap != null;
    return Semantics(
      container: true,
      label: 'KeyTao 键盘预览，$schemeName${interactive ? '' : '，静态展示'}',
      child: interactive
          ? content
          : ExcludeSemantics(child: IgnorePointer(child: content)),
    );
  }
}

class _PressFxPreviewKey extends StatefulWidget {
  const _PressFxPreviewKey({
    super.key,
    required this.buildChild,
    this.fx,
    this.glyph,
    required this.plainTap,
    required this.pressRadius,
    this.layerRow,
    this.layerCol,
    this.minVisualHoldMs = 0,
  });

  final Widget Function(bool, [_PressFrame?]) buildChild;
  final _PressFx? fx;
  final String? glyph;
  final bool plainTap;
  final double pressRadius;
  final int? layerRow;
  final int? layerCol;
  final int minVisualHoldMs;

  @override
  State<_PressFxPreviewKey> createState() => _PressFxPreviewKeyState();
}

class _PressFxPreviewKeyState extends State<_PressFxPreviewKey> {
  _PressFxKeyBinding? _effect;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final controller = _PressFxScope.of(context);
    if (_effect?.controller == controller) return;
    _effect?.dispose();
    _effect = controller == null
        ? null
        : _PressFxKeyBinding(controller, context);
  }

  @override
  void dispose() {
    _effect?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final effect = _effect;
    final idle = widget.buildChild(false);
    if (effect == null) return idle;
    effect.configure(
      fx: widget.fx,
      radius: widget.pressRadius,
      glyph: widget.glyph,
      plainTap: widget.plainTap,
      layerRow: widget.layerRow,
      layerCol: widget.layerCol,
    );
    final autoGlyph =
        widget.glyph != null && widget.glyph!.characters.length == 1
        ? widget.glyph
        : null;
    return effect.listen(
      effect.buildKey(idle, widget.buildChild),
      widget.fx,
      widget.pressRadius,
      autoGlyph: autoGlyph,
      minVisualHoldMs: widget.minVisualHoldMs,
    );
  }
}

class _PreviewSlots {
  const _PreviewSlots({
    this.topLeft,
    this.topCenter,
    this.topRight,
    this.labelSub,
    this.bottomLines = const [],
  });

  factory _PreviewSlots.fromJson(Map<String, dynamic> json) {
    final lines = <String>[
      if (json['bottomLines'] is List)
        for (final item in json['bottomLines'] as List)
          if (item is String && item.isNotEmpty) item,
    ];
    if (lines.isEmpty && json['bottomCenter'] is String) {
      final center = json['bottomCenter'] as String;
      if (center.isNotEmpty) lines.add(center);
    }
    return _PreviewSlots(
      topLeft: (json['topLeft'] as String?)?.isNotEmpty == true
          ? json['topLeft'] as String
          : null,
      topCenter: (json['topCenter'] as String?)?.isNotEmpty == true
          ? json['topCenter'] as String
          : null,
      topRight: (json['topRight'] as String?)?.isNotEmpty == true
          ? json['topRight'] as String
          : null,
      labelSub: (json['labelSub'] as String?)?.isNotEmpty == true
          ? json['labelSub'] as String
          : null,
      bottomLines: lines,
    );
  }

  final String? topLeft;
  final String? topCenter;
  final String? topRight;
  final String? labelSub;
  final List<String> bottomLines;

  bool get hasTop => topLeft != null || topCenter != null || topRight != null;
  bool get hasContent => hasTop || labelSub != null || bottomLines.isNotEmpty;
}

class _PreviewMnemonic {
  const _PreviewMnemonic({
    this.top,
    this.topBadge,
    this.bottomLines = const [],
    this.group,
  });

  factory _PreviewMnemonic.fromJson(Map<String, dynamic> json) =>
      _PreviewMnemonic(
        top: (json['top'] as String?)?.isNotEmpty == true
            ? json['top'] as String
            : null,
        topBadge: (json['topBadge'] as String?)?.isNotEmpty == true
            ? json['topBadge'] as String
            : null,
        bottomLines: [
          if (json['bottomLines'] is List)
            for (final item in json['bottomLines'] as List)
              if (item is String && item.isNotEmpty) item,
        ],
        group: (json['group'] as String?)?.isNotEmpty == true
            ? json['group'] as String
            : null,
      );

  final String? top;
  final String? topBadge;
  final List<String> bottomLines;
  final String? group;

  String? get topText {
    final parts = [?top, ?topBadge];
    return parts.isEmpty ? null : parts.join(' ');
  }

  bool get hasText => topText != null || bottomLines.isNotEmpty;
}

class _PreviewKey {
  const _PreviewKey(
    this.label, {
    this.value,
    this.asciiLabel,
    this.asciiValue,
    this.hint,
    this.bottomHint,
    this.action,
    this.asciiAction,
    this.icon,
    this.hasLongPressBinding = false,
    this.weight = 1,
    this.gapLeft = 0,
    this.gapRight = 0,
    this.accent = false,
    this.group,
    this.rowSpan = 1,
    this.stackItemHeight,
    this.stack = const [],
    this.slots,
    this.mnemonic,
  });

  factory _PreviewKey.fromJson(Map<String, dynamic> key) => _PreviewKey(
    (key['label'] as String?) ?? '',
    value: key['value'] as String?,
    asciiValue: key['asciiValue'] as String?,
    asciiLabel: (key['asciiLabel'] as String?)?.isNotEmpty == true
        ? key['asciiLabel'] as String
        : null,
    hint: (key['hint'] as String?)?.isNotEmpty == true
        ? key['hint'] as String
        : null,
    bottomHint: (key['bottomHint'] as String?)?.isNotEmpty == true
        ? key['bottomHint'] as String
        : null,
    action: (key['action'] as Map<String, dynamic>?)?['type'] as String?,
    asciiAction:
        (key['asciiAction'] as Map<String, dynamic>?)?['type'] as String?,
    icon: key['icon'] as String?,
    hasLongPressBinding:
        key['longPress'] != null ||
        key['asciiLongPress'] != null ||
        (key['hint'] as String?)?.isNotEmpty == true ||
        (key['alternates'] as List?)?.isNotEmpty == true ||
        (key['asciiAlternates'] as List?)?.isNotEmpty == true,
    weight: math.max(0.25, (key['weight'] as num?)?.toDouble() ?? 1),
    gapLeft: _parseGap(key['gapLeft']),
    gapRight: _parseGap(key['gapRight']),
    accent: key['style'] == 'accent',
    group: key['group'] as String?,
    rowSpan: ((key['rowSpan'] as num?)?.toInt() ?? 1).clamp(1, 8),
    stackItemHeight: (key['stackItemHeight'] as num?)?.toDouble().clamp(
      24.0,
      96.0,
    ),
    stack: [
      if (key['stack'] is List)
        for (final item in key['stack'] as List)
          if (item is Map<String, dynamic> && item['label'] is String) item,
    ],
    slots: key['slots'] is Map<String, dynamic>
        ? _PreviewSlots.fromJson(key['slots'] as Map<String, dynamic>)
        : null,
    mnemonic: key['mnemonic'] is Map<String, dynamic>
        ? _PreviewMnemonic.fromJson(key['mnemonic'] as Map<String, dynamic>)
        : null,
  );

  final String label;
  final String? value;
  final String? asciiLabel;
  final String? asciiValue;
  final String? hint;
  final String? bottomHint;
  final String? action;
  final String? asciiAction;
  final String? icon;
  final bool hasLongPressBinding;
  final double weight;
  final double gapLeft;
  final double gapRight;
  final bool accent;
  final String? group;
  final int rowSpan;
  final double? stackItemHeight;
  final List<Map<String, dynamic>> stack;
  final _PreviewSlots? slots;
  final _PreviewMnemonic? mnemonic;

  double get spanWeight => gapLeft + weight + gapRight;

  static double _parseGap(Object? raw) {
    if (raw is! num) return 0;
    final value = raw.toDouble();
    return value.isFinite ? value.clamp(0.0, 3.0) : 0;
  }
}
