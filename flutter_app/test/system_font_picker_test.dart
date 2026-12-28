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
import 'package:keytao/src/ui/features/skin/system_font_picker.dart';
import 'package:keytao/src/ui/features/skin/theme_editor.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'view_fixture.dart';

const _fontChannel = MethodChannel('ink.rea.keytao/window');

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
  Future<FontImportResultDto> Function(List<String> paths)? onImport;
  Future<void> Function(String family)? onDelete;
  final loads = <String>[];
  final pathRequests = <String>[];
  final fontPaths = <String, String>{};
  final writes = <(String, Object?)>[];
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
      return;
    }
    currentFonts?.removeWhere((f) => f.imported && f.family == family);
  }

  @override
  Future<Uint8List> loadSystemFontBytes({required String family}) {
    loads.add(family);
    if (previewBytes != null) return Future.value(previewBytes!);
    return bytes.future;
  }

  @override
  Future<String?> systemFontPath({required String family}) async {
    pathRequests.add(family);
    return fontPaths[family];
  }

  @override
  Map<String, dynamic> resolveThemeEditorPreview({
    required Map<String, dynamic> source,
    required bool dark,
  }) {
    final preview = super.resolveThemeEditorPreview(source: source, dark: dark);
    preview['font'] = {
      ...preview['font'] as Map<String, dynamic>,
      ...?source['common']?['font'] as Map<String, dynamic>?,
      ...?source[dark ? 'dark' : 'light']?['common']?['font']
          as Map<String, dynamic>?,
    };
    final family = preview['font']['family'] as String?;
    preview['font']['effectiveFamily'] = family?.isEmpty ?? true
        ? null
        : family;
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
                onDeletedInUse: () async {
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
}
