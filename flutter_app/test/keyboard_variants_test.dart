import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart' show FScaffold;
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/keyboard_variants.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/core.dart' show AddonStatusDto;
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/components/components.dart' show Pressable;
import 'package:keytao/src/ui/features/input/scheme_library.dart';
import 'package:keytao/src/ui/features/keyboard/keyboard_editor.dart';
import 'package:keytao/src/ui/features/keyboard/keyboard_library_page.dart';
import 'package:keytao/src/ui/features/keyboard/recommended_keyboard_dialog.dart';
import 'package:keytao/src/ui/features/keyboard/recommended_schemes_dialog.dart';
import 'package:keytao/src/ui/features/search/search_index.dart';
import 'package:keytao/src/ui/shell_frame.dart' show mayCloseWindow;
import 'package:keytao/src/ui/theme.dart';

import 'controller_parity_test.dart' show FakeCore, deployedLocal;
import 'keyboard_fixture.dart';

class _VariantController extends KeyboardController {
  _VariantController([super.platform = BridgePlatform.android]) {
    keyboards = _fullBuiltInKeyboards(currentId: 'keytao.keytao26#main');
    isolatedPackages = const [
      IsolatedPackageDto(
        packageKey: 'keytao',
        displayName: '键道6',
        active: true,
        ready: true,
        schemas: [
          SchemaDto(id: 'keytao', name: '键道6'),
          SchemaDto(id: 'keytao-dz', name: '键道6单字'),
          SchemaDto(id: 'keytao-bj', name: '键道6并击'),
          SchemaDto(id: 'keytao-yjl', name: '键道6语句流'),
        ],
      ),
      IsolatedPackageDto(
        packageKey: 'rime_ice',
        displayName: '雾凇拼音',
        active: false,
        ready: true,
        schemas: [
          SchemaDto(id: 'rime_ice', name: '雾凇拼音'),
          SchemaDto(id: 't9', name: '中文九键（雾凇本地名）'),
        ],
      ),
    ];
    schemas = const [
      SchemaDto(id: 'keytao', name: '键道6'),
      SchemaDto(id: 'keytao-dz', name: '键道6单字'),
      SchemaDto(id: 'keytao-bj', name: '键道6并击'),
      SchemaDto(id: 'keytao-yjl', name: '键道6语句流'),
    ];
    currentSchemaId = 'keytao';
  }

  final switchedPackages = <(String packageKey, String schemaId)>[];
  final installedCalls = <String>[];
  Completer<void>? installGate;
  String? nextGetDocumentFailure;

  @override
  Future<KeyboardDocumentDto> getKeyboardDocument(String id) async {
    if (nextGetDocumentFailure case final err?) {
      nextGetDocumentFailure = null;
      throw StateError(err);
    }
    return super.getKeyboardDocument(id);
  }

  @override
  Future<bool> selectPackageSchema(String packageKey, String schemaId) async {
    switchedPackages.add((packageKey, schemaId));
    currentSchemaId = schemaId;
    scheme = packageKey;
    local = LocalSchemaDto(
      installed: true,
      deployed: true,
      installedScheme: packageKey,
      schemas: [schemaId],
    );
    isolatedPackages = [
      for (final pkg in isolatedPackages)
        IsolatedPackageDto(
          packageKey: pkg.packageKey,
          displayName: pkg.displayName,
          active: pkg.packageKey == packageKey,
          ready: pkg.ready,
          schemas: pkg.schemas,
        ),
    ];
    notifyListeners();
    return true;
  }

  @override
  Future<bool> installSchemePackage(String key) async {
    installedCalls.add(key);
    installingSchemeKey = key;
    installProgress = const InstallProgressDto(
      stage: 'download',
      percent: 45,
      message: '下载中',
    );
    notifyListeners();
    if (installGate != null) {
      await installGate!.future;
    }
    installingSchemeKey = null;
    installProgress = null;
    installedPackages = [
      ...installedPackages,
      InstalledPackageDto(
        schemeKey: key,
        active: false,
        hasPackageZip: true,
      ),
    ];
    isolatedPackages = [
      ...isolatedPackages,
      IsolatedPackageDto(
        packageKey: key,
        displayName: schemeDisplayName(key),
        active: false,
        ready: true,
        schemas: switch (key) {
          'jaroomaji' => const [
            SchemaDto(id: 'jaroomaji', name: '日本語ローマ字'),
          ],
          'kagiroi' => const [
            SchemaDto(id: 'kagiroi', name: 'カギロイ'),
            SchemaDto(id: 'kagiroi_flick', name: 'カギロイ~フリック'),
          ],
          _ => const [],
        },
      ),
    ];
    notifyListeners();
    return true;
  }

  @override
  Future<bool> manageRimeAddon(String id, bool install) async {
    installedCalls.add(id);
    if (!install) {
      rimeAddons[id]!.status = const AddonStatusDto(
        installed: false,
        deployed: false,
        version: '',
        englishAvailable: false,
      );
      isolatedPackages = [
        for (final pkg in isolatedPackages)
          if (pkg.packageKey != id) pkg,
      ];
      notifyListeners();
      return true;
    }
    final slot = rimeAddons[id]!;
    operation = slot.operation;
    installingSchemeKey = id;
    slot.progress = InstallProgressDto(
      stage: '$id-download',
      percent: 45,
      message: '正在下载附加方案…',
    );
    installProgress = slot.progress;
    notifyListeners();
    if (installGate != null) {
      await installGate!.future;
    }
    operation = null;
    installingSchemeKey = null;
    slot.progress = null;
    installProgress = null;
    slot.status = const AddonStatusDto(
      installed: true,
      deployed: true,
      version: '2026.08.12',
      englishAvailable: false,
    );
    isolatedPackages = [
      for (final pkg in isolatedPackages)
        if (pkg.packageKey != id) pkg,
      IsolatedPackageDto(
        packageKey: id,
        displayName: slot.title,
        active: false,
        ready: true,
        schemas: switch (id) {
          'jaroomaji' => const [
            SchemaDto(id: 'jaroomaji', name: '日本語ローマ字'),
          ],
          'kagiroi' => const [
            SchemaDto(id: 'kagiroi', name: 'カギロイ'),
            SchemaDto(id: 'kagiroi_flick', name: 'カギロイ~フリック'),
          ],
          'bopomofo' => const [
            SchemaDto(id: 'bopomofo', name: '注音'),
            SchemaDto(id: 'bopomofo_tw', name: '注音·臺灣正體'),
          ],
          _ => const [],
        },
      ),
    ];
    notifyListeners();
    return true;
  }
}

