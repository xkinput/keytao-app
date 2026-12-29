import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/operation_timing.dart';
import '../../../rust/api/timing.dart' show AppOperationName;
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../theme.dart' show appFontFallback;
import '../../theme_ink_text.dart';

const themeFontWeights = {
  'ultralight': '极细',
  'thin': '纤细',
  'light': '细',
  'regular': '常规',
  'medium': '中等',
  'semibold': '半粗',
  'bold': '粗',
  'heavy': '重',
  'black': '特粗',
};

String closestThemeFontWeight(String weight, List<String> supported) {
  if (supported.isEmpty || supported.contains(weight)) return weight;
  final weights = themeFontWeights.keys.toList();
  final current = weights.indexOf(weight);
  return supported.reduce(
    (a, b) =>
        (weights.indexOf(a) - current).abs() <=
            (weights.indexOf(b) - current).abs()
        ? a
        : b,
  );
}

/// The weights offered for [family] (all nine for the default font), keeping
/// [selected] selectable if it was saved before the font changed.
Map<String, String> themeFontWeightOptions(
  SystemFontCatalog catalog,
  String family, {
  String? selected,
}) {
  final has = catalog.supportedWeights(family);
  return {
    for (final MapEntry(key: weight, value: name) in themeFontWeights.entries)
      if (has == null || has.contains(weight) || weight == selected)
        weight: name,
  };
}

/// Shared weight selector for 调整输入主题 and 编辑主题.
class ThemeFontWeightSelect extends StatelessWidget {
  const ThemeFontWeightSelect({
    super.key,
    this.label = '字重',
    required this.catalog,
    required this.family,
    required this.value,
    required this.onChanged,
  });

  final String label;
  final SystemFontCatalog catalog;
  final String family;
  final String? value;
  final ValueChanged<String>? onChanged;

  @override
  Widget build(BuildContext context) => AppSelect<String>(
    label: label,
    options: themeFontWeightOptions(catalog, family, selected: value),
    value: value ?? 'regular',
    onChanged: onChanged,
  );
}

bool fontFamilyMatches(String raw, String family) {
  if (family.isEmpty || raw.isEmpty) return false;
  final lower = family.toLowerCase();
  return raw
      .split(',')
      .map((part) => part.trim())
      .any((part) => part.isNotEmpty && part.toLowerCase() == lower);
}

class _FontLoadJob {
  _FontLoadJob(this.key);

  final (String, bool) key;
  final completer = Completer<String?>();
  final tokens = <Object>{};
  bool started = false;
  bool cancelled = false;
  bool stale = false;
}

class SystemFontCatalog extends ChangeNotifier {
  SystemFontCatalog._(this.controller);

  static final _catalogs = Expando<SystemFontCatalog>();
  static int _nextAlias = 0;
  static final _permanentToken = Object();

  /// FontLoader aliases actually registered via [FontLoader.load].
  static final Set<String> loadedFontAliases = <String>{};

  static SystemFontCatalog forController(AppController controller) =>
      _catalogs[controller] ??= SystemFontCatalog._(controller);

  final AppController controller;
  Future<List<SystemFontFamilyDto>>? _listing;
  List<SystemFontFamilyDto>? families;
  final _resolvedAliases = <(String, bool), String?>{};
  final _completedFutures = <(String, bool), Future<String?>>{};
  final _macLoads = <String, Future<String?>>{};
  final _jobs = <(String, bool), _FontLoadJob>{};
  final _queue = Queue<_FontLoadJob>();
  bool _draining = false;
  final _recentlyImported = <String>[];
  int _revision = 0;
  bool _importing = false;
  String? _deletingFamily;
  List<String> _importErrors = const [];

  int get revision => _revision;
  bool get importing => _importing;
  String? get deletingFamily => _deletingFamily;
  List<String> get importErrors => _importErrors;

  void clearImportErrors() {
    if (_importErrors.isEmpty) return;
    _importErrors = const [];
    notifyListeners();
  }

