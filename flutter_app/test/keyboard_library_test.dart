import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart' show FScaffold;
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/keyboard_variants.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/skin/skin_page.dart';
import 'package:keytao/src/ui/features/skin/skin_previews.dart';
import 'package:keytao/src/ui/features/skin/skin_values.dart';
import 'package:keytao/src/ui/mobile_keyboard_preview.dart';
import 'package:keytao/src/ui/theme.dart';

import 'controller_parity_test.dart' show FakeCore, deployedLocal;
import 'keyboard_fixture.dart';
import 'view_fixture.dart';

const _phone = Size(420, 860);

Widget _testApp(Widget child) => KeyTaoTheme(
  platform: BridgePlatform.android,
  home: FScaffold(child: child),
);

class _RecommendationCore extends FakeCore {
  final library = sixKeyboards(currentId: 'keytao.keytao26');
  final appliedKeyboards = <String>[];
  final downloadedPackages = <String>[];
  final Map<String, List<PackageSchemaDto>> schemasByKey = {};
  List<InstalledPackageDto> packages = [];

  @override
  Future<List<InstalledPackageDto>> crateApiCoreListInstalledPackages() async =>
      List.of(packages);

  @override
  Future<List<KeyboardSummaryDto>> crateApiCoreGetKeyboardLibrary() async =>
      library;

  @override
  Future<KeyboardSummaryDto?> crateApiCoreGetRecommendedKeyboardForSchema({
    required String schemaId,
  }) async =>
      library.where((k) => k.recommendedSchemas.contains(schemaId)).firstOrNull;

  @override
  Future<KeyboardSummaryDto> crateApiCoreApplyKeyboard({
    required String id,
  }) async {
    appliedKeyboards.add(id);
    for (var i = 0; i < library.length; i++) {
      library[i] = KeyboardCalls.summary(
        library[i],
        current: library[i].id == id,
      );
    }
    return library.firstWhere((k) => k.id == id);
  }

  @override
  Future<void> crateApiCoreSelectSchema({required String schemaId}) async {
    previewSchemaList = SchemaListDto(current: schemaId, schemas: const []);
  }

  @override
  Future<void> crateApiCoreDownloadSchemePackage({
    required String schemeKey,
  }) async {
    downloadedPackages.add(schemeKey);
    packages = [
      for (final pkg in packages)
        if (pkg.schemeKey == schemeKey)
          InstalledPackageDto(
            schemeKey: pkg.schemeKey,
            version: pkg.version,
            active: pkg.active,
            inUse: pkg.inUse,
            hasPackageZip: true,
            displayName: pkg.displayName,
          )
        else
          pkg,
    ];
  }

  @override
  Future<void> crateApiCoreSwitchPackage({
    required String packageKey,
    String? schemaId,
    required FutureOr<String> Function() androidDeploy,
  }) async {
    packages = [
      for (final pkg in packages)
        InstalledPackageDto(
          schemeKey: pkg.schemeKey,
          version: pkg.version,
          active: pkg.schemeKey == packageKey,
          inUse: pkg.schemeKey == packageKey,
          hasPackageZip: pkg.hasPackageZip,
          displayName: pkg.displayName,
        ),
    ];
    previewSchemaList = SchemaListDto(
      current: schemaId ?? packageKey,
      schemas: const [],
    );
  }

  @override
  Future<List<PackageSchemaDto>> crateApiCorePackageSchemas({
    required String schemeKey,
    bool? includeModelTranslators,
  }) async =>
      schemasByKey[schemeKey] ?? const [];
}

/// Answers the clipboard. Returns what was copied.
List<String> _clipboard(WidgetTester tester, {String? text}) {
  final copied = <String>[];
  final messenger = tester.binding.defaultBinaryMessenger
    ..setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied.add((call.arguments as Map)['text'] as String);
      }
      return call.method == 'Clipboard.getData' && text != null
          ? {'text': text}
          : null;
    });
  addTearDown(
    () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
  );
  return copied;
}

