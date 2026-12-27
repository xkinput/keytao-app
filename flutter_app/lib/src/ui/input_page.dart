import 'package:flutter/material.dart';
import 'package:forui/forui.dart';

import '../app/controller.dart';
import '../app/options.dart';
import '../rust/api/types.dart';
import 'about_page.dart';
import 'english_switch_key_picker.dart';
import 'learning_page.dart';
import 'package_orphans.dart';
import 'app_icons.dart';
import 'scheme_page.dart' show SchemeLibrarySections;
import 'settings.dart';
import 'progress.dart';
import 'rime_sync_dialog.dart';
import 'theme.dart';
import 'user_words.dart';
import 'widgets.dart';

bool _showActiveDeploySteps(AppController controller) =>
    controller.deploySteps.isNotEmpty &&
    (controller.isDeploying ||
        (controller.busy && controller.hasPackageDeployProgress));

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

class InputPage extends StatelessWidget {
  const InputPage({super.key, required this.controller});
  final AppController controller;
  @override
  Widget build(BuildContext context) => AppPageBody(
    controller: controller,
    page: AppPage.input,
    fullWidth: true,
    spacing: 0,
    children: [
      SettingsCard(
        controller: controller,
        hero: _CurrentSchemeHero(controller: controller),
      ),
      if (controller.hasUsableBuild &&
          !controller.usesLibjd(controller.activeSchemeKey) &&
          (controller.schemaSwitches.isNotEmpty ||
              controller.schemaSwitchError != null))
        HairlineGridCell(child: SchemaSwitchesSection(controller: controller)),
      SchemeLibrarySections(controller: controller),
      HairlineGridCell(
        child: Section(
          title: '输入工具',
          children: [
            ActionRow(
              children: [
                ActionButton(
                  '输入设置',
                  icon: AppIcons.settings,
                  onPress: () => controller.selectPage(AppPage.settings),
                ),
                ActionButton(
                  '自造词与词典',
                  icon: AppIcons.book,
                  onPress: () => controller.selectPage(AppPage.library),
                ),
                ActionButton(
                  '键位学习',
                  key: const ValueKey('open-learning-page'),
                  icon: AppIcons.keyboard,
                  onPress: () =>
                      showLearningPage(context, controller: controller),
                ),
                OperationLogButton(controller: controller),
              ],
            ),
          ],
        ),
      ),
      if (controller.userWordsReport != null ||
          controller.userWordsReportError != null)
        UserWordsNotice(controller: controller),
    ],
  );
}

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
            onPress: () {
              controller.refreshLogs();
              Navigator.of(context).push<void>(
                MaterialPageRoute(
                  builder: (routeContext) => FScaffold(
                    childPad: false,
                    header: SafeArea(
                      bottom: false,
                      child: FHeader.nested(
                        title: const Text('关于 KeyTao'),
                        prefixes: [
                          FHeaderAction.back(
                            key: const ValueKey('about-back'),
                            onPress: () => Navigator.of(routeContext).pop(),
                            semanticsLabel: '返回',
                          ),
                        ],
                      ),
                    ),
                    child: ListenableBuilder(
                      listenable: controller,
                      builder: (_, _) => AboutPage(controller: controller),
                    ),
                  ),
                ),
              );
            },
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
        !_showActiveDeploySteps(controller))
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

class _DeploymentActivity extends StatelessWidget {
  const _DeploymentActivity(this.controller);
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final failure = c.startupError ?? c.migrationError;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      spacing: 8,
      children: [
        if (_showActiveDeploySteps(c))
          DeploySteps(controller: c)
        else if (c.startupStatus case final label?)
          InstallProgressView(active: true, message: label),
        if (failure != null) ...[
          ErrorMessage(failure),
          Align(
            alignment: Alignment.centerLeft,
            child: ActionButton(
              c.startupError != null ? '重试启动' : '重试迁移',
              icon: AppIcons.refresh,
              compact: true,
              onPress: c.startupError != null
                  ? c.retryStartup
                  : c.busy
                  ? null
                  : c.retryPackageMigration,
            ),
          ),
        ],
        if (c.migrationBackupDir != null) ...[
          const Text('方案目录已更新，旧文件已备份。'),
          ActionRow(
            children: [
              ActionButton(
                '查看备份',
                compact: true,
                onPress: c.busyOutsideDeployment
                    ? null
                    : () => showPackageOrphans(context, c),
              ),
              ActionButton(
                '知道了',
                compact: true,
                onPress: c.dismissMigrationBackupNotice,
              ),
            ],
          ),
        ],
      ],
    );
  }
}

