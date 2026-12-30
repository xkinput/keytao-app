import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../theme.dart';
import '../../theme_ink_text.dart';
import '../settings/switch_keys.dart';
import '../skin/candidate_panel_preview.dart';
import '../skin/system_font_picker.dart';
import '../skin/theme_background_preview.dart';
import 'showcase_specs.dart';

/// Defensive view over the resolved input theme map so malformed user themes
/// and image themes never throw when painting the showcase mockups.
class ShowcaseThemeTokens {
  const ShowcaseThemeTokens({
    required this.raw,
    required this.canRenderMobileKeyboard,
    required this.fontFamily,
    required this.panelColor,
    required this.panelBorderColor,
    required this.panelBorderWidth,
    required this.panelRadius,
    required this.panelShadow,
    required this.panelBackdrop,
    required this.candFg,
    required this.candLabel,
    required this.candComment,
    required this.candSelBg,
    required this.candSelGradient,
    required this.candSelFg,
    required this.candRadius,
    required this.enterFill,
    required this.enterGradient,
    required this.enterFg,
    required this.enterRadius,
    required this.sheetBg,
    required this.sheetGradient,
    required this.sheetImage,
    required this.sheetFg,
    required this.toolFg,
    required this.keyFill,
    required this.keyGradient,
    required this.keyRadius,
  });

  final Map<String, dynamic>? raw;
  final bool canRenderMobileKeyboard;
  final String? fontFamily;
  final Color panelColor;
  final Color panelBorderColor;
  final double panelBorderWidth;
  final double panelRadius;
  final List<BoxShadow> panelShadow;
  final Widget? panelBackdrop;
  final Color candFg;
  final Color candLabel;
  final Color candComment;
  final Color candSelBg;
  final LinearGradient? candSelGradient;
  final Color candSelFg;
  final double candRadius;
  final Color enterFill;
  final LinearGradient? enterGradient;
  final Color enterFg;
  final double enterRadius;
  final Color sheetBg;
  final LinearGradient? sheetGradient;
  final Widget? sheetImage;
  final Color sheetFg;
  final Color toolFg;
  final Color keyFill;
  final LinearGradient? keyGradient;
  final double keyRadius;

