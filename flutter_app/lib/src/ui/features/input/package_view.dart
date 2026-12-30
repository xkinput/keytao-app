import 'dart:async' show unawaited;

import 'package:material_ui/material_ui.dart';

import '../../../app/builtin_schemes.dart';
import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../../rust/api/market.dart' show MarketKindDto;
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../library/cloud_transfer.dart';
import '../library/user_words_page.dart';
import '../market/market_share_page.dart' show openMarketShare;
import '../market/market_share_support.dart' show isShareableSchemePackage;
import 'add_scheme.dart';
import 'changelog.dart';
import 'git_scheme.dart';
import 'schema_selection.dart';
import 'scheme_view.dart';

/// The two packages of 星猫键道.
const _xmjdVariants = {'xmjd': '顶功', 'xmjd-feiding': '非顶'};

/// A scheme from the catalog, from Git or from a local import.
SchemeView packageView(
  BuildContext context,
  AppController c,
  String key, {
  VoidCallback? onActivate,
}) {
  final package = c.installedPackageFor(key);
  final isLocal = c.isLocalScheme(key);
  final update = c.schemeUpdateFor(key);
  final active = package?.active == true;
  final local = c.local;
  final current =
      local?.installedScheme == null || local?.installedScheme == key;
  final inUse = c.prefersLibjd
      ? c.isUsingLibjd && c.activeSchemeKey == key
      : active && package!.inUse && current && c.hasUsableBuild;
  if (package?.hasPackageZip != true && c.shouldFetchRemoteSchemeLogo(key)) {
    unawaited(c.ensureRemoteSchemeLogo(key));
  }

  final deployLabel = c.hasPackageDeployProgress
      ? c.packageDeployLabel(key)
      : c.isDeploying && c.deployingSchemeKey == key
      ? AppStrings.deploying
      : null;
  final queued = deployLabel == AppStrings.packageDeployQueued;
  final deploying = deployLabel != null && !queued;
  final failures = c.deploySteps.where(
    (step) => step.state == DeployStepState.failed,
  );
  final someoneFailed = failures.any((step) => step.packageKey != null);
  final failedSteps = failures.where(
    (step) =>
        step.packageKey == key ||
        step.packageKey == 'builtin/$key' ||
        (active && !someoneFailed && step.packageKey == null),
  );
  final deployFailed = failedSteps.isNotEmpty;
  final needsDeploy =
      active &&
      !c.prefersLibjd &&
      !c.isDeploying &&
      (deployFailed || (current && local?.deployed == false));
  final deployError = c.packageDeployError(key);
  final removing = c.removingSchemeKey == key;
  final download = removing ? null : schemeDownload(c, key);
  final conversion = conversionJob(c, key);
  final running =
      removing || download != null || deploying || conversion != null;

  SchemeAction action(String label, IconData icon, VoidCallback onPress) =>
      (label: label, icon: icon, busy: false, onPress: c.busy ? null : onPress);
  final actions = <SchemeAction>[
    if (update != null && !removing && download == null)
      action(
        AppStrings.update,
        AppIcons.circleArrowUp,
        () => c.updateSchemePackage(key),
      ),
    if (removing)
      busyAction('正在卸载…')
    else if (download != null)
      download.action
    else if (deploying)
      busyAction(AppStrings.deploying)
    else if (deployLabel != null || inUse)
      ...const <SchemeAction>[]
    else if (package == null)
      if (isLocal)
        ...const <SchemeAction>[]
      else
        action(
          AppStrings.download,
          AppIcons.download,
          () => c.installSchemePackage(key),
        )
    else if (needsDeploy)
      action(
        AppStrings.deploy,
        AppIcons.playerPlay,
        () => c.deploy(schemeKey: key),
      )
    else if (active || package.hasPackageZip)
      action(
        // Makes it the active one, which also deploys or converts it.
        (c.prefersLibjd ? !c.usesImportedLibjd(key) : deployFailed)
            ? AppStrings.deploy
            : '使用',
        AppIcons.playerPlay,
        onActivate ?? () => c.activateSchemePackage(key),
      )
    else if (!isLocal)
      action(
        AppStrings.download,
        AppIcons.download,
        () => c.downloadSchemePackage(key),
      ),
  ];

  final variant = _xmjdVariants[key];
  return SchemeView(
    schemeKey: key,
    name: variant == null
        ? c.packageDisplayName(key)
        : '${schemes['xmjd']}·$variant',
    variants: variant == null
        ? null
        : (
            key: const ValueKey('xmjd-variant-title'),
            options: _xmjdVariants,
            selected: key,
            onSelect: c.busyOutsideDeployment ? null : c.selectScheme,
          ),
    subtitle: schemeCatalogSubtitle(c, key),
    version: package == null
        ? c.latestSchemeVersionFor(key)
        : package.version?.trim(),
    nextVersion: update?.latestVersion,
    origin: isBundledSchemePackage(key)
        ? '内置'
        : package?.source == 'market'
        ? '在线市场'
        : package?.git != null
        ? 'Git'
        : isLocal
        ? '本地'
        : null,
    inUse: inUse,
    actions: actions,
    badges: [
      if (inUse) inUseBadge,
      if (!running) ...[
        if (queued)
          queuedBadge
        else if (!c.prefersLibjd && !c.isDeploying && deployFailed)
          (label: AppStrings.deployFailed, tone: Tone.error, icon: null)
        else if (needsDeploy)
          c.autoDeployQueued
              ? queuedBadge
              : (
                  label: AppStrings.pendingDeploy,
                  tone: Tone.warning,
                  icon: null,
                )
        else if (c.prefersLibjd &&
            package?.hasPackageZip == true &&
            !inUse)
          conversionBadge(converted: c.usesImportedLibjd(key)),
        if (update != null && !queued) updateBadge,
      ],
    ],
    job: download?.job ?? conversion,
    errors: [
      if (deployError != null)
        deployError.startsWith('部署失败') ? deployError : '部署失败：$deployError'
      else if (!deploying)
        for (final step in failedSteps) step.message,
      if (c.scheme == key) ?c.releaseError,
    ],
    menu: isLocal && package == null
        ? const []
        : _menu(context, c, key, package, deployFailed: deployFailed),
  );
}

