import 'dart:async' show unawaited;

import 'package:flutter/cupertino.dart' show CupertinoSlidingSegmentedControl;
import 'package:flutter/foundation.dart' show mergeSort;
import 'package:flutter/material.dart';
import 'package:forui/forui.dart';

import '../app/builtin_schemes.dart';
import '../app/controller.dart';
import '../app/options.dart';
import '../rust/api/core.dart' show GrammarModelItemDto;
import '../rust/api/types.dart' show PackageSchemaDto;
import 'git_scheme_dialog.dart';
import 'model_parameter_dialog.dart';
import 'progress.dart';
import 'package_orphans.dart';
import 'package_schema_selection.dart';
import 'app_icons.dart';
import 'settings.dart' show showCloudPackageTransfer;
import 'theme.dart';
import 'user_words.dart';
import 'widgets.dart';

void _showLocalSchemeImportDialog(
  BuildContext context,
  AppController c, {
  String? schemeKey,
}) {
  void startImport({bool? fromArchive}) {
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

  showFDialog<void>(
    context: context,
    builder: (dialogContext, _, animation) => AppDialog(
      title: schemeKey == null ? '添加本地方案' : '重新导入本地方案',
      animation: animation,
      actions: [
        ActionButton(
          AppStrings.cancel,
          onPress: () => Navigator.pop(dialogContext),
        ),
        if (c.supportsUnifiedLocalSchemePicker)
          ActionButton(
            '去选择',
            key: const ValueKey('import-local-source-button'),
            primary: true,
            icon: AppIcons.folderOpen,
            onPress: () {
              Navigator.pop(dialogContext);
              startImport();
            },
          )
        else
          FPopoverMenu(
            menuAnchor: Alignment.bottomRight,
            childAnchor: Alignment.topRight,
            menu: [
              FItemGroup(
                children: [
                  FItem(
                    key: const ValueKey('import-local-folder-item'),
                    prefix: const Icon(AppIcons.folderOpen, size: 15),
                    title: const Text('选择 Rime 文件夹'),
                    onPress: () {
                      Navigator.pop(dialogContext);
                      startImport(fromArchive: false);
                    },
                  ),
                  FItem(
                    key: const ValueKey('import-local-zip-item'),
                    prefix: const Icon(AppIcons.fileZip, size: 15),
                    title: const Text('选择 ZIP 或 7z 压缩包'),
                    onPress: () {
                      Navigator.pop(dialogContext);
                      startImport(fromArchive: true);
                    },
                  ),
                ],
              ),
            ],
            builder: (context, controller, _) => ActionButton(
              '去选择',
              key: const ValueKey('import-local-source-button'),
              primary: true,
              icon: AppIcons.folderOpen,
              onPress: controller.toggle,
            ),
          ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '请选择纯 Rime 文件夹，或选择 ZIP、7z 方案压缩包自动解压导入。',
            style: dialogContext.theme.typography.body.sm,
          ),
          const SizedBox(height: 10),
          Text(
            '系统会自动过滤 build、sync、log 等运行目录。导入后的方案上限为 512 MB 和 10,000 个文件。'
            '${c.isMobile ? '手机端选取的压缩包另有 1 GB 上限。' : ''}',
            style: dialogContext.theme.typography.body.sm.copyWith(
              color: AppPalette.of(dialogContext).muted,
            ),
          ),
        ],
      ),
    ),
  );
}

void showChangelog(BuildContext context, AppController c, String body) {
  showFDialog<void>(
    context: context,
    builder: (context, _, animation) => AppDialog(
      title: c.changelogTitle!,
      animation: animation,
      actions: [
        ActionButton(
          AppStrings.close,
          primary: true,
          onPress: () => Navigator.pop(context),
        ),
      ],
      child: SizedBox(
        width: 560,
        child: SelectableText(
          body,
          style: context.theme.typography.body.sm.copyWith(
            fontFamily: 'monospace',
          ),
        ),
      ),
    ),
  );
}

class SchemeLibrarySections extends StatefulWidget {
  const SchemeLibrarySections({super.key, required this.controller});
  final AppController controller;

  @override
  State<SchemeLibrarySections> createState() => _SchemeLibrarySectionsState();
}

class _SchemeLibrarySectionsState extends State<SchemeLibrarySections> {
  Future<List<BundledSchemeChoice>>? _bundled;
  late bool _storageReady;
  String? _addingBundled;
  String? _bundleError;

  void _moveTag(SchemeLibraryTag tag, SchemeLibraryTag target) {
    final order = widget.controller.schemeLibraryTagOrder;
    final index = order.indexOf(target);
    setState(() => order.insert(index, order.removeAt(order.indexOf(tag))));
    unawaited(widget.controller.saveSchemeLibraryPreferences());
  }

