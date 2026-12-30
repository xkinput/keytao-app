import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:material_ui/material_ui.dart';

import '../app/controller.dart';
import '../app/options.dart';
import '../rust/api/types.dart';
import 'features/ai/plans.dart';
import 'app_icons.dart';
import 'components/components.dart';
import 'update_notes.dart';

/// Everything that is waiting for the user, above the content of every main
/// page.
class PageNotices extends StatelessWidget {
  const PageNotices({
    super.key,
    required this.controller,
    this.quota = true,
    this.updates = true,
  });
  final AppController controller;

  /// Off where the page itself deals with the AI quota.
  final bool quota;

  /// Off on a page above another one, which shows them already.
  final bool updates;

  /// Whether there is anything to show: a page leaves no gap for nothing.
  static bool any(
    AppController c, {
    required bool quota,
    required bool updates,
  }) =>
      quota && c.showGlobalAiQuotaBanner ||
      updates &&
          !c.onboardingBlocking &&
          (c.appUpdate?.hasUpdate == true ||
              c.visibleSchemeUpdates.isNotEmpty) ||
      _error(c) != null;

  /// macOS shows it in a dialog.
  static String? _error(AppController c) =>
      c.info.platform == BridgePlatform.macOs ? null : c.unhandledError;

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: AppSpace.s8,
    children: [
      if (quota && controller.showGlobalAiQuotaBanner)
        AiQuotaBanner(
          controller: controller,
          notice: controller.aiQuotaNotice!,
        ),
      if (updates && !controller.onboardingBlocking) ...[
        if (controller.appUpdate?.hasUpdate == true)
          AppUpdateBanner(controller: controller),
        for (final update in controller.visibleSchemeUpdates)
          SchemeUpdateBanner(controller: controller, update: update),
      ],
      if (_error(controller) case final error?)
        SelectionArea(
          child: NoticeBanner(tone: Tone.error, title: error),
        ),
    ],
  );
}

class AiQuotaBanner extends StatelessWidget {
  const AiQuotaBanner({
    super.key,
    required this.controller,
    required this.notice,
  });
  final AppController controller;
  final AiQuotaNotice notice;

  @override
  Widget build(BuildContext context) => NoticeBanner(
    key: const ValueKey('ai-quota-exhausted-banner'),
    tone: Tone.warning,
    title: notice.title,
    description: notice.detail,
    actions: [
      AppButton(
        notice.actionLabel,
        key: const ValueKey('ai-quota-banner-action'),
        rank: ButtonRank.primary,
        onPress: () => showAiSubscriptionDialog(
          context,
          controller,
          reason: notice.reason,
        ),
      ),
    ],
    dismissKey: const ValueKey('ai-quota-banner-dismiss'),
    onDismiss: controller.dismissGlobalAiQuotaBanner,
  );
}

/// The state of an App update in words and buttons, for the banner and for
/// the dialog of 检查更新.
class AppUpdateView {
  AppUpdateView(BuildContext context, this.controller, this.update)
    : _locale = Localizations.localeOf(context);

  final AppController controller;
  final AppUpdateDto update;
  final Locale _locale;

  String get version {
    final latest = update.tagName.isNotEmpty
        ? update.tagName
        : 'v${update.latestVersion}';
    return '$latest，${AppStrings.currentVersion(update.currentVersion)}';
  }

  /// The client the update belongs to.
  String get runtime => update.runtime == 'exact' ? 'Exact' : 'Flutter';

  /// Progress or the last error.
  Widget? details() {
    if (controller.appUpdateBusy) {
      return VisibleListenableBuilder(
        listenable: controller.progressListenable,
        builder: (context, _) {
          final progress = controller.appUpdateProgress;
          return AppProgress(
            label:
                progress?.message ??
                switch (controller.appUpdateAction) {
                  AppUpdateAction.download => AppStrings.appUpdateDownloading(
                    _locale,
                  ),
                  AppUpdateAction.restart => AppStrings.appUpdateInstalling(
                    _locale,
                  ),
                  _ => AppStrings.appUpdateOpening(_locale),
                },
            value: progress == null ? null : progress.percent / 100,
          );
        },
      );
    }
    final error = controller.appUpdateActionError;
    if (error == null) return null;
    return Builder(
      builder: (context) => ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 160),
        child: SingleChildScrollView(
          primary: false,
          child: SelectionArea(
            child: Text(
              error,
              style: AppType.body.copyWith(color: AppPalette.of(context).error),
            ),
          ),
        ),
      ),
    );
  }

  /// The main action first. In a [dialog] it is the primary one. A banner
  /// waits for the scheme that is updating.
  List<Widget> actions({bool dialog = false}) {
    if (controller.appUpdateBusy) return const [];
    final action = controller.appUpdateAction;
    final restart = action == AppUpdateAction.restart;
    final ready = dialog || controller.installingSchemeKey == null;
    final run = ready && controller.canRunAppUpdate;
    final download = ready && controller.canDownloadAppUpdate;
    final (label, icon) = switch (action) {
      AppUpdateAction.download => (
        AppStrings.downloadAppUpdatePackage(_locale),
        AppIcons.download,
      ),
      AppUpdateAction.openPackage => (
        AppStrings.openAppUpdatePackage(_locale),
        AppIcons.archive,
      ),
      AppUpdateAction.restart => (
        AppStrings.restartForAppUpdate(_locale),
        null,
      ),
      AppUpdateAction.openLink => (
        AppStrings.downloadAppUpdate(_locale),
        AppIcons.externalLink,
      ),
    };
    final error = controller.appUpdateActionError;
    return [
      AppButton(
        label,
        icon: dialog ? null : icon,
        rank: dialog || restart ? ButtonRank.primary : ButtonRank.secondary,
        onPress: (action == AppUpdateAction.download ? download : run)
            ? controller.openAppUpdate
            : null,
      ),
      // A dialog with an error has no room for it. The banner has.
      if (restart && !(dialog && error != null))
        AppButton(
          AppStrings.openAppUpdatePackage(_locale),
          onPress: run
              ? () => controller.openAppUpdate(interactive: true)
              : null,
        ),
      if (error != null) ...[
        if (restart || action == AppUpdateAction.openPackage)
          AppButton(
            AppStrings.redownloadAppUpdatePackage(_locale),
            onPress: download
                ? () => controller.openAppUpdate(redownload: true)
                : null,
          ),
        AppButton(
          AppStrings.copyAppUpdateError(_locale),
          icon: dialog ? null : AppIcons.copy,
          rank: dialog ? ButtonRank.secondary : ButtonRank.ghost,
          onPress: !ready
              ? null
              : () async {
                  await Clipboard.setData(ClipboardData(text: error));
                  controller.showToast(
                    AppStrings.appUpdateErrorCopied(_locale),
                  );
                },
        ),
      ],
    ];
  }
}

