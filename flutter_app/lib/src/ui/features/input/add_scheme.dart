import 'dart:async' show unawaited;

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import 'git_scheme.dart';
import 'package_orphans.dart';
import 'schema_selection.dart';

/// 添加方案: imports, hidden schemes, saved Git sources and maintenance.
/// [context] is the page, which stays when the dialog makes room for another.
void showAddScheme(BuildContext context, AppController c) =>
    showAppDialog<void>(
      context,
      large: true,
      builder: (dialog) => ListenableBuilder(
        listenable: c,
        builder: (_, _) => DialogPane(
          title: '添加方案',
          actions: [
            AppButton(AppStrings.close, onPress: () => Navigator.pop(dialog)),
          ],
          child: _AddScheme(
            controller: c,
            open: (show) {
              Navigator.pop(dialog);
              show(context);
            },
          ),
        ),
      ),
    );

class _AddScheme extends StatelessWidget {
  const _AddScheme({required this.controller, required this.open});
  final AppController controller;

  /// Closes this dialog and opens the next one.
  final void Function(void Function(BuildContext page) show) open;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final hidden = c.hiddenSchemes.where(c.isSchemeHidden);
    final remembered = c.rememberedGitSchemes.where(
      (package) =>
          c.installedPackageFor(package.schemeKey) == null &&
          !recommendedSchemes.containsKey(package.schemeKey),
    );
    VoidCallback? next(void Function(BuildContext page) show) =>
        c.busy ? null : () => open(show);
    return Column(
      key: const ValueKey('scheme-add-menu'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s16,
      children: [
        _group('自行导入', [
          SettingTile.action(
            key: const ValueKey('add-local-scheme'),
            label: '导入本地方案',
            icon: AppIcons.folderOpen,
            onPress: next((page) => showLocalImport(page, c)),
          ),
          SettingTile.action(
            key: const ValueKey('add-custom-scheme'),
            label: '从 Git 添加',
            icon: AppIcons.gitBranch,
            onPress: next((page) => showGitSchemeDialog(page, c)),
          ),
        ]),
        if (hidden.isNotEmpty)
          _group('已隐藏方案', [
            for (final key in hidden)
              SettingTile.action(
                key: ValueKey('add-hidden-scheme-$key'),
                label: c.packageDisplayName(key),
                icon: AppIcons.eye,
                endIcon: AppIcons.plus,
                onPress: c.busy ? null : () => c.setSchemeHidden(key, false),
              ),
          ]),
        if (remembered.isNotEmpty)
          _group('已保存的 Git 来源', [
            for (final package in remembered)
              SettingTile.action(
                key: ValueKey(
                  'add-remembered-git-scheme-${package.schemeKey}',
                ),
                label: package.displayName ?? package.schemeKey,
                description: package.git?.repoUrl,
                icon: AppIcons.gitBranch,
                onPress: next(
                  (page) => showGitSchemeDialog(page, c, existing: package),
                ),
              ),
          ]),
        _group('方案维护', [
          SettingTile.action(
            label: '清理残留文件',
            icon: AppIcons.trash,
            onPress: next((page) => showPackageOrphans(page, c)),
          ),
        ]),
      ],
    );
  }

  Widget _group(String title, List<Widget> children) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: AppSpace.s8,
    children: [
      ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 32),
        child: Align(
          alignment: AlignmentDirectional.centerStart,
          child: Semantics(
            header: true,
            child: Text(title, style: AppType.strong),
          ),
        ),
      ),
      SettingGroup(children: children),
    ],
  );
}

/// 添加本地方案. With [schemeKey] the import replaces that scheme.
void showLocalImport(
  BuildContext context,
  AppController c, {
  String? schemeKey,
}) {
  void start(BuildContext dialog, {bool? fromArchive}) {
    Navigator.pop(dialog);
    unawaited(
      c.importLocalScheme(
        schemeKey: schemeKey,
        fromArchive: fromArchive,
        selectSchemas: (inspection) async => context.mounted
            ? showLocalImportSchemaSelection(context, inspection)
            : null,
      ),
    );
  }

  const sourceKey = ValueKey('import-local-source-button');
  showAppDialog<void>(
    context,
    builder: (dialog) => DialogPane(
      title: schemeKey == null ? '添加本地方案' : '重新导入本地方案',
      actions: [
        AppButton(AppStrings.cancel, onPress: () => Navigator.pop(dialog)),
        if (c.supportsUnifiedLocalSchemePicker)
          AppButton(
            '去选择',
            key: sourceKey,
            rank: ButtonRank.primary,
            onPress: () => start(dialog),
          )
        else
          AppMenu(
            key: sourceKey,
            trigger:
                (
                  context, {
                  required open,
                  required toggle,
                  required focusNode,
                }) => AppButton(
                  '去选择',
                  rank: ButtonRank.primary,
                  focusNode: focusNode,
                  expanded: open,
                  onPress: toggle,
                ),
            groups: [
              [
                MenuEntry(
                  '选择 Rime 文件夹',
                  icon: AppIcons.folderOpen,
                  onPress: () => start(dialog, fromArchive: false),
                ),
                MenuEntry(
                  '选择 ZIP 或 7z 压缩包',
                  icon: AppIcons.fileZip,
                  onPress: () => start(dialog, fromArchive: true),
                ),
              ],
            ],
          ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpace.s16,
        children: [
          if (schemeKey != null)
            Text('导入后会替换现有的「${c.packageDisplayName(schemeKey)}」。'),
          const Text('请选择纯 Rime 文件夹，或选择 ZIP、7z 方案压缩包自动解压导入。'),
          Builder(
            builder: (context) => Text(
              '系统会自动过滤 build、sync、log 等运行目录。导入后的方案上限为 512 MB 和 10,000 个文件。'
              '${c.isMobile ? '手机端选取的压缩包另有 1 GB 上限。' : ''}',
              style: TextStyle(color: AppPalette.of(context).muted),
            ),
          ),
        ],
      ),
    ),
  );
}
