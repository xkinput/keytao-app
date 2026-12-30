import 'dart:math' as math;

import 'package:forui/forui.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../rust/api/types.dart';
import '../../mobile_keyboard_preview.dart';
import '../../theme.dart';
import '../../theme_ink_text.dart';
import 'system_font_picker.dart';
import 'theme_background_preview.dart';

final _candidatePanelPreviews = Expando<_CandidatePanelPreviewCache>();
final _emojiPresentation = RegExp(
  // Dart supports ECMAScript Unicode property escapes in Unicode mode.
  // ignore: valid_regexps
  r'\p{Emoji_Presentation}|\p{Emoji}\uFE0F|[0-9#*]\u20E3',
  unicode: true,
);

TextSpan _windowsEmojiSpan(String text, TextStyle style) {
  final spans = <TextSpan>[];
  var offset = 0;
  var plainStart = 0;
  for (final cluster in text.characters) {
    final start = offset;
    offset += cluster.length;
    if (cluster.endsWith('\uFE0E') || !_emojiPresentation.hasMatch(cluster)) {
      continue;
    }
    if (plainStart < start) {
      spans.add(TextSpan(text: text.substring(plainStart, start)));
    }
    spans.add(
      TextSpan(
        text: cluster,
        style: const TextStyle(
          fontFamily: windowsEmojiFontFamily,
          fontWeight: FontWeight.w400,
        ),
      ),
    );
    plainStart = offset;
  }
  if (spans.isEmpty) return TextSpan(text: text, style: style);
  if (plainStart < text.length) {
    spans.add(TextSpan(text: text.substring(plainStart)));
  }
  return TextSpan(style: style, children: spans);
}

class _CandidatePanelPreviewCache {
  _CandidatePanelPreviewCache(AppController controller) {
    var savingTheme = controller.savingTheme;
    var settings = controller.uiSettings;
    var skinRevision = controller.skinRevision;
    controller.addListener(() {
      if ((savingTheme && !controller.savingTheme) ||
          settings != controller.uiSettings ||
          skinRevision != controller.skinRevision) {
        themes.clear();
        controller.clearPrewarmedCandidatePanelPreviews();
      }
      savingTheme = controller.savingTheme;
      settings = controller.uiSettings;
      skinRevision = controller.skinRevision;
    });
  }

  final themes =
      <
        (UiColorSchemeDto, String, double?, String, double, bool),
        Map<String, dynamic>
      >{};
}

extension CandidatePanelPreviewCache on AppController {
  static String candidatePreviewCacheKey({
    required UiColorSchemeDto colorScheme,
    required String accentColor,
    required double? cornerRadius,
    required String backgroundColor,
    required double fontSize,
    required bool systemDark,
  }) =>
      '${colorScheme.name}|$accentColor|$cornerRadius|$backgroundColor|$fontSize|$systemDark';

  bool get previewSpaceVoiceAvailable {
    if (isAndroid) {
      return voiceInput?['enabled'] == true &&
          voiceInput?['recognitionAvailable'] == true &&
          voiceInput?['permissionPermanentlyDenied'] != true;
    }
    if (isIos) {
      return voiceInput?['enabled'] == true &&
          isSelectedIosVoiceModelInstalled &&
          iosKeyboardFullAccess == true &&
          voiceInput?['permission'] != 'denied';
    }
    return false;
  }

  Map<String, dynamic>? peekCandidatePanelPreview({
    required UiColorSchemeDto colorScheme,
    required String accentColor,
    required double? cornerRadius,
    required String backgroundColor,
    required double fontSize,
    required bool systemDark,
  }) {
    final themes = _candidatePanelPreviews[this]?.themes;
    final key = (
      colorScheme,
      accentColor,
      cornerRadius,
      backgroundColor,
      fontSize,
      systemDark,
    );
    return themes?[key];
  }

  void primeCandidatePanelPreview({
    required UiColorSchemeDto colorScheme,
    required String accentColor,
    required double? cornerRadius,
    required String backgroundColor,
    required double fontSize,
    required bool systemDark,
    required Map<String, dynamic> theme,
  }) {
    final themes =
        (_candidatePanelPreviews[this] ??= _CandidatePanelPreviewCache(
          this,
        )).themes;
    final key = (
      colorScheme,
      accentColor,
      cornerRadius,
      backgroundColor,
      fontSize,
      systemDark,
    );
    if (themes.length >= 4 && !themes.containsKey(key)) {
      themes.remove(themes.keys.first);
    }
    themes[key] = theme;
  }

