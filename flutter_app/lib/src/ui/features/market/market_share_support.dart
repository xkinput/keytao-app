import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../rust/api/market.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../components/status.dart' show LoadingPulse;
import '../../schema_logo.dart' show SchemaLogo;
import '../keyboard/keyboard_pictures.dart';
import '../skin/candidate_panel_preview.dart';
import '../skin/skin_previews.dart' show previewSchemeName;
import '../skin/system_font_picker.dart';
import '../skin/theme_thumbnail.dart' show ThemeThumbnail;

const marketNameMaxChars = 64;
const marketDescriptionMaxChars = 200;

/// Counts characters the same way as the Rust core and market server
/// (Unicode scalar values / code points).
int marketCharCount(String text) => text.runes.length;

/// Limits input length by Unicode scalar values while leaving active IME
/// composition untouched so CJK input is never broken mid-composition.
class MarketRuneLengthFormatter extends TextInputFormatter {
  const MarketRuneLengthFormatter(this.maxRunes);
  final int maxRunes;

  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) {
    if (newValue.composing.isValid && !newValue.composing.isCollapsed) {
      return newValue;
    }
    if (marketCharCount(newValue.text) <= maxRunes) {
      return newValue;
    }
    final runes = newValue.text.runes.take(maxRunes);
    final truncated = String.fromCharCodes(runes);
    final base = newValue.selection.baseOffset.clamp(0, truncated.length);
    final extent = newValue.selection.extentOffset.clamp(0, truncated.length);
    return TextEditingValue(
      text: truncated,
      selection: TextSelection(baseOffset: base, extentOffset: extent),
    );
  }
}

/// Bridge signal telling the public market list to refresh on its next view
/// after an item is shared, edited, or withdrawn, without direct access to
/// files of the browse slice.
final _catalogRevisions = Expando<ValueNotifier<int>>('marketCatalogRevision');

ValueNotifier<int> marketCatalogRevision(AppController controller) =>
    _catalogRevisions[controller] ??= ValueNotifier<int>(0);

void notifyMarketCatalogChanged(AppController controller) {
  final revision = marketCatalogRevision(controller);
  revision.value = revision.value + 1;
}

/// Tracks whether a [MarketMinePage] is currently mounted so sharing from
/// within it can return directly instead of stacking a second copy.
int openMarketMineCount = 0;

/// Formats a server `Retry-After` delay in Chinese.
String formatMarketWaitTime(int seconds) {
  if (seconds < 60) return '$seconds 秒';
  final minutes = seconds ~/ 60;
  final remainder = seconds % 60;
  return remainder == 0 ? '$minutes 分钟' : '$minutes 分 $remainder 秒';
}

/// Formats an ISO-8601 timestamp as `YYYY-MM-DD`.
String formatMarketDate(String publishedAt) {
  final trimmed = publishedAt.trim();
  return trimmed.length >= 10 ? trimmed.substring(0, 10) : trimmed;
}

/// Categorized market error for UI presentation.
class MarketUiError {
  const MarketUiError({
    this.code,
    required this.message,
    this.atField = false,
    this.isOffline = false,
    this.isUnauthorized = false,
    this.isLimitReached = false,
  });

  final MarketErrorCodeDto? code;
  final String message;
  final bool atField;
  final bool isOffline;
  final bool isUnauthorized;
  final bool isLimitReached;
}

MarketUiError classifyMarketError(Object failure) {
  if (failure is MarketErrorDto) {
    final raw = failure.message.trim();
    switch (failure.code) {
      case MarketErrorCodeDto.textRejected:
        return MarketUiError(
          code: failure.code,
          message: raw.isNotEmpty ? raw : '名称或介绍包含不允许的内容，请修改后重试',
          atField: true,
        );
      case MarketErrorCodeDto.limitReached:
        return MarketUiError(
          code: failure.code,
          message: raw.isNotEmpty
              ? raw
              : '已达到 30 项分享上限，请先在「我的分享」中撤下部分内容',
          isLimitReached: true,
        );
      case MarketErrorCodeDto.offline:
        return MarketUiError(
          code: failure.code,
          message: raw.isNotEmpty ? raw : '当前离线，请检查网络连接后重试',
          isOffline: true,
        );
      case MarketErrorCodeDto.rateLimited:
        final base = raw.isNotEmpty ? raw : '操作过于频繁，请稍后再试';
        final waitSecs = failure.retryAfterSecs;
        final text = waitSecs != null && waitSecs > 0
            ? '${base.replaceFirst(RegExp(r'[。！!]+$'), '')}，请等待 ${formatMarketWaitTime(waitSecs)}后重试'
            : base;
        return MarketUiError(code: failure.code, message: text);
      case MarketErrorCodeDto.unauthorized:
        return MarketUiError(
          code: failure.code,
          message: raw.isNotEmpty ? raw : '登录已失效，请重新登录',
          isUnauthorized: true,
        );
      default:
        return MarketUiError(
          code: failure.code,
          message: raw.isNotEmpty ? raw : errorText(failure),
        );
    }
  }
  return MarketUiError(message: errorText(failure));
}

