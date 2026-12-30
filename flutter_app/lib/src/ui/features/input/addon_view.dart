import 'dart:async' show unawaited;

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../../rust/api/core.dart' show AddonStatusDto;
import '../../app_icons.dart';
import '../../components/components.dart';
import 'schema_selection.dart';
import 'scheme_view.dart';

/// Easy English, 万象 and the other pinyin schemes, which have their own way
/// of installing.
Map<String, SchemeView Function(BuildContext)> addonViews(AppController c) => {
  'wanxiang': (context) => _view(
    context,
    c,
    key: 'wanxiang',
    title: AppStrings.wanxiang,
    status: c.wanxiang,
    hasUpdate: c.wanxiangHasUpdate,
    latestVersion: c.wanxiangLatestVersion,
    installLabel: c.showWanxiangInstall ? c.wanxiangButtonLabel : null,
    install: c.canInstallWanxiang ? () => _installWanxiang(context, c) : null,
    uninstall: () =>
        c.canUninstallWanxiang ? () => c.manageWanxiang(false) : null,
    running: c.isManagingWanxiang,
    percent: c.wanxiangProgress?.percent,
    error: c.wanxiangError,
  ),
  for (final MapEntry(key: id, value: slot) in c.rimeAddons.entries)
    id: (context) => _view(
      context,
      c,
      key: id,
      title: slot.title,
      status: slot.status,
      hasUpdate: slot.hasUpdate,
      latestVersion: slot.latestVersion,
      installLabel: slot.showInstall ? slot.buttonLabel : null,
      install: c.canInstallAddon ? () => c.manageRimeAddon(id, true) : null,
      uninstall: () =>
          !c.busy && slot.installed ? () => c.manageRimeAddon(id, false) : null,
      running: c.operation == slot.operation,
      percent: slot.progress?.percent,
      error: slot.error,
    ),
  'easy_en': (context) => _view(
    context,
    c,
    key: 'easy_en',
    title: schemeDisplayName('easy_en'),
    status: c.addon,
    hasUpdate: c.addonHasUpdate,
    latestVersion: c.addonLatestVersion,
    installLabel: c.showAddonInstall ? c.addonButtonLabel : null,
    install: c.canInstallAddon ? c.installAddon : null,
    uninstall: () => c.canUninstallAddon ? c.uninstallAddon : null,
    running: c.isManagingAddon,
    percent: c.addonProgress?.percent,
    error: c.addonError,
  ),
};

Future<void> _installWanxiang(BuildContext context, AppController c) async {
  if (c.wanxiangUpdateNeedsConfirmation) {
    final sure = await confirm(
      context,
      title: AppStrings.wanxiangUpdateTitle,
      text: AppStrings.wanxiangUpdateMessage,
      ok: AppStrings.update,
    );
    if (!sure || !c.canInstallWanxiang) return;
  }
  await c.manageWanxiang(true);
}

