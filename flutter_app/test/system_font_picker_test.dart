import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/skin/candidate_panel_preview.dart';
import 'package:keytao/src/ui/features/skin/skin_values.dart';
import 'package:keytao/src/ui/features/skin/style_group.dart';
import 'package:keytao/src/ui/features/skin/system_font_picker.dart';
import 'package:keytao/src/ui/features/skin/theme_editor.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'view_fixture.dart';

const _fontChannel = MethodChannel('ink.rea.keytao/window');

class _AndroidPickController extends ViewController {
  _AndroidPickController({required this.onImport})
    : super(BridgePlatform.android);

  final Future<FontImportResultDto> Function(List<String> paths) onImport;

  @override
  Future<FontImportResultDto> importFonts({required List<String> paths}) =>
      onImport(paths);
}

class _FontController extends ViewController {
  _FontController([super.platform = BridgePlatform.macOs]);

  Completer<List<SystemFontFamilyDto>> listing =
      Completer<List<SystemFontFamilyDto>>();
  List<SystemFontFamilyDto>? currentFonts;
  final bytes = Completer<Uint8List>();
  Uint8List? previewBytes;
  int listingCalls = 0;
  int pickCalls = 0;
  List<XFile> pickedFiles = const [];
  final importCalls = <List<String>>[];
  final deleteCalls = <String>[];
  final adjustmentCalls = <(String, Object?)>[];
  Future<FontImportResultDto> Function(List<String> paths)? onImport;
  Future<void> Function(String family)? onDelete;
  Future<Uint8List> Function(String family)? onLoadBytes;
  final loads = <String>[];
  final pathRequests = <String>[];
  final fontPaths = <String, String>{};
  final writes = <(String, Object?)>[];
  final writeTargets = <(String, String, Object?)>[];
  final themeSource = <String, dynamic>{
    'version': 3,
    'meta': {'id': 'my.fixture', 'name': 'Fixture'},
    'common': {
      'font': {'family': '', 'weight': 'bold'},
    },
  };

  @override
  Future<List<XFile>> Function() get pickFontFiles => () async {
    pickCalls++;
    return pickedFiles;
  };

  @override
  Future<List<SystemFontFamilyDto>> listSystemFontFamilies() {
    listingCalls++;
    if (currentFonts != null) return Future.value(List.of(currentFonts!));
    return listing.future;
  }

  @override
  Future<FontImportResultDto> importFonts({required List<String> paths}) {
    importCalls.add(List.of(paths));
    if (onImport != null) return onImport!(paths);
    return Future.value(
      const FontImportResultDto(imported: [], failed: []),
    );
  }

  @override
  Future<void> deleteImportedFont({required String family}) async {
    deleteCalls.add(family);
    if (onDelete != null) {
      await onDelete!(family);
      skinRevision++;
      notifyListeners();
      return;
    }
    currentFonts?.removeWhere((f) => f.imported && f.family == family);
    skinRevision++;
    notifyListeners();
  }

  @override
  Future<bool> setThemeAdjustment(
    String key,
    Object? value, {
    bool? hideCandidatePanel,
  }) async {
    adjustmentCalls.add((key, value));
    if (key == 'fontFamily') {
      themeAdjustments = ThemeAdjustmentsDto(
        accentColor: themeAdjustments.accentColor,
        backgroundColor: themeAdjustments.backgroundColor,
        cornerRadius: themeAdjustments.cornerRadius,
        fontFamily: value as String?,
        fontWeight: themeAdjustments.fontWeight,
        fontSize: themeAdjustments.fontSize,
        orientation: themeAdjustments.orientation,
      );
      skinRevision++;
      notifyListeners();
    }
    return true;
  }

  @override
  Future<Uint8List> loadSystemFontBytes({required String family}) {
    loads.add(family);
    if (onLoadBytes != null) return onLoadBytes!(family);
    if (previewBytes != null) return Future.value(previewBytes!);
    return bytes.future;
  }

  @override
  Future<String?> systemFontPath({required String family}) async {
    pathRequests.add(family);
    return fontPaths[family];
  }

  void _applySourceFont(
    Map<String, dynamic> preview,
    Map<String, dynamic> source,
    bool dark,
  ) {
    preview['font'] = {
      ...preview['font'] as Map<String, dynamic>,
      ...?source['common']?['font'] as Map<String, dynamic>?,
      ...?source[dark ? 'dark' : 'light']?['common']?['font']
          as Map<String, dynamic>?,
    };
    final family = preview['font']['family'] as String?;
    if (family == null || family.isEmpty) {
      preview['font']['effectiveFamily'] = null;
      preview['font'].remove('effectiveFile');
    } else if (currentFonts != null) {
      final match = currentFonts!
          .where((f) => f.family.toLowerCase() == family.toLowerCase())
          .firstOrNull;
      if (match == null) {
        preview['font']['effectiveFamily'] = null;
        preview['font'].remove('effectiveFile');
      } else {
        preview['font']['effectiveFamily'] = match.family;
        if (match.imported) {
          preview['font']['effectiveFile'] = '/tmp/fonts/${match.family}.ttf';
        } else {
          preview['font'].remove('effectiveFile');
        }
      }
    } else {
      preview['font']['effectiveFamily'] = family;
    }
  }

