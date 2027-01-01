import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';

import '../app/keyboard_variants.dart' show keyboardBaseId;
import '../rust/api/types.dart';
import 'app_icons.dart';
import 'features/keyboard/key_commands.dart'
    show isSingleAsciiLetter, resolveTapCommand, showsCustomFunctionKeyText;
import 'features/skin/theme_background_preview.dart';
import 'keyboard_texture.dart';
import 'theme.dart';
import 'theme_ink_text.dart';

part 'press_fx_preview.dart';

/// Canonical hint sign in `KeyTaoIcons` for each of the four edit actions.
const editActionHintSigns = <String, String>{
  'selectAll': '\u2611', // ☑ -> select-all
  'copy': '\u2750', // ❐ -> copy
  'cut': '\u2702', // ✂ -> scissors
  'paste': '\u25A3', // ▣ -> clipboard
};

/// Returns the canonical `KeyTaoIcons` glyph when [text] represents one of the
/// four edit-action icons (`☑`, `❐`, `✂`, `▣`, look-alikes `✁`/`✄` for cut,
/// with optional U+FE0E/U+FE0F variation selectors) in an edit-icon context.
/// Returns null otherwise (and always returns null when [isEditContext] is
/// false so typed symbol/emoji entries keep their system font).
String? editIconGlyphFor(String? text, {bool isEditContext = true}) {
  if (!isEditContext || text == null || text.isEmpty) return null;
  final stripped = text.trim().replaceAll('\uFE0E', '').replaceAll('\uFE0F', '');
  return switch (stripped) {
    '\u2611' => '\u2611',
    '\u2750' => '\u2750',
    '\u2702' || '\u2701' || '\u2704' => '\u2702',
    '\u25A3' => '\u25A3',
    _ => null,
  };
}

/// Applies `KeyTaoIcons` with no system font fallback for an edit-action glyph.
TextStyle editIconStyle(TextStyle base) => base.copyWith(
  fontFamily: 'KeyTaoIcons',
  fontFamilyFallback: const [],
  fontWeight: FontWeight.w400,
);

String _stripVariationSelectors(String text) =>
    text.trim().replaceAll('\uFE0E', '').replaceAll('\uFE0F', '');

/// Resolves [text] on [key] to its `AppIcons` glyph, or null when it must
/// stay text.
///
/// Unified rule for the four edit signs (`☑ ❐ ✂ ▣`, plus cut look-alikes
/// `✁ ✄`) and the signs of Section H (`⌫ ↵ ↩ ⏎ ⇧ ⇪ 🌐 ▾ ⌄ ⌃ × ↻ →`),
/// compared without variation selectors (U+FE0E / U+FE0F):
/// (a) if any command on [key] (tap, long press, swipes, alternates, and their
///     English variants) types exactly [text] (types `input`, `directInput`,
///     `rimeInput`, or an implicit tap/alternate character), return null so it
///     stays text wherever it stands on [key];
/// (b) otherwise return the icon only when [key] has a command that types
///     nothing.
IconData? iconForKeySign(
  Map<String, dynamic> key,
  String? text, {
  bool filled = false,
}) {
  if (text == null || text.isEmpty) return null;
  final stripped = _stripVariationSelectors(text);
  final candidate = switch (stripped) {
    '\u2611' => AppIcons.selectAll,
    '\u2750' => AppIcons.editCopy,
    '\u2702' || '\u2701' || '\u2704' => AppIcons.scissors,
    '\u25A3' => AppIcons.clipboardHint,
    '⌫' => filled ? AppIcons.backspaceFilled : AppIcons.backspace,
    '↵' || '↩' || '⏎' => AppIcons.cornerDownLeft,
    '⇧' => filled ? AppIcons.arrowBigUpFilled : AppIcons.arrowBigUp,
    '⇪' => filled ? AppIcons.arrowBigUpLinesFilled : AppIcons.arrowBigUpLines,
    '🌐' => AppIcons.world,
    '▾' || '⌄' => AppIcons.chevronDown,
    '⌃' => AppIcons.chevronUp,
    '×' => AppIcons.x,
    '↻' => AppIcons.refresh,
    '→' => AppIcons.arrowRight,
    _ => null,
  };
  if (candidate == null) return null;

  var hasNonTyping = false;
  bool matchesText(Object? raw) =>
      raw is String &&
      raw.isNotEmpty &&
      _stripVariationSelectors(raw) == stripped;

  bool inspectCommand(Object? raw) {
    if (raw is! Map) return false;
    final type = (raw['type'] as String?)?.trim();
    if (type == null || type.isEmpty) return false;
    if (const {'input', 'directInput', 'rimeInput'}.contains(type)) {
      return matchesText(raw['value']) || matchesText(raw['fallbackValue']);
    }
    hasNonTyping = true;
    return false;
  }

  for (final field in const [
    'action',
    'asciiAction',
    'longPress',
    'asciiLongPress',
    'swipeUp',
    'swipeDown',
    'swipeLeft',
    'swipeRight',
    'asciiSwipeUp',
    'asciiSwipeDown',
    'asciiSwipeLeft',
    'asciiSwipeRight',
  ]) {
    if (inspectCommand(key[field])) return null;
  }

  if (key['action'] is! Map) {
    final tapValue = (key['value'] as String?)?.isNotEmpty == true
        ? key['value']
        : key['label'];
    if (matchesText(tapValue) || matchesText(key['rimeValue'])) return null;
    if (key['asciiAction'] is! Map) {
      final asciiTapValue = (key['asciiValue'] as String?)?.isNotEmpty == true
          ? key['asciiValue']
          : key['asciiLabel'];
      if (matchesText(asciiTapValue)) return null;
    }
  }

  for (final field in const ['alternates', 'asciiAlternates']) {
    final list = key[field];
    if (list is! List) continue;
    for (final item in list) {
      if (item is! Map) continue;
      if (item['action'] is Map) {
        if (inspectCommand(item['action'])) return null;
      } else {
        final altValue = (item['value'] as String?)?.isNotEmpty == true
            ? item['value']
            : item['label'];
        if (matchesText(altValue) || matchesText(item['rimeValue'])) {
          return null;
        }
      }
    }
  }

  return hasNonTyping ? candidate : null;
}

/// Icon and name of what a toolbar button does, the same on every platform
/// (`crates/keytao-theme/fixtures/toolbar_icons.json`). Null for actions that type text.
({IconData icon, String label})? toolbarActionIconFor(
  String? type,
  String? value,
) {
  final (icon, label) = switch ((type, value)) {
    (null || '' || 'input' || 'directInput' || 'rimeInput', _) => (null, ''),
    ('mode', 'chinese') => (AppIcons.alphabetChinese, '中文'),
    ('mode', 'ascii' || 'english') => (AppIcons.alphabetLatin, '英文'),
    ('mode', _) => (AppIcons.language, '中英切换'),
    ('edit', 'undo') => (AppIcons.arrowBackUp, '撤销'),
    ('edit', 'redo') => (AppIcons.arrowForwardUp, '重做'),
    ('edit', 'forwardDelete') => (AppIcons.forwardDelete, '向后删'),
    ('edit', 'paste') => (AppIcons.clipboardText, '粘贴'),
    ('edit', 'copy') => (AppIcons.editCopy, '复制'),
    ('edit', 'cut') => (AppIcons.scissors, '剪切'),
    ('edit', 'selectAll') => (AppIcons.selectAll, '全选'),
    ('edit', 'lineStart' || 'home') => (AppIcons.arrowBarToLeft, '行首'),
    ('edit', 'lineEnd' || 'end') => (AppIcons.arrowBarToRight, '行尾'),
    ('edit', 'cursorLeft' || 'left') => (AppIcons.arrowLeft, '左移'),
    ('edit', 'cursorRight' || 'right') => (AppIcons.arrowRight, '右移'),
    ('edit', 'cursorUp') => (AppIcons.arrowUp, '上移'),
    ('edit', 'cursorDown') => (AppIcons.arrowDown, '下移'),
    ('edit', 'selectLeft') => (AppIcons.arrowLeftDashed, '向左选'),
    ('edit', 'selectRight') => (AppIcons.arrowRightDashed, '向右选'),
    ('edit', 'toggleSelection') => (AppIcons.marquee, '选区'),
    ('edit', 'clearAll') => (AppIcons.trash, '清空'),
    ('edit', 'tab') => (AppIcons.indentIncrease, '制表符'),
    ('edit', 'repeatCommit') => (AppIcons.repeat, '重复上次'),
    ('edit', _) => (AppIcons.cursorText, '编辑'),
    ('panel', 'clipboard') => (AppIcons.clipboard, '剪贴板'),
    ('panel', 'phrases') => (AppIcons.message, '短语'),
    ('panel', 'settings') => (AppIcons.settings, '设置'),
    ('panel', 'close') => (AppIcons.x, '关闭'),
    ('panel', 'ai') => (AppIcons.sparkles, 'AI'),
    ('panel', 'rime') => (AppIcons.layoutGrid, 'Rime'),
    ('panel', _) => (AppIcons.keyboard, '面板'),
    ('openPage', 'add-word') => (AppIcons.textPlus, '加词'),
    ('openPage', 'settings') => (AppIcons.settings, '设置'),
    ('openPage', _) => (AppIcons.externalLink, '应用页面'),
    ('keyboardMode', 'editor') => (AppIcons.cursorText, '选择'),
    ('keyboardMode', 'emoji' || 'emoji:last') => (AppIcons.moodSmile, 'Emoji'),
    ('keyboardMode', 'numbers') => (AppIcons.numbers, '123'),
    ('keyboardMode', 'symbols' || 'symbols:last') => (AppIcons.hash, '符号'),
    ('keyboardMode', 'letters') => (AppIcons.abc, 'ABC'),
    ('keyboardMode', 'back') => (AppIcons.chevronLeft, '返回'),
    ('rimeMenu' || 'rimeSchema' || 'rimeOption', _) => (
      AppIcons.layoutGrid,
      'Rime',
    ),
    ('oneHanded', _) => (AppIcons.layoutSidebar, '单手'),
    ('floating', _) => (AppIcons.pictureInPicture, '悬浮'),
    ('dismissKeyboard', _) => (AppIcons.keyboardHide, '收起'),
    ('backspace' || 'backspaceGesture', _) => (AppIcons.backspace, '退格'),
    ('enter', _) => (AppIcons.cornerDownLeft, '回车'),
    ('space', _) => (AppIcons.space, '空格'),
    ('reset', _) => (AppIcons.refresh, '清空编码'),
    ('nextInputMethod' || 'keyboardPicker', _) => (AppIcons.world, '切换输入法'),
    ('nextCandidatePage', _) => (AppIcons.chevronRight, '下一页'),
    ('previousCandidatePage', _) => (AppIcons.chevronLeft, '上一页'),
    ('shift', _) => (AppIcons.arrowBigUp, '大写'),
    ('setting', _) => (AppIcons.settings, '设置'),
    _ => (AppIcons.keyboard, '键盘'),
  };
  return icon == null ? null : (icon: icon, label: label);
}

final _generatedToolbarLabel = RegExp(r'^快捷\d+$');

/// The words the user gave a toolbar button. Null when there are none: an
/// empty label, or a name KeyTao itself saved as the label (行首, 快捷1).
String? toolbarWords(Map<dynamic, dynamic> button) {
  final words = ((button['label'] as String?) ?? '').trim();
  if (words.isEmpty || _generatedToolbarLabel.hasMatch(words)) return null;
  final action = button['action'];
  if (action is! Map) return words;
  final type = action['type'] as String?;
  final name = type == 'mode'
      ? null
      : toolbarActionIconFor(type, action['value'] as String?)?.label;
  return words == name ? null : words;
}

Border? themePreviewBorder(bool highlighted) =>
    highlighted ? Border.all(color: const Color(0xFFE02020), width: 0.5) : null;

