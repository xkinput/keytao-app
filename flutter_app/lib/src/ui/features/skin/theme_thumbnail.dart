import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../rust/api/core.dart' as core;
import '../../../rust/api/types.dart';
import '../../components/preview_stage.dart' show StageDots;
import '../../mobile_keyboard_preview.dart';
import '../../theme/palette.dart';
import '../keyboard/keyboard_pictures.dart' show keyboardSchemeName;
import 'candidate_panel_preview.dart';
import 'system_font_picker.dart';
import 'theme_background_preview.dart' show themeBackgroundCacheWidth;

typedef ThemeLooks = ({Map<String, dynamic> light, Map<String, dynamic> dark});

/// The resolved themes behind the cards of the library. They load one after
/// another, when a card asks for them.
class ThemePictures extends ChangeNotifier {
  ThemePictures._(this._controller);
  static final _all = Expando<ThemePictures>();
  static ThemePictures of(AppController controller) =>
      _all[controller] ??= ThemePictures._(controller);

  static ThemePictures? maybeOf(AppController controller) => _all[controller];

  static const _maxLooks = 16;

  final AppController _controller;
  final _looks = <String, ThemeLooks>{};
  final _notifiers = <String, ValueNotifier<ThemeLooks?>>{};
  final _fresh = <String>{};
  final _queue = <String>[];
  bool _loading = false;

  int get cachedLookCount => _looks.length;

  /// Releases resolved theme previews that no mounted thumbnail is currently
  /// listening to, keeping active thumbnails intact.
  void evictUnused() {
    _queue.removeWhere((id) {
      final notifier = _notifiers[id];
      return notifier == null || !notifier.hasListeners;
    });
    final stale = <String>[
      for (final id in {..._looks.keys, ..._notifiers.keys})
        if (_notifiers[id]?.hasListeners != true) id,
    ];
    for (final id in stale) {
      _looks.remove(id);
      _fresh.remove(id);
      _notifiers.remove(id)?.dispose();
    }
  }

  ThemeLooks? _touchLook(String id) {
    final existing = _looks.remove(id);
    if (existing != null) _looks[id] = existing;
    return existing;
  }

  /// Asks for a theme that is not loaded, or may have changed.
  ThemeLooks? show(String id) {
    _request(id);
    return _touchLook(id);
  }

  /// Listens only to updates of [id] so loading one theme does not rebuild
  /// every other card on the page.
  ValueListenable<ThemeLooks?> watch(String id) {
    final existing = _touchLook(id);
    final notifier = _notifiers.putIfAbsent(
      id,
      () => ValueNotifier<ThemeLooks?>(existing),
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
    await Future<void>.microtask(() {});
    while (_queue.isNotEmpty) {
      final id = _queue.removeAt(0);
      _fresh.add(id);
      try {
        final theme = await core.exportTheme(id: id);
        final source = jsonDecode(theme.json) as Map<String, dynamic>;
        Map<String, dynamic> look(bool dark) =>
            _controller.resolveThemeEditorPreview(source: source, dark: dark);
        final resolved = (light: look(false), dark: look(true));
        _looks.remove(id);
        _looks[id] = resolved;
        while (_looks.length > _maxLooks) {
          String? victim;
          for (final candidate in _looks.keys) {
            if (_notifiers[candidate]?.hasListeners != true) {
              victim = candidate;
              break;
            }
          }
          victim ??= _looks.keys.first;
          _looks.remove(victim);
          _fresh.remove(victim);
          if (_notifiers[victim]?.hasListeners != true) {
            _notifiers.remove(victim)?.dispose();
          }
        }
        _notifiers[id]?.value = resolved;
      } catch (failure) {
        // The card keeps the colours of the summary.
        debugPrint('Theme picture $id failed: ${errorText(failure)}');
      }
    }
    _loading = false;
  }
}

/// A picture of a theme: the candidate window above the 26-key phone keyboard,
/// split diagonally into day (left) and night (right).
class ThemeThumbnail extends StatelessWidget {
  const ThemeThumbnail({
    super.key,
    required this.controller,
    required ThemeSummaryDto this.theme,
  }) : looks = null,
       lightColors = null,
       darkColors = null;