  bool get usesFontLoader => controller.isMobile;

  bool isImported(String family) {
    final list = families;
    if (list == null || family.isEmpty) return false;
    final lower = family.toLowerCase();
    return list.any(
      (font) => font.imported && font.family.toLowerCase() == lower,
    );
  }

  /// Whether [family] should be loaded via Flutter's [FontLoader] with bytes
  /// from the core (always true on mobile, and always true for imported fonts
  /// on every platform so they draw immediately and override system fonts).
  bool usesFontLoaderFor(
    String family, {
    bool? imported,
    String? importedFile,
  }) {
    if (usesFontLoader) return true;
    if (imported == true) return true;
    if (imported == false && (importedFile == null || importedFile.isEmpty)) {
      return false;
    }
    if (isImported(family)) return true;
    // Non-Android resolves effectiveFile only for imported faces.
    return !controller.isAndroid &&
        importedFile != null &&
        importedFile.isNotEmpty;
  }

  List<String>? supportedWeights(String family) {
    if (family.isEmpty) return null;
    final lower = family.toLowerCase();
    return families
        ?.where((font) => font.family.toLowerCase() == lower)
        .firstOrNull
        ?.weights;
  }

  Future<List<SystemFontFamilyDto>> list() =>
      _listing ??= controller.listSystemFontFamilies().then(
        (fonts) {
          families = fonts;
          notifyListeners();
          return fonts;
        },
        onError: (Object error, StackTrace stack) {
          _listing = null;
          Error.throwWithStackTrace(error, stack);
        },
      );

  /// Runs a font import owned by the catalog so closing or reopening the
  /// picker dialog never drops results or permits a second concurrent import.
  Future<void> importFonts() async {
    if (_importing) return;
    _importing = true;
    notifyListeners();
    try {
      final result = await controller.pickAndImportFonts(
        onFilesPicked: () {
          if (_importErrors.isNotEmpty) {
            _importErrors = const [];
            notifyListeners();
          }
        },
      );
      if (result == null) return;
      final errors = [
        for (final failure in result.failed)
          '「${failure.fileName}」${failure.reason}',
      ];
      _importErrors = errors;
      if (result.imported.isNotEmpty) {
        await refresh(newlyImported: result.imported);
      } else {
        notifyListeners();
      }
    } catch (failure) {
      _importErrors = ['字体导入失败：${errorText(failure)}'];
      notifyListeners();
    } finally {
      _importing = false;
      notifyListeners();
    }
  }

  /// Runs an imported-font deletion owned by the catalog so closing the
  /// picker mid-delete still refreshes the list and replaces in-use themes.
  Future<bool> deleteFont(
    SystemFontFamilyDto font, {
    required bool inUse,
    Future<void> Function(String family)? onDeletedInUse,
  }) async {
    if (_deletingFamily != null) return false;
    _deletingFamily = font.family;
    notifyListeners();
    try {
      await controller.deleteImportedFont(family: font.family);
      Object? themeError;
      if (inUse && onDeletedInUse != null) {
        try {
          await onDeletedInUse(font.family);
        } catch (error) {
          themeError = error;
        }
      }
      await refresh(deletedFamily: font.family);
      if (themeError != null) throw themeError;
      return true;
    } catch (failure) {
      _importErrors = ['删除「${font.displayName}」失败：${errorText(failure)}'];
      notifyListeners();
      return false;
    } finally {
      _deletingFamily = null;
      notifyListeners();
    }
  }

