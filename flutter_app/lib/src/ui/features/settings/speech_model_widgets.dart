import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../../app/strings.dart';
import '../../../rust/api/core.dart'
    show SpeechModelStatusDto, TinyAsrLanguageDto, TinyAsrStatusDto;
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../components/fields.dart' show paintBar;

/// Value stored in the engine preference when SenseVoice offline speech is selected.
const senseVoiceEngineId = 'keytao:sensevoice';
const senseVoiceEngineName = 'SenseVoice';
const tinyAsrEngineId = 'keytao:tinyasr';
const tinyAsrEngineName = 'TinyASR';
const systemDesktopEngine = 'system';
const senseVoiceDesktopEngine = 'sensevoice';
const tinyAsrDesktopEngine = 'tinyasr';
const tinyAsrLanguagesSummary = '中文、粤语、英、日、韩';

/// Lifecycle state of the SenseVoice offline speech model.
enum SpeechModelPhase { none, downloading, ready, update }

/// Platform-agnostic view of the offline speech model for reusable UI widgets.
@immutable
class SpeechModelView {
  const SpeechModelView({
    this.phase = SpeechModelPhase.none,
    this.doneBytes,
    this.totalBytes,
    this.installedSize,
    this.availableSize,
    this.version,
  });

  final SpeechModelPhase phase;
  final BigInt? doneBytes;
  final BigInt? totalBytes;
  final BigInt? installedSize;
  final BigInt? availableSize;
  final String? version;

  BigInt get done => doneBytes ?? BigInt.zero;
  BigInt get total => totalBytes ?? BigInt.zero;

  bool get isInstalled =>
      phase == SpeechModelPhase.ready || phase == SpeechModelPhase.update;

  /// Byte size shown in UI copy, taken from the manifest or installed record.
  BigInt? get displaySize => switch (phase) {
    SpeechModelPhase.ready => installedSize ?? availableSize,
    SpeechModelPhase.update => availableSize ?? installedSize,
    SpeechModelPhase.downloading => total > BigInt.zero ? total : availableSize,
    SpeechModelPhase.none => availableSize,
  };

  double get progressFraction {
    final denom = total > BigInt.zero ? total : (availableSize ?? BigInt.zero);
    if (denom <= BigInt.zero) return 0;
    return (done.toDouble() / denom.toDouble()).clamp(0.0, 1.0);
  }
}

/// Builds a [SpeechModelView] from bridge status and live download progress.
SpeechModelView speechModelViewFromStatus({
  required bool isDownloading,
  required BigInt doneBytes,
  required BigInt totalBytes,
  SpeechModelStatusDto? dto,
  bool installedFallback = false,
}) {
  final SpeechModelPhase phase;
  if (isDownloading) {
    phase = SpeechModelPhase.downloading;
  } else if (dto != null) {
    phase = switch (dto.kind) {
      'downloading' => SpeechModelPhase.downloading,
      'update' => SpeechModelPhase.update,
      'ready' => SpeechModelPhase.ready,
      _ => installedFallback ? SpeechModelPhase.ready : SpeechModelPhase.none,
    };
  } else if (installedFallback) {
    phase = SpeechModelPhase.ready;
  } else {
    phase = SpeechModelPhase.none;
  }
  return SpeechModelView(
    phase: phase,
    doneBytes: doneBytes,
    totalBytes: totalBytes,
    installedSize:
        dto?.installedSize ?? (phase == SpeechModelPhase.ready ? dto?.size : null),
    availableSize:
        dto?.availableSize ?? (phase == SpeechModelPhase.update ? dto?.size : null),
    version: dto?.version ?? dto?.installedVersion,
  );
}

/// One system recognizer entry shown in [VoiceEngineChooser].
@immutable
class VoiceEngineOption {
  const VoiceEngineOption({required this.id, required this.label});

  final String id;
  final String label;
}