  Widget _filterTags(BuildContext context, List<SchemeLibraryTag> order) {
    final c = widget.controller;
    final selected = c.schemeLibraryTags;
    final all = order.every(selected.contains);
    final recommended = order.every(
      (tag) => selected.contains(tag) ==
          SchemeLibraryTag.recommended.contains(tag),
    );
    final mode = all ? true : (recommended ? false : null);
    final palette = AppPalette.of(context);
    final accent = ChromeAccent.of(context);
    Widget tagButton(SchemeLibraryTag tag) {
      final checked = selected.contains(tag);
      final button = Semantics(
        checked: checked,
        child: ActionButton(
          tag.label,
          key: ValueKey('scheme-tag-${tag.name}'),
          compact: true,
          success: checked,
          icon: checked ? AppIcons.check : AppIcons.gripVertical,
          tooltip: c.isMobile ? null : '拖动排序',
          onPress: () {
            setState(() {
              if (!selected.remove(tag)) selected.add(tag);
            });
            unawaited(c.saveSchemeLibraryPreferences());
          },
        ),
      );
      final feedback = InheritedTheme.captureAll(
        context,
        Material(type: MaterialType.transparency, child: button),
      );
      return DragTarget<SchemeLibraryTag>(
        key: ValueKey(tag),
        onWillAcceptWithDetails: (details) => details.data != tag,
        onAcceptWithDetails: (details) => _moveTag(details.data, tag),
        builder: (_, candidates, _) {
          final child = Opacity(
            opacity: candidates.isEmpty ? 1 : .55,
            child: button,
          );
          return c.isMobile
              ? LongPressDraggable(
                  data: tag,
                  feedback: feedback,
                  childWhenDragging: Opacity(opacity: .35, child: button),
                  child: child,
                )
              : Draggable(
                  data: tag,
                  feedback: feedback,
                  childWhenDragging: Opacity(opacity: .35, child: button),
                  child: child,
                );
        },
      );
    }

    return Wrap(
      spacing: 8,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        CupertinoSlidingSegmentedControl<bool>(
          key: const ValueKey('scheme-filter-mode'),
          groupValue: mode,
          backgroundColor: palette.controlSurface,
          thumbColor: accent,
          children: {
            for (final (value, id, label) in const [
              (true, 'all', '全部'),
              (false, 'recommended', '推荐'),
            ])
              value: Padding(
                key: ValueKey('scheme-tag-$id'),
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
                child: Text(
                  label,
                  style: context.theme.typography.body.sm.copyWith(
                    color: mode == value
                        ? ChromeAccent.foreground(accent)
                        : palette.ink,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
          },
          onValueChanged: (value) {
            if (value == null) return;
            setState(() {
              selected
                ..clear()
                ..addAll(
                  value ? SchemeLibraryTag.values : SchemeLibraryTag.recommended,
                );
            });
            unawaited(c.saveSchemeLibraryPreferences());
          },
        ),
        for (final tag in order) tagButton(tag),
      ],
    );
  }

  void _resetBundled() {
    _storageReady = widget.controller.storageReady;
    _bundled = null;
  }

  Future<void> _addBundled(BundledSchemeChoice choice) async {
    if (_addingBundled != null || widget.controller.busy) return;
    setState(() {
      _addingBundled = choice.packageKey;
      _bundleError = null;
    });
    try {
      await widget.controller.addBundledScheme(choice);
    } catch (error) {
      if (mounted) setState(() => _bundleError = errorText(error));
    } finally {
      if (mounted) setState(() => _addingBundled = null);
    }
  }

  @override
  void initState() {
    super.initState();
    _resetBundled();
    widget.controller.addListener(_onControllerChanged);
    _onControllerChanged();
  }

  @override
  void didUpdateWidget(covariant SchemeLibrarySections oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      _resetBundled();
      oldWidget.controller.removeListener(_onControllerChanged);
      widget.controller.addListener(_onControllerChanged);
      _onControllerChanged();
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerChanged);
    super.dispose();
  }

  void _onControllerChanged() {
    if (widget.controller.isAndroid &&
        widget.controller.storageReady != _storageReady) {
      setState(_resetBundled);
    }
    if (!widget.controller.hasPendingSchemaSelectionPrompt) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final prompt = widget.controller.takePendingSchemaSelectionPrompt();
      if (prompt == null) return;
      unawaited(
        showPackageSchemaSelection(
          context,
          widget.controller,
          prompt.packageKey,
          activateOnConfirm: prompt.activateOnConfirm,
          convert: prompt.convert,
        ),
      );
    });
  }

  Future<void> _activate(String key) async {
    FocusManager.instance.primaryFocus?.unfocus();
    await widget.controller.activateSchemePackage(key);
  }

  void _showAddSchemes() {
    final c = widget.controller;
    final pageContext = context;
    showFDialog<void>(
      context: pageContext,
      builder: (dialogContext, _, animation) => ListenableBuilder(
        listenable: c,
        builder: (_, _) {
          final hidden = c.hiddenSchemes.where(c.isSchemeHidden);
          final remembered = c.rememberedGitSchemes.where(
            (package) =>
                c.installedPackageFor(package.schemeKey) == null &&
                !recommendedSchemes.containsKey(package.schemeKey),
          );
          void open(VoidCallback action) {
            Navigator.pop(dialogContext);
            action();
          }

          return AppDialog(
            title: '添加方案',
            animation: animation,
            constraints: const BoxConstraints(minWidth: 280, maxWidth: 720),
            actions: [
              ActionButton(
                AppStrings.close,
                onPress: () => Navigator.pop(dialogContext),
              ),
            ],
            child: Column(
              key: const ValueKey('scheme-add-menu'),
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 12,
              children: [
                const EyebrowLabel('自行导入'),
                ActionRow(
                  children: [
                    ActionButton(
                      '导入本地方案',
                      key: const ValueKey('add-local-scheme'),
                      icon: AppIcons.folderOpen,
                      onPress: c.busy
                          ? null
                          : () => open(
                              () =>
                                  _showLocalSchemeImportDialog(pageContext, c),
                            ),
                    ),
                    ActionButton(
                      '从 Git 添加',
                      key: const ValueKey('add-custom-scheme'),
                      icon: AppIcons.gitBranch,
                      onPress: c.busy
                          ? null
                          : () =>
                                open(() => showGitSchemeDialog(pageContext, c)),
                    ),
                  ],
                ),
                if (hidden.isNotEmpty) ...[
                  const EyebrowLabel('已隐藏方案'),
                  ActionRow(
                    children: [
                      for (final key in hidden)
                        ActionButton(
                          c.packageDisplayName(key),
                          key: ValueKey('add-hidden-scheme-$key'),
                          icon: AppIcons.eye,
                          onPress: c.busy
                              ? null
                              : () => c.setSchemeHidden(key, false),
                        ),
                    ],
                  ),
                ],
                if (remembered.isNotEmpty) ...[
                  const EyebrowLabel('已保存的 Git 来源'),
                  ActionRow(
                    children: [
                      for (final package in remembered)
                        ActionButton(
                          package.displayName ?? package.schemeKey,
                          key: ValueKey(
                            'add-remembered-git-scheme-${package.schemeKey}',
                          ),
                          icon: AppIcons.gitBranch,
                          onPress: c.busy
                              ? null
                              : () => open(
                                  () => showGitSchemeDialog(
                                    pageContext,
                                    c,
                                    existing: package,
                                  ),
                                ),
                        ),
                    ],
                  ),
                ],
                const EyebrowLabel('方案维护'),
                ActionRow(
                  children: [
                    ActionButton(
                      '清理残留文件',
                      icon: AppIcons.trash,
                      onPress: c.busy
                          ? null
                          : () =>
                                open(() => showPackageOrphans(pageContext, c)),
                    ),
                  ],
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) =>
      FutureBuilder<List<BundledSchemeChoice>>(
        future:
            widget.controller.startupStatus == null &&
                widget.controller.startupError == null
            ? (_bundled ??= widget.controller.listBundledSchemes())
            : null,
        builder: (context, result) => _library(context, result),
      );

  Widget _library(
    BuildContext context,
    AsyncSnapshot<List<BundledSchemeChoice>> result,
  ) {
    final c = widget.controller;
    final xmjdScheme = c.schemeFamily == 'xmjd'
        ? c.scheme
        : c.activeSchemeKey == 'xmjd-feiding'
        ? 'xmjd-feiding'
        : 'xmjd';
    String visibleKey(String key) =>
        xmjdVariantSchemes.containsKey(key) ? xmjdScheme : key;
    final installedAddons = {
      if (c.addon?.installed == true) 'easy_en',
      if (c.wanxiang?.installed == true) 'wanxiang',
      for (final entry in c.rimeAddons.entries)
        if (entry.value.installed) entry.key,
      for (final pkg in c.isolatedPackages)
        if (c.rimeAddons.containsKey(pkg.packageKey) ||
            pkg.packageKey == 'wanxiang')
          pkg.packageKey,
    };
    final addons = _addonCells(context, c);
    final bundled = {
      for (final choice in result.data ?? const <BundledSchemeChoice>[])
        choice.packageKey: choice,
    };
    final accountPackages = {
      if (c.accountUser != null)
        for (final p in c.cloudPackages)
          if (p['schemeKey'] is String && p['id'] is String)
            p['schemeKey'] as String: p,
    };
    final schemeKeys = <String>{
      for (final key in schemes.keys) visibleKey(key),
      for (final pkg in c.installedPackages) visibleKey(pkg.schemeKey),
      ...addons.keys,
      ...accountPackages.keys.map(visibleKey),
      ...recommendedSchemes.keys,
      ...bundled.keys,
    };
    final activeKey = visibleKey(c.activeSchemeKey);
    final downloaded = {
      for (final package in c.installedPackages)
        if (package.hasPackageZip) visibleKey(package.schemeKey),
      for (final package in c.isolatedPackages) visibleKey(package.packageKey),
      ...installedAddons,
      if (c.activeSchemeDownloaded || c.isUsingLibjd) activeKey,
    };
    final fallbackOrder = {
      if (schemeKeys.contains(activeKey) && downloaded.contains(activeKey))
        activeKey,
      ...schemeKeys,
    }.where((key) => !c.isSchemeHidden(key));
    final ordered = _libraryOrder(
      fallbackOrder,
      downloaded.contains,
      (key) => key == xmjdScheme
          ? c.schemeUsageCount('xmjd') + c.schemeUsageCount('xmjd-feiding')
          : c.schemeUsageCount(key),
    );
    final tags = {for (final key in ordered) key: _schemeLibraryTag(c, key)};
    final tagOrder = [
      for (final tag in c.schemeLibraryTagOrder)
        if (tag != SchemeLibraryTag.mine || tags.containsValue(tag)) tag,
    ];
    final filtered = [
      for (final tag in tagOrder)
        if (c.schemeLibraryTags.contains(tag))
          ...ordered.where((key) => tags[key] == tag),
      if (tagOrder.every(c.schemeLibraryTags.contains))
        ...ordered.where((key) => tags[key] == null),
    ];
    Widget cardFor(String key) {
      if (addons[key] case final addon?) return addon;
      final choice = bundled[key];
      if (c.installedPackageFor(key) == null) {
        if (choice != null) return _bundledCard(context, choice);
        final accountPackage = accountPackages[key];
        if (accountPackage != null && !schemes.containsKey(key)) {
          return _accountPackage(accountPackage);
        }
      }
      return SchemePackageRow(
        controller: c,
        schemeKey: key,
        onActivate: () => _activate(key),
      );
    }

    return Padding(
      padding: EdgeInsets.symmetric(
        horizontal: MediaQuery.sizeOf(context).width >= 720 ? 20 : 0,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _CardShelf(
            id: 'scheme',
            title: '方案库',
            noun: '方案',
            twoRows: true,
            filters: _filterTags(context, tagOrder),
            emptyMessage: '没有符合筛选条件的方案',
            actions: [
              _SchemeSource(controller: c),
              IconButton(
                key: const ValueKey('scheme-update-button'),
                tooltip: '检查新版本并刷新本地',
                visualDensity: VisualDensity.compact,
                icon: c.schemeLibraryRefreshing
                    ? const SizedBox.square(
                        dimension: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(AppIcons.refresh, size: 18),
                onPressed: c.busyOutsideDeployment || c.schemeLibraryRefreshing
                    ? null
                    : c.refreshSchemeLibrary,
              ),
              ActionButton(
                '添加方案',
                key: const ValueKey('add-scheme-button'),
                compact: true,
                primary: true,
                icon: AppIcons.plus,
                iconOnly: c.isMobile,
                onPress: _showAddSchemes,
              ),
            ],
            children: [
              for (final key in filtered)
                _ShelfCard(
                  key: ValueKey('shelf-scheme-$key'),
                  active: key == activeKey && c.hasUsableBuild,
                  child: cardFor(key),
                ),
            ],
          ),
          if (result.hasError && result.connectionState == ConnectionState.done)
            ActionRow(
              children: [
                ErrorMessage(errorText(result.error!)),
                ActionButton(
                  '重试加载内置方案',
                  key: const ValueKey('retry-bundled-schemes'),
                  icon: AppIcons.refresh,
                  onPress: () => setState(_resetBundled),
                ),
              ],
            ),
          if (c.installError != null ||
              c.packageError != null ||
              _bundleError != null ||
              (c.canCancelDownload && !c.isManagingLibjd))
            Padding(
              key: const ValueKey('scheme-library-status'),
              padding: const EdgeInsets.only(top: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 8,
                children: [
                  for (final error in {
                    c.installError,
                    c.packageError,
                    _bundleError,
                  }.nonNulls)
                    ErrorMessage(error),
                  if (c.canCancelDownload && !c.isManagingLibjd)
                    ActionButton(AppStrings.cancel, onPress: c.cancelDownload),
                ],
              ),
            ),
          if (c.showModelLibrary) ...[
            const SizedBox(height: 22),
            _ModelsSection(
              controller: c,
              packageKeys:
                  {
                        if (c.activeSchemeDownloaded) c.activeSchemeKey,
                        for (final package in c.installedPackages)
                          if (package.hasPackageZip) package.schemeKey,
                        for (final package in c.isolatedPackages)
                          package.packageKey,
                        ...installedAddons,
                      }
                      .map((key) => key.replaceFirst(RegExp(r'^builtin/'), ''))
                      .where((key) => key != 'easy_en')
                      .toSet(),
            ),
          ],
        ],
      ),
    );
  }

  Widget _bundledCard(BuildContext context, BundledSchemeChoice choice) =>
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 9,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              _CardStamp(label: choice.name.characters.first),
              const EyebrowLabel('内置'),
            ],
          ),
          Text(
            choice.name,
            style: context.theme.typography.body.lg.copyWith(
              fontSize: 17,
              fontWeight: FontWeight.w700,
            ),
          ),
          Row(
            spacing: 8,
            children: [
              ActionButton(
                _addingBundled == choice.packageKey
                    ? AppStrings.installing
                    : '添加',
                icon: AppIcons.plus,
                iconOnly: widget.controller.isMobile,
                loading: _addingBundled == choice.packageKey,
                onPress: widget.controller.busy || _addingBundled != null
                    ? null
                    : () => _addBundled(choice),
              ),
              FPopoverMenu(
                menuAnchor: Alignment.topRight,
                childAnchor: Alignment.bottomRight,
                menuBuilder: (_, popover, _) => [
                  FItemGroup(
                    children: [
                      _hideSchemeMenuItem(
                        widget.controller,
                        choice.packageKey,
                        popover,
                      ),
                    ],
                  ),
                ],
                builder: (_, popover, _) =>
                    _SchemeMoreButton(onPress: popover.toggle),
              ),
            ],
          ),
        ],
      );

  Widget _accountPackage(Map<String, dynamic> package) {
    final c = widget.controller;
    final key = package['schemeKey'] as String;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 10,
      children: [
        const EyebrowLabel('账号方案'),
        Text(
          c.packageDisplayName(key),
          style: context.theme.typography.body.lg.copyWith(
            fontWeight: FontWeight.w700,
          ),
        ),
        ActionButton(
          AppStrings.download,
          icon: AppIcons.download,
          iconOnly: c.isMobile,
          onPress: c.busy
              ? null
              : () => showCloudPackageTransfer(
                  context,
                  c,
                  schemeKey: key,
                  packageId: package['id'] as String,
                  totalBytes: (package['size'] as num?)?.toInt() ?? 0,
                ),
        ),
      ],
    );
  }
}

SchemeLibraryTag? _schemeLibraryTag(AppController c, String key) {
  if (isBundledSchemePackage(key)) return SchemeLibraryTag.builtin;
  if (schemes.containsKey(key) || xmjdVariantSchemes.containsKey(key)) {
    return SchemeLibraryTag.jiandao;
  }
  if (key == 'wanxiang' || c.rimeAddons.containsKey(key)) {
    return SchemeLibraryTag.pinyin;
  }
  final installed = c.installedPackageFor(key);
  if (!recommendedSchemes.containsKey(key) &&
      (installed?.source == 'local' || installed?.git != null)) {
    return SchemeLibraryTag.mine;
  }
  final name = '$key ${c.packageDisplayName(key)}'.toLowerCase();
  if (name.contains('键道') || name.contains('jiandao')) {
    return SchemeLibraryTag.jiandao;
  }
  if (name.contains('五笔') || name.contains('wubi')) {
    return SchemeLibraryTag.wubi;
  }
  if (name.contains('小鹤') || name.contains('flypy')) {
    return SchemeLibraryTag.flypy;
  }
  if (name.contains('拼音') || name.contains('pinyin') || name.contains('双拼')) {
    return SchemeLibraryTag.pinyin;
  }
  return null;
}

List<T> _libraryOrder<T>(
  Iterable<T> items,
  bool Function(T) downloaded,
  int Function(T) usage,
) {
  final ordered = items.toList();
  // Stable sorting preserves catalog order for equally used items.
  mergeSort(
    ordered,
    compare: (a, b) {
      final installedA = downloaded(a);
      final installedB = downloaded(b);
      if (installedA != installedB) return installedA ? -1 : 1;
      return usage(b).compareTo(usage(a));
    },
  );
  return ordered;
}

class _CardShelf extends StatefulWidget {
  const _CardShelf({
    required this.id,
    required this.title,
    required this.noun,
    this.actions = const [],
    this.twoRows = false,
    this.filters,
    this.emptyMessage,
    required this.children,
  });
  final String id;
  final String title;
  final String noun;
  final List<Widget> actions;
  final List<Widget> children;
  final bool twoRows;
  final Widget? filters;
  final String? emptyMessage;

  @override
  State<_CardShelf> createState() => _CardShelfState();
}

class _CardShelfState extends State<_CardShelf> {
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, bounds) {
      final width = bounds.maxWidth;
      final cardWidth = width < 700
          ? (widget.id == 'model' ? (width * .76).clamp(198.0, 268.0) : 198.0)
          : (width * .244).clamp(210.0, 278.0);
      const singleRowGap = 12.0;
      final fitsOneRow =
          widget.children.length * (cardWidth + singleRowGap) - singleRowGap <=
          width;
      final rowCount =
          widget.twoRows && widget.children.length > 1 && !fitsOneRow ? 2 : 1;
      final gap = rowCount == 2 ? 8.0 : singleRowGap;
      final columns = (widget.children.length + rowCount - 1) ~/ rowCount;
      final maxOffset = ((cardWidth + gap) * columns - gap - width).clamp(
        0.0,
        double.infinity,
      );
      Widget arrow(int dir) => AnimatedBuilder(
        animation: _scroll,
        builder: (_, _) {
          final offset = _scroll.hasClients ? _scroll.offset : 0.0;
          final enabled = dir < 0 ? offset > 1 : offset < maxOffset - 1;
          final label = '${dir < 0 ? '上一组' : '下一组'}${widget.noun}';
          return IconButton(
            key: ValueKey('${widget.id}-${dir < 0 ? 'previous' : 'next'}'),
            tooltip: label,
            visualDensity: VisualDensity.compact,
            onPressed: enabled
                ? () {
                    final target = (_scroll.offset + dir * width * .75).clamp(
                      0.0,
                      _scroll.position.maxScrollExtent,
                    );
                    if (MediaQuery.disableAnimationsOf(context)) {
                      _scroll.jumpTo(target);
                    } else {
                      _scroll.animateTo(
                        target,
                        duration: const Duration(milliseconds: 210),
                        curve: Curves.easeOut,
                      );
                    }
                  }
                : null,
            icon: Icon(
              dir < 0 ? AppIcons.chevronLeft : AppIcons.chevronRight,
              size: 18,
            ),
          );
        },
      );
      final title = Semantics(
        header: true,
        child: Text(
          widget.title,
          style: context.theme.typography.display.sm.copyWith(
            fontSize: width < 700 ? 21 : 24,
            fontWeight: FontWeight.w700,
          ),
        ),
      );
      final paging = Row(
        mainAxisSize: MainAxisSize.min,
        children: [arrow(-1), arrow(1)],
      );
      Widget cardRow(int row) => Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: gap,
        children: [
          for (var i = row; i < widget.children.length; i += rowCount)
            SizedBox(
              key: ValueKey(widget.children[i].key),
              width: cardWidth,
              child: widget.children[i],
            ),
        ],
      );
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            key: ValueKey('${widget.id}-toolbar'),
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 4,
            children: [
              title,
              Wrap(
                spacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [...widget.actions, paging],
              ),
            ],
          ),
          if (widget.filters case final filters?) ...[
            const SizedBox(height: 10),
            filters,
          ],
          const SizedBox(height: 10),
          if (widget.children.isEmpty && widget.emptyMessage != null)
            Text(widget.emptyMessage!),
          SingleChildScrollView(
            key: ValueKey('${widget.id}-shelf'),
            primary: false,
            controller: _scroll,
            scrollDirection: Axis.horizontal,
            child:
                (widget.id == 'model' || rowCount == 2) &&
                    widget.children.isNotEmpty
                ? Table(
                    defaultColumnWidth: FixedColumnWidth(cardWidth),
                    defaultVerticalAlignment:
                        TableCellVerticalAlignment.intrinsicHeight,
                    columnWidths: {
                      for (var i = 1; i < columns * 2 - 1; i += 2)
                        i: FixedColumnWidth(gap),
                    },
                    children: [
                      for (var row = 0; row < rowCount; row++) ...[
                        if (row > 0)
                          TableRow(
                            children: [
                              for (var i = 0; i < columns * 2 - 1; i++)
                                SizedBox(height: gap),
                            ],
                          ),
                        TableRow(
                          children: [
                            for (
                              var column = 0;
                              column < columns;
                              column++
                            ) ...[
                              if (column > 0) const SizedBox.shrink(),
                              if (column * rowCount + row <
                                  widget.children.length)
                                widget.children[column * rowCount + row]
                              else
                                const SizedBox.shrink(),
                            ],
                          ],
                        ),
                      ],
                    ],
                  )
                : cardRow(0),
          ),
        ],
      );
    },
  );
}