  /// Refreshes the listing after importing or deleting fonts and drops cached
  /// preview font loads for affected families so previews update at once.
  Future<List<SystemFontFamilyDto>> refresh({
    List<String> newlyImported = const [],
    String? deletedFamily,
  }) async {
    final fonts = await controller.listSystemFontFamilies();
    families = fonts;
    _listing = Future<List<SystemFontFamilyDto>>.value(fonts);
    if (newlyImported.isNotEmpty) {
      for (final family in newlyImported.reversed) {
        _recentlyImported.removeWhere(
          (item) => item.toLowerCase() == family.toLowerCase(),
        );
        _recentlyImported.insert(0, family);
        _evictLoad(family);
      }
    }
    if (deletedFamily != null && deletedFamily.isNotEmpty) {
      _recentlyImported.removeWhere(
        (item) => item.toLowerCase() == deletedFamily.toLowerCase(),
      );
      _evictLoad(deletedFamily);
    }
    _revision++;
    notifyListeners();
    return fonts;
  }

  void _evictLoad(String family) {
    final lower = family.toLowerCase();
    _resolvedAliases.removeWhere((key, _) => key.$1.toLowerCase() == lower);
    _completedFutures.removeWhere((key, _) => key.$1.toLowerCase() == lower);
    _macLoads.removeWhere((key, _) => key.toLowerCase() == lower);
    for (final entry in _jobs.entries.toList()) {
      if (entry.key.$1.toLowerCase() != lower) continue;
      final job = entry.value;
      job.stale = true;
      if (!job.started) {
        job.cancelled = true;
        _queue.remove(job);
        _jobs.remove(entry.key);
        if (!job.completer.isCompleted) job.completer.complete(null);
      }
    }
  }

  /// Imported fonts with newly imported ones at the top.
  List<SystemFontFamilyDto> orderedImported(List<SystemFontFamilyDto> all) {
    final imported = [
      for (final font in all)
        if (font.imported) font,
    ];
    if (_recentlyImported.isEmpty || imported.length <= 1) return imported;
    final rank = <String, int>{
      for (var i = 0; i < _recentlyImported.length; i++)
        _recentlyImported[i].toLowerCase(): i,
    };
    final recent = <SystemFontFamilyDto>[];
    final rest = <SystemFontFamilyDto>[];
    for (final font in imported) {
      if (rank.containsKey(font.family.toLowerCase())) {
        recent.add(font);
      } else {
        rest.add(font);
      }
    }
    recent.sort(
      (a, b) => rank[a.family.toLowerCase()]!.compareTo(
        rank[b.family.toLowerCase()]!,
      ),
    );
    return [...recent, ...rest];
  }

  String? cachedAlias(
    String family, {
    bool? imported,
    String? importedFile,
  }) {
    if (!usesFontLoaderFor(
      family,
      imported: imported,
      importedFile: importedFile,
    )) {
      return null;
    }
    return _resolvedAliases[(family, true)];
  }

  Future<String?>? load(
    String family, {
    bool? imported,
    String? importedFile,
  }) => subscribe(
    family,
    _permanentToken,
    imported: imported,
    importedFile: importedFile,
  );

  /// Requests a font preview load tied to [token]. Queued [FontLoader] loads
  /// run one at a time and are skipped if [unsubscribe] runs before their turn.
  Future<String?>? subscribe(
    String family,
    Object token, {
    bool? imported,
    String? importedFile,
  }) {
    final useLoader = usesFontLoaderFor(
      family,
      imported: imported,
      importedFile: importedFile,
    );
    if (useLoader) {
      final key = (family, true);
      final done = _completedFutures[key];
      if (done != null) return done;
      final existing = _jobs[key];
      if (existing != null) {
        existing.tokens.add(token);
        return existing.completer.future;
      }
      final job = _FontLoadJob(key)..tokens.add(token);
      _jobs[key] = job;
      _queue.addLast(job);
      unawaited(_drainQueue());
      return job.completer.future;
    }
    if (controller.info.platform == BridgePlatform.macOs) {
      return _macLoads.putIfAbsent(
        family,
        () => measureAppOperation(
          AppOperationName.loadSystemFont,
          () => _resolveMacFamily(family),
        ),
      );
    }
    return null;
  }

