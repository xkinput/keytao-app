import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../search/search_reveal.dart' show SearchMark;
import 'speech_model_widgets.dart';
import 'tinyasr_page.dart';

export 'speech_model_widgets.dart'
    show
        SpeechModelPhase,
        SpeechModelRow,
        SpeechModelView,
        TinyAsrModelRow,
        VoiceEngineChooser,
        VoiceEngineOption,
        formatSpeechModelProgress,
        formatSpeechModelSize,
        senseVoiceDesktopEngine,
        senseVoiceEngineId,
        senseVoiceEngineName,
        showSenseVoiceDownloadDialog,
        showVoiceEngineChooser,
        speechModelViewFromStatus,
        systemDesktopEngine,
        tinyAsrDesktopEngine,
        tinyAsrEngineId,
        tinyAsrEngineName,
        tinyAsrLanguageListName,
        tinyAsrRowSubtitle,
        tinyAsrSelectionSummary;
export 'tinyasr_page.dart' show TinyAsrPage, openTinyAsrPage;

/// How far the voice input is, as shown on this page and in the list of the
/// settings.
(String, Tone) voiceState(Map<String, dynamic>? status, {bool? ready}) =>
    status == null
    ? (AppStrings.checking, Tone.neutral)
    : status['enabled'] == false
    ? ('已关闭', Tone.neutral)
    : (ready ?? status['ready'] == true)
    ? (AppStrings.ready, Tone.success)
    : (AppStrings.needsSetup, Tone.warning);

(String, Tone) controllerVoiceState(AppController controller) => voiceState(
  controller.voiceInput,
  ready: controller.isIos
      ? controller.iosVoiceReady
      : controller.isTinyAsrSelected &&
            controller.tinyAsr != null &&
            !controller.isTinyAsrReady
      ? false
      : null,
);

/// 语音输入. It has its own busy state: the rest of the settings does not
/// wait for the system.
class VoiceSection extends StatelessWidget {
  const VoiceSection({super.key, required this.controller});
  final AppController controller;

  SpeechModelView _modelView(
    Map<String, dynamic>? status, {
    required bool senseVoiceSupported,
  }) {
    final c = controller;
    final view = speechModelViewFromStatus(
      isDownloading: c.isDownloadingSpeechModel,
      doneBytes: c.speechModelDoneBytes,
      totalBytes: c.speechModelTotalBytes,
      dto: c.speechModel,
      installedFallback: c.isIos
          ? c.speechModel?.installed == true
          : status?['senseVoiceInstalled'] == true,
    );
    if (!senseVoiceSupported && view.phase == SpeechModelPhase.update) {
      return SpeechModelView(
        phase: SpeechModelPhase.ready,
        doneBytes: view.doneBytes,
        totalBytes: view.totalBytes,
        installedSize: view.installedSize ?? c.speechModel?.size,
        availableSize: view.availableSize,
        version: view.version,
      );
    }
    return view;
  }

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final isIos = c.isIos;
    final status = c.voiceInput;
    final busy = c.voiceInputBusy;
    bool flag(String name) => status?[name] == true;
    final enabled = status?['enabled'] != false;
    final senseVoiceSupported =
        isIos || status?['senseVoiceSupported'] != false;
    final tinyAsrSupported =
        isIos ||
        (status?['tinyAsrSupported'] ?? status?['senseVoiceSupported']) !=
            false;
    final model = _modelView(status, senseVoiceSupported: senseVoiceSupported);
    final usesTinyAsr = isIos
        ? c.iosVoiceEngine == tinyAsrDesktopEngine
        : flag('usesTinyAsr') ||
              status?['preferredEngineComponent'] == tinyAsrEngineId ||
              status?['selectedEngineComponent'] == tinyAsrEngineId;
    final usesSenseVoice = isIos
        ? !usesTinyAsr
        : flag('usesSenseVoice') ||
              status?['preferredEngineComponent'] == senseVoiceEngineId ||
              status?['selectedEngineComponent'] == senseVoiceEngineId;
    final usesOffline = usesSenseVoice || usesTinyAsr;
    final senseVoiceInstalled =
        model.isInstalled ||
        (isIos ? c.speechModel?.installed == true : flag('senseVoiceInstalled'));
    final tinyAsrReady = c.tinyAsr != null
        ? c.isTinyAsrReady
        : (!isIos && flag('tinyAsrInstalled'));
    final tinyAsrInstalled = c.isTinyAsrInstalled || tinyAsrReady;
    final tinyAsrSummary = tinyAsrSelectionSummary(c.tinyAsr);
    final rawEngines = status?['engines'] as List? ?? const [];
    final hasSystemEngine =
        !isIos &&
        (rawEngines.isNotEmpty ||
            (!usesOffline && flag('recognitionAvailable')));
    final selected = !isIos && flag('engineSelected');
    final invalid =
        !isIos &&
        ((!usesOffline && flag('selectionInvalid')) ||
            (usesSenseVoice && !senseVoiceSupported) ||
            (usesTinyAsr && !tinyAsrSupported));
    final hasSettings = !isIos && !usesOffline && flag('hasModelSettings');
    final permission = status?['permission'];
    final granted = isIos ? permission == 'granted' : flag('permissionGranted');
    final denied = isIos
        ? permission == 'denied'
        : flag('permissionPermanentlyDenied');
    final hasFullAccess = !isIos || c.iosKeyboardFullAccess == true;
    final name = status?['selectedEngineName'] as String?;