/// Formats a model byte size from the manifest for user-facing labels.
String formatSpeechModelSize(BigInt bytes) {
  final value = bytes.toDouble();
  if (value >= 1000 * 1000) {
    return '${(value / (1000 * 1000)).round()} MB';
  }
  if (value >= 1000) {
    return '${(value / 1000).round()} KB';
  }
  return '$bytes B';
}

/// Formats active download progress (`正在下载 107 / 254 MB`).
String formatSpeechModelProgress(BigInt done, BigInt total) {
  final totalMb = math.max(1, (total.toDouble() / 1000000).round());
  final doneMb = (done.toDouble() / 1000000).round().clamp(0, totalMb);
  return '正在下载 $doneMb / $totalMb MB';
}

/// Display name of one TinyASR language in lists and summaries.
String tinyAsrLanguageListName(
  TinyAsrLanguageDto language, {
  required bool traditional,
}) => language.id == 'zh' ? (traditional ? '繁体中文' : '简体中文') : language.name;

/// Summary value and optional second line for the `识别语言` row.
({String value, String? description}) tinyAsrSelectionSummary(
  TinyAsrStatusDto? status,
) {
  final enabled = [
    for (final lang in status?.languages ?? const <TinyAsrLanguageDto>[])
      if (lang.enabled) lang,
  ];
  if (enabled.isEmpty) {
    return (value: '未选择', description: null);
  }
  final traditional = status?.traditional ?? false;
  if (enabled.length == 1) {
    return (
      value: tinyAsrLanguageListName(enabled.first, traditional: traditional),
      description: null,
    );
  }
  return (
    value: '自动',
    description: enabled
        .map((lang) => tinyAsrLanguageListName(lang, traditional: traditional))
        .join('、'),
  );
}

/// Subtitle for the TinyASR row inside `离线模型`.
String tinyAsrRowSubtitle(TinyAsrStatusDto? status) {
  final hasInstalled =
      status != null &&
      (status.installedSize > BigInt.zero ||
          status.languages.any((lang) => lang.installed));
  if (!hasInstalled) return tinyAsrLanguagesSummary;
  return status.installedSize > BigInt.zero
      ? '已下载 · ${formatSpeechModelSize(status.installedSize)}'
      : '已下载';
}

/// Confirmation dialog shown before downloading the SenseVoice model.
Future<bool> showSenseVoiceDownloadDialog(
  BuildContext context, {
  BigInt? size,
}) {
  final sizeText = size != null && size > BigInt.zero
      ? formatSpeechModelSize(size)
      : null;
  return confirm(
    context,
    title: '下载 $senseVoiceEngineName 模型？',
    text: sizeText != null
        ? '大小 $sizeText，下载后不联网也能用。'
        : '下载后不联网也能用。',
    ok: AppStrings.download,
    cancel: AppStrings.cancel,
  );
}

/// Reusable SenseVoice row inside the `离线模型` group (no platform checks).
class SpeechModelRow extends StatelessWidget {
  const SpeechModelRow({
    super.key,
    required this.model,
    this.busy = false,
    this.onDownload,
    this.onCancel,
    this.onUpdate,
    this.onDelete,
  });

