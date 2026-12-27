import 'package:forui/forui.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../english_switch_key_picker.dart';
import '../../progress.dart';
import '../../settings.dart' show SettingsCard;
import '../../theme.dart';
import '../../widgets.dart';
import '../about/about_page.dart' show openAbout;

class InputSettingsPage extends StatelessWidget {
  const InputSettingsPage({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) => AppPageBody(
    controller: controller,
    page: AppPage.settings,
    fullWidth: true,
    spacing: 0,
    children: [
      if (controller.isMobile)
        HairlineGridCell(
          child: FButton.raw(
            key: const ValueKey('settings-about'),
            variant: FButtonVariant.ghost,
            onPress: () => openAbout(context, controller),
            child: const Row(
              spacing: 10,
              children: [
                Icon(AppIcons.infoCircle, size: 18),
                Expanded(child: Text('关于 KeyTao')),
                Icon(AppIcons.chevronRight, size: 18),
              ],
            ),
          ),
        ),
      SettingsCard(controller: controller, inputCells: _settingsCells(context)),
    ],
  );

  List<Widget> _settingsCells(BuildContext context) => [
    HairlineGridCell(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 16,
        children: [
          if (controller.isAndroid) AndroidImeCard(controller: controller),
          if (controller.info.platform == BridgePlatform.macOs)
            MacosImeCard(controller: controller),
          if (controller.isWindows) WindowsImeCard(controller: controller),
          if (controller.isLinux) LinuxImeCard(controller: controller),
          if (controller.isIos) IosImeCard(controller: controller),
          if (!controller.isMobile && controller.uiSettings != null)
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 8,
              children: [
                const EyebrowLabel(AppStrings.englishMode),
                BigTextRadioGroup<EnglishModeDto>(
                  label: AppStrings.englishMode,
                  value: controller.englishReady
                      ? controller.desktopEnglishMode
                      : EnglishModeDto.ascii,
                  options: const {
                    EnglishModeDto.ascii: 'ASCII',
                    EnglishModeDto.schema: AppStrings.englishSchema,
                  },
                  semanticLabels: controller.englishModes,
                  disabled: controller.disabledEnglishModes,
                  onChanged: controller.busyOutsideDeployment
                      ? null
                      : controller.saveDesktopEnglish,
                ),
                if (controller.englishModeHint case final hint?)
                  Text(hint, style: context.theme.typography.body.xs),
                _DesktopEnglishSwitchKeyRow(controller: controller),
                _DesktopSwitcherHotkeyRow(controller: controller),
              ],
            ),
          SwitchSetting(
            AppStrings.algorithmEngine,
            hint: switch (controller.inputEngineTransition) {
              true => AppStrings.enablingAlgorithmEngine,
              false => AppStrings.disablingAlgorithmEngine,
              null =>
                controller.info.platform == BridgePlatform.macOs
                    ? AppStrings.macosAlgorithmEngineHint
                    : AppStrings.algorithmEngineHint,
            },
            value: controller.inputEngineEnabled,
            onChanged: controller.busy
                ? null
                : controller.setInputEngineEnabled,
          ),
          if (!controller.isMobile && !controller.prefersLibjd)
            ActionRow(
              children: [
                ActionButton(
                  AppStrings.dictManager,
                  onPress: controller.canOpenDictionaryManager
                      ? controller.openDictionaryManager
                      : null,
                ),
              ],
            ),
          ValueRow('版本', controller.info.appVersion),
        ],
      ),
    ),
    HairlineGridCell(
      child: Section(
        title: '应用设置',
        children: [
          SwitchSetting(
            '减少动画',
            value: controller.reduceMotion,
            onChanged: controller.canSaveReduceMotion
                ? controller.saveReduceMotion
                : null,
          ),
        ],
      ),
    ),
    if (controller.isWindows &&
        controller.deploySteps.isNotEmpty &&
        !showsActiveDeploySteps(controller))
      HairlineGridCell(child: DeploySteps(controller: controller)),
  ];
}