/// Shows the update dialog for both the notice banner and 检查更新.
Future<void> showAppUpdateDialog(
  BuildContext context,
  AppController controller, [
  AppUpdateDto? initial,
]) => showAppDialog<void>(
  context,
  builder: (context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) {
      final update = controller.appUpdate ?? initial;
      if (update == null) return const SizedBox.shrink();
      final view = AppUpdateView(context, controller, update);
      final notes = update.notes.trim();
      return DialogPane(
        title: AppStrings.appUpdate,
        actions: [
          AppButton(AppStrings.close, onPress: () => Navigator.pop(context)),
          ...view.actions(dialog: true).reversed,
        ],
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: AppSpace.s16,
          children: [
            Row(
              spacing: AppSpace.s12,
              children: [
                Expanded(
                  child: Text(
                    view.version,
                    style: AppType.body
                        .merge(AppType.tabular)
                        .copyWith(color: AppPalette.of(context).muted),
                  ),
                ),
                StatusBadge(view.runtime),
              ],
            ),
            ?view.details(),
            if (notes.isNotEmpty) UpdateNotes(notes),
          ],
        ),
      );
    },
  ),
);

class AppUpdateBanner extends StatelessWidget {
  const AppUpdateBanner({super.key, required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final update = controller.appUpdate!;
    final view = AppUpdateView(context, controller, update);
    final actions = [...view.actions()];
    if (update.notes.trim().isNotEmpty) {
      final changelog = AppButton(
        AppStrings.changelog,
        onPress: () => showAppUpdateDialog(context, controller, update),
      );
      actions.insert(actions.isEmpty ? 0 : 1, changelog);
    }
    return NoticeBanner(
      icon: AppIcons.circleArrowUp,
      title: AppStrings.appUpdate,
      description: view.version,
      actions: actions,
      child: controller.appUpdateBusy ? _below(view.details()) : view.details(),
    );
  }
}

/// The progress, 8 below the text of a banner.
Widget _below(Widget? child) => Padding(
  padding: const EdgeInsets.only(top: AppSpace.s8),
  child: child,
);

class SchemeUpdateBanner extends StatelessWidget {
  const SchemeUpdateBanner({
    super.key,
    required this.controller,
    required this.update,
  });
  final AppController controller;
  final SchemeUpdateDto update;

  @override
  Widget build(BuildContext context) => VisibleListenableBuilder(
    listenable: controller.progressListenable,
    builder: (context, _) {
      final c = controller, key = update.schemeKey;
      final deploying = c.hasPackageDeployProgress
          ? c.packageDeployLabel(key)
          : c.isDeploying && c.deployingSchemeKey == key
          ? AppStrings.deploying
          : null;
      final installing = deploying == null && c.installingSchemeKey == key;
      final converting = installing && c.isImportingLibjd;
      final loadingApp =
          c.appUpdateBusy && c.appUpdateAction == AppUpdateAction.download;
      final percent = installing
          ? c.installProgress?.percent.clamp(0, 100)
          : null;

      String text(String? value, String fallback) =>
          value == null || value.trim().isEmpty ? fallback : value.trim();
      final status = deploying == AppStrings.packageDeployQueued
          ? deploying!
          : deploying != null
          ? text(
              c.deploySteps
                  .where((step) => step.state == DeployStepState.neutral)
                  .lastOrNull
                  ?.message,
              text(c.progress, AppStrings.deployingLibrime),
            )
          : text(
              c.installProgress?.message,
              converting ? text(c.progress, '正在转换词库…') : '正在更新…',
            );

      return NoticeBanner(
        icon: AppIcons.circleArrowUp,
        title: c.packageDisplayName(key),
        description: '→ ${update.latestVersion}',
        actions: [
          if (deploying == null && !installing)
            AppButton(
              AppStrings.update,
              onPress: c.busy || loadingApp
                  ? null
                  : () => c.updateSchemePackage(key),
            )
          else if (installing && !converting && c.canCancelDownload)
            AppButton(
              AppStrings.cancel,
              icon: AppIcons.x,
              onPress: c.cancelDownload,
            ),
        ],
        dismissLabel: AppStrings.close,
        onDismiss: c.busy ? null : () => c.dismissSchemeUpdate(update),
        child: deploying == null && !installing
            ? null
            : _below(
                AppProgress(
                  label: status,
                  value: !installing
                      ? null
                      : percent != null && percent > 0
                      ? percent / 100
                      : c.installFraction,
                ),
              ),
      );
    },
  );
}
