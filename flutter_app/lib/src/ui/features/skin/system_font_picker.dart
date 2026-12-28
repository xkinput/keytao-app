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

class SystemFontCatalog extends ChangeNotifier {
  SystemFontCatalog._(this.controller);

  static final _catalogs = Expando<SystemFontCatalog>();
  static int _nextAlias = 0;

  static SystemFontCatalog forController(AppController controller) =>
      _catalogs[controller] ??= SystemFontCatalog._(controller);

  final AppController controller;
  Future<List<SystemFontFamilyDto>>? _listing;
  List<SystemFontFamilyDto>? families;
  final _loads = <(String, bool), Future<String?>>{};
  final _recentlyImported = <String>[];
  int _revision = 0;

  int get revision => _revision;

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

  List<String>? supportedWeights(String family) => family.isEmpty
      ? null
      : families?.where((font) => font.family == family).firstOrNull?.weights;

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

  /// Refreshes the listing after importing or deleting fonts and drops cached
  /// preview font loads for affected families so previews update at once.
  Future<List<SystemFontFamilyDto>> refresh({
    List<String> newlyImported = const [],
    String? deletedFamily,
  }) async {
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
    _listing = null;
    final fonts = await list();
    _revision++;
    notifyListeners();
    return fonts;
  }

  void _evictLoad(String family) {
    final lower = family.toLowerCase();
    _loads.removeWhere((key, _) => key.$1.toLowerCase() == lower);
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

  Future<String?>? load(
    String family, {
    bool? imported,
    String? importedFile,
  }) {
    final useLoader = usesFontLoaderFor(
      family,
      imported: imported,
      importedFile: importedFile,
    );
    if (useLoader) {
      return _loads.putIfAbsent(
        (family, true),
        () => measureAppOperation(AppOperationName.loadSystemFont, () async {
          final alias = 'keytao-system-font-${_nextAlias++}';
          final bytes = await controller.loadSystemFontBytes(family: family);
          final loader = FontLoader(alias)
            ..addFont(Future.value(ByteData.sublistView(bytes)));
          await loader.load();
          return alias;
        }),
      );
    }
    if (controller.info.platform == BridgePlatform.macOs) {
      return _loads.putIfAbsent(
        (family, false),
        () => measureAppOperation(
          AppOperationName.loadSystemFont,
          () => _resolveMacFamily(family),
        ),
      );
    }
    return null;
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
  Future<void> Function()? onDeletedInUse,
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
          onDeletedInUse: () async {
            deletedInUse = true;
            await onDeletedInUse?.call();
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
  final Future<void> Function()? onDeletedInUse;

  /// Test/screenshot hook for showing an import error notice directly.
  final List<String> initialImportErrors;

  @override
  State<SystemFontPicker> createState() => _SystemFontPickerState();
}

class _SystemFontPickerState extends State<SystemFontPicker> {
  final _search = TextEditingController();
  late var _listing = widget.catalog.list();
  late String _selected = widget.selected;
  bool _importing = false;
  String? _deletingFamily;
  late List<String> _importErrors = List.of(widget.initialImportErrors);

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  bool _isFamilyInUse(String family) {
    if (family.isEmpty) return false;
    final lower = family.toLowerCase();
    bool matchesList(String raw) => raw
        .split(',')
        .map((part) => part.trim())
        .any((part) => part.isNotEmpty && part.toLowerCase() == lower);
    if (matchesList(_selected)) return true;
    return widget.inUseFamilies.any(matchesList);
  }

  Future<void> _importFonts() async {
    if (_importing) return;
    setState(() => _importing = true);
    try {
      final files = await widget.catalog.controller.pickFontFiles();
      if (!mounted) return;
      if (files.isEmpty) return;
      setState(() => _importErrors = const []);
      final result = await widget.catalog.controller.importFontFiles(files);
      if (!mounted) return;
      final errors = [
        for (final failure in result.failed)
          '「${failure.fileName}」${failure.reason}',
      ];
      if (result.imported.isNotEmpty) {
        final refreshed = widget.catalog.refresh(
          newlyImported: result.imported,
        );
        setState(() {
          _listing = refreshed;
          _importErrors = errors;
        });
        await refreshed;
      } else {
        setState(() => _importErrors = errors);
      }
    } catch (failure) {
      if (mounted) {
        setState(() => _importErrors = ['字体导入失败：${errorText(failure)}']);
      }
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  Future<void> _deleteFont(SystemFontFamilyDto font) async {
    if (_deletingFamily != null) return;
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
    setState(() => _deletingFamily = font.family);
    try {
      await widget.catalog.controller.deleteImportedFont(family: font.family);
      if (!mounted) return;
      final refreshed = widget.catalog.refresh(deletedFamily: font.family);
      setState(() {
        _listing = refreshed;
        if (inUse) _selected = '';
      });
      await refreshed;
      if (!mounted) return;
      if (inUse) {
        await widget.onDeletedInUse?.call();
      } else {
        showToast(context, '已删除 ${font.displayName}');
      }
    } catch (failure) {
      if (mounted) {
        setState(() => _importErrors = ['删除「${font.displayName}」失败：${errorText(failure)}']);
      }
    } finally {
      if (mounted) setState(() => _deletingFamily = null);
    }
  }

  /// Each row loads its font, so the list has to be lazy and needs a height:
  /// what the title, the bar, the optional notice and the dialog button leave.
  double _height(BuildContext context) {
    final media = MediaQuery.of(context);
    final touch = AppDensity.of(context).isTouch;
    var taken = touch ? 228 : 223;
    if (_importErrors.isNotEmpty) taken += 64;
    return math.max(
      160,
      media.size.height -
          media.padding.vertical -
          media.viewInsets.bottom -
          taken,
    );
  }

  Widget _row(String family, String name, String? previewFamily) {
    final palette = AppPalette.of(context), chosen = _selected == family;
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
              child: Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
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
    return Row(
      spacing: AppSpace.s4,
      children: [
        Expanded(child: row),
        AppIconButton(
          AppIcons.trash,
          label: '删除${font.displayName}',
          busy: _deletingFamily == font.family,
          onPress: _deletingFamily != null ? null : () => _deleteFont(font),
        ),
      ],
    );
  }

  Widget _topBar(BuildContext context) {
    final touch = AppDensity.of(context).isTouch;
    final search = AppSearchField(
      label: '搜索字体',
      controller: _search,
      onChanged: (_) => setState(() {}),
    );
    final importButton = AppButton(
      _importing ? '导入中…' : '导入字体',
      icon: AppIcons.upload,
      busy: _importing,
      block: touch,
      onPress: _importing ? null : _importFonts,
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

  Widget _errorNotice() => NoticeBanner(
    tone: Tone.error,
    title: _importErrors.length == 1 ? _importErrors.single : '部分字体导入失败',
    description: _importErrors.length > 1 ? _importErrors.join('\n') : null,
    dismissLabel: '关闭',
    onDismiss: () => setState(() => _importErrors = const []),
  );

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
      if (_importErrors.isNotEmpty) _errorNotice(),
      SizedBox(
        height: _height(context),
        child: FutureBuilder<List<SystemFontFamilyDto>>(
          future: _listing,
          builder: (context, snapshot) {
            if (snapshot.connectionState != ConnectionState.done &&
                snapshot.data == null) {
              return const Align(
                alignment: Alignment.topCenter,
                child: AppProgress(label: '正在读取系统字体…'),
              );
            }
            if (snapshot.hasError && snapshot.data == null) {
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
            final items = _buildItems(snapshot.data ?? const [], query);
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

  Widget _buildFontItem(SystemFontFamilyDto font) {
    final load = widget.catalog.load(font.family, imported: font.imported);
    if (load == null) return _fontRow(font, font.family);
    return FutureBuilder<String?>(
      key: ValueKey((font.family, font.imported, widget.catalog.revision)),
      future: load,
      builder: (context, snapshot) => _fontRow(font, snapshot.data),
    );
  }
}
