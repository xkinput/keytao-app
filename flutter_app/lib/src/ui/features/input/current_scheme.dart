import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../schema_logo.dart';
import '../library/rime_sync_dialog.dart';
import 'package_orphans.dart';
import 'schema_choices.dart';
import 'status_line.dart';

/// 当前方案: what types right now, and what it needs.
class CurrentSchemeCard extends StatelessWidget {
  const CurrentSchemeCard({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final palette = AppPalette.of(context);
    final notes = _notes(context);
    final going = c.busy || c.startupStatus != null;
    final libjdReady = c.libjd?.available == true;
    final engine = libjdReady || c.prefersLibjd
        ? PaletteScope(
            palette: AppPalette.resolve(palette.brightness, glass: false),
            child: Segmented<String>(
              key: const ValueKey('current-engine-selector'),
              label: '切换引擎，${c.prefersLibjd ? 'ime-jd' : 'Rime'}',
              options: const {'rime': 'Rime', 'libjd_engine': 'ime-jd'},
              value: c.inputEngine,
              disabled: libjdReady ? const {} : const {'libjd_engine'},
              onChanged:
                  // Rime stays within reach without a scheme or an ime-jd engine.
                  going || (!c.activeSchemeDownloaded && !c.prefersLibjd)
                  ? null
                  : (engine) {
                      if (engine != c.inputEngine &&
                          (engine == 'rime' || libjdReady)) {
                        c.setInputEngine(engine);
                      }
                    },
            ),
          )
        : null;
    // With large text on a narrow phone it needs a line of its own.
    final short =
        MediaQuery.sizeOf(context).width <
        MediaQuery.textScalerOf(context).scale(240);
    return AppCard(
      key: const ValueKey('workbench-current-card'),
      look: CardLook.hero,
      children: [
        Row(
          spacing: AppSpace.s8,
          children: [
            Expanded(
              child: Semantics(
                header: true,
                child: const Text('当前方案', style: AppType.strong),
              ),
            ),
            if (!short) ?engine,
          ],
        ),
        if (short && engine != null)
          Align(alignment: AlignmentDirectional.centerStart, child: engine),
        if (WidthClass.of(context) >= WidthClass.medium)
          // The buttons stay at the end; the lines below the name give way.
          LayoutBuilder(
            builder: (context, box) => Row(
              spacing: AppSpace.s24,
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Expanded(child: _Heading(c)),
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: box.maxWidth * .6),
                  child: ActionBar(
                    alignment: WrapAlignment.end,
                    children: _buttons(context),
                  ),
                ),
              ],
            ),
          )
        else
          Wrap(
            spacing: AppSpace.s24,
            runSpacing: AppSpace.s12,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.end,
            children: [
              _Heading(c),
              ActionBar(children: _buttons(context)),
            ],
          ),
        for (final note in notes) _Part(tight: note is _Offer, child: note),
      ],
    );
  }

  List<Widget> _buttons(BuildContext context) {
    final c = controller;
    final locale = Localizations.localeOf(context);
    final installed = c.activeSchemeDownloaded;
    final starting = c.startupStatus != null;
    final deploying = c.isDeploying || (c.busy && c.hasPackageDeployProgress);
    final deployingCurrent =
        deploying &&
        (c.deployingSchemeKey == null ||
            c.deployingSchemeKey == c.activeSchemeKey);
    final settingsOff =
        c.busyOutsideDeployment || c.rimeSyncLoading || starting || !installed;
    return [
      if (c.info.platform == BridgePlatform.macOs) ...[
        AppButton(
          c.rimeSyncing
              ? AppStrings.syncing(locale)
              : AppStrings.rimeSync(locale),
          key: const ValueKey('rime-sync-button'),
          icon: AppIcons.refresh,
          busy: c.rimeSyncing,
          onPress: c.busy || starting || c.rimeSyncLoading || !installed
              ? null
              : c.syncRimeUserData,
        ),
        AppIconButton(
          AppIcons.adjustmentsHorizontal,
          key: const ValueKey('rime-sync-settings-button'),
          label: AppStrings.syncSettings(locale),
          onPress: settingsOff ? null : () => showRimeSyncDialog(context, c),
        ),
      ],
      if (!c.isMobile)
        AppButton(
          AppStrings.openDirectory,
          key: const ValueKey('input-open-directory-button'),
          icon: AppIcons.folderOpen,
          onPress: c.busyOutsideDeployment || starting || !installed
              ? null
              : c.openActiveSchemeDirectory,
        ),
      AppButton(
        deployingCurrent ? AppStrings.deploying : AppStrings.deploy,
        key: const ValueKey('input-deploy-button'),
        icon: AppIcons.playerPlay,
        rank: _deployNeeded(c) ? ButtonRank.primary : ButtonRank.secondary,
        busy: deployingCurrent,
        semanticsLabel: deployingCurrent ? null : c.deployTooltip,
        onPress: !c.busy && !starting && installed ? c.deploy : null,
      ),
    ];
  }

  static bool _deployNeeded(AppController c) =>
      c.activeSchemeDownloaded &&
      c.local != null &&
      !c.isUsingLibjd &&
      (c.prefersLibjd ||
          c.local!.deployed != true ||
          c.packageDeployError(c.activeSchemeKey) != null);

  /// Everything that comes and goes below the name.
  List<Widget> _notes(BuildContext context) {
    final c = controller;
    final ink = AppPalette.of(context).ink;
    final failure = c.startupError ?? c.migrationError;
    return [
      if (c.showsActiveDeploySteps)
        _DeploySteps(c)
      else if (c.startupStatus case final label?
          when label != '正在读取本机配置' && label != '正在读取输入方案')
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: AppSpace.s8,
          children: [
            const StatusLine(
              '正在读取本机配置',
              icon: AppIcons.circleCheck,
            ),
            StatusLine(label, busy: true),
          ],
        ),
      if (c.isImportingLibjd)
        VisibleListenableBuilder(
          listenable: c.progressListenable,
          builder: (context, _) => AppProgress(
            label: c.installProgress?.message ?? c.progress,
            value: switch (c.installProgress) {
              final progress? => progress.percent.clamp(0, 100) / 100,
              null => c.installFraction?.clamp(0, 1).toDouble(),
            },
          ),
        ),
      if (failure != null)
        _Offer(
          text: StatusLine.error(
            failure,
            iconSize: AppIconSize.normal,
            textColor: ink,
          ),
          actions: [
            c.startupError != null
                ? AppButton(
                    '重试启动',
                    icon: AppIcons.refresh,
                    rank: ButtonRank.primary,
                    onPress: c.retryStartup,
                  )
                : AppButton(
                    '重试迁移',
                    icon: AppIcons.refresh,
                    rank: _deployNeeded(c)
                        ? ButtonRank.secondary
                        : ButtonRank.primary,
                    onPress: c.busy ? null : c.retryPackageMigration,
                  ),
          ],
        ),
      if (c.migrationBackupDir != null)
        _Offer(
          text: const Text('方案目录已更新，旧文件已备份。', style: AppType.body),
          actions: [
            AppButton(
              '查看备份',
              onPress: c.busyOutsideDeployment
                  ? null
                  : () => showPackageOrphans(context, c),
            ),
            AppButton(
              '知道了',
              rank: ButtonRank.ghost,
              onPress: c.dismissMigrationBackupNotice,
            ),
          ],
        ),
      if (c.info.platform == BridgePlatform.macOs)
        if (c.deployWarning case final warning?)
          StatusLine(warning, tone: Tone.warning, icon: AppIcons.alertTriangle),
      if (c.prefersLibjd && !c.hasConvertedSchemes)
        _Offer(
          text: const Text(
            '请在下方下载并转换你的方案。ime-jd 目前仅支持键道方案。',
            style: AppType.body,
          ),
          actions: [
            AppButton(
              '了解 ime-jd',
              icon: AppIcons.externalLink,
              onPress: () => c.open(AppController.libjdRepositoryUrl),
            ),
          ],
        ),
    ];
  }
}