class _SchemaMenuChoice {
  const _SchemaMenuChoice({
    required this.activePackage,
    required this.packageKey,
    required this.schemaId,
    required this.title,
    required this.subtitle,
    required this.checked,
  });

  final bool activePackage;
  final String? packageKey;
  final String schemaId;
  final String title;
  final String? subtitle;
  final bool checked;
}

class _CurrentSchemeHero extends StatelessWidget {
  const _CurrentSchemeHero({required this.controller});
  final AppController controller;

  List<_SchemaMenuChoice> _buildChoices(IsolatedPackageDto? activePackage) {
    final c = controller;
    final pendingLabel = c.prefersLibjd ? '转换后可用' : '部署后可用';
    if (c.isolatedPackages.isEmpty) {
      return [
        for (final schema in c.schemas)
          if (!c.prefersLibjd || schema.id != 'easy_en')
            _SchemaMenuChoice(
              activePackage: true,
              packageKey: null,
              schemaId: schema.id,
              title: schema.name,
              subtitle: null,
              checked: schema.id == c.currentSchemaId,
            ),
      ];
    }

    final raw =
        <
          ({
            bool activePkg,
            String packageKey,
            String packageName,
            String schemaId,
            String name,
            bool ready,
          })
        >[];

    final activeSchemas = c.schemas.isNotEmpty
        ? c.schemas
        : (activePackage?.schemas ?? const <SchemaDto>[]);
    final hasEnglishPackage = c.isolatedPackages.any(
      (pkg) => pkg.packageKey == 'easy_en',
    );
    if (activePackage != null) {
      for (final schema in activeSchemas) {
        if (schema.id == 'easy_en' &&
            activePackage.packageKey != 'easy_en' &&
            (hasEnglishPackage || c.prefersLibjd)) {
          continue;
        }
        raw.add((
          activePkg: true,
          packageKey: activePackage.packageKey,
          packageName: activePackage.displayName,
          schemaId: schema.id,
          name: schema.name,
          ready: c.prefersLibjd
              ? c.usesImportedLibjd(activePackage.packageKey)
              : c.schemas.isNotEmpty || activePackage.ready,
        ));
      }
    } else {
      for (final schema in c.schemas) {
        if ((hasEnglishPackage || c.prefersLibjd) && schema.id == 'easy_en') {
          continue;
        }
        raw.add((
          activePkg: true,
          packageKey: '',
          packageName: '',
          schemaId: schema.id,
          name: schema.name,
          ready: true,
        ));
      }
    }

    for (final pkg in c.isolatedPackages.where((pkg) => !pkg.active)) {
      if (pkg.schemas.isEmpty) {
        raw.add((
          activePkg: false,
          packageKey: pkg.packageKey,
          packageName: pkg.displayName,
          schemaId: pkg.packageKey,
          name: pkg.displayName,
          ready: c.prefersLibjd
              ? c.usesImportedLibjd(pkg.packageKey)
              : pkg.ready,
        ));
      } else {
        for (final schema in pkg.schemas) {
          // Older package inventories may still list the shared English schema.
          if (schema.id == 'easy_en' && pkg.packageKey != 'easy_en') continue;
          raw.add((
            activePkg: false,
            packageKey: pkg.packageKey,
            packageName: pkg.displayName,
            schemaId: schema.id,
            name: schema.name,
            ready: c.prefersLibjd
                ? c.usesImportedLibjd(pkg.packageKey)
                : pkg.ready,
          ));
        }
      }
    }

    final counts = <String, int>{};
    for (final item in raw) {
      counts[item.name] = (counts[item.name] ?? 0) + 1;
    }

    return [
      for (final item in raw)
        _SchemaMenuChoice(
          activePackage: item.activePkg,
          packageKey: item.packageKey.isEmpty ? null : item.packageKey,
          schemaId: item.schemaId,
          title: item.name,
          subtitle: c.prefersLibjd && item.packageKey == 'easy_en'
              ? '使用 Rime'
              : switch ((
                  (counts[item.name] ?? 0) > 1 &&
                      item.packageName.isNotEmpty &&
                      item.packageName != item.name,
                  !item.ready,
                )) {
                  (true, true) => '${item.packageName} · $pendingLabel',
                  (true, false) => item.packageName,
                  (false, true) => pendingLabel,
                  (false, false) => null,
                },
          checked:
              item.activePkg &&
              item.schemaId == c.currentSchemaId &&
              !(item.packageKey == 'easy_en' && c.prefersLibjd),
        ),
    ];
  }