  /// Draws from already-resolved [looks] (or fallback plain colors when
  /// [looks] is null), sharing the exact same layout for the online market.
  const ThemeThumbnail.resolved({
    super.key,
    required this.controller,
    required this.looks,
    this.lightColors = defaultLightColors,
    this.darkColors = defaultDarkColors,
  }) : theme = null;

  final AppController controller;
  final ThemeSummaryDto? theme;
  final ThemeLooks? looks;
  final ThemePreviewColorsDto? lightColors;
  final ThemePreviewColorsDto? darkColors;

  static const _width = 360, _candidates = 96, _keyboard = 200;
  static const ratio = _width / (_candidates + _keyboard);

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
        ),
      );
    }
    return _ThemeThumbnailBody(
      controller: controller,
      looks: looks,
      lightColors: lightColors ?? defaultLightColors,
      darkColors: darkColors ?? defaultDarkColors,
    );
  }
}

const _previewCandidates = <({String text, String comment})>[
  (text: '进', comment: ''),
  (text: '今天', comment: ''),
  (text: '近', comment: ''),
];

/// Plain built-in 26-key layout (360 x 200 key area) with top-row number hints
/// as in the reference, identical across every platform.
const _thumbKeyboardLayout = <String, dynamic>{
  'id': 'keytao.thumb26',
  'height': 200.0,
  'candidateBarHeight': 50.0,
  'horizontalGap': 4.0,
  'verticalGap': 6.0,
  'outerInset': 6.0,
  'rows': <List<Map<String, dynamic>>>[
    [
      {'label': 'q', 'value': 'q', 'hint': '1'},
      {'label': 'w', 'value': 'w', 'hint': '2'},
      {'label': 'e', 'value': 'e', 'hint': '3'},
      {'label': 'r', 'value': 'r', 'hint': '4'},
      {'label': 't', 'value': 't', 'hint': '5'},
      {'label': 'y', 'value': 'y', 'hint': '6'},
      {'label': 'u', 'value': 'u', 'hint': '7'},
      {'label': 'i', 'value': 'i', 'hint': '8'},
      {'label': 'o', 'value': 'o', 'hint': '9'},
      {'label': 'p', 'value': 'p', 'hint': '0'},
    ],
    [
      {'label': 'a', 'value': 'a'},
      {'label': 's', 'value': 's'},
      {'label': 'd', 'value': 'd'},
      {'label': 'f', 'value': 'f'},
      {'label': 'g', 'value': 'g'},
      {'label': 'h', 'value': 'h'},
      {'label': 'j', 'value': 'j'},
      {'label': 'k', 'value': 'k'},
      {'label': 'l', 'value': 'l'},
    ],
    [
      {
        'label': '⇧',
        'weight': 1.3,
        'action': {'type': 'shift'},
      },
      {'label': 'z', 'value': 'z'},
      {'label': 'x', 'value': 'x'},
      {'label': 'c', 'value': 'c'},
      {'label': 'v', 'value': 'v'},
      {'label': 'b', 'value': 'b'},
      {'label': 'n', 'value': 'n'},
      {'label': 'm', 'value': 'm'},
      {
        'label': '⌫',
        'weight': 1.3,
        'action': {'type': 'backspace'},
      },
    ],
    [
      {
        'label': '123',
        'weight': 1.15,
        'action': {'type': 'keyboardMode', 'value': 'numbers'},
      },
      {'label': '，', 'value': '，', 'asciiLabel': ','},
      {
        'label': '空格',
        'weight': 4.2,
        'action': {'type': 'space'},
      },
      {'label': '。', 'value': '。', 'asciiLabel': '.'},
      {
        'label': '换行',
        'asciiLabel': 'Return',
        'weight': 1.3,
        'action': {'type': 'enter'},
      },
    ],
  ],
};

