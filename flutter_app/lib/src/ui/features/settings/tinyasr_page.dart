import 'dart:async' show unawaited;

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../../rust/api/core.dart' show TinyAsrLanguageDto;
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../shell_frame.dart' show openSubPage;
import '../search/search_reveal.dart' show SearchMark;
import 'speech_model_widgets.dart';

/// Opens the TinyASR language management sub-page.
Future<void> openTinyAsrPage(
  BuildContext context,
  AppController controller, {
  bool selectWhenReady = false,
}) {
  if (selectWhenReady) {
    controller.requestSelectTinyAsrWhenReady(select: true);
  }
  return openSubPage(
    context,
    controller,
    (_) => TinyAsrPage(
      controller: controller,
      selectWhenReady: selectWhenReady,
    ),
    listenable: const AlwaysStoppedAnimation(null),
  );
}

/// Plain language switch list for TinyASR (no search field, no section headings).
class TinyAsrPage extends StatefulWidget {
  const TinyAsrPage({
    super.key,
    required this.controller,
    this.selectWhenReady = false,
  });

  final AppController controller;
  final bool selectWhenReady;

  @override
  State<TinyAsrPage> createState() => _TinyAsrPageState();
}

class _TinyAsrPageState extends State<TinyAsrPage> {
  @override
  void initState() {
    super.initState();
    if (widget.controller.tinyAsr == null) {
      unawaited(widget.controller.loadTinyAsrStatus());
    }
  }

  @override
  void dispose() {
    if (widget.selectWhenReady &&
        !widget.controller.isDownloadingTinyAsr &&
        !widget.controller.isTinyAsrReady) {
      widget.controller.requestSelectTinyAsrWhenReady(select: false);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) {
      final c = widget.controller;
      final status = c.tinyAsr;
      final languages = status?.languages ?? const <TinyAsrLanguageDto>[];
      final downloadingId = c.tinyAsrDownloadingLanguage;
      // The core does one thing at a time: a change made now would wait for
      // the whole download.
      final busy = c.tinyAsrMutating || c.isAnySpeechModelDownloading;

      return PageScaffold(
        title: tinyAsrEngineName,
        onBack: () => Navigator.pop(context),
        form: true,
        gap: AppSpace.s24,
        children: [
          SearchMark(
            label: AppStrings.voiceRecognitionLanguage,
            radius: AppRadius.lg,
            child: status == null
                ? const AppCard(children: [Skeleton(lines: 5)])
                : SettingGroup(
                    children: [
                      for (final lang in languages)
                        if (downloadingId == lang.id)
                          ListenableBuilder(
                            listenable: c.progressListenable,
                            builder: (context, _) => _TinyAsrLanguageRow(
                              language: lang,
                              traditional: status.traditional,
                              downloading: true,
                              doneBytes: c.tinyAsrDownloadDoneBytes,
                              totalBytes: c.tinyAsrDownloadTotalBytes,
                              showDelete: false,
                              switchEnabled: true,
                              actionsEnabled: !busy,
                              onToggle: (next) =>
                                  c.setTinyAsrLanguage(lang.id, next),
                              onTraditionalChanged: (value) =>
                                  c.setTinyAsrTraditional(value),
                              onDelete: () => c.deleteTinyAsrPack(lang.pack),
                            ),
                          )
                        else
                          _TinyAsrLanguageRow(
                            language: lang,
                            traditional: status.traditional,
                            downloading: false,
                            doneBytes: BigInt.zero,
                            totalBytes: BigInt.zero,
                            showDelete:
                                lang.installed &&
                                !languages.any(
                                  (other) =>
                                      other.pack == lang.pack && other.enabled,
                                ),
                            switchEnabled: !busy,
                            actionsEnabled: !busy,
                            onToggle: (next) =>
                                c.setTinyAsrLanguage(lang.id, next),
                            onTraditionalChanged: (value) =>
                                c.setTinyAsrTraditional(value),
                            onDelete: () => c.deleteTinyAsrPack(lang.pack),
                          ),
                    ],
                  ),
          ),
          if (c.tinyAsrError case final error?)
            NoticeBanner(tone: Tone.error, title: error),
        ],
      );
    },
  );
}

class _TinyAsrLanguageRow extends StatelessWidget {
  const _TinyAsrLanguageRow({
    required this.language,
    required this.traditional,
    required this.downloading,
    required this.doneBytes,
    required this.totalBytes,
    required this.showDelete,
    required this.switchEnabled,
    required this.actionsEnabled,
    required this.onToggle,
    required this.onTraditionalChanged,
    required this.onDelete,
  });

  final TinyAsrLanguageDto language;
  final bool traditional;
  final bool downloading;
  final BigInt doneBytes;
  final BigInt totalBytes;
  final bool showDelete;
  final bool switchEnabled;
  final bool actionsEnabled;
  final ValueChanged<bool> onToggle;
  final ValueChanged<bool> onTraditionalChanged;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);
    final subStyle = AppType.caption
        .merge(AppType.tabular)
        .copyWith(color: palette.mutedControl);
    final effectiveTotal =
        totalBytes > BigInt.zero ? totalBytes : (language.size ?? BigInt.zero);
    final fraction = effectiveTotal > BigInt.zero
        ? (doneBytes.toDouble() / effectiveTotal.toDouble()).clamp(0.0, 1.0)
        : 0.0;
    final showChineseVariant = language.id == 'zh' && language.enabled;
    final hasExtraBlock = downloading || showChineseVariant;

    return ConstrainedBox(
      constraints: BoxConstraints(minHeight: density.isTouch ? 60 : 52),
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: AppSpace.s16,
          vertical: hasExtraBlock ? AppSpace.s12 : AppSpace.s8,
        ),
        child: Row(
          spacing: AppSpace.s12,
          children: [
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(language.name, style: density.labelStyle),
                  if (downloading) ...[
                    Text(
                      effectiveTotal > BigInt.zero
                          ? formatSpeechModelProgress(doneBytes, effectiveTotal)
                          : '正在下载',
                      style: subStyle,
                    ),
                    const SizedBox(height: AppSpace.s8),
                    SpeechProgressBar(fraction: fraction),
                  ] else if (!language.installed &&
                      language.size != null &&
                      language.size! > BigInt.zero)
                    Text(
                      formatSpeechModelSize(language.size!),
                      style: subStyle,
                    ),
                  if (showChineseVariant) ...[
                    const SizedBox(height: AppSpace.s8),
                    Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: Segmented<bool>(
                        key: const ValueKey('tinyasr-zh-variant'),
                        label: '中文简繁',
                        options: const {false: '简体', true: '繁体'},
                        value: traditional,
                        onChanged: actionsEnabled ? onTraditionalChanged : null,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            Row(
              mainAxisSize: MainAxisSize.min,
              spacing: AppSpace.s4,
              children: [
                if (showDelete)
                  AppIconButton(
                    AppIcons.trash,
                    key: ValueKey('tinyasr-delete-${language.id}'),
                    label: '删除',
                    color: palette.mutedControl,
                    onPress: actionsEnabled ? onDelete : null,
                  ),
                AppSwitch(
                  key: ValueKey('tinyasr-switch-${language.id}'),
                  label: language.name,
                  value: language.enabled || downloading,
                  onChanged: switchEnabled ? onToggle : null,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