  Widget _schemeMenu(
    List<_SchemaMenuChoice> choices,
    Widget Function(FPopoverController) builder,
  ) {
    final c = controller;
    return FPopoverMenu(
      menuAnchor: Alignment.topLeft,
      childAnchor: Alignment.bottomLeft,
      menuBuilder: (_, popover, _) => [
        FItemGroup(
          enabled: !c.busy,
          children: [
            for (final choice in choices)
              FItem(
                title: Text(choice.title),
                subtitle: choice.subtitle == null
                    ? null
                    : Text(choice.subtitle!),
                semanticsChecked: choice.checked,
                suffix: choice.checked ? const Icon(AppIcons.check) : null,
                onPress: c.busy
                    ? null
                    : () {
                        popover.hide();
                        if (choice.packageKey == null ||
                            (choice.activePackage && !c.prefersLibjd)) {
                          c.selectSchema(choice.schemaId);
                        } else {
                          c.selectPackageSchema(
                            choice.packageKey!,
                            choice.schemaId,
                          );
                        }
                      },
              ),
          ],
        ),
      ],
      builder: (_, popover, _) => builder(popover),
    );
  }

  Widget _engineMenu(String engine, Color color) {
    final c = controller;
    return FPopoverMenu(
      menuAnchor: Alignment.topLeft,
      childAnchor: Alignment.bottomLeft,
      menuBuilder: (_, popover, _) => [
        FItemGroup(
          enabled: !c.busy,
          children: [
            for (final (id, name) in [
              ('rime', 'Rime'),
              ('libjd_engine', 'ime-jd'),
            ])
              FItem(
                title: Text(name),
                semanticsChecked: c.inputEngine == id,
                suffix: c.inputEngine == id
                    ? const Icon(AppIcons.check)
                    : null,
                onPress: () {
                  popover.hide();
                  if (c.inputEngine != id) c.setInputEngine(id);
                },
              ),
          ],
        ),
      ],
      builder: (context, popover, _) => FButton.raw(
        key: const ValueKey('current-engine-selector'),
        variant: FButtonVariant.ghost,
        semanticsLabel: '切换引擎，$engine',
        onPress: c.busy ? null : popover.toggle,
        child: ConstrainedBox(
          constraints: context.platformVariant.touch
              ? const BoxConstraints(minWidth: 44, minHeight: 44)
              : const BoxConstraints(),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 3),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 4,
              children: [
                EyebrowLabel(engine),
                Icon(AppIcons.chevronDown, size: 14, color: color),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final desktop = MediaQuery.sizeOf(context).width >= 720;
    final palette = AppPalette.of(context);
    final package = c.installedPackageFor(c.activeSchemeKey);
    final addon = switch (c.activeSchemeKey) {
      'easy_en' => c.addon,
      'wanxiang' => c.wanxiang,
      'triple_pinyin_lssp' => c.rimeAddons[c.activeSchemeKey]!.status,
      _ => null,
    };
    final local = c.local;
    final isolatedPackage = c.isolatedPackages
        .where((package) => package.active)
        .firstOrNull;
    final choices = _buildChoices(isolatedPackage);
    final installed = c.activeSchemeDownloaded;
    final version =
        package?.version ??
        addon?.version ??
        (local == null
            ? null
            : displayedSchemeVersion(
                local.schemas,
                local.version,
                local.installedScheme,
                local.installedSchemeVersion,
              ));
    final deployment = c.packageDeployLabel(
      c.deployingSchemeKey ?? c.activeSchemeKey,
    );
    final status = switch (c) {
      _ when c.isImportingLibjd => '转换中',
      _ when deployment != null => deployment,
      _ when c.isSwitchingInput => '切换中',
      _ when c.isDeploying => AppStrings.packageDeploying,
      _ when c.isUsingLibjd => null,
      _ when local == null => AppStrings.checking,
      _ when !installed => AppStrings.schemeMissing,
      _ when c.prefersLibjd => '未转换',
      _ when !c.hasUsableBuild => '未部署',
      _ when c.autoDeployQueued => AppStrings.packageDeployQueued,
      _ => null,
    };
    final schemeName =
        c.currentSchemaName ??
        isolatedPackage?.displayName ??
        package?.displayName ??
        (installed ? schemeDisplayName(c.activeSchemeKey) : null);
    final title = schemeName ?? status ?? AppStrings.checking;
    final caption = schemeName == null ? null : status;
    final engine = c.prefersLibjd ? 'ime-jd' : 'Rime';
    final engineAvailable = c.libjd?.available == true;
    const platform = '当前方案';
    final source = downloadSources[package?.source];
    final syncError = c.rimeSyncError ?? c.rimeSyncSettings?.lastSyncError;
    final lastSyncAt = c.rimeSyncSettings?.lastSyncAt.toInt() ?? 0;
    final heading = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: desktop ? 15 : 9,
      children: [
        if (engineAvailable)
          Wrap(
            spacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              EyebrowLabel('$platform ·'),
              _engineMenu(engine, palette.muted),
            ],
          )
        else
          EyebrowLabel('$platform · $engine'),
        Row(
          spacing: 12,
          children: [
            SchemaLogo(controller: c, size: desktop ? 40 : 30),
            Expanded(
              child: _schemeMenu(
                choices,
                (popover) => FButton.raw(
                  key: const ValueKey('current-schema-selector'),
                  variant: FButtonVariant.ghost,
                  semanticsLabel: caption == null
                      ? '方案，$title'
                      : '方案，$title，$caption',
                  onPress: c.busy || choices.isEmpty
                      ? null
                      : () {
                          c.refreshSchemas();
                          popover.toggle();
                        },
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 12,
                    children: [
                      Flexible(
                        child: Wrap(
                          spacing: 12,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(
                              title,
                              style: context.theme.typography.body.sm.copyWith(
                                color: palette.ink,
                                fontSize: desktop ? 44 : 28,
                                fontWeight: FontWeight.w700,
                                height: 1.05,
                                letterSpacing: desktop ? -1.12 : -.32,
                              ),
                            ),
                            if (caption != null)
                              Text(
                                caption,
                                style: context.theme.typography.body.sm
                                    .copyWith(color: palette.muted),
                              ),
                          ],
                        ),
                      ),
                      if (choices.isNotEmpty)
                        Icon(
                          AppIcons.chevronDown,
                          size: desktop ? 20 : 18,
                          color: palette.muted,
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
        if (version?.isNotEmpty == true || source != null)
          Wrap(
            spacing: 12,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (version != null && version.isNotEmpty)
                Text(version.startsWith('v') ? version : 'v$version'),
              if (source != null) Text('来自 $source'),
            ],
          ),
      ],
    );
    final header = Stack(
      alignment: Alignment.topLeft,
      children: [
        if (schemeName != null)
          Positioned.fill(
            child: FractionallySizedBox(
              alignment: Alignment.centerRight,
              widthFactor: .39,
              child: CustomPaint(
                painter: _SchemeKeycaps(
                  schemeName,
                  palette,
                  ChromeAccent.of(context),
                  context.theme.typography.body.md,
                ),
              ),
            ),
          ),
        Align(
          alignment: Alignment.topLeft,
          child: FractionallySizedBox(
            alignment: Alignment.topLeft,
            widthFactor: schemeName == null ? 1 : .62,
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: desktop ? 132 : 108),
              child: heading,
            ),
          ),
        ),
      ],
    );
    final deploying = c.isDeploying || (c.busy && c.hasPackageDeployProgress);
    return Padding(
      padding: EdgeInsets.symmetric(
        horizontal: desktop ? 20 : 14,
        vertical: desktop ? 16 : 14,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: desktop ? 15 : 9,
        children: [
          Flexible(child: Align(alignment: Alignment.topLeft, child: header)),
          ActionRow(
            key: const ValueKey('current-scheme-actions'),
            children: [
              ActionButton(
                deploying ? AppStrings.deploying : AppStrings.deploy,
                key: const ValueKey('input-deploy-button'),
                icon: AppIcons.playerPlay,
                loading: deploying,
                compact: !desktop,
                tooltip: c.deployTooltip,
                onPress: !c.busy && installed ? c.deploy : null,
              ),
              if (c.info.platform == BridgePlatform.macOs)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 4,
                  children: [
                    ActionButton(
                      c.rimeSyncing
                          ? AppStrings.syncing(Localizations.localeOf(context))
                          : AppStrings.rimeSync(
                              Localizations.localeOf(context),
                            ),
                      key: const ValueKey('rime-sync-button'),
                      icon: desktop ? AppIcons.refresh : null,
                      loading: c.rimeSyncing,
                      compact: !desktop,
                      onPress: c.busy || c.rimeSyncLoading
                          ? null
                          : c.syncRimeUserData,
                    ),
                    FTooltip(
                      tipBuilder: (_, _) => Text(
                        AppStrings.syncSettings(
                          Localizations.localeOf(context),
                        ),
                      ),
                      child: FButton.icon(
                        key: const ValueKey('rime-sync-settings-button'),
                        variant: FButtonVariant.outline,
                        onPress: c.busyOutsideDeployment || c.rimeSyncLoading
                            ? null
                            : () => showRimeSyncDialog(context, c),
                        style: FButtonStyleDelta.delta(
                          decoration: FVariants.all(
                            ShapeDecoration(
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(999),
                                side: BorderSide(
                                  color: AppPalette.of(context).hairline,
                                  width: 1.5,
                                ),
                              ),
                            ),
                          ),
                          contentStyle: const FButtonContentStyleDelta.delta(
                            constraints: BoxConstraints(
                              minWidth: 44,
                              minHeight: 44,
                            ),
                          ),
                        ),
                        child: Icon(
                          AppIcons.dots,
                          color: c.busyOutsideDeployment || c.rimeSyncLoading
                              ? palette.unselected
                              : palette.ink,
                          semanticLabel: AppStrings.syncSettings(
                            Localizations.localeOf(context),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              if (!c.isMobile)
                ActionButton(
                  AppStrings.openDirectory,
                  key: const ValueKey('input-open-directory-button'),
                  icon: desktop ? AppIcons.folderOpen : null,
                  compact: !desktop,
                  onPress: c.busyOutsideDeployment ? null : c.openActiveSchemeDirectory,
                ),
            ],
          ),
          if (_showActiveDeploySteps(c) ||
              c.startupStatus != null ||
              c.startupError != null ||
              c.migrationError != null ||
              c.migrationBackupDir != null)
            _DeploymentActivity(c),
          if (c.info.platform == BridgePlatform.macOs) ...[
            if (!c.rimeSyncing && syncError != null) ErrorMessage(syncError),
            if (!c.rimeSyncing && syncError == null && lastSyncAt != 0)
              Text(
                AppStrings.syncLastAt(
                  Localizations.localeOf(context),
                  DateTime.fromMillisecondsSinceEpoch(lastSyncAt),
                ),
              ),
          ],
          if (c.info.platform == BridgePlatform.macOs &&
              c.deployWarning != null)
            StatusMessage(
              c.deployWarning!,
              icon: AppIcons.alertTriangle,
              color: warningColor(context),
            ),
          if (c.prefersLibjd && !c.hasConvertedSchemes) ...[
            const Text('请在下方下载并转换你的方案。ime-jd 目前仅支持键道方案。'),
            ActionRow(
              children: [
                ActionButton(
                  '了解 ime-jd',
                  onPress: () => c.open(AppController.libjdRepositoryUrl),
                ),
              ],
            ),
          ],
          if (c.isImportingLibjd)
            InstallProgressView(
              active: true,
              progress: c.installProgress,
              fraction: c.installFraction,
              message: c.progress,
            ),
        ],
      ),
    );
  }
}

class _SchemeKeycaps extends CustomPainter {
  const _SchemeKeycaps(this.name, this.palette, this.accent, this.textStyle);

  final String name;
  final AppPalette palette;
  final Color accent;
  final TextStyle textStyle;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final scale = (size.width / 194).clamp(0.0, size.height / 152);
    final glyphs = name.characters.where((s) => s.trim().isNotEmpty).take(3);
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    canvas.translate(size.width / 2, size.height / 2);
    canvas.scale(scale);
    canvas.rotate(-.26);

    final orbit = Paint()
      ..color = accent.withValues(alpha: .32)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    for (final width in [156.0, 194.0]) {
      canvas.drawOval(
        Rect.fromCenter(
          center: const Offset(29, -1),
          width: width,
          height: width * .76,
        ),
        orbit,
      );
    }
    final face = palette.controlSurface;
    final edge = Color.lerp(palette.hairline, accent, .55)!;
    void keycap(Offset center, String glyph, double width, double height) {
      final bounds = Rect.fromCenter(
        center: center,
        width: width,
        height: height,
      );
      final top = RRect.fromRectAndRadius(bounds, const Radius.circular(10));
      canvas.drawRRect(top.shift(const Offset(1, 5)), Paint()..color = edge);
      canvas.drawRRect(top, Paint()..color = face);
      canvas.drawRRect(top, orbit);
      final text = TextPainter(
        text: TextSpan(
          text: glyph,
          style: textStyle.copyWith(
            color: palette.ink,
            fontSize: height * .51,
            fontWeight: FontWeight.w600,
            height: 1,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      text.paint(canvas, center - Offset(text.width / 2, text.height / 2));
      text.dispose();
    }

    const centers = [Offset(-38, -23), Offset(23, -23), Offset(-18, 31)];
    for (final (index, glyph) in glyphs.indexed) {
      keycap(centers[index], glyph, 54, 44);
    }
    keycap(const Offset(41, 33), '↵', 35, 32);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_SchemeKeycaps old) =>
      name != old.name ||
      palette != old.palette ||
      accent != old.accent ||
      textStyle != old.textStyle;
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