  void unsubscribe(String family, Object token) {
    final key = (family, true);
    final job = _jobs[key];
    if (job == null) return;
    job.tokens.remove(token);
    if (job.tokens.isEmpty && !job.started) {
      job.cancelled = true;
      _queue.remove(job);
      _jobs.remove(key);
      if (!job.completer.isCompleted) job.completer.complete(null);
    }
  }

  Future<void> _drainQueue() async {
    if (_draining) return;
    _draining = true;
    try {
      while (_queue.isNotEmpty) {
        final job = _queue.removeFirst();
        if (job.cancelled || job.tokens.isEmpty) {
          if (identical(_jobs[job.key], job)) _jobs.remove(job.key);
          if (!job.completer.isCompleted) job.completer.complete(null);
          continue;
        }
        job.started = true;
        try {
          final alias = await measureAppOperation(
            AppOperationName.loadSystemFont,
            () async {
              final name = 'keytao-system-font-${_nextAlias++}';
              final bytes = await controller.loadSystemFontBytes(
                family: job.key.$1,
              );
              final loader = FontLoader(name)
                ..addFont(Future.value(ByteData.sublistView(bytes)));
              await loader.load();
              loadedFontAliases.add(name);
              unawaited(
                ThemeFontInkCache.instance.prewarm(
                  TextStyle(fontFamily: name, fontWeight: FontWeight.w400),
                ),
              );
              return name;
            },
          );
          if (!job.stale) {
            _resolvedAliases[job.key] = alias;
            _completedFutures[job.key] = Future<String?>.value(alias);
          }
          if (!job.completer.isCompleted) job.completer.complete(alias);
        } catch (_) {
          if (!job.completer.isCompleted) job.completer.complete(null);
        } finally {
          if (identical(_jobs[job.key], job)) {
            _jobs.remove(job.key);
          }
        }
      }
    } finally {
      _draining = false;
    }
  }

  Future<String?> _resolveMacFamily(String family) async {
    const window = MethodChannel('ink.rea.keytao/window');
    final arguments = {'family': family};
    try {
      final resolved = await window.invokeMethod<String>(
        'resolveSystemFontFamily',
        arguments,
      );
      if (resolved != null) return resolved;
      final path = await controller.systemFontPath(family: family);
      if (path == null) return null;
      return await window.invokeMethod<String>('resolveSystemFontFamily', {
        ...arguments,
        'path': path,
      });
    } on MissingPluginException {
      return null;
    }
  }
}

/// Every imported and system font. Null when closed, empty for the default font.
Future<String?> showThemeFontPicker(
  BuildContext context, {
  required AppController controller,
  required String selected,
  Iterable<String> inUseFamilies = const [],
  Future<void> Function(String family)? onDeletedInUse,
}) {
  var deletedInUse = false;
  return showAppDialog<String>(
    context,
    fullPage: true,
    builder: (context) => PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        Navigator.pop(
          context,
          deletedInUse && onDeletedInUse == null ? '' : null,
        );
      },
      child: DialogPane(
        title: '选择字体',
        actions: [
          AppButton(
            '关闭',
            onPress: () => Navigator.pop(
              context,
              deletedInUse && onDeletedInUse == null ? '' : null,
            ),
          ),
        ],
        child: SystemFontPicker(
          catalog: SystemFontCatalog.forController(controller),
          selected: selected,
          inUseFamilies: inUseFamilies,
          onDeletedInUse: (family) async {
            deletedInUse = true;
            await onDeletedInUse?.call(family);
          },
        ),
      ),
    ),
  );
}

sealed class _PickerItem {
  const _PickerItem();
}

final class _DefaultItem extends _PickerItem {
  const _DefaultItem();
}

final class _HeaderItem extends _PickerItem {
  const _HeaderItem(this.title, {required this.topGap});
  final String title;
  final double topGap;
}

final class _FontItem extends _PickerItem {
  const _FontItem(this.font);
  final SystemFontFamilyDto font;
}