  static Map<String, dynamic>? resolveRaw(
    BuildContext context,
    AppController controller,
  ) {
    final settings = controller.uiSettings;
    final scheme = settings?.colorScheme ?? UiColorSchemeDto.auto;
    final accent =
        settings?.accentColor ??
        '#${(AppPalette.accent.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0')}';
    final rawSize = settings?.fontSize ?? 18.0;
    final fontSize = rawSize.isFinite ? rawSize.clamp(10.0, 48.0) : 18.0;
    try {
      return controller.cachedCandidatePanelPreview(
        colorScheme: scheme,
        accentColor: accent,
        cornerRadius: settings?.cornerRadius,
        backgroundColor: settings?.backgroundColor ?? '',
        fontSize: fontSize,
        systemDark: MediaQuery.platformBrightnessOf(context) == Brightness.dark,
      );
    } catch (_) {
      return null;
    }
  }

  factory ShowcaseThemeTokens.fromResolved(
    Map<String, dynamic>? theme, {
    required AppPalette palette,
    required String? userRoot,
    double devicePixelRatio = 1.0,
  }) {
    final panel = _map(theme?['panel']);
    final cand = _map(theme?['candidate']);
    final font = _map(theme?['font']);
    final mobile = _map(theme?['mobile']);
    final keyboard = _map(mobile?['keyboard']);
    final baseKey = _map(keyboard?['key']);
    final keyTypes = _map(keyboard?['keyTypes']);
    final fnKey = _map(keyTypes?['function']);
    final enterKey = _map(keyTypes?['enter']);
    final toolbar = _map(keyboard?['toolbar']);

    final mergedEnter = <String, dynamic>{...?baseKey, ...?fnKey, ...?enterKey};

    final panelBg = _rgba(panel?['background']) ?? palette.surface;
    final panelBorder = _rgba(panel?['borderColor']) ?? palette.hairline;
    final panelBorderW = _finiteDouble(
      panel?['borderWidth'],
      1.0,
    ).clamp(0.0, 4.0);
    final panelR = _finiteDouble(panel?['cornerRadius'], 12.0).clamp(0.0, 14.0);
    final shadowStyle = _map(panel?['shadowStyle']);
    final panelShadow = panel?['shadow'] == false
        ? const <BoxShadow>[]
        : shadowStyle != null
        ? [
            BoxShadow(
              color:
                  _rgba(shadowStyle['color']) ??
                  const Color(0xFF000000).withValues(alpha: 0.16),
              blurRadius: _finiteDouble(
                shadowStyle['blurRadius'],
                16.0,
              ).clamp(0.0, 32.0),
              offset: Offset(
                0,
                _finiteDouble(shadowStyle['offsetY'], 8.0).clamp(-16.0, 24.0),
              ),
            ),
          ]
        : [
            BoxShadow(
              color: const Color(0xFF000000).withValues(alpha: 0.16),
              blurRadius: 16,
              offset: const Offset(0, 8),
            ),
          ];

    final showcaseCacheWidth = themeBackgroundCacheWidth(
      360.0,
      devicePixelRatio,
    );
    final showcasePanelCacheHeight = themeBackgroundCacheHeight(
      120.0,
      devicePixelRatio,
    );
    final showcaseSheetCacheHeight = themeBackgroundCacheHeight(
      240.0,
      devicePixelRatio,
    );
    final panelBackdrop = themePreviewPanelBackdrop(
      userRoot,
      panel?['backgroundImage'],
      panelBg,
      panel?['material'],
      cacheWidth: showcaseCacheWidth,
      cacheHeight: showcasePanelCacheHeight,
    );

    final candFg = _rgba(cand?['foreground']) ?? palette.ink;
    final candLabel = _rgba(cand?['labelColor']) ?? palette.accentUi;
    final candComment = _rgba(cand?['commentColor']) ?? palette.muted;
    final candSelBg = _rgba(cand?['selectedBackground']) ?? palette.accentSoft;
    final candSelGrad = _gradient(
      cand?['selectedBackgroundGradient'],
      cand?['selectedBackgroundGradientAngle'],
    );
    final candSelFg = _rgba(cand?['selectedForeground']) ?? palette.ink;
    final candR = _finiteDouble(cand?['cornerRadius'], 8.0).clamp(0.0, 10.0);

    final enterFill = _rgba(mergedEnter['background']) ?? AppPalette.accent;
    final enterGrad = _gradient(
      mergedEnter['backgroundGradient'],
      mergedEnter['backgroundGradientAngle'],
    );
    final enterFg = _rgba(mergedEnter['foreground']) ?? AppPalette.onAccent;
    final enterR = _finiteDouble(
      mergedEnter['cornerRadius'],
      8.0,
    ).clamp(0.0, 10.0);

    final sheetBg = _rgba(keyboard?['background']) ?? palette.surface;
    final sheetGrad = _gradient(
      keyboard?['backgroundGradient'],
      keyboard?['backgroundGradientAngle'],
    );
    final sheetImage = themePreviewImage(
      userRoot,
      keyboard?['backgroundImage'],
      sheetBg,
      cacheWidth: showcaseCacheWidth,
      cacheHeight: showcaseSheetCacheHeight,
    );
    final sheetFg = _rgba(baseKey?['foreground']) ?? palette.ink;
    final toolFg = _rgba(toolbar?['foreground']) ?? sheetFg;
    final keyFill = _rgba(baseKey?['background']) ?? palette.controlSurface;
    final keyGrad = _gradient(
      baseKey?['backgroundGradient'],
      baseKey?['backgroundGradientAngle'],
    );
    final keyR = _finiteDouble(baseKey?['cornerRadius'], 10.0).clamp(0.0, 12.0);

    final rawFamily = font?['effectiveFamily'];
    final fontFamily = rawFamily is String && rawFamily.trim().isNotEmpty
        ? rawFamily
        : null;

    return ShowcaseThemeTokens(
      raw: theme,
      canRenderMobileKeyboard: _isRenderableMobileTheme(theme),
      fontFamily: fontFamily,
      panelColor: panelBg,
      panelBorderColor: panelBorder,
      panelBorderWidth: panelBorderW,
      panelRadius: panelR,
      panelShadow: panelShadow,
      panelBackdrop: panelBackdrop,
      candFg: candFg,
      candLabel: candLabel,
      candComment: candComment,
      candSelBg: candSelBg,
      candSelGradient: candSelGrad,
      candSelFg: candSelFg,
      candRadius: candR,
      enterFill: enterFill,
      enterGradient: enterGrad,
      enterFg: enterFg,
      enterRadius: enterR,
      sheetBg: sheetBg,
      sheetGradient: sheetGrad,
      sheetImage: sheetImage,
      sheetFg: sheetFg,
      toolFg: toolFg,
      keyFill: keyFill,
      keyGradient: keyGrad,
      keyRadius: keyR,
    );
  }

  static Map<String, dynamic>? _map(Object? value) =>
      value is Map<String, dynamic>
      ? value
      : value is Map
      ? Map<String, dynamic>.from(value)
      : null;

  static double _finiteDouble(Object? value, double fallback) {
    if (value is num && value.isFinite) return value.toDouble();
    return fallback;
  }

  static Color? _rgba(Object? value) {
    final map = _map(value);
    if (map == null) return null;
    final a = map['alpha'], r = map['red'], g = map['green'], b = map['blue'];
    if (a is! num || r is! num || g is! num || b is! num) return null;
    if (!a.isFinite || !r.isFinite || !g.isFinite || !b.isFinite) return null;
    return Color.fromARGB(
      a.round().clamp(0, 255),
      r.round().clamp(0, 255),
      g.round().clamp(0, 255),
      b.round().clamp(0, 255),
    );
  }

  static LinearGradient? _gradient(Object? stops, Object? angle) {
    if (stops is! List || stops.length < 2) return null;
    final colors = <Color>[];
    for (final stop in stops) {
      final color = _rgba(stop);
      if (color == null) return null;
      colors.add(color);
    }
    final deg = _finiteDouble(angle, 180.0);
    final rad = deg * math.pi / 180.0;
    final dx = math.sin(rad);
    final dy = -math.cos(rad);
    return LinearGradient(
      begin: Alignment(-dx, -dy),
      end: Alignment(dx, dy),
      colors: colors,
    );
  }

  /// Guards [CandidatePanelPreview] / `MobileKeyboardPreview` against missing
  /// nested maps or corrupt values from hand-edited themes.
  static bool _isRenderableMobileTheme(Map<String, dynamic>? theme) {
    if (theme == null) return false;
    final font = _map(theme['font']);
    final mobile = _map(theme['mobile']);
    final keyboard = _map(mobile?['keyboard']);
    final candidateBar = _map(mobile?['candidateBar']);
    final toolbar = _map(keyboard?['toolbar']);
    final keyTypes = _map(keyboard?['keyTypes']);
    final keyClasses = _map(keyboard?['keyClasses']);
    final keyStates = _map(keyboard?['keyStates']);
    final baseKey = _map(keyboard?['key']);
    final modeHint = _map(theme['modeHint']);
    if (font == null ||
        keyboard == null ||
        candidateBar == null ||
        toolbar == null ||
        keyTypes == null ||
        keyClasses == null ||
        keyStates == null ||
        baseKey == null ||
        modeHint == null) {
      return false;
    }
    for (final role in const [
      'character',
      'function',
      'space',
      'enter',
      'backspace',
      'shift',
    ]) {
      final style = _map(keyTypes[role]);
      if (style == null || !_validKeyStyleOverrides(style)) return false;
    }
    for (final name in const ['accent']) {
      final style = _map(keyClasses[name]);
      if (style == null || !_validKeyStyleOverrides(style)) return false;
    }
    for (final name in const ['selected', 'shiftOn']) {
      final style = _map(keyStates[name]);
      if (style == null || !_validKeyStyleOverrides(style)) return false;
    }
    for (final container in [keyboard['keyRows'], keyboard['keyIds']]) {
      if (container == null) continue;
      final map = _map(container);
      if (map == null) return false;
      for (final entry in map.values) {
        final style = _map(entry);
        if (style == null || !_validKeyStyleOverrides(style)) return false;
      }
    }
    const requiredColors = [
      'background',
      'foreground',
      'hintForeground',
      'pressedBackground',
      'pressedForeground',
      'borderColor',
      'shadowColor',
    ];
    for (final name in requiredColors) {
      if (_rgba(baseKey[name]) == null) return false;
    }
    if (!_validPositiveNum(baseKey['fontScale']) ||
        !_validPositiveNum(baseKey['hintFontScale']) ||
        !_validNonNegNum(baseKey['borderWidth']) ||
        !_validNonNegNum(baseKey['cornerRadius']) ||
        !_validFiniteNum(baseKey['shadowOffsetY']) ||
        !_validKeyStyleOverrides(baseKey)) {
      return false;
    }
    if (theme['ui'] != null && _map(theme['ui']) == null) return false;
    if (font['effectiveFamily'] != null && font['effectiveFamily'] is! String) {
      return false;
    }
    if (modeHint['englishText'] != null && modeHint['englishText'] is! String) {
      return false;
    }
    if (modeHint['chineseText'] != null && modeHint['chineseText'] is! String) {
      return false;
    }
    if (_rgba(keyboard['background']) == null ||
        !_validGradientField(keyboard['backgroundGradient'])) {
      return false;
    }
    if (keyboard['backgroundGradientAngle'] != null &&
        !_validFiniteNum(keyboard['backgroundGradientAngle'])) {
      return false;
    }
    if (keyboard['backgroundImage'] != null &&
        keyboard['backgroundImage'] is! String) {
      return false;
    }
    if (keyboard['backgroundOpacity'] != null) {
      final op = keyboard['backgroundOpacity'];
      if (op is! num || !op.isFinite || op < 0 || op > 1) return false;
    }
    for (final name in const [
      'background',
      'foreground',
      'buttonBackground',
      'activeBackground',
      'buttonBorderColor',
      'activeBorderColor',
      'selectedBackground',
      'selectedForeground',
      'pressedBackground',
    ]) {
      if (_rgba(toolbar[name]) == null) return false;
    }
    if (!_validNonNegNum(toolbar['buttonBorderWidth']) ||
        !_validNonNegNum(toolbar['buttonCornerRadius'])) {
      return false;
    }
    for (final name in const [
      'background',
      'foreground',
      'labelColor',
      'commentColor',
      'itemBackground',
      'selectedBackground',
      'selectedForeground',
      'selectedLabelColor',
      'selectedCommentColor',
      'borderColor',
      'selectedBorderColor',
      'expandedBackground',
    ]) {
      if (_rgba(candidateBar[name]) == null) return false;
    }
    if (!_validPositiveNum(candidateBar['fontScale']) ||
        !_validNonNegNum(candidateBar['cornerRadius']) ||
        !_validNonNegNum(candidateBar['paddingX']) ||
        !_validNonNegNum(candidateBar['inlineGap']) ||
        !_validNonNegNum(candidateBar['borderWidth']) ||
        !_validNonNegNum(candidateBar['selectedBorderWidth']) ||
        candidateBar['showComment'] is! bool) {
      return false;
    }
    if (candidateBar['selectedIndicatorColor'] != null &&
        _rgba(candidateBar['selectedIndicatorColor']) == null) {
      return false;
    }
    if (candidateBar['commentFontSize'] != null &&
        !_validPositiveNum(candidateBar['commentFontSize'])) {
      return false;
    }
    return true;
  }

  static bool _validFiniteNum(Object? value) => value is num && value.isFinite;

  static bool _validNonNegNum(Object? value) =>
      value is num && value.isFinite && value >= 0;

  static bool _validPositiveNum(Object? value) =>
      value is num && value.isFinite && value > 0;

  static bool _validGradientField(Object? value) {
    if (value == null) return true;
    if (value is! List) return false;
    if (value.isEmpty) return true;
    for (final stop in value) {
      if (_rgba(stop) == null) return false;
    }
    return true;
  }

  static bool _validKeyStyleOverrides(Map<String, dynamic> style) {
    const colorKeys = [
      'background',
      'foreground',
      'hintForeground',
      'swipeHintForeground',
      'pressedBackground',
      'pressedForeground',
      'borderColor',
      'shadowColor',
      'pressedShadowColor',
      'highlightColor',
    ];
    for (final key in colorKeys) {
      if (style.containsKey(key) && _rgba(style[key]) == null) return false;
    }
    for (final key in const ['fontScale', 'hintFontScale']) {
      if (style.containsKey(key) && !_validPositiveNum(style[key])) {
        return false;
      }
    }
    for (final key in const [
      'borderWidth',
      'cornerRadius',
      'shadowBlur',
      'highlightBlur',
    ]) {
      if (style.containsKey(key) && !_validNonNegNum(style[key])) return false;
    }
    for (final key in const [
      'shadowOffsetX',
      'shadowOffsetY',
      'highlightOffsetX',
      'highlightOffsetY',
    ]) {
      if (style.containsKey(key) && !_validFiniteNum(style[key])) return false;
    }
    if (style.containsKey('backgroundGradient') &&
        !_validGradientField(style['backgroundGradient'])) {
      return false;
    }
    if (style['backgroundGradientAngle'] != null &&
        !_validFiniteNum(style['backgroundGradientAngle'])) {
      return false;
    }
    if (style['swipeHintVisible'] != null &&
        style['swipeHintVisible'] is! bool) {
      return false;
    }
    return true;
  }
}

