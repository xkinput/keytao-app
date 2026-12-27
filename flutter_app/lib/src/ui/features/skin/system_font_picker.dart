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

class SystemFontCatalog {
  SystemFontCatalog._(this.controller);

  static final _catalogs = Expando<SystemFontCatalog>();
  static int _nextAlias = 0;

  static SystemFontCatalog forController(AppController controller) =>
      _catalogs[controller] ??= SystemFontCatalog._(controller);

  final AppController controller;
  Future<List<SystemFontFamilyDto>>? _listing;
  List<SystemFontFamilyDto>? families;
  final _loads = <String, Future<String?>>{};

  bool get usesFontLoader => controller.isMobile;

  List<String>? supportedWeights(String family) => family.isEmpty
      ? null
      : families?.where((font) => font.family == family).firstOrNull?.weights;

  Future<List<SystemFontFamilyDto>> list() =>
      _listing ??= controller.listSystemFontFamilies().then(
        (fonts) => families = fonts,
        onError: (Object error, StackTrace stack) {
          _listing = null;
          Error.throwWithStackTrace(error, stack);
        },
      );

  Future<String?>? load(String family) {
    if (usesFontLoader) {
      return _loads.putIfAbsent(
        family,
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
        family,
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

/// Every font of the system. Null when closed, empty for the default font.
Future<String?> showThemeFontPicker(
  BuildContext context, {
  required AppController controller,
  required String selected,
}) => showAppDialog<String>(
  context,
  fullPage: true,
  builder: (context) => DialogPane(
    title: '选择字体',
    actions: [AppButton('关闭', onPress: () => Navigator.pop(context))],
    child: SystemFontPicker(
      catalog: SystemFontCatalog.forController(controller),
      selected: selected,
    ),
  ),
);

class SystemFontPicker extends StatefulWidget {
  const SystemFontPicker({
    super.key,
    required this.catalog,
    required this.selected,
  });

  final SystemFontCatalog catalog;
  final String selected;

  @override
  State<SystemFontPicker> createState() => _SystemFontPickerState();
}

class _SystemFontPickerState extends State<SystemFontPicker> {
  final _search = TextEditingController();
  late var _listing = widget.catalog.list();

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  /// Each row loads its font, so the list has to be lazy and needs a height:
  /// what the title, the field and the button of the dialog leave.
  double _height(BuildContext context) {
    final media = MediaQuery.of(context);
    final taken = AppDensity.of(context).isTouch ? 172 : 223;
    return math.max(
      160,
      media.size.height -
          media.padding.vertical -
          media.viewInsets.bottom -
          taken,
    );
  }

  Widget _row(String family, String name, String? previewFamily) {
    final palette = AppPalette.of(context), chosen = widget.selected == family;
    return Pressable(
      key: ValueKey(family),
      label: name,
      checked: chosen,
      exclusive: true,
      bounce: false,
      ringInside: true,
      onPress: () => Navigator.pop(context, family),
      builder: (context, state) => Container(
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

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: AppSpace.s16,
    children: [
      AppSearchField(
        label: '搜索字体',
        controller: _search,
        onChanged: (_) => setState(() {}),
      ),
      SizedBox(
        height: _height(context),
        child: FutureBuilder<List<SystemFontFamilyDto>>(
          future: _listing,
          builder: (context, snapshot) {
            // A new try keeps the data of the last one until it ends.
            if (snapshot.connectionState != ConnectionState.done) {
              return const Align(
                alignment: Alignment.topCenter,
                child: AppProgress(label: '正在读取系统字体…'),
              );
            }
            if (snapshot.hasError) {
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
            final fonts = [
              for (final font in snapshot.data!)
                if (font.displayName.toLowerCase().contains(query) ||
                    font.family.toLowerCase().contains(query))
                  font,
            ];
            if (fonts.isEmpty && query.isNotEmpty) {
              return const EmptyState(title: '没有匹配的字体');
            }
            // The default font has no name to search for.
            final first = query.isEmpty ? 1 : 0;
            return ListView.builder(
              itemExtent: 48,
              scrollCacheExtent: const ScrollCacheExtent.pixels(0),
              itemCount: fonts.length + first,
              itemBuilder: (context, index) {
                if (index < first) return _row('', '默认', null);
                final font = fonts[index - first];
                final load = widget.catalog.load(font.family);
                if (load == null) {
                  return _row(font.family, font.displayName, font.family);
                }
                return FutureBuilder<String?>(
                  key: ValueKey(font.family),
                  future: load,
                  builder: (context, snapshot) =>
                      _row(font.family, font.displayName, snapshot.data),
                );
              },
            );
          },
        ),
      ),
    ],
  );
}