List<List<MenuEntry>> _menu(
  BuildContext context,
  AppController c,
  String key,
  InstalledPackageDto? package, {
  required bool deployFailed,
}) {
  final isLocal = c.isLocalScheme(key);
  final active = package?.active == true;
  final url =
      schemeRepositoryUrls[key] ??
      recommendedSchemes[key]?.url ??
      package?.git?.repoUrl;
  final hide = (!isLocal || isBundledSchemePackage(key)) && key != 'keytao'
      ? hideEntry(c, key)
      : null;
  final news = key == 'keytao'
      ? MenuEntry(
          AppStrings.changelog,
          icon: AppIcons.fileDescription,
          onPress: () => showChangelog(context, c),
        )
      : null;
  if (package == null) {
    return [
      [?news],
      [if (url != null) repositoryEntry(c, url), ?hide],
    ];
  }

  VoidCallback? idle(VoidCallback run) => c.busy ? null : run;
  VoidCallback? free(VoidCallback run) => c.busyOutsideDeployment ? null : run;
  final git = package.git;
  final synced = c.syncedSchemes.contains(key);
  final buildCache = active ? null : package.buildCacheBytes;
  final imeJdCache = c.prefersLibjd ? null : package.imeJdCacheBytes;
  return [
    [
      ?news,
      if (git != null || schemeRepositoryUrls.containsKey(key))
        checkUpdateEntry(c, key),
      if (git != null)
        MenuEntry(
          '同步更新',
          icon: AppIcons.gitBranch,
          onPress: idle(() => c.downloadSchemePackage(key)),
        )
      else if (isLocal)
        MenuEntry(
          '重新导入',
          icon: AppIcons.folderOpen,
          onPress: idle(() => showLocalImport(context, c, schemeKey: key)),
        ),
      if (active &&
          !isLocal &&
          !package.hasPackageZip &&
          c.schemeUpdateFor(key) == null)
        MenuEntry(
          AppStrings.download,
          icon: AppIcons.download,
          onPress: idle(() => c.downloadSchemePackage(key)),
        ),
      if (active && !c.prefersLibjd) deployEntry(c, key),
      if (!c.prefersLibjd &&
          (deployFailed || c.packageDeployError(key) != null))
        MenuEntry(
          isLocal ? '修复并重新部署' : '备份并重下修复',
          icon: AppIcons.tools,
          onPress: idle(() => c.repairSchemePackage(key)),
        ),
    ],
    [
      if (!c.prefersLibjd || package.hasPackageZip)
        MenuEntry(
          c.prefersLibjd
              ? selectConversionSchemaLabel
              : AppStrings.selectSchemas,
          icon: AppIcons.listCheck,
          onPress: free(
            () => showPackageSchemaSelection(
              context,
              c,
              key,
              convert: c.prefersLibjd,
            ),
          ),
        ),
      if (!c.prefersLibjd &&
          (c.showModelLibrary ||
              (package.hasPackageZip && (isLocal || git != null))))
        modelEntry(context, c, key),
      if (package.supportsUserWords)
        MenuEntry(
          '自造词',
          icon: AppIcons.book,
          onPress: free(() => openUserWords(context, c, schemeKey: key)),
        ),
      if (git != null && !recommendedSchemes.containsKey(key))
        MenuEntry(
          '配置 Git 来源',
          icon: AppIcons.settings,
          onPress: idle(
            () => showGitSchemeDialog(context, c, existing: package),
          ),
        ),
      if (!c.isMobile)
        MenuEntry(
          '打开方案目录',
          icon: AppIcons.folderOpen,
          onPress: () => c.openSchemeDirectory(key),
        ),
      if (url != null) repositoryEntry(c, url),
      ?hide,
      for (final (imeJd, bytes, label) in [
        (false, buildCache, '释放编译缓存'),
        (true, imeJdCache, '释放 ime-jd 词典'),
      ])
        if (bytes != null && bytes > BigInt.zero)
          MenuEntry(
            '$label (${formatLogBytes(bytes)})',
            icon: AppIcons.archive,
            onPress: idle(
              () => _releaseCache(context, c, key, label, bytes, imeJd: imeJd),
            ),
          ),
    ],
    [
      if (isShareableSchemePackage(c, key, package))
        MenuEntry(
          '分享到在线市场',
          icon: AppIcons.buildingStore,
          onPress: free(
            () => openMarketShare(
              context,
              c,
              kind: MarketKindDto.scheme,
              localId: key,
            ),
          ),
        ),
      if (package.hasPackageZip) exportEntry(c, key),
      if (active && c.accountUser != null)
        MenuEntry(
          '上传',
          icon: AppIcons.upload,
          onPress: c.busyOutsideDeployment || !package.hasPackageZip
              ? null
              : () => showCloudPackageTransfer(context, c, schemeKey: key),
        ),
      if (c.accountUser != null)
        MenuEntry(
          '随账号同步',
          icon: AppIcons.cloud,
          checked: synced,
          onPress: free(() => c.setSchemeAccountSync(key, !synced)),
        ),
    ],
    [
      uninstallEntry(
        context,
        c.packageDisplayName(key),
        () => c.busy ? null : () => c.removeSchemePackage(key),
      ),
    ],
  ];
}

Future<void> _releaseCache(
  BuildContext context,
  AppController c,
  String key,
  String label,
  BigInt bytes, {
  required bool imeJd,
}) async {
  final sure = await confirm(
    context,
    title: label,
    text:
        '${c.packageDisplayName(key)}可释放 ${formatLogBytes(bytes)}。'
        '此次释放仅涉及可重新生成的文件。'
        '${imeJd ? '切换到 ime-jd 后可重新转换词库。' : '下次在 App 中启用方案时将重新部署。'}',
    ok: '确认释放',
  );
  if (sure) await c.releasePackageCache(key, imeJd: imeJd);
}