/// Label + tabular character counter header paired with an [AppTextField].
class MarketCountedField extends StatelessWidget {
  const MarketCountedField({
    super.key,
    required this.label,
    required this.maxChars,
    required this.controller,
    this.fieldKey,
    this.placeholder,
    this.lines = 1,
    this.enabled = true,
    this.autofocus = false,
    this.error,
    this.showErrorBorder = false,
    this.textInputAction,
    this.onChanged,
    this.onSubmitted,
  });

  final String label;
  final int maxChars;
  final TextEditingController controller;
  final Key? fieldKey;
  final String? placeholder;
  final int lines;
  final bool enabled;
  final bool autofocus;
  final String? error;
  final bool showErrorBorder;
  final TextInputAction? textInputAction;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final count = marketCharCount(controller.text);
        final over = count > maxChars;
        final effectiveError =
            error ?? (showErrorBorder ? '' : null);
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: AppSpace.s4,
          children: [
            ExcludeSemantics(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.baseline,
                textBaseline: TextBaseline.alphabetic,
                spacing: AppSpace.s8,
                children: [
                  Expanded(
                    child: Text(
                      label,
                      style: AppType.body.copyWith(color: palette.ink),
                    ),
                  ),
                  Text(
                    '$count/$maxChars',
                    style: AppType.caption
                        .merge(AppType.tabular)
                        .copyWith(
                          color: over ? palette.error : palette.mutedControl,
                        ),
                  ),
                ],
              ),
            ),
            AppTextField(
              key: fieldKey,
              label: label,
              hideLabel: true,
              controller: controller,
              placeholder: placeholder,
              lines: lines,
              enabled: enabled,
              autofocus: autofocus,
              error: effectiveError == '' ? null : effectiveError,
              textInputAction: textInputAction,
              inputFormatters: [MarketRuneLengthFormatter(maxChars)],
              onChanged: onChanged,
              onSubmitted: onSubmitted,
            ),
          ],
        );
      },
    );
  }
}

/// Decodes a resolved preview theme JSON string safely.
Map<String, dynamic>? decodePreviewTheme(String? rawJson) {
  if (rawJson == null || rawJson.isEmpty) return null;
  try {
    final decoded = jsonDecode(rawJson);
    return decoded is Map<String, dynamic> ? decoded : null;
  } catch (_) {
    return null;
  }
}

/// Draws a resolved theme's desktop candidate box on a [PreviewStage.candidate].
Widget buildMarketCandidatePreview({
  required AppController controller,
  required Map<String, dynamic> theme,
}) => Padding(
  padding: const EdgeInsets.all(AppSpace.s8),
  child: CandidatePanelPreview(
    userRoot: controller.info.userRoot,
    fontCatalog: SystemFontCatalog.forController(controller),
    theme: theme,
    orientation: PanelOrientationDto.horizontal,
    showPreedit: true,
    preedit: controller.candidatePreviewPreedit,
    candidateCount: 5,
    candidates: controller.candidatePreviewCandidates,
  ),
);

/// Draws a resolved theme's mobile keyboard preview on a [PreviewStage.keyboard].
Widget buildMarketThemeKeyboardPreview({
  required AppController controller,
  required Map<String, dynamic> theme,
}) {
  final keyboard =
      controller.keyboards.where((k) => k.current).firstOrNull ??
      controller.keyboards.firstOrNull;
  return CandidatePanelPreview(
    userRoot: controller.info.userRoot,
    fontCatalog: SystemFontCatalog.forController(controller),
    theme: theme,
    orientation: PanelOrientationDto.horizontal,
    showPreedit: false,
    candidateCount:
        controller.candidatePageSize ??
        controller.candidatePreviewPageSize ??
        5,
    candidates: controller.candidatePreviewCandidates,
    keyboard: true,
    showKeyboardCandidates: true,
    editorPreview: true,
    keyboardSettings: controller.androidSettings,
    keyboardLayoutJsonOverride: keyboard?.previewLayoutJson,
    spaceVoiceAvailable: controller.previewSpaceVoiceAvailable,
    keyboardSchemeName: previewSchemeName(controller),
    keyboardLogo: SchemaLogo(controller: controller, size: 28),
  );
}

/// Thumbnail for a market item whose preview was loaded via [marketLoad].
/// Uses the same [CandidatePanelPreview] / [KeyboardPicture] widgets as the
/// App, with the candidate box centred in the market thumbnail.
class MarketLoadedThumb extends StatelessWidget {
  const MarketLoadedThumb({
    super.key,
    required this.controller,
    required this.kind,
    required this.loaded,
    required this.loading,
  });