  final SpeechModelView model;
  final bool busy;
  final VoidCallback? onDownload;
  final VoidCallback? onCancel;
  final VoidCallback? onUpdate;
  final VoidCallback? onDelete;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);
    final size = model.displaySize;
    final sizeText = size != null && size > BigInt.zero
        ? formatSpeechModelSize(size)
        : null;
    final subStyle = AppType.caption
        .merge(AppType.tabular)
        .copyWith(color: palette.mutedControl);

    final Widget subtitle = switch (model.phase) {
      SpeechModelPhase.downloading => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            formatSpeechModelProgress(
              model.done,
              model.total > BigInt.zero
                  ? model.total
                  : (model.availableSize ?? BigInt.zero),
            ),
            style: subStyle,
          ),
          const SizedBox(height: AppSpace.s8),
          SpeechProgressBar(fraction: model.progressFraction),
        ],
      ),
      SpeechModelPhase.update => Text(
        sizeText != null ? '有新版本 · $sizeText' : '有新版本',
        style: subStyle,
      ),
      SpeechModelPhase.ready => Text(
        sizeText != null ? '已下载 · $sizeText' : '已下载',
        style: subStyle,
      ),
      SpeechModelPhase.none => Text(
        sizeText != null
            ? '普通话、粤语、英、日、韩 · $sizeText'
            : '普通话、粤语、英、日、韩',
        style: subStyle,
      ),
    };

    final trailing = switch (model.phase) {
      SpeechModelPhase.none => [
        AppButton(
          AppStrings.download,
          key: const ValueKey('speech-model-download'),
          onPress: busy ? null : onDownload,
        ),
      ],
      SpeechModelPhase.downloading => [
        AppIconButton(
          AppIcons.x,
          key: const ValueKey('speech-model-cancel'),
          label: '取消下载',
          color: palette.mutedControl,
          onPress: onCancel,
        ),
      ],
      SpeechModelPhase.ready => [
        AppIconButton(
          AppIcons.trash,
          key: const ValueKey('speech-model-delete'),
          label: '删除',
          color: palette.mutedControl,
          onPress: busy ? null : onDelete,
        ),
      ],
      SpeechModelPhase.update => [
        AppButton(
          AppStrings.update,
          key: const ValueKey('speech-model-update'),
          onPress: busy ? null : onUpdate,
        ),
        AppIconButton(
          AppIcons.trash,
          key: const ValueKey('speech-model-delete'),
          label: '删除',
          color: palette.mutedControl,
          onPress: busy ? null : onDelete,
        ),
      ],
    };

    final trailingHasIconEnd = model.phase != SpeechModelPhase.none;
    return ConstrainedBox(
      constraints: BoxConstraints(minHeight: density.isTouch ? 72 : 60),
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          AppSpace.s16,
          AppSpace.s12,
          trailingHasIconEnd ? AppSpace.s8 : AppSpace.s16,
          AppSpace.s12,
        ),
        child: Row(
          spacing: AppSpace.s12,
          children: [
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(senseVoiceEngineName, style: density.labelStyle),
                  subtitle,
                ],
              ),
            ),
            Row(
              mainAxisSize: MainAxisSize.min,
              spacing: AppSpace.s4,
              children: trailing,
            ),
          ],
        ),
      ),
    );
  }
}

/// Reusable TinyASR entry row inside `离线模型` (opens the TinyASR page).
class TinyAsrModelRow extends StatelessWidget {
  const TinyAsrModelRow({
    super.key,
    required this.status,
    required this.onPress,
  });

  final TinyAsrStatusDto? status;
  final VoidCallback? onPress;

  @override
  Widget build(BuildContext context) {
    final subtitle = tinyAsrRowSubtitle(status);
    return Pressable(
      label: '$tinyAsrEngineName，$subtitle',
      radius: AppRadius.lg,
      ringInside: true,
      bounce: false,
      onPress: onPress,
      builder: (context, state) {
        final palette = AppPalette.of(context);
        final density = AppDensity.of(context);
        final off = state == PressState.disabled;
        return ColoredBox(
          color: switch (state) {
            PressState.hovered => palette.hover,
            PressState.pressed => palette.control,
            _ => const Color(0x00000000),
          },
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: density.isTouch ? 72 : 60),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpace.s16,
                vertical: AppSpace.s12,
              ),
              child: Row(
                spacing: AppSpace.s12,
                children: [
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          tinyAsrEngineName,
                          style: density.labelStyle.copyWith(
                            color: off ? palette.unselected : palette.ink,
                          ),
                        ),
                        Text(
                          subtitle,
                          style: AppType.caption
                              .merge(AppType.tabular)
                              .copyWith(color: palette.mutedControl),
                        ),
                      ],
                    ),
                  ),
                  Icon(
                    AppIcons.chevronRight,
                    size: AppIconSize.small,
                    color: palette.mutedControl,
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class SpeechProgressBar extends StatelessWidget {
  const SpeechProgressBar({super.key, required this.fraction});
  final double fraction;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return SizedBox(
      height: 4,
      child: CustomPaint(
        painter: _SpeechProgressPainter(palette, fraction.clamp(0.0, 1.0)),
        size: Size.infinite,
      ),
    );
  }
}

class _SpeechProgressPainter extends CustomPainter {
  const _SpeechProgressPainter(this.palette, this.fraction);
  final AppPalette palette;
  final double fraction;