class _ShelfCard extends StatelessWidget {
  const _ShelfCard({super.key, required this.child, this.active = false});
  final Widget child;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final accent = ChromeAccent.of(context);
    return Container(
      constraints: const BoxConstraints(minHeight: 152),
      padding: const EdgeInsets.all(13),
      decoration: BoxDecoration(
        color: active
            ? Color.alphaBlend(accent.withValues(alpha: .06), palette.surface)
            : palette.surface,
        border: Border.all(
          color: active
              ? Color.lerp(accent, palette.hairline, .4)!
              : palette.hairline,
        ),
        borderRadius: BorderRadius.circular(16),
      ),
      child: child,
    );
  }
}

class _CardVariantTitle extends StatelessWidget {
  const _CardVariantTitle({
    super.key,
    required this.label,
    required this.options,
    required this.selected,
    required this.optionKeyPrefix,
    required this.onSelect,
    this.onSecondaryPress,
  });

  final Widget label;
  final Map<String, String> options;
  final String selected;
  final String optionKeyPrefix;
  final ValueChanged<String>? onSelect;
  final VoidCallback? onSecondaryPress;

  @override
  Widget build(BuildContext context) => FPopoverMenu(
    menuAnchor: Alignment.topLeft,
    childAnchor: Alignment.bottomLeft,
    maxHeight: 320,
    menuBuilder: (_, popover, _) => [
      FItemGroup(
        children: [
          for (final entry in options.entries)
            FItem(
              key: ValueKey('$optionKeyPrefix-${entry.key}'),
              title: Text(entry.value),
              semanticsChecked: entry.key == selected,
              suffix: entry.key == selected
                  ? const Icon(AppIcons.check)
                  : null,
              onPress: () {
                popover.hide();
                if (entry.key != selected) onSelect?.call(entry.key);
              },
            ),
        ],
      ),
    ],
    builder: (_, popover, _) => FButton(
      variant: FButtonVariant.ghost,
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.start,
      style: const FButtonStyleDelta.delta(
        contentStyle: FButtonContentStyleDelta.delta(
          padding: EdgeInsetsGeometryDelta.value(EdgeInsets.zero),
        ),
      ),
      onPress: onSelect == null ? null : popover.toggle,
      onSecondaryPress: onSecondaryPress,
      suffix: const Icon(AppIcons.chevronDown, size: 14),
      child: Flexible(child: label),
    ),
  );
}

class _CardStamp extends StatelessWidget {
  const _CardStamp({this.label, this.icon, this.child});
  final String? label;
  final IconData? icon;
  final Widget? child;
  @override
  Widget build(BuildContext context) {
    final accent = ChromeAccent.of(context);
    return Container(
      width: 36,
      height: 36,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: Color.alphaBlend(
          accent.withValues(alpha: .12),
          AppPalette.of(context).surface,
        ),
        borderRadius: BorderRadius.circular(10),
      ),
      child:
          child ??
          (icon == null
              ? Text(
                  label!,
                  style: context.theme.typography.body.lg.copyWith(
                    color: AppPalette.of(context).ink,
                    fontWeight: FontWeight.w700,
                  ),
                )
              : Icon(icon, size: 20, color: accent)),
    );
  }
}

class _SchemeCardMenu extends StatefulWidget {
  const _SchemeCardMenu({super.key, required this.builder});

  final Widget Function(BuildContext, FPopoverController) builder;

  @override
  State<_SchemeCardMenu> createState() => _SchemeCardMenuState();
}

class _SchemeCardMenuState extends State<_SchemeCardMenu>
    with SingleTickerProviderStateMixin {
  late final _popover = FPopoverController(vsync: this);

  @override
  void dispose() {
    _popover.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => GestureDetector(
    behavior: HitTestBehavior.opaque,
    onSecondaryTap: _popover.show,
    child: widget.builder(context, _popover),
  );
}

class _SchemeMoreButton extends StatelessWidget {
  const _SchemeMoreButton({required this.onPress});

  final VoidCallback onPress;

  @override
  Widget build(BuildContext context) => FTooltip(
    longPress: false,
    tipBuilder: (_, _) => const Text('更多操作'),
    child: FButton.icon(
      variant: FButtonVariant.outline,
      onPress: onPress,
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
        iconContentStyle: FButtonIconContentStyleDelta.delta(
          constraints: switch (context.platformVariant) {
            .android ||
            .iOS => const BoxConstraints(minWidth: 48, minHeight: 48),
            _ => null,
          },
        ),
      ),
      child: const Icon(AppIcons.dots, semanticLabel: '更多操作'),
    ),
  );
}

FItem _exportSchemeZipItem(
  AppController controller,
  String key,
  FPopoverController popover,
) => FItem(
  key: ValueKey('export-scheme-$key'),
  title: const Text('导出方案 ZIP'),
  prefix: const Icon(AppIcons.fileZip),
  enabled: !controller.busyOutsideDeployment,
  onPress: controller.busyOutsideDeployment
      ? null
      : () {
          popover.hide();
          controller.exportSchemeZip(key);
        },
);

FItem _hideSchemeMenuItem(
  AppController controller,
  String schemeKey,
  FPopoverController popover,
) => FItem(
  key: ValueKey('hide-scheme-$schemeKey'),
  title: const Text('隐藏方案'),
  subtitle: Text(
    controller.isSchemeDeployed(schemeKey) ? '已部署的方案不能隐藏' : '可从「添加方案」恢复',
  ),
  prefix: const Icon(AppIcons.eyeOff),
  enabled: controller.canHideScheme(schemeKey),
  onPress: controller.canHideScheme(schemeKey)
      ? () {
          popover.hide();
          controller.setSchemeHidden(schemeKey, true);
        }
      : null,
);