  @override
  Map<String, dynamic> resolveCandidatePanelPreview({
    required UiColorSchemeDto colorScheme,
    required String accentColor,
    double? cornerRadius,
    String backgroundColor = '',
    required double fontSize,
    required bool systemDark,
  }) {
    final preview = super.resolveCandidatePanelPreview(
      colorScheme: colorScheme,
      accentColor: accentColor,
      cornerRadius: cornerRadius,
      backgroundColor: backgroundColor,
      fontSize: fontSize,
      systemDark: systemDark,
    );
    final dark =
        colorScheme == UiColorSchemeDto.dark ||
        (colorScheme == UiColorSchemeDto.auto && systemDark);
    _applySourceFont(preview, themeSource, dark);
    return preview;
  }

  @override
  Map<String, dynamic> resolveThemeEditorPreview({
    required Map<String, dynamic> source,
    required bool dark,
  }) {
    final preview = super.resolveThemeEditorPreview(source: source, dark: dark);
    _applySourceFont(preview, source, dark);
    return preview;
  }

  @override
  Future<Map<String, dynamic>> getThemeEditor() async {
    final snapshot = await super.getThemeEditor();
    snapshot['source'] = jsonDecode(jsonEncode(themeSource));
    for (final dark in [false, true]) {
      snapshot[dark ? 'resolvedDark' : 'resolvedLight'] =
          resolveThemeEditorPreview(source: themeSource, dark: dark);
    }
    return snapshot;
  }

  @override
  Future<Map<String, dynamic>> updateThemeEditor({
    required String target,
    required String path,
    Object? value,
  }) async {
    writes.add((path, value));
    writeTargets.add((target, path, value));
    var node = themeSource.putIfAbsent(
      target,
      () => <String, dynamic>{},
    ) as Map<String, dynamic>;
    final parts = path.split('.');
    for (final part in parts.take(parts.length - 1)) {
      node = node.putIfAbsent(
        part,
        () => <String, dynamic>{},
      ) as Map<String, dynamic>;
    }
    node[parts.last] = value;
    return getThemeEditor();
  }
}