  Map<String, dynamic> cachedCandidatePanelPreview({
    required UiColorSchemeDto colorScheme,
    required String accentColor,
    required double? cornerRadius,
    required String backgroundColor,
    required double fontSize,
    required bool systemDark,
  }) {
    final themes =
        (_candidatePanelPreviews[this] ??= _CandidatePanelPreviewCache(
          this,
        )).themes;
    final key = (
      colorScheme,
      accentColor,
      cornerRadius,
      backgroundColor,
      fontSize,
      systemDark,
    );
    final cached = themes.remove(key);
    if (cached != null) {
      return themes[key] = cached;
    }
    final cacheKey = candidatePreviewCacheKey(
      colorScheme: colorScheme,
      accentColor: accentColor,
      cornerRadius: cornerRadius,
      backgroundColor: backgroundColor,
      fontSize: fontSize,
      systemDark: systemDark,
    );
    final prewarmed =
        takePrewarmedCandidatePanelPreview(cacheKey) ??
        (!bridgeReady ? fallbackPrewarmedCandidatePanelPreview : null);
    final theme =
        prewarmed ??
        resolveCandidatePanelPreview(
          colorScheme: colorScheme,
          accentColor: accentColor,
          cornerRadius: cornerRadius,
          backgroundColor: backgroundColor,
          fontSize: fontSize,
          systemDark: systemDark,
        );
    if (prewarmed == null) {
      rememberResolvedCandidatePanelPreview(cacheKey, theme);
    }
    if (themes.length == 4) themes.remove(themes.keys.first);
    return themes[key] = theme;
  }
}

Widget themePreviewEditTarget(
  Widget child,
  String path,
  ValueChanged<String>? onEditField,
) => onEditField == null
    ? child
    : MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          key: ValueKey(('theme-preview-edit', path)),
          behavior: HitTestBehavior.opaque,
          onTap: () => onEditField(path),
          child: child,
        ),
      );

class ModeHintPreview extends StatefulWidget {
  const ModeHintPreview({
    super.key,
    required this.theme,
    required this.userRoot,
    this.fontCatalog,
  });

  final Map<String, dynamic> theme;
  final String userRoot;
  final SystemFontCatalog? fontCatalog;

  @override
  State<ModeHintPreview> createState() => _ModeHintPreviewState();
}

class _ModeHintPreviewState extends State<ModeHintPreview> {
  bool _english = false;

  @override
  Widget build(BuildContext context) => FTooltip(
    tipBuilder: (_, _) => const Text('中英切换预览'),
    child: FButton.raw(
      key: const ValueKey('mode-hint-preview'),
      variant: FButtonVariant.ghost,
      semanticsLabel: _english ? '中英切换预览，当前英文' : '中英切换预览，当前中文',
      onPress: () => setState(() => _english = !_english),
      child: ModeHintBadge(
        theme: widget.theme,
        userRoot: widget.userRoot,
        fontCatalog: widget.fontCatalog,
        english: _english,
      ),
    ),
  );
}

class ModeHintBadge extends StatelessWidget {
  const ModeHintBadge({
    super.key,
    required this.theme,
    required this.userRoot,
    this.fontCatalog,
    this.english = false,
    this.onEditField,
  });

  final Map<String, dynamic> theme;
  final String userRoot;
  final SystemFontCatalog? fontCatalog;
  final bool english;
  final ValueChanged<String>? onEditField;

  @override
  Widget build(BuildContext context) {
    final font = theme['font'] as Map<String, dynamic>;
    final family = font['effectiveFamily'] as String?;
    final effectiveFile = font['effectiveFile'] as String?;
    final catalog = fontCatalog;
    if (family == null || family.isEmpty || catalog == null) {
      return _build(context, family);
    }
    return ListenableBuilder(
      listenable: catalog,
      builder: (context, _) {
        final load = catalog.load(family, importedFile: effectiveFile);
        if (load == null) return _build(context, family);
        return FutureBuilder<String?>(
          key: ValueKey((family, effectiveFile, catalog.revision)),
          future: load,
          builder: (context, snapshot) => _build(
            context,
            snapshot.data ??
                (catalog.usesFontLoaderFor(family, importedFile: effectiveFile)
                    ? family
                    : null),
          ),
        );
      },
    );
  }