void main() {
  testWidgets('a symbol strip scrolls to its last item', (tester) async {
    final controller = ViewController(BridgePlatform.android);
    addTearDown(controller.dispose);
    final theme = controller.resolveCandidatePanelPreview(
      colorScheme: UiColorSchemeDto.light,
      accentColor: '#3B73D9',
      fontSize: 20,
      systemDark: false,
    );
    await tester.pumpWidget(
      _testApp(
        MobileKeyboardPreview(
          schemeName: 'Demo',
          theme: theme,
          fullHeight: true,
          showToolbar: false,
          layoutOverride: {
            'rows': [
              [
                {
                  'label': 'strip',
                  'stackItemHeight': 40,
                  'stack': [
                    for (var i = 0; i < 8; i++) {'label': 's$i', 'value': '$i'},
                  ],
                },
                {'label': 'a'},
              ],
            ],
          },
          onKeyTap: (_, _) {},
        ),
      ),
    );
    expect(find.text('s0').hitTestable(), findsOneWidget);
    expect(find.text('s7').hitTestable(), findsNothing);
    await tester.drag(
      find.byKey(const ValueKey('keyboard-preview-key-strip')),
      const Offset(0, -550),
    );
    await tester.pumpAndSettle();
    expect(find.text('s7').hitTestable(), findsOneWidget);
  });
  testWidgets('another layer never falls back to the letters', (tester) async {
    final controller = ViewController(BridgePlatform.android);
    addTearDown(controller.dispose);
    final theme = controller.resolveCandidatePanelPreview(
      colorScheme: UiColorSchemeDto.light,
      accentColor: '#3B73D9',
      fontSize: 20,
      systemDark: false,
    );
    Future<void> show(String layer, Map<String, dynamic> layout) =>
        tester.pumpWidget(
          _testApp(
            MobileKeyboardPreview(
              schemeName: 'Demo',
              theme: theme,
              fullHeight: true,
              showToolbar: false,
              layoutOverride: layout,
              layerName: layer,
            ),
          ),
        );
    const letters = [
      [
        {'label': 'q'},
        {'label': 'w'},
      ],
    ];
    await show('letters', const {'rows': letters});
    expect(find.text('q'), findsOneWidget);
    // A card carries the letters only.
    for (final layer in ['numbers', 'symbols']) {
      await show(layer, const {'rows': letters});
      expect(tester.takeException(), isNull);
      expect(find.text('q'), findsNothing);
    }
    await show('numbers', const {
      'rows': letters,
      'numberRows': [
        [
          {
            'label': 'ops',
            'stack': [
              {'label': '+'},
              {'label': '/'},
            ],
          },
          {'label': '7'},
        ],
      ],
    });
    expect(find.text('7'), findsOneWidget);
    // Two keys with a gap, not one tall key.
    Rect cell(String label) => tester.getRect(
      find.ancestor(of: find.text(label), matching: find.byType(Container)).first,
    );
    expect(cell('/').top, greaterThan(cell('+').bottom));
    expect(cell('+').height, cell('/').height);
  });

  test(
    'switch keeps either recommended variant and only offers keydo for keydo',
    () async {
      final api = _RecommendationCore()..local = deployedLocal;
      RustLib.initMock(api: api);
      final c = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.ios,
          appVersion: 'test',
          userRoot: '/isolated/keyboard-recommendations',
        ),
      );
      addTearDown(() async {
        c.dispose();
        await api.events.close();
        RustLib.dispose();
      });
      expect(await c.selectSchema('keytao'), isTrue);
      expect(c.recommendedKeyboards.map((k) => k.id), [
        'keytao.keytao26#main',
        'keytao.keytao26#semicolon',
      ]);
      expect(c.pendingRecommendedKeyboards, isEmpty);
      expect(await c.selectSchema('keydo'), isTrue);
      expect(c.pendingRecommendedKeyboards.map((k) => k.id), [
        'keytao.keydo30',
      ]);
    },
  );

  testWidgets('a press on a card switches the keyboard', (tester) async {
    final c = KeyboardController();
    c.recommendedKeyboards = resolveRecommendedKeyboards(c.keyboards, 'keytao');
    await openSections(tester, c, _phone);

    expect(byKey('keyboard-library-more-button'), findsOneWidget);
    for (final keyboard in c.keyboards) {
      final card = byKey('keyboard-card-${keyboard.id}');
      expect(
        find.descendant(of: card, matching: find.text(keyboard.name)),
        findsAtLeastNWidgets(1),
      );
      expect(
        find.descendant(of: card, matching: find.text('推荐')),
        c.recommendedKeyboards.any((k) => keyboardBaseId(k.id) == keyboard.id)
            ? findsOneWidget
            : findsNothing,
      );
    }
    // The switch exists only for a keyboard with mnemonics.
    expect(byKey('mobile-toggle-mnemonicHintsEnabled'), findsNothing);
    final keytaoCard = byKey('keyboard-card-keytao.keytao26');
    await press(
      tester,
      find.descendant(of: keytaoCard, matching: find.text('键道6')).last,
    );
    expect(c.applied, ['keytao.keytao26#main']);
    expect(find.text('已切换为 键道6 · 26 键'), findsOneWidget);
    expect(byKey('mobile-toggle-mnemonicHintsEnabled'), findsOneWidget);
    // The keyboard in use has nothing to switch.
    await press(
      tester,
      find.descendant(of: keytaoCard, matching: find.text('键道6')).last,
    );
    expect(c.applied, hasLength(1));
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('a phone has the switches, the toolbar and the reset', (
    tester,
  ) async {
    final c = KeyboardController();
    await openSections(tester, c, _phone);
    for (final (field, value) in const [
      ('keyHintVisible', false),
      ('numberRowEnabled', true),
      ('keyPreviewEnabled', false),
      ('hapticsEnabled', false),
    ]) {
      c.settings.clear();
      await press(tester, byKey('mobile-toggle-$field'));
      expect(c.settings, [
        {field: value},
      ]);
    }
    expect(byKey('mobile-toolbar-editor-button'), findsNothing);

    c.settings.clear();
    await press(tester, byKey('mobile-keyboard-reset'));
    await pressText(tester, '取消');
    expect(c.settings, isEmpty);
    await press(tester, byKey('mobile-keyboard-reset'));
    await pressText(tester, '恢复默认');
    expect(c.settings, [<String, Object>{}]);
  });

  testWidgets('a computer has only the keyboards', (tester) async {
    await openSections(
      tester,
      KeyboardController(BridgePlatform.macOs),
      const Size(1200, 860),
    );
    expect(byKey('keyboard-profile-grid'), findsOneWidget);
    expect(find.text('键盘开关'), findsNothing);
    expect(byKey('mobile-toolbar-editor-button'), findsNothing);
    expect(byKey('mobile-keyboard-reset'), findsNothing);
  });

  testWidgets('sounds are switched, chosen, heard and deleted', (tester) async {
    final c = KeyboardController()
      ..mobileKeySounds = MobileKeySoundSettingsDto(
        enabled: true,
        volume: 60,
        profile: 'mechanical_blue',
        customSpace: 'wood.wav',
        library_: [
          KeySoundLibraryItemDto(
            filename: 'wood.wav',
            name: 'Wood',
            sizeBytes: BigInt.from(2048),
          ),
        ],
        soundsDir: '',
        message: '',
      );
    await openSections(tester, c, _phone);
    Future<void> expectCall(Finder target, List<String> calls) async {
      c.sounds.clear();
      await press(tester, target);
      expect(c.sounds, calls);
    }

    await expectCall(byKey('mobile-sound-enabled'), [
      'false 60 mechanical_blue false',
    ]);
    await expectCall(byKey('mobile-sound-preview-space'), [
      'play slot:space space',
    ]);
    // A drag saves once, when it ends.
    c.sounds.clear();
    final volume = byKey('mobile-sound-volume');
    await tester.ensureVisible(volume);
    await tester.pumpAndSettle();
    final box = tester.getRect(volume);
    final drag = await tester.startGesture(
      Offset(box.left + box.width * .6, box.bottom - 20),
    );
    await drag.moveBy(const Offset(60, 0));
    await drag.moveBy(const Offset(400, 0));
    await tester.pump();
    expect(c.sounds, isEmpty);
    await drag.up();
    await tester.pumpAndSettle();
    expect(c.sounds, ['true 100 mechanical_blue true']);

    await press(tester, byKey('mobile-sound-pick-standard'));
    await expectCall(find.text('麻将石子音').hitTestable(), [
      'standard=builtin:mahjong_thock:standard',
    ]);
    c.sounds.clear();
    await press(tester, byKey('mobile-sound-delete-wood.wav'));
    await pressText(tester, '取消');
    expect(c.sounds, isEmpty);
    await press(tester, byKey('mobile-sound-delete-wood.wav'));
    await pressText(tester, '删除');
    expect(c.sounds, ['delete wood.wav']);
  });

  group('library', () {
    Future<KeyboardController> open(WidgetTester tester) async {
      final c = KeyboardController();
      c.keyboards = [
        ...c.keyboards,
        KeyboardCalls.summary(
          c.keyboards.first,
          id: 'my.own',
          name: '自用键盘',
          builtIn: false,
          current: false,
        ),
      ];
      await openSections(tester, c, _phone);
      await press(tester, byKey('keyboard-library-more-button'));
      expect(byKey('keyboard-library-page'), findsOneWidget);
      return c;
    }

    Future<void> choose(WidgetTester tester, String id, String entry) async {
      await press(tester, byKey('keyboard-more-$id'));
      await pressText(tester, entry);
    }

    testWidgets('uses, copies, renames and deletes a keyboard', (tester) async {
      final c = await open(tester);
      await press(tester, byKey('keyboard-use-keytao.keydo30'));
      expect(c.applied, ['keytao.keydo30']);
      expect(byKey('keyboard-use-keytao.keydo30'), findsNothing);
      c.failure = '存储不可用';
      await press(tester, byKey('keyboard-use-keytao.qwerty26'));
      c.failure = null;
      expect(find.widgetWithText(NoticeBanner, '存储不可用'), findsOneWidget);

      // A built-in keyboard keeps its name and stays.
      await press(tester, byKey('keyboard-more-keytao.qwerty26'));
      expect(find.text('重命名'), findsNothing);
      expect(find.text('删除'), findsNothing);
      await pressText(tester, '复制副本');
      expect(c.keyboards.last.name, '标准 26 键（副本）');

      await choose(tester, 'my.own', '重命名');
      await tester.enterText(find.byType(EditableText), '  ');
      await pressText(tester, '确定');
      expect(find.text('请填写键盘名称'), findsOneWidget);
      await tester.enterText(find.byType(EditableText), ' 新名字 ');
      await pressText(tester, '确定');
      expect(c.keyboards.singleWhere((k) => k.id == 'my.own').name, '新名字');

      await choose(tester, 'my.own', '删除');
      expect(find.text('确定删除「新名字」吗？此操作无法撤销。'), findsOneWidget);
      await pressText(tester, '取消');
      expect(byKey('keyboard-library-card-my.own'), findsOneWidget);
      await choose(tester, 'my.own', '删除');
      await pressText(tester, '删除');
      expect(byKey('keyboard-library-card-my.own'), findsNothing);
      await tester.pump(const Duration(seconds: 5));
    });

    // Semantics are on here, as with a screen reader.
    testWidgets('the pages below the editor can change', (tester) async {
      final c = await open(tester);
      await press(tester, byKey('keyboard-edit-keytao.qwerty26'));
      await press(tester, byKey('keyboard-editable-key-0-0'));
      await tester.enterText(byKey('key-label-input'), 'Q!');
      await tester.pumpAndSettle();
      // One more card in the library.
      await press(tester, byKey('keyboard-save'));
      expect(c.saved, hasLength(1));
      await tester.sendKeyEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      await press(tester, button('返回'));
      expect(find.text('标准 26 键（自定义）'), findsOneWidget);
      await press(tester, button('返回'));
      expect(byKey('keyboard-library-page'), findsNothing);
      expect(find.text('标准 26 键（自定义）'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('a share string that is too long becomes a file', (
      tester,
    ) async {
      final copied = _clipboard(tester);
      final c = await open(tester);
      await choose(tester, 'my.own', '复制分享串');
      expect(copied, ['keytao-keyboard:my.own']);
      c.exportNeedsFile = true;
      await choose(tester, 'my.own', '复制分享串');
      await pressText(tester, '取消');
      expect(c.shared, isEmpty);
      await choose(tester, 'my.own', '复制分享串');
      await pressText(tester, '导出文件');
      expect(copied, hasLength(1));
      expect(c.shared, ['my.own.json']);
      await choose(tester, 'my.own', '导出文件');
      expect(c.shared, hasLength(2));
      await tester.pump(const Duration(seconds: 5));
    });

    // The button turns as long as a question is open, so nothing settles.
    Future<void> tapText(WidgetTester tester, String text) async {
      await tester.tap(find.text(text).hitTestable().last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
    }

    Future<void> paste(WidgetTester tester) async {
      await press(tester, byKey('keyboard-import-button'));
      await tapText(tester, '粘贴导入');
    }

    testWidgets('import reports an empty clipboard and a bad text', (
      tester,
    ) async {
      final c = await open(tester);
      _clipboard(tester);
      await paste(tester);
      expect(find.text('剪贴板为空'), findsOneWidget);
      _clipboard(tester, text: 'x');
      c.failure = '不是键盘分享串';
      await paste(tester);
      expect(find.text('不是键盘分享串'), findsOneWidget);
      expect(find.text('剪贴板为空'), findsNothing);
      expect(c.imports, isEmpty);
      c.failure = null;
      await paste(tester);
      expect(find.text('不是键盘分享串'), findsNothing);
      expect(find.text('已导入 标准 26 键'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('import asks about a clash with an own keyboard only', (
      tester,
    ) async {
      _clipboard(tester, text: 'x');
      final c = await open(tester);
      final own = c.keyboards.last;
      c.importPreview = KeyboardCalls.importOf(own, conflict: true);
      await paste(tester);
      expect(find.text('同名键盘配置已存在'), findsOneWidget);
      await tapText(tester, '取消');
      expect(c.imports, isEmpty);
      await paste(tester);
      await tapText(tester, '覆盖');
      expect(c.imports.single.overwrite, isTrue);
      expect(find.text('已覆盖 自用键盘'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));

      c.importWarnings = ['未知的指令 foo'];
      await paste(tester);
      await tapText(tester, '另存为副本');
      expect(c.imports.last.overwrite, isFalse);
      expect(find.text('已另存为副本 自用键盘（副本）'), findsOneWidget);
      expect(find.text('未知的指令 foo'), findsOneWidget);

      c.importWarnings = const [];
      c.importPreview = KeyboardCalls.importOf(
        c.keyboards.first,
        builtInConflict: true,
      );
      await paste(tester);
      expect(find.text('同名键盘配置已存在'), findsNothing);
      expect(c.imports, hasLength(3));
      expect(c.imports.last.overwrite, isFalse);
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('one action at a time', (tester) async {
      final c = await open(tester);
      final gate = Completer<void>();
      c.gate = gate.future;
      await tester.tap(byKey('keyboard-use-keytao.keytao26'));
      await tester.pump();
      expect(
        tester.widget<AppButton>(byKey('keyboard-use-keytao.keydo30')).onPress,
        isNull,
      );
      gate.complete();
      await tester.pumpAndSettle();
      expect(
        tester.widget<AppButton>(byKey('keyboard-use-keytao.keydo30')).onPress,
        isNotNull,
      );
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('importing progress hides during conflict question and returns', (
      tester,
    ) async {
      _clipboard(tester, text: 'x');
      final c = await open(tester);
      final own = c.keyboards.last;
      c.importPreview = KeyboardCalls.importOf(own, conflict: true);
      await paste(tester);
      expect(find.text('同名键盘配置已存在'), findsOneWidget);
      expect(find.text('正在导入'), findsNothing);

      final gate = Completer<void>();
      c.gate = gate.future;
      await tapText(tester, '覆盖');
      expect(find.text('正在导入'), findsOneWidget);
      // Applying or editing stays off while the import writes keyboard state.
      expect(
        tester.widget<AppButton>(byKey('keyboard-use-keytao.keytao26')).onPress,
        isNull,
      );
      gate.complete();
      c.gate = null;
      await tester.pumpAndSettle();
      expect(find.text('正在导入'), findsNothing);
      expect(find.text('已覆盖 自用键盘'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('an open card menu stays with its card across grid reorders', (
      tester,
    ) async {
      final c = KeyboardController(BridgePlatform.macOs);
      c.keyboards = [
        ...c.keyboards,
        KeyboardCalls.summary(
          c.keyboards.first,
          id: 'my.own',
          name: '自用键盘',
          builtIn: false,
          current: false,
        ),
      ];
      await openSections(tester, c, const Size(1200, 860));
      await press(tester, byKey('keyboard-library-more-button'));
      await press(tester, byKey('keyboard-more-my.own'));
      expect(entry('重命名'), findsOneWidget);
      // Reverse the list so my.own moves from row 2 col 0 to row 0 col 0.
      c.keyboards = c.keyboards.reversed.toList();
      c.notifyListeners();
      await tester.pumpAndSettle();
      expect(entry('重命名'), findsOneWidget);
    });
  });

  testWidgets('the shell offers the recommended keyboards with a preview', (
    tester,
  ) async {
    final c = KeyboardController();
    c.pendingRecommendedKeyboards = resolveRecommendedKeyboards(
      c.keyboards,
      'keytao',
    );
    await openApp(tester, c, _phone, page: AppPage.input);

    final dialog = byKey('recommended-keyboard-dialog');
    expect(dialog, findsOneWidget);
    expect(find.text('切换推荐键盘'), findsOneWidget);
    expect(
      find.descendant(of: dialog, matching: find.byType(MobileKeyboardPreview)),
      findsOneWidget,
    );
    await press(
      tester,
      find.descendant(of: dialog, matching: find.text('键道6 · 分号键盘')).last,
    );
    await pressText(tester, '切换为 键道6 · 分号键盘');
    expect(c.applied, ['keytao.keytao26#semicolon']);
    expect(c.pendingRecommendedKeyboards, isEmpty);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 5));
  });

  // Of the skin page. It is here because the page shows the library too.
  testWidgets('the skin page on a computer switches its preview', (
    tester,
  ) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1280, 900);
    addTearDown(tester.view.reset);
    final c = KeyboardController(BridgePlatform.macOs);
    addTearDown(c.dispose);
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.macOs,
        home: FScaffold(
          child: ListenableBuilder(
            listenable: c,
            builder: (_, _) => SkinPage(controller: c),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // A wide window has room for both previews.
    expect(find.byType(SkinCandidates), findsOneWidget);
    expect(find.byType(MobileKeyboardPreview), findsOneWidget);

    // A smaller one switches between them.
    tester.view.physicalSize = const Size(700, 900);
    await tester.pumpAndSettle();
    expect(find.byType(SkinCandidates), findsNWidgets(2));
    expect(find.byType(MobileKeyboardPreview), findsNothing);
    await tester.tap(find.text('移动端键盘').hitTestable());
    await tester.pumpAndSettle();
    expect(find.byType(SkinCandidates), findsNothing);
    expect(find.byType(MobileKeyboardPreview), findsNWidgets(2));
    await tester.tap(find.text('双端预览').hitTestable());
    await tester.pumpAndSettle();
    expect(find.byType(SkinCandidates), findsOneWidget);
    expect(find.byType(MobileKeyboardPreview), findsOneWidget);

    tester.view.physicalSize = const Size(1280, 900);
    await tester.pumpAndSettle();
    await tester.tap(find.text('键盘').hitTestable());
    await tester.pumpAndSettle();
    expect(byKey('mobile-keyboard-library'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test(
    'recommendation sheet never opens for own keyboards or non-user deployments',
    () async {
      final api = _RecommendationCore()..local = deployedLocal;
      api.library.add(
        KeyboardCalls.summary(
          api.library.first,
          id: 'my.custom_board',
          name: '自用键盘',
          builtIn: false,
          current: true,
        ),
      );
      for (var i = 0; i < api.library.length - 1; i++) {
        api.library[i] = KeyboardCalls.summary(
          api.library[i],
          current: false,
        );
      }
      RustLib.initMock(api: api);
      final c = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.ios,
          appVersion: 'test',
          userRoot: '/tmp/keytao-test',
        ),
      );
      addTearDown(() async {
        c.dispose();
        await api.events.close();
        RustLib.dispose();
      });
      c.keyboards = api.library;
      c.currentSchemaId = 'rime_ice';
      expect(await c.selectSchema('keydo'), isTrue);
      expect(
        c.pendingRecommendedKeyboards,
        isEmpty,
        reason: 'own keyboard in use must never trigger recommendation sheet',
      );

      // Even on a built-in keyboard, re-selecting the same scheme (no scheme change) must not prompt.
      api.library.removeLast();
      api.library[0] = KeyboardCalls.summary(api.library[0], current: true);
      c.keyboards = api.library;
      c.currentSchemaId = 'keydo';
      expect(await c.selectSchema('keydo'), isTrue);
      expect(
        c.pendingRecommendedKeyboards,
        isEmpty,
        reason: 'non-change redeploy must not open recommendation sheet',
      );

      // Direct user choice of another scheme on a built-in keyboard DOES prompt.
      c.currentSchemaId = 'rime_ice';
      expect(await c.selectSchema('keydo'), isTrue);
      expect(c.pendingRecommendedKeyboards.map((k) => k.id), ['keytao.keydo30']);
    },
  );

  testWidgets(
    'default fallback shows one short warning line and a reapply button',
    (tester) async {
      final c = KeyboardController();
      c.activeKeyboardStatus = const ActiveKeyboardStatusDto(
        id: 'keytao.qwerty26',
        name: '标准 26 键',
        problem: KeyboardProblemDto(
          code: 'default_fallback',
          message: '当前键盘文件无法读取，已暂时使用默认键盘',
          requestedId: 'my.broken',
          canReapply: true,
          fellBackToDefault: true,
        ),
      );
      await openSections(tester, c, _phone);
      expect(byKey('keyboard-fallback-notice'), findsOneWidget);
      expect(find.text('当前键盘文件无法读取，已暂时使用默认键盘'), findsOneWidget);
      await press(tester, byKey('keyboard-fallback-reapply'));
      expect(c.applied, ['my.broken']);
    },
  );

  testWidgets(
    'iOS without full access does not claim own keyboard is in use and shows hint',
    (tester) async {
      final c = KeyboardController(BridgePlatform.ios);
      c.iosKeyboardEnabled = true;
      c.iosKeyboardFullAccess = false;
      c.keyboards = [
        KeyboardCalls.summary(
          c.keyboards.first,
          id: 'keytao.qwerty26',
          name: '标准 26 键',
          builtIn: true,
          current: false,
        ),
        KeyboardCalls.summary(
          c.keyboards.first,
          id: 'my.ios_own',
          name: '我的 iOS 键盘',
          builtIn: false,
          current: true,
        ),
      ];
      expect(c.iosKeyboardCannotReadSharedData, isTrue);
      expect(
        c.displayedKeyboards.where((k) => k.current).map((k) => k.id).toList(),
        ['keytao.qwerty26'],
      );
      await openSections(tester, c, _phone);
      expect(byKey('ios-keyboard-access-notice'), findsOneWidget);
      expect(find.text('开启「允许完全访问」后，键盘才能使用自定义键盘与主题'), findsOneWidget);
    },
  );

  testWidgets(
    'M8: iOS without full access shows hint for non-default built-in keyboard and previews default in SkinKeyboard',
    (tester) async {
      final c = KeyboardController(BridgePlatform.ios);
      c.iosKeyboardEnabled = true;
      c.iosKeyboardFullAccess = false;
      final defaultPreview = c.keyboards.first.previewLayoutJson;
      final customPreview = defaultPreview.replaceFirst('"label":"q"', '"label":"自"');
      c.keyboards = [
        KeyboardCalls.summary(
          c.keyboards.first,
          id: 'keytao.qwerty26',
          name: '标准 26 键',
          builtIn: true,
          current: false,
        ),
        KeyboardSummaryDto(
          id: 'keytao.keytao26',
          name: '键道6',
          builtIn: true,
          current: true,
          hasMnemonics: false,
          recommendedSchemas: const ['keytao'],
          previewLayoutJson: customPreview,
          variants: const [],
        ),
      ];
      await openSections(tester, c, _phone);
      expect(byKey('ios-keyboard-access-notice'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      final skinValues = SkinValues(c);
      addTearDown(skinValues.dispose);
      await tester.pumpWidget(_testApp(SkinKeyboard(values: skinValues)));
      await tester.pumpAndSettle();
      expect(find.text('自'), findsNothing);
      expect(find.text('q'), findsOneWidget);

      // With full access granted, SkinKeyboard shows the configured keyboard (`自`).
      c.iosKeyboardFullAccess = true;
      await tester.pumpWidget(_testApp(SkinKeyboard(values: skinValues)));
      await tester.pumpAndSettle();
      expect(find.text('自'), findsOneWidget);
    },
  );

  test(
    'Small 2: first setup auto-applies recommended keyboard on built-in, and downloading a scheme via activateSchemePackage still offers recommendation',
    () async {
      final emptyRoot = await Directory.systemTemp.createTemp('keytao-setup-rec-');
      addTearDown(() => emptyRoot.delete(recursive: true));

      final api = _RecommendationCore()
        ..local = deployedLocal
        ..packages = [
          const InstalledPackageDto(
            schemeKey: 'rime_ice',
            version: '1.0',
            hasPackageZip: true,
            active: true,
            inUse: true,
            displayName: '雾凇拼音',
          ),
          const InstalledPackageDto(
            schemeKey: 'keydo',
            version: '1.0',
            hasPackageZip: false,
            active: false,
            inUse: false,
            displayName: '键道',
          ),
        ];
      // Start on built-in qwerty26.
      for (var i = 0; i < api.library.length; i++) {
        api.library[i] = KeyboardCalls.summary(
          api.library[i],
          current: api.library[i].id == 'keytao.qwerty26',
        );
      }
      RustLib.initMock(api: api);
      final c = AppController(
        info: BridgeInfo(
          platform: BridgePlatform.ios,
          appVersion: 'test',
          userRoot: emptyRoot.path,
        ),
      );
      addTearDown(() async {
        c.dispose();
        await api.events.close();
        RustLib.dispose();
      });
      c.keyboards = List.of(api.library);
      c.installedPackages = List.of(api.packages);
      c.currentSchemaId = 'rime_ice';
      c.selectSetupScheme('keydo');

      // 1. First setup installs `keydo` and auto-applies `keytao.keydo30` because user is on built-in and has no keyboard.yaml.
      expect(await c.installSetupScheme(), isTrue);
      expect(api.appliedKeyboards, ['keytao.keydo30']);

      // 2. Activating a not-yet-downloaded scheme (`keydo`) on a built-in keyboard downloads, deploys, and offers the recommendation sheet.
      api.appliedKeyboards.clear();
      api.downloadedPackages.clear();
      for (var i = 0; i < api.library.length; i++) {
        api.library[i] = KeyboardCalls.summary(
          api.library[i],
          current: api.library[i].id == 'keytao.qwerty26',
        );
      }
      api.packages = [
        const InstalledPackageDto(
          schemeKey: 'rime_ice',
          version: '1.0',
          hasPackageZip: true,
          active: true,
          inUse: true,
          displayName: '雾凇拼音',
        ),
        const InstalledPackageDto(
          schemeKey: 'keydo',
          version: '1.0',
          hasPackageZip: false,
          active: false,
          inUse: false,
          displayName: '键道',
        ),
      ];
      c.keyboards = List.of(api.library);
      c.installedPackages = List.of(api.packages);
      c.currentSchemaId = 'rime_ice';
      c.pendingRecommendedKeyboards = [];

      expect(await c.activateSchemePackage('keydo'), isTrue);
      expect(api.downloadedPackages, ['keydo']);
      expect(
        c.pendingRecommendedKeyboards.map((k) => k.id).toList(),
        ['keytao.keydo30'],
      );
    },
  );
}