/// Renders one desktop (`500×146`) or mobile (`390×386`) demo scene.
class ShowcaseDemoScene extends StatelessWidget {
  const ShowcaseDemoScene({
    super.key,
    required this.controller,
    required this.spec,
    required this.step,
    required this.tokens,
    required this.animate,
  });

  final AppController controller;
  final ShowcaseFeatureSpec spec;
  final int step;
  final ShowcaseThemeTokens tokens;

  /// True only while the showcase is actively playing (not paused, covered,
  /// off-screen, backgrounded, or under reduced motion).
  final bool animate;

  static const _formalResult = '会议时间已调整至明天下午三点，请知悉。';
  static const _mobileSource = '麻烦尽快帮我看下这个';
  static const _mobileResult = '烦请您尽快协助查看此项内容，谢谢。';

  @override
  Widget build(BuildContext context) {
    // Fixed-size graphic scaled by PreviewStage; ignore user text scaling
    // inside the mock canvas so proportions stay exact at 1.5x scale.
    return MediaQuery.withNoTextScaling(
      child: switch (spec.demo) {
        ShowcaseDemoKind.desktopPredict => _desktopFrame(
          context,
          _desktopPredict(context),
        ),
        ShowcaseDemoKind.desktopCorrection => _desktopFrame(
          context,
          _desktopCorrection(context),
        ),
        ShowcaseDemoKind.desktopPreeditCorrection => _desktopFrame(
          context,
          _desktopPreeditCorrection(context),
        ),
        ShowcaseDemoKind.desktopAssistant => _desktopFrame(
          context,
          _desktopAssistant(context),
        ),
        ShowcaseDemoKind.mobileLiveTranslate => _mobileFrame(
          context,
          _mobileLiveTranslate(context),
        ),
        ShowcaseDemoKind.mobileTransform => _mobileFrame(
          context,
          _mobileTransform(context),
        ),
        ShowcaseDemoKind.mobilePredict => _mobileFrame(
          context,
          _mobilePredict(context),
        ),
        ShowcaseDemoKind.mobileCorrection => _mobileFrame(
          context,
          _mobileCorrection(context),
        ),
      },
    );
  }

  TextStyle _inputTextStyle(
    BuildContext context, {
    required double size,
    double? height,
    FontWeight weight = FontWeight.w400,
    Color? color,
  }) => DefaultTextStyle.of(context).style.copyWith(
    fontFamily: tokens.fontFamily ?? DefaultTextStyle.of(context).style.fontFamily,
    fontFamilyFallback: appFontFallback(context),
    fontSize: size,
    height: height,
    fontWeight: weight,
    color: color ?? tokens.candFg,
    decoration: TextDecoration.none,
    leadingDistribution: TextLeadingDistribution.even,
  );

  // ---------- Desktop scenes (500 x 146) ----------

  Widget _desktopFrame(BuildContext context, List<Widget> children) => SizedBox(
    width: 500,
    height: 146,
    child: Column(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8,
      children: children,
    ),
  );