List<KeyboardSummaryDto> _fullBuiltInKeyboards({
  String currentId = 'keytao.qwerty26',
}) {
  final base = sixKeyboards(currentId: currentId);
  return [
    base[0], // keytao.qwerty26
    base[1], // keytao.keytao26 (26 键 / 分号键盘)
    base[2], // keytao.keydo30
    base[3], // keytao.pinyin9
    base[4], // keytao.lssp_3x5 (3×5 / 4×4)
    KeyboardSummaryDto(
      id: 'keytao.bopomofo',
      name: '注音',
      description: '注音',
      builtIn: true,
      current: keyboardBaseId(currentId) == 'keytao.bopomofo',
      hasMnemonics: false,
      recommendedSchemas: const ['bopomofo', 'bopomofo_tw'],
      previewLayoutJson: sampleLayoutJson(id: 'keytao.bopomofo', name: '注音'),
    ),
    KeyboardSummaryDto(
      id: 'keytao.stroke',
      name: '笔画',
      description: '五笔画',
      builtIn: true,
      current: keyboardBaseId(currentId) == 'keytao.stroke',
      hasMnemonics: false,
      recommendedSchemas: const ['stroke'],
      previewLayoutJson: sampleLayoutJson(id: 'keytao.stroke', name: '笔画'),
    ),
    base[5], // keytao.japanese (12 键 / 26 键)
  ];
}

class _VariantRecommendCore extends FakeCore {
  _VariantRecommendCore(this.library);
  List<KeyboardSummaryDto> library;

  @override
  Future<List<KeyboardSummaryDto>> crateApiCoreGetKeyboardLibrary() async =>
      library;

  @override
  Future<KeyboardSummaryDto?> crateApiCoreGetRecommendedKeyboardForSchema({
    required String schemaId,
  }) async {
    // Deliberately return a non-matching keyboard for an undeclared schema
    // to verify Dart uses declared recommendedSchemas only.
    if (schemaId == 'fake_pinyin_undeclared') {
      return library.first;
    }
    final list = resolveRecommendedKeyboards(library, schemaId);
    return list.firstOrNull;
  }

  @override
  Future<void> crateApiCoreSelectSchema({required String schemaId}) async {
    previewSchemaList = SchemaListDto(current: schemaId, schemas: const []);
  }
}