  Widget _build(BuildContext context, String? family) {
    final hint = theme['modeHint'] as Map<String, dynamic>;
    double metric(String key) => (hint[key] as num).toDouble();
    Color color(String key) => _rgbaColor(hint[key] as Map<String, dynamic>);
    final size = metric('fontSize');
    final background = color('background');
    final panelBackground = _rgbaColor(
      theme['panel']['background'] as Map<String, dynamic>,
    );
    final followsPanel = background == panelBackground;
    final gradient = themePreviewGradient(hint);
    final image = followsPanel
        ? themePreviewPanelBackdrop(
            userRoot,
            theme['panel']['backgroundImage'],
            background,
            theme['panel']['material'],
            gradient: gradient,
            fit: BoxFit.none,
          )
        : null;
    final shadow = hint['shadowStyle'] as Map<String, dynamic>?;
    final radius = BorderRadius.circular(metric('cornerRadius'));
    final borderWidth = metric('borderWidth');
    final label = hint[english ? 'englishText' : 'chineseText'] as String;
    final style = TextStyle(
      inherit: false,
      fontFamily: family,
      fontFamilyFallback: appFontFallback(context),
      fontSize: size,
      fontWeight: _themeFontWeight(theme['font']['weight']),
    );
    return Container(
      constraints: BoxConstraints(
        minWidth: metric('width'),
        minHeight: metric('height'),
      ),
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: image == null && gradient == null ? background : null,
        gradient: image == null ? gradient : null,
        borderRadius: radius,
        boxShadow: hint['shadow'] == true ? themePreviewShadows(shadow) : null,
      ),
      foregroundDecoration: borderWidth > 0
          ? BoxDecoration(
              borderRadius: radius,
              border: Border.all(
                color: color('borderColor'),
                width: borderWidth,
              ),
            )
          : null,
      child: Stack(
        alignment: Alignment.center,
        children: [
          if (image != null) Positioned.fill(child: image),
          if (_topLight(hint) case final light?)
            Positioned.fill(child: CustomPaint(painter: light)),
          Padding(
            padding: EdgeInsets.all(size / 6),
            child: themePreviewEditTarget(
              _modeHintPreviewText(label, hint, style),
              'pc.modeHint.fontSize',
              onEditField,
            ),
          ),
        ],
      ),
    );
  }
}

Widget _modeHintPreviewText(
  String label,
  Map<String, dynamic> hint,
  TextStyle style,
) {
  final foreground = _rgbaColor(hint['foreground'] as Map<String, dynamic>);
  final outline = switch (hint['textOutlineColor']) {
    final Map<String, dynamic> value => _rgbaColor(value),
    _ =>
      foreground.computeLuminance() >= .18
          ? const Color(0xF0101010)
          : Colors.white,
  };
  return Stack(
    children: [
      ExcludeSemantics(
        child: ThemeInkText(
          label,
          style: style.copyWith(
            foreground: Paint()
              ..color = outline
              ..style = PaintingStyle.stroke
              ..strokeWidth = (style.fontSize ?? 18) * .08
              ..strokeJoin = StrokeJoin.round,
          ),
        ),
      ),
      ThemeInkText(
        label,
        style: style.copyWith(color: foreground),
      ),
    ],
  );
}

FontWeight _themeFontWeight(Object? weight) => switch (weight) {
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

Color _rgbaColor(Map<String, dynamic> value) => themePreviewColor(value);

/// The light line inside the top border. It follows the corners and fades out
/// on them.
class _TopLightPainter extends CustomPainter {
  const _TopLightPainter(this.color, this.radius, this.border);

  final Color color;
  final double radius;
  final double border;

  @override
  void paint(Canvas canvas, Size size) {
    final inset = math.max(1, border) + .5;
    final inner = math.max(1.0, radius - inset);
    final line = (Offset.zero & size).deflate(inset);
    canvas.drawRRect(
      RRect.fromRectAndRadius(line, Radius.circular(inner)),
      Paint()
        ..style = PaintingStyle.stroke
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [color, color.withValues(alpha: 0)],
        ).createShader(line.topLeft & Size(line.width, inner)),
    );
  }

  @override
  bool shouldRepaint(_TopLightPainter old) =>
      color != old.color || radius != old.radius || border != old.border;
}

CustomPainter? _topLight(Map<String, dynamic> section) =>
    switch (section['highlightColor']) {
      final Map<String, dynamic> color when color['alpha'] != 0 =>
        _TopLightPainter(
          _rgbaColor(color),
          (section['cornerRadius'] as num).toDouble(),
          (section['borderWidth'] as num).toDouble(),
        ),
      _ => null,
    };

class CandidatePanelPreview extends StatelessWidget {
  const CandidatePanelPreview({
    super.key,
    required this.theme,
    this.userRoot,
    this.orientation,
    required this.showPreedit,
    this.showNavigation = true,
    this.preedit,
    this.candidateCount = 6,
    this.selectedIndex = 0,
    this.candidates = const [],
    this.keyboard = false,
    this.showKeyboardCandidates = false,
    this.keyboardSchemeName = 'KeyTao',
    this.keyboardLogo,
    this.keyboardSettings,
    this.keyboardLayoutJsonOverride,
    this.keyboardMnemonicHintsOverride,
    this.spaceVoiceAvailable = false,
    this.editorPreview = false,
    this.fontCatalog,
    this.highlightPath,
    this.onEditField,
    this.maxPanelWidth,
    this.pressFxDemoNonce = 0,
    this.focusedPreviewKey,
    this.onFocusPreviewKey,
    this.pressedKey,
  }) : assert(candidateCount >= 1 && candidateCount <= 255);