class _ThemeThumbnailBody extends StatefulWidget {
  const _ThemeThumbnailBody({
    required this.controller,
    required this.looks,
    required this.lightColors,
    required this.darkColors,
  });

  final AppController controller;
  final ThemeLooks? looks;
  final ThemePreviewColorsDto lightColors;
  final ThemePreviewColorsDto darkColors;

  @override
  State<_ThemeThumbnailBody> createState() => _ThemeThumbnailBodyState();
}

class _ThemeThumbnailBodyState extends State<_ThemeThumbnailBody> {
  static const _keyboardWidth = 360.0;
  static const _keyboardHeight = 200.0;

  ThemeLooks? _cachedLooks;
  ThemePreviewColorsDto? _cachedLight;
  ThemePreviewColorsDto? _cachedDark;
  SystemFontCatalog? _cachedFontCatalog;
  String? _cachedUserRoot;
  String? _cachedSchemeName;
  int? _cachedBackgroundWidth;
  Widget? _cachedContent;

  Widget _content(int? backgroundCacheWidth) {
    final looks = widget.looks;
    final fontCatalog = SystemFontCatalog.forController(widget.controller);
    final userRoot = widget.controller.info.userRoot;
    final schemeName = keyboardSchemeName(widget.controller);
    if (_cachedContent != null &&
        identical(_cachedLooks, looks) &&
        _cachedLight == widget.lightColors &&
        _cachedDark == widget.darkColors &&
        identical(_cachedFontCatalog, fontCatalog) &&
        _cachedUserRoot == userRoot &&
        _cachedSchemeName == schemeName &&
        _cachedBackgroundWidth == backgroundCacheWidth) {
      return _cachedContent!;
    }
    _cachedLooks = looks;
    _cachedLight = widget.lightColors;
    _cachedDark = widget.darkColors;
    _cachedFontCatalog = fontCatalog;
    _cachedUserRoot = userRoot;
    _cachedSchemeName = schemeName;
    _cachedBackgroundWidth = backgroundCacheWidth;
    return _cachedContent = ExcludeSemantics(
      child: IgnorePointer(
        child: Stack(
          fit: StackFit.expand,
          children: [
            _side(
              looks?.light,
              widget.lightColors,
              dark: false,
              fontCatalog: fontCatalog,
              userRoot: userRoot,
              schemeName: schemeName,
              backgroundCacheWidth: backgroundCacheWidth,
            ),
            ClipPath(
              key: const ValueKey('theme-thumb-night-clip'),
              clipper: const _NightClipper(),
              child: _side(
                looks?.dark,
                widget.darkColors,
                dark: true,
                fontCatalog: fontCatalog,
                userRoot: userRoot,
                schemeName: schemeName,
                backgroundCacheWidth: backgroundCacheWidth,
              ),
            ),
            const CustomPaint(
              key: ValueKey('theme-thumb-slash'),
              painter: _SlashPainter(),
            ),
          ],
        ),
      ),
    );
  }

  @override
  void initState() {
    super.initState();
    widget.controller.appHiddenChanges.addListener(_onHiddenChanged);
  }

