import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/builtin_schemes.dart' show isBundledSchemePackage;
import '../../../app/controller.dart';
import '../../../app/keyboard_variants.dart'
    show activeVariantOf, resolveRecommendedKeyboards;
import '../../../app/options.dart' show recommendedSchemes;
import '../../../rust/api/market.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../components/status.dart' show LoadingPulse;
import '../../schema_logo.dart' show SchemaLogo;
import '../input/scheme_card.dart' show SchemeLogoTile;
import '../keyboard/keyboard_pictures.dart';
import '../skin/candidate_panel_preview.dart';
import '../skin/skin_previews.dart' show previewSchemeName;
import '../skin/system_font_picker.dart';
import '../skin/theme_thumbnail.dart' show ThemeThumbnail;

const marketNameMaxChars = 64;
const marketDescriptionMaxChars = 200;
const marketSourceMaxChars = 300;
const marketSchemeCopyrightDetail = '方案版权归原作者所有，如有侵权请举报。';
const marketSchemeCopyrightShare = '方案版权归原作者所有，请确认你有权分享。';
final _marketCustomPictureIdPattern = RegExp(r'^custom-[0-9a-f]{64}$');

/// Whether [item] is a theme carrying at least one valid `custom-<sha256>`
/// picture entry.
bool marketItemHasValidPictures(MarketItemDto item) =>
    item.kind == MarketKindDto.theme &&
    item.pictures.any((p) => _marketCustomPictureIdPattern.hasMatch(p.id));

String marketKindLabel(MarketKindDto kind) => switch (kind) {
  MarketKindDto.theme => '主题',
  MarketKindDto.scheme => '方案',
  MarketKindDto.keyboard => '键盘',
};

/// Formats byte sizes for market packages and limits (e.g. `3.2 MB`, `30 MB`,
/// `64 KB`). When [limit] is given and [bytes] exceeds it, never rounds down
/// to look equal to [limit].
String formatMarketBytes(BigInt bytes, {BigInt? limit}) {
  if (bytes <= BigInt.zero) return '0 B';
  final kbDiv = BigInt.from(1024);
  final mbDiv = BigInt.from(1024 * 1024);
  final overLimit = limit != null && bytes > limit;

  if (bytes < kbDiv) return '$bytes B';
  if (bytes < mbDiv) {
    if (bytes % kbDiv == BigInt.zero) {
      return '${bytes ~/ kbDiv} KB';
    }
    var kb = bytes.toDouble() / 1024;
    if (overLimit && limit < mbDiv) {
      final limitKb = limit.toDouble() / 1024;
      final rounded = double.parse(kb.toStringAsFixed(1));
      if (rounded <= limitKb) {
        kb = (kb * 10).ceil() / 10;
      }
    }
    final text = kb.toStringAsFixed(1);
    return text.endsWith('.0')
        ? '${text.substring(0, text.length - 2)} KB'
        : '$text KB';
  }
  if (bytes % mbDiv == BigInt.zero) {
    return '${bytes ~/ mbDiv} MB';
  }
  var mb = bytes.toDouble() / (1024 * 1024);
  if (overLimit && limit >= mbDiv) {
    final limitMb = limit.toDouble() / (1024 * 1024);
    final rounded = double.parse(mb.toStringAsFixed(1));
    if (rounded <= limitMb) {
      mb = (mb * 10).ceil() / 10;
    }
  }
  final text = mb.toStringAsFixed(1);
  return text.endsWith('.0')
      ? '${text.substring(0, text.length - 2)} MB'
      : '$text MB';
}

/// Formats a scheme version with a single leading `v`, or null when empty.
String? formatSchemeVersion(String? raw) {
  final trimmed = raw?.trim() ?? '';
  if (trimmed.isEmpty) return null;
  if (trimmed.startsWith('v') || trimmed.startsWith('V')) {
    final rest = trimmed.substring(1).trim();
    return rest.isEmpty ? null : 'v$rest';
  }
  return 'v$trimmed';
}

/// Formats a scheme entry count for card tags (e.g. `12.4 万词`, `5,400 词`).
String formatSchemeEntryTag(BigInt entryCount) {
  final n = entryCount.toInt();
  if (n <= 0) return '';
  return n >= 10000
      ? '${formatMarketCount(n)}词'
      : '${formatMarketCount(n)} 词';
}