class SystemFontPicker extends StatefulWidget {
  const SystemFontPicker({
    super.key,
    required this.catalog,
    required this.selected,
    this.inUseFamilies = const [],
    this.onDeletedInUse,
    this.initialImportErrors = const [],
  });

  final SystemFontCatalog catalog;
  final String selected;
  final Iterable<String> inUseFamilies;
  final Future<void> Function(String family)? onDeletedInUse;

  /// Test/screenshot hook for showing an import error notice directly.
  final List<String> initialImportErrors;

  @override
  State<SystemFontPicker> createState() => _SystemFontPickerState();
}

class _SystemFontPickerState extends State<SystemFontPicker> {
  final _search = TextEditingController();
  late var _listing = widget.catalog.list();
  late String _selected = widget.selected;
  late List<String> _initialErrors = List.of(widget.initialImportErrors);

  List<String> get _errors => _initialErrors.isNotEmpty
      ? _initialErrors
      : widget.catalog.importErrors;

  @override
  void initState() {
    super.initState();
    widget.catalog.addListener(_onCatalogChanged);
  }

  @override
  void didUpdateWidget(SystemFontPicker oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.catalog != widget.catalog) {
      oldWidget.catalog.removeListener(_onCatalogChanged);
      widget.catalog.addListener(_onCatalogChanged);
      _listing = widget.catalog.list();
    }
  }

  void _onCatalogChanged() {
    if (!mounted) return;
    setState(() {
      _listing = widget.catalog.list();
    });
  }

  @override
  void dispose() {
    widget.catalog.removeListener(_onCatalogChanged);
    _search.dispose();
    super.dispose();
  }

  bool _isFamilyInUse(String family) {
    if (family.isEmpty) return false;
    if (fontFamilyMatches(_selected, family)) return true;
    return widget.inUseFamilies.any((raw) => fontFamilyMatches(raw, family));
  }

  Future<void> _importFonts() async {
    if (widget.catalog.importing) return;
    if (_initialErrors.isNotEmpty) {
      setState(() => _initialErrors = const []);
    }
    await widget.catalog.importFonts();
  }

  Future<void> _deleteFont(SystemFontFamilyDto font) async {
    if (widget.catalog.deletingFamily != null) return;
    final inUse = _isFamilyInUse(font.family);
    if (inUse) {
      final ok = await confirm(
        context,
        title: '删除「${font.displayName}」？',
        text: '正在使用这个字体，删除后改用默认字体。',
        ok: '删除',
        danger: true,
      );
      if (!ok || !mounted) return;
    }
    final deleted = await widget.catalog.deleteFont(
      font,
      inUse: inUse,
      onDeletedInUse: widget.onDeletedInUse,
    );
    if (!deleted || !mounted) return;
    if (inUse && fontFamilyMatches(_selected, font.family)) {
      setState(() => _selected = '');
    }
    if (!inUse) {
      showToast(context, '已删除 ${font.displayName}');
    }
  }

  /// Each row loads its font, so the list has to be lazy and needs a height:
  /// what the title, the bar, the optional notice and the dialog button leave.
  double _height(BuildContext context) {
    final media = MediaQuery.of(context);
    final touch = AppDensity.of(context).isTouch;
    var taken = touch ? 228 : 223;
    if (_errors.isNotEmpty) taken += 64;
    return math.max(
      160,
      media.size.height -
          media.padding.vertical -
          media.viewInsets.bottom -
          taken,
    );
  }

  Widget _row(String family, String name, String? previewFamily) {
    final palette = AppPalette.of(context);
    final chosen = _selected.toLowerCase() == family.toLowerCase();
    return Pressable(
      key: ValueKey(family),
      label: name,
      checked: chosen,
      exclusive: true,
      bounce: false,
      ringInside: true,
      onPress: () => Navigator.pop(context, family),
      builder: (context, state) => Container(
        height: 48,
        padding: EdgeInsets.symmetric(
          horizontal: AppDensity.of(context).isTouch ? AppSpace.s4 : 0,
        ),
        decoration: AppDecoration(
          color: state == PressState.hovered || state == PressState.pressed
              ? palette.control
              : null,
          radius: AppRadius.sm,
        ),
        child: Row(
          spacing: AppSpace.s8,
          children: [
            Expanded(
              child: ThemeInkText(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                maxHeight: 44,
                style: AppType.large.copyWith(
                  color: palette.ink,
                  fontWeight: FontWeight.w400,
                  fontFamily: previewFamily,
                  fontFamilyFallback: appFontFallback(context),
                ),
              ),
            ),
            if (chosen)
              Icon(
                AppIcons.check,
                size: AppDensity.of(context).icon,
                color: palette.muted,
              ),
          ],
        ),
      ),
    );
  }

  Widget _fontRow(SystemFontFamilyDto font, String? previewFamily) {
    final row = _row(font.family, font.displayName, previewFamily);
    if (!font.imported) return row;
    final touch = AppDensity.of(context).isTouch;
    final deleting = widget.catalog.deletingFamily;
    return Row(
      spacing: AppSpace.s4,
      children: [
        Expanded(child: row),
        Transform.translate(
          offset: Offset(touch ? AppSpace.s12 : AppSpace.s4, 0),
          child: AppIconButton(
            AppIcons.trash,
            label: '删除${font.displayName}',
            busy: deleting == font.family,
            onPress: deleting != null ? null : () => _deleteFont(font),
          ),
        ),
      ],
    );
  }

  Widget _topBar(BuildContext context) {
    final touch = AppDensity.of(context).isTouch;
    final importing = widget.catalog.importing;
    final search = AppSearchField(
      label: '搜索字体',
      controller: _search,
      onChanged: (_) => setState(() {}),
    );
    final importButton = AppButton(
      importing ? '导入中…' : '导入字体',
      icon: AppIcons.upload,
      busy: importing,
      block: touch,
      onPress: importing ? null : _importFonts,
    );
    if (touch) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpace.s8,
        children: [search, importButton],
      );
    }
    return Row(
      spacing: AppSpace.s8,
      children: [
        Expanded(child: search),
        importButton,
      ],
    );
  }

  Widget _errorNotice() {
    final errors = _errors;
    return NoticeBanner(
      tone: Tone.error,
      title: errors.length == 1 ? errors.single : '部分字体导入失败',
      description: errors.length > 1 ? errors.join('\n') : null,
      dismissLabel: '关闭',
      onDismiss: () {
        if (_initialErrors.isNotEmpty) {
          setState(() => _initialErrors = const []);
        }
        widget.catalog.clearImportErrors();
      },
    );
  }

  List<_PickerItem> _buildItems(List<SystemFontFamilyDto> all, String query) {
    bool matches(SystemFontFamilyDto font) =>
        query.isEmpty ||
        font.displayName.toLowerCase().contains(query) ||
        font.family.toLowerCase().contains(query);
    final imported = [
      for (final font in widget.catalog.orderedImported(all))
        if (matches(font)) font,
    ];
    final system = [
      for (final font in all)
        if (!font.imported && matches(font)) font,
    ];
    final items = <_PickerItem>[];
    if (query.isEmpty) items.add(const _DefaultItem());
    if (imported.isNotEmpty) {
      items.add(_HeaderItem('已导入', topGap: items.isEmpty ? 0 : AppSpace.s12));
      for (final font in imported) {
        items.add(_FontItem(font));
      }
    }
    if (system.isNotEmpty) {
      items.add(_HeaderItem('系统字体', topGap: items.isEmpty ? 0 : AppSpace.s12));
      for (final font in system) {
        items.add(_FontItem(font));
      }
    }
    return items;
  }

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: AppSpace.s16,
    children: [
      _topBar(context),
      if (_errors.isNotEmpty) _errorNotice(),
      SizedBox(
        height: _height(context),
        child: FutureBuilder<List<SystemFontFamilyDto>>(
          future: _listing,
          initialData: widget.catalog.families,
          builder: (context, snapshot) {
            final data = widget.catalog.families ?? snapshot.data;
            if (snapshot.connectionState != ConnectionState.done &&
                data == null) {
              return const Align(
                alignment: Alignment.topCenter,
                child: AppProgress(label: '正在读取系统字体…'),
              );
            }
            if (snapshot.hasError && data == null) {
              return EmptyState(
                icon: AppIcons.alertCircle,
                title: '字体加载失败',
                actions: [
                  AppButton(
                    '重试',
                    icon: AppIcons.refresh,
                    onPress: () =>
                        setState(() => _listing = widget.catalog.list()),
                  ),
                ],
              );
            }
            final query = _search.text.trim().toLowerCase();
            final items = _buildItems(data ?? const [], query);
            if (items.isEmpty && query.isNotEmpty) {
              return const EmptyState(
                icon: AppIcons.search,
                title: '没有匹配的字体',
              );
            }
            final palette = AppPalette.of(context);
            return ListView.builder(
              scrollCacheExtent: const ScrollCacheExtent.pixels(0),
              itemCount: items.length,
              itemBuilder: (context, index) => switch (items[index]) {
                _DefaultItem() => _row('', '默认', null),
                _HeaderItem(:final title, :final topGap) => Padding(
                  padding: EdgeInsets.only(
                    top: topGap + AppSpace.s4,
                    bottom: AppSpace.s4,
                  ),
                  child: Semantics(
                    header: true,
                    child: Text(
                      title,
                      style: AppType.label.copyWith(color: palette.muted),
                    ),
                  ),
                ),
                _FontItem(:final font) => _buildFontItem(font),
              },
            );
          },
        ),
      ),
    ],
  );

  Widget _buildFontItem(SystemFontFamilyDto font) => _FontPreviewRow(
    key: ValueKey((font.family, font.imported, widget.catalog.revision)),
    catalog: widget.catalog,
    font: font,
    builder: (context, previewFamily) => _fontRow(font, previewFamily),
  );
}

