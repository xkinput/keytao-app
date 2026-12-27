import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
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
    final notes = _notes(context);
    final engine = c.libjd?.available == true || c.prefersLibjd
        ? Segmented<String>(
            key: const ValueKey('current-engine-selector'),
            label: '切换引擎，${c.prefersLibjd ? 'ime-jd' : 'Rime'}',
            options: const {'rime': 'Rime', 'libjd_engine': 'ime-jd'},
            value: c.inputEngine,
            onChanged: c.busy || c.libjd?.available != true
                ? null
                : (engine) {
                    if (engine != c.inputEngine) c.setInputEngine(engine);
                  },
          )
        : null;
    // With large text on a narrow phone it needs a line of its own.
    final short =
        MediaQuery.sizeOf(context).width <
        MediaQuery.textScalerOf(context).scale(240);
    return AppCard(
      key: const ValueKey('workbench-current-card'),
      look: CardLook.hero,
      title: '当前方案',
      trailing: [if (!short) ?engine],
      children: [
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
        for (final note in notes) _Part(child: note),
      ],
    );
  }

  List<Widget> _buttons(BuildContext context) {
    final c = controller;
    final locale = Localizations.localeOf(context);
    final installed = c.activeSchemeDownloaded;
    final deploying = c.isDeploying || (c.busy && c.hasPackageDeployProgress);
    final settingsOff = c.busyOutsideDeployment || c.rimeSyncLoading;
    return [
      if (c.info.platform == BridgePlatform.macOs) ...[
        AppButton(
          c.rimeSyncing
              ? AppStrings.syncing(locale)
              : AppStrings.rimeSync(locale),
          key: const ValueKey('rime-sync-button'),
          icon: AppIcons.refresh,
          busy: c.rimeSyncing,
          onPress: c.busy || c.rimeSyncLoading ? null : c.syncRimeUserData,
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
          onPress: c.busyOutsideDeployment ? null : c.openActiveSchemeDirectory,
        ),
      AppButton(
        deploying ? AppStrings.deploying : AppStrings.deploy,
        key: const ValueKey('input-deploy-button'),
        icon: AppIcons.playerPlay,
        rank: _deployNeeded(c) ? ButtonRank.primary : ButtonRank.secondary,
        busy: deploying,
        semanticsLabel: deploying ? null : c.deployTooltip,
        onPress: !c.busy && installed ? c.deploy : null,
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
    final failure = c.startupError ?? c.migrationError;
    return [
      if (c.showsActiveDeploySteps)
        _DeploySteps(c)
      else if (c.startupStatus case final label?)
        StatusLine(label, busy: true),
      if (c.isImportingLibjd)
        AppProgress(
          label: c.installProgress?.message ?? c.progress,
          value: switch (c.installProgress) {
            final progress? => progress.percent.clamp(0, 100) / 100,
            null => c.installFraction?.clamp(0, 1).toDouble(),
          },
        ),
      if (failure != null)
        _Offer(
          text: StatusLine.error(failure),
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

/// The name, which is the menu of all schemas, with state, version and source.
class _Heading extends StatelessWidget {
  const _Heading(this.controller);
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final palette = AppPalette.of(context);
    final package = c.installedPackageFor(c.activeSchemeKey);
    final version = _version(package);
    final source = downloadSources[package?.source];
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
    final title = name ?? status ?? AppStrings.checking;
    final caption = name == null ? null : status;
    final syncError = c.rimeSyncError ?? c.rimeSyncSettings?.lastSyncError;
    final lastSync = c.rimeSyncSettings?.lastSyncAt.toInt() ?? 0;
    final sync = c.info.platform == BridgePlatform.macOs && !c.rimeSyncing;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _nameMenu(title, caption),
        DefaultTextStyle.merge(
          style: AppType.body
              .merge(AppType.tabular)
              .copyWith(color: palette.muted),
          child: Wrap(
            spacing: AppSpace.s16,
            children: [
              if (caption != null) StatusDot(caption, tone: Tone.warning),
              if (version != null && version.isNotEmpty)
                Text(version.startsWith('v') ? version : 'v$version'),
              if (source != null) Text('来自 $source'),
              if (sync && syncError == null && lastSync != 0)
                Text(
                  AppStrings.syncLastAt(
                    Localizations.localeOf(context),
                    DateTime.fromMillisecondsSinceEpoch(lastSync),
                  ),
                ),
            ],
          ),
        ),
        if (sync && syncError != null) StatusLine.error(syncError),
      ],
    );
  }

  Widget _nameMenu(String title, String? caption) {
    final c = controller;
    final choices = schemaChoices(c);
    return AppMenu(
      groups: [choices],
      trigger:
          (context, {required open, required toggle, required focusNode}) =>
              Pressable(
                key: const ValueKey('current-schema-selector'),
                label: ['切换方案', title, ?caption].join('，'),
                expanded: open,
                focusNode: focusNode,
                bounce: false,
                onPress: c.busy || choices.isEmpty
                    ? null
                    : () {
                        c.refreshSchemas();
                        toggle();
                      },
                builder: (context, state) => ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 44),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: AppSpace.s8,
                    children: [
                      Flexible(
                        child: Text(
                          title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: AppType.display,
                          strutStyle: AppType.displayStrut,
                        ),
                      ),
                      if (choices.isNotEmpty)
                        Icon(
                          AppIcons.chevronDown,
                          size: AppIconSize.large,
                          color: state == PressState.disabled
                              ? AppPalette.of(context).unselected
                              : AppPalette.of(context).ink,
                        ),
                    ],
                  ),
                ),
              ),
    );
  }

  String? _version(InstalledPackageDto? package) {
    final c = controller;
    final addon = switch (c.activeSchemeKey) {
      'easy_en' => c.addon,
      'wanxiang' => c.wanxiang,
      'triple_pinyin_lssp' => c.rimeAddons[c.activeSchemeKey]!.status,
      _ => null,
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
    final deployment = c.packageDeployLabel(
      c.deployingSchemeKey ?? c.activeSchemeKey,
    );
    return switch (c) {
      _ when c.isImportingLibjd => '转换中',
      _ when deployment != null => deployment,
      _ when c.isSwitchingInput => '切换中',
      _ when c.isDeploying => AppStrings.packageDeploying,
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
  const _Part({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.only(top: AppSpace.s12),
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
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: AppSpace.s8,
    children: [
      for (final step in controller.deploySteps)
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
          ),
          DeployStepState.neutral => StatusLine(
            step.message,
            icon: AppIcons.refresh,
            busy:
                controller.isDeploying &&
                identical(step, controller.deploySteps.last),
          ),
        },
    ],
  );
}