  @override
  void paint(Canvas canvas, Size size) {
    final track = Offset.zero & size;
    canvas.clipRRect(
      RRect.fromRectAndRadius(track, Radius.circular(size.height / 2)),
    );
    paintBar(
      canvas,
      track,
      Rect.fromLTWH(0, 0, size.width * fraction, size.height),
      palette.track,
    );
  }

  @override
  bool shouldRepaint(_SpeechProgressPainter old) =>
      palette != old.palette || fraction != old.fraction;
}

/// Reusable dialog choosing between system recognizers and offline engines
/// (no platform checks).
Future<String?> showVoiceEngineChooser(
  BuildContext context, {
  required String selectedId,
  required List<VoiceEngineOption> systemEngines,
  required SpeechModelView model,
  TinyAsrStatusDto? tinyAsr,
  bool isDownloadingTinyAsr = false,
  bool showSenseVoice = true,
  bool? showTinyAsr,
  String senseVoiceId = senseVoiceEngineId,
  String tinyAsrId = tinyAsrEngineId,
}) => showAppDialog<String>(
  context,
  builder: (context) => VoiceEngineChooser(
    selectedId: selectedId,
    systemEngines: systemEngines,
    model: model,
    tinyAsr: tinyAsr,
    isDownloadingTinyAsr: isDownloadingTinyAsr,
    showSenseVoice: showSenseVoice,
    showTinyAsr: showTinyAsr ?? showSenseVoice,
    senseVoiceId: senseVoiceId,
    tinyAsrId: tinyAsrId,
    onSelect: (id) => Navigator.pop(context, id),
    onCancel: () => Navigator.pop(context),
  ),
);

/// Content of the voice engine chooser dialog, grouped into `系统` and `离线`.
class VoiceEngineChooser extends StatelessWidget {
  const VoiceEngineChooser({
    super.key,
    required this.selectedId,
    required this.systemEngines,
    required this.model,
    this.tinyAsr,
    this.isDownloadingTinyAsr = false,
    this.showSenseVoice = true,
    this.showTinyAsr = true,
    this.senseVoiceId = senseVoiceEngineId,
    this.tinyAsrId = tinyAsrEngineId,
    required this.onSelect,
    required this.onCancel,
  });

  final String selectedId;
  final List<VoiceEngineOption> systemEngines;
  final SpeechModelView model;
  final TinyAsrStatusDto? tinyAsr;
  final bool isDownloadingTinyAsr;
  final bool showSenseVoice;
  final bool showTinyAsr;
  final String senseVoiceId;
  final String tinyAsrId;
  final ValueChanged<String> onSelect;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final labelStyle = AppType.caption.copyWith(color: palette.mutedControl);
    final size = model.displaySize;
    final sizeText = size != null && size > BigInt.zero
        ? formatSpeechModelSize(size)
        : null;
    final senseVoiceSubtitle = switch (model.phase) {
      SpeechModelPhase.downloading => '正在下载',
      SpeechModelPhase.ready || SpeechModelPhase.update => '已下载',
      SpeechModelPhase.none =>
        sizeText != null ? '需要下载 $sizeText' : '需要下载',
    };
    final tinyAsrSubtitle =
        isDownloadingTinyAsr || tinyAsr?.downloading != null
        ? '正在下载'
        : tinyAsrRowSubtitle(tinyAsr);
    final hasSystem = systemEngines.isNotEmpty;
    final hasOffline = showSenseVoice || showTinyAsr;