    final engine = status == null
        ? AppStrings.checking
        : (usesSenseVoice && !senseVoiceSupported) ||
              (usesTinyAsr && !tinyAsrSupported)
        ? '已失效'
        : usesTinyAsr
        ? tinyAsrEngineName
        : usesSenseVoice
        ? senseVoiceEngineName
        : invalid
        ? '已失效'
        : !hasSystemEngine
        ? AppStrings.notInstalled
        : !selected
        ? '未选择'
        : name?.isNotEmpty == true
        ? name!
        : flag('usesSystemDefault')
        ? AppStrings.voiceFollowSystem
        : '已选择';

    final canChooseEngine =
        isIos ||
        hasSystemEngine ||
        senseVoiceSupported ||
        tinyAsrSupported ||
        usesOffline;
    final pick = busy || status == null || !enabled || !canChooseEngine
        ? null
        : () => _chooseEngine(
            context,
            status,
            model,
            senseVoiceSupported: senseVoiceSupported,
            tinyAsrSupported: tinyAsrSupported,
          );
    final (state, tone) = controllerVoiceState(c);
    final isDownloadingSenseVoice = model.phase == SpeechModelPhase.downloading;
    final isDownloadingTinyAsr = c.isDownloadingTinyAsr;
    final showSenseVoiceRow =
        senseVoiceSupported || model.isInstalled || isDownloadingSenseVoice;
    final showTinyAsrRow =
        tinyAsrSupported || tinyAsrInstalled || isDownloadingTinyAsr;
    final showOfflineModelSection = showSenseVoiceRow || showTinyAsrRow;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s24,
      children: [
        SearchMark(
          targetId: 'voice-section',
          radius: AppRadius.lg,
          child: PageSection(
            title: AppStrings.voiceInput,
            trailing: [
              StatusDot(state, tone: tone),
              AppIconButton(
                AppIcons.refresh,
                label: AppStrings.recheck,
                busy: busy,
                onPress: busy ? null : c.refreshVoiceInputStatus,
              ),
            ],
            children: [
              if (status != null && enabled)
                if (usesSenseVoice &&
                    senseVoiceSupported &&
                    !senseVoiceInstalled)
                  NoticeBanner(
                    tone: Tone.warning,
                    title: '$senseVoiceEngineName 离线模型尚未下载。',
                    actions: [
                      if (!isDownloadingSenseVoice)
                        AppButton(
                          '下载模型',
                          rank: ButtonRank.primary,
                          onPress: c.speechModelBusy || isDownloadingTinyAsr
                              ? null
                              : () => _askAndDownload(
                                  context,
                                  model,
                                  selectWhenDone: !isIos,
                                ),
                        ),
                    ],
                  )
                else if (usesTinyAsr && tinyAsrSupported && !tinyAsrReady)
                  NoticeBanner(
                    tone: Tone.warning,
                    title: '$tinyAsrEngineName 离线模型尚未下载。',
                    actions: [
                      if (!isDownloadingTinyAsr)
                        AppButton(
                          tinyAsrInstalled ? '选择语言' : '下载模型',
                          rank: ButtonRank.primary,
                          onPress: () => openTinyAsrPage(
                            context,
                            c,
                            selectWhenReady: true,
                          ),
                        ),
                    ],
                  )
                else if (!usesOffline && !hasSystemEngine)
                  (senseVoiceSupported || tinyAsrSupported)
                      ? NoticeBanner(
                          tone: Tone.warning,
                          title: senseVoiceSupported && senseVoiceInstalled
                              ? '未检测到系统语音引擎，可切换为离线模型 $senseVoiceEngineName。'
                              : tinyAsrSupported && tinyAsrReady
                              ? '未检测到系统语音引擎，可切换为离线模型 $tinyAsrEngineName。'
                              : senseVoiceSupported
                              ? '未检测到系统语音引擎，可下载离线模型 $senseVoiceEngineName 使用。'
                              : '未检测到系统语音引擎，可下载离线模型 $tinyAsrEngineName 使用。',
                          actions: [
                            if (senseVoiceSupported && senseVoiceInstalled)
                              AppButton(
                                '使用 $senseVoiceEngineName',
                                rank: ButtonRank.primary,
                                onPress: busy
                                    ? null
                                    : () =>
                                          c.setVoiceEngine(senseVoiceEngineId),
                              )
                            else if (tinyAsrSupported && tinyAsrReady)
                              AppButton(
                                '使用 $tinyAsrEngineName',
                                rank: ButtonRank.primary,
                                onPress: busy
                                    ? null
                                    : () => c.setVoiceEngine(tinyAsrEngineId),
                              )
                            else if (senseVoiceSupported &&
                                !isDownloadingSenseVoice)
                              AppButton(
                                '下载 $senseVoiceEngineName',
                                rank: ButtonRank.primary,
                                onPress: c.speechModelBusy || isDownloadingTinyAsr
                                    ? null
                                    : () => _askAndDownload(
                                        context,
                                        model,
                                        selectWhenDone: true,
                                      ),
                              )
                            else if (tinyAsrSupported && !isDownloadingTinyAsr)
                              AppButton(
                                '下载 $tinyAsrEngineName',
                                rank: ButtonRank.primary,
                                onPress: () => openTinyAsrPage(
                                  context,
                                  c,
                                  selectWhenReady: true,
                                ),
                              ),
                          ],
                        )
                      : const NoticeBanner(
                          tone: Tone.warning,
                          title: AppStrings.voiceEngineNotInstalled,
                        )
                else if (invalid || (!usesOffline && !selected))
                  NoticeBanner(
                    tone: Tone.warning,
                    title: invalid
                        ? AppStrings.voiceEngineSelectionInvalid
                        : AppStrings.voiceEngineNotSelected,
                    actions: [
                      if (pick != null)
                        AppButton(
                          AppStrings.voiceChooseEngine,
                          rank: ButtonRank.primary,
                          onPress: pick,
                        ),
                    ],
                  )
                else if (!granted)
                  NoticeBanner(
                    tone: Tone.warning,
                    title: denied
                        ? AppStrings.voicePermissionDeniedHint
                        : '请先开启录音权限，长按空格键即可进行语音输入。',
                    actions: [
                      AppButton(
                        denied
                            ? AppStrings.voiceOpenPermissionSettings
                            : AppStrings.voiceRequestPermission,
                        rank: ButtonRank.primary,
                        onPress: busy ? null : c.requestVoicePermission,
                      ),
                    ],
                  ),
              SettingGroup(
                children: [
                  SettingTile(
                    key: const ValueKey('mobile-toggle-voiceInputEnabled'),
                    label: AppStrings.voiceInputEnabled,
                    enabled: !busy,
                    control: AppSwitch(
                      label: AppStrings.voiceInputEnabled,
                      value: enabled,
                      onChanged: busy ? null : c.setVoiceInputEnabled,
                    ),
                  ),
                  SettingTile.action(
                    label: AppStrings.voiceEngine,
                    value: engine,
                    onPress: pick,
                  ),
                  if (usesTinyAsr && tinyAsrSupported)
                    SettingTile.action(
                      key: const ValueKey('voice-recognition-language'),
                      label: AppStrings.voiceRecognitionLanguage,
                      description: tinyAsrSummary.description,
                      value: tinyAsrSummary.value,
                      onPress: busy || status == null || !enabled
                          ? null
                          : () => openTinyAsrPage(context, c),
                    ),
                  // The permission can be granted before the banner asks for it.
                  if (status == null || granted)
                    SettingTile(
                      label: AppStrings.voicePermission,
                      enabled: enabled,
                      value: status == null
                          ? AppStrings.checking
                          : AppStrings.voicePermissionGranted,
                    )
                  else
                    SettingTile.action(
                      label: AppStrings.voicePermission,
                      value: AppStrings.voicePermissionMissing,
                      chevron: false,
                      onPress: busy || !enabled
                          ? null
                          : c.requestVoicePermission,
                    ),
                  if (isIos && status != null && !hasFullAccess)
                    SettingTile.action(
                      key: const ValueKey('ios-voice-full-access'),
                      label: '完全访问',
                      value: AppStrings.voicePermissionMissing,
                      endIcon: AppIcons.externalLink,
                      onPress: c.busyOutsideDeployment || !enabled
                          ? null
                          : c.openInputMethodSettings,
                    ),
                  if (!isIos && !usesOffline && hasSystemEngine)
                    SettingTile.action(
                      label: AppStrings.voiceChooseModel,
                      description: selected && !hasSettings
                          ? AppStrings.voiceModelSettingsUnavailable
                          : null,
                      endIcon: AppIcons.externalLink,
                      onPress:
                          busy ||
                              !enabled ||
                              !selected ||
                              invalid ||
                              !hasSettings
                          ? null
                          : c.openVoiceModelSettings,
                    ),
                ],
              ),
            ],
          ),
        ),
        if (showOfflineModelSection)
          PageSection(
            title: '离线模型',
            children: [
              SettingGroup(
                children: [
                  if (showSenseVoiceRow)
                    VisibleListenableBuilder(
                      listenable: c.progressListenable,
                      builder: (context, _) {
                        final liveModel = _modelView(
                          status,
                          senseVoiceSupported: senseVoiceSupported,
                        );
                        return SpeechModelRow(
                          model: liveModel,
                          busy: c.speechModelBusy || isDownloadingTinyAsr,
                          onDownload: senseVoiceSupported
                              ? () => _askAndDownload(
                                  context,
                                  liveModel,
                                  selectWhenDone:
                                      !tinyAsrReady &&
                                      (isIos || !hasSystemEngine),
                                )
                              : null,
                          onCancel: c.cancelSpeechModelDownload,
                          onUpdate: senseVoiceSupported
                              ? () => c.downloadSpeechModel()
                              : null,
                          onDelete: c.deleteSpeechModel,
                        );
                      },
                    ),
                  if (showTinyAsrRow)
                    TinyAsrModelRow(
                      key: const ValueKey('tinyasr-model-row'),
                      status: c.tinyAsr,
                      onPress: () => openTinyAsrPage(context, c),
                    ),
                ],
              ),
              if (c.speechModelError case final error?)
                NoticeBanner(tone: Tone.error, title: error),
              if (c.tinyAsrError case final error?)
                NoticeBanner(tone: Tone.error, title: error),
            ],
          ),
      ],
    );
  }

  Future<void> _askAndDownload(
    BuildContext context,
    SpeechModelView model, {
    bool selectWhenDone = false,
  }) async {
    final confirmed = await showSenseVoiceDownloadDialog(
      context,
      size: model.displaySize,
    );
    if (confirmed && context.mounted) {
      await controller.downloadSpeechModel(selectWhenDone: selectWhenDone);
    }
  }

  Future<void> _chooseEngine(
    BuildContext context,
    Map<String, dynamic> status,
    SpeechModelView model, {
    required bool senseVoiceSupported,
    required bool tinyAsrSupported,
  }) async {
    final isIos = controller.isIos;
    final senseVoiceId = isIos ? senseVoiceDesktopEngine : senseVoiceEngineId;
    final tinyAsrId = isIos ? tinyAsrDesktopEngine : tinyAsrEngineId;
    final current = isIos
        ? controller.iosVoiceEngine
        : status['preferredEngineComponent'] as String? ?? '';
    final systemEngines = isIos
        ? const <VoiceEngineOption>[]
        : <VoiceEngineOption>[
            const VoiceEngineOption(id: '', label: AppStrings.voiceFollowSystem),
            for (final engine in (status['engines'] as List? ?? const []))
              if (engine case {
                'label': final String label,
                'component': final String component,
              })
                VoiceEngineOption(id: component, label: label),
          ];
    final picked = await showVoiceEngineChooser(
      context,
      selectedId: current,
      systemEngines: systemEngines,
      model: model,
      tinyAsr: controller.tinyAsr,
      isDownloadingTinyAsr: controller.isDownloadingTinyAsr,
      showSenseVoice: senseVoiceSupported,
      showTinyAsr: tinyAsrSupported,
      senseVoiceId: senseVoiceId,
      tinyAsrId: tinyAsrId,
    );
    if (picked == null || !context.mounted) return;
    if (picked == senseVoiceId) {
      if (model.phase == SpeechModelPhase.none) {
        await _askAndDownload(context, model, selectWhenDone: true);
      } else if (model.phase == SpeechModelPhase.downloading) {
        await controller.downloadSpeechModel(selectWhenDone: true);
      } else if (isIos) {
        await controller.setIosVoiceEngine(senseVoiceDesktopEngine);
      } else {
        await controller.setVoiceEngine(senseVoiceEngineId);
      }
      return;
    }
    if (picked == tinyAsrId) {
      if (!controller.isTinyAsrReady) {
        await openTinyAsrPage(context, controller, selectWhenReady: true);
      } else if (isIos) {
        await controller.setIosVoiceEngine(tinyAsrDesktopEngine);
      } else {
        await controller.setVoiceEngine(tinyAsrEngineId);
      }
      return;
    }
    if (!isIos) {
      await controller.setVoiceEngine(picked.isEmpty ? null : picked);
    }
  }
}