  List<Widget> _desktopPredict(BuildContext context) {
    final committed = step == 3;
    return [
      _editor(
        context,
        spans: [
          const TextSpan(text: '今天天气'),
          if (committed) _goodSpan(context, '真不错'),
          _caretSpan(context),
        ],
        tag: committed ? 'Tab 已上屏' : null,
        tagDone: true,
      ),
      _floatSlot(
        64,
        switch (step) {
          1 => _cloud(context),
          2 => _cloud(
            context,
            showTab: true,
            child: _chips(context, const ['1 真不错', '2 挺好的', '3 有点冷']),
          ),
          _ => null,
        },
      ),
    ];
  }

  List<Widget> _desktopCorrection(BuildContext context) {
    final fixed = step == 3;
    return [
      _floatSlot(
        104,
        switch (step) {
          1 => _cloud(context),
          2 => _cloud(
            context,
            showTab: true,
            child: _fixChip(context, '格试', '格式'),
          ),
          _ => null,
        },
      ),
      _editor(
        context,
        spans: [
          const TextSpan(text: '这个接口的返回'),
          fixed ? _goodSpan(context, '格式') : _wrongSpan(context, '格试'),
          const TextSpan(text: '不太对'),
          _caretSpan(context),
        ],
        tag: fixed ? '已修复' : null,
        tagDone: true,
      ),
    ];
  }

  List<Widget> _desktopPreeditCorrection(BuildContext context) {
    final fixed = step == 3;
    return [
      _floatSlot(
        40,
        switch (step) {
          1 => _cloud(context),
          2 => _cloud(
            context,
            showTab: true,
            child: _fixChip(context, 'Documetn', 'Document'),
          ),
          _ => null,
        },
      ),
      _editor(
        context,
        spans: [
          const TextSpan(text: '打开 '),
          fixed
              ? _goodSpan(context, 'Document')
              : _underlineSpan(context, 'Documetn'),
          _caretSpan(context),
        ],
        tag: fixed ? 'Tab 修正' : '预编辑中',
        tagDone: fixed,
      ),
    ];
  }

  List<Widget> _desktopAssistant(BuildContext context) {
    final isMacOs = controller.info.platform == BridgePlatform.macOs;
    if (isMacOs) {
      final assistantTag =
          aiShortcutCompactLabel(
            controller.desktopAiAssistantHotkey,
            isMacOs: true,
          ) ??
          '输入法菜单';
      return switch (step) {
        0 => [
          _editor(
            context,
            spans: [_markSpan(context, '明天开会改到下午三点'), _caretSpan(context)],
            tag: assistantTag,
          ),
          const SizedBox(height: 76),
        ],
        1 => [
          _editor(context, spans: [_markSpan(context, '明天开会改到下午三点')]),
          _assistPanel(
            context,
            header: 'AI 润色与翻译 · 润色（正式）',
            body: _waitLine(context, '正在按「正式」风格改写…'),
          ),
        ],
        2 => [
          _editor(context, spans: [_markSpan(context, '明天开会改到下午三点')]),
          _assistPanel(
            context,
            header: 'AI 润色与翻译 · 正式',
            body: Expanded(
              child: ThemeInkText(
                _formalResult,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                overrideHeight: 24,
                style: _inputTextStyle(context, size: 15, height: 24 / 15),
              ),
            ),
            action: _actionPill(context, '替换原文'),
          ),
        ],
        _ => [
          _editor(
            context,
            spans: [_goodSpan(context, _formalResult), _caretSpan(context)],
            tag: '已替换',
            tagDone: true,
          ),
          const SizedBox(height: 76),
        ],
      };
    }

    return switch (step) {
      0 => [_trayMenu(context)],
      1 => [
        _editor(
          context,
          spans: [const TextSpan(text: '明天开会改到下午三点'), _caretSpan(context)],
        ),
        _assistPanel(
          context,
          header: 'AI 润色与翻译 · 润色（正式）',
          body: _waitLine(context, '正在按「正式」风格改写…'),
        ),
      ],
      2 => [
        _editor(context, spans: const [TextSpan(text: '明天开会改到下午三点')]),
        _assistPanel(
          context,
          header: 'AI 润色与翻译 · 正式',
          body: Expanded(
            child: ThemeInkText(
              _formalResult,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              overrideHeight: 24,
              style: _inputTextStyle(context, size: 15, height: 24 / 15),
            ),
          ),
          action: _actionPill(context, '复制结果'),
        ),
      ],
      _ => [
        _editor(context, spans: const [TextSpan(text: '明天开会改到下午三点')]),
        _assistPanel(
          context,
          header: 'AI 润色与翻译 · 正式',
          body: Expanded(
            child: ThemeInkText(
              _formalResult,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              overrideHeight: 24,
              style: _inputTextStyle(context, size: 15, height: 24 / 15),
            ),
          ),
          action: _actionPill(context, '已复制'),
        ),
      ],
    };
  }

  // ---------- Phone scenes (390 x 386) ----------