    return DialogPane(
      title: AppStrings.voiceChooseEngine,
      actions: [AppButton(AppStrings.cancel, onPress: onCancel)],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (hasSystem) ...[
            Padding(
              padding: const EdgeInsets.only(bottom: AppSpace.s8),
              child: Text('系统', style: labelStyle),
            ),
            for (final engine in systemEngines)
              Padding(
                padding: const EdgeInsets.only(bottom: AppSpace.s8),
                child: _VoiceEngineChoiceCard(
                  key: ValueKey('voice-engine-option-${engine.id}'),
                  label: engine.label,
                  selected: engine.id == selectedId,
                  onPress: () => onSelect(engine.id),
                ),
              ),
          ],
          if (hasOffline) ...[
            if (hasSystem)
              Padding(
                padding: const EdgeInsets.only(
                  top: AppSpace.s4,
                  bottom: AppSpace.s8,
                ),
                child: Text('离线', style: labelStyle),
              ),
            if (showSenseVoice)
              Padding(
                padding: EdgeInsets.only(
                  bottom: showTinyAsr ? AppSpace.s8 : 0,
                ),
                child: _VoiceEngineChoiceCard(
                  key: const ValueKey('voice-engine-option-sensevoice'),
                  label: senseVoiceEngineName,
                  subtitle: senseVoiceSubtitle,
                  selected: selectedId == senseVoiceId,
                  onPress: () => onSelect(senseVoiceId),
                ),
              ),
            if (showTinyAsr)
              _VoiceEngineChoiceCard(
                key: const ValueKey('voice-engine-option-tinyasr'),
                label: tinyAsrEngineName,
                subtitle: tinyAsrSubtitle,
                selected: selectedId == tinyAsrId,
                onPress: () => onSelect(tinyAsrId),
              ),
          ],
        ],
      ),
    );
  }
}

class _VoiceEngineChoiceCard extends StatelessWidget {
  const _VoiceEngineChoiceCard({
    super.key,
    required this.label,
    this.subtitle,
    required this.selected,
    required this.onPress,
  });

  final String label;
  final String? subtitle;
  final bool selected;
  final VoidCallback onPress;

  @override
  Widget build(BuildContext context) => Pressable(
    label: [label, ?subtitle].join('，'),
    selected: selected,
    radius: AppRadius.md,
    bounce: false,
    onPress: onPress,
    builder: (context, state) {
      final palette = AppPalette.of(context);
      final density = AppDensity.of(context);
      return Container(
        constraints: const BoxConstraints(minHeight: 56),
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpace.s12,
          vertical: AppSpace.s8,
        ),
        decoration: AppDecoration(
          color: selected
              ? palette.accentSoft
              : switch (state) {
                  PressState.hovered => palette.hover,
                  PressState.pressed => palette.control,
                  _ => null,
                },
          border: selected ? palette.accentUi : palette.line,
          radius: AppRadius.md,
        ),
        child: Row(
          spacing: AppSpace.s12,
          children: [
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    label,
                    style: selected
                        ? density.labelStyle.copyWith(fontWeight: FontWeight.w500)
                        : density.labelStyle,
                  ),
                  if (subtitle case final text?)
                    Text(
                      text,
                      style: AppType.caption.copyWith(
                        color: palette.mutedControl,
                      ),
                    ),
                ],
              ),
            ),
            if (selected)
              Icon(
                AppIcons.check,
                size: AppIconSize.normal,
                color: palette.accentUi,
              ),
          ],
        ),
      );
    },
  );
}