void main() {
  test(
    'weight selection keeps supported values and chooses nearest weight',
    () {
      expect(closestThemeFontWeight('bold', ['regular', 'bold']), 'bold');
      expect(closestThemeFontWeight('bold', ['regular', 'medium']), 'medium');
      expect(
        closestThemeFontWeight('medium', ['regular', 'semibold']),
        'regular',
      );
      expect(closestThemeFontWeight('ultralight', ['light', 'black']), 'light');
    },
  );

  testWidgets(
    'macOS listing is lazy and rows preview by name without loading bytes',
    (tester) async {
      final controller = _FontController();
      addTearDown(controller.dispose);
      controller.fontPaths['Font 99'] = '/fixtures/font99.ttf';
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(_fontChannel, (call) async {
        expect(call.method, 'resolveSystemFontFamily');
        final family = call.arguments['family'];
        if (family == '宋体-简') return 'Songti SC';
        if (family == 'Font 98' ||
            (family == 'Font 99' &&
                call.arguments['path'] != controller.fontPaths[family])) {
          return null;
        }
        return family;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(_fontChannel, null));
      final catalog = SystemFontCatalog.forController(controller);
      expect(controller.listingCalls, 0);
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          home: FScaffold(
            child: Builder(
              builder: (context) => AppButton(
                '选择字体',
                onPress: () => showThemeFontPicker(
                  context,
                  controller: controller,
                  selected: '',
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('选择字体'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(controller.listingCalls, 1);
      expect(find.byType(AppProgress), findsOneWidget);
      controller.listing.complete([
        for (var index = 0; index < 100; index++)
          SystemFontFamilyDto(
            family: index == 0 ? '宋体-简' : 'Font $index',
            displayName: '字体 $index',
            weights: const ['regular'],
          ),
      ]);
      await tester.pump();
      await tester.pump();
      expect(find.text('默认'), findsOneWidget);
      expect(
        tester.widget<Text>(find.text('字体 0')).style?.fontFamily,
        'Songti SC',
      );
      expect(find.text('字体 99'), findsNothing);
      expect(identical(catalog.list(), catalog.list()), isTrue);
      await tester.drag(find.byType(ListView), const Offset(0, -1200));
      await tester.pumpAndSettle();
      expect(find.text('字体 0'), findsNothing);
      await tester.enterText(find.byType(EditableText), 'Font 99');
      await tester.pumpAndSettle();
      expect(
        tester.widget<Text>(find.text('字体 99')).style?.fontFamily,
        'Font 99',
      );
      expect(controller.pathRequests, ['Font 99']);
      await tester.enterText(find.byType(EditableText), 'Font 98');
      await tester.pumpAndSettle();
      expect(tester.widget<Text>(find.text('字体 98')).style?.fontFamily, isNull);
      expect(controller.pathRequests, ['Font 99', 'Font 98']);
      expect(controller.loads, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('mobile font loads are deduplicated and registered', (
    tester,
  ) async {
    final controller = _FontController(BridgePlatform.android);
    addTearDown(controller.dispose);
    final catalog = SystemFontCatalog.forController(controller);
    await tester.runAsync(() async {
      final fontBytes = await rootBundle.load(
        'packages/forui/assets/fonts/inter/Inter.ttf',
      );
      controller.bytes.complete(Uint8List.sublistView(fontBytes));
      final load = catalog.load('Font 0')!;
      expect(catalog.usesFontLoader, isTrue);
      expect(catalog.load('Font 0'), same(load));
      expect(await load, isNotNull);
      expect(controller.loads, ['Font 0']);
    });
    expect(tester.takeException(), isNull);
  });

  testWidgets('picking a family writes its nearest supported weight', (
    tester,
  ) async {
    final controller = _FontController();
    addTearDown(controller.dispose);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_fontChannel, (call) async {
      expect(call.method, 'resolveSystemFontFamily');
      return call.arguments['family'];
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_fontChannel, null));
    controller.listing.complete(const [
      SystemFontFamilyDto(
        family: 'Fixture Sans',
        displayName: '测试字体',
        weights: ['regular', 'medium'],
      ),
    ]);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1150, 1100);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.macOs,
        home: FScaffold(
          child: Builder(
            builder: (context) => AppButton(
              '编辑主题',
              onPress: () =>
                  showThemeEditorDialog(context, controller: controller),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('编辑主题'));
    await tester.pumpAndSettle();
    expect(controller.listingCalls, 0);
    await tester.tap(find.text('字体'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('默认').first);
    await tester.pumpAndSettle();
    expect(controller.listingCalls, 1);
    await tester.tap(find.text('测试字体'));
    await tester.pumpAndSettle();
    expect(controller.writes, isEmpty);
    final weight = tester.widget<AppSelect<String>>(
      find.byWidgetPredicate(
        (widget) => widget is AppSelect<String> && widget.label == '字重',
      ),
    );
    expect(weight.options.keys, ['regular', 'medium']);
    expect(weight.options, isNot(contains('bold')));
    expect(weight.value, 'medium');
    expect(weight.onChanged, isNotNull);
    final preview = find.byType(CandidatePanelPreview);
    final hint = find.byWidgetPredicate(
      (widget) => widget is Semantics && widget.properties.label == '模式提示预览',
    );
    for (final area in [preview, hint]) {
      expect(
        find.descendant(
          of: area,
          matching: find.byWidgetPredicate(
            (widget) =>
                widget is Text && widget.style?.fontFamily == 'Fixture Sans',
          ),
        ),
        findsWidgets,
      );
    }
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(controller.writes, hasLength(1));
    expect(controller.writes.single.$1, 'common.font');
    expect(controller.writes.single.$2, {
      'family': 'Fixture Sans',
      'weight': 'medium',
    });
    expect(controller.loads, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('groups imported before system with accessible delete buttons and search filter', (
    tester,
  ) async {
    final controller = _FontController(BridgePlatform.linux);
    addTearDown(controller.dispose);
    controller.previewBytes = Uint8List.sublistView(
      await rootBundle.load('packages/forui/assets/fonts/inter/Inter.ttf'),
    );
    controller.currentFonts = const [
      SystemFontFamilyDto(
        family: 'LXGW ZhenKai',
        displayName: '霞鹜臻楷',
        weights: ['regular'],
        imported: true,
      ),
      SystemFontFamilyDto(
        family: 'Maple Mono',
        displayName: 'Maple Mono',
        weights: ['regular'],
        imported: true,
      ),
      SystemFontFamilyDto(
        family: 'PingFang SC',
        displayName: '苹方-简',
        weights: ['regular'],
      ),
    ];

    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.linux,
        home: FScaffold(
          child: Builder(
            builder: (context) => AppButton(
              '选择字体',
              onPress: () => showThemeFontPicker(
                context,
                controller: controller,
                selected: 'LXGW ZhenKai',
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('选择字体'));
    await tester.pumpAndSettle();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pumpAndSettle();

    expect(find.text('导入字体'), findsOneWidget);
    expect(find.text('默认'), findsOneWidget);
    expect(find.text('已导入'), findsOneWidget);
    expect(find.text('系统字体'), findsOneWidget);

    final yDefault = tester.getTopLeft(find.text('默认')).dy;
    final yImported = tester.getTopLeft(find.text('已导入')).dy;
    final yZhenkai = tester.getTopLeft(find.text('霞鹜臻楷')).dy;
    final yMaple = tester.getTopLeft(find.text('Maple Mono')).dy;
    final ySystem = tester.getTopLeft(find.text('系统字体')).dy;
    final yPingFang = tester.getTopLeft(find.text('苹方-简')).dy;
    expect(yDefault, lessThan(yImported));
    expect(yImported, lessThan(yZhenkai));
    expect(yZhenkai, lessThan(yMaple));
    expect(yMaple, lessThan(ySystem));
    expect(ySystem, lessThan(yPingFang));

    expect(find.bySemanticsLabel('删除霞鹜臻楷'), findsOneWidget);
    expect(find.bySemanticsLabel('删除Maple Mono'), findsOneWidget);
    expect(find.bySemanticsLabel('删除苹方-简'), findsNothing);

    // Search filters both groups and hides 默认.
    await tester.enterText(find.byType(EditableText), 'Maple');
    await tester.pumpAndSettle();
    expect(find.text('默认'), findsNothing);
    expect(find.text('已导入'), findsOneWidget);
    expect(find.text('Maple Mono'), findsOneWidget);
    expect(find.text('系统字体'), findsNothing);
    expect(find.text('苹方-简'), findsNothing);

    await tester.enterText(find.byType(EditableText), '不存在的字体');
    await tester.pumpAndSettle();
    expect(find.text('没有匹配的字体'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('import with mixed result puts new fonts on top of 已导入, shows error banner, and keeps selection', (
    tester,
  ) async {
    final controller = _FontController(BridgePlatform.linux);
    addTearDown(controller.dispose);
    controller.previewBytes = Uint8List.sublistView(
      await rootBundle.load('packages/forui/assets/fonts/inter/Inter.ttf'),
    );
    controller.currentFonts = [
      const SystemFontFamilyDto(
        family: 'OldImported',
        displayName: '旧字体',
        weights: ['regular'],
        imported: true,
      ),
      const SystemFontFamilyDto(
        family: 'PingFang SC',
        displayName: '苹方-简',
        weights: ['regular'],
      ),
    ];
    final tmp = Directory.systemTemp.createTempSync('keytao-ui-font-test-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final goodFile = File('${tmp.path}/NewFont.ttf')..writeAsBytesSync([0, 1, 0, 0]);
    final badFile = File('${tmp.path}/说明.pdf')..writeAsBytesSync([1, 2, 3, 4]);
    controller.pickedFiles = [XFile(goodFile.path), XFile(badFile.path)];
    controller.onImport = (paths) async {
      controller.currentFonts!.add(
        const SystemFontFamilyDto(
          family: 'NewFont',
          displayName: '新导入字体',
          weights: ['regular'],
          imported: true,
        ),
      );
      return const FontImportResultDto(
        imported: ['NewFont'],
        failed: [FontImportFailureDto(fileName: '说明.pdf', reason: '不是字体文件')],
      );
    };

    String? pickedResult;
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.linux,
        home: FScaffold(
          child: Builder(
            builder: (context) => AppButton(
              '选择字体',
              onPress: () async {
                pickedResult = await showThemeFontPicker(
                  context,
                  controller: controller,
                  selected: 'OldImported',
                );
              },
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('选择字体'));
    await tester.pumpAndSettle();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pumpAndSettle();

    await tester.tap(find.text('导入字体'));
    await tester.pumpAndSettle();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pumpAndSettle();

    expect(controller.importCalls, hasLength(1));
    expect(find.text('「说明.pdf」不是字体文件'), findsOneWidget);
    expect(find.text('新导入字体'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('新导入字体')).dy,
      lessThan(tester.getTopLeft(find.text('旧字体')).dy),
    );
    // Nothing is chosen automatically: dialog stays open with OldImported selected.
    expect(pickedResult, isNull);
    expect(find.text('选择字体'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('double tap while importing does nothing and cancelled dialog does not import', (
    tester,
  ) async {
    final controller = _FontController(BridgePlatform.linux);
    addTearDown(controller.dispose);
    controller.currentFonts = const [
      SystemFontFamilyDto(
        family: 'PingFang SC',
        displayName: '苹方-简',
        weights: ['regular'],
      ),
    ];

    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.linux,
        home: FScaffold(
          child: Builder(
            builder: (context) => AppButton(
              '选择字体',
              onPress: () => showThemeFontPicker(
                context,
                controller: controller,
                selected: '',
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('选择字体'));
    await tester.pumpAndSettle();

    // Cancelled file dialog: no import call, no error.
    controller.pickedFiles = const [];
    await tester.tap(find.text('导入字体'));
    await tester.pumpAndSettle();
    expect(controller.pickCalls, 1);
    expect(controller.importCalls, isEmpty);
    expect(find.byType(NoticeBanner), findsNothing);

    // Double tap while in flight: second tap does nothing.
    final tmp = Directory.systemTemp.createTempSync('keytao-ui-font-busy-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final f = File('${tmp.path}/One.ttf')..writeAsBytesSync([0, 1, 0, 0]);
    controller.pickedFiles = [XFile(f.path)];
    final pending = Completer<FontImportResultDto>();
    controller.onImport = (_) => pending.future;

    await tester.tap(find.text('导入字体'));
    await tester.pump();
    await tester.pump();
    expect(find.text('导入中…'), findsOneWidget);
    await tester.tap(find.text('导入中…'), warnIfMissed: false);
    await tester.pump();
    expect(controller.pickCalls, 2);
    expect(controller.importCalls, hasLength(1));

    pending.complete(const FontImportResultDto(imported: [], failed: []));
    await tester.pumpAndSettle();
    expect(find.text('导入字体'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('delete skips confirmation when unused and asks when in use', (
    tester,
  ) async {
    final controller = _FontController(BridgePlatform.linux);
    addTearDown(controller.dispose);
    controller.previewBytes = Uint8List.sublistView(
      await rootBundle.load('packages/forui/assets/fonts/inter/Inter.ttf'),
    );
    controller.currentFonts = [
      const SystemFontFamilyDto(
        family: 'LXGW ZhenKai',
        displayName: '霞鹜臻楷',
        weights: ['regular'],
        imported: true,
      ),
      const SystemFontFamilyDto(
        family: 'Maple Mono',
        displayName: 'Maple Mono',
        weights: ['regular'],
        imported: true,
      ),
      const SystemFontFamilyDto(
        family: 'PingFang SC',
        displayName: '苹方-简',
        weights: ['regular'],
      ),
    ];

    var clearedInUse = 0;
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.linux,
        home: FScaffold(
          child: Builder(
            builder: (context) => AppButton(
              '选择字体',
              onPress: () => showThemeFontPicker(
                context,
                controller: controller,
                selected: 'LXGW ZhenKai',
                onDeletedInUse: (_) async {
                  clearedInUse++;
                },
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('选择字体'));
    await tester.pumpAndSettle();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pumpAndSettle();

    // Unused font deletes immediately without confirmation dialog.
    await tester.tap(find.bySemanticsLabel('删除Maple Mono'));
    await tester.pumpAndSettle();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pumpAndSettle();
    expect(find.text('正在使用这个字体，删除后改用默认字体。'), findsNothing);
    expect(controller.deleteCalls, ['Maple Mono']);
    expect(find.text('Maple Mono'), findsNothing);
    expect(clearedInUse, 0);

    // In-use font asks confirmation; cancelling keeps it.
    await tester.tap(find.bySemanticsLabel('删除霞鹜臻楷'));
    await tester.pumpAndSettle();
    expect(find.text('删除「霞鹜臻楷」？'), findsOneWidget);
    expect(find.text('正在使用这个字体，删除后改用默认字体。'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(controller.deleteCalls, ['Maple Mono']);
    expect(find.text('霞鹜臻楷'), findsOneWidget);

    // Confirming deletes it and clears theme font.
    await tester.tap(find.bySemanticsLabel('删除霞鹜臻楷'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 5));
    expect(controller.deleteCalls, ['Maple Mono', 'LXGW ZhenKai']);
    expect(find.text('霞鹜臻楷'), findsNothing);
    expect(find.text('已导入'), findsNothing);
    expect(clearedInUse, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('preview loads imported font via FontLoader even with same name as system font and reverts after delete', (
    tester,
  ) async {
    final controller = _FontController(BridgePlatform.linux);
    addTearDown(controller.dispose);
    final fontBytes = Uint8List.sublistView(
      await rootBundle.load('packages/forui/assets/fonts/inter/Inter.ttf'),
    );
    controller.previewBytes = fontBytes;
    controller.currentFonts = [
      const SystemFontFamilyDto(
        family: 'PingFang SC',
        displayName: '苹方-简',
        weights: ['regular'],
        imported: true,
      ),
    ];
    final catalog = SystemFontCatalog.forController(controller);

    final baseTheme = controller.resolveThemeEditorPreview(
      source: const {'version': 3, 'meta': {'id': 'my.t', 'name': 'T'}},
      dark: false,
    );
    final importedTheme = jsonDecode(jsonEncode(baseTheme)) as Map<String, dynamic>;
    importedTheme['font']['family'] = 'PingFang SC';
    importedTheme['font']['effectiveFamily'] = 'PingFang SC';
    importedTheme['font']['effectiveFile'] = '/isolated/fonts/0123456789abcdef.ttf';

    await tester.runAsync(() async {
      await catalog.list();
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.linux,
          home: FScaffold(
            child: CandidatePanelPreview(
              theme: importedTheme,
              fontCatalog: catalog,
              showPreedit: false,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();

    // Imported font must use a unique FontLoader alias, NOT the bare system name.
    expect(controller.loads, ['PingFang SC']);
    final importedText = tester.widget<Text>(find.text('这').first);
    expect(importedText.style?.fontFamily, startsWith('keytao-system-font-'));

    // After deleting the imported font, preview switches back to system/default family.
    controller.currentFonts = const [
      SystemFontFamilyDto(
        family: 'PingFang SC',
        displayName: '苹方-简',
        weights: ['regular'],
        imported: false,
      ),
    ];
    final systemTheme = jsonDecode(jsonEncode(baseTheme)) as Map<String, dynamic>;
    systemTheme['font']['family'] = 'PingFang SC';
    systemTheme['font']['effectiveFamily'] = 'PingFang SC';
    systemTheme['font'].remove('effectiveFile');

    await tester.runAsync(() async {
      await catalog.refresh(deletedFamily: 'PingFang SC');
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.linux,
          home: FScaffold(
            child: CandidatePanelPreview(
              theme: systemTheme,
              fontCatalog: catalog,
              showPreedit: false,
            ),
          ),
        ),
      );
      await tester.pump();
    });

    final revertedText = tester.widget<Text>(find.text('这').first);
    expect(revertedText.style?.fontFamily, 'PingFang SC');
    expect(tester.takeException(), isNull);
  });

  test('mobile import copies content URI / security-scoped XFile to temp file and removes it afterwards', () async {
    final controller = _FontController(BridgePlatform.android);
    addTearDown(controller.dispose);
    String? seenPath;
    List<int>? seenBytes;
    controller.onImport = (paths) async {
      expect(paths, hasLength(1));
      seenPath = paths.single;
      seenBytes = await File(seenPath!).readAsBytes();
      return const FontImportResultDto(imported: ['CopiedFont'], failed: []);
    };
    final result = await controller.importFontFiles([
      XFile.fromData(
        Uint8List.fromList([0, 1, 0, 0, 9, 8, 7]),
        path: 'content://downloads/My Font.ttf',
      ),
    ]);
    expect(result.imported, ['CopiedFont']);
    expect(seenPath, isNotNull);
    expect(seenPath!.endsWith('My Font.ttf'), isTrue);
    expect(seenBytes, [0, 1, 0, 0, 9, 8, 7]);
    expect(File(seenPath!).existsSync(), isFalse);
  });

  test('iOS import deletes picked temp file on success and error, never files outside app temp dir', () async {
    final controller = _FontController(BridgePlatform.ios);
    addTearDown(controller.dispose);
    final inbox = Directory.systemTemp.createTempSync('keytao-ios-inbox-');
    addTearDown(() {
      if (inbox.existsSync()) inbox.deleteSync(recursive: true);
    });
    final outsideBase = Directory('/tmp').existsSync() &&
            !Directory('/tmp')
                .resolveSymbolicLinksSync()
                .startsWith(Directory.systemTemp.resolveSymbolicLinksSync())
        ? Directory('/tmp')
        : Directory.current;
    final outside = outsideBase.createTempSync('keytao-ios-outside-');
    addTearDown(() {
      if (outside.existsSync()) outside.deleteSync(recursive: true);
    });

    final inTmp = File('${inbox.path}/Picked.ttf')
      ..writeAsBytesSync([0, 1, 0, 0]);
    final outsideFile = File('${outside.path}/KeepMe.ttf')
      ..writeAsBytesSync([0, 1, 0, 0]);
    controller.onImport = (_) async =>
        const FontImportResultDto(imported: ['Picked'], failed: []);

    await controller.importFontFiles([
      XFile(inTmp.path),
      XFile(outsideFile.path),
    ]);
    expect(inTmp.existsSync(), isFalse);
    expect(inbox.existsSync(), isTrue);
    expect(outsideFile.existsSync(), isTrue);

    // Also cleans up when core import throws.
    inTmp.writeAsBytesSync([0, 1, 0, 0]);
    controller.onImport = (_) => Future<FontImportResultDto>.error(
      StateError('import failed'),
    );
    await expectLater(
      () => controller.importFontFiles([
        XFile(inTmp.path),
        XFile(outsideFile.path),
      ]),
      throwsStateError,
    );
    expect(inTmp.existsSync(), isFalse);
    expect(inbox.existsSync(), isTrue);
    expect(outsideFile.existsSync(), isTrue);
  });

  test('Android native pickFontFiles deletes temporary directory on success, error, and cancel and reports partial failures', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const androidChannel = MethodChannel('keytao/android');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    Map<String, dynamic>? nextPick;
    messenger.setMockMethodCallHandler(androidChannel, (call) async {
      if (call.method == 'pickFontFiles') return nextPick;
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(androidChannel, null));

    final imported = <List<String>>[];
    FontImportResultDto? nextResult;
    Object? nextError;
    final coreController = _AndroidPickController(
      onImport: (paths) async {
        imported.add(List.of(paths));
        if (nextError != null) throw nextError;
        return nextResult!;
      },
    );
    addTearDown(coreController.dispose);

    // Cancel returns null.
    nextPick = null;
    expect(await coreController.pickAndImportFonts(), isNull);
    expect(imported, isEmpty);

    // Success + partial failure from Android deletes temporaryDirectory.
    final tempOk = Directory.systemTemp.createTempSync('keytao-and-ok-');
    addTearDown(() {
      if (tempOk.existsSync()) tempOk.deleteSync(recursive: true);
    });
    final okFile = File('${tempOk.path}/Good.ttf')..writeAsBytesSync([0, 1]);
    nextPick = {
      'paths': [okFile.path],
      'temporaryDirectory': tempOk.path,
      'failed': [
        {'fileName': 'Broken.ttf', 'reason': '读取失败'},
      ],
    };
    nextResult = const FontImportResultDto(imported: ['GoodFont'], failed: []);
    final okResult = await coreController.pickAndImportFonts();
    expect(okResult?.imported, ['GoodFont']);
    expect(okResult?.failed, hasLength(1));
    expect(okResult?.failed.single.fileName, 'Broken.ttf');
    expect(tempOk.existsSync(), isFalse);

    // Core error still deletes temporaryDirectory.
    final tempErr = Directory.systemTemp.createTempSync('keytao-and-err-');
    addTearDown(() {
      if (tempErr.existsSync()) tempErr.deleteSync(recursive: true);
    });
    final errFile = File('${tempErr.path}/Bad.ttf')..writeAsBytesSync([0, 1]);
    nextPick = {
      'paths': [errFile.path],
      'temporaryDirectory': tempErr.path,
      'failed': const <Map<String, String>>[],
    };
    nextError = StateError('core failed');
    await expectLater(
      () => coreController.pickAndImportFonts(),
      throwsStateError,
    );
    expect(tempErr.existsSync(), isFalse);
  });

  test('unreadable XFile becomes one failure entry while remaining files still import', () async {
    final controller = _FontController(BridgePlatform.ios);
    addTearDown(controller.dispose);
    final tmp = Directory.systemTemp.createTempSync('keytao-partial-fail-');
    addTearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
    final good = File('${tmp.path}/Good.ttf')..writeAsBytesSync([0, 1, 0, 0]);
    controller.onImport = (paths) async {
      expect(paths, hasLength(1));
      return const FontImportResultDto(imported: ['GoodFont'], failed: []);
    };

    final result = await controller.importFontFiles([
      XFile('${tmp.path}/missing.ttf'),
      XFile(good.path),
    ]);
    expect(result.imported, ['GoodFont']);
    expect(result.failed, hasLength(1));
    expect(result.failed.single.fileName, 'missing.ttf');
    expect(result.failed.single.reason, isNotEmpty);
  });

  testWidgets('font list loads imported fonts one at a time and skips scrolled-away rows', (
    tester,
  ) async {
    final controller = _FontController(BridgePlatform.linux);
    addTearDown(controller.dispose);
    final fontBytes = Uint8List.sublistView(
      await rootBundle.load('packages/forui/assets/fonts/inter/Inter.ttf'),
    );
    controller.currentFonts = [
      for (var i = 0; i < 25; i++)
        SystemFontFamilyDto(
          family: 'Imported $i',
          displayName: '导入字体 $i',
          weights: const ['regular'],
          imported: true,
        ),
    ];
    final pending = <String, Completer<Uint8List>>{};
    var active = 0;
    var maxActive = 0;
    controller.onLoadBytes = (family) {
      active++;
      if (active > maxActive) maxActive = active;
      final c = Completer<Uint8List>();
      pending[family] = c;
      return c.future.whenComplete(() => active--);
    };

    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.linux,
        home: FScaffold(
          child: Builder(
            builder: (context) => AppButton(
              '选择字体',
              onPress: () => showThemeFontPicker(
                context,
                controller: controller,
                selected: '',
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('选择字体'));
    await tester.pump();
    await tester.pump();
    await tester.pump();

    expect(controller.loads, hasLength(1));
    expect(maxActive, 1);

    // Scroll far down while the first font is still loading so intermediate
    // rows leave the viewport before their turn.
    await tester.drag(find.byType(ListView), const Offset(0, -1000));
    await tester.pumpAndSettle();

    for (var round = 0; round < 30; round++) {
      final unfinished = [
        for (final entry in pending.entries)
          if (!entry.value.isCompleted) entry.value,
      ];
      for (final completer in unfinished) {
        completer.complete(fontBytes);
      }
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
      if (unfinished.isEmpty &&
          pending.values.every((c) => c.isCompleted) &&
          active == 0) {
        break;
      }
    }
    await tester.pumpAndSettle();

    expect(maxActive, 1);
    expect(controller.loads, isNot(contains('Imported 3')));
    expect(controller.loads, isNot(contains('Imported 4')));
    expect(tester.takeException(), isNull);
  });

  testWidgets('closing and reopening dialog during import keeps busy state, blocks second import, and refreshes list', (
    tester,
  ) async {
    final controller = _FontController(BridgePlatform.linux);
    addTearDown(controller.dispose);
    controller.previewBytes = Uint8List.sublistView(
      await rootBundle.load('packages/forui/assets/fonts/inter/Inter.ttf'),
    );
    controller.currentFonts = [
      const SystemFontFamilyDto(
        family: 'PingFang SC',
        displayName: '苹方-简',
        weights: ['regular'],
      ),
    ];
    final tmp = Directory.systemTemp.createTempSync('keytao-reopen-import-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final file = File('${tmp.path}/Fresh.ttf')..writeAsBytesSync([0, 1, 0, 0]);
    controller.pickedFiles = [XFile(file.path)];
    final pending = Completer<FontImportResultDto>();
    controller.onImport = (_) => pending.future;

    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.linux,
        home: FScaffold(
          child: Builder(
            builder: (context) => AppButton(
              '选择字体',
              onPress: () => showThemeFontPicker(
                context,
                controller: controller,
                selected: '',
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('选择字体'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('导入字体'));
    await tester.pump();
    await tester.pump();
    expect(find.text('导入中…'), findsOneWidget);

    // Close dialog while import is still in flight.
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();

    // Reopen while still importing: button must stay busy and block a second import.
    await tester.tap(find.text('选择字体'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('导入中…'), findsOneWidget);
    await tester.tap(find.text('导入中…'), warnIfMissed: false);
    await tester.pump();
    expect(controller.pickCalls, 1);
    expect(controller.importCalls, hasLength(1));

    // Close again before import completes.
    await tester.tap(find.text('关闭'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    controller.currentFonts!.insert(
      0,
      const SystemFontFamilyDto(
        family: 'FreshFont',
        displayName: '新鲜字体',
        weights: ['regular'],
        imported: true,
      ),
    );
    pending.complete(
      const FontImportResultDto(imported: ['FreshFont'], failed: []),
    );
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pumpAndSettle();

    // Reopen: list is fresh and shows the newly imported font.
    await tester.tap(find.text('选择字体'));
    await tester.pumpAndSettle();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pumpAndSettle();
    expect(find.text('导入字体'), findsOneWidget);
    expect(find.text('新鲜字体'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('closing dialog during in-use delete still refreshes catalog and replaces font in theme', (
    tester,
  ) async {
    final controller = _FontController(BridgePlatform.linux);
    addTearDown(controller.dispose);
    controller.previewBytes = Uint8List.sublistView(
      await rootBundle.load('packages/forui/assets/fonts/inter/Inter.ttf'),
    );
    controller.currentFonts = [
      const SystemFontFamilyDto(
        family: 'LXGW ZhenKai',
        displayName: '霞鹜臻楷',
        weights: ['regular'],
        imported: true,
      ),
      const SystemFontFamilyDto(
        family: 'PingFang SC',
        displayName: '苹方-简',
        weights: ['regular'],
      ),
    ];
    final pendingDelete = Completer<void>();
    controller.onDelete = (family) async {
      await pendingDelete.future;
      controller.currentFonts!.removeWhere((f) => f.imported && f.family == family);
    };
    var clearedInUse = 0;

    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.linux,
        home: FScaffold(
          child: Builder(
            builder: (context) => AppButton(
              '选择字体',
              onPress: () => showThemeFontPicker(
                context,
                controller: controller,
                selected: 'LXGW ZhenKai',
                onDeletedInUse: (_) async {
                  clearedInUse++;
                },
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('选择字体'));
    await tester.pumpAndSettle();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pumpAndSettle();

    await tester.tap(find.bySemanticsLabel('删除霞鹜臻楷'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pump();
    await tester.pump();

    // Close picker dialog while deletion is still running.
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();

    pendingDelete.complete();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pumpAndSettle();

    expect(clearedInUse, 1);

    // Reopen dialog: deleted font is gone.
    await tester.tap(find.text('选择字体'));
    await tester.pumpAndSettle();
    expect(find.text('霞鹜臻楷'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('SkinStyleGroup counts in-use fonts, clears deleted font from adjustment record, and never edits theme files', (
    tester,
  ) async {
    final controller = _FontController(BridgePlatform.linux);
    addTearDown(controller.dispose);
    controller.previewBytes = Uint8List.sublistView(
      await rootBundle.load('packages/forui/assets/fonts/inter/Inter.ttf'),
    );
    controller.currentFonts = [
      const SystemFontFamilyDto(
        family: 'LightFont',
        displayName: '浅色字体',
        weights: ['regular'],
        imported: true,
      ),
      const SystemFontFamilyDto(
        family: 'DarkOnlyFont',
        displayName: '深色专用字体',
        weights: ['regular'],
        imported: true,
      ),
      const SystemFontFamilyDto(
        family: 'PingFang SC',
        displayName: '苹方-简',
        weights: ['regular'],
      ),
    ];
    controller.themeAdjustments = const ThemeAdjustmentsDto(
      fontFamily: 'DarkOnlyFont',
    );
    controller.themeSource['light'] = {
      'common': {
        'font': {'family': 'LightFont', 'weight': 'regular'},
      },
    };
    controller.themeSource['dark'] = {
      'common': {
        'font': {'family': 'DarkOnlyFont', 'weight': 'regular'},
      },
    };
    final values = SkinValues(controller);
    addTearDown(values.dispose);

    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.linux,
        scheme: UiColorSchemeDto.light,
        home: FScaffold(
          child: SingleChildScrollView(
            child: SkinStyleGroup(values: values),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('字体'));
    await tester.pumpAndSettle();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pumpAndSettle();

    // Deleting a font used in the adjustment record asks for confirmation.
    await tester.tap(find.bySemanticsLabel('删除深色专用字体'));
    await tester.pumpAndSettle();
    expect(find.text('删除「深色专用字体」？'), findsOneWidget);
    expect(find.text('正在使用这个字体，删除后改用默认字体。'), findsOneWidget);

    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pumpAndSettle();

    expect(controller.deleteCalls, ['DarkOnlyFont']);
    expect(controller.adjustmentCalls, [('fontFamily', null)]);
    expect(controller.themeAdjustments.fontFamily, isNull);
    expect(controller.writeTargets, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('open theme editor counts both modes as in use, updates preview immediately without asking for deleted file, and discarding falls back cleanly', (
    tester,
  ) async {
    final controller = _FontController(BridgePlatform.linux);
    addTearDown(controller.dispose);
    final fontBytes = Uint8List.sublistView(
      await rootBundle.load('packages/forui/assets/fonts/inter/Inter.ttf'),
    );
    controller.currentFonts = [
      const SystemFontFamilyDto(
        family: 'LXGW ZhenKai',
        displayName: '霞鹜臻楷',
        weights: ['regular'],
        imported: true,
      ),
      const SystemFontFamilyDto(
        family: 'DarkOnlyFont',
        displayName: '深色专用字体',
        weights: ['regular'],
        imported: true,
      ),
      const SystemFontFamilyDto(
        family: 'PingFang SC',
        displayName: '苹方-简',
        weights: ['regular'],
      ),
    ];
    controller.themeSource['light'] = {
      'common': {
        'font': {'family': 'LXGW ZhenKai', 'weight': 'regular'},
      },
    };
    controller.themeSource['dark'] = {
      'common': {
        'font': {'family': 'DarkOnlyFont', 'weight': 'regular'},
      },
    };
    controller.onLoadBytes = (family) async {
      final exists = controller.currentFonts!.any(
        (f) => f.family.toLowerCase() == family.toLowerCase(),
      );
      if (!exists) {
        throw StateError('Unknown system font family: $family');
      }
      return fontBytes;
    };

    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1150, 1100);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.linux,
        home: FScaffold(
          child: Builder(
            builder: (context) => AppButton(
              '编辑主题',
              onPress: () =>
                  showThemeEditorDialog(context, controller: controller),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('编辑主题'));
    await tester.pumpAndSettle();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pumpAndSettle();

    await tester.tap(find.text('字体'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('霞鹜臻楷'));
    await tester.pumpAndSettle();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pumpAndSettle();

    // Dark-only font must prompt confirmation even while editing light mode.
    await tester.tap(find.bySemanticsLabel('删除深色专用字体'));
    await tester.pumpAndSettle();
    expect(find.text('删除「深色专用字体」？'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();

    // Delete the light-mode font currently shown in the open editor preview.
    controller.loads.clear();
    await tester.tap(find.bySemanticsLabel('删除霞鹜臻楷'));
    await tester.pumpAndSettle();
    expect(find.text('删除「霞鹜臻楷」？'), findsOneWidget);
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pumpAndSettle();

    // Preview behind the dialog must never ask for the deleted font's bytes.
    expect(controller.loads, isNot(contains('LXGW ZhenKai')));
    expect(tester.takeException(), isNull);

    // Close font picker: editor immediately reflects the default font.
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(find.text('默认'), findsWidgets);

    // Discard editor without saving: saved theme still references the deleted
    // font, and resolving/rendering it falls back to default with no error.
    await tester.tap(find.bySemanticsLabel('返回'));
    await tester.pumpAndSettle();
    expect(find.text('保存对主题的修改？'), findsOneWidget);
    await tester.tap(find.text('放弃修改'));
    await tester.pumpAndSettle();

    final savedLight = controller.resolveCandidatePanelPreview(
      colorScheme: UiColorSchemeDto.light,
      accentColor: '#3B73D9',
      fontSize: 18,
      systemDark: false,
    );
    expect(savedLight['font']['effectiveFamily'], isNull);
    expect(savedLight['font']['effectiveFile'], isNull);
    controller.loads.clear();
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.linux,
        home: FScaffold(
          child: CandidatePanelPreview(
            theme: savedLight,
            fontCatalog: SystemFontCatalog.forController(controller),
            showPreedit: false,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(controller.loads, isEmpty);
    expect(tester.takeException(), isNull);
  });
}