/// The name, which is the menu of all schemas, with state and version.
class _Heading extends StatelessWidget {
  const _Heading(this.controller);
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final palette = AppPalette.of(context);
    final package = c.installedPackageFor(c.activeSchemeKey);
    final version = _version(package);
    final status = _status();
    final name =
        c.currentSchemaName ??
        c.isolatedPackages
            .where((package) => package.active)
            .firstOrNull
            ?.displayName ??
        package?.displayName ??
        (c.activeSchemeDownloaded
            ? schemeDisplayName(c.activeSchemeKey)
            : null);
    if (name == null &&
        c.local == null &&
        c.startupError == null &&
        !c.isUsingLibjd) {
      return Semantics(
        container: true,
        label: c.startupStatus ?? '加载中',
        child: SizedBox(
          height: 64,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: AppSpace.s8,
            children: [
              Container(
                width: 148,
                height: 28,
                decoration: AppDecoration(
                  color: palette.control,
                  radius: AppRadius.sm,
                ),
              ),
              Container(
                width: 84,
                height: 14,
                decoration: AppDecoration(
                  color: palette.control,
                  radius: AppRadius.xs,
                ),
              ),
            ],
          ),
        ),
      );
    }
    final title = name ?? status ?? '';
    final caption = name == null ? null : status;
    final syncError = c.rimeSyncError ?? c.rimeSyncSettings?.lastSyncError;
    final lastSync = c.rimeSyncSettings?.lastSyncAt.toInt() ?? 0;
    final sync =
        c.activeSchemeDownloaded &&
        c.info.platform == BridgePlatform.macOs &&
        !c.rimeSyncing;
    final wide = WidthClass.of(context) >= WidthClass.expanded;
    final dot = caption == null
        ? null
        : DefaultTextStyle.merge(
            style: TextStyle(color: palette.ink),
            child: StatusDot(caption, tone: Tone.warning),
          );
    final hasMeta =
        c.activeSchemeDownloaded &&
        (caption != null ||
            (version != null && version.isNotEmpty) ||
            (sync && (syncError != null || lastSync != 0)));
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _nameMenu(context, title, caption),
        if (hasMeta)
          DefaultTextStyle.merge(
            style: AppType.body
                .merge(AppType.tabular)
                .copyWith(color: palette.muted),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (dot != null && !wide) dot,
                Wrap(
                  spacing: AppSpace.s16,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (dot != null && wide) dot,
                    if (version != null && version.isNotEmpty)
                      Text(version.startsWith('v') ? version : 'v$version'),
                    if (sync && syncError != null)
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        spacing: AppSpace.s8,
                        children: [
                          Icon(
                            AppIcons.alertCircle,
                            size: AppIconSize.small,
                            color: palette.error,
                          ),
                          Flexible(
                            child: SelectionArea(
                              child: Text(
                                syncError,
                                style: TextStyle(color: palette.ink),
                              ),
                            ),
                          ),
                        ],
                      )
                    else if (sync && lastSync != 0)
                      Text(
                        AppStrings.syncLastAt(
                          Localizations.localeOf(context),
                          DateTime.fromMillisecondsSinceEpoch(lastSync),
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _nameMenu(BuildContext context, String title, String? caption) {
    final c = controller;
    final hasChoices = hasSchemaChoices(c);
    final logoPath = schemaLogoPath(c);
    final logo = logoPath == null
        ? null
        : SchemaLogo(
            controller: c,
            size: 28,
            logoPath: logoPath,
            appLogoFallback: false,
            gaplessPlayback: false,
            borderRadius: BorderRadius.circular(AppRadius.sm),
            padding: const EdgeInsetsDirectional.only(end: AppSpace.s8),
          );
    final text = Flexible(
      child: Text(
        title,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: AppType.display,
        strutStyle: AppType.displayStrut,
      ),
    );
    if (!hasChoices) {
      return KeyedSubtree(
        key: const ValueKey('current-schema-selector'),
        child: Row(mainAxisSize: MainAxisSize.min, children: [?logo, text]),
      );
    }
    Widget trigger(
      BuildContext context, {
      required bool open,
      required VoidCallback onPress,
      FocusNode? focusNode,
    }) => Pressable(
      key: const ValueKey('current-schema-selector'),
      label: ['切换方案', title, ?caption].join('，'),
      expanded: open,
      focusNode: focusNode,
      bounce: false,
      onPress: c.busy || c.startupStatus != null ? null : onPress,
      builder: (context, _) => ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 44),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            ?logo,
            text,
            const SizedBox(width: AppSpace.s8),
            Icon(
              AppIcons.chevronDown,
              size: AppIconSize.large,
              color: AppPalette.of(context).ink,
            ),
          ],
        ),
      ),
    );
    final sheet =
        AppDensity.of(context).isTouch &&
        WidthClass.of(context) == WidthClass.compact;
    if (sheet) {
      return trigger(
        context,
        open: false,
        onPress: () {
          c.refreshSchemas();
          showAppDialog<void>(
            context,
            builder: (sheetContext) => ListenableBuilder(
              listenable: c,
              builder: (_, _) => DialogPane(
                title: '切换方案',
                child: MenuLines(
                  entries: [
                    for (final choice in schemaChoices(c))
                      MenuEntry(
                        choice.label,
                        leading: choice.leading,
                        checked: choice.checked,
                        onPress: choice.onPress == null
                            ? null
                            : () {
                                Navigator.pop(sheetContext);
                                choice.onPress!();
                              },
                      ),
                  ],
                ),
              ),
            ),
          );
        },
      );
    }
    return AppMenu(
      groups: [schemaChoices(c)],
      trigger: (context, {required open, required toggle, required focusNode}) =>
          trigger(
            context,
            open: open,
            focusNode: focusNode,
            onPress: () {
              c.refreshSchemas();
              toggle();
            },
          ),
    );
  }

  String? _version(InstalledPackageDto? package) {
    final c = controller;
    final addon = switch (c.activeSchemeKey) {
      'easy_en' => c.addon,
      'wanxiang' => c.wanxiang,
      _ => c.rimeAddons[c.activeSchemeKey]?.status,
    };
    final version = package?.version ?? addon?.version;
    final local = c.local;
    if (version != null || local == null) return version;
    return displayedSchemeVersion(
      local.schemas,
      local.version,
      local.installedScheme,
      local.installedSchemeVersion,
    );
  }

  String? _status() {
    final c = controller;
    final deployingCurrent =
        c.deployingSchemeKey == null ||
        c.deployingSchemeKey == c.activeSchemeKey;
    final deployment = deployingCurrent
        ? c.packageDeployLabel(c.deployingSchemeKey ?? c.activeSchemeKey)
        : null;
    return switch (c) {
      _ when c.isImportingLibjd => '转换中',
      _ when deployment != null => deployment,
      _ when c.isSwitchingInput => '切换中',
      _ when c.isDeploying && deployingCurrent => AppStrings.packageDeploying,
      _ when c.startupError != null => '启动失败',
      _ when c.isUsingLibjd => null,
      _ when c.local == null => AppStrings.checking,
      _ when !c.activeSchemeDownloaded => AppStrings.schemeMissing,
      _ when c.prefersLibjd => '未转换',
      _ when !c.hasUsableBuild => '未部署',
      _ when c.autoDeployQueued => AppStrings.packageDeployQueued,
      _ => null,
    };
  }
}