  final Map<String, dynamic> theme;
  final String? userRoot;
  final PanelOrientationDto? orientation;
  final int candidateCount;
  final int selectedIndex;
  final List<({String text, String comment})> candidates;
  final bool keyboard;
  final bool showKeyboardCandidates;
  final String keyboardSchemeName;
  final Widget? keyboardLogo;
  final AndroidImeInputSettingsDto? keyboardSettings;
  final String? keyboardLayoutJsonOverride;
  final bool? keyboardMnemonicHintsOverride;
  final bool spaceVoiceAvailable;
  final bool editorPreview;
  final SystemFontCatalog? fontCatalog;
  final String? highlightPath;
  final ValueChanged<String>? onEditField;
  final double? maxPanelWidth;
  final int pressFxDemoNonce;
  final (int, int)? focusedPreviewKey;
  final void Function(int row, int col)? onFocusPreviewKey;
  final String? pressedKey;
  // The IME shows the preedit in the panel only when it is not embedded.
  final bool showPreedit;
  final bool showNavigation;
  final String? preedit;

  static const _editorCandidates = [
    (text: '只能', comment: '~a'),
    (text: '支持', comment: '~i'),
    (text: '这', comment: ''),
  ];

  static const _candidates = [
    '这',
    '之',
    '支',
    '只能',
    '服从',
    '中国',
    '支持',
    '之间',
    '之前',
    '之后',
  ];
  static const _comments = [
    '',
    '',
    '',
    '~a',
    '~c',
    '~g',
    '~i',
    '~j',
    '~q',
    '~h',
  ];

  double _metric(Map<String, dynamic> section, String name) =>
      (section[name] as num).toDouble();

  Color _color(Map<String, dynamic> section, String name) =>
      _rgbaColor(section[name] as Map<String, dynamic>);

  @override
  Widget build(BuildContext context) {
    final font = theme['font'] as Map<String, dynamic>;
    final family = font['effectiveFamily'] as String?;
    final effectiveFile = font['effectiveFile'] as String?;
    final catalog = fontCatalog;
    if (family == null || family.isEmpty || catalog == null) {
      return _build(context, family);
    }
    return ListenableBuilder(
      listenable: catalog,
      builder: (context, _) {
        final load = catalog.load(family, importedFile: effectiveFile);
        if (load == null) return _build(context, family);
        return FutureBuilder<String?>(
          key: ValueKey((family, effectiveFile, catalog.revision)),
          future: load,
          builder: (context, snapshot) => _build(
            context,
            snapshot.data ??
                (catalog.usesFontLoaderFor(family, importedFile: effectiveFile)
                    ? family
                    : null),
          ),
        );
      },
    );
  }