  final AppController controller;
  final MarketKindDto kind;
  final MarketLoadedItemDto? loaded;
  final bool loading;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    if (loading && loaded == null) {
      return ExcludeSemantics(
        child: LoadingPulse(
          child: AspectRatio(
            aspectRatio: ThemeThumbnail.ratio,
            child: ColoredBox(color: palette.control),
          ),
        ),
      );
    }
    if (loaded case final data?) {
      if (data.kind == MarketKindDto.theme) {
        final light = decodePreviewTheme(data.lightPreviewJson);
        final dark = decodePreviewTheme(data.darkPreviewJson);
        if (light != null && dark != null) {
          return _MarketThemeThumb(
            controller: controller,
            light: light,
            dark: dark,
          );
        }
      } else if (data.keyboardPreview case final preview?) {
        return ExcludeSemantics(
          child: AspectRatio(
            aspectRatio: ThemeThumbnail.ratio,
            child: CustomPaint(
              painter: StageDots(palette.dots),
              child: FittedBox(
                child: KeyboardPicture(
                  controller: controller,
                  theme: keyboardPreviewTheme(context, controller),
                  schemeName: keyboardSchemeName(controller),
                  layoutJson: preview.previewLayoutJson,
                  mnemonics: false,
                  radius: 24,
                ),
              ),
            ),
          ),
        );
      }
    }
    return ExcludeSemantics(
      child: AspectRatio(
        aspectRatio: ThemeThumbnail.ratio,
        child: DecoratedBox(
          decoration: BoxDecoration(color: palette.stageFill),
          child: CustomPaint(
            painter: StageDots(palette.dots),
            child: Center(
              child: Icon(
                kind == MarketKindDto.theme
                    ? AppIcons.palette
                    : AppIcons.keyboard,
                size: AppIconSize.large,
                color: palette.muted,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _MarketThemeThumb extends StatelessWidget {
  const _MarketThemeThumb({
    required this.controller,
    required this.light,
    required this.dark,
  });

  final AppController controller;
  final Map<String, dynamic> light;
  final Map<String, dynamic> dark;

  static const _width = 160.0;
  static const _height = 104.0;
  static const _halfHeight = _height / 2;
  static const _insetX = 10.0;
  static const _insetY = 6.0;
  static const _boxMaxWidth = _width - _insetX * 2;
  static const _boxMaxHeight = _halfHeight - _insetY * 2;
  static const _targetTextHeight = 11.0;

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: ExcludeSemantics(
        child: AspectRatio(
          aspectRatio: ThemeThumbnail.ratio,
          child: FittedBox(
            child: SizedBox(
              width: _width,
              height: _height,
              child: controller.isMobile
                  ? Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Expanded(child: _keyboardHalf(light, dark: false)),
                        Expanded(child: _keyboardHalf(dark, dark: true)),
                      ],
                    )
                  : Column(
                      children: [
                        _candidateHalf(light, dark: false),
                        _candidateHalf(dark, dark: true),
                      ],
                    ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _candidateHalf(Map<String, dynamic> look, {required bool dark}) {
    final palette = AppPalette.resolve(
      dark ? Brightness.dark : Brightness.light,
      glass: false,
    );
    final fontSize =
        ((look['font'] as Map?)?['size'] as num?)?.toDouble() ?? 16.0;
    final targetScale = (_targetTextHeight / fontSize.clamp(10.0, 36.0)).clamp(
      0.25,
      1.0,
    );
    return SizedBox(
      width: _width,
      height: _halfHeight,
      child: ClipRect(
        child: Stack(
          fit: StackFit.expand,
          children: [
            CustomPaint(
              painter: _ThumbGroundPainter(palette.stageFill, palette.dots),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: _insetX,
                vertical: _insetY,
              ),
              child: Center(
                child: SizedBox(
                  width: _boxMaxWidth,
                  height: _boxMaxHeight,
                  child: FittedBox(
                    fit: BoxFit.contain,
                    child: SizedBox(
                      width: _boxMaxWidth / targetScale,
                      height: _boxMaxHeight / targetScale,
                      child: Center(
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: CandidatePanelPreview(
                            theme: look,
                            userRoot: controller.info.userRoot,
                            fontCatalog: SystemFontCatalog.forController(
                              controller,
                            ),
                            orientation: PanelOrientationDto.horizontal,
                            showPreedit: false,
                            showNavigation: false,
                            candidateCount: 3,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _keyboardHalf(Map<String, dynamic> look, {required bool dark}) {
    final base = dark ? const Color(0xFF14161A) : const Color(0xFFFFFFFF);
    return ClipRect(
      child: CustomPaint(
        painter: _ThumbGroundPainter(base, null),
        child: FittedBox(
          fit: BoxFit.cover,
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 390,
            child: buildMarketThemeKeyboardPreview(
              controller: controller,
              theme: look,
            ),
          ),
        ),
      ),
    );
  }
}

class _ThumbGroundPainter extends CustomPainter {
  const _ThumbGroundPainter(this.fill, this.dots);
  final Color fill;
  final Color? dots;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = fill);
    if (dots case final dotColor?) {
      StageDots(dotColor).paint(canvas, size);
    }
  }

  @override
  bool shouldRepaint(_ThumbGroundPainter old) =>
      fill != old.fill || dots != old.dots;
}