class _FontPreviewRow extends StatefulWidget {
  const _FontPreviewRow({
    super.key,
    required this.catalog,
    required this.font,
    required this.builder,
  });

  final SystemFontCatalog catalog;
  final SystemFontFamilyDto font;
  final Widget Function(BuildContext context, String? previewFamily) builder;

  @override
  State<_FontPreviewRow> createState() => _FontPreviewRowState();
}

class _FontPreviewRowState extends State<_FontPreviewRow> {
  final _token = Object();
  String? _previewFamily;
  Future<String?>? _load;

  @override
  void initState() {
    super.initState();
    _subscribe();
  }

  @override
  void didUpdateWidget(_FontPreviewRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.catalog != widget.catalog ||
        oldWidget.font.family != widget.font.family ||
        oldWidget.font.imported != widget.font.imported) {
      oldWidget.catalog.unsubscribe(oldWidget.font.family, _token);
      _subscribe();
    }
  }

  void _subscribe() {
    final font = widget.font;
    final cached = widget.catalog.cachedAlias(
      font.family,
      imported: font.imported,
    );
    if (cached != null) {
      _previewFamily = cached;
      _load = null;
      return;
    }
    final load = widget.catalog.subscribe(
      font.family,
      _token,
      imported: font.imported,
    );
    _load = load;
    if (load == null) {
      _previewFamily = font.family;
      return;
    }
    _previewFamily = null;
    load.then((alias) {
      if (!mounted || _load != load) return;
      setState(() => _previewFamily = alias);
    });
  }

  @override
  void dispose() {
    widget.catalog.unsubscribe(widget.font.family, _token);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      widget.builder(context, _previewFamily);
}