  Widget _build(BuildContext context, String? family) {
    if (keyboard) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: MobileKeyboardPreview(
          theme: theme,
          userRoot: userRoot,
          schemeName: keyboardSchemeName,
          logo: keyboardLogo,
          keyboardSettings: keyboardSettings,
          layoutJsonOverride: keyboardLayoutJsonOverride,
          mnemonicHintsOverride: keyboardMnemonicHintsOverride,
          spaceVoiceAvailable: spaceVoiceAvailable,
          candidates: this.candidates,
          showCandidates: showKeyboardCandidates,
          editorPreview: editorPreview,
          fontFamily: family,
          highlightPath: highlightPath,
          onEditField: onEditField,
          pressFxDemoNonce: pressFxDemoNonce,
          focusedPreviewKey: focusedPreviewKey,
          onFocusPreviewKey: onFocusPreviewKey,
          pressedKey: pressedKey,
        ),
      );
    }
    final font = theme['font'] as Map<String, dynamic>;
    final panel = theme['panel'] as Map<String, dynamic>;
    final background = _color(panel, 'background');
    final gradient = themePreviewGradient(panel);
    final image = themePreviewPanelBackdrop(
      userRoot,
      panel['backgroundImage'],
      background,
      panel['material'],
      gradient: gradient,
    );
    final option = theme['candidate'] as Map<String, dynamic>;
    final selectedGradient = themePreviewGradient(option, 'selectedBackground');
    final navigation = theme['navigation'] as Map<String, dynamic>;
    Widget edit(String path, Widget child) =>
        themePreviewEditTarget(child, path, onEditField);
    final vertical = orientation == null
        ? panel['orientation'] == 'vertical'
        : orientation == PanelOrientationDto.vertical;
    final fontSize = _metric(font, 'size');
    final weight = _themeFontWeight(font['weight']);
    final fallback = appFontFallback(context);
    final useWindowsEmoji = context.platformVariant == FPlatformVariant.windows;
    final resolvedFamily = family ?? DefaultTextStyle.of(context).style.fontFamily;
    TextStyle style(double size, Color color, FontWeight weight) => TextStyle(
      inherit: false,
      fontFamily: resolvedFamily,
      fontFamilyFallback: fallback,
      fontSize: size,
      fontWeight: weight,
      color: color,
    );
    TextSpan span(String text, TextStyle style) => useWindowsEmoji
        ? _windowsEmojiSpan(text, style)
        : TextSpan(text: text, style: style);
    Widget previewText(
      String text,
      TextStyle style, {
      Key? key,
      String? semanticsLabel,
      int? maxLines,
      TextOverflow? overflow,
    }) {
      final runs = span(text, style);
      if (runs.children == null) {
        return ThemeInkText(
          text,
          textKey: key,
          style: style,
          semanticsLabel: semanticsLabel,
          maxLines: maxLines ?? 1,
          overflow: overflow,
        );
      }
      return ThemeInkText.rich(
        runs,
        textKey: key,
        style: style,
        semanticsLabel: semanticsLabel,
        maxLines: maxLines ?? 1,
        overflow: overflow,
      );
    }

    Size measure(String text, TextStyle style) =>
        measureThemeInkText(span(text, style), style);

    final padding = EdgeInsets.fromLTRB(
      _metric(panel, 'paddingLeft'),
      _metric(panel, 'paddingTop'),
      _metric(panel, 'paddingRight'),
      _metric(panel, 'paddingBottom'),
    );
    final gap = _metric(panel, 'gap');
    final inlineGap = _metric(option, 'inlineGap');
    final foreground = _color(option, 'foreground');
    final preeditText = (preedit != null && preedit!.isNotEmpty)
        ? preedit!
        : 'f';
    final preeditStyle = style(
      _metric(font, 'preeditSize'),
      foreground,
      weight,
    );
    // CandidatePanel.swift's CandidateNavigationButton uses a 1.3x system font.
    final arrowStyle = style(
      fontSize * 1.3,
      _color(navigation, 'foreground'),
      FontWeight.w400,
    );
    final navSize = math.max(
      _metric(navigation, 'buttonSize'),
      measure('›', arrowStyle).height,
    );
    Widget arrow(String symbol, String label) => Semantics(
      label: label,
      child: ExcludeSemantics(
        child: SizedBox.square(
          dimension: navSize,
          child: Center(
            child: ThemeInkText(
              symbol,
              style: arrowStyle,
              maxHeight: navSize,
            ),
          ),
        ),
      ),
    );

    final usesSample = this.candidates.isEmpty;
    final sourceCount = usesSample
        ? _candidates.length
        : this.candidates.length;
    final visibleCount = math.min(candidateCount, sourceCount);
    final embedded = !showPreedit;
    final hideNav = vertical
        ? (embedded
              ? navigation['hideVerticalEmbedded'] == true
              : navigation['hideVertical'] == true)
        : (embedded
              ? navigation['hideHorizontalEmbedded'] == true
              : navigation['hideHorizontal'] == true);
    final showPrevious =
        showNavigation && !hideNav && editorPreview && !vertical;
    final showNext =
        showNavigation &&
        !hideNav &&
        (editorPreview ||
            (usesSample
                ? sourceCount > candidateCount
                : sourceCount >= candidateCount));
    final previewCandidates = List.generate(visibleCount, (index) {
      if (!usesSample) return this.candidates[index];
      if (editorPreview && index < _editorCandidates.length) {
        return _editorCandidates[index];
      }
      return (text: _candidates[index], comment: _comments[index]);
    });
    final commentsBelow = option['commentPosition'] == 'below';
    final verticalFullWidth = vertical && option['verticalFullWidth'] == true;
    final alignStackedRow =
        !vertical &&
        commentsBelow &&
        previewCandidates.any((candidate) => candidate.comment.isNotEmpty);
    final measured =
        <
          ({
            bool selected,
            String label,
            ({String text, String comment}) candidate,
            String comment,
            TextStyle labelStyle,
            TextStyle textStyle,
            TextStyle commentStyle,
            bool stacked,
            Size labelSize,
            Size wordSize,
            double width,
          })
        >[];
    for (var index = 0; index < previewCandidates.length; index++) {
      final selected = index == selectedIndex;
      final label = '${index + 1}${option['labelSuffix']}';
      final candidate = previewCandidates[index];
      final comment = candidate.comment;
      final labelStyle = style(
        _metric(font, 'labelSize'),
        _color(option, selected ? 'selectedLabelColor' : 'labelColor'),
        FontWeight.w400,
      );
      final textStyle = style(
        fontSize,
        _color(option, selected ? 'selectedForeground' : 'foreground'),
        weight,
      );
      final commentStyle = style(
        _metric(font, 'commentSize'),
        _color(option, selected ? 'selectedCommentColor' : 'commentColor'),
        FontWeight.w400,
      );
      final stacked = commentsBelow && (alignStackedRow || comment.isNotEmpty);
      final labelSize = measure(label, labelStyle);
      final wordSize = measure(candidate.text, textStyle);
      final commentWidth = comment.isEmpty
          ? 0.0
          : measure(comment, commentStyle).width;
      final width =
          labelSize.width +
          inlineGap +
          (stacked
              ? math.max(wordSize.width, commentWidth)
              : wordSize.width +
                    (comment.isEmpty ? 0 : commentWidth + inlineGap)) +
          _metric(option, 'paddingX') * 2;
      measured.add((
        selected: selected,
        label: label,
        candidate: candidate,
        comment: comment,
        labelStyle: labelStyle,
        textStyle: textStyle,
        commentStyle: commentStyle,
        stacked: stacked,
        labelSize: labelSize,
        wordSize: wordSize,
        width: width,
      ));
    }
    final maxOptionWidth = measured.isEmpty
        ? 0.0
        : measured.map((item) => item.width).reduce(math.max);
    final widths = <double>[];
    final candidates = <Widget>[];
    for (var index = 0; index < measured.length; index++) {
      final item = measured[index];
      final selected = item.selected;
      final label = item.label;
      final candidate = item.candidate;
      final comment = item.comment;
      final labelStyle = item.labelStyle;
      final textStyle = item.textStyle;
      final commentStyle = item.commentStyle;
      final stacked = item.stacked;
      final labelSize = item.labelSize;
      final wordSize = item.wordSize;
      final width = verticalFullWidth ? maxOptionWidth : item.width;
      final word = themePreviewOutline(
        edit(
          'pc.font.size',
          previewText(
            candidate.text,
            textStyle,
            key: ValueKey('candidate-preview-text-$index'),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        switch (highlightPath) {
          'pc.candidate.foreground' => index == 1 || visibleCount == 1,
          'pc.candidate.selectedForeground' ||
          'pc.font.size' ||
          'common.font.family' ||
          'common.font.weight' => selected,
          _ => false,
        },
      );
      final annotation = themePreviewOutline(
        edit('pc.font.commentSize', previewText(comment, commentStyle)),
        switch (highlightPath) {
          'pc.candidate.commentColor' => index == 1 || visibleCount == 1,
          'pc.candidate.selectedCommentColor' ||
          'pc.font.commentSize' => selected,
          _ => false,
        },
      );
      final number = themePreviewOutline(
        edit(
          'pc.font.labelSize',
          ThemeInkText(label, style: labelStyle),
        ),
        switch (highlightPath) {
          'pc.candidate.labelColor' => index == 1 || visibleCount == 1,
          'pc.candidate.selectedLabelColor' ||
          'pc.candidate.labelSuffix' ||
          'pc.font.labelSize' => selected,
          _ => false,
        },
      );
      final highlightItem = switch (highlightPath) {
        'pc.candidate.background' => index == 2 || visibleCount == 1,
        'pc.candidate.borderColor' ||
        'pc.candidate.hoverBackground' => index == 1 || visibleCount == 1,
        'common.accentColor' ||
        'pc.candidate.selectedBackground' ||
        'pc.candidate.selectedBorderColor' ||
        'pc.candidate.borderWidth' ||
        'pc.candidate.cornerRadius' ||
        'pc.candidate.commentPosition' ||
        'pc.candidate.verticalFullWidth' => selected,
        _ => false,
      };
      final centerInlineRow =
          !stacked &&
          ((labelStyle.fontSize ?? 0) > fontSize ||
              (comment.isNotEmpty && (commentStyle.fontSize ?? 0) > fontSize));
      widths.add(width);
      candidates.add(
        Semantics(
          label:
              '候选 ${index + 1}，${candidate.text}${comment.isEmpty ? '' : '，注释 $comment'}',
          selected: selected,
          child: ExcludeSemantics(
            excluding: onEditField == null,
            child: edit(
              selected
                  ? 'pc.candidate.selectedBackground'
                  : 'pc.candidate.background',
              CustomPaint(
                foregroundPainter: selected
                    ? themePreviewCandidateIndicator(
                        option['selectedIndicatorColor'],
                        _metric(option, 'paddingX'),
                      )
                    : null,
                child: Container(
                  key: ValueKey('candidate-preview-item-$index'),
                  width: width,
                  constraints: BoxConstraints(
                    minHeight: _metric(option, 'minHeight'),
                  ),
                  decoration: BoxDecoration(
                    color: selected && selectedGradient != null
                        ? null
                        : _color(
                            option,
                            selected
                                ? 'selectedBackground'
                                : editorPreview && index == 1
                                ? 'hoverBackground'
                                : 'background',
                          ),
                    gradient: selected ? selectedGradient : null,
                    borderRadius: BorderRadius.circular(
                      _metric(option, 'cornerRadius'),
                    ),
                  ),
                  foregroundDecoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(
                      _metric(option, 'cornerRadius'),
                    ),
                    border:
                        themePreviewBorder(highlightItem) ??
                        (!editorPreview || _metric(option, 'borderWidth') > 0
                            ? Border.all(
                                color: _color(
                                  option,
                                  selected
                                      ? 'selectedBorderColor'
                                      : 'borderColor',
                                ),
                                width: !editorPreview && selected
                                    ? math
                                          .max(
                                            1,
                                            _metric(option, 'borderWidth'),
                                          )
                                          .toDouble()
                                    : _metric(option, 'borderWidth'),
                              )
                            : null),
                  ),
                  padding: EdgeInsets.symmetric(
                    horizontal: math.min(
                      _metric(option, 'paddingX'),
                      width / 2,
                    ),
                    vertical: _metric(option, 'paddingY'),
                  ),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: alignStackedRow
                        ? Alignment.topLeft
                        : Alignment.centerLeft,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: stacked
                          ? CrossAxisAlignment.start
                          : centerInlineRow
                          ? CrossAxisAlignment.center
                          : CrossAxisAlignment.baseline,
                      textBaseline: TextBaseline.alphabetic,
                      children: [
                        if (stacked)
                          Padding(
                            padding: EdgeInsets.only(
                              top: math.max(
                                0,
                                (wordSize.height - labelSize.height) / 2,
                              ),
                            ),
                            child: number,
                          )
                        else
                          number,
                        SizedBox(width: inlineGap),
                        if (stacked)
                          Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            spacing: inlineGap / 2,
                            children: [
                              word,
                              if (comment.isNotEmpty) annotation,
                            ],
                          )
                        else ...[
                          word,
                          if (comment.isNotEmpty) ...[
                            SizedBox(width: inlineGap),
                            annotation,
                          ],
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }
    final showSeparators = option['separatorVisible'] == true;
    final navCount = (showPrevious ? 1 : 0) + (showNext ? 1 : 0);
    final navInHeader = vertical && showPreedit && navCount > 0;
    final navTotalWidth = navSize * navCount + gap * math.max(0, navCount - 1);
    final separatorCount = showSeparators ? math.max(0, visibleCount - 1) : 0;
    final candidateWidth = vertical
        ? math.max(maxOptionWidth, navInHeader ? 0.0 : navTotalWidth)
        : widths.reduce((a, b) => a + b) +
              gap * (visibleCount + navCount + separatorCount - 1) +
              separatorCount +
              navSize * navCount;
    final separator = !showSeparators
        ? null
        : edit(
            'pc.candidate.separatorColor',
            Padding(
              padding: vertical
                  ? EdgeInsets.symmetric(vertical: gap)
                  : EdgeInsets.symmetric(horizontal: gap),
              child: Center(
                widthFactor: 1,
                heightFactor: 1,
                child: Container(
                  width: vertical ? candidateWidth : 1,
                  height: vertical
                      ? 1
                      : math.max(
                          1.0,
                          _metric(option, 'minHeight') -
                              2 * _metric(option, 'paddingY'),
                        ),
                  color: _color(option, 'separatorColor'),
                ),
              ),
            ),
          );
    final navHighlight = highlightPath?.startsWith('pc.navigation.') ?? false;
    Widget navWidget(Widget child) => themePreviewOutline(child, navHighlight);
    final navCluster = navCount == 0
        ? null
        : navWidget(
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (showPrevious) arrow('‹', '上一页'),
                if (showPrevious && showNext) SizedBox(width: gap),
                if (showNext) arrow('›', '下一页'),
              ],
            ),
          );
    final items = <Widget>[
      for (var index = 0; index < candidates.length; index++) ...[
        if (index > 0) separator ?? SizedBox(width: gap, height: gap),
        candidates[index],
      ],
      if (!navInHeader && navCluster != null) ...[
        SizedBox(width: gap, height: gap),
        navCluster,
      ],
    ];
    final preeditPadding = (panel['preeditPaddingX'] as num? ?? 0).toDouble();
    Widget preeditRoom(Widget child) => ConstrainedBox(
      constraints: BoxConstraints(
        minHeight: (panel['preeditMinHeight'] as num? ?? 0).toDouble(),
      ),
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: preeditPadding),
        child: Align(
          alignment: Alignment.centerLeft,
          widthFactor: 1,
          heightFactor: 1,
          child: child,
        ),
      ),
    );
    final preeditMeasuredWidth =
        measure(preeditText, preeditStyle).width + 2 * preeditPadding;
    final headerMinWidth = showPreedit
        ? (navInHeader
              ? preeditMeasuredWidth + gap + navTotalWidth
              : preeditMeasuredWidth)
        : 0.0;
    final naturalWidth = math.max(candidateWidth, headerMinWidth);
    final candidateList = Flex(
      key: const ValueKey('candidate-preview-candidates'),
      direction: vertical ? Axis.vertical : Axis.horizontal,
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: vertical
          ? CrossAxisAlignment.start
          : alignStackedRow
          ? CrossAxisAlignment.stretch
          : CrossAxisAlignment.center,
      children: items,
    );
    return Center(
      heightFactor: 1,
      child: RepaintBoundary(
        key: const ValueKey('candidate-preview-image'),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final width = math.max(
              naturalWidth + padding.horizontal,
              _metric(panel, 'minWidth'),
            );
            final configuredMaxWidth =
                maxPanelWidth ??
                ((theme['ui'] as Map?)?['candidatePanelMaxWidth'] as num?)
                    ?.toDouble();
            final widthLimit = configuredMaxWidth == null
                ? constraints.maxWidth
                : math.min(constraints.maxWidth, configuredMaxWidth);
            return Semantics(
              container: true,
              label: '候选窗预览',
              child: edit(
                'pc.panel.background',
                Container(
                  key: const ValueKey('candidate-panel-preview'),
                  width: math.min(width, widthLimit),
                  constraints: BoxConstraints(
                    maxHeight: math.min(360, _metric(panel, 'maxHeight')),
                  ),
                  clipBehavior: Clip.antiAlias,
                  decoration: BoxDecoration(
                    color: image == null && gradient == null
                        ? background
                        : null,
                    gradient: image == null ? gradient : null,
                    boxShadow: themePreviewShadows(panel['shadowStyle']),
                    borderRadius: BorderRadius.circular(
                      _metric(panel, 'cornerRadius'),
                    ),
                  ),
                  foregroundDecoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(
                      _metric(panel, 'cornerRadius'),
                    ),
                    border:
                        themePreviewBorder(
                          (highlightPath?.startsWith('pc.panel.') ?? false) ||
                              highlightPath == 'common.backgroundColor' ||
                              highlightPath == 'common.cornerRadius',
                        ) ??
                        (!editorPreview || _metric(panel, 'borderWidth') > 0
                            ? Border.all(
                                color: _color(panel, 'borderColor'),
                                width: _metric(panel, 'borderWidth'),
                              )
                            : null),
                  ),
                  child: CustomPaint(
                    painter: _topLight(panel),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.topLeft,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (showPreedit) ...[
                            if (navInHeader && navCluster != null)
                              SizedBox(
                                width: naturalWidth,
                                child: Row(
                                  mainAxisAlignment:
                                      MainAxisAlignment.spaceBetween,
                                  crossAxisAlignment: CrossAxisAlignment.center,
                                  children: [
                                    Flexible(
                                      child: preeditRoom(
                                        themePreviewOutline(
                                          edit(
                                            'pc.font.preeditSize',
                                            previewText(
                                              preeditText,
                                              preeditStyle,
                                              semanticsLabel:
                                                  '预编辑 $preeditText',
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          ),
                                          highlightPath ==
                                              'pc.font.preeditSize',
                                        ),
                                      ),
                                    ),
                                    SizedBox(width: gap),
                                    navCluster,
                                  ],
                                ),
                              )
                            else
                              preeditRoom(
                                themePreviewOutline(
                                  edit(
                                    'pc.font.preeditSize',
                                    previewText(
                                      preeditText,
                                      preeditStyle,
                                      semanticsLabel: '预编辑 $preeditText',
                                    ),
                                  ),
                                  highlightPath == 'pc.font.preeditSize',
                                ),
                              ),
                            SizedBox(height: _metric(panel, 'preeditGap')),
                          ],
                          if (alignStackedRow)
                            IntrinsicHeight(child: candidateList)
                          else
                            candidateList,
                        ],
                      ),
                    ).withThemeBackground(image, padding: padding),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}