  Widget _mobileFrame(BuildContext context, List<Widget> children) {
    final palette = AppPalette.of(context);
    // PreviewStage.keyboard passes a tight minWidth equal to the stage width
    // (e.g. 636 at 700 wide). Center(widthFactor: 1) keeps the phone mockup at
    // its true 390 x 386 ratio instead of stretching horizontally.
    return Center(
      widthFactor: 1,
      child: Container(
        width: 390,
        height: 386,
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: palette.controlSurface,
          borderRadius: BorderRadius.circular(16),
        ),
        child: Stack(children: children),
      ),
    );
  }

  List<Widget> _mobileLiveTranslate(BuildContext context) {
    final palette = AppPalette.of(context);
    final editorSpans = switch (step) {
      0 => [
        TextSpan(
          text: '输入消息',
          style: TextStyle(color: palette.muted),
        ),
      ],
      1 || 2 => [const TextSpan(text: '明天下午三点开会'), _caretSpan(context)],
      _ => [
        _goodSpan(context, 'Meeting at 3 PM tomorrow.'),
        _caretSpan(context),
      ],
    };
    return [
      _phoneEditorPosition(
        _editor(
          context,
          phone: true,
          spans: editorSpans,
          tag: step == 3 ? '已替换' : null,
          tagDone: true,
        ),
      ),
      if (step == 1 || step == 2)
        _phoneStripPosition(
          _themeSurface(
            context,
            height: 38,
            expandWidth: true,
            alignment: Alignment.centerLeft,
            padding: const EdgeInsets.symmetric(horizontal: 5),
            child: Row(
              spacing: 4,
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 9,
                    vertical: 3,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 2,
                    children: [
                      ThemeInkText(
                        '译',
                        overrideHeight: 24,
                        style: _inputTextStyle(
                          context,
                          size: 17,
                          height: 24 / 17,
                          weight: FontWeight.w500,
                          color: tokens.candComment,
                        ),
                      ),
                      Icon(
                        AppIcons.arrowRight,
                        size: 15,
                        color: tokens.candComment,
                      ),
                      ThemeInkText(
                        'EN',
                        overrideHeight: 24,
                        style: _inputTextStyle(
                          context,
                          size: 17,
                          height: 24 / 17,
                          weight: FontWeight.w500,
                          color: tokens.candComment,
                        ),
                      ),
                      Icon(
                        AppIcons.chevronDown,
                        size: 15,
                        color: tokens.candComment,
                      ),
                    ],
                  ),
                ),
                if (step == 1)
                  Expanded(child: _waitLine(context, '正在译为英语…'))
                else ...[
                  Expanded(
                    child: ThemeInkText(
                      'Meeting at 3 PM tomorrow.',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      overrideHeight: 24,
                      style: _inputTextStyle(
                        context,
                        size: 14,
                        height: 24 / 14,
                      ),
                    ),
                  ),
                  _actionPill(context, '替换上屏'),
                ],
              ],
            ),
          ),
        ),
      _phoneKeyboard(context),
    ];
  }

  List<Widget> _mobileTransform(BuildContext context) {
    final done = step == 3;
    return [
      _phoneEditorPosition(
        _editor(
          context,
          phone: true,
          spans: [
            done
                ? _goodSpan(context, _mobileResult)
                : const TextSpan(text: _mobileSource),
            _caretSpan(context),
          ],
          tag: done ? '已替换' : null,
          tagDone: true,
        ),
      ),
      if (step == 0 || step == 3)
        _phoneKeyboard(context)
      else
        Positioned(
          left: 0,
          right: 0,
          top: 106,
          bottom: 0,
          child: _phoneSheet(
            context,
            step == 1
                ? Align(
                    alignment: Alignment.topLeft,
                    child: _waitLine(
                      context,
                      '正在按「正式」风格润色…',
                      textColor: tokens.sheetFg,
                    ),
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    spacing: 12,
                    children: [
                      ThemeInkText(
                        _mobileResult,
                        maxLines: null,
                        style: _inputTextStyle(
                          context,
                          size: 16,
                          height: 24 / 16,
                          color: tokens.sheetFg,
                        ),
                      ),
                      Align(
                        alignment: Alignment.centerRight,
                        child: _actionPill(context, '替换原文', sheet: true),
                      ),
                    ],
                  ),
          ),
        ),
    ];
  }

  List<Widget> _mobilePredict(BuildContext context) {
    final done = step == 3;
    return [
      _phoneEditorPosition(
        _editor(
          context,
          phone: true,
          spans: [
            const TextSpan(text: '周末去'),
            if (done) _goodSpan(context, '露营'),
            _caretSpan(context),
          ],
          tag: done ? '已补全' : null,
          tagDone: true,
        ),
      ),
      if (step == 1 || step == 2)
        _phoneStripPosition(
          _themeSurface(
            context,
            height: 38,
            expandWidth: true,
            alignment: Alignment.centerLeft,
            padding: const EdgeInsets.symmetric(horizontal: 5),
            child: Row(
              spacing: 4,
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  child: _sparkle(busy: step == 1),
                ),
                if (step == 2)
                  Flexible(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: _chips(
                        context,
                        const ['哪玩', '露营', '看电影'],
                        selectedIndex: 1,
                        phone: true,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      _phoneKeyboard(context),
    ];
  }

  List<Widget> _mobileCorrection(BuildContext context) {
    final done = step == 3;
    return [
      _phoneEditorPosition(
        _editor(
          context,
          phone: true,
          spans: [
            const TextSpan(text: '我今天去'),
            done
                ? _goodSpan(context, '吃饭')
                : _wrongSpan(context, '吃反', phone: true),
            _caretSpan(context),
          ],
          tag: done ? '已修复' : null,
          tagDone: true,
        ),
      ),
      if (step == 1 || step == 2)
        _phoneStripPosition(
          _themeSurface(
            context,
            height: 38,
            expandWidth: true,
            alignment: Alignment.centerLeft,
            padding: const EdgeInsets.symmetric(horizontal: 5),
            child: Row(
              spacing: 4,
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  child: _sparkle(busy: step == 1),
                ),
                if (step == 2) _fixChip(context, '吃反', '吃饭', phone: true),
              ],
            ),
          ),
        ),
      _phoneKeyboard(context),
    ];
  }

  Widget _phoneEditorPosition(Widget child) =>
      Positioned(left: 10, right: 10, top: 10, child: child);

  Widget _phoneStripPosition(Widget child) =>
      Positioned(left: 9, right: 9, top: 62, height: 38, child: child);

  Widget _phoneKeyboard(BuildContext context) {
    final c = controller;
    final raw = tokens.raw;
    if (raw == null || !tokens.canRenderMobileKeyboard) {
      return Positioned(
        left: 0,
        right: 0,
        top: 106,
        bottom: 0,
        child: _fallbackKeyboard(context),
      );
    }
    final keyboard = c.isMobile
        ? null
        : c.keyboards.where((k) => k.current).firstOrNull ??
              c.keyboards.firstOrNull;
    final schemeName =
        c.currentSchemaName ??
        c.installedPackageFor(c.activeSchemeKey)?.displayName ??
        schemeDisplayName(c.activeSchemeKey);
    final rawSettings = c.androidSettings;
    final previewSettings = rawSettings == null
        ? null
        : AndroidImeInputSettingsDto(
            hapticsEnabled: rawSettings.hapticsEnabled,
            hapticIntensity: rawSettings.hapticIntensity,
            enterKeyBehavior: rawSettings.enterKeyBehavior,
            keyPreviewEnabled: rawSettings.keyPreviewEnabled,
            longPressDelayMs: rawSettings.longPressDelayMs,
            keyboardHeightScale: 100,
            deleteSpeed: rawSettings.deleteSpeed,
            englishMode: rawSettings.englishMode,
            backspaceGestureMode: rawSettings.backspaceGestureMode,
            keyboardHeightDp: 230,
            candidateBarHeightDp: 50,
            swipeThresholdDp: rawSettings.swipeThresholdDp,
            keySoundEnabled: rawSettings.keySoundEnabled,
            keySoundVolume: rawSettings.keySoundVolume,
            keyHintVisible: rawSettings.keyHintVisible,
            mnemonicHintsEnabled: rawSettings.mnemonicHintsEnabled,
            flickKeysEnabled: rawSettings.flickKeysEnabled,
            numberRowEnabled: false,
            candidateFontScale: rawSettings.candidateFontScale,
            doubleSpacePeriodEnabled: rawSettings.doubleSpacePeriodEnabled,
            embeddedComposition: rawSettings.embeddedComposition,
            symbolAutoReturn: rawSettings.symbolAutoReturn,
            phrases: rawSettings.phrases,
            clipboardHistoryEnabled: rawSettings.clipboardHistoryEnabled,
            clipboardHistoryLimit: rawSettings.clipboardHistoryLimit,
            clipboardSuggestionEnabled: rawSettings.clipboardSuggestionEnabled,
            clipboardSuggestionTimeoutSec:
                rawSettings.clipboardSuggestionTimeoutSec,
            clipboardReturnAfterPaste: rawSettings.clipboardReturnAfterPaste,
            clipboardHideSensitive: rawSettings.clipboardHideSensitive,
            floatingPortraitEnabled: rawSettings.floatingPortraitEnabled,
            floatingPortraitScale: rawSettings.floatingPortraitScale,
            floatingLandscapeEnabled: rawSettings.floatingLandscapeEnabled,
            floatingLandscapeScale: rawSettings.floatingLandscapeScale,
            configPath: rawSettings.configPath,
            keyboardLayoutJson: rawSettings.keyboardLayoutJson,
            message: rawSettings.message,
          );
    // MobileKeyboardPreview derives its width and docked height from
    // MediaQuery.size (mobile_keyboard_preview.dart); give it the drawn
    // upright phone size (matching keyboard_pictures.dart) so it fills the
    // 390 x 280 slot cleanly regardless of the host window's dimensions.
    return Positioned(
      left: 0,
      right: 0,
      top: 106,
      bottom: 0,
      child: MediaQuery(
        data: MediaQuery.of(context).copyWith(size: const Size(390, 854)),
        child: ClipRect(
          child: FittedBox(
            fit: BoxFit.contain,
            alignment: Alignment.topCenter,
            child: SizedBox(
              width: 390,
              child: CandidatePanelPreview(
                userRoot: c.info.userRoot,
                fontCatalog: SystemFontCatalog.forController(c),
                theme: raw,
                orientation: PanelOrientationDto.horizontal,
                showPreedit: false,
                candidateCount:
                    c.candidatePageSize ?? c.candidatePreviewPageSize ?? 6,
                candidates: c.candidatePreviewCandidates,
                keyboard: true,
                showKeyboardCandidates: false,
                editorPreview: true,
                keyboardSettings: previewSettings,
                keyboardLayoutJsonOverride: keyboard?.previewLayoutJson,
                keyboardMnemonicHintsOverride: c.isMobile
                    ? null
                    : keyboard?.hasMnemonics == true,
                spaceVoiceAvailable: c.previewSpaceVoiceAvailable,
                keyboardSchemeName: schemeName,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _fallbackKeyboard(BuildContext context) => Container(
    color: tokens.sheetBg,
    padding: const EdgeInsets.all(10),
    child: Column(
      spacing: 8,
      children: [
        for (final count in const [10, 9, 9, 5])
          Expanded(
            child: Row(
              spacing: 6,
              children: [
                for (var i = 0; i < count; i++)
                  Expanded(
                    child: Container(
                      decoration: BoxDecoration(
                        color: tokens.keyFill,
                        borderRadius: BorderRadius.circular(tokens.keyRadius),
                      ),
                    ),
                  ),
              ],
            ),
          ),
      ],
    ),
  );

  Widget _phoneSheet(BuildContext context, Widget child) {
    final content = Padding(
      padding: const EdgeInsets.all(10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            height: 36,
            child: Row(
              spacing: 6,
              children: [
                Icon(AppIcons.chevronLeft, size: 20, color: tokens.toolFg),
                Expanded(
                  child: ThemeInkText(
                    '润色 · 自然 / 正式 / 简洁 / 口语',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    overrideHeight: 24,
                    style: _inputTextStyle(
                      context,
                      size: 14,
                      height: 24 / 14,
                      weight: FontWeight.w500,
                      color: tokens.toolFg,
                    ),
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: tokens.keyGradient == null ? tokens.keyFill : null,
                gradient: tokens.keyGradient,
                borderRadius: BorderRadius.circular(tokens.keyRadius),
              ),
              child: child,
            ),
          ),
        ],
      ),
    );
    return Container(
      decoration: BoxDecoration(
        color: tokens.sheetImage == null && tokens.sheetGradient == null
            ? tokens.sheetBg
            : null,
        gradient: tokens.sheetImage == null ? tokens.sheetGradient : null,
      ),
      child: tokens.sheetImage == null
          ? content
          : Stack(
              fit: StackFit.expand,
              children: [
                Positioned.fill(child: tokens.sheetImage!),
                content,
              ],
            ),
    );
  }

  // ---------- Shared scene primitives ----------

  Widget _editor(
    BuildContext context, {
    required List<InlineSpan> spans,
    String? tag,
    bool tagDone = false,
    bool phone = false,
  }) {
    final palette = AppPalette.of(context);
    final baseStyle = TextStyle(
      fontSize: phone ? 17 : 16,
      height: 24 / (phone ? 17 : 16),
      fontWeight: FontWeight.w400,
      color: palette.ink,
      leadingDistribution: TextLeadingDistribution.even,
    );
    return Container(
      constraints: BoxConstraints(minHeight: phone ? 46 : 48),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: AppDecoration(
        color: palette.surface,
        border: palette.line,
        radius: phone ? 14 : 12,
      ),
      child: Row(
        spacing: 12,
        children: [
          Expanded(
            child: Text.rich(TextSpan(style: baseStyle, children: spans)),
          ),
          if (tag != null)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: tagDone
                    ? palette.successBackground
                    : palette.controlSurface,
                borderRadius: BorderRadius.circular(4),
              ),
              child: Text(
                tag,
                style: AppType.label.copyWith(
                  color: tagDone ? palette.successForeground : palette.ink,
                ),
              ),
            ),
        ],
      ),
    );
  }

  InlineSpan _caretSpan(BuildContext context) => WidgetSpan(
    alignment: PlaceholderAlignment.middle,
    child: Container(
      width: 2,
      height: 20,
      margin: const EdgeInsets.only(left: 1),
      color: AppPalette.of(context).accentUi,
    ),
  );

  TextSpan _goodSpan(BuildContext context, String text) => TextSpan(
    text: text,
    style: TextStyle(
      fontWeight: FontWeight.w600,
      color: AppPalette.of(context).success,
    ),
  );

  InlineSpan _wrongSpan(
    BuildContext context,
    String text, {
    bool phone = false,
  }) {
    final palette = AppPalette.of(context);
    final size = phone ? 17.0 : 16.0;
    return WidgetSpan(
      alignment: PlaceholderAlignment.baseline,
      baseline: TextBaseline.alphabetic,
      child: CustomPaint(
        foregroundPainter: _OffsetUnderlinePainter(
          color: palette.error,
          wavy: true,
        ),
        child: Text(
          text,
          style: DefaultTextStyle.of(context).style.copyWith(
            fontSize: size,
            height: 24 / size,
            fontWeight: FontWeight.w400,
            color: palette.ink,
            leadingDistribution: TextLeadingDistribution.even,
          ),
        ),
      ),
    );
  }

  InlineSpan _underlineSpan(BuildContext context, String text) {
    final palette = AppPalette.of(context);
    return WidgetSpan(
      alignment: PlaceholderAlignment.baseline,
      baseline: TextBaseline.alphabetic,
      child: CustomPaint(
        foregroundPainter: _OffsetUnderlinePainter(
          color: palette.ink,
          wavy: false,
        ),
        child: Text(
          text,
          style: DefaultTextStyle.of(context).style.copyWith(
            fontSize: 16,
            height: 24 / 16,
            fontWeight: FontWeight.w400,
            color: palette.ink,
            leadingDistribution: TextLeadingDistribution.even,
          ),
        ),
      ),
    );
  }

  InlineSpan _markSpan(BuildContext context, String text) {
    final palette = AppPalette.of(context);
    return WidgetSpan(
      alignment: PlaceholderAlignment.baseline,
      baseline: TextBaseline.alphabetic,
      child: Stack(
        alignment: Alignment.centerLeft,
        children: [
          Positioned(
            left: 0,
            right: 0,
            top: 2.5,
            bottom: 2.5,
            child: ColoredBox(color: palette.accentSoft),
          ),
          Text(
            text,
            style: DefaultTextStyle.of(context).style.copyWith(
              fontSize: 16,
              height: 24 / 16,
              fontWeight: FontWeight.w400,
              color: palette.ink,
              leadingDistribution: TextLeadingDistribution.even,
            ),
          ),
        ],
      ),
    );
  }

  Widget _floatSlot(double left, Widget? child) => Container(
    height: 42,
    padding: EdgeInsets.only(left: left),
    alignment: Alignment.centerLeft,
    child: child,
  );

  Widget _themeSurface(
    BuildContext context, {
    double? height,
    double? minHeight,
    bool expandWidth = false,
    AlignmentGeometry alignment = Alignment.center,
    required EdgeInsets padding,
    required Widget child,
  }) {
    final bw = tokens.panelBorderWidth;
    final radius = BorderRadius.circular(tokens.panelRadius);
    final backdrop = tokens.panelBackdrop;
    // When backdrop is null, the border lives on Container.decoration, which
    // already insets its child by bw on all sides (matching CSS border-box vs
    // content-box sizing). When backdrop is non-null, the border is painted on
    // foregroundDecoration so we inset innerPadding by bw manually.
    final inset = backdrop == null ? bw : 0.0;
    final innerPadding = backdrop == null ? padding : padding + EdgeInsets.all(bw);
    final paddedChild = Padding(padding: innerPadding, child: child);

    Widget inner;
    if (height != null) {
      final aligned = Align(
        alignment: alignment,
        widthFactor: expandWidth ? null : 1,
        child: paddedChild,
      );
      inner = SizedBox(
        height: math.max(0.0, height - inset * 2),
        child: backdrop == null
            ? aligned
            : Stack(
                alignment: alignment,
                fit: expandWidth ? StackFit.expand : StackFit.passthrough,
                children: [
                  Positioned.fill(child: backdrop),
                  aligned,
                ],
              ),
      );
    } else {
      final sized = ConstrainedBox(
        constraints: BoxConstraints(
          minHeight: math.max(0.0, (minHeight ?? 0) - inset * 2),
        ),
        child: Align(
          alignment: alignment,
          widthFactor: 1,
          heightFactor: 1,
          child: paddedChild,
        ),
      );
      inner = backdrop == null
          ? sized
          : Stack(
              alignment: alignment,
              children: [
                Positioned.fill(child: backdrop),
                sized,
              ],
            );
    }

    final border = bw > 0
        ? Border.all(color: tokens.panelBorderColor, width: bw)
        : null;
    return Container(
      decoration: BoxDecoration(
        color: backdrop == null ? tokens.panelColor : null,
        borderRadius: radius,
        border: backdrop == null ? border : null,
        boxShadow: tokens.panelShadow,
      ),
      foregroundDecoration: backdrop != null && border != null
          ? BoxDecoration(borderRadius: radius, border: border)
          : null,
      child: ClipRRect(borderRadius: radius, child: inner),
    );
  }

  Widget _cloud(BuildContext context, {Widget? child, bool showTab = false}) {
    final loading = child == null;
    return _themeSurface(
      context,
      minHeight: 40,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 6,
        children: [
          _sparkle(busy: loading),
          if (!loading) ...[
            if (showTab) ...[
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                decoration: BoxDecoration(
                  border: Border.all(color: tokens.candComment),
                  borderRadius: BorderRadius.circular(5),
                ),
                child: ThemeInkText(
                  'Tab',
                  overrideHeight: 18,
                  style: _inputTextStyle(
                    context,
                    size: 12,
                    height: 18 / 12,
                    color: tokens.candComment,
                  ),
                ),
              ),
              SizedBox(
                key: const ValueKey('ai-cloud-divider'),
                width: 1,
                height: 14,
                child: ColoredBox(
                  color: tokens.candFg.withValues(alpha: 0.14),
                ),
              ),
            ],
            child,
          ],
        ],
      ),
    );
  }

  Widget _sparkle({required bool busy}) => _SparklePulse(
    key: busy ? const ValueKey('ai-sparkle-loading') : null,
    color: tokens.candLabel,
    animate: busy && animate,
  );

  Widget _chips(
    BuildContext context,
    List<String> items, {
    int selectedIndex = 0,
    bool phone = false,
  }) {
    final size = phone ? 17.0 : 16.0;
    return Row(
      mainAxisSize: MainAxisSize.min,
      spacing: phone ? 4 : 6,
      children: [
        for (var i = 0; i < items.length; i++)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
            decoration: BoxDecoration(
              color: i == selectedIndex && tokens.candSelGradient == null
                  ? tokens.candSelBg
                  : null,
              gradient: i == selectedIndex ? tokens.candSelGradient : null,
              borderRadius: BorderRadius.circular(tokens.candRadius),
            ),
            child: ThemeInkText(
              items[i],
              overrideHeight: 24,
              style: _inputTextStyle(
                context,
                size: size,
                height: 24 / size,
                weight: FontWeight.w500,
                color: i == selectedIndex ? tokens.candSelFg : tokens.candFg,
              ),
            ),
          ),
      ],
    );
  }

  Widget _fixChip(
    BuildContext context,
    String wrong,
    String fixed, {
    bool phone = false,
  }) {
    final palette = AppPalette.of(context);
    final size = phone ? 17.0 : 16.0;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
      decoration: BoxDecoration(
        color: tokens.candSelGradient == null ? tokens.candSelBg : null,
        gradient: tokens.candSelGradient,
        borderRadius: BorderRadius.circular(tokens.candRadius),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 6,
        children: [
          ThemeInkText(
            wrong,
            overrideHeight: 24,
            style: _inputTextStyle(
              context,
              size: size,
              height: 24 / size,
              color: tokens.candSelFg,
            ).copyWith(
              decoration: TextDecoration.lineThrough,
              decorationColor: palette.error,
              decorationThickness: 2,
            ),
          ),
          Icon(
            AppIcons.arrowRight,
            size: size,
            color: tokens.candSelFg,
          ),
          ThemeInkText(
            fixed,
            overrideHeight: 24,
            style: _inputTextStyle(
              context,
              size: size,
              height: 24 / size,
              weight: FontWeight.w500,
              color: tokens.candSelFg,
            ),
          ),
        ],
      ),
    );
  }

  Widget _actionPill(
    BuildContext context,
    String label, {
    bool sheet = false,
  }) => Container(
    padding: EdgeInsets.symmetric(
      horizontal: sheet ? 14 : 12,
      vertical: sheet ? 7 : 4,
    ),
    decoration: BoxDecoration(
      color: tokens.enterGradient == null ? tokens.enterFill : null,
      gradient: tokens.enterGradient,
      borderRadius: BorderRadius.circular(tokens.enterRadius),
    ),
    child: ThemeInkText(
      label,
      overrideHeight: 20,
      style: _inputTextStyle(
        context,
        size: sheet ? 15 : 14,
        height: 20 / (sheet ? 15 : 14),
        weight: FontWeight.w600,
        color: tokens.enterFg,
      ),
    ),
  );

  Widget _waitLine(BuildContext context, String text, {Color? textColor}) {
    final color = textColor ?? tokens.candComment;
    return Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 6,
      children: [
        _LoadingSpinner(size: 16, color: color, animate: animate),
        Flexible(
          child: ThemeInkText(
            text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            overrideHeight: 24,
            style: _inputTextStyle(
              context,
              size: 14,
              height: 24 / 14,
              color: color,
            ),
          ),
        ),
      ],
    );
  }

  Widget _assistPanel(
    BuildContext context, {
    required String header,
    required Widget body,
    Widget? action,
  }) => _themeSurface(
    context,
    height: 76,
    expandWidth: true,
    alignment: Alignment.topLeft,
    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisAlignment: MainAxisAlignment.start,
      children: [
        ThemeInkText(
          header,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          overrideHeight: 18,
          style: _inputTextStyle(
            context,
            size: 12,
            height: 18 / 12,
            color: tokens.candComment,
          ),
        ),
        SizedBox(
          height: 32,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            spacing: 12,
            children: [body, ?action],
          ),
        ),
      ],
    ),
  );

  Widget _trayMenu(BuildContext context) {
    final palette = AppPalette.of(context);
    const entries = ['AI 润色与翻译', '边输边译', '边输边润色'];
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        spacing: 8,
        children: [
          Container(
            width: 176,
            padding: const EdgeInsets.all(4),
            decoration: AppDecoration(
              color: palette.opaque.floatFill,
              shadows: palette.shadowFloat,
              radius: 12,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < entries.length; i++)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: i == 0 ? palette.accentSoft : null,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      entries[i],
                      style: AppType.body.copyWith(
                        color: i == 0 ? palette.onAccentSoft : palette.ink,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          Container(
            width: 32,
            height: 28,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: palette.controlSurface,
              borderRadius: BorderRadius.circular(6),
            ),
            child: Image.asset(
              logoAsset,
              width: 20,
              height: 20,
              filterQuality: FilterQuality.medium,
              excludeFromSemantics: true,
              errorBuilder: (_, _, _) => Icon(
                AppIcons.keyboard,
                size: 16,
                color: palette.accentUi,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Draws an underline (straight or wavy) 4 px below the baseline, matching
/// CSS `text-underline-offset: 4px`.
class _OffsetUnderlinePainter extends CustomPainter {
  const _OffsetUnderlinePainter({required this.color, required this.wavy});

  final Color color;
  final bool wavy;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0
      ..strokeCap = StrokeCap.round
      ..isAntiAlias = true;
    final y = wavy ? size.height - 0.5 : size.height - 1.0;
    if (!wavy) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
      return;
    }
    const halfPeriod = 2.75;
    // A quadratic Bezier's peak reaches half the control-point offset, so 2.25
    // yields +-1.125 px centerline amplitude and ~3.33 px total stroked height
    // (period 5.5 px), matching Blink's 1 px wavy underline.
    const controlOffset = 2.25;
    final path = Path()..moveTo(0, y);
    var x = 0.0;
    var up = true;
    while (x < size.width) {
      final next = math.min(x + halfPeriod, size.width);
      final mid = (x + next) / 2;
      path.quadraticBezierTo(
        mid,
        up ? y - controlOffset : y + controlOffset,
        next,
        y,
      );
      x = next;
      up = !up;
    }
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(_OffsetUnderlinePainter old) =>
      color != old.color || wavy != old.wavy;
}

/// Pulsing sparkle icon (`kt-pulse 1s ease-in-out infinite`); still when
/// paused, covered, off screen, backgrounded, or under reduced motion.
class _SparklePulse extends StatefulWidget {
  const _SparklePulse({super.key, required this.color, required this.animate});

  final Color color;
  final bool animate;

  @override
  State<_SparklePulse> createState() => _SparklePulseState();
}

class _SparklePulseState extends State<_SparklePulse>
    with SingleTickerProviderStateMixin {
  static const _duration = Duration(milliseconds: 1000);
  AnimationController? _controller;

  @override
  void initState() {
    super.initState();
    _sync();
  }

  @override
  void didUpdateWidget(_SparklePulse old) {
    super.didUpdateWidget(old);
    if (old.animate != widget.animate) _sync();
  }

  void _sync() {
    if (widget.animate) {
      final c = _controller ??= AnimationController(
        vsync: this,
        duration: _duration,
      );
      if (!c.isAnimating) c.repeat();
    } else {
      _controller?.stop();
      _controller?.value = 0;
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final icon = Icon(AppIcons.sparkles, size: 18, color: widget.color);
    final controller = _controller;
    if (controller == null || !widget.animate) return icon;
    return AnimatedBuilder(
      animation: controller,
      builder: (_, child) {
        final wave = Curves.easeInOut.transform(
          1 - (2 * controller.value - 1).abs(),
        );
        return Opacity(opacity: 1 - 0.5 * wave, child: child);
      },
      child: icon,
    );
  }
}

/// Spinning loader icon (`kt-spin 1s linear infinite`); still when paused,
/// covered, off screen, backgrounded, or under reduced motion.
class _LoadingSpinner extends StatefulWidget {
  const _LoadingSpinner({
    required this.size,
    required this.color,
    required this.animate,
  });

  final double size;
  final Color color;
  final bool animate;

  @override
  State<_LoadingSpinner> createState() => _LoadingSpinnerState();
}

class _LoadingSpinnerState extends State<_LoadingSpinner>
    with SingleTickerProviderStateMixin {
  static const _duration = Duration(milliseconds: 1000);
  AnimationController? _controller;

  @override
  void initState() {
    super.initState();
    _sync();
  }

  @override
  void didUpdateWidget(_LoadingSpinner old) {
    super.didUpdateWidget(old);
    if (old.animate != widget.animate) _sync();
  }

  void _sync() {
    if (widget.animate) {
      final c = _controller ??= AnimationController(
        vsync: this,
        duration: _duration,
      );
      if (!c.isAnimating) c.repeat();
    } else {
      _controller?.stop();
      _controller?.value = 0;
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final icon = Icon(AppIcons.loader2, size: widget.size, color: widget.color);
    final controller = _controller;
    if (controller == null || !widget.animate) return icon;
    return AnimatedBuilder(
      animation: controller,
      builder: (_, child) =>
          Transform.rotate(angle: controller.value * math.pi * 2, child: child),
      child: icon,
    );
  }
}