class _SchemeCardHeader extends StatelessWidget {
  const _SchemeCardHeader({required this.metadata, required this.heading});

  final Widget metadata;
  final Widget heading;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 28),
        child: metadata,
      ),
      const SizedBox(height: 4),
      ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 44),
        child: Align(alignment: Alignment.centerLeft, child: heading),
      ),
    ],
  );
}

class SchemePackageRow extends StatelessWidget {
  const SchemePackageRow({
    super.key,
    required this.controller,
    required this.schemeKey,
    this.onActivate,
  });
  final AppController controller;
  final String schemeKey;
  final VoidCallback? onActivate;

  @override
  Widget build(BuildContext context) =>
      _SchemeCardMenu(key: ValueKey(schemeKey), builder: _build);

  Future<void> _confirmCacheRelease(
    BuildContext context,
    String label,
    BigInt bytes, {
    required bool imeJd,
  }) async {
    final confirmed = await showFDialog<bool>(
      context: context,
      builder: (context, _, animation) => AppDialog(
        title: label,
        animation: animation,
        actions: [
          ActionButton(
            AppStrings.cancel,
            onPress: () => Navigator.pop(context, false),
          ),
          ActionButton(
            '确认释放',
            primary: true,
            onPress: () => Navigator.pop(context, true),
          ),
        ],
        child: Text(
          '${controller.packageDisplayName(schemeKey)}可释放 ${formatLogBytes(bytes)}。'
          '此次释放仅涉及可重新生成的文件。'
          '${imeJd ? '切换到 ime-jd 后可重新转换词库。' : '下次在 App 中启用方案时将重新部署。'}',
        ),
      ),
    );
    if (confirmed == true) {
      await controller.releasePackageCache(schemeKey, imeJd: imeJd);
    }
  }