/// A line above says that this belongs to the card, not to the name.
class _Part extends StatelessWidget {
  const _Part({this.tight = false, required this.child});
  final bool tight;
  final Widget child;

  @override
  Widget build(BuildContext context) => Container(
    padding: EdgeInsets.only(top: tight ? AppSpace.s4 : AppSpace.s12),
    decoration: BoxDecoration(
      border: Border(top: BorderSide(color: AppPalette.of(context).line)),
    ),
    child: child,
  );
}

/// A text with its buttons, side by side while there is room.
class _Offer extends StatelessWidget {
  const _Offer({required this.text, required this.actions});
  final Widget text;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) =>
      WidthClass.of(context) >= WidthClass.medium
      ? Row(
          spacing: AppSpace.s16,
          children: [
            Expanded(child: text),
            ActionBar(children: actions),
          ],
        )
      : Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: AppSpace.s8,
          children: [
            text,
            ActionBar(children: actions),
          ],
        );
}

class _DeploySteps extends StatelessWidget {
  const _DeploySteps(this.controller);
  final AppController controller;

  @override
  Widget build(BuildContext context) => VisibleListenableBuilder(
    listenable: controller.progressListenable,
    builder: (context, _) {
      final firstNeutral = controller.deploySteps.indexWhere(
        (step) => step.state == DeployStepState.neutral,
      );
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpace.s8,
        children: [
          for (final (index, step) in controller.deploySteps.indexed)
            switch (step.state) {
              DeployStepState.ok => StatusLine(
                step.message,
                tone: Tone.success,
                icon: AppIcons.circleCheck,
              ),
              DeployStepState.failed => StatusLine(
                step.message,
                tone: Tone.error,
                icon: AppIcons.circleX,
                textColor: AppPalette.of(context).ink,
              ),
              DeployStepState.neutral => StatusLine(
                step.message,
                icon: index == firstNeutral
                    ? AppIcons.refresh
                    : AppIcons.clockHour4,
                busy: controller.isDeploying && index == firstNeutral,
              ),
            },
        ],
      );
    },
  );
}
