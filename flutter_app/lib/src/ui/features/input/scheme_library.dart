import 'dart:async' show unawaited;

import 'package:flutter/foundation.dart' show mergeSort;
import 'package:material_ui/material_ui.dart';

import '../../../app/builtin_schemes.dart';
import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../library/cloud_transfer.dart';
import '../search/search_reveal.dart' show SearchReveal;
import 'add_scheme.dart';
import 'addon_view.dart';
import 'model_shelf.dart';
import 'package_view.dart';
import 'schema_selection.dart';
import 'scheme_card.dart';
import 'scheme_filters.dart';
import 'scheme_view.dart';

/// 方案库 and below it 语法模型.
class SchemeLibrarySections extends StatefulWidget {
  const SchemeLibrarySections({super.key, required this.controller});
  final AppController controller;

  @override
  State<SchemeLibrarySections> createState() => _SchemeLibrarySectionsState();
}

class _SchemeLibrarySectionsState extends State<SchemeLibrarySections> {
  Future<List<BundledSchemeChoice>>? _bundled;
  late bool _storageReady;
  String? _adding;
  String? _addError;
  late SearchReveal _reveal = SearchReveal.of(_c);

  AppController get _c => widget.controller;

  void _resetBundled() {
    _storageReady = _c.storageReady;
    _bundled = null;
  }

  Future<void> _add(BundledSchemeChoice choice) async {
    if (_adding != null || _c.busy) return;
    setState(() {
      _adding = choice.packageKey;
      _addError = null;
    });
    try {
      await _c.addBundledScheme(choice);
    } catch (error) {
      if (mounted) setState(() => _addError = errorText(error));
    } finally {
      if (mounted) setState(() => _adding = null);
    }
  }

  @override
  void initState() {
    super.initState();
    _resetBundled();
    _c.inputPageListenable.addListener(_onControllerChanged);
    _c.actionsListenable.addListener(_onControllerChanged);
    _reveal.addListener(_onRevealChanged);
    _onControllerChanged();
    if (_c.bridgeReady && _c.schemeDownloadSizes.isEmpty) {
      unawaited(_c.refreshSchemeDownloadSizes());
    }
  }