  @override
  void didUpdateWidget(covariant _ThemeThumbnailBody oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.appHiddenChanges.removeListener(_onHiddenChanged);
      widget.controller.appHiddenChanges.addListener(_onHiddenChanged);
    }
  }

  @override
  void dispose() {
    widget.controller.appHiddenChanges.removeListener(_onHiddenChanged);
    super.dispose();
  }

  void _onHiddenChanged() {
    if (!mounted) return;
    if (widget.controller.appHidden) {
      _cachedContent = null;
      _cachedLooks = null;
    }
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    if (widget.controller.appHidden) {
      return AspectRatio(
        aspectRatio: ThemeThumbnail.ratio,
        child: _summaryOnly(),
      );
    }
    final dpr = MediaQuery.devicePixelRatioOf(context);
    return AspectRatio(
      aspectRatio: ThemeThumbnail.ratio,
      child: RepaintBoundary(
        child: LayoutBuilder(
          builder: (context, box) => _content(
            themeBackgroundCacheWidth(box.maxWidth, dpr),
          ),
        ),
      ),
    );
  }

  Widget _summaryOnly() => ExcludeSemantics(
    child: IgnorePointer(
      child: Stack(
        fit: StackFit.expand,
        children: [
          _summarySide(widget.lightColors, dark: false),
          ClipPath(
            clipper: const _NightClipper(),
            child: _summarySide(widget.darkColors, dark: true),
          ),
          const CustomPaint(painter: _SlashPainter()),
        ],
      ),
    ),
  );

  Widget _summarySide(ThemePreviewColorsDto colors, {required bool dark}) {
    final palette = AppPalette.resolve(
      dark ? Brightness.dark : Brightness.light,
      glass: false,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          flex: ThemeThumbnail._candidates,
          child: ColoredBox(
            color: palette.stageFill,
            child: Center(
              child: CustomPaint(
                size: const Size(156, 36),
                painter: _CandidateSummaryPainter(colors),
              ),
            ),
          ),
        ),
        Expanded(
          flex: ThemeThumbnail._keyboard,
          child: CustomPaint(painter: _KeyboardSummaryPainter(colors)),
        ),
      ],
    );
  }

  Widget _side(
    Map<String, dynamic>? look,
    ThemePreviewColorsDto colors, {
    required bool dark,
    required SystemFontCatalog fontCatalog,
    required String userRoot,
    required String schemeName,
    required int? backgroundCacheWidth,
  }) {
    final sideKey = dark ? 'dark' : 'light';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          flex: ThemeThumbnail._candidates,
          child: KeyedSubtree(
            key: ValueKey('theme-thumb-upper-$sideKey'),
            child: _candidateHalf(
              look,
              colors,
              dark: dark,
              fontCatalog: fontCatalog,
              userRoot: userRoot,
              backgroundCacheWidth: backgroundCacheWidth,
            ),
          ),
        ),
        Expanded(
          flex: ThemeThumbnail._keyboard,
          child: KeyedSubtree(
            key: ValueKey('theme-thumb-lower-$sideKey'),
            child: _keyboardHalf(
              look,
              colors,
              fontCatalog: fontCatalog,
              userRoot: userRoot,
              schemeName: schemeName,
              backgroundCacheWidth: backgroundCacheWidth,
            ),
          ),
        ),
      ],
    );
  }

  Widget _candidateHalf(
    Map<String, dynamic>? look,
    ThemePreviewColorsDto colors, {
    required bool dark,
    required SystemFontCatalog fontCatalog,
    required String userRoot,
    required int? backgroundCacheWidth,
  }) {
    final palette = AppPalette.resolve(
      dark ? Brightness.dark : Brightness.light,
      glass: false,
    );
    final vertical = (look?['panel'] as Map?)?['orientation'] == 'vertical';
    return ClipRect(
      child: Stack(
        fit: StackFit.expand,
        children: [
          ColoredBox(color: palette.stageFill),
          CustomPaint(painter: StageDots(palette.dots)),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Center(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: look == null
                    ? CustomPaint(
                        key: const ValueKey('theme-thumb-candidate-summary'),
                        size: const Size(156, 36),
                        painter: _CandidateSummaryPainter(colors),
                      )
                    : CandidatePanelPreview(
                        theme: look,
                        userRoot: userRoot,
                        fontCatalog: fontCatalog,
                        showPreedit: false,
                        showNavigation: false,
                        // A column of three would be too small to read.
                        candidateCount: vertical ? 2 : 3,
                        selectedIndex: 1,
                        candidates: _previewCandidates,
                        backgroundCacheWidth: backgroundCacheWidth,
                        repaintBoundary: false,
                      ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _keyboardHalf(
    Map<String, dynamic>? look,
    ThemePreviewColorsDto colors, {
    required SystemFontCatalog fontCatalog,
    required String userRoot,
    required String schemeName,
    required int? backgroundCacheWidth,
  }) {
    if (look == null) {
      return CustomPaint(
        key: const ValueKey('theme-thumb-keyboard-summary'),
        painter: _KeyboardSummaryPainter(colors),
      );
    }
    return ClipRect(
      child: FittedBox(
        fit: BoxFit.contain,
        alignment: Alignment.bottomCenter,
        child: SizedBox(
          width: _keyboardWidth,
          height: _keyboardHeight,
          child: _FontLoadedKeyboard(
            theme: look,
            userRoot: userRoot,
            schemeName: schemeName,
            fontCatalog: fontCatalog,
            backgroundCacheWidth: backgroundCacheWidth,
          ),
        ),
      ),
    );
  }
}

class _FontLoadedKeyboard extends StatelessWidget {
  const _FontLoadedKeyboard({
    required this.theme,
    required this.userRoot,
    required this.schemeName,
    required this.fontCatalog,
    required this.backgroundCacheWidth,
  });

  final Map<String, dynamic> theme;
  final String userRoot;
  final String schemeName;
  final SystemFontCatalog fontCatalog;
  final int? backgroundCacheWidth;

  Widget _keyboard(String? family) => MobileKeyboardPreview(
    theme: theme,
    userRoot: userRoot,
    schemeName: schemeName,
    layoutOverride: _thumbKeyboardLayout,
    previewWidth: _ThemeThumbnailBodyState._keyboardWidth,
    showToolbar: false,
    fullHeight: true,
    fontFamily: family,
    backgroundCacheWidth: backgroundCacheWidth,
    staticPaint: true,
  );

  @override
  Widget build(BuildContext context) {
    final font = theme['font'] as Map<String, dynamic>?;
    final family = font?['effectiveFamily'] as String?;
    final effectiveFile = font?['effectiveFile'] as String?;
    if (family == null || family.isEmpty) return _keyboard(family);
    return ListenableBuilder(
      listenable: fontCatalog,
      builder: (context, _) {
        final load = fontCatalog.load(family, importedFile: effectiveFile);
        if (load == null) return _keyboard(family);
        return FutureBuilder<String?>(
          key: ValueKey((family, effectiveFile, fontCatalog.revision)),
          future: load,
          builder: (context, snapshot) => _keyboard(
            snapshot.data ??
                (fontCatalog.usesFontLoaderFor(
                      family,
                      importedFile: effectiveFile,
                    )
                    ? family
                    : null),
          ),
        );
      },
    );
  }
}

class _NightClipper extends CustomClipper<Path> {
  const _NightClipper();

  static const topX = 0.64;
  static const bottomX = 0.36;

  @override
  Path getClip(Size size) => Path()
    ..moveTo(size.width * topX, 0)
    ..lineTo(size.width, 0)
    ..lineTo(size.width, size.height)
    ..lineTo(size.width * bottomX, size.height)
    ..close();

  @override
  bool shouldReclip(_NightClipper oldClipper) => false;
}

class _SlashPainter extends CustomPainter {
  const _SlashPainter();

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawLine(
      Offset(size.width * _NightClipper.topX, 0),
      Offset(size.width * _NightClipper.bottomX, size.height),
      Paint()
        ..color = const Color.fromRGBO(255, 255, 255, 0.85)
        ..strokeWidth = 1.5
        ..isAntiAlias = true,
    );
  }

  @override
  bool shouldRepaint(_SlashPainter oldDelegate) => false;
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
      const Radius.circular(9),
    );
    canvas.drawRRect(outer, Paint()..color = bg);
    canvas.drawRRect(
      outer.deflate(0.5),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..color = fg.withValues(alpha: 0.16),
    );
    const pad = 5.0;
    const gap = 5.0;
    final itemW = (size.width - pad * 2 - gap * 2) / 3;
    final itemH = size.height - pad * 2;
    for (var i = 0; i < 3; i++) {
      final selected = i == 1;
      final left = pad + i * (itemW + gap);
      final rect = Rect.fromLTWH(left, pad, itemW, itemH);
      if (selected) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(rect, const Radius.circular(6)),
          Paint()..color = accent.withValues(alpha: 0.24),
        );
      }
      final barColor = (selected ? accent : fg).withValues(
        alpha: selected ? 0.9 : 0.55,
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromCenter(
            center: rect.center,
            width: itemW * 0.62,
            height: 7,
          ),
          const Radius.circular(3.5),
        ),
        Paint()..color = barColor,
      );
    }
  }

  @override
  bool shouldRepaint(_CandidateSummaryPainter old) => colors != old.colors;
}