/// Formats the one-line summary in 「将要上传」 (e.g. `3 个方案，12.4 万词条`).
String formatSchemeUploadSummary(MarketSchemeInfoDto info) {
  final parts = <String>[
    if (info.schemas.isNotEmpty) '${info.schemas.length} 个方案',
    if (info.entryCount > BigInt.zero)
      info.entryCount >= BigInt.from(10000)
          ? '${formatMarketCount(info.entryCount.toInt())}词条'
          : '${formatMarketCount(info.entryCount.toInt())} 词条',
    if (info.hasScripts) '含 Lua 脚本',
  ];
  return parts.join('，');
}

/// Human-readable source label for shareable scheme candidates.
String schemeSourceKindLabel(String packageSource) => switch (packageSource) {
  'local' => '本地导入',
  'git' => 'Git 仓库',
  'cloud' => '账号方案',
  _ => '本地方案',
};

/// Only `http://` and `https://` sources are rendered as clickable links.
bool isMarketHttpUrl(String raw) {
  final trimmed = raw.trim();
  if (!trimmed.startsWith('https://') && !trimmed.startsWith('http://')) {
    return false;
  }
  final uri = Uri.tryParse(trimmed);
  return uri != null &&
      (uri.scheme == 'http' || uri.scheme == 'https') &&
      uri.host.isNotEmpty;
}

/// Matches core's `is_shareable_scheme_package`: user-brought Rime packages
/// (local, Git, or own cloud), excluding built-in, bundled, catalogue, and
/// market-downloaded packages.
bool isShareableSchemePackage(
  AppController controller,
  String key,
  InstalledPackageDto? package,
) {
  if (package == null || !package.hasPackageZip) return false;
  if (!controller.isLocalScheme(key) ||
      isBundledSchemePackage(key) ||
      recommendedSchemes.containsKey(key)) {
    return false;
  }
  if (package.engine.toLowerCase() != 'rime') return false;
  return switch (package.source) {
    'local' || 'git' || 'cloud' => true,
    _ => false,
  };
}

/// Resolves recommended keyboard names for a scheme strictly via the App's own
/// keyboard-to-schema rule (`resolveRecommendedKeyboards`), never from server.
List<String> resolveRecommendedKeyboardNames(
  List<KeyboardSummaryDto> keyboards,
  List<MarketSchemeSchemaInfoDto> schemas,
) {
  final names = <String>[];
  final seen = <String>{};
  for (final schema in schemas) {
    for (final kb in resolveRecommendedKeyboards(keyboards, schema.id)) {
      if (seen.add(kb.name)) {
        names.add(kb.name);
      }
    }
  }
  return names;
}

/// Builds the text-mark logo tile for a market scheme using [SchemeLogoTile]
/// without loading any pictures from disk or network.
Widget buildMarketSchemeTile(
  AppController controller,
  String name, {
  double size = 40,
}) {
  final trimmed = name.trim();
  return SchemeLogoTile(
    controller: controller,
    schemeKey: '',
    name: trimmed.isEmpty ? '方' : trimmed,
    size: size,
  );
}

/// Opens the file list dialog for a scheme's [MarketSchemeInfoDto].
Future<void> showMarketSchemeFilesDialog(
  BuildContext context,
  MarketSchemeInfoDto info,
) => _showFilesDialog(
  context,
  title: '文件（${info.fileCount} 个）',
  files: [for (final file in info.files) (file.name, file.size)],
  omitted: info.fileCount > info.files.length
      ? '仅显示体积最大的 ${info.files.length} 个文件，共 ${info.fileCount} 个'
      : null,
);

/// Opens the list of files that stay on this computer when a scheme is shared.
Future<void> showMarketExcludedFilesDialog(
  BuildContext context,
  MarketSchemeSharePreviewDto preview,
) => _showFilesDialog(
  context,
  title: '不上传的文件（${preview.excludedCount} 个）',
  files: [for (final name in preview.excludedFiles) (name, null)],
  omitted: preview.excludedCount > preview.excludedFiles.length
      ? '仅显示前 ${preview.excludedFiles.length} 个'
      : null,
);