SchemeView _view(
  BuildContext context,
  AppController c, {
  required String key,
  required String title,
  required AddonStatusDto? status,
  required bool hasUpdate,
  required String? latestVersion,
  required String? installLabel,
  required VoidCallback? install,
  required VoidCallback? Function() uninstall,
  required bool running,
  required int? percent,
  required String? error,
}) {
  final isEnglish = key == 'easy_en';
  final isWanxiang = key == 'wanxiang';
  final installed = status?.installed == true;
  final url =
      schemeRepositoryUrls[key == 'triple_pinyin_lssp' ? 'rime_lssp' : key]!;
  if (c.shouldFetchRemoteSchemeLogo(
    key,
    repoUrl: url,
    addonInstalled: installed,
  )) {
    unawaited(
      c.ensureRemoteSchemeLogo(key, repoUrl: url, addonInstalled: installed),
    );
  }

  final isolated = c.isolatedPackages
      .where((package) => package.packageKey == key)
      .firstOrNull;
  final inUse = c.prefersLibjd
      ? !isEnglish && c.isUsingLibjd && c.activeSchemeKey == key
      : isolated?.active == true &&
            (isolated!.ready ||
                (c.local?.installedScheme == key && c.hasUsableBuild));
  final deployLabel = c.hasPackageDeployProgress
      ? c.packageDeployLabel(key)
      : c.deployingSchemeKey == key && (c.isDeploying || running)
      ? AppStrings.deploying
      : null;
  final queued = deployLabel == AppStrings.packageDeployQueued;
  final deploying = deployLabel != null && !queued;
  final conversion = conversionJob(c, key);
  final cancelable =
      running && c.removingSchemeKey != key && c.canCancelDownload;
  final downloading =
      running &&
      c.removingSchemeKey != key &&
      (cancelable || (percent ?? 0) > 0);
  final busy = running || deploying || conversion != null;

  final variant = isWanxiang
      ? AppStrings.wanxiangVariants[c.selectedWanxiangVariant]
      : null;
  final version = (installed ? status?.version : latestVersion)?.trim();
  return SchemeView(
    schemeKey: key,
    name: variant == null ? title : '$title·$variant',
    variants: isWanxiang
        ? (
            key: const ValueKey('wanxiang-variant-title'),
            options: AppStrings.wanxiangVariants,
            selected: c.selectedWanxiangVariant,
            onSelect: c.busyOutsideDeployment ? null : c.selectWanxiangVariant,
          )
        : null,
    subtitle: schemeCatalogSubtitle(c, key),
    version: version,
    nextVersion: hasUpdate ? latestVersion : null,
    inUse: inUse,
    actions: [
      if (running) ...[
        if (cancelable)
          (
            label: AppStrings.cancel,
            icon: AppIcons.x,
            busy: false,
            onPress: c.cancelDownload,
          )
        else if (!downloading)
          busyAction(
            c.removingSchemeKey == key ? '正在卸载…' : AppStrings.installing,
          ),
      ] else ...[
        if (installLabel != null && installLabel != AppStrings.deploy)
          (
            label: installLabel,
            icon: hasUpdate && installLabel == AppStrings.update
                ? AppIcons.circleArrowUp
                : AppIcons.download,
            busy: false,
            onPress: install,
          ),
        if (deploying)
          busyAction(AppStrings.deploying)
        else if (installed && !inUse && !queued)
          (
            label: isEnglish && c.prefersLibjd
                ? '切换至 Rime 使用'
                : c.prefersLibjd && !c.usesImportedLibjd(key)
                ? AppStrings.deploy
                : '使用',
            icon: AppIcons.playerPlay,
            busy: false,
            onPress: c.busy
                ? null
                : () => c.switchPackage(
                    key,
                    userChoseScheme: key != c.activeSchemeKey,
                  ),
          ),
      ],
    ],
    badges: [
      if (inUse) inUseBadge,
      if (queued) queuedBadge,
      if (!busy && !queued)
        if (status == null)
          (label: AppStrings.checking, tone: Tone.neutral, icon: null)
        else if (hasUpdate)
          updateBadge
        else if (installed && !inUse)
          if (c.prefersLibjd) ...[
            if (!isEnglish)
              conversionBadge(converted: c.usesImportedLibjd(key)),
          ] else if (!status.deployed)
            (label: AppStrings.pendingDeploy, tone: Tone.warning, icon: null),
    ],
    job: downloading ? downloadJob(percent ?? 0) : conversion,
    errors: [?c.packageDeployError(key) ?? error],
    menu: [
      if (installed)
        [
          checkUpdateEntry(c, key),
          if (isWanxiang)
            MenuEntry('重新下载完整方案', icon: AppIcons.download, onPress: install),
          if (!c.prefersLibjd) deployEntry(c, key),
        ],
      [
        if (installed) ...[
          if (!isEnglish || !c.prefersLibjd)
            MenuEntry(
              c.prefersLibjd
                  ? selectConversionSchemaLabel
                  : AppStrings.selectSchemas,
              icon: AppIcons.listCheck,
              onPress: c.busyOutsideDeployment
                  ? null
                  : () => showPackageSchemaSelection(
                      context,
                      c,
                      key,
                      convert: c.prefersLibjd,
                    ),
            ),
          if (!isEnglish && !c.prefersLibjd && c.showModelLibrary)
            modelEntry(context, c, key),
          if (!c.isMobile)
            MenuEntry(
              '打开方案目录',
              icon: AppIcons.folderOpen,
              onPress: c.busyOutsideDeployment
                  ? null
                  : () => c.openSchemeDirectory(key),
            ),
        ],
        repositoryEntry(c, url),
        hideEntry(c, key),
      ],
      if (installed) ...[
        [exportEntry(c, key)],
        [uninstallEntry(context, title, uninstall)],
      ],
    ],
  );
}