void main() {
  group('recommended scheme items (requirement 2)', () {
    test(
      'resolves installed names, two t9 rows, bundled 五笔画, and clean catalog names',
      () {
        final c = _VariantController();
        addTearDown(c.dispose);

        // 九键拼音: 5 items including two `t9` rows (雾凇 + 薄荷); installed 雾凇 uses live name.
        final t9 = resolveRecommendedSchemeItems(
          c,
          const ['keytao_pinyin_t9', 't9', 'rime_frost_t9', 'wanxiang_t9'],
          targetKeyboardCurrent: false,
        );
        expect(t9, hasLength(5));
        expect(
          t9.map((e) => (e.packageKey, e.packageName, e.schemaId, e.itemName)),
          [
            ('local-bundled-keytao-pinyin-t9', '内置', 'keytao_pinyin_t9', '九键拼音'),
            ('rime_ice', '雾凇拼音', 't9', '中文九键（雾凇本地名）'),
            ('rime_mint', '薄荷拼音', 't9', '中文九键'),
            ('rime_frost', '白霜拼音', 'rime_frost_t9', '中文九键'),
            ('wanxiang', '万象拼音', 'wanxiang_t9', '万象九键'),
          ],
        );
        expect(t9[1].installed, isTrue);
        expect(t9[2].installed, isFalse);
        expect(
          formatRecommendedSummary(t9),
          '推荐用于：九键拼音、中文九键（雾凇本地名） 等 5 项',
        );

        // Uninstalled 雾凇 falls back to constant table name 中文九键.
        c.isolatedPackages = const [];
        final t9Catalog = resolveRecommendedSchemeItems(
          c,
          const ['keytao_pinyin_t9', 't9', 'rime_frost_t9', 'wanxiang_t9'],
          targetKeyboardCurrent: false,
        );
        expect(t9Catalog[1].itemName, '中文九键');
        expect(t9Catalog[2].itemName, '中文九键');
        expect(
          formatRecommendedSummary(t9Catalog),
          '推荐用于：九键拼音、中文九键 等 5 项',
        );

        // Bundled 五筆畫 is always displayed as 五笔画.
        c.isolatedPackages = const [
          IsolatedPackageDto(
            packageKey: 'local-bundled-stroke',
            displayName: '五笔画',
            active: false,
            ready: true,
            schemas: [SchemaDto(id: 'stroke', name: '五筆畫')],
          ),
        ];
        final stroke = resolveRecommendedSchemeItems(
          c,
          const ['stroke'],
          targetKeyboardCurrent: false,
        );
        expect(stroke.single.packageName, '内置');
        expect(stroke.single.itemName, '五笔画');

        // Comments and quotes from YAML are absent in catalog names.
        for (final entry in recommendedSchemeCatalog) {
          expect(entry.itemName, isNot(contains('#')), reason: entry.schemaId);
          expect(
            entry.itemName.startsWith('"') && entry.itemName.endsWith('"'),
            isFalse,
            reason: entry.schemaId,
          );
        }
        final keydo = resolveRecommendedSchemeItems(
          c,
          const ['keydo'],
          targetKeyboardCurrent: false,
        );
        expect(keydo.single.itemName, '键道·我流');
      },
    );

    testWidgets(
      'dialog switches variant, installs with progress, then switches item + variant',
      (tester) async {
        final c = _VariantController(BridgePlatform.macOs);
        c.isolatedPackages = [
          ...c.isolatedPackages,
          const IsolatedPackageDto(
            packageKey: 'kagiroi',
            displayName: 'カギロイ',
            active: false,
            ready: true,
            schemas: [
              SchemaDto(id: 'kagiroi_flick', name: 'カギロイ~フリック'),
              SchemaDto(id: 'kagiroi', name: 'カギロイ'),
            ],
          ),
        ];
        await openSections(tester, c, const Size(1200, 900));
        await press(tester, byKey('keyboard-library-more-button'));

        // Japanese card starts on 12 键: shows カギロイ~フリック.
        expect(find.text('推荐用于：カギロイ~フリック'), findsOneWidget);
        await press(tester, byKey('keyboard-recommended-keytao.japanese'));
        expect(find.text('日语 · 推荐方案'), findsOneWidget);
        expect(
          byKey('recommended-switch-kagiroi-kagiroi_flick'),
          findsOneWidget,
        );

        // Switch variant segment inside the dialog to 26 键.
        await press(
          tester,
          segment(
            'recommended-schemes-variants-keytao.japanese',
            'keytao.japanese#romaji',
          ),
        );
        expect(byKey('recommended-switch-kagiroi-kagiroi'), findsOneWidget);
        expect(
          byKey('recommended-install-jaroomaji-jaroomaji'),
          findsOneWidget,
        );

        // Tap 安装 on 日本語ローマ字: shows progress + cancel, installs via addon,
        // and automatically applies keytao.japanese#romaji and switches to jaroomaji.
        final gate = Completer<void>();
        c.installGate = gate;
        await tester.tap(byKey('recommended-install-jaroomaji-jaroomaji'));
        await tester.pump();
        expect(find.text('下载中'), findsOneWidget);
        expect(find.text('45%'), findsOneWidget);
        expect(find.text('取消'), findsOneWidget);
        gate.complete();
        c.installGate = null;
        await tester.pumpAndSettle();

        expect(c.installedCalls, ['jaroomaji']);
        expect(c.applied, ['keytao.japanese#romaji']);
        expect(c.switchedPackages, [('jaroomaji', 'jaroomaji')]);
        expect(
          find.descendant(
            of: byKey('recommended-item-jaroomaji-jaroomaji'),
            matching: find.text('使用中'),
          ),
          findsOneWidget,
        );
        await tester.pump(const Duration(seconds: 5));
      },
    );

    testWidgets(
      'dialog 安装 on multi-schema kagiroi switches to exact chosen schema item',
      (tester) async {
        final c = _VariantController(BridgePlatform.macOs);
        await openSections(tester, c, const Size(1200, 900));
        await press(tester, byKey('keyboard-library-more-button'));

        // Open 日语 · 推荐方案 on default 12 键 tab: row is カギロイ~フリック.
        await press(tester, byKey('keyboard-recommended-keytao.japanese'));
        expect(
          byKey('recommended-install-kagiroi-kagiroi_flick'),
          findsOneWidget,
        );

        await tester.tap(byKey('recommended-install-kagiroi-kagiroi_flick'));
        await tester.pumpAndSettle();

        expect(c.installedCalls, ['kagiroi']);
        expect(c.applied, ['keytao.japanese#main']);
        expect(c.switchedPackages, [('kagiroi', 'kagiroi_flick')]);
        expect(
          find.descendant(
            of: byKey('recommended-item-kagiroi-kagiroi_flick'),
            matching: find.text('使用中'),
          ),
          findsOneWidget,
        );
        await tester.pump(const Duration(seconds: 5));
      },
    );
  });

  group('recommendations after scheme switch (requirement 3)', () {
    test('declaration only, variant naming, asked vs not asked', () async {
      final api = _VariantRecommendCore(
        _fullBuiltInKeyboards(currentId: 'keytao.japanese#romaji'),
      )..local = deployedLocal;
      RustLib.initMock(api: api);
      final c = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.ios,
          appVersion: 'test',
          userRoot: '/isolated/variant-recs',
        ),
      );
      addTearDown(() async {
        c.dispose();
        await api.events.close();
        RustLib.dispose();
      });

      // Active variant is 日语 · 26 键 (#romaji). Switching to kagiroi does NOT ask.
      expect(await c.selectSchema('kagiroi'), isTrue);
      expect(c.recommendedKeyboards.map((k) => (k.id, k.name)), [
        ('keytao.japanese#romaji', '日语 · 26 键'),
      ]);
      expect(c.pendingRecommendedKeyboards, isEmpty);

      // Switching to kagiroi_flick DOES ask for 日语 · 12 键 (#main) even though
      // another variant of 日语 is active.
      expect(await c.selectSchema('kagiroi_flick'), isTrue);
      expect(c.pendingRecommendedKeyboards.map((k) => (k.id, k.name)), [
        ('keytao.japanese#main', '日语 · 12 键'),
      ]);

      // Switching to keytao asks for both variants of 键道6 with formatted names.
      expect(await c.selectSchema('keytao'), isTrue);
      expect(c.pendingRecommendedKeyboards.map((k) => (k.id, k.name)), [
        ('keytao.keytao26#main', '键道6 · 26 键'),
        ('keytao.keytao26#semicolon', '键道6 · 分号键盘'),
      ]);

      // Undeclared schema is NEVER recommended even if it contains "pinyin".
      expect(await c.selectSchema('fake_pinyin_undeclared'), isTrue);
      expect(c.recommendedKeyboards, isEmpty);
      expect(c.pendingRecommendedKeyboards, isEmpty);
    });
  });

  group('variant switching, order, and editor (requirements 1 & 4)', () {
    testWidgets(
      'preserves store order, switches active immediately, previews inactive, edits variant, copy keeps variants',
      (tester) async {
        final c = _VariantController(BridgePlatform.macOs);
        await openSections(tester, c, const Size(1200, 900));
        await press(tester, byKey('keyboard-library-more-button'));

        // Verify store order matches the 8 built-in keyboards.
        final cardTops = [
          for (final k in c.keyboards)
            (k.id, tester.getTopLeft(byKey('keyboard-library-card-${k.id}'))),
        ];
        // Row-major order (dy first, then dx).
        final visualOrder = [...cardTops]
          ..sort((a, b) {
            final dy = (a.$2.dy - b.$2.dy).abs() > 1
                ? a.$2.dy.compareTo(b.$2.dy)
                : 0;
            return dy != 0 ? dy : a.$2.dx.compareTo(b.$2.dx);
          });
        expect(visualOrder.map((e) => e.$1), [
          'keytao.qwerty26',
          'keytao.keytao26',
          'keytao.keydo30',
          'keytao.pinyin9',
          'keytao.lssp_3x5',
          'keytao.bopomofo',
          'keytao.stroke',
          'keytao.japanese',
        ]);

        // Active keyboard (键道6): tapping the 2-variant pill switches immediately.
        expect(byKey('keyboard-variants-keytao.keytao26'), findsNothing);
        await press(tester, byKey('keyboard-variant-pill-keytao.keytao26'));
        expect(c.applied, ['keytao.keytao26#semicolon']);

        // Inactive keyboard (日语): tapping the 2-variant pill changes recommendation without applying.
        expect(find.text('推荐用于：カギロイ~フリック'), findsOneWidget);
        await press(tester, byKey('keyboard-variant-pill-keytao.japanese'));
        expect(c.applied, ['keytao.keytao26#semicolon']);
        expect(find.text('推荐用于：カギロイ、日本語ローマ字'), findsOneWidget);

        // Editing 日语 opens the shown variant (26 键); title is only keyboard name.
        await press(tester, byKey('keyboard-edit-keytao.japanese'));
        expect(byKey('keyboard-detail-page'), findsOneWidget);
        expect(find.text('日语'), findsWidgets);
        expect(find.text('日语 · 26 键'), findsNothing);
        expect(
          segment('keyboard-editor-variants-keytao.japanese', 'keytao.japanese#romaji'),
          findsOneWidget,
        );
        await press(tester, button('返回'));

        // After returning from editor, 日语 still previews 26 键; pressing 使用 applies keytao.japanese#romaji.
        expect(
          find.descendant(
            of: byKey('keyboard-variant-pill-keytao.japanese'),
            matching: find.text('26 键'),
          ),
          findsOneWidget,
        );
        await press(tester, byKey('keyboard-use-keytao.japanese'));
        expect(c.applied.last, 'keytao.japanese#romaji');

        // Duplicating a keyboard with variants keeps all variants.
        await press(tester, byKey('keyboard-more-keytao.keytao26'));
        await pressText(tester, '复制副本');
        final copy = c.keyboards.last;
        expect(copy.builtIn, isFalse);
        expect(copy.variants.map((v) => v.name), ['26 键', '分号键盘']);
        await tester.pump(const Duration(seconds: 5));
      },
    );
  });

  group('scheme library Japanese tag & language add-ons (requirement 5)', () {
    testWidgets(
      'shows 日语 last, real CDN sizes, order (in use > downloaded > groups), and search entries',
      (tester) async {
        final c = _VariantController(BridgePlatform.macOs);
        for (final slot in c.rimeAddons.values) {
          slot.status = const AddonStatusDto(
            installed: false,
            deployed: false,
            version: '',
            englishAvailable: false,
          );
        }
        c.rimeAddons['rime_ice']!.status = const AddonStatusDto(
          installed: true,
          deployed: true,
          version: '2026.06.30',
          englishAvailable: false,
        );
        c.schemeDownloadSizes = {
          'kagiroi': BigInt.from(52 * 1000 * 1000),
          'jaroomaji': BigInt.from(27 * 1000 * 1000),
          'bopomofo': BigInt.from(700 * 1000),
        };
        addTearDown(c.dispose);
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1200, 1600);
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          KeyTaoTheme(
            platform: BridgePlatform.macOs,
            home: FScaffold(
              child: SingleChildScrollView(
                child: ListenableBuilder(
                  listenable: c,
                  builder: (_, _) => SchemeLibrarySections(controller: c),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Stand-in entries were removed from recommendedSchemes and wired as rimeAddons.
        expect(recommendedSchemes.containsKey('kagiroi'), isFalse);
        expect(recommendedSchemes.containsKey('jaroomaji'), isFalse);
        expect(recommendedSchemes.containsKey('bopomofo'), isFalse);
        expect(c.rimeAddons.keys, containsAll(['bopomofo', 'kagiroi', 'jaroomaji']));

        expect(SchemeLibraryTag.values.last, SchemeLibraryTag.japanese);
        expect(
          SchemeLibraryTag.recommended,
          contains(SchemeLibraryTag.japanese),
        );
        expect(find.text('日语'), findsOneWidget);
        expect(find.byKey(const ValueKey('shelf-scheme-kagiroi')), findsOneWidget);
        expect(
          find.byKey(const ValueKey('shelf-scheme-jaroomaji')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('shelf-scheme-bopomofo')),
          findsOneWidget,
        );
        expect(find.text('カギロイ'), findsOneWidget);
        expect(find.text('整句转换 · 52.0 MB'), findsOneWidget);
        expect(find.text('日本語ローマ字'), findsOneWidget);
        expect(find.text('按词转换 · 27.0 MB'), findsOneWidget);
        expect(find.text('注音'), findsOneWidget);
        expect(find.text('地球拼音词库 · 700 KB'), findsOneWidget);

        // Without CDN sizes loaded, keep the words with no hardcoded numbers.
        c.schemeDownloadSizes = {};
        c.notifyListeners();
        await tester.pumpAndSettle();
        expect(find.text('整句转换'), findsOneWidget);
        expect(find.text('按词转换'), findsOneWidget);
        expect(find.text('地球拼音词库'), findsOneWidget);
        expect(find.textContaining('67 MB'), findsNothing);
        expect(find.textContaining('21 MB'), findsNothing);
        expect(find.textContaining('0.6 MB'), findsNothing);

        // Never-downloaded Japanese cards must stand AFTER other groups (e.g. 注音 / 白霜拼音).
        final frostTop = tester
            .getTopLeft(find.byKey(const ValueKey('shelf-scheme-rime_frost')))
            .dy;
        final bopomofoTop = tester
            .getTopLeft(find.byKey(const ValueKey('shelf-scheme-bopomofo')))
            .dy;
        final kagiroiTop = tester
            .getTopLeft(find.byKey(const ValueKey('shelf-scheme-kagiroi')))
            .dy;
        final jaroomajiTop = tester
            .getTopLeft(find.byKey(const ValueKey('shelf-scheme-jaroomaji')))
            .dy;
        expect(kagiroiTop, greaterThanOrEqualTo(frostTop));
        expect(kagiroiTop, greaterThanOrEqualTo(bopomofoTop));
        expect(jaroomajiTop, greaterThanOrEqualTo(bopomofoTop));

        // Search index includes all three packages.
        final entries = buildSearchIndex(c);
        final ids = {for (final entry in entries) entry.id};
        expect(ids, containsAll(['scheme:kagiroi', 'scheme:jaroomaji', 'scheme:bopomofo']));
      },
    );
  });

  group('large text 1.5 and narrow window', () {
    for (final width in const [320.0, 390.0]) {
      testWidgets('nothing cut at width ${width.toInt()} with text scale 1.5', (
        tester,
      ) async {
        tester.platformDispatcher.textScaleFactorTestValue = 1.5;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

        final c = _VariantController(BridgePlatform.ios);
        await openSections(tester, c, Size(width, 844));
        await press(tester, byKey('keyboard-library-more-button'));
        expect(tester.takeException(), isNull);

        // Open recommended list for 九键拼音, 标准 26 键 (long), and 日语.
        for (final id in const [
          'keytao.pinyin9',
          'keytao.qwerty26',
          'keytao.japanese',
        ]) {
          final target = c.keyboards.firstWhere((k) => k.id == id);
          final ctx = tester.element(find.byType(KeyboardLibraryPage));
          unawaited(showRecommendedSchemesDialog(ctx, c, target));
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull, reason: 'list $id at $width');
          await tester.binding.handlePopRoute();
          await tester.pumpAndSettle();
        }

        // Open recommended keyboard dialog after scheme switch.
        final ctx = tester.element(find.byType(KeyboardLibraryPage));
        unawaited(
          showRecommendedKeyboardDialog(
            ctx,
            c,
            resolveRecommendedKeyboards(c.keyboards, 'keytao'),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();

        // Open editor on variant: title is keyboard name, variant strip shows 分号键盘.
        unawaited(
          openKeyboardEditor(ctx, c, id: 'keytao.keytao26#semicolon'),
        );
        await tester.pumpAndSettle();
        expect(find.text('键道6'), findsWidgets);
        expect(find.text('键道6 · 分号键盘'), findsNothing);
        expect(
          byKey('keyboard-editor-variants-keytao.keytao26'),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      });
    }
  });

  group('variant pill on cards & variant editing in editor', () {
    testWidgets(
      'pill handles 2 and 3+ variants, active vs inactive, touch target >=40, ellipsis clearance, and no grid switch below',
      (tester) async {
        final c = _VariantController(BridgePlatform.macOs);
        // Make 日语 have 3 variants including a long variant name.
        final jp = c.keyboards.last;
        const longName = '超长变体名称测试一二三四五六七八';
        c.keyboards = [
          for (final k in c.keyboards)
            if (k.id == 'keytao.japanese')
              KeyboardCalls.summary(
                jp,
                variants: [
                  ...jp.variants,
                  KeyboardVariantSummaryDto(
                    id: 'keytao.japanese#v3',
                    name: longName,
                    current: false,
                    hasMnemonics: false,
                    recommendedSchemas: const ['jaroomaji'],
                    previewLayoutJson: jp.variants.last.previewLayoutJson,
                  ),
                ],
              )
            else
              k,
        ];

        await openSections(tester, c, const Size(1200, 900));

        // Separate switch below the grid is gone.
        expect(byKey('keyboard-section-variants-keytao.keytao26'), findsNothing);

        // Active 2-variant card (键道6): tapping pill applies semicolon immediately.
        final activePill = byKey('keyboard-variant-pill-keytao.keytao26');
        final activePillRect = tester.getRect(activePill);
        expect(activePillRect.height, greaterThanOrEqualTo(40));
        expect(activePillRect.width, greaterThanOrEqualTo(40));
        await press(tester, activePill);
        expect(c.applied, ['keytao.keytao26#semicolon']);
        expect(
          find.descendant(of: activePill, matching: find.text('分号键盘')),
          findsOneWidget,
        );

        // Inactive 3-variant card (日语): tapping pill opens menu with tick, picks longName without applying.
        final jpPill = byKey('keyboard-variant-pill-keytao.japanese');
        await press(tester, jpPill);
        expect(entry('12 键'), findsOneWidget);
        expect(entry('26 键'), findsOneWidget);
        expect(entry(longName), findsOneWidget);
        await press(tester, entry(longName));
        expect(c.applied, ['keytao.keytao26#semicolon']);
        expect(
          find.descendant(of: jpPill, matching: find.text(longName)),
          findsOneWidget,
        );

        // Long variant pill stays clear of the right-side pencil / tick column.
        final jpCardRect = tester.getRect(byKey('keyboard-card-keytao.japanese'));
        final jpPillRect = tester.getRect(jpPill);
        expect(jpPillRect.right, lessThanOrEqualTo(jpCardRect.right - 35));

        // Tapping the pencil opens the shown variant (keytao.japanese#v3).
        await press(tester, button('日语，详情与编辑'));
        expect(byKey('keyboard-detail-page'), findsOneWidget);
        expect(
          tester
              .widget<Pressable>(
                find.descendant(
                  of: segment('keyboard-editor-variants-keytao.japanese', 'keytao.japanese#v3'),
                  matching: find.byType(Pressable),
                ),
              )
              .checked,
          isTrue,
        );
        await press(tester, button('返回'));

        // Tapping the inactive card applies the previewed variant (keytao.japanese#v3).
        await press(
          tester,
          find
              .descendant(
                of: byKey('keyboard-card-keytao.japanese'),
                matching: find.text('日语'),
              )
              .last,
        );
        expect(c.applied.last, 'keytao.japanese#v3');
        await tester.pump(const Duration(seconds: 5));
      },
    );

    testWidgets(
      'editor supports add (with and without variants), rename, delete, menu rules, and scrollable strip',
      (tester) async {
        final c = _VariantController(BridgePlatform.macOs);
        await openSections(tester, c, const Size(1200, 900));

        // 1. Keyboard WITHOUT variants (标准 26 键): no strip; menu has only 添加变体.
        await press(tester, button('标准 26 键，详情与编辑'));
        expect(byKey('keyboard-variant-add-button'), findsNothing);
        await press(tester, byKey('keyboard-more'));
        expect(entry('添加变体'), findsOneWidget);
        expect(entry('重命名变体'), findsNothing);
        expect(entry('删除变体'), findsNothing);

        // Dialog for keyboard without variants asks for 名称 and 现有布局的名称.
        await press(tester, entry('添加变体'));
        expect(byKey('variant-name-input'), findsOneWidget);
        expect(byKey('variant-main-name-input'), findsOneWidget);
        expect(byKey('variant-source-select'), findsNothing);
        await tester.enterText(byKey('variant-name-input'), '单手');
        await tester.enterText(byKey('variant-main-name-input'), '标准');
        await pressText(tester, '添加');

        // Built-in forked, new variant v2 is open (apply=false), variant strip appears.
        expect(c.addedVariants.single.name, '单手');
        expect(c.addedVariants.single.mainVariantName, '标准');
        expect(c.addedVariants.single.apply, isFalse);
        expect(byKey('keyboard-variant-add-button'), findsOneWidget);
        expect(find.text('标准 26 键（自定义）'), findsWidgets);

        // 2. Add another variant via `+` button: dialog shows 从哪个变体开始 with shown one first.
        await press(tester, byKey('keyboard-variant-add-button'));
        expect(byKey('variant-source-select'), findsOneWidget);
        expect(byKey('variant-main-name-input'), findsNothing);
        expect(find.text('单手'), findsWidgets);
        await tester.enterText(byKey('variant-name-input'), '紧凑');
        await pressText(tester, '添加');
        expect(c.addedVariants.last.sourceId, 'my.qwerty26#v2');
        expect(c.addedVariants.last.name, '紧凑');

        // 3. Rename current variant (紧凑 -> 超紧凑).
        await press(tester, byKey('keyboard-more'));
        expect(entry('重命名变体'), findsOneWidget);
        expect(entry('删除变体'), findsOneWidget);
        await press(tester, entry('重命名变体'));
        await tester.enterText(find.byType(EditableText).last, '超紧凑');
        await pressText(tester, '确定');
        expect(c.renamedVariants.single, ('my.qwerty26#v3', '超紧凑'));

        // 4. Switch to main: 删除变体 is disabled in menu.
        await press(
          tester,
          segment('keyboard-editor-variants-my.qwerty26', 'my.qwerty26#main'),
        );
        await press(tester, byKey('keyboard-more'));
        expect(
          tester.widget<Pressable>(entry('删除变体')).onPress,
          isNull,
        );
        await tester.tapAt(const Offset(10, 10));
        await tester.pumpAndSettle();

        // 5. Switch to v3 and delete it -> asks confirmation first, then returns to main.
        await press(
          tester,
          segment('keyboard-editor-variants-my.qwerty26', 'my.qwerty26#v3'),
        );
        await press(tester, byKey('keyboard-more'));
        await press(tester, entry('删除变体'));
        expect(find.text('删除变体「超紧凑」？'), findsOneWidget);
        await pressText(tester, '删除');
        expect(c.deletedVariants, ['my.qwerty26#v3']);

        // 6. Delete last remaining non-main variant (v2) -> strip disappears.
        await press(
          tester,
          segment('keyboard-editor-variants-my.qwerty26', 'my.qwerty26#v2'),
        );
        await press(tester, byKey('keyboard-more'));
        await press(tester, entry('删除变体'));
        await pressText(tester, '删除');
        expect(byKey('keyboard-variant-add-button'), findsNothing);
        await tester.pump(const Duration(seconds: 5));
      },
    );

    testWidgets(
      'editor variant strip scrolls horizontally on narrow phone when many variants do not fit',
      (tester) async {
        final c = _VariantController(BridgePlatform.ios);
        final base = c.keyboards[1]; // keytao.keytao26
        c.keyboards = [
          for (final k in c.keyboards)
            if (k.id == 'keytao.keytao26')
              KeyboardCalls.summary(
                k,
                variants: [
                  ...k.variants,
                  for (var i = 2; i <= 6; i++)
                    KeyboardVariantSummaryDto(
                      id: 'keytao.keytao26#v$i',
                      name: '自定义变体$i',
                      current: false,
                      hasMnemonics: true,
                      recommendedSchemas: const ['keytao'],
                      previewLayoutJson: k.variants.first.previewLayoutJson,
                    ),
                ],
              )
            else
              k,
        ];
        await openSections(tester, c, const Size(390, 844));
        await press(tester, button('${base.name}，详情与编辑'));
        expect(tester.takeException(), isNull);

        final lastSeg = segment(
          'keyboard-editor-variants-keytao.keytao26',
          'keytao.keytao26#v6',
        );
        expect(lastSeg, findsOneWidget);
        await tester.ensureVisible(lastSeg);
        await tester.pumpAndSettle();
        await tester.tap(lastSeg);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(
          tester
              .widget<Pressable>(
                find.descendant(of: lastSeg, matching: find.byType(Pressable)),
              )
              .checked,
          isTrue,
        );
      },
    );

    testWidgets(
      'unsaved changes ask save / discard / cancel before switch, add, rename, and delete',
      (tester) async {
        final c = _VariantController(BridgePlatform.macOs);
        await openSections(tester, c, const Size(1200, 900));

        // Open 键道6 (active on #main) and make an unsaved edit.
        await press(tester, button('键道6，详情与编辑'));
        await press(tester, byKey('keyboard-editable-key-0-0'));
        await tester.enterText(byKey('key-label-input'), 'Z');
        await tester.pumpAndSettle();
        expect(find.text('未保存'), findsOneWidget);

        // Switching variant asks and Cancel keeps dirty state on #main.
        await press(
          tester,
          segment('keyboard-editor-variants-keytao.keytao26', 'keytao.keytao26#semicolon'),
        );
        expect(find.text('保存修改？'), findsOneWidget);
        await pressText(tester, '取消');
        expect(find.text('未保存'), findsOneWidget);

        // Adding variant asks and Cancel keeps dirty state.
        await press(tester, byKey('keyboard-variant-add-button'));
        expect(find.text('保存修改？'), findsOneWidget);
        await pressText(tester, '取消');
        expect(c.addedVariants, isEmpty);

        // Renaming variant asks and Cancel keeps dirty state.
        await press(tester, byKey('keyboard-more'));
        await press(tester, entry('重命名变体'));
        expect(find.text('保存修改？'), findsOneWidget);
        await pressText(tester, '取消');
        expect(c.renamedVariants, isEmpty);

        // Switching variant and choosing 保存 forks & saves first, then switches inside the fork!
        await press(
          tester,
          segment('keyboard-editor-variants-keytao.keytao26', 'keytao.keytao26#semicolon'),
        );
        expect(find.text('保存修改？'), findsOneWidget);
        await pressText(tester, '保存');
        expect(c.saved, hasLength(1));
        expect(find.text('键道6（自定义）'), findsWidgets);
        expect(find.text('未保存'), findsNothing);

        // Make an unsaved edit on semicolon, then Delete variant -> asks -> Discard -> confirms delete.
        await press(tester, byKey('keyboard-editable-key-0-0'));
        await tester.enterText(byKey('key-label-input'), 'Y');
        await tester.pumpAndSettle();
        expect(find.text('未保存'), findsOneWidget);
        await press(tester, byKey('keyboard-more'));
        await press(tester, entry('删除变体'));
        expect(find.text('保存修改？'), findsOneWidget);
        await pressText(tester, '放弃修改');
        expect(find.text('删除变体「分号键盘」？'), findsOneWidget);
        await pressText(tester, '删除');
        expect(c.deletedVariants, ['my.keytao26#semicolon']);
        await tester.pump(const Duration(seconds: 5));
      },
    );
  });

  group('review finding regressions', () {
    testWidgets(
      'M1: inactive keyboard card honors last-used variant from previewLayoutJson and does not overwrite with #main',
      (tester) async {
        final c = _VariantController(BridgePlatform.macOs);
        // Activate keytao.qwerty26 while keytao.keytao26 remembers semicolon in previewLayoutJson.
        final baseList = _fullBuiltInKeyboards(currentId: 'keytao.qwerty26');
        final kt = baseList[1];
        final semiJson = jsonEncode({
          ...jsonDecode(kt.variants[1].previewLayoutJson) as Map<String, dynamic>,
          'variantId': 'semicolon',
        });
        final mainJson = jsonEncode({
          ...jsonDecode(kt.variants[0].previewLayoutJson) as Map<String, dynamic>,
          'variantId': 'main',
        });
        c.keyboards = [
          for (final k in baseList)
            if (k.id == 'keytao.keytao26')
              KeyboardCalls.summary(
                k,
                layoutJson: semiJson,
                variants: [
                  KeyboardVariantSummaryDto(
                    id: 'keytao.keytao26#main',
                    name: '26 键',
                    current: false,
                    hasMnemonics: true,
                    recommendedSchemas: k.variants[0].recommendedSchemas,
                    previewLayoutJson: mainJson,
                  ),
                  KeyboardVariantSummaryDto(
                    id: 'keytao.keytao26#semicolon',
                    name: '分号键盘',
                    current: false,
                    hasMnemonics: true,
                    recommendedSchemas: k.variants[1].recommendedSchemas,
                    previewLayoutJson: semiJson,
                  ),
                ],
              )
            else
              k,
        ];

        await openSections(tester, c, const Size(1200, 900));

        final pill = byKey('keyboard-variant-pill-keytao.keytao26');
        expect(
          find.descendant(of: pill, matching: find.text('分号键盘')),
          findsOneWidget,
        );

        // Pencil opens the remembered #semicolon variant.
        await press(tester, button('键道6，详情与编辑'));
        expect(
          tester
              .widget<Pressable>(
                find.descendant(
                  of: segment(
                    'keyboard-editor-variants-keytao.keytao26',
                    'keytao.keytao26#semicolon',
                  ),
                  matching: find.byType(Pressable),
                ),
              )
              .checked,
          isTrue,
        );
        await press(tester, button('返回'));

        // Library page also shows 分号键盘 and 使用 applies #semicolon.
        await press(tester, byKey('keyboard-library-more-button'));
        expect(
          find.descendant(
            of: byKey('keyboard-variant-pill-keytao.keytao26'),
            matching: find.text('分号键盘'),
          ),
          findsOneWidget,
        );
        await press(tester, button('返回'));

        // Tapping the inactive 键道6 card applies #semicolon, not #main.
        await press(
          tester,
          find
              .descendant(
                of: byKey('keyboard-card-keytao.keytao26'),
                matching: find.text('键道6'),
              )
              .last,
        );
        expect(c.applied, ['keytao.keytao26#semicolon']);
        await tester.pump(const Duration(seconds: 5));
      },
    );

    testWidgets(
      'M4: one guard prevents out-of-order variant switches, blocks edits during actions, and leaving waits',
      (tester) async {
        final c = _VariantController(BridgePlatform.macOs);
        c.keyboards = [
          for (final k in c.keyboards)
            if (k.id == 'keytao.keytao26')
              KeyboardCalls.summary(
                k,
                variants: [
                  ...k.variants,
                  KeyboardVariantSummaryDto(
                    id: 'keytao.keytao26#v3',
                    name: '紧凑',
                    current: false,
                    hasMnemonics: true,
                    recommendedSchemas: const ['keytao'],
                    previewLayoutJson: k.variants.first.previewLayoutJson,
                  ),
                ],
              )
            else
              k,
        ];
        await openSections(tester, c, const Size(1200, 900));
        await press(tester, button('键道6，详情与编辑'));

        // 1. Two quick taps on the variant strip: second tap is ignored while first switch runs.
        final switchGate = Completer<void>();
        c.gate = switchGate.future;
        final segSemi = segment(
          'keyboard-editor-variants-keytao.keytao26',
          'keytao.keytao26#semicolon',
        );
        final segV3 = segment(
          'keyboard-editor-variants-keytao.keytao26',
          'keytao.keytao26#v3',
        );
        // Trigger both taps within the same frame before rebuild.
        tester.widget<Pressable>(
          find.descendant(of: segSemi, matching: find.byType(Pressable)),
        ).onPress!();
        tester.widget<Pressable>(
          find.descendant(of: segV3, matching: find.byType(Pressable)),
        ).onPress?.call();
        await tester.pump();
        // While switching, variant strip is disabled.
        expect(
          tester
              .widget<Pressable>(
                find.descendant(of: segV3, matching: find.byType(Pressable)),
              )
              .onPress,
          isNull,
        );
        switchGate.complete();
        c.gate = null;
        await tester.pumpAndSettle();
        expect(
          tester
              .widget<Pressable>(
                find.descendant(of: segSemi, matching: find.byType(Pressable)),
              )
              .checked,
          isTrue,
        );

        // 2. While addKeyboardVariant runs, nothing can be edited and leaving waits.
        await press(tester, byKey('keyboard-variant-add-button'));
        await tester.enterText(byKey('variant-name-input'), '新变体');
        final addGate = Completer<void>();
        c.gate = addGate.future;
        await tester.tap(find.text('添加'));
        await tester.pump();
        await tester.pump();

        // 原始 JSON must be disabled while the action is running.
        await tester.tap(byKey('keyboard-more'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(tester.widget<Pressable>(entry('原始 JSON')).onPress, isNull);
        await tester.tapAt(const Offset(10, 10));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        // Attempting to edit key label while action runs must not mark dirty.
        await tester.enterText(byKey('key-label-input'), 'LOST');
        await tester.pump();
        expect(find.text('未保存'), findsNothing);

        // Leaving (mayCloseWindow) must WAIT until the running action finishes.
        var closed = false;
        final closeFuture = mayCloseWindow(c).then((value) {
          closed = true;
          return value;
        });
        await tester.pump();
        expect(closed, isFalse, reason: 'leaving must wait while action runs');

        addGate.complete();
        c.gate = null;
        await tester.pumpAndSettle();
        expect(await closeFuture, isTrue);
        expect(closed, isTrue);
        await tester.pump(const Duration(seconds: 5));
      },
    );

    testWidgets(
      'S1: renaming a built-in variant with an unchanged name does not fork or call backend',
      (tester) async {
        final c = _VariantController(BridgePlatform.macOs);
        await openSections(tester, c, const Size(1200, 900));
        await press(tester, button('键道6，详情与编辑'));

        await press(tester, byKey('keyboard-more'));
        await press(tester, entry('重命名变体'));
        await pressText(tester, '确定');

        expect(c.renamedVariants, isEmpty);
        expect(find.text('键道6（自定义）'), findsNothing);
        expect(c.keyboards.any((k) => !k.builtIn), isFalse);
      },
    );

    testWidgets(
      'S2: variant pill focus ring matches inner visual pill, 40x40 touch pad works without card tap, and library card does not clip pill',
      (tester) async {
        final c = _VariantController(BridgePlatform.macOs);
        await openSections(tester, c, const Size(1200, 900));

        final pillFinder = byKey('keyboard-variant-pill-keytao.japanese');
        final outerRect = tester.getRect(pillFinder);
        expect(outerRect.width, greaterThanOrEqualTo(40));
        expect(outerRect.height, greaterThanOrEqualTo(40));

        final pressableRect = tester.getRect(
          find.descendant(of: pillFinder, matching: find.byType(Pressable)),
        );
        final visualRect = tester.getRect(
          find.descendant(
            of: pillFinder,
            matching: find.byType(AnimatedContainer),
          ),
        );
        expect(pressableRect, visualRect);

        // Tapping the outer 40x40 padding area on an inactive 2-variant pill switches preview once without applying card.
        await tester.tapAt(Offset(outerRect.left + 2, outerRect.bottom - 2));
        await tester.pumpAndSettle();
        expect(c.applied, isEmpty);
        expect(
          find.descendant(of: pillFinder, matching: find.text('26 键')),
          findsOneWidget,
        );

        // Tapping the center of the visual pill switches back once (not twice).
        await tester.tapAt(visualRect.center);
        await tester.pumpAndSettle();
        expect(c.applied, isEmpty);
        expect(
          find.descendant(of: pillFinder, matching: find.text('12 键')),
          findsOneWidget,
        );

        // On KeyboardLibraryPage, the pill must NOT be clipped by a ClipRRect inside the card.
        await press(tester, byKey('keyboard-library-more-button'));
        final libPill = byKey('keyboard-variant-pill-keytao.keytao26');
        final libCard = byKey('keyboard-library-card-keytao.keytao26');
        final clipBetween = find.descendant(
          of: libCard,
          matching: find.ancestor(
            of: libPill,
            matching: find.byType(ClipRRect),
          ),
        );
        expect(clipBetween, findsNothing);
      },
    );

    testWidgets(
      'S3: trailing _load failure after built-in save does not re-fork on second save',
      (tester) async {
        final c = _VariantController(BridgePlatform.macOs);
        await openSections(tester, c, const Size(1200, 900));
        await press(tester, button('键道6，详情与编辑'));

        await press(tester, byKey('keyboard-editable-key-0-0'));
        await tester.enterText(byKey('key-label-input'), 'X');
        await tester.pumpAndSettle();

        // Succeed on saveKeyboardDocument, then fail on the trailing getKeyboardDocument.
        c.nextGetDocumentFailure = '读取失败';
        await press(tester, byKey('keyboard-save'));
        expect(c.saved, hasLength(1));
        expect(c.saved.last.$1, 'keytao.keytao26#main');
        expect(find.text('读取失败'), findsOneWidget);

        // Second save must target the created custom copy (my.keytao26#main), not re-fork built-in.
        await tester.enterText(byKey('key-label-input'), 'Y');
        await tester.pumpAndSettle();
        await press(tester, byKey('keyboard-save'));
        expect(c.saved, hasLength(2));
        expect(c.saved.last.$1, 'my.keytao26#main');
        await tester.pump(const Duration(seconds: 5));
      },
    );

    testWidgets(
      'S5: section and library share preview variant, KeyboardCalls simulates last-used, and failed op keeps document',
      (tester) async {
        final c = _VariantController(BridgePlatform.macOs);
        await openSections(tester, c, const Size(1200, 900));

        // 1. Preview 日语 -> 26 键 on KeyboardSection, then open Library -> shared!
        await press(tester, byKey('keyboard-variant-pill-keytao.japanese'));
        expect(
          find.descendant(
            of: byKey('keyboard-variant-pill-keytao.japanese'),
            matching: find.text('26 键'),
          ),
          findsOneWidget,
        );
        await press(tester, byKey('keyboard-library-more-button'));
        expect(
          find.descendant(
            of: byKey('keyboard-variant-pill-keytao.japanese'),
            matching: find.text('26 键'),
          ),
          findsOneWidget,
        );
        await press(tester, button('返回'));

        // 2. KeyboardCalls simulates last-used: switch 键道6 to semicolon, then switch to qwerty26;
        //    inactive 键道6 remembers 分号键盘.
        await press(tester, byKey('keyboard-variant-pill-keytao.keytao26'));
        expect(c.applied.last, 'keytao.keytao26#semicolon');
        await press(
          tester,
          find
              .descendant(
                of: byKey('keyboard-card-keytao.qwerty26'),
                matching: find.text('标准 26 键'),
              )
              .last,
        );
        expect(
          find.descendant(
            of: byKey('keyboard-variant-pill-keytao.keytao26'),
            matching: find.text('分号键盘'),
          ),
          findsOneWidget,
        );

        // 3. Stale preview id is cleared on delete-then-add (does not bind to newly reused v2).
        c.keyboards = [
          ...c.keyboards,
          KeyboardSummaryDto(
            id: 'my.reuse',
            name: '复用测试',
            description: '',
            builtIn: false,
            current: false,
            hasMnemonics: false,
            recommendedSchemas: const [],
            previewLayoutJson: sampleLayoutJson(
              id: 'my.reuse',
              name: '复用测试',
              variantId: 'main',
            ),
            variants: [
              KeyboardVariantSummaryDto(
                id: 'my.reuse#main',
                name: '主',
                current: false,
                hasMnemonics: false,
                recommendedSchemas: const [],
                previewLayoutJson: sampleLayoutJson(
                  id: 'my.reuse',
                  name: '复用测试',
                  variantId: 'main',
                ),
              ),
              KeyboardVariantSummaryDto(
                id: 'my.reuse#v2',
                name: '旧副',
                current: false,
                hasMnemonics: false,
                recommendedSchemas: const [],
                previewLayoutJson: sampleLayoutJson(
                  id: 'my.reuse',
                  name: '复用测试',
                  variantId: 'v2',
                ),
              ),
            ],
          ),
        ];
        c.notifyListeners();
        await tester.pumpAndSettle();
        await press(tester, byKey('keyboard-variant-pill-my.reuse'));
        expect(
          find.descendant(
            of: byKey('keyboard-variant-pill-my.reuse'),
            matching: find.text('旧副'),
          ),
          findsOneWidget,
        );
        await c.deleteKeyboardVariant('my.reuse#v2');
        await c.addKeyboardVariant('my.reuse', '新副', mainVariantName: '主');
        await tester.pumpAndSettle();
        expect(
          find.descendant(
            of: byKey('keyboard-variant-pill-my.reuse'),
            matching: find.text('主'),
          ),
          findsOneWidget,
        );

        // 4. Failed variant operation shows banner without discarding open document.
        await press(tester, button('键道6，详情与编辑'));
        await press(tester, byKey('keyboard-variant-add-button'));
        await tester.enterText(byKey('variant-name-input'), '失败变体');
        c.failure = '写入失败';
        await pressText(tester, '添加');
        expect(find.text('写入失败'), findsOneWidget);
        expect(byKey('keyboard-editable-key-0-0'), findsOneWidget);
        c.failure = null;
        await tester.pump(const Duration(seconds: 5));
      },
    );

    testWidgets(
      'overlays: disabled dangerous menu entry uses grey icon, not red',
      (tester) async {
        final c = _VariantController(BridgePlatform.macOs);
        await openSections(tester, c, const Size(1200, 900));
        await press(tester, button('键道6，详情与编辑'));

        await press(tester, byKey('keyboard-more'));
        final deleteEntry = entry('删除变体');
        expect(tester.widget<Pressable>(deleteEntry).onPress, isNull);
        final icon = tester.widget<Icon>(
          find.descendant(of: deleteEntry, matching: find.byType(Icon)),
        );
        final palette = AppPalette.of(tester.element(deleteEntry));
        expect(icon.color, palette.unselected);
        expect(icon.color, isNot(palette.error));
      },
    );
  });
}