Future<void> _showFilesDialog(
  BuildContext context, {
  required String title,
  required List<(String, BigInt?)> files,
  String? omitted,
}) => showAppDialog<void>(
  context,
  builder: (dialogContext) {
    final palette = AppPalette.of(dialogContext);
    return DialogPane(
      title: title,
      actions: [
        AppButton('关闭', onPress: () => Navigator.pop(dialogContext)),
      ],
      child: files.isEmpty
          ? Text(
              '没有可显示的文件',
              style: AppType.body.copyWith(color: palette.muted),
            )
          : Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: AppSpace.s8,
              children: [
                if (omitted != null)
                  Text(
                    omitted,
                    style: AppType.caption.copyWith(color: palette.muted),
                  ),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 360),
                  child: ListView.separated(
                    shrinkWrap: true,
                    itemCount: files.length,
                    separatorBuilder: (_, _) =>
                        Container(height: 1, color: palette.line),
                    itemBuilder: (_, index) {
                      final (name, size) = files[index];
                      return Padding(
                        padding: const EdgeInsets.symmetric(
                          vertical: AppSpace.s8,
                        ),
                        child: Row(
                          spacing: AppSpace.s12,
                          children: [
                            Expanded(
                              child: Text(
                                name,
                                style: AppType.body.copyWith(
                                  color: palette.ink,
                                ),
                              ),
                            ),
                            if (size != null)
                              Text(
                                formatMarketBytes(size),
                                style: AppType.caption
                                    .merge(AppType.tabular)
                                    .copyWith(color: palette.muted),
                              ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
    );
  },
);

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

/// Formats a download or like counter: `1,286`, and from `10,000` on `1.2 万`
/// (one decimal place, no trailing `.0`).
String formatMarketCount(int count) {
  if (count <= 0) return '0';
  if (count < 1000) return '$count';
  if (count < 10000) return _withThousandsSeparator(count);
  final tenths = count ~/ 1000;
  final whole = tenths ~/ 10;
  final frac = tenths % 10;
  final head = _withThousandsSeparator(whole);
  return frac == 0 ? '$head 万' : '$head.$frac 万';
}

String _withThousandsSeparator(int value) {
  final digits = value.toString();
  if (digits.length <= 3) return digits;
  final buf = StringBuffer();
  final lead = digits.length % 3;
  if (lead > 0) buf.write(digits.substring(0, lead));
  for (var i = lead; i < digits.length; i += 3) {
    if (buf.isNotEmpty) buf.write(',');
    buf.write(digits.substring(i, i + 3));
  }
  return buf.toString();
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

const _genericMarketFailure = '操作失败，请稍后重试';
final _hasChinese = RegExp(r'[\u4E00-\u9FFF]');

String _safeUserMessage(String? raw, String fallback) {
  final trimmed = raw?.trim() ?? '';
  return trimmed.isNotEmpty && _hasChinese.hasMatch(trimmed)
      ? trimmed
      : fallback;
}

MarketUiError classifyMarketError(Object failure) {
  if (failure is MarketErrorDto) {
    final raw = failure.message.trim();
    switch (failure.code) {
      case MarketErrorCodeDto.textRejected:
        return MarketUiError(
          code: failure.code,
          message: _safeUserMessage(raw, '填写的文本包含不允许的内容，请修改后重试'),
          atField: true,
        );
      case MarketErrorCodeDto.limitReached:
        return MarketUiError(
          code: failure.code,
          message: _safeUserMessage(
            raw,
            '已达到 30 项分享上限，请先在「我的分享」中撤下部分内容',
          ),
          isLimitReached: true,
        );
      case MarketErrorCodeDto.offline:
        return MarketUiError(
          code: failure.code,
          message: _safeUserMessage(raw, '当前离线，请检查网络连接后重试'),
          isOffline: true,
        );
      case MarketErrorCodeDto.rateLimited:
        final base = _safeUserMessage(raw, '操作过于频繁，请稍后再试');
        final waitSecs = failure.retryAfterSecs;
        final stem = base
            .replaceFirst(RegExp(r'[。！!]+$'), '')
            .replaceFirst(RegExp(r'，请稍后再试$'), '');
        final text = waitSecs != null && waitSecs > 0
            ? '$stem，请等待 ${formatMarketWaitTime(waitSecs)}后重试'
            : base;
        return MarketUiError(code: failure.code, message: text);
      case MarketErrorCodeDto.unauthorized:
        return MarketUiError(
          code: failure.code,
          message: _safeUserMessage(raw, '登录已失效，请重新登录'),
          isUnauthorized: true,
        );
      case MarketErrorCodeDto.forbidden:
        return MarketUiError(
          code: failure.code,
          message: _safeUserMessage(raw, '没有操作权限'),
        );
      case MarketErrorCodeDto.notFound:
        return MarketUiError(
          code: failure.code,
          message: _safeUserMessage(raw, '该内容不存在或已下架'),
        );
      case MarketErrorCodeDto.invalid:
        return MarketUiError(
          code: failure.code,
          message: _safeUserMessage(raw, '内容无效，请检查后重试'),
        );
      case MarketErrorCodeDto.tooLarge:
        return MarketUiError(
          code: failure.code,
          message: _safeUserMessage(raw, '内容体积超出限制'),
        );
      case MarketErrorCodeDto.unavailable:
        return MarketUiError(
          code: failure.code,
          message: _safeUserMessage(raw, '市场服务暂时不可用，请稍后重试'),
        );
      case MarketErrorCodeDto.needsAppUpdate:
        return MarketUiError(
          code: failure.code,
          message: _safeUserMessage(raw, '需要更新 App 后再使用'),
        );
      case MarketErrorCodeDto.notDownloaded:
        return MarketUiError(
          code: failure.code,
          message: _safeUserMessage(raw, '下载后才能喜欢'),
        );
      case MarketErrorCodeDto.ownItem:
        return MarketUiError(
          code: failure.code,
          message: _safeUserMessage(raw, '不能喜欢自己分享的内容'),
        );
      case MarketErrorCodeDto.pictureMissing:
        return MarketUiError(
          code: failure.code,
          message: _safeUserMessage(raw, '主题图片尚未就绪，请重试'),
        );
    }
  }
  if (failure is PlatformException) {
    return MarketUiError(
      message: _safeUserMessage(failure.message, _genericMarketFailure),
    );
  }
  if (failure is StateError) {
    return MarketUiError(
      message: _safeUserMessage(failure.message, _genericMarketFailure),
    );
  }
  return const MarketUiError(message: _genericMarketFailure);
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
  String? preedit,
  List<String> backgroundFallbackDirs = const [],
}) => Padding(
  padding: const EdgeInsets.all(AppSpace.s8),
  child: CandidatePanelPreview(
    userRoot: controller.info.userRoot,
    backgroundFallbackDirs: backgroundFallbackDirs,
    fontCatalog: SystemFontCatalog.forController(controller),
    theme: theme,
    orientation: PanelOrientationDto.horizontal,
    showPreedit: true,
    preedit: preedit ?? controller.candidatePreviewPreedit,
    candidateCount: 5,
    candidates: controller.candidatePreviewCandidates,
  ),
);

/// Draws a resolved theme's mobile keyboard preview on a [PreviewStage.keyboard].
Widget buildMarketThemeKeyboardPreview({
  required AppController controller,
  required Map<String, dynamic> theme,
  List<String> backgroundFallbackDirs = const [],
}) {
  final keyboard =
      controller.keyboards.where((k) => k.current).firstOrNull ??
      controller.keyboards.firstOrNull;
  final activeVariant = keyboard == null ? null : activeVariantOf(keyboard);
  return CandidatePanelPreview(
    userRoot: controller.info.userRoot,
    backgroundFallbackDirs: backgroundFallbackDirs,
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
    keyboardLayoutJsonOverride:
        activeVariant?.previewLayoutJson ?? keyboard?.previewLayoutJson,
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
    this.backgroundFallbackDirs = const [],
    this.pictureRevision = 0,
  });

  final AppController controller;
  final MarketKindDto kind;
  final MarketLoadedItemDto? loaded;
  final bool loading;
  final List<String> backgroundFallbackDirs;
  final int pictureRevision;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final ratio = kind == MarketKindDto.theme
        ? ThemeThumbnail.ratio
        : KeyboardThumb.ratio;
    if (loading && loaded == null) {
      return ExcludeSemantics(
        child: LoadingPulse(
          child: AspectRatio(
            aspectRatio: ratio,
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
          return ThemeThumbnail.resolved(
            controller: controller,
            looks: (light: light, dark: dark),
            backgroundFallbackDirs: backgroundFallbackDirs,
            pictureRevision: pictureRevision,
          );
        }
      } else if (data.keyboardPreview case final preview?) {
        return ExcludeSemantics(
          child: AspectRatio(
            aspectRatio: KeyboardThumb.ratio,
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
        );
      }
    }
    return ExcludeSemantics(
      child: AspectRatio(
        aspectRatio: ratio,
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
