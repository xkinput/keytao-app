import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../search/search_reveal.dart' show SearchMark;
import '../skin/skin_page.dart' show SkinTab, openSkin;
import 'desktop_ime_card.dart';
import 'key_recorder.dart';
import 'speech_model_widgets.dart';
import 'switch_keys.dart';
import 'tinyasr_page.dart';
import 'windows_hotkey_probe.dart';

const String windowsHotkeyTakenNote = '被其他程序占用';

class DesktopSettings extends StatefulWidget {
  const DesktopSettings({
    super.key,
    required this.controller,
    this.probeWindowsHotkey = probeWindowsHotkeyTaken,
  });
  final AppController controller;
  final Future<bool> Function(String spec) probeWindowsHotkey;

  @override
  State<DesktopSettings> createState() => _DesktopSettingsState();
}

class _DesktopSettingsState extends State<DesktopSettings> {
  AppController get controller => widget.controller;

  final Map<String, bool> _takenHotkeys = {};
  Map<String, String> _lastProbedSpecs = const {};
  int _probeGeneration = 0;
  bool _recording = false;

  @override
  void initState() {
    super.initState();
    controller.addListener(_onControllerChanged);
    unawaited(_probeWindowsShortcuts(force: true));
  }

  @override
  void didUpdateWidget(covariant DesktopSettings oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onControllerChanged);
      widget.controller.addListener(_onControllerChanged);
      unawaited(_probeWindowsShortcuts(force: true));
    } else if (oldWidget.probeWindowsHotkey != widget.probeWindowsHotkey) {
      unawaited(_probeWindowsShortcuts(force: true));
    }
  }

  @override
  void dispose() {
    controller.removeListener(_onControllerChanged);
    super.dispose();
  }

  void _onControllerChanged() {
    unawaited(_probeWindowsShortcuts(force: false));
  }

  Map<String, String> _currentWindowsShortcuts() {
    final c = controller;
    return {
      'assistant': c.desktopAiAssistantHotkey,
      'live_translate': c.desktopAiLiveTranslateHotkey,
      'live_polish': c.desktopAiLivePolishHotkey,
      if (c.supportsDesktopVoice) 'voice': c.desktopVoiceHotkey,
    };
  }

  Future<void> _probeWindowsShortcuts({required bool force}) async {
    if (_recording) return;
    if (!controller.isWindows) {
      if (_takenHotkeys.isNotEmpty) {
        setState(() {
          _takenHotkeys.clear();
          _lastProbedSpecs = const {};
        });
      }
      return;
    }
    final current = _currentWindowsShortcuts();
    if (!force &&
        current.length == _lastProbedSpecs.length &&
        current.entries.every((e) => _lastProbedSpecs[e.key] == e.value)) {
      return;
    }
    _lastProbedSpecs = current;
    final gen = ++_probeGeneration;
    final next = <String, bool>{};
    for (final entry in current.entries) {
      next[entry.key] = await widget.probeWindowsHotkey(entry.value);
      if (!mounted || gen != _probeGeneration) return;
    }
    if (!mounted || gen != _probeGeneration) return;
    setState(() {
      _takenHotkeys
        ..clear()
        ..addAll(next);
    });
  }

  Future<String?> _recordShortcut(
    Future<String?> Function() openDialog, {
    String? currentValue,
    bool probesOnSave = false,
  }) async {
    _recording = true;
    _probeGeneration++;
    String? recorded;
    try {
      recorded = await openDialog();
      return recorded;
    } finally {
      _recording = false;
      final willSave =
          probesOnSave && recorded != null && recorded != currentValue;
      if (mounted && !willSave) {
        unawaited(_probeWindowsShortcuts(force: true));
      }
    }
  }

  Future<void> _saveAiShortcut(String action, String next) async {
    final saved = await controller.saveDesktopAiShortcut(action, next);
    if (!saved && mounted) {
      await _probeWindowsShortcuts(force: true);
    }
  }

  Future<void> _saveVoiceHotkey(String next) async {
    final saved = await controller.saveDesktopVoiceHotkey(next);
    if (!saved && mounted) {
      await _probeWindowsShortcuts(force: true);
    }
  }

  @override
  Widget build(BuildContext context) => _groups([
    DesktopImeCard(controller: controller),
    PageColumns(
      flex: const [7, 5],
      children: [
        _groups([
          _keys(context),
          if (controller.supportsDesktopVoice) _voice(context),
        ]),
        _groups([
          InputHabitsGroup(controller: controller),
          _app(),
          if (controller.isWindows &&
              controller.deploySteps.isNotEmpty &&
              !controller.showsActiveDeploySteps)
            _deployResult(),
        ]),
      ],
    ),
  ]);

  Widget _groups(List<Widget> children) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: AppSpace.s24,
    children: children,
  );

  Map<String, String> _conflictsFor(String excludeOwner) {
    final c = controller;
    return buildShortcutConflicts(
      englishSwitchKey: c.desktopEnglishSwitchKey,
      schemaEnglishSwitchKeys: c.desktopSchemaEnglishSwitchKeys,
      switcherHotkey: c.desktopSwitcherHotkey,
      schemaSwitcherHotkeys: c.desktopSchemaSwitcherHotkeys,
      includeAiShortcuts: true,
      aiAssistantHotkey: c.desktopAiAssistantHotkey,
      aiLiveTranslateHotkey: c.desktopAiLiveTranslateHotkey,
      aiLivePolishHotkey: c.desktopAiLivePolishHotkey,
      voiceHotkey: c.supportsDesktopVoice ? c.desktopVoiceHotkey : null,
      excludeOwner: excludeOwner,
    );
  }

  Widget _keys(BuildContext context) {
    final c = controller;
    final isMacOs = c.info.platform == BridgePlatform.macOs;
    final isLinux = c.info.platform == BridgePlatform.linux;
    final editable = !c.busyOutsideDeployment;
    final englishKeys = c.desktopSchemaEnglishSwitchKeys;
    final menuKeys = c.desktopSchemaSwitcherHotkeys;
    return SettingGroup(
      title: '输入与快捷键',
      children: [
        if (c.uiSettings != null) ...[
          SegmentedTile<EnglishModeDto>(
            label: AppStrings.englishMode,
            description: c.englishModeHint,
            value: c.englishReady ? c.desktopEnglishMode : EnglishModeDto.ascii,
            options: const {
              EnglishModeDto.ascii: 'ASCII',
              EnglishModeDto.schema: AppStrings.englishSchema,
            },
            onChanged: editable && c.englishReady ? c.saveDesktopEnglish : null,
          ),
          _KeyRow(
            label: AppStrings.englishSwitchKey,
            byScheme: formatSchemaEnglishSwitchKeys(
              englishKeys,
              isMacOs: isMacOs,
            ),
            value: c.desktopEnglishSwitchKey,
            presets: englishSwitchKeyPresets(isMacOs: isMacOs),
            nameOf: (key) => englishSwitchKeyLabel(key, isMacOs: isMacOs),
            recordKey: const ValueKey('english-switch-key-record-button'),
            onChanged: editable ? c.saveDesktopEnglishSwitchKey : null,
            onRecord: (current) => _recordShortcut(
              () => showEnglishSwitchKeyDialog(
                context,
                currentKey: current,
                isMacOs: isMacOs,
                schemaKeys: englishKeys,
                takenKeys: _conflictsFor(AppStrings.englishSwitchKey),
              ),
            ),
          ),
          _KeyRow(
            label: AppStrings.switcherHotkey,
            byScheme: formatSchemaSwitcherHotkeys(menuKeys, isMacOs: isMacOs),
            value: c.desktopSwitcherHotkey,
            presets: {
              ...switcherHotkeyPresets(isMacOs: isMacOs),
              // The line below the name says what the scheme has.
              'schema': '跟随方案',
            },
            nameOf: (key) => switcherHotkeyLabel(key, isMacOs: isMacOs),
            recordKey: const ValueKey('switcher-hotkey-record-button'),
            onChanged: editable ? c.saveDesktopSwitcherHotkey : null,
            onRecord: (current) => _recordShortcut(
              () => showSwitcherHotkeyDialog(
                context,
                currentKey: current,
                isMacOs: isMacOs,
                schemaKeys: menuKeys,
                takenKeys: _conflictsFor(AppStrings.switcherHotkey),
              ),
            ),
          ),
          for (final (action, label, value, recordKey) in [
            (
              'assistant',
              'AI 润色与翻译',
              c.desktopAiAssistantHotkey,
              const ValueKey('ai-assistant-hotkey-record-button'),
            ),
            (
              'live_translate',
              '边输边译',
              c.desktopAiLiveTranslateHotkey,
              const ValueKey('ai-live-translate-hotkey-record-button'),
            ),
            (
              'live_polish',
              '边输边润色',
              c.desktopAiLivePolishHotkey,
              const ValueKey('ai-live-polish-hotkey-record-button'),
            ),
          ])
            _KeyRow(
              label: label,
              byScheme: null,
              warningNote: (_takenHotkeys[action] ?? false)
                  ? windowsHotkeyTakenNote
                  : null,
              value: value,
              presets: aiShortcutPresets(
                action,
                isLinux: isLinux,
                isMacOs: isMacOs,
              ),
              nameOf: (key) => aiShortcutLabel(key, isMacOs: isMacOs),
              recordKey: recordKey,
              onChanged: editable
                  ? (next) => _saveAiShortcut(action, next)
                  : null,
              onRecord: (current) => _recordShortcut(
                () => showAiShortcutDialog(
                  context,
                  title: '录制$label快捷键',
                  currentKey: current,
                  defaultKey: aiShortcutDefault(action, isLinux: isLinux),
                  isMacOs: isMacOs,
                  takenKeys: _conflictsFor(label),
                ),
                currentValue: current,
                probesOnSave: true,
              ),
            ),
        ],
        SettingTile.action(
          label: '候选设置',
          value: '皮肤与键盘',
          onPress: () => openSkin(c, SkinTab.candidate),
        ),
      ],
    );
  }

  Widget _voice(BuildContext context) {
    final c = controller;
    final isMacOs = c.info.platform == BridgePlatform.macOs;
    final editable = !c.busyOutsideDeployment;
    final model = speechModelViewFromStatus(
      isDownloading: c.isDownloadingSpeechModel,
      doneBytes: c.speechModelDoneBytes,
      totalBytes: c.speechModelTotalBytes,
      dto: c.speechModel,
    );
    final engineOptions = isMacOs
        ? const {
            systemDesktopEngine: AppStrings.macosVoiceRecognition,
            senseVoiceDesktopEngine: senseVoiceEngineName,
            tinyAsrDesktopEngine: tinyAsrEngineName,
          }
        : const {
            senseVoiceDesktopEngine: senseVoiceEngineName,
            tinyAsrDesktopEngine: tinyAsrEngineName,
          };
    final selectedEngine = engineOptions.containsKey(c.desktopVoiceEngine)
        ? c.desktopVoiceEngine
        : engineOptions.keys.first;
    final usesTinyAsr = selectedEngine == tinyAsrDesktopEngine;
    final tinyAsrSummary = tinyAsrSelectionSummary(c.tinyAsr);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s12,
      children: [
        SearchMark(
          label: AppStrings.voiceInput,
          targetId: 'voice-card',
          radius: AppRadius.lg,
          child: SettingGroup(
            title: AppStrings.voiceInput,
            children: [
              _KeyRow(
                label: AppStrings.voiceHotkey,
                byScheme: null,
                warningNote: (_takenHotkeys['voice'] ?? false)
                    ? windowsHotkeyTakenNote
                    : null,
                value: c.desktopVoiceHotkey,
                presets: voiceHotkeyPresets(isMacOs: isMacOs),
                nameOf: (key) => aiShortcutLabel(key, isMacOs: isMacOs),
                recordKey: const ValueKey('voice-hotkey-record-button'),
                onChanged: editable ? _saveVoiceHotkey : null,
                onRecord: (current) => _recordShortcut(
                  () => showAiShortcutDialog(
                    context,
                    title: '录制${AppStrings.voiceHotkey}',
                    currentKey: current,
                    defaultKey: voiceHotkeyDefault,
                    isMacOs: isMacOs,
                    takenKeys: _conflictsFor(AppStrings.voiceInput),
                  ),
                  currentValue: current,
                  probesOnSave: true,
                ),
              ),
              SettingTile(
                label: AppStrings.voiceEngine,
                enabled: editable,
                control: SizedBox(
                  width: 180,
                  child: AppSelect<String>(
                    key: const ValueKey('desktop-voice-engine-select'),
                    label: AppStrings.voiceEngine,
                    options: engineOptions,
                    value: selectedEngine,
                    onChanged: editable
                        ? (next) => _chooseVoiceEngine(context, next, model)
                        : null,
                  ),
                ),
              ),
              if (usesTinyAsr)
                SettingTile.action(
                  key: const ValueKey('voice-recognition-language'),
                  label: AppStrings.voiceRecognitionLanguage,
                  description: tinyAsrSummary.description,
                  value: tinyAsrSummary.value,
                  onPress: editable ? () => openTinyAsrPage(context, c) : null,
                ),
              VisibleListenableBuilder(
                listenable: c.progressListenable,
                builder: (context, _) {
                  final liveModel = speechModelViewFromStatus(
                    isDownloading: c.isDownloadingSpeechModel,
                    doneBytes: c.speechModelDoneBytes,
                    totalBytes: c.speechModelTotalBytes,
                    dto: c.speechModel,
                  );
                  return SpeechModelRow(
                    model: liveModel,
                    busy: c.speechModelBusy || c.isDownloadingTinyAsr,
                    onDownload: () => _askAndDownloadSpeechModel(
                      context,
                      liveModel,
                      selectWhenDone: !isMacOs && !c.isTinyAsrReady,
                    ),
                    onCancel: c.cancelSpeechModelDownload,
                    onUpdate: () => c.downloadSpeechModel(),
                    onDelete: c.deleteSpeechModel,
                  );
                },
              ),
              TinyAsrModelRow(
                key: const ValueKey('tinyasr-model-row'),
                status: c.tinyAsr,
                onPress: () => openTinyAsrPage(context, c),
              ),
            ],
          ),
        ),
        if (c.speechModelError case final error?)
          NoticeBanner(tone: Tone.error, title: error),
        if (c.tinyAsrError case final error?)
          NoticeBanner(tone: Tone.error, title: error),
      ],
    );
  }

  Future<void> _askAndDownloadSpeechModel(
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

  Future<void> _chooseVoiceEngine(
    BuildContext context,
    String engine,
    SpeechModelView model,
  ) async {
    if (engine == controller.desktopVoiceEngine) return;
    if (engine == senseVoiceDesktopEngine) {
      if (model.phase == SpeechModelPhase.none) {
        await _askAndDownloadSpeechModel(context, model, selectWhenDone: true);
        return;
      }
      if (model.phase == SpeechModelPhase.downloading) {
        await controller.downloadSpeechModel(selectWhenDone: true);
        return;
      }
    }
    if (engine == tinyAsrDesktopEngine && !controller.isTinyAsrReady) {
      await openTinyAsrPage(context, controller, selectWhenReady: true);
      return;
    }
    await controller.saveDesktopVoiceEngine(engine);
  }

  Widget _app() {
    final c = controller;
    return SettingGroup(
      title: '应用',
      children: [
        ReduceMotionTile(controller: c),
        SettingTile.action(
          label: '外观',
          value: '皮肤与键盘',
          onPress: () => openSkin(c, SkinTab.theme),
        ),
        if (!c.prefersLibjd)
          SettingTile.action(
            label: AppStrings.dictManager,
            endIcon: AppIcons.externalLink,
            onPress: c.canOpenDictionaryManager
                ? c.openDictionaryManager
                : null,
          ),
      ],
    );
  }

  Widget _deployResult() => SettingGroup(
    title: '部署结果',
    children: [for (final step in controller.deploySteps) DeployStepTile(step)],
  );
}

