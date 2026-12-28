import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import 'speech_model_widgets.dart';

export 'speech_model_widgets.dart'
    show
        SpeechModelPhase,
        SpeechModelRow,
        SpeechModelView,
        VoiceEngineChooser,
        VoiceEngineOption,
        formatSpeechModelProgress,
        formatSpeechModelSize,
        senseVoiceEngineId,
        senseVoiceEngineName,
        showSenseVoiceDownloadDialog,
        showVoiceEngineChooser;

/// How far the voice input is, as shown on this page and in the list of the
/// settings.
(String, Tone) voiceState(Map<String, dynamic>? status) => status == null
    ? (AppStrings.checking, Tone.neutral)
    : status['enabled'] == false
    ? ('已关闭', Tone.neutral)
    : status['ready'] == true
    ? (AppStrings.ready, Tone.success)
    : (AppStrings.needsSetup, Tone.warning);

/// 语音输入. It has its own busy state: the rest of the settings does not
/// wait for the system.
class VoiceSection extends StatelessWidget {
  const VoiceSection({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) => controller.isIos
      ? const SettingGroup(
          title: AppStrings.voiceInput,
          children: [
            SettingTile(
              icon: AppIcons.microphone,
              label: '请点击系统键盘底部的听写按钮使用语音输入',
              description: 'iOS 第三方输入法暂不支持直接调用系统听写',
            ),
          ],
        )
      : _android(context);

  SpeechModelView _modelView(
    Map<String, dynamic>? status, {
    required bool senseVoiceSupported,
  }) {
    final c = controller;
    final dto = c.speechModel;
    final installedFallback = status?['senseVoiceInstalled'] == true;
    final SpeechModelPhase rawPhase;
    if (c.isDownloadingSpeechModel) {
      rawPhase = SpeechModelPhase.downloading;
    } else if (dto != null) {
      rawPhase = switch (dto.kind) {
        'downloading' => SpeechModelPhase.downloading,
        'update' => SpeechModelPhase.update,
        'ready' => SpeechModelPhase.ready,
        _ => installedFallback ? SpeechModelPhase.ready : SpeechModelPhase.none,
      };
    } else if (installedFallback) {
      rawPhase = SpeechModelPhase.ready;
    } else {
      rawPhase = SpeechModelPhase.none;
    }
    final phase = !senseVoiceSupported && rawPhase == SpeechModelPhase.update
        ? SpeechModelPhase.ready
        : rawPhase;
    return SpeechModelView(
      phase: phase,
      doneBytes: c.speechModelDoneBytes,
      totalBytes: c.speechModelTotalBytes,
      installedSize: dto?.installedSize ?? (phase == SpeechModelPhase.ready ? dto?.size : null),
      availableSize: dto?.availableSize ?? (phase == SpeechModelPhase.update ? dto?.size : null),
      version: dto?.version ?? dto?.installedVersion,
    );
  }

  Widget _android(BuildContext context) {
    final c = controller;
    final status = c.voiceInput;
    final busy = c.voiceInputBusy;
    bool flag(String name) => status?[name] == true;
    final enabled = status?['enabled'] != false;
    final senseVoiceSupported = status?['senseVoiceSupported'] != false;
    final model = _modelView(status, senseVoiceSupported: senseVoiceSupported);
    final usesSenseVoice =
        flag('usesSenseVoice') ||
        status?['preferredEngineComponent'] == senseVoiceEngineId;
    final senseVoiceInstalled = model.isInstalled || flag('senseVoiceInstalled');
    final rawEngines = status?['engines'] as List? ?? const [];
    final hasSystemEngine =
        rawEngines.isNotEmpty || (!usesSenseVoice && flag('recognitionAvailable'));
    final selected = flag('engineSelected');
    final invalid =
        (!usesSenseVoice && flag('selectionInvalid')) ||
        (usesSenseVoice && !senseVoiceSupported);
    final hasSettings = !usesSenseVoice && flag('hasModelSettings');
    final granted = flag('permissionGranted');
    final denied = flag('permissionPermanentlyDenied');
    final name = status?['selectedEngineName'] as String?;

    final engine = status == null
        ? AppStrings.checking
        : usesSenseVoice && !senseVoiceSupported
        ? '已失效'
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
        hasSystemEngine || senseVoiceSupported || usesSenseVoice;
    final pick = busy || status == null || !enabled || !canChooseEngine
        ? null
        : () => _chooseEngine(
            context,
            status,
            model,
            senseVoiceSupported: senseVoiceSupported,
          );
    final (state, tone) = voiceState(status);
    final isDownloading = model.phase == SpeechModelPhase.downloading;
    final showOfflineModelSection =
        senseVoiceSupported || model.isInstalled || isDownloading;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s24,
      children: [
        PageSection(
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
              if (usesSenseVoice && senseVoiceSupported && !senseVoiceInstalled)
                NoticeBanner(
                  tone: Tone.warning,
                  title: 'SenseVoice 离线模型尚未下载。',
                  actions: [
                    if (!isDownloading)
                      AppButton(
                        '下载模型',
                        rank: ButtonRank.primary,
                        onPress: c.speechModelBusy
                            ? null
                            : () => _askAndDownload(
                                context,
                                model,
                                selectWhenDone: true,
                              ),
                      ),
                  ],
                )
              else if (!usesSenseVoice && !hasSystemEngine)
                senseVoiceSupported
                    ? NoticeBanner(
                        tone: Tone.warning,
                        title: senseVoiceInstalled
                            ? '未检测到系统语音引擎，可切换为离线模型 SenseVoice。'
                            : '未检测到系统语音引擎，可下载离线模型 SenseVoice 使用。',
                        actions: [
                          if (senseVoiceInstalled)
                            AppButton(
                              '使用 SenseVoice',
                              rank: ButtonRank.primary,
                              onPress: busy
                                  ? null
                                  : () => c.setVoiceEngine(senseVoiceEngineId),
                            )
                          else if (!isDownloading)
                            AppButton(
                              '下载 SenseVoice',
                              rank: ButtonRank.primary,
                              onPress: c.speechModelBusy
                                  ? null
                                  : () => _askAndDownload(
                                      context,
                                      model,
                                      selectWhenDone: true,
                                    ),
                            ),
                        ],
                      )
                    : const NoticeBanner(
                        tone: Tone.warning,
                        title: AppStrings.voiceEngineNotInstalled,
                      )
              else if (invalid || (!usesSenseVoice && !selected))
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
                    onPress: busy || !enabled ? null : c.requestVoicePermission,
                  ),
                if (!usesSenseVoice && hasSystemEngine)
                  SettingTile.action(
                    label: AppStrings.voiceChooseModel,
                    description: selected && !hasSettings
                        ? AppStrings.voiceModelSettingsUnavailable
                        : null,
                    endIcon: AppIcons.externalLink,
                    onPress:
                        busy || !enabled || !selected || invalid || !hasSettings
                        ? null
                        : c.openVoiceModelSettings,
                  ),
              ],
            ),
          ],
        ),
        if (showOfflineModelSection)
          PageSection(
            title: '离线模型',
            children: [
              SettingGroup(
                children: [
                  SpeechModelRow(
                    model: model,
                    busy: c.speechModelBusy,
                    onDownload: senseVoiceSupported
                        ? () => _askAndDownload(
                            context,
                            model,
                            selectWhenDone: !hasSystemEngine,
                          )
                        : null,
                    onCancel: c.cancelSpeechModelDownload,
                    onUpdate: senseVoiceSupported
                        ? () => c.downloadSpeechModel()
                        : null,
                    onDelete: c.deleteSpeechModel,
                  ),
                ],
              ),
              if (c.speechModelError case final error?)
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
  }) async {
    final current = status['preferredEngineComponent'] as String? ?? '';
    final systemEngines = <VoiceEngineOption>[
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
      showSenseVoice: senseVoiceSupported,
    );
    if (picked == null || !context.mounted) return;
    if (picked == senseVoiceEngineId) {
      if (model.phase == SpeechModelPhase.none) {
        await _askAndDownload(context, model, selectWhenDone: true);
      } else if (model.phase == SpeechModelPhase.downloading) {
        await controller.downloadSpeechModel(selectWhenDone: true);
      } else {
        await controller.setVoiceEngine(senseVoiceEngineId);
      }
      return;
    }
    await controller.setVoiceEngine(picked.isEmpty ? null : picked);
  }
}
