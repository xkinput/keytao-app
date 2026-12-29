import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import 'model_settings.dart';

typedef SchemeAction = ({
  String label,
  IconData icon,
  bool busy,
  VoidCallback? onPress,
});

typedef SchemeBadge = ({String label, Tone tone, IconData? icon});

typedef SchemeJob = ({String label, double? value});

/// The versions of a scheme that share one card.
typedef SchemeVariants = ({
  Key key,
  Map<String, String> options,
  String selected,
  ValueChanged<String>? onSelect,
});

/// What the library shows of one package, as a card or as a line.
@immutable
class SchemeView {
  const SchemeView({
    required this.schemeKey,
    required this.name,
    this.variants,
    this.subtitle,
    this.version,
    this.nextVersion,
    this.origin,
    this.inUse = false,
    this.actions = const [],
    this.badges = const [],
    this.job,
    this.errors = const [],
    this.menu = const [],
  });

  final String schemeKey;
  final String name;
  final SchemeVariants? variants;

  /// Short summary with download size shown when no version is present.
  final String? subtitle;
  final String? version;

  /// The version an update brings.
  final String? nextVersion;

  /// 内置, Git, 本地 or 账号方案.
  final String? origin;
  final bool inUse;
  final List<SchemeAction> actions;
  final List<SchemeBadge> badges;

  /// A running download or conversion.
  final SchemeJob? job;
  final List<String> errors;

  /// 使用/更新 · 管理 · 导出分享 · 危险.
  final List<List<MenuEntry>> menu;

  /// The version and where it is from. A [full] one also names the version an
  /// update replaces.
  String? caption({required bool full}) {
    final version = this.version ?? '';
    final sub = subtitle?.trim() ?? '';
    final text = nextVersion == null
        ? [
            if (version.isNotEmpty) version else if (sub.isNotEmpty) sub,
            ?origin,
          ].join(' · ')
        : full && version.isNotEmpty
        ? '$version → $nextVersion'
        : nextVersion!;
    return text.isEmpty ? null : text;
  }

  /// Version when known, else subtitle or origin, for the single line below a
  /// compact card.
  String? get compactCaption {
    final version = this.version?.trim() ?? '';
    if (version.isNotEmpty) return version;
    final sub = subtitle?.trim() ?? '';
    // Narrow cards have room for one part: the size, else the note.
    if (sub.isNotEmpty) return sub.split(' · ').last;
    final origin = this.origin?.trim() ?? '';
    return origin.isEmpty ? null : origin;
  }
}

/// Short summary for [key], combining its catalog note with the CDN download
/// size when available (never a hardcoded number).
String? schemeCatalogSubtitle(AppController c, String key) {
  final note = schemeCatalogSubtitles[key]?.trim();
  if (note == null || note.isEmpty) return null;
  final bytes = c.schemeDownloadSizes[key];
  if (bytes == null || bytes <= BigInt.zero) return note;
  return '$note · ${formatSetupDownloadSize(bytes)}';
}

const SchemeBadge inUseBadge = (
  label: '使用中',
  tone: Tone.accent,
  icon: AppIcons.check,
);

const SchemeBadge updateBadge = (label: '可更新', tone: Tone.warning, icon: null);

const SchemeBadge queuedBadge = (
  label: AppStrings.packageDeployQueued,
  tone: Tone.warning,
  icon: null,
);

SchemeBadge conversionBadge({required bool converted}) => converted
    ? (label: '已转换', tone: Tone.success, icon: null)
    : (label: '待转换', tone: Tone.warning, icon: null);

/// A job that shows only that it runs.
SchemeAction busyAction(String label) =>
    (label: label, icon: AppIcons.refresh, busy: true, onPress: null);

/// The running download of [key]: a bar with 取消 while it can be stopped,
/// after that a busy button.
({SchemeJob? job, SchemeAction action})? schemeDownload(
  AppController c,
  String key,
) {
  if (c.installingSchemeKey != key || c.isImportingLibjd) return null;
  final percent = c.installProgress?.percent ?? 0;
  if (!c.canCancelDownload) {
    return (
      job: null,
      action: busyAction(
        percent > 0
            ? '${AppStrings.installing} $percent%'
            : AppStrings.installing,
      ),
    );
  }
  return (
    job: downloadJob(percent),
    action: (
      label: AppStrings.cancel,
      icon: AppIcons.x,
      busy: false,
      onPress: c.cancelDownload,
    ),
  );
}

SchemeJob downloadJob(int percent) =>
    (label: '下载中', value: percent > 0 ? percent / 100 : null);

/// The running conversion for ime-jd of [key].
SchemeJob? conversionJob(AppController c, String key) =>
    c.isImportingLibjd && c.installingSchemeKey == key
    ? (
        label: c.installProgress?.message ?? c.progress,
        value: switch (c.installProgress) {
          final progress? => progress.percent / 100,
          null => c.installFraction,
        },
      )
    : null;

MenuEntry checkUpdateEntry(AppController c, String key) {
  final checking = c.checkingSchemePackages.contains(key);
  return MenuEntry(
    checking ? AppStrings.checking : AppStrings.checkUpdate,
    icon: AppIcons.refresh,
    onPress: c.busyOutsideDeployment || checking
        ? null
        : () => c.checkSchemePackageUpdate(key),
  );
}

MenuEntry deployEntry(AppController c, String key) => MenuEntry(
  '重新部署',
  icon: AppIcons.playerPlay,
  onPress: c.canDeploy ? () => c.deploy(schemeKey: key) : null,
);

MenuEntry modelEntry(
  BuildContext context,
  AppController c,
  String key, {
  String label = AppStrings.grammarModelMenu,
}) => MenuEntry(
  label,
  icon: AppIcons.cpu,
  onPress: c.busyOutsideDeployment
      ? null
      : () => showModelSettings(context, c, key),
);

MenuEntry repositoryEntry(AppController c, String url) =>
    MenuEntry('仓库地址', icon: AppIcons.externalLink, onPress: () => c.open(url));

MenuEntry hideEntry(AppController c, String key) => MenuEntry(
  '隐藏方案',
  icon: AppIcons.eyeOff,
  onPress: c.canHideScheme(key)
      ? () async {
          await c.setSchemeHidden(key, true);
          if (c.isSchemeHidden(key)) c.showToast('可从「添加方案」恢复');
        }
      : null,
);

MenuEntry exportEntry(AppController c, String key) => MenuEntry(
  '导出方案 ZIP',
  icon: AppIcons.fileZip,
  onPress: c.busyOutsideDeployment ? null : () => c.exportSchemeZip(key),
);

/// [remove] is null while the package cannot be removed. It is asked again
/// after the question, for a job may have started meanwhile.
MenuEntry uninstallEntry(
  BuildContext context,
  String name,
  VoidCallback? Function() remove,
) => MenuEntry(
  AppStrings.uninstall,
  icon: AppIcons.trash,
  danger: true,
  onPress: remove() == null
      ? null
      : () async {
          final sure = await confirm(
            context,
            title: '卸载$name？',
            text: '方案文件会被删除，自造词会保留。',
            ok: AppStrings.uninstall,
            danger: true,
          );
          if (sure) remove()?.call();
        },
);