class _KeyboardSummaryPainter extends CustomPainter {
  const _KeyboardSummaryPainter(this.colors);
  final ThemePreviewColorsDto colors;

  static const _rowWeights = <List<double>>[
    [1, 1, 1, 1, 1, 1, 1, 1, 1, 1],
    [1, 1, 1, 1, 1, 1, 1, 1, 1],
    [1.3, 1, 1, 1, 1, 1, 1, 1, 1.3],
    [1.15, 1, 4.2, 1, 1.3],
  ];

  @override
  void paint(Canvas canvas, Size size) {
    final bg = _hex(colors.background);
    final fg = _hex(colors.foreground);
    final accent = _hex(colors.accent);
    canvas.drawRect(Offset.zero & size, Paint()..color = bg);

    const w = _ThemeThumbnailBodyState._keyboardWidth;
    const h = _ThemeThumbnailBodyState._keyboardHeight;
    canvas.save();
    canvas.scale(size.width / w, size.height / h);

    const outerInset = 6.0;
    const hGap = 4.0;
    const vGap = 6.0;
    const keyH = (h - 4 * vGap) / 4;
    const maxRowW = w - 2 * outerInset;
    const refUnitW = (maxRowW - hGap * 9) / 10;

    final charPaint = Paint()..color = fg.withValues(alpha: 0.10);
    final fnPaint = Paint()..color = fg.withValues(alpha: 0.18);
    final accentPaint = Paint()..color = accent;

    for (var rowIdx = 0; rowIdx < _rowWeights.length; rowIdx++) {
      final weights = _rowWeights[rowIdx];
      final sumW = weights.reduce((a, b) => a + b);
      final gapW = hGap * (weights.length - 1);
      final rowW = rowIdx == 1
          ? math.min(maxRowW, refUnitW * sumW + gapW)
          : maxRowW;
      final unitW = (rowW - gapW) / sumW;
      var x = (w - rowW) / 2;
      final y = rowIdx * (keyH + vGap);
      for (var col = 0; col < weights.length; col++) {
        final kw = unitW * weights[col];
        final isEnter = rowIdx == 3 && col == weights.length - 1;
        final isFn =
            (rowIdx == 2 && (col == 0 || col == weights.length - 1)) ||
            (rowIdx == 3 && col == 0);
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(x, y, kw, keyH),
            const Radius.circular(6),
          ),
          isEnter
              ? accentPaint
              : isFn
              ? fnPaint
              : charPaint,
        );
        x += kw + hGap;
      }
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_KeyboardSummaryPainter old) => colors != old.colors;
}

/// #RRGGBB or #RRGGBBAA, as in the summary of a theme.
Color _hex(String text) {
  final hex = text.startsWith('#') ? text.substring(1) : text;
  final value = int.tryParse(hex, radix: 16) ?? 0;
  return hex.length <= 6
      ? Color(0xFF000000 | value)
      : Color(((value & 0xff) << 24) | (value >> 8));
}