  @override
  void didUpdateWidget(covariant SchemeLibrarySections oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != _c) {
      _resetBundled();
      oldWidget.controller.inputPageListenable.removeListener(
        _onControllerChanged,
      );
      oldWidget.controller.actionsListenable.removeListener(
        _onControllerChanged,
      );
      _reveal.removeListener(_onRevealChanged);
      _reveal = SearchReveal.of(_c);
      _c.inputPageListenable.addListener(_onControllerChanged);
      _c.actionsListenable.addListener(_onControllerChanged);
      _reveal.addListener(_onRevealChanged);
      _onControllerChanged();
    }
  }

  @override
  void dispose() {
    _reveal.removeListener(_onRevealChanged);
    _c.inputPageListenable.removeListener(_onControllerChanged);
    _c.actionsListenable.removeListener(_onControllerChanged);
    super.dispose();
  }

  void _onRevealChanged() {
    if (mounted) setState(() {});
  }

  void _onControllerChanged() {
    if (_c.isAndroid && _c.storageReady != _storageReady) {
      setState(_resetBundled);
    }
    if (!_c.hasPendingSchemaSelectionPrompt) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final prompt = _c.takePendingSchemaSelectionPrompt();
      if (prompt == null) return;
      unawaited(
        showPackageSchemaSelection(
          context,
          _c,
          prompt.packageKey,
          activateOnConfirm: prompt.activateOnConfirm,
          convert: prompt.convert,
        ),
      );
    });
  }

  Future<void> _activate(String key) async {
    FocusManager.instance.primaryFocus?.unfocus();
    await _c.activateSchemePackage(key);
  }

  @override
  Widget build(BuildContext context) =>
      FutureBuilder<List<BundledSchemeChoice>>(
        future: _c.startupStatus == null && _c.startupError == null
            ? (_bundled ??= _c.listBundledSchemes())
            : null,
        builder: (context, bundled) => Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            LayoutBuilder(
              builder: (context, box) =>
                  _library(context, bundled, box.maxWidth),
            ),
            if (_c.startupStatus == null &&
                _c.startupError == null &&
                _c.showModelLibrary) ...[
              const SizedBox(height: AppSpace.s32),
              ModelShelf(controller: _c, packageKeys: _modelPackages),
            ],
          ],
        ),
      );

  Set<String> get _installedAddons => {
    if (_c.addon?.installed == true) 'easy_en',
    if (_c.wanxiang?.installed == true) 'wanxiang',
    for (final entry in _c.rimeAddons.entries)
      if (entry.value.installed) entry.key,
    for (final package in _c.isolatedPackages)
      if ((_c.rimeAddons.containsKey(package.packageKey) &&
              _c.rimeAddons[package.packageKey]?.status?.installed != false) ||
          (package.packageKey == 'wanxiang' && _c.wanxiang?.installed != false))
        package.packageKey,
  };

  /// The packages whose schemas can choose a model.
  Set<String> get _modelPackages => {
    for (final key in {
      if (_c.activeSchemeDownloaded) _c.activeSchemeKey,
      for (final package in _c.installedPackages)
        if (package.hasPackageZip) package.schemeKey,
      for (final package in _c.isolatedPackages) package.packageKey,
      ..._installedAddons,
    })
      if (key.replaceFirst(RegExp(r'^builtin/'), '') case final name
          when name != 'easy_en')
        name,
  };

  Widget _library(
    BuildContext context,
    AsyncSnapshot<List<BundledSchemeChoice>> bundled,
    double width,
  ) {
    final c = _c;
    final waiting =
        c.startupStatus != null ||
        (bundled.connectionState == ConnectionState.waiting &&
            !bundled.hasData);
    final touch = AppDensity.of(context).isTouch;
    final compact = WidthClass.of(context) == WidthClass.compact;
    final scale = MediaQuery.textScalerOf(context).scale(1);
    final touchMinWidth = (compact ? 152 : 200) * scale;
    final touchGap = compact ? 10.0 : AppSpace.s16;
    final touchMaxCols = compact ? 2 : 4;
    final singleColumn =
        touch &&
        ((width + touchGap) / (touchMinWidth + touchGap))
                .floor()
                .clamp(1, touchMaxCols) ==
            1;
    final (:cards, :tagOrder, :shown) = _cards(
      bundled.data ?? const [],
      singleColumn: singleColumn,
    );
    final target = c.installingSchemeKey;
    final downloading =
        c.canCancelDownload &&
        !c.isManagingLibjd &&
        (waiting || target == null || !shown.contains(target));
    final errors = {c.installError, c.packageError, _addError}.nonNulls;
    final toolbar = _toolbar(touch);
    // Leaves the title its line with large text.
    final beside =
        width >= MediaQuery.textScalerOf(context).scale(touch ? 132 : 208);
    return PageSection(
      title: '方案库',
      trailing: beside ? toolbar : const [],
      children: [
        if (!beside) ActionBar(children: toolbar),
        SchemeFilters(
          controller: c,
          order: tagOrder,
          onChanged: () {
            _reveal.clearRevealedScheme();
            setState(() {});
          },
        ),
        if (errors.isNotEmpty || downloading)
          Column(
            key: const ValueKey('scheme-library-status'),
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: AppSpace.s8,
            children: [
              for (final error in errors)
                NoticeBanner(tone: Tone.error, title: error),
              // Otherwise the card of the scheme shows this.
              if (downloading) _download(),
            ],
          ),
        KeyedSubtree(
          key: const ValueKey('scheme-shelf'),
          child: waiting
              ? _skeleton(context, touch)
              : cards.isEmpty
              ? const AppCard(
                  children: [
                    EmptyState(icon: AppIcons.filter, title: '没有符合筛选条件的方案'),
                  ],
                )
              : _masonry(context, cards, touch: touch),
        ),
        if (bundled.hasError && bundled.connectionState == ConnectionState.done)
          NoticeBanner(
            tone: Tone.error,
            title: '内置方案列表加载失败',
            description: switch (errorText(bundled.error!)) {
              '' => null,
              final text => text,
            },
            actions: [
              AppButton(
                '重试加载内置方案',
                key: const ValueKey('retry-bundled-schemes'),
                icon: AppIcons.refresh,
                onPress: () => setState(_resetBundled),
              ),
            ],
          ),
      ],
    );
  }

  List<Widget> _toolbar(bool touch) {
    final c = _c;
    return [
      AppIconButton(
        AppIcons.refresh,
        key: const ValueKey('scheme-update-button'),
        label: '检查新版本并刷新本地',
        busy: c.schemeLibraryRefreshing,
        onPress: c.busyOutsideDeployment ? null : c.refreshSchemeLibrary,
      ),
      if (touch)
        AppIconButton(
          AppIcons.plus,
          key: const ValueKey('add-scheme-button'),
          label: '添加方案',
          rank: ButtonRank.primary,
          onPress: () => showAddScheme(context, c),
        )
      else
        AppButton(
          '添加方案',
          key: const ValueKey('add-scheme-button'),
          icon: AppIcons.plus,
          rank: ButtonRank.primary,
          onPress: () => showAddScheme(context, c),
        ),
    ];
  }

  Widget _download() => ListenableBuilder(
    listenable: _c.downloadProgressListenable,
    builder: (context, _) {
      final job = downloadJob(_c.installProgress?.percent ?? 0);
      return AppCard(
        children: [
          Row(
            spacing: AppSpace.s12,
            children: [
              Expanded(
                child: AppProgress(label: job.label, value: job.value),
              ),
              AppButton(
                AppStrings.cancel,
                icon: AppIcons.x,
                onPress: _c.cancelDownload,
              ),
            ],
          ),
        ],
      );
    },
  );

  Widget _skeleton(BuildContext context, bool touch) => touch
      ? const AppCard(children: [Skeleton(lines: 6)])
      : _masonry(context, [
          for (var i = 0; i < 3; i++) const AppCard(children: [Skeleton()]),
        ], touch: false);

  Widget _masonry(
    BuildContext context,
    List<Widget> cards, {
    required bool touch,
  }) {
    if (touch) {
      final compact = WidthClass.of(context) == WidthClass.compact;
      final scale = MediaQuery.textScalerOf(context).scale(1);
      return Masonry(
        minColumnWidth: (compact ? 152 : 200) * scale,
        maxColumns: compact ? 2 : 4,
        gap: compact ? 10 : AppSpace.s16,
        shortestFirst: true,
        children: cards,
      );
    }
    return Masonry(
      minColumnWidth: 258,
      maxColumns: 4,
      gap: AppSpace.s16,
      shortestFirst: true,
      children: cards,
    );
  }

  ({List<Widget> cards, List<SchemeLibraryTag> tagOrder, Set<String> shown})
  _cards(List<BundledSchemeChoice> choices, {bool singleColumn = false}) {
    final c = _c;
    // The two packages of 星猫键道 share a card.
    final xmjd = c.schemeFamily == 'xmjd'
        ? c.scheme
        : c.activeSchemeKey == 'xmjd-feiding'
        ? 'xmjd-feiding'
        : 'xmjd';
    String visibleKey(String key) {
      final normalized = key.startsWith('builtin/')
          ? key.substring('builtin/'.length)
          : key;
      return xmjdVariantSchemes.containsKey(normalized) ? xmjd : normalized;
    }
    final addons = addonViews(c);
    final bundled = {for (final choice in choices) choice.packageKey: choice};
    final account = {
      if (c.accountUser != null)
        for (final package in c.cloudPackages)
          if (package['schemeKey'] is String && package['id'] is String)
            package['schemeKey'] as String: package,
    };
    final keys = <String>{
      for (final key in schemes.keys) visibleKey(key),
      for (final package in c.installedPackages) visibleKey(package.schemeKey),
      ...addons.keys,
      ...account.keys.map(visibleKey),
      ...recommendedSchemes.keys,
      ...bundled.keys,
    };
    final activeKey = visibleKey(c.activeSchemeKey);
    final downloaded = {
      for (final package in c.installedPackages)
        if (package.hasPackageZip) visibleKey(package.schemeKey),
      for (final package in c.isolatedPackages)
        if (c.rimeAddons[package.packageKey]?.status?.installed != false &&
            (package.packageKey != 'wanxiang' ||
                c.wanxiang?.installed != false) &&
            (package.packageKey != 'easy_en' || c.addon?.installed != false))
          visibleKey(package.packageKey),
      ..._installedAddons,
      if (c.activeSchemeDownloaded || c.isUsingLibjd) activeKey,
    };
    final tagOrder = List<SchemeLibraryTag>.of(c.schemeLibraryTagOrder);
    final groupRank = {
      for (final (index, tag) in tagOrder.indexed) tag: index,
    };
    final revealedScheme = _reveal.revealedSchemeKey;
    final ordered = _libraryOrder(
      keys.where(
        (key) =>
            !c.isSchemeHidden(key) &&
            (c.schemeLibraryTags.contains(_tagOf(c, key)) ||
                key == revealedScheme),
      ),
      inUse: (key) => key == activeKey && downloaded.contains(key),
      downloaded: downloaded.contains,
      recorded: (key) => key == xmjd
          ? c.hasSchemeUsage('xmjd') || c.hasSchemeUsage('xmjd-feiding')
          : c.hasSchemeUsage(key),
      usage: (key) => key == xmjd
          ? c.schemeUsageCount('xmjd') + c.schemeUsageCount('xmjd-feiding')
          : c.schemeUsageCount(key),
      groupRank: (key) => groupRank[_tagOf(c, key)] ?? tagOrder.length,
    );
    final shown = ordered.toSet();

    SchemeView Function(BuildContext) viewOf(String key) {
      if (addons[key] case final addon?) return addon;
      if (c.installedPackageFor(key) == null) {
        if (bundled[key] case final choice?) {
          return (context) => _bundledView(choice);
        }
        if (account[key] case final package? when !schemes.containsKey(key)) {
          return (context) => _accountView(context, key, package);
        }
      }
      return (context) =>
          packageView(context, c, key, onActivate: () => _activate(key));
    }

    return (
      cards: [
        for (final key in shown)
          SchemeCard(
            key: ValueKey('shelf-scheme-$key'),
            controller: c,
            view: viewOf(key),
            singleColumn: singleColumn,
          ),
      ],
      tagOrder: tagOrder,
      shown: shown,
    );
  }

  /// A scheme that comes with the App and is not added yet.
  SchemeView _bundledView(BundledSchemeChoice choice) => SchemeView(
    schemeKey: choice.packageKey,
    name: choice.name,
    origin: '内置',
    actions: [
      _adding == choice.packageKey
          ? busyAction(AppStrings.installing)
          : (
              label: '添加',
              icon: AppIcons.plus,
              busy: false,
              onPress: _c.busy || _adding != null ? null : () => _add(choice),
            ),
    ],
    menu: [
      [hideEntry(_c, choice.packageKey)],
    ],
  );

  /// A scheme that lies only in the account.
  SchemeView _accountView(
    BuildContext context,
    String key,
    Map<String, dynamic> package,
  ) {
    final download = schemeDownload(_c, key);
    return SchemeView(
      schemeKey: key,
      name: _c.packageDisplayName(key),
      origin: '账号方案',
      job: download?.job,
      actions: [
        download?.action ??
            (
              label: AppStrings.download,
              icon: AppIcons.download,
              busy: false,
              onPress: _c.busy
                  ? null
                  : () => showCloudPackageTransfer(
                      context,
                      _c,
                      schemeKey: key,
                      packageId: package['id'] as String,
                      totalBytes: (package['size'] as num?)?.toInt() ?? 0,
                    ),
            ),
      ],
    );
  }
}

