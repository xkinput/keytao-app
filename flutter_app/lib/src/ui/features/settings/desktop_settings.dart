import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../skin/skin_page.dart' show SkinTab, openSkin;
import 'desktop_ime_card.dart';
import 'key_recorder.dart';
import 'switch_keys.dart';

class DesktopSettings extends StatelessWidget {
  const DesktopSettings({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) => _groups([
    DesktopImeCard(controller: controller),
    PageColumns(
      flex: const [7, 5],
      children: [
        _keys(context),
        _groups([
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

  Widget _keys(BuildContext context) {
    final c = controller;
    final isMacOs = c.info.platform == BridgePlatform.macOs;
    final isLinux = c.info.platform == BridgePlatform.linux;
    final showAiShortcuts = c.isWindows || c.isLinux;
    final editable = !c.busyOutsideDeployment;
    final englishKeys = c.desktopSchemaEnglishSwitchKeys;
    final menuKeys = c.desktopSchemaSwitcherHotkeys;
    Map<String, String> conflictsFor(String excludeOwner) =>
        buildShortcutConflicts(
          englishSwitchKey: c.desktopEnglishSwitchKey,
          schemaEnglishSwitchKeys: englishKeys,
          switcherHotkey: c.desktopSwitcherHotkey,
          schemaSwitcherHotkeys: menuKeys,
          includeAiShortcuts: showAiShortcuts,
          aiAssistantHotkey: c.desktopAiAssistantHotkey,
          aiLiveTranslateHotkey: c.desktopAiLiveTranslateHotkey,
          aiLivePolishHotkey: c.desktopAiLivePolishHotkey,
          excludeOwner: excludeOwner,
        );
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
            onRecord: (current) => showEnglishSwitchKeyDialog(
              context,
              currentKey: current,
              isMacOs: isMacOs,
              schemaKeys: englishKeys,
              takenKeys: conflictsFor(AppStrings.englishSwitchKey),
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
            onRecord: (current) => showSwitcherHotkeyDialog(
              context,
              currentKey: current,
              isMacOs: isMacOs,
              schemaKeys: menuKeys,
              takenKeys: conflictsFor(AppStrings.switcherHotkey),
            ),
          ),
          if (showAiShortcuts) ...[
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
                value: value,
                presets: aiShortcutPresets(action, isLinux: isLinux),
                nameOf: aiShortcutLabel,
                recordKey: recordKey,
                onChanged: editable
                    ? (next) => c.saveDesktopAiShortcut(action, next)
                    : null,
                onRecord: (current) => showAiShortcutDialog(
                  context,
                  title: '录制$label快捷键',
                  currentKey: current,
                  defaultKey: aiShortcutDefault(action, isLinux: isLinux),
                  takenKeys: conflictsFor(label),
                ),
              ),
          ],
        ],
        SettingTile.action(
          label: '候选设置',
          value: '皮肤与键盘',
          onPress: () => openSkin(c, SkinTab.candidate),
        ),
      ],
    );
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
    required this.value,
    required this.presets,
    required this.nameOf,
    required this.recordKey,
    required this.onChanged,
    required this.onRecord,
  });
  final String label;
  final String? byScheme;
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

    return SettingTile(
      label: label,
      description: byScheme == null ? null : '方案默认：$byScheme',
      enabled: save != null,
      control: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: AppSpace.s8,
        children: [
          Flexible(
            child: SizedBox(
              width: 144,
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