class _DesktopEnglishSwitchKeyRow extends StatelessWidget {
  const _DesktopEnglishSwitchKeyRow({required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final isMacOs = controller.info.platform == BridgePlatform.macOs;
    final current = controller.desktopEnglishSwitchKey;
    final schemaKeys = controller.desktopSchemaEnglishSwitchKeys;
    final schemaSummary = formatSchemaEnglishSwitchKeys(
      schemaKeys,
      isMacOs: isMacOs,
    );
    final presets = englishSwitchKeyPresets(
      isMacOs: isMacOs,
      schemaKeys: schemaKeys,
    );
    final items = <String, String>{
      for (final entry in presets.entries) entry.value: entry.key,
      if (!presets.containsKey(current))
        englishSwitchKeyLabel(current, isMacOs: isMacOs): current,
    };
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 4,
        children: [
          SettingRow(
            AppStrings.englishSwitchKey,
            keepInline: true,
            controlMaxWidth: 268,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 8,
              children: [
                Semantics(
                  label: AppStrings.englishSwitchKey,
                  enabled: !controller.busyOutsideDeployment,
                  child: SizedBox(
                    width: 204,
                    child: FSelect<String>(
                      size: FTextFieldSizeVariant.md,
                      enabled: !controller.busyOutsideDeployment,
                      control: FSelectControl.lifted(
                        value: current,
                        onChange: (value) {
                          if (value != null && value != current) {
                            controller.saveDesktopEnglishSwitchKey(value);
                          }
                        },
                      ),
                      items: items,
                    ),
                  ),
                ),
                FTooltip(
                  tipBuilder: (_, _) => const Text('自定义按键'),
                  child: FButton.icon(
                    key: const ValueKey('english-switch-key-record-button'),
                    variant: FButtonVariant.outline,
                    onPress: controller.busyOutsideDeployment
                        ? null
                        : () async {
                            final selected = await showEnglishSwitchKeyDialog(
                              context,
                              currentKey: current,
                              isMacOs: isMacOs,
                              schemaKeys: schemaKeys,
                            );
                            if (selected != null && selected != current) {
                              await controller.saveDesktopEnglishSwitchKey(
                                selected,
                              );
                            }
                          },
                    child: const Icon(
                      AppIcons.keyboard,
                      size: 16,
                      semanticLabel: '自定义切换中英键',
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (schemaSummary != null)
            Text(
              current == 'schema'
                  ? '当前方案切换键：$schemaSummary'
                  : '已自定义覆盖（方案默认：$schemaSummary）',
              style: context.theme.typography.body.xs.copyWith(
                color: AppPalette.of(context).muted,
              ),
            ),
        ],
      ),
    );
  }
}

class _DesktopSwitcherHotkeyRow extends StatelessWidget {
  const _DesktopSwitcherHotkeyRow({required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final isMacOs = controller.info.platform == BridgePlatform.macOs;
    final current = controller.desktopSwitcherHotkey;
    final schemaKeys = controller.desktopSchemaSwitcherHotkeys;
    final schemaSummary = formatSchemaSwitcherHotkeys(
      schemaKeys,
      isMacOs: isMacOs,
    );
    final presets = switcherHotkeyPresets(
      isMacOs: isMacOs,
      schemaKeys: schemaKeys,
    );
    final items = <String, String>{
      for (final entry in presets.entries) entry.value: entry.key,
      if (!presets.containsKey(current))
        switcherHotkeyLabel(current, isMacOs: isMacOs): current,
    };
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 4,
        children: [
          SettingRow(
            AppStrings.switcherHotkey,
            keepInline: true,
            controlMaxWidth: 268,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 8,
              children: [
                Semantics(
                  label: AppStrings.switcherHotkey,
                  enabled: !controller.busyOutsideDeployment,
                  child: SizedBox(
                    width: 204,
                    child: FSelect<String>(
                      size: FTextFieldSizeVariant.md,
                      enabled: !controller.busyOutsideDeployment,
                      control: FSelectControl.lifted(
                        value: current,
                        onChange: (value) {
                          if (value != null && value != current) {
                            controller.saveDesktopSwitcherHotkey(value);
                          }
                        },
                      ),
                      items: items,
                    ),
                  ),
                ),
                FTooltip(
                  tipBuilder: (_, _) => const Text('自定义按键'),
                  child: FButton.icon(
                    key: const ValueKey('switcher-hotkey-record-button'),
                    variant: FButtonVariant.outline,
                    onPress: controller.busyOutsideDeployment
                        ? null
                        : () async {
                            final selected = await showSwitcherHotkeyDialog(
                              context,
                              currentKey: current,
                              isMacOs: isMacOs,
                              schemaKeys: schemaKeys,
                            );
                            if (selected != null && selected != current) {
                              await controller.saveDesktopSwitcherHotkey(
                                selected,
                              );
                            }
                          },
                    child: const Icon(
                      AppIcons.keyboard,
                      size: 16,
                      semanticLabel: '自定义方案选单快捷键',
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (schemaSummary != null)
            Text(
              current == 'schema'
                  ? '当前方案选单快捷键：$schemaSummary'
                  : current == 'disabled'
                  ? '已禁用选单快捷键（方案默认：$schemaSummary）'
                  : '已自定义覆盖（方案默认：$schemaSummary）',
              style: context.theme.typography.body.xs.copyWith(
                color: AppPalette.of(context).muted,
              ),
            ),
        ],
      ),
    );
  }
}

class WindowsImeCard extends StatelessWidget {
  const WindowsImeCard({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final s = c.windowsIme;
    return Section(
      title: AppStrings.windowsIme,
      icon: AppIcons.keyboard,
      trailing: _StatusBadge(
        c.windowsRegistrationLabel,
        ready: !c.windowsRegistrationBusy && s?.registered == true,
        failed: s?.registrationState == 'failed',
      ),
      children: [
        if (c.windowsRegistrationBusy) const FProgress(),
        if (s == null) const StatusMessage(AppStrings.windowsChecking),
        if (s != null) ...[
          ActionRow(
            children: [
              _StatusBadge(
                AppStrings.windowsPackage(s.packaged),
                ready: s.packaged,
              ),
              _StatusBadge(
                AppStrings.windowsRegistration(c.windowsRegistrationLabel),
                ready: s.registered,
                failed: s.registrationState == 'failed',
              ),
              _StatusBadge(
                AppStrings.windowsDll(s.registeredDll),
                ready: s.registeredDll,
              ),
              _StatusBadge(
                AppStrings.windowsProfile(s.profileEnabled),
                ready: s.profileEnabled,
              ),
            ],
          ),
          if (s.runtimeDir?.isNotEmpty == true)
            ValueRow(AppStrings.runtime, s.runtimeDir!),
          if (s.registeredPath?.isNotEmpty == true)
            ValueRow(AppStrings.registeredPath, s.registeredPath!),
          if (s.profileStatus.isNotEmpty)
            ValueRow(AppStrings.profile, s.profileStatus),
          if (s.message.isNotEmpty) StatusMessage(s.message),
        ],
        ActionRow(
          children: [
            ActionButton(
              AppStrings.refresh,
              icon: AppIcons.refresh,
              onPress: c.windowsRegistrationBusy ? null : c.refreshWindowsIme,
            ),
          ],
        ),
        if (c.windowsImeError case final error?) ErrorMessage(error),
        if (c.imeUiError case final error?) ErrorMessage(error),
      ],
    );
  }
}

class LinuxImeCard extends StatelessWidget {
  const LinuxImeCard({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final s = c.linuxIme;
    return Section(
      title: AppStrings.linuxIme,
      icon: AppIcons.cpu,
      trailing: _StatusBadge(
        s?.running == true ? AppStrings.running : AppStrings.notRunning,
        ready: s?.running == true,
      ),
      children: [
        if (s != null) ...[
          ValueRow(AppStrings.command, s.command),
          ActionRow(
            children: [
              FBadge(
                variant: FBadgeVariant.outline,
                child: Text(
                  s.kdeSession
                      ? AppStrings.kdeSession
                      : AppStrings.nonKdeSession,
                ),
              ),
              if (s.kdeSession)
                _StatusBadge(
                  AppStrings.kdeConfiguration(s.kdeConfigured),
                  ready: s.kdeConfigured,
                ),
              if (s.managedPid != null && s.managedPid != 0)
                FBadge(
                  variant: FBadgeVariant.outline,
                  child: Text(AppStrings.managedPid(s.managedPid!)),
                ),
              if (s.kdeNativeProcesses > 0)
                FBadge(
                  variant: FBadgeVariant.outline,
                  child: Text(AppStrings.kdeProcesses(s.kdeNativeProcesses)),
                ),
              if (s.fallbackProcesses > 0)
                FBadge(
                  variant: FBadgeVariant.outline,
                  child: Text(
                    AppStrings.fallbackProcesses(s.fallbackProcesses),
                  ),
                ),
            ],
          ),
          if (s.message.isNotEmpty) StatusMessage(s.message),
        ],
        if (c.linuxImeError case final error?) ErrorMessage(error),
      ],
    );
  }
}

class IosImeCard extends StatelessWidget {
  const IosImeCard({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) => Section(
    title:
        controller.iosKeyboardEnabled &&
            controller.iosKeyboardFullAccess == true
        ? AppStrings.iosKeyboardReady
        : AppStrings.iosOnboarding,
    icon: AppIcons.keyboard,
    children: [
      if (!controller.iosKeyboardEnabled) ...[
        const Text(AppStrings.iosAddKeyboard),
        const Text(AppStrings.iosChooseKeyboard),
      ] else if (controller.iosKeyboardFullAccess != true) ...[
        const Text(AppStrings.iosEnableFullAccess),
        const Text(AppStrings.iosFullAccessDescription),
        const Text(AppStrings.iosKeyboardStatusRefresh),
      ] else ...[
        const Text(AppStrings.iosGlobe),
      ],
      if (!controller.iosKeyboardEnabled ||
          controller.iosKeyboardFullAccess != true)
        ActionRow(
          children: [
            ActionButton(
              AppStrings.openSystemSettings,
              icon: AppIcons.settings,
              onPress: controller.busyOutsideDeployment
                  ? null
                  : controller.openInputMethodSettings,
            ),
          ],
        ),
    ],
  );
}

class MacosImeCard extends StatelessWidget {
  const MacosImeCard({super.key, required this.controller});
  final AppController controller;
  @override
  Widget build(BuildContext context) => Section(
    title: AppStrings.macosIme,
    icon: AppIcons.keyboard,
    trailing:
        controller.prefersLibjd &&
            !controller.isUsingLibjd &&
            controller.macosIme?.installed == true
        ? null
        : _StatusBadge(
            controller.macosImeBadgeText,
            ready: controller.macosImeBadge == ImeBadgeState.ready,
          ),
    children: [
      if (controller.macosIme?.appPath case final path?)
        ValueRow(AppStrings.systemLocation, path),
      if (controller.macosImeError case final error?) ErrorMessage(error),
    ],
  );
}

class AndroidImeCard extends StatelessWidget {
  const AndroidImeCard({super.key, required this.controller});
  final AppController controller;
  @override
  Widget build(BuildContext context) {
    final c = controller;
    Widget status(String label, bool done) => Row(
      children: [
        Icon(
          done ? AppIcons.circleCheck : AppIcons.circle,
          size: 18,
          color: done ? successColor(context) : null,
        ),
        const SizedBox(width: 8),
        Expanded(child: Text(label)),
      ],
    );
    return Section(
      title: AppStrings.imeSettings,
      icon: AppIcons.keyboard,
      children: [
        ValueRow(AppStrings.directory, c.defaultDir),
        if (c.storage != null && c.storage!['granted'] != true)
          ActionRow(
            children: [
              ActionButton(
                AppStrings.openStoragePermission,
                icon: AppIcons.folderOpen,
                onPress: c.canOpenStorageSettings
                    ? c.openStoragePermissionSettings
                    : null,
              ),
            ],
          ),
        status(AppStrings.enableKeytao, c.ime?['enabled'] == true),
        status(AppStrings.selectKeytao, c.ime?['selected'] == true),
        if (c.imeMessage?.isNotEmpty == true) StatusMessage(c.imeMessage!),
        ActionRow(
          children: [
            ActionButton(
              AppStrings.openSystemSettings,
              icon: AppIcons.settings,
              onPress: c.busyOutsideDeployment ? null : c.openInputMethodSettings,
            ),
            ActionButton(
              AppStrings.chooseKeytao,
              primary: true,
              icon: AppIcons.keyboard,
              onPress: c.busyOutsideDeployment || c.ime?['canShowPicker'] != true
                  ? null
                  : c.showInputMethodPicker,
            ),
            ActionButton(
              AppStrings.recheck,
              icon: AppIcons.refresh,
              onPress: c.busyOutsideDeployment ? null : c.refreshWorkspace,
            ),
          ],
        ),
      ],
    );
  }
}

class _StatusBadge extends StatelessWidget {
  const _StatusBadge(this.label, {required this.ready, this.failed = false});
  final String label;
  final bool ready;
  final bool failed;

  @override
  Widget build(BuildContext context) => FBadge(
    variant: failed ? FBadgeVariant.destructive : FBadgeVariant.outline,
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 6,
          height: 6,
          decoration: BoxDecoration(
            color: failed
                ? context.theme.colors.destructive
                : ready
                ? successColor(context)
                : context.theme.colors.mutedForeground,
            shape: BoxShape.circle,
          ),
        ),
        const SizedBox(width: 8),
        Text(label),
      ],
    ),
  );
}