  Widget _build(BuildContext context, FPopoverController menu) {
    final c = controller;
    final palette = AppPalette.of(context);
    final desktop = MediaQuery.sizeOf(context).width >= 720;
    final mobile = c.isMobile;
    final package = c.installedPackageFor(schemeKey);
    final version = package == null
        ? c.latestSchemeVersionFor(schemeKey)
        : package.version?.trim();
    final isLocal = c.isLocalScheme(schemeKey);
    final update = c.schemeUpdateFor(schemeKey);
    final active = package?.active == true;
    final buildCache = active
        ? BigInt.zero
        : package?.buildCacheBytes ?? BigInt.zero;
    final imeJdCache = c.prefersLibjd
        ? BigInt.zero
        : package?.imeJdCacheBytes ?? BigInt.zero;
    final source = isBundledSchemePackage(schemeKey)
        ? '内置'
        : package?.git != null
        ? 'Git'
        : isLocal
        ? '本地'
        : null;
    final sourceLabel = source == null
        ? null
        : Text(
            source,
            style: context.theme.typography.body.xs.copyWith(
              color: palette.muted,
            ),
          );
    final local = c.local;
    final checksCurrentPackage =
        local?.installedScheme == null || local?.installedScheme == schemeKey;
    final inUse = c.prefersLibjd
        ? c.isUsingLibjd && c.activeSchemeKey == schemeKey
        : active && package!.inUse && checksCurrentPackage && c.hasUsableBuild;
    if ((package == null || !package.hasPackageZip) &&
        c.shouldFetchRemoteSchemeLogo(schemeKey)) {
      unawaited(c.ensureRemoteSchemeLogo(schemeKey));
    }
    final hasLogo = c.effectiveSchemeLogoPath(schemeKey) != null;
    final legacyDownload =
        active && !isLocal && !package!.hasPackageZip && update == null;
    final deployLabel = c.hasPackageDeployProgress
        ? c.packageDeployLabel(schemeKey)
        : c.isDeploying && c.deployingSchemeKey == schemeKey
        ? AppStrings.deploying
        : null;
    final deploying =
        deployLabel == AppStrings.packageDeploying ||
        deployLabel == AppStrings.deploying;
    final installing = c.installingSchemeKey == schemeKey;
    final removing = c.removingSchemeKey == schemeKey;
    final changelogBody = schemeKey == 'keytao' ? c.changelogBody : null;
    final failures = c.deploySteps.where(
      (step) => step.state == DeployStepState.failed,
    );
    final hasPackageFailure = failures.any((step) => step.packageKey != null);
    final failedDeploySteps = failures.where(
      (step) =>
          step.packageKey == schemeKey ||
          step.packageKey == 'builtin/$schemeKey' ||
          (active && !hasPackageFailure && step.packageKey == null),
    );
    final deployFailed = failedDeploySteps.isNotEmpty;
    final needsDeploy =
        active &&
        !c.prefersLibjd &&
        !c.isDeploying &&
        (deployFailed || (checksCurrentPackage && local?.deployed == false));
    final installingDownload = installing && !c.isImportingLibjd;
    final installPercent = c.installProgress?.percent;
    final actions = ActionRow(
      keepPairTogether: mobile,
      children: [
        if (update != null && !installingDownload && !removing)
          ActionButton(
            '更新',
            compact: mobile,
            primary: !needsDeploy,
            icon: AppIcons.circleArrowUp,
            iconOnly: mobile,
            onPress: c.busy ? null : () => c.updateSchemePackage(schemeKey),
          ),
        if (removing)
          ActionButton(
            '正在卸载…',
            compact: mobile,
            iconOnly: mobile,
            loading: true,
          )
        else if (installingDownload)
          ActionButton(
            c.canCancelDownload
                ? (installPercent != null && installPercent > 0
                      ? '${AppStrings.cancel} $installPercent%'
                      : AppStrings.cancel)
                : (installPercent != null && installPercent > 0
                      ? '${AppStrings.installing} $installPercent%'
                      : AppStrings.installing),
            compact: mobile,
            icon: c.canCancelDownload ? AppIcons.x : null,
            loading: !c.canCancelDownload,
            onPress: c.canCancelDownload ? c.cancelDownload : null,
          )
        else if (deployLabel != null)
          ActionButton(
            deployLabel,
            primary: true,
            compact: mobile,
            loading: deploying,
          )
        else if (!isLocal && package == null)
          ActionButton(
            '下载',
            compact: mobile,
            primary: false,
            icon: AppIcons.download,
            iconOnly: mobile,
            onPress: c.busy ? null : () => c.installSchemePackage(schemeKey),
          )
        else if (mobile && inUse)
          const _InUseLabel()
        else if (package != null && (active || package.hasPackageZip))
          ActionButton(
            inUse
                ? '使用中'
                : needsDeploy
                ? AppStrings.deploy
                : '使用',
            primary: !inUse && (needsDeploy || update == null),
            compact: mobile,
            success: inUse,
            icon: inUse ? AppIcons.check : AppIcons.playerPlay,
            iconOnly: mobile,
            onPress: c.busy || inUse
                ? null
                : needsDeploy
                ? () => c.deploy(schemeKey: schemeKey)
                : onActivate ?? () => c.activateSchemePackage(schemeKey),
          )
        else if (package != null && !isLocal)
          ActionButton(
            '下载',
            compact: mobile,
            icon: AppIcons.download,
            iconOnly: mobile,
            onPress: c.busy ? null : () => c.downloadSchemePackage(schemeKey),
          ),
        if (!isLocal || package != null)
          FPopoverMenu(
            control: FPopoverControl.managed(controller: menu),
            menuAnchor: Alignment.topRight,
            childAnchor: Alignment.bottomRight,
            menuBuilder: (_, popover, _) => [
              FItemGroup(
                children: [
                  if (changelogBody != null)
                    FItem(
                      title: const Text(AppStrings.changelog),
                      prefix: const Icon(AppIcons.fileDescription),
                      onPress: () {
                        popover.hide();
                        showChangelog(context, c, changelogBody);
                      },
                    ),
                  if ((schemeRepositoryUrls[schemeKey] ??
                          recommendedSchemes[schemeKey]?.url ??
                          package?.git?.repoUrl)
                      case final url?)
                    FItem(
                      title: const Text('仓库地址'),
                      prefix: const Icon(AppIcons.externalLink),
                      enabled: true,
                      onPress: () {
                        popover.hide();
                        c.open(url);
                      },
                    ),
                  if (package != null) ...[
                    if (package.git != null ||
                        schemeRepositoryUrls.containsKey(schemeKey))
                      _checkSchemeUpdateItem(c, schemeKey, popover),
                    if (legacyDownload)
                      FItem(
                        title: const Text('下载'),
                        prefix: const Icon(AppIcons.download),
                        onPress: c.busy
                            ? null
                            : () {
                                popover.hide();
                                c.downloadSchemePackage(schemeKey);
                              },
                      ),
                    if (active && !c.prefersLibjd)
                      FItem(
                        title: const Text('重新部署'),
                        prefix: const Icon(AppIcons.refresh),
                        onPress: c.canDeploy
                            ? () {
                                popover.hide();
                                c.deploy(schemeKey: schemeKey);
                              }
                            : null,
                      ),
                    if (!c.prefersLibjd &&
                        (deployFailed ||
                            c.packageDeployError(schemeKey) != null))
                      FItem(
                        title: Text(isLocal ? '修复并重新部署' : '备份并重下修复'),
                        prefix: const Icon(AppIcons.tools),
                        onPress: c.busy
                            ? null
                            : () {
                                popover.hide();
                                c.repairSchemePackage(schemeKey);
                              },
                      ),
                    if (!c.prefersLibjd || package.hasPackageZip)
                      FItem(
                        title: Text(
                          c.prefersLibjd
                              ? selectConversionSchemaLabel
                              : AppStrings.selectSchemas,
                        ),
                        prefix: const Icon(AppIcons.listCheck),
                        onPress: c.busyOutsideDeployment
                            ? null
                            : () {
                                popover.hide();
                                showPackageSchemaSelection(
                                  context,
                                  c,
                                  schemeKey,
                                  convert: c.prefersLibjd,
                                );
                              },
                      ),
                    if (!c.isMobile)
                      FItem(
                        title: const Text('打开方案目录'),
                        prefix: const Icon(AppIcons.folderOpen),
                        onPress: () {
                          popover.hide();
                          c.openSchemeDirectory(schemeKey);
                        },
                      ),
                    if (package.hasPackageZip)
                      _exportSchemeZipItem(c, schemeKey, popover),
                    if (!c.prefersLibjd &&
                        (c.showModelLibrary ||
                            (package.hasPackageZip &&
                                (isLocal || package.git != null))))
                      _schemaModelMenuItem(context, c, schemeKey, popover),
                    if (package.supportsUserWords)
                      FItem(
                        title: const Text('自造词'),
                        prefix: const Icon(AppIcons.book),
                        onPress: c.busyOutsideDeployment
                            ? null
                            : () {
                                popover.hide();
                                openUserWords(context, c, schemeKey: schemeKey);
                              },
                      ),
                    if (active && c.accountUser != null)
                      FItem(
                        title: const Text('上传'),
                        prefix: const Icon(AppIcons.upload),
                        enabled: !c.busyOutsideDeployment && package.hasPackageZip,
                        onPress: c.busyOutsideDeployment || !package.hasPackageZip
                            ? null
                            : () {
                                popover.hide();
                                showCloudPackageTransfer(
                                  context,
                                  c,
                                  schemeKey: schemeKey,
                                );
                              },
                      ),
                    if (package.git != null) ...[
                      FItem(
                        title: const Text('同步更新'),
                        prefix: const Icon(AppIcons.download),
                        onPress: c.busy
                            ? null
                            : () {
                                popover.hide();
                                c.downloadSchemePackage(schemeKey);
                              },
                      ),
                      if (!recommendedSchemes.containsKey(schemeKey))
                        FItem(
                          title: const Text('配置 Git 来源'),
                          prefix: const Icon(AppIcons.adjustmentsHorizontal),
                          onPress: c.busy
                              ? null
                              : () {
                                  popover.hide();
                                  showGitSchemeDialog(
                                    context,
                                    c,
                                    existing: package,
                                  );
                                },
                        ),
                    ] else if (isLocal)
                      FItem(
                        title: const Text('重新导入'),
                        prefix: const Icon(AppIcons.folderOpen),
                        onPress: c.busy
                            ? null
                            : () {
                                popover.hide();
                                _showLocalSchemeImportDialog(
                                  context,
                                  c,
                                  schemeKey: schemeKey,
                                );
                              },
                      ),
                    if (c.accountUser != null)
                      FItem(
                        title: const Text('随账号同步'),
                        semanticsChecked: c.syncedSchemes.contains(schemeKey),
                        suffix: c.syncedSchemes.contains(schemeKey)
                            ? const Icon(AppIcons.check)
                            : null,
                        onPress: c.busyOutsideDeployment
                            ? null
                            : () {
                                popover.hide();
                                c.setSchemeAccountSync(
                                  schemeKey,
                                  !c.syncedSchemes.contains(schemeKey),
                                );
                              },
                      ),
                    for (final (imeJd, bytes, label) in [
                      (false, buildCache, '释放编译缓存'),
                      (true, imeJdCache, '释放 ime-jd 词典'),
                    ])
                      if (bytes > BigInt.zero)
                        FItem(
                          title: Text(label),
                          suffix: Text(formatLogBytes(bytes)),
                          onPress: c.busy
                              ? null
                              : () {
                                  popover.hide();
                                  _confirmCacheRelease(
                                    context,
                                    label,
                                    bytes,
                                    imeJd: imeJd,
                                  );
                                },
                        ),
                    FItem(
                      title: const Text(AppStrings.uninstall),
                      variant: FItemVariant.destructive,
                      prefix: const Icon(AppIcons.trash),
                      enabled: !c.busy,
                      onPress: c.busy
                          ? null
                          : () {
                              popover.hide();
                              c.removeSchemePackage(schemeKey);
                            },
                    ),
                  ],
                  if ((!isLocal || isBundledSchemePackage(schemeKey)) &&
                      schemeKey != 'keytao')
                    _hideSchemeMenuItem(c, schemeKey, popover),
                ],
              ),
            ],
            builder: (_, popover, _) =>
                _SchemeMoreButton(onPress: popover.toggle),
          ),
      ],
    );
    final name = c.packageDisplayName(schemeKey);
    const xmjdVariants = {'xmjd': '顶功', 'xmjd-feiding': '非顶'};
    final xmjdVariant = xmjdVariants[schemeKey];
    final titleLabel = Text(
      xmjdVariant == null ? name : '${schemes['xmjd']}·$xmjdVariant',
      semanticsLabel: name,
      maxLines: mobile ? 1 : null,
      overflow: mobile ? TextOverflow.ellipsis : null,
      style: context.theme.typography.body.sm.copyWith(
        fontSize: 17,
        height: 1.1,
        fontWeight: FontWeight.w700,
        letterSpacing: -.34,
      ),
    );
    final title = xmjdVariant == null
        ? Semantics(
            selected: c.scheme == schemeKey,
            child: FButton(
              variant: FButtonVariant.ghost,
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.start,
              style: const FButtonStyleDelta.delta(
                contentStyle: FButtonContentStyleDelta.delta(
                  padding: EdgeInsetsGeometryDelta.value(EdgeInsets.zero),
                ),
              ),
              onPress: c.busyOutsideDeployment ? null : () => c.selectScheme(schemeKey),
              onSecondaryPress: menu.show,
              child: Flexible(child: titleLabel),
            ),
          )
        : _CardVariantTitle(
            key: const ValueKey('xmjd-variant-title'),
            label: titleLabel,
            options: xmjdVariants,
            selected: schemeKey,
            optionKeyPrefix: 'xmjd-variant',
            onSelect: c.busyOutsideDeployment ? null : c.selectScheme,
            onSecondaryPress: menu.show,
          );
    final state =
        !c.prefersLibjd && !c.isDeploying && (deployFailed || needsDeploy)
        ? AppBadge(
            deployFailed
                ? AppStrings.deployFailed
                : c.autoDeployQueued && active
                ? AppStrings.packageDeployQueued
                : AppStrings.pendingDeploy,
            background: deployFailed
                ? palette.error.withValues(alpha: .12)
                : null,
            foreground: deployFailed ? palette.error : null,
          )
        : c.prefersLibjd &&
              package?.hasPackageZip == true &&
              !inUse &&
              update == null
        ? AppBadge(c.usesImportedLibjd(schemeKey) ? '已转换' : '待转换')
        : !inUse && deployLabel == null && update != null
        ? StatusPill('可更新', color: ChromeAccent.of(context))
        : null;
    final heading = Row(
      spacing: 6,
      children: [
        Flexible(child: title),
        if (!mobile) ?state,
      ],
    );
    return Column(
      key: ValueKey('scheme-package-$schemeKey'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SchemeCardHeader(
          heading: heading,
          metadata: Row(
            children: [
              _CardStamp(
                label: name.characters.first,
                child: hasLogo
                    ? SchemaLogo(
                        controller: c,
                        size: 28,
                        schemeKey: schemeKey,
                        appLogoFallback: false,
                      )
                    : null,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Wrap(
                  alignment: WrapAlignment.end,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 6,
                  runSpacing: 4,
                  children: [
                    ?sourceLabel,
                    if (version != null && version.isNotEmpty)
                      Text(
                        version,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: context.theme.typography.body.sm.copyWith(
                          color: inUse && !mobile
                              ? ChromeAccent.readableOn(
                                  ChromeAccent.of(context),
                                  palette.surface,
                                )
                              : palette.muted,
                          fontSize: mobile ? 12 : 13,
                          fontWeight: inUse && !mobile
                              ? FontWeight.w600
                              : FontWeight.w400,
                        ),
                      ),
                    if (update != null)
                      Text(
                        '→ ${update.latestVersion}',
                        style: context.theme.typography.body.sm.copyWith(
                          color: palette.muted,
                          fontSize: mobile ? 12 : 13,
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
        SizedBox(height: mobile ? 6 : 10),
        if (!desktop && !mobile && active)
          Row(
            spacing: 8,
            children: [
              for (final action in actions.children)
                if (action is ActionButton)
                  Expanded(child: action)
                else
                  SizedBox(width: 44, child: action),
            ],
          )
        else
          actions,
        if (mobile && state != null) ...[
          const SizedBox(height: 6),
          Align(alignment: Alignment.centerLeft, child: state),
        ],
        if (c.packageDeployError(schemeKey) case final error?) ...[
          const SizedBox(height: 8),
          ErrorMessage(error),
        ],
        if (!deploying && c.packageDeployError(schemeKey) == null)
          for (final step in failedDeploySteps) ...[
            const SizedBox(height: 8),
            ErrorMessage(step.message),
          ],
        if (installing && c.isImportingLibjd) ...[
          const SizedBox(height: 8),
          InstallProgressView(
            active: true,
            progress: c.installProgress,
            fraction: c.installFraction,
            message: c.progress,
          ),
        ],
        if (c.scheme == schemeKey && c.releaseError != null) ...[
          const SizedBox(height: 8),
          ErrorMessage(c.releaseError!),
        ],
      ],
    );
  }
}

class _InUseLabel extends StatelessWidget {
  const _InUseLabel();

  @override
  Widget build(BuildContext context) => Text(
    '使用中',
    style: context.theme.typography.body.xs.copyWith(
      color: ChromeAccent.readableOn(
        ChromeAccent.of(context),
        AppPalette.of(context).surface,
      ),
      fontWeight: FontWeight.w600,
    ),
  );
}

class _SchemeSource extends StatelessWidget {
  const _SchemeSource({required this.controller});
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    return Semantics(
      key: const ValueKey('scheme-source'),
      label: '下载来源',
      enabled: !c.busyOutsideDeployment,
      child: FPopoverMenu(
        menuAnchor: Alignment.topRight,
        childAnchor: Alignment.bottomRight,
        menuBuilder: (_, popover, _) => [
          FItemGroup(
            enabled: !c.busyOutsideDeployment,
            children: [
              for (final entry in downloadSources.entries)
                FItem(
                  title: Text(entry.value),
                  semanticsChecked: c.source == entry.key,
                  suffix: c.source == entry.key
                      ? const Icon(AppIcons.check)
                      : null,
                  onPress: c.busyOutsideDeployment
                      ? null
                      : () {
                          popover.hide();
                          c.selectSource(entry.key);
                        },
                ),
            ],
          ),
        ],
        builder: (_, popover, _) => FButton(
          variant: FButtonVariant.ghost,
          mainAxisSize: MainAxisSize.min,
          onPress: c.busyOutsideDeployment ? null : popover.toggle,
          child: Flexible(
            child: Text(
              '来源 · ${downloadSources[c.source] ?? c.source}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ),
      ),
    );
  }
}

class SchemeSelection extends StatelessWidget {
  const SchemeSelection({super.key, required this.controller});
  final AppController controller;
  @override
  Widget build(BuildContext context) {
    final c = controller;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LayoutBuilder(
          builder: (context, constraints) {
            final columns = constraints.maxWidth >= 560 ? 4 : 2;
            final width = (constraints.maxWidth - (columns - 1) * 8) / columns;
            return Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final entry in schemes.entries)
                  SizedBox(
                    width: width,
                    child: FTooltip(
                      tipBuilder: (_, _) => Text(
                        !c.isAndroid && c.schemeFamily == entry.key
                            ? c.selectedSchemeAsset
                            : schemeAssets[entry.key]!,
                      ),
                      child: Semantics(
                        selected: c.schemeFamily == entry.key,
                        child: FButton(
                          variant: c.schemeFamily == entry.key
                              ? FButtonVariant.primary
                              : FButtonVariant.outline,
                          onPress: c.busyOutsideDeployment || (c.isAndroid && c.releaseLoading)
                              ? null
                              : () => c.selectSchemeFamily(entry.key),
                          child: Flexible(
                            child: Column(
                              children: [
                                Text(entry.value),
                                const SizedBox(height: 3),
                                Text(
                                  c.schemeFamily == entry.key
                                      ? c.releaseVersion ??
                                            c.selectedSchemeAsset
                                      : schemeAssets[entry.key]!,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 11),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
        // 星猫键道发了顶功 / 非顶功两个包，选中后再列一次具体文件。
        if (c.schemeFamily == 'xmjd') ...[
          const SizedBox(height: 12),
          ChoiceSetting<String>(
            label: '具体文件',
            value: c.scheme,
            options: xmjdVariantSchemes,
            hint: '两包词库内容相同，只差顶功开关',
            onChanged: c.busyOutsideDeployment || (c.isAndroid && c.releaseLoading)
                ? null
                : c.selectScheme,
          ),
        ],
        const SizedBox(height: 10),
        StatusMessage(c.schemeSelectionText, icon: AppIcons.download),
      ],
    );
  }
}

class VersionPicker extends StatelessWidget {
  const VersionPicker({super.key, required this.controller});
  final AppController controller;
  @override
  Widget build(BuildContext context) {
    final c = controller;
    final sources = c.sourceVersions;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (c.scheme == 'keytao' && sources.length > 1) ...[
          ChoiceSetting<String>(
            label: '下载来源',
            value: c.source,
            options: {
              for (final entry in sources.entries)
                entry.key: '${downloadSources[entry.key]} ${entry.value}',
            },
            onChanged: c.selectSource,
          ),
          const SizedBox(height: 12),
        ],
        SettingRow(
          '最新版本',
          child: ActionRow(
            children: [
              if (c.scheme == 'keytao' &&
                  sources.length == 1 &&
                  sources.containsKey('github'))
                ActionButton(
                  '${downloadSources[sources.keys.single]} ${sources.values.single}',
                  onPress: () => c.selectSource(sources.keys.single),
                )
              else
                FBadge(
                  child: Text(
                    c.scheme != 'keytao' && c.releaseVersion != null
                        ? '${c.releaseVersion} · ${c.selectedSchemeAsset}'
                        : c.releaseVersion ?? c.latestRelease?.version ?? '—',
                  ),
                ),
              FTooltip(
                tipBuilder: (_, _) => const Text(AppStrings.checkUpdate),
                child: FButton.icon(
                  variant: FButtonVariant.ghost,
                  onPress: c.releaseLoading ? null : c.refreshRelease,
                  semanticsLabel: AppStrings.checkUpdate,
                  child: c.releaseLoading
                      ? const SizedBox.square(
                          dimension: 16,
                          child: FCircularProgress(),
                        )
                      : const Icon(AppIcons.refresh, size: 16),
                ),
              ),
              if (c.changelogBody != null)
                ActionButton(
                  AppStrings.changelog,
                  tooltip: AppStrings.changelog,
                  onPress: () => showChangelog(context, c, c.changelogBody!),
                ),
            ],
          ),
        ),
        if (c.releaseError case final error?) ...[
          const SizedBox(height: 8),
          ErrorMessage(error),
        ],
      ],
    );
  }
}

FItem _checkSchemeUpdateItem(
  AppController c,
  String key,
  FPopoverController menu,
) {
  final checking = c.checkingSchemePackages.contains(key);
  final enabled = !c.busyOutsideDeployment && !checking;
  return FItem(
    title: Text(checking ? AppStrings.checking : AppStrings.checkUpdate),
    prefix: const Icon(AppIcons.refresh),
    enabled: enabled,
    onPress: enabled
        ? () {
            menu.hide();
            c.checkSchemePackageUpdate(key);
          }
        : null,
  );
}

FItem _schemaModelMenuItem(
  BuildContext context,
  AppController c,
  String key,
  FPopoverController popover, {
  bool showPackageName = false,
}) => FItem(
  key: ValueKey(
    showPackageName ? 'model-shelf-package-$key' : 'schema-model-settings-$key',
  ),
  title: Text(
    showPackageName ? c.packageDisplayName(key) : AppStrings.grammarModelMenu,
  ),
  prefix: const Icon(AppIcons.cpu),
  enabled: !c.busyOutsideDeployment,
  onPress: c.busyOutsideDeployment
      ? null
      : () {
          popover.hide();
          showFDialog<void>(
            context: context,
            builder: (_, _, animation) => _SchemaModelDialog(
              controller: c,
              packageKey: key,
              animation: animation,
            ),
          );
        },
);

class _SchemaModelDialog extends StatefulWidget {
  const _SchemaModelDialog({
    required this.controller,
    required this.packageKey,
    required this.animation,
  });
  final AppController controller;
  final String packageKey;
  final Animation<double> animation;

  @override
  State<_SchemaModelDialog> createState() => _SchemaModelDialogState();
}

class _SchemaModelDialogState extends State<_SchemaModelDialog> {
  late Future<List<PackageSchemaDto>> _schemas = widget.controller
      .packageSchemas(widget.packageKey, includeModelTranslators: true);
  String? _editing;
  String? _savingChoice;

  @override
  Widget build(BuildContext context) => AppDialog(
    title: AppStrings.grammarModelMenu,
    animation: widget.animation,
    actions: [
      ActionButton('完成', primary: true, onPress: () => Navigator.pop(context)),
    ],
    child: FutureBuilder<List<PackageSchemaDto>>(
      future: _schemas,
      builder: (context, result) {
        if (result.hasError) {
          return Column(
            children: [
              ErrorMessage(errorText(result.error!)),
              ActionButton(
                '重试',
                onPress: () => setState(() {
                  _schemas = widget.controller.packageSchemas(
                    widget.packageKey,
                    includeModelTranslators: true,
                  );
                }),
              ),
            ],
          );
        }
        if (!result.hasData) {
          return const Center(child: CircularProgressIndicator.adaptive());
        }
        final schemas = result.requireData
            .where((s) => s.selected && s.id != 'easy_en')
            .toList();
        if (schemas.isEmpty) return const Text('此方案包中没有可配置的输入方案。');
        return ListenableBuilder(
          listenable: widget.controller,
          builder: (context, _) => _settings(context, schemas),
        );
      },
    ),
  );

  Widget _settings(BuildContext context, List<PackageSchemaDto> schemas) {
    final c = widget.controller;
    final key = widget.packageKey;
    final active = c.activeIsolatedPackageKey == key || c.activeSchemeKey == key
        ? c.currentSchemaId
        : null;
    final schema =
        schemas.where((s) => s.id == (_editing ?? active)).firstOrNull ??
        schemas.first;
    final model = c.grammarModelForSchema(key, schema.id);
    final files = schema.bundledModelFiles;
    final language = schema.defaultGrammarLanguage;
    final hasPackageDefault =
        files != null || language != null || model == '@off';
    final defaultPath = language == null ? null : '$language.gram';
    final defaultSize = files?[defaultPath];
    final canChooseGrammar = c.canToggleWanxiangGrammarOnPackages;
    final referenceLabel = canChooseGrammar ? '默认开启' : '默认引用';
    final defaultDescription = switch ((defaultPath, defaultSize)) {
      (null, _) => '默认关闭 · 此输入方案未引用语法模型',
      (final path?, null) => '缺少模型文件 · $path',
      (final path?, final size?) =>
        '$referenceLabel · $path · ${formatLogBytes(size)}',
    };
    final off = model == '@off' || (!hasPackageDefault && model == null);
    final unreferenced = [
      for (final file in (files ?? const <String, BigInt>{}).entries)
        if (file.key != defaultPath) file,
    ]..sort((a, b) => a.key.compareTo(b.key));
    final rerankers = c.rerankerModels;
    final selectedReranker = c.rerankerModelForSchema(key, schema.id);
    String name(PackageSchemaDto item) =>
        item.name.isEmpty ? item.id : item.name;
    Widget parameters(GrammarModelItemDto option) => ActionButton(
      '参数',
      key: ValueKey('model-parameters-${option.id}'),
      compact: true,
      tooltip: '查看${option.shortName}参数',
      onPress: c.busyOutsideDeployment
          ? null
          : () => showModelParameterDialog(
              context,
              c,
              packageKey: key,
              schema: schema,
              model: option,
            ),
    );
    Widget? modelAction(GrammarModelItemDto option) {
      if (option.installed) {
        return option.parameters?.isNotEmpty == true ? parameters(option) : null;
      }
      final downloading =
          c.isManagingWanxiangGrammar && c.managingGrammarModelId == option.id;
      final percent = c.wanxiangGrammarProgress?.percent ?? 0;
      return ActionButton(
        downloading
            ? (percent > 0 ? '下载中 $percent%' : '下载中…')
            : AppStrings.download,
        key: ValueKey('model-download-${option.id}'),
        icon: AppIcons.download,
        iconOnly: c.isMobile,
        compact: true,
        loading: downloading,
        tooltip: downloading ? null : '下载${option.shortName}',
        onPress: _savingChoice == null && c.canManageGrammarModel(option)
            ? () => c.manageGrammarModel(option.id, true)
            : null,
      );
    }
    FItem choice({
      required String id,
      required String title,
      required bool selected,
      required Future<bool> Function() save,
      String? description,
      bool available = true,
      GrammarModelItemDto? option,
    }) => FItem(
      key: ValueKey(id),
      title: Text(title),
      subtitle: description == null
          ? null
          : Text(description, maxLines: 2, overflow: TextOverflow.ellipsis),
      semanticsChecked: selected,
      semanticsInMutuallyExclusiveGroup: true,
      enabled: available && !c.busy && _savingChoice == null,
      prefix: _savingChoice == id
          ? const SizedBox.square(
              dimension: 16,
              child: FCircularProgress(semanticsLabel: AppStrings.deploying),
            )
          : Icon(
              selected
                  ? AppIcons.circleCheck
                  : AppIcons.circle,
            ),
      suffix: option == null ? null : modelAction(option),
      onPress: () async {
        if (selected || _savingChoice != null) return;
        setState(() => _savingChoice = id);
        try {
          await save();
        } finally {
          if (mounted) setState(() => _savingChoice = null);
        }
      },
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 12,
      children: [
        Text(
          '方案包 · ${c.packageDisplayName(key)}',
          style: context.theme.typography.body.sm.copyWith(
            color: context.theme.colors.mutedForeground,
          ),
        ),
        if (schemas.length == 1)
          Text(name(schema), style: context.theme.typography.body.lg)
        else
          FSelect<String>.rich(
            key: const ValueKey('model-schema-selector'),
            label: const Text('编辑输入方案'),
            enabled: !c.busy && _savingChoice == null,
            control: FSelectControl.lifted(
              value: schema.id,
              onChange: (id) {
                if (id != null) setState(() => _editing = id);
              },
            ),
            format: (id) => name(schemas.firstWhere((s) => s.id == id)),
            children: [
              for (final item in schemas)
                FSelectItem(
                  key: ValueKey('edit-model-schema-${item.id}'),
                  value: item.id,
                  title: Text(name(item)),
                  subtitle: Text(item.id),
                ),
            ],
          ),
        if (canChooseGrammar) ...[
          Text('整句组词（单选）', style: context.theme.typography.body.sm),
          FItemGroup(
            children: [
              if (hasPackageDefault)
                choice(
                  id: 'grammar-model-option-$key-default',
                  title: '跟随方案默认',
                  description: defaultDescription,
                  selected: model == null,
                  save: () => c.setSchemaGrammarModel(key, schema.id, '@default'),
                ),
              choice(
                id: 'grammar-model-option-$key-off',
                title: AppStrings.grammarModelOff,
                selected: off,
                save: () => c.setSchemaGrammarModel(key, schema.id, null),
              ),
              for (final option in c.effectiveGrammarModels.where(
                (m) => !AppController.rerankerModelIds.contains(m.id),
              ))
                choice(
                  id: 'grammar-model-option-$key-${option.id}',
                  title: option.installed
                      ? option.shortName
                      : '${option.shortName} · 未下载',
                  description: option.description,
                  selected: model == option.id,
                  available: option.installed,
                  option: option,
                  save: () => c.setSchemaGrammarModel(key, schema.id, option.id),
                ),
            ],
          ),
        ],
        if (!canChooseGrammar && hasPackageDefault)
          Text('$defaultDescription\n当前平台未加载语法模型插件。')
        else if (!c.showModelLibrary)
          const Text('此输入方案未声明语法模型，也没有随包的 .gram 文件。'),
        if (unreferenced.isNotEmpty)
          FAccordion(
            key: ValueKey('bundled-grammar-files-${schema.id}'),
            children: [
              FAccordionItem(
                title: Text('随包但此方案未引用的模型（${unreferenced.length}）'),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 6,
                  children: [
                    for (final file in unreferenced)
                      Text('${file.key} · ${formatLogBytes(file.value)}'),
                  ],
                ),
              ),
            ],
          ),
        if (rerankers.isNotEmpty) ...[
          Text('候选重排（单选）', style: context.theme.typography.body.sm),
          FItemGroup(
            children: [
              choice(
                id: 'schema-reranker-off',
                title: AppStrings.grammarModelOff,
                selected: selectedReranker == null,
                save: () => c.setSchemaReranker(
                  key,
                  schema.id,
                  false,
                  modelId: selectedReranker,
                ),
              ),
              for (final reranker in rerankers)
                choice(
                  id: 'schema-reranker-${reranker.id}',
                  title: reranker.installed
                      ? reranker.shortName
                      : '${reranker.shortName} · 未下载',
                  description: reranker.description,
                  selected: selectedReranker == reranker.id,
                  available: reranker.installed,
                  option: reranker,
                  save: () => c.setSchemaReranker(
                    key,
                    schema.id,
                    true,
                    modelId: reranker.id,
                  ),
                ),
            ],
          ),
        ],
        if (c.wanxiangGrammarError case final failure?) ErrorMessage(failure),
      ],
    );
  }
}

class _ModelsSection extends StatefulWidget {
  const _ModelsSection({required this.controller, this.packageKeys = const {}});
  final AppController controller;
  final Set<String> packageKeys;

  @override
  State<_ModelsSection> createState() => _ModelsSectionState();
}

class _ModelsSectionState extends State<_ModelsSection> {
  static const _families = [
    [AppController.wanxiangHansModelId, 'wanxiang-lts-zh-hant'],
    ['metasequoia-25m', AppController.rerankerModelId],
    ['zh-hans-t-essay-bgw', 'zh-hant-t-essay-bgw'],
  ];
  final _selection = <String, String>{};

  String _title(GrammarModelItemDto model) =>
      model.shortName.replaceFirst('水杉 ', '水杉·');

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final models = {
      for (final model in c.effectiveGrammarModels)
        if (c.supportsGrammarModel(model.id)) model.id: model,
    };
    final families = <String, List<GrammarModelItemDto>>{
      for (final ids in _families)
        ids.first: [for (final id in ids) ?models.remove(id)],
      for (final model in models.values) model.id: [model],
    };
    return Column(
      key: const ValueKey('addon-models'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _CardShelf(
          id: 'model',
          title: '语法模型',
          noun: '模型',
          actions: [
            if (!c.prefersLibjd && widget.packageKeys.isNotEmpty)
              FPopoverMenu(
                menuAnchor: Alignment.topRight,
                childAnchor: Alignment.bottomRight,
                menuBuilder: (_, popover, _) => [
                  FItemGroup(
                    children: [
                      for (final key in widget.packageKeys)
                        _schemaModelMenuItem(
                          context,
                          c,
                          key,
                          popover,
                          showPackageName: true,
                        ),
                    ],
                  ),
                ],
                builder: (_, popover, _) => ActionButton(
                  '按方案设置',
                  key: const ValueKey('model-shelf-settings'),
                  icon: AppIcons.adjustmentsHorizontal,
                  iconOnly: c.isMobile,
                  compact: true,
                  onPress: c.busyOutsideDeployment ? null : popover.toggle,
                ),
              ),
          ],
          children: [
            for (final entry in families.entries)
              if (entry.value.isNotEmpty)
                _modelCard(context, c, entry.key, entry.value),
          ],
        ),
        if (c.wanxiangGrammarError case final error?) ...[
          const SizedBox(height: 8),
          ErrorMessage(error),
        ],
      ],
    );
  }

  Widget _modelCard(
    BuildContext context,
    AppController c,
    String family,
    List<GrammarModelItemDto> variants,
  ) {
    final model =
        variants.where((model) => model.id == _selection[family]).firstOrNull ??
        variants.first;
    final id = model.id;
    final installed = model.installed;
    final isWanxiangHans = id == AppController.wanxiangHansModelId;
    final managing = c.isManagingGrammarModel(id);
    final sizeText = formatLogBytes(model.size);
    final pct = c.wanxiangGrammarProgress?.percent ?? 0;
    final canCancel = c.canCancelWanxiangGrammarDownload;
    final descriptionStyle = context.theme.typography.body.sm.copyWith(
      color: AppPalette.of(context).muted,
      fontSize: 14,
      height: 1.5,
    );
    final title = Text(
      _title(model),
      semanticsLabel: model.name,
      style: context.theme.typography.body.lg.copyWith(
        fontSize: 17,
        fontWeight: FontWeight.w700,
      ),
    );
    return _ShelfCard(
      key: ValueKey('shelf-model-$id'),
      child: HairlineGridCell(
        key: isWanxiangHans
            ? const ValueKey('wanxiang-grammar')
            : ValueKey('grammar-model-$id'),
        padding: EdgeInsets.zero,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              spacing: 8,
              children: [
                _CardStamp(icon: AppIcons.cpu),
                Expanded(
                  child: Text(
                    sizeText,
                    textAlign: TextAlign.end,
                    style: context.theme.typography.body.xs.copyWith(
                      color: AppPalette.of(context).muted,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            if (variants.length == 1)
              title
            else
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: _CardVariantTitle(
                  key: ValueKey('model-variant-title-$family'),
                  label: title,
                  options: {
                    for (final variant in variants) variant.id: _title(variant),
                  },
                  selected: id,
                  optionKeyPrefix: 'model-variant',
                  onSelect: (id) => setState(() => _selection[family] = id),
                ),
              ),
            const SizedBox(height: 6),
            Flexible(
              child: Align(
                alignment: Alignment.topLeft,
                child: Text(model.description, style: descriptionStyle),
              ),
            ),
            const SizedBox(height: 16),
            ActionRow(
              keepPairTogether: true,
              children: [
                if (managing)
                  ActionButton(
                    canCancel
                        ? (pct > 0
                              ? '${AppStrings.cancel} $pct%'
                              : AppStrings.cancel)
                        : (pct > 0
                              ? '${AppStrings.deploying} $pct%'
                              : AppStrings.deploying),
                    icon: canCancel ? AppIcons.x : null,
                    compact: true,
                    loading: !canCancel,
                    onPress: canCancel ? c.cancelWanxiangGrammarDownload : null,
                  )
                else
                  ActionButton(
                    installed ? AppStrings.uninstall : AppStrings.download,
                    icon: installed
                        ? AppIcons.trash
                        : AppIcons.download,
                    iconOnly: c.isMobile,
                    onPress: c.canManageGrammarModel(model)
                        ? () => c.manageGrammarModel(id, !installed)
                        : null,
                  ),
                FPopoverMenu(
                  menuAnchor: Alignment.topRight,
                  childAnchor: Alignment.bottomRight,
                  menuBuilder: (_, popover, _) => [
                    FItemGroup(
                      children: [
                        FItem(
                          title: const Text('仓库地址'),
                          prefix: const Icon(AppIcons.externalLink),
                          onPress: () {
                            popover.hide();
                            c.open(model.repoUrl);
                          },
                        ),
                      ],
                    ),
                  ],
                  builder: (_, popover, _) =>
                      _SchemeMoreButton(onPress: popover.toggle),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

Map<String, Widget> _addonCells(BuildContext context, AppController c) {
  Widget addon({
    required String key,
    required String packageKey,
    required String title,
    required String repositoryUrl,
    required String label,
    required String tooltip,
    required bool showInstall,
    required VoidCallback? install,
    required bool installed,
    required VoidCallback? uninstall,
    required bool active,
    required int? progressPercent,
    required String? error,
    Widget? extra,
  }) {
    final isEnglish = packageKey == 'easy_en';
    final isWanxiang = packageKey == 'wanxiang';
    final currentPackage = c.local?.installedScheme;
    final isolatedPackage = c.isolatedPackages
        .where((package) => package.packageKey == packageKey)
        .firstOrNull;
    final rime = c.rimeAddons[packageKey];
    final info = isEnglish
        ? c.addon
        : packageKey == 'wanxiang'
        ? c.wanxiang
        : rime?.status;
    final hasUpdate = isEnglish
        ? c.addonHasUpdate
        : packageKey == 'wanxiang'
        ? c.wanxiangHasUpdate
        : rime?.hasUpdate == true;
    final inUse = c.prefersLibjd
        ? !isEnglish && c.isUsingLibjd && c.activeSchemeKey == packageKey
        : isolatedPackage?.active == true &&
              (isolatedPackage?.ready == true ||
                  (currentPackage == packageKey && c.hasUsableBuild));
    final importing = c.isImportingLibjd && c.installingSchemeKey == packageKey;
    final uninstalled = !inUse && !installed && info != null;
    final latestVersion = isEnglish
        ? c.addonLatestVersion
        : packageKey == 'wanxiang'
        ? c.wanxiangLatestVersion
        : rime?.latestVersion;
    final version = (installed ? info?.version : latestVersion)?.trim();
    final deployLabel = c.hasPackageDeployProgress
        ? c.packageDeployLabel(packageKey)
        : c.deployingSchemeKey == packageKey && (c.isDeploying || active)
        ? AppStrings.deploying
        : null;
    final cardError = c.packageDeployError(packageKey) ?? error;
    final palette = AppPalette.of(context);
    final mobile = c.isMobile;
    final titleStyle = context.theme.typography.body.sm.copyWith(
      fontSize: mobile
          ? 16
          : MediaQuery.sizeOf(context).width >= 720
          ? 22
          : 24,
      height: 1.1,
      fontWeight: FontWeight.w700,
      letterSpacing: -.34,
    );
    if (c.shouldFetchRemoteSchemeLogo(
      packageKey,
      repoUrl: repositoryUrl,
      addonInstalled: installed,
    )) {
      unawaited(
        c.ensureRemoteSchemeLogo(
          packageKey,
          repoUrl: repositoryUrl,
          addonInstalled: installed,
        ),
      );
    }
    final hasAddonLogo = c.effectiveSchemeLogoPath(packageKey) != null;
    final cardState =
        !inUse &&
            !uninstalled &&
            (info == null ||
                hasUpdate ||
                (!c.prefersLibjd && !info.deployed) ||
                (c.prefersLibjd && !isEnglish))
        ? StatusPill(
            info == null
                ? AppStrings.checking
                : hasUpdate
                ? '可更新'
                : c.prefersLibjd && !isEnglish
                ? (c.usesImportedLibjd(packageKey) ? '已转换' : '待转换')
                : AppStrings.pendingDeploy,
            color: hasUpdate
                ? ChromeAccent.of(context)
                : installed
                ? palette.success
                : palette.muted,
          )
        : null;
    final variantLabel = AppStrings.wanxiangVariants[c.selectedWanxiangVariant];
    final displayTitle = isWanxiang && variantLabel != null
        ? '$title·$variantLabel'
        : title;
    final titleText = Text(
      displayTitle,
      maxLines: isWanxiang ? 2 : 1,
      overflow: TextOverflow.ellipsis,
      strutStyle: !mobile && !isWanxiang
          ? StrutStyle.fromTextStyle(titleStyle, forceStrutHeight: true)
          : null,
      style: isWanxiang && !mobile
          ? titleStyle.copyWith(fontSize: 17)
          : !mobile && displayTitle.length > 10
          ? titleStyle.copyWith(fontSize: 18)
          : titleStyle,
    );
    final name = hasAddonLogo
        ? Row(
            spacing: 6,
            mainAxisSize: MainAxisSize.min,
            children: [
              SchemaLogo(
                controller: c,
                size: !mobile
                    ? (MediaQuery.sizeOf(context).width >= 720 ? 32 : 30)
                    : 24,
                schemeKey: packageKey,
                appLogoFallback: false,
              ),
              Flexible(child: titleText),
            ],
          )
        : titleText;
    return HairlineGridCell(
      key: ValueKey(key),
      padding: EdgeInsets.zero,
      child: _SchemeCardMenu(
        builder: (context, menu) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _SchemeCardHeader(
              metadata: Row(
                children: [
                  _CardStamp(label: title.characters.first),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      version ?? '',
                      textAlign: TextAlign.end,
                      style: context.theme.typography.body.sm.copyWith(
                        color: inUse && !mobile
                            ? ChromeAccent.readableOn(
                                ChromeAccent.of(context),
                                palette.surface,
                              )
                            : palette.muted,
                        fontSize: mobile ? 12 : 13,
                        fontWeight: inUse && !mobile
                            ? FontWeight.w600
                            : FontWeight.w400,
                      ),
                    ),
                  ),
                ],
              ),
              heading: Row(
                spacing: 6,
                children: [
                  Flexible(
                    child: isWanxiang
                        ? _CardVariantTitle(
                            key: const ValueKey('wanxiang-variant-title'),
                            label: name,
                            options: AppStrings.wanxiangVariants,
                            selected: c.selectedWanxiangVariant,
                            optionKeyPrefix: 'wanxiang-variant',
                            onSelect: c.busyOutsideDeployment
                                ? null
                                : c.selectWanxiangVariant,
                            onSecondaryPress: menu.show,
                          )
                        : name,
                  ),
                  if (!mobile) ?cardState,
                ],
              ),
            ),
            SizedBox(height: mobile ? 6 : 10),
            ActionRow(
              keepPairTogether: mobile,
              children: [
                if (active)
                  ActionButton(
                    c.removingSchemeKey == packageKey
                        ? '正在卸载…'
                        : (progressPercent ?? 0) > 0
                        ? '下载中 $progressPercent%'
                        : AppStrings.installing,
                    compact: mobile,
                    loading: true,
                  )
                else if (showInstall && label != AppStrings.deploy)
                  ActionButton(
                    label,
                    compact: mobile,
                    primary: installed,
                    icon: AppIcons.download,
                    iconOnly: mobile,
                    tooltip: tooltip,
                    onPress: install,
                  ),
                if (!active && inUse && mobile && deployLabel == null)
                  const _InUseLabel()
                else if (!active && (installed || deployLabel != null))
                  ActionButton(
                    deployLabel ??
                        (inUse
                            ? '使用中'
                            : isEnglish && c.prefersLibjd
                            ? '切换至 Rime 使用'
                            : '使用'),
                    compact: mobile,
                    primary: !inUse,
                    success: inUse && deployLabel == null,
                    icon: inUse ? AppIcons.check : AppIcons.playerPlay,
                    iconOnly: mobile && deployLabel == null,
                    loading:
                        deployLabel == AppStrings.packageDeploying ||
                        deployLabel == AppStrings.deploying,
                    onPress: c.busy || inUse || deployLabel != null
                        ? null
                        : () => c.switchPackage(packageKey),
                  ),
                FPopoverMenu(
                  control: FPopoverControl.managed(controller: menu),
                  menuAnchor: Alignment.topRight,
                  childAnchor: Alignment.bottomRight,
                  menuBuilder: (_, popover, _) => [
                    FItemGroup(
                      children: [
                        if (installed && packageKey == 'wanxiang')
                          FItem(
                            title: const Text('重新下载完整方案'),
                            prefix: const Icon(AppIcons.download),
                            onPress: install == null
                                ? null
                                : () {
                                    popover.hide();
                                    install();
                                  },
                          ),
                        if (installed && !c.prefersLibjd)
                          FItem(
                            title: const Text('重新部署'),
                            prefix: const Icon(AppIcons.refresh),
                            onPress: c.canDeploy
                                ? () {
                                    popover.hide();
                                    c.deploy(schemeKey: packageKey);
                                  }
                                : null,
                          ),
                        if (installed && (!isEnglish || !c.prefersLibjd))
                          FItem(
                            title: Text(
                              c.prefersLibjd
                                  ? selectConversionSchemaLabel
                                  : AppStrings.selectSchemas,
                            ),
                            prefix: const Icon(AppIcons.listCheck),
                            enabled: !c.busyOutsideDeployment,
                            onPress: c.busyOutsideDeployment
                                ? null
                                : () {
                                    popover.hide();
                                    showPackageSchemaSelection(
                                      context,
                                      c,
                                      packageKey,
                                      convert: c.prefersLibjd,
                                    );
                                  },
                          ),
                        if (installed && !c.isMobile)
                          FItem(
                            title: const Text('打开方案目录'),
                            prefix: const Icon(AppIcons.folderOpen),
                            enabled: !c.busyOutsideDeployment,
                            onPress: c.busyOutsideDeployment
                                ? null
                                : () {
                                    popover.hide();
                                    c.openSchemeDirectory(packageKey);
                                  },
                          ),
                        if (installed)
                          _exportSchemeZipItem(c, packageKey, popover),
                        if (!isEnglish &&
                            installed &&
                            !c.prefersLibjd &&
                            c.showModelLibrary)
                          _schemaModelMenuItem(context, c, packageKey, popover),
                        if (installed)
                          _checkSchemeUpdateItem(c, packageKey, popover),
                        FItem(
                          title: const Text('仓库地址'),
                          prefix: const Icon(AppIcons.externalLink),
                          onPress: () {
                            popover.hide();
                            c.open(repositoryUrl);
                          },
                        ),
                        if (installed)
                          FItem(
                            title: const Text(AppStrings.uninstall),
                            variant: FItemVariant.destructive,
                            prefix: const Icon(AppIcons.trash),
                            enabled: uninstall != null,
                            onPress: uninstall == null
                                ? null
                                : () {
                                    popover.hide();
                                    uninstall();
                                  },
                          ),
                        _hideSchemeMenuItem(c, packageKey, popover),
                      ],
                    ),
                  ],
                  builder: (_, popover, _) =>
                      _SchemeMoreButton(onPress: popover.toggle),
                ),
              ],
            ),
            if (mobile && cardState != null) ...[
              const SizedBox(height: 6),
              Align(alignment: Alignment.centerLeft, child: cardState),
            ],
            if (importing) ...[
              const SizedBox(height: 12),
              InstallProgressView(
                active: true,
                progress: c.installProgress,
                message: c.progress,
              ),
            ],
            if (cardError != null) ...[
              const SizedBox(height: 8),
              ErrorMessage(cardError),
            ],
          ],
        ),
      ),
    );
  }

  Widget rimeAddon(String id, RimeAddonSlot slot) {
    final repositoryKey = id == 'triple_pinyin_lssp' ? 'rime_lssp' : id;
    final active = c.operation == slot.operation;
    return addon(
      key: 'addon-${repositoryKey.replaceAll('_', '-')}',
      packageKey: id,
      title: slot.title,
      repositoryUrl: schemeRepositoryUrls[repositoryKey]!,
      label: slot.buttonLabel,
      tooltip: slot.tooltip,
      showInstall: slot.showInstall,
      install: c.canInstallAddon ? () => c.manageRimeAddon(id, true) : null,
      installed: slot.installed,
      uninstall: !c.busy && slot.installed
          ? () => c.manageRimeAddon(id, false)
          : null,
      active: active,
      progressPercent: slot.progress?.percent,
      error: slot.error,
    );
  }

  Future<void> installWanxiang() async {
    if (c.wanxiangUpdateNeedsConfirmation) {
      final confirmed = await showFDialog<bool>(
        context: context,
        builder: (dialogContext, _, animation) => AppDialog(
          title: AppStrings.wanxiangUpdateTitle,
          animation: animation,
          actions: [
            ActionButton(
              AppStrings.cancel,
              onPress: () => Navigator.pop(dialogContext, false),
            ),
            ActionButton(
              AppStrings.update,
              primary: true,
              onPress: () => Navigator.pop(dialogContext, true),
            ),
          ],
          child: const Text(AppStrings.wanxiangUpdateMessage),
        ),
      );
      if (confirmed != true) return;
    }
    await c.manageWanxiang(true);
  }

  return {
    'easy_en': addon(
      key: 'addon-easy-en',
      packageKey: 'easy_en',
      title: schemeDisplayName('easy_en'),
      repositoryUrl: schemeRepositoryUrls['easy_en']!,
      label: c.addonButtonLabel,
      tooltip: c.addonTooltip,
      showInstall: c.showAddonInstall,
      install: c.canInstallAddon ? c.installAddon : null,
      installed: c.addon?.installed == true,
      uninstall: c.canUninstallAddon ? c.uninstallAddon : null,
      active: c.isManagingAddon,
      progressPercent: c.addonProgress?.percent,
      error: c.addonError,
    ),
    'wanxiang': addon(
      key: 'addon-wanxiang',
      packageKey: 'wanxiang',
      title: AppStrings.wanxiang,
      repositoryUrl: schemeRepositoryUrls['wanxiang']!,
      label: c.wanxiangButtonLabel,
      tooltip: c.wanxiangTooltip,
      showInstall: c.showWanxiangInstall,
      install: c.canInstallWanxiang ? installWanxiang : null,
      installed: c.wanxiang?.installed == true,
      uninstall: c.canUninstallWanxiang ? () => c.manageWanxiang(false) : null,
      active: c.isManagingWanxiang,
      progressPercent: c.wanxiangProgress?.percent,
      error: c.wanxiangError,
    ),
    for (final entry in c.rimeAddons.entries)
      entry.key: rimeAddon(entry.key, entry.value),
  };
}