/// One line of the result of a deployment.
class DeployStepTile extends StatelessWidget {
  const DeployStepTile(this.step, {super.key, this.running = false});
  final DeployStep step;
  final bool running;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final (icon, color) = switch (step.state) {
      DeployStepState.ok => (AppIcons.circleCheck, palette.success),
      DeployStepState.failed => (AppIcons.circleX, palette.error),
      DeployStepState.neutral => (AppIcons.refresh, palette.muted),
    };
    return SettingTile(
      label: step.message,
      leading: running
          ? const Spinner(size: AppIconSize.normal)
          : Icon(icon, size: AppIconSize.normal, color: color),
    );
  }
}

/// 记住输入习惯 & 已记住的习惯, shared on PC and phone input settings pages.
class InputHabitsGroup extends StatelessWidget {
  const InputHabitsGroup({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final editable =
        !c.busyOutsideDeployment && (!c.isAndroid || c.storageReady);
    final count = c.inputHabitsCount;
    return SettingGroup(
      title: '输入习惯',
      children: [
        SettingTile(
          label: '记住输入习惯',
          enabled: editable,
          control: AppSwitch(
            label: '记住输入习惯',
            value: c.inputHabitsEnabled,
            onChanged: editable ? c.saveInputHabitsEnabled : null,
          ),
        ),
        SettingTile(
          label: '已记住的习惯',
          value: '$count',
          enabled: editable,
          control: AppButton(
            '清空',
            key: const ValueKey('input-habits-clear-button'),
            rank: ButtonRank.secondary,
            onPress: editable && count > 0
                ? () => _confirmClear(context, c)
                : null,
          ),
        ),
      ],
    );
  }

  Future<void> _confirmClear(BuildContext context, AppController c) async {
    final ok = await confirm(
      context,
      title: '清空已记住的习惯',
      ok: '清空',
      danger: true,
    );
    if (ok) {
      await c.clearInputHabits();
    }
  }
}

/// 减少动画, on a desktop and on the phone page 系统与应用.
class ReduceMotionTile extends StatelessWidget {
  const ReduceMotionTile({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    return SettingTile(
      label: '减少动画',
      control: AppSwitch(
        label: '减少动画',
        value: c.reduceMotion,
        onChanged: c.canSaveReduceMotion ? c.saveReduceMotion : null,
      ),
    );
  }
}

/// A shortcut: a list of common keys, and a button that records another.
class _KeyRow extends StatelessWidget {
  const _KeyRow({
    required this.label,
    required this.byScheme,
    this.warningNote,
    required this.value,
    required this.presets,
    required this.nameOf,
    required this.recordKey,
    required this.onChanged,
    required this.onRecord,
  });
  final String label;
  final String? byScheme;
  final String? warningNote;
  final String value;
  final Map<String, String> presets;
  final String Function(String key) nameOf;
  final Key recordKey;
  final Future<void> Function(String key)? onChanged;
  final Future<String?> Function(String current) onRecord;

  @override
  Widget build(BuildContext context) {
    final save = onChanged;
    void set(String? key) {
      if (key != null && key != value) save?.call(key);
    }

    final note = warningNote ?? (byScheme == null ? null : '方案默认：$byScheme');
    return SettingTile(
      label: label,
      description: note,
      descriptionTone: warningNote == null ? null : Tone.warning,
      enabled: save != null,
      control: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: AppSpace.s8,
        children: [
          Flexible(
            child: SizedBox(
              width: 180,
              child: AppSelect<String>(
                label: label,
                options: {
                  ...presets,
                  if (!presets.containsKey(value)) value: nameOf(value),
                },
                value: value,
                onChanged: save == null ? null : set,
              ),
            ),
          ),
          AppIconButton(
            AppIcons.keyboard,
            key: recordKey,
            label: '自定义$label',
            rank: ButtonRank.secondary,
            onPress: save == null
                ? null
                : () async => set(await onRecord(value)),
          ),
        ],
      ),
    );
  }
}