SchemeLibraryTag _tagOf(AppController c, String key) {
  if (isBundledSchemePackage(key)) return SchemeLibraryTag.builtin;
  if (key == 'kagiroi' || key == 'jaroomaji') return SchemeLibraryTag.japanese;
  if (key == 'bopomofo') return SchemeLibraryTag.pinyin;
  if (schemes.containsKey(key) || xmjdVariantSchemes.containsKey(key)) {
    return SchemeLibraryTag.jiandao;
  }
  if (key == 'easy_en' || key == 'wanxiang' || c.rimeAddons.containsKey(key)) {
    return SchemeLibraryTag.pinyin;
  }
  final installed = c.installedPackageFor(key);
  if (!recommendedSchemes.containsKey(key) &&
      (installed?.source == 'local' ||
          installed?.source == 'market' ||
          installed?.git != null)) {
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
  return SchemeLibraryTag.mine;
}

List<T> _libraryOrder<T>(
  Iterable<T> items, {
  required bool Function(T) inUse,
  required bool Function(T) downloaded,
  required bool Function(T) recorded,
  required int Function(T) usage,
  required int Function(T) groupRank,
}) {
  final ordered = items.toList();
  int tier(T item) => inUse(item)
      ? 0
      : downloaded(item)
      ? 1
      : recorded(item)
      ? 2
      : 3;
  // Stable sorting preserves catalog order for equally ranked items.
  mergeSort(
    ordered,
    compare: (a, b) {
      final byTier = tier(a).compareTo(tier(b));
      if (byTier != 0) return byTier;
      final byUsage = usage(b).compareTo(usage(a));
      if (byUsage != 0) return byUsage;
      return groupRank(a).compareTo(groupRank(b));
    },
  );
  return ordered;
}