Widget themePreviewOutline(Widget child, bool highlighted) => highlighted
    ? DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: BoxDecoration(border: themePreviewBorder(true)),
        child: child,
      )
    : child;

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
/// The first layer lies on top, as in CSS; Flutter paints the last one on top.
List<BoxShadow> themePreviewShadows(Object? value) => [
  for (final layer
      in (value is List ? value : [value, (value as Map?)?['contact']])
          .reversed)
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
  const _SelectedKeyRingPainter({
    required this.color,
    required this.radius,
    this.offset = 2,
    this.width = 2,
  });

  final Color color;
  final double radius, offset, width;

  @override
  void paint(Canvas canvas, Size size) {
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
      color != oldDelegate.color ||
      radius != oldDelegate.radius ||
      offset != oldDelegate.offset ||
      width != oldDelegate.width;
}

class _KeySurfaceDecoration extends BoxDecoration {
  _KeySurfaceDecoration({
    super.color,
    super.border,
    required BorderRadius super.borderRadius,
    Gradient? gradient,
    ({List<BoxShadow> layers, bool legacy})? shadows,
    this.ripple,
  }) : _legacyShadows = shadows?.legacy ?? true,
       super(
         // BoxDecoration drops the colour when a gradient is set.
         gradient: gradient is LinearGradient && color != null
             ? LinearGradient(
                 begin: gradient.begin,
                 end: gradient.end,
                 stops: gradient.stops,
                 colors: [
                   for (final stop in gradient.colors)
                     Color.alphaBlend(stop, color),
                 ],
               )
             : gradient,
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
  double keyInsetY = 0.0,
}) {
  final safeRows = math.max(1, rows);
  final safeGap = math.max(0.0, configuredGap);
  final safeInsetY = math.max(0.0, keyInsetY);
  double barInsetFor(double gap) {
    final maxInset = math.max(0.0, (barHeight - 30.0) / 2.0);
    final minInset = math.min(4.0, maxInset);
    return (gap + safeInsetY).clamp(minInset, maxInset);
  }

  var gap = safeGap;
  var inset = barInsetFor(gap);
  var start = math.max(0.0, gap + safeInsetY - inset);
  var rowHeight = (keyboardHeight - start - safeRows * gap) / safeRows;
  if (rowHeight < minKeyHeight) {
    final lower = math.min(2.0, safeGap);
    gap = ((keyboardHeight - safeRows * minKeyHeight) / safeRows).clamp(
      lower,
      safeGap,
    );
    inset = barInsetFor(gap);
    start = math.max(0.0, gap + safeInsetY - inset);
    rowHeight = (keyboardHeight - start - safeRows * gap) / safeRows;
  }
  return MobileKeyboardRowMetrics(
    rowHeight: math.max(0.0, rowHeight),
    verticalGap: gap,
    barInset: inset,
    rowStart: start,
  );
}

/// Geometry for a tabbed emoji or symbol page (Section D).
@immutable
class MobileTabbedPageMetrics {
  const MobileTabbedPageMetrics({
    required this.headerTop,
    required this.headerHeight,
    required this.bodyTop,
    required this.bodyHeight,
    required this.footerTop,
    required this.footerHeight,
    required this.verticalGap,
    required this.outerInset,
    required this.horizontalGap,
    required this.columns,
    required this.cellHeight,
  });

  final double headerTop;
  final double headerHeight;
  final double bodyTop;
  final double bodyHeight;
  final double footerTop;
  final double footerHeight;
  final double verticalGap;
  final double outerInset;
  final double horizontalGap;
  final int columns;
  final double cellHeight;
}

/// Computes header, scrollable body, footer, and grid columns for a tabbed
/// emoji or symbol page (Section D).
MobileTabbedPageMetrics computeMobileTabbedPageMetrics({
  required double totalHeight,
  required double width,
  required double barHeight,
  required double configuredGap,
  required double outerInset,
  required double horizontalGap,
  required bool wideCells,
}) {
  final safeGap = math.max(0.0, configuredGap);
  final safeInset = math.max(0.0, outerInset);
  final bodyWidth = math.max(1.0, width - 2 * safeInset);
  final safeHG = math.min(
    math.max(0.0, horizontalGap),
    bodyWidth / 10.0,
  );

  final maxBarInset = math.max(0.0, (barHeight - 30.0) / 2.0);
  final minBarInset = math.min(4.0, maxBarInset);
  var headerTop = safeGap.clamp(minBarInset, maxBarInset);
  var headerHeight = math.max(30.0, barHeight - 2 * headerTop);
  var footerHeight = 44.0;
  var topBodyGap = math.max(safeGap, headerTop);
  var bottomBodyGap = safeGap;
  var footerBottomGap = safeGap;

  double availableBody() =>
      totalHeight -
      headerTop -
      headerHeight -
      topBodyGap -
      bottomBodyGap -
      footerHeight -
      footerBottomGap;

  const minBody = 42.0;
  var deficit = minBody - availableBody();
  if (deficit > 0) {
    final cutFooter = math.min(deficit, math.max(0.0, footerHeight - 36.0));
    footerHeight -= cutFooter;
    deficit -= cutFooter;
  }
  if (deficit > 0) {
    final cutHeader = math.min(deficit, math.max(0.0, headerHeight - 30.0));
    headerHeight -= cutHeader;
    deficit -= cutHeader;
  }
  if (deficit > 0) {
    final minGap = math.min(2.0, safeGap);
    final gapSum = headerTop + topBodyGap + bottomBodyGap + footerBottomGap;
    final minSum = minGap * 4;
    if (gapSum > minSum) {
      final cut = math.min(deficit, gapSum - minSum);
      final scale = (gapSum - cut) / gapSum;
      headerTop *= scale;
      topBodyGap *= scale;
      bottomBodyGap *= scale;
      footerBottomGap *= scale;
    }
  }

  final bodyTop = headerTop + headerHeight + topBodyGap;
  final footerTop = math.max(
    bodyTop,
    totalHeight - footerBottomGap - footerHeight,
  );
  final bodyHeight = math.max(0.0, footerTop - bottomBodyGap - bodyTop);
  final columns = wideCells
      ? math.max(4, (bodyWidth / 112.0).floor())
      : math.max(8, (bodyWidth / 56.0).floor());

  return MobileTabbedPageMetrics(
    headerTop: headerTop,
    headerHeight: headerHeight,
    bodyTop: bodyTop,
    bodyHeight: bodyHeight,
    footerTop: footerTop,
    footerHeight: footerHeight,
    verticalGap: safeGap,
    outerInset: safeInset,
    horizontalGap: safeHG,
    columns: columns,
    cellHeight: 42.0,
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
    this.topRow,
    this.editorPreview = false,
    this.showToolbar = true,
    this.fullHeight = false,
    this.previewWidth,
    this.layoutOverride,
    this.layoutJsonOverride,
    this.toolbarButtonsOverride,
    this.layerName = 'letters',
    this.asciiMode = false,
    this.shifted = false,
    this.spaceVoiceAvailable = false,
    this.selectedKey,
    this.selectedKeyColor,
    this.keyOutline,
    this.onKeyTap,
    this.onLayerTap,
    this.onAddFirstEntry,
    this.recentEntries = const [],
    this.mnemonicHintsOverride,
    this.fontFamily,
    this.highlightPath,
    this.keyboardSettings,
    this.onEditField,
    this.pressFxDemoNonce = 0,
    this.focusedPreviewKey,
    this.onFocusPreviewKey,
    this.pressedKey,
    this.backgroundCacheWidth,
    this.backgroundCacheHeight,
    this.backgroundFallbackDirs = const [],
    this.staticPaint = false,
  });

  final Map<String, dynamic> theme;
  final String? userRoot;
  final String schemeName;
  final Widget? logo;
  final List<({String text, String comment})> candidates;
  final bool showCandidates;

  /// Drawn in the row above the keys in place of candidates or the toolbar.
  final Widget? topRow;
  final bool editorPreview;
  final bool showToolbar;
  final bool fullHeight;
  final double? previewWidth;
  final Map<String, dynamic>? layoutOverride;
  final String? layoutJsonOverride;
  final List<Map<String, dynamic>>? toolbarButtonsOverride;
  final String layerName;
  final bool asciiMode;
  final bool shifted;
  final bool spaceVoiceAvailable;
  final (int, int)? selectedKey;
  final Color? selectedKeyColor;

  /// A line around every key, for the edges that a theme leaves out.
  final Color? keyOutline;
  final void Function(int row, int col)? onKeyTap;
  final ValueChanged<String>? onLayerTap;
  final VoidCallback? onAddFirstEntry;
  final List<String> recentEntries;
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
  final int? backgroundCacheWidth;
  final int? backgroundCacheHeight;
  final List<String> backgroundFallbackDirs;

  /// When true (non-interactive thumbnails), paints simple key rows on one
  /// [CustomPaint] canvas instead of building hundreds of per-key render
  /// objects and retained text paragraphs.
  final bool staticPaint;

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
    'keytao.keydo30',
    'keytao.pinyin9',
    'keytao.lssp_3x5',
    'keytao.bopomofo',
    'keytao.stroke',
    'keytao.handwriting',
    'keytao.japanese',
  };
  static final _cjk = RegExp(r'[\u3400-\u9fff]');
  static final _layoutCache = Expando<Map<String, dynamic>>();
  static final _overrideLayoutCache = <String, Map<String, dynamic>>{};
  static const _maxOverrideLayouts = 12;

  /// Clears parsed layout-JSON overrides cached across previews.
  static void clearLayoutCache() => _overrideLayoutCache.clear();

  static const _bundledEditActions = <String, String>{
    'a': 'selectAll',
    'x': 'cut',
    'c': 'copy',
    'v': 'paste',
  };

  static final _bundledRows = <List<_PreviewKey>>[
    for (final (index, (labels, hints)) in _letterRows.indexed)
      [
        if (index == 2)
          const _PreviewKey(
            '⇧',
            action: 'shift',
            weight: 1.3,
            raw: {'label': '⇧', 'action': {'type': 'shift'}},
          ),
        for (final (index, label) in labels.split('').indexed)
          _PreviewKey(
            label,
            hint: hints[index],
            raw: {
              'label': label,
              'value': label,
              'hint': hints[index],
              if (_bundledEditActions[label] case final verb?)
                'longPress': {'type': 'edit', 'value': verb},
            },
          ),
        if (index == 2)
          const _PreviewKey(
            '⌫',
            action: 'backspace',
            weight: 1.3,
            raw: {'label': '⌫', 'action': {'type': 'backspace'}},
          ),
      ],
    const [
      _PreviewKey(
        '123',
        action: 'keyboardMode',
        weight: 1.15,
        raw: {'label': '123', 'action': {'type': 'keyboardMode'}},
      ),
      _PreviewKey(
        '，',
        asciiLabel: ',',
        hint: '!',
        raw: {'label': '，', 'asciiLabel': ',', 'hint': '!'},
      ),
      _PreviewKey(
        '空格',
        action: 'space',
        weight: 4.2,
        raw: {'label': '空格', 'action': {'type': 'space'}},
      ),
      _PreviewKey(
        '。',
        asciiLabel: '.',
        hint: '?',
        raw: {'label': '。', 'asciiLabel': '.', 'hint': '?'},
      ),
      _PreviewKey(
        '换行',
        asciiLabel: 'Return',
        action: 'enter',
        weight: 1.3,
        raw: {'label': '换行', 'asciiLabel': 'Return', 'action': {'type': 'enter'}},
      ),
    ],
  ];

  Map<String, dynamic>? _layout() {
    if (layoutOverride != null) return layoutOverride;
    final override = layoutJsonOverride;
    if (override != null && override.isNotEmpty) {
      final cached = _overrideLayoutCache.remove(override);
      if (cached != null) {
        return _overrideLayoutCache[override] = cached;
      }
      final parsed = jsonDecode(override) as Map<String, dynamic>;
      while (_overrideLayoutCache.length >= _maxOverrideLayouts) {
        _overrideLayoutCache.remove(_overrideLayoutCache.keys.first);
      }
      return _overrideLayoutCache[override] = parsed;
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
    final screen = previewWidth != null
        ? Size(previewWidth!, 0)
        : MediaQuery.sizeOf(context);
    final width =
        previewWidth ??
        (mobilePreview && screen.width > 0 ? screen.width : 390.0);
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
    final missingRows = nativeRows == null || nativeRows.isEmpty;
    final letterRows = missingRows
        ? (layerName == 'letters' ? _bundledRows : const <List<_PreviewKey>>[])
        : [
            for (final row in nativeRows.cast<List<dynamic>>())
              row
                  .cast<Map<String, dynamic>>()
                  .map(_PreviewKey.fromJson)
                  .toList(),
          ];
    // The writing keyboard does not use the scheme: its space key keeps its own label.
    final hasHandwritingPad =
        (layout?['rows'] as List?)?.any(
          (row) =>
              row is List &&
              row.any(
                (key) =>
                    key is Map &&
                    key['action'] is Map &&
                    key['action']['type'] == 'handwriting',
              ),
        ) ??
        false;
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
    final rawLayoutId = layout == null ? 'keytao.qwerty26' : layout['id'];
    final layoutId = rawLayoutId is String
        ? keyboardBaseId(rawLayoutId)
        : rawLayoutId;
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
    final insetX = (keyboard['keyInsetX'] as num?)?.toDouble() ?? 0;
    final insetY = (keyboard['keyInsetY'] as num?)?.toDouble() ?? 0;
    final rowMetrics = computeMobileKeyboardRowMetrics(
      keyboardHeight: configuredHeight,
      barHeight: configuredBarHeight,
      rows: rows.length,
      configuredGap: gapFloor,
      minKeyHeight: ios && compactLandscape ? 32.0 : 36.0,
      keyInsetY: insetY,
    );
    final keyHeight = rowMetrics.rowHeight;
    final verticalGap = rowMetrics.verticalGap;
    final rowStart = rowMetrics.rowStart;
    final barItemHeight = rowMetrics.barItemHeight(configuredBarHeight);
    final height = barHeight + configuredHeight;
    final fadeStart = barHeight + rowStart + keyHeight + verticalGap;
    final path = highlightPath ?? '';
    const candidatePath = 'mobile.candidateBar.';
    final candidateField = path.startsWith(candidatePath)
        ? path.substring(candidatePath.length)
        : null;
    final tabbedPage = candidateField == 'expandedBackground'
        ? null
        : _extractTabbedSymbolPage(
            layerName,
            letterRows,
            layout,
            asciiMode,
            editorMode: onKeyTap != null,
          );
    final showFull =
        mobilePreview || editorPreview || fullHeight || tabbedPage != null;
    final visibleHeight = showFull
        ? height
        : math.min(height, fadeStart + keyHeight);
    double rowWeight(List<_PreviewKey> row) =>
        row.fold(0.0, (weight, key) => weight + key.spanWeight);
    final referenceRow = rows.fold(const <_PreviewKey>[], (a, b) {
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
    final toolbarField = path.startsWith(toolbarPath)
        ? path.substring(toolbarPath.length)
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
    final functionCommands = switch (keyboard['functionCommands']) {
      final List list => list.whereType<String>().toSet(),
      _ => const {
        'mode',
        'keyboardMode',
        'space',
        'enter',
        'backspace',
        'reset',
        'keyboardPicker',
        'nextInputMethod',
      },
    };
    Map<String, dynamic>? resolveGroup(String? groupName) {
      if (groupName == null || groupName.isEmpty) return null;
      final group = rawKeyGroups[groupName];
      if (group is! Map<String, dynamic>) return null;
      final preferred = group[isDarkTheme ? 'dark' : 'light'];
      if (preferred is Map<String, dynamic>) return preferred;
      final fallback = group[isDarkTheme ? 'light' : 'dark'];
      return fallback is Map<String, dynamic> ? fallback : null;
    }

    String targetForSpec(_PreviewKey spec, {bool accentSampleFlag = false}) {
      final act = asciiMode ? (spec.asciiAction ?? spec.action) : spec.action;
      final groupName = (showMnemonics ? spec.mnemonic?.group : null) ?? spec.group;
      final fn =
          functionCommands.contains(act) ||
          (groupName == 'tone' && resolveGroup(groupName) == null);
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

    Widget wrapInteractiveKey(
      Widget Function(bool, [_PressFrame?]) buildKey,
      int? layerRow,
      int? layerCol, {
      bool pressFxKey = false,
      _PressFx? fx,
      String? glyph,
      bool glyphIsEditIcon = false,
      bool plainTap = false,
      double pressRadius = 0,
    }) {
      if (layerRow == null || layerCol == null) {
        if (pressFxKey) {
          return _PressFxPreviewKey(
            buildChild: buildKey,
            fx: fx,
            glyph: glyph,
            glyphIsEditIcon: glyphIsEditIcon,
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
        if (!isSelected && keyOutline == null) return child;
        final ringRadius =
            pressRadius > 0 ? pressRadius : _metric(baseKey, 'cornerRadius');
        if (!isSelected) {
          return CustomPaint(
            foregroundPainter: _SelectedKeyRingPainter(
              color: keyOutline!,
              radius: ringRadius,
              offset: -1,
              width: 1,
            ),
            child: child,
          );
        }
        final highlight = selectedKeyColor ?? const Color(0xFF0A84FF);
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
          glyphIsEditIcon: glyphIsEditIcon,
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

    String labelOf(_PreviewKey spec, Map<String, dynamic>? resolvedTap) {
      final label = asciiMode && spec.asciiLabel != null
          ? spec.asciiLabel!
          : spec.label;
      final tapType = resolvedTap?['type'] as String?;
      final tapValue =
          (resolvedTap?['value'] as String?) ??
          (asciiMode ? (spec.asciiValue ?? spec.value ?? spec.label) : (spec.value ?? spec.label));
      final canCaseFold = tapType == null || tapType == 'input';
      return shifted && canCaseFold && isSingleAsciiLetter(tapValue)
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
      final resolvedBubbleTap = resolveTapCommand(
        spec.raw,
        english: asciiMode,
        layer: layerName,
      );
      final bubbleAction = resolvedBubbleTap['type'] as String?;
      final bubbleRawLabel = labelOf(spec, resolvedBubbleTap);
      final bubbleSignIcon = spec.icon == 'label'
          ? null
          : iconForKeySign(
              spec.raw,
              bubbleRawLabel,
              filled:
                  spec.icon == 'filled' ||
                  (bubbleAction == 'shift' && shifted),
            );
      final bubbleFontSize = number(
        'fontSize',
        28 * _metric(style, 'fontScale'),
      );
      final bubbleColor = color('foreground', 'pressedForeground');
      final bubbleTextStyle = textStyle(
        bubbleFontSize,
        bubbleColor,
        _weight(style['fontWeight']),
      );
      final bubbleMetrics = ThemeFontInkCache.instance.lookup(bubbleTextStyle);
      final fittedBubbleSize = bubbleMetrics.measured
          ? bubbleMetrics.fittedFontSize(bubbleFontSize, math.max(12.0, h - 4))
          : bubbleFontSize;
      final effectiveBubbleStyle = bubbleTextStyle.copyWith(
        fontSize: fittedBubbleSize,
        height: bubbleMetrics.needsSafeLineHeight
            ? math.max(2.6, bubbleMetrics.inkHeightEm + 1.4)
            : bubbleTextStyle.height,
        leadingDistribution: bubbleMetrics.needsSafeLineHeight
            ? TextLeadingDistribution.even
            : null,
      );
      var bubbleTopPad = 0.0;
      var bubbleBottomPad = 0.0;
      if (bubbleMetrics.measured) {
        final desiredBase = bubbleMetrics.centeredBaseline(h, fittedBubbleSize);
        final paraHeight =
            (effectiveBubbleStyle.height != null
                ? effectiveBubbleStyle.height! * fittedBubbleSize
                : (bubbleMetrics.paraBotEm - bubbleMetrics.paraTopEm) *
                      fittedBubbleSize);
        final paraBase = effectiveBubbleStyle.height != null
            ? (paraHeight -
                          (bubbleMetrics.paraBotEm - bubbleMetrics.paraTopEm) *
                              fittedBubbleSize) *
                      0.5 -
                  bubbleMetrics.paraTopEm * fittedBubbleSize
            : -bubbleMetrics.paraTopEm * fittedBubbleSize;
        final centeredBase = (h - paraHeight) * 0.5 + paraBase;
        final shift = desiredBase - centeredBase;
        if (shift > 0) {
          bubbleTopPad = shift * 2.0;
        } else if (shift < 0) {
          bubbleBottomPad = -shift * 2.0;
        }
      }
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
          padding: EdgeInsets.only(top: bubbleTopPad, bottom: bubbleBottomPad),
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
          child: bubbleSignIcon != null
              ? Icon(bubbleSignIcon, size: bubbleFontSize, color: bubbleColor)
              : Text(
                  bubbleRawLabel,
                  textScaler: TextScaler.noScaling,
                  style: effectiveBubbleStyle,
                ),
        ),
      );
    }

    bool isDefaultSpaceLabel(String label, double weight) {
      final trimmed = label.trim();
      if (trimmed.isEmpty ||
          trimmed == '空格' ||
          trimmed == 'スペース' ||
          trimmed.toLowerCase() == 'space') {
        return true;
      }
      return trimmed == '空白' && weight >= 1.5;
    }

    bool shouldUseShiftIcon(String? icon, String label) {
      if (icon == 'label') return false;
      if (icon == 'outline' || icon == 'filled') return true;
      final cleaned = _stripVariationSelectors(label);
      return cleaned.isEmpty || cleaned == '⇧' || cleaned == '⇪';
    }

    bool shouldUseBackspaceIcon(String? icon, String label) {
      if (icon == 'label') return false;
      if (icon == 'outline' || icon == 'filled') return true;
      final cleaned = _stripVariationSelectors(label);
      return cleaned.isEmpty || cleaned == '⌫';
    }

    ({
      String? action,
      String? actionValue,
      _PreviewMnemonic? activeMnemonic,
      String? groupName,
      Map<String, dynamic>? groupStyle,
      bool function,
      String label,
      bool pressed,
      bool selected,
      bool shiftOn,
      bool filledIcon,
      IconData? icon,
      Map<String, dynamic> style,
      double fontScale,
      Color bgColor,
      Gradient? keyGradient,
      Color foreground,
      Color hintColor,
      Color swipeHintColor,
      String? hint,
      String? bottomHint,
      Color borderColor,
      double borderWidth,
      double cornerRadius,
    })
    resolveKeyStyle(
      _PreviewKey spec, {
      bool accentSample = false,
      int? layerRow,
    }) {
      final resolvedCmd = spec.raw.isNotEmpty
          ? resolveTapCommand(spec.raw, english: asciiMode, layer: layerName)
          : null;
      final action =
          (resolvedCmd?['type'] as String?) ??
          (asciiMode ? (spec.asciiAction ?? spec.action) : spec.action);
      final actionValue =
          (resolvedCmd?['value'] as String?) ??
          (asciiMode
              ? (spec.asciiActionValue ?? spec.actionValue)
              : spec.actionValue);
      final shiftedLabel = labelOf(spec, resolvedCmd);
      final activeMnemonic = showMnemonics ? spec.mnemonic : null;
      final groupName = activeMnemonic?.group ?? spec.group;
      final groupStyle = resolveGroup(groupName);
      final function =
          functionCommands.contains(action) ||
          (groupName == 'tone' && groupStyle == null);
      final customFnText = showsCustomFunctionKeyText(
        spec.icon,
        action,
        shiftedLabel,
      );
      final label = switch (action) {
        'space'
            when !hasHandwritingPad &&
                schemeName.isNotEmpty &&
                isDefaultSpaceLabel(shiftedLabel, spec.weight) =>
          schemeName,
        'mode' => customFnText ? shiftedLabel : '',
        _ => shiftedLabel,
      };
      final pressed = isPressed(spec);
      final selected =
          spec == activePlainSample &&
          path == 'mobile.keyboard.keyStates.selected.background';
      final shiftOn =
          action == 'shift' &&
          (shifted || path == 'mobile.keyboard.keyStates.shiftOn.background');
      final filledIcon = spec.icon == 'filled' || shiftOn;
      final signIcon = spec.icon == 'label'
          ? null
          : iconForKeySign(spec.raw, label, filled: filledIcon);
      final icon = switch (action) {
        'enter' when customFnText => null,
        'enter'
            when label.isEmpty ||
                signIcon != null ||
                keyboard['enterIcon'] == true &&
                    const {'换行', 'Return'}.contains(label) =>
          signIcon ?? AppIcons.cornerDownLeft,
        'backspace' =>
          shouldUseBackspaceIcon(spec.icon, label)
              ? (spec.icon == 'filled'
                    ? AppIcons.backspaceFilled
                    : AppIcons.backspace)
              : null,
        'shift' =>
          shouldUseShiftIcon(spec.icon, label)
              ? (label == '⇪'
                    ? (filledIcon
                          ? AppIcons.arrowBigUpLinesFilled
                          : AppIcons.arrowBigUpLines)
                    : (filledIcon
                          ? AppIcons.arrowBigUpFilled
                          : AppIcons.arrowBigUp))
              : null,
        'keyboardPicker' when !customFnText => AppIcons.world,
        'nextInputMethod' when label.isEmpty && spec.icon != 'label' =>
          AppIcons.world,
        'dismissKeyboard' when !customFnText => AppIcons.chevronDown,
        'mode' when !customFnText =>
          switch (actionValue) {
            'chinese' => AppIcons.alphabetChinese,
            'english' || 'ascii' => AppIcons.alphabetLatin,
            _ => asciiMode ? AppIcons.alphabetLatin : AppIcons.alphabetChinese,
          },
        _ => signIcon,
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
              text.characters.length == 1 && style['swipeHintVisible'] == false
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
      final cornerRadius = _metric(style, 'cornerRadius');
      return (
        action: action,
        actionValue: actionValue,
        activeMnemonic: activeMnemonic,
        groupName: groupName,
        groupStyle: groupStyle,
        function: function,
        label: label,
        pressed: pressed,
        selected: selected,
        shiftOn: shiftOn,
        filledIcon: filledIcon,
        icon: icon,
        style: style,
        fontScale: fontScale,
        bgColor: bgColor,
        keyGradient: keyGradient,
        foreground: foreground,
        hintColor: hintColor,
        swipeHintColor: swipeHintColor,
        hint: hint,
        bottomHint: bottomHint,
        borderColor: borderColor,
        borderWidth: borderWidth,
        cornerRadius: cornerRadius,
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
      final resolved = resolveKeyStyle(
        spec,
        accentSample: accentSample,
        layerRow: layerRow,
      );
      final action = resolved.action;
      final activeMnemonic = resolved.activeMnemonic;
      final label = resolved.label;
      final pressed = resolved.pressed;
      final selected = resolved.selected;
      final shiftOn = resolved.shiftOn;
      final filledIcon = resolved.filledIcon;
      final icon = resolved.icon;
      final style = resolved.style;
      final fontScale = resolved.fontScale;
      final bgColor = resolved.bgColor;
      final keyGradient = resolved.keyGradient;
      final foreground = resolved.foreground;
      Widget drawIcon(double size, Color color) =>
          Icon(icon, color: color, size: size);
      final hintColor = resolved.hintColor;
      final swipeHintColor = resolved.swipeHintColor;
      final hint = resolved.hint;
      final bottomHint = resolved.bottomHint;
      final borderColor = resolved.borderColor;
      final borderWidth = resolved.borderWidth;
      if (action == 'handwriting') {
        final padBorderColor = borderWidth > 0 && borderColor.a > 0
            ? borderColor
            : foreground.withValues(alpha: 0.16);
        final padRadius = BorderRadius.circular(
          math.max(8.0, _metric(style, 'cornerRadius')),
        );
        final iconSize =
            (math.min(width, effectiveHeight) * 0.24).clamp(12.0, 26.0);
        return wrapInteractiveKey(
          (_, [_]) => Container(
            key: ValueKey('keyboard-preview-key-${spec.label}'),
            width: width,
            height: effectiveHeight,
            decoration: BoxDecoration(
              color: bgColor,
              borderRadius: padRadius,
              border: Border.all(color: padBorderColor, width: 1.0),
            ),
            child: Center(
              child: Icon(
                AppIcons.pencil,
                size: iconSize,
                color: foreground.withValues(alpha: 0.26),
              ),
            ),
          ),
          layerRow,
          layerCol,
        );
      }
      if (spec.stack.isNotEmpty) {
        // Every entry is a key of its own, as both phones draw it.
        final itemGap = math.min(6.0, verticalGap);
        final slots = math.min(4, spec.stack.length);
        final itemHeight = math.max(
          0.0,
          math.max(
                24.0,
                spec.stackItemHeight ??
                    (effectiveHeight + 2 * insetY - itemGap * (slots - 1)) /
                        slots,
              ) -
              2 * insetY,
        );
        return wrapInteractiveKey(
          (touchPressed, [_]) => SizedBox(
            key: ValueKey('keyboard-preview-key-${spec.label}'),
            width: width,
            height: effectiveHeight,
            child: ListView.separated(
              key: ValueKey((layout?['id'], layerName, layerRow, layerCol)),
              primary: false,
              padding: EdgeInsets.zero,
              physics: const ClampingScrollPhysics(),
              itemCount: spec.stack.length,
              separatorBuilder: (_, _) => SizedBox(height: itemGap + 2 * insetY),
              itemBuilder: (_, index) {
                final item = spec.stack[index];
                final label =
                    ((asciiMode ? item['asciiLabel'] : null) ?? item['label'])
                        as String;
                final itemSignIcon = iconForKeySign(item, label);
                final itemSize =
                    (label.length > 2 || _cjk.hasMatch(label) ? 15 : 20) *
                    fontScale;
                return Container(
                  height: itemHeight,
                  alignment: Alignment.center,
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
                      style: borderWidth > 0
                          ? BorderStyle.solid
                          : BorderStyle.none,
                    ),
                    shadows: _keyShadows(
                      style,
                      pressed: pressed || touchPressed,
                    ),
                  ),
                  child: itemSignIcon != null
                      ? Icon(itemSignIcon, size: itemSize, color: foreground)
                      : ThemeInkText(
                          label,
                          style: textStyle(
                            itemSize,
                            foreground,
                            _weight(style['fontWeight']),
                          ),
                          maxHeight: math.max(12.0, itemHeight - 2),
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
        final hintIcon = iconForKeySign(spec.raw, text);
        final hintSize = 10 * _metric(style, 'hintFontScale');
        final hintFg = text.characters.length == 1 ? swipeHintColor : hintColor;
        final baseStyle = textStyle(
          hintSize,
          hintFg,
          hintIcon != null ? FontWeight.w400 : _weight(style['fontWeight']),
        );
        final child = edit(
          themePreviewOutline(
            hintIcon != null
                ? Text(
                    String.fromCharCode(hintIcon.codePoint),
                    textScaler: TextScaler.noScaling,
                    style: editIconStyle(baseStyle),
                  )
                : ThemeInkText(
                    text,
                    style: baseStyle,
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

      Widget styledKeyText(String text, TextStyle baseStyle) {
        final textIcon = iconForKeySign(spec.raw, text, filled: filledIcon);
        if (textIcon != null) {
          return Text(
            String.fromCharCode(textIcon.codePoint),
            textScaler: TextScaler.noScaling,
            style: editIconStyle(baseStyle),
          );
        }
        return ThemeInkText(text, style: baseStyle);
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
                            child: styledKeyText(
                              label,
                              textStyle(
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
                            child: ThemeInkText(
                              topText,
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
                      child: ThemeInkText(
                        line,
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
                              child: styledKeyText(
                                slots.topLeft!,
                                textStyle(8.5, hintColor, FontWeight.w500),
                              ),
                            ),
                          ),
                        if (slots.topCenter != null)
                          Expanded(
                            child: Center(
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: styledKeyText(
                                  slots.topCenter!,
                                  textStyle(8.5, hintColor, FontWeight.w500),
                                ),
                              ),
                            ),
                          ),
                        if (slots.topRight != null)
                          Flexible(
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: styledKeyText(
                                slots.topRight!,
                                textStyle(8.5, hintColor, FontWeight.w500),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                Expanded(
                  child: Row(
                    children: [
                      if (slots.centerLeft != null)
                        SizedBox(
                          width: 14,
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: styledKeyText(
                                slots.centerLeft!,
                                textStyle(8.5, hintColor, FontWeight.w500),
                              ),
                            ),
                          ),
                        ),
                      Expanded(
                        child: Center(
                          child: legendMotion(
                            FittedBox(
                              fit: BoxFit.scaleDown,
                              child: icon == null
                                  ? styledKeyText(
                                      mainText,
                                      textStyle(
                                        (mainText.length > 2 ? 13 : 17) *
                                            fontScale,
                                        foreground,
                                        _weight(style['fontWeight']),
                                      ),
                                    )
                                  : drawIcon(20 * fontScale, foreground),
                            ),
                          ),
                        ),
                      ),
                      if (slots.centerRight != null)
                        SizedBox(
                          width: 14,
                          child: Align(
                            alignment: Alignment.centerRight,
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: styledKeyText(
                                slots.centerRight!,
                                textStyle(8.5, hintColor, FontWeight.w500),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                if (slots.bottomLines.isNotEmpty)
                  SizedBox(
                    height: effectiveHeight * 0.26,
                    child: Center(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: styledKeyText(
                          slots.bottomLines.first,
                          textStyle(8.5, hintColor, FontWeight.w400),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          );
        } else {
          final center = Center(
            child: legendMotion(
              edit(
                icon == null
                    ? Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: themePreviewOutline(
                            styledKeyText(
                              label,
                              textStyle(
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
          );
          final showSpaceVoice =
              action == 'space' &&
              spaceVoiceAvailable &&
              !showCandidates &&
              !spec.hasLongPressBindingFor(asciiMode) &&
              width >= 72;
          if (!showSpaceVoice && hint == null && bottomHint == null) {
            return center;
          }
          return Stack(
            children: [
              center,
              if (showSpaceVoice)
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
      final fxIcon = icon ?? iconForKeySign(spec.raw, label, filled: filledIcon);
      final fxGlyph = fxIcon != null
          ? String.fromCharCode(fxIcon.codePoint)
          : label;
      final fxIsIconFont = fxIcon != null;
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
        glyph: fx == null ? null : fxGlyph,
        glyphIsEditIcon: fxIsIconFont,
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
      final canStaticPaint =
          staticPaint &&
          !hasSpans &&
          onEditField == null &&
          onKeyTap == null &&
          !fxActive &&
          selectedKey == null &&
          keyOutline == null &&
          path.isEmpty &&
          pressedKey == null &&
          !rows.any(
            (row) => row.any(
              (k) =>
                  k.stack.isNotEmpty ||
                  (!asciiMode && k.slots != null && k.slots!.hasContent) ||
                  (showMnemonics && k.mnemonic != null && k.mnemonic!.hasText),
            ),
          );
      if (canStaticPaint) {
        final boldText = MediaQuery.boldTextOf(context);
        final paintKeys = <_StaticKeyPaint>[];
        for (var rowIndex = 0; rowIndex < rows.length; rowIndex++) {
          final row = rows[rowIndex];
          if (row.isEmpty) continue;
          final layerRow = rowIndex >= rowOffset ? rowIndex - rowOffset : null;
          final rowW = rowWidthFor(row, rowIndex);
          final unitWidth = rowUnitWidth(row, rowW);
          var x = (width - rowW) / 2;
          final top = rowStart + rowIndex * (keyHeight + verticalGap) + insetY;
          final h = math.max(0.0, keyHeight - 2 * insetY);
          for (var colIndex = 0; colIndex < row.length; colIndex++) {
            final spec = row[colIndex];
            final cellLeft = x + unitWidth * spec.gapLeft + insetX;
            final w = math.max(0.0, unitWidth * spec.weight - 2 * insetX);
            final rect = Rect.fromLTWH(cellLeft, top, w, h);
            x += unitWidth * spec.spanWeight + horizontalGap;

            final resolved = resolveKeyStyle(
              spec,
              accentSample: sampleAccent && spec.label == '，',
              layerRow: layerRow,
            );
            final action = resolved.action;
            final label = resolved.label;
            final filledIcon = resolved.filledIcon;
            final icon = resolved.icon;
            final style = resolved.style;
            final fontScale = resolved.fontScale;
            final bgColor = resolved.bgColor;
            final keyGradient = resolved.keyGradient;
            final foreground = resolved.foreground;
            final hintColor = resolved.hintColor;
            final swipeHintColor = resolved.swipeHintColor;
            final hint = resolved.hint;
            final bottomHint = resolved.bottomHint;
            final borderColor = resolved.borderColor;
            final borderWidth = resolved.borderWidth;
            final cornerRadius = resolved.cornerRadius;
            final decoration = _KeySurfaceDecoration(
              color: keyGradient != null ? null : bgColor,
              gradient: keyGradient ?? glassHighlight,
              borderRadius: BorderRadius.circular(cornerRadius),
              border: Border.all(
                color: borderColor,
                width: borderWidth,
                style: borderWidth > 0 ? BorderStyle.solid : BorderStyle.none,
              ),
              shadows: _keyShadows(style, pressed: false),
            );
            final labelIcon =
                icon == null ? iconForKeySign(spec.raw, label, filled: filledIcon) : null;
            final labelBaseStyle = textStyle(
              (label.length > 2 || _cjk.hasMatch(label) ? 15 : 20) * fontScale,
              foreground,
              _weight(style['fontWeight']),
            );
            final insetExtra = math.max(
              0.0,
              math.min(cornerRadius, w / 2) - 8.0,
            );
            final hintX = 5.0 + insetExtra * 0.45;
            final hintY = 3.0 + insetExtra * 0.18;

            _StaticHintPaint? makeHint(
              String? text,
              String align, {
              required bool top,
            }) {
              if (text == null) return null;
              final hintIcon = iconForKeySign(spec.raw, text);
              final hintSize = 10 * _metric(style, 'hintFontScale');
              final hintFg =
                  text.characters.length == 1 ? swipeHintColor : hintColor;
              final base = textStyle(
                hintSize,
                hintFg,
                hintIcon != null
                    ? FontWeight.w400
                    : _weight(style['fontWeight']),
              );
              return _StaticHintPaint(
                text: hintIcon != null
                    ? String.fromCharCode(hintIcon.codePoint)
                    : text,
                style: hintIcon != null ? editIconStyle(base) : base,
                isIcon: hintIcon != null,
                align: align,
                top: top,
              );
            }

            paintKeys.add(
              _StaticKeyPaint(
                rect: rect,
                decoration: decoration,
                icon: icon,
                iconSize: 24 * fontScale,
                iconColor: foreground,
                label: labelIcon != null
                    ? String.fromCharCode(labelIcon.codePoint)
                    : label,
                labelStyle: labelIcon != null
                    ? editIconStyle(labelBaseStyle)
                    : labelBaseStyle,
                labelIsIcon: labelIcon != null,
                hint: makeHint(
                  hint,
                  spec.slots?.topRight != null ? 'right' : hintAlign,
                  top: true,
                ),
                bottomHint: makeHint(bottomHint, bottomHintAlign, top: false),
                hintX: hintX,
                hintY: hintY,
                showSpaceVoice:
                    action == 'space' &&
                    spaceVoiceAvailable &&
                    !showCandidates &&
                    !spec.hasLongPressBindingFor(asciiMode) &&
                    w >= 72,
                spaceVoiceColor: hintColor,
              ),
            );
          }
        }
        return SizedBox(
          height: configuredHeight,
          width: width,
          child: CustomPaint(
            painter: _StaticKeyboardRowsPainter(
              keys: paintKeys,
              boldText: boldText,
            ),
          ),
        );
      }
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
      // As on the phones: a tall key at the start of its row holds its place at
      // the start of the rows below, one at the end holds it at the end.
      var activeSpans = <({double weight, int remaining, bool trailing})>[];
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
          if (!span.trailing) x += unitWidth * span.weight + horizontalGap;
        }
        final top = rowStart + rowIndex * (keyHeight + verticalGap);
        final nextSpans = <({double weight, int remaining, bool trailing})>[
          for (final s in activeSpans)
            if (s.remaining > 1)
              (
                weight: s.weight,
                remaining: s.remaining - 1,
                trailing: s.trailing,
              ),
        ];
        final leading = row.takeWhile((k) => k.rowSpan > 1).length;
        final trailing =
            row.length -
            row.skip(leading).toList().reversed
                .takeWhile((k) => k.rowSpan > 1)
                .length;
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
          if (spanRows > 1 && (colIndex < leading || colIndex >= trailing)) {
            nextSpans.add((
              weight: spec.spanWeight,
              remaining: spanRows - 1,
              trailing: colIndex >= trailing,
            ));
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
      final activeSample = icon == AppIcons.layoutGrid;
      final plainSample = icon == AppIcons.layoutSidebar;
      return SizedBox(
        width: width,
        child: tile(
          Semantics(
            button: true,
            label: label,
            excludeSemantics: onEditField == null,
            child: edit(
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
      final commentStyle = textStyle(
        commentFontSize,
        _color(
          candidateBar,
          index == 0 ? 'selectedCommentColor' : 'commentColor',
        ),
        candidateWeight,
      );
      final commentSlotHeight = ThemeFontInkCache.instance.lookup(commentStyle).measured
          ? ThemeFontInkCache.instance
                .lookup(commentStyle)
                .lineHeightFor(commentFontSize)
          : commentFontSize;
      Widget styled(
        String value,
        double size,
        String field,
        String selectedField,
        bool highlighted,
        String description,
      ) => edit(
        themePreviewOutline(
          ThemeInkText(
            value,
            maxHeight: alignStackedRow
                ? null
                : math.max(12.0, candidateHeight - 2),
            style: TextStyle(
              fontFamily: family == 'serif' && !android ? 'Georgia' : family,
              fontFamilyFallback: fallback,
              fontSize: size,
              fontWeight: candidateWeight,
              color: _color(candidateBar, index == 0 ? selectedField : field),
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
                  height: commentSlotHeight,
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
    Widget buildTabbedPageSurface(_TabbedSymbolPageData page) {
      final metrics = computeMobileTabbedPageMetrics(
        totalHeight: height,
        width: width,
        barHeight: configuredBarHeight,
        configuredGap: gapFloor,
        outerInset: outerInset,
        horizontalGap: requestedGap,
        wideCells: page.wideCells,
      );
      final bodyWidth = math.max(1.0, width - 2 * metrics.outerInset);
      final characterStyle = {
        ...baseKey,
        ...types['character'] as Map<String, dynamic>,
      };
      final functionStyle = {
        ...baseKey,
        ...types['function'] as Map<String, dynamic>,
      };
      final spaceStyle = {
        ...functionStyle,
        ...types['space'] as Map<String, dynamic>,
      };
      final backspaceStyle = {
        ...functionStyle,
        ...types['backspace'] as Map<String, dynamic>,
      };
      final enterStyle = {
        ...functionStyle,
        ...types['enter'] as Map<String, dynamic>,
      };
      final toolbarFg = _color(toolbar, 'foreground');
      final mutedFg = _color(baseKey, 'hintForeground');
      final selectedTabBg = _color(toolbar, 'selectedBackground');
      final selectedTabGrad = themePreviewGradient(
        toolbar,
        'selectedBackground',
      );
      final selectedTabFg = _color(toolbar, 'selectedForeground');
      final rawSep = candidateBar['separatorColor'] as Map<String, dynamic>?;
      final separatorColor = rawSep != null
          ? _rgbaColor(rawSep)
          : mutedFg.withValues(alpha: 0.25);
      final rawChipBg = _color(toolbar, 'buttonBackground');
      final funcBg = _color(functionStyle, 'background');
      final chipTrackColor = rawChipBg.a > 0
          ? rawChipBg
          : funcBg.a > 0
          ? funcBg
          : mutedFg.withValues(alpha: 0.16);

      Widget footerButton({
        required double buttonWidth,
        required Map<String, dynamic> style,
        String? label,
        IconData? icon,
        double fontSize = 15,
        String? semanticsLabel,
        VoidCallback? onTap,
      }) {
        final fontScale = _metric(style, 'fontScale');
        final stops = style['backgroundGradient'];
        final grad =
            glassHighlight == null &&
                stops is List &&
                stops.length >= 2 &&
                stops.length <= 3
            ? themePreviewGradient(style)
            : null;
        final bgColor = _color(style, 'background');
        final fgColor = _color(style, 'foreground');
        final borderColor = _color(style, 'borderColor');
        final borderWidth = _metric(style, 'borderWidth');
        final cornerRadius = _metric(style, 'cornerRadius');
        final child = Container(
          width: buttonWidth,
          height: metrics.footerHeight,
          alignment: Alignment.center,
          decoration: _KeySurfaceDecoration(
            color: grad == null ? bgColor : null,
            gradient: grad ?? glassHighlight,
            borderRadius: BorderRadius.circular(cornerRadius),
            border: Border.all(
              color: borderColor,
              width: borderWidth,
              style: borderWidth > 0 ? BorderStyle.solid : BorderStyle.none,
            ),
            shadows: _keyShadows(style),
          ),
          child: icon != null
              ? Icon(icon, size: 22 * fontScale, color: fgColor)
              : FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: ThemeInkText(
                      label ?? '',
                      maxHeight: math.max(12.0, metrics.footerHeight - 4),
                      style: textStyle(
                        fontSize * fontScale,
                        fgColor,
                        _weight(style['fontWeight']),
                      ),
                    ),
                  ),
                ),
        );
        final semantic = Semantics(
          button: true,
          label: semanticsLabel ?? label,
          child: child,
        );
        if (onTap == null) return semantic;
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: semantic,
        );
      }

      Widget buildPageSegment(double segWidth) {
        final activeBg = _color(characterStyle, 'background');
        final stops = characterStyle['backgroundGradient'];
        final activeGrad =
            glassHighlight == null &&
                stops is List &&
                stops.length >= 2 &&
                stops.length <= 3
            ? themePreviewGradient(characterStyle)
            : null;
        final activeFg = _color(characterStyle, 'foreground');
        final activeShadows = _keyShadows(characterStyle);
        Widget side(String text, bool selected, String? target) {
          final box = Container(
            alignment: Alignment.center,
            decoration: selected
                ? _KeySurfaceDecoration(
                    color: activeGrad == null ? activeBg : null,
                    gradient: activeGrad ?? glassHighlight,
                    borderRadius: BorderRadius.circular(7),
                    shadows: activeShadows,
                  )
                : null,
            child: ThemeInkText(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              maxHeight: math.max(12.0, metrics.footerHeight - 8),
              style: textStyle(
                13,
                selected ? activeFg : mutedFg,
                selected ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          );
          final semantic = Semantics(
            button: true,
            selected: selected,
            label: text,
            child: box,
          );
          if (onLayerTap == null || target == null || selected) {
            return Expanded(child: semantic);
          }
          return Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => onLayerTap!(target),
              child: semantic,
            ),
          );
        }

        return Container(
          key: const ValueKey('mobile-tabbed-segment'),
          width: segWidth,
          height: metrics.footerHeight,
          padding: const EdgeInsets.all(3),
          decoration: BoxDecoration(
            color: chipTrackColor,
            borderRadius: BorderRadius.circular(9),
          ),
          child: Row(
            spacing: 2,
            children: [
              side('表情', page.isEmojiPage, page.firstEmojiLayer),
              side('符号', !page.isEmojiPage, page.firstSymbolLayer),
            ],
          ),
        );
      }

      Widget buildCellGridSliver({
        required List<({String text, int? row, int? col})> items,
        required int columns,
        required bool wideCells,
        required bool isEmoji,
        required String keyPrefix,
      }) {
        final cellWidth = bodyWidth / columns;
        final fontSize = wideCells
            ? 14.0
            : (isEmoji ? 26.0 : 21.0);
        final cellFg = _color(characterStyle, 'foreground');
        final cellWeight = _weight(characterStyle['fontWeight']);
        final pressedBg = _color(characterStyle, 'pressedBackground');
        final style = textStyle(fontSize, cellFg, cellWeight);
        final maxTextHeight = math.max(12.0, metrics.cellHeight - 4);
        return SliverGrid(
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: columns,
            mainAxisExtent: metrics.cellHeight,
          ),
          delegate: SliverChildBuilderDelegate(
            (context, idx) {
              final item = items[idx];
              final isSelected =
                  selectedKey != null &&
                  item.row != null &&
                  item.col != null &&
                  selectedKey!.$1 == item.row &&
                  selectedKey!.$2 == item.col;
              Widget cell = Container(
                key: ValueKey('$keyPrefix-$idx'),
                width: cellWidth,
                height: metrics.cellHeight,
                alignment: Alignment.center,
                padding: wideCells
                    ? const EdgeInsets.symmetric(horizontal: 3)
                    : EdgeInsets.zero,
                decoration: isSelected
                    ? BoxDecoration(
                        color: pressedBg.withValues(alpha: 0.45),
                        borderRadius: BorderRadius.circular(8),
                      )
                    : null,
                child: ThemeInkText(
                  item.text,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  maxHeight: maxTextHeight,
                  style: style,
                ),
              );
              if (isSelected) {
                cell = CustomPaint(
                  foregroundPainter: _SelectedKeyRingPainter(
                    color: selectedKeyColor ?? const Color(0xFF0A84FF),
                    radius: 8,
                  ),
                  child: cell,
                );
              }
              cell = Semantics(
                button: true,
                label: item.text,
                child: cell,
              );
              if (onKeyTap != null && item.row != null && item.col != null) {
                return GestureDetector(
                  key: ValueKey(
                    'keyboard-editable-key-${item.row}-${item.col}',
                  ),
                  behavior: HitTestBehavior.opaque,
                  onTap: () => onKeyTap!(item.row!, item.col!),
                  child: cell,
                );
              }
              return cell;
            },
            childCount: items.length,
          ),
        );
      }

      final activeTabIndex = page.tabs.indexWhere((t) => t.target == layerName);
      final resolvedActiveTab = activeTabIndex >= 0 ? activeTabIndex : 0;
      final recentCols = math.max(8, (bodyWidth / 56.0).floor());
      final cappedRecent = recentEntries.take(recentCols * 2).toList();

      final footerItemCount = page.showPageSegment ? 6 : 5;
      final footerUnit =
          (bodyWidth - metrics.horizontalGap * (footerItemCount - 1)) / 10.2;

      return SizedBox(
        key: const ValueKey('mobile-tabbed-page'),
        width: width,
        height: height,
        child: Stack(
          children: [
            // Header: back · scrollable tabs · search
            Positioned(
              key: const ValueKey('mobile-tabbed-header'),
              left: metrics.outerInset,
              right: metrics.outerInset,
              top: metrics.headerTop,
              height: metrics.headerHeight,
              child: Row(
                children: [
                  Semantics(
                    button: true,
                    label: '返回',
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: onLayerTap == null
                          ? null
                          : () => onLayerTap!('letters'),
                      child: SizedBox.square(
                        dimension: metrics.headerHeight,
                        child: Center(
                          child: Icon(
                            AppIcons.chevronLeft,
                            size: 20,
                            color: toolbarFg,
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: SingleChildScrollView(
                      key: const ValueKey('mobile-tabbed-tabs'),
                      primary: false,
                      scrollDirection: Axis.horizontal,
                      physics: const ClampingScrollPhysics(),
                      child: Row(
                        spacing: 2,
                        children: [
                          for (var i = 0; i < page.tabs.length; i++)
                            () {
                              final tab = page.tabs[i];
                              final active = i == resolvedActiveTab;
                              final tabSelected =
                                  onKeyTap != null &&
                                  selectedKey != null &&
                                  selectedKey!.$1 == 0 &&
                                  selectedKey!.$2 == tab.col;
                              Widget pill = Container(
                                key: ValueKey(
                                  tab.target.isNotEmpty
                                      ? 'mobile-tabbed-tab-${tab.target}'
                                      : 'mobile-tabbed-tab-col-${tab.col}',
                                ),
                                height: metrics.headerHeight,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 11,
                                ),
                                alignment: Alignment.center,
                                decoration: active
                                    ? BoxDecoration(
                                        color: selectedTabGrad == null
                                            ? selectedTabBg
                                            : null,
                                        gradient: selectedTabGrad,
                                        borderRadius: BorderRadius.circular(9),
                                      )
                                    : null,
                                child: ThemeInkText(
                                  tab.label,
                                  maxHeight: math.max(
                                    12.0,
                                    metrics.headerHeight - 4,
                                  ),
                                  style: textStyle(
                                    14,
                                    active ? selectedTabFg : mutedFg,
                                    active ? FontWeight.w600 : FontWeight.w400,
                                  ),
                                ),
                              );
                              if (tabSelected) {
                                pill = CustomPaint(
                                  foregroundPainter: _SelectedKeyRingPainter(
                                    color:
                                        selectedKeyColor ??
                                        const Color(0xFF0A84FF),
                                    radius: 9,
                                  ),
                                  child: pill,
                                );
                              }
                              final semantic = Semantics(
                                button: true,
                                selected: active || tabSelected,
                                label: tab.label,
                                child: pill,
                              );
                              if (onKeyTap != null) {
                                return GestureDetector(
                                  key: ValueKey(
                                    'keyboard-editable-key-0-${tab.col}',
                                  ),
                                  behavior: HitTestBehavior.opaque,
                                  onTap: () {
                                    if (tabSelected) {
                                      if (onLayerTap != null &&
                                          tab.target.isNotEmpty) {
                                        onLayerTap!(tab.target);
                                      }
                                    } else {
                                      onKeyTap!(0, tab.col);
                                    }
                                  },
                                  child: semantic,
                                );
                              }
                              if (onLayerTap == null || tab.target.isEmpty) {
                                return semantic;
                              }
                              return GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTap: () => onLayerTap!(tab.target),
                                child: semantic,
                              );
                            }(),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Semantics(
                    button: true,
                    label: '搜索',
                    child: SizedBox.square(
                      dimension: metrics.headerHeight,
                      child: Center(
                        child: Icon(
                          AppIcons.search,
                          size: 20,
                          color: toolbarFg,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            // Body: optional recent section + lazy tab grid
            Positioned(
              key: const ValueKey('mobile-tabbed-body'),
              left: metrics.outerInset,
              right: metrics.outerInset,
              top: metrics.bodyTop,
              height: metrics.bodyHeight,
              child: CustomScrollView(
                key: ValueKey(('mobile-tabbed-scroll', layout?['id'], layerName)),
                primary: false,
                physics: const ClampingScrollPhysics(),
                slivers: [
                  if (cappedRecent.isNotEmpty) ...[
                    SliverToBoxAdapter(
                      child: Container(
                        key: const ValueKey('mobile-tabbed-recent-label'),
                        height: 20,
                        alignment: Alignment.centerLeft,
                        padding: const EdgeInsets.only(left: 4, top: 2),
                        child: ThemeInkText(
                          '最近',
                          maxHeight: 18,
                          style: textStyle(12, mutedFg, FontWeight.w400),
                        ),
                      ),
                    ),
                    buildCellGridSliver(
                      items: [
                        for (final text in cappedRecent)
                          (text: text, row: null, col: null),
                      ],
                      columns: recentCols,
                      wideCells: false,
                      isEmoji: page.isEmojiPage,
                      keyPrefix: 'mobile-tabbed-recent',
                    ),
                    SliverToBoxAdapter(
                      child: Container(
                        key: const ValueKey('mobile-tabbed-recent-divider'),
                        height: 1,
                        margin: const EdgeInsets.symmetric(
                          horizontal: 4,
                          vertical: 4,
                        ),
                        color: separatorColor,
                      ),
                    ),
                  ],
                  if (page.entries.isEmpty &&
                      onKeyTap != null &&
                      onAddFirstEntry != null)
                    SliverToBoxAdapter(
                      child: SizedBox(
                        height: math.max(metrics.cellHeight, metrics.bodyHeight),
                        child: Center(
                          child: Semantics(
                            button: true,
                            label: '添加按键',
                            child: GestureDetector(
                              key: const ValueKey('mobile-tabbed-add-entry'),
                              behavior: HitTestBehavior.opaque,
                              onTap: onAddFirstEntry,
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 14,
                                  vertical: 8,
                                ),
                                decoration: BoxDecoration(
                                  color: chipTrackColor,
                                  borderRadius: BorderRadius.circular(9),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  spacing: 6,
                                  children: [
                                    Icon(
                                      AppIcons.plus,
                                      size: 16,
                                      color: toolbarFg,
                                    ),
                                    ThemeInkText(
                                      '添加按键',
                                      style: textStyle(
                                        14,
                                        toolbarFg,
                                        FontWeight.w500,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    )
                  else
                    buildCellGridSliver(
                      items: [
                        for (final entry in page.entries)
                          (text: entry.text, row: entry.row, col: entry.col),
                      ],
                      columns: metrics.columns,
                      wideCells: page.wideCells,
                      isEmoji: page.isEmojiPage,
                      keyPrefix: 'mobile-tabbed-cell',
                    ),
                ],
              ),
            ),
            // Footer: ABC · 123 · [表情 | 符号] · 空格 · ⌫ · ↵
            Positioned(
              key: const ValueKey('mobile-tabbed-footer'),
              left: metrics.outerInset,
              right: metrics.outerInset,
              top: metrics.footerTop,
              height: metrics.footerHeight,
              child: Row(
                spacing: metrics.horizontalGap,
                children: [
                  footerButton(
                    buttonWidth: footerUnit * 1.15,
                    style: functionStyle,
                    label: 'ABC',
                    onTap: onLayerTap == null
                        ? null
                        : () => onLayerTap!('letters'),
                  ),
                  footerButton(
                    buttonWidth: footerUnit * 1.15,
                    style: functionStyle,
                    label: '123',
                    onTap: onLayerTap == null
                        ? null
                        : () => onLayerTap!('numbers'),
                  ),
                  if (page.showPageSegment)
                    buildPageSegment(footerUnit * 2.3),
                  footerButton(
                    buttonWidth: footerUnit * (page.showPageSegment ? 3.2 : 5.5),
                    style: spaceStyle,
                    label: '空格',
                    fontSize: 14,
                  ),
                  footerButton(
                    buttonWidth: footerUnit * 1.15,
                    style: backspaceStyle,
                    icon: AppIcons.backspace,
                    semanticsLabel: '退格',
                  ),
                  footerButton(
                    buttonWidth: footerUnit * 1.25,
                    style: enterStyle,
                    icon: AppIcons.cornerDownLeft,
                    semanticsLabel: '回车',
                  ),
                ],
              ),
            ),
          ],
        ),
      );
    }

    final dpr = MediaQuery.devicePixelRatioOf(context);
    final background = _color(keyboard, 'background');
    final image = themePreviewImage(
      userRoot,
      keyboard['backgroundImage'],
      background,
      cacheWidth:
          backgroundCacheWidth ?? themeBackgroundCacheWidth(width, dpr),
      cacheHeight:
          backgroundCacheHeight ?? themeBackgroundCacheHeight(height, dpr),
      fallbackDirs: backgroundFallbackDirs,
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
        child: (tabbedPage != null
            ? buildTabbedPageSurface(tabbedPage)
            : Column(
                children: [
            if (showToolbar && topRow != null)
              Container(
                height: barHeight,
                color: _color(candidateBar, 'background'),
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: topRow,
              )
            else if (showToolbar &&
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
                Widget buildLanguageTile(double tileWidth) => SizedBox(
                  width: tileWidth,
                  child: tile(
                    Semantics(
                      label: asciiMode ? '英文' : '中文',
                      hint: asciiMode ? '点按切换到中文' : '点按切换到英文',
                      excludeSemantics: true,
                      child: edit(
                        Icon(
                          asciiMode
                              ? AppIcons.alphabetLatin
                              : AppIcons.alphabetChinese,
                          key: const ValueKey('mobile-toolbar-language'),
                          size: 22,
                          color: _color(toolbar, 'foreground'),
                        ),
                        '${toolbarPath}foreground',
                        '中英切换图标字色',
                      ),
                    ),
                    active: true,
                  ),
                );
                Widget buildTextChip(String text, double minWidth) =>
                    ConstrainedBox(
                      constraints: BoxConstraints(minWidth: minWidth),
                      child: tile(
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          child: ThemeInkText(
                            text,
                            maxLines: 1,
                            maxHeight: math.max(12.0, barItemHeight - 4),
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
                    final words = toolbarWords(entry);
                    final action = entry['action'];
                    if (action is! Map) {
                      void addBuiltIn(IconData icon, String name) =>
                          words == null ? addIcon(icon, name) : addText(words);
                      switch (id) {
                        case 'rime':
                          addBuiltIn(AppIcons.layoutGrid, '方案');
                        case 'language':
                          words == null ? addLanguage() : addText(words);
                        case 'ai':
                          addBuiltIn(AppIcons.sparkles, 'AI');
                        case 'editor':
                          addBuiltIn(AppIcons.cursorText, '选择');
                        case 'clipboard':
                          if (keyboardSettings?.clipboardHistoryEnabled !=
                              false) {
                            addBuiltIn(AppIcons.clipboard, '剪贴板');
                          }
                        case 'emoji':
                          addBuiltIn(AppIcons.moodSmile, '表情');
                        case 'layout':
                          // Two buttons on Android: one label names neither.
                          if (android) {
                            addIcon(AppIcons.layoutSidebar, '布局');
                            addIcon(AppIcons.pictureInPicture, '悬浮');
                          } else {
                            addBuiltIn(AppIcons.layoutSidebar, '布局');
                          }
                        case 'phrases':
                          addBuiltIn(AppIcons.message, '短语');
                      }
                      continue;
                    }
                    final type = (action['type'] as String?)?.trim();
                    final value = (action['value'] as String?)?.trim();
                    final actionIcon = toolbarActionIconFor(type, value);
                    final signIcon = words == null
                        ? null
                        : iconForKeySign(
                            Map<String, dynamic>.from(entry),
                            words,
                          );
                    if (signIcon != null) {
                      addIcon(signIcon, actionIcon?.label ?? words!);
                    } else if (words != null) {
                      addText(words);
                    } else if (actionIcon?.icon == AppIcons.language) {
                      addLanguage();
                    } else if (actionIcon != null) {
                      addIcon(actionIcon.icon, actionIcon.label);
                    } else {
                      addText(
                        value == null || value.isEmpty
                            ? '输入'
                            : value.characters.take(4).string,
                      );
                    }
                  }
                } else {
                  addIcon(AppIcons.layoutGrid, '方案');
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
                            AppIcons.keyboardHide,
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
        )).withPressFx(fxActive).withKeyboardTexture(texture).withThemeBackground(image),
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
    final interactive =
        onEditField != null || onKeyTap != null || onLayerTap != null;
    return Semantics(
      container: true,
      label: 'KeyTao 键盘预览，$schemeName${interactive ? '' : '，静态展示'}',
      child: interactive
          ? content
          : ExcludeSemantics(child: IgnorePointer(child: content)),
    );
  }
}

class _StaticHintPaint {
  const _StaticHintPaint({
    required this.text,
    required this.style,
    required this.isIcon,
    required this.align,
    required this.top,
  });

  final String text;
  final TextStyle style;
  final bool isIcon;
  final String align;
  final bool top;

  @override
  bool operator ==(Object other) =>
      other is _StaticHintPaint &&
      text == other.text &&
      style == other.style &&
      isIcon == other.isIcon &&
      align == other.align &&
      top == other.top;

  @override
  int get hashCode => Object.hash(text, style, isIcon, align, top);
}

class _StaticKeyPaint {
  const _StaticKeyPaint({
    required this.rect,
    required this.decoration,
    required this.icon,
    required this.iconSize,
    required this.iconColor,
    required this.label,
    required this.labelStyle,
    required this.labelIsIcon,
    required this.hint,
    required this.bottomHint,
    required this.hintX,
    required this.hintY,
    required this.showSpaceVoice,
    required this.spaceVoiceColor,
  });

  final Rect rect;
  final _KeySurfaceDecoration decoration;
  final IconData? icon;
  final double iconSize;
  final Color iconColor;
  final String label;
  final TextStyle labelStyle;
  final bool labelIsIcon;
  final _StaticHintPaint? hint;
  final _StaticHintPaint? bottomHint;
  final double hintX;
  final double hintY;
  final bool showSpaceVoice;
  final Color spaceVoiceColor;

  @override
  bool operator ==(Object other) =>
      other is _StaticKeyPaint &&
      rect == other.rect &&
      decoration == other.decoration &&
      icon == other.icon &&
      iconSize == other.iconSize &&
      iconColor == other.iconColor &&
      label == other.label &&
      labelStyle == other.labelStyle &&
      labelIsIcon == other.labelIsIcon &&
      hint == other.hint &&
      bottomHint == other.bottomHint &&
      hintX == other.hintX &&
      hintY == other.hintY &&
      showSpaceVoice == other.showSpaceVoice &&
      spaceVoiceColor == other.spaceVoiceColor;

  @override
  int get hashCode => Object.hash(
    rect,
    decoration,
    icon,
    iconSize,
    iconColor,
    label,
    labelStyle,
    labelIsIcon,
    hint,
    bottomHint,
    hintX,
    hintY,
    showSpaceVoice,
    spaceVoiceColor,
  );
}

Listenable? _cachedSystemFonts;
Listenable? _cachedStaticKeyboardRepaint;

Listenable _staticKeyboardRepaintListenable() {
  final fonts = PaintingBinding.instance.systemFonts;
  if (!identical(_cachedSystemFonts, fonts)) {
    _cachedSystemFonts = fonts;
    _cachedStaticKeyboardRepaint = Listenable.merge([
      ThemeFontInkCache.instance,
      fonts,
    ]);
  }
  return _cachedStaticKeyboardRepaint!;
}

class _StaticKeyboardRowsPainter extends CustomPainter {
  _StaticKeyboardRowsPainter({required this.keys, required this.boldText})
    : super(repaint: _staticKeyboardRepaintListenable());

  final List<_StaticKeyPaint> keys;
  final bool boldText;

  static bool _sameKeys(List<_StaticKeyPaint> a, List<_StaticKeyPaint> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    paintKeys(canvas, keys, boldText: boldText);
  }

  @override
  bool shouldRepaint(covariant _StaticKeyboardRowsPainter oldDelegate) =>
      boldText != oldDelegate.boldText || !_sameKeys(keys, oldDelegate.keys);
  static void _paintIcon(
    Canvas canvas,
    IconData icon,
    double size,
    Color color,
    Offset center,
  ) {
    final tp = TextPainter(
      text: TextSpan(
        text: String.fromCharCode(icon.codePoint),
        style: TextStyle(
          inherit: false,
          color: color,
          fontSize: size,
          fontFamily: icon.fontFamily,
          package: icon.fontPackage,
          height: 1.0,
        ),
      ),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();
    tp.paint(canvas, Offset(center.dx - tp.width / 2, center.dy - tp.height / 2));
    tp.dispose();
  }

  static ({TextPainter painter, double boxHeight, double paintOffsetY})
  _layoutInkText(
    String text,
    TextStyle style, {
    required bool isIcon,
    required bool boldText,
  }) {
    final resolvedStyle = boldText
        ? style.copyWith(fontWeight: FontWeight.bold)
        : style;
    final metrics = isIcon
        ? null
        : ThemeFontInkCache.instance.lookup(resolvedStyle);
    final activeMeasured =
        metrics != null && metrics.measured && !metrics.isWellBehaved;
    final desiredSize = resolvedStyle.fontSize ?? 14.0;
    final expandLineBox =
        metrics != null &&
        (metrics.needsSafeLineHeight ||
            (activeMeasured &&
                resolvedStyle.height != null &&
                resolvedStyle.height! < metrics.inkHeightEm + 0.02));
    final effectiveStyle = expandLineBox
        ? resolvedStyle.copyWith(
            height: math.max(2.6, metrics.inkHeightEm + 1.4),
            leadingDistribution: TextLeadingDistribution.even,
          )
        : resolvedStyle;
    final tp = TextPainter(
      text: TextSpan(text: text, style: effectiveStyle),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();
    final childH = tp.height;
    final childBaseline = tp.computeDistanceToActualBaseline(
      TextBaseline.alphabetic,
    );
    var anomalous = false;
    if (metrics != null && !activeMeasured && desiredSize > 0) {
      final heightRatio = childH / desiredSize;
      final baseRatio = childH > 0 ? childBaseline / childH : 0.8;
      anomalous =
          heightRatio > 1.65 ||
          heightRatio < 0.90 ||
          baseRatio < 0.62 ||
          baseRatio > 0.92;
    }
    final useInkBox = metrics != null && (activeMeasured || anomalous);
    final boxHeight = useInkBox ? metrics.lineHeightFor(desiredSize) : childH;
    final paintOffsetY = useInkBox
        ? metrics.centeredBaseline(boxHeight, desiredSize) - childBaseline
        : 0.0;
    return (painter: tp, boxHeight: boxHeight, paintOffsetY: paintOffsetY);
  }

  static void _paintTextCentered(
    Canvas canvas,
    String text,
    TextStyle style,
    Rect bounds, {
    required bool isIcon,
    required bool boldText,
  }) {
    if (text.isEmpty) return;
    final layout = _layoutInkText(
      text,
      style,
      isIcon: isIcon,
      boldText: boldText,
    );
    final tp = layout.painter;
    final boxHeight = layout.boxHeight;
    final availW = math.max(0.0, bounds.width - 8.0);
    final availH = bounds.height;
    var scale = 1.0;
    if (tp.width > availW && tp.width > 0) {
      scale = math.min(scale, availW / tp.width);
    }
    if (boxHeight > availH && boxHeight > 0) {
      scale = math.min(scale, availH / boxHeight);
    }
    canvas.save();
    canvas.translate(bounds.center.dx, bounds.center.dy);
    if (scale < 1.0) canvas.scale(scale, scale);
    tp.paint(
      canvas,
      Offset(-tp.width / 2, -boxHeight / 2 + layout.paintOffsetY),
    );
    canvas.restore();
    tp.dispose();
  }

  static void _paintHint(
    Canvas canvas,
    _StaticHintPaint hint,
    Rect keyRect,
    double hintX,
    double hintY, {
    required bool boldText,
  }) {
    final layout = _layoutInkText(
      hint.text,
      hint.style,
      isIcon: hint.isIcon,
      boldText: boldText,
    );
    final tp = layout.painter;
    final x = switch (hint.align) {
      'right' => keyRect.right - hintX - tp.width,
      'center' => keyRect.center.dx - tp.width / 2,
      _ => keyRect.left + hintX,
    };
    final boxTop = hint.top
        ? keyRect.top + hintY
        : keyRect.bottom - hintY - layout.boxHeight;
    tp.paint(canvas, Offset(x, boxTop + layout.paintOffsetY));
    tp.dispose();
  }

  static void paintKeys(
    Canvas canvas,
    List<_StaticKeyPaint> keys, {
    required bool boldText,
  }) {
    for (final k in keys) {
      final boxPainter = k.decoration.createBoxPainter();
      boxPainter.paint(
        canvas,
        k.rect.topLeft,
        ImageConfiguration(size: k.rect.size),
      );
      boxPainter.dispose();
      // Match Container's decoration.padding (Border.dimensions) inset.
      final contentRect = k.decoration.padding
          .resolve(TextDirection.ltr)
          .deflateRect(k.rect);
      if (k.icon case final icon?) {
        _paintIcon(canvas, icon, k.iconSize, k.iconColor, contentRect.center);
      } else {
        _paintTextCentered(
          canvas,
          k.label,
          k.labelStyle,
          contentRect,
          isIcon: k.labelIsIcon,
          boldText: boldText,
        );
      }
      if (k.showSpaceVoice) {
        _paintIcon(
          canvas,
          AppIcons.microphone,
          14,
          k.spaceVoiceColor,
          Offset(contentRect.right - 15, contentRect.center.dy),
        );
      }
      if (k.hint case final hint?) {
        _paintHint(
          canvas,
          hint,
          contentRect,
          k.hintX,
          k.hintY,
          boldText: boldText,
        );
      }
      if (k.bottomHint case final bottomHint?) {
        _paintHint(
          canvas,
          bottomHint,
          contentRect,
          k.hintX,
          k.hintY,
          boldText: boldText,
        );
      }
    }
  }
}

class _PressFxPreviewKey extends StatefulWidget {
  const _PressFxPreviewKey({
    super.key,
    required this.buildChild,
    this.fx,
    this.glyph,
    this.glyphIsEditIcon = false,
    required this.plainTap,
    required this.pressRadius,
    this.layerRow,
    this.layerCol,
    this.minVisualHoldMs = 0,
  });

  final Widget Function(bool, [_PressFrame?]) buildChild;
  final _PressFx? fx;
  final String? glyph;
  final bool glyphIsEditIcon;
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
      glyphIsEditIcon: widget.glyphIsEditIcon,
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
    this.centerLeft,
    this.centerRight,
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
    String? nonEmpty(String key) =>
        (json[key] as String?)?.isNotEmpty == true ? json[key] as String : null;
    return _PreviewSlots(
      topLeft: nonEmpty('topLeft'),
      topCenter: nonEmpty('topCenter'),
      topRight: nonEmpty('topRight'),
      centerLeft: nonEmpty('centerLeft'),
      centerRight: nonEmpty('centerRight'),
      labelSub: nonEmpty('labelSub'),
      bottomLines: lines,
    );
  }

  final String? topLeft;
  final String? topCenter;
  final String? topRight;
  final String? centerLeft;
  final String? centerRight;
  final String? labelSub;
  final List<String> bottomLines;

  bool get hasTop => topLeft != null || topCenter != null || topRight != null;
  bool get hasCenter => centerLeft != null || centerRight != null;
  bool get hasContent =>
      hasTop || hasCenter || labelSub != null || bottomLines.isNotEmpty;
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

class _TabbedSymbolPageData {
  const _TabbedSymbolPageData({
    required this.isEmojiPage,
    required this.tabs,
    required this.entries,
    required this.wideCells,
    required this.showPageSegment,
    required this.firstEmojiLayer,
    required this.firstSymbolLayer,
  });

  final bool isEmojiPage;
  final List<({String label, String target, int col})> tabs;
  final List<({String text, int row, int col})> entries;
  final bool wideCells;
  final bool showPageSegment;
  final String? firstEmojiLayer;
  final String? firstSymbolLayer;
}

_TabbedSymbolPageData? _extractTabbedSymbolPage(
  String layerName,
  List<List<_PreviewKey>> rows,
  Map<String, dynamic>? layout,
  bool asciiMode, {
  bool editorMode = false,
}) {
  if (layerName != 'symbols' && !layerName.startsWith('symbols_')) {
    return null;
  }
  if (rows.length < 2) return null;
  final firstRow = rows.first;
  final nonEmptyFirst = <(int, _PreviewKey)>[
    for (var col = 0; col < firstRow.length; col++)
      if (firstRow[col].label.isNotEmpty ||
          (firstRow[col].value?.isNotEmpty ?? false))
        (col, firstRow[col]),
  ];
  if (nonEmptyFirst.isEmpty) return null;
  bool isTabKey(_PreviewKey k) =>
      k.action == 'keyboardMode' && (k.actionValue?.isNotEmpty ?? false);
  bool isEditableTabKey(_PreviewKey k) =>
      editorMode &&
      (k.action == null ||
          k.action == 'keyboardMode' ||
          const {'input', 'directInput', 'rimeInput'}.contains(k.action));
  final isTabRow =
      nonEmptyFirst.every((pair) => isTabKey(pair.$2) || isEditableTabKey(pair.$2)) &&
      nonEmptyFirst.any(
        (pair) =>
            isTabKey(pair.$2) &&
            !const {'letters', 'numbers', 'back'}.contains(pair.$2.actionValue),
      );
  if (!isTabRow) return null;

  final isEmojiPage = layerName.startsWith('symbols_emoji');
  final tabs = <({String label, String target, int col})>[];
  if (editorMode) {
    for (var col = 0; col < firstRow.length; col++) {
      final spec = firstRow[col];
      final target =
          spec.action == 'keyboardMode' ? (spec.actionValue ?? '') : '';
      final label = spec.label.trim();
      tabs.add((label: label.isEmpty ? '新' : label, target: target, col: col));
    }
  } else {
    for (final (col, spec) in nonEmptyFirst) {
      final target = spec.actionValue ?? '';
      final label = spec.label.trim();
      if (label.isEmpty || target.isEmpty) continue;
      if (isEmojiPage &&
          (target == 'symbols_emoji_recent' ||
              target.endsWith('_recent') ||
              label == '最近')) {
        continue;
      }
      if (isEmojiPage) {
        if (!target.startsWith('symbols_emoji')) continue;
      } else {
        if (target == 'emoji:last' ||
            target.startsWith('symbols_emoji') ||
            target == 'letters' ||
            target == 'numbers') {
          continue;
        }
      }
      tabs.add((label: label, target: target, col: col));
    }
  }
  if (tabs.isEmpty) return null;

  final lastRow = rows.last;
  final nonEmptyLast = lastRow
      .where((k) => k.label.isNotEmpty || (k.value?.isNotEmpty ?? false))
      .toList();
  final hasFooterRow =
      nonEmptyLast.isNotEmpty &&
      nonEmptyLast.every(
        (k) => const {
          'keyboardMode',
          'space',
          'backspace',
          'enter',
          'mode',
        }.contains(k.action),
      );
  final bodyEnd = hasFooterRow ? rows.length - 1 : rows.length;
  final entries = <({String text, int row, int col})>[];
  (int, int)? firstEmptySlot;
  for (var r = 1; r < bodyEnd; r++) {
    final row = rows[r];
    for (var c = 0; c < row.length; c++) {
      final spec = row[c];
      if (spec.action != null &&
          !const {'input', 'directInput', 'rimeInput'}.contains(spec.action)) {
        continue;
      }
      final display = asciiMode && spec.asciiLabel != null
          ? spec.asciiLabel!
          : spec.label.isNotEmpty
          ? spec.label
          : (spec.value ?? '');
      if (display.isEmpty) {
        firstEmptySlot ??= (r, c);
        continue;
      }
      entries.add((text: display, row: r, col: c));
    }
  }
  if (entries.isEmpty && editorMode && firstEmptySlot != null) {
    entries.add((text: '', row: firstEmptySlot.$1, col: firstEmptySlot.$2));
  }

  final wideCells =
      layerName == 'symbols_kaomoji' ||
      entries.any((e) => e.text.characters.length > 3);

  final rawLayers = (layout?['layers'] as Map<String, dynamic>?) ?? const {};
  final emojiLayers = rawLayers.keys
      .where((name) => name.startsWith('symbols_emoji') && !name.endsWith('_recent'))
      .toList();
  final hasSymbolRows =
      layout?['symbolRows'] is List && (layout!['symbolRows'] as List).isNotEmpty;
  final otherSymbolLayers = rawLayers.keys
      .where((name) => name.startsWith('symbols_') && !name.startsWith('symbols_emoji'))
      .toList();
  final firstEmojiLayer = isEmojiPage
      ? layerName
      : (emojiLayers.isNotEmpty ? emojiLayers.first : null);
  final firstSymbolLayer = !isEmojiPage
      ? layerName
      : (hasSymbolRows
            ? 'symbols'
            : (otherSymbolLayers.isNotEmpty ? otherSymbolLayers.first : null));
  final showPageSegment =
      firstEmojiLayer != null && firstSymbolLayer != null;

  return _TabbedSymbolPageData(
    isEmojiPage: isEmojiPage,
    tabs: tabs,
    entries: entries,
    wideCells: wideCells,
    showPageSegment: showPageSegment,
    firstEmojiLayer: firstEmojiLayer,
    firstSymbolLayer: firstSymbolLayer,
  );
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
    this.actionValue,
    this.asciiAction,
    this.asciiActionValue,
    this.icon,
    this.hasLongPressBindingZh = false,
    this.hasLongPressBindingEn = false,
    this.raw = const {},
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

  factory _PreviewKey.fromJson(Map<String, dynamic> key) {
    return _PreviewKey(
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
      actionValue:
          (key['action'] as Map<String, dynamic>?)?['value'] as String?,
      asciiAction:
          (key['asciiAction'] as Map<String, dynamic>?)?['type'] as String?,
      asciiActionValue:
          (key['asciiAction'] as Map<String, dynamic>?)?['value'] as String?,
      icon: key['icon'] as String?,
      hasLongPressBindingZh:
          key['longPress'] != null ||
          (key['hint'] as String?)?.trim().isNotEmpty == true ||
          (key['alternates'] as List?)?.isNotEmpty == true,
      hasLongPressBindingEn:
          key['longPress'] != null ||
          key['asciiLongPress'] != null ||
          (key['hint'] as String?)?.trim().isNotEmpty == true ||
          (key['alternates'] as List?)?.isNotEmpty == true ||
          (key['asciiAlternates'] as List?)?.isNotEmpty == true,
      raw: key,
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
  }

  final String label;
  final String? value;
  final String? asciiLabel;
  final String? asciiValue;
  final String? hint;
  final String? bottomHint;
  final String? action;
  final String? actionValue;
  final String? asciiAction;
  final String? asciiActionValue;
  final String? icon;
  final bool hasLongPressBindingZh;
  final bool hasLongPressBindingEn;
  bool hasLongPressBindingFor(bool english) =>
      english ? hasLongPressBindingEn : hasLongPressBindingZh;
  final Map<String, dynamic> raw;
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
    return value.isFinite && value > 0 && value <= 3.0 ? value : 0;
  }
}
